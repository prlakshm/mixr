import Foundation

// MARK: - Two-song mashup planner (port of the Python engine's automatic path)
//
// A straight port of the DECISION logic of the Python engine in portfolio-engine/work/auto1: round 9
// (mashup.py story / build, shape.py, fullsong.sections, clash.score) plus the Dec 1 ending fixes
// (rules 25–28) and the Dec 2 automatic picker (rules 29–34). Rules in plain English live in
// work/auto1/RULES.md; rule numbers are cited inline.
//
// Given two songs' measured analysis (MashupAnalysis.swift) it decides:
//   * layer (guest voice over one band) or switch (whole records trade)    (rule 29)
//   * which song carries the band (lead) and which is the guest            (rule 30)
//   * the shared tempo and both key moves                                  (rules 31, 32, 11)
//   * the turns: which guest blocks go where                               (rules 2, 3, 33)
//   * when the front voice changes hands, at line ends / phrase gaps       (rules 5, 14, 17, 18)
//   * each front voice's gain against the lead's chorus voice              (rules 4, 7)
//   * the background layer under the last chorus, and the peak moment      (rule 21)
//   * the ending: stop / play_out / fade (voice finishes or fades) / ring   (rules 12, 16, 25, 28, 34)
//   * the edit points a renderer must treat specially (loop seam, body join) (rules 26, 27)
//
// Only the AUTOMATIC path is ported. The Python JOBS table's per-pair pins (`pins`, `fully_pinned`,
// `chorus_only`, `b_start`, `voice_offset_db`, `end_block`) are hand edits for specific songs and do not
// ship (PORTING_PLAN.md, item B). An ear note naming the lead (Python EAR_LEAD) is an option the caller
// passes, never data inside the planner. The round-10 gap answers are off (ANSWERS = False) and are not
// ported. Rendering (time-stretch, stems, envelopes, drum alignment) is out of scope; where Python measures
// the RENDERED audio (vocal activity, loudness), this port measures the same source audio through the
// analysis envelope mapped by the same tempo ratio — see `StretchedClip`.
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
    /// The lead record comes to a full stop after its last chorus has begun and its singer never comes back
    /// in front: the track ends in the middle of that silence (rule 34).
    case stop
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
    /// Effective (felt) tempo: the measured BPM, halved for songs felt in half time.
    var tempo: Double { song.bpm / Double(per) }
    /// Body blocks labelled chorus or final.
    var chorusBlocks: Int { labels.filter(\.isChorus).count }
}

/// The harmony measure for one relative key move, over the planned turns.
nonisolated struct MashupKeyFit: Codable, Sendable, Equatable {
    /// The second song moved this many semitones against the lead.
    var move: Int
    /// Vocal-weighted consonance and sour-note share, averaged over the planned turns by turn length.
    var consonance: Double
    var sour: Double
}

nonisolated struct MashupAutoSettings: Codable, Sendable {
    var lead: String
    var guest: String
    /// "beat grid", "more chorus", "bigger last chorus" or "your note" (rule 30).
    var leadBecause: String
    var leadNote: MashupDecisionNote
    var bpm: Int
    /// "lead's club tempo" or "meet in the middle" (rule 31).
    var tempoBecause: String
    var tempoNote: MashupDecisionNote
    /// Effective tempos of lead and guest before the move.
    var tempos: [Double]
    /// The lead's single-song club tempo: toward 124 BPM, at most 6% down or 8% up.
    var clubTempo: Int
    /// Lead key move, semitones (−1…0: never raised).
    var leadSemis: Int
    /// Guest key move, semitones (−2…+2).
    var guestSemis: Int
    /// "same key" or "most consonant" (rule 32).
    var keyBecause: String
    var keyFit: Double
    var keySour: Double
    /// Every relative move −2…+2, measured over the planned turns.
    var keyFits: [MashupKeyFit]
    var keyNote: MashupDecisionNote
    var style: MashupStyle
    /// "grid", "same voice", "tempo", or nil for layer (rule 29).
    var switchBecause: String?
    var styleNote: MashupDecisionNote
    var voiceDistance: Double?
    var stretchNeeded: Double
    var climaxDb: [Double]
    /// Chorus blocks of lead and guest.
    var chorusBlocks: [Int]
    /// What makes the pair a weak match, if anything: "beat grid untrusted", "tempos far apart".
    var weakMatch: [String]
    /// Lead blocks between guest turns (2 for switch, 1 for layer).
    var aTurn: Int
    /// A layered guest sings only its choruses when it has two turns' worth of them (rule 33).
    var chorusOnly: Bool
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
    /// Output seconds where the body (before any play-out or continuation) ends.
    var bodyEnd: Double
    /// play_out: output seconds where the record's real end lands. fade: where the line in progress ends (the
    /// body end when nobody sings at the stop or when the voice fades with the band). stop: the cut.
    /// ring: the body end.
    var outputEnd: Double
    /// The transcript had no word left but the lead's vocal stem was still singing (rule 25).
    var voiceDriven: Bool
    /// fade: the singer is mid-line with no line end or breath within two bars, so the voice fades out with
    /// the band over four bars from one bar before the stop. It is never cut (rule 28).
    var voiceFades: Bool
    /// fade: lead source seconds where the line in progress ends (a transcript line end the voice confirms, or
    /// a 0.25 s breath), or the stop itself when nobody sings there. nil when the voice fades.
    var sungEndSource: Double?
    /// Rule 34: the silent span (lead source seconds) found between the first final-chorus block and the stop,
    /// and the seconds the singer is in front after it. Present whenever a silence was found, used or not.
    var recordStop: [Double]?
    var inFrontAfter: Double?
    /// stop: output seconds of the cut, the middle of the record's own silence.
    var cutTime: Double?
    /// The closing fade where the plan fixes it: voiceFades (every bus from one bar before the stop, four bars)
    /// and stop (0.1 s before the cut). nil where the renderer derives it from the last sung frame.
    var fadeStart: Double?
    var fadeSeconds: Double?
    var note: MashupDecisionNote
}

/// A place the renderer must treat specially, declared by the plan so the quality gate can check the PCM there.
nonisolated struct MashupEditPoint: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        /// The intro plays an 8-bar window twice: a hard cut on a downbeat, 5 ms microfade each side (rule 26).
        case loopSeam = "loop_seam"
        /// Whatever follows the body (the record's own ending, or its continuation under a fade) overlaps the
        /// body's own 30 ms fade-out: an equal-power crossfade with real overlap (rule 27).
        case bodyJoin = "body_join"
    }
    var kind: Kind
    /// Output seconds of the seam, or of the body's end.
    var time: Double
    /// Output seconds a quality gate should inspect.
    var regionStart: Double
    var regionEnd: Double
    /// Microfade on each side (seam) or crossfade overlap (join), seconds.
    var fadeSeconds: Double
    var curve: String
    var rule: Int
}

