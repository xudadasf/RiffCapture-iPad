"""Read RiffCapture's local audio diagnostic events from its registered iPad over Wi-Fi or USB."""

import argparse
import asyncio
from datetime import datetime, timezone
import json
import logging
import math
import re
import sys
from typing import NamedTuple

from riffcapture_device import AuditError, registered_installation


LOG_PATH = "/Library/Application Support/AudioDiagnostics/recent.json"
MAX_LOG_BYTES = 1_048_576
REPORT_DIR = "/Documents/错误报告"
REPORT_NAME = re.compile(r"RiffCapture-([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z)-[0-9A-Fa-f]{8}\.txt")
MAX_REPORT_BYTES = 65_536
PORT_TYPES = {
    "MicrophoneBuiltIn": "builtIn", "USBAudio": "usb", "Speaker": "speaker",
    "Headphones": "headphones", "LineIn": "lineIn", "LineOut": "lineOut", "MicrophoneWired": "headsetMic",
}
RECORD_EVENTS = {
    "capture.recordArmed", "capture.finishRequested", "capture.filesFinished",
    "capture.recordCancelled", "capture.finishFailed", "capture.recordStartFailed", "capture.recordStartRejected",
}
FAILURES = {
    "capture.prepareFailed", "capture.interrupted", "capture.runtimeError", "capture.sampleFailure",
    "capture.activationFailed", "capture.preferredInputFailed", "capture.configurationFailed",
    "capture.stalled", "capture.releaseFailed", "capture.finishFailed", "capture.recordStartFailed",
    "capture.recordStartRejected",
}
PREPARATION_STAGES = {
    "capture.prepare": "permissions", "capture.permissions": "activation",
    "audio.capture.setActive(true).ok": "enumerating_input", "capture.inputRequested": "starting_capture",
    "capture.started": "waiting_for_route", "capture.actualInputMatched": "waiting_for_samples",
    "capture.ready": "ready",
}


class Port(NamedTuple):
    name: str
    kind: str
    uid: str

    def has_codec_name(self):
        return re.findall(r"[^\W_]+", self.name.lower()) == ["usb", "audio", "codec"]

    def is_usb_input(self):
        return self.kind == "USBAudio" or (self.kind in ("MicrophoneWired", "LineIn") and self.has_codec_name())


def route(state, requested_source=None):
    def ports(key):
        line = next((s for s in state.splitlines() if s.startswith(key + "=")), "")
        return [Port(*match) for match in re.findall(r"\{name=(.*?), type=([^,]+), uid=(.+?), channels=\[.*?\]\}", line)]

    preferred, actual = ports("preferredInput"), ports("currentInputs")
    info = {"available": ports("availableInputs"), "preferred": preferred,
            "actual": actual, "outputs": ports("currentOutputs")}
    result = {key: [PORT_TYPES.get(port.kind, "other") for port in values] for key, values in info.items()}
    result["usb_audio_codec"] = {
        "available_input": any(p.has_codec_name() and p.is_usb_input() for p in info["available"]),
        "actual_input": bool(actual and actual[0].has_codec_name() and actual[0].is_usb_input()),
        "output": any(p.kind in ("USBAudio", "Headphones", "LineOut") and p.has_codec_name() for p in info["outputs"]),
    }
    matches = bool(actual and preferred and actual[0].kind == preferred[0].kind and actual[0].uid == preferred[0].uid)
    result["actual_matches_preference"] = matches
    result["actual_matches_selected_usb_input"] = requested_source == "usb" and matches and preferred[0].is_usb_input()
    result["input_channels"] = integer_field(r"(?m)^channels input=(\d+)", state)
    result["output_channels"] = integer_field(r"(?m)^channels input=\d+ output=(\d+)", state)
    return result


def integer_field(pattern, text):
    match = re.search(pattern, text)
    return int(match[1]) if match else None


