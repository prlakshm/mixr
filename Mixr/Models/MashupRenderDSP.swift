import Foundation

// MARK: - Signal processing for the mashup renderer
//
// The filters, measurements and master the offline mashup renderer (MashupRenderer.swift) is built from. Each
// function ports one piece of the Python engine (portfolio-engine/work/auto1: engine.py, mashup.py, fullsong.py)
// with the same windows, filters and rounding, so the Swift render can be checked against the Python one sample
// by sample. Pure functions over [Float] at 44.1 kHz; no AVFoundation, no state, deterministic.
//
// Loudness (BS.1770) and true peak come from AutoRenderMeters, which the quality gate already uses.
nonisolated enum MashupDSP {
    static let sampleRate = 44_100.0
    /// 10 ms frames, the engine's hop for voice measurements.
    static let hopSamples = 441
    static let hopSeconds = 0.01

    static func gain(dB: Double) -> Double { pow(10, dB / 20) }

    // MARK: Channels

    /// Channel mean in Float, as numpy's `.mean(0)` of a float32 array.
    static func mono(_ x: [[Float]]) -> [Float] {
        guard let first = x.first else { return [] }
        if x.count == 1 { return first }
        let n = x.map(\.count).min() ?? 0
        var out = [Float](repeating: 0, count: n)
        let scale = 1 / Float(x.count)
        for ch in x { for i in 0..<n { out[i] += ch[i] } }
        for i in 0..<n { out[i] *= scale }
        return out
    }

    /// Two channels whatever came in: mono is doubled, extra channels are dropped.
    static func stereo(_ x: [[Float]]) -> [[Float]] {
        switch x.count {
        case 0: return [[], []]
        case 1: return [x[0], x[0]]
        default: return [x[0], x[1]]
        }
    }

    // MARK: Butterworth filters (scipy.signal.butter + sosfilt)

    typealias Biquad = AutoRenderMeters.Biquad

    /// 2nd-order Butterworth low-pass: `butter(2, fc / (SR / 2), "low", output="sos")`.
    static func lowPass2(_ fc: Double, sampleRate fs: Double = sampleRate) -> Biquad {
        let k = tan(Double.pi * fc / fs)
        let norm = 1 / (1 + 2.0.squareRoot() * k + k * k)
        return Biquad(b0: k * k * norm, b1: 2 * k * k * norm, b2: k * k * norm,
                      a1: 2 * (k * k - 1) * norm, a2: (1 - 2.0.squareRoot() * k + k * k) * norm)
    }

    /// 2nd-order Butterworth high-pass: `butter(2, fc / (SR / 2), "high", output="sos")`.
    static func highPass2(_ fc: Double, sampleRate fs: Double = sampleRate) -> Biquad {
        let k = tan(Double.pi * fc / fs)
        let norm = 1 / (1 + 2.0.squareRoot() * k + k * k)
        return Biquad(b0: norm, b1: -2 * norm, b2: norm,
                      a1: 2 * (k * k - 1) * norm, a2: (1 - 2.0.squareRoot() * k + k * k) * norm)
    }

    /// Runs `x[range]` through the sections (direct form II transposed, double precision, starting from rest), as
    /// scipy's sosfilt does on a float32 array.
    static func filtered(_ x: [Float], range: Range<Int>? = nil, _ sections: [Biquad]) -> [Double] {
        let r = (range ?? 0..<x.count).clamped(to: 0..<x.count)
        var y = [Double](repeating: 0, count: r.count)
        x.withUnsafeBufferPointer { xp in
            y.withUnsafeMutableBufferPointer { yp in
                for i in 0..<r.count { yp[i] = Double(xp[r.lowerBound + i]) }
                for s in sections {
                    var z0 = 0.0, z1 = 0.0
                    for i in 0..<r.count {
                        let v = yp[i]
                        let out = s.b0 * v + z0
                        z0 = s.b1 * v - s.a1 * out + z1
                        z1 = s.b2 * v - s.a2 * out
                        yp[i] = out
                    }
                }
            }
        }
        return y
    }

    /// `engine.highpass(x, f).astype(float32)`, one channel.
    static func highPassed(_ x: [Float], _ fc: Double, range: Range<Int>? = nil) -> [Float] {
        filtered(x, range: range, [highPass2(fc)]).map { Float($0) }
    }

    /// `engine.lowpass_sweep(x, f0, f1)`: seven fixed 2nd-order low-passes spaced geometrically from f0 to f1,
    /// crossfaded linearly along the clip, so the sweep has no block-rate steps.
    static func lowPassSweep(_ x: [Float], from f0: Double, to f1: Double) -> [Float] {
        let n = x.count
        guard n > 1 else { return x }
        let lo = max(f0, 60), hi = min(f1, 18_000)
        let freqs = (0..<7).map { lo * pow(hi / lo, Double($0) / 6) }
        var out = [Float](repeating: 0, count: n)
        let last = Double(freqs.count - 1)
        for (k, f) in freqs.enumerated() {
            let y = filtered(x, [lowPass2(f)])
            // Filter k is heard while the position is within one step of it.
            let a = max(0, Int((Double(k - 1) / last * Double(n - 1)).rounded(.down)))
            let b = min(n, Int((Double(k + 1) / last * Double(n - 1)).rounded(.up)) + 1)
            guard a < b else { continue }
            for i in a..<b {
                let pos = Double(i) * last / Double(n - 1)
                let w = max(0, min(1, 1 - abs(pos - Double(k))))
                if w > 0 { out[i] = Float(Double(out[i]) + y[i] * w) }
            }
        }
        return out
    }

    // MARK: Voice measurements on rendered audio (mashup.activity / loudness)

    /// 20·log10(RMS + 1e-9) of consecutive 10 ms frames.
    static func levelsDb(_ x: [Float]) -> [Double] {
        AutoRenderMeters.blockDB(x, block: hopSamples)
    }

    /// Where a voice is singing, at 10 ms steps (mashup.activity on the rendered clip).
    static func activity(_ monoVoice: [Float]) -> [Bool] {
        MashupPlanner.activity(levelsDb: levelsDb(monoVoice))
    }

    /// mashup.loudness: BS.1770 integrated loudness of the voice over its singing frames only; −70 when it sings
    /// for a second or less.
    static func loudness(_ monoVoice: [Float]) -> Double {
        let act = activity(monoVoice)
        var kept: [Float] = []
        kept.reserveCapacity(monoVoice.count)
        for (k, on) in act.enumerated() where on {
            kept.append(contentsOf: monoVoice[(k * hopSamples)..<((k + 1) * hopSamples)])
        }
        guard Double(kept.count) > sampleRate else { return -70 }
        return AutoRenderMeters.integratedLoudness(channels: [kept], sampleRate: sampleRate) ?? -70
    }

    // MARK: Drum measurements (mashup.onsets / groove_lag / grid_phase / shift)

    /// Kick-band onset strength in 1 ms steps: the 150 Hz low-passed signal, rectified, averaged per millisecond,
    /// then only its rises.
    static func onsets(_ monoDrums: [Float]) -> [Double] {
        let low = AutoRenderMeters.butterworthLowPass4(cutoff: 150, sampleRate: sampleRate)
        let e = filtered(monoDrums, low)
        let h = Int(0.001 * sampleRate)
        let n = e.count / h
        var env = [Double](repeating: 0, count: n)
        for k in 0..<n {
            var s = 0.0
            for i in (k * h)..<((k + 1) * h) { s += abs(e[i]) }
            env[k] = s / Double(h)
        }
        var out = [Double](repeating: 0, count: n)
        if n > 1 { for k in 1..<n { out[k] = max(env[k] - env[k - 1], 0) } }
        return out
    }

    /// Milliseconds the other song's drums sit behind the running kick (positive = late), searched over ±60 ms.
    static func grooveLag(reference: [Float], drums: [Float]) -> Int {
        var r = onsets(reference), g = onsets(drums)
        let n = min(r.count, g.count)
        r = Array(r.prefix(n)); g = Array(g.prefix(n))
        guard r.reduce(0, +) >= 1e-3, g.reduce(0, +) >= 1e-3 else { return 0 }
        var best = -60, bestScore = -Double.infinity
        for lag in -60...60 {
            let r0 = max(0, -lag), g0 = max(0, lag), count = n - abs(lag)
            var s = 0.0
            if count > 0 { for i in 0..<count { s += r[r0 + i] * g[g0 + i] } }
            if s > bestScore { bestScore = s; best = lag }
        }
        return best
    }

    /// Where a clip's kick-band hits sit against the beat grid it was placed on, in ms (positive = late), and how
    /// sure we are (peak height over the median score).
    static func gridPhase(drums monoDrums: [Float], bar: Double) -> (ms: Int, confidence: Double) {
        let e = onsets(monoDrums)
        let beatMs = bar / 4 * 1000
        // numpy.arange(130, len − 140, beat_ms).astype(int)
        let count = max(0, Int((Double(e.count - 140 - 130) / beatMs).rounded(.up)))
        let pos = (0..<count).map { Int(130 + Double($0) * beatMs) }
        guard pos.count >= 8 else { return (0, 0) }
        var scores: [Double] = []
        for lag in -120...120 {
            var s = 0.0
            for q in pos {
                let a = min(max(q + lag, 0), e.count - 16)
                for i in a..<(a + 15) { s += e[i] }
            }
            scores.append(s)
        }
        var best = 0
        for i in scores.indices where scores[i] > scores[best] { best = i }
        let med = AutoRenderMeters.median(scores) ?? 0
        return (best - 120, scores[best] / (med + 1e-9))
    }

    /// fullsong.four_floor: how evenly the kick band of a drum stem lands on the four beats of `n` source bars from
    /// bar `i0` (near 1 = a kick on every beat; a kick on one beat only scores low). The level under 120 Hz in the
    /// first half of each beat is summed per beat position; the weakest position over the strongest. NaN when the
    /// stem ends before the passage does (numpy's mean of nothing), which never asks for a programmed kick.
    static func fourFloor(drums: [[Float]], song: MashupSongAnalysis, bar i0: Int, bars n: Int = 8) -> Double {
        let total = drums.map(\.count).min() ?? 0
        let a0 = min(max(Int(song.t(i0) * sampleRate), 0), total), a1 = min(max(Int(song.t(i0 + n) * sampleRate), a0), total)
        guard a1 > a0 else { return .nan }
        let low = filtered(mono(drums.map { Array($0[a0..<a1]) }), [lowPass2(120)])
        let window = Int(song.barSeconds / 4 * 0.5 * sampleRate)
        var position = [0.0, 0.0, 0.0, 0.0]
        for b in 0..<n {
            for q in 0..<4 {
                let a = Int((Double(b) + Double(q) / 4) * song.barSeconds * sampleRate), e = min(a + window, low.count)
                guard e > a else { return .nan }
                var sum = 0.0
                for i in a..<e { sum += low[i] * low[i] }
                position[q] += (sum / Double(e - a) + 1e-12).squareRoot()
            }
        }
        return position.min()! / (position.max()! + 1e-9)
    }

    /// mashup.shift: moves a clip `ms` earlier (positive) or later (negative), keeping its length.
    static func shifted(_ x: [Float], ms: Int) -> [Float] {
        let k = Int((Double(ms) / 1000 * sampleRate).rounded(.toNearestOrEven))
        guard k != 0, !x.isEmpty else { return x }
        var out = [Float](repeating: 0, count: x.count)
        if k > 0 {
            if k < x.count { for i in 0..<(x.count - k) { out[i] = x[i + k] } }
        } else {
            let d = -k
            if d < x.count { for i in d..<x.count { out[i] = x[i - d] } }
        }
        return out
    }

    // MARK: The programmed kick (engine.kick / beat_bus with clap and hats off)

    /// One synthesised kick: a sine sweeping from 176 Hz down to 46 Hz with an 11/s decay, plus a short click.
    static let kickSample: [Float] = {
        let n = Int(0.28 * sampleRate)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 46 + 130 * exp(-t * 34)
            let body = sin(2 * Double.pi * phase / sampleRate) * exp(-t * 11)
            out[i] = Float(body + exp(-t * 900) * 0.25)
        }
        return out
    }()

    /// `beat_bus(nbars, bar, "house", clap=False, hats=False)[0]`, one channel (both are the same): a kick on
    /// every beat, at 0.72.
    static func kickBus(bars: Int, bar: Double) -> [Float] {
        let n = Int((Double(bars) * bar * sampleRate).rounded(.toNearestOrEven))
        var k = [Double](repeating: 0, count: max(n, 0))
        let beat = bar / 4
        for b in 0..<bars {
            for p in 0..<4 {
                let i = Int(((Double(b) * bar + Double(p) * beat) * sampleRate).rounded(.toNearestOrEven))
                let m = min(kickSample.count, n - i)
                if m > 0 { for j in 0..<m { k[i + j] += Double(kickSample[j]) } }
            }
        }
        return k.map { Float(0.72 * $0) }
    }

    // MARK: Master (engine.master with transparent=True, engine.limit, engine.trim_end)

    static let masterTargetLUFS = -11.0
    /// The level the mix is brought to before the glue compressor and the limiter (AGENTS.md: at least 6 dB of
    /// mix-bus headroom).
    static let masterHeadroomDb = -6.0
    static let limiterCeilingDb = -1.3
    /// Louder stops here: more than this much reduction across the loudest 10 % of 100 ms blocks is a failed mix.
    static let maxSustainedReductionDb = 1.5
    /// The finished file's true peak may not exceed this.
    static let truePeakLimitDb = -1.0

    /// The glue compressor: JUCE's dsp::Compressor as pedalboard runs it (peak envelope with its own attack and
    /// release per channel, gain = (envelope / threshold)^(1/ratio − 1) above the threshold), in Float.
    static func compress(_ x: [Float], thresholdDb: Float = -14, ratio: Float = 1.8, attackMs: Double = 25, releaseMs: Double = 180) -> [Float] {
        let threshold = powf(10, thresholdDb / 20)
        let thresholdInverse = 1 / threshold
        let exponent = 1 / ratio - 1
        let expFactor = -2.0 * Double.pi * 1000.0 / sampleRate
        let attack = Float(exp(expFactor / attackMs)), release = Float(exp(expFactor / releaseMs))
        var y = [Float](repeating: 0, count: x.count)
        var envelope: Float = 0
        x.withUnsafeBufferPointer { xp in
            y.withUnsafeMutableBufferPointer { yp in
                for i in 0..<xp.count {
                    let v = abs(xp[i])
                    let c = v > envelope ? attack : release
                    envelope = v + c * (envelope - v)
                    yp[i] = envelope < threshold ? xp[i] : powf(envelope * thresholdInverse, exponent) * xp[i]
                }
            }
        }
        return y
    }

    /// engine.limit: a look-ahead brickwall. The gain that would hold the louder channel under the ceiling is
    /// taken as a running minimum over 12 ms, then averaged over the same window, so nothing moves below the
    /// ceiling. Returns the limited channels and the mean reduction (dB) across the loudest 10 % of 100 ms blocks.
    static func limit(_ x: [[Float]], scale: Float = 1, ceilingDb: Double = limiterCeilingDb, window: Double = 0.012)
        -> (channels: [[Float]], sustainedReductionDb: Double) {
        let n = x.map(\.count).min() ?? 0
        guard n > 0 else { return (x, 0) }
        var peak = [Float](repeating: 0, count: n)
        for ch in x { for i in 0..<n { peak[i] = max(peak[i], abs(ch[i] * scale)) } }
        let ceiling = Float(gain(dB: ceilingDb))
        var need = [Float](repeating: 1, count: n)
        for i in 0..<n { need[i] = min(1, ceiling / (peak[i] + 1e-9)) }
        let w = Int(window * sampleRate) | 1
        let half = w / 2
        // Running minimum over [i − half, i + half], edges repeated (scipy minimum_filter1d, mode "nearest").
        var lowest = [Float](repeating: 1, count: n)
        var deque = [Int](repeating: 0, count: n)
        var head = 0, tail = 0
        var next = 0
        for i in 0..<n {
            let hi = min(i + half, n - 1)
            while next <= hi {
                while tail > head && need[deque[tail - 1]] >= need[next] { tail -= 1 }
                deque[tail] = next; tail += 1
                next += 1
            }
            while deque[head] < i - half { head += 1 }
            lowest[i] = need[deque[head]]
        }
        // Running mean over the same window, edges repeated (scipy uniform_filter1d, mode "nearest").
        var g = [Float](repeating: 1, count: n)
        var sum = 0.0
        for d in -half...half { sum += Double(lowest[min(max(d, 0), n - 1)]) }
        for i in 0..<n {
            g[i] = min(Float(sum / Double(w)), 1)
            let leaving = lowest[min(max(i - half, 0), n - 1)], entering = lowest[min(max(i + half + 1, 0), n - 1)]
            sum += Double(entering) - Double(leaving)
        }
        let out = x.map { ch -> [Float] in
            var y = [Float](repeating: 0, count: n)
            for i in 0..<n { y[i] = ch[i] * scale * g[i] }
            return y
        }
        let block = Int(sampleRate / 10)
        let blocks = n / block
        guard blocks > 0 else { return (out, 0) }
        var level = [Double](repeating: 0, count: blocks), reduction = [Double](repeating: 0, count: blocks)
        for b in 0..<blocks {
            var p = 0.0, m = 0.0
            for i in (b * block)..<((b + 1) * block) { p += Double(peak[i]) * Double(peak[i]); m += Double(g[i]) }
            level[b] = p / Double(block)
            reduction[b] = -20 * log10(m / Double(block) + 1e-9)
        }
        let top = AutoRenderMeters.percentile(level, 90) ?? 0
        let loud = level.indices.filter { level[$0] >= top }
        return (out, loud.isEmpty ? 0 : loud.reduce(0.0) { $0 + reduction[$1] } / Double(loud.count))
    }

    struct Mastered: Sendable {
        var channels: [[Float]]
        /// Integrated loudness of the finished mix, LUFS.
        var integratedLUFS: Double
        /// Gain added after the glue compressor, dB (0…21.5 in half-dB steps).
        var driveDb: Double
        /// Limiter reduction across the loudest 10 % of 100 ms blocks at that drive, dB.
        var sustainedReductionDb: Double
        /// The pre-master mix's sample peak, and the gain that brought it to −6 dBFS.
        var mixPeak: Double
        var headroomGain: Double
        /// True peak of the finished mix, dBTP.
        var truePeakDb: Double
    }

    /// engine.master(transparent=True): the buses summed in the record's own balance (the programmed kick soft
    /// clipped and 4.5 dB down), brought to −6 dBFS peak, glued (1.8:1 above −14 dB), then made louder in half-dB
    /// steps until the mix reaches −11 LUFS or the limiter would hold the loudest moments down by more than 1.5 dB.
    /// A final trim keeps the true peak under −1 dBTP. The limiter is a safety net, never the level control.
    ///
    /// `stepsAtOnce` tries that many loudness steps at a time on separate cores and then reads them in order, so
    /// the result is the same as trying one at a time; it only trades memory for time.
    static func master(vocals: [[Float]], inst: [[Float]], bass: [[Float]], beat: [[Float]], fx: [[Float]],
                       target: Double = masterTargetLUFS, stepsAtOnce: Int = 1) -> Mastered {
        let n = [vocals, inst, bass, beat, fx].flatMap { $0.map(\.count) }.min() ?? 0
        let kickGain = Float(gain(dB: -4.5))
        var mix = (0..<2).map { c -> [Float] in
            var m = [Float](repeating: 0, count: n)
            let v = vocals[c], i = inst[c], b = bass[c], k = beat[c], f = fx[c]
            for s in 0..<n { m[s] = v[s] + i[s] + b[s] + tanhf(k[s] * 1.5) / 1.5 * kickGain + f[s] }
            return m
        }
        var peak: Float = 0
        for ch in mix { for v in ch { peak = max(peak, abs(v)) } }
        let headroom = Float(gain(dB: masterHeadroomDb)) / max(peak, 1e-6)
        for c in 0..<2 { for s in 0..<n { mix[c][s] *= headroom } }
        let glue = mix.map { compress($0) }
        mix = []
        var chosen: (channels: [[Float]], drive: Double, sustained: Double)? = nil
        let steps = 44  // 0 … 21.5 dB in half-dB steps
        var step = 0
        search: while step < steps {
            // Each step: limit the glued mix at that drive, and measure it.
            let count = min(max(stepsAtOnce, 1), steps - step)
            var tried = [(limited: (channels: [[Float]], sustainedReductionDb: Double), lufs: Double)?](repeating: nil, count: count)
            let first = step
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: count) { i in
                let limited = limit(glue, scale: Float(gain(dB: Double(first + i) * 0.5)))
                let lufs = AutoRenderMeters.integratedLoudness(channels: limited.channels, sampleRate: sampleRate) ?? -Double.infinity
                lock.lock(); tried[i] = (limited, lufs); lock.unlock()
            }
            for i in 0..<count {
                let t = tried[i]!
                if t.limited.sustainedReductionDb > maxSustainedReductionDb, chosen != nil { break search }
                chosen = (t.limited.channels, Double(first + i) * 0.5, t.limited.sustainedReductionDb)
                if t.lufs >= target { break search }
            }
            step += count
        }
        var out = chosen?.channels ?? glue
        var truePeak = AutoRenderMeters.truePeakDB(channels: out)
        if truePeak > truePeakLimitDb {
            let trim = Float(gain(dB: truePeakLimitDb - truePeak - 0.05))
            for c in out.indices { for s in out[c].indices { out[c][s] *= trim } }
            truePeak = AutoRenderMeters.truePeakDB(channels: out)
        }
        let lufs = AutoRenderMeters.integratedLoudness(channels: out, sampleRate: sampleRate) ?? -Double.infinity
        return Mastered(channels: out, integratedLUFS: lufs, driveDb: chosen?.drive ?? 0, sustainedReductionDb: chosen?.sustained ?? 0,
                        mixPeak: Double(peak), headroomGain: Double(headroom), truePeakDb: truePeak)
    }

    /// engine.trim_end: cut after the last 50 ms block above −55 dB (plus one block), then an 80 ms fade.
    /// Returns the number of frames kept and the fade's lane.
    static func trimEnd(_ x: inout [[Float]]) -> (frames: Int, fade: MashupGainLane?) {
        let n = x.map(\.count).min() ?? 0
        let block = Int(0.05 * sampleRate)
        var last = -1
        var k = 0, i = 0
        while i < n - block {
            var s = 0.0
            for ch in x { for j in i..<(i + block) { s += Double(abs(ch[j])) } }
            if s / Double(block * x.count) > gain(dB: -55) { last = k }
            k += 1; i += block
        }
        let end = last >= 0 ? min(n, (last + 2) * block) : n
        for c in x.indices { x[c].removeLast(x[c].count - end) }
        let fade = Int(0.08 * sampleRate)
        guard end >= fade, fade > 1 else { return (end, nil) }
        let lane = MashupGainLane(name: "master: end trim", ramp: .equalPower,
                                  keys: [MashupGainKey(Double(end - fade) / sampleRate, 1), MashupGainKey(Double(end - 1) / sampleRate, 0)])
        let g = lane.fill(from: end - fade, count: fade, sampleRate: sampleRate)
        for c in x.indices { for j in 0..<fade { x[c][end - fade + j] *= g[j] } }
        return (end, lane)
    }
}
