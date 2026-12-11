import Accelerate
import Foundation

// MARK: - On-device song analysis for the mashup planner
//
// Turns one song's four separated stems plus its bar grid (plus optional word timings, title and artist) into the
// MashupSongAnalysis the planner reads. It is a port of the Python prototype in portfolio-engine/work/free-stack:
// analyze.py (per-bar levels, chroma, key, sung-second map, lyric coverage), clash.py (fine chroma and the vocal
// weight), upgrade_analysis.py (key margin, the per-bar sung-word rule), hooks_auto.py (the title hook only) and
// Scripts/export_mashup_fixtures.py (the 10 ms vocal and whole-record level envelopes).
//
// Every number is a measurement of the audio. The word TEXT is used in memory for the hook search and the
// "closes a line" flag and is never stored, logged or returned: the output carries timestamps and flags only.

/// One transcribed word. In memory only: never persisted, never logged.
nonisolated struct MashupWord: Sendable {
    var t: Double
    var text: String
}

nonisolated struct MashupAnalyzerInput: Sendable {
    var id: String
    var title: String?
    var artist: String?
    /// Must be 44100.
    var sampleRate: Double
    /// One array per channel.
    var vocals: [[Float]]
    var drums: [[Float]]
    var bass: [[Float]]
    var other: [[Float]]
    /// BarGrid.bars from the beat tracker (seconds).
    var barStarts: [Double]
    /// nil when the app has no transcript.
    var words: [MashupWord]?
    /// Reads one stem when the analyzer needs it (one array per channel). When set, the four arrays above are not read.
    var loadStem: (@Sendable (MashupAnalyzerStem) throws -> [[Float]])? = nil
}

nonisolated enum MashupAnalyzerStem: String, Sendable, CaseIterable { case vocals, drums, bass, other }

nonisolated extension MashupAnalyzerInput {
    func stem(_ stem: MashupAnalyzerStem) -> [[Float]] {
        switch stem {
        case .vocals: vocals
        case .drums: drums
        case .bass: bass
        case .other: other
        }
    }
}

nonisolated enum MashupSongAnalyzerError: Error, Equatable {
    case unsupportedSampleRate(Double)
    case missingAudio(String)
    case tooFewBars
}

