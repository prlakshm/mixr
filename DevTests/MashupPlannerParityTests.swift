import Foundation

// Standalone parity harness for the two-song mashup planner (Mixr/Models/MashupPlanner.swift) against the
// round-9 Python engine — NOT part of the app target. Run from the repo root with:
//
//   Scripts/run_auto_remix_tests.sh mashup
//
// Fixtures (DevTests/Fixtures/MashupRound9) come from Scripts/export_mashup_fixtures.py: per-song analysis
// (timestamps only, no lyric text, no audio) and per-pair plans: `round9` is the shipped round-9 render's
// plan; `pythonAuto` is round 9's AUTOMATIC path (auto_job + build) for the same pair.
//
// This is a PLAN-ONLY test. AGENTS.md: a plan-only test is not an audio-quality test.

var failures = 0
var passes = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    if ok { passes += 1 } else { failures += 1 }
}
func info(_ s: String) { print("INFO  \(s)") }

let fixtureDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MIXR_MASHUP_FIXTURES"] ?? "DevTests/Fixtures/MashupRound9")

// MARK: - Reference plan (Python JSON)

struct RefTurn: Decodable {
    var block: Int
    var blocks: [Int]
    var t_in: Double
    var t_out: Double
    var why: [String]
    var gain_db: Double
}
struct RefPeak: Decodable { var t: Double; var bars: Int; var final: Double; var call_src: [Double] }
struct RefReport: Decodable {
    var turns: [RefTurn]
    var teaser_bars: Int
    var ending: String
    var end_src: [Double]
    var peak: RefPeak?
}
struct RefSection: Decodable { var label: String; var start: Int; var bars: Int; var singer: String?; var layer: String? }
struct RefClash: Decodable { var lead_block: Int; var guest_block: Int; var blocks: Int; var consonance: Double; var sour: Double; var layer: Bool? }
struct RefPlan: Decodable {
    var style: String
    var plan: [[AnyInt]]
    var semis: Int
    var lead_semis: Int
    var lead: String
    var guest: String
    var bpm: Int
    var rates: [Double]
    var guest_share: Double
    var sections: [RefSection]
    var clashes: [RefClash]
    var guest_labels: [String]
    var report: RefReport
}
/// plan rows are [lead block, [guest blocks]].
enum AnyInt: Decodable {
    case one(Int), many([Int])
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if let v = try? c.decode(Int.self) { self = .one(v) } else { self = .many(try c.decode([Int].self)) }
    }
}
struct PairFixture: Decodable {
    var name: String
    var songs: [String]
    var pinnedInPython: Bool
    var round9: RefPlan
    var pythonAuto: RefPlan?
}

func load<T: Decodable>(_ type: T.Type, _ file: String) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(contentsOf: fixtureDir.appendingPathComponent(file)))
}

func refBlocks(_ p: RefPlan) -> [(Int, [Int])] {
    p.plan.map { row in
        guard case .one(let k) = row[0], case .many(let g) = row[1] else { return (-1, []) }
        return (k, g)
    }
}

// MARK: - Comparison

/// Ear notes that pick the lead (Python EAR_LEAD) are inputs from the user, not planner data; the round-9
/// automatic path applies this one, so the test passes it the same way.
let earLead: [String: String] = ["paramore-x-tatu": "paramore-all-i-wanted"]

struct Closeness {
    var settingsMatch = 0, settingsTotal = 0
    var turnLeadBlocksShared = 0, turnLeadBlocksTotal = 0
    var guestBlocksShared = 0, guestBlocksTotal = 0
}

