import Foundation

// Deterministic, copyright-free synthetic fixtures for the render quality
// gate (AutoRenderQualityGateTests.swift). Everything is built from sines,
// shaped SplitMix64 noise bursts ("drums") and harmonic "voice" tones on a
// 120 BPM grid, so Swift and Python (Scripts/render_gate_parity.py) measure
// bit-identical PCM. Each "bad" fixture reproduces a behaviour the old
// pipeline could produce; its "fixed" partner is the same material done
// right.

let gateSR = 44_100.0

struct GateFixture {
    var name: String
    var channels: [[Float]]
    var lead: [Float]? = nil
    var guest: [Float]? = nil
    var introSkip: Double = 5
    var outroSkip: Double = 5
    var edits: [Double] = []
    var handoffs: [Double] = []
    var bar: Double? = nil
    var layers: [AutoRenderMeters.LayerRange] = []
    var lastWord: Double? = nil
    var ending: AutoRenderQualityGate.Ending = .playOut

    var gateInput: AutoRenderQualityGate.Input {
        var input = AutoRenderQualityGate.Input(channels: channels, sampleRate: gateSR)
        input.leadVoice = lead
        input.guestVoice = guest
        input.editSeconds = edits
        input.handoffSeconds = handoffs
        input.barSeconds = bar
        input.layers = layers
        input.lastWordSeconds = lastWord
        input.ending = ending
        input.introSkipSeconds = introSkip
        input.outroSkipSeconds = outroSkip
        return input
    }

    var metaJSON: String {
        func nums(_ a: [Double]) -> String { "[" + a.map { "\($0)" }.joined(separator: ", ") + "]" }
        let layerText = "[" + layers.map { "[\($0.start), \($0.end), \($0.guestInFront)]" }.joined(separator: ", ") + "]"
        return """
        {"intro_skip": \(Int(introSkip)), "outro_skip": \(Int(outroSkip)), "edits": \(nums(edits)), \
        "handoffs": \(nums(handoffs)), "bar": \(bar.map { "\($0)" } ?? "null"), "layers": \(layerText), \
        "last_word": \(lastWord.map { "\($0)" } ?? "null"), "ending": "\(ending == .fade ? "fade" : "play_out")"}
        """
    }
}

// MARK: - Synthesis

enum GateSynth {
    static let beat = 0.5          // 120 BPM
    static let bar = 2.0

    /// Mono band: kick on every beat, continuous bass, snare on 2 & 4,
    /// eighth-note hats, quiet triad pad. Peaks stay well under −3 dBFS and
    /// every onset ramps, so the band alone never trips the click detector.
    static func band(seconds: Double, seed: UInt64, bassHz: Double = 55, gain: Float = 0.5) -> [Float] {
        let n = Int(seconds * gateSR)
        var out = [Float](repeating: 0, count: n)
        var rng = AutoOfflineMixdown.SplitMix64(seed: seed)
        // bass (phase-continuous; up a fifth every other bar) + pad
        var bassPhase = 0.0
        for i in 0..<n {
            let t = Double(i) / gateSR
            let f = Int(t / bar) % 2 == 0 ? bassHz : bassHz * 1.5
            bassPhase += 2 * Double.pi * f / gateSR
            var v = 0.3 * sin(bassPhase)
            for hz in [220.0, 277.18, 329.63] { v += 0.03 * sin(2 * Double.pi * hz * t) }
            out[i] = Float(v)
        }
        var k = 0
        var t0 = 0.0
        while t0 < seconds {
            let start = Int(t0 * gateSR)
            // kick: pitch-swept sine from phase 0
            var ph = 0.0
            for j in 0..<Int(0.3 * gateSR) where start + j < n {
                let t = Double(j) / gateSR
                ph += 2 * Double.pi * (50 + 70 * exp(-t / 0.03)) / gateSR
                out[start + j] += Float(0.6 * exp(-t / 0.09) * sin(ph))
            }
            // snare on beats 2 and 4
            if k % 2 == 1 {
                for j in 0..<Int(0.2 * gateSR) where start + j < n {
                    let t = Double(j) / gateSR
                    let atk = min(1, t / 0.002)
                    out[start + j] += Float(0.15 * atk * exp(-t / 0.06) * (2 * rng.nextUniform() - 1))
                }
            }
            // hats on the eighths
            for half in [0.0, 0.25] {
                let hs = Int((t0 + half) * gateSR)
                for j in 0..<Int(0.08 * gateSR) where hs + j < n {
                    let t = Double(j) / gateSR
                    let atk = min(1, t / 0.001)
                    out[hs + j] += Float(0.04 * atk * exp(-t / 0.015) * (2 * rng.nextUniform() - 1))
                }
            }
            k += 1
            t0 += beat
        }
        return out.map { $0 * gain }
    }

