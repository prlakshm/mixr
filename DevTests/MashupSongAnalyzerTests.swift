import AVFoundation
import Foundation

// MARK: - Song analyzer tests
//
// Numeric tests of Mixr/Models/MashupConstantQ.swift and MashupSongAnalyzer.swift against the Python prototype
// (librosa 0.11) through Scripts/song_analysis_reference.py. Run through Scripts/run_analysis_tests.sh.
//
//   analysis_tests <repo>                              every committed test (fixtures in DevTests/Fixtures/SongAnalysis)
//   analysis_tests <repo> emit-clip <work-dir>          the synthetic four-stem clip (16-bit stereo WAVs) and clip.json
//   analysis_tests <repo> songs <songs.json>            local only: the real songs against Python's numbers; asserts nothing
//
// The synthetic clip is made with + - * / and floor only (no libm), so every machine produces the same samples.
// Word lists in the fixtures are made up. Tolerances are the acceptance limits and are enforced.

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

func fmt(_ value: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", value) }
func sci(_ value: Double) -> String { String(format: "%.2e", value) }
func pad(_ s: String, _ n: Int) -> String { s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count) }

// MARK: Files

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

func loadFloats(_ url: URL) throws -> [Float] {
    let data = try Data(contentsOf: url)
    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

// MARK: The synthetic clip
//
// 24 s of a four-stem song at 44.1 kHz in 4/4 at 120 BPM (bars of exactly 2 s) whose first bar starts at 0.35 s,
// so source time zero is not beat one. Chords C, Am, F, G (one per bar) on the "other" stem, a bass line on the
// roots, drum clicks (kick, snare, hats; no kick or snare in bars 3 and 9), and a voice-like melody on chord tones
// that sings in bars 2, 4-7, 10 and 11 and rests elsewhere (only a faint separator-bleed hiss).

enum SongClip {
    static let rate = 44_100
    static let seconds = 24.0
    static let origin = 0.35
    static let bar = 2.0
    static let barCount = 12
    static let barStarts: [Double] = (0..<barCount).map { origin + Double($0) * bar }

    static let chords: [[Double]] = [[261.63, 329.63, 392.00], [220.00, 261.63, 329.63], [174.61, 220.00, 261.63], [196.00, 246.94, 293.66]]
    static let roots: [Double] = [65.41, 55.00, 87.31, 49.00]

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

    struct Note { var start: Double; var length: Double; var freq: Double }

    static let vocalNotes: [Note] = {
        var notes: [Note] = []
        for b in 0..<barCount where ![0, 1, 3, 8, 9].contains(b) {
            for beat in [0, 1, 3] where !(b == 4 && beat == 3) {
                notes.append(Note(start: origin + Double(b) * bar + Double(beat) * bar / 4, length: 0.45, freq: chords[b % 4][(b + beat) % 3] * 2))
            }
        }
        return notes
    }()

    /// One stem as left/right Double arrays.
    private static func render(_ name: String) -> ([Double], [Double]) {
        let count = Int(Double(rate) * seconds)
        let r = Double(rate)
        var left = [Double](repeating: 0, count: count), right = left
        var noise = Noise()
        func add(_ start: Double, _ length: Double, _ body: (Int, Double) -> (Double, Double)) {
            let s0 = Int(start * r), n = Int(length * r)
            for s in 0..<n where s0 + s < count {
                let v = body(s, 1 - Double(s) / Double(n))
                left[s0 + s] += v.0
                right[s0 + s] += v.1
            }
        }
        let beats = Int(seconds / (bar / 4))
        for m in 0..<beats {
            let t = origin + Double(m) * bar / 4
            if t >= seconds { break }
            let b = m / 4, inBar = m % 4
            let quiet = b == 3 || b == 9
            switch name {
            case "drums":
                if !quiet && (inBar == 0 || inBar == 2) {
                    var phase = 0.0
                    add(t, 0.25) { s, env in
                        let x = Double(s) / r
                        phase += (50 + 120 * max(0, 1 - x / 0.05)) / r
                        let v = 0.8 * env * env * osc(phase)
                        return (v, v)
                    }
                }
                if !quiet && (inBar == 1 || inBar == 3) {
                    add(t, 0.18) { _, env in let v = 0.4 * env * env * noise.next(); return (v, v) }
                }
                for half in 0..<2 {
                    var previous = 0.0
                    add(t + Double(half) * bar / 8, 0.04) { _, env in
                        let n = noise.next()
                        let v = (n - previous) * 0.15 * env
                        previous = n
                        return (v, v * 0.7)
                    }
                }
            case "bass":
                if inBar != 1 {
                    var phase = 0.0
                    let f = roots[b % 4]
                    add(t, 0.42) { _, env in
                        phase += f / r
                        let v = 0.45 * env * (osc(phase) + 0.2 * osc(2 * phase))
                        return (v, v)
                    }
                }
            case "other":
                if inBar == 0 {
                    var ph = [0.0, 0.0, 0.0]
                    let chord = chords[b % 4]
                    add(t, bar) { s, env in
                        let x = Double(s) / r
                        let swell = min(1, x / 0.15) * (0.4 + 0.6 * env)
                        var l = 0.0, rr = 0.0
                        for c in 0..<3 {
                            ph[c] += chord[c] / r
                            l += osc(ph[c]) + 0.3 * osc(2 * ph[c])
                            rr += osc(ph[c] * 1.003) + 0.3 * osc(2.006 * ph[c])
                        }
                        return (0.07 * swell * l, 0.07 * swell * rr)
                    }
                }
            default:
                break
            }
        }
        if name == "vocals" {
            for note in vocalNotes {
                var phase = 0.0, lfo = 0.0
                add(note.start, note.length) { s, env in
                    let x = Double(s) / r
                    lfo += 5.5 / r
                    phase += note.freq * (1 + 0.004 * osc(lfo)) / r
                    let attack = min(1, x / 0.03)
                    let v = 0.3 * attack * env * (osc(phase) + 0.5 * osc(2 * phase) + 0.25 * osc(3 * phase))
                    return (v, v * 0.9)
                }
            }
            // Separator bleed: a constant -70 dBFS voice-band hiss (two one-pole low-passes near 1.9 kHz), so the rests are
            // quiet but never digital silence, as in a real vocal stem.
            var l1 = 0.0, l2 = 0.0, r1 = 0.0, r2 = 0.0
            add(0, seconds) { _, _ in
                l1 += 0.25 * (noise.next() - l1); l2 += 0.25 * (l1 - l2)
                r1 += 0.25 * (noise.next() - r1); r2 += 0.25 * (r1 - r2)
                return (0.0035 * l2, 0.0035 * r2)
            }
        }
        return (left, right)
    }

    /// Int16 interleaved stereo per stem, the way a 16-bit WAV stores it.
    static func interleaved() -> [String: [Int16]] {
        var out: [String: [Int16]] = [:]
        for name in ["vocals", "drums", "bass", "other"] {
            let (l, rr) = render(name)
            var pcm = [Int16](repeating: 0, count: l.count * 2)
            for i in 0..<l.count {
                pcm[2 * i] = Int16(max(-32_767, min(32_767, (l[i] * 32_767).rounded())))
                pcm[2 * i + 1] = Int16(max(-32_767, min(32_767, (rr[i] * 32_767).rounded())))
            }
            out[name] = pcm
        }
        return out
    }

    /// The decoded stems as a decoder returns them: int16 / 32768, one array per channel.
    static func stems() -> [String: [[Float]]] {
        var out: [String: [[Float]]] = [:]
        for (name, pcm) in interleaved() {
            var l = [Float](), r = [Float]()
            l.reserveCapacity(pcm.count / 2); r.reserveCapacity(pcm.count / 2)
            for i in stride(from: 0, to: pcm.count, by: 2) { l.append(Float(pcm[i]) / 32768); r.append(Float(pcm[i + 1]) / 32768) }
            out[name] = [l, r]
        }
        return out
    }

    // Made-up words and title.
    static let title = "Glass Lantern"
    static let artist = "Test Artist"
    static let pool = ["amber", "brook", "candle", "dusk", "ember", "feather", "gentle", "harbor", "ivory", "juniper", "kettle", "linen"]

    static func words(_ kind: String) -> [MashupWord]? {
        let notes = vocalNotes
        func titleAt(_ slot: Int, _ spelling: Int) -> [(Int, String)] {
            switch spelling {
            case 0: return [(slot, "glass"), (slot + 1, "lantern")]
            case 1: return [(slot, "Glassy"), (slot + 1, "Lanterns,")]
            default: return [(slot, "Glass"), (slot + 1, "lantern.")]
            }
        }
        var chosen: [Int: String] = [:]
        switch kind {
        case "full":
            for i in notes.indices { chosen[i] = pool[i % pool.count] + (i % 4 == 3 ? "," : (i % 9 == 8 ? "." : "")) }
            for (k, slot) in [2, 9, 16].enumerated() { for (i, w) in titleAt(slot, k) { chosen[i] = w } }
        case "thin":
            for (k, slot) in [2, 9].enumerated() { for (i, w) in titleAt(slot, k) { chosen[i] = w } }
            chosen[12] = "kettle"
        case "single":
            for (i, w) in titleAt(2, 0) { chosen[i] = w }
            chosen[6] = "glass"
            chosen[7] = "amber"
            chosen[13] = "linen."
        default:
            return nil
        }
        var list = chosen.map { MashupWord(t: notes[$0.key].start + 0.03, text: $0.value) }
        if kind == "full" { list.append(MashupWord(t: 0.9, text: " ")) }       // a blank word: strip() is empty
        return list.sorted { $0.t < $1.t }
    }

    static let caseNames = ["full", "none", "thin", "single"]
}

// MARK: Comparison helpers

func number(_ any: Any?) -> Double { (any as? NSNumber)?.doubleValue ?? .nan }
func numbers(_ any: Any?) -> [Double] { ((any as? [Any]) ?? []).map { number($0) } }
func dictionary(_ any: Any?) -> [String: Any] { (any as? [String: Any]) ?? [:] }

func maxAbsDifference(_ a: [Double], _ b: [Double]) -> Double {
    var worst = 0.0
    for i in 0..<min(a.count, b.count) { worst = max(worst, abs(a[i] - b[i])) }
    return a.count == b.count ? worst : .infinity
}

func cosine(_ a: ArraySlice<Double>, _ b: ArraySlice<Double>) -> Double {
    var ab = 0.0, aa = 0.0, bb = 0.0
    for (x, y) in zip(a, b) { ab += x * y; aa += x * x; bb += y * y }
    if aa < 1e-12 && bb < 1e-12 { return 1 }
    return ab / ((aa * bb).squareRoot() + 1e-300)
}

func percentile(_ values: [Double], _ q: Double) -> Double { MashupSongAnalyzer.percentile(values, q) }

/// Fine chroma: cosine per step over steps whose weight is above the 40th percentile; weights within 0.1% relative.
func compareFine(_ fine: MashupFineChroma, voc: [Double], harm: [Double], weight: [Double]) -> (worstCosine: Double, worstWeight: Double, stepsOK: Bool, weightStep: String) {
    let steps = weight.count
    guard fine.steps == steps, fine.vocals.values.count == steps * 12 else { return (0, .infinity, false, "") }
    let floor = percentile(weight, 40)
    let sv = fine.vocals.values.map(Double.init), sh = fine.harmony.values.map(Double.init), sw = fine.weight.values.map(Double.init)
    var worst = 1.0, worstWeight = 0.0, worstStep = ""
    for s in 0..<steps {
        if weight[s] > floor {
            worst = min(worst, cosine(sv[(s * 12)..<(s * 12 + 12)], voc[(s * 12)..<(s * 12 + 12)]))
            worst = min(worst, cosine(sh[(s * 12)..<(s * 12 + 12)], harm[(s * 12)..<(s * 12 + 12)]))
        }
        let rel = abs(sw[s] - weight[s]) / max(abs(weight[s]), 1e-9)
        if rel > worstWeight { worstWeight = rel; worstStep = "step \(s), \(sci(sw[s])) vs \(sci(weight[s]))" }
    }
    return (worst, worstWeight, true, worstStep)
}

/// Envelope: within the limit wherever the reference is above -80 dB.
func envelopeDifference(_ swift: [Double], _ reference: [Double]) -> Double {
    guard swift.count == reference.count else { return .infinity }
    var worst = 0.0
    for i in swift.indices where reference[i] > -80 { worst = max(worst, abs(swift[i] - reference[i])) }
    return worst
}

struct BarComparison {
    var chroma = 0.0, cosine = 1.0, rms = 0.0, vact = 0.0, wordsMismatch = 0
    /// Where the worst chroma difference sits: bar index and "vocals" or "harmony".
    var worstWhere = ""
}

func compareBars(_ bars: [MashupBar], voc: [[Double]], harm: [[Double]], rms: [[String: Double]], words: [Int], vact: [Double]) -> BarComparison? {
    guard bars.count == voc.count else { return nil }
    var c = BarComparison()
    for (i, bar) in bars.enumerated() {
        let dv = maxAbsDifference(bar.voc, voc[i]), dh = maxAbsDifference(bar.harm, harm[i])
        if max(dv, dh) > c.chroma { c.worstWhere = "bar \(i) \(dv >= dh ? "vocals" : "harmony")" }
        c.chroma = max(c.chroma, dv, dh)
        c.cosine = min(c.cosine, cosine(bar.voc[...], voc[i][...]), cosine(bar.harm[...], harm[i][...]))
        let mine = ["vocals": bar.rms.vocals, "drums": bar.rms.drums, "bass": bar.rms.bass, "other": bar.rms.other]
        for (k, v) in mine { c.rms = max(c.rms, abs(v - (rms[i][k] ?? .nan)) / (rms[i][k] ?? 1)) }
        c.vact = max(c.vact, abs(bar.vact - vact[i]))
        if bar.words != words[i] { c.wordsMismatch += 1 }
    }
    return c
}

// MARK: Committed tests

func runTests(_ repo: URL) throws {
    let dir = repo.appendingPathComponent("DevTests/Fixtures/SongAnalysis")
    let ref = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("reference.json"))) as! [String: Any]
    let stems = SongClip.stems()
    let barStarts = SongClip.barStarts
    let common = dictionary(ref["common"])

    // Does the committed clip still match the one the fixtures were built from?
    section("fixture clip")
    let clip = dictionary(ref["clip"])
    check("bar starts equal the fixture's", maxAbsDifference(numbers(clip["barStarts"]), barStarts) < 1e-12)

    // 1. Resample, constant-Q, chroma on the harmonic signal (bass + other).
    section("resample, constant-Q and chroma against librosa")
    let harm44 = zip(BeatTrackerDSP.mixToMono(stems["bass"]!), BeatTrackerDSP.mixToMono(stems["other"]!)).map { $0 + $1 }
    let started = Date()
    let harm11 = MashupConstantQ.to11025(harm44)
    let expected11 = try loadFloats(dir.appendingPathComponent("harm11025.f32"))
    var err = 0.0, energy = 0.0
    for i in 0..<min(harm11.count, expected11.count) { let d = Double(harm11[i] - expected11[i]); err += d * d; energy += Double(expected11[i] * expected11[i]) }
    let relRMS = (err / energy).squareRoot()
    check("44.1 -> 11.025 kHz length equals librosa's", harm11.count == expected11.count, "\(harm11.count) vs \(expected11.count)")
    check("44.1 -> 11.025 kHz relative RMS error <= 1e-3", relRMS <= 1e-3, sci(relRMS))

    let cqt = MashupConstantQ.magnitude(expected11, hop: 256)
    let stride = Int(number(ref["cqtStride"]))
    let expectedCQT = try loadFloats(dir.appendingPathComponent("cqt_harm_every8.f32"))
    let storedFrames = expectedCQT.count / 252
    check("constant-Q frame count equals librosa's", cqt.frames == Int(number(ref["harmFrames"])), "\(cqt.frames) vs \(Int(number(ref["harmFrames"])))")
    var peak: Float = 0
    for v in expectedCQT { peak = max(peak, v) }
    var worstCQT: Float = 0
    for f in 0..<storedFrames where f * stride < cqt.frames {
        for b in 0..<252 { worstCQT = max(worstCQT, abs(cqt.values[f * stride * 252 + b] - expectedCQT[f * 252 + b])) }
    }
    check("constant-Q magnitude within 0.5% of the global peak (every stored bin)", worstCQT / peak <= 0.005, "\(sci(Double(worstCQT / peak))) of peak, \(storedFrames * 252) bins")

    let chroma = MashupConstantQ.chroma(cqt)
    let expectedChroma = try loadFloats(dir.appendingPathComponent("chroma_harm.f32"))
    var worstChroma: Float = 0
    for i in 0..<min(chroma.count, expectedChroma.count) { worstChroma = max(worstChroma, abs(chroma[i] - expectedChroma[i])) }
    check("chroma per frame within 0.01", chroma.count == expectedChroma.count && worstChroma <= 0.01, "\(sci(Double(worstChroma))) over \(chroma.count / 12) frames")
    print("      constant-Q + chroma of the clip: \(fmt(Date().timeIntervalSince(started), 2)) s")

    // 2. Whole-analysis cases.
    var first: MashupSongAnalysis?
    for entry in (ref["cases"] as! [[String: Any]]) {
        let name = entry["name"] as! String
        section("analysis: \(name) transcript")
        let words = SongClip.words(name)
        let input = MashupAnalyzerInput(id: "synthetic-\(name)", title: entry["title"] as? String, artist: entry["artist"] as? String, sampleRate: 44_100,
                                        vocals: stems["vocals"]!, drums: stems["drums"]!, bass: stems["bass"]!, other: stems["other"]!,
                                        barStarts: barStarts, words: words)
        let t0 = Date()
        let a = try MashupSongAnalyzer.analyze(input)
        print("      analysed in \(fmt(Date().timeIntervalSince(t0), 2)) s")
        if first == nil { first = a }

        let bars = (common["bars"] as! [[String: Any]])
        let barWords = (entry["barWords"] as! [Any]).map { Int(number($0)) }
        let cmp = compareBars(a.bars, voc: bars.map { numbers($0["voc"]) }, harm: bars.map { numbers($0["harm"]) },
                              rms: bars.map { b in dictionary(b["rms"]).mapValues { number($0) } }, words: barWords, vact: bars.map { number($0["vact"]) })
        check("bar count and times", a.bars.count == bars.count && maxAbsDifference(a.bars.map(\.t), bars.map { number($0["t"]) }) < 1e-9
              && maxAbsDifference(a.bars.map(\.dur), bars.map { number($0["dur"]) }) < 1e-9)
        if let cmp {
            check("per-bar chroma: max abs <= 0.005", cmp.chroma <= 0.005, "\(sci(cmp.chroma)) at \(cmp.worstWhere)")
            check("per-bar chroma: cosine >= 0.9995", cmp.cosine >= 0.9995, String(format: "%.6f", cmp.cosine))
            check("per-bar stem RMS within 1e-4 relative", cmp.rms <= 1e-4, sci(cmp.rms))
            check("per-bar vact within 0.01", cmp.vact <= 0.01, sci(cmp.vact))
            check("per-bar sung words exact", cmp.wordsMismatch == 0, "\(cmp.wordsMismatch) mismatches")
        } else {
            check("per-bar comparison", false, "bar count differs")
        }
        let key = dictionary(common["key"])
        check("key pitch class and mode exact", a.key?.pitchClass == Int(number(key["pitchClass"])) && a.key?.mode == key["mode"] as? String,
              "\(a.key?.pitchClass ?? -1) \(a.key?.mode ?? "-")")
        check("key confidence within 0.005", abs((a.key?.confidence ?? 9) - number(key["confidence"])) <= 0.005, sci(abs((a.key?.confidence ?? 9) - number(key["confidence"]))))
        check("key margin within 0.005", abs((a.keyMargin ?? 9) - number(common["keyMargin"])) <= 0.005, sci(abs((a.keyMargin ?? 9) - number(common["keyMargin"]))))
        check("duration, bar length, bpm, grid confidence",
              abs(a.duration - number(common["duration"])) < 1e-9 && abs(a.barSeconds - number(common["barSeconds"])) < 1e-9
              && abs(a.bpm - number(common["bpm"])) < 1e-6 && abs(a.gridConfidence - number(common["gridConfidence"])) < 1e-9)
        check("lyric coverage", abs((a.lyricCoverage ?? 9) - number(entry["lyricCoverage"])) <= 0.01, "\(a.lyricCoverage ?? -1) vs \(number(entry["lyricCoverage"]))")
        let hooks = numbers(entry["hooks"])
        check("hooks: same count, times within 1 ms", a.hooks.count == hooks.count && maxAbsDifference(a.hooks, hooks) <= 0.001, "\(a.hooks.count) vs \(hooks.count)")
        check("hook kind and confidence", a.hookKind == entry["hookKind"] as? String && (a.hookConfidence == nil) == (entry["hookConfidence"] is NSNull || entry["hookConfidence"] == nil)
              && abs((a.hookConfidence ?? 0) - number(entry["hookConfidence"] is NSNull ? 0 : entry["hookConfidence"])) < 1e-9, "\(a.hookKind ?? "nil")")
        check("word times and line-end flags exact", maxAbsDifference(a.wordTimes, numbers(entry["wordTimes"])) < 1e-9 && a.wordEndsLine == (entry["wordEndsLine"] as! [Bool]))
        check("phase and timbre stay nil, schema 2", a.phase == nil && a.vocalTimbre == nil && a.schema == 2)
        if name == "none" { check("no transcript: no hooks, no word times, coverage 0", a.hooks.isEmpty && a.hookKind == nil && a.wordTimes.isEmpty && a.lyricCoverage == 0) }
        if name == "full" { check("title found: hookKind title, three hooks", a.hookKind == "title" && a.hooks.count == 3) }
        if name == "single" { check("title sung once: no hooks", a.hooks.isEmpty && a.hookKind == nil) }
    }

    // The prototype averages every frame into the key profile; a floor that skips silence frames exists but is off (see keyProfile).
    section("key profile: optional silence floor")
    do {
        // Four loud frames with chroma [1, 0.5, 0, ...] and six frames 160 dB down with chroma [0, ..., 0.5, 1].
        let frames = 5 + 5                                      // even frames only matter: hop-256 frame 2k
        var cqt = MashupConstantQ.Magnitude(values: [Float](repeating: 0, count: 2 * frames * 252), frames: 2 * frames)
        var chroma = [Float](repeating: 0, count: 2 * frames * 12)
        for k in 0..<frames {
            let loud = k < 4
            cqt.values[2 * k * 252] = loud ? 1 : 1e-8
            chroma[2 * k * 12] = loud ? 1 : 0
            chroma[2 * k * 12 + 1] = loud ? 0.5 : 0
            chroma[2 * k * 12 + 10] = loud ? 0 : 0.5
            chroma[2 * k * 12 + 11] = loud ? 0 : 1
        }
        let kept = MashupSongAnalyzer.keyProfile(chroma: chroma, cqt: cqt, evenCount: frames, silenceFloor: 1e-7)
        let all = MashupSongAnalyzer.keyProfile(chroma: chroma, cqt: cqt, evenCount: frames, silenceFloor: nil)
        check("with a floor, silence frames are left out of the profile", abs(kept[0] - 1) < 1e-9 && abs(kept[1] - 0.5) < 1e-9 && kept[11] == 0, "\(kept[0]), \(kept[11])")
        check("the shipped default is no floor", MashupSongAnalyzer.keySilenceFloor == nil)
        check("default (no floor): every frame counts, as in the prototype", abs(all[11] - 0.6) < 1e-9 && abs(all[0] - 0.4) < 1e-9, "\(all[0]), \(all[11])")
    }

    // 3. Fine chroma and envelopes (independent of the transcript).
    section("fine chroma and envelopes")
    if let a = first {
        let fineRef = dictionary(ref["fine"])
        let f = compareFine(a.fineChroma, voc: numbers(fineRef["voc"]), harm: numbers(fineRef["harm"]), weight: numbers(fineRef["vw"]))
        check("fine chroma: 8 steps per bar, step count", a.fineChroma.stepsPerBar == 8 && f.stepsOK && a.fineChroma.steps == a.bars.count * 8)
        check("fine chroma: cosine >= 0.999 above the 40th-percentile weight", f.worstCosine >= 0.999, String(format: "%.6f", f.worstCosine))
        check("vocal weights within 0.1% relative", f.worstWeight <= 0.001, "\(sci(f.worstWeight)) at \(f.weightStep)")
        let env = dictionary(ref["envelope"])
        let vocal = a.vocalEnvelope
        check("vocal envelope: hop 0.01 and frame counts", vocal.hop == 0.01 && vocal.frames == numbers(env["monoDb"]).count && vocal.monoDb.values.count == vocal.frames)
        let dMono = envelopeDifference(vocal.monoDb.values, numbers(env["monoDb"]))
        let dStereo = envelopeDifference(vocal.stereoPowerDb.values, numbers(env["stereoPowerDb"]))
        let dK = envelopeDifference(vocal.kWeightedPowerDb.values, numbers(env["kWeightedPowerDb"]))
        let dRecord = envelopeDifference(a.recordLevel?.powerDb.values ?? [], numbers(env["recordPowerDb"]))
        check("mono vocal dB within 0.02 dB", dMono <= 0.02, fmt(dMono, 4))
        check("stereo vocal power dB within 0.02 dB", dStereo <= 0.02, fmt(dStereo, 4))
        check("K-weighted vocal power dB within 0.02 dB", dK <= 0.02, fmt(dK, 4))
        check("whole-record power dB within 0.02 dB", dRecord <= 0.02, fmt(dRecord, 4))
        check("sample peak reference within 0.02 dB", abs(vocal.samplePeakRefDb - number(env["samplePeakRefDb"])) <= 0.02, fmt(abs(vocal.samplePeakRefDb - number(env["samplePeakRefDb"])), 4))
    }

    // 4. The title search on made-up word lists.
    section("title hooks (hooks_auto.find_hooks, title evidence only)")
    for (i, c) in (ref["hookCases"] as! [[String: Any]]).enumerated() {
        let words = (c["words"] as! [[String: Any]]).map { MashupWord(t: number($0["t"]), text: $0["text"] as! String) }
        let found = MashupSongAnalyzer.titleHooks(words: words, title: c["title"] as! String)
        let expectedHooks = numbers(c["hooks"])
        let ok = (found?.times.map { MashupSongAnalyzer.round3($0) } ?? []) == expectedHooks
            && (found == nil) == (c["kind"] is NSNull)
            && (found.map { MashupSongAnalyzer.round2($0.confidence) } ?? 0) == number(c["kind"] is NSNull ? 0 : c["confidence"])
        check("hook case \(i + 1): \(expectedHooks.count) hits", ok, "\(found?.times.count ?? 0) vs \(expectedHooks.count)")
    }

    // 5. Contract.
    section("contract")
    if let a = first {
        let data = try JSONEncoder().encode(a)
        let text = String(decoding: data, as: UTF8.self).lowercased()
        let leaked = (SongClip.pool + ["glassy", "lanterns"]).filter { text.contains($0) }
        check("encoded analysis carries no word text (the title is not a word)", leaked.isEmpty, leaked.joined(separator: ","))
        let back = try JSONDecoder().decode(MashupSongAnalysis.self, from: data)
        check("analysis survives a Codable round trip", back.bars.count == a.bars.count && back.fineChroma.vocals.values == a.fineChroma.vocals.values
              && back.vocalEnvelope.frames == a.vocalEnvelope.frames)
        check("planner-facing fields set", a.provenance != nil && a.recordLevel != nil && a.title == SongClip.title && a.artist == SongClip.artist)
    }
    func throwsError(_ body: () throws -> Void, _ expected: MashupSongAnalyzerError) -> Bool {
        do { try body(); return false } catch { return (error as? MashupSongAnalyzerError) == expected }
    }
    var bad = MashupAnalyzerInput(id: "x", title: nil, artist: nil, sampleRate: 48_000, vocals: stems["vocals"]!, drums: stems["drums"]!, bass: stems["bass"]!,
                                  other: stems["other"]!, barStarts: barStarts, words: nil)
    check("sample rate other than 44100 throws", throwsError({ _ = try MashupSongAnalyzer.analyze(bad) }, .unsupportedSampleRate(48_000)))
    bad.sampleRate = 44_100
    bad.barStarts = [1.0]
    check("fewer than two bars throws", throwsError({ _ = try MashupSongAnalyzer.analyze(bad) }, .tooFewBars))
}