@discardableResult
func compare(_ name: String, _ plan: MashupPlan, _ ref: RefPlan, strict: Bool) -> Closeness {
    var c = Closeness()
    func expect(_ what: String, _ ok: Bool, _ detail: String) {
        if strict { check("\(name): \(what)", ok, detail) } else { info("\(name): \(what) \(ok ? "matches" : "DIFFERS") — \(detail)") }
    }
    let s = plan.settings
    let settings: [(String, Bool, String)] = [
        ("lead", s.lead == ref.lead, "swift \(s.lead) / python \(ref.lead)"),
        ("guest", s.guest == ref.guest, "swift \(s.guest) / python \(ref.guest)"),
        ("bpm", s.bpm == ref.bpm, "swift \(s.bpm) / python \(ref.bpm)"),
        ("style", s.style.rawValue == ref.style, "swift \(s.style.rawValue) / python \(ref.style)"),
        ("guest semis", s.guestSemis == ref.semis, "swift \(s.guestSemis) / python \(ref.semis)"),
        ("lead semis", s.leadSemis == ref.lead_semis, "swift \(s.leadSemis) / python \(ref.lead_semis)"),
        ("ending mode", plan.ending.mode.rawValue == ref.report.ending, "swift \(plan.ending.mode.rawValue) / python \(ref.report.ending)"),
    ]
    for (w, ok, d) in settings {
        c.settingsTotal += 1; if ok { c.settingsMatch += 1 }
        expect(w, ok, d)
    }
    let rb = refBlocks(ref)
    let sb = plan.turns.map { ($0.leadBlock, $0.guestBlocks) }
    let fmtB = { (x: [(Int, [Int])]) in x.map { "\($0.0):\($0.1)" }.joined(separator: " ") }
    expect("turn blocks", rb.count == sb.count && zip(rb, sb).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 },
           "swift [\(fmtB(sb))] / python [\(fmtB(rb))]")
    let refLead = Set(rb.map(\.0)), swLead = Set(sb.map(\.0))
    c.turnLeadBlocksShared = refLead.intersection(swLead).count
    c.turnLeadBlocksTotal = refLead.union(swLead).count
    let refGuest = Set(rb.flatMap(\.1)), swGuest = Set(sb.flatMap(\.1))
    c.guestBlocksShared = refGuest.intersection(swGuest).count
    c.guestBlocksTotal = refGuest.union(swGuest).count
    expect("guest labels", plan.guestLabels.map(\.rawValue) == ref.guest_labels,
           plan.guestLabels.map(\.rawValue) == ref.guest_labels ? "\(ref.guest_labels.count) blocks" : "swift \(plan.guestLabels.map(\.rawValue)) / python \(ref.guest_labels)")
    let swSec = plan.sections.map { "\($0.label.rawValue)\($0.singer == nil ? "" : "*")\($0.layer == nil ? "" : "+")" }
    let rfSec = ref.sections.map { "\($0.label)\($0.singer == nil ? "" : "*")\($0.layer == nil ? "" : "+")" }
    expect("sections (label, *front guest, +layer)", swSec == rfSec, swSec == rfSec ? "\(swSec.count) blocks" : "swift \(swSec) / python \(rfSec)")
    expect("teaser bars", plan.teaserBars == ref.report.teaser_bars, "swift \(plan.teaserBars) / python \(ref.report.teaser_bars)")
    expect("rates", plan.rates.count == 2 && zip(plan.rates, ref.rates).allSatisfy { abs($0 - $1) <= 0.0006 },
           "swift \(plan.rates.map { String(format: "%.3f", $0) }) / python \(ref.rates)")
    expect("ending source stop", abs(plan.ending.sourceEnd - ref.report.end_src[0]) <= 0.006 && abs(plan.ending.recordEnd - ref.report.end_src[1]) <= 0.006,
           String(format: "swift %.2f/%.2f / python %.2f/%.2f", plan.ending.sourceEnd, plan.ending.recordEnd, ref.report.end_src[0], ref.report.end_src[1]))
    if rb.count == sb.count && zip(rb, sb).allSatisfy({ $0.0 == $1.0 && $0.1 == $1.1 }) {
        for (t, r) in zip(plan.turns, ref.report.turns) {
            // Python reports handoffs rounded to 10 ms; ±50 ms is the parity bound.
            let dIn = abs(t.handoffIn - r.t_in), dOut = abs(t.handoffOut - r.t_out)
            expect("turn @\(t.leadBlock) handoff in", dIn <= 0.05,
                   String(format: "swift %.3f (%@) / python %.2f (%@), Δ %.0f ms", t.handoffIn, t.whyIn, r.t_in, r.why[0], dIn * 1000))
            expect("turn @\(t.leadBlock) handoff out", dOut <= 0.05,
                   String(format: "swift %.3f (%@) / python %.2f (%@), Δ %.0f ms", t.handoffOut, t.whyOut, r.t_out, r.why[1], dOut * 1000))
            expect("turn @\(t.leadBlock) handoff reasons", [t.whyIn, t.whyOut] == r.why, "swift \([t.whyIn, t.whyOut]) / python \(r.why)")
            // Voice gains are measured from the stretched render in Python and from the source envelope here.
            let dg = abs(t.gainDb - r.gain_db)
            info(String(format: "%@: turn @%d voice gain swift %+.2f dB / python %+.1f dB (Δ %.2f dB)", name, t.leadBlock, t.gainDb, r.gain_db, dg))
            expect("turn @\(t.leadBlock) voice gain within 1 dB", dg <= 1.0, String(format: "Δ %.2f dB", dg))
        }
        let rc = ref.clashes.filter { $0.layer != true }
        for (t, r) in zip(plan.turns, rc) {
            expect("turn @\(t.leadBlock) consonance", abs(t.consonance - r.consonance) <= 0.0015 && abs(t.sour - r.sour) <= 0.0015,
                   String(format: "swift %.4f/%.4f / python %.3f/%.3f", t.consonance, t.sour, r.consonance, r.sour))
        }
    }
    let refLayers = ref.clashes.filter { $0.layer == true }.map { "\($0.lead_block)<-\($0.guest_block)x\($0.blocks)" }
    let swLayers = plan.backgroundLayers.map { "\($0.leadBlock)<-\($0.guestBlock)x\($0.blocks)" }
    expect("background layers", refLayers == swLayers, "swift \(swLayers) / python \(refLayers)")
    if let p = ref.report.peak {
        let ok = plan.peak.map { abs($0.t - p.t) <= 0.006 && $0.bars == p.bars && abs($0.final - p.final) <= 0.006
            && abs($0.callSource[0] - p.call_src[0]) <= 0.006 } ?? false
        expect("peak moment", ok, "swift \(plan.peak.map { String(format: "%.2f+%d bars, call %.2f", $0.t, $0.bars, $0.callSource[0]) } ?? "none") / python \(String(format: "%.2f+%d bars, call %.2f", p.t, p.bars, p.call_src[0]))")
    } else {
        expect("peak moment", plan.peak == nil, "swift \(plan.peak == nil ? "none" : "present") / python none")
    }
    expect("guest share", abs(plan.guestShare - ref.guest_share) <= 0.0006, String(format: "swift %.3f / python %.3f", plan.guestShare, ref.guest_share))
    return c
}

