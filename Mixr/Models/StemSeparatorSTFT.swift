import Accelerate
import Foundation

// MARK: - Stem Separation: STFT
//
// The transform pair Spleeter's predict graph builds with
// `tf.signal.stft` / `tf.signal.inverse_stft`
// (`spleeter/model/__init__.py`, `_build_stft_feature` and `_inverse_stft`):
//
//   forward   frame of 4096 samples × periodic Hann window → 4096-point real
//             FFT → 2049 bins, unscaled (X[k] = Σ w[n]·x[n]·e^(−2πikn/N))
//   inverse   inverse real FFT (1/N) → the same Hann window again → 2/3
//             (four overlapping squared Hann windows at a hop of N/4 sum to
//             3/2, `WINDOW_COMPENSATION_FACTOR`)
//
// Framing, padding, overlap-add and cropping live in
// `StemSeparationPipeline`; this type transforms single frames with vDSP.

nonisolated final class StemSeparatorSTFT {

    static let frameLength = StemSeparatorModel.frameLength
    static let spectrumBins = StemSeparatorModel.spectrumBins

    /// `tf.signal.hann_window(4096, periodic=True)`.
    let analysisWindow: [Float]
    /// The analysis window times the inverse FFT's 1/N and the 2/3 gain.
    let synthesisWindow: [Float]

    private let halfLength = StemSeparatorModel.frameLength / 2
    private let log2Length: vDSP_Length
    private let setup: FFTSetup
    private var windowed: [Float]
    private var packedReal: [Float]
    private var packedImaginary: [Float]

    nonisolated init() {
        let n = Self.frameLength
        log2Length = vDSP_Length(n.trailingZeroBitCount)
        precondition(1 << Int(log2Length) == n, "frame length must be a power of two")
        guard let created = vDSP_create_fftsetup(log2Length, FFTRadix(kFFTRadix2)) else {
            fatalError("vDSP_create_fftsetup failed")
        }
        setup = created
        var analysis = [Float](repeating: 0, count: n)
        var synthesis = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let w = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(n))
            analysis[i] = Float(w)
            // vDSP's inverse real FFT returns N·x for a true spectrum.
            synthesis[i] = Float(Double(analysis[i]) * StemSeparatorModel.windowCompensation / Double(n))
        }
        analysisWindow = analysis
        synthesisWindow = synthesis
        windowed = [Float](repeating: 0, count: n)
        packedReal = [Float](repeating: 0, count: n / 2)
        packedImaginary = [Float](repeating: 0, count: n / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    /// Windows one frame and writes its `spectrumBins` real and imaginary parts.
    nonisolated func forward(
        frame: UnsafePointer<Float>,
        real: UnsafeMutablePointer<Float>,
        imaginary: UnsafeMutablePointer<Float>
    ) {
        let n = Self.frameLength
        let half = halfLength
        vDSP_vmul(frame, 1, analysisWindow, 1, &windowed, 1, vDSP_Length(n))
        packedReal.withUnsafeMutableBufferPointer { re in
            packedImaginary.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                windowed.withUnsafeBufferPointer { samples in
                    samples.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2Length, FFTDirection(kFFTDirection_Forward))
                // vDSP packs the real forward transform as 2·X[k], with the
                // (real) Nyquist bin in imagp[0].
                var scale: Float = 0.5
                vDSP_vsmul(re.baseAddress!, 1, &scale, real, 1, vDSP_Length(half))
                vDSP_vsmul(im.baseAddress!, 1, &scale, imaginary, 1, vDSP_Length(half))
                real[half] = imaginary[0]
                imaginary[0] = 0
                imaginary[half] = 0
            }
        }
    }

    /// Inverse of `forward` for one frame of a (masked) spectrum, already
    /// windowed and scaled: overlap-adding the frames at a hop of 1024
    /// reconstructs the signal.
    nonisolated func inverse(
        real: UnsafePointer<Float>,
        imaginary: UnsafePointer<Float>,
        frame: UnsafeMutablePointer<Float>
    ) {
        let n = Self.frameLength
        let half = halfLength
        packedReal.withUnsafeMutableBufferPointer { re in
            packedImaginary.withUnsafeMutableBufferPointer { im in
                re.baseAddress!.update(from: real, count: half)
                im.baseAddress!.update(from: imaginary, count: half)
                im[0] = real[half]
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, log2Length, FFTDirection(kFFTDirection_Inverse))
                frame.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                    vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half))
                }
            }
        }
        vDSP_vmul(frame, 1, synthesisWindow, 1, frame, 1, vDSP_Length(n))
    }
}
