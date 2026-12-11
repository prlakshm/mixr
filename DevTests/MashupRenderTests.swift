import Foundation

// Standalone rendered-PCM harness for the automatic mashup renderer (Mixr/Models/MashupRenderer.swift and the
// automation, DSP and check files beside it) — NOT part of the app target. Run from the repo root with:
//
//   Scripts/run_auto_remix_tests.sh mashuprender
//
// Every song is synthetic, deterministic and copyright-free (DevTests/MashupRenderFixtures.swift). The plans come
// from the real planner, the audio from the real renderer and the real stretcher; the checks read the rendered
// PCM, the voice taps and the automation the renderer reports.
//
// Each transition rule is tested both ways: the engine's old behaviour (a regression switch on the renderer)
// must FAIL the check, the shipped behaviour must pass it.
//   rule 26  a hard loop seam clicks; the microfaded one does not
//   rule 27  two fades meeting after the body leave a notch; the overlapped equal-power join does not
//   rule 28  a voice hard-cut at a fade ending fails; the voice that fades with the band passes
//   rule 9   two drum parts left unaligned in a crossing flam; moved by the measured lag they land together
//   rule 9   a record's own kick under the programmed one is two kicks; with its kick band taken out it is one
//   rule 21  every bus brought back between two samples after the beat drop is a step in the gain; the 5 ms
//            return is not
// One more is measured without changing the default: where the intro meets the body the prototype's two fades meet
// on the first downbeat (a dip, and a softened downbeat). Two alternatives are options: a 5 ms microfade on each
// side, and an equal-power overlap on the record's own lead-in (as full as what the record has before its first bar).
//
// MIXR_MASHUP_RENDER_TABLES=1 also prints bar-by-bar levels of the mix and the taps around each transition (a
// developer aid for reviewing them; it changes no check).
//
// Metrics never replace listening (AGENTS.md). Nothing here says how a render sounds.

setvbuf(stdout, nil, _IOLBF, 0)

var failures = 0
var passes = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    if ok { passes += 1 } else { failures += 1 }
}
func info(_ s: String) { print("INFO  \(s)") }
func f2(_ x: Double) -> String { String(format: "%.2f", x) }
func f3(_ x: Double) -> String { String(format: "%.3f", x) }

let fs = 44_100.0

// MARK: - Helpers

func bitIdentical(_ a: [[Float]], _ b: [[Float]]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { x, y in x.count == y.count && zip(x, y).allSatisfy { $0.bitPattern == $1.bitPattern } }
}
func rmsDb(_ x: [Float], from: Double, to: Double) -> Double {
    let a = max(0, Int(from * fs)), b = min(x.count, Int(to * fs))
    guard b > a else { return -200 }
    var s = 0.0
    for i in a..<b { s += Double(x[i]) * Double(x[i]) }
    return 10 * log10(s / Double(b - a) + 1e-20)
}
func peak(_ channels: [[Float]]) -> Float { channels.reduce(0) { m, ch in max(m, ch.reduce(0) { max($0, abs($1)) }) } }
/// The level (dB) of what is under `hz` in `x` between two times (a fourth-order low-pass, run in from a quarter
/// second earlier so the filter has settled by the first sample measured).
func lowDb(_ x: [Float], from: Double, to: Double, under hz: Double = 120) -> Double {
    let a = max(0, Int(from * fs)), b = min(x.count, Int(to * fs))
    guard b > a else { return -200 }
    let start = max(0, a - 11_025)
    let y = MashupDSP.filtered(x, range: start..<b, [MashupDSP.lowPass2(hz), MashupDSP.lowPass2(hz)])
    var s = 0.0
    for i in (a - start)..<y.count { s += y[i] * y[i] }
    return 10 * log10(s / Double(b - a) + 1e-20)
}
struct Missing: Error, CustomStringConvertible {
    var description: String
    init(_ what: String) { description = what }
}

/// The app's own riser sound effect (generated, shipped with the app): MIXR_SFX_DIR/riser.wav. Every render below
/// carries it, as the app's renders do, unless a test asks for none.
let riserAudio: [[Float]]? = {
    guard let dir = ProcessInfo.processInfo.environment["MIXR_SFX_DIR"],
          let audio = try? MashupWAV.read(URL(fileURLWithPath: dir).appendingPathComponent("riser.wav")), audio.sampleRate == fs else { return nil }
    return audio.channels
}()
let tables = ProcessInfo.processInfo.environment["MIXR_MASHUP_RENDER_TABLES"] != nil

struct Rendered {
    var plan: MashupPlan
    var render: MashupRender
    var seconds: Double
    var gate: AutoRenderQualityGate.Report
    var glitches: MashupRenderChecks.Result
    var duration: Double { Double(render.channels[0].count) / fs }
}

/// Plans a pair with the real planner (the lead is named, as an ear note would) and renders it.
func renderPair(_ lead: SynthSong, _ guest: SynthSong, options: MashupRenderer.Options = MashupRenderer.Options(), riser: Bool = true) throws -> Rendered {
    let plan = try MashupPlanner.plan(lead.analysis, guest.analysis, options: .init(leadOverride: lead.analysis.id))
    let input = MashupRenderInput(plan: plan, lead: lead.analysis, guest: guest.analysis, leadStems: lead.stems, guestStems: guest.stems,
                                  riser: riser ? riserAudio : nil)
    let t0 = Date()
    let render = try MashupRenderer.render(input, options: options)
    let seconds = Date().timeIntervalSince(t0)
    return Rendered(plan: plan, render: render, seconds: seconds, gate: AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(render)),
                    glitches: MashupRenderChecks.evaluate(render))
}

func describe(_ name: String, _ r: Rendered) {
    let p = r.plan, s = p.settings
    info("\(name): \(s.style.rawValue), \(s.bpm) bpm, key moves \(s.guestSemis)/\(s.leadSemis), rates \(p.rates.map(f3)), \(p.blockCount) lead blocks "
        + "[\(p.sections.map { String($0.label.rawValue.prefix(2)) + ($0.singer == nil ? "" : "*") + ($0.layer == nil ? "" : "+") }.joined(separator: " "))]")
    for t in r.render.report.report.turns {
        info(String(format: "   turn @%d %@: in %.3f (%@) out %.3f (%@), gain %+.2f dB (planner %+.2f), voice %.1f LUFS", t.block, "\(t.blocks)",
                    t.handoffIn, t.why[0], t.handoffOut, t.why[1], t.gainDb, t.plannedGainDb, t.voiceLUFS))
    }
    let rep = r.render.report
    info(String(format: "   ending %@ (voice fades %@), last word %.2f s, duration %.2f s, %.2f LUFS, true peak %.2f dBTP, drive %.1f dB, limiter %.2f dB; rendered in %.1f s",
                rep.report.ending, "\(rep.report.voiceFades)", rep.report.lastWord, rep.duration, rep.lufs, rep.master.truePeakDb, rep.master.driveDb,
                rep.master.sustainedReductionDb, r.seconds))
    let d = rep.report
    info(String(format: "   drums: four-on-the-floor measure %@, programmed kick %@ (%d bars), grid zero %d ms, lead %+d ms (confidence %.2f), guest record %@ dB",
                d.fourFloor.map(f2) ?? "n/a", d.programmedKick ? "on" : "off", d.kickBars, d.zeroMs, d.leadRelMs, d.leadPhaseConfidence, d.bandGainDb.map(f2) ?? "n/a"))
    for t in d.turns { if let m = t.measuredLagMs { info("   turn @\(t.block): moved \(t.lagMs) ms onto the running drums (measured \(m) ms)") } }
    for l in d.layers {
        info(String(format: "   background layer at lead block %d (guest block %d, %d block(s)): %+.2f dB on a voice of %.1f LUFS", l.leadBlock, l.guestBlock, l.blocks, l.gainDb, l.voiceLUFS))
    }
    if let p = d.peak {
        info(String(format: "   peak: the beat drops at %.2f s for %d bar(s) (planned %d), final chorus at %.2f s, a %.2f s call at %@ s, %+.1f dB",
                    p.t, p.bars, p.plannedBars, p.final, p.callSeconds, p.callTimes.map(f2).joined(separator: " and "), p.callGainDb))
    }
    if let z = d.riser { info(String(format: "   riser %.2f–%.2f s at gain %.3f", z.start, z.end, z.gain)) }
}

/// Bar-by-bar levels (dB) of the mix and the taps over output bars `b0 ..< b1`, when MIXR_MASHUP_RENDER_TABLES is set.
func barTable(_ name: String, _ r: Rendered, bars b0: Int, _ b1: Int) {
    guard tables else { return }
    let x = r.render, bar = r.plan.barSeconds
    let mono = AutoRenderMeters.monoMean(x.channels).map { Float($0) }
    for b in max(b0, 0)..<b1 {
        let t0 = Double(b) * bar, t1 = t0 + bar
        let row = [rmsDb(mono, from: t0, to: t1), lowDb(mono, from: t0, to: t1, under: 150), rmsDb(x.leadDrums, from: t0, to: t1), rmsDb(x.guestDrums, from: t0, to: t1),
                   rmsDb(x.programmedKick, from: t0, to: t1), rmsDb(x.leadVoice, from: t0, to: t1), rmsDb(x.guestVoice, from: t0, to: t1)]
        info(String(format: "   %@ bar %3d (%6.2f s): mix %6.1f  low %6.1f  lead drums %6.1f  guest drums %6.1f  kick %6.1f  lead voice %6.1f  guest voice %6.1f",
                    name, b, t0, row[0], row[1], row[2], row[3], row[4], row[5], row[6]))
    }
}

/// The checks every finished render must pass, whatever its arrangement.
func universalChecks(_ name: String, _ r: Rendered) {
    let x = r.render
    let p = peak(x.channels)
    check("\(name): no clipping", p < 0.999, String(format: "sample peak %.4f", p))
    let tp = AutoRenderMeters.truePeakDB(channels: x.channels)
    check("\(name): true peak at or under −1 dBTP", tp <= -1.0, String(format: "%.2f dBTP", tp))
    let gap = r.gate.check(.silentGap)
    check("\(name): no silent gap", gap?.passed ?? false, gap?.detail ?? "not measured")
    let steps = x.automation.map { ($0, $0.lane.largestStep(sampleRate: fs)) }
    let worst = steps.max { $0.1 < $1.1 }
    check("\(name): no step in any automated gain (\(x.automation.count) lanes; a change between two samples stays under 0.02)",
          (worst?.1 ?? 0) <= 0.02 && !x.automation.isEmpty,
          worst.map { String(format: "fastest: %@ on %@, %.4f per sample", $0.0.lane.name, $0.0.target, $0.1) } ?? "no lanes")
    check("\(name): the quality gate passes", r.gate.passed, r.gate.passed ? "\(r.gate.checks.count) checks" : r.gate.failures.map { "\($0.id.rawValue): \($0.detail)" }.joined(separator: "; "))
    check("\(name): the glitch checks pass (seam, join, voice at the ending)", r.glitches.passed, r.glitches.checks.map { "\($0.name): \($0.detail)" }.joined(separator: "; "))
    check("\(name): the master is not leaning on the limiter (sustained reduction ≤ 1.5 dB)", x.report.master.sustainedReductionDb <= 1.5,
          String(format: "%.2f dB at +%.1f dB drive; the mix peaked at %.3f before the master", x.report.master.sustainedReductionDb, x.report.master.driveDb, x.report.master.mixPeak))
}

// MARK: - 1. The automation model

