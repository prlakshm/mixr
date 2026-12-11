import Foundation

// Standalone rendered-PCM harness for the mashup engine runner (Mixr/Models/MashupEngineRunner.swift) — NOT part of
// the app target. Run from the repo root with:
//
//   Scripts/run_auto_remix_tests.sh runner
//
// Songs are synthetic, deterministic and copyright-free (DevTests/MashupRenderFixtures.swift). The stem separator and the
// beat tracker are injected (they write the fixture's stems and give its bar grid); the analyzer is injected too (the
// fixture's own analysis); the planner, the renderer, the stretcher and the quality gate are the real ones, so every
// pass and failure below is read off rendered PCM (and, where a failure is forced, off the gate's report on it).
//
//   pass path        renders, writes a 24-bit WAV that equals the renderer's own output, and the file passes the gate
//   safer-plan ladder  four steps in a fixed order, each re-rendered and re-gated; the plan records the step used
//   stage errors     typed by stage and song
//   cancellation     stops between stages and inside a stage that polls; the async entry point cancels
//   cache            a second run does not call separation, the beat tracker or the analyzer; changed inputs recompute
//   caller's inputs  given stems and bar grids are used where they are
//   privacy          word text is not in anything written to the work directory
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

typealias Step = AutoRenderQualityGate.SaferPlanStep

/// Counts calls from stages that may run on any thread.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var log: [String] = []
    func bump(_ key: String, note: String? = nil) { lock.lock(); counts[key, default: 0] += 1; if let note { log.append(note) }; lock.unlock() }
    subscript(_ key: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[key, default: 0] }
    var notes: [String] { lock.lock(); defer { lock.unlock() }; return log }
}

