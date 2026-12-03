// A small C entry point to Signalsmith Stretch (MIT), so Swift can call the C++ library through the bridging
// header without switching the Swift module to C++ interop.
//
// Vendored next to this file, every file exactly as upstream ships it:
//   signalsmith-stretch/                     signalsmith-stretch.h, version 1.3.2
//                                            (github.com/Signalsmith-Audio/signalsmith-stretch,
//                                            commit 88061fd4eda56a2353c5d65c74aa3f4ccf76f9da)
//   signalsmith-stretch/signalsmith-linear/  stft.h, fft.h, platform/fft-accelerate.h, tag 0.6.6
//                                            (github.com/Signalsmith-Audio/linear,
//                                            commit 7bb1c8f36794d6980080ce817c91f8da8fe56a66)
// The stretch header includes "signalsmith-linear/stft.h"; keeping that library inside the stretch folder lets the
// include resolve with no header search path, in Xcode and in the standalone test harness alike.
// Each folder keeps its MIT licence text (LICENSE-*.txt, renamed so the two do not collide as bundle resources);
// the notice has to appear in the app's acknowledgements.
//
// Build notes (MixrSignalsmithShim.cpp enforces both):
//   * FFTs go through Accelerate (SIGNALSMITH_USE_ACCELERATE).
//   * Never -ffast-math: Apple Clang 16 miscompiles the library with it, and it would break bit-for-bit
//     agreement with the reference tool.
#ifndef MIXR_SIGNALSMITH_SHIM_H
#define MIXR_SIGNALSMITH_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// The stretch ran.
#define MIXR_STRETCH_OK 0
/// The input is shorter than the stretcher's pre-roll at this ratio, so it refused: the output was zero-filled
/// and the caller should fall back to a plain resample.
#define MIXR_STRETCH_TOO_SHORT 1
/// A null pointer, or a channel / frame / window count that is not positive.
#define MIXR_STRETCH_BAD_ARGUMENT -1
/// The library threw (out of memory).
#define MIXR_STRETCH_FAILED -2

/// Time-stretches and pitch-shifts a whole buffer in one go, to exactly `outputFrames` frames per channel
/// (SignalsmithStretch::exact). Planar float32: `input[c]` holds `inputFrames` samples, `output[c]` receives
/// `outputFrames`.
///
///   blockSamples / intervalSamples   the analysis window and hop (the library's default preset is 120 ms / 30 ms)
///   transposeSemitones               pitch move; 0 leaves the pitch alone
///   formantCorrection                non-zero: setFormantSemitones(0, true), which keeps the vocal character
///                                    (formants) in place while the pitch moves
///
/// Deterministic: the library's random engine (only used for stretches beyond 2x) is seeded with a constant.
/// Reentrant: every call owns its own stretcher. Returns one of the MIXR_STRETCH_* codes.
int32_t mixr_signalsmith_stretch_exact(const float *const *input, int32_t channels, int32_t inputFrames,
                                       float *const *output, int32_t outputFrames,
                                       int32_t blockSamples, int32_t intervalSamples,
                                       float transposeSemitones, int32_t formantCorrection);

/// The vendored library's version as major * 10000 + minor * 100 + patch (1.3.2 -> 10302).
int32_t mixr_signalsmith_stretch_version(void);

#ifdef __cplusplus
}
#endif

#endif