do {
    // sin² ramps: the engine's `curve`.
    let keys = [MashupGainKey(1.0, 1), MashupGainKey(1.25, 0.4), MashupGainKey(2.0, 0.4), MashupGainKey(2.5, 0)]
    let lane = MashupGainLane.ramped("test", .sineSquared, keys)
    func curve(_ t: Double) -> Double {  // mashup.curve, written out independently
        var g = keys[0].gain
        for (a, b) in zip(keys, keys.dropFirst()) {
            if t >= a.time && t < b.time { g = a.gain + (b.gain - a.gain) * pow(sin((t - a.time) / (b.time - a.time) * Double.pi / 2), 2) }
            if t >= b.time { g = b.gain }
        }
        return g
    }
    let filled = lane.fill(from: 40_000, count: 80_000, sampleRate: fs)
    var worst = 0.0, mismatch = 0.0
    for i in stride(from: 0, to: 80_000, by: 7) {
        let s = 40_000 + i
        worst = max(worst, abs(lane.value(atSample: s, sampleRate: fs) - curve(Double(s) / fs)))
        mismatch = max(mismatch, abs(Double(filled[i]) - lane.value(atSample: s, sampleRate: fs)))
    }
    check("automation: a sin² lane follows the engine's curve, and the block evaluator returns the same gains as the per-sample one",
          worst < 1e-12 && mismatch < 1e-7, "largest difference \(worst) and \(mismatch)")

    // Equal-power: a fall crossing a rise over the same samples keeps the power constant.
    let fall = MashupGainLane(name: "out", ramp: .equalPower, keys: [MashupGainKey(0.5, 1), MashupGainKey(0.53, 0)])
    let rise = MashupGainLane(name: "in", ramp: .equalPower, keys: [MashupGainKey(0.5, 0), MashupGainKey(0.53, 1)])
    var power = 0.0
    for s in Int(0.5 * fs)...Int(0.53 * fs) {
        let a = fall.value(atSample: s, sampleRate: fs), b = rise.value(atSample: s, sampleRate: fs)
        power = max(power, abs(a * a + b * b - 1))
    }
    check("automation: an equal-power fall crossing a rise keeps power constant (sin² + cos² = 1)", power < 1e-9, "largest deviation \(power)")

    // Hann-smoothed steps: the same numbers as convolving the stepped levels with a normalised Hann window.
    let stepped = MashupGainLane.stepped("levels", [MashupGainKey(0, 1), MashupGainKey(0.5, 0.3), MashupGainKey(1.0, 0.9)])
    let w = MashupGainLane.windowSamples(0.03, sampleRate: fs)
    var kernel = (0..<w).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(w - 1)) }
    let total = kernel.reduce(0, +)
    kernel = kernel.map { $0 / total }
    func level(_ s: Int) -> Double { s < Int(0.5 * fs) ? 1 : s < Int(1.0 * fs) ? 0.3 : 0.9 }
    var hannWorst = 0.0, hannFill = 0.0
    let hannFilled = stepped.fill(from: 20_000, count: 30_000, sampleRate: fs)
    for i in stride(from: 0, to: 30_000, by: 11) {
        let s = 20_000 + i
        var direct = 0.0
        for d in 0..<w { direct += kernel[d] * level(s + d - w / 2) }
        hannWorst = max(hannWorst, abs(stepped.value(atSample: s, sampleRate: fs) - direct))
        hannFill = max(hannFill, abs(Double(hannFilled[i]) - stepped.value(atSample: s, sampleRate: fs)))
    }
    check("automation: a stepped lane is the levels convolved with a 30 ms Hann window (\(w) samples)", hannWorst < 1e-12 && hannFill < 1e-7,
          "largest difference \(hannWorst) and \(hannFill)")

    // The step the Python key list carries: a later, non-chorus guest entrance reaches 0.4 and jumps to 1.0 at the
    // same instant. As raw keys that is a step; `ramped` spreads it over 5 ms.
    let entrance = [MashupGainKey(10, 0), MashupGainKey(10.25, 0.4), MashupGainKey(10.25, 1), MashupGainKey(30, 1), MashupGainKey(30.25, 0)]
    let raw = MashupGainLane(name: "raw", ramp: .sineSquared, keys: entrance)
    let fixed = MashupGainLane.ramped("fixed", .sineSquared, entrance)
    var rawJump = 0.0, fixedJump = 0.0
    for s in Int(10.2 * fs)..<Int(10.3 * fs) {
        rawJump = max(rawJump, abs(raw.value(atSample: s + 1, sampleRate: fs) - raw.value(atSample: s, sampleRate: fs)))
        fixedJump = max(fixedJump, abs(fixed.value(atSample: s + 1, sampleRate: fs) - fixed.value(atSample: s, sampleRate: fs)))
    }
    check("automation: two keys at one instant are a step (the engine's key list has one)", rawJump > 0.5 && raw.largestStep(sampleRate: fs) > 0.5,
          String(format: "gain jumps %.2f between two samples", rawJump))
    check("automation: the lane builder turns that step into a 5 ms ramp", fixedJump < 0.01 && fixed.largestStep(sampleRate: fs) < 0.01
          && abs(fixed.keys[2].time - 10.255) < 1e-9 && fixed.keys[3].time == 30,
          String(format: "fastest change %.4f per sample; the key moved to %.3f s", fixedJump, fixed.keys[2].time))
    let back = try JSONDecoder().decode(MashupGainLane.self, from: JSONEncoder().encode(fixed))
    check("automation: a lane is data (Codable round trip)", back == fixed)
} catch {
    check("automation model", false, "\(error)")
}

// MARK: - 2. Signal processing

do {
    // The glue compressor: nothing below the threshold moves; a steady tone above it settles on the ratio.
    let quiet = (0..<44_100).map { Float(0.1 * sin(2 * Double.pi * 440 * Double($0) / fs)) }
    check("compressor: a signal under the −14 dB threshold passes untouched", MashupDSP.compress(quiet) == quiet)
    let loud = (0..<88_200).map { Float(0.8 * sin(2 * Double.pi * 440 * Double($0) / fs)) }
    let squeezed = MashupDSP.compress(loud)
    let reduction = rmsDb(squeezed, from: 1.5, to: 2.0) - rmsDb(loud, from: 1.5, to: 2.0)
    // The peak envelope of a 0.8 sine sits near 0.8 (−1.9 dB): 12.1 dB over the threshold at 1.8:1 is about −5.4 dB.
    check("compressor: a tone 12 dB over the threshold comes down by about (1 − 1/1.8) of that", reduction < -4.5 && reduction > -5.6, String(format: "%.2f dB", reduction))

    // The limiter never lets a sample past the ceiling and leaves what is under it alone.
    var burst = [Float](repeating: 0, count: 44_100)
    for i in 0..<44_100 { burst[i] = Float((i > 20_000 && i < 21_000 ? 1.4 : 0.3) * sin(2 * Double.pi * 300 * Double(i) / fs)) }
    let limited = MashupDSP.limit([burst, burst])
    let ceiling = Float(pow(10, -1.3 / 20))
    check("limiter: nothing above the −1.3 dB ceiling, and a passage far from the peak is untouched",
          peak(limited.channels) <= ceiling * 1.0001 && limited.channels[0][5_000] == burst[5_000] && limited.channels[0][40_000] == burst[40_000],
          String(format: "peak %.4f (ceiling %.4f)", peak(limited.channels), ceiling))

    // Butterworth sections: −3 dB at the corner.
    let tone = (0..<44_100).map { Float(sin(2 * Double.pi * 180 * Double($0) / fs)) }
    let hp = MashupDSP.highPassed(tone, 180)
    check("filters: the 180 Hz high-pass is 3 dB down at 180 Hz", abs(rmsDb(hp, from: 0.5, to: 1.0) - rmsDb(tone, from: 0.5, to: 1.0) + 3.01) < 0.05,
          String(format: "%.2f dB", rmsDb(hp, from: 0.5, to: 1.0) - rmsDb(tone, from: 0.5, to: 1.0)))

    // The intro's low-pass sweep opens up: a 3 kHz tone is far down at the start and through at the end.
    let bright = (0..<(4 * 44_100)).map { Float(0.5 * sin(2 * Double.pi * 3000 * Double($0) / fs)) }
    let swept = MashupDSP.lowPassSweep(bright, from: 300, to: 9000)
    let start = rmsDb(swept, from: 0.1, to: 0.3) - rmsDb(bright, from: 0.1, to: 0.3), end = rmsDb(swept, from: 3.7, to: 3.9) - rmsDb(bright, from: 3.7, to: 3.9)
    var sweepStep: Float = 0
    for i in 1..<swept.count { sweepStep = max(sweepStep, abs(swept[i] - swept[i - 1])) }
    check("filters: the low-pass sweep opens smoothly from 300 Hz to 9 kHz", start < -30 && end > -1.5 && sweepStep < 0.25,
          String(format: "3 kHz tone %.1f dB at the start, %.1f dB at the end", start, end))

    // End trim: trailing silence goes, the last 80 ms fade to zero.
    var tail = [[Float]](repeating: [Float](repeating: 0, count: 88_200), count: 2)
    for c in 0..<2 { for i in 0..<44_100 { tail[c][i] = Float(0.3 * sin(2 * Double.pi * 200 * Double(i) / fs)) } }
    let trimmed = MashupDSP.trimEnd(&tail)
    check("end trim: the mix stops within 0.1 s of its last sound and closes on a fade to zero",
          trimmed.frames >= 44_100 && trimmed.frames <= 44_100 + 4_410 && tail[0].count == trimmed.frames && abs(tail[0][trimmed.frames - 1]) < 1e-6,
          "\(trimmed.frames) frames kept of 88200")

    // The programmed kick: one on every beat.
    let kicks = MashupDSP.kickBus(bars: 2, bar: 2.0)
    let onsets = (0..<8).map { beat in rmsDb(kicks, from: Double(beat) * 0.5, to: Double(beat) * 0.5 + 0.05) }
    let between = (0..<8).map { beat in rmsDb(kicks, from: Double(beat) * 0.5 + 0.35, to: Double(beat) * 0.5 + 0.45) }
    check("programmed kick: a kick on each of the 8 beats of 2 bars", kicks.count == 176_400 && onsets.allSatisfy { $0 > -12 } && between.allSatisfy { $0 < -30 },
          "onset levels \(onsets.map { String(format: "%.0f", $0) }.joined(separator: " ")) dB")
}

// MARK: - 3. A layered pair, start to finish (the last line rings)

let guestSong = MashupRenderFixtures.guest()
var ringRender: Rendered? = nil
do {
    let leadSong = MashupRenderFixtures.lead("synth-lead-ring", tail: "o")
    let r = try renderPair(leadSong, guestSong)
    ringRender = r
    describe("ring", r)
    print(r.gate.text)
    print(r.glitches.text)
    let x = r.render, rep = x.report, bar = r.plan.barSeconds
    check("ring: the planner layers this pair, the lead named leads, and nothing is left to sing after the stop",
          r.plan.settings.style == .layer && r.plan.settings.lead == "synth-lead-ring" && r.plan.ending.mode == .ring && r.plan.turns.count == 2,
          "\(r.plan.settings.style.rawValue), lead \(r.plan.settings.lead), ending \(r.plan.ending.mode.rawValue), \(r.plan.turns.count) turns")
    universalChecks("ring", r)

    // Stereo, 44.1 kHz, taps the length of the mix.
    check("ring: stereo Float32 at 44.1 kHz with both voice taps the length of the mix",
          x.channels.count == 2 && x.sampleRate == 44_100 && x.leadVoice.count == x.channels[0].count && x.guestVoice.count == x.channels[0].count && x.hasGuestVoice)

    // The lead body is one continuous stretch per stem: no internal cut.
    let body = x.placements.filter { $0.name.hasPrefix("lead body") }
    let bodyStart = Int((Double(MashupPlanner.introBars) * bar * fs).rounded(.toNearestOrEven))
    let bodyFrames = Int(4 * Double(r.plan.blockCount) * bar * fs)
    check("ring: source continuity — the lead's body is one clip per stem, from the first downbeat to the end of the body",
          body.count == 4 && body.allSatisfy { $0.startSample == bodyStart && $0.frames == bodyFrames && $0.gain == 1 },
          "\(body.count) body clips of \(body.first?.frames ?? 0) frames at sample \(body.first?.startSample ?? 0)")

    // Rule 5 / 18: one voice in front. Mid-turn the lead's voice is gone and the guest's is up; outside turns
    // the guest's tap is silent.
    let t1 = rep.report.turns[0]
    let mid = (t1.handoffIn + t1.handoffOut) / 2
    let leadMid = rmsDb(x.leadVoice, from: mid - 2, to: mid + 2), guestMid = rmsDb(x.guestVoice, from: mid - 2, to: mid + 2)
    let guestBefore = rmsDb(x.guestVoice, from: 0, to: r.plan.turns[0].clipStart - 0.1)
    check("ring: one voice in front — mid-turn the lead's voice is out and the guest's is in; before its first clip the guest is silent",
          leadMid < -80 && guestMid > -35 && guestBefore < -120, String(format: "mid-turn lead %.0f dB, guest %.0f dB; guest before its clip %.0f dB", leadMid, guestMid, guestBefore))

    // Rule 7: every front voice is matched to the lead's chorus voice, measured on the rendered audio.
    for t in rep.report.turns {
        check("ring: turn @\(t.block) — the guest's rendered voice plus its gain lands on the lead's chorus level (±0.1 LU), within the ±8 dB limit",
              abs(t.voiceLUFS + t.gainDb - rep.report.targetVoiceLUFS) < 0.1 && abs(t.gainDb) <= 8,
              String(format: "voice %.2f LUFS %+.2f dB vs target %.2f LUFS (the planner's estimate from the source envelope was %+.2f dB)",
                     t.voiceLUFS, t.gainDb, rep.report.targetVoiceLUFS, t.plannedGainDb))
    }
    // …and as mixed: the guest's tap over its turn against the lead's tap over a chorus block it sings alone.
    let guestTurn = MashupDSP.loudness(Array(x.guestVoice[Int((t1.handoffIn + 2 * bar) * fs)..<Int(t1.handoffOut * fs)]))
    let chorusBlock = r.plan.sections.firstIndex { $0.label.isChorus && $0.singer == nil }!
    let c0 = Double(MashupPlanner.introBars + 4 * chorusBlock) * bar
    let leadChorus = MashupDSP.loudness(Array(x.leadVoice[Int(c0 * fs)..<Int((c0 + 4 * bar) * fs)]))
    check("ring: as mixed, the guest in front is within 1.5 LU of the lead's chorus voice", abs(guestTurn - leadChorus) < 1.5,
          String(format: "guest %.2f LUFS, lead chorus %.2f LUFS", guestTurn, leadChorus))

    // Rule 12: from the last sung frame everything rings out along a 1.5 s fade; nothing is added after the body.
    let bodyEnd = r.plan.ending.bodyEnd
    let ring = x.automation.last { $0.lane.name == "the last line rings" }?.lane
    check("ring: the closing fade starts at the last sung frame and lasts 1.5 s; the mix ends with the body, nothing added",
          r.duration > rep.report.lastWord && r.duration <= min(rep.report.lastWord + 1.6, bodyEnd + 0.15)
            && (ring.map { abs($0.keys[0].time - rep.report.lastWord) < 0.001 && abs($0.keys[1].time - $0.keys[0].time - 1.5) < 0.001 } ?? false),
          String(format: "last sung frame %.2f s, body ends %.2f s, mix ends %.2f s", rep.report.lastWord, bodyEnd, r.duration))

    // The report is the prototype's JSON shape.
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rep)) as! [String: Any]
    let inner = json["report"] as? [String: Any]
    check("ring: the report carries the prototype's keys (bar, first_vocal_bar, sections, report.ending, report.turns[].t_in, report.last_word)",
          json["bar"] is Double && (json["first_vocal_bar"] as? Int) == 10 && (json["sections"] as? [[String: Any]])?.count == r.plan.blockCount
            && (inner?["ending"] as? String) == "ring" && ((inner?["turns"] as? [[String: Any]])?.first?["t_in"] as? Double) != nil && inner?["last_word"] is Double)

    // Determinism: the same input renders the same samples, with or without parallel stretching.
    let again = try renderPair(leadSong, guestSong)
    check("ring: two renders of the same input are bit-identical (mix and both taps)",
          bitIdentical(again.render.channels, x.channels) && bitIdentical([again.render.leadVoice, again.render.guestVoice], [x.leadVoice, x.guestVoice]))
    var serial = MashupRenderer.Options()
    serial.parallel = false
    let one = try renderPair(leadSong, guestSong, options: serial)
    check("ring: stretching one stem at a time gives the same samples as several at once", bitIdentical(one.render.channels, x.channels),
          String(format: "%.1f s serial, %.1f s parallel", one.seconds, r.seconds))
    check("ring: the automation is the same data on every render", again.render.automation == x.automation && one.render.automation == x.automation)
} catch {
    check("ring render", false, "\(error)")
}