final class Bag<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ x: T) { lock.lock(); items.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

/// MIXR_RUNNER_SECTIONS=pass,cache runs only those sections (a developer aid; the default runs all).
let wantedSections = ProcessInfo.processInfo.environment["MIXR_RUNNER_SECTIONS"].map { Set($0.split(separator: ",").map(String.init)) }
func want(_ section: String) -> Bool { wantedSections?.contains(section) ?? true }

let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mixr-runner-tests-\(getpid())")
try? FileManager.default.removeItem(at: root)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
// The folder holds full-length WAVs (up to gigabytes): it goes when the process ends, however it ends (a failed `try` at the
// top level and `exit` skip the `defer`, `atexit` does not).
let rootPath = root.path
atexit { try? FileManager.default.removeItem(atPath: rootPath) }

// MARK: - Fixtures

let leadSong = MashupRenderFixtures.lead("synth-lead-ring", tail: "o")
let guestSong = MashupRenderFixtures.guest()
let songs = [leadSong.analysis.id: leadSong, guestSong.analysis.id: guestSong]

/// A stand-in for an audio file: the injected stages never decode it, the runner only needs it to exist.
func audioFile(_ name: String, extra: Int = 0) throws -> URL {
    // Written once per name and length (a different length lives in its own folder, under the same file name): the cache
    // fingerprint reads the file's size and modification time.
    let folder = extra == 0 ? root : root.appendingPathComponent("alt\(extra)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("\(name).wav")
    if !FileManager.default.fileExists(atPath: url.path) { try MashupWAV.writeFloat([[Float](repeating: 0, count: 100 + extra)], sampleRate: 44_100, to: url) }
    return url
}

func runnerSong(_ song: SynthSong, extra: Int = 0, title: String? = nil, words: [MashupWord]? = nil) throws -> MashupRunnerSong {
    MashupRunnerSong(audioFile: try audioFile(song.analysis.id, extra: extra), key: song.analysis.id, title: title, artist: nil, words: words)
}

/// Stages that write the fixture's stems, hand back its bar grid and its analysis, and count every call.
func fixtureStages(_ c: Counter) -> MashupEngineStages {
    var stages = MashupEngineStages.core
    stages.separate = { audio, directory, progress, isCancelled in
        let id = audio.deletingPathExtension().lastPathComponent
        c.bump("separate", note: "separate \(id)")
        let song = songs[id]!
        progress(0.5)
        for stem in MashupStem.allCases {
            try MashupWAV.writeFloat(song.stems[stem], sampleRate: 44_100, to: directory.appendingPathComponent("\(stem.rawValue).wav"))
        }
        progress(1)
    }
    stages.barStarts = { audio, _ in
        c.bump("barStarts")
        return songs[audio.deletingPathExtension().lastPathComponent]!.analysis.bars.map(\.t)
    }
    stages.analyze = { input in c.bump("analyze", note: "analyze \(input.id)"); return songs[input.id]!.analysis }
    return stages
}

func request(_ name: String, options: MashupRunnerOptions = MashupRunnerOptions(), work: URL? = nil, first: MashupRunnerSong? = nil, second: MashupRunnerSong? = nil) throws -> MashupRunnerRequest {
    MashupRunnerRequest(first: try first ?? runnerSong(leadSong), second: try second ?? runnerSong(guestSong),
                        workDirectory: work ?? root.appendingPathComponent("\(name)-work"), outputDirectory: root.appendingPathComponent("\(name)-out"), options: options)
}

let riser: [[Float]]? = {
    guard let dir = ProcessInfo.processInfo.environment["MIXR_SFX_DIR"], let audio = try? MashupWAV.read(URL(fileURLWithPath: dir).appendingPathComponent("riser.wav")) else { return nil }
    return audio.channels
}()
var baseOptions: MashupRunnerOptions {
    var o = MashupRunnerOptions()
    o.riser = riser
    return o
}

/// What the renderer gives for the fixture pair, quantised the way the 24-bit file is.
func directRender(_ options: MashupRenderer.Options = MashupRenderer.Options()) throws -> (render: MashupRender, quantised: [[Float]]) {
    var planOptions = MashupPlanner.Options()
    planOptions.firstPickedLeads = true
    let plan = try MashupPlanner.plan(leadSong.analysis, guestSong.analysis, options: planOptions)
    let input = MashupRenderInput(plan: plan, lead: leadSong.analysis, guest: guestSong.analysis, leadStems: leadSong.stems, guestStems: guestSong.stems, riser: riser)
    let render = try MashupRenderer.render(input, options: options)
    return (render, render.channels.map { $0.map { Float((Double($0) * 8_388_608).rounded().clamped(to: -8_388_608...8_388_607)) / 8_388_608 } })
}
extension Double { func clamped(to r: ClosedRange<Double>) -> Double { min(max(self, r.lowerBound), r.upperBound) } }

func planJSON(_ p: MashupPlan) -> Data { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return (try? e.encode(p)) ?? Data() }
/// The largest numeric difference between two JSON values (infinity where the structure or a non-number differs).
func jsonDistance(_ a: Any, _ b: Any) -> Double {
    if let x = a as? [String: Any], let y = b as? [String: Any] {
        guard Set(x.keys) == Set(y.keys) else { return .infinity }
        return x.keys.map { jsonDistance(x[$0]!, y[$0]!) }.max() ?? 0
    }
    if let x = a as? [Any], let y = b as? [Any] {
        guard x.count == y.count else { return .infinity }
        return zip(x, y).map { jsonDistance($0, $1) }.max() ?? 0
    }
    if let x = a as? NSNumber, let y = b as? NSNumber { return abs(x.doubleValue - y.doubleValue) }
    return (a as? NSObject) == (b as? NSObject) ? 0 : .infinity
}
func planDistance(_ a: MashupPlan, _ b: MashupPlan) -> Double {
    jsonDistance((try? JSONSerialization.jsonObject(with: planJSON(a))) ?? 0, (try? JSONSerialization.jsonObject(with: planJSON(b))) ?? 1)
}

/// Equal sample for sample (−0 and +0 are the same sample: a 24-bit file has no negative zero).
func bitIdentical(_ a: [[Float]], _ b: [[Float]]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { x, y in x.count == y.count && zip(x, y).allSatisfy { $0 == $1 } }
}
func peak(_ channels: [[Float]]) -> Float { channels.reduce(0) { m, ch in max(m, ch.reduce(0) { max($0, abs($1)) }) } }

/// The real gate's report with one more blocking check that fails, for each given id.
func forcedFailure(_ render: MashupRender, _ ids: [AutoRenderQualityGate.CheckID]) -> (gate: AutoRenderQualityGate.Report, glitches: MashupRenderChecks.Result) {
    var gate = AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(render))
    for id in ids { gate.checks.append(.init(id: id, measured: 1, limit: 0, passed: false, blocking: true, detail: "forced failure for the runner test")) }
    return (gate, MashupRenderChecks.evaluate(render))
}

// MARK: - 1. The pass path

print("\n== pass path")
var directCache: (render: MashupRender, quantised: [[Float]])? = nil
/// The renderer's own output for the pair, rendered on first use.
var direct: (render: MashupRender, quantised: [[Float]]) {
    if directCache == nil { directCache = try! directRender() }
    return directCache!
}
if want("pass") {
    info("direct render: \(direct.render.channels[0].count) frames, \(String(format: "%.1f", direct.render.report.duration)) s, lead \(direct.render.report.lead)")
    let c = Counter()
    let progress = Bag<MashupRunnerProgress>()
    let result = try MashupEngineRunner.runBlocking(try request("pass", options: baseOptions), stages: fixtureStages(c), progress: { progress.add($0) })
    check("pass: outcome passed after one attempt, with the gate's own report attached", result.outcome == .passed && result.attempts.count == 1 && result.finalGate.passed && result.attempts[0].glitches.passed,
          "\(result.outcome.rawValue), \(result.attempts.count) attempt(s)")
    print(result.finalGate.text)
    check("pass: the first-picked song leads and the plan is the planner's for this pair",
          result.plan.settings.lead == leadSong.analysis.id && result.plan.settings.guest == guestSong.analysis.id && result.renderReport.lead == leadSong.analysis.id)
    let file = try MashupWAV.read(result.mixURL)
    check("pass: the mix is a 24-bit stereo 44.1 kHz WAV the length of the render", file.channels.count == 2 && file.sampleRate == 44_100 && file.channels[0].count == direct.render.channels[0].count,
          "\(file.channels.count) ch, \(Int(file.sampleRate)) Hz, \(file.channels[0].count) frames")
    do {
        var worst: Float = 0
        for c in 0..<2 { for i in 0..<min(file.channels[c].count, direct.quantised[c].count) { worst = max(worst, abs(file.channels[c][i] - direct.quantised[c][i])) } }
        info(String(format: "largest sample difference between the written file and the direct render: %.3g (one 24-bit step is %.3g)", worst, 1.0 / 8_388_608))
    }
    check("pass: live/export parity — the file holds exactly the renderer's own samples, quantised to 24 bits", bitIdentical(file.channels, direct.quantised))
    let p = peak(file.channels)
    check("pass: the written PCM does not clip and is not silent", p < 1 && p > 0.05, String(format: "peak %.3f", p))
    var onFile = AutoRenderQualityGate.Input(channels: file.channels, sampleRate: file.sampleRate)
    onFile.barSeconds = result.renderReport.bar
    let fileGate = AutoRenderQualityGate.evaluate(onFile)
    check("pass: the gate on the written file (no voice taps) passes true peak, clicks, loudness jumps and holes",
          fileGate.checks.filter { [.samplePeak, .truePeak, .loudnessJump, .clicks, .backingHoles, .silentGap].contains($0.id) }.allSatisfy(\.passed), fileGate.text)
    check("pass: every stage ran once per song and was timed", c["separate"] == 2 && c["barStarts"] == 2 && c["analyze"] == 2
          && Set(result.timings.map(\.stage)) == Set(MashupRunnerStage.allCases) && result.timings.allSatisfy { $0.seconds >= 0 } && result.peakFootprintBytes > 0,
          "separate \(c["separate"]), bars \(c["barStarts"]), analyze \(c["analyze"]), peak \(result.peakFootprintBytes / 1_048_576) MB")
    check("pass: songs are prepared one after the other (separate and analyze of the first before the second)", c.notes == ["separate synth-lead-ring", "analyze synth-lead-ring", "separate synth-guest", "analyze synth-guest"], c.notes.joined(separator: ", "))
    let events = progress.all
    let sep = events.filter { $0.stage == .separate && $0.song == 0 }.map(\.fraction)
    check("pass: progress reports each stage, ending at 1, with the separator's fractions passed through",
          sep.first == 0 && sep.contains(0.5) && sep.last == 1 && Set(events.map(\.stage)) == Set(MashupRunnerStage.allCases) && events.allSatisfy { (0...1).contains($0.fraction) })

    // The control: the gate can fail. The same render scaled up so it clips fails the real gate and asks for less gain.
    var clipped = direct.render
    clipped.channels = clipped.channels.map { $0.map { $0 * 4 } }
    let loud = AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(clipped))
    check("control: a clipped copy of the same render fails the real gate and asks to reduce gain", !loud.passed && loud.saferPlan.contains(.reduceGain), loud.saferPlan.map(\.rawValue).joined(separator: ", "))
}

// MARK: - 2. The safer-plan ladder

// Two pairs. The first is layered: its default plan has two guest turns (chorus over chorus at the edges) and a background voice
// under the last chorus, and its default render passes the real gate, so the failures used on it are forced on the real gate's
// report (a structured check, as the gate reports it) or made in the rendered PCM (a second of silence inside a turn). The second
// ("real failure") is a switched pair whose own default render FAILS the real gate on silentGap, and passes after step 2.
// Step 1 now has a real failure too (\"real failure (step 1)\": a guest record mastered far under the lead's). What this suite still does
// not show: a synthetic pair whose own default render fails the real gate AND whose steps 1 and 2 plans also fail (needed to reach
// step 3), or whose steps 1-3 fail (step 4); those two steps are shown on plans and PCM quality, and turned into a pass only on forced
// failures; see the commit message for the measurements behind that.
print("\n== safer-plan ladder")
let ladderLead = MashupRenderFixtures.lead("pl1", tail: "o")
let ladderGuest = MashupRenderFixtures.make(SynthSongSpec(id: "pg1", bpm: 112, pattern: "ivvccccvvccccvvcc", root: 146.83, pitchClass: 2, timbre: 5, seed: 23,
                                                         harmonics: [1, 0.2, 0.4, 0.1]))
