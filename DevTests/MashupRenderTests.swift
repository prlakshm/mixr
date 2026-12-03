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

struct Rendered {
    var plan: MashupPlan
    var render: MashupRender
    var seconds: Double
    var gate: AutoRenderQualityGate.Report
    var glitches: MashupRenderChecks.Result
    var duration: Double { Double(render.channels[0].count) / fs }
}

/// Plans a pair with the real planner (the lead is named, as an ear note would) and renders it.
func renderPair(_ lead: SynthSong, _ guest: SynthSong, options: MashupRenderer.Options = MashupRenderer.Options()) throws -> Rendered {
    let plan = try MashupPlanner.plan(lead.analysis, guest.analysis, options: .init(leadOverride: lead.analysis.id))
    let input = MashupRenderInput(plan: plan, lead: lead.analysis, guest: guest.analysis, leadStems: lead.stems, guestStems: guest.stems)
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

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
