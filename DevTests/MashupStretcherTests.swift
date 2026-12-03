import Foundation

// Standalone harness for the app's time-stretcher (Mixr/Models/MashupStretcher.swift over the vendored
// Signalsmith Stretch) — NOT part of the app target. Run from the repo root with:
//
//   Scripts/run_auto_remix_tests.sh stretch
//
// Every fixture is synthetic, deterministic and copyright-free (sines, a click train, noise bursts).
// The checks: exact output length, pitch error, click timing, level, bit-for-bit agreement with the Python
// prototype's reference tool (DevTests/Support/ss_stretch_reference.cpp, built from the same vendored headers,
// and the owner's prebuilt binary when it is on this Mac), the too-short fallback, and determinism.
// The speed in times-real-time is printed at the end.
//
// These are measurements of the stretcher's mechanics. They say nothing about how a setting sounds.

setvbuf(stdout, nil, _IOLBF, 0)  // keep the log in order even when stdout is a file

var failures = 0
var passes = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    if ok { passes += 1 } else { failures += 1 }
}
func info(_ s: String) { print("INFO  \(s)") }

let fs = 44_100.0
let env = ProcessInfo.processInfo.environment

// MARK: - Deterministic fixtures

struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in −1…1.
    mutating func bipolar() -> Float { Float(Double(next() >> 11) / Double(1 << 53) * 2 - 1) }
}

func sine(_ hz: Double, seconds: Double, amplitude: Float = 0.5) -> [Float] {
    (0..<Int(seconds * fs)).map { amplitude * Float(sin(2 * Double.pi * hz * Double($0) / fs)) }
}

/// One-sample clicks every `every` seconds, the first at `first`.
func clickTrain(seconds: Double, every: Double, first: Double, amplitude: Float = 0.8) -> (samples: [Float], times: [Double]) {
    var x = [Float](repeating: 0, count: Int(seconds * fs))
    var times: [Double] = []
    var t = first
    while t < seconds - 0.2 {
        let i = Int((t * fs).rounded())
        x[i] = amplitude
        times.append(Double(i) / fs)
        t += every
    }
    return (x, times)
}

/// White-noise bursts `length` seconds long starting at each of `starts`, silence between.
func noiseBursts(seconds: Double, starts: [Double], length: Double, amplitude: Float = 0.4, seed: UInt64 = 11) -> [Float] {
    var rng = SplitMix64(state: seed)
    var x = [Float](repeating: 0, count: Int(seconds * fs))
    for s in starts {
        let a = Int(s * fs), b = min(x.count, Int((s + length) * fs))
        for i in a..<b { x[i] = amplitude * rng.bipolar() }
    }
    return x
}

/// The mixed stereo fixture for the reference-tool comparison: two sines, clicks and noise bursts, with the two
/// channels different.
func mixedStereo(seconds: Double) -> [[Float]] {
    let n = Int(seconds * fs)
    var rng = SplitMix64(state: 7)
    var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / fs
        l[i] = Float(0.4 * sin(2 * Double.pi * 440 * t) + 0.2 * sin(2 * Double.pi * 97 * t))
        r[i] = Float(0.4 * sin(2 * Double.pi * 554.37 * t))
    }
    var k = 0
    while k < n { l[k] += 0.5; r[k] -= 0.5; k += Int(fs / 2) }
    for b in 0..<3 {
        let s = Int((1.3 + 1.5 * Double(b)) * fs)
        for i in min(s, n)..<min(n, s + Int(fs / 5)) {
            let v = 0.3 * rng.bipolar()
            l[i] += v; r[i] += 0.5 * v
        }
    }
    return [l, r]
}

// MARK: - Measurements

