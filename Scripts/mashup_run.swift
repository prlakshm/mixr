// Runs the whole mashup engine on two audio files with the app's own stages (MashupEngineRunner): Spleeter stems,
// the beat tracker, the song analyzer, the planner, the renderer and the quality gate, with the bounded safer-plan
// retry. A developer tool, not part of the app target.
//
//   Scripts/build_mashup_run.sh /path/to/mashup_run
//   mashup_run --work DIR --out DIR [options] FIRST.audio SECOND.audio
//
// The first song leads. Per-song work (stems, analysis.json) is cached under DIR/<key>, so a second run with the same
// --work is fast. The songs and any lyric files are copyrighted: they are read, never copied, nothing is written
// into the repository, and word text is never printed.
//
// Options:
//   --work DIR / --out DIR     the cache folder / where mix.wav, mix.plan.json and mix.report.json go
//   --key-a / --key-b NAME     the song's cache folder and analysis id (default: the file name without extension)
//   --title-a / --artist-a / --title-b / --artist-b
//   --words-a / --words-b FILE a transcript: JSON {"words": [{"t": seconds, "word": text}, ...]} (the text stays in memory)
//   --stems-a / --stems-b DIR  stems the caller already has (vocals.wav, drums.wav, bass.wav, other.wav at 44.1 kHz)
//   --bars-a / --bars-b FILE   bar starts the caller already has: JSON [seconds, ...] or {"barStarts": [...]}
//   --weights DIR              the stem separator's weights (default Mixr/Resources/StemSeparation under the current folder)
//   --model PATH               the beat tracker (default Mixr/Resources/BeatTracker/BeatThis-w8.mlpackage)
//   --riser FILE|none          the riser sound effect (default Mixr/Resources/SFX/riser.wav)
//   --name NAME                the mix's file name stem (default mix)
//   --float                    32-bit float mix
//   --max-retries N            0...2 (default 2)
//   --memory                   print the process's peak memory footprint after each stage and at the end
//
// Exit code 0 when the mix passed the gate and the glitch checks, 1 when it did not, 2 on a usage or stage error.
import Foundation

