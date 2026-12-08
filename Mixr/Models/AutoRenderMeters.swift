import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

// MARK: - Rendered-PCM meters for the Auto quality gate
//
// Swift ports of the listening-round critics in the Python prototype
// (portfolio-engine: gate_metrics.py, work/gate_rounds.py,
// work/round9/mash_critic.py). Each meter reproduces the Python numerics
// (same windows, same filters, same gates) so the app and the prototype
// agree on the same PCM; Scripts/render_gate_parity.py is the oracle and
// DevTests/AutoRenderQualityGateTests.swift asserts Swift == Python.
//
// Pure functions over [Float] channel arrays; deterministic; no state.
// Accelerate is used for the true-peak FIR when available, with an
// identical scalar fallback.
nonisolated enum AutoRenderMeters {

    // MARK: Small helpers

    /// 20·log10(rms + 1e-9) over consecutive whole blocks of `block`
    /// samples (a trailing partial block is dropped), as the Python
    /// `vdb` / `db` helpers do.
    static func blockDB(_ x: [Float], block: Int) -> [Double] {
        guard block > 0 else { return [] }
        let count = x.count / block
        var out = [Double](repeating: 0, count: count)
        x.withUnsafeBufferPointer { p in
            for b in 0..<count {
                var sum = 0.0
                let base = b * block
                for i in base..<(base + block) {
                    let v = Double(p[i])
                    sum += v * v
                }
                out[b] = 20 * log10((sum / Double(block)).squareRoot() + 1e-9)
            }
        }
        return out
    }

    /// Same as `blockDB` over a Double signal.
    static func blockDB(_ x: [Double], block: Int) -> [Double] {
        guard block > 0 else { return [] }
        let count = x.count / block
        var out = [Double](repeating: 0, count: count)
        for b in 0..<count {
            var sum = 0.0
            let base = b * block
            for i in base..<(base + block) { sum += x[i] * x[i] }
            out[b] = 20 * log10((sum / Double(block)).squareRoot() + 1e-9)
        }
        return out
    }

    /// Channel mean, (L + R) / 2 for stereo, in Double (numpy `x.mean(1)`).
    static func monoMean(_ channels: [[Float]]) -> [Double] {
        guard let first = channels.first else { return [] }
        let n = channels.map(\.count).min() ?? 0
        if channels.count == 1 { return first.prefix(n).map(Double.init) }
        var out = [Double](repeating: 0, count: n)
        for ch in channels {
            ch.withUnsafeBufferPointer { p in
                for i in 0..<n { out[i] += Double(p[i]) }
            }
        }
        let c = Double(channels.count)
        for i in 0..<n { out[i] /= c }
        return out
    }

    /// numpy `percentile(..., method="linear")`.
    static func percentile(_ values: [Double], _ q: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        let pos = Double(s.count - 1) * q / 100
        let lo = Int(pos.rounded(.down))
        let hi = min(lo + 1, s.count - 1)
        let t = pos - Double(lo)
        return s[lo] + (s[hi] - s[lo]) * t
    }

    /// numpy `median` (mean of the two middle values for even counts).
    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
    }

    // MARK: Biquads (direct form II transposed, like scipy lfilter/sosfilt)

    nonisolated struct Biquad: Sendable {
        var b0, b1, b2, a1, a2: Double

        func apply(_ x: [Double]) -> [Double] {
            var y = [Double](repeating: 0, count: x.count)
            var z0 = 0.0, z1 = 0.0
            for i in 0..<x.count {
                let v = x[i]
                let out = b0 * v + z0
                z0 = b1 * v - a1 * out + z1
                z1 = b2 * v - a2 * out
                y[i] = out
            }
            return y
        }
    }

    // MARK: Loudness — ITU-R BS.1770-4 (pyloudnorm port)

    /// K-weighting exactly as pyloudnorm's default Meter builds it
    /// ("K-weighting": RBJ-cookbook high shelf G=+4 dB, Q=1/√2, fc=1500 Hz,
    /// then high pass Q=0.5, fc=38 Hz). The Python gate was tuned with this
    /// filter, so the app uses it too. (The spec-exact "DeMan" coefficients
    /// live in SongSignalAnalyzer.kWeightedCurveDB; the two differ by a few
    /// hundredths of a dB on program material.)
    static func kWeightingStages(sampleRate fs: Double) -> [Biquad] {
        func shelf() -> Biquad {
            let g = 4.0, q = 1 / 2.0.squareRoot(), fc = 1500.0
            let a = pow(10, g / 40), w0 = 2 * Double.pi * (fc / fs), alpha = sin(w0) / (2 * q)
            let c = cos(w0), sa = a.squareRoot()
            let b0 = a * ((a + 1) + (a - 1) * c + 2 * sa * alpha)
            let b1 = -2 * a * ((a - 1) + (a + 1) * c)
            let b2 = a * ((a + 1) + (a - 1) * c - 2 * sa * alpha)
            let a0 = (a + 1) - (a - 1) * c + 2 * sa * alpha
            let a1 = 2 * ((a - 1) - (a + 1) * c)
            let a2 = (a + 1) - (a - 1) * c - 2 * sa * alpha
            return Biquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
        }
        func highPass() -> Biquad {
            let q = 0.5, fc = 38.0
            let w0 = 2 * Double.pi * (fc / fs), alpha = sin(w0) / (2 * q), c = cos(w0)
            let a0 = 1 + alpha
            return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0,
                          a1: -2 * c / a0, a2: (1 - alpha) / a0)
        }
        return [shelf(), highPass()]
    }

    /// Integrated loudness (LUFS) of `channels[*][range]`, BS.1770-4 gating
    /// (400 ms blocks, 75 % overlap, −70 LUFS absolute and −10 LU relative
    /// gates), filters starting from rest at `range.lowerBound` — the same
    /// as `pyloudnorm.Meter(rate).integrated_loudness(x[range])`.
    /// Returns −∞ for silence and nil when the range is shorter than one
    /// block (pyloudnorm raises there).
    static func integratedLoudness(
        channels: [[Float]],
        sampleRate fs: Double,
        range: Range<Int>? = nil
    ) -> Double? {
        let total = channels.map(\.count).min() ?? 0
        let r = range ?? 0..<total
        let lo = max(0, r.lowerBound), hi = min(total, r.upperBound)
        return integratedLoudness(channelCount: channels.count, frames: hi - lo, sampleRate: fs) { c, span, out in
            channels[c].withUnsafeBufferPointer { p in
                for i in 0..<span.count { out[i] = p[lo + span.lowerBound + i] }
            }
        }
    }

    /// The same measurement over samples that are produced on demand: `fill(channel, span, out)` writes the
    /// channel's samples `span` (a window of at most `loudnessChunk` frames) to `out`. Nothing the length of the
    /// signal is allocated: each channel runs through both K-weighting stages one sample at a time (the stages
    /// are independent recursions, so interleaving them gives the same numbers as running them one after the
    /// other) and only the running sum of squares is kept at the block edges.
    static let loudnessChunk = 1 << 14

    static func integratedLoudness(
        channelCount: Int,
        frames n: Int,
        sampleRate fs: Double,
        fill: (_ channel: Int, _ span: Range<Int>, _ out: UnsafeMutablePointer<Float>) -> Void
    ) -> Double? {
        let blockSize = 0.400, step = 1.0 - 0.75
        guard n > 0, Double(n) >= blockSize * fs else { return nil }
        let stages = kWeightingStages(sampleRate: fs)

        let T = Double(n) / fs
        let numBlocks = Int(((T - blockSize) / (blockSize * step)).rounded(.toNearestOrEven)) + 1
        let scale = 1.0 / (blockSize * fs)
        // Block j covers prefix[a[j]] ... prefix[b[j]] of the running sum of squares (a and b only grow).
        var a = [Int](repeating: 0, count: numBlocks), b = [Int](repeating: 0, count: numBlocks)
        for j in 0..<numBlocks {
            let l = Int(blockSize * (Double(j) * step) * fs)
            let u = Int(blockSize * (Double(j) * step + 1) * fs)
            a[j] = min(max(l, 0), n); b[j] = min(max(u, 0), n)
        }
        var z = [[Double]](repeating: [Double](repeating: 0, count: numBlocks), count: channelCount)
        var chunk = [Float](repeating: 0, count: loudnessChunk)
        for c in 0..<channelCount {
            var s0 = [Double](repeating: 0, count: stages.count), s1 = [Double](repeating: 0, count: stages.count)
            var prefixA = [Double](repeating: 0, count: numBlocks), prefixB = [Double](repeating: 0, count: numBlocks)
            var ca = 0, cb = 0
            var acc = 0.0
            var k = 0
            while k <= n {
                // prefix[k] is the sum of the first k squares.
                while ca < numBlocks, a[ca] == k { prefixA[ca] = acc; ca += 1 }
                while cb < numBlocks, b[cb] == k { prefixB[cb] = acc; cb += 1 }
                if k == n { break }
                // Samples k ..< end, up to the next block edge so the edges are read before their samples.
                let end = min(k + loudnessChunk, n)
                chunk.withUnsafeMutableBufferPointer { buf in
                    fill(c, k..<end, buf.baseAddress!)
                    var i = k
                    var next = ca < numBlocks ? a[ca] : n
                    if cb < numBlocks { next = min(next, b[cb]) }
                    while i < end {
                        // Run to the next edge that falls inside this chunk, then record it.
                        let stop = min(end, next > i ? next : i + 1)
                        for q in i..<stop {
                            var v = Double(buf[q - k])
                            for s in 0..<stages.count {
                                let st = stages[s]
                                let out = st.b0 * v + s0[s]
                                s0[s] = st.b1 * v - st.a1 * out + s1[s]
                                s1[s] = st.b2 * v - st.a2 * out
                                v = out
                            }
                            acc += v * v
                        }
                        i = stop
                        while ca < numBlocks, a[ca] == i { prefixA[ca] = acc; ca += 1 }
                        while cb < numBlocks, b[cb] == i { prefixB[cb] = acc; cb += 1 }
                        next = ca < numBlocks ? a[ca] : n
                        if cb < numBlocks { next = min(next, b[cb]) }
                    }
                }
                k = end
            }
            for j in 0..<numBlocks { z[c][j] = scale * (prefixB[j] - prefixA[j]) }
        }
        let blockLoudness = (0..<numBlocks).map { j -> Double in
            -0.691 + 10 * log10(z.reduce(0) { $0 + $1[j] })
        }
        func gatedPower(_ keep: (Double) -> Bool) -> Double? {
            let idx = blockLoudness.indices.filter { keep(blockLoudness[$0]) }
            guard !idx.isEmpty else { return nil }
            return z.reduce(0) { acc, zc in acc + idx.reduce(0) { $0 + zc[$1] } / Double(idx.count) }
        }
        guard let absPower = gatedPower({ $0 >= -70 }) else { return -.infinity }
        let relativeGate = -0.691 + 10 * log10(absPower) - 10
        guard let power = gatedPower({ $0 > relativeGate && $0 > -70 }) else { return -.infinity }
        return -0.691 + 10 * log10(power)
    }

    nonisolated struct LoudnessJump: Sendable {
        /// Integrated loudness of each consecutive window, LUFS.
        var windowLUFS: [Double]
        /// Start time of each window, seconds.
        var windowStarts: [Double]
        /// Largest |Δ| between adjacent windows, LU (0 with < 2 windows).
        var maxJumpLU: Double
        /// Start of the later window of the worst pair, seconds.
        var atSeconds: Double
    }

    /// Max adjacent loudness jump between consecutive non-overlapping
    /// `windowSeconds` windows, skipping the intro and outro the way
    /// work/gate_rounds.py does: windows start at `introSkip` and stop
    /// before `length − outroSkip − window`.
    static func maxAdjacentLoudnessJump(
        channels: [[Float]],
        sampleRate fs: Double,
        windowSeconds: Double = 3,
        introSkipSeconds: Double = 20,
        outroSkipSeconds: Double = 15
    ) -> LoudnessJump {
        let n = channels.map(\.count).min() ?? 0
        let w = Int((windowSeconds * fs).rounded())
        let start = Int((introSkipSeconds * fs).rounded())
        let stop = n - Int((outroSkipSeconds * fs).rounded()) - w
        var lufs: [Double] = [], starts: [Double] = []
        if w > 0 {
            var i = start
            while i < stop {
                lufs.append(integratedLoudness(channels: channels, sampleRate: fs, range: i..<(i + w)) ?? -.infinity)
                starts.append(Double(i) / fs)
                i += w
            }
        }
        var worst = 0.0, at = 0.0
        for k in 1..<max(1, lufs.count) {
            let d = abs(lufs[k] - lufs[k - 1])
            let jump = d.isNaN ? Double.infinity : d
            if jump > worst { worst = jump; at = starts[k] }
        }
        return LoudnessJump(windowLUFS: lufs, windowStarts: starts, maxJumpLU: worst, atSeconds: at)
    }

    // MARK: Clicks

    /// Sample steps of the channel mean that are > `minStep` AND > `ratio`×
    /// the local mean step over a centered `localSeconds` window (+1e-4),
    /// as gate_metrics.py counts them. Returns the time (s) of each.
    static func clickTimes(
        channels: [[Float]],
        sampleRate fs: Double,
        minStep: Double = 0.25,
        ratio: Double = 12,
        localSeconds: Double = 0.01
    ) -> [Double] {
        let m = monoMean(channels)
        guard m.count > 1 else { return [] }
        let n = m.count - 1
        var d = [Double](repeating: 0, count: n)
        for i in 0..<n { d[i] = abs(m[i + 1] - m[i]) }
        // np.convolve(d, ones(K)/K, "same") with K odd: centered box mean
        // over [i − K/2, i + K/2], zeros outside.
        let k = max(1, Int(localSeconds * fs)) | 1
        let half = k / 2
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + d[i] }
        let inv = 1.0 / Double(k)
        var out: [Double] = []
        for i in 0..<n where d[i] > minStep {
            let a = max(0, i - half), b = min(n, i + half + 1)
            let local = (prefix[b] - prefix[a]) * inv
            if d[i] > ratio * local + 1e-4 { out.append(Double(i + 1) / fs) }
        }
        return out
    }

    // MARK: True peak — 4× oversampling (scipy resample_poly port)

    /// The FIR scipy.signal.resample_poly(x, 4, 1) uses: firwin(81, 1/4,
    /// window=("kaiser", 5.0)) × 4.
    static let truePeakFilter: [Double] = {
        let up = 4, halfLen = 10 * up, taps = 2 * halfLen + 1
        let cutoff = 1.0 / Double(up), beta = 5.0
        func i0(_ x: Double) -> Double {           // modified Bessel, power series
            var sum = 1.0, term = 1.0, k = 1.0
            while term > 1e-17 * sum {
                term *= (x / (2 * k)) * (x / (2 * k))
                sum += term
                k += 1
            }
            return sum
        }
        let alpha = Double(taps - 1) / 2
        var h = (0..<taps).map { n -> Double in
            let m = Double(n) - alpha
            let arg = cutoff * m
            let sinc = arg == 0 ? 1.0 : sin(Double.pi * arg) / (Double.pi * arg)
            let r = (Double(n) - alpha) / alpha
            let w = i0(beta * max(0, 1 - r * r).squareRoot()) / i0(beta)
            return cutoff * sinc * w
        }
        let s = h.reduce(0, +)
        h = h.map { $0 / s * Double(up) }
        return h
    }()

    /// Largest |sample| of the 4× upsampled signal (all channels),
    /// dBTP — `20·log10(max|resample_poly(x, 4, 1)|)`.
    static func truePeakDB(channels: [[Float]]) -> Double {
        var peak = 0.0
        for ch in channels { peak = max(peak, truePeakLinear(ch)) }
        return 20 * log10(max(peak, 1e-12))
    }

    /// Linear true peak of one channel.
    static func truePeakLinear(_ x: [Float]) -> Double {
        let n = x.count
        guard n > 0 else { return 0 }
        let h = truePeakFilter
        let up = 4, half = 10                     // h index = 4·d + p + 40
        // Per phase p: y_p[i] = Σ_{q=0…20} xpad[i + q]·f_p[q], with
        // xpad[k] = x[k − 10] and f_p[q] = h[4·(10 − q) + p + 40] (0 if
        // out of range) — a correlation, which is what vDSP_convD computes.
        let phases: [[Double]] = (0..<up).map { p in
            (0...(2 * half)).map { q in
                let idx = up * (half - q) + p + up * half
                return idx >= 0 && idx < h.count ? h[idx] : 0
            }
        }
        let flen = 2 * half + 1
        let chunk = 1 << 16
        var peak = 0.0
        var start = 0
        var xpad = [Double](repeating: 0, count: chunk + flen - 1)
        var y = [Double](repeating: 0, count: chunk)
        while start < n {
            let count = min(chunk, n - start)
            // xpad[j] = x[start − 10 + j] for j in 0..<(count + 20)
            for j in 0..<(count + flen - 1) {
                let src = start - half + j
                xpad[j] = src >= 0 && src < n ? Double(x[src]) : 0
            }
            for f in phases {
                #if canImport(Accelerate)
                xpad.withUnsafeBufferPointer { xp in
                    f.withUnsafeBufferPointer { fp in
                        y.withUnsafeMutableBufferPointer { yp in
                            vDSP_convD(xp.baseAddress!, 1, fp.baseAddress!, 1, yp.baseAddress!, 1,
                                       vDSP_Length(count), vDSP_Length(flen))
                        }
                    }
                }
                var m = 0.0
                vDSP_maxmgvD(y, 1, &m, vDSP_Length(count))
                peak = max(peak, m)
                #else
                for i in 0..<count {
                    var acc = 0.0
                    for q in 0..<flen { acc += xpad[i + q] * f[q] }
                    peak = max(peak, abs(acc))
                }
                #endif
            }
            start += count
        }
        return peak
    }

    // MARK: Low-end continuity ("backing holes")

    /// 4th-order Butterworth low-pass (bilinear, prewarped), as two
    /// sections — the same response as scipy butter(4, fc, "lp", fs, "sos").
    static func butterworthLowPass4(cutoff fc: Double, sampleRate fs: Double) -> [Biquad] {
        let k = tan(Double.pi * fc / fs)
        return [Double.pi / 8, 3 * Double.pi / 8].map { angle in
            let q = 1 / (2 * cos(angle))
            let norm = 1 / (1 + k / q + k * k)
            let b0 = k * k * norm
            return Biquad(b0: b0, b1: 2 * b0, b2: b0,
                          a1: 2 * (k * k - 1) * norm, a2: (1 - k / q + k * k) * norm)
        }
    }

    nonisolated struct BackingHoles: Sendable {
        /// % of measured windows whose kick+bass band sits > dropDB under
        /// the band's median.
        var holePercent: Double
        /// 10th-percentile window level relative to the median, dB.
        var lowP10RelativeDB: Double
        /// Start times (s) of hole windows.
        var holeStarts: [Double]
        var windowCount: Int
    }

    /// Kick+bass continuity (work/gate_rounds.py `holes` / `low_p10`): the
    /// channel mean through a 150 Hz low-pass, 0.5 s RMS windows between
    /// the intro and outro skips.
    static func backingHoles(
        channels: [[Float]],
        sampleRate fs: Double,
        cutoffHz: Double = 150,
        windowSeconds: Double = 0.5,
        dropDB: Double = 10,
        introSkipSeconds: Double = 20,
        outroSkipSeconds: Double = 15
    ) -> BackingHoles {
        var m = monoMean(channels)
        for s in butterworthLowPass4(cutoff: cutoffHz, sampleRate: fs) { m = s.apply(m) }
        let h = Int(windowSeconds * fs)
        let db = blockDB(m, block: h)
        let dur = Double(m.count) / fs
        let s = Int(introSkipSeconds / windowSeconds)
        let e = min(db.count, Int((dur - outroSkipSeconds) / windowSeconds))
        guard e > s, let med = median(Array(db[s..<e])) else {
            return BackingHoles(holePercent: 0, lowP10RelativeDB: 0, holeStarts: [], windowCount: 0)
        }
        let lo = Array(db[s..<e])
        let holes = lo.indices.filter { lo[$0] < med - dropDB }
        return BackingHoles(
            holePercent: Double(holes.count) / Double(lo.count) * 100,
            lowP10RelativeDB: (percentile(lo, 10) ?? med) - med,
            holeStarts: holes.map { Double(s + $0) * windowSeconds },
            windowCount: lo.count
        )
    }

    // MARK: Silence

    /// Longest run (s) of 50 ms blocks (all channels' power) under
    /// `floorDB` between `from` and `to` seconds (mash_critic `no_silent_gap`).
    static func longestSilentGap(
        channels: [[Float]],
        sampleRate fs: Double,
        floorDB: Double = -50,
        from: Double,
        to: Double
    ) -> (seconds: Double, atSeconds: Double) {
        let b = Int(0.05 * fs)
        let n = channels.map(\.count).min() ?? 0
        guard b > 0 else { return (0, 0) }
        let blocks = n / b
        let i0 = max(0, Int(from / 0.05)), i1 = min(blocks, Int(to / 0.05))
        var best = 0, run = 0, at = 0
        if i1 > i0 {
            for k in i0..<i1 {
                var sum = 0.0
                for ch in channels {
                    for i in (k * b)..<((k + 1) * b) { let v = Double(ch[i]); sum += v * v }
                }
                let db = 20 * log10((sum / Double(b * channels.count)).squareRoot() + 1e-9)
                run = db < floorDB ? run + 1 : 0
                if run > best { best = run; at = k - run + 1 }
            }
        }
        return (Double(best) * 0.05, Double(at) * 0.05)
    }

    // MARK: Two voices (lead / guest taps)

    /// Seconds per voice-activity block (50 ms), as in the Python critics.
    static let voiceBlockSeconds = 0.05

    /// Activity mask: block level above (90th percentile of the blocks
    /// louder than −60 dB) − `belowP90DB`. All false for a silent tap.
    static func activity(_ db: [Double], belowP90DB: Double) -> [Bool] {
        guard let p = percentile(db.filter { $0 > -60 }, 90) else {
            return [Bool](repeating: false, count: db.count)
        }
        return db.map { $0 > p - belowP90DB }
    }

    nonisolated struct LayerRange: Sendable {
        var start: Double
        var end: Double
        /// True when the guest voice is the one meant to be in front.
        var guestInFront: Bool = false

        init(start: Double, end: Double, guestInFront: Bool = false) {
            self.start = start
            self.end = end
            self.guestInFront = guestInFront
        }
    }

    nonisolated struct VoiceMetrics: Sendable {
        /// Seconds where both voices are active within 4 dB of each other.
        var competingSeconds: Double
        /// Front-voice changes per minute of the mix.
        var frontChangesPerMinute: Double
        /// Competing seconds within ±2 bars of each handoff time.
        var overlapPerHandoff: [Double]
        /// Median front − under level (dB) inside each declared layer that
        /// has > 5 blocks of both voices active (nil entries skipped).
        var layerGaps: [Double]
        /// Start time (s) of every 50 ms block counted in `competingSeconds`, in order. A report of where, not a measurement.
        var competingTimes: [Double] = []
    }

    /// One-voice-in-front metrics (gate_metrics.py `competing_s`,
    /// `front_changes_per_min`; mash_critic.py `handoffs_one_voice`,
    /// `layers_stay_under`).
    static func voiceMetrics(
        lead: [Float],
        guest: [Float],
        sampleRate fs: Double,
        mixDurationSeconds: Double,
        handoffSeconds: [Double] = [],
        barSeconds: Double? = nil,
        layers: [LayerRange] = []
    ) -> VoiceMetrics {
        let h = Int(voiceBlockSeconds * fs)
        var a = blockDB(lead, block: h), b = blockDB(guest, block: h)
        let k = min(a.count, b.count)
        a = Array(a.prefix(k)); b = Array(b.prefix(k))
        let onA = activity(a, belowP90DB: 15), onB = activity(b, belowP90DB: 15)
        var both = [Bool](repeating: false, count: k)
        var compete = [Bool](repeating: false, count: k)
        var fronts: [Int] = []
        for i in 0..<k {
            both[i] = onA[i] && onB[i]
            compete[i] = both[i] && abs(a[i] - b[i]) < 4
            let f = onA[i] && !(onB[i] && b[i] > a[i]) ? 1 : (onB[i] ? 2 : 0)
            if f > 0 { fronts.append(f) }
        }
        let changes = zip(fronts, fronts.dropFirst()).filter { $0 != $1 }.count
        let competing = Double(compete.filter { $0 }.count) * voiceBlockSeconds

        var perHandoff: [Double] = []
        if let bar = barSeconds {
            for t in handoffSeconds {
                let i0 = max(Int((t - 2 * bar) / voiceBlockSeconds), 0)
                let i1 = min(Int((t + 2 * bar) / voiceBlockSeconds), k)
                let c = i1 > i0 ? compete[i0..<i1].filter { $0 }.count : 0
                perHandoff.append(Double(c) * voiceBlockSeconds)
            }
        }
        var gaps: [Double] = []
        for layer in layers {
            let i0 = max(0, Int(layer.start / voiceBlockSeconds))
            let i1 = min(k, Int(layer.end / voiceBlockSeconds))
            guard i1 > i0 else { continue }
            let idx = (i0..<i1).filter { both[$0] }
            guard idx.count > 5 else { continue }
            let diffs = idx.map { layer.guestInFront ? b[$0] - a[$0] : a[$0] - b[$0] }
            if let m = median(diffs) { gaps.append(m) }
        }
        return VoiceMetrics(
            competingSeconds: competing,
            frontChangesPerMinute: Double(changes) / (mixDurationSeconds / 60),
            overlapPerHandoff: perHandoff,
            layerGaps: gaps,
            competingTimes: compete.indices.filter { compete[$0] }.map { Double($0) * voiceBlockSeconds }
        )
    }

    // MARK: Ending

    nonisolated struct EndingMetrics: Sendable {
        /// Time of the last voice activity (or the supplied last word), s.
        var lastVoiceSeconds: Double
        /// Mix length minus `lastVoiceSeconds`.
        var secondsAfterLastVoice: Double
        /// Loudest voice tap over the final 0.1 s, relative to that tap's
        /// activity threshold (p90 − 18 dB). > 0 = a voice is still
        /// singing when the track stops (the cut-off-ending bug).
        var finalVoiceAboveThresholdDB: Double
        /// Loudest 50 ms mix block from 0.1 s after the last voice to the
        /// end, minus the loudest block over the last word (0.2 s before
        /// → the word). > 0 = the music swells back after the last line.
        var reswellDB: Double
    }

    /// Ending checks from mash_critic.py (`ends_on_last_line`,
    /// `no_fake_end`) plus the round-9 cut-off check (RULES.md #25).
    /// `voices` are the per-voice taps that are present (1 or 2).
    static func endingMetrics(
        channels: [[Float]],
        voices: [[Float]],
        sampleRate fs: Double,
        lastWordSeconds: Double? = nil
    ) -> EndingMetrics {
        let n = channels.map(\.count).min() ?? 0
        let duration = Double(n) / fs
        let h = Int(voiceBlockSeconds * fs)
        let dbs = voices.map { blockDB($0, block: h) }
        let k = dbs.map(\.count).min() ?? 0

        var last = lastWordSeconds
        if last == nil, k > 0 {
            var v = [Double](repeating: -.infinity, count: k)
            for d in dbs { for i in 0..<k { v[i] = max(v[i], d[i]) } }
            if let p = percentile(v.filter { $0 > -60 }, 90),
               let idx = v.lastIndex(where: { $0 > p - 18 }) {
                last = Double(idx + 1) * voiceBlockSeconds
            }
        }
        let lastVoice = last ?? 0

        // Cut-off: each tap's RMS over its final 0.1 s vs its own threshold.
        var finalAbove = -Double.infinity
        let tailCount = Int(0.1 * fs)
        for (tap, d) in zip(voices, dbs) {
            guard let p = percentile(d.filter { $0 > -60 }, 90), tap.count >= tailCount, tailCount > 0 else { continue }
            var sum = 0.0
            for i in (tap.count - tailCount)..<tap.count { let s = Double(tap[i]); sum += s * s }
            let db = 20 * log10((sum / Double(tailCount)).squareRoot() + 1e-9)
            finalAbove = max(finalAbove, db - (p - 18))
        }

        // Re-swell: mix 50 ms blocks after the last word vs over it.
        let mixDB = blockDB(monoMean(channels), block: h)
        let i = Int(lastVoice / voiceBlockSeconds)
        var reswell = -Double.infinity
        if mixDB.count > i + 2 {
            let after = mixDB[(i + 2)...].max() ?? -.infinity
            let over = mixDB[max(i - 4, 0)...i].max() ?? -.infinity
            reswell = after - over
        }
        return EndingMetrics(
            lastVoiceSeconds: lastVoice,
            secondsAfterLastVoice: duration - lastVoice,
            finalVoiceAboveThresholdDB: finalAbove,
            reswellDB: reswell
        )
    }
}