/// Frequency of a clean tone from its rising zero crossings between `from` and `to` seconds.
func frequency(_ x: [Float], from: Double, to: Double) -> Double {
    let a = max(1, Int(from * fs)), b = min(x.count, Int(to * fs))
    var first = -1.0, last = -1.0, count = 0
    for i in a..<b where x[i - 1] < 0 && x[i] >= 0 {
        let t = Double(i - 1) + Double(-x[i - 1]) / Double(x[i] - x[i - 1])
        if first < 0 { first = t }
        last = t
        count += 1
    }
    return count > 1 ? Double(count - 1) / ((last - first) / fs) : 0
}
func cents(_ f: Double, _ ref: Double) -> Double { f > 0 ? 1200 * log2(f / ref) : .infinity }
func rmsDB(_ x: [Float], from: Double, to: Double) -> Double {
    let a = max(0, Int(from * fs)), b = min(x.count, Int(to * fs))
    guard b > a else { return -200 }
    var s = 0.0
    for i in a..<b { s += Double(x[i]) * Double(x[i]) }
    return 10 * log10(s / Double(b - a) + 1e-20)
}
func maxAbsDifference(_ a: [[Float]], _ b: [[Float]]) -> Float {
    var m: Float = 0
    for (x, y) in zip(a, b) { for i in 0..<min(x.count, y.count) { m = max(m, abs(x[i] - y[i])) } }
    return m
}
func bitIdentical(_ a: [[Float]], _ b: [[Float]]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { x, y in
        x.count == y.count && zip(x, y).allSatisfy { $0.bitPattern == $1.bitPattern }
    }
}

// MARK: - The reference tool

let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mixr-stretch-tests-\(ProcessInfo.processInfo.processIdentifier)")
try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: scratch) }

func writeRaw(_ channels: [[Float]], to url: URL) throws {
    var data = Data(capacity: channels.reduce(0) { $0 + $1.count } * 4)
    for ch in channels { ch.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: UInt8.self), count: $0.count * 4)) } }
    try data.write(to: url)
}
func readRaw(_ url: URL, channels: Int, frames: Int) throws -> [[Float]] {
    let data = try Data(contentsOf: url)
    guard data.count == channels * frames * 4 else { throw NSError(domain: "raw", code: 1) }
    return (0..<channels).map { c in
        data.withUnsafeBytes { raw in
            (0..<frames).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: (c * frames + $0) * 4, as: UInt32.self))) }
        }
    }
}
/// Runs a reference stretch tool as the Python shim does. nil when the tool refuses the input (exit 5).
func runTool(_ tool: String, _ input: [[Float]], outputFrames: Int, semitones: Double, window: MashupStretcher.Window?, formants: Bool) throws -> [[Float]]? {
    let a = scratch.appendingPathComponent("i.raw"), b = scratch.appendingPathComponent("o.raw")
    try writeRaw(input, to: a)
    try? FileManager.default.removeItem(at: b)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    var args = [a.path, b.path, "\(input.count)", "44100", "\(input[0].count)", "\(outputFrames)", "\(semitones)"]
    if let w = window {
        args += [String(format: "%g", w.blockMilliseconds), String(format: "%g", w.intervalMilliseconds), formants ? "1" : "0"]
    }
    p.arguments = args
    try p.run()
    p.waitUntilExit()
    if p.terminationStatus == 5 { return nil }
    guard p.terminationStatus == 0 else { throw NSError(domain: "tool", code: Int(p.terminationStatus)) }
    return try readRaw(b, channels: input.count, frames: outputFrames)
}

let settings = MashupStretcher.Settings()
let windows: [(name: String, stem: MashupStem)] = [("vocals/other 120/30", .vocals), ("drums 60/15", .drums), ("bass 180/45", .bass)]

// MARK: - 1. Configuration

check("vendored library is Signalsmith Stretch 1.3.2", MashupStretcher.libraryVersion == 10302, "version \(MashupStretcher.libraryVersion)")
do {
    let v = settings.vocals.samples(sampleRate: fs), d = settings.drums.samples(sampleRate: fs), b = settings.bass.samples(sampleRate: fs)
    check("default windows are the auditioned ones, in samples as the reference tool truncates them",
          v == (5292, 1323) && d == (2646, 661) && b == (7938, 1984) && settings.other == settings.vocals,
          "vocals/other \(v), drums \(d), bass \(b)")
    check("formant correction defaults on, and only applies when the pitch moves",
          settings.formantCorrection && settings.correctsFormants(semitones: -1) && settings.correctsFormants(semitones: 2)
            && !settings.correctsFormants(semitones: 0) && !settings.correctsFormants(semitones: 0.005))
    var off = settings
    off.formantCorrection = false
    check("formant correction is an option: off means off at any pitch move", !off.correctsFormants(semitones: -2))
    let back = try JSONDecoder().decode(MashupStretcher.Settings.self, from: JSONEncoder().encode(settings))
    check("settings survive a Codable round trip", back == settings)
} catch {
    check("settings survive a Codable round trip", false, "\(error)")
}

// MARK: - 2. Exact length