    /// Adds a harmonic "voice" (5 partials, 5 Hz vibrato) singing syllables
    /// (0.2 s on, 0.05 s off, 10 ms raised-cosine edges) over [from, to).
    /// `release` ends the phrase with an 80 ms fade; without it the note
    /// is still sounding at `to` (a voice cut off mid-note).
    static func sing(_ buf: inout [Float], f0: Double, from: Double, to: Double, amp: Double,
                     syllables: Bool = true, release: Bool = true, sustainLast: Double = 0) {
        let i0 = max(0, Int(from * gateSR)), i1 = min(buf.count, Int(to * gateSR))
        guard i1 > i0 else { return }
        let norm = 1.0 / (1 + 1.0 / 2 + 1.0 / 3 + 1.0 / 4 + 1.0 / 5)
        for i in i0..<i1 {
            let t = Double(i) / gateSR
            let u = t - from
            var env = 1.0
            if syllables && t < to - sustainLast {
                let s = u.truncatingRemainder(dividingBy: 0.25)
                if s >= 0.2 { env = 0 }
                else if s < 0.01 { env = 0.5 - 0.5 * cos(Double.pi * s / 0.01) }
                else if s > 0.19 { env = 0.5 - 0.5 * cos(Double.pi * (0.2 - s) / 0.01) }
            } else if u < 0.01 {
                env = 0.5 - 0.5 * cos(Double.pi * u / 0.01)
            }
            if release {
                let r = to - t
                if r < 0.08 { env *= 0.5 - 0.5 * cos(Double.pi * r / 0.08) }
            }
            guard env > 0 else { continue }
            let p = 2 * Double.pi * f0 * t + 0.3 * sin(2 * Double.pi * 5 * t)
            var v = 0.0
            for h in 1...5 { v += sin(Double(h) * p) / Double(h) }
            buf[i] += Float(amp * env * norm * v)
        }
    }

    /// Stereo mix: L = band + voices, R = 0.94·band + voices.
    static func stereo(band: [Float], voices: [[Float]]) -> [[Float]] {
        var l = band, r = band.map { $0 * 0.94 }
        for v in voices {
            for i in 0..<min(v.count, l.count) { l[i] += v[i]; r[i] += v[i] }
        }
        return [l, r]
    }

    static func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * gateSR)) }

    /// cos² fade to zero over [from, to) and silence after.
    static func fadeOut(_ x: inout [Float], from: Double, to: Double) {
        let i0 = Int(from * gateSR), i1 = min(x.count, Int(to * gateSR))
        for i in i0..<x.count {
            let g = i < i1 ? cos(Double.pi / 2 * Double(i - i0) / Double(i1 - i0)) : 0
            x[i] *= Float(g * g)
        }
    }
}

// MARK: - Fixtures

enum GateFixtures {
    typealias S = GateSynth

    /// Baseline: steady band, nothing wrong.
    static func bandSteady() -> GateFixture {
        let b = S.band(seconds: 40, seed: 1)
        return GateFixture(name: "band_steady", channels: S.stereo(band: b, voices: []))
    }

    /// OLD/BAD: the band drops 14 dB in 10 ms at 20 s (an un-matched join).
    static func bandLevelStep() -> GateFixture {
        var b = S.band(seconds: 40, seed: 1)
        let i0 = Int(20 * gateSR), ramp = Int(0.01 * gateSR)
        let low = Float(pow(10, -14.0 / 20))
        for i in i0..<b.count {
            let g = i - i0 < ramp ? 1 + (low - 1) * Float(i - i0) / Float(ramp) : low
            b[i] *= g
        }
        return GateFixture(name: "band_level_step", channels: S.stereo(band: b, voices: []), edits: [20])
    }