// MARK: - 4. Rules 26 and 27 on a record that plays out

do {
    // The record carries its chorus two bars past the last full block and ends there.
    let leadSong = MashupRenderFixtures.lead("synth-lead-playout", tail: "c", cutBars: 2)
    let r = try renderPair(leadSong, guestSong)
    describe("play out", r)
    print(r.glitches.text)
    let rep = r.render.report
    check("play out: the record's own ending is two bars away with a line left, so it plays out", r.plan.ending.mode == .playOut && rep.joinSeconds != nil,
          "ending \(r.plan.ending.mode.rawValue)")
    universalChecks("play out", r)
    let recordEnd = r.plan.ending.bodyEnd + (r.plan.ending.recordEnd - r.plan.ending.sourceEnd) / r.plan.rates[0]
    check("play out: the mix runs to the record's real end and closes within half a second", r.duration > recordEnd - 0.05 && r.duration < recordEnd + 0.6,
          String(format: "record ends at %.2f s, mix at %.2f s", recordEnd, r.duration))

    // Rule 27, as placed: the ending overlaps the body's fade-out by 30 ms, and the two fades are an equal-power pair.
    let bodyClip = r.render.placements.first { $0.name == "lead body bass" }!, endingClip = r.render.placements.first { $0.name == "record ending bass" }!
    let overlap = bodyClip.startSample + bodyClip.frames - endingClip.startSample
    let fall = r.render.automation.last { $0.target == "lead body bass" && $0.lane.name == "fade out" }!.lane
    let rise = r.render.automation.first { $0.target == "record ending bass" && $0.lane.name == "fade in" }!.lane
    var power = 0.0
    for s in endingClip.startSample..<(endingClip.startSample + overlap) {
        let a = fall.value(atSample: s, sampleRate: fs), b = rise.value(atSample: s, sampleRate: fs)
        power = max(power, abs(a * a + b * b - 1))
    }
    check("rule 27: the ending overlaps the body by 30 ms (real temporal overlap) and the two fades keep power constant",
          abs(overlap - 1323) <= 1 && power < 0.01, "\(overlap) samples of overlap; sin² + cos² off by at most \(f3(power))")

    // The old behaviour: the loop joined hard, and the ending attached with two fades meeting.
    var old = MashupRenderer.Options()
    old.seamMicrofade = false
    old.overlappedJoin = false
    let legacy = try renderPair(leadSong, guestSong, options: old)
    print(legacy.glitches.text)
    let oldEnding = legacy.render.placements.first { $0.name == "record ending bass" }!
    let seamNew = r.glitches.seam!, seamOld = legacy.glitches.seam!
    check("rule 26: a hard loop seam clicks — the old join FAILS the seam check", !(legacy.glitches.checks.first { $0.name == "loop seam" }?.passed ?? true),
          String(format: "largest step %.3f, %.0f× its surroundings", seamOld.step, seamOld.ratio))
    check("rule 26: the microfaded seam passes", r.glitches.checks.first { $0.name == "loop seam" }?.passed ?? false,
          String(format: "largest step %.4f, %.1f× its surroundings", seamNew.step, seamNew.ratio))
    check("rule 27: two fades meeting leave a notch — the old join FAILS the join check",
          !(legacy.glitches.checks.first { $0.name == "join after the body" }?.passed ?? true) && bodyClip.startSample + bodyClip.frames - oldEnding.startSample <= 1,
          String(format: "%.1f dB notch with %d samples of overlap", legacy.glitches.joinNotchDb ?? 0, bodyClip.startSample + bodyClip.frames - oldEnding.startSample))
    check("rule 27: the overlapped equal-power join passes", r.glitches.checks.first { $0.name == "join after the body" }?.passed ?? false,
          String(format: "%.1f dB", r.glitches.joinNotchDb ?? 0))
    // The gate's own dip meter at the join agrees.
    let monoNew = AutoRenderMeters.monoMean(r.render.channels).map { Float($0) }, monoOld = AutoRenderMeters.monoMean(legacy.render.channels).map { Float($0) }
    let join = rep.joinSeconds!
    let troughNew = AutoRemixDiagnostics.boundaryLoudness(samples: monoNew, sampleRate: fs, boundarySeconds: join)
    let troughOld = AutoRemixDiagnostics.boundaryLoudness(samples: monoOld, sampleRate: fs, boundarySeconds: join)
    info(String(format: "join at %.2f s: level before/across/after %.1f / %.1f / %.1f dB with the overlap, %.1f / %.1f / %.1f dB with two fades meeting",
                join, troughNew.beforeDB, troughNew.centerDB, troughNew.afterDB, troughOld.beforeDB, troughOld.centerDB, troughOld.afterDB))
    // The level in 4 ms steps from 40 ms before the join to 40 ms after it, both ways.
    for (label, m) in [("with the overlap", monoNew), ("two fades meeting", monoOld)] {
        let a = Int((join - 0.04) * fs)
        let e = AutoRenderMeters.blockDB(Array(m[a..<(a + Int(0.08 * fs))]), block: 176)
        info("   \(label): " + e.map { String(format: "%.0f", $0) }.joined(separator: " ") + " dB")
    }
} catch {
    check("play-out render", false, "\(error)")
}

// MARK: - 5. A fade ending where the line in progress finishes

do {
    let leadSong = MashupRenderFixtures.lead("synth-lead-fade", tail: "qqq")
    let r = try renderPair(leadSong, guestSong)
    describe("fade, line finishes", r)
    print(r.glitches.text)
    let rep = r.render.report, e = r.plan.ending, bar = r.plan.barSeconds
    check("fade: the record runs on past the stop with a line in progress that ends within two bars",
          e.mode == .fade && !e.voiceFades && (e.sungEndSource ?? 0) > e.sourceEnd, "ending \(e.mode.rawValue), voice fades \(e.voiceFades), line ends \(f2((e.sungEndSource ?? 0) - e.sourceEnd)) s past the stop")
    universalChecks("fade, line finishes", r)
    // The band eases out over four bars from one bar before the last sung frame; the line itself is heard in full.
    let lineEnd = e.outputEnd
    check("fade: the last sung frame is where the line ends, and the band is still up there", abs(rep.report.lastWord - lineEnd) < 0.35
          && rmsDb(AutoRenderMeters.monoMean(r.render.channels).map { Float($0) }, from: lineEnd - 0.5, to: lineEnd) > -40,
          String(format: "line ends %.2f s, last sung frame %.2f s", lineEnd, rep.report.lastWord))
    check("fade: the mix ends about three bars after the last sung frame (a four-bar fade from one bar before it)",
          r.duration > rep.report.lastWord + 1.5 * bar && r.duration <= rep.report.lastWord + 3 * bar + 0.1,
          String(format: "last sung frame %.2f s, mix ends %.2f s, bar %.2f s", rep.report.lastWord, r.duration, bar))
    check("fade: the voice finishing its line is never cut", (r.glitches.voiceDropDb ?? 99) <= MashupRenderChecks.Limits.maxVoiceDropDb,
          String(format: "largest 20 ms drop %.1f dB", r.glitches.voiceDropDb ?? 0))
} catch {
    check("fade render", false, "\(error)")
}

// MARK: - 6. Rule 28: a singer with no line end in reach

do {
    let leadSong = MashupRenderFixtures.lead("synth-lead-held", tail: "hhh")
    let r = try renderPair(leadSong, guestSong)
    describe("fade, voice fades", r)
    print(r.glitches.text)
    let e = r.plan.ending, bar = r.plan.barSeconds
    check("held note: the singer is mid-line with no breath within two bars, so the plan fades the voice with the band", e.mode == .fade && e.voiceFades && e.voiceDriven,
          "ending \(e.mode.rawValue), voice fades \(e.voiceFades), found by the voice not the transcript: \(e.voiceDriven)")
    universalChecks("fade, voice fades", r)
    let stop = e.bodyEnd
    let before = rmsDb(r.render.leadVoice, from: stop - bar - 0.4, to: stop - bar - 0.1)
    let during = rmsDb(r.render.leadVoice, from: stop + 0.5 * bar, to: stop + 0.5 * bar + 0.3)
    let late = rmsDb(r.render.leadVoice, from: stop + 2 * bar, to: stop + 2 * bar + 0.3)
    check("rule 28: the voice is still there past the stop and eases out with the band over four bars from one bar before it",
          r.render.report.report.lastWord == stop && during > -60 && late < during - 6 && r.duration <= stop + 3 * bar + 0.1,
          String(format: "voice tap %.0f dB a bar before the stop, %.0f dB half a bar after, %.0f dB two bars after; mix ends %.2f s after the stop", before, during, late, r.duration - stop))
    check("rule 28: the faded voice passes the cut check", r.glitches.checks.first { $0.name == "lead voice at the ending" }?.passed ?? false,
          String(format: "largest 20 ms drop %.1f dB", r.glitches.voiceDropDb ?? 0))
    // The old behaviour: the voice ran two bars past the stop and was cut there.
    var old = MashupRenderer.Options()
    old.voiceNeverCut = false
    let legacy = try renderPair(leadSong, guestSong, options: old)
    print(legacy.glitches.text)
    check("rule 28: a voice hard-cut two bars past the stop FAILS the cut check", !(legacy.glitches.checks.first { $0.name == "lead voice at the ending" }?.passed ?? true),
          String(format: "largest 20 ms drop %.1f dB at %.2f s (the stop is at %.2f s)", legacy.glitches.voiceDropDb ?? 0, legacy.glitches.voiceDropSeconds ?? 0, stop))
} catch {
    check("held-note render", false, "\(error)")
}

// MARK: - 7. Rule 34 and rule 15: a record that stops dead, and a sung teaser before the body

do {
    let leadSong = MashupRenderFixtures.lead("synth-lead-stop", tail: "Soo", intro: "it")
    let r = try renderPair(leadSong, guestSong)
    describe("stop, with a teaser", r)
    let e = r.plan.ending, bar = r.plan.barSeconds
    check("stop: the record goes silent after its last chorus began and its singer does not return in front, so the track ends there",
          e.mode == .stop && e.cutTime != nil && (e.inFrontAfter ?? 9) < 2, "ending \(e.mode.rawValue), cut \(e.cutTime.map(f2) ?? "none") s, singer in front \(e.inFrontAfter.map(f2) ?? "?") s after")
    universalChecks("stop", r)
    check("stop: the mix ends at the record's own stop, before the cut in the middle of its silence", r.duration <= (e.cutTime ?? 0) && r.duration > (e.cutTime ?? 0) - 0.7,
          String(format: "cut at %.2f s, mix ends %.2f s", e.cutTime ?? 0, r.duration))
    // Rule 15: the wordless sung bars before the first sung block stay, as the end of the intro.
    let T0 = Double(MashupPlanner.introBars) * bar
    let teaser = r.render.placements.first { $0.name == "teaser vocals" }
    let voiceInTeaser = rmsDb(r.render.leadVoice, from: T0 - 3 * bar, to: T0 - bar), voiceBefore = rmsDb(r.render.leadVoice, from: 0, to: T0 - 4.2 * bar)
    check("teaser: four sung bars before the body are kept, over the build", r.plan.teaserBars == 4 && teaser != nil && voiceInTeaser > -40 && voiceBefore < -120,
          String(format: "%d teaser bars; lead voice %.0f dB in them, %.0f dB before", r.plan.teaserBars, voiceInTeaser, voiceBefore))
    let bodyFade = r.render.automation.first { $0.target == "lead body vocals" && $0.lane.name == "fade in" }?.lane
    check("teaser: the body takes over from the teaser with 3 ms on each side", bodyFade.map { abs($0.keys[1].time - $0.keys[0].time - 0.003) < 0.0002 } ?? false)
} catch {
    check("stop render", false, "\(error)")
}

