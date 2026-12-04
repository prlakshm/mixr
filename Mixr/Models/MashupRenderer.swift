import Foundation

// MARK: - Offline renderer for automatic two-song mashups
//
// Given a plan from MashupPlanner and the two songs' stems, this produces the finished stereo mix: a Swift port of
// the Python engine's renderer (portfolio-engine/work/auto1, `mashup.build` and `mashup.render` with the pieces of
// engine.py, shape.py and fullsong.py they call). Rules in plain English live in work/auto1/RULES.md and are cited
// by number.
//
// Pure Swift over [Float] at 44.1 kHz: Foundation, the vendored stretcher (MashupStretcher) and the meters the
// quality gate already uses. No AVAudioEngine, no file access, no randomness: the same input gives the same
// samples, on a device or in the standalone test harness.
//
// How it stays honest:
//   * The plan says WHAT happens (turns, labels, the ending). Whatever the Python engine decides from RENDERED
//     audio is measured here on the audio this renderer made: where a voice pauses for a handoff, how loud each
//     front voice is, where the last line ends. The planner's estimates of those (from source envelopes) are
//     replaced, and the report says what was used.
//   * Every gain that changes over time is a MashupGainLane (keyframes) evaluated by the one shared evaluator and
//     listed in `MashupRender.automation`. There is no other time-varying gain, and no lane contains a step.
//   * Three transition rules are built in, each with a switch that restores the old behaviour for regression
//     tests only: the loop-seam microfade (rule 26), the overlapped join after the body (rule 27), and a voice
//     that is never cut at a fade ending (rule 28). So are one kick at a time and the drum alignment (rule 9), and
//     the ramp that brings the final chorus back after the peak's beat drop (rule 21).
//
// What a render is made of, in the order it is mixed:
//   1. the lead's body, one continuous stretch per stem, with per-section stem levels; when the lead's chorus has
//      no kick on every beat, a programmed kick under its chorus bars (its own kick filtered out from under it);
//   2. the guest's turns: its voice over the lead's band (layer), or its whole record with the two bands crossing
//      over four bars and the guest moved onto the running drums (switch);
//   3. the guest underneath the lead's last chorus (background layer);
//   4. the peak moment: a beat drop with the guest's anchor line called out twice;
//   5. the intro build, a sung teaser, the riser into the final chorus;
//   6. the ending (ring, play out, fade, record stop), the master and the end trim.
//
// Passing the quality gate and the parity checks is necessary, not sufficient: nothing here is a claim about
// how a render sounds.

/// One song's four stems: planar stereo Float32 at 44.1 kHz.
nonisolated struct MashupStems: Sendable {
    var vocals: [[Float]]
    var drums: [[Float]]
    var bass: [[Float]]
    var other: [[Float]]

    /// Mono stems are doubled to two channels.
    init(vocals: [[Float]], drums: [[Float]], bass: [[Float]], other: [[Float]]) {
        self.vocals = MashupDSP.stereo(vocals)
        self.drums = MashupDSP.stereo(drums)
        self.bass = MashupDSP.stereo(bass)
        self.other = MashupDSP.stereo(other)
    }

    subscript(_ stem: MashupStem) -> [[Float]] {
        switch stem {
        case .vocals: vocals
        case .drums: drums
        case .bass: bass
        case .other: other
        }
    }

    /// The record's length is its vocal stem's (the engine's `len(s.audio["vocals"])`).
    var frames: Int { vocals.first?.count ?? 0 }
}

/// The mix buses, summed by the master.
nonisolated enum MashupBus: Int, Codable, Sendable, CaseIterable {
    case vocals, inst, bass, beat, fx

    var name: String {
        switch self {
        case .vocals: "vocals"
        case .inst: "inst"
        case .bass: "bass"
        case .beat: "beat"
        case .fx: "fx"
        }
    }
}

extension MashupStem {
    /// Which bus a stem plays on (fullsong.BUS): drums and music share one.
    nonisolated var bus: MashupBus {
        switch self {
        case .vocals: .vocals
        case .drums, .other: .inst
        case .bass: .bass
        }
    }
}

/// One gain lane the renderer applied, and what it was applied to.
nonisolated struct MashupAutomationEntry: Codable, Sendable, Equatable {
    /// A clip ("lead body drums") or a bus ("bus inst").
    var target: String
    var lane: MashupGainLane
}

/// One clip the renderer placed on the timeline.
nonisolated struct MashupClipPlacement: Codable, Sendable, Equatable {
    var name: String
    var bus: String
    /// Output sample where the clip starts, and its length.
    var startSample: Int
    var frames: Int
    /// Constant gain on the clip (its lanes are in `automation` under the same name).
    var gain: Double
}

nonisolated struct MashupRenderInput: Sendable {
    var plan: MashupPlan
    var lead: MashupSongAnalysis
    var guest: MashupSongAnalysis
    var leadStems: MashupStems
    var guestStems: MashupStems
    /// The riser sound effect that runs up to the final chorus (the app's Resources/SFX/riser.wav: mono or stereo
    /// Float32 at 44.1 kHz). nil renders without one.
    var riser: [[Float]]?

    init(plan: MashupPlan, lead: MashupSongAnalysis, guest: MashupSongAnalysis, leadStems: MashupStems, guestStems: MashupStems,
         riser: [[Float]]? = nil) {
        self.plan = plan
        self.lead = lead
        self.guest = guest
        self.leadStems = leadStems
        self.guestStems = guestStems
        self.riser = riser
    }
}

/// What the renderer measured and did, in the Python engine's own JSON shape (`bar`, `first_vocal_bar`,
/// `sections`, `report.turns`, `report.ending`, …) so the prototype's checkers read a Swift render unchanged.
nonisolated struct MashupRenderReport: Codable, Sendable {
    struct Turn: Codable, Sendable {
        var block: Int
        var blocks: [Int]
        /// Output seconds where the front voice changes hands, as rendered.
        var handoffIn: Double
        var handoffOut: Double
        var why: [String]
        /// Milliseconds the guest's clips were moved to sit on the running drums (switch pairs).
        var lagMs: Int
        /// The lag as measured, before the 40 ms limit.
        var measuredLagMs: Int?
        var gainDb: Double
        /// The voice's loudness over the turn, measured on the rendered clip (LUFS over its singing frames).
        var voiceLUFS: Double
        /// What the planner had estimated from the source envelope.
        var plannedHandoffIn: Double
        var plannedHandoffOut: Double
        var plannedGainDb: Double

        enum CodingKeys: String, CodingKey {
            case block, blocks, why
            case handoffIn = "t_in", handoffOut = "t_out", lagMs = "lag_ms", measuredLagMs = "phase_ms", gainDb = "gain_db"
            case voiceLUFS = "voice_lufs", plannedHandoffIn = "planned_t_in", plannedHandoffOut = "planned_t_out", plannedGainDb = "planned_gain_db"
        }
    }

    struct Section: Codable, Sendable {
        var label: String
        var start: Int
        var bars: Int
        var singer: String?
        var layer: String?
    }

    /// The peak moment as rendered (rule 21).
    struct Peak: Codable, Sendable {
        /// Output seconds where the beat drops out, the bars it stays out, and where the final chorus comes in.
        var t: Double
        var bars: Int
        var final: Double
        /// Guest source seconds of the line that is called out twice.
        var callSource: [Double]
        /// The rendered call: its length, where its two copies start, and its gain.
        var callSeconds: Double
        var callTimes: [Double]
        var callGainDb: Double
        /// The drop's length as the planner estimated it from the source span.
        var plannedBars: Int

        enum CodingKeys: String, CodingKey {
            case t, bars, final
            case callSource = "call_src", callSeconds = "call_s", callTimes = "call_t", callGainDb = "call_gain_db", plannedBars = "planned_bars"
        }
    }

    /// A background layer as rendered: the guest underneath the lead's last chorus.
    struct Layer: Codable, Sendable {
        var leadBlock: Int
        var guestBlock: Int
        var blocks: Int
        /// The gain applied, including the 8 dB a background voice sits under the front one, and the level of the
        /// rendered clip it was worked out from.
        var gainDb: Double
        var voiceLUFS: Double

        enum CodingKeys: String, CodingKey {
            case blocks
            case leadBlock = "lead_block", guestBlock = "guest_block", gainDb = "gain_db", voiceLUFS = "voice_lufs"
        }
    }

    struct Riser: Codable, Sendable {
        /// Output seconds where the riser starts and ends (it ends on the final chorus's downbeat).
        var start: Double
        var end: Double
        var gain: Double
    }

    struct Details: Codable, Sendable {
        var turns: [Turn]
        var teaserBars: Int
        var ending: String
        var voiceFades: Bool
        /// Output seconds where the closing fade starts (the last sung frame, or the plan's fixed point).
        var lastWord: Double
        var endSource: [Double]
        /// The lead's chorus voice level every front voice is matched to, LUFS (rule 7).
        var targetVoiceLUFS: Double
        var peak: Peak?
        var layers: [Layer]
        var riser: Riser?
        /// How evenly the lead's own kick lands on the four beats of its first chorus (1 = four on the floor), and
        /// whether a programmed kick carries its choruses instead (under 0.45). nil when it could not be measured.
        var fourFloor: Double?
        var programmedKick: Bool
        /// Output bars the programmed kick plays.
        var kickBars: Int
        /// Where the kick detector reads a kick that is exactly on the grid, where it reads the lead's drums against
        /// that, and how sure it is. The programmed kick moves onto the lead's drums when sure (1.5) and within 40 ms.
        var zeroMs: Int
        var leadRelMs: Int
        var leadPhaseConfidence: Double
        /// Switch pairs: the gain that level-matches the guest's record to the lead's choruses, dB.
        var bandGainDb: Double?

        enum CodingKeys: String, CodingKey {
            case turns, ending, peak, layers, riser
            case teaserBars = "teaser_bars", voiceFades = "voice_fades", lastWord = "last_word", endSource = "end_src"
            case targetVoiceLUFS = "target_voice_lufs", fourFloor = "four_floor", programmedKick = "programmed_kick", kickBars = "kick_bars"
            case zeroMs = "zero_ms", leadRelMs = "lead_rel_ms", leadPhaseConfidence = "lead_phase_conf", bandGainDb = "band_gain_db"
        }
    }

    struct Master: Codable, Sendable {
        var driveDb: Double
        var sustainedReductionDb: Double
        var mixPeak: Double
        var headroomGainDb: Double
        var truePeakDb: Double
    }

    var name: String?
    var style: String
    var lead: String
    var guest: String
    var bpm: Int
    var bar: Double
    var semis: Int
    var leadSemis: Int
    var rates: [Double]
    var firstVocalBar: Int
    var sections: [Section]
    var report: Details
    var lufs: Double
    var duration: Double
    var master: Master
    /// Source bar the intro's 8-bar loop starts on.
    var introWindowBar: Int
    /// Output seconds of the edits a checker should look at: the intro's loop seam and the join after the body.
    var seamSeconds: Double
    var joinSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case name, style, lead, guest, bpm, bar, semis, rates, sections, report, lufs, duration, master
        case leadSemis = "lead_semis", firstVocalBar = "first_vocal_bar", introWindowBar = "intro_window_bar"
        case seamSeconds = "seam_s", joinSeconds = "join_s"
    }
}

