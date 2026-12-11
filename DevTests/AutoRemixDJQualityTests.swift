import Foundation

// DJ-quality regression gates for measured-structure Auto Remix — NOT part
// of the app target. Run from the repo root with:
//
//   Scripts/run_auto_remix_tests.sh dj
//
// Fixtures are deterministic, copyright-free SYNTHETIC SONGS with a known
// arrangement (kick/snare/hats, bass on chord roots, pads, a lead melody
// that repeats identically in every chorus), arbitrary tempo, and a
// pickup offset — so analysis and rendered-PCM results are checked
// against ground truth. Each gate also demonstrates that the PREVIOUS
// behavior fails the same measurement.

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    if !ok { failures += 1 }
}

let SR = 22_050.0

// MARK: - Synthetic structured songs

struct SectionSpec {
    var label: String       // "intro", "verse", "pre", "chorus", "bridge", "outro"
    var bars: Int
    var chords: [Int]       // chord roots (semitones above A), one per bar, cycled
    var energy: Float       // 0…1
    var melody: [Int]?      // lead notes (semitones above A4) per beat, cycled; nil = no lead
}

struct SyntheticSong {
    var samples: [Float]
    var bpm: Double
    var firstDownbeat: Double
    var sections: [(label: String, startBar: Int, bars: Int)]
    var barSeconds: Double { 240 / bpm }
    func barTime(_ b: Int) -> Double { firstDownbeat + Double(b) * barSeconds }
}

struct Noise {
    var state: UInt64
    mutating func next() -> Float {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Float(Double(z >> 11) / Double(1 << 53)) * 2 - 1
    }
}

func synthesize(bpm: Double, pickup: Double, sections: [SectionSpec], keyShift: Int = 0, seed: UInt64 = 7,
                padLevel: Double = 0.05) -> SyntheticSong {
    let beat = 60 / bpm, bar = beat * 4
    let totalBars = sections.reduce(0) { $0 + $1.bars }
    let duration = pickup + Double(totalBars) * bar + 1.0
    let n = Int(duration * SR)
    var out = [Float](repeating: 0, count: n)
    var noise = Noise(state: seed)
    var map: [(String, Int, Int)] = []
    var barIndex = 0
    func hz(_ semis: Int, octave: Double) -> Double { 440 * pow(2, Double(semis + keyShift) / 12) * octave }

    for s in sections {
        map.append((s.label, barIndex, s.bars))
        for b in 0..<s.bars {
            let barStart = pickup + Double(barIndex) * bar
            let root = s.chords[b % s.chords.count]
            let e = s.energy
            for q in 0..<4 {
                let t0 = barStart + Double(q) * beat
                let i0 = Int(t0 * SR)
                // Kick on 1 and 3 (four-on-the-floor when energy is high).
                if q % 2 == 0 || e > 0.8 {
                    for j in 0..<Int(0.16 * SR) where i0 + j < n {
                        let t = Double(j) / SR
                        let f = 45 + 70 * exp(-t * 30)
                        out[i0 + j] += Float(0.9 * Double(e) * exp(-t * 18) * sin(2 * .pi * f * t))
                    }
                }
                // Snare / clap on 2 and 4.
                if q % 2 == 1, e > 0.25 {
                    var prev: Float = 0
                    for j in 0..<Int(0.12 * SR) where i0 + j < n {
                        let w = noise.next(); let hp = w - prev; prev = w
                        out[i0 + j] += 0.35 * e * hp * Float(exp(-Double(j) / SR * 28))
                    }
                }
                // Hats on 8ths.
                for h in 0..<2 where e > 0.4 {
                    let hi = i0 + Int(Double(h) * beat / 2 * SR)
                    var prev: Float = 0
                    for j in 0..<Int(0.03 * SR) where hi + j < n {
                        let w = noise.next(); let hp = w - prev; prev = w
                        out[hi + j] += 0.08 * e * hp * Float(exp(-Double(j) / SR * 120))
                    }
                }
                // Bass on the chord root, one note per beat.
                let bassHz = hz(root, octave: 1.0 / 8)
                for j in 0..<Int(beat * 0.9 * SR) where i0 + j < n {
                    let t = Double(j) / SR
                    let env = min(1, t * 200) * exp(-t * 2)
                    out[i0 + j] += Float(0.32 * Double(e) * env * (sin(2 * .pi * bassHz * t) + 0.3 * sin(4 * .pi * bassHz * t)))
                }
                // Lead melody.
                if let mel = s.melody {
                    let note = mel[(b * 4 + q) % mel.count]
                    let f = hz(note, octave: 1)
                    for j in 0..<Int(beat * 0.95 * SR) where i0 + j < n {
                        let t = Double(j) / SR
                        let vib = 1 + 0.004 * sin(2 * .pi * 5.5 * t)
                        let env = min(1, t * 40) * min(1, (beat * 0.95 - t) * 40)
                        out[i0 + j] += Float(0.16 * env * (sin(2 * .pi * f * vib * t) + 0.4 * sin(4 * .pi * f * vib * t)))
                    }
                }
            }
            // Pad: triad on the chord for the whole bar.
            let i0 = Int(barStart * SR)
            for j in 0..<Int(bar * SR) where i0 + j < n {
                let t = Double(j) / SR
                var v = 0.0
                for (k, iv) in [0, 3, 7].enumerated() {
                    v += sin(2 * .pi * hz(root + iv, octave: 0.5) * t + Double(k))
                }
                out[i0 + j] += Float(padLevel * Double(0.4 + e) * v)
            }
            barIndex += 1
        }
    }
    // Master like a real release: peak at −3 dBFS.
    let peak = out.map { abs($0) }.max() ?? 1
    if peak > 0 { let g = 0.708 / peak; for i in out.indices { out[i] *= g } }
    return SyntheticSong(samples: out, bpm: bpm, firstDownbeat: pickup,
                         sections: map.map { (label: $0.0, startBar: $0.1, bars: $0.2) })
}

/// A radio-style song: intro, verse, pre, CHORUS, verse, pre, CHORUS,
/// bridge, CHORUS, outro. Chorus melody identical each time.
func popSong(bpm: Double, pickup: Double, keyShift: Int = 0, seed: UInt64 = 7) -> SyntheticSong {
    let verse = [0, 8, 3, 10]          // Am F C G
    let chorus = [8, 10, 0, 3]         // F G Am C
    let hook = [12, 12, 15, 17, 15, 12, 10, 12, 8, 10, 12, 15, 17, 15, 12, 12]
    let verseMel = [7, 7, 5, 3, 5, 7, 5, 3]
    return synthesize(bpm: bpm, pickup: pickup, sections: [
        SectionSpec(label: "intro", bars: 16, chords: verse, energy: 0.3, melody: nil),
        SectionSpec(label: "verse", bars: 16, chords: verse, energy: 0.55, melody: verseMel),
        SectionSpec(label: "pre", bars: 4, chords: [5, 7], energy: 0.6, melody: [10, 12]),
        SectionSpec(label: "chorus", bars: 16, chords: chorus, energy: 1.0, melody: hook),
        SectionSpec(label: "verse", bars: 16, chords: verse, energy: 0.55, melody: verseMel),
        SectionSpec(label: "pre", bars: 4, chords: [5, 7], energy: 0.6, melody: [10, 12]),
        SectionSpec(label: "chorus", bars: 16, chords: chorus, energy: 1.0, melody: hook),
        SectionSpec(label: "bridge", bars: 8, chords: [5, 7], energy: 0.3, melody: nil),
        SectionSpec(label: "pre", bars: 4, chords: [5, 7], energy: 0.6, melody: [10, 12]),
        SectionSpec(label: "chorus", bars: 16, chords: chorus, energy: 1.0, melody: hook),
        SectionSpec(label: "outro", bars: 12, chords: verse, energy: 0.3, melody: nil),
    ], keyShift: keyShift, seed: seed)
}

/// Club structure: long DJ intro, breakdown → build → DROP twice, outro.
/// The drops sit where a fraction-of-duration guess does not look.
func clubSong(bpm: Double, pickup: Double) -> SyntheticSong {
    let drop = [0, 0, 8, 10]
    let hook = [12, 15, 12, 17, 15, 12, 10, 12]
    return synthesize(bpm: bpm, pickup: pickup, sections: [
        SectionSpec(label: "intro", bars: 32, chords: [0], energy: 0.45, melody: nil),
        SectionSpec(label: "breakdown", bars: 16, chords: [8, 10, 0, 3], energy: 0.25, melody: [7, 5, 3, 5]),
        SectionSpec(label: "build", bars: 8, chords: [7], energy: 0.5, melody: [12]),
        SectionSpec(label: "chorus", bars: 16, chords: drop, energy: 1.0, melody: hook),
        SectionSpec(label: "breakdown", bars: 16, chords: [8, 10, 0, 3], energy: 0.25, melody: [7, 5, 3, 5]),
        SectionSpec(label: "build", bars: 8, chords: [7], energy: 0.5, melody: [12]),
        SectionSpec(label: "chorus", bars: 16, chords: drop, energy: 1.0, melody: hook),
        SectionSpec(label: "outro", bars: 24, chords: [0], energy: 0.45, melody: nil),
    ], seed: 21)
}

