import AVFoundation
import CoreML
import CryptoKit
import Foundation

// MARK: - Beat tracker tests
//
// Numeric tests of Mixr/Models/BeatTracker*.swift. The references come from
// Scripts/beat_tracker_reference.py: the beat_this Python pipeline with the same
// Core ML model file (BeatThis-w8). Run through Scripts/run_beat_tests.sh.
//
//   beat_tests <repo>                           every committed test
//   beat_tests <repo> emit-clip <rate> <out.wav>   the synthetic clip (16-bit stereo) the fixtures are built from
//   beat_tests <repo> songs <songs.json>        local only: real songs against Python's numbers; asserts nothing
//
// Tolerances are the acceptance limits and are enforced.

let melTolerance: Float = 1e-3
let frameSeconds = 0.02
let gridTolerance = 0.003

// MARK: Reporting

struct TestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

var passed = 0
var failed = 0

func section(_ title: String) { print("\n== \(title)") }

func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    if ok { passed += 1 } else { failed += 1 }
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
}

func note(_ text: String) { print("      \(text)") }

func fmt(_ value: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", value) }

// MARK: Files

func sha256Hex(_ samples: [Int16]) -> String {
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func writeWAV16(_ url: URL, interleaved: [Int16], channels: Int, sampleRate: Int) throws {
    var data = Data()
    func text(_ value: String) { data.append(contentsOf: Array(value.utf8)) }
    func u16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
    func u32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
    let bytes = interleaved.count * 2
    text("RIFF"); u32(36 + bytes); text("WAVE")
    text("fmt "); u32(16); u16(1); u16(channels); u32(sampleRate)
    u32(sampleRate * channels * 2); u16(channels * 2); u16(16)
    text("data"); u32(bytes)
    data.append(interleaved.withUnsafeBufferPointer { Data(buffer: $0) })
    try data.write(to: url)
}

/// Decodes any file AVFoundation reads: one float array per channel at the file's own rate.
func readAudio(_ url: URL) throws -> (channels: [[Float]], sampleRate: Double) {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { throw TestError("no buffer") }
    var channels = [[Float]](repeating: [], count: Int(format.channelCount))
    while file.framePosition < file.length {
        try file.read(into: buffer, frameCount: 65_536)
        let count = Int(buffer.frameLength)
        if count == 0 { break }
        for c in channels.indices { channels[c].append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![c], count: count)) }
    }
    return (channels, format.sampleRate)
}

// MARK: The synthetic clip
//
// A drum-like pattern in 4/4 at 127.3 BPM (not a round number), 40 s, made with
// + - * / and floor only (no libm), so every machine produces the same samples:
// kick on beats 1 and 3 (heavier on 1), snare on 2 and 4, eighth-note hats with
// open offbeats, a bass note and a chord stab on each bar's downbeat, the root
// following a four-bar progression. Stereo: hats panned left, chord detuned.

enum DrumClip {
    static let bpm = 127.3
    static let seconds = 40.0

    private struct Noise {
        var state: UInt32 = 0x2545_F491
        mutating func next() -> Double {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Double(Int32(bitPattern: state)) / 2_147_483_648
        }
    }

    /// Parabolic sine, phase in cycles.
    private static func osc(_ phase: Double) -> Double {
        let x = phase - phase.rounded(.down)
        return x < 0.5 ? 8 * x * (1 - 2 * x) : -8 * (1 - x) * (1 - 2 * (1 - x))
    }