// MARK: Local songs

func rssMegabytes() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / 1_048_576        // bytes on macOS
}

func residentMegabytes() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
    return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
}

func runSongs(_ listFile: URL) throws {
    var list = try JSONSerialization.jsonObject(with: Data(contentsOf: listFile)) as! [[String: Any]]
    if let only = ProcessInfo.processInfo.environment["ANALYSIS_SONG"] { list = list.filter { ($0["name"] as! String).contains(only) } }
    print(pad("song", 24) + pad("key", 5) + pad("conf/margin d", 15) + pad("chroma d", 10) + pad("bar cos", 10) + pad("fine cos", 10) + pad("hooks S/P", 10)
          + pad("words !=", 11) + pad("vact d", 10) + pad("rms rel", 10) + pad("env dB", 8) + pad("secs", 6) + "rss MB (before->peak)")
    var slowest = 0.0
    for entry in list {
        let name = entry["name"] as! String
        let dir = URL(fileURLWithPath: entry["dir"] as! String)
        var channels: [String: [[Float]]] = [:]
        var rate = 0.0
        for stem in ["vocals", "drums", "bass", "other"] {
            let audio = try readAudio(dir.appendingPathComponent("\(stem).wav"))
            channels[stem] = audio.channels
            rate = audio.sampleRate
        }
        // Word text goes straight into the analyzer; only counts and times are ever printed.
        var words: [MashupWord]?
        let lyrics = URL(fileURLWithPath: entry["lyrics"] as! String)
        if FileManager.default.fileExists(atPath: lyrics.path),
           let json = try JSONSerialization.jsonObject(with: Data(contentsOf: lyrics)) as? [String: Any], let raw = json["words"] as? [[String: Any]] {
            words = raw.map { MashupWord(t: number($0["t"]), text: ($0["word"] as? String) ?? "") }
        }
        let input = MashupAnalyzerInput(id: name, title: entry["title"] as? String, artist: entry["artist"] as? String, sampleRate: rate,
                                        vocals: channels["vocals"]!, drums: channels["drums"]!, bass: channels["bass"]!, other: channels["other"]!,
                                        barStarts: numbers(entry["barStarts"]), words: words)
        let residentBefore = residentMegabytes()
        let started = Date()
        let a = try MashupSongAnalyzer.analyze(input)
        let seconds = Date().timeIntervalSince(started)
        slowest = max(slowest, seconds)

        let ref = dictionary(entry["ref"])
        let refBars = (ref["bars"] as! [[String: Any]])
        let cmp = compareBars(a.bars, voc: refBars.map { numbers($0["voc"]) }, harm: refBars.map { numbers($0["harm"]) },
                              rms: refBars.map { dictionary($0["rms"]).mapValues { number($0) } }, words: refBars.map { Int(number($0["words"])) },
                              vact: refBars.map { number($0["vact"]) })
        let files = dictionary(entry["files"])
        func f32(_ k: String) -> [Double] { ((try? loadFloats(URL(fileURLWithPath: files[k] as! String))) ?? []).map(Double.init) }
        let fine = compareFine(a.fineChroma, voc: f32("fineVoc"), harm: f32("fineHarm"), weight: f32("fineWeight"))
        let dEnv = max(envelopeDifference(a.vocalEnvelope.monoDb.values, f32("monoDb")), envelopeDifference(a.vocalEnvelope.stereoPowerDb.values, f32("stereoPowerDb")),
                       envelopeDifference(a.vocalEnvelope.kWeightedPowerDb.values, f32("kWeightedPowerDb")),
                       envelopeDifference(a.recordLevel?.powerDb.values ?? [], f32("recordPowerDb")),
                       abs(a.vocalEnvelope.samplePeakRefDb - number(entry["samplePeakRefDb"])))
        let keyMatch = a.key?.pitchClass == Int(number(ref["keyPc"])) && a.key?.mode == ref["keyMode"] as? String
        let refHooks = numbers(ref["hooks"])
        let hookTimes = a.hooks.count == refHooks.count ? maxAbsDifference(a.hooks, refHooks) : .infinity
        let confDiff = abs((a.key?.confidence ?? 9) - number(ref["keyConf"])), marginDiff = abs((a.keyMargin ?? 9) - number(ref["keyMargin"]))
        print(pad(name, 24) + pad(keyMatch ? "yes" : "NO", 5) + pad(sci(max(confDiff, marginDiff)), 15) + pad(cmp.map { sci($0.chroma) } ?? "n/a", 10)
              + pad(cmp.map { String(format: "%.5f", $0.cosine) } ?? "n/a", 10) + pad(String(format: "%.5f", fine.worstCosine), 10)
              + pad("\(a.hooks.count)/\(refHooks.count)" + (hookTimes <= 0.001 ? "" : "!"), 10) + pad(cmp.map { "\($0.wordsMismatch)" } ?? "n/a", 11)
              + pad(cmp.map { sci($0.vact) } ?? "n/a", 10) + pad(cmp.map { sci($0.rms) } ?? "n/a", 10) + pad(fmt(dEnv, 4), 8) + pad(fmt(seconds, 2), 6)
              + "\(fmt(residentBefore, 0)) -> \(fmt(rssMegabytes(), 0))")
        if !keyMatch {
            print("    key differs: Swift \(a.key?.pitchClass ?? -1) \(a.key?.mode ?? "-") corr \(fmt(a.key?.confidence ?? 0, 6)); Python \(Int(number(ref["keyPc"]))) \(ref["keyMode"] ?? "-") corr \(fmt(number(ref["keyConf"]), 6))")
        }
    }
    print("slowest song: \(fmt(slowest, 2)) s; process peak resident memory \(fmt(rssMegabytes(), 0)) MB (the song's decoded PCM is held by the harness; \"before\" is resident memory when analysis starts)")
}

