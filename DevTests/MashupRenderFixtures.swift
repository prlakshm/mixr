import Foundation

// Synthetic songs for the mashup render tests (DevTests/MashupRenderTests.swift): four stems of deterministic,
// copyright-free audio (a kick and hats, a sine bass, a two-note pad, a voice made of harmonic tones) and the
// analysis MashupPlanner reads for them. Levels, envelopes and per-bar RMS in the analysis are MEASURED on the
// generated audio; sections, words and chroma are declared by the pattern that generated it.
//
// A song is a string of 4-bar blocks:
//   i  instrumental intro                         v  verse (sung phrases, band down)
//   c  chorus (sung phrases, band up, a hook)     q  quiet sung tag (the record letting go)
//   o  instrumental outro                         h  one held note, no words (a line with no end in reach)
//   t  a wordless sung teaser over a thin band    S  two loud sung bars, one second of full silence, then a murmur
// Sung phrases are two bars long: seven words on the beat, then a breath.

struct SynthSongSpec {
    var id: String
    var bpm = 120.0
    var pattern: String
    /// Bass root in Hz and the key's pitch class.
    var root = 130.81
    var pitchClass = 0
    /// Vocal timbre summary: two songs with the same value are "the same kind of voice".
    var timbre = 0.0
    var grid = 1.0
    var seed: UInt64 = 1
    /// Kick on every beat (false: only on the bar, so the chorus has no four-on-the-floor of its own).
    var fourOnTheFloor = true
    /// The transcript marks line ends (false: no punctuation, so handoffs must be found as pauses in the voice).
    var linesMarked = true
    /// Bars cut off the end of the last block (a record that stops early).
    var cutBars = 0
    /// Voice harmonics (relative amplitudes), so two songs can sound different.
    var harmonics: [Double] = [1, 0.5, 0.25]
    /// Milliseconds the kit (kick and hats) sits behind the bar lines the analysis gives: a drummer who plays late
    /// (negative: early).
    var drumsLateMs = 0.0
    /// A chorus phrase's hook is a line of its own: the transcript also marks a line end after this many words
    /// (nil: the whole seven-word phrase is one line).
    var hookWords: Int? = nil
    /// The whole record's level (linear): a record mastered quieter or louder than the other one.
    var level = 1.0
}

struct SynthSong {
    var analysis: MashupSongAnalysis
    var stems: MashupStems
}

enum MashupRenderFixtures {
    static let sampleRate = 44_100.0

    struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func bipolar() -> Double { Double(next() >> 11) / Double(1 << 53) * 2 - 1 }
    }

    /// Band and voice level of a block kind (linear).
    static func levels(_ kind: Character) -> (band: Double, voice: Double) {
        switch kind {
        case "i": return (0.5, 0)
        case "v": return (0.6, 0.5)
        case "c", "S": return (1.0, 0.6)
        case "q": return (0.3, 0.35)
        case "o": return (0.45, 0)
        case "h": return (0.3, 0.3)
        case "t": return (0.2, 0.4)
        default: return (0, 0)
        }
    }

    static func make(_ spec: SynthSongSpec) -> SynthSong {
        let fs = sampleRate
        let barS = 240 / spec.bpm, beat = barS / 4
        let blocks = Array(spec.pattern)
        let bars = blocks.count * 4 - spec.cutBars
        let n = Int((Double(bars) * barS * fs).rounded())
        let total = Double(n) / fs
        var rng = Rng(state: spec.seed)

        // ── Level curves: (time, level) changes, each ramped over 10 ms so the source itself has no step. ──
        var bandChanges: [(Double, Double)] = []
        for (b, kind) in blocks.enumerated() {
            let t = Double(b * 4) * barS
            bandChanges.append((t, levels(kind).band))
            if kind == "S" {  // two loud bars, a full second of nothing, then a murmur
                bandChanges.append((t + 2 * barS, 0))
                bandChanges.append((t + 2 * barS + 1.0, 0.03))
            }
        }
        func curve(_ changes: [(Double, Double)]) -> [Float] {
            var g = [Float](repeating: 0, count: n)
            var level = 0.0, k = 0
            let ramp = Int(0.01 * fs)
            var i = 0
            while i < n {
                if k < changes.count, Double(i) / fs >= changes[k].0 {
                    let from = level
                    level = changes[k].1
                    k += 1
                    for j in 0..<ramp where i + j < n { g[i + j] = Float(from + (level - from) * Double(j) / Double(ramp)) }
                    i += ramp
                } else {
                    g[i] = Float(level)
                    i += 1
                }
            }
            return g
        }
        let band = curve(bandChanges)

        // ── Drums: a soft-attack kick and off-beat hats. ──
        var drumsL = [Float](repeating: 0, count: n), drumsR = drumsL
        let kickLen = Int(0.22 * fs)
        var kick = [Double](repeating: 0, count: kickLen)
        var phase = 0.0
        for i in 0..<kickLen {
            let t = Double(i) / fs
            phase += 2 * Double.pi * (45 + 45 * exp(-t * 30)) / fs  // 90 Hz falling to 45: under the bass, never beating against it
            let attack = t < 0.003 ? 0.5 - 0.5 * cos(Double.pi * t / 0.003) : 1
            kick[i] = sin(phase) * exp(-t / 0.06) * attack
        }
        let hatLen = Int(0.03 * fs)
        var beatIndex = 0
        var t = 0.0
        let late = spec.drumsLateMs / 1000
        while t < total {
            let i0 = Int(((t + late) * fs).rounded())
            let onBar = beatIndex % 4 == 0
            if spec.fourOnTheFloor || onBar {
                for j in 0..<kickLen where i0 + j >= 0 && i0 + j < n {
                    let v = Float(0.4 * kick[j])
                    drumsL[i0 + j] += v; drumsR[i0 + j] += v
                }
            }
            let h0 = Int(((t + beat / 2 + late) * fs).rounded())
            var previous = 0.0
            for j in 0..<hatLen where h0 + j >= 0 && h0 + j < n {
                let x = rng.bipolar()
                let env = (j < 44 ? Double(j) / 44 : 1) * exp(-Double(j) / (0.008 * fs))
                let v = (x - previous) * 0.5 * env * 0.1  // differenced noise: mostly highs
                previous = x
                drumsL[h0 + j] += Float(v * 0.7); drumsR[h0 + j] += Float(v * 1.3)
            }
            beatIndex += 1
            t = Double(beatIndex) * beat
        }
        // A low room rumble under the kit (noise below about 120 Hz). A record's drum stem is never silent at a
        // bar line, which is why a loop joined hard there steps.
        var r1 = 0.0, r2 = 0.0
        let pole = 1 - exp(-2 * Double.pi * 120 / fs)
        for i in 0..<n {
            r1 += (rng.bipolar() - r1) * pole
            r2 += (r1 - r2) * pole
            drumsL[i] += Float(0.8 * r2); drumsR[i] += Float(0.7 * r2)
        }

        // ── Bass: the root for two bars, the fifth for two, phase-continuous. Pad: two steady notes a side. ──
        var bassL = [Float](repeating: 0, count: n)
        var otherL = [Float](repeating: 0, count: n), otherR = otherL
        var bassPhase = 0.0, f = spec.root
        var airL = 0.0, airR = 0.0
        let airPole = 1 - exp(-2 * Double.pi * 2500 / fs)
        for i in 0..<n {
            let barIndex = Int(Double(i) / fs / barS)
            let targetF = (barIndex % 4) < 2 ? spec.root : spec.root * 1.5
            f += (targetF - f) * 0.002  // glide in a few ms: no jump in the waveform
            bassPhase += 2 * Double.pi * f / fs
            // A bass with overtones, like a played note (a lone sine is the one signal two stretched copies of a
            // record can cancel completely in a crossfade).
            bassL[i] = Float(0.22 * (sin(bassPhase) + 0.5 * sin(2 * bassPhase + 0.7) + 0.33 * sin(3 * bassPhase + 1.9)))
            let ti = Double(i) / fs
            // Two steady notes a side, over a bed of soft noise (music is never only pure tones).
            airL += (rng.bipolar() - airL) * airPole
            airR += (rng.bipolar() - airR) * airPole
            otherL[i] = Float(0.07 * sin(2 * Double.pi * spec.root * 2 * ti) + 0.05 * sin(2 * Double.pi * spec.root * 3 * ti) + 0.35 * airL)
            otherR[i] = Float(0.07 * sin(2 * Double.pi * spec.root * 2 * ti + 0.4) + 0.05 * sin(2 * Double.pi * spec.root * 2.5 * ti) + 0.35 * airR)
        }
        for i in 0..<n {
            drumsL[i] *= band[i]; drumsR[i] *= band[i]
            bassL[i] *= band[i]
            otherL[i] *= band[i]; otherR[i] *= band[i]
        }
        var bassR = bassL
        for i in 0..<n { bassR[i] *= 0.9 }

        // ── Voice: harmonic tones. Words and hooks are the note starts. ──
        var voice = [Double](repeating: 0, count: n)
        var wordTimes: [Double] = [], wordEnds: [Bool] = [], hooks: [Double] = []
        var sungBars = Set<Int>(), voicedBars = Set<Int>()
        // A sung note: a short attack, then held for `length`, then dying away as a voice does (25 ms time constant)
        // rather than stopping dead.
        func note(start: Double, length: Double, hz: Double, level: Double, attack: Double = 0.01) {
            let a = Int((start * fs).rounded()), len = Int((length + 0.25) * fs)
            for j in 0..<len where a + j < n {
                let tj = Double(j) / fs
                let env = min(1, tj / attack) * (tj <= length ? 1 : exp(-(tj - length) / 0.025))
                var s = 0.0
                for (h, amp) in spec.harmonics.enumerated() { s += amp * sin(2 * Double.pi * hz * Double(h + 1) * tj) }
                voice[a + j] += level * env * s * 0.5
            }
        }
        let verseMelody = [1.0, 9.0 / 8, 5.0 / 4, 9.0 / 8, 1.0, 3.0 / 2, 5.0 / 4]
        let chorusMelody = [3.0 / 2, 5.0 / 4, 3.0 / 2, 2.0, 3.0 / 2, 5.0 / 4, 1.0]
        for (b, kind) in blocks.enumerated() {
            let t0 = Double(b * 4) * barS
            let level = levels(kind).voice
            switch kind {
            case "v", "c", "q", "S":
                let phrases = kind == "S" ? 1 : 2
                for p in 0..<phrases {
                    let phraseStart = t0 + Double(p) * 2 * barS
                    guard phraseStart + 2 * barS <= total + 1e-9 else { continue }
                    if kind == "c" && p == 0 { hooks.append(phraseStart + 0.02) }
                    let melody = kind == "c" || kind == "S" ? chorusMelody : verseMelody
                    for w in 0..<7 {
                        let start = phraseStart + Double(w) * beat + 0.02
                        note(start: start, length: 0.7 * beat, hz: spec.root * 2 * melody[w], level: level)
                        wordTimes.append(start)
                        wordEnds.append(spec.linesMarked && (w == 6 || (kind == "c" && spec.hookWords.map { w == $0 - 1 } ?? false)))
                    }
                    sungBars.insert(b * 4 + p * 2); sungBars.insert(b * 4 + p * 2 + 1)
                    voicedBars.insert(b * 4 + p * 2); voicedBars.insert(b * 4 + p * 2 + 1)
                }
                if kind == "S" {  // after the silence: a murmur far under the voice's level (no words)
                    note(start: t0 + 2 * barS + 1.0, length: 2 * barS - 1.0 - 0.3, hz: spec.root * 2, level: 0.01, attack: 0.05)
                }
            case "h", "t":
                let length = min(4 * barS, total - t0) - 0.03
                if length > 0.2 {
                    note(start: t0, length: length, hz: spec.root * (kind == "h" ? 3 : 2), level: level, attack: 0.03)
                    for j in 0..<4 where b * 4 + j < bars { voicedBars.insert(b * 4 + j) }
                }
            default:
                break
            }
        }
        var vocalsL = voice.map { Float($0) }, vocalsR = voice.map { Float($0 * 0.92) }
        // A record does not stop dead: its last 0.3 s die away.
        let closing = min(n, Int(0.3 * fs))
        for j in 0..<closing {
            let g = Float(0.5 + 0.5 * cos(Double.pi * Double(j) / Double(closing)))
            let i = n - closing + j
            drumsL[i] *= g; drumsR[i] *= g; bassL[i] *= g; bassR[i] *= g; otherL[i] *= g; otherR[i] *= g; vocalsL[i] *= g; vocalsR[i] *= g
        }
        if spec.level != 1 {
            let g = Float(spec.level)
            for i in 0..<n {
                drumsL[i] *= g; drumsR[i] *= g; bassL[i] *= g; bassR[i] *= g; otherL[i] *= g; otherR[i] *= g; vocalsL[i] *= g; vocalsR[i] *= g
            }
        }
        let stems = MashupStems(vocals: [vocalsL, vocalsR], drums: [drumsL, drumsR], bass: [bassL, bassR], other: [otherL, otherR])

        // ── The analysis: measured where it is a measurement, declared where it is a label. ──
        let chorusChroma: [Double] = [1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0], verseChroma: [Double] = [0, 0, 1, 0, 0, 1, 0, 0, 0, 1, 0, 0]
        func monoOf(_ s: [[Float]]) -> [Float] { MashupDSP.mono(s) }
        let monoStems = (vocals: monoOf(stems.vocals), drums: monoOf(stems.drums), bass: monoOf(stems.bass), other: monoOf(stems.other))
        func rms(_ x: [Float], _ a: Int, _ b: Int) -> Double {
            guard b > a else { return 0 }
            var s = 0.0
            for i in a..<b { s += Double(x[i]) * Double(x[i]) }
            return (s / Double(b - a)).squareRoot()
        }
        var barList: [MashupBar] = []
        for i in 0..<bars {
            let a = Int((Double(i) * barS * fs).rounded()), b = min(n, Int((Double(i + 1) * barS * fs).rounded()))
            let kind = blocks[i / 4]
            let words = wordTimes.filter { $0 >= Double(i) * barS && $0 < Double(i + 1) * barS }.count
            let chroma = kind == "c" || kind == "S" ? chorusChroma : verseChroma
            barList.append(MashupBar(
                t: Double(i) * barS, dur: barS,
                rms: MashupStemLevels(vocals: rms(monoStems.vocals, a, b), drums: rms(monoStems.drums, a, b), bass: rms(monoStems.bass, a, b), other: rms(monoStems.other, a, b)),
                words: sungBars.contains(i) ? words : 0, vact: voicedBars.contains(i) ? 1 : 0, voc: chroma, harm: chroma))
        }
        // 10 ms envelopes of the voice and of the whole record.
        let hop = 441
        let frames = n / hop
        let kWeighted: [Double] = {
            var y = monoStems.vocals.map(Double.init)
            for stage in AutoRenderMeters.kWeightingStages(sampleRate: fs) { y = stage.apply(y) }
            return y
        }()
        var monoDb = [Double](repeating: 0, count: frames), stereoDb = monoDb, kDb = monoDb, recordDb = monoDb
        for k in 0..<frames {
            var m = 0.0, st = 0.0, kw = 0.0, rec = 0.0
            for i in (k * hop)..<((k + 1) * hop) {
                let v = Double(monoStems.vocals[i])
                m += v * v
                st += Double(vocalsL[i]) * Double(vocalsL[i]) + Double(vocalsR[i]) * Double(vocalsR[i])
                kw += kWeighted[i] * kWeighted[i]
                let mixed = v + Double(monoStems.drums[i]) + Double(monoStems.bass[i]) + Double(monoStems.other[i])
                rec += mixed * mixed
            }
            monoDb[k] = 20 * log10((m / Double(hop)).squareRoot() + 1e-9)
            stereoDb[k] = 10 * log10(st / Double(2 * hop) + 1e-20)
            kDb[k] = 10 * log10(kw / Double(hop) + 1e-20)
            recordDb[k] = 10 * log10(rec / Double(hop) + 1e-20)
        }
        let sampled = stride(from: 0, to: n, by: hop).map { 20 * log10(Double(abs(monoStems.vocals[$0])) + 1e-9) }
        // Fine chroma, 8 steps a bar: the song's triad, and the voice's level in each step.
        let triad = [spec.pitchClass % 12, (spec.pitchClass + 4) % 12, (spec.pitchClass + 7) % 12]
        var fine: [Float] = [], weight: [Float] = []
        for i in 0..<(bars * 8) {
            for pc in 0..<12 { fine.append(triad.contains(pc) ? 1 : 0.1) }
            let a = Int((Double(i) * barS / 8 * fs).rounded()), b = min(n, Int((Double(i + 1) * barS / 8 * fs).rounded()))
            weight.append(Float(rms(monoStems.vocals, a, b)))
        }
        let analysis = MashupSongAnalysis(
            schema: 2, id: spec.id, provenance: ["source": "deterministic synthetic fixture (DevTests/MashupRenderFixtures.swift)"],
            duration: total, barSeconds: barS, bpm: spec.bpm, gridConfidence: spec.grid,
            key: MashupKey(pitchClass: spec.pitchClass, mode: "maj", confidence: 0.8), lyricCoverage: 0.9, hooks: hooks, bars: barList,
            wordTimes: wordTimes, wordEndsLine: wordEnds,
            fineChroma: MashupFineChroma(stepsPerBar: 8, steps: bars * 8, vocals: MashupPackedFloats(fine), harmony: MashupPackedFloats(fine),
                                         weight: MashupPackedFloats(weight)),
            vocalEnvelope: MashupVocalEnvelope(hop: 0.01, frames: frames, monoDb: MashupPackedDecibels(monoDb), stereoPowerDb: MashupPackedDecibels(stereoDb),
                                               kWeightedPowerDb: MashupPackedDecibels(kDb), samplePeakRefDb: MashupPlanner.percentile(sampled, 95)),
            recordLevel: MashupLevelEnvelope(hop: 0.01, frames: frames, powerDb: MashupPackedDecibels(recordDb)),
            vocalTimbre: MashupVocalTimbre(mean: [Double](repeating: spec.timbre, count: 20), std: [Double](repeating: 1, count: 20)))
        return SynthSong(analysis: analysis, stems: stems)
    }

    // MARK: The songs the tests use

    /// The lead: verses, a first chorus, a long last chorus, then `tail`.
    static func lead(_ id: String, tail: String, cutBars: Int = 0, intro: String = "i", bpm: Double = 120, linesMarked: Bool = true,
                     fourOnTheFloor: Bool = true, timbre: Double = 0, grid: Double = 1) -> SynthSong {
        make(SynthSongSpec(id: id, bpm: bpm, pattern: intro + "vvccvvccccc" + tail, root: 130.81, pitchClass: 0, timbre: timbre, grid: grid, seed: 11,
                           fourOnTheFloor: fourOnTheFloor, linesMarked: linesMarked, cutBars: cutBars))
    }

    /// The guest: a different tempo, key and voice.
    static func guest(_ id: String = "synth-guest", pattern: String = "ivvccvvccc", linesMarked: Bool = true, timbre: Double = 5, grid: Double = 1) -> SynthSong {
        make(SynthSongSpec(id: id, bpm: 112, pattern: pattern, root: 146.83, pitchClass: 2, timbre: timbre, grid: grid, seed: 23,
                           linesMarked: linesMarked, harmonics: [1, 0.2, 0.4, 0.1]))
    }

    // Songs for the pairs where whole records trade places (the two voices are "the same kind", timbre 0).

    /// A lead with a long verse stretch between its first chorus and its last, so a guest turn ends well before the
    /// final chorus and the peak moment has room. `fourOnTheFloor: false` leaves its chorus with a kick on the bar
    /// only, which asks for the programmed kick.
    static func switchLead(_ id: String, fourOnTheFloor: Bool = true) -> SynthSong {
        make(SynthSongSpec(id: id, bpm: 120, pattern: "ivvccvvvvvvccccco", root: 130.81, pitchClass: 0, timbre: 0, seed: 11,
                           fourOnTheFloor: fourOnTheFloor))
    }

    /// A guest with the lead's kind of voice and four sung blocks: one turn. Its chorus hook is a three-word line.
    static func switchGuest(_ id: String = "synth-guest-switch", drumsLateMs: Double = 0, level: Double = 1) -> SynthSong {
        make(SynthSongSpec(id: id, bpm: 112, pattern: "ivvcco", root: 146.83, pitchClass: 2, timbre: 0, seed: 23,
                           harmonics: [1, 0.2, 0.4, 0.1], drumsLateMs: drumsLateMs, hookWords: 3, level: level))
    }
}