// MARK: - 8. Handoffs found as pauses in the rendered voices (rule 14)

do {
    // No line ends in the transcript, and a breath of about half a second between phrases.
    let leadSong = MashupRenderFixtures.lead("synth-lead-pauses", tail: "o", bpm: 110, linesMarked: false)
    let guest = MashupRenderFixtures.guest("synth-guest-pauses", linesMarked: false)
    let r = try renderPair(leadSong, guest)
    describe("pause handoffs", r)
    universalChecks("pause handoffs", r)
    let turns = r.render.report.report.turns
    check("pauses: with no line end in the transcript every handoff waits for a pause", !turns.isEmpty && turns.allSatisfy { $0.why == ["pause", "pause"] },
          "\(turns.map(\.why))")
    for t in turns {
        // The lead hands over where its own rendered voice has gone quiet: the 0.2 s before the handoff are sung
        // or just ended, the 0.4 s after it are silent in the lead's tap.
        let after = rmsDb(r.render.leadVoice, from: t.handoffIn + 0.02, to: t.handoffIn + 0.38)
        let phrase = rmsDb(r.render.leadVoice, from: t.handoffIn - 1.5, to: t.handoffIn - 0.5)
        check("pauses: turn @\(t.block) — the lead hands over in a real gap of its rendered voice", after < phrase - 30,
              String(format: "lead voice %.0f dB in the phrase before, %.0f dB in the 0.4 s after the handoff at %.2f s (planner's estimate %.2f s)", phrase, after, t.handoffIn, t.plannedHandoffIn))
        check("pauses: turn @\(t.block) — measured on the render, both handoffs stay within 0.1 s of the planner's estimate from the source envelope",
              abs(t.handoffIn - t.plannedHandoffIn) <= 0.1 && abs(t.handoffOut - t.plannedHandoffOut) <= 0.1,
              String(format: "in %+.0f ms, out %+.0f ms", (t.handoffIn - t.plannedHandoffIn) * 1000, (t.handoffOut - t.plannedHandoffOut) * 1000))
    }
} catch {
    check("pause-handoff render", false, "\(error)")
}

// MARK: - 9. Bad input

do {
    let leadSong = MashupRenderFixtures.lead("synth-lead-ring", tail: "o")
    let plan = try MashupPlanner.plan(leadSong.analysis, guestSong.analysis, options: .init(leadOverride: leadSong.analysis.id))
    var threw = false
    do {
        _ = try MashupRenderer.render(MashupRenderInput(plan: plan, lead: guestSong.analysis, guest: leadSong.analysis, leadStems: guestSong.stems, guestStems: leadSong.stems))
    } catch let e as MashupRenderError {
        if case .wrongSongs = e { threw = true }
    }
    check("bad input: songs that are not the plan's are refused", threw)
    var broken = plan
    broken.turns[0].guestBlocks = [99]
    threw = false
    do {
        _ = try MashupRenderer.render(MashupRenderInput(plan: broken, lead: leadSong.analysis, guest: guestSong.analysis, leadStems: leadSong.stems, guestStems: guestSong.stems))
    } catch let e as MashupRenderError {
        if case .planMismatch = e { threw = true }
    }
    check("bad input: a turn naming a block the guest does not have is refused", threw)
} catch {
    check("bad input", false, "\(error)")
}

// MARK: - 10. Whole records trade places (rule 19)

let switchLeadSong = MashupRenderFixtures.switchLead("synth-lead-switch")
let switchGuestSong = MashupRenderFixtures.switchGuest()
var switchRender: Rendered? = nil

/// The power of the two drum parts together over the middle two bars of a band crossing centred on `c`, against the
/// mean of the outgoing record's drums in the two bars before the crossing and the incoming record's in the two bars
/// after it (dB). Two unrelated records crossed with gains that sum to one read about −2.3 dB here (−3 dB at the
/// centre itself); an equal-power crossing reads 0.
func crossingPower(_ r: Rendered, at c: Double, leadLeaves: Bool) -> Double {
    let x = r.render, bar = r.plan.barSeconds, cross = MashupRenderer.bandCrossBars * bar
    func power(_ tap: [Float], _ t0: Double, _ t1: Double) -> Double { pow(10, rmsDb(tap, from: t0, to: t1) / 10) }
    let centre = power(x.leadDrums, c - bar, c + bar) + power(x.guestDrums, c - bar, c + bar)
    let outgoing = power(leadLeaves ? x.leadDrums : x.guestDrums, c - cross - 2 * bar, c - cross)
    let incoming = power(leadLeaves ? x.guestDrums : x.leadDrums, c + cross, c + cross + 2 * bar)
    return 10 * log10(centre / ((outgoing + incoming) / 2))
}

do {
    let r = try renderPair(switchLeadSong, switchGuestSong)
    switchRender = r
    describe("switch", r)
    print(r.gate.text)
    print(r.glitches.text)
    let x = r.render, rep = x.report, d = rep.report, bar = r.plan.barSeconds
    check("switch: the two voices are the same kind, so whole records trade places (rule 19)",
          r.plan.settings.style == .switchRecords && !r.plan.turns.isEmpty,
          "\(r.plan.settings.style.rawValue), \(r.plan.turns.count) turn(s): \(r.plan.settings.switchBecause ?? "no reason recorded")")
    universalChecks("switch", r)
    guard let turn = r.plan.turns.first, let heard = d.turns.first, x.guestDrums.count == x.channels[0].count else {
        throw Missing("the plan has no turn, or the render kept no guest drums")
    }
    let S = turn.plannedIn, E = turn.plannedOut, cross = MashupRenderer.bandCrossBars * bar
    info(String(format: "   turn 1: clip from %.2f s (%d lead-in bars); the bands cross around %.2f and %.2f s; the voices change at %.2f and %.2f s",
                turn.clipStart, turn.leadInBars, S, E, heard.handoffIn, heard.handoffOut))
    barTable("switch", r, bars: Int(S / bar) - 4, Int(S / bar) + 4)
    barTable("switch", r, bars: Int(E / bar) - 4, Int(E / bar) + 4)

    // The crossfade as automation: each record's band carries a lane, and the two lanes overlap.
    let leadBand = x.automation.first { $0.target == "lead body bass" && $0.lane.name.hasPrefix("band makes way") }?.lane
    let guestBand = x.automation.first { $0.target == "guest turn 1 bass" && $0.lane.name.contains("band comes in") }?.lane
    if let leadBand, let guestBand {
        var notes: [String] = []
        var ok = true
        for (label, c) in [("in", S), ("out", E)] {
            var worstSum = 0.0, both = 0, total = 0
            for s in stride(from: Int((c - cross) * fs), through: Int((c + cross) * fs), by: 21) {
                let p = leadBand.value(atSample: s, sampleRate: fs), q = guestBand.value(atSample: s, sampleRate: fs)
                worstSum = max(worstSum, abs(p + q - 1))
                total += 1
                if p > 0.01 && q > 0.01 { both += 1 }
            }
            let mid = Int((c * fs).rounded())
            let centre = min(leadBand.value(atSample: mid, sampleRate: fs), guestBand.value(atSample: mid, sampleRate: fs))
            let overlapBars = Double(both) / Double(total) * 2 * MashupRenderer.bandCrossBars
            ok = ok && worstSum < 1e-9 && overlapBars > 3.4 && centre > 0.45
            notes.append(String(format: "%@: both above 0.01 for %.2f bars, the gains sum to 1 within %.1e, the lower gain at the centre is %.3f", label, overlapBars, worstSum, centre))
        }
        check("rule 19: the two bands cross over four bars centred on each edge of the turn — a real overlap, the gains summing to one, neither near silence where they meet",
              ok, notes.joined(separator: "; "))
    } else {
        check("rule 19: the band crossfade is automation on both records", false, "lanes not found")
    }

    // The same on the rendered drums.
    let guestBefore = rmsDb(x.guestDrums, from: 0, to: S - cross - 0.05), guestAfter = rmsDb(x.guestDrums, from: E + cross + 0.05, to: r.duration)
    let leadMid = rmsDb(x.leadDrums, from: S + cross + 0.05, to: E - cross - 0.05), guestMid = rmsDb(x.guestDrums, from: S + cross + 0.05, to: E - cross - 0.05)
    let inCrossings = [rmsDb(x.leadDrums, from: S, to: S + bar), rmsDb(x.guestDrums, from: S - bar, to: S),
                       rmsDb(x.leadDrums, from: E - bar, to: E), rmsDb(x.guestDrums, from: E, to: E + bar)]
    check("rule 19: on the rendered drums — mid-turn only the guest's play, outside the crossings only the lead's, and inside each crossing both are heard",
          guestBefore < -120 && guestAfter < -120 && leadMid < -120 && guestMid > -45 && inCrossings.min()! > -50,
          String(format: "guest's drums %.0f dB before and %.0f dB after its turn, %.1f dB mid-turn; lead's %.0f dB mid-turn; the fainter record in each half-crossing %@ dB",
                 guestBefore, guestAfter, guestMid, leadMid, inCrossings.map { String(format: "%.1f", $0) }.joined(separator: ", ")))
    let leadVoiceMid = rmsDb(x.leadVoice, from: heard.handoffIn + 2 * bar, to: heard.handoffOut - 2 * bar)
    let guestVoiceMid = rmsDb(x.guestVoice, from: heard.handoffIn + 2 * bar, to: heard.handoffOut - 2 * bar)
    check("switch: one voice in front — mid-turn the lead's voice is out and the guest's is in", leadVoiceMid < -80 && guestVoiceMid > -35,
          String(format: "lead %.0f dB, guest %.1f dB", leadVoiceMid, guestVoiceMid))

    // The energy through each crossing, measured on the two drum taps: under the prototype's law (the two gains sum
    // to one, the default) and under the equal-power option (the two powers sum to one).
    var equalPower = MashupRenderer.Options()
    equalPower.bandCrossfade = .equalPower
    let q = try renderPair(switchLeadSong, switchGuestSong, options: equalPower)
    let held = [crossingPower(r, at: S, leadLeaves: true), crossingPower(r, at: E, leadLeaves: false)]
    let heldEqual = [crossingPower(q, at: S, leadLeaves: true), crossingPower(q, at: E, leadLeaves: false)]
    check("rule 19: through the middle of each crossing the two drum parts together stay within 4 dB of the mean of the two sides (gains summing to one: about −2.3 dB for unrelated records)",
          held.min()! >= -4 && held.max()! <= 1.5, "in \(f2(held[0])) dB, out \(f2(held[1])) dB")
    check("rule 19: with the equal-power option they hold that mean within 1.5 dB, and the render passes the gate and the glitch checks too",
          heldEqual.allSatisfy { abs($0) <= 1.5 } && q.gate.passed && q.glitches.passed,
          "in \(f2(heldEqual[0])) dB, out \(f2(heldEqual[1])) dB; gate \(q.gate.passed ? "passes" : q.gate.failures.map { $0.id.rawValue }.joined(separator: ", "))")

    // One automation model for offline and live: any lane of this render evaluated in 512-sample blocks gives the
    // gains of one pass, so nothing can step at a render-block boundary.
    var lanes: [MashupGainLane] = []
    for entry in x.automation where lanes.last != entry.lane { lanes.append(entry.lane) }
    var blockWorst: Float = 0, windows = 0
    for lane in lanes {
        var centres = lane.keys.map(\.time)
        for (a, b) in zip(lane.keys, lane.keys.dropFirst()) { centres.append((a.time + b.time) / 2) }
        for c in centres {
            let from = max(0, Int((c - 0.25) * fs)), count = Int(0.5 * fs)
            let whole = lane.fill(from: from, count: count, sampleRate: fs)
            var i = 0
            while i < count {
                let n = min(512, count - i)
                let part = lane.fill(from: from + i, count: n, sampleRate: fs)
                for j in 0..<n { blockWorst = max(blockWorst, abs(part[j] - whole[i + j])) }
                i += n
            }
            windows += 1
        }
    }
    check("automation: every lane of the switch render, evaluated in 512-sample blocks, gives the gains of a single pass (no step at a block boundary)",
          blockWorst == 0 && lanes.count > 20, "\(lanes.count) lanes, \(windows) half-second windows around their keys; largest difference \(blockWorst)")

    // The report: the prototype's keys for the drums and the peak.
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rep)) as! [String: Any]
    let inner = json["report"] as? [String: Any]
    let firstTurn = (inner?["turns"] as? [[String: Any]])?.first
    check("switch: the report carries the prototype's keys for the drums (report.zero_ms, lead_rel_ms, lead_phase_conf, turns[].lag_ms)",
          (json["style"] as? String) == "switch" && inner?["zero_ms"] is Int && inner?["lead_rel_ms"] is Int && inner?["lead_phase_conf"] is Double && firstTurn?["lag_ms"] is Int)

    // A guest record mastered 6 dB quieter is brought up to the lead's (mashup.scale: level with it over their choruses).
    let quietGuest = MashupRenderFixtures.switchGuest("synth-guest-quiet", level: 0.5)
    let w = try renderPair(switchLeadSong, quietGuest)
    describe("switch, a guest record 6 dB quieter", w)
    universalChecks("quiet guest", w)
    // The lead's chorus drums where they play alone at full level (clear of the crossings), and the guest's chorus
    // drums over the second half of its turn (its last two blocks are its choruses).
    let alone = w.plan.turns.first.flatMap { wt in
        w.plan.sections.filter { $0.label == .chorus && $0.singer == nil }.map { s -> (Double, Double) in
            let t0 = Double(s.start) * bar, t1 = Double(s.start + s.bars) * bar
            return t1 <= wt.plannedIn ? (t0, min(t1, wt.plannedIn - cross)) : (max(t0, wt.plannedOut + cross), t1)
        }.first { $0.1 - $0.0 >= 2 * bar - 1e-6 }
    }
    if let wt = w.plan.turns.first, let alone, wt.guestBlocks.suffix(2).allSatisfy({ w.plan.guestLabels[$0].isChorus }) {
        let leadChorus = rmsDb(w.render.leadDrums, from: alone.0, to: alone.1)
        let guestChorus = rmsDb(w.render.guestDrums, from: wt.plannedOut - 6 * bar, to: wt.plannedOut - 2 * bar)
        let same = rmsDb(x.guestDrums, from: E - 6 * bar, to: E - 2 * bar)
        let gain = w.render.report.report.bandGainDb ?? .nan, gainBase = d.bandGainDb ?? .nan
        check("rule 19: a guest record 6 dB quieter is raised 6 dB, so its drums sit level with the lead's chorus drums in the mix (within 1.5 dB)",
              abs(gain - gainBase - 6.02) < 0.2 && abs(guestChorus - leadChorus) < 1.5 && abs(guestChorus - same) < 0.5,
              String(format: "record gain %+.2f dB (%+.2f dB for the full-level guest); its chorus drums %.1f dB against the lead's %.1f dB (%.1f dB for the full-level guest)",
                     gain, gainBase, guestChorus, leadChorus, same))
    } else {
        check("rule 19: a quieter guest record is level-matched", false, "no two bars of a lead chorus clear of the crossings, or the turn does not end on the guest's choruses")
    }
} catch {
    check("switch render", false, "\(error)")
}