// MARK: - 1. Fixtures load and carry no lyric text

let pairNames = ["baby-x-oops", "cut-x-stupid", "levitating-x-blinding-lights", "levitating-x-watermelon-sugar",
                 "heat-waves-x-good-4-u", "paramore-x-tatu"]
var songs: [String: MashupSongAnalysis] = [:]
var pairs: [PairFixture] = []
do {
    for name in pairNames {
        let p = try load(PairFixture.self, "\(name).pair.json")
        pairs.append(p)
        for id in p.songs where songs[id] == nil { songs[id] = try load(MashupSongAnalysis.self, "\(id).song.json") }
    }
    check("fixtures load (\(pairs.count) pairs, \(songs.count) songs)", pairs.count == 6 && songs.count == 11)
} catch {
    check("fixtures load", false, "\(error)")
}
do {
    let files = try FileManager.default.contentsOfDirectory(at: fixtureDir, includingPropertiesForKeys: nil)
    var leaked: [String] = []
    for f in files where f.pathExtension == "json" {
        let text = try String(contentsOf: f, encoding: .utf8)
        if text.contains("\"word\"") || text.contains("turn_text") || text.contains("\"text\"") { leaked.append(f.lastPathComponent) }
    }
    check("fixtures carry no lyric text", leaked.isEmpty, leaked.joined(separator: ", "))
} catch {
    check("fixtures carry no lyric text", false, "\(error)")
}
for (id, s) in songs.sorted(by: { $0.key < $1.key }) {
    if s.wordTimes.count != s.wordEndsLine.count || s.fineChroma.vocals.values.count != 12 * s.fineChroma.steps
        || s.vocalEnvelope.monoDb.values.count != s.vocalEnvelope.frames {
        check("\(id) fixture shapes", false)
    }
}
// The analysis is Codable so a sidecar can feed it: a round trip keeps every value.
if let lev = songs["levitating"] {
    do {
        let back = try JSONDecoder().decode(MashupSongAnalysis.self, from: JSONEncoder().encode(lev))
        let same = back.bars.count == lev.bars.count && back.wordTimes == lev.wordTimes && back.hooks == lev.hooks
            && back.fineChroma.vocals.values == lev.fineChroma.vocals.values
            && back.vocalEnvelope.kWeightedPowerDb.values == lev.vocalEnvelope.kWeightedPowerDb.values
            && zip(back.bars, lev.bars).allSatisfy { $0.t == $1.t && $0.rms == $1.rms && $0.voc == $1.voc }
        check("analysis survives a Codable round trip", same)
    } catch {
        check("analysis survives a Codable round trip", false, "\(error)")
    }
}

