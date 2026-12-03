// See MixrSignalsmithShim.h. This is the only translation unit that includes the Signalsmith headers.

#if defined(__FAST_MATH__)
#error "Build MixrSignalsmithShim.cpp without -ffast-math: Apple Clang 16 miscompiles Signalsmith Stretch with it, and parity with the reference tool needs strict floating point."
#endif

// FFTs through Accelerate (vDSP). Defined here so no build setting can forget it.
#ifndef SIGNALSMITH_USE_ACCELERATE
#define SIGNALSMITH_USE_ACCELERATE 1
#endif

#include "MixrSignalsmithShim.h"

// The vendored headers are left exactly as upstream ships them; the project's stricter warnings stop at this line.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#include "signalsmith-stretch/signalsmith-stretch.h"
#pragma clang diagnostic pop

#include <exception>

namespace {
// The library seeds its random engine from std::random_device unless told otherwise. The engine is only read for
// stretches beyond 2x (maxCleanStretch), far outside what a mashup asks for, but a fixed seed keeps every render
// reproducible there too.
constexpr long kRandomSeed = 20261203;
}

extern "C" int32_t mixr_signalsmith_stretch_exact(const float *const *input, int32_t channels, int32_t inputFrames,
                                                 float *const *output, int32_t outputFrames,
                                                 int32_t blockSamples, int32_t intervalSamples,
                                                 float transposeSemitones, int32_t formantCorrection) {
	if (input == nullptr || output == nullptr || channels <= 0 || inputFrames <= 0 || outputFrames <= 0
	    || blockSamples <= 0 || intervalSamples <= 0) {
		return MIXR_STRETCH_BAD_ARGUMENT;
	}
	for (int32_t c = 0; c < channels; ++c) {
		if (input[c] == nullptr || output[c] == nullptr) return MIXR_STRETCH_BAD_ARGUMENT;
	}
	try {
		signalsmith::stretch::SignalsmithStretch<float> stretch(kRandomSeed);
		stretch.configure(channels, blockSamples, intervalSamples);
		stretch.setTransposeSemitones(transposeSemitones);
		if (formantCorrection != 0) stretch.setFormantSemitones(0, true);
		return stretch.exact(input, inputFrames, output, outputFrames) ? MIXR_STRETCH_OK : MIXR_STRETCH_TOO_SHORT;
	} catch (...) {
		// A C++ exception must not unwind into Swift.
		return MIXR_STRETCH_FAILED;
	}
}

extern "C" int32_t mixr_signalsmith_stretch_version(void) {
	using Stretch = signalsmith::stretch::SignalsmithStretch<float>;
	return static_cast<int32_t>(Stretch::version[0] * 10000 + Stretch::version[1] * 100 + Stretch::version[2]);
}
