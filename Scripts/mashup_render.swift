// Renders automatic mashups from local stems with the app's own planner and renderer (MashupPlanner,
// MashupRenderer), for checking against the Python prototype. A developer tool, not part of the app target.
//
//   Scripts/build_mashup_render.sh /path/to/mashup_render
//   mashup_render --stems STEMS_DIR --out OUT_DIR [options] PAIR [PAIR...]
//
// PAIR is a fixture name under --fixtures (default DevTests/Fixtures/MashupAuto1: baby-x-oops, cut-x-stupid, …) or
// "all". STEMS_DIR holds one folder per song, named by the analysis id, with vocals.wav, drums.wav, bass.wav and
// other.wav (44.1 kHz). The stems are copyrighted recordings: they are read, never copied, and nothing this tool
// writes belongs in the repository.
//
// For each pair it writes, named as the prototype names them (<lead>-x-<guest>):
//   NAME.wav        the mix (24-bit PCM, or 32-bit float with --float)
//   NAME.json       the render report in the prototype's JSON shape (bar, first_vocal_bar, sections, report.ending…)
//   NAME.lead.wav   NAME.guest.wav   the two voice taps (mono), as Scripts/render_gate.swift reads them
// and prints the quality gate (AutoRenderQualityGate) and the glitch checks (MashupRenderChecks).
//
// Options:
//   --fixtures DIR            where the *.pair.json and *.song.json analyses are
//   --lead-note PAIR=SONG     an ear note naming the lead for a pair (the planner never guesses one)
//   --no-formant-correction   stretch without Signalsmith's formant correction
//   --window STEM=BLOCK/HOP   a stretcher window in ms, e.g. --window drums=60/15 (repeatable)
//   --riser FILE              the riser sound effect (default Mixr/Resources/SFX/riser.wav under the current folder);
//                             --riser none renders without one
//   --band-crossfade LAW      when whole records trade places: constant-sum (the default, the prototype's) or
//                             equal-power, for the owner to compare by ear
//   --entrance HOW            how the body arrives on the first downbeat: two-fades (the default, the prototype's),
//                             microfade (5 ms on each side) or overlapped (a 30 ms crossfade onto the body's own
//                             lead-in), for the owner to compare by ear
//   --float                   write 32-bit float WAV
//   --no-taps                 render without the diagnostic taps (the two voices, the two drum parts, the programmed
//                             kick): the mix is the same, the .lead.wav and .guest.wav files and the quality gate's
//                             voice checks are skipped, and the render holds four to five song-length buffers fewer
//   --memory                  print the process's peak memory footprint (what the system counts against an app) right
//                             after each render, then once more at the end
//   --measure-lead            measure how far the stretched voices run ahead of the nominal timeline (no render)
import Foundation

struct PairFile: Decodable {
    var name: String
    var songs: [String]
}