// MARK: - 11. Two drum parts in a crossing land together (rule 9)

do {
    guard let base = switchRender, base.plan.turns.first != nil else { throw Missing("no switch render") }
    let bar = base.plan.barSeconds, cross = MashupRenderer.bandCrossBars * bar
    /// What the lag detector reads on the finished taps over the first crossing: the guest's drums against the running ones.
    func apart(_ r: Rendered) -> Int {
        let x = r.render, S = r.plan.turns[0].plannedIn
        let a = max(0, Int((S - cross) * fs)), b = min(x.guestDrums.count, Int((S + cross) * fs))
        guard b > a else { return 0 }
        var running = Array(x.leadDrums[a..<b])
        if x.programmedKick.count >= b { for i in 0..<(b - a) { running[i] += x.programmedKick[a + i] } }
        return MashupDSP.grooveLag(reference: running, drums: Array(x.guestDrums[a..<b]))
    }
    let tb = base.render.report.report.turns[0]
    let apartBase = apart(base)

    // The guest's drummer plays 25 ms behind its own bar lines.
    let lateGuest = MashupRenderFixtures.switchGuest("synth-guest-late", drumsLateMs: 25)
    let r = try renderPair(switchLeadSong, lateGuest)
    describe("switch, the guest's drummer 25 ms late", r)
    universalChecks("late drummer", r)
    var unaligned = MashupRenderer.Options()
    unaligned.alignDrums = false
    let legacy = try renderPair(switchLeadSong, lateGuest, options: unaligned)
    let t = r.render.report.report.turns[0], tl = legacy.render.report.report.turns[0]
    let expected = 25 / r.plan.rates[1]
    let measured = (t.measuredLagMs ?? -999) - (tb.measuredLagMs ?? 0)
    check("rule 9: the renderer measures how late the guest's drums are against the running drums (25 ms of its record is \(f2(expected)) ms at the mix's tempo) and moves it by that",
          abs(Double(measured) - expected) <= 3 && t.measuredLagMs == t.lagMs,
          "measured \(t.measuredLagMs.map { "\($0)" } ?? "nothing") ms (the on-grid guest measures \(tb.measuredLagMs.map { "\($0)" } ?? "nothing") ms); moved \(t.lagMs) ms")
    // On the finished taps the detector reads the aligned on-grid pair a few ms apart (two different kicks, each
    // stretched its own way); that reading is the reference for "together".
    let apartNew = apart(r), apartOld = apart(legacy)
    check("rule 9: left where it was, the late drummer flams against the lead's — the unaligned crossing FAILS (the two parts more than 10 ms further apart than the on-grid pair)",
          tl.lagMs == 0 && tl.measuredLagMs == t.measuredLagMs && abs(apartOld - apartBase) > 10,
          "the finished drum taps read \(apartOld) ms; the pair whose guest plays on the grid reads \(apartBase) ms")
    check("rule 9: moved by the measured lag, the two drum parts land where the on-grid pair's do (within 3 ms)", abs(apartNew - apartBase) <= 3,
          "the finished drum taps read \(apartNew) ms; the on-grid pair reads \(apartBase) ms")
    // The whole record moves: mid-turn, its voice and its drums are the unmoved render's, the lag earlier.
    let k = Int((Double(t.lagMs) / 1000 * fs).rounded(.toNearestOrEven))
    let m0 = Int((r.plan.turns[0].plannedIn + r.plan.turns[0].plannedOut) / 2 * fs)
    var worst: Float = 0, level: Float = 0
    for i in m0..<(m0 + 88_200) {
        worst = max(worst, abs(r.render.guestVoice[i] - legacy.render.guestVoice[i + k]), abs(r.render.guestDrums[i] - legacy.render.guestDrums[i + k]))
        level = max(level, abs(r.render.guestVoice[i]), abs(r.render.guestDrums[i]))
    }
    check("rule 9: the guest moves as one record — mid-turn its voice and drums are the unmoved render's, \(k) samples earlier", k != 0 && worst <= 1e-6 && level > 0.01,
          "largest difference \(worst) on taps peaking at \(f3(Double(level)))")

    // An early drummer is moved the other way.
    let earlyGuest = MashupRenderFixtures.switchGuest("synth-guest-early", drumsLateMs: -25)
    let e = try renderPair(switchLeadSong, earlyGuest)
    let te = e.render.report.report.turns[0]
    universalChecks("early drummer", e)
    check("rule 9: an early drummer is moved the other way, and lands where the on-grid pair's does too",
          abs(Double((te.measuredLagMs ?? 999) - (tb.measuredLagMs ?? 0)) + expected) <= 3 && te.measuredLagMs == te.lagMs && abs(apart(e) - apartBase) <= 3,
          "measured \(te.measuredLagMs.map { "\($0)" } ?? "nothing") ms, moved \(te.lagMs) ms; the finished drum taps read \(apart(e)) ms (on-grid pair \(apartBase) ms)")

    // A reading beyond 40 ms is not a groove offset the detector can be trusted on: the record stays where it is.
    let farGuest = MashupRenderFixtures.switchGuest("synth-guest-far", drumsLateMs: 55)
    let far = try renderPair(switchLeadSong, farGuest)
    let tf = far.render.report.report.turns[0]
    universalChecks("drummer 55 ms late", far)
    check("rule 9: a lag read beyond 40 ms is reported and not used", abs(tf.measuredLagMs ?? 0) > MashupRenderer.maxLagMs && tf.lagMs == 0,
          "measured \(tf.measuredLagMs.map { "\($0)" } ?? "nothing") ms, moved \(tf.lagMs) ms")
} catch {
    check("drum alignment", false, "\(error)")
}

// MARK: - 12. The programmed kick, and one kick at a time (rule 9)