// MARK: - 2. Parity with round 9's automatic path (all six pairs)

var closeness: [(String, Closeness)] = []
for p in pairs {
    guard let a = songs[p.songs[0]], let b = songs[p.songs[1]] else { continue }
    let plan: MashupPlan
    do {
        plan = try MashupPlanner.plan(a, b, options: .init(leadOverride: earLead[p.name]))
    } catch {
        check("\(p.name): plans", false, "\(error)")
        continue
    }
    info("\(p.name): lead — \(plan.settings.leadNote.reason) [conf \(String(format: "%.2f", plan.settings.leadNote.confidence))]")
    info("\(p.name): style — \(plan.settings.styleNote.reason) [conf \(String(format: "%.2f", plan.settings.styleNote.confidence))]")
    info("\(p.name): key — \(plan.settings.keyNote.reason); ending — \(plan.ending.note.reason) [conf \(String(format: "%.2f", plan.ending.note.confidence))]")
    if p.pinnedInPython {
        if let auto = p.pythonAuto {
            compare("\(p.name) [vs python auto]", plan, auto, strict: true)
        } else {
            check("\(p.name): python auto reference present", false, "re-run export_mashup_fixtures.py auto-ref + pairs")
        }
        // The shipped round-9 render of this pair is hand-pinned: report how close the automatic plan lands.
        let c = compare("\(p.name) [vs shipped pinned]", plan, p.round9, strict: false)
        closeness.append((p.name, c))
    } else {
        compare("\(p.name) [vs shipped round 9]", plan, p.round9, strict: true)
        if let auto = p.pythonAuto {
            // The shipped render of an automatic pair IS round 9's automatic path; the re-run must agree.
            check("\(p.name): python auto re-run reproduces the shipped plan",
                  auto.plan.count == p.round9.plan.count && auto.report.ending == p.round9.report.ending
                    && zip(auto.report.turns, p.round9.report.turns).allSatisfy { $0.t_in == $1.t_in && $0.t_out == $1.t_out })
        }
    }
    for t in plan.turns {
        if t.note.reason.isEmpty || !(0...1).contains(t.note.confidence) { check("\(p.name): turn notes carry reason + confidence", false) }
    }
    check("\(p.name): every decision carries a reason and a confidence",
          [plan.settings.leadNote, plan.settings.tempoNote, plan.settings.keyNote, plan.settings.styleNote, plan.ending.note]
            .allSatisfy { !$0.reason.isEmpty && (0...1).contains($0.confidence) })
}
for (name, c) in closeness {
    info("\(name): automatic plan vs shipped pinned plan — settings \(c.settingsMatch)/\(c.settingsTotal) match; "
         + "turn start blocks shared \(c.turnLeadBlocksShared)/\(c.turnLeadBlocksTotal); guest blocks shared \(c.guestBlocksShared)/\(c.guestBlocksTotal)")
}

// MARK: - 3. Voice-driven ending (rule 25)

/// A deterministic, copyright-free song: 60 bars of 2 s at 120 BPM, words every 0.5 s until 100 s,
/// a vocal stem that keeps singing (−12 dB) until `voiceUntil`, then silence.
func syntheticSong(duration: Double, wordsUntil: Double, voiceUntil: Double) -> MashupSongAnalysis {
    let barS = 2.0
    let nbars = Int(duration / barS)
    let bars = (0..<nbars).map { i in
        MashupBar(t: Double(i) * barS, dur: barS, rms: MashupStemLevels(vocals: 0.1, drums: 0.1, bass: 0.1, other: 0.1),
                  words: Double(i) * barS < wordsUntil ? 4 : 0, vact: Double(i) * barS < voiceUntil ? 1 : 0,
                  voc: [Double](repeating: 0.5, count: 12), harm: [Double](repeating: 0.5, count: 12))
    }
    let words = Array(stride(from: 0.5, to: wordsUntil, by: 0.5))
    let frames = Int(duration / 0.01)
    let env = (0..<frames).map { Double($0) * 0.01 < voiceUntil ? -12.0 : -180.0 }
    let chroma = MashupPackedFloats([Float](repeating: 0.5, count: nbars * 8 * 12))
    return MashupSongAnalysis(
        schema: 1, id: "synthetic", provenance: ["source": "deterministic synthetic fixture"], duration: duration, barSeconds: barS,
        bpm: 120, gridConfidence: 1, key: nil, lyricCoverage: 0.6, hooks: [], bars: bars, wordTimes: words,
        wordEndsLine: words.map { _ in false },
        fineChroma: MashupFineChroma(stepsPerBar: 8, steps: nbars * 8, vocals: chroma, harmony: chroma,
                                     weight: MashupPackedFloats([Float](repeating: 0.1, count: nbars * 8))),
        vocalEnvelope: MashupVocalEnvelope(hop: 0.01, frames: frames, monoDb: MashupPackedDecibels(env),
                                           stereoPowerDb: MashupPackedDecibels(env), kWeightedPowerDb: MashupPackedDecibels(env),
                                           samplePeakRefDb: -10),
        vocalTimbre: nil)
}