def sample_stats(event, timestamp):
    fmt = re.search(r"(\d+) Hz · (\d+) 声道", event)
    levels = re.search(r"抽样峰值 (-?\d+(?:\.\d+)?) dBFS · RMS (-?\d+(?:\.\d+)?) dBFS", event)
    sampled_silent = True if "抽样为静音" in event else (False if levels else None)
    callbacks = integer_field(r"回调 (\d+) 次", event)
    frames = integer_field(r"有效 PCM (\d+) 帧", event)
    return {"timestamp": timestamp, "callbacks": callbacks, "pcm_frames": frames,
            "rejected_callbacks": integer_field(r"无效回调 (\d+) 次", event),
            "mean_pcm_frames_per_callback": frames / callbacks if callbacks and frames is not None else None,
            "video_frames": integer_field(r"videoFrames=(\d+)", event),
            "sample_rate_hz": int(fmt[1]) if fmt else None, "channels": int(fmt[2]) if fmt else None,
            "sampled_silent": sampled_silent, "sample_peak_dbfs": float(levels[1]) if levels else None,
            "sample_rms_dbfs": float(levels[2]) if levels else None}


def session_timing(state):
    def value(key, scale=1):
        number = re.search(key + r"=(\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)(?=\s|$)", state, re.MULTILINE)
        return round(float(number[1]) * scale, 6) if number else None

    return {"sample_rate_hz": value("^sampleRate"), "preferred_sample_rate_hz": value(" preferredSampleRate"),
            "io_buffer_ms": value(" ioBuffer", 1000), "preferred_io_buffer_ms": value(" preferredIOBuffer", 1000),
            "input_latency_ms": value("^latency input", 1000),
            "output_latency_ms": value(r"^latency input=\S+ output", 1000)}


def preparation_failure(event):
    for prefix, reason in [
        ("未检测到 USB 音频输入", "usb_input_not_enumerated"), ("没有可用的内置麦克风", "builtin_input_not_enumerated"),
        ("检测到有线输入，但无法确认为 USB 声卡", "unrecognized_wired_input"),
        ("系统未能切换到所选音频输入", "selected_route_timeout"),
        ("采集已启动，但没有持续收到", "sustained_frames_timeout"),
        ("请在系统设置中允许", "missing_permission"), ("系统仍在占用", "interruption_active"),
    ]:
        if event.startswith("capture.prepareFailed " + prefix):
            return reason
    return "unclassified"


def startup_phase(event):
    fields = dict(re.findall(r"(?:^|\s)(\w+)=(\S+)", event))
    stages = {"outputPrepare", "outputPrepareSettled", "h264Create", "h264Start", "videoStartSession",
              "firstVideoAppend", "cafOpen", "firstAudioWrite", "settled", "stopped"}
    if fields.get("stage") not in stages or fields.get("edge") not in {"begin", "end", "point"}:
        return None
    result = {"stage": fields["stage"], "edge": fields["edge"]}
    for key in ("opUptime", "sampleUptime", "maxCallbackGapMs", "maxPTSGapMs", "lastCallbackAgeMs"):
        if key in fields:
            try:
                value = float(fields[key])
            except ValueError:
                return None
            if not math.isfinite(value):
                return None
            result[key] = value
    for key in ("trace", "scheduled", "dropped", "underrun", "pcmFrames"):
        if key in fields and re.fullmatch(r"-?\d+", fields[key]):
            result[key] = int(fields[key])
    return result


