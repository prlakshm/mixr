#!/usr/bin/env bash
# Builds Scripts/mashup_run.swift, the command-line mashup engine (stems -> beats -> analysis -> plan -> render -> gate;
# macOS only: it needs Accelerate and Core ML). See that file's header for how to run it.
#
#   Scripts/build_mashup_run.sh [OUTPUT_BINARY]      # default /tmp/mashup_run
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/mashup_run}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mixr-mashup-run.XXXXXX")"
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
  "$ROOT/Mixr/Models/MashupSongAnalyzer.swift" \
  "$ROOT/Mixr/Models/MashupConstantQ.swift" \
  "$ROOT/Mixr/Models/MashupWAV.swift" \
  "$ROOT/Mixr/Models/MashupEngineRunner.swift" \
  "$ROOT/Mixr/Models/MashupEngineRunnerLive.swift" \
  "$ROOT/Mixr/Models/AutoRenderMeters.swift" \
  "$ROOT/Mixr/Models/AutoRenderQualityGate.swift" \
  "$ROOT/Mixr/Models/BeatTracker.swift" \
  "$ROOT/Mixr/Models/BeatTrackerDSP.swift" \
  "$ROOT/Mixr/Models/BeatTrackerGrid.swift" \
  "$ROOT/Mixr/Models/StemSeparator.swift" \
  "$ROOT/Mixr/Models/StemSeparatorWeights.swift" \
  "$ROOT/Mixr/Models/StemSeparatorSTFT.swift" \
  "$ROOT/Mixr/Models/StemSeparatorNetwork.swift" \
  "$ROOT/Mixr/Models/StemSeparatorNetworkCPU.swift" \
  "$ROOT/Mixr/Models/StemSeparatorPipeline.swift" \
  "$ROOT/Scripts/mashup_run.swift" \
  "$WORK/shim.o" -lc++ -framework Accelerate -framework CoreML -o "$OUT"
echo "built $OUT"