do {
    // Transcript ends at 100 s; the voice keeps singing to 112 s; the plan stops at 108 s; the record ends at 114 s.
    let s = syntheticSong(duration: 114, wordsUntil: 100, voiceUntil: 112)
    let fixed = MashupPlanner.endingDecision(s, srcEnd: 108, rate: 1, bar: 2, bodyEnd: 200, voiceDriven: true)
    let preFix = MashupPlanner.endingDecision(s, srcEnd: 108, rate: 1, bar: 2, bodyEnd: 200, voiceDriven: false)
    check("synthetic: voice past the stop, record ends within 4 bars → play_out", fixed.mode == .playOut && fixed.voiceDriven,
          "got \(fixed.mode.rawValue)")
    check("synthetic: pre-fix (transcript-only) logic rings instead — the round-9 bug", preFix.mode == .ring, "got \(preFix.mode.rawValue)")

    // Same, but the record runs on long after the stop: the band fades and the line finishes.
    let long = syntheticSong(duration: 200, wordsUntil: 100, voiceUntil: 112)
    let fixedFade = MashupPlanner.endingDecision(long, srcEnd: 108, rate: 1, bar: 2, bodyEnd: 200, voiceDriven: true)
    let preFade = MashupPlanner.endingDecision(long, srcEnd: 108, rate: 1, bar: 2, bodyEnd: 200, voiceDriven: false)
    check("synthetic: voice past the stop, record runs on → fade", fixedFade.mode == .fade, "got \(fixedFade.mode.rawValue)")
    check("synthetic: fade lets the line in progress finish (voice to its next breath)",
          fixedFade.outputEnd > 200, String(format: "line ends %.2f s after the body", fixedFade.outputEnd - 200))
    check("synthetic: pre-fix logic rings instead", preFade.mode == .ring, "got \(preFade.mode.rawValue)")

    // Control: voice and transcript both end before the stop → ring either way.
    let quiet = syntheticSong(duration: 200, wordsUntil: 100, voiceUntil: 101)
    check("synthetic control: silent voice past the stop → ring",
          MashupPlanner.endingDecision(quiet, srcEnd: 108, rate: 1, bar: 2, bodyEnd: 200, voiceDriven: true).mode == .ring)
}

// The real case rule 25 fixed: Cut To The Feeling, stopping at round 9's planned source stop.
if let cut = songs["cut-to-the-feeling"], let pair = pairs.first(where: { $0.name == "cut-x-stupid" }) {
    let r = pair.round9
    let bar = 240.0 / Double(r.bpm)
    let srcEnd = r.report.end_src[0]
    let fixed = MashupPlanner.endingDecision(cut, srcEnd: srcEnd, rate: r.rates[0], bar: bar, bodyEnd: 0, voiceDriven: true)
    let preFix = MashupPlanner.endingDecision(cut, srcEnd: srcEnd, rate: r.rates[0], bar: bar, bodyEnd: 0, voiceDriven: false)
    let wordsLeft = cut.wordTimes.filter { $0 >= srcEnd - 0.05 }.count
    check("Cut To The Feeling: transcript has no word after the stop", wordsLeft == 0, "\(wordsLeft) words")
    check("Cut To The Feeling: voice-driven ending plays out like round 9", fixed.mode == .playOut && fixed.voiceDriven,
          "got \(fixed.mode.rawValue); round 9 \(r.report.ending)")
    check("Cut To The Feeling: pre-fix logic rings (the 'feeling' cut-off)", preFix.mode == .ring, "got \(preFix.mode.rawValue)")
}

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
