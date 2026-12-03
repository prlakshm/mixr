// Test-only reference tool: the Python prototype's stretcher CLI (portfolio-engine/work/ss-cli/ss_stretch.cpp),
// kept here so the stretcher harness can check the app's Swift API against it on the same input.
// Not part of the app target. Built by Scripts/run_auto_remix_tests.sh stretch against the vendored headers:
//
//   clang++ -std=c++17 -O2 -DSIGNALSMITH_USE_ACCELERATE -I Mixr/ThirdParty/Signalsmith \
//       DevTests/Support/ss_stretch_reference.cpp -framework Accelerate -o ss_stretch_reference
//
// Offline time-stretch + pitch-shift with Signalsmith Stretch (MIT). Raw planar float32 in and out.
// usage: ss_stretch_reference in.raw out.raw channels sampleRate inSamples outSamples semitones [blockMs intervalMs [keepFormants]]
// Exit status 5 means the input was too short for the stretcher (the Python shim then resamples instead).
//
// It differs from the app's shim on purpose, to make the comparison mean something: the stretcher is
// default-constructed (random seed from the system), audio moves through std::vector and files, and the
// window is converted from milliseconds here.
#include "signalsmith-stretch/signalsmith-stretch.h"
#include <cstdio>
#include <cstdlib>
#include <vector>
int main(int argc, char **argv) {
	if (argc < 8) { std::fprintf(stderr, "usage\n"); return 2; }
	int ch = std::atoi(argv[3]); double sr = std::atof(argv[4]);
	int nIn = std::atoi(argv[5]), nOut = std::atoi(argv[6]); double semis = std::atof(argv[7]);
	std::vector<std::vector<float>> in(ch, std::vector<float>(nIn)), out(ch, std::vector<float>(nOut));
	FILE *f = std::fopen(argv[1], "rb"); if (!f) return 3;
	for (auto &c : in) if (std::fread(c.data(), sizeof(float), nIn, f) != (size_t)nIn) return 4;
	std::fclose(f);
	signalsmith::stretch::SignalsmithStretch<float> stretch;
	// Optional: block and interval in milliseconds (the default preset is 120 / 30).
	double blockMs = argc > 8 ? std::atof(argv[8]) : 0, intervalMs = argc > 9 ? std::atof(argv[9]) : 0;
	if (blockMs > 0 && intervalMs > 0) stretch.configure(ch, int(sr * blockMs * 0.001), int(sr * intervalMs * 0.001));
	else stretch.presetDefault(ch, sr);
	stretch.setTransposeSemitones(semis);
	// Optional 10th argument: 1 keeps the vocal character (formants) in place while the pitch moves.
	if (argc > 10 && std::atoi(argv[10]) == 1) stretch.setFormantSemitones(0, true);
	if (!stretch.exact(in, nIn, out, nOut)) return 5;
	f = std::fopen(argv[2], "wb"); if (!f) return 6;
	for (auto &c : out) std::fwrite(c.data(), sizeof(float), nOut, f);
	std::fclose(f);
	return 0;
}
