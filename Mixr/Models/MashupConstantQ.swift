import Accelerate
import Foundation

/// Constant-Q magnitude and 12-bin chroma at 11025 Hz, mirroring these librosa 0.11 calls:
///
///     C = np.abs(librosa.cqt(x, sr=11025, hop_length=hop, fmin=librosa.note_to_hz("C1"),
///                            n_bins=252, bins_per_octave=36, tuning=0.0))
///     librosa.feature.chroma_cqt(C=C, sr=11025, hop_length=hop, bins_per_octave=36, n_octaves=7)
///
/// The structure follows librosa.core.constantq (vqt with gamma 0): the filters of the top octave are designed
/// for the signal at its own rate, the signal is halved with a soxr-HQ-style resampler between octaves, each
/// octave is a rectangular-window STFT at hop / 2^octave projected on a sparsified frequency-domain wavelet
/// basis, and the result is scaled by 1 / sqrt(filter length). At 11025 Hz with a hop that is a multiple of 128
/// there is no early downsampling (the highest filter reaches 4.4 kHz of a 5.5 kHz Nyquist).
nonisolated enum MashupConstantQ {
    static let sampleRate = 11_025.0
    static let binsPerOctave = 36
    static let octaves = 7
    static let binCount = 252

    /// Frames x 252 row-major magnitudes (bin 0 is C1).
    struct Magnitude {
        var values: [Float]
        var frames: Int
    }

    // MARK: Design (Double precision, as librosa)

    /// note_to_hz("C1")
    static let fMin: Double = 440.0 * pow(2.0, (24.0 - 69.0) / 12.0)

    static let frequencies: [Double] = (0..<binCount).map { fMin * pow(2.0, Double($0) / Double(binsPerOctave)) }

    /// filters._relative_bandwidth over the whole frequency array (centred differences in log2 frequency).
    static let relativeBandwidth: [Double] = {
        let f = frequencies, n = f.count
        let logf = f.map { log2($0) }
        var bpo = [Double](repeating: 0, count: n)
        bpo[0] = 1 / (logf[1] - logf[0])
        bpo[n - 1] = 1 / (logf[n - 1] - logf[n - 2])
        for i in 1..<(n - 1) { bpo[i] = 2 / (logf[i + 1] - logf[i - 1]) }
        return bpo.map { (pow(2.0, 2 / $0) - 1) / (pow(2.0, 2 / $0) + 1) }
    }()

    /// Filter lengths at the original rate (used for the final 1 / sqrt(length) scale).
    static let lengths: [Double] = (0..<binCount).map { (1 / relativeBandwidth[$0]) * sampleRate / frequencies[$0] }

    /// Frequency-domain basis for one octave, laid out for one matrix product per part: with the frame's spectrum
    /// written as [re | im] (2 x (nFFT/2+1) values), [re | im] x `real` gives the real part of the projection and
    /// [re | im] x `imaginary` the imaginary part. Each is (2 x (nFFT/2+1)) x 36, row-major.
    struct Basis {
        var nFFT: Int
        var real: [Float]
        var imaginary: [Float]
    }

    /// __vqt_filter_fft for octave `octave` (0 = the top), including the sqrt(sr / my_sr) re-scale and a factor
    /// 0.5 that undoes vDSP's doubled real-FFT output.
    static let bases: [Basis] = (0..<octaves).map { makeBasis(octave: $0) }

    private static func makeBasis(octave: Int) -> Basis {
        let lo = binCount - binsPerOctave * (octave + 1)
        let mySr = sampleRate / pow(2.0, Double(octave))
        let freqs = Array(frequencies[lo..<(lo + binsPerOctave)])
        let alpha = Array(relativeBandwidth[lo..<(lo + binsPerOctave)])
        let ilens = (0..<binsPerOctave).map { (1 / alpha[$0]) * mySr / freqs[$0] }
        let maxLength = ilens.max()!
        let size = Int(pow(2.0, (log2(maxLength)).rounded(.up)))
        var rows = [[(Double, Double)]](repeating: [], count: binsPerOctave)
        var spectrum = [[(Double, Double)]](repeating: [], count: binsPerOctave)
        let half = size / 2 + 1
        // Twiddles for a direct DFT of `size` points.
        let cosT = (0..<size).map { cos(2 * Double.pi * Double($0) / Double(size)) }
        let sinT = (0..<size).map { sin(2 * Double.pi * Double($0) / Double(size)) }
        for k in 0..<binsPerOctave {
            let ilen = ilens[k]
            let start = Int((-ilen / 2).rounded(.down)), stop = Int((ilen / 2).rounded(.down))
            let n = stop - start
            var sig = [(Double, Double)](repeating: (0, 0), count: n)
            var total = 0.0
            for j in 0..<n {
                let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(j) / Double(n))
                let phase = Double(start + j) * 2 * Double.pi * freqs[k] / mySr
                sig[j] = (w * cos(phase), w * sin(phase))
                total += w
            }
            let lpad = (size - n) / 2
            var padded = [(Double, Double)](repeating: (0, 0), count: size)
            let scale = ilen / Double(size) / total
            for j in 0..<n { padded[lpad + j] = (sig[j].0 * scale, sig[j].1 * scale) }
            rows[k] = padded
            var spec = [(Double, Double)](repeating: (0, 0), count: half)
            for f in 0..<half {
                var re = 0.0, im = 0.0
                for j in 0..<size {
                    let idx = (f * j) % size
                    let c = cosT[idx], s = -sinT[idx]
                    re += padded[j].0 * c - padded[j].1 * s
                    im += padded[j].0 * s + padded[j].1 * c
                }
                spec[f] = (re, im)
            }
            // sparsify_rows(quantile=0.01): drop the smallest entries holding the lowest 1% of the L1 mass.
            let mags = spec.map { ($0.0 * $0.0 + $0.1 * $0.1).squareRoot() }
            let norm = mags.reduce(0, +)
            let sorted = mags.sorted()
            var cumulative = 0.0
            var thresholdIndex = 0
            for (j, m) in sorted.enumerated() {
                cumulative += m / norm
                if !(cumulative < 0.01) { thresholdIndex = j; break }
            }
            let threshold = sorted[thresholdIndex]
            for f in 0..<half where mags[f] < threshold { spec[f] = (0, 0) }
            spectrum[k] = spec
        }
        let gain = Float(0.5 * pow(2.0, Double(octave) / 2))          // sqrt(sr / my_sr), and vDSP's factor 2
        var re = [Float](repeating: 0, count: half * binsPerOctave)
        var im = re
        for k in 0..<binsPerOctave {
            for f in 0..<half {
                re[f * binsPerOctave + k] = Float(spectrum[k][f].0) * gain
                im[f * binsPerOctave + k] = Float(spectrum[k][f].1) * gain
            }
        }
        // (re + i im)(Bre + i Bim) = (re Bre - im Bim) + i (re Bim + im Bre)
        return Basis(nFFT: size, real: re + im.map { -$0 }, imaginary: im + re)
    }

    // MARK: Resampling

    /// librosa.resample(y, orig_sr=2, target_sr=1, res_type="soxr_hq", scale=True): ceil(n / 2) samples, times sqrt(2).
    static func halve(_ x: [Float]) -> [Float] {
        var y = x
        if y.count % 2 == 1 { y.append(0) }
        var out = BeatTrackerDSP.resample(y, from: 2, to: 1)
        var gain = Float(2).squareRoot()
        vDSP_vsmul(out, 1, &gain, &out, 1, vDSP_Length(out.count))
        return out
    }

    /// librosa.resample(y, orig_sr=44100, target_sr=11025) (soxr_hq): ceil(n / 4) samples.
    static func to11025(_ x: [Float]) -> [Float] {
        var y = x
        let pad = (4 - y.count % 4) % 4
        if pad > 0 { y.append(contentsOf: [Float](repeating: 0, count: pad)) }
        return BeatTrackerDSP.resample(y, from: 44_100, to: sampleRate)
    }

    // MARK: Transform

    /// |cqt| of a signal at 11025 Hz: frames x 252.
    static func magnitude(_ signal: [Float], hop: Int) -> Magnitude {
        precondition(hop % (1 << (octaves - 1)) == 0, "hop must survive six halvings")
        var results: [(values: [Float], frames: Int)] = []
        var y = signal
        var myHop = hop
        for octave in 0..<octaves {
            results.append(octaveResponse(y, hop: myHop, basis: bases[octave]))
            if octave < octaves - 1 {
                myHop /= 2
                y = halve(y)
            }
        }
        let frames = results.map(\.frames).min() ?? 0
        var values = [Float](repeating: 0, count: frames * binCount)
        for (octave, r) in results.enumerated() {
            let lo = binCount - binsPerOctave * (octave + 1)
            for t in 0..<frames {
                for b in 0..<binsPerOctave {
                    values[t * binCount + lo + b] = r.values[t * binsPerOctave + b] / Float(lengths[lo + b].squareRoot())
                }
            }
        }
        return Magnitude(values: values, frames: frames)
    }

    /// __cqt_response: rectangular-window STFT (centre, zero padding) projected on the basis, magnitude only.
    private static func octaveResponse(_ y: [Float], hop: Int, basis: Basis) -> (values: [Float], frames: Int) {
        let n = y.count
        let frames = 1 + n / hop
        let size = basis.nFFT, half = size / 2 + 1
        let log2n = vDSP_Length(log2(Double(size)).rounded())
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return ([], 0) }
        defer { vDSP_destroy_fftsetup(setup) }
        var out = [Float](repeating: 0, count: frames * binsPerOctave)
        let block = 128
        let blocks = (frames + block - 1) / block
        out.withUnsafeMutableBufferPointer { outBuffer in
            let outBase = outBuffer.baseAddress!
            y.withUnsafeBufferPointer { src in
                basis.real.withUnsafeBufferPointer { bReal in
                    basis.imaginary.withUnsafeBufferPointer { bImag in
                        DispatchQueue.concurrentPerform(iterations: blocks) { b in
                            let first = b * block
                            let count = min(frames, first + block) - first
                            var frame = [Float](repeating: 0, count: size)
                            var re = [Float](repeating: 0, count: size / 2)
                            var im = [Float](repeating: 0, count: size / 2)
                            var spectra = [Float](repeating: 0, count: count * 2 * half)     // per frame: [re | im]
                            for f in 0..<count {
                                let begin = (first + f) * hop - size / 2
                                if begin >= 0 && begin + size <= n {
                                    for i in 0..<size { frame[i] = src[begin + i] }
                                } else {
                                    for i in 0..<size {
                                        let j = begin + i
                                        frame[i] = (j >= 0 && j < n) ? src[j] : 0
                                    }
                                }
                                re.withUnsafeMutableBufferPointer { rp in
                                    im.withUnsafeMutableBufferPointer { ip in
                                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                                        frame.withUnsafeBufferPointer { fp in
                                            fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) { c in
                                                vDSP_ctoz(c, 2, &split, 1, vDSP_Length(size / 2))
                                            }
                                        }
                                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                                    }
                                }
                                let row = f * 2 * half
                                spectra[row] = re[0]
                                spectra[row + size / 2] = im[0]                       // the Nyquist bin is packed into im[0]
                                for k in 1..<(size / 2) { spectra[row + k] = re[k]; spectra[row + half + k] = im[k] }
                            }
                            var outRe = [Float](repeating: 0, count: count * binsPerOctave)
                            var outIm = outRe
                            vDSP_mmul(spectra, 1, bReal.baseAddress!, 1, &outRe, 1, vDSP_Length(count), vDSP_Length(binsPerOctave), vDSP_Length(2 * half))
                            vDSP_mmul(spectra, 1, bImag.baseAddress!, 1, &outIm, 1, vDSP_Length(count), vDSP_Length(binsPerOctave), vDSP_Length(2 * half))
                            for i in 0..<(count * binsPerOctave) {
                                outBase[first * binsPerOctave + i] = (outRe[i] * outRe[i] + outIm[i] * outIm[i]).squareRoot()
                            }
                        }
                    }
                }
            }
        }
        return (out, frames)
    }

    // MARK: Chroma

    /// chroma_cqt(C=C, bins_per_octave=36, n_octaves=7): each of 12 chroma sums three constant-Q bins centred on it
    /// (bin j belongs to chroma ((j mod 36) + 1) mod 36 / 3, from cq_to_chroma's roll), over every octave; then each
    /// frame is divided by its maximum. Frames x 12, row-major.
    static func chroma(_ cqt: Magnitude) -> [Float] {
        var out = [Float](repeating: 0, count: cqt.frames * 12)
        let map = (0..<binCount).map { (($0 % binsPerOctave) + 1) % binsPerOctave / 3 }
        let tiny = Float.leastNormalMagnitude
        for t in 0..<cqt.frames {
            var row = [Float](repeating: 0, count: 12)
            for j in 0..<binCount { row[map[j]] += cqt.values[t * binCount + j] }
            let m = row.max() ?? 0
            if m >= tiny { for c in 0..<12 { row[c] /= m } }
            for c in 0..<12 { out[t * 12 + c] = row[c] }
        }
        return out
    }
}