do {
    let mono = [sine(330, seconds: 3.0)]
    let stereo = mixedStereo(seconds: 3.0)
    var wrong: [String] = []
    var cases = 0
    for (name, stem) in windows {
        for out in [100_000, 132_300, 144_001, 119_999, 264_600, 66_151] {
            for semis in [0.0, -2.0, 1.0] {
                for input in [mono, stereo] {
                    cases += 1
                    let y = try MashupStretcher.stretch(input, outputFrames: out, sampleRate: fs, semitones: semis,
                                                        window: settings.window(for: stem), formantCorrection: settings.correctsFormants(semitones: semis))
                    if y.channels.count != input.count || !y.channels.allSatisfy({ $0.count == out }) || y.method != .stretched {
                        wrong.append("\(name) \(input.count)ch → \(out) @ \(semis) st")
                    }
                }
            }
        }
    }
    check("output is exactly the requested length (0 ms error), mono and stereo, every window, with and without a pitch move",
          wrong.isEmpty, wrong.isEmpty ? "\(cases) stretches" : wrong.joined(separator: "; "))
    // The Python call: output length = round(frames / stretch factor), half to even.
    let a = try MashupStretcher.timeStretch(mono, sampleRate: fs, stretchFactor: 1.078, semitones: 0, stem: .vocals)
    let expected = Int((132_300 / 1.078).rounded(.toNearestOrEven))
    check("timeStretch: output length is round(frames / stretch factor)", a.channels[0].count == expected, "\(a.channels[0].count) vs \(expected)")
    let half = try MashupStretcher.timeStretch([sine(330, seconds: 1.0)], frames: 0..<44_099, sampleRate: fs, stretchFactor: 2.0, semitones: 0, stem: .vocals)
    check("timeStretch: a half rounds to even, as Python rounds (22049.5 → 22050)", half.channels[0].count == 22_050, "\(half.channels[0].count)")
    // A range selects part of the input without copying: same samples as stretching the slice.
    let whole = mixedStereo(seconds: 4.0)
    let part = try MashupStretcher.stretch(whole, frames: 22_050..<154_350, outputFrames: 140_000, semitones: -1, window: settings.bass, formantCorrection: true)
    let sliced = try MashupStretcher.stretch(whole.map { Array($0[22_050..<154_350]) }, outputFrames: 140_000, semitones: -1, window: settings.bass, formantCorrection: true)
    check("a frame range gives the same samples as stretching a copy of that slice", bitIdentical(part.channels, sliced.channels))
} catch {
    check("exact length", false, "\(error)")
}

// MARK: - 3. Pitch