do {
    guard let base = switchRender else { throw Missing("no switch render") }
    let barKickLead = MashupRenderFixtures.switchLead("synth-lead-barkick", fourOnTheFloor: false)

    // The measurements the decision rests on, straight on the fixtures (the first chorus block starts at bar 12).
    let floorScore = MashupDSP.fourFloor(drums: switchLeadSong.stems.drums, song: switchLeadSong.analysis, bar: 12)
    let barScore = MashupDSP.fourFloor(drums: barKickLead.stems.drums, song: barKickLead.analysis, bar: 12)
    check("four-on-the-floor measure: a kick on every beat scores near 1, a kick on the bar only scores low", floorScore > 0.8 && barScore < 0.3,
          String(format: "%.2f and %.2f (a programmed kick is added under %.2f)", floorScore, barScore, MashupRenderer.fourFloorLimit))
    let zeros: [(bpm: Double, ms: Int)] = [(100, -51), (124, -67), (87, -43), (94, -49), (99, -49), (80, -33)]
    let read = zeros.map { MashupDSP.gridPhase(drums: MashupDSP.kickBus(bars: 16, bar: 240 / $0.bpm), bar: 240 / $0.bpm).ms }
    check("grid phase: a kick exactly on the grid reads the prototype's zero at each of the six reference tempos", read == zeros.map(\.ms),
          "\(read) ms at \(zeros.map { Int($0.bpm) }) bpm")
    // The same 16 bars of kick played 20 ms late read 20 ms later. (On a whole record's drums the detector does not
    // settle: see the confidence each render reports, against the 1.5 the engine asks for before it uses the reading.)
    let grid = MashupDSP.kickBus(bars: 16, bar: 2.0)
    let onGrid = MashupDSP.gridPhase(drums: grid, bar: 2.0), behind = MashupDSP.gridPhase(drums: MashupDSP.shifted(grid, ms: -20), bar: 2.0)
    let wholeRecord = MashupDSP.gridPhase(drums: MashupDSP.mono(switchLeadSong.stems.drums), bar: switchLeadSong.analysis.barSeconds)
    check("grid phase: 16 bars of kick played 20 ms late read 20 ms later", abs(behind.ms - onGrid.ms - 20) <= 1,
          "\(onGrid.ms) ms and \(behind.ms) ms (confidence \(f2(onGrid.confidence)) and \(f2(behind.confidence)); a whole record's drums: \(wholeRecord.ms) ms at confidence \(f2(wholeRecord.confidence)))")

    let r = try renderPair(barKickLead, switchGuestSong)
    describe("programmed kick", r)
    print(r.gate.text)
    let x = r.render, d = x.report.report, bar = r.plan.barSeconds, beat = bar / 4
    let bd = base.render.report.report
    let chorusBars = r.plan.sections.filter { $0.label.isChorus }.reduce(0) { $0 + $1.bars }
    let asked = d.programmedKick && (d.fourFloor ?? 1) < MashupRenderer.fourFloorLimit && d.kickBars == chorusBars && chorusBars > 0
    let notAsked = !bd.programmedKick && (bd.fourFloor ?? 0) >= MashupRenderer.fourFloorLimit && base.render.programmedKick.isEmpty && bd.kickBars == 0
    check("rule 9: this lead's chorus has no kick on every beat, so a programmed one plays under each of its chorus bars; the lead with a kick on every beat gets none",
          asked && notAsked,
          String(format: "measure %.2f → kick under %d of %d chorus bars; the other lead measures %.2f → no kick", d.fourFloor ?? .nan, d.kickBars, chorusBars, bd.fourFloor ?? .nan))
    universalChecks("programmed kick", r)
    // Determinism through every path this render takes (whole records trading, the programmed kick, the moved
    // guest, the peak, the riser).
    let again = try renderPair(barKickLead, switchGuestSong)
    let sameTaps = bitIdentical([again.render.leadVoice, again.render.guestVoice, again.render.leadDrums, again.render.guestDrums, again.render.programmedKick],
                                [x.leadVoice, x.guestVoice, x.leadDrums, x.guestDrums, x.programmedKick])
    check("programmed kick: two renders of the same input are bit-identical (the mix, both voice taps, both drum taps, the kick's tap) and carry the same automation",
          bitIdentical(again.render.channels, x.channels) && sameTaps && again.render.automation == x.automation)
    let kick = x.programmedKick
    guard kick.count == x.channels[0].count, let turn = r.plan.turns.first else { throw Missing("no programmed-kick tap, or no turn") }
    let S = turn.plannedIn, E = turn.plannedOut, cross = MashupRenderer.bandCrossBars * bar
    barTable("kick", r, bars: Int(S / bar) - 4, Int(E / bar) + 4)

    // On the tap: a kick on every beat of every chorus bar, nothing anywhere else.
    let moved = Double(d.leadRelMs) / 1000
    let dropRange = d.peak.map { $0.t..<$0.final }
    var beats = 0, missing = 0, otherBars = 0, spill = 0
    for s in r.plan.sections {
        for b in s.start..<(s.start + s.bars) {
            let t0 = Double(b) * bar
            if s.label.isChorus {
                for p in 0..<4 {
                    let t = t0 + Double(p) * beat + moved
                    if t + 0.06 > d.lastWord || (dropRange?.contains(t) ?? false) || (dropRange?.contains(t + 0.06) ?? false) { continue }
                    beats += 1
                    if rmsDb(kick, from: t + 0.005, to: t + 0.055) < -20 { missing += 1 }
                }
            } else {
                otherBars += 1
                if rmsDb(kick, from: t0 + 0.05, to: t0 + bar - 0.05) > -100 { spill += 1 }
            }
        }
    }
    check("rule 9: on the kick's tap there is a kick on every beat of every chorus bar and nothing in any other bar", beats > 0 && missing == 0 && spill == 0,
          "\(beats - missing) of \(beats) beats carry it; \(spill) of \(otherBars) other bars have any")
    let kickClips = x.placements.filter { $0.name.hasPrefix("programmed kick") }
    var runStarts: [Int] = []
    for (i, s) in r.plan.sections.enumerated() where s.label.isChorus && (i == 0 || !r.plan.sections[i - 1].label.isChorus) { runStarts.append(s.start) }
    let late = Int((Double(d.leadRelMs) / 1000 * fs).rounded(.toNearestOrEven))
    let expectedStarts = runStarts.map { Int((Double($0) * bar * fs).rounded(.toNearestOrEven)) + late }
    // The engine moves the kick onto the lead's own drum phase only when its detector is sure of it (1.5) and the
    // offset is within 40 ms; otherwise the kick sits on the bar lines.
    let phaseUsed = d.leadRelMs != 0
    let phaseAllowed = d.leadPhaseConfidence >= MashupRenderer.gridPhaseConfidence && abs(d.leadRelMs) <= MashupRenderer.maxLagMs
    check("rule 9: one kick clip per run of chorus bars, on its bar line (moved by the lead's own drum phase only when the detector is sure of it), on the beat bus at 0.8",
          kickClips.map(\.startSample) == expectedStarts && kickClips.allSatisfy { abs($0.gain - 0.8) < 1e-6 && $0.bus == "beat" } && (!phaseUsed || phaseAllowed),
          String(format: "%d clip(s) at samples %@; bar lines %@ moved %d ms (drum phase confidence %.2f, used from %.1f)", kickClips.count, "\(kickClips.map(\.startSample))",
                 "\(runStarts)", d.leadRelMs, d.leadPhaseConfidence, MashupRenderer.gridPhaseConfidence))

    // One kick at a time: where the programmed kick plays, a record's own kick band makes way.
    var twoKicks = MashupRenderer.Options()
    twoKicks.oneKick = false
    let legacy = try renderPair(barKickLead, switchGuestSong, options: twoKicks)
    func clear(_ s: MashupSection) -> Bool {  // a block the lead plays alone, away from the crossings, the drop and the ending
        let t0 = Double(s.start) * bar, t1 = Double(s.start + s.bars) * bar
        let awayFromTurn = t1 <= S - cross || t0 >= E + cross
        let awayFromDrop = dropRange.map { t1 <= $0.lowerBound - bar || t0 >= $0.upperBound } ?? true
        return s.singer == nil && awayFromTurn && awayFromDrop && t1 <= d.lastWord
    }
    guard let alone = r.plan.sections.first(where: { $0.label.isChorus && clear($0) }), let verse = r.plan.sections.first(where: { !$0.label.isChorus && clear($0) }) else {
        throw Missing("no chorus block and verse block the lead plays alone")
    }
    let a0 = Double(alone.start) * bar, a1 = a0 + Double(alone.bars) * bar
    let kickLow = lowDb(kick, from: a0, to: a1)
    let ownNew = lowDb(x.leadDrums, from: a0, to: a1), ownOld = lowDb(legacy.render.leadDrums, from: a0, to: a1)
    check("rule 9: with the lead's own kick left under the programmed one (the old behaviour) there are two kicks — the one-kick check FAILS (own kick band within 20 dB of the programmed kick)",
          ownOld > kickLow - 20, String(format: "under 120 Hz: the lead's drums %.1f dB, the programmed kick %.1f dB", ownOld, kickLow))
    check("rule 9: one kick at a time — under the programmed kick the lead's own kick band is at least 20 dB below it", ownNew <= kickLow - 20,
          String(format: "under 120 Hz: the lead's drums %.1f dB, the programmed kick %.1f dB", ownNew, kickLow))
    let v0 = Double(verse.start) * bar, v1 = v0 + Double(verse.bars) * bar
    let verseNew = lowDb(x.leadDrums, from: v0, to: v1), verseOld = lowDb(legacy.render.leadDrums, from: v0, to: v1)
    check("rule 9: where no programmed kick plays, the lead's own kick is untouched", abs(verseNew - verseOld) < 0.05 && verseNew > -60,
          String(format: "under 120 Hz in a verse: %.2f dB, and %.2f dB with the rule off", verseNew, verseOld))
    // The guest's record under its own turn: the stretch of the turn where its band is fully up (clear of the
    // crossings), on bars the lead's structure calls chorus (the programmed kick plays) and on bars it does not.
    func insideTurn(_ wanted: (MashupSection) -> Bool) -> (Double, Double)? {
        r.plan.sections.filter { $0.singer != nil && wanted($0) }.map { s -> (Double, Double) in
            (max(Double(s.start) * bar, S + cross), min(Double(s.start + s.bars) * bar, E - cross))
        }.first { $0.1 - $0.0 >= 2 * bar - 1e-6 }
    }
    if let g = insideTurn({ $0.label.isChorus }) {
        let there = lowDb(kick, from: g.0, to: g.1)
        let guestNew = lowDb(x.guestDrums, from: g.0, to: g.1), guestOld = lowDb(legacy.render.guestDrums, from: g.0, to: g.1)
        check("rule 9: the guest's own kick under the programmed one is two kicks as well — the old behaviour FAILS the one-kick check", guestOld > there - 20,
              String(format: "under 120 Hz: the guest's drums %.1f dB, the programmed kick %.1f dB", guestOld, there))
        check("rule 9: in the guest's turn too, its own kick band is at least 20 dB below the programmed kick wherever that plays", guestNew <= there - 20,
              String(format: "under 120 Hz: the guest's drums %.1f dB, the programmed kick %.1f dB", guestNew, there))
    } else {
        check("rule 9: the guest's own kick makes way under the programmed one", false, "this plan has no two chorus bars of the lead under the guest's turn clear of the crossings")
    }
    if let g = insideTurn({ !$0.label.isChorus }) {
        let guestNew = lowDb(x.guestDrums, from: g.0, to: g.1), guestOld = lowDb(legacy.render.guestDrums, from: g.0, to: g.1)
        // (The 30 ms over which the kick band returns at the bar line falls inside this stretch.)
        check("rule 9: where no programmed kick plays under its turn, the guest's own kick is untouched", abs(guestNew - guestOld) < 0.2 && guestNew > -60,
              String(format: "under 120 Hz: %.2f dB, and %.2f dB with the rule off", guestNew, guestOld))
    } else {
        check("rule 9: where no programmed kick plays under its turn, the guest's own kick is untouched", false, "this plan has no such bars")
    }
} catch {
    check("programmed kick", false, "\(error)")
}

// MARK: - 13. The peak moment (rule 21) and the riser

do {
    guard let r = switchRender else { throw Missing("no switch render") }
    let x = r.render, rep = x.report, d = rep.report, bar = r.plan.barSeconds
    guard let p = d.peak, let planned = r.plan.peak, p.callTimes.count == 2 else { throw Missing("the switch plan has no peak moment") }
    barTable("peak", r, bars: Int(p.t / bar) - 2, Int(p.final / bar) + 2)
    let Lc = p.callSeconds
    let D = max(1, min(4, Int(((2 * Lc + 0.2) / bar).rounded(.up))))
    check("rule 21: the drop is sized to the call as rendered (twice the call and a breath, in whole bars, one to four) and ends on the final chorus's downbeat",
          p.bars == D && abs(p.t - (p.final - Double(D) * bar)) < 1e-9 && p.final == planned.final && p.callSource == planned.callSource,
          String(format: "a %.2f s call → %d bar(s), %.2f s to %.2f s (the planner estimated %d)", Lc, p.bars, p.t, p.final, p.plannedBars))
    let mono = AutoRenderMeters.monoMean(x.channels).map { Float($0) }
    // The same render without the riser: there, the stretch of the drop before the first call holds only what the
    // drop leaves of the music.
    let dry = try renderPair(switchLeadSong, switchGuestSong, riser: false)
    let dryMono = AutoRenderMeters.monoMean(dry.render.channels).map { Float($0) }
    let gap0 = p.t + 0.1, gap1 = p.callTimes[0] - 0.02
    let before = rmsDb(dryMono, from: p.t - bar, to: p.t - 0.05), left = rmsDb(dryMono, from: gap0, to: gap1)
    let lowBefore = lowDb(dryMono, from: p.t - bar, to: p.t - 0.05, under: 150), lowLeft = lowDb(dryMono, from: gap0, to: gap1, under: 150)
    let voiceDrop = rmsDb(x.leadVoice, from: p.t + 0.05, to: p.final - 0.01)
    check("rule 21: over the drop the lead's voice is out and the low end is gone (at least 30 dB down under 150 Hz), while the music is thinned to its top end, not silenced",
          gap1 - gap0 > 0.2 && voiceDrop < -100 && lowLeft < lowBefore - 30 && left < before - 6 && left > -70,
          String(format: "before the first call, without the riser: the mix %.1f dB → %.1f dB, under 150 Hz %.1f dB → %.1f dB; lead voice %.0f dB over the drop",
                 before, left, lowBefore, lowLeft, voiceDrop))
    let calls = p.callTimes.map { rmsDb(x.guestVoice, from: $0 + 0.05, to: $0 + Lc - 0.1) }
    let callLoudness = MashupDSP.loudness(Array(x.guestVoice[Int(p.callTimes[0] * fs)..<Int((p.callTimes[0] + Lc) * fs)]))
    check("rule 21: the guest's line is called out twice over the drop, the second call ending just before the downbeat",
          calls.allSatisfy { $0 > -45 } && abs(calls[0] - calls[1]) < 1.0 && p.callTimes[0] >= p.t + 0.05 - 1e-9 && abs(p.callTimes[1] + Lc + 0.05 - p.final) < 1e-6,
          String(format: "calls at %.2f and %.2f s, %.1f and %.1f dB on the guest's tap; the second ends %.0f ms before the downbeat", p.callTimes[0], p.callTimes[1], calls[0], calls[1],
                 (p.final - p.callTimes[1] - Lc) * 1000))
    check("rule 21: the call sits about 2 dB under the lead's chorus voice (within 1 LU of that, as mixed)", abs(callLoudness - (d.targetVoiceLUFS + MashupRenderer.peakCallDb)) < 1.0,
          String(format: "the call as mixed %.2f LUFS against a chorus voice of %.2f LUFS (gain %+.2f dB)", callLoudness, d.targetVoiceLUFS, p.callGainDb))

    // The return. The engine brought every bus back between two samples at the downbeat; the renderer ramps over
    // the 5 ms before it.
    var slam = MashupRenderer.Options()
    slam.rampedSlam = false
    let legacy = try renderPair(switchLeadSong, switchGuestSong, options: slam)
    func dropLane(_ q: Rendered) -> MashupGainLane? { q.render.automation.first { $0.lane.name == "beat drop before the final chorus" }?.lane }
    let stepOld = dropLane(legacy)?.largestStep(sampleRate: fs) ?? 0, stepNew = dropLane(r)?.largestStep(sampleRate: fs) ?? 1
    let at = Int((p.final * fs).rounded())
    let monoOld = AutoRenderMeters.monoMean(legacy.render.channels), monoNew = AutoRenderMeters.monoMean(x.channels)
    let clickOld = MashupRenderChecks.seam(mono: monoOld, atSample: at), clickNew = MashupRenderChecks.seam(mono: monoNew, atSample: at)
    let downbeatOld = rmsDb(monoOld.map { Float($0) }, from: p.final, to: p.final + 0.05), downbeatNew = rmsDb(mono, from: p.final, to: p.final + 0.05)
    info(String(format: "   the return at %.2f s: largest sample step %.4f (%.1f× its surroundings) with the 5 ms ramp, %.4f (%.1f×) brought back between two samples; first 50 ms of the downbeat %.2f dB and %.2f dB",
                p.final, clickNew?.step ?? 0, clickNew?.ratio ?? 0, clickOld?.step ?? 0, clickOld?.ratio ?? 0, downbeatNew, downbeatOld))
    check("rule 21: every bus brought back between two samples is a step in an automated gain — the old return FAILS the no-step check", stepOld > 0.5,
          String(format: "the gain changes by %.2f between two samples", stepOld))
    check("rule 21: brought back over the 5 ms before the downbeat, the gain has no step, and the downbeat itself is whole (within 0.5 dB of the old one)",
          stepNew <= 0.02 && abs(downbeatNew - downbeatOld) < 0.5, String(format: "fastest change %.4f per sample; downbeat %.2f dB against %.2f dB", stepNew, downbeatNew, downbeatOld))

    // The riser into the final chorus.
    guard let riser = riserAudio, let z = d.riser, let finalSection = r.plan.sections.first(where: { $0.label == .final }) else {
        throw Missing("no riser in the render (is MIXR_SFX_DIR set?)")
    }
    let finalStart = Double(finalSection.start) * bar, seconds = Double(riser[0].count) / fs
    let clip = x.placements.first { $0.name == "riser into the final chorus" }
    check("riser: the app's own riser, whole, ends on the first final chorus's downbeat, on the effects bus at 0.125 (−18 dB)",
          abs(z.end - finalStart) <= 1 / fs && abs(z.end - z.start - seconds) < 1e-9 && z.gain == 0.125 && clip?.bus == "fx" && clip?.frames == riser[0].count,
          String(format: "%.2f s of riser from %.2f s to %.2f s; the final chorus starts at %.2f s", seconds, z.start, z.end, finalStart))
    universalChecks("switch, no riser", dry)
    let n = min(x.channels[0].count, dry.render.channels[0].count)
    var diff = [Float](repeating: 0, count: n)
    for i in 0..<n { diff[i] = 0.5 * ((x.channels[0][i] - dry.render.channels[0][i]) + (x.channels[1][i] - dry.render.channels[1][i])) }
    let inside = rmsDb(diff, from: z.start, to: z.end), beforeRiser = rmsDb(diff, from: 0, to: z.start - 0.5), afterRiser = rmsDb(diff, from: z.end + 0.5, to: Double(n) / fs)
    let a = Int((z.start * fs).rounded())
    let wave = MashupDSP.mono(riser)
    var num = 0.0, dd = 0.0, rr = 0.0
    for i in 0..<wave.count where a + i < n {
        num += Double(diff[a + i]) * Double(wave[i])
        dd += Double(diff[a + i]) * Double(diff[a + i])
        rr += Double(wave[i]) * Double(wave[i])
    }
    let similarity = num / ((dd * rr).squareRoot() + 1e-20), heardDb = 20 * log10(abs(num) / (rr + 1e-20) + 1e-12)
    let m1 = rep.master, m0 = dry.render.report.master
    let staged = 20 * log10(z.gain) + m1.headroomGainDb + m1.driveDb  // its gain on the bus, then the master's two gains
    check("riser: against a render without it, the difference is the riser where it was placed at the level its gain and the master's give it (within 1 dB), and next to nothing anywhere else",
          similarity > 0.9 && inside > max(beforeRiser, afterRiser) + 25 && abs(heardDb - staged) < 1.0,
          String(format: "difference %.1f dB inside the riser's four seconds, %.1f dB before, %.1f dB after; correlation with the riser %.3f; heard at %.1f dB of its file level (staged at %.1f dB)",
                 inside, beforeRiser, afterRiser, similarity, heardDb, staged))
    info(String(format: "   riser file peak %.3f → %.3f in the mix bus; mix peak before the master %.3f with it, %.3f without; drive %.2f and %.2f dB; limiter %.2f and %.2f dB; true peak %.2f and %.2f dBTP",
                Double(peak(riser)), Double(peak(riser)) * z.gain, m1.mixPeak, m0.mixPeak, m1.driveDb, m0.driveDb, m1.sustainedReductionDb, m0.sustainedReductionDb, m1.truePeakDb, m0.truePeakDb))
    check("riser: it does not set the mix's peak or lean on the limiter (mix peak and sustained reduction unchanged within 0.1 dB)",
          abs(20 * log10(m1.mixPeak / m0.mixPeak)) < 0.1 && abs(m1.sustainedReductionDb - m0.sustainedReductionDb) < 0.1,
          String(format: "mix peak %+.3f dB, limiter %+.3f dB against the render without it", 20 * log10(m1.mixPeak / m0.mixPeak), m1.sustainedReductionDb - m0.sustainedReductionDb))
} catch {
    check("peak moment and riser", false, "\(error)")
}