def summarize(entries, build):
    selected = [e for e in entries if re.search(r"(?m)^app=\S+ version=\S+ build=" + re.escape(build) + "$", e["state"])]
    if not selected:
        return {"status": "no_events_for_installed_build"}
    events = [e for e in selected if e["launch"] == selected[-1]["launch"]]
    preparation = None
    requested_source = None
    last_sample = None
    engine_events, monitor_frames, startup_phases = [], [], []
    recordings, deactivations, failures = [], [], []
    for entry in events:
        event = entry["event"]
        kind = event.split(maxsplit=1)[0]
        timestamp = datetime.fromisoformat(entry["timestamp"].replace("Z", "+00:00")).astimezone(timezone.utc).isoformat()
        if kind == "startup.phase":
            for line in event.splitlines():
                if line.startswith("startup.phase "):
                    phase = startup_phase(line)
                    if phase:
                        startup_phases.append({"timestamp": timestamp, **phase})
        if kind == "capture.prepare":
            last_sample = None
            source = re.search(r"\bsource=(usb|builtInMicrophone)\b", event)
            requested_source = source[1] if source else None
            mode = re.search(r"\bmode=(video|audioOnly)\b", event)
            preparation = {"timestamp": timestamp, "source": requested_source, "ready_at": None,
                           "recording_mode": mode[1] if mode else "video"}
        if kind in ("capture.ready", "capture.samples"):
            last_sample = sample_stats(event, timestamp)
        elif kind == "capture.released":
            last_sample = None
        if preparation is not None:
            if kind in PREPARATION_STAGES:
                preparation["stage"] = PREPARATION_STAGES[kind]
            if kind == "capture.started":
                preparation["started_at"] = timestamp
                preparation["session_running"] = event.endswith("running=true")
            elif kind == "capture.actualInputMatched":
                preparation["input_matched_at"] = timestamp
            elif kind == "capture.ready":
                preparation["ready_at"] = timestamp
                preparation["ready_route"] = route(entry["state"], requested_source)
                preparation["ready_samples"] = last_sample
            elif kind == "capture.samples":
                preparation.setdefault("first_samples", last_sample)
                preparation["latest_samples"] = last_sample
        engine = re.fullmatch(r"(软件返听|录制播放) engine output=([\d.]+)Hz/(\d+)ch; [^;]+; "
                              r"(engine\.start OK;|engine\.start failed;|reuse) isRunning=(true|false)", event)
        frames = re.fullmatch(r"monitor\.frames scheduled=(\d+) dropped=(\d+)(?: underrun=(\d+))?", event)
        if engine or frames:
            observation = {"timestamp": timestamp, "session": session_timing(entry["state"])}
            if last_sample:
                observation["last_pcm_observation_at"] = last_sample["timestamp"]
                observation["mean_pcm_frames_per_callback"] = last_sample["mean_pcm_frames_per_callback"]
            if engine:
                observation.update(purpose="software_monitor" if engine[1] == "软件返听" else "recording_playback",
                                   transition={"engine.start OK;": "started", "engine.start failed;": "failed",
                                               "reuse": "reused"}[engine[4]], running=engine[5] == "true",
                                   output_rate_hz=float(engine[2]), output_channels=int(engine[3]))
                engine_events.append(observation)
            else:
                observation.update(scheduled_pcm_frames=int(frames[1]), dropped_pcm_frames=int(frames[2]),
                                   underrun_pcm_frames=int(frames[3]) if frames[3] is not None else None)
                monitor_frames.append(observation)
        if kind in RECORD_EVENTS:
            record = {"event": kind, "timestamp": timestamp}
            if kind == "capture.filesFinished":
                duration = re.search(r"\bduration=(\d+(?:\.\d+)?)\b", event)
                record["duration_seconds"] = float(duration[1]) if duration else None
            recordings.append(record)
        deactivate = re.fullmatch(r"audio\.(capture|preview|activationFailure)\.setActive\(false,notifyOthers\)\.(ok|failed)", kind)
        if deactivate:
            deactivations.append({"timestamp": timestamp, "owner": deactivate[1], "result": deactivate[2]})
        if kind in FAILURES or entry.get("error"):
            # Keep the route from the failure itself; releasing the session may change it.
            safe_kind = kind if kind in FAILURES else ("deactivation" if deactivate else "audio_operation")
            failure = {"timestamp": timestamp, "event": safe_kind, "route": route(entry["state"], requested_source),
                       "preparation_stage": preparation.get("stage") if preparation else None,
                       "error_codes": [int(n) for n in re.findall(r"\bcode=(-?\d+)\b", entry.get("error") or "")]}
            if kind == "capture.prepareFailed":
                failure["reason"] = preparation_failure(event)
                if failure["reason"] == "sustained_frames_timeout" and preparation:
                    failure["latest_sample_observation"] = preparation.get("latest_samples")
            failures.append(failure)
    return {"status": "observed", "latest_event_at": timestamp, "latest_observed_route": route(events[-1]["state"], requested_source),
            "latest_preparation": preparation, "recording_events": recordings[-6:],
            "engine_events": engine_events[-6:], "monitor_frame_observations": monitor_frames[-4:],
            "startup_phases": startup_phases[-64:],
            "deactivations": deactivations[-4:], "errors": failures[-4:]}