// MARK: - Entry

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { print("usage: analysis_tests <repo> [emit-clip <dir> | songs <songs.json>]"); exit(2) }
let repo = URL(fileURLWithPath: arguments[1])
do {
    if arguments.count >= 4, arguments[2] == "emit-clip" {
        let out = URL(fileURLWithPath: arguments[3])
        for (name, pcm) in SongClip.interleaved() {
            try writeWAV16(out.appendingPathComponent("\(name).wav"), interleaved: pcm, channels: 2, sampleRate: SongClip.rate)
        }
        let cases: [[String: Any]] = SongClip.caseNames.map { name in
            var c: [String: Any] = ["name": name, "title": SongClip.title, "artist": SongClip.artist]
            c["words"] = SongClip.words(name).map { $0.map { ["t": $0.t, "text": $0.text] as [String: Any] } } ?? NSNull()
            return c
        }
        let clip: [String: Any] = ["barStarts": SongClip.barStarts, "cases": cases]
        try JSONSerialization.data(withJSONObject: clip, options: [.sortedKeys]).write(to: out.appendingPathComponent("clip.json"))
    } else if arguments.count >= 4, arguments[2] == "songs" {
        try runSongs(URL(fileURLWithPath: arguments[3]))
    } else {
        try runTests(repo)
        print("\n\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
} catch {
    print("ERROR: \(error)")
    exit(1)
}
