#!/usr/bin/env bash
# Stem separation (Spleeter 4stems-16kHz in Swift): numeric tests on rendered
# PCM against TensorFlow and Spleeter's own Separator. No Xcode project
# needed; needs a Mac with a Metal GPU.
#
#   Scripts/run_stem_tests.sh
#       Every committed test (fixtures in DevTests/Fixtures/StemSeparator),
#       both executors: Metal Performance Shaders Graph on the GPU and
#       Accelerate on the CPU.
#
#   Scripts/run_stem_tests.sh --simulator [device]
#       The same tests built for the iOS Simulator and run inside a booted
#       simulator (default: whichever is booted; or a device name or UDID).
#       Metal Performance Shaders Graph cannot run there, so the CPU executor
#       carries every test and the GPU checks are left out.
#
#   Scripts/run_stem_tests.sh --fixtures
#       Rebuild the fixtures with the Spleeter virtualenv (TensorFlow), from
#       the synthetic clip this harness generates. Only needed when the clip,
#       the weight files or the reference script change.
#
#   Scripts/run_stem_tests.sh --matched
#       Local measurement: Swift against the Python pipeline run with the
#       app's own weight files, on the synthetic clip (isolates the port from
#       the float16 rounding of the weights).
#
#   Scripts/run_stem_tests.sh --song <audio file> <reference stems dir>
#       Local measurement on a real song: decode with ffmpeg exactly as the
#       Python runner does, separate in Swift, compare with reference stems
#       ({vocals,drums,bass,other}.wav). Writes nothing into the repository.
#
#   Scripts/run_stem_tests.sh --time <audio file>
#       Local measurement: separate the file as the app would (AVFoundation
#       decode, 16-bit stems) under /usr/bin/time -l.
#
#   Scripts/run_stem_tests.sh --memory
#       Local measurement: memory footprint after each stage of a separation.
#
# Environment: STEM_EXECUTOR (auto, gpu or cpu: which executor the four
# measurement modes use; default auto, which is the GPU on a Mac),
# STEM_PYTHON (python with spleeter, default the Mixr venv), FFMPEG (default
# ~/bin/ffmpeg), STEM_SIM_TARGET (default arm64-apple-ios26.5-simulator),
# STEM_KEEP=1 keeps the work folder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${STEM_PYTHON:-$HOME/Documents/Mixr/thirdparty/spleeter/venv/bin/python3}"
FFMPEG="${FFMPEG:-$HOME/bin/ffmpeg}"

WORK="$(mktemp -d)"
if [[ -z "${STEM_KEEP:-}" ]]; then trap 'rm -rf "$WORK"' EXIT; else echo "work folder: $WORK"; fi

cp "$ROOT/DevTests/StemSeparatorTests.swift" "$WORK/main.swift"
SOURCES=(
  "$ROOT/Mixr/Models/StemSeparator.swift"
  "$ROOT/Mixr/Models/StemSeparatorWeights.swift"
  "$ROOT/Mixr/Models/StemSeparatorSTFT.swift"
  "$ROOT/Mixr/Models/StemSeparatorNetwork.swift"
  "$ROOT/Mixr/Models/StemSeparatorNetworkCPU.swift"
  "$ROOT/Mixr/Models/StemSeparatorPipeline.swift"
  "$WORK/main.swift"
)

if [[ "${1:-}" == "--simulator" ]]; then
  [[ $# -le 2 ]] || { echo "usage: $0 --simulator [device name or UDID]" >&2; exit 2; }
  xcrun swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target "${STEM_SIM_TARGET:-arm64-apple-ios26.5-simulator}" -O \
    "${SOURCES[@]}" -o "$WORK/stem_tests_sim"
  xcrun simctl spawn "${2:-booted}" "$WORK/stem_tests_sim" "$ROOT"
  exit $?
fi

if command -v xcrun >/dev/null 2>&1; then
  SWIFTC=(xcrun swiftc -sdk "$(xcrun --sdk macosx --show-sdk-path)")
elif [[ -n "${SWIFT_BIN:-}" ]]; then SWIFTC=("$SWIFT_BIN/swiftc"); else SWIFTC=(swiftc); fi
"${SWIFTC[@]}" -O "${SOURCES[@]}" -o "$WORK/stem_tests"

case "${1:-}" in
  "")
    "$WORK/stem_tests" "$ROOT"
    ;;
  --fixtures)
    "$WORK/stem_tests" "$ROOT" emit-clip "$WORK/clip.wav"
    "$PYTHON" "$ROOT/Scripts/export_stem_weights.py" --verify-only
    "$PYTHON" "$ROOT/Scripts/stem_separation_reference.py" padding
    "$PYTHON" "$ROOT/Scripts/stem_separation_reference.py" fixtures \
      --input "$WORK/clip.wav" --out "$ROOT/DevTests/Fixtures/StemSeparator"
    ;;
  --matched)
    "$WORK/stem_tests" "$ROOT" emit-clip "$WORK/clip.wav"
    "$PYTHON" "$ROOT/Scripts/stem_separation_reference.py" fixtures \
      --input "$WORK/clip.wav" --out "$WORK/fixtures" --matched-out "$WORK/python-stems" >/dev/null
    "$WORK/stem_tests" "$ROOT" separate "$WORK/clip.wav" "$WORK/swift-stems" float32
    echo
    echo "Swift (float32 stems) against the Python pipeline with the same weight files:"
    "$WORK/stem_tests" "$ROOT" compare "$WORK/swift-stems" "$WORK/python-stems"
    ;;
  --song)
    [[ $# -eq 3 ]] || { echo "usage: $0 --song <audio file> <reference stems dir>" >&2; exit 2; }
    # The Python runner's decode: ffmpeg to a 16-bit 44.1 kHz stereo WAV.
    "$FFMPEG" -v error -y -i "$2" -ar 44100 -ac 2 "$WORK/in.wav"
    "$WORK/stem_tests" "$ROOT" separate "$WORK/in.wav" "$WORK/swift-stems" float32
    echo
    "$WORK/stem_tests" "$ROOT" compare "$WORK/swift-stems" "$3"
    echo
    echo "The app decodes with AVFoundation instead of ffmpeg:"
    "$WORK/stem_tests" "$ROOT" decode "$2" "$WORK/in.wav"
    ;;
  --time)
    [[ $# -eq 2 ]] || { echo "usage: $0 --time <audio file>" >&2; exit 2; }
    /usr/bin/time -l "$WORK/stem_tests" "$ROOT" separate "$2" "$WORK/swift-stems" pcm16
    ;;
  --memory)
    "$WORK/stem_tests" "$ROOT" memory
    ;;
  *)
    echo "unknown option $1" >&2
    exit 2
    ;;
esac