async def read_log(afc):
    if (await afc.stat(LOG_PATH))["st_ifmt"] != "S_IFREG":
        raise AuditError("Unexpected diagnostic file type.")
    # The app replaces the JSON atomically. Its size before opening may belong to an older file.
    handle = await afc.fopen(LOG_PATH, "r")
    try:
        data = await afc.fread(handle, MAX_LOG_BYTES + 1)
    finally:
        await afc.fclose(handle)
    if len(data) > MAX_LOG_BYTES:
        raise AuditError("Diagnostic file exceeds the size limit.")
    return json.loads(data)


async def read_latest_report(afc):
    if (await afc.stat(REPORT_DIR))["st_ifmt"] != "S_IFDIR":
        raise AuditError("Unexpected report directory type.")
    candidates = []
    for name in await afc.listdir(REPORT_DIR):
        match = REPORT_NAME.fullmatch(name)
        if match:
            try:
                timestamp = datetime.strptime(match[1], "%Y-%m-%dT%H-%M-%SZ")
            except ValueError:
                continue
            candidates.append((timestamp, name))
    if not candidates:
        return {"status": "report_not_available"}

    latest = max(candidates)[0]
    same_second = []
    for timestamp, name in candidates:
        if timestamp == latest:
            path = REPORT_DIR + "/" + name
            info = await afc.stat(path)
            if info["st_ifmt"] != "S_IFREG" or info["st_nlink"] != 1:
                raise AuditError("Unexpected report file type.")
            same_second.append((info["st_mtime"], path, info["st_size"]))
    _, path, size = max(same_second)
    if not 0 < size <= MAX_REPORT_BYTES:
        raise AuditError("Invalid report file size.")
    handle = await afc.fopen(path, "r")
    try:
        data = await afc.fread(handle, MAX_REPORT_BYTES + 1)
    finally:
        await afc.fclose(handle)
    if len(data) != size:
        raise AuditError("Report file changed while reading.")
    text = data.decode("utf-8")
    if not text.startswith("RiffCapture 错误报告\n") or "\x00" in text:
        raise AuditError("Unexpected report format.")
    return {"status": "report_available", "report": text}


async def read(transport, latest_report=False):
    from pymobiledevice3.exceptions import AfcFileNotFoundError
    from pymobiledevice3.services.house_arrest import HouseArrestService

    async with registered_installation(transport) as (lockdown, _, bundle, app):
        if app.get("ProfileValidated") is not True:
            raise AuditError("The installed app profile is not validated.")
        result = {"transport": transport, "version": app["CFBundleShortVersionString"],
                  "build": str(app["CFBundleVersion"]), "profile_validated": True}
        async with await HouseArrestService.create(lockdown, bundle, documents_only=False) as afc:
            try:
                if latest_report:
                    return {**result, **await read_latest_report(afc)}
                entries = await read_log(afc)
            except AfcFileNotFoundError:
                return {**result, "status": "report_not_available" if latest_report else "diagnostic_file_not_available"}
        return {**result, **summarize(entries, result["build"])}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--transport", choices=["Network", "USB"], default="Network",
                        help="Use exactly this transport (default: Network).")
    parser.add_argument("--latest-report", action="store_true", help="Read the latest saved error report.")
    args = parser.parse_args()
    logging.disable(logging.CRITICAL)
    try:
        result = asyncio.run(asyncio.wait_for(read(args.transport, args.latest_report), 45))
        if args.latest_report:
            sys.stdout.reconfigure(encoding="utf-8")
        print(json.dumps(result, indent=2, ensure_ascii=not args.latest_report))
    except Exception as error:
        # OS errors may carry device IDs or filenames; keep only trusted messages or the exception class.
        print("diagnostic_error:", str(error) if isinstance(error, AuditError) else type(error).__name__, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
