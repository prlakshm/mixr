import Foundation

// Standalone parity harness for the two-song mashup planner (Mixr/Models/MashupPlanner.swift) against the
// Python engine's automatic path (portfolio-engine/work/auto1) — NOT part of the app target. Run from the repo
// root with:
//
//   Scripts/run_auto_remix_tests.sh mashup
//
// Fixtures (DevTests/Fixtures/MashupAuto1) come from Scripts/export_mashup_fixtures.py: per-song analysis
// (timestamps only, no lyric text, no audio) and per-pair plans. `python` is the plan auto1 rendered through
// auto_job, with the picker's own notes and the ending measurements; `approved` is the hand-set round-9 render
// (a closeness report only — the pins are not a parity target and the planner never reads them).
//
// Section 3 holds rule tests on synthetic, copyright-free fixtures; each shows the pre-Dec-2 (round 9) rule
// failing where the new rule changes the answer. The old rules live in this file, not in the planner.
//
// This is a PLAN-ONLY test. AGENTS.md: a plan-only test is not an audio-quality test.

var failures = 0
var passes = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    if ok { passes += 1 } else { failures += 1 }
}
func info(_ s: String) { print("INFO  \(s)") }
func f2(_ x: Double) -> String { String(format: "%.2f", x) }
func f3(_ x: Double) -> String { String(format: "%.3f", x) }

let fixtureDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MIXR_MASHUP_FIXTURES"] ?? "DevTests/Fixtures/MashupAuto1")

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
    var voice_fades: Bool?
    var end_src: [Double]
    var peak: RefPeak?
}
struct RefSection: Decodable { var label: String; var start: Int; var bars: Int; var singer: String?; var layer: String? }
struct RefClash: Decodable { var lead_block: Int; var guest_block: Int; var blocks: Int; var consonance: Double; var sour: Double; var layer: Bool? }
struct RefAuto: Decodable {
    var key_fit: Double
    var key_sour: Double
    var climax_db: [Double]
    var chorus_blocks: [Int]
    var tempos: [Double]
    var stretch: Double
    var switch_because: String?
    var lead_because: String
    var tempo_because: String
    var key_because: String
    var weak_match: [String]
    var a_turn: Int
    var chorus_only: Bool
    var early_layer: Bool
    var b_start: Int?
}
struct RefEndingMeasures: Decodable {
    var final_block: Int?
    var record_stop: [Double]?
    var in_front_after: Double?
    var t_cut: Double?
    var line_through: Double?
    var last_voice: Double
}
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
    var auto: RefAuto?
    var ending_measures: RefEndingMeasures?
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
    var python: RefPlan
    var approved: RefPlan?
    var approvedOnOtherAnalysis: Bool
}

/// The phone-ready set (code free-stack, Spleeter stems, on-device-style analysis): run with the three section
/// guards and `firstPickedLeads` on.
let fixtureDir2 = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MIXR_MASHUP_FIXTURES2"]
                      ?? fixtureDir.deletingLastPathComponent().appendingPathComponent("MashupAuto2").path)

func load<T: Decodable>(_ type: T.Type, _ file: String, in dir: URL? = nil) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(contentsOf: (dir ?? fixtureDir).appendingPathComponent(file)))
}

func refBlocks(_ p: RefPlan) -> [(Int, [Int])] {
    p.plan.map { row in
        guard case .one(let k) = row[0], case .many(let g) = row[1] else { return (-1, []) }
        return (k, g)
    }
}

// MARK: - Comparison with the automatic Python result

/// Ear notes that pick the lead (Python EAR_LEAD) are the user's input, not planner data; auto1's automatic path
/// applies this one, so the test passes it the same way.
let earLead: [String: String] = ["paramore-x-tatu": "paramore-all-i-wanted"]