func ladderStages(_ c: Counter = Counter(), lead: SynthSong = ladderLead, guest: SynthSong = ladderGuest) -> MashupEngineStages {
    let map = [lead.analysis.id: lead, guest.analysis.id: guest]
    var stages = MashupEngineStages.core
    stages.separate = { audio, directory, _, _ in
        let song = map[audio.deletingPathExtension().lastPathComponent]!
        for stem in MashupStem.allCases { try MashupWAV.writeFloat(song.stems[stem], sampleRate: 44_100, to: directory.appendingPathComponent("\(stem.rawValue).wav")) }
    }
    stages.barStarts = { audio, _ in map[audio.deletingPathExtension().lastPathComponent]!.analysis.bars.map(\.t) }
    stages.analyze = { map[$0.id]!.analysis }
    let render = stages.render
    stages.render = { c.bump("render"); return try render($0, $1) }
    return stages
}
func ladderPlan(_ safer: MashupSaferOptions = MashupSaferOptions()) throws -> MashupPlan {
    var o = MashupPlanner.Options()
    o.firstPickedLeads = true
    o.safer = safer
    return try MashupPlanner.plan(ladderLead.analysis, ladderGuest.analysis, options: o)
}
func ladderRender(_ plan: MashupPlan) throws -> (render: MashupRender, gate: AutoRenderQualityGate.Report) {
    let input = MashupRenderInput(plan: plan, lead: ladderLead.analysis, guest: ladderGuest.analysis, leadStems: ladderLead.stems, guestStems: ladderGuest.stems, riser: riser)
    var o = MashupRenderer.Options()
    o.keepTaps = true
    let r = try MashupRenderer.render(input, options: o)
    return (r, AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r)))
}
/// One option by itself on a pair whose default render fails the real gate: the plan with only that option set, rendered and gated
/// as the runner does. This shows the option answers the failure. It does not show the ladder reaching it: on these pairs an
/// earlier step already passes, and the order of the steps is covered by the injected failures below.
func optionAlone(_ result: MashupRunnerResult, lead: SynthSong, guest: SynthSong, _ set: (inout MashupSaferOptions) -> Void) throws
    -> (plan: MashupPlan, gate: AutoRenderQualityGate.Report, glitches: MashupRenderChecks.Result) {
    var o = baseOptions.planner
    set(&o.safer)
    let plan = try MashupPlanner.plan(result.analyses[0], result.analyses[1], options: o)
    var ro = baseOptions.renderer
    ro.keepTaps = true
    let r = try MashupRenderer.render(MashupRenderInput(plan: plan, lead: result.analyses[0], guest: result.analyses[1], leadStems: lead.stems, guestStems: guest.stems, riser: baseOptions.riser), options: ro)
    return (plan, AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r)), MashupRenderChecks.evaluate(r))
}
func ladderRequest(_ name: String, maxRetries: Int = 4, lead: SynthSong = ladderLead, guest: SynthSong = ladderGuest) throws -> MashupRunnerRequest {
    var o = baseOptions
    o.maxRetries = maxRetries
    // One work folder per pair: the stems and analyses are written once and the cache serves every later run of the pair.
    return try request(name, options: o, work: root.appendingPathComponent("ladder-work-\(lead.analysis.id)-\(guest.analysis.id)"), first: try runnerSong(lead), second: try runnerSong(guest))
}
func rms(_ x: [Float], from t0: Double, to t1: Double) -> Double {
    let a = max(Int(t0 * 44_100), 0), b = min(Int(t1 * 44_100), x.count)
    guard b > a else { return 0 }
    var s = 0.0
    for i in a..<b { s += Double(x[i]) * Double(x[i]) }
    return (s / Double(b - a)).squareRoot()
}

