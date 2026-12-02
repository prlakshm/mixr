import Foundation

// MARK: - Two-song mashup planner (round 9 port)
//
// A straight port of the DECISION logic of the round-9 Python engine
// (portfolio-engine/work/round9: mashup.py auto_job / story / build, shape.py, fullsong.sections,
// clash.score). Rules in plain English live in round9/RULES.md; rule numbers are cited inline.
//
// Given two songs' measured analysis (MashupAnalysis.swift) it decides:
//   * which song carries the band (lead) and which is the guest            (rule 20)
//   * the shared tempo and both key moves                                  (rule 11)
//   * layer (guest voice over one band) or switch (whole records trade)    (rules 8, 19)
//   * the turns: which guest blocks go where                               (rules 2, 3)
//   * when the front voice changes hands, at line ends / phrase gaps       (rules 5, 14, 17, 18)
//   * each front voice's gain against the lead's chorus voice              (rules 4, 7)
//   * the background layer under the last chorus, and the peak moment      (rule 21)
//   * the ending: play_out / fade / ring, voice-driven when the transcript runs out (rules 12, 16, 25)
//
// Only the AUTOMATIC path is ported. The Python JOBS table's per-pair pins (`pins`, `fully_pinned`,
// `chorus_only`, `b_start`, `voice_offset_db`, `end_block`) are hand edits for specific songs and do not
// ship (PORTING_PLAN.md, item B). The round-10 gap answers are off in round 9 (ANSWERS = False) and are
// not ported. Rendering (time-stretch, stems, envelopes, drum alignment) is out of scope; where Python
// measures the RENDERED audio (vocal activity, loudness), this port measures the same source audio
// through the analysis envelope mapped by the same tempo ratio — see `StretchedClip`.
//
// Every decision carries a reason string and a confidence (AGENTS.md "Track confidence").

nonisolated enum MashupLabel: String, Codable, Sendable {
    case intro, outro, verse, verse2, pre, chorus, final, bridge
    case breakdown = "break"
    case tail, drive

    var isChorus: Bool { self == .chorus || self == .final }
    var isSung: Bool { self == .verse || self == .verse2 || self == .pre || isChorus }
    /// Labels the engine treats as body sections (fullsong.TREAT); anything else becomes "tail".
    var isTreated: Bool {
        switch self {
        case .verse, .verse2, .chorus, .final, .bridge, .breakdown, .pre, .tail, .drive: return true
        case .intro, .outro: return false
        }
    }
}

nonisolated enum MashupStyle: String, Codable, Sendable {
    /// The guest's voice sings over the lead's band.
    case layer
    /// Whole records trade places.
    case switchRecords = "switch"
}

nonisolated enum MashupEndingMode: String, Codable, Sendable {
    /// The record's own ending (with a last line) follows within 4 bars: play it to its real end.
    case playOut = "play_out"
    /// We stop mid-song: the band carries on and fades over 4 bars; the line in progress finishes.
    case fade
    /// Nothing is left to sing: the last line rings 1.5 s.
    case ring
}

nonisolated struct MashupDecisionNote: Codable, Sendable, Equatable {
    var reason: String
    /// 0…1, derived from the measurements the decision used.
    var confidence: Double
}

/// One song's sections as the engine derives them (fullsong.sections + mashup.analysed).
nonisolated struct MashupSongShape: Sendable {
    let song: MashupSongAnalysis
    /// Source bars per output bar (2 for songs over 135 BPM, felt in half time).
    let per: Int
    /// Source bar index where each 4-bar block starts.
    let starts: [Int]
    /// Label of every block, before trimming to the body.
    let fullLabels: [MashupLabel]
    /// Blocks from the first sung block to one past the last.
    let body: [Int]
    /// Body labels (intro/outro become tail).
    var labels: [MashupLabel]
    /// Section confidence: how many hook bars anchored the chorus, and whether a chorus was found.
    let sectionConfidence: Double
    /// No transcribed hook: the chorus was inferred from repetition.
    let chorusInferred: Bool

    func barOf(_ k: Int) -> Int { starts[body[k]] }
    var tempo: Double { song.bpm / Double(per) }
    /// min(grid confidence, section confidence): how far the arrangement can trust this song.
    var trust: Double { min(song.gridConfidence, sectionConfidence) }
}

nonisolated struct MashupAutoSettings: Codable, Sendable {
    var lead: String
    var guest: String
    var leadNote: MashupDecisionNote
    var bpm: Int
    var tempoNote: MashupDecisionNote
    /// Tempos (felt) of lead and guest before the move.
    var tempos: [Double]
    /// Lead key move, semitones (-1…1).
    var leadSemis: Int
    /// Guest key move, semitones (-2…2).
    var guestSemis: Int
    var keyFit: Double
    var keySour: Double
    var keyNote: MashupDecisionNote
    var style: MashupStyle
    /// "grid", "same voice", "feel", "tempo", or nil for layer.
    var switchBecause: String?
    var styleNote: MashupDecisionNote
    var voiceDistance: Double?
    var wordsPerSecond: [Double]
    var stretchNeeded: Double
    var climaxDb: [Double]
    /// Lead blocks between guest turns (2 for switch, 1 for layer).
    var aTurn: Int
    /// A layered guest sings only its choruses when it has enough of them for three turns.
    var chorusOnly: Bool
    /// Same kind of voice: the guest is heard early and quietly under the first chorus.
    var earlyLayer: Bool
    /// Layer only: the guest starts at its last pre-chorus before its first chorus.
    var guestStartBlock: Int?
}

nonisolated struct MashupTurn: Codable, Sendable {
    /// Lead body block where the turn starts.
    var leadBlock: Int
    /// Guest body blocks, in order.
    var guestBlocks: [Int]
    /// Guest bars heard (underneath) before the turn: its earlier lines build the entrance (rule 6).
    var leadInBars: Int
    /// Output seconds: the guest clip starts, the turn's planned start and end on the grid.
    var clipStart: Double
    var plannedIn: Double
    var plannedOut: Double
    /// Output seconds where the front voice changes hands.
    var handoffIn: Double
    var handoffOut: Double
    /// "line", "hook", "anchor" (transcript line ends) or "pause" (vocal gap).
    var whyIn: String
    var whyOut: String
    /// Chorus over chorus: the two voices overlap at this edge (rule 18).
    var overlapIn: Bool
    var overlapOut: Bool
    /// Guest front-voice gain against the lead's chorus voice, dB (clamped to ±8).
    var gainDb: Double
    var consonance: Double
    var sour: Double
    var note: MashupDecisionNote
}

nonisolated struct MashupSection: Codable, Sendable, Equatable {
    var label: MashupLabel
    /// Output bar.
    var start: Int
    var bars: Int
    /// "guest" when the guest is in front for this block.
    var singer: String?
    /// "guest" when the guest is layered underneath.
    var layer: String?
}

nonisolated struct MashupLayer: Codable, Sendable {
    var leadBlock: Int
    var guestBlock: Int
    var blocks: Int
    var consonance: Double
    var sour: Double
    var note: MashupDecisionNote
}

nonisolated struct MashupPeak: Codable, Sendable {
    /// Output seconds where the beat drops out.
    var t: Double
    var bars: Int
    /// Output seconds where the final chorus slams in.
    var final: Double
    /// Guest source seconds of the anchor line that is called out twice.
    var callSource: [Double]
    var note: MashupDecisionNote
}

