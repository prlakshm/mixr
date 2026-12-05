import Accelerate
import Foundation

/// Signal processing in front of the beat network: any-rate PCM to mono 22050 Hz, then the log-mel
/// spectrogram exactly as beat_this computes it (torchaudio MelSpectrogram, n_fft 1024, hop 441,
/// 128 slaney mels 30-11000 Hz, magnitude, STFT scaled by 1/sqrt(n_fft), log1p(1000 x)).
nonisolated enum BeatTrackerDSP {
    static let targetRate = 22_050.0
    static let fftSize = 1024
    static let hop = 441
    static let melCount = 128
    static let binCount = fftSize / 2 + 1

    // MARK: Mono mix

    static func mixToMono(_ channels: [[Float]]) -> [Float] {
        guard var mono = channels.first else { return [] }
        let n = channels.map(\.count).min() ?? 0
        if mono.count != n { mono = Array(mono.prefix(n)) }
        if channels.count == 1 { return mono }
        for c in channels.dropFirst() {
            c.withUnsafeBufferPointer { src in vDSP_vadd(mono, 1, src.baseAddress!, 1, &mono, 1, vDSP_Length(n)) }
        }
        var scale = 1 / Float(channels.count)
        vDSP_vsmul(mono, 1, &scale, &mono, 1, vDSP_Length(n))
        return mono
    }

    // MARK: Resampler (windowed-sinc, Kaiser, polyphase table)

    private static func besselI0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0, k = 1.0
        while term > 1e-14 * sum {
            term *= (x / (2 * k)) * (x / (2 * k))
            sum += term
            k += 1
        }
        return sum
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }

    /// Band-limited resampling after soxr's HQ design: a Kaiser-windowed sinc low-pass with 126.4 dB stop-band
    /// attenuation (beta 12.97), pass band to 0.9136 and stop band from 1.0 of f = min(input rate, output rate) / 2,
    /// so the -6 dB cutoff is 0.9568 f. The length follows the Kaiser formula for a prototype designed at
    /// input rate x up (383 taps for 44.1 -> 22.05 kHz, about 416 per output sample for 48 kHz), linear phase
    /// with the delay removed, unity pass-band gain, silence beyond the ends.
    static func resample(_ x: [Float], from inRate: Double, to outRate: Double = targetRate) -> [Float] {
        if x.isEmpty || inRate == outRate { return x }
        let ratio = outRate / inRate
        let g = gcd(Int(inRate.rounded()), Int(outRate.rounded()))
        let up = Int(outRate.rounded()) / g
        let phases = up <= 1024 ? up : 1024
        let attenuation = 126.4, beta = 0.1102 * (attenuation - 8.7)
        let f = min(inRate, outRate) / 2
        let cutoff = 0.9568 * f / inRate                       // cycles per input sample
        let width = 0.0864 * f
        let designTaps = Int(((attenuation - 7.95) / (2.285 * 2 * Double.pi * width / (inRate * Double(up))) + 1).rounded(.up)) | 1
        let halfWidth = Double(designTaps - 1) / 2 / Double(up)   // in input samples
        let taps = Int(halfWidth.rounded(.up)) + 1
        let length = 2 * taps
        let norm = besselI0(beta)
        var table = [Float](repeating: 0, count: phases * length)
        for p in 0..<phases {
            let frac = Double(p) / Double(phases)
            var row = [Double](repeating: 0, count: length)
            var total = 0.0
            for k in 0..<length {
                let tau = frac + Double(taps - 1 - k)
                let u = tau / halfWidth
                if abs(u) >= 1 { continue }
                let arg = 2 * Double.pi * cutoff * tau
                let sinc = abs(arg) < 1e-12 ? 1.0 : sin(arg) / arg
                row[k] = 2 * cutoff * sinc * besselI0(beta * (1 - u * u).squareRoot()) / norm
                total += row[k]
            }
            for k in 0..<length { table[p * length + k] = Float(row[k] / total) }
        }
        let outCount = Int((Double(x.count) * ratio).rounded(.down))
        let pad = 2 * taps + 4
        var padded = [Float](repeating: 0, count: x.count + 2 * pad)
        padded.replaceSubrange(pad..<pad + x.count, with: x)
        var out = [Float](repeating: 0, count: outCount)
        let block = 32_768
        let blocks = (outCount + block - 1) / block
        out.withUnsafeMutableBufferPointer { outBuffer in
            let outBase = outBuffer.baseAddress!
            padded.withUnsafeBufferPointer { src in
                table.withUnsafeBufferPointer { tab in
                    DispatchQueue.concurrentPerform(iterations: blocks) { b in
                        for j in (b * block)..<min(outCount, (b + 1) * block) {
                            let pos = Double(j) / ratio
                            var i0 = Int(pos.rounded(.down))
                            var phase = Int(((pos - Double(i0)) * Double(phases)).rounded())
                            if phase >= phases { phase = 0; i0 += 1 }
                            // input index i0 - taps + 1 + k lives at padded[pad + that]
                            let start = pad + i0 - taps + 1
                            var acc: Float = 0
                            vDSP_dotpr(src.baseAddress! + start, 1, tab.baseAddress! + phase * length, 1, &acc, vDSP_Length(length))
                            outBase[j] = acc
                        }
                    }
                }
            }
        }
        return out
    }

    // MARK: Mel filter bank (torchaudio melscale_fbanks, slaney scale, no area norm)

    private static func hzToMel(_ f: Double) -> Double {
        let fSp = 200.0 / 3, minLogHz = 1000.0, minLogMel = minLogHz / fSp, logStep = log(6.4) / 27
        return f >= minLogHz ? minLogMel + log(f / minLogHz) / logStep : f / fSp
    }

    private static func melToHz(_ m: Double) -> Double {
        let fSp = 200.0 / 3, minLogHz = 1000.0, minLogMel = minLogHz / fSp, logStep = log(6.4) / 27
        return m >= minLogMel ? minLogHz * exp(logStep * (m - minLogMel)) : fSp * m
    }

    /// binCount x melCount, row-major.
    static let filterBank: [Float] = {
        let fMin = 30.0, fMax = 11_000.0
        let mMin = hzToMel(fMin), mMax = hzToMel(fMax)
        let points = (0..<(melCount + 2)).map { melToHz(mMin + (mMax - mMin) * Double($0) / Double(melCount + 1)) }
        var fb = [Float](repeating: 0, count: binCount * melCount)
        for bin in 0..<binCount {
            let f = Double(bin) * (targetRate / 2) / Double(binCount - 1)
            for m in 0..<melCount {
                let down = -(points[m] - f) / (points[m + 1] - points[m])
                let up = (points[m + 2] - f) / (points[m + 2] - points[m + 1])
                fb[bin * melCount + m] = Float(max(0, min(down, up)))
            }
        }
        return fb
    }()

    static let window: [Float] = (0..<fftSize).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(fftSize))) }

    // MARK: Log-mel

    /// Frames x 128, row-major, for a mono signal at 22050 Hz (centred frames, reflect padding).
    static func logMel(_ x: [Float]) -> (values: [Float], frames: Int) {
        let n = x.count
        guard n > 1 else { return ([], 0) }
        let frames = 1 + n / hop
        let half = fftSize / 2
        func sample(_ i: Int) -> Float {
            var j = i
            let period = 2 * (n - 1)
            j = ((j % period) + period) % period
            if j >= n { j = period - j }
            return x[j]
        }
        guard let setup = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2)) else { return ([], 0) }
        defer { vDSP_destroy_fftsetup(setup) }
        var magnitudes = [Float](repeating: 0, count: frames * binCount)
        let block = 64
        let blocks = (frames + block - 1) / block
        let scale = Float(0.5 / Double(fftSize).squareRoot())
        magnitudes.withUnsafeMutableBufferPointer { mag in
            let magBase = mag.baseAddress!
            DispatchQueue.concurrentPerform(iterations: blocks) { b in
                var frame = [Float](repeating: 0, count: fftSize)
                var re = [Float](repeating: 0, count: half)
                var im = [Float](repeating: 0, count: half)
                for t in (b * block)..<min(frames, (b + 1) * block) {
                    let first = t * hop - half
                    if first >= 0 && first + fftSize <= n {
                        x.withUnsafeBufferPointer { src in vDSP_vmul(src.baseAddress! + first, 1, window, 1, &frame, 1, vDSP_Length(fftSize)) }
                    } else {
                        for i in 0..<fftSize { frame[i] = sample(first + i) * window[i] }
                    }
                    re.withUnsafeMutableBufferPointer { rp in
                        im.withUnsafeMutableBufferPointer { ip in
                            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                            frame.withUnsafeBufferPointer { fp in
                                fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                                    vDSP_ctoz(c, 2, &split, 1, vDSP_Length(half))
                                }
                            }
                            vDSP_fft_zrip(setup, &split, 1, 10, FFTDirection(kFFTDirection_Forward))
                            let row = magBase + t * binCount
                            row[0] = abs(rp[0]) * scale
                            row[half] = abs(ip[0]) * scale
                            for k in 1..<half { row[k] = (rp[k] * rp[k] + ip[k] * ip[k]).squareRoot() * scale }
                        }
                    }
                }
            }
        }
        var mel = [Float](repeating: 0, count: frames * melCount)
        vDSP_mmul(magnitudes, 1, filterBank, 1, &mel, 1, vDSP_Length(frames), vDSP_Length(melCount), vDSP_Length(binCount))
        var thousand: Float = 1000
        vDSP_vsmul(mel, 1, &thousand, &mel, 1, vDSP_Length(mel.count))
        var count = Int32(mel.count)
        vvlog1pf(&mel, mel, &count)
        return (mel, frames)
    }
}