nonisolated struct MashupRender: Sendable {
    /// The finished mix: two channels, 44.1 kHz.
    var channels: [[Float]]
    var sampleRate: Double
    /// The two voices as mixed, before the master (mono, the mix's length): the lead's and the guest's.
    var leadVoice: [Float]
    var guestVoice: [Float]
    /// False when the guest never sings (its tap is silence).
    var hasGuestVoice: Bool
    /// The lead's drums as mixed, before the master (mono).
    var leadDrums: [Float]
    /// The guest's drums as mixed, before the master (mono). Empty unless whole records trade places.
    var guestDrums: [Float]
    /// The programmed kick as mixed, before the master's soft clip (mono). Empty unless the lead needs one.
    var programmedKick: [Float]
    var report: MashupRenderReport
    /// Every gain lane the renderer applied, in order.
    var automation: [MashupAutomationEntry]
    /// Every clip it placed.
    var placements: [MashupClipPlacement]
}

nonisolated enum MashupRenderError: Error, Equatable {
    /// The plan names a song the input does not carry.
    case wrongSongs(String)
    case emptyStems(String)
    /// The plan and the analysis disagree (a turn names a block the song does not have).
    case planMismatch(String)
}

nonisolated enum MashupRenderer {
    static let sampleRate = MashupDSP.sampleRate

    struct Options: Sendable {
        /// The stretcher's windows and formant correction (the owner is still deciding them by ear).
        var stretch = MashupStretcher.Settings()
        /// Stretch several stems at once. The samples do not depend on it.
        var parallel = true
        // Regression switches. Each `false` restores what the engine did before the Dec 1 fix, so a test can show
        // the old behaviour failing. Never switched off in the app.
        /// Rule 26: a 5 ms microfade on each side of the intro's loop seam.
        var seamMicrofade = true
        /// Rule 27: whatever follows the body overlaps the body's own 30 ms fade-out.
        var overlappedJoin = true
        /// Rule 28: a singer with no line end in reach fades out with the band instead of being cut after two bars.
        var voiceNeverCut = true
        /// Rule 9: where the programmed kick plays, a record's own kick is filtered out from under it.
        var oneKick = true
        /// Rule 9: where two drum parts are heard together (a switch's crossing), the guest's record is moved onto
        /// the running drums.
        var alignDrums = true
        /// Rule 21: after the peak's beat drop the final chorus comes back over 5 ms before its downbeat. `false` is
        /// the prototype's own behaviour, a gain that jumps from 0 to 1 between two samples.
        var rampedSlam = true

        /// The law of the 4-bar band crossfade when whole records trade places. `.sineSquared` is the prototype's
        /// (the two gains always sum to one); `.equalPower` keeps the summed power of unrelated material constant.
        /// The owner decides by ear; the tests measure both.
        var bandCrossfade: MashupRamp = .sineSquared
        /// How the body arrives on the first downbeat, where the intro's loops stop.
        enum Entrance: String, Sendable, CaseIterable {
            /// The prototype's: the loops fade out over their last 12–20 ms and the body fades in over its first
            /// 30 ms, two fades meeting on the downbeat.
            case twoFades = "two-fades"
            /// Rule 26's treatment of the intro's other hard cut on a downbeat: a 5 ms microfade on each side.
            case microfade
            /// Rule 27's construction, mirrored: the body arrives 30 ms early on its own lead-in (the record just
            /// before its first bar, from the same stretch) while the loops fade out across the same 30 ms, an
            /// equal-power crossfade with real overlap. It applies when no sung teaser precedes the body (a teaser
            /// hands over with 3 ms on each side) and the record has 30 ms before its first bar; otherwise the
            /// entrance is the prototype's.
            case overlapped
        }
        /// The prototype's by default, so the renders approved by ear do not change: the other two change the
        /// first downbeat of every mashup, and the owner decides by ear. The tests measure all three.
        var entrance: Entrance = .twoFades

        init() {}
    }

    // Engine constants (mashup.py / shape.py / fullsong.py).
    static let introBars = MashupPlanner.introBars
    /// A background voice sits about 8 dB under the front one (rule 4).
    static let backgroundGain = MashupPlanner.backgroundGain
    /// The last line rings this long (rule 12).
    static let ringSeconds = 1.5
    /// The body's own fade at each end, and the fade every later clip gets.
    static let clipFadeSeconds = 0.03
    /// A teaser hands over to the body with 3 ms on each side.
    static let teaserFadeSeconds = 0.003
    /// engine.Mix.add's default edge fade.
    static let defaultFadeSeconds = 0.012
    static let seamSeconds = MashupPlanner.seamSeconds
    static let joinSeconds = MashupPlanner.joinSeconds
    /// When whole records trade places, the two bands cross over four bars centred on the turn's edge.
    static let bandCrossBars = 2.0
    /// A lead whose kick is this uneven across the four beats of its first chorus gets a programmed kick under its
    /// choruses (fullsong.four_floor under 0.45), at this level on the beat bus.
    static let fourFloorLimit = 0.45
    static let kickGain = 0.8
    /// Rule 9, one kick: under the programmed kick a record's own drums keep only what is above this corner.
    static let ownKickCornerHz = 180.0
    /// Rule 9, alignment: the guest's record moves at most this far onto the running drums, and the programmed kick
    /// follows the lead's own drum phase only when the detector is this sure (peak over median score).
    static let maxLagMs = 40
    static let gridPhaseConfidence = 1.5
    /// Rule 21, the peak moment: the beat drops out over 40 ms, the music thins to what is above 400 Hz at 0.3, the
    /// called line sits 2 dB under the chorus voice it answers, and the final chorus comes back over 5 ms.
    static let peakDropSeconds = 0.04
    static let peakThinCornerHz = 400.0
    static let peakThinGain = 0.3
    static let peakCallDb = -2.0
    static let peakReturnSeconds = 0.005
    /// The riser into the final chorus: the engine's 0.25, halved for a clean arrangement, with a 20 ms closing fade.
    static let riserGain = 0.125
    static let riserFadeOutSeconds = 0.02

    /// Per-section stem levels (fullsong.TREAT): vocals, drums, bass, other. "drive" keeps the band up under a
    /// guest turn so a verse slot never sags (rule 10).
    static func treatment(_ label: MashupLabel, _ stem: MashupStem) -> Double {
        let row: (Double, Double, Double, Double)
        switch label {
        case .verse: row = (1.0, 0.9, 0.6, 0.5)
        case .verse2: row = (1.0, 0.95, 0.7, 0.6)
        case .chorus: row = (1.0, 1.0, 1.0, 1.0)
        case .final: row = (1.0, 1.08, 1.08, 1.08)
        case .bridge: row = (1.0, 0.0, 0.4, 0.9)
        case .breakdown: row = (1.0, 0.3, 0.6, 1.0)
        case .pre: row = (1.0, 0.5, 0.3, 0.85)
        case .drive: row = (1.0, 0.95, 0.9, 0.85)
        case .tail, .intro, .outro: row = (1.0, 1.0, 0.7, 0.7)
        }
        switch stem {
        case .vocals: return row.0
        case .drums: return row.1
        case .bass: return row.2
        case .other: return row.3
        }
    }

    // MARK: Clips (engine.clip / shape.stretch)

    private static func zeros(_ frames: Int) -> [[Float]] {
        [[Float](repeating: 0, count: max(frames, 0)), [Float](repeating: 0, count: max(frames, 0))]
    }

    /// The stretcher sees this much of the record on each side of a clip.
    static let clipRunInSeconds = 0.5

    /// engine.clip: `bars` source bars from bar `i`, rendered to exactly `seconds`. The stretcher sees half a second
    /// of the record on each side, so the clip's own edges are clean. `leadIn` keeps that many samples of the run-in
    /// in front of the clip (the record just before bar `i`, from the same stretch; zeros where the record has none).
    static func clip(_ song: MashupSongAnalysis, _ stems: MashupStems, _ stem: MashupStem, bar i: Int, bars: Int,
                     seconds target: Double, semitones: Double, settings: MashupStretcher.Settings, leadIn: Int = 0) throws -> [[Float]] {
        let a = song.t(i), b = song.t(i + bars)
        let pad = clipRunInSeconds
        let audio = stems[stem]
        let total = audio[0].count
        let sa = Int(max(a - pad, 0) * sampleRate), sb = Int(b * sampleRate + pad * sampleRate)
        let lo = min(sa, total), hi = min(max(sb, lo), total)
        let want = Int((target * sampleRate).rounded(.toNearestOrEven))
        guard hi > lo, want > 0, b > a else { return zeros(want + leadIn) }
        let rate = (b - a) / target
        let y = try MashupStretcher.timeStretch(audio, frames: lo..<hi, sampleRate: sampleRate, stretchFactor: rate,
                                                semitones: semitones, stem: stem, settings: settings).channels
        let start = Int((a - Double(sa) / sampleRate) / rate * sampleRate)
        let keep = min(max(leadIn, 0), start)
        return y.map { ch in
            var out = [Float](repeating: 0, count: want + leadIn)
            let n = min(want, ch.count - start)
            if n > 0 { out.replaceSubrange((leadIn - keep)..<(leadIn + n), with: ch[(start - keep)..<(start + n)]) }
            return out
        }
    }

    /// How many stretched samples of the record `clip` has in hand before the clip's first sample.
    static func runIn(_ song: MashupSongAnalysis, bar i: Int, bars: Int, seconds target: Double) -> Int {
        let a = song.t(i), b = song.t(i + bars)
        guard b > a, target > 0 else { return 0 }
        let sa = Int(max(a - clipRunInSeconds, 0) * sampleRate)
        return max(Int((a - Double(sa) / sampleRate) / ((b - a) / target) * sampleRate), 0)
    }

    /// shape.stretch: the record from `t0` to `t1` seconds at the shared tempo (`rate` source seconds per output
    /// second).
    static func span(_ stems: MashupStems, _ stem: MashupStem, from t0: Double, to t1: Double, rate: Double,
                     semitones: Double, settings: MashupStretcher.Settings) throws -> [[Float]] {
        let audio = stems[stem]
        let total = audio[0].count
        let a0 = min(Int(max(t0 - 0.5, 0) * sampleRate), total), b0 = min(max(Int(t1 * sampleRate), 0), total)
        guard b0 > a0 else { return zeros(0) }
        let y = try MashupStretcher.timeStretch(audio, frames: a0..<b0, sampleRate: sampleRate, stretchFactor: rate,
                                                semitones: semitones, stem: stem, settings: settings).channels
        let start = Int((t0 - Double(a0) / sampleRate) / rate * sampleRate)
        return y.map { start < $0.count ? Array($0[start...]) : [] }
    }

    // MARK: The intro's loop window (engine.inst_windows / fullsong.full_window)

    /// Band energy of `n` bars from bar `i`: RMS of drums, bass and other together.
    private static func bandEnergy(_ s: MashupSongAnalysis, _ i: Int, _ n: Int) -> Double {
        guard i < s.bars.count else { return 0 }
        let rows = (max(i, 0)..<min(i + n, s.bars.count)).map { j -> Double in
            let r = s.bars[j].rms
            return r.drums * r.drums + r.bass * r.bass + r.other * r.other
        }
        return rows.isEmpty ? 0 : (rows.reduce(0, +) / Double(rows.count)).squareRoot()
    }

    /// Steady instrumental windows: every bar regular, the window within 72 % of the loudest, and no bar under
    /// 60 % of the window's own level (an average can hide a stop-time break).
    static func instrumentalWindows(_ s: MashupSongAnalysis, per: Int, bars n: Int) -> [Int] {
        let span = n * per
        func regular(_ j: Int) -> Bool { abs(s.bars[j].dur / s.barSeconds - 1) < 0.06 }
        var candidates: [(energy: Double, bar: Int)] = []
        var i = 0
        while i < s.bars.count - span {
            if (i..<(i + span)).allSatisfy(regular) { candidates.append((bandEnergy(s, i, span), i)) }
            i += per
        }
        guard let top = candidates.map(\.energy).max() else { return [] }
        return candidates.filter { c in
            c.energy > 0.72 * top && (0..<span).map { bandEnergy(s, c.bar + $0, 1) }.min()! > 0.6 * bandEnergy(s, c.bar, span)
        }.map(\.bar)
    }

    /// The first steady instrumental window with no bar that is mostly silent drums (more than 60 % of its 50 ms
    /// frames under −55 dB), measured on the drum stem. nil when the song has no steady window.
    static func introWindow(_ s: MashupSongAnalysis, _ stems: MashupStems, per: Int, bars n: Int = 8) -> Int? {
        let windows = instrumentalWindows(s, per: per, bars: n)
        let drums = MashupDSP.mono(stems.drums)
        func worst(_ i: Int) -> Double {
            var out = 0.0
            for b in 0..<(n * per) {
                let a = min(Int(s.t(i + b) * sampleRate), drums.count), e = min(Int(s.t(i + b + 1) * sampleRate), drums.count)
                let frames = max(e - a, 0) / 2205
                guard frames > 0 else { continue }  // numpy's mean of nothing is NaN, which never beats `out`
                var quiet = 0
                for f in 0..<frames {
                    var sum = 0.0
                    for j in (a + f * 2205)..<(a + (f + 1) * 2205) { sum += Double(drums[j]) * Double(drums[j]) }
                    if 20 * log10((sum / 2205).squareRoot() + 1e-9) < -55 { quiet += 1 }
                }
                out = max(out, Double(quiet) / Double(frames))
            }
            return out
        }
        return windows.first { worst($0) <= 0.6 } ?? windows.first
    }

    // MARK: The mix

    /// The buses and voice taps of one render, with the bookkeeping of what was applied (engine.Mix plus
    /// mashup.tap). A class so the big buffers are never copied.
    private final class Mix {
        let frames: Int
        var bus: [[[Float]]]
        var voiceA: [Float]
        var voiceB: [Float]
        var drumsA: [Float]
        /// The guest's drums: only kept when whole records trade places (empty otherwise).
        var drumsB: [Float]
        var hasGuestVoice = false
        var automation: [MashupAutomationEntry] = []
        var placements: [MashupClipPlacement] = []

        enum Tap { case voiceA, voiceB, drumsA, drumsB }

        init(frames: Int, guestDrums: Bool) {
            self.frames = frames
            bus = MashupBus.allCases.map { _ in [[Float](repeating: 0, count: frames), [Float](repeating: 0, count: frames)] }
            voiceA = [Float](repeating: 0, count: frames)
            voiceB = [Float](repeating: 0, count: frames)
            drumsA = [Float](repeating: 0, count: frames)
            drumsB = guestDrums ? [Float](repeating: 0, count: frames) : []
        }

        func time(_ sample: Int) -> Double { Double(sample) / sampleRate }

        /// Multiplies a clip by a lane (the clip starts at output sample `start`) and records the lane.
        func apply(_ lane: MashupGainLane, to clip: inout [[Float]], startingAt start: Int, target: String) {
            automation.append(MashupAutomationEntry(target: target, lane: lane))
            let n = clip.map(\.count).min() ?? 0
            let g = lane.fill(from: start, count: n, sampleRate: sampleRate)
            for c in clip.indices {
                clip[c].withUnsafeMutableBufferPointer { p in for i in 0..<n { p[i] *= g[i] } }
            }
        }

        /// engine.Mix.add: sums a clip into a bus at `start`, times `gain`, with an equal-power fade-in over its
        /// first `fadeIn` seconds and fade-out over its last `fadeOut` (sin and cos quarter waves). The same audio
        /// goes to `tap` when one is named.
        func add(_ b: MashupBus, _ clip: [[Float]], at start: Int, gain: Float = 1, fadeIn: Double = defaultFadeSeconds,
                 fadeOut: Double = defaultFadeSeconds, tap: Tap? = nil, name: String) {
            let n = min(clip.map(\.count).min() ?? 0, frames - start)
            guard n > 0, start >= 0 else { return }
            let a = min(Int(fadeIn * sampleRate), n), z = min(Int(fadeOut * sampleRate), n)
            var rise: [Float] = [], fall: [Float] = []
            if a > 1 {
                let lane = MashupGainLane(name: "fade in", ramp: .equalPower, keys: [MashupGainKey(time(start), 0), MashupGainKey(time(start + a - 1), 1)])
                automation.append(MashupAutomationEntry(target: name, lane: lane))
                rise = lane.fill(from: start, count: a, sampleRate: sampleRate)
            }
            if z > 1 {
                let lane = MashupGainLane(name: "fade out", ramp: .equalPower, keys: [MashupGainKey(time(start + n - z), 1), MashupGainKey(time(start + n - 1), 0)])
                automation.append(MashupAutomationEntry(target: name, lane: lane))
                fall = lane.fill(from: start + n - z, count: z, sampleRate: sampleRate)
            }
            placements.append(MashupClipPlacement(name: name, bus: b.name, startSample: start, frames: n, gain: Double(gain)))
            var tapSum = tap == nil ? [] : [Float](repeating: 0, count: n)
            for c in 0..<2 {
                let source = clip[min(c, clip.count - 1)]
                source.withUnsafeBufferPointer { s in
                    bus[b.rawValue][c].withUnsafeMutableBufferPointer { out in
                        for i in 0..<n {
                            var v = s[i] * gain
                            if i < rise.count { v *= rise[i] }
                            if i >= n - fall.count { v *= fall[i - (n - fall.count)] }
                            out[start + i] += v
                            if tap != nil { tapSum[i] += v }
                        }
                    }
                }
            }
            guard let tap else { return }
            func sum(into buffer: inout [Float]) { for i in 0..<n { buffer[start + i] += tapSum[i] * 0.5 } }
            switch tap {
            case .voiceA: sum(into: &voiceA)
            case .voiceB: sum(into: &voiceB); hasGuestVoice = true
            case .drumsA: sum(into: &drumsA)
            case .drumsB: if !drumsB.isEmpty { sum(into: &drumsB) }
            }
        }

        /// Crossfades a clip toward its own high-passed copy along a lane (0 = the clip as it is, 1 = only what is
        /// above `corner`) and records the lane: how a record's kick makes way for the programmed one (rule 9).
        func thin(_ clip: inout [[Float]], above corner: Double, by lane: MashupGainLane, startingAt start: Int, target: String) {
            automation.append(MashupAutomationEntry(target: target, lane: lane))
            let n = clip.map(\.count).min() ?? 0
            let m = lane.fill(from: start, count: n, sampleRate: sampleRate)
            for c in clip.indices {
                let top = MashupDSP.highPassed(clip[c], corner)
                clip[c].withUnsafeMutableBufferPointer { p in for i in 0..<n { p[i] = p[i] * (1 - m[i]) + top[i] * m[i] } }
            }
        }

        /// The peak's beat drop over output samples `a ..< b` (rule 21): every bus and tap follows `lane`, except
        /// that the music does not go silent but thins to its top end (what is above `corner`, at `thinGain`).
        func drop(from a: Int, to b: Int, lane: MashupGainLane, corner: Double, thinGain: Float) {
            let lo = max(a, 0), hi = min(b, frames)
            guard hi > lo else { return }
            let g = lane.fill(from: lo, count: hi - lo, sampleRate: sampleRate)
            func thinned(_ x: inout [Float]) {
                let top = MashupDSP.highPassed(x, corner, range: lo..<hi)
                x.withUnsafeMutableBufferPointer { p in for i in 0..<(hi - lo) { p[lo + i] = p[lo + i] * g[i] + top[i] * thinGain * (1 - g[i]) } }
            }
            func silenced(_ x: inout [Float]) {
                x.withUnsafeMutableBufferPointer { p in for i in 0..<(hi - lo) { p[lo + i] *= g[i] } }
            }
            for b in MashupBus.allCases {
                automation.append(MashupAutomationEntry(target: "bus \(b.name): the beat drops out for the peak", lane: lane))
                for c in 0..<2 {
                    if b == .inst { thinned(&bus[b.rawValue][c]) } else { silenced(&bus[b.rawValue][c]) }
                }
            }
            automation.append(MashupAutomationEntry(target: "taps: the beat drops out for the peak", lane: lane))
            silenced(&voiceA)
            silenced(&voiceB)
            thinned(&drumsA)
            if !drumsB.isEmpty { thinned(&drumsB) }
        }

        /// Applies one lane to a whole bus from `start` on (a closing fade) and records it.
        func applyToEverything(from start: Int, lane l: MashupGainLane, buses: [MashupBus], taps: Bool, target: String) {
            let first = max(start, 0)
            guard first < frames else { return }
            let g = l.fill(from: first, count: frames - first, sampleRate: sampleRate)
            for b in buses {
                automation.append(MashupAutomationEntry(target: "bus \(b.name): \(target)", lane: l))
                for c in 0..<2 { bus[b.rawValue][c].withUnsafeMutableBufferPointer { p in for i in first..<frames { p[i] *= g[i - first] } } }
            }
            if taps {
                automation.append(MashupAutomationEntry(target: "voice taps: \(target)", lane: l))
                for i in first..<frames { voiceA[i] *= g[i - first]; voiceB[i] *= g[i - first]; drumsA[i] *= g[i - first] }
                if !drumsB.isEmpty { for i in first..<frames { drumsB[i] *= g[i - first] } }
            }
        }
    }

    /// Runs `count` jobs, several at once when `parallel`, and returns their results in order.
    private static func run<T>(_ count: Int, parallel: Bool, _ job: @escaping (Int) throws -> T) throws -> [T] {
        var results = [Result<T, Error>?](repeating: nil, count: count)
        if parallel && count > 1 {
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: count) { i in
                let r = Result { try job(i) }
                lock.lock(); results[i] = r; lock.unlock()
            }
        } else {
            for i in 0..<count { results[i] = Result { try job(i) } }
        }
        return try results.map { try $0!.get() }
    }

    /// The first sample of output bar `j` of a clip, as fullsong.env indexes bars: the first index whose
    /// `int(index / (bar * SR))` reaches `j`.
    static func barBreakpoint(_ j: Int, bar: Double) -> Int {
        let samplesPerBar = bar * sampleRate
        var b = Int((Double(j) * samplesPerBar).rounded(.up))
        while Int(Double(b) / samplesPerBar) < j { b += 1 }
        while b > 0 && Int(Double(b - 1) / samplesPerBar) >= j { b -= 1 }
        return b
    }

    /// A lane of per-bar levels for a clip starting at output sample `start` (fullsong.env): each change sits on its
    /// bar line, smoothed by a 30 ms Hann window. nil when the level never changes from 1, unless `always`.
    static func barLane(_ name: String, levels: [Double], clipStart start: Int, bar: Double, always: Bool = false) -> MashupGainLane? {
        guard let first = levels.first, always || levels.contains(where: { $0 != 1 }) else { return nil }
        var keys = [MashupGainKey(Double(start) / sampleRate, first)]
        for j in 1..<levels.count where levels[j] != levels[j - 1] {
            keys.append(MashupGainKey(Double(start + barBreakpoint(j, bar: bar)) / sampleRate, levels[j]))
        }
        return MashupGainLane.stepped(name, keys)
    }

    /// The lane that follows `kickBars` (one flag per output bar of the lead's body, which starts at `bodySeconds`)
    /// along a clip placed at `clipSeconds` (output sample `start`) and `frames` samples long: 1 where the
    /// programmed kick plays, 0 elsewhere, each change on its bar line and Hann-smoothed (the engine's
    /// `kick_bars[b_idx]`, smoothed). Before the body the first bar's flag holds; after it, the last one's.
    static func kickLane(_ name: String, kickBars: [Bool], bodySeconds T0: Double, clipSeconds: Double, clipStart start: Int, frames: Int,
                         bar: Double) -> MashupGainLane {
        guard !kickBars.isEmpty, frames > 0 else { return MashupGainLane.stepped(name, [MashupGainKey(Double(start) / sampleRate, 0)]) }
        func barIndex(_ i: Int) -> Int {  // numpy: clip(int((t − T0) / bar), 0, len − 1), int() truncating toward zero
            min(max(Int((clipSeconds + Double(i) / sampleRate - T0) / bar), 0), kickBars.count - 1)
        }
        var keys = [MashupGainKey(Double(start) / sampleRate, kickBars[barIndex(0)] ? 1 : 0)]
        let first = barIndex(0), last = barIndex(frames - 1)
        if last > first {
            for j in (first + 1)...last where kickBars[j] != kickBars[j - 1] {
                // The first sample of the clip that falls in bar j.
                var i = min(max(Int(((T0 + Double(j) * bar - clipSeconds) * sampleRate).rounded(.up)), 0), frames - 1)
                while i < frames - 1 && barIndex(i) < j { i += 1 }
                while i > 0 && barIndex(i - 1) >= j { i -= 1 }
                keys.append(MashupGainKey(Double(start + i) / sampleRate, kickBars[j] ? 1 : 0))
            }
        }
        return MashupGainLane.stepped(name, keys)
    }

    // MARK: Render

    static func render(_ input: MashupRenderInput, options: Options = Options()) throws -> MashupRender {
        let plan = input.plan, job = plan.settings
        guard input.lead.id == job.lead, input.guest.id == job.guest else {
            throw MashupRenderError.wrongSongs("the plan is for \(job.lead) leading \(job.guest); got \(input.lead.id) and \(input.guest.id)")
        }
        guard input.leadStems.frames > 0, input.guestStems.frames > 0 else { throw MashupRenderError.emptyStems("a song has no audio") }
        let ls = input.lead, gs = input.guest
        let lead = try MashupPlanner.shape(ls), guest = try MashupPlanner.shape(gs)
        let SR = sampleRate
        let bar = plan.barSeconds
        let n = plan.blockCount
        guard n > 0, n <= lead.body.count, plan.sections.count == n else {
            throw MashupRenderError.planMismatch("the plan keeps \(n) lead blocks with \(plan.sections.count) sections; the song has \(lead.body.count)")
        }
        for t in plan.turns where t.guestBlocks.isEmpty || t.guestBlocks.contains(where: { $0 < 0 || $0 >= guest.body.count }) || t.leadBlock >= n {
            throw MashupRenderError.planMismatch("turn at lead block \(t.leadBlock) names guest blocks \(t.guestBlocks)")
        }
        for l in plan.backgroundLayers where l.blocks < 1 || l.guestBlock < 0 || l.guestBlock >= guest.body.count || l.leadBlock < 0 || l.leadBlock >= n {
            throw MashupRenderError.planMismatch("background layer at lead block \(l.leadBlock) names guest block \(l.guestBlock)")
        }
        let switching = job.style == .switchRecords
        let intro = introBars
        let T0 = Double(intro) * bar
        let rateLead = ls.barSeconds * Double(lead.per) / bar, rateGuest = gs.barSeconds * Double(guest.per) / bar
        let leadSemis = Double(job.leadSemis), guestSemis = Double(job.guestSemis)
        let labels = plan.sections.map(\.label)
        let BG = backgroundGain
        func sample(bar position: Double) -> Int { Int((position * bar * SR).rounded(.toNearestOrEven)) }  // engine.Mix.add's index

        // The mix is as long as the engine makes it: the whole body, before the ending rule, plus 28 bars.
        let mix = Mix(frames: Int((Double(intro + 4 * lead.body.count + 28) * bar * SR).rounded(.toNearestOrEven)), guestDrums: switching)
        let srcLead0 = ls.t(lead.barOf(0))
        let bodyStart = sample(bar: Double(intro))
        let P = plan.teaserBars
        let introBar = introWindow(ls, input.leadStems, per: lead.per) ?? lead.barOf(0)
        let ending = plan.ending
        let recordEnd = Double(input.leadStems.frames) / SR
        let sourceEnd = ending.sourceEnd

        // ── Every stretch the render needs, known from the plan alone, done up front (several at once). ──
        enum Piece: Hashable {
            case body(MashupStem), turn(Int, MashupStem), intro(MashupStem), teaser, tail(MashupStem), layer(Int), call
        }
        var jobs: [(Piece, () throws -> [[Float]])] = []
        let settings = options.stretch
        // With the overlapped entrance the body keeps 30 ms of its own lead-in, when the record has that much.
        let overlapFrames = Int(clipFadeSeconds * SR)
        let leadIn = options.entrance == .overlapped && P == 0
            && runIn(ls, bar: lead.barOf(0), bars: 4 * n * lead.per, seconds: 4 * Double(n) * bar) >= overlapFrames ? overlapFrames : 0
        // The fades on each side of the first downbeat: the body's in, and the intro's out (nil: each loop's own).
        let bodyFadeIn: Double, introFadeOut: Double?
        let prototypeFadeIn = P > 0 ? teaserFadeSeconds : clipFadeSeconds
        switch options.entrance {
        case .microfade: (bodyFadeIn, introFadeOut) = (min(prototypeFadeIn, seamSeconds), seamSeconds)
        case .overlapped where leadIn > 0: (bodyFadeIn, introFadeOut) = (clipFadeSeconds, clipFadeSeconds)
        case .twoFades, .overlapped: (bodyFadeIn, introFadeOut) = (prototypeFadeIn, nil)
        }
        for stem in MashupStem.allCases {
            jobs.append((.body(stem), {
                try clip(ls, input.leadStems, stem, bar: lead.barOf(0), bars: 4 * n * lead.per, seconds: 4 * Double(n) * bar, semitones: leadSemis,
                         settings: settings, leadIn: leadIn)
            }))
        }
        // A turn is the guest's voice over the lead's band (layer) or the guest's whole record (switch).
        let turnStems: [MashupStem] = switching ? MashupStem.allCases : [.vocals]
        for (index, t) in plan.turns.enumerated() {
            let bars = t.leadInBars + 4 * t.guestBlocks.count + 3
            let source = guest.barOf(t.guestBlocks[0]) - t.leadInBars * guest.per
            for stem in turnStems {
                jobs.append((.turn(index, stem), {
                    try clip(gs, input.guestStems, stem, bar: source, bars: bars * guest.per, seconds: Double(bars) * bar, semitones: guestSemis, settings: settings)
                }))
            }
        }
        for (index, l) in plan.backgroundLayers.enumerated() {
            jobs.append((.layer(index), {
                try clip(gs, input.guestStems, .vocals, bar: guest.barOf(l.guestBlock), bars: 4 * l.blocks * guest.per, seconds: 4 * Double(l.blocks) * bar,
                         semitones: guestSemis, settings: settings)
            }))
        }
        if let peak = plan.peak, peak.callSource.count == 2 {
            jobs.append((.call, {
                try span(input.guestStems, .vocals, from: peak.callSource[0] - 0.05, to: peak.callSource[1] + 0.1, rate: rateGuest, semitones: guestSemis, settings: settings)
            }))
        }
        for stem in [MashupStem.drums, .bass, .other] {
            jobs.append((.intro(stem), {
                try clip(ls, input.leadStems, stem, bar: introBar, bars: 8 * lead.per, seconds: 8 * bar, semitones: leadSemis, settings: settings)
            }))
        }
        if P > 0 {
            jobs.append((.teaser, {
                try clip(ls, input.leadStems, .vocals, bar: lead.barOf(0) - P * lead.per, bars: P * lead.per, seconds: Double(P) * bar, semitones: leadSemis, settings: settings)
            }))
        }
        // What follows the body: the record's own ending (play-out), or its continuation under a fade.
        let join = options.overlappedJoin ? joinSeconds : 0
        let tailStart = sourceEnd - join * rateLead
        var voiceFades = ending.mode == .fade && ending.voiceFades
        var voiceExtension = 0.0  // source seconds the voice still sings past the stop
        var voiceTailEnd: Double? = nil
        switch ending.mode {
        case .playOut:
            for stem in MashupStem.allCases {
                jobs.append((.tail(stem), { try span(input.leadStems, stem, from: tailStart, to: recordEnd, rate: rateLead, semitones: leadSemis, settings: settings) }))
            }
        case .fade:
            if voiceFades && !options.voiceNeverCut {
                // Before rule 28: the voice ran two bars past the stop and was cut there.
                voiceFades = false
                voiceExtension = 2 * bar * rateLead
            } else if !voiceFades {
                voiceExtension = max((ending.sungEndSource ?? sourceEnd) - sourceEnd, 0)
            }
            let bandEnd = min(sourceEnd + voiceExtension + MashupPlanner.fadeBars * bar * rateLead + 0.5, recordEnd)
            for stem in [MashupStem.drums, .bass, .other] {
                jobs.append((.tail(stem), { try span(input.leadStems, stem, from: tailStart, to: bandEnd, rate: rateLead, semitones: leadSemis, settings: settings) }))
            }
            if voiceFades {
                voiceTailEnd = bandEnd
            } else if voiceExtension > 0 {
                voiceTailEnd = min(sourceEnd + voiceExtension + 0.15, recordEnd)
            }
            if let end = voiceTailEnd {
                jobs.append((.tail(.vocals), { try span(input.leadStems, .vocals, from: tailStart, to: end, rate: rateLead, semitones: leadSemis, settings: settings) }))
            }
        case .ring, .stop:
            break
        }
        // MIXR_MASHUP_PROFILE=1 prints where the time goes (a developer aid; it changes nothing in the render).
        let profiling = ProcessInfo.processInfo.environment["MIXR_MASHUP_PROFILE"] != nil
        var mark = Date()
        func lap(_ stage: String) {
            guard profiling else { return }
            let now = Date()
            FileHandle.standardError.write(Data(String(format: "  [profile] %@: %.2f s\n", stage, now.timeIntervalSince(mark)).utf8))
            mark = now
        }
        let work = jobs
        let rendered = try run(work.count, parallel: options.parallel) { try work[$0].1() }
        var pieces: [Piece: [[Float]]] = [:]
        for (i, j) in work.enumerated() { pieces[j.0] = rendered[i] }
        // The body's lead-in is set aside, so every measurement and lane below sees the body as it always was.
        var bodyLeadIn: [MashupStem: [[Float]]] = [:]
        if leadIn > 0 {
            for stem in MashupStem.allCases {
                let y = pieces[.body(stem)]!
                bodyLeadIn[stem] = y.map { Array($0[..<leadIn]) }
                pieces[.body(stem)] = y.map { Array($0[leadIn...]) }
            }
        }
        lap("\(work.count) stretches")

        // ── Measurements on the rendered voices (the engine measures its stretched clips, so do we). ──
        let rawA = MashupDSP.mono(pieces[.body(.vocals)]!)
        let actA = MashupPlanner.withWords(MashupDSP.activity(rawA), ls, src0: srcLead0, rate: rateLead, out0: T0, clip0: T0)
        let wordsA = MashupPlanner.withWords([Bool](repeating: false, count: actA.count), ls, src0: srcLead0, rate: rateLead, out0: T0, clip0: T0)
        // Rule 7: every front voice is matched to the lead's chorus voice.
        let chorusLevels = (0..<n).filter { labels[$0].isChorus }.map { q -> Double in
            let a = min(Int(4 * Double(q) * bar * SR), rawA.count), b = min(Int(4 * Double(q + 1) * bar * SR), rawA.count)
            return MashupDSP.loudness(Array(rawA[a..<b]))
        }
        let target = chorusLevels.isEmpty ? -70 : MashupPlanner.median(chorusLevels)
        func voiceGain(_ monoVoice: [Float]) -> (gain: Double, lufs: Double) {
            let lufs = MashupDSP.loudness(monoVoice)
            return (pow(10, max(-8, min(8, target - lufs)) / 20), lufs)
        }

        struct Turn {
            var plan: MashupTurn
            var start: Double, S: Double, E: Double
            var tIn: Double, tOut: Double
            var gain: Double, lufs: Double
        }
        var turns: [Turn] = []
        for (index, t) in plan.turns.enumerated() {
            let voice = MashupDSP.mono(pieces[.turn(index, .vocals)]!)
            let start = t.clipStart, S = t.plannedIn, E = t.plannedOut
            var tIn = t.handoffIn, tOut = t.handoffOut
            // A handoff at a line end comes from the transcript and stands. A handoff at a pause is found on the
            // rendered voices (rule 14): 0.4 s of no sound and no lyric word within a bar of the planned moment.
            if t.whyIn == "pause" {
                tIn = MashupPlanner.phraseGap(actA, t0: T0, lo: S - bar, hi: S + bar, words: wordsA).t
            }
            if t.whyOut == "pause" {
                let src0 = gs.t(guest.barOf(t.guestBlocks[0]) - t.leadInBars * guest.per)
                let actB = MashupPlanner.withWords(MashupDSP.activity(voice), gs, src0: src0, rate: rateGuest, out0: start, clip0: start)
                let wordsB = MashupPlanner.withWords([Bool](repeating: false, count: actB.count), gs, src0: src0, rate: rateGuest, out0: start, clip0: start)
                tOut = MashupPlanner.phraseGap(actB, t0: start, lo: E - bar, hi: E + bar, words: wordsB).t
            }
            let a = min(Int(Double(t.leadInBars) * bar * SR), voice.count)
            let b = min(Int(Double(t.leadInBars + 4 * t.guestBlocks.count) * bar * SR), voice.count)
            let g = voiceGain(Array(voice[a..<b]))
            turns.append(Turn(plan: t, start: start, S: S, E: E, tIn: tIn, tOut: tOut, gain: g.gain, lufs: g.lufs))
        }

        // ── The lead's drums: does its chorus carry a kick on every beat, and where do its hits sit on the grid? ──
        let firstChorus = lead.labels.firstIndex(where: \.isChorus) ?? 0
        let fourFloor = MashupDSP.fourFloor(drums: input.leadStems.drums, song: ls, bar: lead.barOf(firstChorus))
        let programmedKick = fourFloor < fourFloorLimit  // NaN (nothing to measure) never asks for a kick
        // The detector reads every kick late by a fixed amount; the programmed kick, exactly on the grid, is the zero.
        let zero = MashupDSP.gridPhase(drums: MashupDSP.kickBus(bars: 16, bar: bar), bar: bar).ms
        let leadPhase = MashupDSP.gridPhase(drums: MashupDSP.mono(pieces[.body(.drums)]!), bar: bar)
        let leadRel = leadPhase.confidence >= gridPhaseConfidence && abs(leadPhase.ms - zero) <= maxLagMs ? leadPhase.ms - zero : 0
        // Switch: the guest's record is level-matched to the lead's over their choruses (mashup.scale, from the
        // analysis' per-bar stem levels).
        func chorusLevel(_ x: MashupSongShape) -> Double {
            var rows: [Double] = []
            for (k, label) in x.labels.enumerated() where label.isChorus {
                for i in x.barOf(k)..<(x.barOf(k) + 4 * x.per) where i < x.song.bars.count { rows.append(x.song.bars[i].rms.sumOfSquares) }
            }
            return rows.isEmpty ? 0 : (rows.reduce(0, +) / Double(rows.count)).squareRoot()
        }
        let guestChorusLevel = chorusLevel(guest)
        let bandGain = guestChorusLevel > 0 ? chorusLevel(lead) / guestChorusLevel : 1

        // ── The lead body: the record itself, in order, one continuous stretch per stem (mashup.render). ──
        // The lead's voice steps back for each turn: under the guest where chorus meets chorus (rule 18), out
        // cleanly at the line end everywhere else.
        var leadVoiceKeys = [MashupGainKey(T0, 1)]
        for tr in turns {
            let ti = tr.tIn, to = tr.tOut
            if tr.plan.overlapIn {
                leadVoiceKeys += [MashupGainKey(ti, 1), MashupGainKey(ti + 0.2, BG), MashupGainKey(ti + bar, BG), MashupGainKey(ti + 2 * bar, 0)]
            } else {
                leadVoiceKeys += [MashupGainKey(ti, 1), MashupGainKey(ti + 0.25, 0)]
            }
            if tr.plan.overlapOut {
                leadVoiceKeys += [MashupGainKey(max(to - 2 * bar, ti + 2 * bar), 0), MashupGainKey(max(to - bar, ti + 2 * bar), BG),
                                  MashupGainKey(to, BG), MashupGainKey(to + 0.2, 1)]
            } else {
                leadVoiceKeys += [MashupGainKey(max(to - 0.25, ti + 0.3), 0), MashupGainKey(to, 1)]
            }
        }
        let leadVoiceLane = MashupGainLane.ramped("front voice hands over to the guest and back", .sineSquared, leadVoiceKeys)
        // When whole records trade places the lead's band makes way for the guest's over four bars centred on each
        // edge of the turn, and comes back the same way (rule 19).
        let cross = bandCrossBars * bar
        var leadBandKeys = [MashupGainKey(0, 1)]
        for tr in turns {
            leadBandKeys += [MashupGainKey(tr.S - cross, 1), MashupGainKey(tr.S + cross, 0), MashupGainKey(tr.E - cross, 0), MashupGainKey(tr.E + cross, 1)]
        }
        let leadBandLane = MashupGainLane.ramped("band makes way for the guest's record and returns", options.bandCrossfade, leadBandKeys)
        // The programmed kick plays under every chorus bar of a lead that needs one; its own kick makes way there.
        let barLabels = labels.flatMap { [$0, $0, $0, $0] }
        let kickBars = barLabels.map { programmedKick && $0.isChorus }
        let bodyFrames = Int(4 * Double(n) * bar * SR)  // fullsong.env's length; the clip may be one sample longer
        for stem in MashupStem.allCases {
            var y = pieces.removeValue(forKey: .body(stem))!
            for c in y.indices where y[c].count > bodyFrames { y[c].removeLast(y[c].count - bodyFrames) }
            // With the overlapped entrance the clip begins on its lead-in, 30 ms before the first downbeat, and its
            // fade-in is over by the downbeat. The lanes are placed in output time, so the body itself gets the same
            // gains either way.
            if let head = bodyLeadIn[stem] { y = zip(head, y).map { $0 + $1 } }
            let firstSample = bodyStart - leadIn
            let name = "lead body \(stem.rawValue)"
            var levels: [Double] = []
            for label in labels {
                for b in 0..<4 {
                    // The drums sit out the last two bars of a pre-chorus.
                    levels.append(label == .pre && b >= 2 && stem == .drums ? 0 : treatment(label, stem))
                }
            }
            if let lane = barLane("section levels", levels: levels, clipStart: bodyStart, bar: bar) {
                mix.apply(lane, to: &y, startingAt: firstSample, target: name)
            }
            if stem == .vocals, !turns.isEmpty { mix.apply(leadVoiceLane, to: &y, startingAt: firstSample, target: name) }
            if stem != .vocals, switching, !turns.isEmpty { mix.apply(leadBandLane, to: &y, startingAt: firstSample, target: name) }
            if stem == .drums, programmedKick, options.oneKick,
               let lane = barLane("own kick makes way for the programmed one", levels: kickBars.map { $0 ? 1 : 0 }, clipStart: bodyStart, bar: bar, always: true) {
                mix.thin(&y, above: ownKickCornerHz, by: lane, startingAt: firstSample, target: name)
            }
            mix.add(stem.bus, y, at: firstSample, fadeIn: bodyFadeIn, fadeOut: clipFadeSeconds,
                    tap: stem == .vocals ? .voiceA : stem == .drums ? .drumsA : nil, name: name)
        }
        // The programmed kick: one clip per run of chorus bars, on the lead's own drum phase (rule 9).
        if programmedKick {
            let late = -Int((Double(-leadRel) / 1000 * SR).rounded(.toNearestOrEven))  // mashup.shift(bus, −lead_rel)
            var b = 0
            while b < kickBars.count {
                guard kickBars[b] else { b += 1; continue }
                var e = b
                while e < kickBars.count && kickBars[e] { e += 1 }
                let z = MashupDSP.kickBus(bars: e - b, bar: bar)
                mix.add(.beat, [z, z], at: sample(bar: Double(intro + b)) + late, gain: Float(kickGain), name: "programmed kick, body bars \(b)–\(e - 1)")
                b = e
            }
        }

        // ── The second song's turns: its voice over the lead's band (layer), or its whole record (switch). ──
        var lags: [(used: Int, measured: Int?)] = []
        for (index, tr) in turns.enumerated() {
            let ti = tr.tIn, to = tr.tOut
            let at = sample(bar: tr.start / bar)
            // Rule 9: only where two drum parts are heard together (a switch's crossing) can they flam, so only
            // there is the guest moved: measured straight against the running drums, and used when within 40 ms.
            var lag = 0
            var measured: Int? = nil
            if switching, let drums = pieces[.turn(index, .drums)] {
                let a0 = Int((tr.S - cross) * SR), a1 = Int((tr.S + cross) * SR)
                let g0 = a0 - Int(tr.start * SR)
                let lo = min(max(g0, 0), drums[0].count), hi = min(max(g0 + (a1 - a0), lo), drums[0].count)
                let segment = MashupDSP.mono(drums.map { Array($0[lo..<hi]) })
                // The running drums over the same stretch of the timeline: the lead's as mixed, plus the programmed
                // kick. (The engine starts its reference at a0 even when the clip begins later than that.)
                let r0 = a0 + (lo - g0)
                var reference = [Float](repeating: 0, count: segment.count)
                let first = max(-r0, 0), last = min(segment.count, mix.frames - r0)
                if first < last {
                    mix.bus[MashupBus.beat.rawValue][0].withUnsafeBufferPointer { beat in
                        for i in first..<last { reference[i] = mix.drumsA[r0 + i] + beat[r0 + i] }
                    }
                }
                let found = MashupDSP.grooveLag(reference: reference, drums: segment)
                measured = found
                if options.alignDrums, abs(found) <= maxLagMs { lag = found }
            }
            lags.append((lag, measured))
            // A song's first entrance builds out of its earlier lines (rule 6); later ones arrive at once.
            let rise = index == 0 ? 2 * bar : 0.2
            var keys: [MashupGainKey]
            if tr.plan.overlapIn {
                keys = [MashupGainKey(tr.start, 0), MashupGainKey(min(ti, tr.S), BG), MashupGainKey(ti, BG)]
            } else {
                keys = [MashupGainKey(tr.start, 0), MashupGainKey(ti - 0.05, 0), MashupGainKey(ti + 0.2, BG)]
            }
            keys.append(MashupGainKey(ti + rise, 1))
            if tr.plan.overlapOut {
                keys += [MashupGainKey(to, 1), MashupGainKey(to + 0.2, BG), MashupGainKey(to + bar, 0)]
            } else {
                keys += [MashupGainKey(to, 1), MashupGainKey(to + 0.25, 0)]
            }
            let voiceLane = MashupGainLane.ramped("guest voice comes to the front and leaves", .sineSquared, keys)
            // Switch: the guest's band rises as the lead's falls, four bars centred on each edge of the turn.
            let bandLane = MashupGainLane.ramped("guest's band comes in and leaves", options.bandCrossfade, [
                MashupGainKey(tr.S - cross, 0), MashupGainKey(tr.S + cross, 1), MashupGainKey(tr.E - cross, 1), MashupGainKey(tr.E + cross, 0)])
            for stem in turnStems {
                var y = pieces.removeValue(forKey: .turn(index, stem))!
                if lag != 0 { y = y.map { MashupDSP.shifted($0, ms: lag) } }
                let name = "guest turn \(index + 1) \(stem.rawValue)"
                if stem == .vocals {
                    mix.apply(voiceLane, to: &y, startingAt: at, target: name)
                    mix.add(.vocals, y, at: at, gain: Float(tr.gain), fadeIn: clipFadeSeconds, fadeOut: clipFadeSeconds, tap: .voiceB, name: name)
                } else {
                    mix.apply(bandLane, to: &y, startingAt: at, target: name)
                    if stem == .drums, programmedKick, options.oneKick {  // one kick: its own goes only where the programmed one plays
                        let lane = kickLane("own kick makes way for the programmed one", kickBars: kickBars, bodySeconds: T0, clipSeconds: tr.start,
                                            clipStart: at, frames: y.map(\.count).min() ?? 0, bar: bar)
                        mix.thin(&y, above: ownKickCornerHz, by: lane, startingAt: at, target: name)
                    }
                    mix.add(stem.bus, y, at: at, gain: Float(bandGain), fadeIn: clipFadeSeconds, fadeOut: clipFadeSeconds,
                            tap: stem == .drums ? .drumsB : nil, name: name)
                }
            }
        }

        // ── The other song underneath the lead's last chorus: its voice 8 dB under the front one, swelling in over
        //    two bars and out over one (rules 4 and 18). ──
        var layers: [MashupRenderReport.Layer] = []
        for (index, l) in plan.backgroundLayers.enumerated() {
            guard var y = pieces.removeValue(forKey: .layer(index)) else { continue }
            let at = sample(bar: Double(intro + 4 * l.leadBlock))
            let frames = y.map(\.count).min() ?? 0
            let up = Int(2 * bar * SR), down = Int(bar * SR)
            guard frames > up + down else { continue }
            let name = "background layer \(index + 1) vocals"
            let edge = MashupGainLane(name: "background voice swells in and out", ramp: .sineSquared, keys: [
                MashupGainKey(mix.time(at), 0), MashupGainKey(mix.time(at + up - 1), 1),
                MashupGainKey(mix.time(at + frames - down), 1), MashupGainKey(mix.time(at + frames - 1), 0)])
            mix.apply(edge, to: &y, startingAt: at, target: name)
            let g = voiceGain(MashupDSP.mono(y))  // measured on the clip as it will be heard
            mix.add(.vocals, y, at: at, gain: Float(g.gain * BG), fadeIn: clipFadeSeconds, fadeOut: clipFadeSeconds, tap: .voiceB, name: name)
            layers.append(.init(leadBlock: l.leadBlock, guestBlock: l.guestBlock, blocks: l.blocks, gainDb: 20 * log10(g.gain * BG), voiceLUFS: g.lufs))
        }

        // ── Peak moment (rule 21): the beat drops out, the guest's anchor line is called out twice over the drop,
        //    and the lead's final chorus comes back in on its downbeat. ──
        var peakReport: MashupRenderReport.Peak? = nil
        if let peak = plan.peak, let call = pieces.removeValue(forKey: .call), (call.map(\.count).min() ?? 0) > 0 {
            let Lc = Double(call[0].count) / SR
            // The drop is sized to the call as rendered (the planner estimated it from the source span).
            let D = Int(max(1, min(4, ((2 * Lc + 0.2) / bar).rounded(.up))))
            let Sf = peak.final
            let w0 = Sf - Double(D) * bar
            let i0 = Int(w0 * SR), i1 = Int(Sf * SR)
            let fall = Int(peakDropSeconds * SR)
            // Out over 40 ms (cos²). Back over the 5 ms before the downbeat, so the downbeat itself is whole: the
            // engine brings every bus back between two samples, which is a step in the gain.
            let back = options.rampedSlam ? Int(peakReturnSeconds * SR) : 1
            let lane = MashupGainLane(name: "beat drop before the final chorus", ramp: .sineSquared, keys: [
                MashupGainKey(mix.time(i0), 1), MashupGainKey(mix.time(i0 + fall - 1), 0),
                MashupGainKey(mix.time(i1 - back), 0), MashupGainKey(mix.time(i1), 1)])
            mix.drop(from: i0, to: i1, lane: lane, corner: peakThinCornerHz, thinGain: Float(peakThinGain))
            // In front, a touch under the chorus voice that answers it.
            let g = voiceGain(MashupDSP.mono(call))
            let callGain = g.gain * pow(10, peakCallDb / 20)
            let starts = [max(w0 + 0.05, Sf - 2 * Lc - 0.15), Sf - Lc - 0.05]
            for (k, c0) in starts.enumerated() {
                mix.add(.vocals, call, at: sample(bar: c0 / bar), gain: Float(callGain), fadeIn: 0.02, fadeOut: 0.05, tap: .voiceB, name: "peak call \(k + 1) vocals")
            }
            peakReport = .init(t: w0, bars: D, final: Sf, callSource: peak.callSource, callSeconds: Lc, callTimes: starts, callGainDb: 20 * log10(callGain),
                               plannedBars: peak.bars)
        }

        // ── Intro: an 8-bar instrumental window of the lead, played twice; its last ten bars are heard. Drums
        //    first, then bass, then the music opening up under a low-pass sweep. ──
        var seamOutput = 0
        do {
            var loops: [MashupStem: [[Float]]] = [:]
            var windowFrames = Int.max
            for stem in [MashupStem.drums, .bass, .other] {
                let w = pieces.removeValue(forKey: .intro(stem))!
                windowFrames = min(windowFrames, w[0].count)
                loops[stem] = w.map { $0 + $0 }  // shape.loop_twice
            }
            let n16 = min(Int((16 * bar * SR).rounded(.toNearestOrEven)), loops.values.map { $0[0].count }.min() ?? 0)
            let nI = min(Int((Double(intro) * bar * SR).rounded(.toNearestOrEven)), n16)
            let skip = n16 - nI
            seamOutput = windowFrames - skip
            let k = Int(seamSeconds * SR)
            // Rule 26: the loop's join is a hard cut on a downbeat, so each side gets a 5 ms microfade.
            let seam = MashupGainLane(name: "loop seam microfade", ramp: .equalPower, keys: [
                MashupGainKey(mix.time(seamOutput - k), 1), MashupGainKey(mix.time(seamOutput - 1), 0),
                MashupGainKey(mix.time(seamOutput), 0), MashupGainKey(mix.time(seamOutput + k - 1), 1)])
            // The build is drawn on a 16-bar axis of n16 points (numpy.linspace(0, 16, n16)).
            func build(_ name: String, from p: Double, to q: Double) -> MashupGainLane {
                let scale = Double(n16 - 1) / 16 / SR
                return MashupGainLane(name: name, ramp: .sineSquared, keys: [MashupGainKey(p * scale, 0), MashupGainKey(q * scale, 1)])
            }
            let q = Double(intro) / 10
            struct Layer { var stem: MashupStem; var from: Double; var to: Double; var gain: Float; var fadeOut: Double }
            let layers = [Layer(stem: .drums, from: 0, to: 3 * q, gain: 1, fadeOut: defaultFadeSeconds),
                          Layer(stem: .bass, from: 4 * q, to: 7 * q, gain: 1, fadeOut: defaultFadeSeconds),
                          Layer(stem: .other, from: 6 * q, to: 10 * q, gain: 0.8, fadeOut: 0.02)]
            for layer in layers {
                var y = loops[layer.stem]!.map { Array($0[skip..<n16]) }
                let name = "intro \(layer.stem.rawValue)"
                if options.seamMicrofade && seamOutput - k >= 0 { mix.apply(seam, to: &y, startingAt: 0, target: name) }
                if layer.stem == .other { y = y.map { MashupDSP.lowPassSweep($0, from: 300, to: 9000) } }
                mix.apply(build("intro build", from: layer.from, to: layer.to), to: &y, startingAt: 0, target: name)
                // The loops end on the first downbeat: on their own fades (the prototype's), on a microfade, or across
                // the body's 30 ms lead-in (`Options.entrance`).
                mix.add(layer.stem.bus, y, at: 0, gain: layer.gain, fadeIn: defaultFadeSeconds, fadeOut: introFadeOut ?? layer.fadeOut, name: name)
            }
        }
        // Rule 15: sung teaser lines before the first sung block stay, as the end of the intro.
        if P > 0, let y = pieces.removeValue(forKey: .teaser) {
            mix.add(.vocals, y, at: sample(bar: Double(intro - P)), fadeIn: clipFadeSeconds, fadeOut: teaserFadeSeconds, tap: .voiceA, name: "teaser vocals")
        }
        // The riser runs up to the final chorus's downbeat. It is placed after the peak's drop, so it plays through it.
        var riserReport: MashupRenderReport.Riser? = nil
        if let riser = input.riser, (riser.map(\.count).min() ?? 0) > 0, let finalSection = plan.sections.first(where: { $0.label == .final }) {
            let x = MashupDSP.stereo(riser)
            let at = sample(bar: max(Double(finalSection.start) - Double(x[0].count) / SR / bar, 0))
            mix.add(.fx, x, at: at, gain: Float(riserGain), fadeIn: defaultFadeSeconds, fadeOut: riserFadeOutSeconds, name: "riser into the final chorus")
            riserReport = .init(start: mix.time(at), end: mix.time(at + x[0].count), gain: riserGain)
        }

        // ── Ending (rules 12, 16, 25, 27, 28, 34). ──
        let stop = Double(intro + 4 * n) * bar  // where the body ends
        var bodyEnd = stop
        var joinTime: Double? = nil
        switch ending.mode {
        case .stop:
            // The record is already silent here: the track ends in the middle of its own silence.
            bodyEnd = ending.cutTime ?? stop
        case .playOut:
            // The record's own ending follows within 4 bars: it plays out, overlapping the body's 30 ms fade-out.
            let at = sample(bar: Double(intro + 4 * n) - join / bar)
            for stem in MashupStem.allCases {
                guard let y = pieces.removeValue(forKey: .tail(stem)) else { continue }
                mix.add(stem.bus, y, at: at, fadeIn: clipFadeSeconds, fadeOut: clipFadeSeconds, tap: stem == .vocals ? .voiceA : nil,
                        name: "record ending \(stem.rawValue)")
            }
            bodyEnd += (recordEnd - sourceEnd) / rateLead
            joinTime = stop
        case .fade:
            // We stop mid-song: the record carries on under the fade (shape.continue_into_fade).
            let at = sample(bar: (bodyEnd - join) / bar)
            for stem in [MashupStem.drums, .bass, .other, .vocals] {
                guard let y = pieces.removeValue(forKey: .tail(stem)) else { continue }
                mix.add(stem.bus, y, at: at, fadeIn: clipFadeSeconds, fadeOut: clipFadeSeconds, tap: stem == .vocals ? .voiceA : nil,
                        name: "continuation \(stem.rawValue)")
            }
            bodyEnd = bodyEnd + voiceExtension / rateLead + 0.3
            joinTime = stop
        case .ring:
            break
        }
        // Where the last sung frame is, on the voices as mixed.
        var voices = mix.voiceA
        if mix.hasGuestVoice { for i in voices.indices { voices[i] += mix.voiceB[i] } }
        let act = MashupDSP.activity(voices)
        var lastWord = bodyEnd
        let limit = min(Int(bodyEnd / MashupDSP.hopSeconds), act.count)
        if limit > 0, let last = act[0..<limit].lastIndex(of: true) { lastWord = Double(last + 1) * MashupDSP.hopSeconds }
        if ending.mode == .playOut { lastWord = bodyEnd }
        if voiceFades { lastWord = stop }  // everything fades together from one bar before the stop
        func closingFade(_ name: String, from a: Int, seconds: Double) -> MashupGainLane {
            let b = a + Int(seconds * SR)
            // cos² over b − a samples (numpy.linspace(0, π/2, b − a)), then silence.
            return MashupGainLane(name: name, ramp: .sineSquared, keys: [MashupGainKey(mix.time(a), 1), MashupGainKey(mix.time(max(b - 1, a)), 0)])
        }
        let band: [MashupBus] = [.inst, .bass, .beat, .fx]
        switch ending.mode {
        case .stop:
            let a = Int(((ending.cutTime ?? stop) - 0.1) * SR)
            mix.applyToEverything(from: a, lane: closingFade("closes before the record's own stop", from: a, seconds: 0.1), buses: MashupBus.allCases, taps: true, target: "ending")
        case .playOut:
            let a = Int(lastWord * SR)
            mix.applyToEverything(from: a, lane: closingFade("the record's ending closes", from: a, seconds: 0.5), buses: MashupBus.allCases, taps: true, target: "ending")
        case .fade:
            // The band eases out over four bars from one bar before the last line ends; the voice finishes its
            // line and rings, or (rule 28) fades with the band when it has no line end in reach.
            let a = Int((lastWord - bar) * SR)
            let fade = closingFade("the band fades over four bars", from: a, seconds: MashupPlanner.fadeBars * bar)
            if voiceFades {
                mix.applyToEverything(from: a, lane: fade, buses: MashupBus.allCases, taps: true, target: "ending")
            } else {
                mix.applyToEverything(from: a, lane: fade, buses: band, taps: false, target: "ending")
                let v = Int(lastWord * SR)
                mix.applyToEverything(from: v, lane: closingFade("the last line rings", from: v, seconds: ringSeconds), buses: [.vocals], taps: true, target: "ending")
            }
        case .ring:
            let a = Int(lastWord * SR)
            mix.applyToEverything(from: a, lane: closingFade("the last line rings", from: a, seconds: ringSeconds), buses: MashupBus.allCases, taps: true, target: "ending")
        }

        lap("measuring and mixing")

        // ── Master and end trim. ──
        let mastered = MashupDSP.master(vocals: mix.bus[MashupBus.vocals.rawValue], inst: mix.bus[MashupBus.inst.rawValue],
                                        bass: mix.bus[MashupBus.bass.rawValue], beat: mix.bus[MashupBus.beat.rawValue], fx: mix.bus[MashupBus.fx.rawValue],
                                        stepsAtOnce: options.parallel ? 4 : 1)
        lap("master")
        var out = mastered.channels
        let trimmed = MashupDSP.trimEnd(&out)
        if let lane = trimmed.fade { mix.automation.append(MashupAutomationEntry(target: "master", lane: lane)) }
        let frames = trimmed.frames

        let report = MashupRenderReport(
            name: nil, style: job.style.rawValue, lead: job.lead, guest: job.guest, bpm: job.bpm, bar: bar,
            semis: job.guestSemis, leadSemis: job.leadSemis, rates: [rateLead, rateGuest], firstVocalBar: intro,
            sections: plan.sections.map { .init(label: $0.label.rawValue, start: $0.start, bars: $0.bars, singer: $0.singer, layer: $0.layer) },
            report: .init(
                turns: turns.enumerated().map { index, tr in
                    .init(block: tr.plan.leadBlock, blocks: tr.plan.guestBlocks, handoffIn: tr.tIn, handoffOut: tr.tOut,
                          why: [tr.plan.whyIn, tr.plan.whyOut], lagMs: lags[index].used, measuredLagMs: lags[index].measured,
                          gainDb: 20 * log10(tr.gain), voiceLUFS: tr.lufs,
                          plannedHandoffIn: tr.plan.handoffIn, plannedHandoffOut: tr.plan.handoffOut, plannedGainDb: tr.plan.gainDb)
                },
                teaserBars: P, ending: ending.mode.rawValue, voiceFades: voiceFades, lastWord: lastWord,
                endSource: [sourceEnd, recordEnd], targetVoiceLUFS: target, peak: peakReport, layers: layers, riser: riserReport,
                fourFloor: fourFloor.isNaN ? nil : fourFloor, programmedKick: programmedKick, kickBars: kickBars.filter { $0 }.count,
                zeroMs: zero, leadRelMs: leadRel, leadPhaseConfidence: leadPhase.confidence, bandGainDb: switching ? 20 * log10(bandGain) : nil),
            lufs: mastered.integratedLUFS, duration: Double(frames) / SR,
            master: .init(driveDb: mastered.driveDb, sustainedReductionDb: mastered.sustainedReductionDb, mixPeak: mastered.mixPeak,
                          headroomGainDb: 20 * log10(max(mastered.headroomGain, 1e-12)), truePeakDb: mastered.truePeakDb),
            introWindowBar: introBar, seamSeconds: mix.time(seamOutput), joinSeconds: joinTime)
        return MashupRender(channels: out, sampleRate: SR, leadVoice: Array(mix.voiceA.prefix(frames)), guestVoice: Array(mix.voiceB.prefix(frames)),
                            hasGuestVoice: mix.hasGuestVoice, leadDrums: Array(mix.drumsA.prefix(frames)),
                            guestDrums: Array(mix.drumsB.prefix(frames)),
                            programmedKick: programmedKick ? Array(mix.bus[MashupBus.beat.rawValue][0].prefix(frames)) : [], report: report,
                            automation: mix.automation, placements: mix.placements)
    }
}
