import Foundation

// MARK: - Gain automation for the mashup renderer
//
// Every gain the mashup renderer applies over time is DATA: a lane of keyframes joined by one of three ramps.
// The renderer never multiplies audio by anything else that changes over time, so the lanes it reports are the
// whole automation of a render. One evaluator (`value(atSample:)` / `fill`) turns a lane into gains; the offline
// renderer uses it today and a live engine has to use the same one (AGENTS.md "DSP automation": live and offline
// share one automation model, every audible change is ramped, nothing steps at a block boundary).
//
// The three ramps are the Python engine's own shapes (portfolio-engine/work/auto1):
//   * sineSquared — `mashup.curve`, `mashup.edge`, the ending fades: g = a + (b − a)·sin²(u·π/2);
//   * equalPower  — `engine.Mix.add` clip edges, the loop-seam microfade, the end trim: a rise follows
//                   sin(u·π/2), a fall follows cos(u·π/2), so a fall crossing a rise keeps the power constant;
//   * hannStep    — `fullsong.smooth`: a level that changes on a bar line moves there along the running sum of a
//                   30 ms Hann window centred on the line.
//
// Times are output seconds. Lanes are evaluated on the output sample grid, so a lane built from sample positions
// (a clip edge) reproduces them exactly.

nonisolated struct MashupGainKey: Codable, Sendable, Equatable {
    /// Output seconds.
    var time: Double
    /// Linear gain at and after this time (until the next key takes over).
    var gain: Double

    init(_ time: Double, _ gain: Double) {
        self.time = time
        self.gain = gain
    }
}

nonisolated enum MashupRamp: String, Codable, Sendable {
    case sineSquared
    case equalPower
    case hannStep
}