do {
    // A 440 Hz tone at the tempo ratios the mashups use (about 0.89…1.11), every window; then moved by the
    // key shifts the planner may ask for, with the formant correction as the settings would apply it.
    let tone = sine(440, seconds: 6.0)
    for (name, stem) in windows {
        var tempoOnly = 0.0, moved = 0.0, tempoLevel = 0.0, movedLevel = 0.0
        var movedCase = ""
        for rate in [0.889, 0.913, 1.0, 1.076, 1.111] {
            for semis in [0.0, -2.0, -1.0, 1.0, 2.0] {
                let y = try MashupStretcher.timeStretch([tone], sampleRate: fs, stretchFactor: rate, semitones: semis, stem: stem)
                let dur = Double(y.channels[0].count) / fs
                let f = frequency(y.channels[0], from: 0.5, to: dur - 0.5)
                let c = abs(cents(f, 440 * pow(2, semis / 12)))
                let lv = abs(rmsDB(y.channels[0], from: 0.5, to: dur - 0.5) - rmsDB(tone, from: 0.5, to: 5.5))
                if semis == 0 {
                    tempoOnly = max(tempoOnly, c); tempoLevel = max(tempoLevel, lv)
                } else {
                    if c > moved { moved = c; movedCase = String(format: "rate %.3f, %+.0f st: %.2f Hz", rate, semis, f) }
                    movedLevel = max(movedLevel, lv)
                }
            }
        }
        info(String(format: "440 Hz tone, %@: tempo only %.3f cents, %.2f dB; with a key move %.2f cents (%@), %.2f dB",
                    name, tempoOnly, tempoLevel, moved, movedCase, movedLevel))
        // Changing the tempo alone leaves the note where it was.
        check("\(name): a tempo change alone keeps a 440 Hz tone within 0.1 cent and 0.1 dB (5 ratios, 0.889…1.111)",
              tempoOnly <= 0.1 && tempoLevel <= 0.1, String(format: "%.3f cents, %.3f dB", tempoOnly, tempoLevel))
        // A key move lands within a fraction of a semitone step; the short drum window resolves pitch least well.
        let limit = stem == .drums ? 12.0 : 6.0
        check("\(name): a key move of ±1 or ±2 semitones lands within \(Int(limit)) cents, level within 1.5 dB (20 cases)",
              moved <= limit && movedLevel <= 1.5, String(format: "worst %.2f cents (%@), %.2f dB", moved, movedCase, movedLevel))
    }
    // The formant option changes the processing but not the note.
    let on = try MashupStretcher.stretch([tone], outputFrames: 264_600, semitones: -2, window: settings.vocals, formantCorrection: true)
    let off = try MashupStretcher.stretch([tone], outputFrames: 264_600, semitones: -2, window: settings.vocals, formantCorrection: false)
    let fOn = frequency(on.channels[0], from: 0.5, to: 5.5), fOff = frequency(off.channels[0], from: 0.5, to: 5.5)
    let source = rmsDB(tone, from: 0.5, to: 5.5)
    info(String(format: "440 Hz tone moved −2 st at unchanged tempo (120/30): correction on %.3f Hz, %+.2f dB; off %.3f Hz, %+.2f dB (level against the source)",
                fOn, rmsDB(on.channels[0], from: 0.5, to: 5.5) - source, fOff, rmsDB(off.channels[0], from: 0.5, to: 5.5) - source))
    check("formant correction on or off, the note lands on the same pitch", abs(cents(fOn, fOff)) <= 0.5 && !bitIdentical(on.channels, off.channels),
          String(format: "on %.3f Hz, off %.3f Hz; the option changes the samples: %@", fOn, fOff, bitIdentical(on.channels, off.channels) ? "no" : "yes"))
} catch {
    check("pitch", false, "\(error)")
}

// MARK: - 4. Click timing and noise bursts

do {
    let (clicks, times) = clickTrain(seconds: 8.0, every: 0.5, first: 0.75)
    var worst = 0.0, worstCase = "", spreadWorst = 0.0
    for (name, stem) in windows {
        for rate in [0.889, 1.0, 1.111] {
            let y = try MashupStretcher.timeStretch([clicks], sampleRate: fs, stretchFactor: rate, semitones: 0, stem: stem).channels[0]
            for t in times {
                let expected = t / rate
                let a = max(0, Int((expected - 0.1) * fs)), b = min(y.count, Int((expected + 0.1) * fs))
                // Where the click's energy sits: its centre of energy within ±100 ms, and how far it is smeared.
                var e = 0.0, et = 0.0
                for i in a..<b { let p = Double(y[i]) * Double(y[i]); e += p; et += p * Double(i) }
                guard e > 0 else { worst = .infinity; worstCase = "\(name), rate \(rate): click at \(t) s vanished"; continue }
                let centre = et / e / fs
                var spread = 0.0
                for i in a..<b { let p = Double(y[i]) * Double(y[i]); spread += p * pow(Double(i) / fs - centre, 2) }
                spreadWorst = max(spreadWorst, (spread / e).squareRoot())
                let d = abs(centre - expected) * 1000
                if d > worst { worst = d; worstCase = "\(name), rate \(rate), click at \(t) s" }
            }
        }
    }
    info(String(format: "click train: energy centre off by at most %.2f ms (%@); a click is smeared by up to %.1f ms (RMS width)", worst, worstCase, spreadWorst * 1000))
    check("clicks land where the tempo ratio puts them: energy centre within 3 ms (3 windows × 3 ratios × 15 clicks)", worst <= 3.0,
          String(format: "worst %.2f ms (%@)", worst, worstCase))
    check("a click stays a click: its energy spread (RMS width) is under the stem's block length", spreadWorst * 1000 <= 60,
          String(format: "widest %.1f ms", spreadWorst * 1000))

    let starts = [1.0, 2.5, 4.0, 5.5]
    let bursts = noiseBursts(seconds: 8.0, starts: starts, length: 0.4)
    var onsetWorst = 0.0, burstLevel = 0.0, onsetCase = ""
    for (name, stem) in windows {
        for rate in [0.889, 1.111] {
            let y = try MashupStretcher.timeStretch([bursts], sampleRate: fs, stretchFactor: rate, semitones: 0, stem: stem).channels[0]
            for s in starts {
                let on = s / rate, len = 0.4 / rate
                let plateau = rmsDB(y, from: on + 0.1, to: on + len - 0.1)
                burstLevel = max(burstLevel, abs(plateau - rmsDB(bursts, from: s + 0.1, to: s + 0.3)))
                // Onset: the first 2 ms frame within 6 dB of the burst's own level.
                let h = Int(0.002 * fs)
                var k = max(0, Int((on - 0.15) * fs)) / h
                var found = Double.nan
                while Double(k * h) / fs < on + 0.15 {
                    if rmsDB(y, from: Double(k * h) / fs, to: Double((k + 1) * h) / fs) > plateau - 6 { found = Double(k * h) / fs; break }
                    k += 1
                }
                let d = found.isNaN ? Double.infinity : abs(found - on) * 1000
                if d > onsetWorst { onsetWorst = d; onsetCase = "\(name), rate \(rate), burst at \(s) s" }
            }
        }
    }
    check("noise bursts start where the tempo ratio puts them (within 12 ms) and keep their level (within 1 dB)",
          onsetWorst <= 12 && burstLevel <= 1.0, String(format: "onset off by at most %.1f ms (%@); level within %.2f dB", onsetWorst, onsetCase, burstLevel))
} catch {
    check("click timing", false, "\(error)")
}