nonisolated struct MashupEnding: Codable, Sendable {
    var mode: MashupEndingMode
    /// Lead source seconds where the planned body stops, and the record's real end.
    var sourceEnd: Double
    var recordEnd: Double
    /// Output seconds where the body (before any play-out) ends.
    var bodyEnd: Double
    /// play_out: output seconds where the record's real end lands. fade: where the line in progress ends.
    var outputEnd: Double
    /// The transcript had no word left but the lead's vocal stem was still singing (rule 25).
    var voiceDriven: Bool
    var note: MashupDecisionNote
}

nonisolated struct MashupPlan: Codable, Sendable {
    var settings: MashupAutoSettings
    /// Output bar length, seconds.
    var barSeconds: Double
    /// Source seconds per output second, lead and guest.
    var rates: [Double]
    /// Lead body blocks kept (after the ending rule).
    var blockCount: Int
    var turns: [MashupTurn]
    var sections: [MashupSection]
    var backgroundLayers: [MashupLayer]
    var peak: MashupPeak?
    var ending: MashupEnding
    /// Bars of sung teaser kept before the body (rule 15).
    var teaserBars: Int
    var guestShare: Double
    var guestLabels: [MashupLabel]
    var sectionConfidence: [Double]
    var gridConfidence: [Double]
}

nonisolated enum MashupPlannerError: Error, Equatable {
    case emptyAnalysis(String)
    case noChorus(String)
    case noSections(String)
}