// MARK: - 14. The other song underneath a chorus (rules 4 and 18)

do {
    guard let r = ringRender else { throw Missing("no ring render") }
    let x = r.render, d = x.report.report, bar = r.plan.barSeconds
    guard let planned = r.plan.backgroundLayers.first, let l = d.layers.first else { throw Missing("the ring plan has no background layer, or the render dropped it") }
    let t0 = Double(MashupPlanner.introBars + 4 * l.leadBlock) * bar, t1 = t0 + Double(4 * l.blocks) * bar
    barTable("layer", r, bars: Int(t0 / bar) - 1, Int(t1 / bar) + 1)
    let under = 20 * log10(MashupPlanner.backgroundGain)
    check("rule 4: the plan layers the other song under one of the lead's last choruses and the render carries it, set \(f2(-under)) dB under the front voice from its own rendered loudness",
          r.plan.backgroundLayers.count == 1 && d.layers.count == 1 && l.leadBlock == planned.leadBlock && l.guestBlock == planned.guestBlock && l.blocks == planned.blocks
            && abs(l.voiceLUFS + l.gainDb - (d.targetVoiceLUFS + under)) < 0.1,
          String(format: "lead block %d, guest block %d: a voice of %.2f LUFS %+.2f dB against a front voice of %.2f LUFS", l.leadBlock, l.guestBlock, l.voiceLUFS, l.gainDb, d.targetVoiceLUFS))
    let section = r.plan.sections[l.leadBlock]
    check("rule 4: the section is marked as layered, sung by the lead", section.layer != nil && section.singer == nil && section.label.isChorus,
          "\(section.label.rawValue), layer \(section.layer ?? "none"), singer \(section.singer ?? "the lead")")
    // As mixed: the lead in front, the other voice under it.
    let a = Int((t0 + 2 * bar) * fs), b = Int((t1 - bar) * fs)
    let front = MashupDSP.loudness(Array(x.leadVoice[a..<b])), behind = MashupDSP.loudness(Array(x.guestVoice[a..<b]))
    check("rules 4 and 18: as mixed, the lead stays in front and the other voice sits 8 dB under it (within 2 LU)", abs(behind - front - under) < 2,
          String(format: "lead %.2f LUFS, the voice under it %.2f LUFS (%.2f LU apart)", front, behind, front - behind))
    // It swells in over two bars and out over one.
    let edge = x.automation.first { $0.target == "background layer 1 vocals" && $0.lane.name.hasPrefix("background voice") }?.lane
    let clip = x.placements.first { $0.name == "background layer 1 vocals" }
    let rise = rmsDb(x.guestVoice, from: t0, to: t0 + 0.25 * bar), full = rmsDb(x.guestVoice, from: t0 + 2 * bar, to: t1 - bar)
    if let edge, let clip, edge.keys.count == 4 {
        let end = Double(clip.startSample + clip.frames) / fs
        let shape = abs(edge.keys[0].time - t0) < 0.001 && abs(edge.keys[1].time - (t0 + 2 * bar)) < 0.001 && abs(edge.keys[2].time - (end - bar)) < 0.001 && abs(edge.keys[3].time - end) < 0.001
        check("rule 4: the layered voice swells in over two bars and out over one, with no step", shape && abs(end - t1) < 0.01 && edge.largestStep(sampleRate: fs) < 0.001 && rise < full - 15,
              String(format: "up %.2f–%.2f s, down %.2f–%.2f s; the tap is %.1f dB in its first quarter bar and %.1f dB once it is up", edge.keys[0].time, edge.keys[1].time, edge.keys[2].time,
                     edge.keys[3].time, rise, full))
    } else {
        check("rule 4: the layered voice swells in and out", false, "lane or clip not found")
    }
} catch {
    check("background layer", false, "\(error)")
}

// MARK: - 15. Where the intro meets the body (three entrances; the prototype's is the default)

do {
    // The default is the prototype's entrance, kept so the renders approved by ear do not change: the intro's loops
    // fade out over their last 12–20 ms and the body fades in over its first 30 ms, meeting on the first downbeat.
    // The two alternatives are rule 26's microfade and rule 27's overlap, at that downbeat. All three are measured
    // here on the same pair; which one ships is the owner's call, by ear.
    guard let r = ringRender else { throw Missing("no ring render") }
    let leadSong = MashupRenderFixtures.lead("synth-lead-ring", tail: "o")
    func rendered(_ entrance: MashupRenderer.Options.Entrance) throws -> Rendered {
        var options = MashupRenderer.Options()
        options.entrance = entrance
        return try renderPair(leadSong, guestSong, options: options)
    }
    let m = try rendered(.microfade), o = try rendered(.overlapped)
    print(m.glitches.text)
    print(o.glitches.text)
    let bar = r.plan.barSeconds
    let bodyStart = Int((Double(MashupPlanner.introBars) * bar * fs).rounded(.toNearestOrEven))
    let bodyFrames = Int(4 * Double(r.plan.blockCount) * bar * fs)
    let t0 = Double(bodyStart) / fs
    let k = Int(MashupRenderer.clipFadeSeconds * fs)
    struct Entrance {
        var intro: MashupClipPlacement, body: MashupClipPlacement
        var fall: MashupGainLane, rise: MashupGainLane
        var overlap: Int { intro.startSample + intro.frames - body.startSample }
        var fallMs: Double { (fall.keys[1].time - fall.keys[0].time) * 1000 }
        var riseMs: Double { (rise.keys[1].time - rise.keys[0].time) * 1000 }
    }
    func entrance(_ x: Rendered) -> Entrance? {
        guard let a = x.render.placements.first(where: { $0.name == "intro drums" }), let b = x.render.placements.first(where: { $0.name == "lead body drums" }),
              let fall = x.render.automation.last(where: { $0.target == "intro drums" && $0.lane.name == "fade out" })?.lane,
              let rise = x.render.automation.first(where: { $0.target == "lead body drums" && $0.lane.name == "fade in" })?.lane,
              fall.keys.count == 2, rise.keys.count == 2 else { return nil }
        return Entrance(intro: a, body: b, fall: fall, rise: rise)
    }
    guard let old = entrance(r), let micro = entrance(m), let new = entrance(o) else { throw Missing("the intro's or the body's drum clip or fade is missing") }
    check("entrance: as the prototype places it (the default), the intro ends where the body begins, on the first downbeat, a 12 ms fade-out against a 30 ms fade-in with nothing overlapping",
          old.overlap == 0 && old.body.startSample == bodyStart && abs(old.fallMs - 12) < 0.1 && abs(old.riseMs - 30) < 0.1,
          String(format: "%d samples of overlap; the drums' loop fades out over %.1f ms, the body fades in over %.1f ms", old.overlap, old.fallMs, old.riseMs))
    check("entrance, microfade: the same hard cut on the downbeat with 5 ms on each side, as at the loop seam",
          micro.overlap == 0 && micro.body.startSample == bodyStart && micro.body.frames == bodyFrames && abs(micro.fallMs - 5) < 0.1 && abs(micro.riseMs - 5) < 0.1,
          String(format: "%d samples of overlap; out over %.1f ms, in over %.1f ms", micro.overlap, micro.fallMs, micro.riseMs))
    var power = 1.0
    if new.overlap > 0 {
        power = 0
        for s in new.body.startSample..<(new.body.startSample + new.overlap) {
            let a = new.fall.value(atSample: s, sampleRate: fs), b = new.rise.value(atSample: s, sampleRate: fs)
            power = max(power, abs(a * a + b * b - 1))
        }
    }
    check("entrance, overlapped: the body arrives 30 ms early on its own lead-in, across the intro's last 30 ms (real temporal overlap), and the two fades keep power constant",
          new.overlap == k && new.body.startSample == bodyStart - k && new.body.frames == bodyFrames + k && power < 0.01,
          "\(new.overlap) samples of overlap ending on the downbeat; sin² + cos² off by at most \(f3(power))")
    universalChecks("microfaded entrance", m)
    universalChecks("overlapped entrance", o)

    // On the rendered mix: the join measure, taken at the first downbeat.
    let limit = MashupRenderChecks.Limits.maxJoinNotchDb
    let dipOld = r.glitches.entranceNotchDb ?? 0, dipMicro = m.glitches.entranceNotchDb ?? 99, dipNew = o.glitches.entranceNotchDb ?? 99
    check("entrance: two fades meeting on the first downbeat leave a dip a join is not allowed — the prototype's entrance FAILS the join measure there",
          dipOld > limit, String(format: "deepest 4 ms dip %.1f dB below its sides (a join's limit is %.0f dB)", dipOld, limit))
    // A hard cut with 5 ms on each side is not an overlap: a 4 ms block across the cut sits inside both fades, so
    // this measure still reads over a join's limit. Shallower than the prototype's, not gone.
    check("entrance, microfade: the dip is at least 6 dB shallower than the prototype's (it still reads over a join's limit on this pair)", dipOld - dipMicro >= 6,
          String(format: "%.1f dB against %.1f dB (a join's limit is %.0f dB)", dipMicro, dipOld, limit))
    // The overlap is only as full as what the record has before its first bar. This record has next to nothing there,
    // so the loops' 30 ms fade still shows before the downbeat: shallower than the prototype's, not gone.
    let before = rmsDb(o.render.leadDrums, from: t0 - 0.03, to: t0), after = rmsDb(o.render.leadDrums, from: t0, to: t0 + 0.03)
    check("entrance, overlapped: the dip is at least 6 dB shallower than the prototype's, and it lies before the downbeat", dipOld - dipNew >= 6,
          String(format: "%.1f dB against %.1f dB; the lead's drums in the 30 ms of lead-in %.0f dB, in the 30 ms after the downbeat %.0f dB", dipNew, dipOld, before, after))
    for (label, x) in [("two fades meeting (default)", r), ("microfade", m), ("overlapped", o)] {
        let mono = AutoRenderMeters.monoMean(x.render.channels).map { Float($0) }
        let a = Int((t0 - 0.04) * fs)
        let e = AutoRenderMeters.blockDB(Array(mono[a..<(a + Int(0.08 * fs))]), block: 176)
        info("   \(label), 4 ms levels from 40 ms before the downbeat to 40 ms after: " + e.map { String(format: "%.0f", $0) }.joined(separator: " ") + " dB")
    }

    // The downbeat itself, on the lead's drums (their tap carries the body only): its first 20 ms against the same
    // 20 ms of the next bar's downbeat.
    func downbeat(_ x: Rendered) -> (first: Double, next: Double) {
        (rmsDb(x.render.leadDrums, from: t0, to: t0 + 0.02), rmsDb(x.render.leadDrums, from: t0 + bar, to: t0 + bar + 0.02))
    }
    let hitOld = downbeat(r), hitMicro = downbeat(m), hitNew = downbeat(o)
    check("entrance: a body that fades in over its first 30 ms loses the attack of its first downbeat — the prototype's entrance FAILS a whole downbeat (3 dB or more under the next bar's)",
          hitOld.first < hitOld.next - 3, String(format: "the drums' first 20 ms: %.1f dB on the first downbeat, %.1f dB on the next bar's", hitOld.first, hitOld.next))
    check("entrance, microfade: the first downbeat is whole (within 3 dB of the next bar's)", abs(hitMicro.first - hitMicro.next) < 3,
          String(format: "%.1f dB on the first downbeat, %.1f dB on the next bar's", hitMicro.first, hitMicro.next))
    check("entrance, overlapped: the first downbeat is whole (within 3 dB of the next bar's)", abs(hitNew.first - hitNew.next) < 3,
          String(format: "%.1f dB on the first downbeat, %.1f dB on the next bar's", hitNew.first, hitNew.next))

    // Nothing else moves: once the prototype's fade-in would be over, the taps are the default render's samples.
    func sameFrom(_ a: [Float], _ b: [Float], _ from: Int) -> Bool {
        let n = min(a.count, b.count)
        guard n > from else { return false }
        for i in from..<n where a[i].bitPattern != b[i].bitPattern { return false }
        return true
    }
    func sameElsewhere(_ x: Rendered) -> Bool {
        sameFrom(r.render.leadDrums, x.render.leadDrums, bodyStart + k) && sameFrom(r.render.leadVoice, x.render.leadVoice, bodyStart + k)
            && sameFrom(r.render.guestVoice, x.render.guestVoice, 0)
            && zip(r.render.report.report.turns, x.render.report.report.turns).allSatisfy { $0.handoffIn == $1.handoffIn && $0.handoffOut == $1.handoffOut && $0.gainDb == $1.gainDb }
    }
    check("entrance, microfade and overlapped: from 30 ms after the downbeat on, the lead's drums and both voices are the default render's samples, and the handoffs and voice gains are unchanged",
          sameElsewhere(m) && sameElsewhere(o),
          "mix lengths \(r.render.channels[0].count), \(m.render.channels[0].count) and \(o.render.channels[0].count) samples")
} catch {
    check("entrance", false, "\(error)")
}