nonisolated enum MashupSongAnalyzer {
    static let sampleRate = 44_100
    static let chromaRate = 11_025
    /// One constant-Q pass at this hop serves both the per-bar chroma (every second frame = hop 512) and the fine chroma.
    static let hop = 256
    static let stepsPerBar = 8
    static let envelopeHop = 441
    /// nil: the key profile averages every frame, as the prototype does. A value (for example 1e-9) leaves out frames whose
    /// constant-Q energy is below that fraction of the loudest frame; see `keyProfile`.
    static let keySilenceFloor: Float? = nil

    // Krumhansl-style key profiles used by the prototype.
    static let majorProfile: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    static let minorProfile: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    // MARK: Entry

    /// Takes the stems one at a time, in the order vocals, drums, bass, other, each once: one stem's samples are alive at a
    /// time, plus two mono running sums. With `input.loadStem` the song is never in memory whole.
    static func analyze(_ input: MashupAnalyzerInput) throws -> MashupSongAnalysis {
        guard input.sampleRate == Double(sampleRate) else { throw MashupSongAnalyzerError.unsupportedSampleRate(input.sampleRate) }
        guard input.barStarts.count >= 2 else { throw MashupSongAnalyzerError.tooFewBars }
        let sr = sampleRate
        func loaded(_ stem: MashupAnalyzerStem) throws -> (channels: [[Float]], mono: [Float]) {
            let channels = try input.loadStem?(stem) ?? input.stem(stem)
            let mono = BeatTrackerDSP.mixToMono(channels)
            guard !mono.isEmpty else { throw MashupSongAnalyzerError.missingAudio(stem.rawValue) }
            return (channels, mono)
        }
        func add(_ x: [Float], to sum: inout [Float]) {
            let n = min(sum.count, x.count)
            x.withUnsafeBufferPointer { p in vDSP_vadd(sum, 1, p.baseAddress!, 1, &sum, 1, vDSP_Length(n)) }
        }
        let wordTimes = (input.words ?? []).map(\.t)
        let downs = input.barStarts
        let medianStep = median(zip(downs.dropFirst(), downs).map { $0 - $1 })

        // The vocals: length, sung seconds, per-bar level, envelope, and the start of the whole-record sum.
        let duration: Double, edges: [Double], vocals11: [Float], cover: Double, sung: [Bool], vocalEnvelope: MashupVocalEnvelope
        var levels: [MashupAnalyzerStem: [Double]] = [:]
        var mix: [Float]
        func barLevels(_ x: [Float], _ edges: [Double]) -> [Double] {
            (0..<(edges.count - 1)).map { rms(x, Int(edges[$0] * Double(sr)), Int(edges[$0 + 1] * Double(sr))) }
        }
        do {
            let (channels, mono) = try loaded(.vocals)
            duration = Double(mono.count) / Double(sr)
            // Bar edges: the grid, closed by one more median bar (never past the end of the record).
            edges = downs + [min(duration, downs[downs.count - 1] + medianStep)]
            (cover, sung) = lyricCoverage(vocals: mono, wordTimes: wordTimes)
            levels[.vocals] = barLevels(mono, edges)
            vocals11 = MashupConstantQ.to11025(mono)
            vocalEnvelope = envelope(vocals: channels, mono: mono)
            mix = mono
        }
        // Drums, then bass and other, which together are the harmony.
        var mixLength = mix.count
        do {
            let (_, mono) = try loaded(.drums)
            levels[.drums] = barLevels(mono, edges)
            add(mono, to: &mix)
            mixLength = min(mixLength, mono.count)
        }
        var harmonic: [Float]
        do {
            let (_, mono) = try loaded(.bass)
            levels[.bass] = barLevels(mono, edges)
            add(mono, to: &mix)
            mixLength = min(mixLength, mono.count)
            harmonic = mono
        }
        do {
            let (_, mono) = try loaded(.other)
            levels[.other] = barLevels(mono, edges)
            add(mono, to: &mix)
            mixLength = min(mixLength, mono.count)
            add(mono, to: &harmonic)
            if mono.count > harmonic.count { harmonic.append(contentsOf: mono[harmonic.count...]) }
        }
        let recordLevel = levelEnvelope(mix: mix, length: mixLength)
        mix = []
        let harmonic11 = MashupConstantQ.to11025(harmonic)
        harmonic = []

        let barCount = downs.count

        // Constant-Q chroma at hop 256: vocals, and bass + other.
        let cqtV = MashupConstantQ.magnitude(vocals11, hop: hop)
        let chromaV = MashupConstantQ.chroma(cqtV)
        let cqtH = MashupConstantQ.magnitude(harmonic11, hop: hop)
        let chromaH = MashupConstantQ.chroma(cqtH)
        let framesV = cqtV.frames, framesH = cqtH.frames

        // Sung seconds and transcript coverage.
        let thin = cover < 0.75

        // Per-bar measurements.
        var bars: [MashupBar] = []
        bars.reserveCapacity(barCount)
        let evenV = (framesV + 1) / 2, evenH = (framesH + 1) / 2
        for k in 0..<barCount {
            let a = edges[k], b = edges[k + 1]
            let fa = Int(a * Double(chromaRate) / 512)
            let fb = max(fa + 1, Int(b * Double(chromaRate) / 512))
            let sungSlice = sungMean(sung, from: Int(a), to: max(Int(b), Int(a) + 1))
            let vact = Int(a) < sung.count ? round2(sungSlice) : 0.0
            let n = wordTimes.reduce(0) { $0 + (($1 >= a && $1 < a + (b - a)) ? 1 : 0) }
            let words = max(n, (thin && vact >= 0.5) ? 1 : 0)
            bars.append(MashupBar(
                t: a, dur: b - a,
                rms: MashupStemLevels(vocals: levels[.vocals]![k], drums: levels[.drums]![k], bass: levels[.bass]![k], other: levels[.other]![k]),
                words: words, vact: vact,
                voc: meanEvenFrames(chromaV, evenV, fa, fb).map { round3($0) },
                harm: meanEvenFrames(chromaH, evenH, fa, fb).map { round3($0) }))
        }

        let profile = keyProfile(chroma: chromaH, cqt: cqtH, evenCount: evenH)
        let ranked = rankKeys(profile)
        let best = ranked[0]

        // Key margin from the bars' own (rounded) harmonic chroma, weighted by bar length.
        var weighted = [Double](repeating: 0, count: 12)
        var totalDur = 0.0
        for bar in bars { totalDur += bar.dur; for c in 0..<12 { weighted[c] += bar.dur * bar.harm[c] } }
        let barRanked = rankKeys(weighted.map { $0 / totalDur })
        let keyMargin = round3(barRanked[0].corr - barRanked[1].corr)

        // Bar-length statistics.
        let durs = bars.map(\.dur)
        let barSeconds = median(durs)
        let trimmed = durs.count > 10 ? Array(durs[5..<(durs.count - 5)]) : durs
        let gridConfidence = 1 - populationStd(trimmed) / barSeconds

        // Hooks: where the title is sung, when a transcript exists.
        var hooks: [Double] = []
        var hookKind: String? = nil
        var hookConfidence: Double? = nil
        if let words = input.words, let title = input.title, let found = titleHooks(words: words, title: title) {
            hooks = found.times.map { round3($0) }
            hookKind = "title"
            hookConfidence = round2(found.confidence)
        }

        // Fine chroma (8 steps per bar) and the vocal RMS weight, on the same 256-hop frames.
        let fine = fineChroma(bars: bars, chromaV: chromaV, chromaH: chromaH, vocals11: vocals11, framesV: framesV, framesH: framesH)

        return MashupSongAnalysis(
            schema: 2,
            id: input.id,
            provenance: [
                "analysis": "on-device (MashupSongAnalyzer)",
                "transcript": input.words == nil ? "none" : "timestamps only; text not kept",
                "stems": "four stems at 44.1 kHz; measurements only, no audio",
            ],
            duration: duration,
            barSeconds: barSeconds,
            bpm: 240.0 / barSeconds,
            gridConfidence: gridConfidence,
            key: MashupKey(pitchClass: best.root, mode: best.mode, confidence: best.corr),
            lyricCoverage: input.words == nil ? 0 : round2(cover),
            hooks: hooks,
            bars: bars,
            wordTimes: wordTimes,
            wordEndsLine: (input.words ?? []).map { endsLine($0.text) },
            fineChroma: fine,
            vocalEnvelope: vocalEnvelope,
            recordLevel: recordLevel,
            vocalTimbre: nil,
            keyMargin: keyMargin,
            title: input.title,
            artist: input.artist,
            hookKind: hookKind,
            hookConfidence: hookConfidence,
            phase: nil)
    }

    // MARK: Small numeric helpers

    static func round2(_ x: Double) -> Double { (x * 100).rounded(.toNearestOrEven) / 100 }
    static func round3(_ x: Double) -> Double { (x * 1000).rounded(.toNearestOrEven) / 1000 }
    static func round3(_ x: Float) -> Double { round3(Double(x)) }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    static func populationStd(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
    }

    /// numpy.percentile (linear interpolation).
    static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let pos = q / 100 * Double(s.count - 1)
        let lo = Int(pos.rounded(.down)), hi = min(lo + 1, s.count - 1)
        return s[lo] + (s[hi] - s[lo]) * (pos - Double(lo))
    }

    /// sqrt(mean(x[a:b]^2) + 1e-12) with slices clipped to the stem.
    static func rms(_ x: [Float], _ a: Int, _ b: Int) -> Double {
        let lo = max(0, min(a, x.count)), hi = max(lo, min(b, x.count))
        let n = hi - lo
        var sum = 0.0
        x.withUnsafeBufferPointer { p in
            var i = lo
            let chunk = 4096
            while i < hi {
                let m = min(chunk, hi - i)
                var s: Float = 0
                vDSP_svesq(p.baseAddress! + i, 1, &s, vDSP_Length(m))
                sum += Double(s)
                i += m
            }
        }
        return (n > 0 ? sum / Double(n) + 1e-12 : 1e-12).squareRoot()
    }

    static func sungMean(_ sung: [Bool], from a: Int, to b: Int) -> Double {
        let lo = min(max(a, 0), sung.count), hi = min(max(b, lo), sung.count)
        guard hi > lo else { return 0 }
        var n = 0
        for i in lo..<hi where sung[i] { n += 1 }
        return Double(n) / Double(hi - lo)
    }

    /// Mean of hop-512 chroma frames [fa, fb) (hop-256 frames 2k), 12 values; zeros when the slice is empty.
    static func meanEvenFrames(_ chroma: [Float], _ evenCount: Int, _ fa: Int, _ fb: Int) -> [Double] {
        let lo = min(fa, evenCount), hi = min(fb, evenCount)
        guard hi > lo else { return [Double](repeating: 0, count: 12) }
        var out = [Double](repeating: 0, count: 12)
        for k in lo..<hi { for c in 0..<12 { out[c] += Double(chroma[2 * k * 12 + c]) } }
        return out.map { $0 / Double(hi - lo) }
    }

    // MARK: Key

    // MARK: Key

    /// The song's chroma profile: the hop-512 chroma (every second frame) averaged over the song, as the prototype does.
    ///
    /// Known limit: after digital silence the transform only holds the decaying numerical tail of the last sound (soxr's
    /// half-band stages leave amplitudes down to 1e-8 that a finite filter does not reproduce), and chroma normalisation
    /// raises that tail to full scale. Python's chroma there is arbitrary, so the profile (and a key decided by a margin of
    /// a few thousandths) can differ for songs that end in digital silence. `silenceFloor` leaves such frames out; it is off
    /// because on the eleven songs it fixes one key (Heat Waves) and moves the confidence of two others (good 4 u, Blinding
    /// Lights) from 0.005 to 0.008...0.013 away from Python's.
    static func keyProfile(chroma: [Float], cqt: MashupConstantQ.Magnitude, evenCount: Int, silenceFloor: Float? = keySilenceFloor) -> [Double] {
        var frameMax = [Float](repeating: 0, count: evenCount)
        var peak: Float = 0
        if silenceFloor != nil {
            for t in 0..<evenCount {
                var m: Float = 0
                let base = 2 * t * MashupConstantQ.binCount
                for b in 0..<MashupConstantQ.binCount { m = max(m, cqt.values[base + b]) }
                frameMax[t] = m
                peak = max(peak, m)
            }
        }
        var profile = [Double](repeating: 0, count: 12)
        var used = 0
        for t in 0..<evenCount where silenceFloor == nil || frameMax[t] > peak * silenceFloor! {
            for c in 0..<12 { profile[c] += Double(chroma[2 * t * 12 + c]) }
            used += 1
        }
        return profile.map { $0 / Double(max(used, 1)) }
    }

    struct KeyScore { var corr: Double; var root: Int; var mode: String }

    static func pearson(_ a: [Double], _ b: [Double]) -> Double {
        let n = Double(a.count)
        let ma = a.reduce(0, +) / n, mb = b.reduce(0, +) / n
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for i in 0..<a.count { sab += (a[i] - ma) * (b[i] - mb); saa += (a[i] - ma) * (a[i] - ma); sbb += (b[i] - mb) * (b[i] - mb) }
        return sab / (saa * sbb).squareRoot()
    }

    /// All 24 keys, best first. np.roll(t, r)[i] = t[(i - r) mod 12].
    static func rankKeys(_ profile: [Double]) -> [KeyScore] {
        var scores: [KeyScore] = []
        for r in 0..<12 {
            for (template, mode) in [(majorProfile, "maj"), (minorProfile, "min")] {
                let rolled = (0..<12).map { template[(($0 - r) % 12 + 12) % 12] }
                scores.append(KeyScore(corr: pearson(rolled, profile), root: r, mode: mode))
            }
        }
        return scores.sorted {
            if $0.corr != $1.corr { return $0.corr > $1.corr }
            if $0.root != $1.root { return $0.root > $1.root }
            return $0.mode > $1.mode
        }
    }

    // MARK: Sung seconds and lyric coverage

    /// analyze.lyric_coverage: share of clearly sung seconds (within 20 dB of the 95th-percentile second) that have a
    /// transcribed word within a second, and the per-second sung flags.
    static func lyricCoverage(vocals: [Float], wordTimes: [Double]) -> (cover: Double, sung: [Bool]) {
        let sr = sampleRate
        let n = vocals.count / sr
        var db = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = i * sr
            var sum = 0.0
            vocals.withUnsafeBufferPointer { p in
                var j = lo
                while j < lo + sr {
                    let m = min(4096, lo + sr - j)
                    var s: Float = 0
                    vDSP_svesq(p.baseAddress! + j, 1, &s, vDSP_Length(m))
                    sum += Double(s)
                    j += m
                }
            }
            db[i] = 20 * log10((sum / Double(sr)).squareRoot() + 1e-9)
        }
        let threshold = percentile(db, 95) - 20
        let sung = db.map { $0 > threshold }
        var near = [Bool](repeating: false, count: n)
        for x in wordTimes where x.isFinite && x >= 0 {
            let s = Int(x)
            let lo = max(s - 1, 0), hi = min(s + 2, n)
            if lo < hi { for i in lo..<hi { near[i] = true } }
        }
        var both = 0, total = 0
        for i in 0..<n { if sung[i] { total += 1; if near[i] { both += 1 } } }
        return (Double(both) / Double(max(total, 1)), sung)
    }

    // MARK: Words

    /// text.strip()[-1:] in ".,?!" (an empty word counts, as in Python where "" in ".,?!" is true).
    static func endsLine(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return true }
        return ".,?!".contains(last)
    }

    // MARK: Hooks (hooks_auto.find_hooks, title evidence only)

    static let spelling: [String: String] = ["4": "for", "2": "to", "u": "you", "ur": "your", "r": "are", "n": "and", "&": "and"]

    static func normalizeWord(_ w: String) -> String {
        var kept = ""
        for ch in w.lowercased() {
            for u in ch.unicodeScalars where (u.value >= 97 && u.value <= 122) || (u.value >= 48 && u.value <= 57) || u == "&" {
                kept.unicodeScalars.append(u)
            }
        }
        return spelling[kept] ?? kept
    }

    static func titleTokens(_ title: String) -> [String] {
        var t = title
        // Remove "(...)" and "[...]" groups (shortest match), then keep the part before " - ".
        for (open, close) in [("(", ")"), ("[", "]")] {
            while let a = t.range(of: open), let b = t.range(of: close, range: a.upperBound..<t.endIndex) {
                t.replaceSubrange(a.lowerBound..<b.upperBound, with: " ")
            }
        }
        if let r = t.range(of: " - ") { t = String(t[t.startIndex..<r.lowerBound]) }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_.!?,"))
        return t.components(separatedBy: separators).map(normalizeWord).filter { !$0.isEmpty }
    }

    /// Same word allowing a misheard ending: equal, or a shared stem of 4+ letters covering most of the shorter word.
    static func alike(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = Array(a.utf8), y = Array(b.utf8)
        var k = 0
        while k < min(x.count, y.count) && x[k] == y[k] { k += 1 }
        return k >= 4 && k >= min(x.count, y.count) - 3
    }

    static func spaced(_ times: [Double], gap: Double) -> [Double] {
        var out: [Double] = []
        for t in times where out.isEmpty || t - out[out.count - 1] > gap { out.append(t) }
        return out
    }

    static func sequenceHits(_ seq: [(word: String, t: Double)], _ toks: [String], slack: Int, gaps: Int) -> [Double] {
        let n = toks.count
        var hits: [Double] = []
        for i in 0..<seq.count {
            guard alike(seq[i].word, toks[0]) else { continue }
            var j = i, k = 0, bad = 0, extra = 0
            while k < n && j < seq.count {
                if alike(seq[j].word, toks[k]) { j += 1; k += 1 }
                else if k > 0 && k < n - 1 && bad < slack { bad += 1; j += 1; k += 1 }
                else if k > 0 && extra < gaps { extra += 1; j += 1 }
                else { break }
            }
            if k == n { hits.append(seq[i].t) }
        }
        return spaced(hits, gap: 1.0)
    }

    /// Times where the title is sung (at least twice), tolerant of mishearing: a word may differ in its ending, one word of
    /// a long title may be wrong, and up to two small words may sit between title words. nil when the title is not found twice.
    static func titleHooks(words: [MashupWord], title: String) -> (times: [Double], confidence: Double)? {
        let seq = words.compactMap { w -> (word: String, t: Double)? in
            let n = normalizeWord(w.text)
            return n.isEmpty ? nil : (n, w.t)
        }
        let toks = titleTokens(title)
        guard !toks.isEmpty, !seq.isEmpty else { return nil }
        let n = toks.count
        var hits: [Double] = []
        for (slack, gaps) in [(0, 0), (n >= 3 ? 1 : 0, 0), (n >= 3 ? 1 : 0, 2)] {
            let h = sequenceHits(seq, toks, slack: slack, gaps: gaps)
            if h.count > hits.count { hits = h }
        }
        guard hits.count >= 2 else { return nil }
        return (hits, min(1.0, Double(hits.count) / 4))
    }

    // MARK: Fine chroma (clash.fine)

    static func fineChroma(bars: [MashupBar], chromaV: [Float], chromaH: [Float], vocals11: [Float], framesV: Int, framesH: Int) -> MashupFineChroma {
        // librosa.feature.rms(frame_length=512, hop_length=256, center=True, zero padding)
        let rmsFrames = 1 + vocals11.count / hop
        var rmsValues = [Float](repeating: 0, count: rmsFrames)
        var frame = [Float](repeating: 0, count: 512)
        for t in 0..<rmsFrames {
            let begin = t * hop - 256
            for i in 0..<512 {
                let j = begin + i
                frame[i] = (j >= 0 && j < vocals11.count) ? vocals11[j] : 0
            }
            var s: Float = 0
            vDSP_svesq(frame, 1, &s, 512)
            rmsValues[t] = (s / 512).squareRoot()
        }
        let n = min(framesV, framesH, rmsFrames)
        var voc: [Float] = [], harm: [Float] = [], weight: [Float] = []
        voc.reserveCapacity(bars.count * stepsPerBar * 12)
        harm.reserveCapacity(bars.count * stepsPerBar * 12)
        weight.reserveCapacity(bars.count * stepsPerBar)
        let rate = Double(chromaRate)
        for bar in bars {
            for s in 0..<stepsPerBar {
                let t0 = bar.t + bar.dur * Double(s) / Double(stepsPerBar)
                let t1 = bar.t + bar.dur * Double(s + 1) / Double(stepsPerBar)
                let f0 = max(0, min(Int(t0 * rate / Double(hop)), n - 1))
                let f1 = min(max(f0 + 1, Int(t1 * rate / Double(hop))), n)
                let count = Float(f1 - f0)
                var v = [Float](repeating: 0, count: 12), h = v
                var w: Float = 0
                for f in f0..<f1 {
                    for c in 0..<12 { v[c] += chromaV[f * 12 + c]; h[c] += chromaH[f * 12 + c] }
                    w += rmsValues[f]
                }
                for c in 0..<12 { voc.append(v[c] / count); harm.append(h[c] / count) }
                weight.append(w / count)
            }
        }
        return MashupFineChroma(stepsPerBar: stepsPerBar, steps: bars.count * stepsPerBar,
                                vocals: MashupPackedFloats(voc), harmony: MashupPackedFloats(harm), weight: MashupPackedFloats(weight))
    }

    // MARK: Envelopes (Scripts/export_mashup_fixtures.py)

    /// BS.1770 K-weighting with pyloudnorm's two stages: high shelf (+4 dB, Q 1/sqrt 2, 1500 Hz), then high pass (Q 0.5, 38 Hz).
    static func kWeightedPower(_ x: [Float], hop h: Int, frames: Int) -> [Double] {
        func biquad(_ type: String, gain g: Double, q: Double, fc: Double) -> (b: [Double], a: [Double]) {
            let a = pow(10.0, g / 40), w0 = 2 * Double.pi * fc / Double(sampleRate)
            let alpha = sin(w0) / (2 * q), c = cos(w0)
            if type == "shelf" {
                let sq = a.squareRoot()
                let b0 = a * ((a + 1) + (a - 1) * c + 2 * sq * alpha)
                let b1 = -2 * a * ((a - 1) + (a + 1) * c)
                let b2 = a * ((a + 1) + (a - 1) * c - 2 * sq * alpha)
                let a0 = (a + 1) - (a - 1) * c + 2 * sq * alpha
                let a1 = 2 * ((a - 1) - (a + 1) * c)
                let a2 = (a + 1) - (a - 1) * c - 2 * sq * alpha
                return ([b0 / a0, b1 / a0, b2 / a0], [1, a1 / a0, a2 / a0])
            }
            let b0 = (1 + c) / 2, b1 = -(1 + c), b2 = (1 + c) / 2
            let a0 = 1 + alpha, a1 = -2 * c, a2 = 1 - alpha
            return ([b0 / a0, b1 / a0, b2 / a0], [1, a1 / a0, a2 / a0])
        }
        // Both stages sample by sample, so only the running sums are kept.
        let f = biquad("shelf", gain: 4.0, q: 1 / 2.0.squareRoot(), fc: 1500), g = biquad("high", gain: 0.0, q: 0.5, fc: 38)
        var out = [Double](repeating: 0, count: frames)
        var z1 = 0.0, z2 = 0.0, w1 = 0.0, w2 = 0.0
        x.withUnsafeBufferPointer { p in
            for t in 0..<frames {
                var sum = 0.0
                for i in (t * h)..<((t + 1) * h) {
                    let v = Double(p[i])
                    let u = f.b[0] * v + z1
                    z1 = f.b[1] * v - f.a[1] * u + z2
                    z2 = f.b[2] * v - f.a[2] * u
                    let y = g.b[0] * u + w1
                    w1 = g.b[1] * u - g.a[1] * y + w2
                    w2 = g.b[2] * u - g.a[2] * y
                    sum += y * y
                }
                out[t] = sum
            }
        }
        return out
    }

    static func centiDb(_ x: Double) -> Double { (x * 100).rounded(.toNearestOrEven) / 100 }

    static func envelope(vocals channels: [[Float]], mono: [Float]) -> MashupVocalEnvelope {
        let h = envelopeHop
        let frames = mono.count / h
        var monoDb = [Double](repeating: 0, count: frames)
        var stereoDb = monoDb
        var kwDb = monoDb
        let kw = kWeightedPower(mono, hop: h, frames: frames)
        let usable = channels.map { min($0.count, frames * h) }
        for f in 0..<frames {
            var sm = 0.0
            for i in (f * h)..<((f + 1) * h) { let v = Double(mono[i]); sm += v * v }
            monoDb[f] = centiDb(20 * log10((sm / Double(h)).squareRoot() + 1e-9))
            var ss = 0.0, count = 0
            for (c, ch) in channels.enumerated() where usable[c] > f * h {
                for i in (f * h)..<min((f + 1) * h, usable[c]) { let v = Double(ch[i]); ss += v * v; count += 1 }
            }
            stereoDb[f] = centiDb(10 * log10(ss / Double(max(count, 1)) + 1e-20))
            kwDb[f] = centiDb(10 * log10(kw[f] / Double(h) + 1e-20))
        }
        // Sample-level reference: 95th percentile of the dB of every hop-th sample.
        var sampleDb: [Double] = []
        sampleDb.reserveCapacity(mono.count / h + 1)
        var i = 0
        while i < mono.count { sampleDb.append(Double(20 * log10(abs(mono[i]) + 1e-9))); i += h }
        let peakRef = percentile(sampleDb, 95)

        return MashupVocalEnvelope(hop: 0.01, frames: frames, monoDb: MashupPackedDecibels(monoDb), stereoPowerDb: MashupPackedDecibels(stereoDb),
                                   kWeightedPowerDb: MashupPackedDecibels(kwDb), samplePeakRefDb: peakRef)
    }

    /// The whole record's 10 ms levels: `mix` is the four stems' mono signals summed (float32, in stem order), of which the
    /// first `length` samples (the shortest stem) count.
    static func levelEnvelope(mix: [Float], length: Int) -> MashupLevelEnvelope {
        let h = envelopeHop
        let mixFrames = length / h
        var mixDb = [Double](repeating: 0, count: mixFrames)
        for f in 0..<mixFrames {
            var s = 0.0
            for i in (f * h)..<((f + 1) * h) { let v = Double(mix[i]); s += v * v }
            mixDb[f] = centiDb(10 * log10(s / Double(h) + 1e-20))
        }
        return MashupLevelEnvelope(hop: 0.01, frames: mixFrames, powerDb: MashupPackedDecibels(mixDb))
    }
}