func track(_ title: String, _ song: SyntheticSong, bpm: Int? = nil, key: String? = nil) -> MixrTrack {
    let duration = Double(song.samples.count) / SR
    return MixrTrack(
        id: UUID(), title: title, artist: "Fixture", duration: "--:--", durationSeconds: duration,
        bpm: bpm, bpmConfidence: nil, key: key, keyConfidence: nil, color: .pink, volume: 1.0,
        isMuted: false, url: nil, artworkData: nil,
        clips: [MixrClip(id: UUID(), start: 0, length: MixrTimeline.units(fromSeconds: min(duration, 180)))]
    )
}

// MARK: - Meters

func dB(_ x: Double) -> Double { 20 * log10(max(x, 1e-12)) }

/// RMS level (dBFS) of [a, b) seconds.
func level(_ x: [Float], _ a: Double, _ b: Double, sr: Double = SR) -> Double {
    let lo = max(0, Int(a * sr)), hi = min(x.count, Int(b * sr))
    guard hi > lo else { return -120 }
    var s = 0.0
    for i in lo..<hi { s += Double(x[i]) * Double(x[i]) }
    return dB((s / Double(hi - lo)).squareRoot())
}

/// Worst trough at a join (dB, positive = hole): the quietest 400 ms
/// window within ±0.6 s of the join versus the quietest 400 ms window of
/// the 3 s context on either side — so a song's own beat-to-beat
/// modulation cancels out and only a transition-made dip remains.
func joinTrough(_ x: [Float], at t: Double) -> Double {
    func quietest(_ a: Double, _ b: Double) -> Double {
        var m = 120.0, w = a
        while w + 0.4 <= b + 1e-9 { m = min(m, level(x, w, w + 0.4)); w += 0.05 }
        return m
    }
    let context = min(quietest(t - 3.6, t - 0.6), quietest(t + 0.6, t + 3.6))
    return context - quietest(t - 0.6, t + 0.6)
}

/// One-pole low-pass (bass band) of a signal.
func lowBand(_ x: [Float], cutoff: Double = 150) -> [Float] {
    let a = Float(1 - exp(-2 * .pi * cutoff / SR))
    var y: Float = 0, z: Float = 0
    return x.map { v in y += (v - y) * a; z += (y - z) * a; return z }
}

/// Presence band (above ~1.5 kHz): the signal minus its low-passed self.
func highBand(_ x: [Float], cutoff: Double = 1_500) -> [Float] {
    let lp = lowBand(x, cutoff: cutoff)
    return zip(x, lp).map { $0 - $1 }
}

func samplePeak(_ x: [Float]) -> Double { Double(x.map { abs($0) }.max() ?? 0) }

// MARK: - Shared fixtures

let songA = popSong(bpm: 123.4, pickup: 0.37)
let songB = popSong(bpm: 118.0, pickup: 0.52, keyShift: 5, seed: 11)
let featuresA = SongSignalAnalyzer.extract(samples: songA.samples, sampleRate: SR)
let featuresB = SongSignalAnalyzer.extract(samples: songB.samples, sampleRate: SR)

// MARK: - 1. Measured beat grid (float tempo, real downbeats)

do {
    guard let st = featuresA.structure else {
        check("Analysis: structure measured on a synthetic song", false)
        fatalError("no structure")
    }
    check("Analysis: tempo measured as a float (123.4 BPM)", abs(st.bpm - 123.4) < 0.05, String(format: "%.3f", st.bpm))
    // Grid accuracy at the END of the song (drift accumulates).
    let lastBar = songA.sections.reduce(0) { $0 + $1.bars } - 1
    let lastTrue = songA.barTime(lastBar)
    let nearest = st.downbeats.min { abs($0 - lastTrue) < abs($1 - lastTrue) } ?? 0
    check("Analysis: bar grid still on the downbeat at the last bar (≤ 25 ms)", abs(nearest - lastTrue) < 0.025,
          String(format: "error %.1f ms", abs(nearest - lastTrue) * 1000))
    // PREVIOUS behavior: an integer BPM grid (metadata / MixrAudioAnalyzer
    // rounding) from the first downbeat drifts off the beat.
    let intGrid = songA.firstDownbeat + Double(lastBar) * 240 / 123.0
    check("Previous integer-BPM grid FAILS the same drift gate", abs(intGrid - lastTrue) > 0.25,
          String(format: "drift %.0f ms", abs(intGrid - lastTrue) * 1000))
    // Downbeat phase: true bar lines matched.
    let truth = (0...lastBar).map { songA.barTime($0) }
    let matched = truth.filter { t in st.downbeats.contains { abs($0 - t) < 0.03 } }.count
    check("Analysis: downbeats land on true bar lines (≥ 90%)", Double(matched) / Double(truth.count) >= 0.9,
          "\(matched)/\(truth.count)")
    check("Analysis: first downbeat is not assumed at t = 0", (st.downbeats.first(where: { $0 >= 0.2 }) ?? 0) > 0.3)
}

// MARK: - 2. Measured sections (chorus / drop found where it is)

for (name, song) in [("pop", songA), ("club", clubSong(bpm: 126, pickup: 0.2))] {
    let features = name == "pop" ? featuresA : SongSignalAnalyzer.extract(samples: song.samples, sampleRate: SR)
    guard let st = features.structure else { check("Sections (\(name)): structure measured", false); continue }
    let songA = song
    let trueChorusBars = songA.sections.filter { $0.label == "chorus" }.flatMap { $0.startBar..<($0.startBar + $0.bars) }
    func barOf(_ t: Double) -> Int { Int(((t - songA.firstDownbeat) / songA.barSeconds).rounded()) }
    let measuredChorusBars = Set(st.sections(.chorus).flatMap { barOf($0.start)..<barOf($0.end) })
    let hit = trueChorusBars.filter { measuredChorusBars.contains($0) }.count
    check("Sections (\(name)): measured payoff covers the true choruses/drops (≥ 75%)", Double(hit) / Double(trueChorusBars.count) >= 0.75,
          "\(hit)/\(trueChorusBars.count) bars")
    let precision = Double(measuredChorusBars.filter { trueChorusBars.contains($0) }.count) / Double(max(1, measuredChorusBars.count))
    check("Sections (\(name)): measured payoff is mostly chorus/drop (precision ≥ 70%)", precision >= 0.7, String(format: "%.2f", precision))
    // PREVIOUS behavior: chorus = 28% / 60% of the duration, 8 bars.
    let duration = Double(songA.samples.count) / SR
    let old = [0.28, 0.60].map { barOf(duration * $0) }.flatMap { $0..<($0 + 8) }
    let oldHit = Double(old.filter { trueChorusBars.contains($0) }.count) / Double(old.count)
    if name == "club" {
        check("Previous fraction-of-duration chorus guess FAILS precision (club)", oldHit < 0.7, String(format: "precision %.2f", oldHit))
    }
}

// MARK: - 3. One-song DJ edit (high confidence)

let trackA = track("Synthetic A", songA)
let remixPlan: AutoRemixPlan = {
    let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [trackA], seed: 1, signals: [trackA.id: featuresA])!
    return AutoRemixValidator.validate(draft, profiles: profiles, tuning: .standard)
}()
let remixRender = AutoOfflineMixdown.render(plan: remixPlan, sources: [trackA.id: .init(samples: songA.samples, sampleRate: SR)], sampleRate: SR)