// MARK: - 16. Stems read from files a stretch at a time, and no diagnostic taps: the same mix

do {
    // A phone cannot hold a record's four stems as arrays, the buses, the taps and the master at once. The renderer
    // asks its source for each stretch when it needs it (here: 32-bit float WAV files, mapped and read a range at a
    // time, into buffers the system takes back at once), and a render that only wants the mix drops the taps. Neither
    // may change a sample of the mix.
    guard let r = ringRender else { throw Missing("no ring render") }
    let leadSong = MashupRenderFixtures.lead("synth-lead-ring", tail: "o")
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mixr-mashup-stream-\(getpid())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func fileSource(_ song: SynthSong, shift: Int = 0) throws -> MashupStemSource {
        var readers: [MashupStem: MashupWAV.Reader] = [:]
        for stem in MashupStem.allCases {
            let url = folder.appendingPathComponent("\(song.analysis.id)-\(stem.rawValue).wav")
            try MashupWAV.writeFloat(song.stems[stem], sampleRate: fs, to: url)
            readers[stem] = try MashupWAV.Reader(url)
        }
        let files = readers
        func moved(_ range: Range<Int>) -> Range<Int> { (range.lowerBound + shift)..<(range.upperBound + shift) }
        return MashupStemSource(frames: { files[$0]!.frames },
                                read: { stem, range in MashupDSP.stereo(try files[stem]!.read(moved(range))) },
                                readBuffers: { stem, range in files[stem]!.readBuffers(moved(range)) })
    }
    func render(_ leadSource: MashupStemSource, _ guestSource: MashupStemSource, taps: Bool) throws -> MashupRender {
        var options = MashupRenderer.Options()
        options.keepTaps = taps
        let input = MashupRenderInput(plan: r.plan, lead: leadSong.analysis, guest: guestSong.analysis, leadSource: leadSource, guestSource: guestSource, riser: riserAudio)
        return try MashupRenderer.render(input, options: options)
    }
    let files = (lead: try fileSource(leadSong), guest: try fileSource(guestSong))
    let streamed = try render(files.lead, files.guest, taps: true)
    let tapless = try render(files.lead, files.guest, taps: false)
    // The same files, read through the array path only (a source with no buffers to give).
    var arraysOnly = files
    arraysOnly.lead.readBuffers = nil; arraysOnly.guest.readBuffers = nil
    let viaArrays = try render(arraysOnly.lead, arraysOnly.guest, taps: false)
    check("streaming: stems read from files a stretch at a time give the in-memory render's mix, sample for sample",
          bitIdentical(streamed.channels, r.render.channels), "\(streamed.channels[0].count) frames, \(r.render.channels[0].count) in memory")
    check("streaming: the voice taps and the lead's drums are the in-memory render's samples too",
          streamed.leadVoice == r.render.leadVoice && streamed.guestVoice == r.render.guestVoice && streamed.leadDrums == r.render.leadDrums)
    check("streaming: a source that has no buffers (arrays only) gives the same mix", bitIdentical(viaArrays.channels, r.render.channels))
    check("no taps: the mix is the same samples as with them, and the report, the automation and the placements are unchanged",
          bitIdentical(tapless.channels, r.render.channels) && tapless.report.lufs == r.render.report.lufs
            && tapless.report.master.truePeakDb == r.render.report.master.truePeakDb
            && tapless.automation.count == r.render.automation.count && tapless.placements == r.render.placements)
    check("no taps: no tap is kept (the two voices, the drums and the kick are empty)",
          tapless.leadVoice.isEmpty && tapless.guestVoice.isEmpty && tapless.leadDrums.isEmpty && tapless.guestDrums.isEmpty && tapless.programmedKick.isEmpty)
    // The comparison can tell: a source one frame off (what a misplaced range would feed) is not the same mix.
    let off = try render(try fileSource(leadSong, shift: 1), files.guest, taps: false)
    check("streaming: the comparison has teeth — a lead source read one frame late does NOT give the same mix",
          !bitIdentical(off.channels, r.render.channels))
} catch {
    check("streaming", false, "\(error)")
}

// MARK: - 17. The intro's loop carries no long silence

do {
    // A separated drum stem is truly empty where the kit rests. Here the kit rests for 1.1 s inside the second bar of
    // the window the prototype picks: 55 % of the bar, under its 60 % limit. The intro's first bars are drums alone, so
    // that rest is dead air there. The bass and the pad play through it: the record itself never goes silent.
    var song = MashupRenderFixtures.lead("synth-lead-rest", tail: "o")
    let whole = MashupStemSource(song.stems)
    let untouched = song.analysis
    guard let first = MashupRenderer.introWindow(untouched, whole, per: 1) else { throw Missing("no steady window") }
    let restBar = first + 1
    let bar = song.analysis.barSeconds
    let from = Int((song.analysis.bars[first + 1].t + 0.4) * fs), to = from + Int(1.1 * fs), ramp = Int(0.005 * fs)
    for c in 0..<2 {
        for i in from..<to {
            let edge = min(i - from, to - 1 - i)
            song.stems.drums[c][i] *= edge >= ramp ? 0 : Float(0.5 + 0.5 * cos(Double.pi * Double(edge) / Double(ramp)))
        }
    }
    // The bar's drum level is measured again on what it now holds.
    let a = Int(song.analysis.bars[first + 1].t * fs), b = a + Int(bar * fs)
    let mono = MashupDSP.mono(song.stems.drums)
    song.analysis.bars[first + 1].rms.drums = (mono[a..<b].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(b - a)).squareRoot()

    let rested = MashupStemSource(song.stems)
    let oldPick = MashupRenderer.introWindow(song.analysis, rested, per: 1, withoutGaps: false)
    let newPick = MashupRenderer.introWindow(song.analysis, rested, per: 1)
    // The rested bar is quieter, so the steady windows themselves move: the prototype's pick need not be `first` any
    // more, but its eight bars still hold the rest.
    check("intro loop: the prototype's pick keeps a window with the rest in it; the stricter pick starts after it, still on a bar of the steady windows",
          (oldPick.map { ($0..<($0 + 8)).contains(restBar) } ?? false) && (newPick ?? -1) > restBar
            && MashupRenderer.instrumentalWindows(song.analysis, per: 1, bars: 8).contains(newPick ?? -1),
          "rest in bar \(restBar); picks: bars \(oldPick ?? -1) and \(newPick ?? -1)")
    check("intro loop: a song with no rest keeps the prototype's pick",
          MashupRenderer.introWindow(untouched, whole, per: 1, withoutGaps: false) == first, "bar \(first)")

    var old = MashupRenderer.Options()
    old.introLoopWithoutGaps = false
    let before = try renderPair(song, guestSong, options: old), after = try renderPair(song, guestSong)
    let gap = before.gate.check(.silentGap)
    check("intro loop: the prototype's pick (the old behaviour) FAILS the real gate on a silent gap inside the intro",
          gap?.passed == false && (gap?.atSeconds ?? 1e9) < Double(MashupPlanner.introBars) * before.plan.barSeconds, gap?.detail ?? "not measured")
    universalChecks("intro loop without gaps", after)
    // Past the intro the arrangement is the same: every other clip sits where it did.
    check("intro loop: only the loop changes (the same plan and the same placement of every clip)",
          before.plan.blockCount == after.plan.blockCount && before.render.placements == after.render.placements)
} catch {
    check("intro loop", false, "\(error)")
}

// MARK: - 18. The render says which part it is on, and a cancelled render stops at the next part

do {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [MashupRenderer.Phase] = []
        func add(_ p: MashupRenderer.Phase) { lock.lock(); list.append(p); lock.unlock() }
        var phases: [MashupRenderer.Phase] { lock.lock(); defer { lock.unlock() }; return list }
    }
    let leadSong = MashupRenderFixtures.lead("synth-lead-ring", tail: "o")
    let plain = try renderPair(leadSong, guestSong)

    let seen = Seen()
    var telling = MashupRenderer.Options()
    telling.onPhase = { seen.add($0) }
    let told = try renderPair(leadSong, guestSong, options: telling)
    check("render parts: tempo and key, weaving, intro and ending, loudness are reported once each, in that order",
          seen.phases == [.tempoAndKey, .weaving, .introAndEnding, .loudness], "\(seen.phases)")
    check("render parts: reporting them does not change the mix (bit-identical)", bitIdentical(plain.render.channels, told.render.channels))

    // Cancelled as the first part begins: the render must stop when the second part would begin, not run to its end.
    let after = Seen()
    var stopping = MashupRenderer.Options()
    stopping.onPhase = { phase in
        after.add(phase)
        if phase == .tempoAndKey { withUnsafeCurrentTask { $0?.cancel() } }
    }
    final class Outcome: @unchecked Sendable { var cancelled = false; var other = "" }
    let outcome = Outcome()
    let done = DispatchSemaphore(value: 0)
    let options = stopping
    Task.detached {
        do { _ = try renderPair(leadSong, guestSong, options: options); outcome.other = "the render finished" }
        catch is CancellationError { outcome.cancelled = true }
        catch { outcome.other = "\(error)" }
        done.signal()
    }
    done.wait()
    check("render parts: a render cancelled during its first part throws CancellationError", outcome.cancelled, outcome.other)
    check("render parts: it stopped before the second part began", after.phases == [.tempoAndKey], "\(after.phases)")
} catch {
    check("render parts", false, "\(error)")
}

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
