import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import AsyncMock, call


reader = runpy.run_path(str(Path(__file__).with_name("read-audio-diagnostics.py")))
summarize = reader["summarize"]


class DiagnosticFileReaderTests(unittest.IsolatedAsyncioTestCase):
    async def test_latest_report_reads_only_one_saved_text_even_with_same_second_saves(self):
        afc = AsyncMock()
        directory = reader["REPORT_DIR"]
        prefix = "RiffCapture-2026-12-08T12-30-00Z-"
        earlier, latest = prefix + "DEADBEEF.txt", prefix + "01234567.txt"
        afc.listdir.return_value = [latest, "recording.mp4", "../" + latest, earlier, latest + ".bak",
                                    "RiffCapture-2026-12-99T00-00-00Z-00000000.txt",
                                    "RiffCapture-2026-12-07T22-59-59Z-00000000.txt"]
        body = "RiffCapture 错误报告\n入口　录制\n用户描述\n声音中断"
        data = body.encode("utf-8")
        info = {"st_ifmt": "S_IFREG", "st_nlink": 1, "st_size": len(data)}
        afc.stat.side_effect = {directory: {"st_ifmt": "S_IFDIR"},
                                directory + "/" + latest: {**info, "st_mtime": 2},
                                directory + "/" + earlier: {**info, "st_mtime": 1}}.__getitem__
        afc.fopen.return_value = 2
        afc.fread.return_value = data
        self.assertEqual(await reader["read_latest_report"](afc), {"status": "report_available", "report": body})
        afc.listdir.assert_awaited_once_with(directory)
        afc.fopen.assert_awaited_once_with(directory + "/" + latest, "r")
        afc.fread.assert_awaited_once_with(2, reader["MAX_REPORT_BYTES"] + 1)
        afc.fclose.assert_awaited_once_with(2)

    async def test_no_report_and_invalid_latest_report_do_not_fall_back_to_other_files(self):
        directory = reader["REPORT_DIR"]
        path = directory + "/RiffCapture-2026-12-08T13-01-00Z-0011abcd.txt"
        regular = {"st_ifmt": "S_IFREG", "st_nlink": 1, "st_mtime": 2, "st_size": 1}
        cases = [(None, None), ({**regular, "st_ifmt": "S_IFLNK"}, None),
                 ({**regular, "st_size": reader["MAX_REPORT_BYTES"] + 1}, None), (regular, b"\xff")]
        for info, data in cases:
            with self.subTest(info=info, data=data):
                afc = AsyncMock()
                afc.listdir.return_value = [] if info is None else [path.rsplit("/", 1)[1]]
                afc.stat.side_effect = [{"st_ifmt": "S_IFDIR"}, info]
                if info is None:
                    self.assertEqual(await reader["read_latest_report"](afc), {"status": "report_not_available"})
                elif data is None:
                    with self.assertRaises(reader["AuditError"]):
                        await reader["read_latest_report"](afc)
                else:
                    afc.fread.return_value = data
                    with self.assertRaises(UnicodeDecodeError):
                        await reader["read_latest_report"](afc)
                    afc.fclose.assert_awaited_once()
                self.assertEqual(afc.fopen.await_args_list, [] if data is None else [call(path, "r")])

    async def test_file_replaced_after_stat_is_read_from_one_handle(self):
        afc = AsyncMock()
        afc.stat.return_value = {"st_ifmt": "S_IFREG", "st_size": 2}
        afc.fopen.return_value = 7
        current = b'[{"event":"capture.ready"}]'
        afc.fread.side_effect = lambda handle, length: current[:length]
        self.assertEqual(await reader["read_log"](afc), json.loads(current))
        afc.fread.assert_awaited_once_with(7, reader["MAX_LOG_BYTES"] + 1)
        afc.fclose.assert_awaited_once_with(7)

    async def test_oversize_and_failed_reads_close_the_handle(self):
        for error in [None, OSError("read failed")]:
            with self.subTest(error=error):
                afc = AsyncMock()
                afc.stat.return_value = {"st_ifmt": "S_IFREG"}
                afc.fopen.return_value = 1
                afc.fread.side_effect = error
                afc.fread.return_value = b"x" * (reader["MAX_LOG_BYTES"] + 1)
                with self.assertRaises(OSError if error else reader["AuditError"]):
                    await reader["read_log"](afc)
                afc.fclose.assert_awaited_once_with(1)


