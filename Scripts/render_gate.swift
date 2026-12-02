// Runs the app's rendered-PCM quality gate (AutoRenderQualityGate) on
// audio files, for checking real renders against the Python critics.
//
//   xcrun swiftc -O -parse-as-library Mixr/Models/AutoRenderMeters.swift \
//       Mixr/Models/AutoRenderQualityGate.swift Scripts/render_gate.swift -o /tmp/render_gate
//   /tmp/render_gate DIR_OR_WAV...
//
// For each <name>.wav it also reads optional voice taps <name>.lead.wav /
// <name>.guest.wav and optional <name>.json metadata (the same formats
// Scripts/render_gate_parity.py reads: fixture keys, or a prototype render
// JSON with bar / report.turns / last_word / ending). Prints each gate report
// with its measured values and the time the gate took.
import AVFoundation
import Foundation

@main
struct RenderGateCLI {
    static func read(_ url: URL) throws -> (channels: [[Float]], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw NSError(domain: "render_gate", code: 1)
        }
        try file.read(into: buffer)
        let n = Int(buffer.frameLength)
        let channels = (0..<Int(file.processingFormat.channelCount)).map { c in
            Array(UnsafeBufferPointer(start: buffer.floatChannelData![c], count: n))
        }
        return (channels, file.processingFormat.sampleRate)
    }

    static func input(for wav: URL) throws -> AutoRenderQualityGate.Input {
        let (channels, fs) = try read(wav)
        var input = AutoRenderQualityGate.Input(channels: channels, sampleRate: fs)
        let stem = wav.deletingPathExtension()
        let lead = URL(fileURLWithPath: stem.path + ".lead.wav"), guest = URL(fileURLWithPath: stem.path + ".guest.wav")
        if FileManager.default.fileExists(atPath: lead.path) { input.leadVoice = try read(lead).channels[0] }
        if FileManager.default.fileExists(atPath: guest.path) { input.guestVoice = try read(guest).channels[0] }
        let meta = URL(fileURLWithPath: stem.path + ".json")
        guard let data = try? Data(contentsOf: meta),
              let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return input }
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        if d["report"] != nil {
            let report = d["report"] as? [String: Any] ?? [:]
            let bar = num(d["bar"])
            input.barSeconds = bar
            let turns = report["turns"] as? [[String: Any]] ?? []
            input.handoffSeconds = turns.flatMap { [num($0["t_in"]), num($0["t_out"])].compactMap { $0 } }
            input.editSeconds = input.handoffSeconds
            input.lastWordSeconds = num(report["last_word"])
            input.ending = (report["ending"] as? String) == "fade" ? .fade : .playOut
            if let bar, let sections = d["sections"] as? [[String: Any]] {
                // Python truthiness: the prototype stores e.g. "guest" here.
                func truthy(_ v: Any?) -> Bool {
                    switch v {
                    case nil, is NSNull: false
                    case let s as String: !s.isEmpty
                    case let n as NSNumber: n.doubleValue != 0
                    default: true
                    }
                }
                input.layers = sections.compactMap { s in
                    guard truthy(s["layer"]), let start = num(s["start"]), let bars = num(s["bars"]) else { return nil }
                    return AutoRenderMeters.LayerRange(start: start * bar, end: (start + bars) * bar)
                }
            }
        } else {
            if let v = num(d["intro_skip"]) { input.introSkipSeconds = v }
            if let v = num(d["outro_skip"]) { input.outroSkipSeconds = v }
            input.editSeconds = (d["edits"] as? [Any] ?? []).compactMap(num)
            input.handoffSeconds = (d["handoffs"] as? [Any] ?? []).compactMap(num)
            input.barSeconds = num(d["bar"])
            input.lastWordSeconds = num(d["last_word"])
            input.ending = (d["ending"] as? String) == "fade" ? .fade : .playOut
            input.layers = (d["layers"] as? [[Any]] ?? []).compactMap { l in
                guard l.count >= 2, let a = num(l[0]), let b = num(l[1]) else { return nil }
                return AutoRenderMeters.LayerRange(start: a, end: b, guestInFront: (l.count > 2 ? l[2] as? Bool : nil) ?? false)
            }
        }
        return input
    }

    static func main() throws {
        var wavs: [URL] = []
        for arg in CommandLine.arguments.dropFirst() {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: arg, isDirectory: &isDir)
            if isDir.boolValue {
                let items = try FileManager.default.contentsOfDirectory(atPath: arg).sorted()
                wavs += items.filter { $0.hasSuffix(".wav") && !$0.hasSuffix(".lead.wav") && !$0.hasSuffix(".guest.wav") }
                    .map { URL(fileURLWithPath: arg).appendingPathComponent($0) }
            } else {
                wavs.append(URL(fileURLWithPath: arg))
            }
        }
        guard !wavs.isEmpty else {
            print("usage: render_gate DIR_OR_WAV...")
            exit(2)
        }
        var failed = 0
        for wav in wavs {
            let t0 = Date()
            let input = try input(for: wav)
            let report = AutoRenderQualityGate.evaluate(input)
            let ms = Date().timeIntervalSince(t0) * 1000
            print("\(wav.deletingPathExtension().lastPathComponent)  (\(String(format: "%.0f", ms)) ms incl. decode)")
            print(report.text)
            if !report.passed { failed += 1 }
        }
        print("\(wavs.count - failed)/\(wavs.count) passed")
    }
}