@main
struct MashupRenderCLI {
    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(2)
    }

    /// The four stems of a song as files that are read a stretch at a time (mapped, never loaded whole).
    static func loadStems(_ dir: URL, _ id: String) throws -> MashupStemSource {
        var opened: [MashupStem: MashupWAV.Reader] = [:]
        for stem in MashupStem.allCases {
            let reader = try MashupWAV.Reader(dir.appendingPathComponent(id).appendingPathComponent("\(stem.rawValue).wav"))
            guard reader.sampleRate == 44_100 else { fail("\(id)/\(stem.rawValue).wav is \(reader.sampleRate) Hz; the renderer needs 44.1 kHz stems") }
            opened[stem] = reader
        }
        let readers = opened
        return MashupStemSource(frames: { readers[$0]!.frames }, read: { stem, range in MashupDSP.stereo(try readers[stem]!.read(range)) },
                               readBuffers: { stem, range in readers[stem]!.readBuffers(range) })
    }

    static func main() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        var args = Array(CommandLine.arguments.dropFirst())
        var fixtures = URL(fileURLWithPath: "DevTests/Fixtures/MashupAuto1")
        var stemsDir: URL? = nil, outDir: URL? = nil
        var leadNotes: [String: String] = [:]
        var options = MashupRenderer.Options()
        func megabytes(_ bytes: Int) -> String { String(format: "%.0f MB", Double(bytes) / 1_048_576) }
        var float = false, measureLead = false, taps = true, memory = false
        var riserPath = "Mixr/Resources/SFX/riser.wav"
        var pairs: [String] = []
        func value(_ flag: String) -> String {
            guard !args.isEmpty else { fail("\(flag) needs a value") }
            return args.removeFirst()
        }
        while !args.isEmpty {
            let a = args.removeFirst()
            switch a {
            case "--fixtures": fixtures = URL(fileURLWithPath: value(a))
            case "--stems": stemsDir = URL(fileURLWithPath: value(a))
            case "--out": outDir = URL(fileURLWithPath: value(a))
            case "--lead-note":
                let parts = value(a).split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { fail("--lead-note wants PAIR=SONG_ID") }
                leadNotes[parts[0]] = parts[1]
            case "--no-formant-correction": options.stretch.formantCorrection = false
            case "--window":
                let parts = value(a).split(whereSeparator: { $0 == "=" || $0 == "/" }).map(String.init)
                guard parts.count == 3, let stem = MashupStem(rawValue: parts[0]), let block = Double(parts[1]), let hop = Double(parts[2]) else {
                    fail("--window wants STEM=BLOCK/HOP in milliseconds")
                }
                let w = MashupStretcher.Window(blockMilliseconds: block, intervalMilliseconds: hop)
                switch stem {
                case .vocals: options.stretch.vocals = w
                case .drums: options.stretch.drums = w
                case .bass: options.stretch.bass = w
                case .other: options.stretch.other = w
                }
            case "--riser": riserPath = value(a)
            case "--band-crossfade":
                switch value(a) {
                case "equal-power": options.bandCrossfade = .equalPower
                case "constant-sum": options.bandCrossfade = .sineSquared
                default: fail("--band-crossfade takes constant-sum or equal-power")
                }
            case "--entrance":
                guard let entrance = MashupRenderer.Options.Entrance(rawValue: value(a)) else { fail("--entrance takes two-fades, microfade or overlapped") }
                options.entrance = entrance
            case "--float": float = true
            case "--measure-lead": measureLead = true
            case "--no-taps": taps = false
            case "--memory": memory = true
            default:
                if a.hasPrefix("--") { fail("unknown option \(a)") }
                pairs.append(a)
            }
        }
        guard let stemsDir, !pairs.isEmpty, measureLead || outDir != nil else {
            fail("usage: mashup_render --stems STEMS_DIR --out OUT_DIR [options] PAIR [PAIR...]   (see the header of Scripts/mashup_render.swift)")
        }
        if pairs == ["all"] {
            pairs = try FileManager.default.contentsOfDirectory(atPath: fixtures.path).filter { $0.hasSuffix(".pair.json") }
                .map { String($0.dropLast(".pair.json".count)) }.sorted()
        }
        if let outDir { try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true) }
        // The riser into the final chorus is the app's own sound effect (generated, not a recording).
        var riser: [[Float]]? = nil
        if !measureLead, riserPath != "none" {
            guard let audio = try? MashupWAV.read(URL(fileURLWithPath: riserPath)) else { fail("cannot read the riser at \(riserPath) (run from the repository root, or pass --riser FILE or --riser none)") }
            guard audio.sampleRate == 44_100 else { fail("\(riserPath) is \(audio.sampleRate) Hz; the renderer needs 44.1 kHz") }
            riser = audio.channels
        }

        var leads: [Double] = []
        var failed = 0
        for pairName in pairs {
            let pair = try JSONDecoder().decode(PairFile.self, from: Data(contentsOf: fixtures.appendingPathComponent("\(pairName).pair.json")))
            let songs = try pair.songs.map { try JSONDecoder().decode(MashupSongAnalysis.self, from: Data(contentsOf: fixtures.appendingPathComponent("\($0).song.json"))) }
            let plan = try MashupPlanner.plan(songs[0], songs[1], options: .init(leadOverride: leadNotes[pairName]))
            let lead = songs.first { $0.id == plan.settings.lead }!, guest = songs.first { $0.id == plan.settings.guest }!
            let name = "\(lead.id)-x-\(guest.id)".lowercased().replacingOccurrences(of: " ", with: "-")
            var clock = Date()
            let leadStems = try loadStems(stemsDir, lead.id), guestStems = try loadStems(stemsDir, guest.id)
            let loadSeconds = Date().timeIntervalSince(clock)
            print("\(name): \(plan.settings.style.rawValue), \(plan.settings.bpm) bpm, key moves \(plan.settings.guestSemis)/\(plan.settings.leadSemis), "
                + "\(plan.turns.count) turns, ending \(plan.ending.mode.rawValue)  (stems read in \(String(format: "%.1f", loadSeconds)) s)")

            if measureLead {
                leads += try measureRendererLead(plan: plan, lead: lead, guest: guest, leadStems: leadStems, guestStems: guestStems, settings: options.stretch)
                continue
            }

            clock = Date()
            options.keepTaps = taps
            var render = try MashupRenderer.render(MashupRenderInput(plan: plan, lead: lead, guest: guest, leadSource: leadStems, guestSource: guestStems, riser: riser),
                                                   options: options)
            let renderSeconds = Date().timeIntervalSince(clock)
            let renderMemory = MashupMemory.footprint()
            if memory { print("  peak memory footprint \(megabytes(renderMemory.peak)) (\(name))") }
            render.report.name = name
            let base = outDir!.appendingPathComponent(name).path
            if float {
                try MashupWAV.writeFloat(render.channels, sampleRate: render.sampleRate, to: URL(fileURLWithPath: base + ".wav"))
            } else {
                try MashupWAV.write24(render.channels, sampleRate: render.sampleRate, to: URL(fileURLWithPath: base + ".wav"))
            }
            if taps {
                try MashupWAV.writeFloat([render.leadVoice], sampleRate: render.sampleRate, to: URL(fileURLWithPath: base + ".lead.wav"))
                try MashupWAV.writeFloat([render.guestVoice], sampleRate: render.sampleRate, to: URL(fileURLWithPath: base + ".guest.wav"))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(render.report).write(to: URL(fileURLWithPath: base + ".json"))

            let r = render.report
            print(String(format: "  rendered %.1f s in %.1f s (%.0f× real time): %.2f LUFS, true peak %.2f dBTP, drive %.1f dB, limiter %.2f dB sustained",
                         r.duration, renderSeconds, r.duration / renderSeconds, r.lufs, r.master.truePeakDb, r.master.driveDb, r.master.sustainedReductionDb))
            for t in r.report.turns {
                print(String(format: "  turn @%d %@: in %.2f s (%@), out %.2f s (%@), gain %+.1f dB (planner %+.1f), moved %d ms onto the running drums%@",
                             t.block, "\(t.blocks)", t.handoffIn, t.why[0], t.handoffOut, t.why[1], t.gainDb, t.plannedGainDb, t.lagMs,
                             t.measuredLagMs.map { " (measured \($0) ms)" } ?? ""))
            }
            let d = r.report
            print(String(format: "  drums: four-on-the-floor measure %@, programmed kick %@ over %d bars; grid zero %d ms, lead %+d ms (confidence %.2f)%@",
                         d.fourFloor.map { String(format: "%.2f", $0) } ?? "n/a", d.programmedKick ? "on" : "off", d.kickBars, d.zeroMs, d.leadRelMs, d.leadPhaseConfidence,
                         d.bandGainDb.map { String(format: "; guest record %+.1f dB", $0) } ?? ""))
            for l in d.layers {
                print(String(format: "  background layer @%d: guest block %d for %d blocks at %+.1f dB", l.leadBlock, l.guestBlock, l.blocks, l.gainDb))
            }
            if let p = d.peak {
                print(String(format: "  peak: beat drops at %.2f s for %d bars (planner %d), final chorus at %.2f s; call %.2f s long at %@ s, %+.1f dB",
                             p.t, p.bars, p.plannedBars, p.final, p.callSeconds, p.callTimes.map { String(format: "%.2f", $0) }.joined(separator: " and "), p.callGainDb))
            }
            if let s = d.riser { print(String(format: "  riser %.2f–%.2f s at gain %.3f", s.start, s.end, s.gain)) }
            print(String(format: "  ending %@, voice fades %@, last word %.2f s; %d gain lanes, %d clips", r.report.ending, "\(r.report.voiceFades)",
                         r.report.lastWord, render.automation.count, render.placements.count))
            let steps = render.automation.map { $0.lane.largestStep(sampleRate: render.sampleRate) }.max() ?? 0
            print(String(format: "  largest gain change between two samples on any lane: %.4f", steps))
            guard taps else { continue }  // the gate and the glitch checks read the taps
            let gate = AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput(render))
            print(gate.text)
            let glitches = MashupRenderChecks.evaluate(render)
            print(glitches.text)
            if !gate.passed || !glitches.passed { failed += 1 }
        }
        if measureLead, !leads.isEmpty {
            let sorted = leads.sorted()
            print(String(format: "renderer lead over %d clips: median %.1f ms, range %.1f…%.1f ms", sorted.count, sorted[sorted.count / 2] * 1000, sorted[0] * 1000, sorted[sorted.count - 1] * 1000))
        } else if !measureLead {
            if taps { print("\(pairs.count - failed)/\(pairs.count) renders passed the gate and the glitch checks") }
            if memory { print("peak memory footprint of the whole run: \(megabytes(MashupMemory.footprint().peak))") }
        }
    }

    /// How far the stretched voices run ahead of the nominal clip timeline (MashupPlanner.Options.rendererLeadSeconds):
    /// for the lead's body and each guest turn, the offset at which the planner's level prediction from the source
    /// envelope best matches the 10 ms levels of the clip this stretcher actually rendered.
    static func measureRendererLead(plan: MashupPlan, lead: MashupSongAnalysis, guest: MashupSongAnalysis, leadStems: MashupStemSource,
                                    guestStems: MashupStemSource, settings: MashupStretcher.Settings) throws -> [Double] {
        let bar = plan.barSeconds
        let leadShape = try MashupPlanner.shape(lead), guestShape = try MashupPlanner.shape(guest)
        var found: [Double] = []
        func measure(_ label: String, _ song: MashupSongAnalysis, _ stems: MashupStemSource, bar i: Int, bars: Int, seconds: Double, semis: Double) throws {
            let y = try MashupRenderer.clip(song, stems, .vocals, bar: i, bars: bars, seconds: seconds, semitones: semis, settings: settings)
            let measured = MashupDSP.levelsDb(MashupDSP.mono(y))
            let env = song.vocalEnvelope.monoDb.values
            var best = 0.0, bestError = Double.infinity
            for step in -30...30 {
                let offset = Double(step) / 1000
                let c = MashupPlanner.clip(song, from: i, nsrc: bars, target: seconds, rendererLead: offset)
                var e = 0.0, count = 0.0
                for k in 0..<min(measured.count, c.frames) {
                    let p = c.level(env, k, silent: -180)
                    guard max(p, measured[k]) > -45 else { continue }
                    e += abs(max(p, -70) - max(measured[k], -70)); count += 1
                }
                if count > 0, e / count < bestError { bestError = e / count; best = offset }
            }
            print(String(format: "  %@: stretched voice leads by %+.0f ms (mean level error %.2f dB at that offset)", label, best * 1000, bestError))
            found.append(best)
        }
        // Three body blocks of the lead, and each guest turn.
        let n = plan.blockCount
        for q in [n / 4, n / 2, 3 * n / 4] {
            try measure("lead block \(q)", lead, leadStems, bar: leadShape.barOf(q), bars: 4 * leadShape.per, seconds: 4 * bar, semis: Double(plan.settings.leadSemis))
        }
        for t in plan.turns {
            let bars = t.leadInBars + 4 * t.guestBlocks.count + 3
            try measure("guest turn @\(t.leadBlock)", guest, guestStems, bar: guestShape.barOf(t.guestBlocks[0]) - t.leadInBars * guestShape.per,
                        bars: bars * guestShape.per, seconds: Double(bars) * bar, semis: Double(plan.settings.guestSemis))
        }
        return found
    }
}