class AudioDiagnosticReaderTests(unittest.TestCase):
    def entry(self, event, launch="latest", build="13", error=None):
        port = "{name=PRIVATE_DEVICE, type=USBAudio, uid=PRIVATE_UID, channels=[]}"
        entry = {"timestamp": "2026-12-03T01:02:03.000Z", "event": event, "launch": launch,
                 "state": f"app=PRIVATE_BUNDLE version=0.9.1 build={build}\npreferredInput={port}\ncurrentInputs={port}"}
        if error:
            entry["error"] = error
        return entry

    def test_system_headset_route_exposes_stereo_codec_without_private_port_data(self):
        mic = "{name=PRIVATE_MIC, type=MicrophoneBuiltIn, uid=PRIVATE_BUILTIN, channels=[]}"
        codec = "{name=USB Audio CODEC, type=MicrophoneWired, uid=PRIVATE_INPUT, channels=[]}"
        actual = codec.replace("channels=[]", "channels=[1:PRIVATE_LEFT,2:PRIVATE_RIGHT]")
        headphones = actual.replace("MicrophoneWired", "Headphones").replace("PRIVATE_INPUT", "PRIVATE_OUTPUT")
        state = (f"channels input=2 output=2 availableInput=true\navailableInputs={mic}; {codec}\n"
                 f"preferredInput=[]\ncurrentInputs={actual}\ncurrentOutputs={headphones}")
        route = reader["route"](state, "usb")
        self.assertEqual(route["available"], ["builtIn", "headsetMic"])
        self.assertEqual(route["actual"], ["headsetMic"])
        self.assertEqual(route["outputs"], ["headphones"])
        self.assertEqual([route["input_channels"], route["output_channels"]], [2, 2])
        self.assertEqual(route["usb_audio_codec"], {"available_input": True, "actual_input": True, "output": True})
        self.assertFalse(route["actual_matches_selected_usb_input"])
        self.assertNotIn("PRIVATE", json.dumps(route))

        selected = state.replace("preferredInput=[]", "preferredInput=" + codec)
        self.assertTrue(reader["route"](selected, "usb")["actual_matches_selected_usb_input"])
        self.assertFalse(reader["route"](selected, "builtInMicrophone")["actual_matches_selected_usb_input"])
        for other in [actual.replace("PRIVATE_INPUT", "PRIVATE_OTHER"), actual.replace("MicrophoneWired", "LineIn")]:
            switched = selected.replace("currentInputs=" + actual, "currentInputs=" + other)
            self.assertFalse(reader["route"](switched, "usb")["actual_matches_selected_usb_input"])

    def test_only_standard_usb_or_exact_codec_identity_qualifies_as_usb_input(self):
        cases = [
            ("USBAudio", "PRIVATE_INTERFACE", True, False),
            ("LineIn", " USB_Audio-CODEC ", True, True),
            ("MicrophoneWired", "PRIVATE Headset", False, False),
            ("MicrophoneWired", "USB Audio CODEC Pro", False, False),
            ("MicrophoneBuiltIn", "USB Audio CODEC", False, False),
        ]
        for kind, name, matches_usb, is_codec in cases:
            with self.subTest(kind=kind, name=name):
                port = f"{{name={name}, type={kind}, uid=PRIVATE_UID, channels=[]}}"
                route = reader["route"](f"preferredInput={port}\ncurrentInputs={port}", "usb")
                self.assertEqual(route["actual_matches_selected_usb_input"], matches_usb)
                self.assertEqual(route["usb_audio_codec"]["actual_input"], is_codec)

    def test_newest_launch_and_preparation_hide_private_fields_and_preserve_measurements(self):
        pcm = "回调 24 次 · 有效 PCM 11520 帧 · 无效回调 0 次\n48000 Hz · 2 声道"
        result = summarize([
            self.entry("capture.recordCancelled", build="12"),
            self.entry("capture.finishFailed", launch="older"),
            self.entry("capture.prepare generation=1 source=builtInMicrophone"),
            self.entry("capture.prepare generation=2 source=usb"),
            self.entry("capture.started generation=2 running=true"),
            self.entry("capture.actualInputMatched"),
            self.entry("capture.ready " + pcm),
            self.entry("capture.samples " + pcm + " videoFrames=12"),
            self.entry("capture.filesFinished duration=3.25 USB=true"),
            self.entry("audio.capture.setActive(false,notifyOthers).failed", error="PRIVATE_PATH code=-50"),
        ], "13")
        report = json.dumps(result)
        self.assertNotIn("PRIVATE", report)
        self.assertNotIn("recordCancelled", report)
        self.assertNotIn("finishFailed", report)
        prep = result["latest_preparation"]
        self.assertEqual(prep["source"], "usb")
        self.assertTrue(prep["ready_route"]["actual_matches_preference"])
        self.assertTrue(prep["ready_route"]["actual_matches_selected_usb_input"])
        self.assertEqual(prep["latest_samples"]["video_frames"], 12)
        self.assertEqual(prep["ready_samples"]["pcm_frames"], 11520)
        self.assertEqual(prep["ready_samples"]["sample_rate_hz"], 48000)
        self.assertEqual(prep["ready_samples"]["channels"], 2)
        self.assertEqual(result["recording_events"][0]["duration_seconds"], 3.25)
        self.assertEqual(result["deactivations"][0]["result"], "failed")
        self.assertEqual(result["errors"][0]["error_codes"], [-50])

    def test_installed_build_without_events_is_not_inferred_from_previous_build(self):
        self.assertEqual(summarize([self.entry("capture.ready", build="12")], "13")["status"],
                         "no_events_for_installed_build")

    def test_monitor_reports_session_timing_and_separates_frame_counters_from_engine_start(self):
        def output(event):
            entry = self.entry(event)
            entry["state"] += ("\nsampleRate=44100.0 preferredSampleRate=0.0 ioBuffer=0.004988662131519274 "
                               "preferredIOBuffer=0.005\nlatency input=0.00154195 output=1.043084e-3 outputVolume=0.5")
            return entry

        graph = " engine output=44100.0Hz/2ch; inputNode=unused (AVCaptureAudioDataOutput); "
        report = summarize([
            self.entry("capture.samples 回调 4116 次 · 有效 PCM 905520 帧 · 无效回调 0 次"),
            output("软件返听" + graph + "engine.start OK; isRunning=true"),
            output("录制播放" + graph + "reuse isRunning=true"),
            output("monitor.frames scheduled=1234 dropped=220"),
            output("monitor.frames scheduled=1454 dropped=220 underrun=0"),
            output("monitor.frames scheduled=1674 dropped=220 underrun=35"),
            self.entry("capture.released"),
            self.entry("软件返听" + graph + "engine.start failed; isRunning=false", error="PRIVATE_ERROR"),
        ], "13")
        started, reused, failed = report["engine_events"]
        self.assertEqual((started["purpose"], started["transition"], started["running"]),
                         ("software_monitor", "started", True))
        self.assertEqual((reused["purpose"], reused["transition"]), ("recording_playback", "reused"))
        self.assertEqual((failed["transition"], failed["running"]), ("failed", False))
        self.assertEqual((started["output_rate_hz"], started["output_channels"]), (44100.0, 2))
        self.assertEqual(started["session"], {"sample_rate_hz": 44100.0, "preferred_sample_rate_hz": 0.0,
                                             "io_buffer_ms": 4.988662, "preferred_io_buffer_ms": 5.0,
                                             "input_latency_ms": 1.54195, "output_latency_ms": 1.043084})
        self.assertEqual(reused["mean_pcm_frames_per_callback"], 220.0)
        frame, no_underrun, underrun = report["monitor_frame_observations"]
        self.assertEqual((frame["scheduled_pcm_frames"], frame["dropped_pcm_frames"]), (1234, 220))
        self.assertIsNone(frame["underrun_pcm_frames"])
        self.assertEqual(no_underrun["underrun_pcm_frames"], 0)
        self.assertEqual(underrun["underrun_pcm_frames"], 35)
        self.assertEqual(frame["mean_pcm_frames_per_callback"], 220.0)
        self.assertNotIn("mean_pcm_frames_per_callback", failed)
        self.assertIsNone(failed["session"]["output_latency_ms"])
        self.assertNotIn("PRIVATE", json.dumps(report))

    def test_startup_phases_expose_only_named_stages_and_numeric_measurements(self):
        event = ("startup.phase stage=h264Start edge=end trace=2 opUptime=242.15 sampleUptime=242.16 "
                 "scheduled=3200 dropped=110 underrun=220 pcmFrames=7900 "
                 "maxCallbackGapMs=25.3 maxPTSGapMs=2.494 path=PRIVATE")
        phases = summarize([self.entry(event.replace("h264Start", "PRIVATE")),
                            self.entry(event + "\n" + event.replace("h264Start", "settled").replace("edge=end", "edge=point")),
                            self.entry(event.replace("242.15", "NaN"))], "13")["startup_phases"]
        self.assertEqual([p["stage"] for p in phases], ["h264Start", "settled"])
        self.assertEqual(phases[1]["trace"], 2)
        self.assertEqual(phases[0]["stage"], "h264Start")
        self.assertEqual(phases[0]["underrun"], 220)
        self.assertEqual(phases[0]["maxCallbackGapMs"], 25.3)
        self.assertNotIn("PRIVATE", json.dumps(phases))

    def test_failure_uses_its_own_route_and_preparation_stage(self):
        cases = [
            ("audio.capture.setActive(true).ok", "未检测到 USB 音频输入。", "enumerating_input", "usb_input_not_enumerated"),
            ("audio.capture.setActive(true).ok", "检测到有线输入，但无法确认为 USB 声卡。", "enumerating_input", "unrecognized_wired_input"),
            ("capture.started generation=2 running=true", "系统未能切换到所选音频输入。", "waiting_for_route", "selected_route_timeout"),
            ("capture.actualInputMatched", "采集已启动，但没有持续收到所选音源和摄像头的有效数据。",
             "waiting_for_samples", "sustained_frames_timeout"),
        ]
        for stage_event, detail, stage, reason in cases:
            with self.subTest(reason=reason):
                finish = self.entry("capture.released")
                finish["state"] = finish["state"].replace("USBAudio", "MicrophoneBuiltIn")
                result = summarize([self.entry("capture.prepare generation=2 source=usb"), self.entry(stage_event),
                                    self.entry("capture.samples 回调 0 次 · 有效 PCM 0 帧 videoFrames=13"),
                                    self.entry("capture.prepareFailed " + detail), finish], "13")
                failure = result["errors"][-1]
                self.assertEqual(failure["route"]["actual"], ["usb"])
                self.assertEqual(result["latest_observed_route"]["actual"], ["builtIn"])
                self.assertEqual((failure["preparation_stage"], failure["reason"]), (stage, reason))
                if reason == "sustained_frames_timeout":
                    self.assertEqual(failure["latest_sample_observation"]["pcm_frames"], 0)
                    self.assertEqual(failure["latest_sample_observation"]["video_frames"], 13)

    def test_pcm_frame_count_does_not_imply_silence_or_detected_signal(self):
        for signal, expected in [
            ("尚未收到音频回调", (None, None, None)),
            ("抽样为静音（PCM 回调有效，不代表未连接）", (True, None, None)),
            ("抽样峰值 -8.2 dBFS · RMS -12.5 dBFS", (False, -8.2, -12.5)),
        ]:
            with self.subTest(signal=signal):
                result = summarize([self.entry("capture.prepare generation=1 source=usb"),
                                    self.entry("capture.samples 有效 PCM 960 帧 " + signal)], "13")
                stats = result["latest_preparation"]["latest_samples"]
                self.assertEqual((stats["sampled_silent"], stats["sample_peak_dbfs"], stats["sample_rms_dbfs"]), expected)
