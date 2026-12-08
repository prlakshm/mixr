import Foundation

// MARK: - Auto render quality gate (porting plan stage 6)
//
// Pass/fail checks on the RENDERED PCM of an Auto result, run before the
// result is shown. On any blocking failure the app must not present the
// render; `Report.saferPlan` names the fallback (fewer handoffs,
// continuous placement, …) per the AGENTS.md "Confidence ladder".
//
// The measurements are AutoRenderMeters (Swift ports of the Python
// critics, parity-tested). The limits below are named constants, each
// citing its source. Where the prototype only ever compared rounds
// ("no track worse than the last round"), the absolute limit is the worst
// value measured on the ear-approved, shipping round-9 renders
// (portfolio-engine/work/round9/out, measured with work/gate_rounds.py on
// 2026-12-01), so the gate refuses anything worse than what shipped.
//
// Metrics never replace listening (AGENTS.md "Testing"): passing this
// gate is necessary, not sufficient.
nonisolated enum AutoRenderQualityGate {

    // MARK: Limits

    nonisolated enum Limits {
        /// No PCM clipping. mash_critic.py / critic.py `peaks`:
        /// `np.max(np.abs(x)) < 0.999`; AGENTS.md "no PCM clipping".
        static let maxSamplePeak = 0.999
        /// mash_critic.py / critic.py `peaks`: `tp <= -0.95` (4× oversampled);
        /// AGENTS.md "maximum true peak near −1 dBTP";
        /// AutoGainPolicy.truePeakCeilingDB = −1.0.
        static let maxTruePeakDBTP = -0.95
        /// gate_rounds.py `jump` (adjacent 3 s windows, intro/outro skipped).
        /// No absolute limit in Python; shipped round 9 worst = 10.5 LU
        /// (heat-waves-x-good-4-u, the designed peak drop), round 5 ≤ 5.9.
        static let maxLoudnessJumpLU = 11.0
        /// gate_rounds.py measures from 20 s in and stops 15 s before the end.
        static let introSkipSeconds = 20.0
        static let outroSkipSeconds = 15.0
        /// gate_metrics.py `clicks` (step > 0.25 and > 12× local 10 ms mean).
        /// Loud transients in the records themselves trip it, so the total
        /// is capped at the shipped round-9 worst (4, club-hype-blinding-lights);
        /// round 5 worst = 1.
        static let maxClicks = 4
        /// AGENTS.md "Hard cuts require … a short anti-click microfade":
        /// no detector hit within ±`editClickToleranceSeconds` of a declared edit.
        static let maxClicksAtEdits = 0
        static let editClickToleranceSeconds = 0.05
        /// gate_rounds.py `holes` (150 Hz band > 10 dB under its median,
        /// 0.5 s windows). Shipped round 9 worst = 22.5 % (cut-x-stupid,
        /// whose source has stop-time breaks); round 5 worst = 17.1 %.
        static let maxBackingHolePercent = 23.0
        /// mash_critic.py `no_silent_gap`: 50 ms blocks under −50 dB for at
        /// most 0.6 s, from 1.5 s in to the end of the content.
        static let maxSilentGapSeconds = 0.6
        static let silenceFloorDB = -50.0
        static let silenceStartSeconds = 1.5
        /// The ending is judged by the ending checks; silence is not
        /// measured over the final seconds (fades approach silence).
        static let silenceEndMarginSeconds = 2.0
        /// gate_metrics.py `competing_s` (both active within 4 dB).
        /// Shipped round 9 worst = 5.7 s (cut-x-stupid, the 1:47 layering
        /// NEXT_ROUND_PLAN.md calls confused), so anything above is refused.
        static let maxCompetingSeconds = 6.0
        /// gate_metrics.py `front_changes_per_min`. Shipped round 9 worst =
        /// 17.8 (cut-x-stupid); RULES.md #3/#5 want long turns.
        static let maxFrontChangesPerMinute = 18.0
        /// mash_critic.py `handoffs_one_voice`: ≤ 1.5 s of competing voices
        /// within ±2 bars of each handoff.
        static let maxOverlapPerHandoffSeconds = 1.5
        /// mash_critic.py `layers_stay_under`: the under voice sits ≥ 4.5 dB
        /// below (her liked layers measured 4.5–7.7 dB; RULES.md #4).
        static let minLayerGapDB = 4.5
        /// mash_critic.py `ends_on_last_line`: ≤ 2 s after the last word
        /// for a played-out / ringing ending, 3 bars + 0.5 s for a fade.
        static let maxSecondsAfterLastVoice = 2.0
        static let fadeEndingBars = 3.0
        static let fadeEndingExtraSeconds = 0.5
        /// RULES.md #25 (round 9, Cut x Stupid stopping mid "feeling"): no
        /// voice tap above its activity threshold (p90 − 18 dB) in the
        /// final 0.1 s — the track must not stop while someone is singing.
        static let maxFinalVoiceAboveThresholdDB = 0.0
        /// mash_critic.py `no_fake_end`: after the last word the mix may not
        /// come back more than 1 dB above its level over the word.
        static let maxReswellDB = 1.0
        /// mash_critic.py `loudness`: −12.5…−9.5 LUFS. ADVISORY: the app's
        /// export target is AutoGainPolicy.integratedLoudnessTargetDB
        /// (−14), which this range would reject, so it never blocks.
        static let integratedLoudnessRange = -12.5 ... -9.5
    }

    // MARK: Input / output

    nonisolated enum Ending: Sendable { case playOut, fade }

    nonisolated struct Input: Sendable {
        /// Rendered mix, one array per channel (1 or 2), same length.
        var channels: [[Float]]
        var sampleRate: Double
        /// Per-voice taps as mixed (post gain/fades), aligned to the mix.
        var leadVoice: [Float]? = nil
        var guestVoice: [Float]? = nil
        /// Timeline seconds where the render joins material (cuts, loop
        /// seams, handoffs). Clicks near these are edit clicks.
        var editSeconds: [Double] = []
        /// Front-voice handoff times (seconds) and the bar length, for the
        /// per-handoff overlap check.
        var handoffSeconds: [Double] = []
        var barSeconds: Double? = nil
        /// Sections where one voice is layered under the other.
        var layers: [AutoRenderMeters.LayerRange] = []
        /// Planner's last sung word, when known (else measured from taps).
        var lastWordSeconds: Double? = nil
        var ending: Ending = .playOut
        var introSkipSeconds = Limits.introSkipSeconds
        var outroSkipSeconds = Limits.outroSkipSeconds

        init(channels: [[Float]], sampleRate: Double) {
            self.channels = channels
            self.sampleRate = sampleRate
        }
    }

    nonisolated enum CheckID: String, Sendable, CaseIterable {
        case samplePeak, truePeak, loudnessJump, clicks, clicksAtEdits, backingHoles, silentGap
        case integratedLoudness
        case competingVoices, frontChanges, handoffOverlap, layerGap
        case endsOnLastLine, voiceCutOff, noReswell
    }

    /// What the app should try instead when a check fails.
    nonisolated enum SaferPlanStep: String, Sendable {
        /// Lower the mix-bus gain and re-render (never lean on the limiter).
        case reduceGain
        /// Fewer internal cuts; keep the audio continuous.
        case continuousPlacement
        /// Longer turns, fewer front-voice handoffs.
        case fewerHandoffs
        /// Trade whole records instead of layering voices (RULES.md #8/#19).
        case switchInsteadOfLayer
        /// Let the record's own last line finish / play out (RULES.md #12, #25).
        case playRecordEnding
    }

    nonisolated struct Check: Sendable {
        var id: CheckID
        var measured: Double
        var limit: Double
        var passed: Bool
        /// Advisory checks are reported but never fail the gate.
        var blocking: Bool
        var detail: String
        /// Where the failure was measured, when the check has a place: the start of the longest silent gap, of the largest
        /// loudness jump. Structured copies of what `detail` prints; they change no measurement and no result.
        var atSeconds: Double? = nil
        /// `handoffOverlap`: the competing seconds at each handoff, in the order the input listed the handoffs.
        var perHandoff: [Double] = []
        /// `competingVoices` (the start of every 50 ms block where both voices competed) and `clicks` (every click): seconds.
        var atTimes: [Double] = []

        var saferPlan: SaferPlanStep? {
            switch id {
            case .samplePeak, .truePeak: .reduceGain
            case .loudnessJump, .clicks, .clicksAtEdits, .backingHoles, .silentGap: .continuousPlacement
            case .competingVoices, .frontChanges, .handoffOverlap: .fewerHandoffs
            case .layerGap: .switchInsteadOfLayer
            case .endsOnLastLine, .voiceCutOff, .noReswell: .playRecordEnding
            case .integratedLoudness: nil
            }
        }
    }

    nonisolated struct Report: Sendable {
        var checks: [Check]
        var durationSeconds: Double
        var integratedLUFS: Double?

        var passed: Bool { !checks.contains { $0.blocking && !$0.passed } }
        var failures: [Check] { checks.filter { $0.blocking && !$0.passed } }
        func check(_ id: CheckID) -> Check? { checks.first { $0.id == id } }

        /// Fallback steps for the failed checks, de-duplicated, in the
        /// order the failures were found.
        var saferPlan: [SaferPlanStep] {
            var out: [SaferPlanStep] = []
            for f in failures { if let s = f.saferPlan, !out.contains(s) { out.append(s) } }
            return out
        }

        var text: String {
            var lines = [String(format: "── Auto render gate: %@ (%.1f s) ──", passed ? "PASS" : "FAIL", durationSeconds)]
            for c in checks {
                let tag = c.passed ? "ok  " : (c.blocking ? "FAIL" : "warn")
                lines.append("  \(tag) \(c.id.rawValue): \(c.detail)")
            }
            if !passed { lines.append("  fallback: " + saferPlan.map(\.rawValue).joined(separator: ", ")) }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: Evaluate

    static func evaluate(_ input: Input) -> Report {
        let fs = input.sampleRate
        let ch = input.channels
        let n = ch.map(\.count).min() ?? 0
        let duration = fs > 0 ? Double(n) / fs : 0
        var checks: [Check] = []
        func add(_ id: CheckID, _ measured: Double, _ limit: Double, _ passed: Bool,
                 blocking: Bool = true, at: Double? = nil, perHandoff: [Double] = [], times: [Double] = [], _ detail: String) {
            checks.append(Check(id: id, measured: measured, limit: limit, passed: passed,
                                blocking: blocking, detail: detail, atSeconds: at, perHandoff: perHandoff, atTimes: times))
        }
        guard n > 0, fs > 0 else {
            add(.samplePeak, 0, Limits.maxSamplePeak, false, "empty render")
            return Report(checks: checks, durationSeconds: 0, integratedLUFS: nil)
        }

        // ── Peaks ──
        var peak: Float = 0
        for c in ch { for v in c { peak = max(peak, abs(v)) } }
        add(.samplePeak, Double(peak), Limits.maxSamplePeak, Double(peak) < Limits.maxSamplePeak,
            String(format: "sample peak %.4f (limit < %.3f)", peak, Limits.maxSamplePeak))
        let tp = AutoRenderMeters.truePeakDB(channels: ch)
        add(.truePeak, tp, Limits.maxTruePeakDBTP, tp <= Limits.maxTruePeakDBTP,
            String(format: "true peak %.2f dBTP (limit ≤ %.2f)", tp, Limits.maxTruePeakDBTP))

        // ── Loudness ──
        let lufs = AutoRenderMeters.integratedLoudness(channels: ch, sampleRate: fs)
        if let l = lufs {
            add(.integratedLoudness, l, Limits.integratedLoudnessRange.upperBound,
                Limits.integratedLoudnessRange.contains(l), blocking: false,
                String(format: "integrated %.1f LUFS (prototype range %.1f…%.1f, advisory)",
                       l, Limits.integratedLoudnessRange.lowerBound, Limits.integratedLoudnessRange.upperBound))
        }
        let jump = AutoRenderMeters.maxAdjacentLoudnessJump(
            channels: ch, sampleRate: fs,
            introSkipSeconds: input.introSkipSeconds, outroSkipSeconds: input.outroSkipSeconds)
        add(.loudnessJump, jump.maxJumpLU, Limits.maxLoudnessJumpLU, jump.maxJumpLU <= Limits.maxLoudnessJumpLU, at: jump.atSeconds,
            String(format: "max 3 s jump %.1f LU at %.1f s over %d windows (limit ≤ %.1f)",
                   jump.maxJumpLU, jump.atSeconds, jump.windowLUFS.count, Limits.maxLoudnessJumpLU))

        // ── Clicks ──
        let clicks = AutoRenderMeters.clickTimes(channels: ch, sampleRate: fs)
        add(.clicks, Double(clicks.count), Double(Limits.maxClicks), clicks.count <= Limits.maxClicks, times: clicks,
            "\(clicks.count) clicks (limit ≤ \(Limits.maxClicks))"
                + (clicks.isEmpty ? "" : " at " + clicks.prefix(6).map { String(format: "%.3fs", $0) }.joined(separator: " ")))
        if !input.editSeconds.isEmpty {
            let atEdits = clicks.filter { t in
                input.editSeconds.contains { abs($0 - t) <= Limits.editClickToleranceSeconds }
            }
            add(.clicksAtEdits, Double(atEdits.count), Double(Limits.maxClicksAtEdits),
                atEdits.count <= Limits.maxClicksAtEdits,
                "\(atEdits.count) clicks within ±\(Int(Limits.editClickToleranceSeconds * 1000)) ms of \(input.editSeconds.count) edits")
        }

        // ── Backing continuity / silence ──
        let holes = AutoRenderMeters.backingHoles(
            channels: ch, sampleRate: fs,
            introSkipSeconds: input.introSkipSeconds, outroSkipSeconds: input.outroSkipSeconds)
        add(.backingHoles, holes.holePercent, Limits.maxBackingHolePercent,
            holes.holePercent <= Limits.maxBackingHolePercent,
            String(format: "low-end holes %.1f%% of %d windows, p10 %.1f dB (limit ≤ %.1f%%)",
                   holes.holePercent, holes.windowCount, holes.lowP10RelativeDB, Limits.maxBackingHolePercent))
        let gap = AutoRenderMeters.longestSilentGap(
            channels: ch, sampleRate: fs, floorDB: Limits.silenceFloorDB,
            from: Limits.silenceStartSeconds, to: duration - Limits.silenceEndMarginSeconds)
        add(.silentGap, gap.seconds, Limits.maxSilentGapSeconds, gap.seconds <= Limits.maxSilentGapSeconds, at: gap.atSeconds,
            String(format: "longest gap %.2f s at %.2f s (limit ≤ %.2f)", gap.seconds, gap.atSeconds, Limits.maxSilentGapSeconds))

        // ── Two voices ──
        if let lead = input.leadVoice, let guest = input.guestVoice {
            let v = AutoRenderMeters.voiceMetrics(
                lead: lead, guest: guest, sampleRate: fs, mixDurationSeconds: duration,
                handoffSeconds: input.handoffSeconds, barSeconds: input.barSeconds, layers: input.layers)
            add(.competingVoices, v.competingSeconds, Limits.maxCompetingSeconds,
                v.competingSeconds <= Limits.maxCompetingSeconds, times: v.competingTimes,
                String(format: "competing %.1f s (limit ≤ %.1f)", v.competingSeconds, Limits.maxCompetingSeconds))
            add(.frontChanges, v.frontChangesPerMinute, Limits.maxFrontChangesPerMinute,
                v.frontChangesPerMinute <= Limits.maxFrontChangesPerMinute,
                String(format: "%.1f front changes/min (limit ≤ %.1f)", v.frontChangesPerMinute, Limits.maxFrontChangesPerMinute))
            if !v.overlapPerHandoff.isEmpty {
                let worst = v.overlapPerHandoff.max() ?? 0
                add(.handoffOverlap, worst, Limits.maxOverlapPerHandoffSeconds,
                    worst <= Limits.maxOverlapPerHandoffSeconds, perHandoff: v.overlapPerHandoff,
                    "overlap per handoff " + v.overlapPerHandoff.map { String(format: "%.1f", $0) }.joined(separator: " ")
                        + String(format: " s (limit ≤ %.1f)", Limits.maxOverlapPerHandoffSeconds))
            }
            if !v.layerGaps.isEmpty {
                let worst = v.layerGaps.min() ?? 0
                add(.layerGap, worst, Limits.minLayerGapDB, worst >= Limits.minLayerGapDB,
                    "layer gaps " + v.layerGaps.map { String(format: "%.1f", $0) }.joined(separator: " ")
                        + String(format: " dB (limit ≥ %.1f)", Limits.minLayerGapDB))
            }
        }

        // ── Ending ──
        let voices = [input.leadVoice, input.guestVoice].compactMap { $0 }
        if !voices.isEmpty || input.lastWordSeconds != nil {
            let e = AutoRenderMeters.endingMetrics(
                channels: ch, voices: voices, sampleRate: fs, lastWordSeconds: input.lastWordSeconds)
            let allowance: Double
            switch input.ending {
            case .playOut: allowance = Limits.maxSecondsAfterLastVoice
            case .fade:
                allowance = input.barSeconds.map { Limits.fadeEndingBars * $0 + Limits.fadeEndingExtraSeconds }
                    ?? Limits.maxSecondsAfterLastVoice
            }
            add(.endsOnLastLine, e.secondsAfterLastVoice, allowance, e.secondsAfterLastVoice <= allowance,
                String(format: "ends %.2f s after the last voice at %.2f s (limit ≤ %.2f)",
                       e.secondsAfterLastVoice, e.lastVoiceSeconds, allowance))
            if !voices.isEmpty {
                let above = e.finalVoiceAboveThresholdDB
                add(.voiceCutOff, above, Limits.maxFinalVoiceAboveThresholdDB,
                    above <= Limits.maxFinalVoiceAboveThresholdDB,
                    above.isFinite
                        ? String(format: "voice in final 0.1 s %+.1f dB vs its activity threshold (limit ≤ %+.1f)",
                                 above, Limits.maxFinalVoiceAboveThresholdDB)
                        : "voice silent in final 0.1 s")
            }
            add(.noReswell, e.reswellDB, Limits.maxReswellDB, e.reswellDB <= Limits.maxReswellDB,
                e.reswellDB.isFinite
                    ? String(format: "after the last word the mix comes back %+.1f dB (limit ≤ %+.1f)", e.reswellDB, Limits.maxReswellDB)
                    : "nothing after the last word")
        }

        return Report(checks: checks, durationSeconds: duration, integratedLUFS: lufs)
    }
}