    /// OLD/BAD: "crossfade" that fades both songs toward silence with a
    /// 0.8 s hole between them (AGENTS.md: never fade both sides to silence).
    static func crossfadeGap() -> GateFixture {
        var a = S.band(seconds: 40, seed: 2)
        var b = S.band(seconds: 40, seed: 3, bassHz: 65.41)
        let n = a.count
        let i0 = Int(19 * gateSR), i1 = Int(20 * gateSR), j0 = Int(20.8 * gateSR), j1 = Int(21.8 * gateSR)
        for i in 0..<n {
            let ga: Double = i < i0 ? 1 : (i < i1 ? cos(Double.pi / 2 * Double(i - i0) / Double(i1 - i0)) : 0)
            let gb: Double = i < j0 ? 0 : (i < j1 ? sin(Double.pi / 2 * Double(i - j0) / Double(j1 - j0)) : 1)
            a[i] = a[i] * Float(ga) + b[i] * Float(gb)
        }
        b = []
        return GateFixture(name: "crossfade_gap", channels: S.stereo(band: a, voices: []), edits: [20])
    }

    /// FIXED: equal-power crossfade with 2 s of real overlap.
    static func crossfadeEqualPower() -> GateFixture {
        var a = S.band(seconds: 40, seed: 2)
        let b = S.band(seconds: 40, seed: 3, bassHz: 65.41)
        let i0 = Int(19 * gateSR), i1 = Int(21 * gateSR)
        for i in 0..<a.count {
            let x = i < i0 ? 0 : (i < i1 ? Double(i - i0) / Double(i1 - i0) : 1)
            a[i] = a[i] * Float(cos(Double.pi / 2 * x)) + b[i] * Float(sin(Double.pi / 2 * x))
        }
        return GateFixture(name: "crossfade_equal_power", channels: S.stereo(band: a, voices: []), edits: [20])
    }

    /// A bass-heavy loop that jumps half a 55 Hz period at a seam placed on
    /// a bass peak (the worst case for a hard cut).
    static func loopSeam(microfadeSeconds: Double?) -> GateFixture {
        // Band plus a loud 55 Hz loop bass whose phase is known exactly.
        var content = S.band(seconds: 31, seed: 4)
        for i in 0..<content.count {
            content[i] += Float(0.4 * sin(2 * Double.pi * 55 * Double(i) / gateSR))
        }
        let n = Int(30 * gateSR)
        let seam = 15 + 0.25 / 55            // loop bass at its crest
        let ts = Int(seam * gateSR)
        let jump = Int((gateSR / 110).rounded())   // half a 55 Hz cycle
        var out = [Float](repeating: 0, count: n)
        let fade = microfadeSeconds.map { Int($0 * gateSR) } ?? 0
        for i in 0..<n {
            if i < ts { out[i] = content[i]; continue }
            let incoming = content[i + jump]
            if i - ts < fade {
                // Equal-power microfade: the outgoing loop keeps playing
                // under the incoming one for `fade` samples.
                let x = Double(i - ts) / Double(fade)
                out[i] = content[i] * Float(cos(Double.pi / 2 * x)) + incoming * Float(sin(Double.pi / 2 * x))
            } else {
                out[i] = incoming
            }
        }
        return GateFixture(name: microfadeSeconds == nil ? "seam_hard" : "seam_microfade",
                           channels: S.stereo(band: out, voices: []), edits: [seam])
    }

    static let leadHz = 220.0, guestHz = 330.0

    /// OLD/BAD: both voices sing the same 30 s at the same level.
    /// Voice fixtures end cleanly: the last phrase stops on the beat at
    /// 35 s and the band rings out over 1.5 s.
    static let voiceLen = 36.5
    static func voiceBand(seed: UInt64) -> [Float] {
        var b = S.band(seconds: voiceLen, seed: seed)
        S.fadeOut(&b, from: 35, to: voiceLen)
        return b
    }

    static func voicesEqual(guestDB: Double = 0, name: String = "voices_equal") -> GateFixture {
        let b = voiceBand(seed: 5)
        var lead = S.silence(voiceLen), guest = S.silence(voiceLen)
        S.sing(&lead, f0: leadHz, from: 5, to: 35, amp: 0.15)
        S.sing(&guest, f0: guestHz, from: 5, to: 35, amp: 0.15 * pow(10, guestDB / 20))
        return GateFixture(name: name, channels: S.stereo(band: b, voices: [lead, guest]),
                           lead: lead, guest: guest, bar: S.bar,
                           layers: [AutoRenderMeters.LayerRange(start: 5, end: 35)])
    }