    static func interleaved(rate: Int) -> [Int16] {
        let r = Double(rate)
        let count = Int(r * seconds)
        var left = [Double](repeating: 0, count: count), right = left
        var noise = Noise()
        let step = 60 / bpm / 2
        let roots: [Double] = [55.0, 65.4, 73.4, 49.0]
        func add(_ start: Int, _ length: Int, _ body: (Int, Double) -> (Double, Double)) {
            for s in 0..<length where start + s < count {
                let remaining = 1 - Double(s) / Double(length)
                let v = body(s, remaining * remaining * remaining)
                left[start + s] += v.0
                right[start + s] += v.1
            }
        }
        for i in 0..<Int(seconds / step) {
            let start = Int(Double(i) * step * r)
            let inBar = i % 8, bar = i / 8
            let root = roots[bar % 4]
            if inBar == 0 || inBar == 4 {                       // kick
                let gain = inBar == 0 ? 1.0 : 0.75
                var phase = 0.0
                add(start, Int(0.28 * r)) { s, env in
                    let t = Double(s) / r
                    phase += (45 + 110 * max(0, 1 - t / 0.06) * max(0, 1 - t / 0.06)) / r
                    let v = gain * 0.9 * env * osc(phase)
                    return (v, v)
                }
            }
            if inBar == 2 || inBar == 6 {                       // snare
                var tone = 0.0
                add(start, Int(0.20 * r)) { s, env in
                    tone += 190 / r
                    let v = 0.55 * env * noise.next() + 0.25 * env * env * osc(tone)
                    return (v, v)
                }
            }
            var previous = 0.0                                  // hats: differentiated noise
            let open = inBar % 2 == 1
            add(start, Int((open ? 0.09 : 0.04) * r)) { _, env in
                let n = noise.next()
                let v = (n - previous) * 0.5 * env * (inBar == 0 ? 0.22 : 0.16)
                previous = n
                return (v * 1.0, v * 0.6)
            }
            if inBar == 0 || inBar == 3 || inBar == 6 {         // bass
                var phase = 0.0
                add(start, Int(0.25 * r)) { _, env in
                    phase += root / r
                    let v = 0.45 * env * osc(phase)
                    return (v, v)
                }
            }
            if inBar == 0 {                                     // chord stab on the downbeat
                var phases = [0.0, 0.0, 0.0]
                let ratios = [4.0, 5.0, 6.0]
                add(start, Int(0.45 * r)) { _, env in
                    var l = 0.0, rr = 0.0
                    for c in 0..<3 {
                        phases[c] += root * ratios[c] / r
                        l += osc(phases[c]) * 0.09
                        rr += osc(phases[c] * 1.004) * 0.09
                    }
                    return (l * env, rr * env)
                }
            }
        }
        var peak = 1e-9
        for i in 0..<count { peak = max(peak, abs(left[i]), abs(right[i])) }
        let scale = 0.8 / peak
        var out = [Int16](repeating: 0, count: count * 2)
        for i in 0..<count {
            out[2 * i] = Int16((left[i] * scale * 32_767).rounded())
            out[2 * i + 1] = Int16((right[i] * scale * 32_767).rounded())
        }
        return out
    }

    /// The decoded clip as a decoder returns it: int16 / 32768, one array per channel.
    static func channels(rate: Int) -> (channels: [[Float]], interleaved: [Int16]) {
        let pcm = interleaved(rate: rate)
        var l = [Float](), r = [Float]()
        l.reserveCapacity(pcm.count / 2); r.reserveCapacity(pcm.count / 2)
        for i in stride(from: 0, to: pcm.count, by: 2) { l.append(Float(pcm[i]) / 32768); r.append(Float(pcm[i + 1]) / 32768) }
        return ([l, r], pcm)
    }
}

// MARK: Comparison

/// Same count, and each time within one 20 ms frame of its counterpart.
func timesMatch(_ a: [Double], _ b: [Double]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= frameSeconds + 1e-9 }
}

func worstDifference(_ a: [Double], _ b: [Double]) -> Double {
    zip(a, b).map { abs($0 - $1) }.max() ?? 0
}

/// Times in `a` further than one frame from every time in `b`.
func unmatched(_ a: [Double], _ b: [Double]) -> Int {
    guard !b.isEmpty else { return a.count }
    return a.filter { t in (b.map { abs($0 - t) }.min() ?? .infinity) > frameSeconds + 1e-9 }.count
}

func medianSpacing(_ bars: [Double]) -> Double {
    let d = zip(bars.dropFirst(), bars).map { $0 - $1 }.sorted()
    return d.isEmpty ? 0 : d[d.count / 2]
}

// MARK: Fixtures

struct Reference {
    var beats: [Double], downbeats: [Double]
    var bars: [Double], barLength: Double, cover: Double, rms: Double, accepted: Bool
    var sha: String

    init(_ json: [String: Any]) {
        beats = json["beats"] as! [Double]
        downbeats = json["downbeats"] as! [Double]
        let grid = json["grid"] as! [String: Any]
        bars = grid["bars"] as! [Double]
        barLength = grid["barLength"] as! Double
        cover = grid["cover"] as! Double
        rms = grid["rms"] as! Double
        accepted = grid["accepted"] as! Bool
        sha = json["sha256"] as? String ?? ""
    }
}