@main
struct MashupRunCLI {
    static func fail(_ message: String, code: Int32 = 2) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(code)
    }

    static func megabytes(_ bytes: Int) -> String { String(format: "%.0f MB", Double(bytes) / 1_048_576) }

    static func readWords(_ path: String) -> [MashupWord] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = json["words"] as? [[String: Any]] else { fail("cannot read words from \(path) (expected {\"words\": [{\"t\", \"word\"}]})") }
        return raw.map { MashupWord(t: ($0["t"] as? NSNumber)?.doubleValue ?? 0, text: ($0["word"] as? String) ?? "") }
    }

    static func readBars(_ path: String) -> [Double] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let json = try? JSONSerialization.jsonObject(with: data) else { fail("cannot read bar starts from \(path)") }
        let raw = (json as? [Any]) ?? ((json as? [String: Any])?["barStarts"] as? [Any]) ?? ((json as? [String: Any])?["bars"] as? [Any])
        guard let raw else { fail("\(path) holds neither [seconds...] nor {\"barStarts\": [...]}") }
        return raw.map { ($0 as? NSNumber)?.doubleValue ?? 0 }
    }

    static func main() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        var args = Array(CommandLine.arguments.dropFirst())
        var work: URL? = nil, out: URL? = nil
        var songs = [MashupRunnerSong?](repeating: nil, count: 2)
        var files: [String] = []
        var titles = [String?](repeating: nil, count: 2), artists = [String?](repeating: nil, count: 2), keys = [String?](repeating: nil, count: 2)
        var words = [String?](repeating: nil, count: 2), stems = [String?](repeating: nil, count: 2), bars = [String?](repeating: nil, count: 2)
        var weights = "Mixr/Resources/StemSeparation", model = "Mixr/Resources/BeatTracker/BeatThis-w8.mlpackage", riserPath = "Mixr/Resources/SFX/riser.wav"
        var name = "mix", float = false, memory = false, retries = 2
        func value(_ flag: String) -> String {
            guard !args.isEmpty else { fail("\(flag) needs a value") }
            return args.removeFirst()
        }
        while !args.isEmpty {
            let a = args.removeFirst()
            switch a {
            case "--work": work = URL(fileURLWithPath: value(a))
            case "--out": out = URL(fileURLWithPath: value(a))
            case "--key-a": keys[0] = value(a)
            case "--key-b": keys[1] = value(a)
            case "--title-a": titles[0] = value(a)
            case "--title-b": titles[1] = value(a)
            case "--artist-a": artists[0] = value(a)
            case "--artist-b": artists[1] = value(a)
            case "--words-a": words[0] = value(a)
            case "--words-b": words[1] = value(a)
            case "--stems-a": stems[0] = value(a)
            case "--stems-b": stems[1] = value(a)
            case "--bars-a": bars[0] = value(a)
            case "--bars-b": bars[1] = value(a)
            case "--weights": weights = value(a)
            case "--model": model = value(a)
            case "--riser": riserPath = value(a)
            case "--name": name = value(a)
            case "--float": float = true
            case "--memory": memory = true
            case "--max-retries": retries = Int(value(a)) ?? 2
            default:
                if a.hasPrefix("--") { fail("unknown option \(a)") }
                files.append(a)
            }
        }
        guard let work, let out, files.count == 2 else { fail("usage: mashup_run --work DIR --out DIR [options] FIRST.audio SECOND.audio   (see the header of Scripts/mashup_run.swift)") }
        for i in 0..<2 {
            let url = URL(fileURLWithPath: files[i])
            songs[i] = MashupRunnerSong(audioFile: url, key: keys[i] ?? url.deletingPathExtension().lastPathComponent, title: titles[i], artist: artists[i],
                                        words: words[i].map(readWords), stemsDirectory: stems[i].map { URL(fileURLWithPath: $0) }, barStarts: bars[i].map(readBars))
        }
        var options = MashupRunnerOptions()
        options.maxRetries = retries
        options.floatMix = float
        if riserPath != "none" {
            guard let audio = try? MashupWAV.read(URL(fileURLWithPath: riserPath)), audio.sampleRate == 44_100 else { fail("cannot read the riser at \(riserPath) (run from the repository root, or pass --riser FILE or --riser none)") }
            options.riser = audio.channels
        }
        let request = MashupRunnerRequest(first: songs[0]!, second: songs[1]!, workDirectory: work, outputDirectory: out, mixName: name, options: options)
        let stages = MashupEngineStages.live(MashupLiveStageConfig(stemWeightsDirectory: URL(fileURLWithPath: weights), beatModelURL: URL(fileURLWithPath: model)))

        let result: MashupRunnerResult
        do {
            result = try MashupEngineRunner.runBlocking(request, stages: stages)
        } catch let error as MashupRunnerError {
            fail("\(error)")
        }

        print("stage seconds:")
        for t in result.timings where t.stage != .input {
            let who = t.song.map { " \(["A", "B"][$0])" } ?? ""
            print(String(format: "  %-8@%@  %7.1f s%@%@", t.stage.rawValue, who, t.seconds, t.cached ? "  (cached)" : "", memory ? "  footprint \(megabytes(t.footprintBytes))" : ""))
        }
        print(String(format: "  total %.1f s", result.totalSeconds))
        let p = result.plan
        print("plan: lead \(p.settings.lead), guest \(p.settings.guest), \(p.settings.style.rawValue), \(p.settings.bpm) bpm, key moves \(p.settings.guestSemis)/\(p.settings.leadSemis), \(p.turns.count) turns, ending \(p.ending.mode.rawValue)")
        for a in result.attempts {
            print("attempt \(a.index + 1): gate \(a.gate.passed ? "PASS" : "FAIL"), glitch checks \(a.glitches.passed ? "PASS" : "FAIL")  (render \(String(format: "%.1f", a.renderSeconds)) s)")
            if !a.appliedSteps.isEmpty { print("  applied for the next attempt: \(a.appliedSteps.map(\.rawValue).joined(separator: ", "))") }
            if !a.unsupportedSteps.isEmpty { print("  unsupported (no option): \(a.unsupportedSteps.map(\.rawValue).joined(separator: ", "))") }
            if !a.skippedSteps.isEmpty { print("  supported but not applied (retries used up): \(a.skippedSteps.map(\.rawValue).joined(separator: ", "))") }
        }
        let last = result.attempts[result.attempts.count - 1]
        print(last.gate.text)
        print(last.glitches.text)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let base = out.appendingPathComponent(name).path
        try encoder.encode(result.plan).write(to: URL(fileURLWithPath: base + ".plan.json"))
        try encoder.encode(result.renderReport).write(to: URL(fileURLWithPath: base + ".report.json"))
        print("outcome: \(result.outcome.rawValue); mix \(result.mixURL.path)")
        print("peak memory footprint of the run: \(megabytes(result.peakFootprintBytes))")
        exit(result.outcome == .passed ? 0 : 1)
    }
}
