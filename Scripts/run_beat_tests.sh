#!/usr/bin/env bash
# Beat tracker (beat_this final0 on Core ML, with resampling, log-mel, chunking, peak picking and the bar-grid
# fit in Swift): numeric tests against the Python pipeline run with the same model file. No Xcode project
# needed; needs a Mac.
#
#   Scripts/run_beat_tests.sh
#       Every committed test (fixtures in DevTests/Fixtures/BeatTracker).
#
#   Scripts/run_beat_tests.sh --fixtures
#       Rebuild the fixtures: the Swift harness writes the synthetic clip at 22.05, 44.1 and 48 kHz, the Python
#       pipeline (Core ML in the loop) produces the reference numbers. Only needed when the clip, the model or
#       the reference script change.
#
#   Scripts/run_beat_tests.sh --songs
#       Local measurement, nothing committed: the real songs the Python scripts use, Swift against Python.
#       One line per song: beats Swift/Python, beats more than one frame from any Python beat, bars
#       Swift/Python, first-bar offset in ms, seconds to process the song.
#
# Environment: BEAT_PYTHON (default the Mixr venv), BEAT_COREML_LIB (coremltools, default the portfolio-engine
# work folder), BEAT_UNITS (all, cpu or gpu: Core ML compute units for the Swift run; default all),
# BEAT_KEEP=1 keeps the work folder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${BEAT_PYTHON:-$HOME/Documents/Mixr/.venv/bin/python3}"
export PYTHONPATH="${BEAT_COREML_LIB:-$HOME/Documents/Mixr/portfolio-engine/work/coreml-lib}${PYTHONPATH:+:$PYTHONPATH}"
MODEL="$ROOT/Mixr/Resources/BeatTracker/BeatThis-w8.mlpackage"

WORK="$(mktemp -d)"
if [[ -z "${BEAT_KEEP:-}" ]]; then trap 'rm -rf "$WORK"' EXIT; else echo "work folder: $WORK"; fi

cp "$ROOT/DevTests/BeatTrackerTests.swift" "$WORK/main.swift"
xcrun swiftc -sdk "$(xcrun --sdk macosx --show-sdk-path)" -O \
  "$ROOT/Mixr/Models/BeatTracker.swift" \
  "$ROOT/Mixr/Models/BeatTrackerDSP.swift" \
  "$ROOT/Mixr/Models/BeatTrackerGrid.swift" \
  "$WORK/main.swift" -o "$WORK/beat_tests"

case "${1:-}" in
  "")
    "$WORK/beat_tests" "$ROOT"
    ;;
  --fixtures)
    for rate in 22050 44100 48000; do "$WORK/beat_tests" "$ROOT" emit-clip "$rate" "$WORK/clip-$rate.wav"; done
    "$PYTHON" "$ROOT/Scripts/beat_tracker_reference.py" fixtures "$MODEL" "$WORK" "$ROOT/DevTests/Fixtures/BeatTracker"
    ;;
  --songs)
    "$PYTHON" "$ROOT/Scripts/beat_tracker_reference.py" songs "$MODEL" "$WORK/songs.json" >/dev/null
    "$WORK/beat_tests" "$ROOT" songs "$WORK/songs.json"
    ;;
  *)
    echo "unknown option $1" >&2
    exit 2
    ;;
esac