if want("ladder") {
    let base = try ladderPlan()
    info("default plan: \(base.settings.style.rawValue), \(base.turns.count) turns, \(base.backgroundLayers.count) layer(s), overlaps \(base.turns.map { "\($0.overlapIn ? 1 : 0)\($0.overlapOut ? 1 : 0)" })")
    check("ladder: the pair has two turns, a layer and chorus-over-chorus edges to work on", base.settings.style == .layer && base.turns.count == 2 && base.backgroundLayers.count == 1 && base.turns.contains { $0.overlapIn || $0.overlapOut })

    // Defaults leave everything as it was: no record, no new key in the JSON, and the same rendered samples.
    check("ladder: default options leave the plan without a safer record, and the JSON has no such key", base.safer == nil && !String(decoding: planJSON(base), as: UTF8.self).contains("\"safer\""))
    check("ladder: a plan encoded before the record existed still decodes", (try? JSONDecoder().decode(MashupPlan.self, from: planJSON(base))) != nil)
    let baseRender = try ladderRender(base)
    check("ladder: the default pair passes the real gate", baseRender.gate.passed, baseRender.gate.text)
    let again = try ladderRender(try ladderPlan(MashupSaferOptions()))
    check("ladder: explicit default safer options render the same samples (live/export parity of the default path)", bitIdentical(baseRender.render.channels, again.render.channels))

    // Each step's plan.
    var s1 = MashupSaferOptions(); s1.oneVoice = true; s1.cleanHandoffs = [1]; s1.step = "oneVoice"; s1.why = "test"
    let p1 = try ladderPlan(s1)
    check("step oneVoice: no layer, the named turn's edges are clean, the other turn is untouched",
          p1.backgroundLayers.isEmpty && p1.sections.allSatisfy { $0.layer == nil } && !p1.turns[1].overlapIn && !p1.turns[1].overlapOut
          && p1.turns[0].overlapIn == base.turns[0].overlapIn && p1.turns[0].overlapOut == base.turns[0].overlapOut && p1.turns.count == 2)
    check("step oneVoice: the plan records the step, why, and what changed", p1.safer?.step == "oneVoice" && p1.safer?.why == "test" && p1.safer?.removedLayer == true && p1.safer?.cleanedTurns == (base.turns[1].overlapIn || base.turns[1].overlapOut ? [1] : []))
    var s2 = s1; s2.droppedTurns = [1]; s2.step = "dropFailingTurn"
    let p2 = try ladderPlan(s2)
    check("step dropFailingTurn: one guest turn left (the other, unchanged), nobody singing from the guest in the dropped span, and it keeps step 1's change",
          p2.turns.count == 1 && p2.turns[0].leadBlock == base.turns[0].leadBlock && p2.turns[0].guestBlocks == base.turns[0].guestBlocks && p2.backgroundLayers.isEmpty
          && p2.sections.indices.allSatisfy { i in p2.sections[i].singer == ((base.turns[0].leadBlock..<(base.turns[0].leadBlock + base.turns[0].guestBlocks.count)).contains(i) ? "guest" : nil) }
          && p2.safer?.droppedTurns == [1] && p2.safer?.storyIndexes == [0])
    check("step dropFailingTurn: nothing else in the plan moved (ending, peak, bar, tempo, key)",
          p2.ending.mode == base.ending.mode && p2.ending.outputEnd == base.ending.outputEnd && (p2.peak == nil) == (base.peak == nil) && p2.barSeconds == base.barSeconds && p2.settings.guestSemis == base.settings.guestSemis)
    var s3 = s2; s3.droppedTurns = []; s3.cleanHandoffs = []; s3.forceSwitch = true; s3.step = "switchWholePair"
    let p3 = try ladderPlan(s3)
    check("step switchWholePair: whole records trade, no layers, no overlapping edges, same lead",
          p3.settings.style == .switchRecords && p3.settings.switchBecause == "safer" && p3.backgroundLayers.isEmpty && p3.turns.allSatisfy { !$0.overlapIn && !$0.overlapOut } && p3.settings.lead == base.settings.lead && p3.safer?.styleForced == true)
    var s4 = s1; s4.continuous = true; s4.keptTurns = [0]; s4.step = "continuousPlacement"
    let p4 = try ladderPlan(s4)
    check("step continuousPlacement: only the kept turn, no layer", p4.turns.count == 1 && p4.turns[0].leadBlock == base.turns[0].leadBlock && p4.backgroundLayers.isEmpty && p4.safer?.storyIndexes == [0])

    // Rendered PCM of each step.
    let dropped = try ladderRender(p2)
    let from = base.turns[1].plannedIn, to = base.turns[1].plannedOut
    let guestBefore = rms(baseRender.render.guestVoice, from: from, to: to), guestAfter = rms(dropped.render.guestVoice, from: from, to: to)
    let leadBefore = rms(baseRender.render.leadVoice, from: from, to: to), leadAfter = rms(dropped.render.leadVoice, from: from, to: to)
    info(String(format: "dropped span %.1f–%.1f s: guest voice rms %.4f -> %.4f, lead voice rms %.4f -> %.4f", from, to, guestBefore, guestAfter, leadBefore, leadAfter))
    check("step dropFailingTurn (PCM): the guest voice is gone from the dropped span and the lead sings through it", guestBefore > 0.01 && guestAfter < 0.001 && leadAfter > 0.01)
    func gateOK(_ g: AutoRenderQualityGate.Report, _ ids: [AutoRenderQualityGate.CheckID]) -> Bool { ids.allSatisfy { g.check($0)?.passed ?? false } }
    check("step dropFailingTurn (PCM): no clipping, no silence, no click, no loudness jump introduced at the dropped turn",
          gateOK(dropped.gate, [.samplePeak, .truePeak, .silentGap, .clicks, .clicksAtEdits, .loudnessJump]), dropped.gate.text)
    check("step dropFailingTurn (PCM): the whole gate passes", dropped.gate.passed, dropped.gate.text)
    for (name, plan) in [("oneVoice", p1), ("switchWholePair", p3), ("continuousPlacement", p4)] {
        let r = try ladderRender(plan)
        info("\(name) render: gate \(r.gate.passed ? "PASS" : "FAIL")")
        check("step \(name) (PCM): no clipping, no silent gap, no click at an edit", gateOK(r.gate, [.samplePeak, .truePeak, .silentGap, .clicksAtEdits]), r.gate.text)
    }
    check("step oneVoice (PCM): with the layer gone and clean edges, the guest voice never competes more than the default did",
          (try ladderRender(p1)).gate.check(.competingVoices)!.measured <= baseRender.gate.check(.competingVoices)!.measured + 1e-9)

    // Where a failure is: structured on the report, read off the rendered PCM.
    var hole = baseRender.render
    let mid = (from + to) / 2
    for c in hole.channels.indices { for k in Int((mid - 0.6) * 44_100)..<Int((mid + 0.6) * 44_100) { hole.channels[c][k] = 0 } }
    let holed = AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(hole))
    let gap = holed.check(.silentGap)!
    check("locate: a second of silence made in turn 2's span fails silentGap with its position, and the runner places it in that turn", !gap.passed && abs((gap.atSeconds ?? -9) - (mid - 0.6)) < 0.3 && MashupEngineRunner.locateFailures(plan: base, gate: holed) == [1],
          "gap \(gap.measured) s at \(gap.atSeconds ?? -1) s; located \(MashupEngineRunner.locateFailures(plan: base, gate: holed))")
    check("locate: the real gate lists one overlap per handoff (two per turn) and no failure on the intact render", baseRender.gate.check(.handoffOverlap)?.perHandoff.count == 2 * base.turns.count && MashupEngineRunner.locateFailures(plan: base, gate: baseRender.gate).isEmpty)
    var overlap = baseRender.gate
    overlap.checks.append(.init(id: .handoffOverlap, measured: 2.2, limit: 1.5, passed: false, blocking: true, detail: "forced", perHandoff: [0, 0, 0.1, 2.2]))
    check("locate: a handoff overlap over the limit names the turn that owns the handoff", MashupEngineRunner.locateFailures(plan: base, gate: overlap) == [1])
    var compete = baseRender.gate
    compete.checks.append(.init(id: .competingVoices, measured: 7, limit: 6, passed: false, blocking: true, detail: "forced",
                                atTimes: [Double](stride(from: base.turns[0].handoffOut, to: base.turns[0].handoffOut + 2, by: 0.05)) + [base.turns[1].handoffIn]))
    check("locate: competing voices name the turn with the most competing seconds", MashupEngineRunner.locateFailures(plan: base, gate: compete) == [0])

    // The ladder in the runner.
    let failBlock = base.turns[1].leadBlock
    func forcedOverlap(_ r: MashupRender) -> (gate: AutoRenderQualityGate.Report, glitches: MashupRenderChecks.Result) {
        var (g, gl) = (AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r)), MashupRenderChecks.evaluate(r))
        let turns = r.report.report.turns
        if let i = turns.firstIndex(where: { $0.block == failBlock }) {
            var ph = [Double](repeating: 0, count: 2 * turns.count)
            ph[2 * i] = 2.0
            g.checks.append(.init(id: .handoffOverlap, measured: 2, limit: 1.5, passed: false, blocking: true, detail: "forced", perHandoff: ph))
        }
        _ = gl
        return (g, MashupRenderChecks.evaluate(r))
    }
    do {
        let c = Counter()
        var stages = ladderStages(c)
        stages.gate = { forcedOverlap($0) }
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-drop"), stages: stages)
        let steps = result.attempts.map { $0.step?.rawValue ?? "-" }
        check("ladder: a turn that fails until it is dropped passes at step 2 after step 1, in that order, one render per step",
              result.outcome == .passed && steps == ["-", "oneVoice", "dropFailingTurn"] && c["render"] == 3, steps.joined(separator: ", "))
        check("ladder: the passing plan records the step and why, and the dropped turn", result.plan.safer?.step == "dropFailingTurn" && result.plan.safer?.droppedTurns == [1] && result.plan.safer?.why.contains("handoffOverlap") == true && result.plan.turns.count == 1,
              result.plan.safer?.why ?? "no record")
        check("ladder: each attempt keeps its gate text, and the mix on disk is the last attempt's", result.attempts.allSatisfy { !$0.gateText.isEmpty } && !result.attempts[0].gate.passed && result.attempts[2].gate.passed)
    }
    do {
        let c = Counter()
        var stages = ladderStages(c)
        stages.gate = { r in
            var (g, gl) = (AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r)), MashupRenderChecks.evaluate(r))
            if r.report.style == "layer" { g.checks.append(.init(id: .handoffOverlap, measured: 2, limit: 1.5, passed: false, blocking: true, detail: "forced", perHandoff: [0, 0, 0, 2.0])) }
            gl = MashupRenderChecks.evaluate(r)
            return (g, gl)
        }
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-switch"), stages: stages)
        let steps = result.attempts.map { $0.step?.rawValue ?? "-" }
        check("ladder: a failure that only a switched pair avoids walks one voice, drop turn, then switch, and stops there",
              result.outcome == .passed && steps == ["-", "oneVoice", "dropFailingTurn", "switchWholePair"] && c["render"] == 4 && result.plan.settings.style == .switchRecords, steps.joined(separator: ", "))
        check("ladder: step 3 starts from the story of the new style (the old style's drop is not carried over)", result.plan.safer?.droppedTurns.isEmpty == true && result.plan.safer?.styleForced == true)
    }
    do {
        let c = Counter()
        var stages = ladderStages(c)
        stages.gate = { r in
            var g = AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r))
            g.checks.append(.init(id: .competingVoices, measured: 7, limit: 6, passed: false, blocking: true, detail: "forced, not placed"))
            return (g, MashupRenderChecks.evaluate(r))
        }
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-never"), stages: stages)
        let steps = result.attempts.map { $0.step?.rawValue ?? "-" }
        let na = result.attempts.flatMap { $0.notApplicable.map { $0.step.rawValue } }
        check("ladder: a failure that cannot be placed skips the steps that need a place (no render used) and ends gateFailed",
              result.outcome == .gateFailed && steps == ["-", "oneVoice", "switchWholePair"] && c["render"] == 3 && na == ["dropFailingTurn", "continuousPlacement"], "steps \(steps), not applicable \(na)")
        check("ladder: the reasons for skipping are recorded", result.attempts.flatMap(\.notApplicable).allSatisfy { !$0.reason.isEmpty })
        let file = try MashupWAV.read(result.mixURL)
        check("ladder: the failed result still returns the last attempt's mix and plan", file.channels[0].count > 44_100 * 10 && result.plan.safer?.step == "switchWholePair")
    }
    do {
        let c = Counter()
        var stages = ladderStages(c)
        stages.gate = { r in
            var g = AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r))
            g.checks.append(.init(id: .clicks, measured: 9, limit: 4, passed: false, blocking: true, detail: "forced"))
            return (g, MashupRenderChecks.evaluate(r))
        }
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-cap", maxRetries: 1), stages: stages)
        check("ladder: maxRetries bounds the renders (one retry: two renders)", result.attempts.count == 2 && c["render"] == 2 && result.outcome == .gateFailed)
        let c0 = Counter()
        var s0 = ladderStages(c0)
        s0.gate = stages.gate
        let r0 = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-zero", maxRetries: 0), stages: s0)
        check("ladder: maxRetries 0 makes one attempt", r0.attempts.count == 1 && c0["render"] == 1)
    }
    do {
        let c = Counter()
        var stages = ladderStages(c)
        stages.gate = { r in
            var g = MashupRenderChecks.evaluate(r)
            g.checks.append(.init(name: "forced glitch", passed: false, detail: "forced"))
            return (AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r)), g)
        }
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-glitch"), stages: stages)
        check("ladder: a failed glitch check alone is gateFailed, named on the attempt, and no step is tried", result.outcome == .gateFailed && result.attempts.count == 1 && c["render"] == 1 && result.attempts[0].failedGlitchChecks == ["forced glitch"])
    }
    // A real failure: the switched pair's own default render fails the real gate on a silent gap inside the second turn.
    do {
        let rl = MashupRenderFixtures.switchLead("ps2")
        let rg = MashupRenderFixtures.make(SynthSongSpec(id: "ps2g", bpm: 112, pattern: "ivvcSccvvcco", root: 146.83, pitchClass: 2, timbre: 0, seed: 23,
                                                        harmonics: [1, 0.2, 0.4, 0.1]))
        let c = Counter()
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-real", lead: rl, guest: rg), stages: ladderStages(c, lead: rl, guest: rg))
        let a0 = result.attempts[0]
        let gap = a0.gate.check(.silentGap)
        check("real failure: the default render fails the real gate on silentGap (the earlier behaviour fails)", !a0.gate.passed && gap?.passed == false, gap?.detail ?? "no silentGap check")
        let steps = result.attempts.map { $0.step?.rawValue ?? "-" }
        check("real failure: step 1 changes nothing for this plan (no layer, no overlap at the failing turn) and is skipped without a render; step 2 passes",
              result.outcome == .passed && steps == ["-", "dropFailingTurn"] && c["render"] == 2 && result.attempts[1].notApplicable.map { $0.step.rawValue } == ["oneVoice"], "\(steps), renders \(c["render"])")
        let dropped = result.plan.safer?.droppedTurns ?? []
        let placed = MashupEngineRunner.locateFailures(plan: a0.plan, gate: a0.gate)
        check("real failure: the gap is placed in the turn that is dropped, and the record says so", placed == Set(dropped) && dropped.count == 1 && result.plan.safer?.step == "dropFailingTurn" && result.plan.turns.count == a0.plan.turns.count - 1,
              "placed \(placed), dropped \(dropped)")
        check("real failure: the passing render is clean at the dropped turn (gate passes: silence, clicks, loudness jump, peaks)", result.finalGate.passed && result.attempts[1].glitches.passed)
        print(result.finalGate.text)
        // Step 4 by itself on the same failure: the lead whole, the guest only in the turns that showed no failure.
        let kept = Set(a0.plan.turns.indices).subtracting(placed)
        let alone = try optionAlone(result, lead: rl, guest: rg) { $0.continuous = true; $0.keptTurns = kept }
        check("real failure (step 4): the default render fails the real gate on silentGap; continuousPlacement alone keeps only the passing turns and the whole gate passes",
              gap?.passed == false && !kept.isEmpty && alone.plan.turns.count == kept.count && alone.plan.backgroundLayers.isEmpty && alone.gate.check(.silentGap)?.passed == true && alone.gate.passed && alone.glitches.passed,
              "gap \(gap?.measured ?? -1) s -> \(alone.gate.check(.silentGap)?.measured ?? -1) s; turns \(a0.plan.turns.count) -> \(alone.plan.turns.count)\n\(alone.gate.text)")
        try? FileManager.default.removeItem(at: root.appendingPathComponent("ladder-work-\(rl.analysis.id)-\(rg.analysis.id)"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("ladder-real-out"))
    }
    // Step 1 on a real failure: the layered pair whose guest record is mastered far under the lead's (a fixture, level 0.12 = -18 dB).
    // The planner raises a guest turn by at most 8 dB, so where the lead steps back to the background level at a chorus-over-chorus
    // edge the two voices sit within 4 dB of each other for most of the edge: the default render fails competingVoices and
    // handoffOverlap by itself (measured on this fixture: competing 6.25 s vs 6.0, worst handoff 2.15 s vs 1.5). Step 1 removes the
    // background voice and makes the edges clean changes of hands, and the whole gate passes. No PCM is edited and no check is injected.
    do {
        let rg = MashupRenderFixtures.make(SynthSongSpec(id: "pg1q", bpm: 112, pattern: "ivvccccvvccccvvcc", root: 146.83, pitchClass: 2, timbre: 5, seed: 23,
                                                        harmonics: [1, 0.2, 0.4, 0.1], level: 0.12))
        let c = Counter()
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-real-s1", lead: ladderLead, guest: rg), stages: ladderStages(c, lead: ladderLead, guest: rg))
        let a0 = result.attempts[0]
        let comp = a0.gate.check(.competingVoices), over = a0.gate.check(.handoffOverlap)
        info("step 1 fixture, default render: competing \(comp?.measured ?? -1) s (limit \(comp?.limit ?? -1)), worst handoff \(over?.measured ?? -1) s (limit \(over?.limit ?? -1))")
        check("real failure (step 1): the default render fails the real gate on competingVoices (measured over the limit)", comp?.passed == false && (comp?.measured ?? 0) > (comp?.limit ?? 1), comp?.detail ?? "no check")
        check("real failure (step 1): and on handoffOverlap (a handoff over the limit)", over?.passed == false && (over?.measured ?? 0) > (over?.limit ?? 1), over?.detail ?? "no check")
        check("real failure (step 1): the default plan is the layered one with a background voice and chorus-over-chorus edges", a0.plan.settings.style == .layer && a0.plan.backgroundLayers.count == 1 && a0.plan.turns.contains { $0.overlapIn || $0.overlapOut })
        let steps = result.attempts.map { $0.step?.rawValue ?? "-" }
        check("real failure (step 1): the ladder stops at step 1, one render per attempt", result.outcome == .passed && steps == ["-", "oneVoice"] && c["render"] == 2, "\(steps), renders \(c["render"])")
        check("real failure (step 1): the plan records step 1 and that it removed the background voice", result.plan.safer?.step == "oneVoice" && result.plan.safer?.removedLayer == true && result.plan.backgroundLayers.isEmpty && Set(result.plan.safer?.cleanedTurns ?? []).isSubset(of: Set(a0.plan.turns.indices)) && result.plan.turns.indices.allSatisfy { i in !(result.plan.safer?.cleanedTurns.contains(i) ?? false) || (!result.plan.turns[i].overlapIn && !result.plan.turns[i].overlapOut) })
        check("real failure (step 1): the whole real gate passes on the step-1 render (no clipping, silence, clicks, loudness jump, competing voices or overlap)", result.finalGate.passed && result.attempts[1].glitches.passed, result.finalGate.text)
        print(a0.gate.text)
        print(result.finalGate.text)
        // Step 3 by itself on the same failure: whole records trade places, so no two voices are ever layered.
        let alone = try optionAlone(result, lead: ladderLead, guest: rg) { $0.forceSwitch = true }
        check("real failure (step 3): the default render fails the real gate on competingVoices and handoffOverlap; switchWholePair alone passes the whole gate",
              comp?.passed == false && over?.passed == false && alone.plan.settings.style == .switchRecords && alone.plan.settings.lead == a0.plan.settings.lead && alone.gate.passed && alone.glitches.passed,
              "competing \(comp?.measured ?? -1) s -> \(alone.gate.check(.competingVoices)?.measured ?? -1) s, worst handoff \(over?.measured ?? -1) s -> \(alone.gate.check(.handoffOverlap)?.measured ?? -1) s\n\(alone.gate.text)")
        try? FileManager.default.removeItem(at: root.appendingPathComponent("ladder-work-\(ladderLead.analysis.id)-\(rg.analysis.id)"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("ladder-real-s1-out"))
    }
    do {
        let c = Counter()
        let result = try MashupEngineRunner.runBlocking(try ladderRequest("ladder-pass"), stages: ladderStages(c))
        // The runner plans from the analysis as stored (JSON round trip), so compare with the default plan of that same analysis, exactly.
        func stored(_ a: MashupSongAnalysis) throws -> MashupSongAnalysis { try JSONDecoder().decode(MashupSongAnalysis.self, from: try JSONEncoder().encode(a)) }
        var so = MashupPlanner.Options()
        so.firstPickedLeads = true
        let storedBase = try MashupPlanner.plan(try stored(ladderLead.analysis), try stored(ladderGuest.analysis), options: so)
        check("ladder: a pair that passes is rendered once with the default plan, untouched", result.outcome == .passed && result.attempts.count == 1 && c["render"] == 1 && result.plan.safer == nil && result.attempts[0].step == nil && planDistance(result.plan, storedBase) == 0,
              "plan distance to the stored-analysis default plan \(planDistance(result.plan, storedBase)); to the in-memory one \(planDistance(result.plan, base))")
    }
    // Nothing of the ladder's full-length files is needed past here.
    for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix("ladder-") {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
    }
}

// MARK: - 4. Typed errors

print("\n== stage errors")
struct Boom: Error {}
func stageError(_ name: String, _ stages: MashupEngineStages, _ req: MashupRunnerRequest? = nil) -> MashupRunnerError? {
    do { _ = try MashupEngineRunner.runBlocking(try req ?? request(name, options: baseOptions), stages: stages) } catch let e as MashupRunnerError { return e } catch { print("      other error \(error)") }
    return nil
}
if want("errors") {
    var s = fixtureStages(Counter()); s.separate = { _, _, _, _ in throw Boom() }
    var e = stageError("e-sep", s)
    check("errors: a failed separation is typed .separate and names song 1", e?.stage == .separate && e?.song == 0, e?.description ?? "no error")
    s = fixtureStages(Counter()); s.barStarts = { _, _ in throw Boom() }
    e = stageError("e-beat", s)
    check("errors: a failed beat tracker is typed .beatGrid", e?.stage == .beatGrid && e?.song == 0)
    let seconds = Counter()
    s = fixtureStages(Counter()); s.analyze = { input in seconds.bump("a"); if seconds["a"] == 2 { throw Boom() }; return songs[input.id]!.analysis }
    e = stageError("e-ana", s)
    check("errors: a failed analysis of the second song is typed .analyze and names song 2", e?.stage == .analyze && e?.song == 1, e?.description ?? "no error")
    s = fixtureStages(Counter()); s.plan = { _, _, _ in throw Boom() }
    e = stageError("e-plan", s)
    check("errors: a failed plan is typed .plan", e?.stage == .plan)
    s = fixtureStages(Counter()); s.render = { _, _ in throw Boom() }
    e = stageError("e-render", s)
    check("errors: a failed render is typed .render", e?.stage == .render)
    e = stageError("e-core", MashupEngineStages.core)
    check("errors: the core stages without a model are a typed .separate error, not a crash", e?.stage == .separate, e?.description ?? "no error")
    var missing = try runnerSong(leadSong)
    missing.audioFile = root.appendingPathComponent("no-such-file.wav")
    e = stageError("e-input", fixtureStages(Counter()), try request("e-input", first: missing))
    check("errors: a missing audio file is typed .input", e?.stage == .input && e?.song == 0)
    var twin = try runnerSong(guestSong)
    twin.key = leadSong.analysis.id
    e = stageError("e-twin", fixtureStages(Counter()), try request("e-twin", second: twin))
    check("errors: two songs with one key are refused", e?.stage == .input)
    var unsafe = try runnerSong(guestSong)
    unsafe.key = "../escape"
    e = stageError("e-key", fixtureStages(Counter()), try request("e-key", second: unsafe))
    check("errors: a key that could leave the work directory is refused", e?.stage == .input && e?.song == 1)
    var empty = fixtureStages(Counter())
    empty.separate = { _, _, _, _ in }
    e = stageError("e-empty", empty)
    check("errors: a separation that wrote no stems is a typed error, not a crash", e != nil && (e?.stage == .analyze || e?.stage == .beatGrid), e?.description ?? "no error")
}

// MARK: - 5. Cancellation

print("\n== cancellation")
if want("cancel") {
    let c = Counter()
    var s = fixtureStages(c)
    let separate = s.separate
    // Cancel once the first song's stems exist.
    s.separate = { a, d, p, k in try separate(a, d, p, k) }
    s.analyze = { input in c.bump("analyze"); return songs[input.id]!.analysis }
    var thrown: Error? = nil
    do { _ = try MashupEngineRunner.runBlocking(try request("cancel1", options: baseOptions), stages: s, isCancelled: { c["analyze"] >= 1 }) } catch { thrown = error }
    check("cancel: a run cancelled after the first song stops before the second song's separation and before any render",
          thrown is CancellationError && c["separate"] == 1, "separate called \(c["separate"]) time(s), error \(String(describing: thrown))")
    let polled = Counter()
    var inside = fixtureStages(Counter())
    inside.separate = { _, _, _, isCancelled in
        for _ in 0..<1000 { if isCancelled() { polled.bump("stopped"); throw CancellationError() }; polled.bump("tick"); if polled["tick"] == 3 { polled.bump("flip") } }
    }
    thrown = nil
    do { _ = try MashupEngineRunner.runBlocking(try request("cancel2", options: baseOptions), stages: inside, isCancelled: { polled["flip"] > 0 }) } catch { thrown = error }
    check("cancel: a stage that polls stops inside itself, and the error is CancellationError, not a stage error", thrown is CancellationError && polled["stopped"] == 1 && polled["tick"] == 3)
    let started = Counter()
    var slow = fixtureStages(Counter())
    slow.separate = { _, _, _, isCancelled in
        started.bump("in")
        let until = Date().addingTimeInterval(10)
        while Date() < until { if isCancelled() { throw CancellationError() }; Thread.sleep(forTimeInterval: 0.01) }
    }
    let asyncRequest = try request("cancel3", options: baseOptions)
    let task = Task { try await MashupEngineRunner.run(asyncRequest, stages: slow) }
    while started["in"] == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    let t0 = Date()
    task.cancel()
    thrown = nil
    do { _ = try await task.value } catch { thrown = error }
    check("cancel: cancelling the async task stops separation within a second", thrown is CancellationError && Date().timeIntervalSince(t0) < 1, String(format: "%.2f s", Date().timeIntervalSince(t0)))
}

// MARK: - 6. The cache

print("\n== cache")
if want("cache") {
    let work = root.appendingPathComponent("cache-work")
    let c1 = Counter()
    let first = try MashupEngineRunner.runBlocking(try request("cache1", options: baseOptions, work: work), stages: fixtureStages(c1))
    let firstMix = try MashupWAV.read(first.mixURL).channels
    let c2 = Counter()
    let second = try MashupEngineRunner.runBlocking(try request("cache2", options: baseOptions, work: work), stages: fixtureStages(c2))
    check("cache: a second run with the same work directory calls neither the separator, the beat tracker nor the analyzer",
          c1["separate"] == 2 && c2["separate"] == 0 && c2["barStarts"] == 0 && c2["analyze"] == 0, "first \(c1["separate"])/\(c1["barStarts"])/\(c1["analyze"]), second \(c2["separate"])/\(c2["barStarts"])/\(c2["analyze"])")
    check("cache: the cached stages are marked cached in the timings", second.timings.filter { [.separate, .beatGrid, .analyze].contains($0.stage) }.allSatisfy(\.cached)
          && first.timings.filter { [.separate, .beatGrid, .analyze].contains($0.stage) }.allSatisfy { !$0.cached })
    let sameMix = bitIdentical(try MashupWAV.read(second.mixURL).channels, firstMix), samePlan = planJSON(first.plan) == planJSON(second.plan)
    if !samePlan {
        let a = (try? JSONSerialization.jsonObject(with: planJSON(first.plan))) as? [String: Any] ?? [:], b = (try? JSONSerialization.jsonObject(with: planJSON(second.plan))) as? [String: Any] ?? [:]
        info("plan keys that differ between the first run (analysis in memory) and the second (analysis read back from analysis.json): \(a.keys.sorted().filter { (a[$0] as? NSObject) != (b[$0] as? NSObject) })")
    }
    let distance = planDistance(first.plan, second.plan)
    info("largest numeric difference between those two plans: \(distance)")
    check("cache: the second run's plan and mix equal the first's exactly (both plan from the analysis as stored)", sameMix && samePlan, "mix \(sameMix), plan \(samePlan), plan distance \(distance)")
    let third = try MashupEngineRunner.runBlocking(try request("cache2b", options: baseOptions, work: work), stages: fixtureStages(Counter()))
    let thirdMix = try MashupWAV.read(third.mixURL).channels
    check("cache: a third run (analysis read back again) plans exactly as the second did", planJSON(third.plan) == planJSON(second.plan) && bitIdentical(thirdMix, firstMix))
    let c3 = Counter()
    _ = try MashupEngineRunner.runBlocking(try request("cache3", options: baseOptions, work: work, first: try runnerSong(leadSong, title: "A new title")), stages: fixtureStages(c3))
    check("cache: a changed title recomputes that song's analysis only, not its stems", c3["separate"] == 0 && c3["analyze"] == 1 && c3.notes == ["analyze synth-lead-ring"], c3.notes.joined(separator: ", "))
    let c4 = Counter()
    _ = try MashupEngineRunner.runBlocking(try request("cache4", options: baseOptions, work: work, first: try runnerSong(leadSong, title: "A new title", words: [MashupWord(t: 1, text: "x")])), stages: fixtureStages(c4))
    check("cache: a transcript where there was none recomputes the analysis", c4["analyze"] == 1 && c4["separate"] == 0)
    let c5 = Counter()
    _ = try MashupEngineRunner.runBlocking(try request("cache5", options: baseOptions, work: work, first: try runnerSong(leadSong, extra: 50, title: "A new title", words: [MashupWord(t: 1, text: "x")])), stages: fixtureStages(c5))
    check("cache: a different audio file for the same key redoes separation and analysis", c5["separate"] == 1 && c5["analyze"] == 1 && c5["barStarts"] == 1)
    var salted = baseOptions
    salted.cacheSalt = "model-2"
    let c6 = Counter()
    _ = try MashupEngineRunner.runBlocking(try request("cache6", options: salted, work: work), stages: fixtureStages(c6))
    check("cache: a changed cache salt (a new model) redoes everything", c6["separate"] == 2 && c6["analyze"] == 2)
    // Deleting a stem file is noticed.
    try FileManager.default.removeItem(at: work.appendingPathComponent("synth-guest/stems/bass.wav"))
    let c7 = Counter()
    _ = try MashupEngineRunner.runBlocking(try request("cache7", options: salted, work: work), stages: fixtureStages(c7))
    check("cache: a stem file gone from the work directory is separated again", c7["separate"] == 1 && c7.notes.first == "separate synth-guest")
}

// MARK: - 7. Stems and bar grids the caller already has

print("\n== given stems and bars")
if want("given") {
    let c = Counter()
    let stemsRoot = root.appendingPathComponent("given-stems")
    var given: [MashupRunnerSong] = []
    for song in [leadSong, guestSong] {
        let dir = stemsRoot.appendingPathComponent(song.analysis.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for stem in MashupStem.allCases { try MashupWAV.writeFloat(song.stems[stem], sampleRate: 44_100, to: dir.appendingPathComponent("\(stem.rawValue).wav")) }
        var s = try runnerSong(song)
        s.stemsDirectory = dir
        s.barStarts = song.analysis.bars.map(\.t)
        given.append(s)
    }
    let work = root.appendingPathComponent("given-work")
    let result = try MashupEngineRunner.runBlocking(try request("given", options: baseOptions, work: work, first: given[0], second: given[1]), stages: fixtureStages(c))
    check("given: stems and bar starts the caller has skip the separator and the beat tracker", c["separate"] == 0 && c["barStarts"] == 0 && c["analyze"] == 2 && result.outcome == .passed)
    check("given: the stems are read where they are, not copied into the work directory", !FileManager.default.fileExists(atPath: work.appendingPathComponent("synth-lead-ring/stems").path))
    check("given: the mix equals the one from separated stems (the same samples in, the same samples out)", bitIdentical(try MashupWAV.read(result.mixURL).channels, direct.quantised))
    var broken = given[1]
    broken.stemsDirectory = root.appendingPathComponent("nowhere")
    var err: MashupRunnerError? = nil
    do { _ = try MashupEngineRunner.runBlocking(try request("given2", options: baseOptions, first: given[0], second: broken), stages: fixtureStages(Counter())) } catch let e as MashupRunnerError { err = e }
    check("given: a stems folder without the four files is a typed .separate error", err?.stage == .separate && err?.song == 1)
}

// MARK: - 8. Word text stays in memory

print("\n== privacy")
if want("privacy") {
    let sentinel = "zqxjkvwordsentinel"
    let words = (0..<20).map { MashupWord(t: Double($0), text: sentinel + "\($0)") }
    let work = root.appendingPathComponent("privacy-work")
    let result = try MashupEngineRunner.runBlocking(try request("privacy", options: baseOptions, work: work, first: try runnerSong(leadSong, words: words)), stages: fixtureStages(Counter()))
    var found = false
    var scanned = 0
    for url in (FileManager.default.enumerator(at: work, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []) where url.pathExtension == "json" {
        scanned += 1
        if let text = try? String(contentsOf: url, encoding: .utf8), text.contains(sentinel) { found = true }
    }
    let plan = String(decoding: try JSONEncoder().encode(result.plan), as: UTF8.self)
    check("privacy: no word text in analysis.json, cache.json or the plan", !found && !plan.contains(sentinel) && scanned >= 4, "\(scanned) json files scanned")
}

// MARK: - 9. The service behind Auto

print("\n== auto service")
if want("service") {
    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }
    let a = MashupAutoSong(id: UUID(), audioFile: try audioFile("synth-lead-ring"), title: nil, artist: nil), b = MashupAutoSong(id: UUID(), audioFile: try audioFile("synth-guest"), title: nil, artist: nil)
    let fixtureIDs = [a.id.uuidString: leadSong, b.id.uuidString: guestSong]
    func serviceStages() -> MashupEngineStages {
        var stages = fixtureStages(Counter())
        stages.analyze = { input in var x = fixtureIDs[input.id]!.analysis; x.id = input.id; return x }
        return stages
    }
    let cache = root.appendingPathComponent("service-cache"), out = root.appendingPathComponent("service-out")
    let stale = cache.appendingPathComponent(UUID().uuidString), other = cache.appendingPathComponent("not-a-song")
    for d in [stale, other] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    func service(_ first: MashupAutoSong, _ second: MashupAutoSong, _ stages: MashupEngineStages, cancelAtOnce: Bool = false, share: Double = MashupAutoService.minimumShareOfLead) -> Result<MashupAutoOutcome, Error> {
        let box = Box<Result<MashupAutoOutcome, Error>?>(nil), done = DispatchSemaphore(value: 0), options = baseOptions
        let task = Task.detached {
            do { box.value = .success(try await MashupAutoService.run(first: first, second: second, cacheDirectory: cache, outputDirectory: out, options: options, stages: stages, minimumShareOfLead: share)) } catch { box.value = .failure(error) }
            done.signal()
        }
        if cancelAtOnce { task.cancel() }
        done.wait()
        return box.value!
    }
    func mixes() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []).filter { $0.hasSuffix(".wav") }.count }

    if case .success(let outcome) = service(a, b, serviceStages()), case .mashup(let r) = outcome {
        check("service: a passing pair comes back as a mashup with its mix on disk and no notice", r.outcome == .passed && FileManager.default.fileExists(atPath: r.mixURL.path) && outcome.notice == nil)
        check("service: the first picked song leads", r.plan.settings.lead == a.id.uuidString)
    } else { check("service: a passing pair comes back as a mashup", false) }
    check("service: folders of other songs are removed from the cache, anything else is left alone", !FileManager.default.fileExists(atPath: stale.path) && FileManager.default.fileExists(atPath: other.path))
    if case .success(.mashup(let r)) = service(b, a, serviceStages()) { check("service: picked the other way round, the other song leads", r.plan.settings.lead == b.id.uuidString) } else { check("service: the swapped pair comes back as a mashup", false) }

    // A mix that passes every audio check but runs far shorter than the lead song is not a mashup of the songs.
    do {
        let had = mixes()
        if case .success(let outcome) = service(a, b, serviceStages(), share: 5), case .fallBack(.qualityCheck(let names)) = outcome {
            check("service: a passing mix far shorter than the lead song falls back (keeps the song), with a notice, and its file is deleted",
                  names == [MashupAutoService.keepsTheSongCheck] && outcome.notice != nil && mixes() == had, "\(names), \(had) -> \(mixes()) mixes")
        } else { check("service: a passing mix far shorter than the lead song falls back", false) }
        check("service: the limit is 0.6 of the lead, under every real test pair (0.85 to 1.06)", MashupAutoService.minimumShareOfLead == 0.6)
    }

    let before = mixes()
    var failing = serviceStages()
    failing.gate = { r in
        var g = AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r))
        g.checks.append(.init(id: .silentGap, measured: 9, limit: 0.6, passed: false, blocking: true, detail: "forced"))
        return (g, MashupRenderChecks.evaluate(r))
    }
    if case .success(let outcome) = service(a, b, failing), case .fallBack(.qualityCheck(let names)) = outcome {
        check("service: a pair no attempt passes falls back, names the failed check and has a one-line notice", names.contains("silentGap") && outcome.notice?.contains("quality check") == true && outcome.notice?.contains("\n") == false, names.joined(separator: ", "))
    } else { check("service: a pair no attempt passes falls back", false) }
    check("service: the failed mix is deleted, not returned", mixes() == before, "\(before) -> \(mixes())")
    var broken = serviceStages()
    broken.plan = { _, _, _ in throw Boom() }
    if case .success(let outcome) = service(a, b, broken), case .fallBack(.engineError) = outcome { check("service: a stage error falls back with a notice", outcome.notice != nil) } else { check("service: a stage error falls back", false) }
    if case .failure(let e) = service(a, b, serviceStages(), cancelAtOnce: true) { check("service: a cancelled run throws CancellationError and is not a fallback", e is CancellationError, "\(e)") } else { check("service: a cancelled run throws", false) }
    check("service: nothing is left behind by the failed, broken and cancelled runs", mixes() == before)
}

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
