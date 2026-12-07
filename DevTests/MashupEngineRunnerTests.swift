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
//   gate failure     a forced failure ends as gateFailed with the attempt, the unsupported steps and the mix kept;
//                    the control: a clipped copy of the real render fails the real gate (the check can fail)
//   retry loop       a supported step re-renders with the changed option; at most two retries; none when nothing is supported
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

// MARK: - 2. A gate failure

print("\n== gate failure")
if want("fail") {
    let c = Counter()
    var stages = fixtureStages(c)
    let render = stages.render
    stages.render = { c.bump("render"); return try render($0, $1) }
    stages.gate = { forcedFailure($0, [.samplePeak, .backingHoles, .layerGap, .samplePeak]) }
    let result = try MashupEngineRunner.runBlocking(try request("fail", options: baseOptions), stages: stages)
    let a = result.attempts[0]
    check("fail: outcome gateFailed after one attempt and one render (nothing is supported, so nothing is re-rendered)", result.outcome == .gateFailed && result.attempts.count == 1 && c["render"] == 1,
          "\(result.outcome.rawValue), \(result.attempts.count) attempt(s), \(c["render"]) render(s)")
    check("fail: the unsupported steps are recorded in the order of the failures, once each, none applied",
          a.unsupportedSteps == [.reduceGain, .continuousPlacement, .switchInsteadOfLayer] && a.appliedSteps.isEmpty && a.skippedSteps.isEmpty, a.unsupportedSteps.map(\.rawValue).joined(separator: ", "))
    let file = try MashupWAV.read(result.mixURL)
    check("fail: the mix, the plan, the render report and the gate report are all returned", file.channels[0].count > 44_100 * 10 && !result.finalGate.passed && result.renderReport.duration > 10 && result.plan.settings.lead == leadSong.analysis.id)
    for step in [Step.reduceGain, .continuousPlacement, .fewerHandoffs, .switchInsteadOfLayer, .playRecordEnding] {
        check("shipping mapping: \(step.rawValue) has no planner or renderer option today", MashupSaferPlanMapping.shipping.adjustment(step) == nil)
    }
    // A glitch-check failure is a gate failure too, with no step to try.
    var glitchStages = fixtureStages(Counter())
    glitchStages.gate = { r in
        var g = MashupRenderChecks.evaluate(r)
        g.checks.append(.init(name: "forced glitch", passed: false, detail: "forced"))
        return (AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(r)), g)
    }
    let g = try MashupEngineRunner.runBlocking(try request("glitch", options: baseOptions), stages: glitchStages)
    check("fail: a failed glitch check alone is gateFailed, named on the attempt, with no safer-plan step", g.outcome == .gateFailed && g.attempts[0].failedGlitchChecks == ["forced glitch"] && g.attempts[0].unsupportedSteps.isEmpty)
}

// MARK: - 3. The retry loop

print("\n== retry loop")
if want("retry") {
    // reduceGain is "supported" here by a renderer option (the entrance), only to exercise the loop.
    var options = baseOptions
    options.saferPlan = MashupSaferPlanMapping { step in
        step == .reduceGain ? .init(planner: nil, renderer: { $0.entrance = .microfade }) : nil
    }
    let c = Counter()
    let seen = Bag<MashupRenderer.Options.Entrance>()
    var stages = fixtureStages(c)
    let render = stages.render
    stages.render = { input, o in seen.add(o.entrance); return try render(input, o) }
    stages.gate = { r in seen.all.last == .twoFades ? forcedFailure(r, [.truePeak, .clicks]) : forcedFailure(r, []) }
    let result = try MashupEngineRunner.runBlocking(try request("retry", options: options), stages: stages)
    check("retry: one supported step re-renders once with the changed option and then passes", result.outcome == .passed && result.attempts.count == 2 && seen.all == [.twoFades, .microfade],
          "entrances \(seen.all.map(\.rawValue))")
    check("retry: the failed attempt records what was applied and what has no option", result.attempts[0].appliedSteps == [.reduceGain] && result.attempts[0].unsupportedSteps == [.continuousPlacement] && !result.attempts[0].passed)
    let expected = try directRender({ var o = MashupRenderer.Options(); o.entrance = .microfade; return o }())
    let file = try MashupWAV.read(result.mixURL)
    check("retry: the mix on disk is the second attempt's render (the microfade entrance), not the first", bitIdentical(file.channels, expected.quantised) && !bitIdentical(file.channels, direct.quantised))

    // Never more than two retries, however many are asked for.
    var always = options
    always.maxRetries = 9
    let seenAlways = Bag<MashupRenderer.Options.Entrance>()
    var stubborn = fixtureStages(Counter())
    let renderAlways = stubborn.render
    stubborn.render = { input, o in seenAlways.add(o.entrance); return try renderAlways(input, o) }
    stubborn.gate = { forcedFailure($0, [.truePeak]) }
    let r2 = try MashupEngineRunner.runBlocking(try request("stubborn", options: always), stages: stubborn)
    check("retry: a gate that never passes ends gateFailed after three renders (the first and two retries), whatever maxRetries says",
          r2.outcome == .gateFailed && r2.attempts.count == 3 && seenAlways.all.count == 3 && r2.attempts[2].appliedSteps.isEmpty && r2.attempts[2].skippedSteps == [.reduceGain],
          "\(r2.attempts.count) attempts; last skipped \(r2.attempts[2].skippedSteps.map(\.rawValue))")
    var none = baseOptions
    none.maxRetries = 0
    let r3 = try MashupEngineRunner.runBlocking(try request("noretry", options: none), stages: { var s = fixtureStages(Counter()); s.gate = { forcedFailure($0, [.truePeak]) }; return s }())
    check("retry: maxRetries 0 makes one attempt", r3.attempts.count == 1 && r3.outcome == .gateFailed)

    // A planner-side adjustment re-plans.
    var planned = baseOptions
    planned.saferPlan = MashupSaferPlanMapping { step in step == .fewerHandoffs ? .init(planner: { $0.finalGuard = false }, renderer: nil) : nil }
    let planCalls = Counter()
    var s4 = fixtureStages(Counter())
    let planStage = s4.plan
    s4.plan = { a, b, o in planCalls.bump(o.finalGuard ? "guarded" : "unguarded"); return try planStage(a, b, o) }
    let renders = Counter()
    s4.gate = { r in renders.bump("gate"); return renders["gate"] == 1 ? forcedFailure(r, [.competingVoices]) : forcedFailure(r, []) }
    let r4 = try MashupEngineRunner.runBlocking(try request("replan", options: planned), stages: s4)
    check("retry: a planner option changes the plan before the next render", r4.outcome == .passed && planCalls["guarded"] == 1 && planCalls["unguarded"] == 1 && r4.attempts[0].appliedSteps == [.fewerHandoffs])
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
    check("cache: the second run's mix equals the first's sample for sample and its plan is the same to 1e-9 (an analysis read back from JSON)", sameMix && distance < 1e-9, "mix \(sameMix), plan distance \(distance)")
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

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
