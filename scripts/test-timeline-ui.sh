#!/usr/bin/env bash
set -euo pipefail

# Run after installing the Debug app on a dedicated, booted iPad simulator.
device="${1:?Pass the iPad simulator UDID}"
bundle=com.riffcapture.prototype
fixture=EF596724-66A0-40EF-BF79-E8320F298C51
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
recordings="$container/Documents/Recordings"
mkdir -p "$recordings"
if [[ -n "$(find "$recordings" -mindepth 1 -maxdepth 1 -type d -print -quit)" ]]; then
    echo "Use a dedicated simulator with an empty recording library." >&2
    exit 1
fi
xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
take="$recordings/$fixture"
mkdir "$take"
samples=RiffCaptureUITests/Fixtures
cp "$samples/timeline.mp4" "$take/recording.mp4"
cp "$samples/video.mov" "$take/video.mov"
cp "$samples/guitar.caf" "$take/guitar.caf"
cp "$samples/guitar.caf" "$take/backing.caf"
mkdir "$take/ScoreOverlay"
# Early recordings saved one engraving tile per bar and no explicit density.
python3 - "$samples/score.png" "$take/ScoreOverlay" <<'PY'
import json, subprocess, sys
from pathlib import Path
source, directory = map(Path, sys.argv[1:])
tiles = []
for i in range(8):
    tile = {"file": f"tile-{i}.png", "x": 150 * i, "width": 150}
    subprocess.run(["sips", "-c", "116", "150", "--cropOffset", "0", str(tile["x"]),
                    str(source), "--out", str(directory / tile["file"])], check=True, stdout=subprocess.DEVNULL)
    tiles.append(tile)
(directory / "manifest.json").write_text(json.dumps({
    "version": 1, "viewportWidth": 600, "viewportHeight": 116, "contentWidth": 1200,
    "tiles": tiles, "segments": [{"start": 0, "end": 4, "fromX": 0, "toX": 1200}]
}))
PY
score_original="$(cd "$take/ScoreOverlay" && shasum -a 256 ./*)"
cat > "$take/take.json" <<EOF
{"id":"$fixture","createdAt":"2026-01-01T00:00:00Z","duration":4,"inputName":"时间线 UI 测试","isUSBInput":true,"audioOffsetSeconds":0,
 "playback":{"backingFilename":"backing.caf","backingDisplayName":"合成测试音","backingSourceStartSeconds":0,"backingOffsetSeconds":0,"countInBars":0,"bpm":120,"beatsPerBar":4,"beatUnit":4,"scoreStartSeconds":0}}
EOF

mkdir -p TestArtifacts
suite=RiffCaptureUITests/TimelineEditorUITests
if [[ "${2:-}" == --score-only ]]; then
    tests=("-only-testing:$suite/testScoreResizeSaveAndRestore" "-only-testing:$suite/testTempoPadValidatesAndRemembersBPM")
else
    tests=("-skip-testing:$suite/testScoreResizeSaveAndRestore" "-skip-testing:$suite/testReviewPlaybackReturnsToDecisionAndDiscardRequiresConfirmation")
fi
xcodebuild test -project RiffCapture.xcodeproj -scheme RiffCaptureTimelineUI \
    -sdk iphonesimulator -destination "platform=iOS Simulator,id=$device" \
    -derivedDataPath DerivedData -parallel-testing-enabled NO \
    "${tests[@]}" \
    -resultBundlePath TestArtifacts/TimelineUI.xcresult CODE_SIGNING_ALLOWED=NO

container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
take="$container/Documents/Recordings/$fixture"
if [[ "${2:-}" == --score-only ]]; then
    test -s "$take/Edit/edited.mp4"
    python3 - "$take/Edit/edit.json" <<'PYTEST'
import json, sys
from pathlib import Path
settings = json.loads(Path(sys.argv[1]).read_text())
assert settings["scoreOverlayEnabled"] and settings["scoreVisibleBars"] == 2
assert 0.25 < settings["scoreOverlayLayout"]["scale"] < 1
PYTEST
    exit 0
fi
python3 - "$container/Documents/错误报告" <<'PY'
import sys
from pathlib import Path
reports = list(Path(sys.argv[1]).glob('*.txt'))
assert len(reports) == 1, "One saved report was expected after cancelling the first draft"
report = reports[0].read_text(encoding='utf-8')
assert 'test observation' in report and 'RiffCapture' in report and '录制' in report
PY
cmp "$samples/timeline.mp4" "$take/recording.mp4"
cmp "$samples/video.mov" "$take/video.mov"
cmp "$samples/guitar.caf" "$take/guitar.caf"
cmp "$samples/guitar.caf" "$take/backing.caf"
test "$(cd "$take/ScoreOverlay" && shasum -a 256 ./*)" = "$score_original"
test -s "$take/Edit/edited.mp4"
python3 - "$take/Edit/edit.json" <<'PY'
import json, math, sys
from pathlib import Path
settings = json.loads(Path(sys.argv[1]).read_text())
assert settings["scoreOverlayEnabled"]
placement = settings["scoreOverlayLayout"]
assert settings["scoreVisibleBars"] == 2
assert 0.25 < placement["scale"] < 1 and 0 < placement["centerY"] < 0.88
clips = settings["timeline"]["clips"]
video = sorted((clip for clip in clips if clip["track"] == "video"), key=lambda clip: clip["start"])
assert len(video) == 2 and len(clips) == 4
left, right = video
assert left["start"] == left["sourceStart"] == 0
assert 0.5 < left["duration"] < 3.5
assert right["sourceStart"] > left["duration"] + 0.10  # the head handle trimmed source material
assert right["start"] > right["sourceStart"] + 0.05    # the body drag survives the trim
assert right["sourceStart"] + right["duration"] < 3.85 # the tail handle shortened the source
assert settings["linkedEditing"] is False
for track in ("guitar", "backing"):
    audio, = [clip for clip in clips if clip["track"] == track]
    assert audio["start"] == audio["sourceStart"] == 0
    assert math.isclose(audio["duration"], 4, abs_tol=0.01)
print("Verified independently moved picture, untouched audio tracks and persisted source times.")
PY
cp "$take/Edit/edit.json" TestArtifacts/TimelineEdit.json
cp "$take/Edit/edited.mp4" TestArtifacts/TimelineExport.mp4

# Recover a finished take awaiting its musician's decision, even after relaunch.
xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
review_id="$(uuidgen)"
review="$container/Documents/Recordings/$review_id"
mkdir "$review"
cp "$samples/timeline.mp4" "$review/recording.mp4"
cp "$samples/guitar.caf" "$review/guitar.caf"
cp "$samples/video.mov" "$review/video.mov"
cat > "$review/review.json" <<EOF
{"id":"$review_id","createdAt":"2026-01-02T00:00:00Z","duration":4,"inputName":"UI fixture","isUSBInput":true,"audioOffsetSeconds":0}
EOF
xcodebuild test-without-building -project RiffCapture.xcodeproj -scheme RiffCaptureTimelineUI \
    -sdk iphonesimulator -destination "platform=iOS Simulator,id=$device" \
    -derivedDataPath DerivedData -parallel-testing-enabled NO \
    -only-testing:RiffCaptureUITests/TimelineEditorUITests/testReviewPlaybackReturnsToDecisionAndDiscardRequiresConfirmation \
    -resultBundlePath TestArtifacts/ReviewUI.xcresult CODE_SIGNING_ALLOWED=NO
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
review="$container/Documents/Recordings/$review_id"
test -s "$review/take.json" && test ! -e "$review/review.json"
cmp "$samples/timeline.mp4" "$review/recording.mp4"
