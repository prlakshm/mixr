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
#   Scripts/run_auto_remix_tests.sh stretch    # time-stretcher (vendored Signalsmith) vs its reference tool; macOS only
#   Scripts/run_auto_remix_tests.sh mashuprender  # rendered-PCM tests of the mashup renderer on synthetic songs; macOS only
#   Scripts/run_auto_remix_tests.sh runner     # the mashup engine runner (stems -> plan -> render -> gate) with its models injected; macOS only
#   Scripts/run_auto_remix_tests.sh landing    # when Auto uses the mashup engine and how a mashup lands on the timeline (track-list rules, no audio)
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

# Time-stretcher: the Swift API over the vendored Signalsmith Stretch. The C++ shim is compiled here the way the
# app compiles it (never -ffast-math; the shim refuses it), and Swift sees it through the app's bridging header.
SIGNALSMITH_DIR="$ROOT/Mixr/ThirdParty/Signalsmith"
BRIDGING_HEADER="$ROOT/Mixr/Mixr-Bridging-Header.h"
STRETCH_SOURCES=(
  "$ROOT/Mixr/Models/MashupStretcher.swift"
)

# Offline mashup renderer: the planner, the stretcher, the automation model, the DSP and the glitch checks.
# Its harness also uses the shared sources (the gate's meters, the quality gate, the diagnostics).
MASHUP_RENDER_SOURCES=(
  "${MASHUP_SOURCES[@]}"
  "${STRETCH_SOURCES[@]}"
  "$ROOT/Mixr/Models/MashupAutomation.swift"
  "$ROOT/Mixr/Models/MashupRenderDSP.swift"
  "$ROOT/Mixr/Models/MashupRenderer.swift"
  "$ROOT/Mixr/Models/MashupRenderChecks.swift"
  "$ROOT/DevTests/MashupRenderFixtures.swift"
  "$ROOT/Mixr/Models/MashupWAV.swift"
)

has_accelerate() {
  [[ "$(uname -s)" == "Darwin" ]] && command -v xcrun >/dev/null 2>&1
}

# build_stretch_shim: compiles the shim and sets STRETCH_FLAGS, the extra swiftc arguments that link it.
# MIXR_SHIM_OPT picks the C++ optimisation level (default -O2; the app's Debug configuration compiles at -O0).
build_stretch_shim() {
  local object="$BIN_DIR/mixr_signalsmith_shim.o"
  echo "Compiling MixrSignalsmithShim.cpp…"
  xcrun clang++ -std=gnu++20 "${MIXR_SHIM_OPT:--O2}" -c "$SIGNALSMITH_DIR/MixrSignalsmithShim.cpp" -o "$object"
  STRETCH_FLAGS=(-import-objc-header "$BRIDGING_HEADER" "$object" -lc++ -framework Accelerate)
}

# build_stretch_reference_tool: the Python prototype's stretcher CLI, built from the same vendored headers.
build_stretch_reference_tool() {
  STRETCH_REFERENCE_TOOL="$BIN_DIR/mixr_ss_stretch_reference"
  echo "Compiling ss_stretch_reference.cpp…"
  xcrun clang++ -std=c++17 -O2 -DSIGNALSMITH_USE_ACCELERATE -I "$SIGNALSMITH_DIR" \
    "$ROOT/DevTests/Support/ss_stretch_reference.cpp" -framework Accelerate -o "$STRETCH_REFERENCE_TOOL"
}

# compile_and_run <test file> <binary> <source or swiftc argument>...
# Compiles exactly the given sources plus the test file as main.swift.
compile_and_run() {
  local test_file="$1" out="$2"
  shift 2
  # Top-level statements require a single file named main.swift. Each run gets its own copy in a private
  # folder, so two harness runs can go at once without clobbering each other's main file.
  MAIN_DIR="$(mktemp -d "$BIN_DIR/mixr-harness-main.XXXXXX")"
  trap 'rm -rf "$MAIN_DIR"' EXIT
  local main="$MAIN_DIR/main.swift"
  cp "$test_file" "$main"

  echo "Compiling $(basename "$test_file")…"
  "${SWIFTC[@]}" -O "$@" "$main" -o "$out"
  rm -rf "$MAIN_DIR"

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

if [[ "$WHICH" == "landing" || "$WHICH" == "all" ]]; then
  run_harness "$ROOT/DevTests/MashupAutoLandingTests.swift" "$BIN_DIR"/mixr_mashup_landing_tests \
    "$ROOT/Mixr/Models/MashupAutoLanding.swift" \
    "$ROOT/Mixr/Models/MashupMixCleanup.swift"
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

if [[ "$WHICH" == "stretch" || "$WHICH" == "all" ]]; then
  if has_accelerate; then
    build_stretch_shim
    build_stretch_reference_tool
    MIXR_STRETCH_REFERENCE_TOOL="$STRETCH_REFERENCE_TOOL" \
      run_standalone_harness "$ROOT/DevTests/MashupStretcherTests.swift" "$BIN_DIR"/mixr_mashup_stretcher_tests \
      "${STRETCH_FLAGS[@]}" "${STRETCH_SOURCES[@]}"
  else
    echo "Skipping the stretcher harness: it needs Accelerate (macOS)."
  fi
fi

if [[ "$WHICH" == "mashuprender" || "$WHICH" == "all" ]]; then
  if has_accelerate; then
    build_stretch_shim
    MIXR_SFX_DIR="$ROOT/Mixr/Resources/SFX" \
      run_harness "$ROOT/DevTests/MashupRenderTests.swift" "$BIN_DIR"/mixr_mashup_render_tests \
      "${STRETCH_FLAGS[@]}" "${MASHUP_RENDER_SOURCES[@]}"
  else
    echo "Skipping the mashup render harness: it needs Accelerate (macOS)."
  fi
fi

# The engine runner: the renderer's sources, the analyzer, the gate and the runner itself. The stem separator and the beat
# tracker are injected by the harness, so their sources (and Core ML) are not compiled here.
if [[ "$WHICH" == "runner" || "$WHICH" == "all" ]]; then
  if has_accelerate; then
    build_stretch_shim
    MIXR_SFX_DIR="$ROOT/Mixr/Resources/SFX" \
      run_standalone_harness "$ROOT/DevTests/MashupEngineRunnerTests.swift" "$BIN_DIR"/mixr_mashup_runner_tests \
      "${STRETCH_FLAGS[@]}" "${MASHUP_RENDER_SOURCES[@]}" \
      "$ROOT/Mixr/Models/MashupSongAnalyzer.swift" \
      "$ROOT/Mixr/Models/MashupConstantQ.swift" \
      "$ROOT/Mixr/Models/BeatTrackerDSP.swift" \
      "$ROOT/Mixr/Models/AutoRenderMeters.swift" \
      "$ROOT/Mixr/Models/AutoRenderQualityGate.swift" \
      "$ROOT/Mixr/Models/MashupEngineRunner.swift" \
      "$ROOT/Mixr/Models/MashupAutoService.swift"
  else
    echo "Skipping the engine runner harness: it needs Accelerate (macOS)."
  fi
fi