// MARK: - 5. Parity with the Python prototype's reference tool

struct ParityCase { var out: Int; var semis: Double; var stem: MashupStem }
let parityCases = [
    ParityCase(out: 291_060, semis: 0, stem: .vocals), ParityCase(out: 240_545, semis: -2, stem: .vocals),
    ParityCase(out: 291_060, semis: -1, stem: .drums), ParityCase(out: 240_545, semis: 1, stem: .bass),
    ParityCase(out: 264_600, semis: 0, stem: .other), ParityCase(out: 245_000, semis: 0, stem: .drums),
    ParityCase(out: 286_000, semis: 2, stem: .bass),
]
func parity(against tool: String, label: String) {
    do {
        let input = mixedStereo(seconds: 6.0)
        var worst: Float = 0, identical = 0
        var worstCase = ""
        for c in parityCases {
            let formants = settings.correctsFormants(semitones: c.semis)
            let ours = try MashupStretcher.stretch(input, outputFrames: c.out, sampleRate: fs, semitones: c.semis,
                                                   window: settings.window(for: c.stem), formantCorrection: formants).channels
            guard let theirs = try runTool(tool, input, outputFrames: c.out, semitones: c.semis, window: settings.window(for: c.stem), formants: formants) else {
                check("\(label): the tool stretches the fixture", false, "refused \(c)")
                continue
            }
            if bitIdentical(ours, theirs) { identical += 1 }
            let d = maxAbsDifference(ours, theirs)
            if d > worst { worst = d; worstCase = "\(c.stem.rawValue) → \(c.out) @ \(c.semis) st" }
        }
        check("\(label): the Swift API returns the same samples, bit for bit (\(parityCases.count) stretches: every window, tempo up and down, key moves with formant correction)",
              identical == parityCases.count, identical == parityCases.count ? "largest difference 0"
                : "\(identical)/\(parityCases.count) identical; largest difference \(worst) (\(worstCase))")
        // The tool's own default preset is the 120/30 window.
        let viaPreset = try runTool(tool, input, outputFrames: 250_000, semitones: 0, window: nil, formants: false)
        let ours = try MashupStretcher.stretch(input, outputFrames: 250_000, semitones: 0, window: .standard, formantCorrection: false).channels
        check("\(label): the 120/30 window is the library's default preset", viaPreset.map { bitIdentical($0, ours) } ?? false)
    } catch {
        check("\(label)", false, "\(error)")
    }
}
if let tool = env["MIXR_STRETCH_REFERENCE_TOOL"], FileManager.default.isExecutableFile(atPath: tool) {
    parity(against: tool, label: "reference tool built from the vendored headers")
} else {
    check("reference tool built from the vendored headers", false, "MIXR_STRETCH_REFERENCE_TOOL is not set; run through Scripts/run_auto_remix_tests.sh stretch")
}
// The binary the owner's Python renders were made with, when this Mac has it (never required).
let prebuilt = env["MIXR_STRETCH_PREBUILT_TOOL"] ?? "/Users/pranavi/Documents/Mixr/portfolio-engine/work/ss-cli/ss_stretch"
if FileManager.default.isExecutableFile(atPath: prebuilt) {
    parity(against: prebuilt, label: "the prototype's prebuilt ss_stretch")
} else {
    info("the prototype's prebuilt ss_stretch is not on this machine: that comparison is skipped")
}