/// What a safer-plan step changed in this plan, and why. Absent (nil, and not encoded) on every default plan, so older plan
/// JSON decodes and a plan made without the safer options is bit-for-bit what it was.
nonisolated struct MashupSaferRecord: Codable, Sendable, Equatable {
    /// "oneVoice", "dropFailingTurn", "switchWholePair" or "continuousPlacement"; nil when the options were set by hand.
    var step: String?
    /// Why the step was taken (the failure it answers), written by the caller.
    var why: String
    /// Story index (the planner's own turn list for this style, before any drop) of every turn the plan keeps, in order.
    var storyIndexes: [Int]
    /// Story indexes of the turns left out.
    var droppedTurns: [Int]
    /// Story indexes of the turns whose edges were made a clean change of hands (no two voices together).
    var cleanedTurns: [Int]
    /// The background voice under the last chorus was left out (it would have been planned).
    var removedLayer: Bool
    /// Whole records trade places because the step forced it; the planner would have layered.
    var styleForced: Bool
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
    /// Edit points the renderer must honour and the quality gate should check (rules 26, 27).
    var editPoints: [MashupEditPoint]
    /// Bars of sung teaser kept before the body (rule 15).
    var teaserBars: Int
    var guestShare: Double
    var guestLabels: [MashupLabel]
    var sectionConfidence: [Double]
    var gridConfidence: [Double]
    /// Set only when a safer-plan option changed something (see `MashupSaferOptions`).
    var safer: MashupSaferRecord? = nil
}

