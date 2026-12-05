#!/usr/bin/env bash
# On-device song analysis (constant-Q chroma, per-bar levels, key, sung words, title hooks, fine chroma and the
# 10 ms envelopes, in Swift): numeric tests against the Python prototype's librosa calls. No Xcode project needed;
# needs a Mac.
#
#   Scripts/run_analysis_tests.sh
#       Every committed test (fixtures in DevTests/Fixtures/SongAnalysis).
#
#   Scripts/run_analysis_tests.sh --fixtures
#       Rebuild the fixtures: the Swift harness writes the deterministic synthetic four-stem clip (about 24 s,
#       44.1 kHz, chords, bass, a voice-like melody with gaps, drum clicks, a 2 s bar grid starting at 0.35 s) and
#       made-up word lists; Scripts/song_analysis_reference.py analyses it with librosa. Only needed when the clip,
#       the tolerances or the reference script change. Fixtures stay under 2 MB.
#
#   Scripts/run_analysis_tests.sh --songs
#       Local measurement, nothing committed: the eleven real songs (stems, analysis files and word timings under
#       ~/Documents/Mixr). One line per song: key match, worst per-bar chroma difference, worst fine-chroma cosine,
#       hooks Swift/Python, sung-word mismatches, worst envelope difference in dB, seconds. Word text is never printed.
#
# Environment: ANALYSIS_PYTHON (default the Mixr venv), ANALYSIS_KEEP=1 keeps the work folder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${ANALYSIS_PYTHON:-$HOME/Documents/Mixr/.venv/bin/python3}"

WORK="$(mktemp -d)"
if [[ -z "${ANALYSIS_KEEP:-}" ]]; then trap 'rm -rf "$WORK"' EXIT; else echo "work folder: $WORK"; fi

cp "$ROOT/DevTests/MashupSongAnalyzerTests.swift" "$WORK/main.swift"
xcrun swiftc -sdk "$(xcrun --sdk macosx --show-sdk-path)" -O \
  "$ROOT/Mixr/Models/BeatTrackerDSP.swift" \
  "$ROOT/Mixr/Models/MashupAnalysis.swift" \
  "$ROOT/Mixr/Models/MashupConstantQ.swift" \
  "$ROOT/Mixr/Models/MashupSongAnalyzer.swift" \
  "$WORK/main.swift" -o "$WORK/analysis_tests"

case "${1:-}" in
  "")
    "$WORK/analysis_tests" "$ROOT"
    ;;
  --fixtures)
    "$WORK/analysis_tests" "$ROOT" emit-clip "$WORK"
    PYTHONWARNINGS=ignore "$PYTHON" -I "$ROOT/Scripts/song_analysis_reference.py" fixtures "$WORK" "$ROOT/DevTests/Fixtures/SongAnalysis"
    ;;
  --songs)
    PYTHONWARNINGS=ignore "$PYTHON" -I "$ROOT/Scripts/song_analysis_reference.py" songs "$WORK/songs.json"
    "$WORK/analysis_tests" "$ROOT" songs "$WORK/songs.json"
    ;;
  *)
    echo "unknown option $1" >&2
    exit 2
    ;;
esac