func compare(_ name: String, _ plan: MashupPlan, _ ref: RefPlan) {
    let s = plan.settings
    func expect(_ what: String, _ ok: Bool, _ detail: String) { check("\(name): \(what)", ok, detail) }
    expect("lead", s.lead == ref.lead, "swift \(s.lead) / python \(ref.lead)")
    expect("guest", s.guest == ref.guest, "swift \(s.guest) / python \(ref.guest)")
    expect("bpm", s.bpm == ref.bpm, "swift \(s.bpm) / python \(ref.bpm)")
    expect("style", s.style.rawValue == ref.style, "swift \(s.style.rawValue) / python \(ref.style)")
    expect("key moves (guest, lead)", s.guestSemis == ref.semis && s.leadSemis == ref.lead_semis,
           "swift \(s.guestSemis)/\(s.leadSemis) / python \(ref.semis)/\(ref.lead_semis)")
    if let a = ref.auto {
        expect("lead because", s.leadBecause == a.lead_because, "swift \(s.leadBecause) / python \(a.lead_because)")
        expect("tempo because", s.tempoBecause == a.tempo_because, "swift \(s.tempoBecause) / python \(a.tempo_because)")
        expect("key because", s.keyBecause == a.key_because, "swift \(s.keyBecause) / python \(a.key_because)")
        expect("switch because", s.switchBecause == a.switch_because, "swift \(s.switchBecause ?? "none") / python \(a.switch_because ?? "none")")
        expect("weak match", s.weakMatch == a.weak_match, "swift \(s.weakMatch) / python \(a.weak_match)")
        expect("chorus blocks", s.chorusBlocks == a.chorus_blocks, "swift \(s.chorusBlocks) / python \(a.chorus_blocks)")
        expect("turn shape (a_turn, chorus_only, b_start, no early layer)",
               s.aTurn == a.a_turn && s.chorusOnly == a.chorus_only && s.guestStartBlock == a.b_start && !a.early_layer,
               "swift \(s.aTurn)/\(s.chorusOnly)/\(s.guestStartBlock.map(String.init) ?? "none") / python \(a.a_turn)/\(a.chorus_only)/\(a.b_start.map(String.init) ?? "none")")
        // Python rounds key_fit/key_sour to 3 places, climax to 0.1 dB, stretch to 3 places, tempos to 0.1.
        expect("key fit over the planned turns", abs(s.keyFit - a.key_fit) <= 0.0015 && abs(s.keySour - a.key_sour) <= 0.0015,
               "swift \(f3(s.keyFit))/\(f3(s.keySour)) / python \(a.key_fit)/\(a.key_sour)")
        expect("climax, stretch, tempos",
               zip(s.climaxDb, a.climax_db).allSatisfy { abs($0 - $1) <= 0.051 } && abs(s.stretchNeeded - a.stretch) <= 0.0006
                && zip(s.tempos, a.tempos).allSatisfy { abs($0 - $1) <= 0.051 },
               "swift \(s.climaxDb.map(f2)) \(f3(s.stretchNeeded)) \(s.tempos.map(f2)) / python \(a.climax_db) \(a.stretch) \(a.tempos)")
    } else {
        check("\(name): python picker notes present", false, "re-run export_mashup_fixtures.py pairs")
    }
    let rb = refBlocks(ref)
    let sb = plan.turns.map { ($0.leadBlock, $0.guestBlocks) }
    let fmtB = { (x: [(Int, [Int])]) in x.map { "\($0.0):\($0.1)" }.joined(separator: " ") }
    let sameBlocks = rb.count == sb.count && zip(rb, sb).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    expect("turn blocks", sameBlocks, "swift [\(fmtB(sb))] / python [\(fmtB(rb))]")
    expect("guest labels", plan.guestLabels.map(\.rawValue) == ref.guest_labels,
           plan.guestLabels.map(\.rawValue) == ref.guest_labels ? "\(ref.guest_labels.count) blocks" : "swift \(plan.guestLabels.map(\.rawValue)) / python \(ref.guest_labels)")
    let swSec = plan.sections.map { "\($0.label.rawValue)\($0.singer == nil ? "" : "*")\($0.layer == nil ? "" : "+")" }
    let rfSec = ref.sections.map { "\($0.label)\($0.singer == nil ? "" : "*")\($0.layer == nil ? "" : "+")" }
    expect("sections (label, *front guest, +layer)", swSec == rfSec, swSec == rfSec ? "\(swSec.count) blocks" : "swift \(swSec) / python \(rfSec)")
    expect("teaser bars", plan.teaserBars == ref.report.teaser_bars, "swift \(plan.teaserBars) / python \(ref.report.teaser_bars)")
    expect("rates", plan.rates.count == 2 && zip(plan.rates, ref.rates).allSatisfy { abs($0 - $1) <= 0.0006 },
           "swift \(plan.rates.map(f3)) / python \(ref.rates)")
    if sameBlocks {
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
        for (t, r) in zip(plan.turns, ref.clashes.filter { $0.layer != true }) {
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
    // The ending.
    let e = plan.ending
    expect("ending mode", e.mode.rawValue == ref.report.ending, "swift \(e.mode.rawValue) / python \(ref.report.ending)")
    expect("voice fades", e.voiceFades == (ref.report.voice_fades ?? false), "swift \(e.voiceFades) / python \(ref.report.voice_fades ?? false)")
    expect("ending source stop", abs(e.sourceEnd - ref.report.end_src[0]) <= 0.006 && abs(e.recordEnd - ref.report.end_src[1]) <= 0.006,
           String(format: "swift %.2f/%.2f / python %.2f/%.2f", e.sourceEnd, e.recordEnd, ref.report.end_src[0], ref.report.end_src[1]))
    if let m = ref.ending_measures {
        // A record stop is found on 50 ms frames: allow one frame.
        let stopOK: Bool
        switch (e.recordStop, m.record_stop) {
        case (nil, nil): stopOK = true
        case (let a?, let b?): stopOK = abs(a[0] - b[0]) <= 0.051 && abs(a[1] - b[1]) <= 0.051
        default: stopOK = false
        }
        expect("record stop span (rule 34)", stopOK,
               "swift \(e.recordStop.map { $0.map(f2) } ?? []) / python \(m.record_stop.map { $0.map(f2) } ?? [])")
        if let pf = m.in_front_after, let sf = e.inFrontAfter {
            expect("singer in front after the stop", abs(pf - sf) <= 0.1, "swift \(f2(sf)) s / python \(f2(pf)) s")
        }
        if let pc = m.t_cut {
            expect("cut time", e.cutTime.map { abs($0 - pc) <= 0.06 } ?? false, "swift \(e.cutTime.map(f3) ?? "none") / python \(f3(pc))")
        }
        if e.mode == .fade {
            let pyThrough = m.line_through
            let swThrough = e.sungEndSource
            let ok = (pyThrough == nil && swThrough == nil) || (pyThrough != nil && swThrough != nil && abs(pyThrough! - swThrough!) <= 0.02)
            expect("line in progress at the fade (rule 28)", ok, "swift \(swThrough.map(f3) ?? "voice fades") / python \(pyThrough.map(f3) ?? "voice fades")")
        }
    }
    // Declared edit points (rules 26, 27).
    let seam = plan.editPoints.first { $0.kind == .loopSeam }
    expect("loop seam declared 8 bars before the body", seam.map { abs($0.time - 2 * plan.barSeconds) < 1e-9 && $0.fadeSeconds == 0.005 } ?? false,
           "seam at \(seam.map { f3($0.time) } ?? "none") s")
    let join = plan.editPoints.first { $0.kind == .bodyJoin }
    let needsJoin = e.mode == .playOut || e.mode == .fade
    expect("body join declared exactly when something follows the body", needsJoin == (join != nil)
           && (join.map { abs($0.time - e.bodyEnd) < 1e-9 && abs($0.regionStart - (e.bodyEnd - 0.03)) < 1e-9 } ?? true),
           join.map { "join \(f3($0.regionStart))–\(f3($0.regionEnd)) s" } ?? "no join (\(e.mode.rawValue))")
}

/// How close the automatic plan lands to the hand-set approved render (report only).
func closeness(_ name: String, _ plan: MashupPlan, _ ap: RefPlan, otherAnalysis: Bool) {
    let s = plan.settings
    let settings = [("lead", s.lead == ap.lead), ("style", s.style.rawValue == ap.style), ("bpm", s.bpm == ap.bpm),
                    ("key", s.guestSemis == ap.semis && s.leadSemis == ap.lead_semis)]
    let matched = settings.filter(\.1).map(\.0), missed = settings.filter { !$0.1 }.map(\.0)
    var text = "\(name): automatic vs approved — settings \(matched.count)/4 match"
    if !missed.isEmpty { text += " (differs: \(missed.joined(separator: ", ")))" }
    if otherAnalysis {
        text += "; arrangement not comparable (approved plan used another analysis)"
    } else if s.lead == ap.lead {
        let rb = refBlocks(ap), sb = plan.turns.map { ($0.leadBlock, $0.guestBlocks) }
        let same = rb.count == sb.count && zip(rb, sb).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        let refGuest = Set(rb.flatMap(\.1)), swGuest = Set(sb.flatMap(\.1))
        text += same ? "; turns identical" : "; guest blocks shared \(refGuest.intersection(swGuest).count)/\(refGuest.union(swGuest).count)"
        text += "; ending \(plan.ending.mode.rawValue) vs \(ap.report.ending)"
    }
    info(text)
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
    var leaked: [String] = [], scanned = 0
    for dir in [fixtureDir, fixtureDir2] {
        for f in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) where f.pathExtension == "json" {
            let text = try String(contentsOf: f, encoding: .utf8)
            scanned += 1
            if text.contains("\"word\"") || text.contains("turn_text") || text.contains("\"text\"") { leaked.append(f.lastPathComponent) }
        }
    }
    check("fixtures carry no lyric text (both folders, \(scanned) files)", leaked.isEmpty && scanned >= 34, leaked.joined(separator: ", "))
} catch {
    check("fixtures carry no lyric text", false, "\(error)")
}
for (id, s) in songs.sorted(by: { $0.key < $1.key }) {
    if s.wordTimes.count != s.wordEndsLine.count || s.fineChroma.vocals.values.count != 12 * s.fineChroma.steps
        || s.vocalEnvelope.monoDb.values.count != s.vocalEnvelope.frames || s.recordLevel?.powerDb.values.count != s.recordLevel?.frames
        || s.recordLevel == nil {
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
            && back.recordLevel?.powerDb.values == lev.recordLevel?.powerDb.values
            && zip(back.bars, lev.bars).allSatisfy { $0.t == $1.t && $0.rms == $1.rms && $0.voc == $1.voc }
        check("analysis survives a Codable round trip", same)
    } catch {
        check("analysis survives a Codable round trip", false, "\(error)")
    }
}

// MARK: - 2. Parity with the automatic Python result (all six pairs)

for p in pairs {
    guard let a = songs[p.songs[0]], let b = songs[p.songs[1]] else { continue }
    let plan: MashupPlan
    do {
        // The MashupAuto1 fixtures were produced without the Dec 4 additions: guards and key tie-break off.
        var o = MashupPlanner.Options.auto1
        o.leadOverride = earLead[p.name]
        plan = try MashupPlanner.plan(a, b, options: o)
    } catch {
        check("\(p.name): plans", false, "\(error)")
        continue
    }
    let st = plan.settings
    info("\(p.name): lead — \(st.leadNote.reason) [conf \(f2(st.leadNote.confidence))]")
    info("\(p.name): style — \(st.styleNote.reason) [conf \(f2(st.styleNote.confidence))]")
    info("\(p.name): tempo — \(st.tempoNote.reason); key — \(st.keyNote.reason)")
    info("\(p.name): ending — \(plan.ending.note.reason) [conf \(f2(plan.ending.note.confidence))]")
    compare("\(p.name)", plan, p.python)
    for t in plan.turns where t.note.reason.isEmpty || !(0...1).contains(t.note.confidence) {
        check("\(p.name): turn @\(t.leadBlock) note carries reason + confidence", false)
    }
    check("\(p.name): every decision carries a reason and a confidence",
          [st.leadNote, st.tempoNote, st.keyNote, st.styleNote, plan.ending.note]
            .allSatisfy { !$0.reason.isEmpty && (0...1).contains($0.confidence) })
    if let ap = p.approved { closeness(p.name, plan, ap, otherAnalysis: p.approvedOnOtherAnalysis) }
}

// MARK: - 2b. Parity with the phone-ready set (MashupAuto2: free-stack, Spleeter stems, first-picked lead)

var songs2: [String: MashupSongAnalysis] = [:]
var pairs2: [PairFixture] = []
do {
    for name in pairNames {
        let p = try load(PairFixture.self, "\(name).pair.json", in: fixtureDir2)
        pairs2.append(p)
        for id in p.songs where songs2[id] == nil { songs2[id] = try load(MashupSongAnalysis.self, "\(id).song.json", in: fixtureDir2) }
    }
    check("Auto2 fixtures load (\(pairs2.count) pairs, \(songs2.count) songs)", pairs2.count == 6 && songs2.count == 11)
    // The analysis carries the measured fields the planner's new rules read.
    check("Auto2 songs carry key margin, artist and title",
          songs2.values.allSatisfy { $0.keyMargin != nil && $0.artist != nil && $0.title != nil },
          "\(songs2.values.filter { $0.keyMargin == nil || $0.artist == nil || $0.title == nil }.map(\.id))")
} catch {
    check("Auto2 fixtures load", false, "\(error)")
}
for p in pairs2 {
    guard let a = songs2[p.songs[0]], let b = songs2[p.songs[1]] else { continue }
    let plan: MashupPlan
    do {
        // All three guards on (the default) and the first song picked leads, as the fixtures were produced.
        var o = MashupPlanner.Options()
        o.firstPickedLeads = true
        plan = try MashupPlanner.plan(a, b, options: o)
    } catch {
        check("Auto2 \(p.name): plans", false, "\(error)")
        continue
    }
    let st = plan.settings
    info("Auto2 \(p.name): lead — \(st.leadNote.reason); style — \(st.styleNote.reason)")
    info("Auto2 \(p.name): key — \(st.keyNote.reason)")
    compare("Auto2 \(p.name)", plan, p.python)
    check("Auto2 \(p.name): every decision carries a reason and a confidence",
          [st.leadNote, st.tempoNote, st.keyNote, st.styleNote, plan.ending.note]
            .allSatisfy { !$0.reason.isEmpty && (0...1).contains($0.confidence) })
    check("Auto2 \(p.name): approved plan is null (hand-set plans do not line up)", p.approved == nil)
}

// MARK: - 3. Rule tests on synthetic, copyright-free fixtures

// The pre-Dec-2 (round 9) rules, kept here only to show where they fail.
enum Round9 {
    /// Lead: min(grid, section confidence) first, so a missing title hook (section confidence 0.5) cost the lead.
    static func leadSwap(_ a: MashupSongShape, _ b: MashupSongShape) -> Bool {
        let ta = min(a.song.gridConfidence, a.sectionConfidence), tb = min(b.song.gridConfidence, b.sectionConfidence)
        return tb > ta + 0.05 || (abs(tb - ta) <= 0.05 && MashupPlanner.climaxDb(b) > MashupPlanner.climaxDb(a))
    }
    /// Tempo: always the geometric mean.
    static func tempo(_ ea: Double, _ eb: Double) -> Int { Int(sqrt(ea * eb).rounded(.toNearestOrEven)) }
    /// Key: the most consonant move, key names ignored.
    static func keyMove(_ fits: [MashupKeyFit]) -> Int {
        var best = fits[0]
        for f in fits.dropFirst() where f.consonance - 0.015 * Double(abs(f.move)) > best.consonance - 0.015 * Double(abs(best.move)) { best = f }
        return best.move
    }
    /// Ending: no record-stop rule.
    static func endingMode(_ c: MashupPlanner.EndingContext) -> MashupEndingMode {
        let s = c.song
        var left = MashupPlanner.wordSpans(s).contains { $0.0 >= c.sourceEnd - 0.05 }
        if !left && MashupPlanner.lastVoice(s, until: s.duration) > c.sourceEnd + 0.1 { left = true }
        if left && (s.duration - c.sourceEnd) / c.rate <= 4 * c.bar { return .playOut }
        return left ? .fade : .ring
    }
    /// The line at a fade: the voice ran to its next breath within two bars, else to the end of the window — where
    /// it was cut.
    static func lineThrough(_ s: MashupSongAnalysis, _ srcT: Double, maxS: Double) -> Double {
        for l in MashupPlanner.lines(s, hooks: []) where l.start < srcT && srcT < l.end {
            return l.end - srcT <= maxS ? l.end : srcT
        }
        let env = s.vocalEnvelope.monoDb.values
        let i0 = Int(srcT / 0.01), i1 = min(Int((srcT + maxS) / 0.01), env.count)
        guard i1 - i0 > 1 else { return srcT }
        let on = (i0..<i1).map { env[$0] > s.vocalEnvelope.samplePeakRefDb - 30 }
        guard on.prefix(5).contains(true) else { return srcT }
        var gap = 0
        for (k, v) in on.enumerated() {
            gap = v ? 0 : gap + 1
            if gap >= 25 { return srcT + Double(k - 24) * 0.01 }
        }
        return srcT + Double(on.count) * 0.01
    }
}

/// A synthetic song: 4-bar blocks from a pattern ("i" intro, "v" verse, "c" chorus), deterministic chroma (C-E-G
/// in choruses, D-F-A in verses), louder choruses, four words a sung bar. With `hooks` the title is "heard" at every
/// chorus block; without, the chorus must be inferred from repetition (the case Whisper's misheard titles create).
func synthSong(id: String, bpm: Double = 120, grid: Double = 1, pattern: String, hooks: Bool, timbre: Double,
               key: MashupKey = MashupKey(pitchClass: 0, mode: "maj", confidence: 0.8), duration: Double? = nil,
               voice: ((Double) -> Double)? = nil, record: ((Double) -> Double)? = nil, wordsUntil: Double? = nil) -> MashupSongAnalysis {
    let barS = 240 / bpm
    let blocks = Array(pattern)
    let nb = blocks.count * 4
    let total = duration ?? Double(nb) * barS
    let chorus: [Double] = [1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0], verse: [Double] = [0, 0, 1, 0, 0, 1, 0, 0, 0, 1, 0, 0]
    let bars = (0..<nb).map { i -> MashupBar in
        let kind = blocks[i / 4]
        let lv = kind == "c" ? 0.2 : kind == "v" ? 0.1 : 0.02
        let t = Double(i) * barS
        let sung = kind != "i" && (wordsUntil.map { t < $0 } ?? true)
        return MashupBar(t: t, dur: barS, rms: MashupStemLevels(vocals: lv, drums: lv, bass: lv, other: lv), words: sung ? 4 : 0,
                         vact: kind == "i" ? 0 : 1, voc: kind == "c" ? chorus : verse, harm: kind == "c" ? chorus : verse)
    }
    let hookTimes = hooks ? (0..<blocks.count).filter { blocks[$0] == "c" }.map { Double($0 * 4) * barS + 0.1 } : []
    var words: [Double] = []
    for i in 0..<nb where bars[i].words > 0 { for q in 0..<4 { words.append(bars[i].t + Double(q) * barS / 4 + 0.05) } }
    let frames = Int(total / 0.01)
    let defaultVoice = { (t: Double) -> Double in
        let i = min(Int(t / barS), nb - 1)
        return i < nb && blocks[i / 4] != "i" ? -12 : -90
    }
    let env = (0..<frames).map { (voice ?? defaultVoice)(Double($0) * 0.01) }
    let rec = (0..<frames).map { (record ?? { _ in -20 })(Double($0) * 0.01) }
    let chroma = MashupPackedFloats((0..<(nb * 8 * 12)).map { Float(($0 % 12 == 0 || $0 % 12 == 4 || $0 % 12 == 7) ? 1 : 0.1) })
    return MashupSongAnalysis(
        schema: 2, id: id, provenance: ["source": "deterministic synthetic fixture"], duration: total, barSeconds: barS, bpm: bpm,
        gridConfidence: grid, key: key, lyricCoverage: 0.9, hooks: hookTimes, bars: bars, wordTimes: words,
        wordEndsLine: words.map { _ in false },
        fineChroma: MashupFineChroma(stepsPerBar: 8, steps: nb * 8, vocals: chroma, harmony: chroma,
                                     weight: MashupPackedFloats([Float](repeating: 0.1, count: nb * 8))),
        vocalEnvelope: MashupVocalEnvelope(hop: 0.01, frames: frames, monoDb: MashupPackedDecibels(env), stereoPowerDb: MashupPackedDecibels(env),
                                           kWeightedPowerDb: MashupPackedDecibels(env), samplePeakRefDb: -10),
        recordLevel: MashupLevelEnvelope(hop: 0.01, frames: frames, powerDb: MashupPackedDecibels(rec)),
        vocalTimbre: MashupVocalTimbre(mean: [Double](repeating: timbre, count: 20), std: [Double](repeating: 1, count: 20)))
}

// 3a. Rule 30: a title hook the transcript missed no longer costs a song the lead.
do {
    let noTitle = synthSong(id: "more-chorus-no-title", bpm: 120, pattern: "vvccvvccvvcccc", hooks: false, timbre: 0)
    let titled = synthSong(id: "less-chorus-titled", bpm: 118, pattern: "vvccvvcc", hooks: true, timbre: 5)
    let A = try MashupPlanner.shape(noTitle), B = try MashupPlanner.shape(titled)
    check("synthetic lead: the untitled song's chorus is inferred (section confidence 0.5) and the titled one's is not",
          A.chorusInferred && A.sectionConfidence == 0.5 && !B.chorusInferred && B.sectionConfidence == 1,
          "\(A.chorusBlocks) vs \(B.chorusBlocks) chorus blocks; confidence \(A.sectionConfidence) vs \(B.sectionConfidence)")
    let (settings, _, _) = try MashupPlanner.autoSettings(noTitle, titled)
    check("synthetic lead: layered, the song with more chorus leads although its title was not transcribed",
          settings.style == .layer && settings.lead == noTitle.id && settings.leadBecause == "more chorus",
          "\(settings.style.rawValue), lead \(settings.lead) (\(settings.leadBecause))")
    check("synthetic lead: the round-9 rule (grid and section confidence together) handed the lead to the titled song",
          Round9.leadSwap(A, B), "round 9 lead: \(Round9.leadSwap(A, B) ? titled.id : noTitle.id)")
    // Same pair, either order: the decision does not depend on which song is named first.
    let (flipped, _, _) = try MashupPlanner.autoSettings(titled, noTitle)
    check("synthetic lead: the order the songs are given in does not change the lead", flipped.lead == noTitle.id, "lead \(flipped.lead)")
    check("synthetic tempo through the picker: the lead's club tempo (124 from 120; the other follows from 118)",
          settings.bpm == 124 && settings.tempoBecause == "lead's club tempo" && Round9.tempo(120, 118) == 119,
          "bpm \(settings.bpm) (\(settings.tempoBecause)); round 9 \(Round9.tempo(120, 118))")
} catch {
    check("synthetic lead fixtures plan", false, "\(error)")
}

// 3b. Rule 31: the two tempo cases.
do {
    let club = MashupPlanner.chooseTempo(leadEffective: 115, guestEffective: 128)
    check("tempo: the second song follows the lead's club tempo within 8% → 124", club.bpm == 124 && club.because == "lead's club tempo",
          "\(club.bpm) (\(club.because)); club tempo of 115 is \(MashupPlanner.clubTempo(115))")
    check("tempo: round 9 met in the middle instead (121), off the approved 124", Round9.tempo(115, 128) == 121, "round 9 \(Round9.tempo(115, 128))")
    let middle = MashupPlanner.chooseTempo(leadEffective: 103, guestEffective: 85.5)
    check("tempo: a second song more than 8% from the lead's club tempo (111 vs 85.5) → geometric mean 94",
          middle.bpm == 94 && middle.because == "meet in the middle" && Round9.tempo(103, 85.5) == 94,
          "\(middle.bpm) (\(middle.because)); round 9 agrees: \(Round9.tempo(103, 85.5))")
    check("tempo: club tempo is toward 124, at most 8% up and 6% down", MashupPlanner.clubTempo(100) == 108 && MashupPlanner.clubTempo(135) == 127
          && MashupPlanner.clubTempo(124) == 124, "100→\(MashupPlanner.clubTempo(100)), 135→\(MashupPlanner.clubTempo(135))")
}

// 3c. Rule 32: "same key" versus "most consonant", and the split that never raises the lead.
do {
    func fits(_ c: [Double]) -> [MashupKeyFit] { (-2...2).map { MashupKeyFit(move: $0, consonance: c[$0 + 2], sour: 0.1) } }
    let cMaj = MashupKey(pitchClass: 0, mode: "maj", confidence: 0.8), dMaj = MashupKey(pitchClass: 2, mode: "maj", confidence: 0.8)
    let near = fits([0.27, 0.25, 0.30, 0.22, 0.20])  // moving D major down 2 lands on C major: 0.27, within 0.05 of 0.30
    let k1 = MashupPlanner.chooseKeyMove(near, leadKey: cMaj, guestKey: dMaj)
    check("key: same key when a ≤2-semitone move aligns the keys and the harmony does not object",
          k1.move == -2 && k1.because == "same key", "\(k1.move) (\(k1.because))")
    check("key: round 9 took the most consonant move instead", Round9.keyMove(near) == 0, "round 9 \(Round9.keyMove(near))")
    let far = fits([0.24, 0.25, 0.30, 0.22, 0.20])  // aligned move more than 0.05 under the best
    let k2 = MashupPlanner.chooseKeyMove(far, leadKey: cMaj, guestKey: dMaj)
    check("key: most consonant when the aligned move sounds clearly worse", k2.move == 0 && k2.because == "most consonant", "\(k2.move) (\(k2.because))")
    let aMin = MashupKey(pitchClass: 9, mode: "min", confidence: 0.8), bMin = MashupKey(pitchClass: 11, mode: "min", confidence: 0.8)
    let k3 = MashupPlanner.chooseKeyMove(near, leadKey: aMin, guestKey: bMin)
    check("key: minor keys count as their relative major (A minor and B minor align at −2)", k3.move == -2 && k3.because == "same key", "\(k3.move)")
    let k4 = MashupPlanner.chooseKeyMove(near, leadKey: aMin, guestKey: dMaj)
    check("key: different modes never count as the same key", k4.because == "most consonant" && k4.move == 0, "\(k4.move) (\(k4.because))")
    let splits = (-2...2).map { MashupPlanner.splitKeyMove($0) }
    check("key: the split never raises the lead and lowers it when the second song would go up",
          splits.map(\.lead) == [0, 0, 0, -1, -1] && splits.map(\.guest) == [-2, -1, 0, 0, 1] && splits.allSatisfy { abs($0.lead) + abs($0.guest) <= 2 },
          "\(splits.map { "(\($0.lead),\($0.guest))" }.joined(separator: " "))")
}

// 3d. Rule 34: a record's own stop versus a pause it sings on from.
do {
    // 100 s lead record: final chorus from 60 s, the whole record silent 70.0–71.0 s, the plan stopping at 90 s.
    let silent = { (t: Double) -> Double in t >= 70.0 && t < 71.0 ? -80 : -20 }
    func ctx(_ s: MashupSongAnalysis, turnEnds: [Double] = [40]) -> MashupPlanner.EndingContext {
        .init(song: s, sourceStart: 0, sourceEnd: 90, finalStart: 60, rate: 1, bar: 2, bodyStart: 20, bodyEnd: 110, turnEnds: turnEnds)
    }
    // After the silence the singer only murmurs, 25 dB under her loud level.
    let stops = synthSong(id: "stops", pattern: String(repeating: "c", count: 13), hooks: true, timbre: 0, duration: 104,
                          voice: { t in t < 70 ? -12 : t < 71 ? -90 : -37 }, record: silent)
    let e1 = MashupPlanner.endingDecision(ctx(stops))
    check("stop: the record stops dead after its last chorus began and the singer never returns in front → stop at the middle of the silence",
          e1.mode == .stop && abs((e1.cutTime ?? 0) - 90.5) < 1e-6 && (e1.inFrontAfter ?? 9) < 2,
          "\(e1.mode.rawValue), cut \(e1.cutTime.map(f3) ?? "none"), in front \(e1.inFrontAfter.map(f2) ?? "?") s")
    check("stop: the round-9 ending played on past the record's own stop", Round9.endingMode(ctx(stops)) != .stop,
          "round 9: \(Round9.endingMode(ctx(stops)).rawValue)")
    // Same silence, but the singer comes back in front for the rest of the record.
    let pauses = synthSong(id: "pauses", pattern: String(repeating: "c", count: 13), hooks: true, timbre: 0, duration: 104,
                           voice: { t in t >= 70 && t < 71 ? -90 : -12 }, record: silent)
    let e2 = MashupPlanner.endingDecision(ctx(pauses))
    check("pause: the singer is back in front after the silence → not an ending",
          e2.mode != .stop && (e2.inFrontAfter ?? 0) >= 2 && e2.recordStop != nil,
          "\(e2.mode.rawValue), in front \(e2.inFrontAfter.map(f2) ?? "?") s after \(e2.recordStop.map { $0.map(f2) } ?? [])")
    let e3 = MashupPlanner.endingDecision(ctx(stops, turnEnds: [90]))
    check("stop: not while a second-song turn is still running within a bar of the cut", e3.mode != .stop, "\(e3.mode.rawValue)")
    let short = synthSong(id: "breath", pattern: String(repeating: "c", count: 13), hooks: true, timbre: 0, duration: 104,
                          voice: { t in t < 70 ? -12 : t < 70.5 ? -90 : -37 }, record: { t in t >= 70.0 && t < 70.5 ? -80 : -20 })
    check("stop: a silence under 0.6 s is not a stop", MashupPlanner.endingDecision(ctx(short)).recordStop == nil)
}

// 3e. Rule 28: the voice at a fade ending finishes its line or fades with the band — never cut.
do {
    // Transcript ends at 100 s (Whisper missed the rest); the vocal track sings on. The plan stops at 108 s and the
    // record runs to 200 s, so the band fades; two bars at bar 2 s, rate 1, is 4 s of reach.
    let through = synthSong(id: "sings-through", pattern: String(repeating: "c", count: 25), hooks: true, timbre: 0, duration: 200,
                            voice: { _ in -12 }, wordsUntil: 100)
    let ctxT = MashupPlanner.EndingContext(song: through, sourceStart: 0, sourceEnd: 108, finalStart: nil, rate: 1, bar: 2,
                                           bodyStart: 20, bodyEnd: 128, turnEnds: [])
    let e1 = MashupPlanner.endingDecision(ctxT)
    check("fade: no line end or breath within two bars → the voice fades with the band from one bar before the stop",
          e1.mode == .fade && e1.voiceFades && e1.sungEndSource == nil && e1.fadeStart == 126 && e1.fadeSeconds == 8,
          "\(e1.mode.rawValue), voiceFades \(e1.voiceFades), fade \(e1.fadeStart.map(f2) ?? "?")+\(e1.fadeSeconds.map(f2) ?? "?") s")
    let old = Round9.lineThrough(through, 108, maxS: 4)
    check("fade: round 9 ran the voice two bars and then cut it mid-line", abs(old - 112) < 1e-9, "round 9 cut the voice at \(f2(old)) s")
    // Same, with a 0.3 s breath at 109 s: the line ends where the breath starts.
    let breath = synthSong(id: "breathes", pattern: String(repeating: "c", count: 25), hooks: true, timbre: 0, duration: 200,
                           voice: { t in t >= 109 && t < 109.3 ? -90 : -12 }, wordsUntil: 100)
    let e2 = MashupPlanner.endingDecision(.init(song: breath, sourceStart: 0, sourceEnd: 108, finalStart: nil, rate: 1, bar: 2,
                                                bodyStart: 20, bodyEnd: 128, turnEnds: []))
    check("fade: a 0.25 s breath within two bars → the voice finishes there", e2.mode == .fade && !e2.voiceFades
          && abs((e2.sungEndSource ?? 0) - 109) < 0.006 && abs(e2.outputEnd - 129) < 0.006,
          "sung end \(e2.sungEndSource.map(f3) ?? "none"), output \(f3(e2.outputEnd))")
    // Quiet ad-libs (25 dB under the loud level) are not a line.
    let adlib = synthSong(id: "ad-libs", pattern: String(repeating: "c", count: 25), hooks: true, timbre: 0, duration: 200,
                          voice: { t in t < 107.9 ? -12 : -37 }, wordsUntil: 100)
    let lt = MashupPlanner.lineThrough(adlib, 108, maxS: 4)
    check("fade: quiet ad-libs at the stop are not a line in progress", lt == .ends(at: 108), "\(lt)")
    check("fade: round 9 counted them and ran on past the stop", Round9.lineThrough(adlib, 108, maxS: 4) > 108,
          "round 9 ran to \(f2(Round9.lineThrough(adlib, 108, maxS: 4))) s")
}

// 3f. Rule 25 (still in force): the voice, not the transcript, decides whether a line is left.
do {
    func ctx(_ s: MashupSongAnalysis) -> MashupPlanner.EndingContext {
        .init(song: s, sourceStart: 0, sourceEnd: 108, finalStart: nil, rate: 1, bar: 2, bodyStart: 20, bodyEnd: 128, turnEnds: [])
    }
    // Transcript ends at 100 s; the voice keeps singing to 112 s; the record ends at 114 s.
    let s = synthSong(id: "short", pattern: String(repeating: "c", count: 15), hooks: true, timbre: 0, duration: 114,
                      voice: { t in t < 112 ? -12 : -90 }, wordsUntil: 100)
    let fixed = MashupPlanner.endingDecision(ctx(s))
    let preFix = MashupPlanner.endingDecision(ctx(s), voiceDriven: false)
    check("rule 25: voice past the stop, record ends within 4 bars → play_out", fixed.mode == .playOut && fixed.voiceDriven, "got \(fixed.mode.rawValue)")
    check("rule 25: transcript-only logic rings instead (the round-9 bug)", preFix.mode == .ring, "got \(preFix.mode.rawValue)")
    // The record runs on; the voice sings to 111 s, a breath within reach: fade, and the line finishes at 111 s.
    let long = synthSong(id: "long", pattern: String(repeating: "c", count: 25), hooks: true, timbre: 0, duration: 200,
                         voice: { t in t < 111 ? -12 : -90 }, wordsUntil: 100)
    let fade = MashupPlanner.endingDecision(ctx(long))
    check("rule 25: voice past the stop, record runs on → fade; the line finishes at the breath",
          fade.mode == .fade && !fade.voiceFades && abs((fade.sungEndSource ?? 0) - 111) < 0.006, "\(fade.mode.rawValue), sung end \(fade.sungEndSource.map(f3) ?? "none")")
    check("rule 25: transcript-only logic rings instead", MashupPlanner.endingDecision(ctx(long), voiceDriven: false).mode == .ring)
    let quiet = synthSong(id: "quiet", pattern: String(repeating: "c", count: 25), hooks: true, timbre: 0, duration: 200,
                          voice: { t in t < 101 ? -12 : -90 }, wordsUntil: 100)
    check("rule 25 control: silent voice past the stop → ring", MashupPlanner.endingDecision(ctx(quiet)).mode == .ring)
}
// The real case rule 25 fixed: Cut To The Feeling stopping mid "feeling" (Cut leads Cut x Stupid again).
if let cut = songs["cut-to-the-feeling"], let stupid = songs["olivia-stupid-song"] {
    do {
        let fixed = try MashupPlanner.plan(cut, stupid)
        let preFix = try MashupPlanner.plan(cut, stupid, options: .init(voiceDrivenEnding: false))
        let wordsLeft = cut.wordTimes.filter { $0 >= fixed.ending.sourceEnd - 0.05 }.count
        check("Cut To The Feeling: transcript has no word after the stop", fixed.settings.lead == cut.id && wordsLeft == 0, "\(wordsLeft) words")
        check("Cut To The Feeling: the voice-driven ending plays out", fixed.ending.mode == .playOut && fixed.ending.voiceDriven, "got \(fixed.ending.mode.rawValue)")
        check("Cut To The Feeling: transcript-only logic rings (the 'feeling' cut-off)", preFix.ending.mode == .ring, "got \(preFix.ending.mode.rawValue)")
    } catch {
        check("Cut To The Feeling plans", false, "\(error)")
    }
}


// MARK: - 4. Rule tests for the Dec 4 additions (synthetic fixtures; each shows the previous behaviour differing)

func edited(_ s: MashupSongAnalysis, _ f: (inout MashupSongAnalysis) -> Void) -> MashupSongAnalysis { var c = s; f(&c); return c }
func setLevel(_ s: inout MashupSongAnalysis, bars r: Range<Int>, _ level: Double) {
    for i in r { s.bars[i].rms = MashupStemLevels(vocals: level, drums: level, bass: level, other: level) }
}
func labelsOf(_ s: MashupSongAnalysis, _ o: MashupPlanner.Options) -> [String] {
    MashupPlanner.sections(s, per: 1, options: o).labels.map(\.rawValue)
}
func guardsOnly(teaser: Bool = false, final: Bool = false, entry: Bool = false) -> MashupPlanner.Options {
    var o = MashupPlanner.Options.auto1
    o.teaserGuard = teaser; o.finalGuard = final; o.entryGuard = entry
    return o
}

// 4a. Rule 1: the measured block phase, and the teaser, final and entry guards.
do {
    // Phase: hooks sit on block starts (phase 0); a measured phase of 2 moves every block by two bars.
    let base = synthSong(id: "phase", pattern: "vvcvvcvc", hooks: true, timbre: 0)
    let shifted = edited(base) { $0.phase = 2 }
    let a = MashupPlanner.sections(base, per: 1, options: .auto1), b = MashupPlanner.sections(shifted, per: 1, options: .auto1)
    check("phase: a measured block phase sets where the blocks start (2, 6, …); without one the first hook decides (0, 4, …)",
          a.starts.first == 0 && b.starts.first == 2 && b.starts.allSatisfy { $0 % 4 == 2 }, "starts \(a.starts.prefix(3)) vs \(b.starts.prefix(3))")
    // Teaser: the first sung block is 26 dB under the verses that follow; it is a teaser, not the start of the body.
    let teaser = edited(synthSong(id: "teaser", pattern: "vvcvcvc", hooks: true, timbre: 0)) { setLevel(&$0, bars: 0..<4, 0.005) }
    let tOn = try MashupPlanner.shape(teaser, options: guardsOnly(teaser: true)), tOff = try MashupPlanner.shape(teaser, options: guardsOnly())
    check("teaser guard: a quiet sung teaser before the band comes in stays out of the body (body starts at block 1)",
          tOn.body.first == 1 && labelsOf(teaser, guardsOnly(teaser: true)).first == "intro", "body from \(tOn.body.first ?? -1), labels \(labelsOf(teaser, guardsOnly(teaser: true)).prefix(3))")
    check("teaser guard: auto1 opened the body on the teaser", tOff.body.first == 0, "body from \(tOff.body.first ?? -1)")
    // A normal quiet first block (12 dB under) is not a teaser.
    let soft = edited(synthSong(id: "soft", pattern: "vvcvcvc", hooks: true, timbre: 0)) { setLevel(&$0, bars: 0..<4, 0.025) }
    let softBody = try MashupPlanner.shape(soft, options: guardsOnly(teaser: true)).body.first
    check("teaser guard: a soft first block within 12 dB of the typical block is kept", softBody == 0, "body from \(softBody ?? -1)")
    // Final: the last chorus is one block, the block before it sings at chorus level with a verse's harmony.
    let lone = edited(synthSong(id: "final", pattern: "ccvvc", hooks: true, timbre: 0)) { setLevel(&$0, bars: 12..<16, 0.2) }
    let fOn = labelsOf(lone, guardsOnly(final: true)), fOff = labelsOf(lone, guardsOnly())
    check("final guard: a lone last chorus block and its loud, singing neighbour are the last chorus (final = blocks 3, 4)",
          fOn.suffix(2) == ["final", "final"] && fOn.prefix(2) == ["chorus", "chorus"], "\(fOn)")
    check("final guard: auto1 made the first chorus the climax and the lone block a tail", fOff.prefix(2) == ["final", "final"] && fOff.last == "tail", "\(fOff)")
    // Entry: block 0's first two bars are near silent; the band enters on its third bar.
    let entry = edited(synthSong(id: "entry", pattern: "vvcvcvc", hooks: true, timbre: 0)) { setLevel(&$0, bars: 0..<2, 0.001) }
    let eOn = MashupPlanner.sections(entry, per: 1, options: guardsOnly(entry: true)), eOff = MashupPlanner.sections(entry, per: 1, options: guardsOnly())
    check("entry guard: a first block that straddles the band's entry is re-aligned to the entry bar (blocks start at 2, 6, …)",
          eOn.starts.first == 2 && eOn.starts.allSatisfy { $0 % 4 == 2 } && eOff.starts.first == 0, "starts \(eOn.starts.prefix(3)) vs auto1 \(eOff.starts.prefix(3))")
    let steady = synthSong(id: "steady", pattern: "vvcvcvc", hooks: true, timbre: 0)
    check("entry guard: a song whose first block is in from its first bar is left alone",
          MashupPlanner.sections(steady, per: 1, options: guardsOnly(entry: true)).starts == MashupPlanner.sections(steady, per: 1, options: guardsOnly()).starts)
    // As in Python the guard also checks a measured phase against the entry bar, once (no second re-alignment).
    let m1 = MashupPlanner.sections(edited(entry) { $0.phase = 1 }, per: 1, options: guardsOnly(entry: true))
    let m2 = MashupPlanner.sections(edited(entry) { $0.phase = 2 }, per: 1, options: guardsOnly(entry: true))
    check("entry guard: a measured phase that is already the entry bar stays; a wrong one is corrected once",
          m1.starts.first == 2 && m2.starts.first == 2, "starts \(m1.starts.prefix(2)) / \(m2.starts.prefix(2))")
}

// 4b. Rule 2: the same artist is the same voice; the timbre decides only when a tag is missing.
do {
    let far = synthSong(id: "far", pattern: "vvccvvcc", hooks: true, timbre: 0)      // timbre distance 5 from `near`: distinct
    let farB = synthSong(id: "farB", pattern: "vvccvvcc", hooks: true, timbre: 5)
    let same = synthSong(id: "same", pattern: "vvccvvcc", hooks: true, timbre: 0)    // distance 0: the timbre alone says "same voice"
    func style(_ a: MashupSongAnalysis, _ b: MashupSongAnalysis) throws -> (style: MashupStyle, because: String?, stretch: Double, voiceDistance: Double?, voiceBasis: MashupPlanner.VoiceBasis) {
        try MashupPlanner.chooseStyle(MashupPlanner.shape(a), MashupPlanner.shape(b))
    }
    let x1 = try style(edited(far) { $0.artist = "Ada Example" }, edited(farB) { $0.artist = "Ada Example" })
    check("same voice: a shared artist tag switches although the timbre measure calls the voices distinct (distance \(f2(x1.voiceDistance ?? 0)))",
          x1.style == .switchRecords && x1.because == "same voice" && x1.voiceBasis == .artist)
    check("same voice: the previous rule (timbre only) layered them", (x1.voiceDistance ?? 0) >= MashupPlanner.switchVoiceDistance)
    let x2 = try style(edited(far) { $0.artist = "Ada Example" }, edited(same) { $0.artist = "Ben Sample" })
    check("same voice: different artist tags layer although the timbre measure says the voices blur (distance \(f2(x2.voiceDistance ?? 9)))",
          x2.style == .layer && x2.voiceBasis == .artist && (x2.voiceDistance ?? 9) < MashupPlanner.switchVoiceDistance)
    let x3 = try style(edited(far) { $0.artist = "Ada Example feat. Ben Sample" }, edited(farB) { $0.artist = "ben sample" })
    check("same voice: artists split on the usual joiners and compare without case (feat. / & / x / ;)",
          x3.style == .switchRecords && MashupPlanner.artists(edited(far) { $0.artist = "A & B x C; D / E, F ft. G with H" }) == ["a", "b", "c", "d", "e", "f", "g", "h"],
          "\(MashupPlanner.artists(edited(far) { $0.artist = "A & B x C; D / E, F ft. G with H" }).sorted())")
    let x4 = try style(edited(far) { $0.artist = "Ada Example" }, same), x5 = try style(far, farB)
    check("same voice: with a tag missing on one song the timbre decides (blur → switch, distinct → layer)",
          x4.style == .switchRecords && x4.voiceBasis == .timbre && x5.style == .layer && x5.voiceBasis == .timbre)
    let none = edited(far) { $0.vocalTimbre = nil }, noneB = edited(farB) { $0.vocalTimbre = nil }
    let x6 = try style(none, noneB)
    let (settings, _, _) = try MashupPlanner.autoSettings(none, noneB)
    check("same voice: no tag and no timbre → the check is skipped, says so, and lowers the style confidence",
          x6.style == .layer && x6.voiceBasis == .unknown && settings.styleNote.reason.contains("same-voice check skipped") && settings.styleNote.confidence == 0.5,
          settings.styleNote.reason)
}

// 4c. Rule 3: "same key" needs both keys sure (margin ≥ 0.03; a missing margin counts as sure).
do {
    func fits(_ c: [Double]) -> [MashupKeyFit] { (-2...2).map { MashupKeyFit(move: $0, consonance: c[$0 + 2], sour: 0.1) } }
    let cMaj = MashupKey(pitchClass: 0, mode: "maj", confidence: 0.8), dMaj = MashupKey(pitchClass: 2, mode: "maj", confidence: 0.8)
    let near = fits([0.27, 0.25, 0.30, 0.22, 0.20])
    let sure = MashupPlanner.chooseKeyMove(near, leadKey: cMaj, guestKey: dMaj, leadMargin: 0.05, guestMargin: 0.03)
    let unsure = MashupPlanner.chooseKeyMove(near, leadKey: cMaj, guestKey: dMaj, leadMargin: 0.05, guestMargin: 0.029)
    let unsureLead = MashupPlanner.chooseKeyMove(near, leadKey: cMaj, guestKey: dMaj, leadMargin: 0.01, guestMargin: 0.2)
    let missing = MashupPlanner.chooseKeyMove(near, leadKey: cMaj, guestKey: dMaj)
    let before = MashupPlanner.chooseKeyMove(near, leadKey: cMaj, guestKey: dMaj)  // no margins existed: the shortcut always applied
    check("key sure: margins of 0.03 and above keep the same-key shortcut", sure.move == -2 && sure.because == "same key", "\(sure.move) (\(sure.because))")
    check("key sure: a margin under 0.03 on either song drops it for the most consonant move",
          unsure.move == 0 && unsure.because == "most consonant" && unsureLead.move == 0 && unsureLead.because == "most consonant",
          "guest \(unsure.move) (\(unsure.because)), lead \(unsureLead.move) (\(unsureLead.because))")
    check("key sure: a missing margin counts as sure", missing.move == -2 && missing.because == "same key")
    check("key sure: the previous rule applied the shortcut regardless of the margin", before.move == -2 && before.move != unsure.move)
}

// 4d. Rule 4: key tie-break.
do {
    func fits(_ c: [Double]) -> [MashupKeyFit] { (-2...2).map { MashupKeyFit(move: $0, consonance: c[$0 + 2], sour: 0.1) } }
    let cMaj = MashupKey(pitchClass: 0, mode: "maj", confidence: 0.8), dMaj = MashupKey(pitchClass: 2, mode: "maj", confidence: 0.8)
    let fSharp = MashupKey(pitchClass: 6, mode: "maj", confidence: 0.8)
    // A tritone apart: −1 and +1 score alike to the fourth decimal (the Levitating x Blinding Lights case).
    let tritone = fits([0.05, 0.2580, 0.05, 0.2575, 0.05])
    let tied = MashupPlanner.chooseKeyMove(tritone, leadKey: cMaj, guestKey: fSharp, leadMargin: 0.1, guestMargin: 0.1)
    let old = MashupPlanner.chooseKeyMove(tritone, leadKey: cMaj, guestKey: fSharp, leadMargin: 0.1, guestMargin: 0.1, tie: 0)
    check("key tie: moves a tritone apart that score within 0.005 are a tie, settled on the positive move",
          tied.move == 1 && tied.because == "most consonant (tie: nearer key)", "\(tied.move) (\(tied.because))")
    check("key tie: the previous rule took whichever won on the fourth decimal (−1)", old.move == -1 && old.because == "most consonant", "\(old.move)")
    // Circle of fifths: C major lead, D major guest. +1 leaves the keys 3 steps apart, −1 leaves them 5.
    let fifths = fits([0.0, 0.2580, 0.0, 0.2540, 0.0])
    let nearer = MashupPlanner.chooseKeyMove(fifths, leadKey: cMaj, guestKey: dMaj, leadMargin: 0.1, guestMargin: 0.1)
    let nearerOld = MashupPlanner.chooseKeyMove(fifths, leadKey: cMaj, guestKey: dMaj, leadMargin: 0.1, guestMargin: 0.1, tie: 0)
    check("key tie: the circle-of-fifths distance picks the move that leaves the keys nearer (+1: 3 steps, not −1: 5)",
          nearer.move == 1 && nearerOld.move == -1, "\(nearer.move) vs previous \(nearerOld.move)")
    // Not both sure: the fifths distance is not used; the smaller move, then the positive one decide.
    let unsure = MashupPlanner.chooseKeyMove(fifths, leadKey: cMaj, guestKey: dMaj, leadMargin: 0.1, guestMargin: 0.01)
    check("key tie: with an unsure key the circle of fifths is ignored and the positive move wins the tie", unsure.move == 1, "\(unsure.move)")
    // Outside the tie nothing changes; a smaller move beats a bigger one inside it.
    let clear = MashupPlanner.chooseKeyMove(fits([0.0, 0.30, 0.0, 0.25, 0.0]), leadKey: cMaj, guestKey: fSharp, leadMargin: 0.1, guestMargin: 0.1)
    let small = MashupPlanner.chooseKeyMove(fits([0.2750, 0.0, 0.2700, 0.0, 0.0]), leadKey: cMaj, guestKey: fSharp, leadMargin: 0.1, guestMargin: 0.1)
    check("key tie: a clear winner is untouched; inside a tie the smaller move beats the bigger one",
          clear.move == -1 && clear.because == "most consonant" && small.move == 0, "\(clear.move), \(small.move) (\(small.because))")
}

// 4e. Rule 5: the first song picked leads.
do {
    let first = synthSong(id: "first", bpm: 120, grid: 0.80, pattern: "vvccvvcc", hooks: true, timbre: 0)
    let second = synthSong(id: "second", bpm: 120, grid: 1.00, pattern: "vvccvvcc", hooks: true, timbre: 5)
    let measured = try MashupPlanner.autoSettings(first, second).settings
    var o = MashupPlanner.Options(); o.firstPickedLeads = true
    let picked = try MashupPlanner.autoSettings(first, second, options: o).settings
    check("picked first: the first song leads with that reason even though the second has the reliable beat grid",
          picked.lead == "first" && picked.leadBecause == "picked first" && measured.lead == "second" && measured.leadBecause == "beat grid",
          "picked \(picked.lead) (\(picked.leadBecause)); measured rule \(measured.lead) (\(measured.leadBecause))")
    var note = o; note.leadOverride = "second"
    let withNote = try MashupPlanner.autoSettings(first, second, options: note).settings
    var noteOff = MashupPlanner.Options(); noteOff.leadOverride = "second"
    let noteAlone = try MashupPlanner.autoSettings(first, second, options: noteOff).settings
    check("picked first: bypasses the ear-note override (the note alone would lead with the second)",
          withNote.lead == "first" && withNote.leadBecause == "picked first" && noteAlone.lead == "second",
          "with both \(withNote.lead), note alone \(noteAlone.lead) (\(noteAlone.leadBecause))")
    let swapped = try MashupPlanner.autoSettings(second, first, options: o).settings
    check("picked first: off by default, and the swapped order leads with its own first song",
          !MashupPlanner.Options().firstPickedLeads && swapped.lead == "second", "lead \(swapped.lead)")
    check("picked first: the plan says why", picked.leadNote.reason.contains("picked first") && picked.leadNote.confidence == 1, picked.leadNote.reason)
}

// 4f. Rule 6: a song may have no transcript.
do {
    let a = edited(synthSong(id: "mute-a", pattern: "ivcvcvcc", hooks: true, timbre: 0)) { $0.wordTimes = []; $0.wordEndsLine = [] }
    let b = edited(synthSong(id: "mute-b", pattern: "ivcvcvcc", hooks: true, timbre: 5)) { $0.wordTimes = []; $0.wordEndsLine = [] }
    do {
        let plan = try MashupPlanner.plan(a, b, options: .init(leadOverride: "mute-a"))
        check("no transcript: both songs without words still plan (turns, handoffs, ending)",
              !plan.turns.isEmpty && plan.turns.allSatisfy { $0.handoffIn.isFinite && $0.handoffOut.isFinite } && plan.ending.note.confidence >= 0,
              "\(plan.turns.count) turns, ending \(plan.ending.mode.rawValue)")
        check("no transcript: no line is read from words", MashupPlanner.lines(a, hooks: []).isEmpty && MashupPlanner.wordSpans(a).isEmpty)
    } catch {
        check("no transcript: both songs without words still plan", false, "\(error)")
    }
}

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