do {
    let plan = remixPlan
    let kinds = Set(plan.decisions.map(\.kind))
    let zones = [kinds.contains(.hookPreview) || kinds.contains(.trimmedIntro)
                    || plan.decisions.contains { $0.detail?.contains("filter intro") == true },
                 kinds.contains(.removedRedundantRepeat),
                 plan.decisions.contains { $0.detail?.contains("breakdown") == true },
                 kinds.contains(.extendedBuild) || kinds.contains(.addedRiserIntoDrop),
                 kinds.contains(.echoOutEnding) || kinds.contains(.shortenedOutro)].filter { $0 }.count
    check("Remix: 3–5 transformation zones on a confident song", (3...5).contains(zones), "\(zones) zones")
    let nonSFX = [kinds.contains(.removedRedundantRepeat), kinds.contains(.extendedBuild),
                  kinds.contains(.hookPreview) || kinds.contains(.trimmedIntro),
                  plan.placements.contains { $0.fadeIn.filter != nil || $0.fadeOut.filter != nil }].filter { $0 }.count
    check("Remix: ≥ 2 non-SFX transformations", nonSFX >= 2, "\(nonSFX)")
    // Every source discontinuity carries a masked, confident cut record.
    let dom = plan.placements.sorted { $0.timelineStart < $1.timelineStart }
    var unrecorded = 0, noOverlap = 0
    for (a, b) in zip(dom, dom.dropFirst()) where !b.continuesPrevious {
        let recorded = plan.cutRecords.contains { abs($0.timelineAt - b.timelineStart) < 0.1 && $0.confidence >= 0.5 }
        if !recorded { unrecorded += 1 }
        if b.timelineStart >= a.timelineEnd - 0.005 { noOverlap += 1 }
    }
    check("Remix: every internal cut has a confident cut record", unrecorded == 0, "\(unrecorded) unrecorded")
    check("Remix: every internal cut is a real overlap (no sequential fade hole)", noOverlap == 0, "\(noOverlap)")
    // A complete chorus survives untouched in one continuous run.
    let chorus = songA.sections.first { $0.label == "chorus" }!
    let cStart = songA.barTime(chorus.startBar), cEnd = songA.barTime(chorus.startBar + chorus.bars)
    var runs: [(Double, Double)] = []
    for p in dom {
        if p.continuesPrevious, var last = runs.last { last.1 = p.sourceEnd; runs[runs.count - 1] = last } else { runs.append((p.sourceStart, p.sourceEnd)) }
    }
    check("Remix: a complete chorus plays continuously", runs.contains { $0.0 <= cStart + 0.05 && $0.1 >= cEnd - 0.05 })
    check("Remix: a substantial continuous passage (≥ 45 s) survives", runs.contains { $0.1 - $0.0 >= 45 })
    // Drops: riser ENDS on the drop downbeat, impact ON it.
    for drop in plan.payoffTimes {
        let riser = plan.sfxEvents.first { $0.assetID == "riser" && abs($0.timelineEnd - drop) < 0.01 }
        let impact = plan.sfxEvents.first { $0.assetID == "impact" && abs($0.timelineStart - drop) < 0.01 }
        if riser != nil || impact != nil {
            check(String(format: "Remix: build SFX land on the %.1fs drop downbeat", drop), riser != nil && impact != nil)
        }
    }
}

do {
    let mix = remixRender.mix
    let joins = remixPlan.placements.filter { !$0.continuesPrevious && $0.timelineStart > 0.5 }
        .map { $0.timelineStart + $0.overlapsPreviousSeconds }
    let worst = joins.map { joinTrough(mix, at: $0) }.max() ?? 0
    check("Remix render: no join-centered loudness hole > 2 dB", worst <= 2.0, String(format: "worst %.2f dB", worst))
    check("Remix render: sample peak ≤ −1 dBFS", dB(samplePeak(mix)) <= -0.99, String(format: "%.2f dBFS", dB(samplePeak(mix))))
    check("Remix render: limiter is safety, not glue (≤ 3 dB)", remixRender.limiterGainReductionDB <= 3,
          String(format: "%.2f dB", remixRender.limiterGainReductionDB))
    // High-pass build really drains the low end, and the drop restores it.
    if let dropT = remixPlan.payoffTimes.first,
       let build = remixPlan.placements.first(where: { $0.fadeOut.filter == .highPassSweep }) {
        let low = lowBand(mix)
        let drained = level(low, build.timelineEnd - 1.0, build.timelineEnd - 0.1)
        let restored = level(low, dropT + 0.2, dropT + 1.2)
        check("Remix render: high-pass build drains the bass, drop restores it (≥ 10 dB)", restored - drained >= 10,
              String(format: "%.1f dB", restored - drained))
    }
}

// MARK: - 4. Mashup: beatmatched, bass-swapped, even airtime

let trackB = track("Synthetic B", songB)
let mashupPlan: AutoRemixPlan = {
    let signals = [trackA.id: featuresA, trackB.id: featuresB]
    let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [trackA, trackB], seed: 1, signals: signals)!
    return AutoRemixValidator.validate(draft, profiles: profiles, tuning: .standard)
}()
let mashupSources: [UUID: AutoOfflineMixdown.Source] = [
    trackA.id: .init(samples: songA.samples, sampleRate: SR),
    trackB.id: .init(samples: songB.samples, sampleRate: SR),
]
let mashupRender = AutoOfflineMixdown.render(plan: mashupPlan, sources: mashupSources, sampleRate: SR)

do {
    let plan = mashupPlan
    check("Mashup: ≥ 3 song handoffs", plan.handoffCount >= 3, "\(plan.handoffCount)")
    check("Mashup: both songs beatmatched (123.4 vs 118 BPM meet in the middle)",
          Set(plan.placements.map { ($0.tempoRatio * 1000).rounded() }).count == 2
            && plan.placements.allSatisfy { abs($0.tempoRatio - 1) <= 0.08 })
    check("Mashup: uses a bass-swap blend", plan.placements.contains { $0.fadeIn.filter == .bassSwap })
    // Even airtime.
    var airtime: [UUID: Double] = [:]
    for p in plan.placements { airtime[p.songID, default: 0] += p.timelineDuration }
    let shares = airtime.values.map { $0 / airtime.values.reduce(0, +) }
    check("Mashup: even airtime (each song 35–65%)", shares.allSatisfy { (0.35...0.65).contains($0) },
          shares.map { String(format: "%.2f", $0) }.joined(separator: " / "))
    // A turn is a full phrase: at least 8 bars at the mix tempo.
    let eightBars = 8 * 240 / plan.targetBPM
    check("Mashup: each turn is a full phrase (≥ 8 bars)", plan.placements.allSatisfy { $0.timelineDuration >= eightBars - 0.1 },
          String(format: "shortest %.1fs (8 bars = %.1fs)", plan.placements.map(\.timelineDuration).min() ?? 0, eightBars))
    // Handoffs never leave a hole.
    let dom = plan.placements.sorted { $0.timelineStart < $1.timelineStart }
    let holes = zip(dom, dom.dropFirst()).filter { $1.timelineStart > $0.timelineEnd + 0.005 }.count
    check("Mashup: every handoff overlaps or pre-rolls (no silence)", holes == 0, "\(holes) holes")
}

do {
    let mix = mashupRender.mix
    let joins = mashupPlan.placements.sorted { $0.timelineStart < $1.timelineStart }.dropFirst().map(\.timelineStart)
    let worst = joins.map { joinTrough(mix, at: $0) }.max() ?? 0
    check("Mashup render: no handoff loudness hole > 2 dB", worst <= 2.0, String(format: "worst %.2f dB", worst))
    // Bass swap: during a blend, the low band never stacks both basslines.
    if let incoming = mashupPlan.placements.first(where: { $0.fadeIn.filter == .bassSwap }),
       let outgoing = mashupPlan.placements.first(where: { $0.songID != incoming.songID && abs($0.timelineEnd - incoming.timelineStart - incoming.fadeIn.duration * 60 / incoming.envelopeBPM) < 0.05 }) {
        let blendEnd = outgoing.timelineEnd
        let low = lowBand(mix)
        let during = level(low, incoming.timelineStart + 0.5, blendEnd - 0.5)
        let before = level(low, incoming.timelineStart - 3.5, incoming.timelineStart - 0.5)
        let after = level(low, blendEnd + 0.5, blendEnd + 3.5)
        check("Mashup render: bass swap keeps the low end at one song's level (≤ +1 dB)", during - max(before, after) <= 1.0,
              String(format: "%+.2f dB", during - max(before, after)))

        // PREVIOUS behavior on the same blend: equal-power with NO bass
        // swap stacks both basslines.
        var noSwap = mashupPlan
        for i in noSwap.placements.indices {
            noSwap.placements[i].fadeIn.filter = nil
            noSwap.placements[i].fadeOut.filter = nil
        }
        let old = AutoOfflineMixdown.render(plan: noSwap, sources: mashupSources, sampleRate: SR).mix
        let oldLow = lowBand(old)
        let oldDuring = level(oldLow, incoming.timelineStart + 0.5, blendEnd - 0.5)
        check("Previous no-swap blend carries more stacked low end", oldDuring - during >= 1.0,
              String(format: "%+.2f dB more low end", oldDuring - during))
    } else {
        check("Mashup render: found a bass-swap blend to measure", false)
    }
    // PREVIOUS behavior: butt-joined clips that fade out AND fade in at
    // the same boundary leave a hole.
    var holePlan = mashupPlan
    holePlan.placements.sort { $0.timelineStart < $1.timelineStart }
    let a = holePlan.placements[0], b = holePlan.placements[1]
    holePlan.placements = [a, b]
    holePlan.placements[1].timelineStart = a.timelineEnd
    holePlan.placements[0].fadeOut = ClipTransition(type: .fadeOut, duration: 4)
    holePlan.placements[1].fadeIn = ClipTransition(type: .crossfade, duration: 4)
    let hole = AutoOfflineMixdown.render(plan: holePlan, sources: mashupSources, sampleRate: SR, includeTail: false).mix
    check("Previous sequential fade-out/fade-in join FAILS the hole gate", joinTrough(hole, at: a.timelineEnd) > 3,
          String(format: "%.1f dB hole", joinTrough(hole, at: a.timelineEnd)))
    check("Mashup render: sample peak ≤ −1 dBFS", dB(samplePeak(mix)) <= -0.99, String(format: "%.2f", dB(samplePeak(mix))))
}

// MARK: - 4a. DJ turns: frequent handoffs, hook up front, high-energy material