func loadReferences(_ folder: URL) throws -> (clips: [String: Reference], mel: [Float], melFrames: Int) {
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("reference.json"))) as! [String: Any]
    var clips: [String: Reference] = [:]
    for (key, value) in json["clips"] as! [String: Any] { clips[key] = Reference(value as! [String: Any]) }
    let data = try Data(contentsOf: folder.appendingPathComponent("mel22050.f32"))
    let mel = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    return (clips, mel, (json["melFrames"] as! NSNumber).intValue)
}

// MARK: - Tests

func modelURL(_ repo: URL) -> URL {
    repo.appendingPathComponent("Mixr/Resources/BeatTracker/BeatThis-w8.mlpackage")
}

func computeUnits() -> MLComputeUnits {
    switch ProcessInfo.processInfo.environment["BEAT_UNITS"] ?? "all" {
    case "cpu": return .cpuOnly
    case "gpu": return .cpuAndGPU
    default: return .all
    }
}

func runTests(_ repo: URL) throws {
    let fixtures = repo.appendingPathComponent("DevTests/Fixtures/BeatTracker")
    let reference = try loadReferences(fixtures)
    let tracker = try BeatTracker(modelURL: modelURL(repo), computeUnits: computeUnits())

    section("Synthetic clip is the one the fixtures were built from")
    var clips: [Int: (channels: [[Float]], interleaved: [Int16])] = [:]
    for rate in [22_050, 44_100, 48_000] {
        let clip = DrumClip.channels(rate: rate)
        clips[rate] = clip
        check("\(rate) Hz clip matches its fixture hash", sha256Hex(clip.interleaved) == reference.clips["\(rate)"]!.sha)
    }

    section("Log-mel against Python")
    let clip22 = clips[22_050]!.channels
    let mono22 = BeatTrackerDSP.mixToMono(clip22)
    let mel = BeatTrackerDSP.logMel(mono22)
    check("same frame count (\(mel.frames))", mel.frames == reference.melFrames)
    var worst: Float = 0
    for i in 0..<min(mel.values.count, reference.mel.count) { worst = max(worst, abs(mel.values[i] - reference.mel[i])) }
    check("largest absolute difference <= \(melTolerance)", mel.frames == reference.melFrames && worst <= melTolerance, "worst \(worst)")

    section("Resampler against soxr (first 12 s of the clip at 22050 Hz)")
    for rate in [44_100, 48_000] {
        let data = try Data(contentsOf: fixtures.appendingPathComponent("resample\(rate).f32"))
        let soxr = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let mine = BeatTrackerDSP.resample(BeatTrackerDSP.mixToMono(clips[rate]!.channels), from: Double(rate))
        var worstSample: Float = 0
        for i in 0..<min(soxr.count, mine.count) { worstSample = max(worstSample, abs(mine[i] - soxr[i])) }
        check("\(rate) Hz -> 22050 Hz: largest absolute difference <= 2e-3", mine.count >= soxr.count && worstSample <= 2e-3, "worst \(worstSample)")
    }

    section("Core ML on Python's mel: same frames")
    let r22 = reference.clips["22050"]!
    let logits = try tracker.frameLogits(mel: reference.mel, frames: reference.melFrames)
    let picked = BeatTrackerPeaks.pick(beat: logits.beat, downbeat: logits.downbeat)
    check("beats on the same frames (\(picked.beats.count) vs \(r22.beats.count))",
          picked.beats.count == r22.beats.count && worstDifference(picked.beats, r22.beats) < 1e-9,
          "worst \(worstDifference(picked.beats, r22.beats) * 1000) ms")
    check("downbeats on the same frames (\(picked.downbeats.count) vs \(r22.downbeats.count))",
          picked.downbeats.count == r22.downbeats.count && worstDifference(picked.downbeats, r22.downbeats) < 1e-9,
          "worst \(worstDifference(picked.downbeats, r22.downbeats) * 1000) ms")
    check("the clip has beats and downbeats to compare", r22.beats.count >= 40 && r22.downbeats.count >= 10)

    section("Full pipeline through the Swift resampler")
    var shiftedProbe: [Double] = [], shiftedReference: [Double] = []
    for rate in [44_100, 48_000] {
        let ref = reference.clips["\(rate)"]!
        let result = try tracker.analyze(channels: clips[rate]!.channels, sampleRate: Double(rate))
        check("\(rate) Hz beats: same count, each within one frame (\(result.beats.count) vs \(ref.beats.count))",
              timesMatch(result.beats, ref.beats), "worst \(fmt(worstDifference(result.beats, ref.beats) * 1000)) ms")
        check("\(rate) Hz downbeats: same count, each within one frame (\(result.downbeats.count) vs \(ref.downbeats.count))",
              timesMatch(result.downbeats, ref.downbeats), "worst \(fmt(worstDifference(result.downbeats, ref.downbeats) * 1000)) ms")
        let g = result.grid
        check("\(rate) Hz bar grid accepted like Python (\(g.accepted) vs \(ref.accepted))", g.accepted == ref.accepted)
        check("\(rate) Hz bar count (\(g.bars.count) vs \(ref.bars.count))", g.bars.count == ref.bars.count)
        let firstError = abs(g.firstBar - (ref.bars.first ?? 0)), lengthError = abs(g.barLength - ref.barLength)
        check("\(rate) Hz first bar and bar length within \(Int(gridTolerance * 1000)) ms",
              firstError <= gridTolerance && lengthError <= gridTolerance,
              "first \(fmt(firstError * 1000, 2)) ms, length \(fmt(lengthError * 1000, 2)) ms, cover \(fmt(g.cover, 2)) vs \(fmt(ref.cover, 2)), rms \(fmt(g.rms * 1000, 1)) vs \(fmt(ref.rms * 1000, 1)) ms")
        if rate == 44_100 { shiftedProbe = result.beats; shiftedReference = ref.beats }
    }

    section("Negative: the comparison fails when beats are shifted by two frames")
    check("unshifted beats pass the comparison", timesMatch(shiftedProbe, shiftedReference))
    let shifted = shiftedProbe.map { $0 + 2 * frameSeconds }
    check("beats shifted by two frames fail it", !timesMatch(shifted, shiftedReference),
          "worst \(fmt(worstDifference(shifted, shiftedReference) * 1000)) ms")
}