nonisolated struct MashupGainLane: Codable, Sendable, Equatable {
    /// What the lane automates, for reports ("lead vocals: front voice hands over").
    var name: String
    var ramp: MashupRamp
    /// Sorted by time. Before the first key the lane holds the first gain; after the last, the last.
    var keys: [MashupGainKey]
    /// hannStep only: the length of the smoothing window, seconds.
    var window: Double

    /// The shortest ramp the renderer lets a lane carry. Two keys at the same instant with different gains would be
    /// a step; `ramped` spreads such a pair over this long (the engine's own anti-click microfade, 5 ms).
    static let minimumRampSeconds = 0.005
    /// The window `fullsong.smooth` uses for per-bar levels.
    static let barSmoothingSeconds = 0.03

    init(name: String, ramp: MashupRamp, keys: [MashupGainKey], window: Double = 0) {
        self.name = name
        self.ramp = ramp
        self.keys = keys
        self.window = window
    }

    /// A lane through `keys` (any order) with sin² or equal-power ramps and no steps: keys are sorted by time
    /// (stable, as Python's sort is), and where two neighbours share an instant but not a gain the later one is
    /// moved `minimumRampSeconds` on, together with anything it would overtake.
    static func ramped(_ name: String, _ ramp: MashupRamp, _ keys: [MashupGainKey]) -> MashupGainLane {
        precondition(ramp != .hannStep, "hannStep lanes are built with stepped(_:keys:)")
        var sorted = keys.enumerated().sorted { $0.element.time != $1.element.time ? $0.element.time < $1.element.time : $0.offset < $1.offset }.map(\.element)
        for i in sorted.indices.dropFirst() {
            if sorted[i].time < sorted[i - 1].time { sorted[i].time = sorted[i - 1].time }  // pushed along by a widened step
            if sorted[i].time == sorted[i - 1].time && sorted[i].gain != sorted[i - 1].gain {
                sorted[i].time = sorted[i - 1].time + minimumRampSeconds
            }
        }
        return MashupGainLane(name: name, ramp: ramp, keys: sorted)
    }

    /// A lane of levels that change at the given instants, each change smoothed by a Hann window centred on it.
    static func stepped(_ name: String, _ keys: [MashupGainKey], window: Double = barSmoothingSeconds) -> MashupGainLane {
        MashupGainLane(name: name, ramp: .hannStep, keys: keys.sorted { $0.time < $1.time }, window: window)
    }

    // MARK: Evaluation

    /// The sample a key lands on.
    static func sample(of time: Double, sampleRate: Double) -> Int { Int((time * sampleRate).rounded()) }

    /// Gain at output sample `s`.
    func value(atSample s: Int, sampleRate: Double) -> Double {
        guard let first = keys.first else { return 1 }
        switch ramp {
        case .sineSquared, .equalPower:
            let t = Double(s) / sampleRate
            if t < first.time { return first.gain }
            // The last key at or before t starts the segment (a later key at the same instant wins, as in Python).
            var lo = 0, hi = keys.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if keys[mid].time <= t { lo = mid } else { hi = mid - 1 }
            }
            guard lo + 1 < keys.count else { return keys[lo].gain }
            return MashupGainLane.interpolate(ramp, keys[lo], keys[lo + 1], t)
        case .hannStep:
            let table = MashupGainLane.hannRunningSum(samples: MashupGainLane.windowSamples(window, sampleRate: sampleRate))
            let half = (table.count - 2) / 2
            var g = first.gain
            for i in 1..<keys.count {
                let b = MashupGainLane.sample(of: keys[i].time, sampleRate: sampleRate)
                let m = s - b
                if m < -half { break }
                g += (keys[i].gain - keys[i - 1].gain) * (m >= half ? 1 : table[m + half + 1])
            }
            return g
        }
    }

    private static func interpolate(_ ramp: MashupRamp, _ a: MashupGainKey, _ b: MashupGainKey, _ t: Double) -> Double {
        guard b.time > a.time else { return b.gain }
        let u = (t - a.time) / (b.time - a.time)
        switch ramp {
        case .sineSquared:
            let s = sin(u * Double.pi / 2)
            return a.gain + (b.gain - a.gain) * s * s
        case .equalPower:
            return b.gain >= a.gain ? a.gain + (b.gain - a.gain) * sin(u * Double.pi / 2)
                                    : b.gain + (a.gain - b.gain) * cos(u * Double.pi / 2)
        case .hannStep:
            return b.gain
        }
    }

    /// The smoothing window in samples, odd (`int(seconds * SR) | 1`).
    static func windowSamples(_ seconds: Double, sampleRate: Double) -> Int { max(Int(seconds * sampleRate), 1) | 1 }

    /// table[j] = the share of a normalised Hann window (numpy.hanning) in its first j samples; count w + 1.
    static func hannRunningSum(samples w: Int) -> [Double] {
        var k = [Double](repeating: 1, count: w)
        if w > 1 { for i in 0..<w { k[i] = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(w - 1)) } }
        let total = k.reduce(0, +)
        var table = [Double](repeating: 0, count: w + 1)
        for i in 0..<w { table[i + 1] = table[i] + k[i] / total }
        table[w] = 1
        return table
    }

    /// Gains for samples `start ..< start + count`: the same numbers as `value(atSample:)`, computed a segment at a
    /// time.
    func fill(from start: Int, count: Int, sampleRate: Double) -> [Float] {
        var out = [Float](repeating: Float(keys.first?.gain ?? 1), count: max(count, 0))
        guard count > 0, let first = keys.first else { return out }
        switch ramp {
        case .sineSquared, .equalPower:
            // Segment i covers key i's time up to key i+1's; sample s belongs to it when keys[i].time <= s/SR.
            // firstSample(i) = the first sample whose time is at or after keys[i].time.
            func firstSample(_ i: Int) -> Int {
                let x = keys[i].time * sampleRate
                var s = Int(x.rounded(.up))
                while Double(s) / sampleRate < keys[i].time { s += 1 }
                while s > 0 && Double(s - 1) / sampleRate >= keys[i].time { s -= 1 }
                return s
            }
            let end = start + count
            out.withUnsafeMutableBufferPointer { o in
                for i in 0..<keys.count {
                    let a = max(firstSample(i), start)
                    let b = min(i + 1 < keys.count ? firstSample(i + 1) : end, end)
                    guard a < b else { continue }
                    if i + 1 == keys.count || keys[i + 1].gain == keys[i].gain {
                        let g = Float(keys[i].gain)
                        for s in a..<b { o[s - start] = g }
                    } else {
                        let ka = keys[i], kb = keys[i + 1]
                        let span = kb.time - ka.time, d = kb.gain - ka.gain
                        for s in a..<b {
                            let u = (Double(s) / sampleRate - ka.time) / span
                            let v: Double
                            switch ramp {
                            case .sineSquared:
                                let q = sin(u * Double.pi / 2)
                                v = ka.gain + d * q * q
                            default:
                                v = d >= 0 ? ka.gain + d * sin(u * Double.pi / 2) : kb.gain - d * cos(u * Double.pi / 2)
                            }
                            o[s - start] = Float(v)
                        }
                    }
                }
            }
        case .hannStep:
            let table = MashupGainLane.hannRunningSum(samples: MashupGainLane.windowSamples(window, sampleRate: sampleRate))
            let half = (table.count - 2) / 2
            var acc = [Double](repeating: first.gain, count: count)
            for i in 1..<keys.count {
                let d = keys[i].gain - keys[i - 1].gain
                guard d != 0 else { continue }
                let b = MashupGainLane.sample(of: keys[i].time, sampleRate: sampleRate)
                let rampStart = max(b - half, start), rampEnd = min(b + half, start + count)
                if rampStart < rampEnd { for s in rampStart..<rampEnd { acc[s - start] += d * table[s - b + half + 1] } }
                let after = max(b + half, start)
                if after < start + count { for s in after..<(start + count) { acc[s - start] += d } }
            }
            for i in 0..<count { out[i] = Float(acc[i]) }
        }
        return out
    }

    // MARK: Checks

    /// The largest change of gain between two neighbouring samples anywhere on the lane. A lane with a step in it
    /// shows the size of the step; a ramped lane shows the slope of its fastest ramp.
    func largestStep(sampleRate: Double) -> Double {
        guard keys.count > 1 else { return 0 }
        var worst = 0.0
        switch ramp {
        case .sineSquared, .equalPower:
            for i in 0..<(keys.count - 1) {
                let a = keys[i], b = keys[i + 1]
                let d = abs(b.gain - a.gain)
                guard d > 0 else { continue }
                let n = (b.time - a.time) * sampleRate
                // Both ramps move fastest at π/2 times the mean slope (sin² at its middle, the quarter sine at its
                // steep end); a segment shorter than a sample is a step of its full size.
                worst = max(worst, n <= 1 ? d : min(d, d * Double.pi / 2 / n))
            }
        case .hannStep:
            let w = MashupGainLane.windowSamples(window, sampleRate: sampleRate)
            let peak = w > 1 ? 2 / Double(w - 1) : 1  // the tallest sample of a normalised Hann window
            for i in 1..<keys.count { worst = max(worst, abs(keys[i].gain - keys[i - 1].gain) * peak) }
        }
        return worst
    }

    /// The gain range the lane moves through.
    var gainRange: ClosedRange<Double> {
        let g = keys.map(\.gain)
        return (g.min() ?? 1)...(g.max() ?? 1)
    }
}