/// Options for the retry ladder the engine runner walks when a render fails the quality gate. ALL OFF BY DEFAULT: with the
/// defaults every plan is exactly what it was without them. Turn indexes are STORY indexes: positions in the planner's own
/// list of guest turns for the style being planned, before anything is left out (`MashupSaferRecord.storyIndexes` says which
/// of them a plan kept). The sets are only meaningful for the style they were measured in.
nonisolated struct MashupSaferOptions: Sendable, Equatable {
    /// Step 1 `oneVoice`: no second voice under the last chorus (the background layer is left out), and the turns in
    /// `cleanHandoffs` change hands cleanly.
    var oneVoice = false
    /// Turns whose edges lose their chorus-over-chorus overlap: the lead's voice leaves, then the guest's arrives. Empty: none.
    var cleanHandoffs: Set<Int> = []
    /// Step 2 `dropFailingTurn`: these turns are not planned. The lead plays through their span from its own source, in order.
    var droppedTurns: Set<Int> = []
    /// Step 3 `switchWholePair`: whole records trade places (no layers); every turn's edges are clean.
    var forceSwitch = false
    /// Step 4 `continuousPlacement`: the lead whole, no second voice under it, the guest only in `keptTurns`.
    var continuous = false
    /// With `continuous`: the only turns planned (nil: all of them).
    var keptTurns: Set<Int>? = nil
    /// Which ladder step asked for this, and why; copied into the plan's record.
    var step: String? = nil
    var why = ""

    var isDefault: Bool { self == MashupSaferOptions() }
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
    /// A key must lead its runner-up by this much (profile correlation) to count as "the key" for the same-key shortcut.
    static let keySure = 0.03
    /// Key moves whose consonance score is this close are a tie.
    static let keyTie = 0.005
    static let hop = 0.01
    static let sampleRate = 44100.0
    /// Measured lead of the app's stretcher (Signalsmith Stretch): none. See `Options.rendererLeadSeconds`.
    static let signalsmithLeadSeconds = 0.0
    /// Measured lead of pedalboard's Rubber Band R3, which rendered the prototype's reference set this planner was
    /// ported against: 24 clips came out 0–10 ms early, median 5 ms. Only for comparing against those renders.
    static let rubberBandLeadSeconds = 0.005

    struct Options: Sendable {
        /// An ear note naming the lead (Python EAR_LEAD). Never per-pair data inside the planner.
        var leadOverride: String? = nil
        /// Round 9's rule 25. False reproduces the pre-fix ending (transcript only) for regression tests.
        var voiceDrivenEnding: Bool = true
        /// Seconds the renderer's time-stretched vocals run ahead of the nominal clip timeline: the planner reads
        /// vocal activity and loudness off SOURCE envelopes, the renderer measures them on its stretched clips.
        /// The app's stretcher is Signalsmith Stretch, and it sits on the timeline: matching the 10 ms level
        /// envelopes of 36 clips it rendered (6 pairs: three 4-bar lead blocks and every guest turn, with
        /// `mashup_render --measure-lead`) against the planner's prediction put them −1…+2 ms from it, median
        /// 0.0 ms. (Rubber Band, which the Python prototype first rendered with, ran early: see
        /// `rubberBandLeadSeconds`.) The renderer does not depend on this value: it measures its own audio.
        var rendererLeadSeconds: Double = MashupPlanner.signalsmithLeadSeconds
        /// Teaser guard (Python `teaserGuard`, Dec 4): a quiet sung teaser before the band comes in does not open the
        /// body; the body starts where the song is in at full level. False reproduces auto1 (the MashupAuto1 fixtures).
        var teaserGuard: Bool = true
        /// Final guard (Python `finalGuard`): a lone last chorus block takes its neighbour in when the voice clearly
        /// sings on there at chorus level, so the climax is two blocks.
        var finalGuard: Bool = true
        /// Entry guard (Python `entryGuard`): a first block that opens more than 18 dB under its own loudest bar
        /// straddles the band's entry; the blocks are re-aligned to the entry bar once.
        var entryGuard: Bool = true
        /// MIXR_LEAD=first: the first song passed carries the band ("picked first"); the measured rule and the ear
        /// note do not apply. Off by default; the app turns it on for the user's own order.
        var firstPickedLeads: Bool = false
        /// Key moves whose score is within this of the best are a tie, settled by a fixed rule (Python KEY_TIE,
        /// MIXR_KEY_TIE=0 switches it off). The MashupAuto1 fixtures were produced with 0.
        var keyTie: Double = MashupPlanner.keyTie
        /// The runner's retry ladder after a failed quality gate. Off by default.
        var safer = MashupSaferOptions()
        init(leadOverride: String? = nil, voiceDrivenEnding: Bool = true, rendererLeadSeconds: Double = MashupPlanner.signalsmithLeadSeconds,
             teaserGuard: Bool = true, finalGuard: Bool = true, entryGuard: Bool = true, firstPickedLeads: Bool = false,
             keyTie: Double = MashupPlanner.keyTie, safer: MashupSaferOptions = MashupSaferOptions()) {
            self.safer = safer
            self.leadOverride = leadOverride
            self.voiceDrivenEnding = voiceDrivenEnding
            self.rendererLeadSeconds = rendererLeadSeconds
            self.teaserGuard = teaserGuard
            self.finalGuard = finalGuard
            self.entryGuard = entryGuard
            self.firstPickedLeads = firstPickedLeads
            self.keyTie = keyTie
        }
        /// Everything the engine added after auto1 off (the three section guards, the key tie-break): what the MashupAuto1 fixtures were produced with.
        static var auto1: Options { Options(teaserGuard: false, finalGuard: false, entryGuard: false, keyTie: 0) }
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

    static func sections(_ s: MashupSongAnalysis, per: Int, options: Options = Options(), phaseOverride: Int? = nil) -> Sections {
        let bars = s.bars
        let B = 4 * per
        let ts = bars.map(\.t)
        let hook = Set(s.hooks.map { searchsortedRight(ts, $0) - 1 }).sorted()
        // A measured block alignment wins; else the bar of the first hook word; else 0.
        var phase = s.phase.map { (($0 % B) + B) % B } ?? hook.first.map { (($0 % B) + B) % B } ?? 0
        if let o = phaseOverride { phase = o }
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
        var level = 0.0
        if seed.contains(true) {
            let seeds = (0..<nb).filter { seed[$0] }
            level = median(seeds.map { eng[$0] })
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
        var added: Int? = nil
        if options.finalGuard, let lastChorus = chorus.lastIndex(of: true), lastChorus == 0 || !chorus[lastChorus - 1] {
            let vact = starts.map { i in mean((i..<(i + B)).map { bars[$0].vact }) }
            for nbr in [lastChorus + 1, lastChorus - 1] where nbr >= 0 && nbr < nb && !chorus[nbr] && eng[nbr] >= 0.9 * level && vact[nbr] >= 0.5 {
                chorus[nbr] = true
                added = nbr
                break
            }
        }
        var first = sung.firstIndex { $0 >= 0.4 } ?? 0
        if options.teaserGuard {
            let sungEng = (0..<nb).filter { sung[$0] >= 0.4 }.map { eng[$0] }
            let full = sungEng.isEmpty ? 0.0 : median(sungEng)
            if let f = (0..<nb).first(where: { sung[$0] >= 0.4 && eng[$0] >= 0.25 * full }) { first = f }
        }
        var last = sung.lastIndex { $0 >= 0.4 } ?? (nb - 1)
        if let added { last = max(last, added) }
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
        if phaseOverride == nil, options.entryGuard, first < starts.count {
            let lv = bars.map { $0.rms.sumOfSquares.squareRoot() }
            let i = starts[first]
            let peak = lv[i..<(i + B)].max() ?? 0
            if lv[i] < 0.125 * peak {
                let inBand = (i..<(i + B)).filter { j in lv[j] >= 0.5 * peak && (j + 1 >= lv.count || lv[j + 1] >= 0.5 * peak) }
                if let e = inBand.first, e % B != phase {
                    return sections(s, per: per, options: options, phaseOverride: e % B)
                }
            }
        }
        return Sections(starts: starts, labels: L, sung: sung, first: first, last: last, confidence: conf, inferred: inferred)
    }

    /// mashup.analysed: the song's body blocks and labels.
    static func shape(_ s: MashupSongAnalysis, options: Options = Options()) throws -> MashupSongShape {
        guard !s.bars.isEmpty else { throw MashupPlannerError.emptyAnalysis(s.id) }
        let per = s.bpm > 135 ? 2 : 1
        let sec = sections(s, per: per, options: options)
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

    /// The voice's "loud level" threshold: the 90th percentile of its sounding 10 ms frames, minus `belowDb`.
    static func voiceThreshold(_ s: MashupSongAnalysis, belowDb: Double) -> Double? {
        let loud = s.vocalEnvelope.monoDb.values.filter { $0 > -70 }
        return loud.isEmpty ? nil : percentile(loud, 90) - belowDb
    }

    /// Which 10 ms frames of the vocal track between `lo` and `hi` source seconds are sung: within 18 dB of the
    /// voice's loud level, so bleed and quiet ad-libs don't count as a line (shape.singing).
    static func singing(_ s: MashupSongAnalysis, _ lo: Double, _ hi: Double) -> [Bool] {
        guard let thr = voiceThreshold(s, belowDb: 18) else { return [] }
        let d = s.vocalEnvelope.monoDb.values
        let i0 = max(Int((lo / hop).rounded(.toNearestOrEven)), 0)
        let i1 = min(max(Int((hi / hop).rounded(.toNearestOrEven)), 0), d.count)
        return i0 < i1 ? (i0..<i1).map { d[$0] > thr } : []
    }

    /// Where the line in progress at a mid-song stop ends (shape.line_through, rule 28).
    enum LineThrough: Equatable, Sendable {
        /// The voice finishes at this source second: a transcript line end the voice confirms, a 0.25 s breath,
        /// or the stop itself when nobody is singing there.
        case ends(at: Double)
        /// Mid-line with no line end or breath within reach: the voice fades out with the band, never cut.
        case voiceFades
    }

    /// The transcript decides first (a line containing the stop that ends within `maxS`, confirmed by the voice
    /// having stopped 0.15–0.35 s after it); the vocal track covers lines it missed, split badly or ended early.
    static func lineThrough(_ s: MashupSongAnalysis, _ srcT: Double, maxS: Double) -> LineThrough {
        var t = srcT
        for l in lines(s, hooks: []) where l.start < srcT && srcT < l.end && l.end - srcT <= maxS {
            t = l.end
            break
        }
        if t > srcT && !singing(s, t + 0.15, t + 0.35).contains(true) { return .ends(at: t) }
        if t == srcT && !singing(s, srcT - 0.1, srcT + 0.1).contains(true) { return .ends(at: srcT) }
        var gap = 0
        for (k, v) in singing(s, t, srcT + maxS).enumerated() {
            gap = v ? 0 : gap + 1
            if gap >= 25 { return .ends(at: t + Double(k - 24) * hop) }  // the line ends where the breath starts
        }
        return .voiceFades
    }

    /// Seconds after source second `t` in which the singer is in front: within `withinDb` of the voice's own loud
    /// level. Outro ad-libs and echoes sit well under that; a chorus that resumes after a pause does not.
    static func inFrontAfter(_ s: MashupSongAnalysis, _ t: Double, withinDb: Double = 10) -> Double {
        guard let thr = voiceThreshold(s, belowDb: withinDb) else { return 0 }
        let d = s.vocalEnvelope.monoDb.values
        let i0 = max(Int(t / hop), 0)
        return i0 < d.count ? Double((i0..<d.count).filter { d[$0] > thr }.count) * hop : 0
    }

    /// Mean power, in dB, of a 10 ms power envelope over [t0, t1) seconds, each frame weighted by its overlap.
    static func meanPowerDb(_ env: [Double], hop h: Double, from t0: Double, to t1: Double, silent: Double = -200) -> Double {
        let s0 = t0 / h, s1 = t1 / h
        var j = Int(s0.rounded(.down)), acc = 0.0, w = 0.0
        while Double(j) < s1 {
            let ov = min(s1, Double(j + 1)) - max(s0, Double(j))
            if ov > 0 {
                acc += ov * pow(10, (j >= 0 && j < env.count ? env[j] : silent) / 10)
                w += ov
            }
            j += 1
        }
        return w > 0 ? 10 * log10(max(acc / w, 1e-30)) : silent
    }

    /// A full stop inside a record (shape.record_stop): every stem together under `quietDb` for at least
    /// `minSeconds` between `from` and `to` (source seconds), with sound before it and again after it inside that
    /// span. 50 ms frames from `from`, as the engine measures them. nil without a record-level measurement.
    static func recordStop(_ s: MashupSongAnalysis, from tFrom: Double, to tTo: Double, quietDb: Double = -50,
                           minSeconds: Double = 0.6) -> (start: Double, end: Double)? {
        guard let rec = s.recordLevel else { return nil }
        let h = 2205  // 50 ms at 44.1 kHz
        let a = Int(max(tFrom, 0) * sampleRate)
        let b = min(Int(tTo * sampleRate), Int((s.duration * sampleRate).rounded()))
        let n = (b - a) / h
        guard n >= 4 else { return nil }
        let quiet = (0..<n).map { k in
            meanPowerDb(rec.powerDb.values, hop: rec.hop, from: Double(a + k * h) / sampleRate, to: Double(a + (k + 1) * h) / sampleRate) < quietDb
        }
        var k = 0
        while k < n {
            if quiet[k] {
                var e = k
                while e + 1 < n && quiet[e + 1] { e += 1 }
                if Double(e - k + 1) * 0.05 >= minSeconds && k > 0 && e + 1 < n {
                    return (tFrom + Double(k) * 0.05, tFrom + Double(e + 1) * 0.05)
                }
                k = e + 1
            } else {
                k += 1
            }
        }
        return nil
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

    // MARK: Pair settings (mashup.auto_job, the Dec 2 automatic picker: rules 29–33)

    /// A second song follows the lead's club tempo only within this stretch (rule 31).
    static let guestFollow = 0.08
    /// Two songs further apart than this at their meeting tempo trade whole records (rules 11, 29).
    static let maxStretch = 0.11

    /// How far the last chorus rises over the song's typical block, dB.
    static func climaxDb(_ x: MashupSongShape) -> Double {
        let e = x.labels.indices.map { blockEnergy(x.song, x.barOf($0), 4 * x.per) }
        let f = x.labels.indices.filter { x.labels[$0] == .final }.map { e[$0] }
        return f.isEmpty ? 0 : 20 * log10(mean(f) / median(e))
    }

    /// Timbre distance between the two voices (MFCC 1–19 means, in units of their spread). Under 0.5 they blur.
    static func voiceDistance(_ a: MashupSongAnalysis, _ b: MashupSongAnalysis) -> Double? {
        guard let ta = a.vocalTimbre, let tb = b.vocalTimbre, ta.mean.count == tb.mean.count, ta.mean.count > 1 else { return nil }
        var s = 0.0
        for i in 1..<ta.mean.count {
            let z = (ta.mean[i] - tb.mean[i]) / (0.5 * (ta.std[i] + tb.std[i]) + 1e-9)
            s += z * z
        }
        return sqrt(s) / sqrt(Double(ta.mean.count - 1))
    }

    /// Artist names from a file's tags, split on the usual joiners, lower-cased. Empty when the file has none.
    static func artists(_ s: MashupSongAnalysis) -> Set<String> {
        let raw = s.artist ?? ""
        guard !raw.isEmpty,
              let re = try? NSRegularExpression(pattern: #"\s*(?:/|,|;|&| feat\.? | ft\.? | featuring | with | x )\s*"#) else { return [] }
        let ns = raw as NSString
        var parts: [String] = [], at = 0
        for m in re.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            parts.append(ns.substring(with: NSRange(location: at, length: m.range.location - at)))
            at = m.range.location + m.range.length
        }
        parts.append(ns.substring(from: at))
        return Set(parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }

    /// How the same-voice question was answered: the artist tags when both files have one, else the timbre
    /// distance, else not at all.
    enum VoiceBasis: Sendable, Equatable { case artist, timbre, unknown }

    /// Two songs by a shared artist are the same voice; the timbre distance decides only when a tag is missing
    /// (it does not separate singers). With neither, the check is skipped (not the same voice) and says so.
    static func sameVoice(_ a: MashupSongAnalysis, _ b: MashupSongAnalysis, distance: Double?) -> (same: Bool, basis: VoiceBasis) {
        let x = artists(a), y = artists(b)
        if !x.isEmpty && !y.isEmpty { return (!x.isDisjoint(with: y), .artist) }
        if let distance { return (distance < switchVoiceDistance, .timbre) }
        return (false, .unknown)
    }

    /// Rule 29: layer or switch, decided first and independent of who leads. Records trade places only when one
    /// voice cannot ride the other band: an untrusted beat grid, the same kind of voice, or tempos more than 11%
    /// from their meeting point.
    static func chooseStyle(_ a: MashupSongShape, _ b: MashupSongShape)
        -> (style: MashupStyle, because: String?, stretch: Double, voiceDistance: Double?, voiceBasis: VoiceBasis) {
        let ea = a.tempo, eb = b.tempo
        let stretch = sqrt(max(ea, eb) / min(ea, eb)) - 1
        let minGrid = min(a.song.gridConfidence, b.song.gridConfidence)
        let vd = minGrid < 0.9 ? nil : voiceDistance(a.song, b.song)
        let voice = minGrid < 0.9 ? (same: false, basis: VoiceBasis.unknown) : sameVoice(a.song, b.song, distance: vd)
        let why: String?
        if minGrid < 0.9 { why = "grid" }
        else if voice.same { why = "same voice" }
        else if stretch > maxStretch { why = "tempo" }
        else { why = nil }
        return (why == nil ? .layer : .switchRecords, why, stretch, vd, voice.basis)
    }

    /// Rule 30: which song carries the band; `swap` is true when `b` should lead. The reliable beat grid first
    /// (a gap over 0.05). Section confidence does not enter: a title hook the transcript missed must not cost a
    /// song the lead. Then, layered: more chorus blocks (tie: bigger last chorus). Switching: bigger last chorus,
    /// since that song owns the ending (tie: more chorus).
    static func leadSwap(_ a: MashupSongShape, _ b: MashupSongShape, style: MashupStyle) -> (swap: Bool, because: String) {
        let ga = a.song.gridConfidence, gb = b.song.gridConfidence
        if abs(ga - gb) > 0.05 { return (gb > ga, "beat grid") }
        let ca = (a.chorusBlocks, climaxDb(a)), cb = (b.chorusBlocks, climaxDb(b))
        if style == .layer {
            return (cb.0 > ca.0 || (cb.0 == ca.0 && cb.1 > ca.1), ca.0 != cb.0 ? "more chorus" : "bigger last chorus")
        }
        return (cb.1 > ca.1 || (cb.1 == ca.1 && cb.0 > ca.0), ca.1 != cb.1 ? "bigger last chorus" : "more chorus")
    }

    /// The single-song club tempo (fullsong.tempo) for an effective tempo: toward 124 BPM, at most 6% down and
    /// 8% up from the song's own.
    static func clubTempo(_ effective: Double) -> Int {
        Int(min(max(124, effective * 0.94), effective * 1.08).rounded(.toNearestOrEven))
    }

    /// Rule 31: the lead plays at its own club tempo when the second song can follow within 8%; otherwise the
    /// two meet in the middle (geometric mean).
    static func chooseTempo(leadEffective ea: Double, guestEffective eb: Double) -> (bpm: Int, because: String) {
        let club = clubTempo(ea)
        if abs(Double(club) / eb - 1) <= guestFollow { return (club, "lead's club tempo") }
        return (Int(sqrt(ea * eb).rounded(.toNearestOrEven)), "meet in the middle")
    }

    /// A key's home pitch class: a minor key counts as its relative major.
    static func homePitchClass(_ k: MashupKey?) -> Int? {
        guard let pc = k?.pitchClass, let mode = k?.mode else { return nil }
        return (pc + (mode == "min" ? 3 : 0)) % 12
    }

    /// Rule 32: the relative move of the second song against the lead (−2…+2). If both songs share a mode and a
    /// move of at most 2 semitones puts them in the same home key, and that move's consonance over the planned
    /// turns is within 0.05 of the best, take it ("same key"). Otherwise the move maximising consonance minus
    /// 0.015 per semitone ("most consonant"). `fits` is ordered −2…+2.
    static func chooseKeyMove(_ fits: [MashupKeyFit], leadKey: MashupKey?, guestKey: MashupKey?,
                              leadMargin: Double? = nil, guestMargin: Double? = nil, tie: Double = keyTie) -> (move: Int, because: String) {
        let top = fits.map(\.consonance).max() ?? 0
        // A key that barely beats its runner-up is no evidence for the same-key shortcut (a missing margin counts as sure).
        let sure = (leadMargin ?? 1) >= keySure && (guestMargin ?? 1) >= keySure
        if sure, let ha = homePitchClass(leadKey), let hb = homePitchClass(guestKey), leadKey?.mode == guestKey?.mode {
            let align = ((ha - hb + 6) % 12 + 12) % 12 - 6
            if abs(align) <= 2, let f = fits.first(where: { $0.move == align }), f.consonance >= top - 0.05 {
                return (align, "same key")
            }
        }
        var best = fits[0]
        for f in fits.dropFirst() where f.consonance - 0.015 * Double(abs(f.move)) > best.consonance - 0.015 * Double(abs(best.move)) {
            best = f
        }
        // Tie-break: among moves within `tie` of the best, the one leaving the two keys nearest on the circle of
        // fifths (only when both keys are sure), then the smaller move, then the one that lowers the lead.
        func score(_ f: MashupKeyFit) -> Double { f.consonance - 0.015 * Double(abs(f.move)) }
        let near = fits.filter { score($0) >= score(best) - tie }
        if tie > 0 && near.count > 1 {
            func fifths(_ r: Int) -> Int {
                guard sure, let ha = homePitchClass(leadKey), let hb = homePitchClass(guestKey) else { return 0 }
                let k = (((7 * (ha - hb - r)) % 12) + 12) % 12
                return min(k, 12 - k)
            }
            let pick = near.map(\.move).min { (fifths($0), abs($0), -$0) < (fifths($1), abs($1), -$1) }!
            if pick != best.move { return (pick, "most consonant (tie: nearer key)") }
        }
        return (best.move, "most consonant")
    }

    /// Split a relative move between the records: never raise the lead; lower it by one when the second song
    /// would otherwise go up (rule 32). Total movement stays |move| ≤ 2 semitones (rule 11).
    static func splitKeyMove(_ move: Int) -> (lead: Int, guest: Int) {
        for L in -1...1 {
            for G in -2...2 where G - L == move && abs(L) + abs(G) == abs(move) { return (L, G) }
        }
        return (0, move)
    }

    /// Every setting from measurements, in the engine's order: layer or switch, lead, tempo, what the second song
    /// may sing, then the key over the turns that will actually be sung.
    static func autoSettings(_ a: MashupSongAnalysis, _ b: MashupSongAnalysis, options: Options = Options()) throws
        -> (settings: MashupAutoSettings, lead: MashupSongShape, guest: MashupSongShape) {
        var A = try shape(a, options: options), B = try shape(b, options: options)
        // 1. Layer or switch (rule 29).
        var st = chooseStyle(A, B)
        // 2. Lead (rule 30). An ear note may override. The lead is chosen on the style the planner picked: a safer step that
        // forces whole records to trade places does not change who leads.
        let (swapLead, automaticBecause) = leadSwap(A, B, style: st.style)
        if options.safer.forceSwitch && st.style != .switchRecords { st.style = .switchRecords; st.because = "safer" }
        var leadBecause = automaticBecause
        let automaticLead = swapLead ? B.song.id : A.song.id
        if swapLead && !options.firstPickedLeads { swap(&A, &B) }
        if options.firstPickedLeads { leadBecause = "picked first" }
        if !options.firstPickedLeads, let o = options.leadOverride, o == B.song.id {
            swap(&A, &B)
            leadBecause = "your note"
        }
        guard let ca = A.labels.firstIndex(where: \.isChorus) else { throw MashupPlannerError.noChorus(A.song.id) }
        guard let cb = B.labels.firstIndex(where: \.isChorus) else { throw MashupPlannerError.noChorus(B.song.id) }
        // 3. Tempo (rule 31).
        let (bpm, tempoBecause) = chooseTempo(leadEffective: A.tempo, guestEffective: B.tempo)
        // 4. What the second song may sing (rule 33): layered, only its choruses when it has two turns' worth.
        let aTurn = st.style == .switchRecords ? 2 : 1
        let chorusOnly = st.style == .layer && B.chorusBlocks >= 2 * turnBlocks
        let pre = (0..<cb).filter { B.labels[$0] == .pre }
        let guestStart = st.style == .layer ? pre.last : nil
        // 5. Key (rule 32): measured over the planned turns, not the first 8 chorus bars.
        var planned = story(lead: A, guest: B, style: st.style, aTurn: aTurn, chorusOnly: chorusOnly, guestStart: guestStart)
        if planned.isEmpty { planned = [(ca, [cb])] }
        let fits = (-2...2).map { rel -> MashupKeyFit in
            var c = 0.0, sour = 0.0, w = 0.0
            for (k, g) in planned {
                let f = score(voice: B.song.fineChroma, harmony: A.song.fineChroma, vi: B.barOf(g[0]), vper: B.per, vshift: rel,
                              ii: A.barOf(k), iper: A.per, ishift: 0, n: 4 * g.count)
                c += f.consonance * Double(g.count); sour += f.sour * Double(g.count); w += Double(g.count)
            }
            return MashupKeyFit(move: rel, consonance: c / w, sour: sour / w)
        }
        let (move, keyBecause) = chooseKeyMove(fits, leadKey: A.song.key, guestKey: B.song.key,
                                                  leadMargin: A.song.keyMargin, guestMargin: B.song.keyMargin, tie: options.keyTie)
        let (leadSemis, guestSemis) = splitKeyMove(move)
        let chosen = fits.first { $0.move == move }!
        let minGrid = min(A.song.gridConfidence, B.song.gridConfidence)
        var weak: [String] = []
        if minGrid < 0.9 { weak.append("beat grid untrusted") }
        if st.stretch > maxStretch { weak.append("tempos far apart") }
        // Notes: what each decision rests on, and how far those measurements can be trusted.
        let climaxA = climaxDb(A), climaxB = climaxDb(B)
        let sectionTrust = min(A.sectionConfidence, B.sectionConfidence)
        let leadReason: String
        let leadConfidence: Double
        switch leadBecause {
        case "beat grid":
            leadReason = "\(A.song.id) has the more reliable beat grid (\(fmt(A.song.gridConfidence)) vs \(fmt(B.song.gridConfidence)))"
            leadConfidence = A.song.gridConfidence
        case "picked first":
            leadReason = "\(A.song.id) was picked first (the rules would pick \(automaticLead))"
            leadConfidence = 1
        case "your note":
            leadReason = "your note picks \(A.song.id) (the rules would pick \(automaticLead))"
            leadConfidence = 1
        case "more chorus":
            leadReason = "\(A.song.id) has more chorus (\(A.chorusBlocks) vs \(B.chorusBlocks) blocks)"
                + (st.style == .layer ? "; layered, the other song only visits" : "; switching, the climaxes tie")
            leadConfidence = sectionTrust
        default:
            leadReason = "\(A.song.id) has the bigger last chorus (\(fmt(climaxA)) vs \(fmt(climaxB)) dB)"
                + (st.style == .layer ? "; layered, the chorus counts tie" : "; switching, it owns the ending")
            leadConfidence = sectionTrust
        }
        let styleReason: String
        switch st.because {
        case "grid": styleReason = "switch: a beat grid is untrusted (\(fmt(minGrid)) < 0.9), never sing over a band we can't lock to"
        case "same voice":
            styleReason = st.voiceBasis == .artist
                ? "switch: both songs carry the same artist tag, so the voices blur"
                : "switch: the voices blur (timbre distance \(fmt(st.voiceDistance ?? 0)) < 0.5)"
        case "tempo": styleReason = "switch: the tempos are \(fmt(st.stretch * 100))% from their meeting point (> 11%)"
        case "safer": styleReason = "switch: a safer-plan step trades whole records instead of layering the voices (the planner chose layer)"
        default:
            styleReason = "layer: grids trusted, "
                + (st.voiceBasis == .artist ? "voices distinct (different artist tags)"
                    : st.voiceDistance == nil ? "no artist tag or timbre measured (same-voice check skipped)"
                    : "no artist tag; voices distinct (timbre distance \(fmt(st.voiceDistance!)))")
                + ", tempos \(fmt(st.stretch * 100))% from their meeting point"
        }
        let tempoReason = tempoBecause == "lead's club tempo"
            ? "the lead's club tempo \(clubTempo(A.tempo)) (from \(fmt(A.tempo))); the second song follows from \(fmt(B.tempo)) within 8%"
            : "the lead's club tempo \(clubTempo(A.tempo)) is more than 8% from the second song's \(fmt(B.tempo)): the geometric mean of \(fmt(A.tempo)) and \(fmt(B.tempo))"
        let runnerUp = fits.filter { $0.move != move }.map { $0.consonance - 0.015 * Double(abs($0.move)) }.max() ?? 0
        let keyReason = keyBecause == "same key"
            ? "moving the second song \(move) st puts both in the same key; its consonance \(fmt(chosen.consonance)) is within 0.05 of the best"
            : "the most consonant move over the planned turns: \(move) st, consonance \(fmt(chosen.consonance)) (sour \(fmt(chosen.sour))), margin \(fmt(chosen.consonance - 0.015 * Double(abs(move)) - runnerUp))"
        let keyConfidence = keyBecause == "same key"
            ? min(A.song.key?.confidence ?? 0.5, B.song.key?.confidence ?? 0.5)
            : sectionTrust
        let settings = MashupAutoSettings(
            lead: A.song.id, guest: B.song.id,
            leadBecause: leadBecause,
            leadNote: MashupDecisionNote(reason: leadReason, confidence: leadConfidence),
            bpm: bpm,
            tempoBecause: tempoBecause,
            tempoNote: MashupDecisionNote(reason: tempoReason, confidence: minGrid),
            tempos: [A.tempo, B.tempo],
            clubTempo: clubTempo(A.tempo),
            leadSemis: leadSemis, guestSemis: guestSemis,
            keyBecause: keyBecause, keyFit: chosen.consonance, keySour: chosen.sour, keyFits: fits,
            keyNote: MashupDecisionNote(reason: keyReason, confidence: keyConfidence),
            style: st.style, switchBecause: st.because,
            styleNote: MashupDecisionNote(reason: styleReason, confidence: minGrid * (st.voiceBasis == .unknown && st.because == nil ? 0.5 : 1)),
            voiceDistance: st.voiceDistance, stretchNeeded: st.stretch, climaxDb: [climaxA, climaxB],
            chorusBlocks: [A.chorusBlocks, B.chorusBlocks], weakMatch: weak,
            aTurn: aTurn, chorusOnly: chorusOnly, guestStartBlock: guestStart)
        return (settings, A, B)
    }

    static func fmt(_ x: Double) -> String { String(format: "%.2f", x) }

    // MARK: Story (mashup.story, automatic path)

    static func contiguous(_ labels: [MashupLabel], _ r: Int) -> [Int] {
        let ok = Set(labels.indices.filter { labels[$0].isChorus })
        return ok.sorted().filter { k in (0..<r).allSatisfy { ok.contains(k + $0) } }
    }

    static func story(_ job: MashupAutoSettings, lead: MashupSongShape, guest: MashupSongShape) -> [(Int, [Int])] {
        story(lead: lead, guest: guest, style: job.style, aTurn: job.aTurn, chorusOnly: job.chorusOnly, guestStart: job.guestStartBlock)
    }

    /// Both songs go forward in their own order (rule 2); turns are up to 16 bars (rule 3). Returns
    /// [(lead block, [guest blocks])].
    static func story(lead: MashupSongShape, guest: MashupSongShape, style: MashupStyle, aTurn: Int, chorusOnly: Bool,
                      guestStart: Int?) -> [(Int, [Int])] {
        let lab = lead.labels, glab = guest.labels
        guard let fc = lab.firstIndex(where: \.isChorus) else { return [] }
        var k = fc
        while k + 1 < lab.count && lab[k + 1].isChorus { k += 1 }  // the last block of the first chorus
        let fin = lab.firstIndex(of: .final) ?? lab.count
        var allowed = glab.indices.filter { i in (chorusOnly ? glab[i].isChorus : glab[i].isSung) || i == guestStart }
        allowed = allowed.filter { $0 >= (guestStart ?? 0) }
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
            out.append((k, got)); last = got[got.count - 1]; k += got.count + aTurn
        }
        let nf = lab.filter { $0 == .final }.count
        if nf >= 2 && style == .layer {  // a switch pair ends on one record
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
    /// (time-stretch keeps levels; pitch moves of ≤2 st barely move them). Measured against the engine's renders:
    /// transcript-derived handoffs agree within 5 ms, activity-derived ("pause") ones within 40 ms, voice
    /// gains within 0.65 dB (six pairs, Dec 2).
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
        return activity(levelsDb: (lo..<max(hi, lo)).map { c.level(env, $0, silent: -180) })
    }

    /// mashup.activity on a voice's own 10 ms levels (20·log10 RMS): singing is within 18 dB of the 90th percentile
    /// of the sounding frames, with breaths under 0.12 s inside a phrase closed. The planner feeds it levels
    /// predicted from the source envelope; the renderer feeds it levels measured on the audio it rendered.
    static func activity(levelsDb d: [Double]) -> [Bool] {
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
        // The planner's own turn list. A safer step may leave turns out; everything that decides what ELSE the plan holds (the
        // peak moment, the ending, where a background voice could go) is read off this whole list, so leaving a turn out
        // changes that turn and nothing else.
        let fullStory = story(job, lead: lead, guest: guest).filter { $0.0 < n }
        let safer = options.safer
        let keptStory = fullStory.indices.filter { i in
            !safer.droppedTurns.contains(i) && (!safer.continuous || safer.keptTurns?.contains(i) ?? true)
        }
        let plan = keptStory.map { fullStory[$0] }
        let runsAll = fullStory.map { ($0.0, $0.0 + $0.1.count) }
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
        var cleanedTurns: [Int] = []
        for (idx, (k, gsBlocks)) in plan.enumerated() {
            let storyIndex = keptStory[idx]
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
            var cocIn = lab0[k].isChorus && guest.labels[gsBlocks[0]].isChorus
            var cocOut = lab0[ke].isChorus && guest.labels[gsBlocks[r - 1]].isChorus
            // A safer step: a clean change of hands. The lead's voice leaves at the line end and the guest's arrives; the two
            // are never together under a chorus.
            var cleaned = false
            if safer.forceSwitch || (safer.oneVoice && safer.cleanHandoffs.contains(storyIndex)) {
                if cocIn || cocOut { cleaned = true; cleanedTurns.append(storyIndex) }
                cocIn = false; cocOut = false
            }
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
                        + (cleaned ? " (a safer-plan step made the change of hands clean: no two voices together)" : "")
                        + "; voice level \(fmt(lv)) LUFS vs lead chorus \(fmt(target))",
                    confidence: conf)))
        }
        // Sections as rendered.
        var seq = (0..<n).map { MashupSection(label: lead.labels[$0], start: introBars + 4 * $0, bars: 4, singer: nil, layer: nil) }
        for tr in turns {
            for d in 0..<tr.guestBlocks.count where tr.leadBlock + d < seq.count { seq[tr.leadBlock + d].singer = "guest" }
        }
        // The other song underneath (BG below the front voice), under the last chorus. No early layer (rule 33).
        var layers: [MashupLayer] = []
        let used = Set(fullStory.flatMap(\.1))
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
        let firstB = fullStory.first { $0.0 >= fin }?.0 ?? (fin + nf)
        var spots = fin + 1 < firstB ? Array((fin + 1)..<firstB) : []
        if spots.isEmpty {
            spots = Array((fin + nf / 2)..<max(fin + nf, fin + nf / 2)).filter { k in !runsAll.contains { $0.0 <= k && k < $0.1 } }
        }
        spots = spots.filter { $0 < n }
        if !spots.isEmpty && nf >= 2 && !switching {
            let r = spots.count
            let all = contiguous(guest.labels, r)
            let fresh = all.filter { c in !(0..<r).contains { used.contains(c + $0) } }
            background(spots[0], r, fresh.isEmpty ? all : fresh, "under the last chorus")
        }
        // A safer step: one voice in front, nobody underneath.
        let removedLayer = (safer.oneVoice || safer.continuous) && !layers.isEmpty
        if safer.oneVoice || safer.continuous {
            layers = []
            for i in seq.indices { seq[i].layer = nil }
        }
        // Peak moment, once (rule 21).
        var peak: MashupPeak? = nil
        let nearFinal = runsAll.contains { r in [fin - 1, fin].contains { r.0 <= $0 && $0 < r.1 } }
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
        let finalBlock = lab0[0..<n].firstIndex(of: .final)
        let ending = endingDecision(EndingContext(
            song: ls, sourceStart: srcLead0, sourceEnd: srcLead0 + 4 * Double(n) * bar * rateLead,
            finalStart: finalBlock.map { ls.t(lead.barOf($0)) }, rate: rateLead, bar: bar,
            bodyStart: T0, bodyEnd: Double(introBars + 4 * n) * bar,
            turnEnds: fullStory.map { T0 + Double(4 * ($0.0 + $0.1.count)) * bar }),
            voiceDriven: options.voiceDrivenEnding)
        let guestBars = plan.reduce(0) { $0 + 4 * $1.1.count }
        return MashupPlan(settings: job, barSeconds: bar, rates: [rateLead, rateGuest], blockCount: n, turns: turns, sections: seq,
                          backgroundLayers: layers, peak: peak, ending: ending, editPoints: editPoints(bar: bar, ending: ending), teaserBars: P,
                          guestShare: Double(guestBars) / Double(4 * n), guestLabels: guest.labels,
                          sectionConfidence: [lead.sectionConfidence, guest.sectionConfidence],
                          gridConfidence: [ls.gridConfidence, gs.gridConfidence],
                          safer: safer.isDefault ? nil : MashupSaferRecord(
                            step: safer.step, why: safer.why, storyIndexes: keptStory,
                            droppedTurns: fullStory.indices.filter { !keptStory.contains($0) }, cleanedTurns: cleanedTurns,
                            removedLayer: removedLayer, styleForced: job.switchBecause == "safer"))
    }

    /// Microfade on each side of a hard, downbeat-aligned loop seam (rule 26).
    static let seamSeconds = 0.005
    /// A clip that follows the body overlaps the body's own fade-out by this long (rule 27).
    static let joinSeconds = 0.03

    /// The edit points this plan declares (rules 26, 27). The intro plays an 8-bar window twice and shows its last
    /// 10 bars, so the seam lands 8 bars before the body; a play-out or a fade continues the record across the body's
    /// end. A stop or a ring has nothing after the body.
    static func editPoints(bar: Double, ending: MashupEnding) -> [MashupEditPoint] {
        let seam = Double(introBars - 8) * bar
        var out = [MashupEditPoint(kind: .loopSeam, time: seam, regionStart: seam - seamSeconds, regionEnd: seam + seamSeconds,
                                   fadeSeconds: seamSeconds, curve: "quarter-sine microfade out, then in", rule: 26)]
        if ending.mode == .playOut || ending.mode == .fade {
            out.append(MashupEditPoint(kind: .bodyJoin, time: ending.bodyEnd, regionStart: ending.bodyEnd - joinSeconds,
                                       regionEnd: ending.bodyEnd, fadeSeconds: joinSeconds,
                                       curve: "equal-power crossfade (sine in over cosine out) with real overlap", rule: 27))
        }
        return out
    }

    /// What the ending decision reads from the plan.
    struct EndingContext: Sendable {
        var song: MashupSongAnalysis
        /// Lead source seconds where the body starts and where the planned body stops.
        var sourceStart: Double
        var sourceEnd: Double
        /// Lead source seconds where the first final-chorus block of the kept body starts (nil without one).
        var finalStart: Double?
        /// Lead source seconds per output second, and the output bar.
        var rate: Double
        var bar: Double
        /// Output seconds where the body starts and ends.
        var bodyStart: Double
        var bodyEnd: Double
        /// Output seconds where each second-song turn ends.
        var turnEnds: [Double]
    }

    /// The ending, in the engine's order.
    ///  1. Rule 34: the lead record goes silent (every stem under −50 dB for 0.6 s or more) after its last chorus
    ///     has begun, its singer is not in front again (under 2 s within 10 dB of the voice's loud level), and no
    ///     second-song turn runs within a bar of the cut: the track ends in the middle of that silence.
    ///  2. Rules 12, 25: a line is left (a transcribed word, or the vocal stem still singing past the stop) and the
    ///     record's own ending is within 4 bars: it plays out.
    ///  3. Rules 16, 28: a line is left and the record runs on: the band fades over 4 bars and the line in progress
    ///     finishes if it ends within two bars; otherwise the voice fades with the band.
    ///  4. Otherwise the last line rings.
    static func endingDecision(_ c: EndingContext, voiceDriven: Bool = true) -> MashupEnding {
        let s = c.song, srcEnd = c.sourceEnd, recEnd = s.duration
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
        var ending = MashupEnding(mode: .ring, sourceEnd: srcEnd, recordEnd: recEnd, bodyEnd: c.bodyEnd, outputEnd: c.bodyEnd,
                                  voiceDriven: false, voiceFades: false, sungEndSource: nil, recordStop: nil, inFrontAfter: nil,
                                  cutTime: nil, fadeStart: nil, fadeSeconds: nil,
                                  note: MashupDecisionNote(reason: "", confidence: transcriptConf))
        // 1. The record's own stop (rule 34).
        var stopNote = s.recordLevel == nil ? "; no whole-record level was measured, so a stop of the record itself (rule 34) was not checked" : ""
        if let f = c.finalStart, let span = recordStop(s, from: f, to: srcEnd) {
            let front = inFrontAfter(s, span.end)
            ending.recordStop = [span.start, span.end]
            ending.inFrontAfter = front
            let cut = c.bodyStart + ((span.start + span.end) / 2 - c.sourceStart) / c.rate
            if front >= 2.0 {
                stopNote = "; the record pauses at \(fmt(span.start))–\(fmt(span.end)) s but its singer is in front \(fmt(front)) s after it: not an ending"
            } else if c.turnEnds.contains(where: { $0 > cut - c.bar }) {
                stopNote = "; the record stops at \(fmt(span.start))–\(fmt(span.end)) s but a second-song turn is still running"
            } else {
                ending.mode = .stop
                ending.outputEnd = cut
                ending.cutTime = cut
                ending.fadeStart = cut - 0.1
                ending.fadeSeconds = 0.1
                ending.note = MashupDecisionNote(
                    reason: "the record stops dead at \(fmt(span.start))–\(fmt(span.end)) s after its last chorus has begun and its singer is in front only \(fmt(front)) s after: the track ends in the middle of that silence",
                    confidence: max(0, min(1, (2.0 - front) / 2.0)))  // how far under the 2 s limit the singer stays
                return ending
            }
        }
        if left && (recEnd - srcEnd) / c.rate <= 4 * c.bar {
            ending.mode = .playOut
            ending.voiceDriven = byVoice
            ending.outputEnd = c.bodyEnd + (recEnd - srcEnd) / c.rate
            ending.note = MashupDecisionNote(
                reason: "the record's own ending is \(fmt((recEnd - srcEnd) / c.rate)) s away (≤ 4 bars) and "
                    + (byVoice ? "the vocal stem still sings past the stop (no transcribed word left)" : "a transcribed line is left") + stopNote,
                confidence: byVoice ? voiceConf : transcriptConf)
            return ending
        }
        if left {
            ending.mode = .fade
            ending.voiceDriven = byVoice
            switch lineThrough(s, srcEnd, maxS: 2 * c.bar * c.rate) {
            case .ends(let e):
                ending.sungEndSource = e
                ending.outputEnd = c.bodyEnd + (e - srcEnd) / c.rate
                ending.note = MashupDecisionNote(
                    reason: (e > srcEnd ? "stopping mid-song: the line in progress finishes \(fmt(e - srcEnd)) s past the stop, then the band fades over 4 bars"
                                        : "stopping mid-song with nobody singing at the stop: the band fades over 4 bars")
                        + (byVoice ? " (the vocal stem, not the transcript, says a line is in progress)" : "") + stopNote,
                    confidence: byVoice ? voiceConf : transcriptConf)
            case .voiceFades:
                ending.voiceFades = true
                ending.fadeStart = c.bodyEnd - c.bar
                ending.fadeSeconds = fadeBars * c.bar
                ending.note = MashupDecisionNote(
                    reason: "stopping mid-song with the singer mid-line and no line end or breath within two bars: the voice fades out with the band over 4 bars from one bar before the stop, never cut" + stopNote,
                    confidence: byVoice ? voiceConf : transcriptConf)
            }
            return ending
        }
        ending.note = MashupDecisionNote(
            reason: (voiceDriven ? "no word left and the vocal stem is silent past the stop: the last line rings"
                                 : "no transcribed word left: the last line rings (transcript-only ending)") + stopNote,
            confidence: transcriptConf)
        return ending
    }
}