// MARK: - 6. Determinism

do {
    let input = mixedStereo(seconds: 5.0)
    let a = try MashupStretcher.stretch(input, outputFrames: 230_000, semitones: -2, window: settings.vocals, formantCorrection: true)
    let b = try MashupStretcher.stretch(input, outputFrames: 230_000, semitones: -2, window: settings.vocals, formantCorrection: true)
    check("two stretches of the same input are bit-identical", bitIdentical(a.channels, b.channels))
    // Beyond 2x the library draws random phases; the shim's fixed seed keeps even that reproducible.
    let c = try MashupStretcher.stretch(input, outputFrames: 700_000, semitones: 0, window: settings.vocals, formantCorrection: false)
    let d = try MashupStretcher.stretch(input, outputFrames: 700_000, semitones: 0, window: settings.vocals, formantCorrection: false)
    check("a stretch beyond 2x (random phases in the library) is reproducible too", bitIdentical(c.channels, d.channels))
    // Stretching several clips at once (as the renderer will) changes nothing.
    var parallel = [[[Float]]](repeating: [], count: 4)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: 4) { i in
        let y = try? MashupStretcher.stretch(input, outputFrames: 230_000, semitones: -2, window: settings.vocals, formantCorrection: true)
        lock.lock(); parallel[i] = y?.channels ?? []; lock.unlock()
    }
    check("four stretches running at once give the same samples as one alone", parallel.allSatisfy { bitIdentical($0, a.channels) })
} catch {
    check("determinism", false, "\(error)")
}

// MARK: - 7. Too short for the stretcher: plain resample

do {
    // scipy.signal.resample on a fixed 16-sample (and 15-sample) vector, from the prototype's Python environment.
    let x16: [Float] = [0.0, 0.5, -0.25, 0.75, 1.0, -1.0, 0.125, 0.3, -0.6, 0.9, 0.2, -0.45, 0.05, 0.6, -0.8, 0.35]
    let scipy: [(input: [Float], expected: [Float])] = [
        (x16, [0.0000000, 0.2795558, 0.4433643, -0.2500000, 0.0958512, 1.2963614, 1.0000000, -0.5337924, -0.9813237, 0.1250000, 0.6807543, -0.2756489,
               -0.6000000, 0.5048610, 0.9026797, 0.2000000, -0.3241673, -0.4774249, 0.0500000, 0.7616513, 0.0600552, -0.8000000, -0.0709637, 0.4256864]),
        (x16, [0.6754009, -0.3231028, 1.0986857, -0.4665343, 0.1856820, -0.2047060, 0.6845382, -0.5416825, 0.5623016, -0.6237078]),
        (x16, [-0.0000000, 0.3590838, 0.2724075, -0.3170187, 0.8438562, 1.2937139, -0.3314837, -0.9813236, 0.2958165, 0.5071390, -0.6329075,
               -0.0227009, 0.9496065, 0.3101802, -0.3241673, -0.4555436, 0.3157894, 0.6507716, -0.6002610, -0.3766100, 0.4420894]),
        (x16, [0.1387667, 0.2417949, 0.5654342, -0.2203866, -0.0564558, 0.3472594, -0.0350164, 0.0593248, -0.0985338]),
        (x16, [0.1387666, 0.2871137, 0.4703917, -0.3949434, 0.3319282, 0.0410875, 0.0651634, -0.1020078]),
        (Array(x16.prefix(15)), [0.0000000, 0.6359553, 0.0022669, -0.1642849, 0.7500001, 1.2496563, -0.0473012, -1.1006739, 0.1250000, 0.6615399,
                                 -0.5539956, -0.2452780, 0.9000000, 0.5068910, -0.2666758, -0.4443599, 0.0500001, 0.6785208, -0.0759610, -0.8946332]),
        (Array(x16.prefix(15)), [0.0648984, -0.0477068, 0.8793780, -0.1324815, -0.0258182, -0.2005387, 0.6231923, -0.2856653, 0.2833499, -0.2752743]),
        (Array(x16.prefix(15)), [-0.1862601, 0.4629506, 0.2419418, -0.2571075, 0.3323818, -0.0125319, 0.0369587]),
    ]
    var worst: Float = 0
    for (input, expected) in scipy {
        let y = MashupStretcher.fourierResample(input, to: expected.count)
        worst = max(worst, y.count == expected.count ? maxAbsDifference([y], [expected]) : .infinity)
    }
    check("plain resample matches scipy.signal.resample (16 and 15 samples to 24, 10, 21, 9, 8, 20, 7)", worst <= 2e-6, "largest difference \(worst)")
    check("plain resample to the same length returns the input", MashupStretcher.fourierResample(x16, to: 16) == x16)

    // 60 ms of audio is shorter than any window's pre-roll: the library refuses, the reference tool exits 5,
    // and the Swift API resamples instead, keeping the requested length.
    let short = [Array(sine(441, seconds: 0.06))]  // 2646 samples = 26.46 cycles
    let y = try MashupStretcher.stretch(short, outputFrames: 2_940, semitones: 0, window: settings.vocals, formantCorrection: false)
    check("an input too short for the stretcher is resampled to the exact length", y.method == .resampled && y.channels[0].count == 2_940,
          "\(y.method.rawValue), \(y.channels[0].count) frames")
    var refused = false
    if let tool = env["MIXR_STRETCH_REFERENCE_TOOL"], FileManager.default.isExecutableFile(atPath: tool) {
        refused = try runTool(tool, short, outputFrames: 2_940, semitones: 0, window: settings.vocals, formants: false) == nil
    }
    check("the reference tool refuses that same input (exit 5), which is when the Python shim resamples", refused)
    // A resample moves the pitch with the length: 441 Hz over 2646 samples becomes 441 × 2646 / 2940 = 396.9 Hz.
    let f = frequency(y.channels[0], from: 0.004, to: Double(2_940) / fs - 0.004)
    check("the fallback is a plain resample: the pitch follows the length change", abs(cents(f, 441 * 2646 / 2940)) <= 5,
          String(format: "%.2f Hz (expected %.2f)", f, 441.0 * 2646 / 2940))
    let longer = try MashupStretcher.stretch(mixedStereo(seconds: 0.5), outputFrames: 24_000, semitones: 0, window: settings.bass, formantCorrection: false)
    check("half a second is long enough for every window (the renderer's clips always carry at least that)", longer.method == .stretched)
} catch {
    check("too-short fallback", false, "\(error)")
}