do {
    var longForm = AutoTuning.standard
    longForm.mashupDJTurns = false
    let previousPlan: AutoRemixPlan = {
        let signals = [trackA.id: featuresA, trackB.id: featuresB]
        let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [trackA, trackB], tuning: longForm, seed: 1, signals: signals)!
        return AutoRemixValidator.validate(draft, profiles: profiles, tuning: longForm)
    }()
    // Pop + club (32-bar DJ intro, breakdowns before each drop): the
    // material that made long-form mashups slow to hit and quiet.
    let club = clubSong(bpm: 126, pickup: 0.2)
    let trackC = track("Synthetic Club", club)
    let clubSignals = [trackA.id: featuresA, trackC.id: SongSignalAnalyzer.extract(samples: club.samples, sampleRate: SR)]
    let clubSources: [UUID: AutoOfflineMixdown.Source] = [
        trackA.id: .init(samples: songA.samples, sampleRate: SR),
        trackC.id: .init(samples: club.samples, sampleRate: SR),
    ]
    func clubMashup(_ tuning: AutoTuning) -> (plan: AutoRemixPlan, mix: [Float]) {
        let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [trackA, trackC], tuning: tuning, seed: 1, signals: clubSignals)!
        let plan = AutoRemixValidator.validate(draft, profiles: profiles, tuning: tuning)
        return (plan, AutoOfflineMixdown.render(plan: plan, sources: clubSources, sampleRate: SR).mix)
    }
    let clubNew = clubMashup(.standard), clubOld = clubMashup(longForm)
    let fixtures = [trackA.id: songA, trackB.id: songB, trackC.id: club]

    /// Seconds between consecutive song entries (how long one song holds
    /// the floor before the next takes over), excluding the final turn.
    func turnLengths(_ plan: AutoRemixPlan) -> [Double] {
        let starts = plan.placements.sorted { $0.timelineStart < $1.timelineStart }.map(\.timelineStart)
        return zip(starts, starts.dropFirst()).map { $1 - $0 }
    }
    /// Ground truth: is source second `t` of `song` inside a chorus?
    func inChorus(_ song: SyntheticSong, _ t: Double) -> Bool {
        song.sections.contains { $0.label == "chorus" && t >= song.barTime($0.startBar) && t < song.barTime($0.startBar + $0.bars) }
    }
    /// Timeline seconds until the first chorus (lead hook) is heard, and
    /// the share of the mix that plays chorus material.
    func hookStats(_ plan: AutoRemixPlan) -> (first: Double, share: Double) {
        var first = Double.infinity, hits = 0, total = 0
        var t = 0.0
        while t < plan.targetDuration {
            total += 1
            let hit = plan.placements.contains { p in
                guard t >= p.timelineStart, t < p.timelineEnd, let song = fixtures[p.songID] else { return false }
                return inChorus(song, p.sourceStart + (t - p.timelineStart) * p.tempoRatio)
            }
            if hit { hits += 1; first = min(first, t) }
            t += 0.25
        }
        return (first, Double(hits) / Double(max(total, 1)))
    }
    /// Rendered PCM: share of 2 s windows more than 6 dB below the mix's
    /// 90th-percentile window (a quiet, low-energy stretch on the floor).
    /// Deliberate builds (riser spans: high-pass drains the low end on
    /// purpose before a drop) are not stretches.
    func quietShare(_ plan: AutoRemixPlan, _ mix: [Float]) -> Double {
        let builds = plan.sfxEvents.filter { $0.assetID == "riser" }.map { ($0.timelineStart, $0.timelineEnd) }
        let end = plan.targetDuration - 10    // an echo-out ending is meant to be quiet
        var levels: [Double] = []
        var t = 0.0
        while t + 2 <= end {
            if !builds.contains(where: { t < $0.1 && t + 2 > $0.0 }) { levels.append(level(mix, t, t + 2)) }
            t += 1
        }
        guard !levels.isEmpty else { return 1 }
        let p90 = levels.sorted()[Int(Double(levels.count - 1) * 0.9)]
        return Double(levels.filter { $0 < p90 - 6 }.count) / Double(levels.count)
    }

    let newTurns = turnLengths(mashupPlan), oldTurns = turnLengths(previousPlan)
    check("DJ turns: ≥ 5 handoffs between two confident songs", mashupPlan.handoffCount >= 5, "\(mashupPlan.handoffCount)")
    check("Previous long-form mashup FAILS the handoff gate", previousPlan.handoffCount < 5, "\(previousPlan.handoffCount)")
    check("DJ turns: no song holds the floor > 30 s", (newTurns.max() ?? 0) <= 30,
          String(format: "longest %.1f s", newTurns.max() ?? 0))
    check("Previous long-form mashup FAILS the turn-length gate", (oldTurns.max() ?? 0) > 30,
          String(format: "longest %.1f s", oldTurns.max() ?? 0))

    let bar = clubNew.plan.targetBPM > 0 ? 240 / clubNew.plan.targetBPM : songA.barSeconds
    let newHook = hookStats(clubNew.plan), oldHook = hookStats(clubOld.plan)
    check("DJ turns (pop + club): first hook within 4 bars of the start", newHook.first <= 4 * bar + 0.5,
          String(format: "%.1f s (4 bars = %.1f s)", newHook.first, 4 * bar))
    // (The long-form planner also reaches these synthetic hooks quickly —
    // this gate guards the turn opener, it is not a before/after claim.)
    check("DJ turns (pop + club): ≥ 75% of the mix is hook material", newHook.share >= 0.75, String(format: "%.0f%%", newHook.share * 100))
    check("Previous long-form mashup FAILS the hook-share gate", oldHook.share < 0.75, String(format: "%.0f%%", oldHook.share * 100))

    // Rendered PCM, ending excluded (an echo-out tail is meant to be quiet).
    let newQuiet = quietShare(clubNew.plan, clubNew.mix)
    let oldQuiet = quietShare(clubOld.plan, clubOld.mix)
    let clubJoins = clubNew.plan.placements.sorted { $0.timelineStart < $1.timelineStart }.dropFirst().map(\.timelineStart)
    let clubWorst = clubJoins.map { joinTrough(clubNew.mix, at: $0) }.max() ?? 0
    check("DJ turns render (pop + club): no handoff loudness hole > 2 dB", clubWorst <= 2.0, String(format: "worst %.2f dB", clubWorst))
    check("DJ turns render (pop + club): sample peak ≤ −1 dBFS", dB(samplePeak(clubNew.mix)) <= -0.99,
          String(format: "%.2f", dB(samplePeak(clubNew.mix))))
    check("DJ turns (pop + club): timeline within budget", clubNew.plan.targetDuration <= AutoTuning.standard.maxTimelineSeconds,
          String(format: "%.0f s", clubNew.plan.targetDuration))
    print("pop+club: " + clubNew.plan.sequence.joined(separator: " → ") + " · "
          + clubNew.plan.transitionsUsed.map(\.rawValue).joined(separator: ", "))
    check("DJ turns render (pop + club): ≤ 10% of the mix sits > 6 dB below its peak level", newQuiet <= 0.10,
          String(format: "%.0f%%", newQuiet * 100))
    print(String(format: "      (long-form render on the same songs: %.0f%% quiet)", oldQuiet * 100))
}

// MARK: - 4b. Layered handoffs (tempos that can't lock)