    /// FIXED: the guest layers 8 dB under the lead.
    static func voicesLayered() -> GateFixture { voicesEqual(guestDB: -8, name: "voices_layered") }

    /// OLD/BAD: the front voice ping-pongs every 1.5 s.
    static func voicesPingPong() -> GateFixture {
        let b = voiceBand(seed: 6)
        var lead = S.silence(voiceLen), guest = S.silence(voiceLen)
        var t = 5.0, k = 0
        var handoffs: [Double] = []
        while t < 35 {
            let end = min(t + 1.4, 35)
            if k % 2 == 0 { S.sing(&lead, f0: leadHz, from: t, to: end, amp: 0.15) }
            else { S.sing(&guest, f0: guestHz, from: t, to: end, amp: 0.15) }
            if k > 0 { handoffs.append(t) }
            t += 1.5; k += 1
        }
        return GateFixture(name: "voices_pingpong", channels: S.stereo(band: b, voices: [lead, guest]),
                           lead: lead, guest: guest, handoffs: handoffs, bar: S.bar)
    }

    /// FIXED: one clean handoff between whole phrases at 20 s.
    static func voicesHandoff() -> GateFixture {
        let b = voiceBand(seed: 6)
        var lead = S.silence(voiceLen), guest = S.silence(voiceLen)
        S.sing(&lead, f0: leadHz, from: 5, to: 19.8, amp: 0.15)
        S.sing(&guest, f0: guestHz, from: 20.2, to: 35, amp: 0.15)
        return GateFixture(name: "voices_handoff", channels: S.stereo(band: b, voices: [lead, guest]),
                           lead: lead, guest: guest, edits: [20], handoffs: [20], bar: S.bar)
    }

    /// OLD/BAD (round-9 "Cut x Stupid" bug): the track stops while the lead
    /// is still holding a note.
    static func endingCutOff() -> GateFixture {
        let b = S.band(seconds: 30, seed: 7)
        var lead = S.silence(30)
        S.sing(&lead, f0: leadHz, from: 6, to: 30, amp: 0.15, release: false, sustainLast: 1.0)
        return GateFixture(name: "ending_cutoff", channels: S.stereo(band: b, voices: [lead]), lead: lead)
    }

    /// FIXED: the last line finishes (80 ms release) and the band rings out
    /// over 1.5 s.
    static func endingRings() -> GateFixture {
        var b = S.band(seconds: 28.5, seed: 7)
        var lead = S.silence(28.5)
        S.sing(&lead, f0: leadHz, from: 6, to: 27, amp: 0.15, sustainLast: 1.0)
        S.fadeOut(&b, from: 27, to: 28.5)
        return GateFixture(name: "ending_rings", channels: S.stereo(band: b, voices: [lead]), lead: lead)
    }

    /// OLD/BAD: an added outro — the band keeps going 8 s past the last word.
    static func endingLate() -> GateFixture {
        let b = S.band(seconds: 30, seed: 8)
        var lead = S.silence(30)
        S.sing(&lead, f0: leadHz, from: 6, to: 22, amp: 0.15, sustainLast: 1.0)
        return GateFixture(name: "ending_late", channels: S.stereo(band: b, voices: [lead]), lead: lead)
    }

    /// OLD/BAD: dip-and-swell — after the last word the band ducks, then
    /// swells back 5 dB louder (a fake ending).
    static func endingReswell() -> GateFixture {
        var b = S.band(seconds: 27.9, seed: 9)
        var lead = S.silence(27.9)
        S.sing(&lead, f0: leadHz, from: 6, to: 26, amp: 0.15, sustainLast: 1.0)
        let dip = pow(10, -24.0 / 20), swell = pow(10, 5.0 / 20)
        for i in Int(26 * gateSR)..<b.count {
            let t = Double(i) / gateSR
            let g: Double
            if t < 26.8 { g = 1 + (dip - 1) * (t - 26) / 0.8 }
            else if t < 27.2 { g = dip + (swell - dip) * (t - 26.8) / 0.4 }
            else { g = swell }
            b[i] *= Float(g)
        }
        return GateFixture(name: "ending_reswell", channels: S.stereo(band: b, voices: [lead]), lead: lead)
    }