// MARK: - 8. Bad arguments

do {
    func throwsEmpty(_ body: () throws -> MashupStretcher.Output) -> Bool {
        do { _ = try body(); return false } catch let e as MashupStretcher.StretchError { return e == .emptyInput } catch { return false }
    }
    let x = [sine(220, seconds: 1.0)]
    check("no channels, no frames or no output length is an error, never a crash",
          throwsEmpty { try MashupStretcher.stretch([], outputFrames: 100) }
            && throwsEmpty { try MashupStretcher.stretch([[]], outputFrames: 100) }
            && throwsEmpty { try MashupStretcher.stretch(x, outputFrames: 0) }
            && throwsEmpty { try MashupStretcher.stretch(x, frames: 500..<500, outputFrames: 100) })
    var bad = false
    do { _ = try MashupStretcher.stretch(x, outputFrames: 100, window: .init(blockMilliseconds: 0, intervalMilliseconds: 30)) } catch { bad = (error as? MashupStretcher.StretchError) == .badWindow }
    check("a zero-length window is an error", bad)
}

// MARK: - 9. Speed (information)

do {
    let seconds = 30.0
    let input = mixedStereo(seconds: seconds)
    var slowest = Double.infinity
    for (name, stem) in windows {
        for semis in [0.0, -2.0] {
            let t0 = Date()
            _ = try MashupStretcher.timeStretch(input, sampleRate: fs, stretchFactor: 1.076, semitones: semis, stem: stem)
            let dt = Date().timeIntervalSince(t0)
            let x = seconds / dt
            slowest = min(slowest, x)
            info(String(format: "speed: %@, stereo, %@ — %.0f× real time (%.2f s for %.0f s of audio)", name,
                        semis == 0 ? "tempo only" : "tempo + \(Int(semis)) st with formant correction", x, dt, seconds))
        }
    }
    check("every configuration runs faster than real time on this machine", slowest > 1, String(format: "slowest %.0f× real time", slowest))
} catch {
    check("speed", false, "\(error)")
}

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
