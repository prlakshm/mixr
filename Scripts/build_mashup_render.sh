#!/usr/bin/env bash
# Builds Scripts/mashup_render.swift, the command-line mashup renderer (macOS only: the stretcher needs
# Accelerate). See that file's header for how to run it.
#
#   Scripts/build_mashup_render.sh [OUTPUT_BINARY]      # default /tmp/mashup_render
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/mashup_render}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mixr-mashup-render.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The C++ shim, compiled as the app compiles it (never -ffast-math).
xcrun clang++ -std=gnu++20 -O2 -c "$ROOT/Mixr/ThirdParty/Signalsmith/MixrSignalsmithShim.cpp" -o "$WORK/shim.o"
xcrun swiftc -O -parse-as-library -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -import-objc-header "$ROOT/Mixr/Mixr-Bridging-Header.h" \
  "$ROOT/Mixr/Models/MashupAnalysis.swift" \
  "$ROOT/Mixr/Models/MashupPlanner.swift" \
  "$ROOT/Mixr/Models/MashupStretcher.swift" \
  "$ROOT/Mixr/Models/MashupAutomation.swift" \
  "$ROOT/Mixr/Models/MashupRenderDSP.swift" \
  "$ROOT/Mixr/Models/MashupRenderer.swift" \
  "$ROOT/Mixr/Models/MashupRenderChecks.swift" \
  "$ROOT/Mixr/Models/AutoRenderMeters.swift" \
  "$ROOT/Mixr/Models/AutoRenderQualityGate.swift" \
  "$ROOT/DevTests/Support/MashupWAV.swift" \
  "$ROOT/Scripts/mashup_render.swift" \
  "$WORK/shim.o" -lc++ -framework Accelerate -o "$OUT"
echo "built $OUT"
