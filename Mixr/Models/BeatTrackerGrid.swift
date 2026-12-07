import Foundation

/// A constant-tempo bar grid fitted through the tracker's downbeats (the engine's `analyze.regrid`).
nonisolated struct BarGrid: Equatable {
    /// Bar start times in seconds. The fitted grid when `accepted`, otherwise the tracker's own downbeats.
    var bars: [Double]
    /// Fitted bar length in seconds (the median downbeat spacing when the fit was not accepted).
    var barLength: Double
    /// Fraction of bars in the fitted span that have a downbeat within 50 ms of the grid.
    var cover: Double
    /// RMS residual in seconds of those downbeats against the grid.
    var rms: Double
    /// True when cover > 0.6 and rms < 30 ms; otherwise the tracker's grid is kept.
    var accepted: Bool
    var firstBar: Double { bars.first ?? 0 }
}

nonisolated enum BeatTrackerGrid {
    /// Port of `regrid` in portfolio-engine/work/free-stack/analyze.py, step for step.
    static func fit(downbeats d: [Double]) -> BarGrid {
        func median(_ v: [Double]) -> Double {
            let s = v.sorted()
            if s.isEmpty { return 0 }
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        guard d.count >= 3 else {
            let bar = d.count == 2 ? d[1] - d[0] : 0
            return BarGrid(bars: d, barLength: bar, cover: 0, rms: 0, accepted: false)
        }
        let diffs = zip(d.dropFirst(), d).map { $0 - $1 }
        var bar = median(diffs)
        let medianBar = bar
        let unfit = { BarGrid(bars: d, barLength: medianBar, cover: 0, rms: 0, accepted: false) }
        // numpy: bar * arange(0.97, 1.03, 0.00015)
        let steps = Int(((1.03 - 0.97) / 0.00015).rounded(.up))
        let edges = (0...40).map { $0 == 40 ? 1.0 : Double($0) * 0.025 }
        var best = (count: -1, bar: bar, t0: 0.0)
        for s in 0..<steps {
            let cand = bar * (0.97 + Double(s) * 0.00015)
            var hist = [Int](repeating: 0, count: 40)
            for t in d {
                var r = t.truncatingRemainder(dividingBy: cand)
                if r < 0 { r += cand }
                let x = r / cand
                var i = min(Int(x * 40), 39)
                if x < edges[i] { i -= 1 } else if x >= edges[i + 1] && i != 39 { i += 1 }
                hist[max(0, i)] += 1
            }
            var bestBin = 0, bestValue = Int.min
            for i in 0..<40 {
                let v = hist[i] + hist[(i + 39) % 40]
                if v > bestValue { bestValue = v; bestBin = i }
            }
            if bestValue > best.count { best = (bestValue, cand, Double(bestBin) / 40 * cand) }
        }
        bar = best.bar
        var t0 = best.t0
        func bars() -> [Double] { d.map { (($0 - t0) / bar).rounded(.toNearestOrEven) } }
        for _ in 0..<4 {
            let k = bars()
            var kk: [Double] = [], dd: [Double] = []
            for i in 0..<d.count where abs(d[i] - (t0 + k[i] * bar)) < 0.05 { kk.append(k[i]); dd.append(d[i]) }
            guard kk.count >= 2 else { return unfit() }
            let mk = kk.reduce(0, +) / Double(kk.count), md = dd.reduce(0, +) / Double(dd.count)
            var sxx = 0.0, sxy = 0.0
            for i in 0..<kk.count { sxx += (kk[i] - mk) * (kk[i] - mk); sxy += (kk[i] - mk) * (dd[i] - md) }
            guard sxx > 0 else { return unfit() }
            bar = sxy / sxx
            t0 = md - bar * mk
        }
        let k = bars()
        var kept = Set<Int>(), sumSquares = 0.0, keptCount = 0
        for i in 0..<d.count {
            let r = d[i] - (t0 + k[i] * bar)
            if abs(r) < 0.05 { kept.insert(Int(k[i])); sumSquares += r * r; keptCount += 1 }
        }
        let kMin = Int(k.min()!), kMax = Int(k.max()!)
        let cover = Double(kept.count) / Double(kMax - kMin + 1)
        let rms = keptCount > 0 ? (sumSquares / Double(keptCount)).squareRoot() : .infinity
        guard cover > 0.6 && rms < 0.03 else {
            return BarGrid(bars: d, barLength: medianBar, cover: cover, rms: rms, accepted: false)
        }
        let grid = (kMin...kMax).map { t0 + Double($0) * bar }.filter { $0 >= 0 }
        return BarGrid(bars: grid, barLength: bar, cover: cover, rms: rms, accepted: true)
    }
}

/// Peak picking of beat_this's "minimal" postprocessor on 50 fps logits.
nonisolated enum BeatTrackerPeaks {
    static let fps = 50.0

    static func pick(beat: [Float], downbeat: [Float]) -> (beats: [Double], downbeats: [Double]) {
        let beats = dedupe(peakFrames(beat)).map { $0 / fps }
        var downs = dedupe(peakFrames(downbeat)).map { $0 / fps }
        if !beats.isEmpty {
            for i in downs.indices {
                var bestIndex = 0, bestDistance = Double.infinity
                for (j, b) in beats.enumerated() where abs(b - downs[i]) < bestDistance {
                    bestDistance = abs(b - downs[i]); bestIndex = j
                }
                downs[i] = beats[bestIndex]
            }
        }
        return (beats, Array(Set(downs)).sorted())
    }

    /// Frames that are the maximum within +/- 3 frames (ties all count) and have logit > 0.
    static func peakFrames(_ x: [Float]) -> [Int] {
        var out: [Int] = []
        for i in x.indices where x[i] > 0 {
            var isMax = true
            for j in max(0, i - 3)...min(x.count - 1, i + 3) where x[j] > x[i] { isMax = false; break }
            if isMax { out.append(i) }
        }
        return out
    }

    /// Groups of frames at most one apart become their running mean (as in beat_this).
    static func dedupe(_ frames: [Int]) -> [Double] {
        guard var p = frames.first.map(Double.init) else { return [] }
        var result: [Double] = [], c = 1.0
        for f in frames.dropFirst() {
            let p2 = Double(f)
            if p2 - p <= 1 { c += 1; p += (p2 - p) / c } else { result.append(p); p = p2; c = 1 }
        }
        result.append(p)
        return result
    }
}