do {
    // 123.4 vs 92 BPM: outside the ±8% stretch and not half/double time,
    // so the songs can't be beat-locked — the case that used to hand off
    // back to back (build-drop / echo slam, nothing overlapping).
    let slow = popSong(bpm: 92, pickup: 0.41, keyShift: 3, seed: 33)
    let trackS = track("Synthetic Slow", slow)
    let signals = [trackA.id: featuresA, trackS.id: SongSignalAnalyzer.extract(samples: slow.samples, sampleRate: SR)]
    let sources: [UUID: AutoOfflineMixdown.Source] = [
        trackA.id: .init(samples: songA.samples, sampleRate: SR),
        trackS.id: .init(samples: slow.samples, sampleRate: SR),
    ]
    func mashup(_ tuning: AutoTuning) -> (plan: AutoRemixPlan, mix: [Float]) {
        let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [trackA, trackS], tuning: tuning, seed: 1, signals: signals)!
        let plan = AutoRemixValidator.validate(draft, profiles: profiles, tuning: tuning)
        return (plan, AutoOfflineMixdown.render(plan: plan, sources: sources, sampleRate: SR).mix)
    }
    var backToBack = AutoTuning.standard
    backToBack.layeredHandoffs = false
    let layered = mashup(.standard), old = mashup(backToBack)

    /// (outgoing, incoming) song-change pairs in timeline order.
    func handoffs(_ plan: AutoRemixPlan) -> [(AutoClipPlacement, AutoClipPlacement)] {
        let order = plan.placements.sorted { $0.timelineStart < $1.timelineStart }
        return zip(order, order.dropFirst()).filter { $0.songID != $1.songID }
    }
    let beat = 60 / max(layered.plan.targetBPM, 1)
    let newPairs = handoffs(layered.plan), oldPairs = handoffs(old.plan)
    let newOverlap = newPairs.map { $0.timelineEnd - $1.timelineStart }
    let oldOverlap = oldPairs.map { $0.timelineEnd - $1.timelineStart }
    print("layered: " + layered.plan.transitionsUsed.map(\.rawValue).joined(separator: ", ")
          + " · overlaps " + newOverlap.map { String(format: "%.1fs", $0) }.joined(separator: " "))
    check("Layered: tempos can't lock (fixture sanity)", layered.plan.placements.contains { abs($0.tempoRatio - 1) < 1e-9 }
            && !layered.plan.placements.contains { $0.fadeIn.filter == .bassSwap })
    let echoPairs = newPairs.filter { $0.0.fadeOut.type == .echoOut }
    let echoOverlap = echoPairs.map { $0.timelineEnd - $1.timelineStart }
    check("Layered: every echo-slam handoff keeps the outgoing song under the incoming one ≥ 1 bar",
          echoPairs.count >= 3 && echoOverlap.allSatisfy { $0 >= 4 * beat * 0.95 },
          echoOverlap.map { String(format: "%.1fs", $0) }.joined(separator: " "))
    check("Previous back-to-back joins FAIL the layer gate (≤ 0.1 s overlap)", oldOverlap.allSatisfy { $0 <= 0.1 },
          oldOverlap.map { String(format: "%.2fs", $0) }.joined(separator: " "))
    let newOrder = layered.plan.placements.sorted { $0.timelineStart < $1.timelineStart }
    let oldOrder = old.plan.placements.sorted { $0.timelineStart < $1.timelineStart }
    check("Layered: every phrase still ends where it did — finished under the next song, not cut or extended",
          newOrder.count == oldOrder.count
            && zip(newOrder, oldOrder).allSatisfy { $0.songID == $1.songID && abs($0.sourceEnd - $1.sourceEnd) < 0.01 })

    let joins = newPairs.map { $0.1.timelineStart }
    let worst = joins.map { joinTrough(layered.mix, at: $0) }.max() ?? 0
    check("Layered render: no handoff loudness hole > 2 dB", worst <= 2.0, String(format: "worst %.2f dB", worst))
    // Reference: the SAME plan with each tail cut off at the landing (a
    // plain echo throw), so the comparison isolates what the tail adds.
    var tailless = layered.plan
    for i in tailless.placements.indices {
        let edge = tailless.placements[i].fadeOut
        guard let beats = edge.layerBeats, beats > 0 else { continue }
        tailless.placements[i].timelineDuration -= beats * 60 / tailless.placements[i].envelopeBPM
        tailless.placements[i].fadeOut = ClipTransition(type: .echoOut, duration: 2)
    }
    let reference = AutoOfflineMixdown.render(plan: tailless, sources: sources, sampleRate: SR).mix
    let lowNew = lowBand(layered.mix), lowOld = lowBand(reference)
    // The wash lives in the mids (lows handed over, highs closing).
    func midBand(_ x: [Float]) -> [Float] { lowBand(highBand(x, cutoff: 300), cutoff: 1_500) }
    let midOld = midBand(reference)
    // What the tail contributes on its own (layered − tailless).
    let tailOnly = midBand(zip(layered.mix, reference).map { $0 - $1 })
    var lowWorst = -120.0, firstBeatWorst = -120.0, quietest = 120.0, loudest = -120.0
    for (out, inc) in echoPairs {
        let h = inc.timelineStart, tailEnd = out.timelineEnd
        guard tailEnd - h > 2 * beat else { continue }
        // After the first beat of the tail the low end belongs to the incoming song alone.
        lowWorst = max(lowWorst, level(lowNew, h + beat, tailEnd - 0.1) - level(lowOld, h + beat, tailEnd - 0.1))
        // Energy is conserved: the tail adds presence, never a jump.
        let gain = level(layered.mix, h, h + beat) - level(reference, h, h + beat)
        firstBeatWorst = max(firstBeatWorst, gain)
        // The tail lives in the mids and highs (its low end is gone).
        // Tail-to-incoming ratio in the mids, where the wash lives.
        let heard = level(tailOnly, h + 0.1, h + 3 * beat) - level(midOld, h + 0.1, h + 3 * beat)
        quietest = min(quietest, heard); loudest = max(loudest, heard)
        print(String(format: "   handoff @%.1fs %@: tail %.1fs, first beat %+.2f dB, tail/incoming mids %.1f dB, low %+.2f dB",
                     h, String(describing: out.fadeOut.type), tailEnd - h, gain, heard,
                     level(lowNew, h + beat, tailEnd - 0.1) - level(lowOld, h + beat, tailEnd - 0.1)))
    }
    check("Layered render: the tail never doubles the low end (≤ +1 dB over the incoming song alone)", lowWorst <= 1.0,
          String(format: "%+.2f dB", lowWorst))
    check("Layered render: no loudness jump as the incoming song lands (≤ +2 dB)", firstBeatWorst <= 2.0,
          String(format: "%+.2f dB", firstBeatWorst))
    check("Layered render: the tail is a real layer under the incoming song (−12…−2 dB in the mids)",
          quietest >= -12 && loudest <= -2, String(format: "%.1f…%.1f dB", quietest, loudest))
    check("Layered render: sample peak ≤ −1 dBFS", dB(samplePeak(layered.mix)) <= -0.99,
          String(format: "%.2f", dB(samplePeak(layered.mix))))
}

do {
    // Beatmatched long-form blends breathe longer when nothing clashes:
    // two minimal club tracks (kick, bass, hats — no pads or lead to
    // collide in the mids), tempos that lock.
    func instrumental(bpm: Double, pickup: Double, keyShift: Int, seed: UInt64) -> SyntheticSong {
        let groove = [0, 8, 3, 10], lift = [8, 10, 0, 3]
        return synthesize(bpm: bpm, pickup: pickup, sections: [
            SectionSpec(label: "intro", bars: 16, chords: groove, energy: 0.35, melody: nil),
            SectionSpec(label: "verse", bars: 16, chords: groove, energy: 0.6, melody: nil),
            SectionSpec(label: "chorus", bars: 16, chords: lift, energy: 1.0, melody: nil),
            SectionSpec(label: "verse", bars: 16, chords: groove, energy: 0.6, melody: nil),
            SectionSpec(label: "chorus", bars: 16, chords: lift, energy: 1.0, melody: nil),
            SectionSpec(label: "bridge", bars: 8, chords: [5, 7], energy: 0.4, melody: nil),
            SectionSpec(label: "chorus", bars: 16, chords: lift, energy: 1.0, melody: nil),
            SectionSpec(label: "outro", bars: 16, chords: groove, energy: 0.4, melody: nil),
        ], keyShift: keyShift, seed: seed, padLevel: 0)
    }
    let i1 = instrumental(bpm: 124, pickup: 0.3, keyShift: 0, seed: 41)
    let i2 = instrumental(bpm: 121, pickup: 0.45, keyShift: 7, seed: 42)
    let t1 = track("Minimal 1", i1), t2 = track("Minimal 2", i2)
    let signals = [t1.id: SongSignalAnalyzer.extract(samples: i1.samples, sampleRate: SR),
                   t2.id: SongSignalAnalyzer.extract(samples: i2.samples, sampleRate: SR)]
    var longForm = AutoTuning.standard
    longForm.mashupDJTurns = false
    var oldCap = longForm
    oldCap.longFormBlendBars = 8
    func blends(_ tuning: AutoTuning) -> (bars: [Double], plan: AutoRemixPlan) {
        let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [t1, t2], tuning: tuning, seed: 1, signals: signals)!
        let plan = AutoRemixValidator.validate(draft, profiles: profiles, tuning: tuning)
        return (plan.placements.filter { $0.fadeIn.filter == .bassSwap }.map { $0.fadeIn.duration / 4 }, plan)
    }
    let new = blends(longForm), old = blends(oldCap)
    print("long-form blends (bars): new " + new.bars.map { String(format: "%.1f", $0) }.joined(separator: " ")
          + " · 8-bar cap " + old.bars.map { String(format: "%.1f", $0) }.joined(separator: " "))
    check("Long-form: a clash-free beatmatched blend runs longer than 8 bars", (new.bars.max() ?? 0) > 8.5,
          new.bars.map { String(format: "%.1f", $0) }.joined(separator: " "))
    check("Previous 8-bar cap FAILS the same gate", (old.bars.max() ?? 0) <= 8.5,
          old.bars.map { String(format: "%.1f", $0) }.joined(separator: " "))
    let sources: [UUID: AutoOfflineMixdown.Source] = [t1.id: .init(samples: i1.samples, sampleRate: SR),
                                                       t2.id: .init(samples: i2.samples, sampleRate: SR)]
    let mix = AutoOfflineMixdown.render(plan: new.plan, sources: sources, sampleRate: SR).mix
    let joins = new.plan.placements.sorted { $0.timelineStart < $1.timelineStart }.dropFirst().map(\.timelineStart)
    let worst = joins.map { joinTrough(mix, at: $0) }.max() ?? 0
    check("Long blends render: no handoff loudness hole > 2 dB", worst <= 2.0, String(format: "worst %.2f dB", worst))
    check("Long blends render: sample peak ≤ −1 dBFS", dB(samplePeak(mix)) <= -0.99, String(format: "%.2f", dB(samplePeak(mix))))
}