    /// 997 Hz sine at `amp`, hard-clipped at full scale.
    static func sine(name: String, amp: Double, hz: Double = 997, phase: Double = 0) -> GateFixture {
        let n = Int(10 * gateSR)
        let x = (0..<n).map { i -> Float in
            Float(max(-1, min(1, amp * sin(2 * Double.pi * hz * Double(i) / gateSR + phase))))
        }
        return GateFixture(name: name, channels: [x, x], introSkip: 1, outroSkip: 1)
    }

    /// OLD/BAD: overdriven into PCM clipping.
    static func clipped() -> GateFixture { sine(name: "clipped", amp: 1.3) }
    /// OLD/BAD: sample peaks look safe (−3.5 dBFS) but the waveform between
    /// samples reaches −0.45 dBTP (fs/4 sine at 45°).
    static func intersampleOver() -> GateFixture {
        sine(name: "isp_over", amp: 0.95, hz: gateSR / 4, phase: Double.pi / 4)
    }
    /// FIXED: gain-staged below −1 dBTP.
    static func gainStaged() -> GateFixture { sine(name: "gain_staged", amp: 0.85) }

    /// Everything done right, default 20/15 s skips: band throughout,
    /// lead → guest handoff at 36 s, lead layered 9 dB under the guest
    /// 48–60 s, back to the lead at 60 s, last line rings out.
    static func fullMix() -> GateFixture {
        let len = 75.5
        var b = S.band(seconds: len, seed: 10)
        var lead = S.silence(len), guest = S.silence(len)
        for (a, z) in [(4.0, 12.0), (12.5, 20.0), (20.5, 28.0), (28.5, 35.8)] {
            S.sing(&lead, f0: leadHz, from: a, to: z, amp: 0.15)
        }
        for (a, z) in [(36.2, 44.0), (44.5, 52.0), (52.5, 59.8)] {
            S.sing(&guest, f0: guestHz, from: a, to: z, amp: 0.15)
        }
        S.sing(&lead, f0: leadHz * 1.5, from: 48, to: 59.8, amp: 0.15 * pow(10, -9.0 / 20))
        for (a, z) in [(60.2, 68.0), (68.5, 74.0)] {
            S.sing(&lead, f0: leadHz, from: a, to: z, amp: 0.15, sustainLast: z == 74.0 ? 1 : 0)
        }
        S.fadeOut(&b, from: 74.0, to: len)
        return GateFixture(name: "full_mix", channels: S.stereo(band: b, voices: [lead, guest]),
                           lead: lead, guest: guest, introSkip: 20, outroSkip: 15,
                           edits: [36, 60], handoffs: [36, 60], bar: S.bar,
                           layers: [AutoRenderMeters.LayerRange(start: 48, end: 60, guestInFront: true)])
    }

    static func all() -> [GateFixture] {
        [bandSteady(), bandLevelStep(), crossfadeGap(), crossfadeEqualPower(),
         loopSeam(microfadeSeconds: nil), loopSeam(microfadeSeconds: 0.005),
         voicesEqual(), voicesLayered(), voicesPingPong(), voicesHandoff(),
         endingCutOff(), endingRings(), endingLate(), endingReswell(),
         clipped(), intersampleOver(), gainStaged(), fullMix()]
    }
}

// MARK: - WAV writer (32-bit float, for the Python oracle)

enum GateWAV {
    static func write(channels: [[Float]], sampleRate: Double, to url: URL) throws {
        let ch = channels.count, n = channels.map(\.count).min() ?? 0
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(n * ch * 4)
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(3); u16(UInt16(ch))
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate) * UInt32(ch * 4)); u16(UInt16(ch * 4)); u16(32)
        data.append(contentsOf: Array("data".utf8)); u32(bytes)
        var interleaved = [Float](repeating: 0, count: n * ch)
        for i in 0..<n { for c in 0..<ch { interleaved[i * ch + c] = channels[c][i] } }
        interleaved.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
    }

    static func write(_ f: GateFixture, into dir: URL) throws {
        try write(channels: f.channels, sampleRate: gateSR, to: dir.appendingPathComponent("\(f.name).wav"))
        if let l = f.lead { try write(channels: [l], sampleRate: gateSR, to: dir.appendingPathComponent("\(f.name).lead.wav")) }
        if let g = f.guest { try write(channels: [g], sampleRate: gateSR, to: dir.appendingPathComponent("\(f.name).guest.wav")) }
        try f.metaJSON.write(to: dir.appendingPathComponent("\(f.name).json"), atomically: true, encoding: .utf8)
    }
}
