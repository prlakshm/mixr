#!/usr/bin/env bash
# Compiles and runs the standalone Auto remix test harnesses against the
# plan-pipeline sources (no Xcode test target required).
#
#   Scripts/run_auto_remix_tests.sh            # run all harnesses
#   Scripts/run_auto_remix_tests.sh pipeline   # plan-legality tests only
#   Scripts/run_auto_remix_tests.sh render     # rendered-PCM quality tests only
#   Scripts/run_auto_remix_tests.sh dj         # measured-structure DJ quality gates
#   Scripts/run_auto_remix_tests.sh mashup     # two-song mashup planner vs the Python automatic path (auto1)
#   Scripts/run_auto_remix_tests.sh gate       # rendered-PCM quality gate + Swift/Python parity
#
# MIXR_GATE_FIXTURE_DIR=<dir> with `gate` also writes the synthetic fixtures
# as WAV for Scripts/render_gate_parity.py (the Python oracle).
#
# MIXR_TEST_BIN_DIR=<dir> puts the compiled harness binaries there (default /tmp).
#
# Works on macOS (xcrun swiftc) and Linux (swiftc on PATH or $SWIFT_BIN).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="${MIXR_TEST_BIN_DIR:-/tmp}"

if command -v xcrun >/dev/null 2>&1; then
  SDK="$(xcrun --sdk macosx --show-sdk-path)"
  SWIFTC=(xcrun swiftc -sdk "$SDK")
elif [[ -n "${SWIFT_BIN:-}" ]]; then
  SWIFTC=("$SWIFT_BIN/swiftc")
else
  SWIFTC=(swiftc)
fi

# Shared plan-pipeline sources (pure Foundation — compile everywhere).
SOURCES=(
  "$ROOT/Mixr/Models/MixrTimeline.swift"
  "$ROOT/Mixr/Models/ClipEffects.swift"
  "$ROOT/Mixr/Models/MixrTrack.swift"
  "$ROOT/Mixr/Models/ImportedAudioStore.swift"
  "$ROOT/Mixr/Models/SongAnalysis.swift"
  "$ROOT/Mixr/Models/SongSignalAnalysis.swift"
  "$ROOT/Mixr/Models/SongStructureAnalysis.swift"
  "$ROOT/Mixr/Models/SoundEffects.swift"
  "$ROOT/Mixr/Models/AutoCompatibility.swift"
  "$ROOT/Mixr/Models/AutoSectionCatalog.swift"
  "$ROOT/Mixr/Models/AutoRemixPlan.swift"
  "$ROOT/Mixr/Models/AutoRemixPlanner.swift"
  "$ROOT/Mixr/Models/AutoRemixValidator.swift"
  "$ROOT/Mixr/Models/AutoRemixApplier.swift"
  "$ROOT/Mixr/Models/AutoRemixRunner.swift"
  "$ROOT/Mixr/Models/AutoArrangementEngine.swift"
  "$ROOT/Mixr/Models/AutoTransitionEnvelope.swift"
  "$ROOT/Mixr/Models/AutoGainPolicy.swift"
  "$ROOT/Mixr/Models/AutoRemixDiagnostics.swift"
  "$ROOT/Mixr/Models/AutoOfflineMixdown.swift"
  "$ROOT/Mixr/Models/AutoRenderMeters.swift"
  "$ROOT/Mixr/Models/AutoRenderQualityGate.swift"
  "$ROOT/DevTests/AutoRemixTestStubs.swift"
)

# Two-song mashup planner (port of the Python automatic path): pure Foundation, no other app sources.
MASHUP_SOURCES=(
  "$ROOT/Mixr/Models/MashupAnalysis.swift"
  "$ROOT/Mixr/Models/MashupPlanner.swift"
)

# compile_and_run <test file> <binary> <source>...
# Compiles exactly the given sources plus the test file as main.swift.
compile_and_run() {
  local test_file="$1" out="$2"
  shift 2
  # Top-level statements require a single main file.
  local main="$ROOT/main.swift"
  cp "$test_file" "$main"
  trap 'rm -f "$ROOT/main.swift"' EXIT

  echo "Compiling $(basename "$test_file")…"
  "${SWIFTC[@]}" -O "$@" "$main" -o "$out"
  rm -f "$main"

  echo "Running…"
  "$out"
}

# run_harness <test file> <binary> [extra source]...
# The shared plan-pipeline sources plus any extra sources.
run_harness() {
  local test_file="$1" out="$2"
  shift 2
  compile_and_run "$test_file" "$out" "${SOURCES[@]}" "$@"
}

# run_standalone_harness <test file> <binary> <source>...
# Only the given sources (for harnesses that do not need the plan pipeline).
run_standalone_harness() {
  compile_and_run "$@"
}

WHICH="${1:-all}"

if [[ "$WHICH" == "pipeline" || "$WHICH" == "all" ]]; then
  run_harness "$ROOT/DevTests/AutoRemixPipelineTests.swift" "$BIN_DIR"/mixr_auto_remix_tests
fi

if [[ "$WHICH" == "render" || "$WHICH" == "all" ]]; then
  run_harness "$ROOT/DevTests/AutoRemixRenderQualityTests.swift" "$BIN_DIR"/mixr_auto_render_tests
fi

if [[ "$WHICH" == "dj" || "$WHICH" == "all" ]]; then
  run_harness "$ROOT/DevTests/AutoRemixDJQualityTests.swift" "$BIN_DIR"/mixr_auto_dj_tests
fi

if [[ "$WHICH" == "mashup" || "$WHICH" == "all" ]]; then
  MIXR_MASHUP_FIXTURES="$ROOT/DevTests/Fixtures/MashupAuto1" \
    run_standalone_harness "$ROOT/DevTests/MashupPlannerParityTests.swift" "$BIN_DIR"/mixr_mashup_planner_tests "${MASHUP_SOURCES[@]}"
fi

if [[ "$WHICH" == "gate" || "$WHICH" == "all" ]]; then
  run_harness "$ROOT/DevTests/AutoRenderQualityGateTests.swift" "$BIN_DIR"/mixr_auto_gate_tests \
    "$ROOT/DevTests/AutoRenderGateFixtures.swift" \
    "$ROOT/DevTests/AutoRenderGateParityReference.swift"
fi