// MARK: - 4c. Split + clip volume: the level eases, never steps

do {
    // A song split in two with the second piece at 50% (lowering a tail
    // under the next song by hand). Rendered against the same song unsplit,
    // the ratio isolates the gain curve the split produces.
    let splitT = 20.0
    func piece(_ start: Double, _ duration: Double, _ volume: Double, continues: Bool) -> AutoClipPlacement {
        var p = AutoClipPlacement(
            songID: trackA.id, sourceStart: 30 + start, timelineStart: start, timelineDuration: duration,
            tempoRatio: 1, volume: volume, fadeIn: .none, fadeOut: .none, effects: ClipEffectSettings(),
            role: .dominant, slotIndex: 0
        )
        p.envelopeBPM = songA.bpm
        p.continuesPrevious = continues
        return p
    }
    var splitPlan = mashupPlan
    splitPlan.sfxEvents = []
    splitPlan.placements = [piece(0, splitT, 1.0, continues: false), piece(splitT, 20, 0.5, continues: true)]
    var wholePlan = splitPlan
    wholePlan.placements = [piece(0, 40, 1.0, continues: false)]
    let split = AutoOfflineMixdown.render(plan: splitPlan, sources: mashupSources, sampleRate: SR, includeTail: false).songBus
    let whole = AutoOfflineMixdown.render(plan: wholePlan, sources: mashupSources, sampleRate: SR, includeTail: false).songBus
    // PREVIOUS behaviour (the exporter): the new volume applied at once.
    let stepped = whole.enumerated().map { i, v in Double(i) / SR >= splitT ? v * 0.5 : v }

    /// Largest change of the gain curve between neighbouring 10 ms windows.
    func steepest(_ x: [Float]) -> Double {
        var worst = 0.0, previous: Double?
        var w = splitT - 0.3
        while w < splitT + 0.9 {
            let g = level(x, w, w + 0.01) - level(whole, w, w + 0.01)
            if let p = previous { worst = max(worst, abs(g - p)) }
            previous = g; w += 0.01
        }
        return worst
    }
    let eased = steepest(split), step = steepest(stepped)
    check("Split volume: the level eases into the lower piece (≤ 1 dB per 10 ms)", eased <= 1.0,
          String(format: "%.2f dB", eased))
    check("Previous instant step FAILS the same gate", step > 4, String(format: "%.2f dB", step))
    let settled = level(split, splitT + 0.7, splitT + 1.2) - level(whole, splitT + 0.7, splitT + 1.2)
    check("Split volume: settles at the piece's own level (−6 dB) within a beat", abs(settled + 6.02) <= 0.3,
          String(format: "%.2f dB", settled))
    let before = level(split, splitT - 1, splitT) - level(whole, splitT - 1, splitT)
    check("Split volume: the first piece is untouched up to the split", abs(before) <= 0.05,
          String(format: "%.2f dB", before))
}

// MARK: - 4d. The transition menu offers only fade lengths that really play

do {
    // A 20 s clip at 120 BPM: the envelope caps a fade at half the clip
    // (10 s = 20 beats). The previous menu offered 32 beats here, which
    // plays exactly like 20; the menu now greys out what won't fit.
    let bpm = 120.0, clipEnd = 20.0
    let cap = AutoTransitionEnvelope.maxFadeBeats(clipSeconds: clipEnd, timelineBPM: bpm)
    func gains(_ beats: Double) -> [Double] {
        let out = ClipTransition(type: .fadeOut, duration: beats, curve: "linear")
        return stride(from: 0.0, through: clipEnd, by: 0.01).map { t in
            AutoTransitionEnvelope.envelope(
                transitionIn: .none, transitionOut: out,
                clipStart: 0, clipEnd: clipEnd, at: t, bpm: bpm
            ).gain
        }
    }
    let atCap = gains(cap)
    let over = zip(atCap, gains(32)).map { abs($0 - $1) }.max() ?? 1
    let under = zip(atCap, gains(16)).map { abs($0 - $1) }.max() ?? 0
    check("Fade cap: the menu's longest playable length is the renderer's (20 beats on a 20 s clip)",
          abs(cap - 20) < 1e-9, String(format: "%.2f beats", cap))
    check("…32 beats plays exactly like the cap, so the previous menu showed a length nobody hears",
          32 > cap && over < 1e-12, String(format: "max Δ %.2g", over))
    check("…16 beats fits and plays in full (differs from the cap)", under > 0.05,
          String(format: "max Δ %.2f", under))
}

// MARK: - 4a2. Loudness matched on what listeners hear (BS.1770 K-weighting)

do {
    // The pre-filter reproduces the spec's response at 48 kHz.
    for (hz, expected) in [(100.0, -1.133), (997.0, 0.691), (5000.0, 4.013)] {
        let fs = 48_000.0
        let x = (0..<Int(fs * 2)).map { Float(sin(2 * .pi * hz * Double($0) / fs)) }
        let curve = SongSignalAnalyzer.kWeightedCurveDB(x, sampleRate: fs, hop: Int(fs / 10), count: 20)
        let measured = curve[10...].reduce(0, +) / 10 - 10 * log10(0.5)   // sine power = 0.5
        check(String(format: "K-weighting: %.0f Hz response %+.2f dB (spec %+.3f)", hz, measured, expected),
              abs(measured - expected) <= 0.1)
    }

    // A BRIGHT mix (song A through a 2-pole 300 Hz high-pass: snare, hats,
    // lead, pads) and a DARK, bass-heavy one (song B through a 2-pole
    // 150 Hz low-pass), at the SAME RMS: equal meters, but the bright one
    // sounds several dB louder (the synthwave vs UK-garage case).
    func filtered(_ x: [Float], cutoff: Double, highPass: Bool) -> [Float] {
        let k = Float(1 - exp(-2 * Double.pi * cutoff / SR))
        var lp1: Float = 0, lp2: Float = 0, out = x
        for i in x.indices {
            lp1 += k * (x[i] - lp1); lp2 += k * (lp1 - lp2)
            out[i] = highPass ? x[i] - lp2 : lp2
        }
        return out
    }
    func rms(_ x: [Float]) -> Double { (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)).squareRoot() }
    var bright = songA, dark = songB
    bright.samples = filtered(songA.samples, cutoff: 300, highPass: true)
    dark.samples = filtered(songB.samples, cutoff: 150, highPass: false)
    let target = rms(songA.samples)
    for i in [0, 1] {
        let x = i == 0 ? bright.samples : dark.samples
        let g = Float(target / rms(x))
        if i == 0 { bright.samples = x.map { $0 * g } } else { dark.samples = x.map { $0 * g } }
    }
    let trackBright = track("Synthetic Bright", bright), trackDark = track("Synthetic Dark", dark)
    let brightFeatures = SongSignalAnalyzer.extract(samples: bright.samples, sampleRate: SR)
    let darkFeatures = SongSignalAnalyzer.extract(samples: dark.samples, sampleRate: SR)
    let sources: [UUID: AutoOfflineMixdown.Source] = [
        trackBright.id: .init(samples: bright.samples, sampleRate: SR),
        trackDark.id: .init(samples: dark.samples, sampleRate: SR),
    ]
    func render(rawRMSOnly: Bool) -> (plan: AutoRemixPlan, mix: [Float]) {
        var fb = brightFeatures, fd = darkFeatures
        if rawRMSOnly { fb.loudnessCurveDB = []; fd.loudnessCurveDB = [] }   // previous behavior: raw RMS
        let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [trackBright, trackDark], seed: 1,
                                                          signals: [trackBright.id: fb, trackDark.id: fd])!
        let plan = AutoRemixValidator.validate(draft, profiles: profiles, tuning: .standard)
        return (plan, AutoOfflineMixdown.render(plan: plan, sources: sources, sampleRate: SR).mix)
    }
    /// Rendered PCM: perceived (K-weighted) level of each song across the
    /// middle third of its turns (its phrase, clear of blends and builds);
    /// returns the gap between the two songs.
    func perceivedGap(_ r: (plan: AutoRemixPlan, mix: [Float])) -> Double {
        let hop = Int(SR / 10)
        let curve = SongSignalAnalyzer.kWeightedCurveDB(r.mix, sampleRate: SR, hop: hop, count: r.mix.count / hop)
        var power: [UUID: (Double, Int)] = [:]
        for p in r.plan.placements {
            let a = p.timelineStart + p.timelineDuration / 3, b = p.timelineEnd - p.timelineDuration / 3
            for i in max(0, Int(a * 10))..<min(curve.count, Int(b * 10)) {
                power[p.songID, default: (0, 0)].0 += pow(10, curve[i] / 10); power[p.songID, default: (0, 0)].1 += 1
            }
        }
        let levels = power.values.map { 10 * log10($0.0 / Double(max($0.1, 1))) }
        return (levels.max() ?? 0) - (levels.min() ?? 0)
    }
    let perceived = perceivedGap(render(rawRMSOnly: false)), raw = perceivedGap(render(rawRMSOnly: true))
    check("Mashup render: bright and dark songs play at the same perceived level (≤ 1 dB)", perceived <= 1,
          String(format: "gap %.2f dB", perceived))
    check("Previous raw-RMS matching FAILS the same gate", raw > 1, String(format: "gap %.2f dB", raw))
}