nonisolated enum MashupPlanner {
    // Engine constants (mashup.py / shape.py / fullsong.py).
    static let introBars = 10        // bars before the first word
    static let backgroundGain = 0.4  // a background voice: about 8 dB under the front one
    static let gapSeconds = 0.4      // no sound and no lyric word for this long ends a phrase
    static let turnBlocks = 4        // a guest turn runs 16 bars when its story allows
    static let fadeBars = 4.0        // a record stopped mid-song fades over 4 bars
    static let holdDb = 4.0          // after the last chorus, blocks within 4 dB still belong
    static let switchVoiceDistance = 0.5
    static let hop = 0.01
    static let sampleRate = 44100.0

    struct Options: Sendable {
        /// An ear note naming the lead (Python EAR_LEAD). Never per-pair data inside the planner.
        var leadOverride: String? = nil
        /// Round 9's rule 25. False reproduces the pre-fix ending (transcript only) for regression tests.
        var voiceDrivenEnding: Bool = true
        /// Seconds the renderer's time-stretched vocals run ahead of the nominal clip timeline. Python measures
        /// vocal activity and loudness on its RENDERED clips (pedalboard / Rubber Band R3); matching 10 ms level
        /// envelopes of 24 such clips (6 pairs × lead/guest × 3 blocks) against the source put them 0–10 ms
        /// early (median 5 ms; tATu's effected vocal 20–30 ms). Re-measure against the app's stretcher once it
        /// is chosen (PORTING_PLAN Blocker 1).
        var rendererLeadSeconds: Double = 0.005
        init(leadOverride: String? = nil, voiceDrivenEnding: Bool = true, rendererLeadSeconds: Double = 0.005) {
            self.leadOverride = leadOverride
            self.voiceDrivenEnding = voiceDrivenEnding
            self.rendererLeadSeconds = rendererLeadSeconds
        }
    }

    // MARK: Numeric helpers (numpy semantics)

    /// numpy.percentile, linear interpolation.
    static func percentile(_ x: [Double], _ q: Double) -> Double {
        guard !x.isEmpty else { return .nan }
        let a = x.sorted()
        let pos = q / 100 * Double(a.count - 1)
        let lo = Int(pos.rounded(.down))
        let hi = min(lo + 1, a.count - 1)
        let f = pos - Double(lo)
        return a[lo] + (a[hi] - a[lo]) * f
    }

    static func median(_ x: [Double]) -> Double { percentile(x, 50) }

    static func mean(_ x: [Double]) -> Double { x.isEmpty ? .nan : x.reduce(0, +) / Double(x.count) }

    /// numpy.searchsorted(a, v, side="right").
    static func searchsortedRight(_ a: [Double], _ v: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let m = (lo + hi) / 2
            if a[m] <= v { lo = m + 1 } else { hi = m }
        }
        return lo
    }

    static func zscore(_ v: [Double]) -> [Double] {
        let m = mean(v)
        let sd = sqrt(v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count))
        return v.map { ($0 - m) / (sd + 1e-9) }
    }

    static func dot(_ a: [Double], _ b: [Double]) -> Double {
        var s = 0.0
        for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }
        return s
    }

    // MARK: Sections (fullsong.sections)

    struct Sections {
        var starts: [Int]
        var labels: [MashupLabel]
        var sung: [Double]
        var first: Int
        var last: Int
        var confidence: Double
        var inferred: Bool
    }

    static func sections(_ s: MashupSongAnalysis, per: Int) -> Sections {
        let bars = s.bars
        let B = 4 * per
        let ts = bars.map(\.t)
        let hook = Set(s.hooks.map { searchsortedRight(ts, $0) - 1 }).sorted()
        let phase = hook.first.map { (($0 % B) + B) % B } ?? 0
        let starts = bars.count - B >= phase ? Array(stride(from: phase, through: bars.count - B, by: B)) : []
        let nb = starts.count
        // Python's `voc + harm` concatenates the two lists: a bar's feature is its 12 vocal bins then its
        // 12 harmony bins.
        func feat(_ i: Int, harm: Bool) -> [Double] {
            var v: [Double] = []
            v.reserveCapacity((harm ? 24 : 12) * B)
            for j in i..<(i + B) {
                v += bars[j].voc
                if harm { v += bars[j].harm }
            }
            return zscore(v)
        }
        let F = starts.map { feat($0, harm: true) }
        let Fv = starts.map { feat($0, harm: false) }
        let dim = Double(12 * B), dimF = Double(24 * B)
        let sung = starts.map { i in mean((i..<(i + B)).map { bars[$0].words > 0 ? 1.0 : 0.0 }) }
        let eng = starts.map { i in sqrt(mean((i..<(i + B)).map { bars[$0].rms.sumOfSquares })) }
        var seed = starts.map { i in hook.contains { i <= $0 && $0 < i + B } }
        let inferred = !seed.contains(true)
        if inferred {
            var rep = [Double](repeating: 0, count: nb)
            for i in 0..<nb {
                var row = (0..<nb).map { j in j == i ? -1.0 : dot(Fv[i], Fv[j]) / dim }
                row.sort()
                rep[i] = mean(Array(row.suffix(3))) * (sung[i] >= 0.5 ? 1 : 0) * eng[i]
            }
            let pool = (0..<nb).filter { sung[$0] >= 0.5 }.map { rep[$0] }
            if !pool.isEmpty {
                let thr = percentile(pool, 75)
                seed = rep.map { $0 >= thr }
            }
        }
        var chorus = seed
        if seed.contains(true) {
            let seeds = (0..<nb).filter { seed[$0] }
            let level = median(seeds.map { eng[$0] })
            for i in 0..<nb {
                let sim = seeds.map { dot(Fv[i], Fv[$0]) / dim }.max() ?? -.infinity
                if sim >= 0.5 && sung[i] >= 0.4 && eng[i] >= 0.9 * level { chorus[i] = true }
            }
            // A chorus is at least 8 bars: grow short runs forward, and close one-block gaps.
            for _ in 0..<2 where nb >= 2 {
                for k in 1..<max(nb - 1, 1) where !chorus[k] && chorus[k - 1] && chorus[k + 1] && eng[k] >= 0.75 * level {
                    chorus[k] = true
                }
            }
            var k = 0
            while k < nb {
                if chorus[k] {
                    var e = k
                    while e + 1 < nb && chorus[e + 1] { e += 1 }
                    if e == k && k + 1 < nb && sung[k + 1] >= 0.3 && eng[k + 1] >= 0.75 * level {
                        chorus[k + 1] = true
                        e = k + 1
                    }
                    k = e + 1
                } else {
                    k += 1
                }
            }
        }
        let first = sung.firstIndex { $0 >= 0.4 } ?? 0
        let last = sung.lastIndex { $0 >= 0.4 } ?? (nb - 1)
        var L: [MashupLabel] = (0..<nb).map { k in
            k < first ? .intro : k > last ? .outro : chorus[k] ? .chorus : sung[k] >= 0.4 ? .verse : .breakdown
        }
        var runs: [(MashupLabel, Int, Int)] = []
        var k = 0
        while k < L.count {
            var e = k
            while e + 1 < L.count && L[e + 1] == L[k] { e += 1 }
            runs.append((L[k], k, e))
            k = e + 1
        }
        let cruns = runs.filter { $0.0 == .chorus }
        if !cruns.isEmpty {
            // The climax is the last full chorus; a short tag after it stays a tail.
            let full = cruns.filter { $0.2 - $0.1 >= 1 }.isEmpty ? cruns : cruns.filter { $0.2 - $0.1 >= 1 }
            let climax = full[full.count - 1]
            for k in climax.1...climax.2 { L[k] = .final }
            for r in cruns where r.1 > climax.2 {
                for k in r.1...r.2 { L[k] = .tail }
            }
        }
        var seen = 0, nch = 0
        let verseBlocks: [Int] = runs.first { $0.0 == .verse }.map { Array($0.1...$0.2) } ?? []
        for (idx, r) in runs.enumerated() {
            if r.0 == .chorus { nch += 1 }
            if r.0 != .verse { continue }
            let following = idx + 1 < runs.count ? runs[idx + 1].0 : nil
            var isBridge = false
            if nch >= 2 && !verseBlocks.isEmpty {
                var tot = 0.0, cnt = 0.0
                for a in r.1...r.2 {
                    for b in verseBlocks { tot += dot(F[a], F[b]) / dimF; cnt += 1 }
                }
                isBridge = tot / cnt < 0.2
            }
            seen += 1
            for k in r.1...r.2 { L[k] = isBridge ? .bridge : (seen == 1 ? .verse : .verse2) }
            if following == .chorus && !isBridge && r.2 - r.1 >= 1 { L[r.2] = .pre }
        }
        let conf = (inferred ? 0.5 : min(1, Double(hook.count) / 4)) * (0.5 + 0.5 * (cruns.isEmpty ? 0 : 1))
        return Sections(starts: starts, labels: L, sung: sung, first: first, last: last, confidence: conf, inferred: inferred)
    }

    /// mashup.analysed: the song's body blocks and labels.
    static func shape(_ s: MashupSongAnalysis) throws -> MashupSongShape {
        guard !s.bars.isEmpty else { throw MashupPlannerError.emptyAnalysis(s.id) }
        let per = s.bpm > 135 ? 2 : 1
        let sec = sections(s, per: per)
        guard !sec.starts.isEmpty else { throw MashupPlannerError.noSections(s.id) }
        let body = Array(stride(from: sec.first, to: min(sec.last + 2, sec.starts.count), by: 1))
        let labels = body.map { sec.labels[$0].isTreated ? sec.labels[$0] : .tail }
        return MashupSongShape(song: s, per: per, starts: sec.starts, fullLabels: sec.labels, body: body, labels: labels,
                               sectionConfidence: sec.confidence, chorusInferred: sec.inferred)
    }

    // MARK: Shape rules (shape.py)

    static func blockEnergy(_ s: MashupSongAnalysis, _ i: Int, _ n: Int) -> Double {
        guard i < s.bars.count else { return 0 }
        let rows = (max(i, 0)..<min(i + n, s.bars.count)).map { s.bars[$0].rms.sumOfSquares }
        return rows.isEmpty ? 0 : sqrt(mean(rows))
    }

    /// How many body blocks to keep: after the last final-chorus block keep blocks within 4 dB of it;
    /// stop at the first that falls away or has no singing (rule 16).
    static func endIndex(_ labels: [MashupLabel], _ energies: [Double]) -> Int {
        let fins = labels.indices.filter { labels[$0] == .final }
        guard let lastFin = fins.last else { return labels.count }
        let ref = median(fins.map { energies[$0] })
        var k = lastFin + 1
        while k < labels.count && labels[k] != .breakdown && 20 * log10(energies[k] / ref + 1e-9) >= -holdDb { k += 1 }
        return k
    }

    /// Output bars of sung teaser kept before the body (rule 15): the run of bars just before it where the
    /// vocal stem is clearly singing or a word was transcribed. Needs two sung bars.
    static func teaser(_ s: MashupSongAnalysis, _ i0: Int, per: Int, maxOutBars: Int) -> Int {
        guard maxOutBars > 0 else { return 0 }
        let lo = max(i0 - maxOutBars * per, 0)
        var j = i0
        while j - 1 >= lo && j - 1 < s.bars.count && (s.bars[j - 1].vact >= 0.5 || s.bars[j - 1].words > 0) { j -= 1 }
        if i0 - j < 2 { return 0 }
        return Int((Double(i0 - j) / Double(per)).rounded(.up))
    }

    /// The listener's anchor lines: the title wherever it is sung; with fewer than two, each chorus's opening.
    static func anchorTimes(_ x: MashupSongShape) -> [Double] {
        let hooks = x.song.hooks
        if hooks.count >= 2 { return hooks }
        let L = x.fullLabels
        let opens = L.indices.filter { L[$0].isChorus && ($0 == 0 || !L[$0 - 1].isChorus) }.map { x.song.t(x.starts[$0]) }
        return hooks + opens
    }

    struct Line { var start: Double; var end: Double; var anchor: Bool }

    /// Lyric lines: split at end punctuation or a pause over 1.1 s; anchor when a hook falls inside.
    static func lines(_ s: MashupSongAnalysis, hooks: [Double]) -> [Line] {
        let w = s.wordTimes
        var out: [Line] = []
        var cur: Double? = nil
        for i in w.indices {
            if cur == nil { cur = w[i] }
            let nxt = i + 1 < w.count ? w[i + 1] : w[i] + 9
            let closes = i < s.wordEndsLine.count ? s.wordEndsLine[i] : false
            if closes || nxt - w[i] > 1.1 {
                let end = min(nxt, w[i] + 0.6)
                let a = cur!
                out.append(Line(start: a, end: end, anchor: hooks.contains { a - 0.3 <= $0 && $0 <= end }))
                cur = nil
            }
        }
        return out
    }

    static func wordSpans(_ s: MashupSongAnalysis) -> [(Double, Double)] {
        let w = s.wordTimes
        return w.indices.map { i in (w[i], min(i + 1 < w.count ? w[i + 1] : w[i] + 0.6, w[i] + 0.6)) }
    }

    /// Where the voice last sings before `until` (10 ms steps, relative threshold).
    static func lastVoice(_ s: MashupSongAnalysis, until: Double) -> Double {
        let env = s.vocalEnvelope.monoDb.values
        let n = min(env.count, Int(until / hop))
        let d = Array(env[0..<max(n, 0)])
        let loud = d.filter { $0 > -70 }
        guard !loud.isEmpty else { return until }
        let thr = percentile(loud, 90) - 18
        guard let i = d.lastIndex(where: { $0 > thr }) else { return until }
        return Double(i + 1) * hop
    }

    /// End (source seconds) of the line in progress at `srcT` if it ends within `maxS`; with no
    /// transcribed line there, the voice runs to its next 0.25 s breath (rule 25).
    static func lineThrough(_ s: MashupSongAnalysis, _ srcT: Double, maxS: Double) -> Double {
        for l in lines(s, hooks: []) where l.start < srcT && srcT < l.end {
            return l.end - srcT <= maxS ? l.end : srcT
        }
        let env = s.vocalEnvelope.monoDb.values
        let i0 = Int(srcT / hop)
        let i1 = min(Int((srcT + maxS) / hop), env.count)
        guard i1 - i0 > 1 else { return srcT }
        let ref = s.vocalEnvelope.samplePeakRefDb
        let on = (i0..<i1).map { env[$0] > ref - 30 }
        guard on.prefix(5).contains(true) else { return srcT }
        var gap = 0
        for (k, v) in on.enumerated() {
            gap = v ? 0 : gap + 1
            if gap >= 25 { return srcT + Double(k - 24) * hop }
        }
        return srcT + Double(on.count) * hop
    }

    // MARK: Key consonance (clash.score)

    static let interval: [Double] = [1.0, -1.0, 0.15, 0.55, 0.55, 0.45, -0.8, 0.85, 0.5, 0.55, 0.15, -0.65]
    static func cons(_ v: Int, _ h: Int) -> Double { interval[((v - h) % 12 + 12) % 12] }

    /// Vocal-weighted consonance of `guest`'s voice (from bar vi, shifted vshift) over `lead`'s harmony
    /// (from bar ii, shifted ishift) across n bars, and the share of sung time on a sour note.
    static func score(voice V: MashupFineChroma, harmony I: MashupFineChroma, vi: Int, vper: Int, vshift: Int,
                      ii: Int, iper: Int, ishift: Int, n: Int = 8) -> (consonance: Double, sour: Double) {
        let voc = V.vocals.values, vw = V.weight.values, harm = I.harmony.values
        let steps = V.stepsPerBar
        let nv = voc.count / 12, nh = harm.count / 12
        let pos = vw.filter { $0 > 0 }.map(Double.init)
        let floor = pos.isEmpty ? 1 : percentile(pos, 40)
        var total = 0.0, weight = 0.0, sour = 0.0, sung = 0.0
        let perBar = 16
        for k in 0..<(n * perBar) {
            let p = Double(k) / Double(perBar)
            let vs = Int((Double(vi) + p * Double(vper)) * Double(steps))
            let hs = Int((Double(ii) + p * Double(iper)) * Double(I.stepsPerBar))
            if vs >= nv || hs >= nh || vs < 0 || hs < 0 || Double(vw[vs]) < floor { continue }
            var v = [Float](repeating: 0, count: 12), h = [Float](repeating: 0, count: 12)
            for c in 0..<12 {
                let x = voc[vs * 12 + c], y = harm[hs * 12 + c]
                v[((c + vshift) % 12 + 12) % 12] = x * x
                h[((c + ishift) % 12 + 12) % 12] = y * y
            }
            let vsum = v.reduce(0, +) + 1e-9, hsum = h.reduce(0, +) + 1e-9
            for c in 0..<12 { v[c] /= vsum; h[c] /= hsum }
            var c = 0.0
            for a in 0..<12 {
                var row = 0.0
                for b in 0..<12 { row += cons(a, b) * Double(h[b]) }
                c += Double(v[a]) * row
            }
            total += c * Double(vw[vs])
            weight += Double(vw[vs])
            sung += 1
            let note = v.indices.max { v[$0] < v[$1] || (v[$0] == v[$1] && $0 > $1) }!
            let top = h.indices.max { h[$0] < h[$1] || (h[$0] == h[$1] && $0 > $1) }!
            if cons(note, top) < -0.5 { sour += 1 }
        }
        return (total / (weight + 1e-9), sour / (sung + 1e-9))
    }

    // MARK: Pair settings (mashup.auto_job)

    static func climaxDb(_ x: MashupSongShape) -> Double {
        let e = x.labels.indices.map { blockEnergy(x.song, x.barOf($0), 4 * x.per) }
        let f = x.labels.indices.filter { x.labels[$0] == .final }.map { e[$0] }
        return f.isEmpty ? 0 : 20 * log10(mean(f) / median(e))
    }

    /// Sung words per second across the song's choruses.
    static func density(_ x: MashupSongShape) -> Double {
        var secs = 0.0, n = 0
        for k in x.labels.indices where x.labels[k].isChorus {
            let a = x.song.t(x.barOf(k)), b = x.song.t(x.barOf(k) + 4 * x.per)
            secs += b - a
            n += x.song.wordTimes.filter { $0 >= a && $0 < b }.count
        }
        return secs > 0 ? Double(n) / secs : 0
    }

    static func voiceDistance(_ a: MashupSongAnalysis, _ b: MashupSongAnalysis) -> Double? {
        guard let ta = a.vocalTimbre, let tb = b.vocalTimbre, ta.mean.count == tb.mean.count, ta.mean.count > 1 else { return nil }
        var s = 0.0
        for i in 1..<ta.mean.count {
            let z = (ta.mean[i] - tb.mean[i]) / (0.5 * (ta.std[i] + tb.std[i]) + 1e-9)
            s += z * z
        }
        return sqrt(s) / sqrt(Double(ta.mean.count - 1))
    }

    static func autoSettings(_ a: MashupSongAnalysis, _ b: MashupSongAnalysis, options: Options = Options()) throws
        -> (settings: MashupAutoSettings, lead: MashupSongShape, guest: MashupSongShape) {
        var A = try shape(a), B = try shape(b)
        let ta = A.trust, tb = B.trust
        let ca0 = climaxDb(A), cb0 = climaxDb(B)
        var leadReason: String
        if tb > ta + 0.05 || (abs(tb - ta) <= 0.05 && cb0 > ca0) {
            swap(&A, &B)
            leadReason = tb > ta + 0.05
                ? "\(A.song.id) has the more reliable grid (trust \(fmt(tb)) vs \(fmt(ta)))"
                : "trust tie (\(fmt(tb)) vs \(fmt(ta))): \(A.song.id) has the bigger climax (\(fmt(cb0)) vs \(fmt(ca0)) dB)"
        } else {
            leadReason = ta > tb + 0.05
                ? "\(A.song.id) has the more reliable grid (trust \(fmt(ta)) vs \(fmt(tb)))"
                : "trust tie (\(fmt(ta)) vs \(fmt(tb))): \(A.song.id) has the bigger climax (\(fmt(ca0)) vs \(fmt(cb0)) dB)"
        }
        if let o = options.leadOverride, o == B.song.id {
            swap(&A, &B)
            leadReason = "ear note picks \(A.song.id) as lead (automatic choice was \(B.song.id): \(leadReason))"
        }
        guard let ca = A.labels.firstIndex(where: \.isChorus) else { throw MashupPlannerError.noChorus(A.song.id) }
        guard let cb = B.labels.firstIndex(where: \.isChorus) else { throw MashupPlannerError.noChorus(B.song.id) }
        let ea = A.tempo, eb = B.tempo
        let bpm = Int(sqrt(ea * eb).rounded(.toNearestOrEven))
        var best: (v: Double, L: Int, G: Int, c: Double, sour: Double)? = nil
        var scores: [Double] = []
        for L in -1...1 {
            for G in -2...2 where abs(L) + abs(G) <= 2 {
                let (c, sour) = score(voice: B.song.fineChroma, harmony: A.song.fineChroma, vi: B.barOf(cb), vper: B.per,
                                      vshift: G - L, ii: A.barOf(ca), iper: A.per, ishift: 0, n: 8)
                let v = c - 0.015 * Double(abs(L) + abs(G))
                scores.append(v)
                if best == nil || v > best!.v { best = (v, L, G, c, sour) }
            }
        }
        let key = best!
        let runnerUp = scores.sorted(by: >).dropFirst().first ?? key.v
        let dens = [density(A), density(B)]
        let stretch = sqrt(max(ea, eb) / min(ea, eb)) - 1
        let minGrid = min(A.song.gridConfidence, B.song.gridConfidence)
        let vd = minGrid < 0.9 ? nil : voiceDistance(A.song, B.song)
        let why: String?
        if minGrid < 0.9 { why = "grid" }
        else if let vd, vd < switchVoiceDistance { why = "same voice" }
        else if dens.max()! / max(dens.min()!, 1e-6) >= 1.5 { why = "feel" }
        else if stretch > 0.08 { why = "tempo" }
        else { why = nil }
        let style: MashupStyle = why == nil ? .layer : .switchRecords
        let pre = (0..<cb).filter { B.labels[$0] == .pre }
        let enough = B.labels.filter(\.isChorus).count >= 3 * turnBlocks
        let styleReason: String
        switch why {
        case "grid": styleReason = "switch: a beat grid is untrusted (\(fmt(minGrid)) < 0.9), never sing over a band we can't lock to"
        case "same voice": styleReason = "switch: the voices blur (timbre distance \(fmt(vd ?? 0)) < 0.5)"
        case "feel": styleReason = "switch: vocal densities clash (\(fmt(dens[0])) vs \(fmt(dens[1])) words/s)"
        case "tempo": styleReason = "switch: meeting tempo would stretch a song \(fmt(stretch * 100))% (> 8%)"
        default:
            styleReason = "layer: grids trusted, voices distinct" + (vd == nil ? " (no timbre measured: same-voice check skipped)" : " (timbre distance \(fmt(vd!)))")
                + ", densities compatible, stretch \(fmt(stretch * 100))%"
        }
        let keyConf = min(A.song.key?.confidence ?? 0.5, B.song.key?.confidence ?? 0.5)
        let settings = MashupAutoSettings(
            lead: A.song.id, guest: B.song.id,
            leadNote: MashupDecisionNote(reason: leadReason, confidence: A.trust),
            bpm: bpm,
            tempoNote: MashupDecisionNote(reason: "geometric mean of \(fmt(ea)) and \(fmt(eb)) BPM; each song stretched \(fmt(stretch * 100))%",
                                          confidence: minGrid),
            tempos: [ea, eb],
            leadSemis: key.L, guestSemis: key.G, keyFit: key.c, keySour: key.sour,
            keyNote: MashupDecisionNote(reason: "best first-chorus consonance \(fmt(key.c)) (sour \(fmt(key.sour))), margin \(fmt(key.v - runnerUp)) over the next move",
                                        confidence: keyConf),
            style: style, switchBecause: why,
            styleNote: MashupDecisionNote(reason: styleReason, confidence: min(A.trust, B.trust) * (vd == nil && why == nil ? 0.5 : 1)),
            voiceDistance: vd, wordsPerSecond: dens, stretchNeeded: stretch, climaxDb: [climaxDb(A), climaxDb(B)],
            aTurn: style == .switchRecords ? 2 : 1,
            chorusOnly: style == .layer && enough,
            earlyLayer: why == "same voice",
            guestStartBlock: style == .layer ? pre.last : nil)
        return (settings, A, B)
    }

    static func fmt(_ x: Double) -> String { String(format: "%.2f", x) }

    // MARK: Story (mashup.story, automatic path)

    static func contiguous(_ labels: [MashupLabel], _ r: Int) -> [Int] {
        let ok = Set(labels.indices.filter { labels[$0].isChorus })
        return ok.sorted().filter { k in (0..<r).allSatisfy { ok.contains(k + $0) } }
    }

    /// Both songs go forward in their own order (rule 2); turns are up to 16 bars (rule 3).
    static func story(_ job: MashupAutoSettings, lead: MashupSongShape, guest: MashupSongShape) -> [(Int, [Int])] {
        let lab = lead.labels, glab = guest.labels
        guard let fc = lab.firstIndex(where: \.isChorus) else { return [] }
        var k = fc
        while k + 1 < lab.count && lab[k + 1].isChorus { k += 1 }  // the last block of the first chorus
        let fin = lab.firstIndex(of: .final) ?? lab.count
        var allowed = glab.indices.filter { i in (job.chorusOnly ? glab[i].isChorus : glab[i].isSung) || i == job.guestStartBlock }
        allowed = allowed.filter { $0 >= (job.guestStartBlock ?? 0) }
        var out: [(Int, [Int])] = []
        var ptr = 0
        func take(_ n: Int, _ floor: Int) -> [Int] {
            while ptr < allowed.count && allowed[ptr] <= floor { ptr += 1 }
            var got: [Int] = []
            while ptr < allowed.count && got.count < n && (got.isEmpty || allowed[ptr] == got[got.count - 1] + 1) {
                got.append(allowed[ptr]); ptr += 1
            }
            return got
        }
        var last = -1
        while k < fin {
            let room = fin - k
            if room <= 0 { k += 1; continue }
            let got = take(min(turnBlocks, room), last)
            if got.isEmpty { break }
            out.append((k, got)); last = got[got.count - 1]; k += got.count + job.aTurn
        }
        let nf = lab.filter { $0 == .final }.count
        if nf >= 2 && job.style == .layer {  // a switch pair ends on one record
            let want = max(1, nf / 3)
            var got = take(want, last)
            if got.isEmpty {  // hooks may come back, as long as they aren't the turn just heard
                let recent = Set(out.last?.1 ?? [])
                let again = contiguous(glab, want).filter { c in !(0..<want).contains { recent.contains(c + $0) } }
                got = again.first.map { Array($0..<($0 + want)) } ?? []
            }
            if !got.isEmpty { out.append((fin + nf / 2, got)) }
        }
        return out
    }

    // MARK: Voice measurements on the stretched clip (mashup.activity / loudness / with_words / phrase_gap)

    /// A clip of `nsrc` source bars from bar `i`, rendered to exactly `target` output seconds. Python measures
    /// the stretched audio; this port reads the source envelope over the span each 10 ms output frame plays
    /// (time-stretch keeps levels; pitch moves of ≤2 st barely move them). Measured against round 9's renders:
    /// transcript-derived handoffs agree within 5 ms, activity-derived ("pause") ones within 40 ms, voice
    /// gains within 0.45 dB.
    struct StretchedClip {
        let srcStart: Double
        let clipRate: Double
        let frames: Int
        /// Output seconds the renderer's stretched audio runs ahead of the nominal clip timeline.
        let rendererLead: Double
        /// Level (dB, power scale) of output frame k: the mean power of the source span that frame plays,
        /// weighted by overlap with each 10 ms source frame. `env` holds 10·log10(power) per source frame
        /// (20·log10(rms) is the same scale).
        func level(_ env: [Double], _ k: Int, silent: Double) -> Double {
            let s0 = (srcStart + (Double(k) * hop + rendererLead) * clipRate) / hop
            let s1 = (srcStart + (Double(k + 1) * hop + rendererLead) * clipRate) / hop
            var j = Int(s0.rounded(.down)), acc = 0.0, w = 0.0
            while Double(j) < s1 {
                let ov = min(s1, Double(j + 1)) - max(s0, Double(j))
                if ov > 0 {
                    let db = j >= 0 && j < env.count ? env[j] : silent
                    acc += ov * pow(10, db / 10); w += ov
                }
                j += 1
            }
            return w > 0 ? 10 * log10(max(acc / w, 1e-30)) : silent
        }
    }

    static func clip(_ s: MashupSongAnalysis, from i: Int, nsrc: Int, target: Double, rendererLead: Double) -> StretchedClip {
        let a = s.t(i), b = s.t(i + nsrc)
        let samples = Int((target * sampleRate).rounded(.toNearestOrEven))
        return StretchedClip(srcStart: a, clipRate: (b - a) / target, frames: samples / Int(hop * sampleRate), rendererLead: rendererLead)
    }

    /// mashup.activity: where a voice is singing, at 10 ms steps, over output frames lo..<hi of the clip.
    static func activity(_ s: MashupSongAnalysis, _ c: StretchedClip, _ lo: Int = 0, _ hi: Int? = nil) -> [Bool] {
        let env = s.vocalEnvelope.monoDb.values
        let hi = hi ?? c.frames
        let d = (lo..<max(hi, lo)).map { c.level(env, $0, silent: -180) }
        let loud = d.filter { $0 > -70 }
        guard !loud.isEmpty else { return [Bool](repeating: false, count: d.count) }
        let thr = percentile(loud, 90) - 18
        var a = d.map { $0 > thr }
        let n = a.count, gap = Int(0.12 / hop)
        var k = 0
        while k < n {  // close breaths inside a phrase
            if !a[k] {
                var e = k
                while e < n && !a[e] { e += 1 }
                if 0 < k && e < n && e - k < gap { for q in k..<e { a[q] = true } }
                k = e
            }
            k += 1
        }
        return a
    }

    /// Mark lyric words as singing too (a soft word tail is still a word).
    static func withWords(_ act: [Bool], _ s: MashupSongAnalysis, src0: Double, rate: Double, out0: Double, clip0: Double) -> [Bool] {
        var a = act
        for (ws, we) in wordSpans(s) {
            let i = Int((out0 + (ws - src0) / rate - clip0) / hop)
            let j = Int((out0 + (we - src0) / rate - clip0) / hop) + 1
            if j > 0 && i < a.count {
                let lo = max(i, 0), hi = min(j, a.count)
                if lo < hi { for q in lo..<hi { a[q] = true } }
            }
        }
        return a
    }

    /// BS.1770 integrated loudness (pyloudnorm gating) of the voice in output frames lo..<hi of the clip,
    /// over its singing frames only (mashup.loudness).
    static func loudness(_ s: MashupSongAnalysis, _ c: StretchedClip, _ lo: Int, _ hi: Int) -> Double {
        let act = activity(s, c, lo, hi)
        let kw = s.vocalEnvelope.kWeightedPowerDb.values
        var p: [Double] = []
        for (q, on) in act.enumerated() where on {
            p.append(pow(10, c.level(kw, lo + q, silent: -200) / 10))
        }
        guard Double(p.count) * hop * sampleRate > sampleRate else { return -70 }
        let T = Double(p.count) * hop
        let nBlocks = Int(((T - 0.4) / 0.1).rounded(.toNearestOrEven)) + 1
        var z: [Double] = []
        for j in 0..<max(nBlocks, 0) {
            let a = 10 * j, b = min(10 * j + 40, p.count)
            var sum = 0.0
            if a < b { for q in a..<b { sum += p[q] } }
            z.append(sum / 40)
        }
        let l = z.map { -0.691 + 10 * log10($0) }
        let gatedA = z.indices.filter { l[$0] >= -70 }
        guard !gatedA.isEmpty else { return -.infinity }
        let gammaR = -0.691 + 10 * log10(mean(gatedA.map { z[$0] })) - 10
        let gated = z.indices.filter { l[$0] > gammaR && l[$0] >= -70 }
        guard !gated.isEmpty else { return -.infinity }
        return -0.691 + 10 * log10(mean(gated.map { z[$0] }))
    }

    /// First moment in [lo, hi] after which this voice is silent for 0.4 s (`silence` true); with none, the
    /// start of the longest pause between lyric words (rule 14).
    static func phraseGap(_ act: [Bool], t0: Double, lo: Double, hi: Double, words: [Bool]) -> (t: Double, silence: Bool) {
        let i0 = max(Int((lo - t0) / hop), 0), i1 = min(Int((hi - t0) / hop), act.count)
        let need = Int(gapSeconds / hop)
        if i0 < i1 {
            for i in i0..<i1 where !act[i..<min(i + need, act.count)].contains(true) { return (t0 + Double(i) * hop, true) }
        }
        if i1 <= i0 { return (lo, false) }
        let a = words
        var best = 0, bi = i0, k = i0
        while k < i1 {
            if !a[k] {
                var e = k
                while e < a.count && !a[e] { e += 1 }
                if e - k > best { best = e - k; bi = k }
                k = e
            }
            k += 1
        }
        return (t0 + Double(bi) * hop, false)
    }

    /// Hand off at the end of the lyric line nearest the planned moment. An anchor line always finishes first,
    /// and a handoff never lands just before one (rule 17).
    static func lineEnd(_ lns: [Line], src0: Double, rate: Double, out0: Double, target: Double, lo: Double, hi: Double,
                        hookHi: Double, leadIn: Double) -> (Double, String)? {
        let L = lns.map { (out0 + ($0.start - src0) / rate, out0 + ($0.end - src0) / rate, $0.anchor) }
        for (s, e, h) in L where h && s < target && target < e && e <= hookHi { return (e + 0.05, "hook") }
        func wait(_ e: Double) -> (Double, String) {
            let nxt = L.filter { $0.2 && e - 0.05 <= $0.0 && $0.0 < e + leadIn }.map(\.1)
            return nxt.isEmpty ? (e, "line") : (nxt.max()!, "anchor")
        }
        for (s, e, h) in L where h && target <= s && s < target + leadIn && e <= hookHi { return (e + 0.05, "anchor") }
        let ends = L.filter { x in lo <= x.1 && x.1 <= hi && !L.contains { $0.2 && $0.0 < x.1 && x.1 < $0.1 } }
            .map { wait($0.1) }.filter { $0.0 <= hookHi }
        guard var best = ends.first else { return nil }
        for w in ends.dropFirst() where abs(w.0 - target) < abs(best.0 - target) { best = w }
        return (best.0 + 0.05, best.1)
    }

    // MARK: The plan (mashup.build, decisions only)

    static func plan(_ a: MashupSongAnalysis, _ b: MashupSongAnalysis, options: Options = Options()) throws -> MashupPlan {
        let (job, leadShape, guest) = try autoSettings(a, b, options: options)
        var lead = leadShape
        let ls = lead.song, gs = guest.song
        let bar = 240.0 / Double(job.bpm)
        let rateLead = ls.barSeconds * Double(lead.per) / bar
        let rateGuest = gs.barSeconds * Double(guest.per) / bar
        let lab0 = lead.labels
        var n = lab0.count
        let fin = lab0.firstIndex(of: .final) ?? n
        let nf = lab0.filter { $0 == .final }.count
        n = min(n, endIndex(Array(lab0[0..<n]), (0..<n).map { blockEnergy(ls, lead.barOf($0), 4 * lead.per) }))
        let plan = story(job, lead: lead, guest: guest).filter { $0.0 < n }
        let runs = plan.map { ($0.0, $0.0 + $0.1.count) }
        let switching = job.style == .switchRecords
        if !switching {  // the band stays up under every turn, so a verse slot never sags
            lead.labels = lab0.indices.map { i in runs.contains { $0.0 <= i && i < $0.1 } && !lab0[i].isChorus ? .drive : lab0[i] }
        }
        let T0 = Double(introBars) * bar
        // The lead's voice across the body, at the shared tempo.
        let srcLead0 = ls.t(lead.barOf(0))
        let rawA = clip(ls, from: lead.barOf(0), nsrc: 4 * n * lead.per, target: 4 * Double(n) * bar, rendererLead: options.rendererLeadSeconds)
        let actA = withWords(activity(ls, rawA), ls, src0: srcLead0, rate: rateLead, out0: T0, clip0: T0)
        let wordsA = withWords([Bool](repeating: false, count: actA.count), ls, src0: srcLead0, rate: rateLead, out0: T0, clip0: T0)
        let linesA = lines(ls, hooks: anchorTimes(lead))
        let linesB = lines(gs, hooks: anchorTimes(guest))
        // Levels: every front voice matches the lead's chorus voice (rule 7).
        let blockFrames = { (q: Int) -> (Int, Int) in
            (Int(4 * Double(q) * bar * sampleRate) / 441, Int(4 * Double(q + 1) * bar * sampleRate) / 441)
        }
        let chorusLevels = lab0[0..<n].indices.filter { lab0[$0].isChorus }.map { q -> Double in
            let (f0, f1) = blockFrames(q)
            return loudness(ls, rawA, f0, min(f1, rawA.frames))
        }
        let target = median(chorusLevels)
        let leadInSeconds = bar
        var turns: [MashupTurn] = []
        for (idx, (k, gsBlocks)) in plan.enumerated() {
            let r = gsBlocks.count
            var P = idx == 0 ? 4 : 2
            while P > 0 && guest.barOf(gsBlocks[0]) < P * guest.per { P -= 1 }
            let nout = P + 4 * r + 3
            let src = guest.barOf(gsBlocks[0]) - P * guest.per
            let clipB = clip(gs, from: src, nsrc: nout * guest.per, target: Double(nout) * bar, rendererLead: options.rendererLeadSeconds)
            let start = T0 + Double(4 * k - P) * bar
            let S = T0 + Double(4 * k) * bar, E = T0 + Double(4 * (k + r)) * bar
            let src0 = gs.t(src)
            let actB = withWords(activity(gs, clipB), gs, src0: src0, rate: rateGuest, out0: start, clip0: start)
            let wordsB = withWords([Bool](repeating: false, count: actB.count), gs, src0: src0, rate: rateGuest, out0: start, clip0: start)
            // At the end of a line (a hook line always finishes), near the planned moment; else a phrase gap.
            // Confidence follows the evidence: a transcript line end is as good as the transcript's coverage;
            // a measured 0.4 s silence is direct evidence; the longest pause between words leans on the transcript.
            var tin = lineEnd(linesA, src0: srcLead0, rate: rateLead, out0: T0, target: S, lo: S - bar, hi: S + bar, hookHi: S + 3 * bar, leadIn: leadInSeconds)
                .map { ($0.0, $0.1, ls.lyricCoverage ?? 0.5) }
            var tout = lineEnd(linesB, src0: src0, rate: rateGuest, out0: start, target: E, lo: E - bar, hi: E + bar, hookHi: E + 2 * bar, leadIn: leadInSeconds)
                .map { ($0.0, $0.1, gs.lyricCoverage ?? 0.5) }
            if tin == nil {
                let g = phraseGap(actA, t0: T0, lo: S - bar, hi: S + bar, words: wordsA)
                tin = (g.t, "pause", g.silence ? 1.0 : (ls.lyricCoverage ?? 0.5))
            }
            if tout == nil {
                let g = phraseGap(actB, t0: start, lo: E - bar, hi: E + bar, words: wordsB)
                tout = (g.t, "pause", g.silence ? 1.0 : (gs.lyricCoverage ?? 0.5))
            }
            let g0 = Int(Double(P) * bar * sampleRate) / 441, g1 = Int(Double(P + 4 * r) * bar * sampleRate) / 441
            let lv = loudness(gs, clipB, g0, min(g1, clipB.frames))
            let gainDb = max(-8, min(8, target - lv))
            let ke = min(k + r, n - 1)
            let cocIn = lab0[k].isChorus && guest.labels[gsBlocks[0]].isChorus
            let cocOut = lab0[ke].isChorus && guest.labels[gsBlocks[r - 1]].isChorus
            let fit = score(voice: gs.fineChroma, harmony: ls.fineChroma, vi: guest.barOf(gsBlocks[0]), vper: guest.per, vshift: job.guestSemis,
                            ii: lead.barOf(k), iper: lead.per, ishift: job.leadSemis, n: 4 * r)
            let conf = min(lead.sectionConfidence, guest.sectionConfidence, tin!.2, tout!.2)
            turns.append(MashupTurn(
                leadBlock: k, guestBlocks: gsBlocks, leadInBars: P, clipStart: start, plannedIn: S, plannedOut: E,
                handoffIn: tin!.0, handoffOut: tout!.0, whyIn: tin!.1, whyOut: tout!.1, overlapIn: cocIn, overlapOut: cocOut,
                gainDb: gainDb, consonance: fit.consonance, sour: fit.sour,
                note: MashupDecisionNote(
                    reason: "guest blocks \(gsBlocks) over lead block \(k): in at a \(tin!.1) end, out at a \(tout!.1) end"
                        + (cocIn || cocOut ? "; chorus over chorus overlaps" : "; clean handoffs (rule 18)")
                        + "; voice level \(fmt(lv)) LUFS vs lead chorus \(fmt(target))",
                    confidence: conf)))
        }
        // Sections as rendered.
        var seq = (0..<n).map { MashupSection(label: lead.labels[$0], start: introBars + 4 * $0, bars: 4, singer: nil, layer: nil) }
        for tr in turns {
            for d in 0..<tr.guestBlocks.count where tr.leadBlock + d < seq.count { seq[tr.leadBlock + d].singer = "guest" }
        }
        // The other song underneath (BG below the front voice): under the last chorus, and early for twin voices.
        var layers: [MashupLayer] = []
        let used = Set(plan.flatMap(\.1))
        func background(_ at: Int, _ r: Int, _ pool: [Int], _ why: String) {
            guard !pool.isEmpty else { return }
            func fit(_ c: Int) -> (consonance: Double, sour: Double) {
                score(voice: gs.fineChroma, harmony: ls.fineChroma, vi: guest.barOf(c), vper: guest.per, vshift: job.guestSemis,
                      ii: lead.barOf(at), iper: lead.per, ishift: job.leadSemis, n: 4 * r)
            }
            var c = pool[0], fc = fit(pool[0])
            for p in pool.dropFirst() { let f = fit(p); if f.consonance > fc.consonance { c = p; fc = f } }
            guard fc.sour <= 0.2 else { return }
            layers.append(MashupLayer(leadBlock: at, guestBlock: c, blocks: r, consonance: fc.consonance, sour: fc.sour,
                                      note: MashupDecisionNote(reason: "\(why): guest chorus \(c) is the most consonant (sour \(fmt(fc.sour)) ≤ 0.2)",
                                                               confidence: min(lead.sectionConfidence, guest.sectionConfidence))))
            for d in 0..<r where at + d < seq.count { seq[at + d].layer = "guest" }
        }
        let firstB = plan.first { $0.0 >= fin }?.0 ?? (fin + nf)
        var spots = fin + 1 < firstB ? Array((fin + 1)..<firstB) : []
        if spots.isEmpty {
            spots = Array((fin + nf / 2)..<max(fin + nf, fin + nf / 2)).filter { k in !runs.contains { $0.0 <= k && k < $0.1 } }
        }
        spots = spots.filter { $0 < n }
        if !spots.isEmpty && nf >= 2 && !switching {
            let r = spots.count
            let all = contiguous(guest.labels, r)
            let fresh = all.filter { c in !(0..<r).contains { used.contains(c + $0) } }
            background(spots[0], r, fresh.isEmpty ? all : fresh, "under the last chorus")
        }
        if job.earlyLayer, let fc = lab0.firstIndex(where: \.isChorus) {
            let all = contiguous(guest.labels, 2)
            let fresh = all.filter { c in !(0..<2).contains { used.contains(c + $0) } }
            background(fc, 2, fresh.isEmpty ? all : fresh, "early, under the first chorus (twin voices)")
        }
        // Peak moment, once (rule 21).
        var peak: MashupPeak? = nil
        let nearFinal = runs.contains { r in [fin - 1, fin].contains { r.0 <= $0 && $0 < r.1 } }
        if fin < n && !nearFinal && ls.hooks.count >= 2 && gs.hooks.count >= 2 {
            var cand = linesB.filter { $0.anchor && 1.0 <= $0.end - $0.start && $0.end - $0.start <= 4.0 }.map { ($0.start, $0.end) }
            if cand.isEmpty { cand = gs.hooks.map { ($0, $0 + 2.5) } }
            let pw = gs.vocalEnvelope.stereoPowerDb.values
            func vrms(_ x: (Double, Double)) -> Double {
                let i0 = Int(x.0 / hop), i1 = min(Int(x.1 / hop), pw.count)
                guard i0 < i1 else { return 0 }
                return (i0..<i1).reduce(0.0) { $0 + pow(10, pw[$1] / 10) } / Double(i1 - i0)
            }
            var call = cand[0]
            for c in cand.dropFirst() where vrms(c) > vrms(call) { call = c }
            let Lc = (call.1 - call.0 + 0.15) / rateGuest
            let D = Int(max(1, min(4, ((2 * Lc + 0.2) / bar).rounded(.up))))
            let Sf = T0 + 4 * Double(fin) * bar
            peak = MashupPeak(t: Sf - Double(D) * bar, bars: D, final: Sf, callSource: [call.0, call.1],
                              note: MashupDecisionNote(reason: "both songs have anchor lines and no turn sits at the final chorus: the guest's loudest anchor line is called twice over a \(D)-bar drop",
                                                       confidence: min(lead.sectionConfidence, guest.sectionConfidence)))
        }
        let P = teaser(ls, lead.barOf(0), per: lead.per, maxOutBars: introBars - 4)
        let ending = endingDecision(ls, srcEnd: srcLead0 + 4 * Double(n) * bar * rateLead, rate: rateLead, bar: bar,
                                    bodyEnd: Double(introBars + 4 * n) * bar, voiceDriven: options.voiceDrivenEnding)
        let guestBars = plan.reduce(0) { $0 + 4 * $1.1.count }
        return MashupPlan(settings: job, barSeconds: bar, rates: [rateLead, rateGuest], blockCount: n, turns: turns, sections: seq,
                          backgroundLayers: layers, peak: peak, ending: ending, teaserBars: P,
                          guestShare: Double(guestBars) / Double(4 * n), guestLabels: guest.labels,
                          sectionConfidence: [lead.sectionConfidence, guest.sectionConfidence],
                          gridConfidence: [ls.gridConfidence, gs.gridConfidence])
    }

    /// The ending (rules 12, 16, 25). If the record's own ending, with a line left to sing, comes within 4 bars,
    /// it plays out; if we stop mid-song with a line left, the band fades and the line finishes; otherwise the
    /// last line rings. The voice decides, not only the transcript: when no word is left but the lead's vocal
    /// stem still sings past the stop, a line is left (round 9's fix for Whisper missing sustained last lines).
    static func endingDecision(_ s: MashupSongAnalysis, srcEnd: Double, rate: Double, bar: Double, bodyEnd: Double,
                               voiceDriven: Bool) -> MashupEnding {
        let recEnd = s.duration
        var left = wordSpans(s).contains { $0.0 >= srcEnd - 0.05 }
        var byVoice = false
        var voiceConf = 0.0
        if !left && voiceDriven {
            let lastSung = lastVoice(s, until: recEnd)
            if lastSung > srcEnd + 0.1 {
                left = true; byVoice = true
                // How clearly the vocal stem sings across the bars from the stop to its last sung frame.
                let ts = s.bars.map(\.t)
                let b0 = max(searchsortedRight(ts, srcEnd) - 1, 0), b1 = min(max(searchsortedRight(ts, lastSung) - 1, b0), s.bars.count - 1)
                voiceConf = b0 <= b1 ? max(0, min(1, mean((b0...b1).map { s.bars[$0].vact }))) : 0
            }
        }
        let transcriptConf = s.lyricCoverage ?? 0.5
        if left && (recEnd - srcEnd) / rate <= 4 * bar {
            return MashupEnding(mode: .playOut, sourceEnd: srcEnd, recordEnd: recEnd, bodyEnd: bodyEnd,
                                outputEnd: bodyEnd + (recEnd - srcEnd) / rate, voiceDriven: byVoice,
                                note: MashupDecisionNote(reason: "the record's own ending is \(fmt((recEnd - srcEnd) / rate)) s away (≤ 4 bars) and "
                                    + (byVoice ? "the vocal stem still sings past the stop (no transcribed word left)" : "a transcribed line is left"),
                                                         confidence: byVoice ? voiceConf : transcriptConf))
        }
        if left {
            let end = lineThrough(s, srcEnd, maxS: 2 * bar * rate)
            return MashupEnding(mode: .fade, sourceEnd: srcEnd, recordEnd: recEnd, bodyEnd: bodyEnd,
                                outputEnd: bodyEnd + (end - srcEnd) / rate, voiceDriven: byVoice,
                                note: MashupDecisionNote(reason: "stopping mid-song: the band fades over \(Int(fadeBars)) bars and the line in progress finishes"
                                    + (byVoice ? " (the vocal stem, not the transcript, says a line is in progress)" : ""),
                                                         confidence: byVoice ? voiceConf : transcriptConf))
        }
        return MashupEnding(mode: .ring, sourceEnd: srcEnd, recordEnd: recEnd, bodyEnd: bodyEnd, outputEnd: bodyEnd, voiceDriven: false,
                            note: MashupDecisionNote(reason: voiceDriven ? "no word left and the vocal stem is silent past the stop: the last line rings"
                                                                          : "no transcribed word left: the last line rings (transcript-only ending)",
                                                     confidence: transcriptConf))
    }
}