// MARK: - Local measurement on real songs

func runSongs(_ repo: URL, _ referenceFile: URL) throws {
    let tracker = try BeatTracker(modelURL: modelURL(repo), computeUnits: computeUnits())
    let list = try JSONSerialization.jsonObject(with: Data(contentsOf: referenceFile)) as! [[String: Any]]
    print(String(format: "%-28@ %-11@ %-9@ %-11@ %-9@ %-8@", "song" as NSString, "beats S/P" as NSString, ">1 frame" as NSString,
                 "bars S/P" as NSString, "grid ms" as NSString, "secs" as NSString))
    for entry in list {
        let name = entry["name"] as! String
        let ref = Reference(entry)
        let started = Date()
        let audio = try readAudio(URL(fileURLWithPath: entry["path"] as! String))
        let decoded = Date()
        let result = try tracker.analyze(channels: audio.channels, sampleRate: audio.sampleRate)
        let finished = Date()
        let offset = (result.grid.firstBar - (ref.bars.first ?? 0)) * 1000
        let line = String(format: "%-28@ %4d/%-6d %-9d %4d/%-6d %-9@ %4.1f (decode %.1f, %.0f s of audio)",
                          String(name.prefix(28)) as NSString, result.beats.count, ref.beats.count, unmatched(result.beats, ref.beats),
                          result.grid.bars.count, ref.bars.count, fmt(offset, 1) as NSString,
                          finished.timeIntervalSince(decoded), decoded.timeIntervalSince(started),
                          Double(audio.channels[0].count) / audio.sampleRate)
        print(line)
    }
}

// MARK: - Entry

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { print("usage: beat_tests <repo> [emit-clip <rate> <out.wav> | songs <songs.json>]"); exit(2) }
let repo = URL(fileURLWithPath: arguments[1])
do {
    if arguments.count >= 5, arguments[2] == "emit-clip" {
        let rate = Int(arguments[3])!
        try writeWAV16(URL(fileURLWithPath: arguments[4]), interleaved: DrumClip.interleaved(rate: rate), channels: 2, sampleRate: rate)
    } else if arguments.count >= 4, arguments[2] == "songs" {
        try runSongs(repo, URL(fileURLWithPath: arguments[3]))
    } else {
        try runTests(repo)
        print("\n\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
} catch {
    print("ERROR: \(error)")
    exit(1)
}