// MARK: - 4b. Grid discontinuities never sit inside a beatmatched overlap

do {
    // Splice a 150 ms phase jump into song B at bar 60 (an edit / a live
    // drummer's push): everything after it is off the earlier grid.
    var spliced = songB
    let cut = Int(songB.barTime(60) * SR)
    spliced.samples.removeSubrange(cut..<(cut + Int(0.15 * SR)))
    let fx = SongSignalAnalyzer.extract(samples: spliced.samples, sampleRate: SR)
    let splice = songB.barTime(60)
    let found = fx.structure?.gridBreaks.contains { abs($0 - splice) < songB.barSeconds * 1.5 } ?? false
    check("Grid: a spliced phase jump is detected as a grid break", found,
          fx.structure.map { $0.gridBreaks.map { String(format: "%.1f", $0) }.joined(separator: ",") } ?? "no structure")
    let tb = track("Spliced B", spliced)
    let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [trackA, tb], seed: 1,
                                                      signals: [trackA.id: featuresA, tb.id: fx])!
    let plan = AutoRemixValidator.validate(draft, profiles: profiles, tuning: .standard)
    let breaks = fx.structure?.gridBreaks ?? []
    var spanning = 0
    let dom = plan.placements.sorted { $0.timelineStart < $1.timelineStart }
    for (x, y) in zip(dom, dom.dropFirst()) where x.timelineEnd - y.timelineStart > 1 {
        for p in [x, y] where p.songID == tb.id {
            let a = p.sourceStart + (y.timelineStart - p.timelineStart) * p.tempoRatio
            let b = p.sourceStart + (x.timelineEnd - p.timelineStart) * p.tempoRatio
            if breaks.contains(where: { $0 > a && $0 < b }) { spanning += 1 }
        }
    }
    check("Grid: no beatmatched overlap spans a grid break", spanning == 0, "\(spanning)")
}

// MARK: - 5. Tempo target, echo throw, SFX lane

do {
    func profile(_ bpm: Int) -> AutoSongProfile {
        AutoSectionCatalog.profile(track: MixrTrack(
            id: UUID(), title: "T\(bpm)", artist: "", duration: "", durationSeconds: 200, bpm: bpm, key: nil,
            color: .pink, volume: 1, isMuted: false, url: nil, artworkData: nil,
            clips: [MixrClip(id: UUID(), start: 0, length: 10)]))
    }
    let p90 = profile(90), p100 = profile(100)
    let target = AutoTempo.targetBPM(profiles: [p90, p100], anchorID: p90.songID, maxStretch: 0.08)
    let both = [90.0, 100.0].allSatisfy { AutoTempo.fit(songBPM: $0, targetBPM: target, maxStretch: 0.08).gridAligned }
    check("Tempo: 90 + 100 BPM meet in the middle — both beatmatch", both, String(format: "target %.1f", target))
    check("Previous anchor-only target leaves 100 BPM unmatched",
          !AutoTempo.fit(songBPM: 100, targetBPM: 90, maxStretch: 0.08).gridAligned)
}

do {
    let throwEdge = ClipTransition(type: .echoOut, duration: 2)
    let g = AutoTransitionEnvelope.envelope(transitionIn: .none, transitionOut: throwEdge, clipStart: 0, clipEnd: 10,
                                            at: 9.95, bpm: 120).gain
    check("Echo throw keeps full level into the downbeat", g > 0.99, String(format: "%.2f", g))
    let bpm = AutoTransitionEnvelope.timelineBPM(trackBPM: 100, playbackSpeed: 1.2)
    let beats = AutoTransitionEnvelope.beats(forSeconds: 4.0, timelineBPM: bpm)
    check("Fade beats use the clip's timeline tempo (live/export/planner parity)", abs(beats * 60 / bpm - 4.0) < 1e-9
          && abs(bpm - 120) < 1e-9)
}

do {
    // The transition menu's curves are real shapes in the shared envelope
    // (they used to fall through to linear).
    let easeOutHalf = AutoTransitionEnvelope.fadeOutGain(progress: 0.5, curve: "easeOut")
    check("Ease Out fade-out drops fast, then lingers (−12 dB halfway)", abs(easeOutHalf - 0.25) < 1e-9,
          String(format: "%.2f", easeOutHalf))
    check("Previous behaviour (linear) FAILS the Ease Out shape",
          abs(AutoTransitionEnvelope.fadeOutGain(progress: 0.5, curve: "linear") - 0.25) > 0.2)
    let x = 0.3
    // At crossfade progress x the outgoing edge has 1 − x of its fade left.
    let pair = AutoTransitionEnvelope.fadeInGain(progress: x, curve: "easeInOut")
        + AutoTransitionEnvelope.fadeOutGain(progress: 1 - x, curve: "easeInOut")
    check("Ease In/Out is a smooth S-curve (eased at both ends, complementary)",
          AutoTransitionEnvelope.fadeInGain(progress: 0.1, curve: "easeInOut") < 0.1
            && abs(pair - 1) < 1e-9)
    let edge = ClipTransition(type: .fadeOut, duration: 8, curve: "easeOut")
    let live = AutoTransitionEnvelope.envelope(transitionIn: .none, transitionOut: edge, clipStart: 0, clipEnd: 20,
                                               at: 18, bpm: 120).gain
    check("Ease Out reaches the envelope every renderer uses", abs(live - 0.25) < 1e-6, String(format: "%.3f", live))
}

do {
    // Applier: a colliding SFX is dropped, never slid past its drop.
    let song = track("Lane", songA)
    var plan = remixPlan
    plan.sfxEvents = [
        AutoSFXEvent(assetID: "riser", timelineStart: 20, purpose: "a"),
        AutoSFXEvent(assetID: "snareBuild", timelineStart: 20, purpose: "b"),
    ]
    plan.placements = plan.placements.map { var p = $0; p.songID = song.id; return p }
    let applied = AutoRemixApplier.apply(plan, to: [song])
    let sfxClips = applied.tracks.first { $0.isSFXTrack }?.clips ?? []
    check("SFX lane: colliding build SFX dropped, not moved off the downbeat",
          sfxClips.count == 1 && abs(MixrTimeline.seconds(fromUnits: sfxClips[0].start) - 20) < 0.01,
          "\(sfxClips.count) clip(s)")
}

// MARK: - 6. Low confidence stays continuous

do {
    // Pulse-free drone: nothing to edit from.
    var drone = [Float](repeating: 0, count: Int(170 * SR))
    for i in drone.indices { let t = Double(i) / SR; drone[i] = Float(0.2 * sin(2 * .pi * 196 * t) * (0.8 + 0.2 * sin(0.3 * t))) }
    let features = SongSignalAnalyzer.extract(samples: drone, sampleRate: SR)
    let droneSong = SyntheticSong(samples: drone, bpm: 120, firstDownbeat: 0, sections: [])
    let t = track("Drone", droneSong)
    let (draft, profiles) = AutoRemixPlanner.makePlan(tracks: [t], seed: 1, signals: [t.id: features])!
    let plan = AutoRemixValidator.validate(draft, profiles: profiles, tuning: .standard)
    check("Low confidence: zero internal cuts, one continuous placement", plan.cutRecords.isEmpty && plan.placements.count == 1,
          "\(plan.placements.count) placements")
    check("Low confidence: no SFX", plan.sfxEvents.isEmpty)
}

// MARK: - 7. Focused Auto (Selected Clip / Clips at Playhead) cuts only on a measured grid

