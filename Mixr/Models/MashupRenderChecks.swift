import Foundation

// MARK: - Glitch checks for a rendered mashup
//
// The three edits a mashup render can get wrong, measured on its PCM. Swift ports of the prototype's checker
// (portfolio-engine/work/verify_glitches.py), which found all three in the round-9 renders before the Dec 1 fixes:
//
//   seam  the intro plays an 8-bar window twice; a hard join steps the waveform and clicks        (rule 26)
//   join  where the ending attaches to the body, two fades meeting leave a notch                  (rule 27)
//   cut   a voice hard-cut at a fade ending                                                       (rule 28)
//
// The limits sit between what the fixed and the broken round-9 renders measured (run on 2026-12-03 against
// work/r9 and work/round9/out2). They run next to AutoRenderQualityGate, which has no check for these.
// Passing them is necessary, not sufficient.
nonisolated enum MashupRenderChecks {

    nonisolated enum Limits {
        /// The largest sample step at the seam over the mean step around it. Fixed renders measured 0.5–2.7×,
        /// ordinary downbeats 2.5–8×, the seams that clicked 13–66×.
        static let maxSeamRatio = 10.0
        /// A step this small is not a click whatever its ratio (−46 dBFS).
        static let minSeamStep = 0.005
        /// The deepest 4 ms dip within 40 ms of the join, below the quieter side. Fixed joins measured 1.7–5.8 dB,
        /// two fades meeting 14–28 dB.
        static let maxJoinNotchDb = 10.0
        /// The largest drop between two 20 ms frames of the lead voice while it is audible, in the last 20 s.
        /// Natural decays measured up to 11.6 dB; the cuts 20.7–160 dB.
        static let maxVoiceDropDb = 18.0
    }

    struct Seam: Sendable {
        /// The largest step between neighbouring samples within 1.5 ms of the seam.
        var step: Double
        /// That step over the mean step in the 5 ms on either side of it.
        var ratio: Double
    }

    /// `verify_glitches.seam`: `mono` is the mix's channel mean, `i` the seam's sample.
    static func seam(mono m: [Double], atSample i: Int) -> Seam? {
        guard i - 66 - 221 >= 0, i + 66 + 222 < m.count else { return nil }
        var best = 0.0, k = i - 66
        for j in (i - 66)..<(i + 65) {
            let d = abs(m[j + 1] - m[j])
            if d > best { best = d; k = j }
        }
        var sum = 0.0
        for j in (k - 220)..<(k + 220) where j != k { sum += abs(m[j + 1] - m[j]) }
        return Seam(step: best, ratio: best / (sum / 439 + 1e-9))
    }

    /// `verify_glitches.notch`: the depth (dB) of the deepest 4 ms dip within 40 ms of `c` seconds, below the
    /// quieter of the two sides (the medians of the 190 ms before and after).
    static func joinNotchDb(mono m: [Double], sampleRate fs: Double, atSeconds c: Double) -> Double? {
        guard c >= 1, c + 0.3 <= Double(m.count) / fs else { return nil }
        let a = Int((c - 0.25) * fs), b = Int((c + 0.25) * fs)
        let e = AutoRenderMeters.blockDB(Array(m[a..<b]), block: Int(0.004 * fs))
        let q = e.count / 2
        guard q > 15, let before = AutoRenderMeters.median(Array(e[..<(q - 15)])), let after = AutoRenderMeters.median(Array(e[(q + 15)...])),
              let dip = e[(q - 10)..<(q + 10)].min() else { return nil }
        return min(before, after) - dip
    }

    /// `verify_glitches.voice_cut`: the largest drop between consecutive 20 ms frames of a voice while it is audible
    /// (above −40 dB), in the last 20 s of the mix, and when it happens.
    static func voiceCut(tap: [Float], sampleRate fs: Double, durationSeconds: Double) -> (dropDb: Double, atSeconds: Double)? {
        let h = Int(0.02 * fs)
        let a = max(Int((durationSeconds - 20) * fs), 0), b = min(Int(durationSeconds * fs), tap.count)
        guard b > a else { return nil }
        let e = AutoRenderMeters.blockDB(Array(tap[a..<b]), block: h)
        guard e.count >= 3 else { return nil }
        var worst = 0.0, at = 0
        for k in 0..<(e.count - 1) where e[k] > -40 && e[k] - e[k + 1] > worst {
            worst = e[k] - e[k + 1]
            at = k
        }
        return (worst, Double(a) / fs + Double(at + 1) * 0.02)
    }

    struct Check: Sendable {
        var name: String
        var passed: Bool
        var detail: String
    }

    struct Result: Sendable {
        var seam: Seam?
        var joinNotchDb: Double?
        var voiceDropDb: Double?
        var voiceDropSeconds: Double?
        /// The join measure taken where the intro meets the body (the first downbeat), and when that is. Reported,
        /// not a check: the prototype fades the intro out and the body in at that downbeat, and whether the body
        /// should arrive another way (`MashupRenderer.Options.entrance`) is the owner's call.
        var entranceNotchDb: Double?
        var entranceSeconds: Double?
        var checks: [Check]

        var passed: Bool { checks.allSatisfy(\.passed) }
        var text: String {
            var lines = ["── Mashup glitch checks: \(passed ? "PASS" : "FAIL") ──"] + checks.map { "  \($0.passed ? "ok  " : "FAIL") \($0.name): \($0.detail)" }
            if let dip = entranceNotchDb, let at = entranceSeconds {
                lines.append(String(format: "  note where the intro meets the body: deepest 4 ms dip %.1f dB below its sides at %.2f s (measured, not a check; a join's limit is %.0f dB)",
                                    dip, at, Limits.maxJoinNotchDb))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// The three checks on a finished render, at the places the renderer says it edited.
    static func evaluate(_ render: MashupRender) -> Result {
        let fs = render.sampleRate
        let mono = AutoRenderMeters.monoMean(render.channels)
        var checks: [Check] = []
        let s = seam(mono: mono, atSample: Int((render.report.seamSeconds * fs).rounded()))
        if let s {
            checks.append(Check(name: "loop seam", passed: s.ratio <= Limits.maxSeamRatio || s.step < Limits.minSeamStep,
                                detail: String(format: "largest step %.4f, %.1f× its surroundings (limit ≤ %.0f×)", s.step, s.ratio, Limits.maxSeamRatio)))
        }
        var notch: Double? = nil
        if let join = render.report.joinSeconds {
            notch = joinNotchDb(mono: mono, sampleRate: fs, atSeconds: join)
            if let notch {
                checks.append(Check(name: "join after the body", passed: notch <= Limits.maxJoinNotchDb,
                                    detail: String(format: "deepest 4 ms dip %.1f dB below its sides at %.2f s (limit ≤ %.0f dB)", notch, join, Limits.maxJoinNotchDb)))
            }
        }
        let cut = voiceCut(tap: render.leadVoice, sampleRate: fs, durationSeconds: Double(render.channels.first?.count ?? 0) / fs)
        if let cut {
            checks.append(Check(name: "lead voice at the ending", passed: cut.dropDb <= Limits.maxVoiceDropDb,
                                detail: String(format: "largest 20 ms drop %.1f dB at %.2f s (limit ≤ %.0f dB)", cut.dropDb, cut.atSeconds, Limits.maxVoiceDropDb)))
        }
        let entrance = Double(render.report.firstVocalBar) * render.report.bar
        return Result(seam: s, joinNotchDb: notch, voiceDropDb: cut?.dropDb, voiceDropSeconds: cut?.atSeconds,
                      entranceNotchDb: joinNotchDb(mono: mono, sampleRate: fs, atSeconds: entrance), entranceSeconds: entrance, checks: checks)
    }

    /// What the rendered-PCM quality gate needs to know about a render: its voices, where it edited, where the
    /// front voice changed hands, where a voice is layered under the other, and how it ends.
    static func gateInput(_ render: MashupRender) -> AutoRenderQualityGate.Input {
        let r = render.report
        var input = AutoRenderQualityGate.Input(channels: render.channels, sampleRate: render.sampleRate)
        input.leadVoice = render.leadVoice
        input.guestVoice = render.hasGuestVoice ? render.guestVoice : nil
        input.barSeconds = r.bar
        input.handoffSeconds = r.report.turns.flatMap { [$0.handoffIn, $0.handoffOut] }
        input.editSeconds = [r.seamSeconds] + (r.joinSeconds.map { [$0] } ?? []) + input.handoffSeconds
        input.layers = r.sections.filter { $0.layer != nil }.map {
            AutoRenderMeters.LayerRange(start: Double($0.start) * r.bar, end: Double($0.start + $0.bars) * r.bar)
        }
        input.lastWordSeconds = r.report.lastWord
        input.ending = r.report.ending == "fade" ? .fade : .playOut
        return input
    }
}