do {
    let barS = songA.barSeconds
    /// Distance (s) from `t` to the nearest TRUE downbeat of the fixture.
    func offGrid(_ t: Double) -> Double {
        let k = ((t - songA.firstDownbeat) / barS).rounded()
        return abs(t - (songA.firstDownbeat + k * barS))
    }
    func songClips(_ tracks: [MixrTrack], _ id: UUID) -> [MixrClip] {
        (tracks.first { $0.id == id }?.clips ?? []).filter { !$0.isSoundEffect }.sorted { $0.start < $1.start }
    }
    let clip0 = trackA.clips[0]
    let clipSeconds = MixrTimeline.seconds(fromUnits: clip0.length)

    // PREVIOUS behaviour: analysis without signal features, boundaries it
    // would have cut at (62% goal, as applyInternalMoment picks it).
    let old = SongAnalyzer.analyze(track: trackA)
    let lo = MixrTimeline.seconds(fromUnits: MixrTimeline.minClipLengthUnits)
    let hi = clipSeconds - lo
    let goal = lo + (hi - lo) * 0.62
    let oldPick = old.phraseBoundaries.filter { $0 > lo && $0 < hi }.min { abs($0 - goal) < abs($1 - goal) }
    let oldOff = oldPick.map(offGrid) ?? 0
    check("Focused old: unmeasured analysis (no signals) would cut away from every true downbeat (> 100 ms)",
          oldPick != nil && oldOff > 0.1 && !old.gridIsMeasured,
          String(format: "old split %.3f s is %.0f ms from the nearest true downbeat; bpm %.1f (default), pickup %.2f s",
                 oldPick ?? -1, oldOff * 1000, old.bpm, songA.firstDownbeat))
    let noSignal = AutoArrangementEngine.arrange(tracks: [trackA], scope: .selectedClip(clip0.id), playheadUnit: 0)
    let noSignalClips = songClips(noSignal, trackA.id)
    check("Focused new: no signals → no internal cut, no phrase trim", noSignalClips.count == 1
          && abs(noSignalClips[0].length - clip0.length) < 0.001, "\(noSignalClips.count) clip(s)")

    // WITH measured features.
    let selected = AutoArrangementEngine.arrange(tracks: [trackA], scope: .selectedClip(clip0.id), playheadUnit: 0,
                                                 signals: [trackA.id: featuresA])
    let sc = songClips(selected, trackA.id)
    check("Selected Clip + signals: the clip is split in two", sc.count == 2, "\(sc.count) clips")
    if sc.count == 2 {
        let splitSong = sc[1].sourceOffsetSeconds
        let off = offGrid(splitSong)
        check("Selected Clip + signals: split lands within 30 ms of a true downbeat", off <= 0.03,
              String(format: "split at %.3f s, %.1f ms from the nearest true downbeat", splitSong, off * 1000))

        // Rendered PCM of the arranged clips through the offline mixdown.
        func placements(_ clips: [MixrClip]) -> [AutoClipPlacement] {
            var out: [AutoClipPlacement] = []
            for (i, c) in clips.enumerated() {
                var p = AutoClipPlacement(
                    songID: trackA.id, sourceStart: c.sourceOffsetSeconds,
                    timelineStart: MixrTimeline.seconds(fromUnits: c.start),
                    timelineDuration: MixrTimeline.seconds(fromUnits: c.length),
                    tempoRatio: 1, volume: c.volume, fadeIn: .none, fadeOut: .none, effects: ClipEffectSettings(),
                    role: .dominant, slotIndex: 0)
                p.envelopeBPM = songA.bpm
                if i > 0 {
                    let prev = clips[i - 1]
                    let prevEnd = prev.sourceOffsetSeconds + MixrTimeline.seconds(fromUnits: prev.length)
                    p.continuesPrevious = abs(prevEnd - c.sourceOffsetSeconds) < 0.002
                }
                out.append(p)
            }
            return out
        }
        var plan = mashupPlan
        plan.sfxEvents = []
        plan.placements = placements(sc)
        let src: [UUID: AutoOfflineMixdown.Source] = [trackA.id: .init(samples: songA.samples, sampleRate: SR)]
        let r = AutoOfflineMixdown.render(plan: plan, sources: src, sampleRate: SR, includeTail: false)
        var whole = mashupPlan
        whole.sfxEvents = []
        whole.placements = placements([clip0])
        let ref = AutoOfflineMixdown.render(plan: whole, sources: src, sampleRate: SR, includeTail: false)
        let mix = r.mix
        let splitT = MixrTimeline.seconds(fromUnits: sc[1].start)
        let peak = dB(samplePeak(mix))
        let tp = AutoRenderMeters.truePeakDB(channels: [mix])
        let clicks = AutoRenderMeters.clickTimes(channels: [mix], sampleRate: SR)
        let clicksRef = AutoRenderMeters.clickTimes(channels: [ref.mix], sampleRate: SR)
        let nearSplit = clicks.filter { abs($0 - splitT) < 0.05 }.count
        let hole = joinTrough(mix, at: splitT)
        let around = level(mix, splitT - 0.025, splitT + 0.025)
        // Why levels and not samples: the split falls between two samples of the source, and this offline mixdown
        // reads a source position between samples by linear interpolation. Measured on this fixture: identical
        // samples before the split; after it no lag (0 samples) and no gain (−0.1 dB) explains the difference,
        // which is the interpolation's loss of the very top end (residual −19 dB). The pieces themselves abut
        // exactly: the right piece's source offset is the left piece's length (TimelineEditor.splitClip).
        var winDiff = 0.0
        var w = splitT - 1.0
        while w < splitT + 2.0 {
            winDiff = max(winDiff, abs(level(mix, w, w + 0.1) - level(ref.mix, w, w + 0.1))); w += 0.1
        }
        check("Selected Clip render: sample peak ≤ −1 dBFS", peak <= -0.99, String(format: "%.2f dBFS", peak))
        check("Selected Clip render: true peak ≤ −1 dBTP", tp <= -0.99, String(format: "%.2f dBTP", tp))
        check("Selected Clip render: no PCM clipping", mix.allSatisfy { abs($0) < 0.999 })
        check("Selected Clip render: no click at the edit, no more clicks than the unedited song",
              nearSplit == 0 && clicks.count <= clicksRef.count,
              "\(nearSplit) near split, \(clicks.count) total vs \(clicksRef.count) unedited")
        check("Selected Clip render: no silence or loudness hole at the split (≤ 2 dB, level > −50 dBFS)",
              hole <= 2.0 && around > -50, String(format: "trough %.2f dB, ±25 ms level %.1f dBFS", hole, around))
        check("Selected Clip render: source continuity (pieces abut in source and timeline; 100 ms levels within 1 dB of the unedited render ±2 s around the split)",
              plan.placements[1].continuesPrevious && winDiff <= 1.0,
              String(format: "worst 100 ms level difference %.2f dB", winDiff))
    }

    // Clips at Playhead, single song.
    let phU = MixrTimeline.units(fromSeconds: clipSeconds * 0.5)
    let ph = AutoArrangementEngine.arrange(tracks: [trackA], scope: .playheadClips, playheadUnit: phU,
                                           signals: [trackA.id: featuresA])
    let pc = songClips(ph, trackA.id)
    check("Playhead + signals: single-song region is split", pc.count == 2, "\(pc.count) clips")
    if pc.count == 2 {
        let off = offGrid(pc[1].sourceOffsetSeconds)
        check("Playhead + signals: split lands within 30 ms of a true downbeat", off <= 0.03,
              String(format: "split at %.3f s, %.1f ms from the nearest true downbeat", pc[1].sourceOffsetSeconds, off * 1000))
    }
    let phNo = AutoArrangementEngine.arrange(tracks: [trackA], scope: .playheadClips, playheadUnit: phU)
    check("Playhead, no signals: no internal cut", songClips(phNo, trackA.id).count == 1)

    // Low confidence: noise with a slow swell — no pulse to anchor a grid.
    var rng = Noise(state: 99)
    var noise = [Float](repeating: 0, count: Int(120 * SR))
    for i in noise.indices { noise[i] = 0.15 * rng.next() * Float(0.7 + 0.3 * sin(0.2 * Double(i) / SR)) }
    let noiseFeatures = SongSignalAnalyzer.extract(samples: noise, sampleRate: SR)
    let noiseTrack = track("Noise", SyntheticSong(samples: noise, bpm: 120, firstDownbeat: 0, sections: []))
    let noiseAnalysis = SongAnalyzer.analyze(track: noiseTrack, signal: noiseFeatures)
    let noiseOut = AutoArrangementEngine.arrange(tracks: [noiseTrack], scope: .selectedClip(noiseTrack.clips[0].id),
                                                 playheadUnit: 0, signals: [noiseTrack.id: noiseFeatures])
    let nc = songClips(noiseOut, noiseTrack.id)
    check("Low confidence (noise): Selected Clip makes no split and no trim",
          !noiseAnalysis.gridIsMeasured && nc.count == 1 && abs(nc[0].length - noiseTrack.clips[0].length) < 0.001
              && nc[0].sourceOffsetSeconds == 0,
          String(format: "beatConfidence %.2f, structure %@, %d clip(s)", noiseFeatures.beatConfidence,
                 noiseFeatures.structure == nil ? "nil" : "present", nc.count))
}

// MARK: - Evidence (printed)

print("\n── DJ quality evidence ──")
if let st = featuresA.structure {
    print(String(format: "A: %.3f BPM, beat %.2f, downbeat %.2f, structure %.2f, stability %.2f",
                 st.bpm, st.beatConfidence, st.downbeatConfidence, st.structureConfidence, st.tempoStability))
    print("   sections:", st.sections.map { "\($0.label.rawValue)@\($0.startBar)+\($0.barCount)" }.joined(separator: " "))
}
print("remix decisions:"); remixPlan.decisions.forEach { print("  • \($0.userFacingSentence)") }
print("mashup:", mashupPlan.sequence.joined(separator: " → "), "·", mashupPlan.transitionsUsed.map(\.rawValue).joined(separator: ", "))
print(failures == 0 ? "\nALL PASSED" : "\nFAILED: \(failures)")
if failures > 0 { exit(1) }
