import AVFoundation
import Accelerate
import CryptoKit
import Foundation
import Metal
import MetalPerformanceShadersGraph

// MARK: - Stem separator tests
//
// Numeric tests of Mixr/Models/StemSeparator*.swift on rendered PCM. The
// references come from Scripts/stem_separation_reference.py: TensorFlow for
// single layers and the networks, Spleeter's own Separator.separate() for the
// end-to-end stems. Run through Scripts/run_stem_tests.sh.
//
//   stem_tests <repo>                                  every committed test
//   stem_tests <repo> emit-clip <out.wav>              the synthetic clip the fixtures are built from
//   stem_tests <repo> separate <audio> <out dir> [pcm16|float32]
//   stem_tests <repo> compare <stems dir> <reference stems dir>
//   stem_tests <repo> decode <audio> <reference.wav>
//   stem_tests <repo> memory
//
// The last four are local measurements (three of them on audio that is not
// in the repository); they assert nothing. `separate` and `memory` use the
// executor named by the environment variable STEM_EXECUTOR (auto, gpu, cpu;
// default auto).
//
// Both executors are tested: Metal Performance Shaders Graph on the GPU and
// Accelerate on the CPU. Built for the iOS Simulator, where the graph
// framework cannot run, the GPU checks are left out and the CPU executor
// carries every test.

// MARK: Tolerances (enforced; the values seen are printed beside each check)

enum Tolerance {
    /// Forward FFT against a direct DFT: largest bin error over the largest bin.
    static let transformRelativeError = 2e-6
    /// Four overlapping squared windows must sum to 3/2 this closely.
    static let windowSum = 1e-6
    /// STFT → inverse STFT of a full-band signal, transform only (dB).
    static let transformRoundTripDB = 120.0
    /// Streaming pipeline against the whole-signal double-precision reference (dB).
    static let streamingDB = 120.0
    /// Pipeline with an all-pass network against its band-limited input (dB).
    static let pipelineRoundTripDB = 120.0
    /// Single layers against Keras: integers in, so the results are exact.
    static let layerAbsoluteError: Float = 1e-4
    /// Folded batch norm and ELU against Keras, relative to the largest output.
    static let foldRelativeError: Float = 2e-6
    static let eluAbsoluteError: Float = 2e-7
    /// A wrong padding must miss Keras by at least this much.
    static let wrongPaddingError: Float = 1.0
    /// Swift STFT magnitudes against numpy's for the same clip (dB).
    static let magnitudeDB = 120.0
    /// Swift networks against TensorFlow with the same weight files (dB).
    static let networkDB = 100.0
    /// The CPU executor's output against the GPU executor's, networks and stems (dB).
    static let executorAgreementDB = 100.0
    /// Swift stems against Spleeter's Separator (float32 checkpoint weights), dB.
    static let endToEndDB = 60.0
    /// The same figure may differ from Python-with-the-app's-weights by this (dB).
    static let endToEndAgreementDB = 3.0
    /// Loudest 1024-sample stretch of (Swift − Separator), dBFS.
    static let worstWindowDBFS = -66.0
    /// Sum of the four stems against the input without bins ≥ 1536 (dB).
    static let sumDB = 120.0
    /// Sum of the four stems against the raw input: must agree with Separator's (dB).
    static let sumAgreementDB = 0.1
    /// A 16-bit stem file against the float stem, in 16-bit steps.
    static let pcm16Steps = 0.6
    /// Memory that may accumulate over many segments or network runs (MB = 10⁶ bytes).
    static let memoryGrowthMB = 32.0
}

// MARK: Reporting

struct TestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

var passed = 0
var failed = 0

func section(_ title: String) {
    print("\n== \(title)")
}

func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    if ok { passed += 1 } else { failed += 1 }
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
}

func note(_ text: String) {
    print("      \(text)")
}

func fmt(_ value: Double, _ digits: Int = 1) -> String {
    value.isFinite ? String(format: "%.\(digits)f", value) : (value > 0 ? "inf" : "-inf")
}

func sci(_ value: Double) -> String {
    String(format: "%.2e", value)
}

// MARK: Small helpers

struct Stereo {
    var left: [Float]
    var right: [Float]
    var count: Int { left.count }
    subscript(channel: Int) -> [Float] { channel == 0 ? left : right }

    func prefix(_ count: Int) -> Stereo {
        Stereo(left: Array(left[0..<count]), right: Array(right[0..<count]))
    }
}

/// Accumulates 10·log10(Σ reference² / Σ (reference − estimate)²).
struct Difference {
    var signal = 0.0
    var noise = 0.0
    var largest = 0.0
    var count = 0

    mutating func add(_ reference: Double, _ estimate: Double) {
        let d = reference - estimate
        signal += reference * reference
        noise += d * d
        largest = max(largest, abs(d))
        count += 1
    }

    var decibels: Double {
        if noise == 0 { return .infinity }
        if signal == 0 { return -.infinity }
        return 10 * log10(signal / noise)
    }

    /// RMS of the reference in dB relative to full scale.
    var referenceDBFS: Double {
        count > 0 && signal > 0 ? 10 * log10(signal / Double(count)) : -.infinity
    }
}

func difference(_ reference: Stereo, _ estimate: Stereo, range: Range<Int>? = nil) -> Difference {
    var d = Difference()
    let r = range ?? 0..<min(reference.count, estimate.count)
    for channel in 0..<2 {
        let a = reference[channel], b = estimate[channel]
        for i in r { d.add(Double(a[i]), Double(b[i])) }
    }
    return d
}

func difference(_ reference: [[Double]], _ estimate: Stereo) -> Difference {
    var d = Difference()
    for channel in 0..<2 {
        let a = reference[channel], b = estimate[channel]
        for i in 0..<min(a.count, b.count) { d.add(a[i], Double(b[i])) }
    }
    return d
}

/// Loudest `window`-sample stretch of (reference − estimate), in dBFS, and where it starts.
func worstWindow(_ reference: Stereo, _ estimate: Stereo, window: Int = 1024) -> (dbfs: Double, sample: Int) {
    var worst = 0.0
    var where_ = 0
    let count = min(reference.count, estimate.count)
    var start = 0
    while start < count {
        let end = min(count, start + window)
        var sum = 0.0
        for channel in 0..<2 {
            let a = reference[channel], b = estimate[channel]
            for i in start..<end {
                let d = Double(a[i]) - Double(b[i])
                sum += d * d
            }
        }
        let mean = sum / Double(2 * (end - start))
        if mean > worst {
            worst = mean
            where_ = start
        }
        start = end
    }
    return (worst > 0 ? 10 * log10(worst) : -.infinity, where_)
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func int16Data(_ samples: [Int16]) -> Data {
    samples.withUnsafeBufferPointer { Data(buffer: $0) } // little-endian hosts only (all Apple hardware)
}

func fileSize(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? -1
}

/// Bytes of memory the system charges to this process (what iOS limits).
func footprintBytes() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
    var current: Value { withValue { $0 } }
}

/// Runs an async operation to completion from this synchronous harness.
func waitFor<T>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = Locked<Result<T, Error>?>(nil)
    Task.detached {
        let result: Result<T, Error>
        do { result = .success(try await operation()) } catch { result = .failure(error) }
        box.withValue { $0 = result }
        semaphore.signal()
    }
    semaphore.wait()
    return try box.current!.get()
}

/// Deterministic noise in −1 ..< 1.
struct Noise {
    var state: UInt32
    mutating func next() -> Float {
        state = state &* 1_664_525 &+ 1_013_904_223
        return Float(Int32(bitPattern: state) >> 8) / Float(1 << 23)
    }
}

// MARK: Audio files (independent of the code under test)

/// Decodes any file AVFoundation reads to float samples at the file's own rate.
func readAudio(_ url: URL) throws -> (audio: Stereo, sampleRate: Double, channels: Int) {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else {
        throw TestError("cannot allocate a buffer for \(url.lastPathComponent)")
    }
    var left: [Float] = [], right: [Float] = []
    left.reserveCapacity(Int(file.length))
    right.reserveCapacity(Int(file.length))
    while file.framePosition < file.length {
        try file.read(into: buffer, frameCount: 65_536)
        let count = Int(buffer.frameLength)
        if count == 0 { break }
        guard let channels = buffer.floatChannelData else { throw TestError("no float samples") }
        left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: count))
        right.append(contentsOf: UnsafeBufferPointer(start: channels[format.channelCount > 1 ? 1 : 0], count: count))
    }
    return (Stereo(left: left, right: right), format.sampleRate, Int(format.channelCount))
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
    data.append(int16Data(interleaved))
    try data.write(to: url)
}

struct WAVInfo {
    var formatTag = 0, channels = 0, sampleRate = 0, bitsPerSample = 0
    var dataBytes = 0, dataOffset = 0, riffBytes = 0, fileBytes = 0
    var factFrames: Int?
}

func parseWAV(_ url: URL) throws -> (info: WAVInfo, data: Data) {
    let data = try Data(contentsOf: url)
    func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
    func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
    func tag(_ o: Int) -> String { String(bytes: data[o..<o + 4], encoding: .ascii) ?? "" }
    guard data.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else {
        throw TestError("\(url.lastPathComponent) is not a WAV file")
    }
    var info = WAVInfo()
    info.fileBytes = data.count
    info.riffBytes = u32(4)
    var offset = 12
    while offset + 8 <= data.count {
        let name = tag(offset), size = u32(offset + 4), body = offset + 8
        switch name {
        case "fmt ":
            info.formatTag = u16(body)
            info.channels = u16(body + 2)
            info.sampleRate = u32(body + 4)
            info.bitsPerSample = u16(body + 14)
        case "fact":
            info.factFrames = u32(body)
        case "data":
            info.dataBytes = size
            info.dataOffset = body
        default:
            break
        }
        offset = body + size + (size & 1)
    }
    return (info, data)
}

// MARK: The synthetic clip
//
// 12.5 s of "music" made with integer arithmetic only, so every machine
// produces the same samples: a bass line, a chord that differs between the
// channels, a five-harmonic lead gliding between 400 and 800 Hz, a kick,
// noise bursts and a click train, with two seconds of digital silence in the
// middle. 12.5 s is two network segments, so the clip crosses the place
// where the streaming pipeline hands one segment's tail to the next
// (sample 520,192).

enum SyntheticClip {
    static let sampleRate = 44_100
    static let sampleCount = 551_250
    static let silence = 220_500..<308_700

    private static func increment(milliHertz: Int64) -> UInt32 {
        UInt32(truncatingIfNeeded: (UInt64(milliHertz) << 32) / 44_100_000)
    }

    /// A sine-like wave from a parabola, −32768 … 32768.
    private static func wave(_ phase: UInt32) -> Int64 {
        let position = Int64(phase >> 16)
        let half = position & 0x7FFF
        let value = (half * (32_768 - half)) >> 13
        return position < 32_768 ? value : -value
    }

    static func interleaved() -> [Int16] {
        var out = [Int16](repeating: 0, count: sampleCount * 2)
        let bassNotes: [Int64] = [82_410, 98_000, 110_000, 123_470]
        let chordIncrements = [220_000, 277_180, 329_630].map { increment(milliHertz: $0) }
        var bassPhase: UInt32 = 0
        var chordPhases: [UInt32] = [0, 0, 0]
        var leadPhase: UInt32 = 0
        var kickPhase: UInt32 = 0
        var kickEnvelope: Int64 = 0
        var burstEnvelope: Int64 = 0
        var noiseLeft: UInt32 = 0x1234_5678
        var noiseRight: UInt32 = 0x9E37_79B9

        for i in 0..<sampleCount {
            let bass = (wave(bassPhase) * 4915) >> 15
            bassPhase &+= increment(milliHertz: bassNotes[(i / 44_100) % 4])

            let chordLeft = ((wave(chordPhases[0]) + wave(chordPhases[2])) * 1638) >> 15
            let chordRight = ((wave(chordPhases[1]) + wave(chordPhases[2])) * 1638) >> 15
            for voice in 0..<3 { chordPhases[voice] &+= chordIncrements[voice] }

            var lead: Int64 = 0
            for harmonic in 1...5 {
                lead += (wave(leadPhase &* UInt32(harmonic)) * (2621 / Int64(harmonic))) >> 15
            }
            let glide = Int64(i % 132_300)
            let rise = glide < 66_150 ? glide : 132_300 - glide
            leadPhase &+= increment(milliHertz: 400_000 + (400_000 * rise) / 66_150)

            if i % 22_050 == 0 {
                kickEnvelope = 65_536
                kickPhase = 0
            }
            var kick: Int64 = 0
            if kickEnvelope > 0 {
                kick = (((wave(kickPhase) * 6553) >> 15) * kickEnvelope) >> 16
                kickPhase &+= increment(milliHertz: 50_000 + ((100_000 * kickEnvelope) >> 16))
                kickEnvelope -= (kickEnvelope >> 11) + 1
            }

            if i % 22_050 == 5512 { burstEnvelope = 65_536 }
            var burstLeft: Int64 = 0, burstRight: Int64 = 0
            if burstEnvelope > 0 {
                noiseLeft = noiseLeft &* 1_664_525 &+ 1_013_904_223
                noiseRight = noiseRight &* 1_664_525 &+ 1_013_904_223
                let l = Int64(Int32(bitPattern: noiseLeft) >> 16)
                let r = Int64(Int32(bitPattern: noiseRight) >> 16)
                burstLeft = (((l * 6816) >> 15) * burstEnvelope) >> 16
                burstRight = (((r * 6816) >> 15) * burstEnvelope) >> 16
                burstEnvelope -= (burstEnvelope >> 9) + 1
            }

            var clickLeft: Int64 = 0, clickRight: Int64 = 0
            if i % 11_025 == 0 {
                let beat = i / 11_025
                if beat % 3 != 1 { clickLeft = 9830 }
                if beat % 3 != 2 { clickRight = 9830 }
            }

            guard !silence.contains(i) else { continue }
            let left = bass + chordLeft + lead + kick + burstLeft + clickLeft
            let right = bass + chordRight + lead + kick + burstRight + clickRight
            precondition(abs(left) <= 32_767 && abs(right) <= 32_767, "the synthetic clip must not clip")
            out[2 * i] = Int16(left)
            out[2 * i + 1] = Int16(right)
        }
        return out
    }

    static func stereo(_ interleaved: [Int16]) -> Stereo {
        let count = interleaved.count / 2
        var left = [Float](repeating: 0, count: count), right = left
        for i in 0..<count {
            left[i] = Float(interleaved[2 * i]) / 32_768
            right[i] = Float(interleaved[2 * i + 1]) / 32_768
        }
        return Stereo(left: left, right: right)
    }
}

// MARK: Whole-signal reference in double precision
//
// Spleeter's framing, window, gain and cropping written the plain way: the
// whole signal at once, no segments, no carried state, in Double. The
// streaming pipeline has to agree with it.

final class WholeSignalReference {
    private let setup: FFTSetupD
    let window: [Double]

    init() {
        setup = vDSP_create_fftsetupD(12, FFTRadix(kFFTRadix2))!
        // The float32 window the reference uses, held exactly.
        window = (0..<4096).map { Double(Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double($0) / 4096.0))) }
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    /// True spectrum of one windowed frame: bins 0 … 2048.
    func spectrum(of frame: [Double]) -> (real: [Double], imaginary: [Double]) {
        var re = [Double](repeating: 0, count: 2048), im = re
        forward(frame, &re, &im)
        var real = [Double](repeating: 0, count: 2049), imaginary = real
        for k in 0..<2048 {
            real[k] = re[k] * 0.5
            imaginary[k] = k == 0 ? 0 : im[k] * 0.5
        }
        real[2048] = im[0] * 0.5
        return (real, imaginary)
    }

    private func forward(_ frame: [Double], _ re: inout [Double], _ im: inout [Double]) {
        frame.withUnsafeBufferPointer { source in
            re.withUnsafeMutableBufferPointer { r in
                im.withUnsafeMutableBufferPointer { i in
                    var split = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    source.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: 2048) {
                        vDSP_ctozD($0, 2, &split, 1, 2048)
                    }
                    vDSP_fft_zripD(setup, &split, 1, 12, FFTDirection(kFFTDirection_Forward))
                }
            }
        }
    }

    /// `[stem][channel][sample]`. `mask(stem, frame within its segment, bin,
    /// channel, |X|²)` scales bins below `limit`; the bins above are zero.
    func stems(
        _ input: Stereo, stemCount: Int, limit: Int = StemSeparatorModel.frequencyBins,
        mask: (Int, Int, Int, Int, Double) -> Double
    ) -> [[[Double]]] {
        let n = input.count
        let frames = (n + 4096 + 1023) / 1024
        let padded = (frames - 1) * 1024 + 4096
        var out = [[[Double]]](
            repeating: [[Double]](repeating: [Double](repeating: 0, count: padded), count: 2), count: stemCount)
        var frame = [Double](repeating: 0, count: 4096), time = frame
        var re = [Double](repeating: 0, count: 2048), im = re, maskedRe = re, maskedIm = re
        // vDSP's packed real transform is twice the true one going forward
        // and N times the signal coming back.
        let scale = StemSeparatorModel.windowCompensation / (2.0 * 4096.0)

        for channel in 0..<2 {
            let samples = input[channel]
            for f in 0..<frames {
                for i in 0..<4096 {
                    let position = f * 1024 + i - 4096
                    frame[i] = position >= 0 && position < n ? Double(samples[position]) * window[i] : 0
                }
                forward(frame, &re, &im)
                let local = f % StemSeparatorModel.segmentFrames
                for stem in 0..<stemCount {
                    for k in 0..<2048 {
                        if k < limit {
                            let a = re[k] * 0.5, b = k == 0 ? 0 : im[k] * 0.5
                            let gain = mask(stem, local, k, channel, a * a + b * b)
                            maskedRe[k] = re[k] * gain
                            maskedIm[k] = k == 0 ? 0 : im[k] * gain
                        } else {
                            maskedRe[k] = 0
                            maskedIm[k] = 0
                        }
                    }
                    if limit > 2048 {
                        let nyquist = im[0] * 0.5
                        maskedIm[0] = im[0] * mask(stem, local, 2048, channel, nyquist * nyquist)
                    }
                    maskedRe.withUnsafeMutableBufferPointer { r in
                        maskedIm.withUnsafeMutableBufferPointer { i in
                            var split = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                            vDSP_fft_zripD(setup, &split, 1, 12, FFTDirection(kFFTDirection_Inverse))
                            time.withUnsafeMutableBufferPointer { t in
                                t.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: 2048) {
                                    vDSP_ztocD(&split, 1, $0, 2, 2048)
                                }
                            }
                        }
                    }
                    out[stem][channel].withUnsafeMutableBufferPointer { o in
                        for i in 0..<4096 { o[f * 1024 + i] += time[i] * window[i] * scale }
                    }
                }
            }
        }
        return out.map { $0.map { Array($0[4096..<4096 + n]) } }
    }
}

/// X[k] = Σ x[n]·e^(−2πikn/N), summed term by term.
func directDFT(_ x: [Double]) -> (real: [Double], imaginary: [Double]) {
    let n = x.count
    let cosines = (0..<n).map { cos(2 * Double.pi * Double($0) / Double(n)) }
    let sines = (0..<n).map { sin(2 * Double.pi * Double($0) / Double(n)) }
    var real = [Double](repeating: 0, count: n / 2 + 1), imaginary = real
    for k in 0...n / 2 {
        var re = 0.0, im = 0.0
        for i in 0..<n {
            let index = (k * i) % n
            re += x[i] * cosines[index]
            im -= x[i] * sines[index]
        }
        real[k] = re
        imaginary[k] = im
    }
    return (real, imaginary)
}

// MARK: Stand-in networks

/// Estimates that are the input magnitudes times a fixed pattern, so the
/// pipeline's framing, masks and overlap-add can be checked exactly.
final class PatternNetwork: StemSeparatorNetwork {
    let gain: (Int, Int, Int, Int) -> Float
    var summary: String { "test pattern" }

    init(gain: @escaping (Int, Int, Int, Int) -> Float) { self.gain = gain }

    func estimate(
        magnitudes: UnsafeBufferPointer<Float>, frames: Int, bins: Int,
        into outputs: [UnsafeMutableBufferPointer<Float>], stemFinished: (Int) throws -> Void
    ) throws {
        for stem in 0..<outputs.count {
            let out = outputs[stem]
            for f in 0..<frames {
                for b in 0..<bins {
                    let index = (f * bins + b) * 2
                    out[index] = magnitudes[index] * gain(stem, f, b, 0)
                    out[index + 1] = magnitudes[index + 1] * gain(stem, f, b, 1)
                }
            }
            try stemFinished(stem)
        }
    }
}

/// Uneven gains per stem, frame, bin and channel; all four are zero on some
/// cells, which is where the masks fall back to a quarter each.
func patternGain(_ stem: Int, _ frame: Int, _ bin: Int, _ channel: Int) -> Float {
    if (frame + bin) % 17 == 0 { return 0 }
    return Float((frame * 3 + bin * 5 + channel * 7 + stem * 11) % 13) / 8
}

func patternMask(_ stem: Int, _ frame: Int, _ bin: Int, _ channel: Int, _ power: Double) -> Double {
    let epsilon = Double(StemSeparatorModel.maskEpsilon)
    let share = Double(Float(Double(StemSeparatorModel.maskEpsilon) / 4))
    var total = 0.0, own = 0.0
    for k in 0..<4 {
        let g = Double(patternGain(k, frame, bin, channel))
        total += g * g * power
        if k == stem { own = g * g * power }
    }
    return (own + share) / (total + epsilon)
}

func runPipeline(
    _ pipeline: StemSeparationPipeline, _ input: Stereo,
    expected: Int? = nil, progress: ((Double) -> Void)? = nil
) throws -> (stems: [Stereo], statistics: StemSeparationPipeline.Statistics) {
    var position = 0
    var stems = (0..<4).map { _ in Stereo(left: [], right: []) }
    let statistics = try pipeline.run(
        source: { left, right, capacity in
            let count = min(capacity, input.count - position)
            if count > 0 {
                input.left.withUnsafeBufferPointer { left.update(from: $0.baseAddress! + position, count: count) }
                input.right.withUnsafeBufferPointer { right.update(from: $0.baseAddress! + position, count: count) }
            }
            position += count
            return count
        },
        sink: { stem, left, right, count in
            stems[stem].left.append(contentsOf: UnsafeBufferPointer(start: left, count: count))
            stems[stem].right.append(contentsOf: UnsafeBufferPointer(start: right, count: count))
        },
        expectedSampleCount: expected,
        progress: progress)
    return (stems, statistics)
}

// MARK: Fixtures

struct FixtureArray: Decodable {
    let shape: [Int]
    let values: [Float]
    var tensor: StemSeparatorWeights.Tensor { StemSeparatorWeights.Tensor(shape: shape, values: values) }
}

struct LayerCases: Decodable {
    struct Case: Decodable {
        let name: String
        let operation: String
        let input: FixtureArray
        let output: FixtureArray
        let kernel: FixtureArray?
        let bias: FixtureArray?
        let gamma: FixtureArray?
        let beta: FixtureArray?
        let mean: FixtureArray?
        let variance: FixtureArray?
        let epsilon: Double?
    }
    let source: String
    let cases: [Case]
}

struct NetworkParity: Decodable {
    struct Entry: Decodable {
        let name: String
        let offset: Int
        let count: Int
    }
    let file: String
    let frames: Int
    let bins: Int
    let channels: Int
    let firstFrame: Int
    let arrays: [Entry]
    let float32CheckpointVsShippedWeightsDB: [String: Double]
}

struct EndToEnd: Decodable {
    struct Stem: Decodable {
        let file: String
        let storedSHA256: String
        let scale: Double
        let peak: Double
        let rmsDB: Double
        let storageSignalToDifferenceDB: Double
    }
    struct Python: Decodable {
        let standaloneVsSeparatorDB: [String: Double]
        let foldedVsUnfoldedDB: [String: Double]
        let shippedWeightsVsSeparatorDB: [String: Double]
        let separatorSumVsInputDB: Double
    }
    let reference: String
    let sampleRate: Int
    let samples: Int
    let inputSHA256: String
    let stems: [String: Stem]
    let python: Python
}

struct Context {
    let root: URL
    let scratch: URL
    var weightsDirectory: URL { root.appendingPathComponent("Mixr/Resources/StemSeparation") }
    var fixtures: URL { root.appendingPathComponent("DevTests/Fixtures/StemSeparator") }

    func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        let url = fixtures.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else {
            throw TestError("missing fixture \(url.path): run Scripts/run_stem_tests.sh --fixtures")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func options(_ format: StemSeparator.SampleFormat) -> StemSeparator.Options {
        StemSeparator.Options(sampleFormat: format, weightsDirectory: weightsDirectory)
    }
}

// MARK: Executors

/// Whether this build can run Metal Performance Shaders Graph at all.
#if targetEnvironment(simulator)
let graphAvailable = false
#else
let graphAvailable = true
#endif

func environmentExecutor() throws -> StemSeparator.Executor {
    guard let name = ProcessInfo.processInfo.environment["STEM_EXECUTOR"], !name.isEmpty else { return .automatic }
    switch name {
    case "auto", "automatic": return .automatic
    case "gpu": return .gpu
    case "cpu": return .cpu
    default: throw TestError("STEM_EXECUTOR must be auto, gpu or cpu, not \(name)")
    }
}

/// One way of computing the network's layers, for the tests against Keras.
struct LayerImplementation {
    typealias Tensor = StemSeparatorWeights.Tensor
    let name: String
    /// `mirrored` asks for the wrong padding (2 before, 1 after).
    let stridedConvolution: (_ input: Tensor, _ kernel: Tensor, _ bias: [Float], _ mirrored: Bool) -> Tensor
    let stridedTransposedConvolution: (_ input: Tensor, _ kernel: Tensor, _ bias: [Float], _ mirrored: Bool) -> Tensor
    let dilatedConvolution: (_ input: Tensor, _ kernel: Tensor, _ bias: [Float]) -> Tensor
    let affine: (_ input: Tensor, _ scale: [Float], _ offset: [Float]) -> Tensor
    let elu: (_ input: Tensor) -> Tensor

    static let cpu = LayerImplementation(
        name: "CPU",
        stridedConvolution: { input, kernel, bias, mirrored in
            StemSeparatorCPULayers.stridedConvolution(input, kernel: kernel, bias: bias, padBefore: mirrored ? 2 : 1)
        },
        stridedTransposedConvolution: { input, kernel, bias, mirrored in
            StemSeparatorCPULayers.stridedTransposedConvolution(input, kernel: kernel, bias: bias, cropBefore: mirrored ? 2 : 1)
        },
        dilatedConvolution: { StemSeparatorCPULayers.dilatedConvolution($0, kernel: $1, bias: $2) },
        affine: { StemSeparatorCPULayers.affine($0, scale: $1, offset: $2) },
        elu: { StemSeparatorCPULayers.elu($0) })

    #if !targetEnvironment(simulator)
    static let gpu = LayerImplementation(
        name: "GPU",
        stridedConvolution: { input, kernel, bias, mirrored in
            runLayer(input) {
                StemSeparatorGraphLayers.stridedConvolution($0, $1, kernel: kernel, bias: bias, padding: mirrored ? (2, 1) : (1, 2))
            }
        },
        stridedTransposedConvolution: { input, kernel, bias, mirrored in
            runLayer(input) {
                StemSeparatorGraphLayers.stridedTransposedConvolution(
                    $0, $1, outputHeight: 2 * input.shape[1], outputWidth: 2 * input.shape[2],
                    kernel: kernel, bias: bias, padding: mirrored ? (2, 1) : (1, 2))
            }
        },
        dilatedConvolution: { input, kernel, bias in
            runLayer(input) { StemSeparatorGraphLayers.dilatedConvolution($0, $1, kernel: kernel, bias: bias) }
        },
        affine: { input, scale, offset in
            runLayer(input) { StemSeparatorGraphLayers.affine($0, $1, scale: scale, offset: offset) }
        },
        elu: { input in runLayer(input) { StemSeparatorGraphLayers.elu($0, $1) } })
    static let all = [gpu, cpu]
    #else
    static let all = [cpu]
    #endif
}

let metalDevice: MTLDevice = {
    guard let device = MTLCreateSystemDefaultDevice() else { fatalError("these tests need a Metal device") }
    return device
}()

#if !targetEnvironment(simulator)
/// Runs one graph piece on the GPU.
func runLayer(
    _ input: StemSeparatorWeights.Tensor, _ build: (MPSGraph, MPSGraphTensor) -> MPSGraphTensor
) -> StemSeparatorWeights.Tensor {
    autoreleasepool {
        let graph = MPSGraph()
        let shape = input.shape.map { NSNumber(value: $0) }
        let placeholder = graph.placeholder(shape: shape, dataType: .float32, name: nil)
        let output = build(graph, placeholder)
        let device = MPSGraphDevice(mtlDevice: metalDevice)
        let feed = MPSGraphTensorData(
            device: device, data: input.values.withUnsafeBufferPointer { Data(buffer: $0) },
            shape: shape, dataType: .float32)
        let results = graph.run(feeds: [placeholder: feed], targetTensors: [output], targetOperations: nil)
        let result = results[output]!
        let outShape = result.shape.map(\.intValue)
        var values = [Float](repeating: 0, count: outShape.reduce(1, *))
        result.mpsndarray().readBytes(&values, strideBytes: nil)
        return StemSeparatorWeights.Tensor(shape: outShape, values: values)
    }
}
#endif

func largestError(_ a: [Float], _ b: [Float]) -> Float {
    guard a.count == b.count else { return .infinity }
    var worst: Float = 0
    for i in 0..<a.count { worst = max(worst, abs(a[i] - b[i])) }
    return worst
}

// MARK: - Tests

func testWeights(_ context: Context) throws {
    section("Weight files")
    let weights = try StemSeparatorWeights(directory: context.weightsDirectory)
    var total = 0
    var sizesOK = true
    for stem in StemSeparatorModel.stems {
        let size = fileSize(context.weightsDirectory.appendingPathComponent("StemSeparatorWeights-\(stem.rawValue).bin"))
        total += size
        if size != weights.fileByteCounts[stem] || size <= 0 || size >= 50_000_000 { sizesOK = false }
    }
    check("four weight files, each under 50 MB and as long as the manifest says", sizesOK,
          "total \(total) bytes = \(fmt(Double(total) / 1e6, 2)) MB")

    var checksumsOK = true
    var shapesOK = true
    for stem in StemSeparatorModel.stems {
        do {
            let network = try weights.network(for: stem, verifyChecksum: true)
            _ = try network.tensor("enc1.kernel", shape: [5, 5, 2, 16])
            _ = try network.tensor("enc6.kernel", shape: [5, 5, 256, 512])
            _ = try network.tensor("dec1.kernel", shape: [5, 5, 256, 512])
            _ = try network.tensor("dec6.kernel", shape: [5, 5, 1, 32])
            _ = try network.tensor("out.kernel", shape: [4, 4, 1, 2])
            _ = try network.foldedBatchNorm("enc5")
            _ = try network.foldedBatchNorm("dec6")
        } catch let error as StemSeparatorWeightsError {
            if case .malformed(let what) = error, what.contains("SHA-256") { checksumsOK = false } else { shapesOK = false }
            note("\(error)")
        }
    }
    check("every weight file matches the manifest's SHA-256", checksumsOK)
    check("kernels have the U-Net's shapes", shapesOK)

    // A damaged file must be refused.
    let damaged = context.scratch.appendingPathComponent("damaged-weights")
    try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: context.weightsDirectory.appendingPathComponent(StemSeparatorWeights.manifestName),
        to: damaged.appendingPathComponent(StemSeparatorWeights.manifestName))
    var bytes = try Data(contentsOf: context.weightsDirectory.appendingPathComponent("StemSeparatorWeights-vocals.bin"))
    bytes[bytes.count / 2] ^= 0x40
    let damagedFile = damaged.appendingPathComponent("StemSeparatorWeights-vocals.bin")
    try bytes.write(to: damagedFile)
    let damagedWeights = try StemSeparatorWeights(directory: damaged)
    var refused = false
    do { _ = try damagedWeights.network(for: .vocals, verifyChecksum: true) } catch { refused = true }
    check("a weight file with one flipped bit fails its checksum", refused)
    try bytes.prefix(bytes.count - 2).write(to: damagedFile)
    refused = false
    do { _ = try damagedWeights.network(for: .vocals) } catch { refused = true }
    check("a truncated weight file is refused even without the checksum", refused)
    try FileManager.default.removeItem(at: damaged)
}

func testTransform() {
    section("STFT and inverse STFT")
    let stft = StemSeparatorSTFT()
    let reference = WholeSignalReference()
    let n = StemSeparatorModel.frameLength

    let window = stft.analysisWindow
    var symmetric = window[0] == 0 && window[n / 2] == 1
    for i in 1..<n where window[i] != window[n - i] { symmetric = false }
    var worstSum = 0.0
    for i in 0..<StemSeparatorModel.frameStep {
        var sum = 0.0
        for j in 0..<4 {
            let w = Double(window[i + j * StemSeparatorModel.frameStep])
            sum += w * w
        }
        worstSum = max(worstSum, abs(sum - 1.5))
    }
    check("the window is a periodic Hann window", symmetric)
    check("four overlapping squared windows sum to 3/2 (hence the 2/3 gain)", worstSum <= Tolerance.windowSum,
          "largest deviation \(sci(worstSum)), enforced ≤ \(sci(Tolerance.windowSum))")

    // Forward transform against a term-by-term DFT.
    var noise = Noise(state: 2024)
    let frame = (0..<n).map { _ in noise.next() }
    let direct = directDFT((0..<n).map { Double(frame[$0]) * Double(window[$0]) })
    var real = [Float](repeating: 0, count: StemSeparatorModel.spectrumBins), imaginary = real
    stft.forward(frame: frame, real: &real, imaginary: &imaginary)
    var largestBin = 0.0, worst = 0.0
    for k in 0..<StemSeparatorModel.spectrumBins {
        largestBin = max(largestBin, hypot(direct.real[k], direct.imaginary[k]))
        worst = max(worst, hypot(Double(real[k]) - direct.real[k], Double(imaginary[k]) - direct.imaginary[k]))
    }
    check("forward transform equals a direct DFT of the windowed frame, all 2049 bins",
          worst / largestBin <= Tolerance.transformRelativeError,
          "largest error / largest bin \(sci(worst / largestBin)), enforced ≤ \(sci(Tolerance.transformRelativeError))")

    let double = reference.spectrum(of: (0..<n).map { Double(frame[$0]) * reference.window[$0] })
    worst = 0
    for k in 0..<StemSeparatorModel.spectrumBins {
        worst = max(worst, hypot(double.real[k] - direct.real[k], double.imaginary[k] - direct.imaginary[k]))
    }
    check("the test's own double-precision transform equals the direct DFT", worst / largestBin <= 1e-12,
          "largest error / largest bin \(sci(worst / largestBin)), enforced ≤ 1e-12")

    // One frame there and back: the frame times window² times 2/3.
    var back = [Float](repeating: 0, count: n)
    stft.inverse(real: real, imaginary: imaginary, frame: &back)
    worst = 0
    for i in 0..<n {
        let expected = Double(frame[i]) * Double(window[i]) * Double(window[i]) * StemSeparatorModel.windowCompensation
        worst = max(worst, abs(Double(back[i]) - expected))
    }
    check("inverse of forward is the frame × window² × 2/3", worst <= 1e-5,
          "largest error \(sci(worst)) for samples in ±1, enforced ≤ 1e-05")

    // Full-band signal with hard edges through the transform pair alone.
    let count = 60_000
    noise = Noise(state: 77)
    var signal = (0..<count).map { _ in noise.next() * 0.5 }
    for i in 0..<count { signal[i] += 0.4 * Float(sin(2 * Double.pi * 997 * Double(i) / 44_100)) }
    let frames = (count + n + 1023) / 1024
    var padded = [Float](repeating: 0, count: (frames - 1) * 1024 + n)
    padded.replaceSubrange(n..<n + count, with: signal)
    var rebuilt = [Float](repeating: 0, count: padded.count)
    padded.withUnsafeBufferPointer { source in
        for f in 0..<frames {
            stft.forward(frame: source.baseAddress! + f * 1024, real: &real, imaginary: &imaginary)
            stft.inverse(real: real, imaginary: imaginary, frame: &back)
            for i in 0..<n { rebuilt[f * 1024 + i] += back[i] }
        }
    }
    var d = Difference()
    for i in 0..<count { d.add(Double(signal[i]), Double(rebuilt[n + i])) }
    check("STFT → inverse STFT reproduces a full-band signal (transform only)",
          d.decibels >= Tolerance.transformRoundTripDB,
          "signal-to-difference \(fmt(d.decibels)) dB, largest error \(sci(d.largest)); enforced ≥ \(fmt(Tolerance.transformRoundTripDB)) dB")

    // The reference used below must itself be an identity when nothing is masked.
    let stereo = Stereo(left: signal, right: signal.reversed())
    let identity = reference.stems(stereo, stemCount: 1, limit: 2049) { _, _, _, _, _ in 1 }
    let own = difference(identity[0], stereo)
    check("the test's whole-signal reference is an identity when nothing is masked", own.decibels >= 120,
          "signal-to-difference \(fmt(own.decibels)) dB (the float32 window is what limits it); enforced ≥ 120.0 dB")
}

func testStreaming(_ clip: Stereo) throws {
    section("Streaming pipeline against the whole-signal reference (stand-in networks)")
    let reference = WholeSignalReference()
    let pattern = StemSeparationPipeline(network: PatternNetwork(gain: patternGain))
    let segment = StemSeparatorModel.segmentFrames * StemSeparatorModel.frameStep

    // Lengths around every edge of the segment logic. 520,192 samples fill
    // exactly one segment; 523,264 is exactly what the first read asks for.
    let lengths = [1, 1023, 4096, 30_001, segment - 4096, segment - 4095, segment - 1024, segment + 12_345]
    var worstDB = Double.infinity
    var worstLength = 0
    var countsOK = true
    var segmentsOK = true
    for length in lengths {
        // Start inside the music so that both ends are hard edges.
        let offset = 1000
        let input = Stereo(left: Array(clip.left[offset..<offset + length]), right: Array(clip.right[offset..<offset + length]))
        let result = try runPipeline(pattern, input)
        let expected = reference.stems(input, stemCount: 4, mask: patternMask)
        if result.statistics.sampleCount != length || result.stems.contains(where: { $0.left.count != length || $0.right.count != length }) {
            countsOK = false
        }
        if result.statistics.segmentCount != StemSeparationPipeline.segmentCount(sampleCount: length) { segmentsOK = false }
        for stem in 0..<4 {
            let db = difference(expected[stem], result.stems[stem]).decibels
            if db < worstDB {
                worstDB = db
                worstLength = length
            }
        }
    }
    check("every stem is exactly as long as the input (\(lengths.count) lengths from 1 sample to past a segment)", countsOK)
    check("segment counts are ⌈frames / 512⌉", segmentsOK)
    check("streamed stems equal the whole-signal reference, uneven masks, hard edges",
          worstDB >= Tolerance.streamingDB,
          "worst stem \(fmt(worstDB)) dB at \(worstLength) samples; enforced ≥ \(fmt(Tolerance.streamingDB)) dB")

    // The seam: 2048 samples either side of where segment one's output ends.
    let length = segment + 12_345
    let input = clip.prefix(length)
    let result = try runPipeline(pattern, input)
    let expected = reference.stems(input, stemCount: 4, mask: patternMask)
    let seam = segment - StemSeparatorModel.frameLength
    var seamDB = Double.infinity
    for stem in 0..<4 {
        var d = Difference()
        for channel in 0..<2 {
            for i in seam - 2048..<seam + 2048 { d.add(expected[stem][channel][i], Double(result.stems[stem][channel][i])) }
        }
        seamDB = min(seamDB, d.decibels)
    }
    check("no seam where one segment hands over to the next (samples \(seam - 2048) ..< \(seam + 2048))",
          seamDB >= Tolerance.streamingDB, "worst stem \(fmt(seamDB)) dB; enforced ≥ \(fmt(Tolerance.streamingDB)) dB")

    // What a broken hand-over looks like to this test: drop the carried tail.
    var broken = result.stems[0]
    for i in seam..<seam + 3072 { broken.left[i] *= 0.5 }
    var d = Difference()
    for i in seam - 2048..<seam + 2048 { d.add(expected[0][0][i], Double(broken.left[i])) }
    check("the seam check fails when the carried overlap is wrong (control)", d.decibels < Tolerance.streamingDB,
          "\(fmt(d.decibels)) dB with half the overlap missing")

    // Progress with a known length.
    var values: [Double] = []
    _ = try runPipeline(pattern, input, expected: length) { values.append($0) }
    let rising = zip(values, values.dropFirst()).allSatisfy { $0 < $1 }
    check("progress rises strictly and ends at 1", rising && values.last == 1 && (values.first ?? 1) > 0 && values.count >= 8,
          "\(values.count) values from \(fmt(values.first ?? -1, 3)) to \(fmt(values.last ?? -1, 3))")

    // An all-pass network on a band-limited signal gives the signal back.
    let allPass = StemSeparationPipeline(network: PatternNetwork { stem, _, _, _ in stem == 0 ? 1 : 0 })
    let tones = 100_000
    var left = [Float](repeating: 0, count: tones), right = left
    for i in 0..<tones {
        let t = Double(i) / 44_100
        var l = 0.0, r = 0.0
        for (index, frequency) in [110.0, 440.0, 3520.0, 9000.0, 14_000.0].enumerated() {
            l += 0.1 * sin(2 * Double.pi * frequency * t + Double(index))
            r += 0.1 * cos(2 * Double.pi * frequency * t - Double(index))
        }
        let edge = min(i, tones - 1 - i)
        let fade = edge < 4096 ? 0.5 - 0.5 * cos(Double.pi * Double(edge) / 4096) : 1
        left[i] = Float(l * fade)
        right[i] = Float(r * fade)
    }
    let bandLimited = Stereo(left: left, right: right)
    let passed = try runPipeline(allPass, bandLimited)
    let roundTrip = difference(bandLimited, passed.stems[0])
    var leak = 0.0
    for stem in 1..<4 { leak = max(leak, Double(passed.statistics.peaks[stem])) }
    check("pipeline round trip: an all-pass network returns a band-limited signal",
          roundTrip.decibels >= Tolerance.pipelineRoundTripDB,
          "signal-to-difference \(fmt(roundTrip.decibels)) dB, largest error \(sci(roundTrip.largest)); enforced ≥ \(fmt(Tolerance.pipelineRoundTripDB)) dB")
    check("the other three stems stay empty", leak <= 1e-6, "largest sample \(sci(leak)), enforced ≤ 1e-06")

    // Digital silence in, digital silence out.
    let silent = try runPipeline(pattern, Stereo(left: [Float](repeating: 0, count: 50_000), right: [Float](repeating: 0, count: 50_000)))
    check("silence in gives exact silence out", silent.statistics.peaks.allSatisfy { $0 == 0 })

    // No audio at all.
    let empty = try runPipeline(pattern, Stereo(left: [], right: []))
    check("an empty source gives no samples and no error", empty.statistics.sampleCount == 0 && empty.stems.allSatisfy { $0.count == 0 })

    // A network that goes wrong must not reach the files as NaN.
    let poisoned = StemSeparationPipeline(network: PatternNetwork { stem, frame, bin, _ in
        stem == 2 && frame == 7 && bin == 100 ? .nan : 1
    })
    var caught = "no error"
    do {
        _ = try runPipeline(poisoned, clip.prefix(30_000))
    } catch StemSeparator.Failure.nonFiniteOutput(let stem) {
        caught = "nonFiniteOutput(\(stem.rawValue))"
    } catch {
        caught = "\(error)"
    }
    check("one NaN from a network stops the run instead of being written", caught.hasPrefix("nonFiniteOutput"), caught)
}

func testStreamingMemory() throws {
    section("Bounded memory")
    let megabyte = 1e6
    check("the pipeline's work buffers have one fixed size",
          StemSeparationPipeline.workBufferBytes == 18_907_136 * 4,
          "\(fmt(Double(StemSeparationPipeline.workBufferBytes) / megabyte)) MB whatever the song length")

    // Twenty segments (about three minutes) through one pipeline: nothing
    // may pile up between the third segment and the last.
    let pipeline = StemSeparationPipeline(network: PatternNetwork(gain: patternGain))
    let total = 20 * 524_288
    var position = 0
    var noise = Noise(state: 5)
    var afterThird = 0
    var last = 0
    var written = 0
    _ = try pipeline.run(
        source: { left, right, capacity in
            let count = min(capacity, total - position)
            for i in 0..<count {
                left[i] = noise.next() * 0.25
                right[i] = noise.next() * 0.25
            }
            position += count
            return count
        },
        sink: { stem, _, _, count in
            guard stem == 3 else { return }
            written += count
            let segment = written / 524_288
            if segment == 3, afterThird == 0 { afterThird = footprintBytes() }
            last = footprintBytes()
        })
    let growth = Double(last - afterThird) / megabyte
    check("memory does not grow with the length of the audio (20 segments streamed)",
          written == total && afterThird > 0 && growth <= Tolerance.memoryGrowthMB,
          "footprint after segment 3: \(fmt(Double(afterThird) / megabyte)) MB, after segment 20: \(fmt(Double(last) / megabyte)) MB; enforced growth ≤ \(fmt(Tolerance.memoryGrowthMB)) MB")
}

func testLayers(_ context: Context) throws {
    section("Network layers against Keras (TensorFlow padding)")
    let fixture = try context.load(LayerCases.self, "layer_cases.json")
    note(fixture.source)
    if !graphAvailable { note("Metal Performance Shaders Graph cannot run in the iOS Simulator: CPU layers only") }
    for layers in LayerImplementation.all {
        for item in fixture.cases {
            let input = item.input.tensor
            let expected = item.output.values
            let name = "\(layers.name) \(item.name)"
            switch item.operation {
            case "stridedConvolution":
                guard let kernel = item.kernel?.tensor, let bias = item.bias?.values else { throw TestError("bad case \(item.name)") }
                let out = layers.stridedConvolution(input, kernel, bias, false)
                let error = largestError(out.values, expected)
                check("\(name): pad 1 before, 2 after", out.shape == item.output.shape && error <= Tolerance.layerAbsoluteError,
                      "largest error \(error), enforced ≤ \(Tolerance.layerAbsoluteError)")
                let wrong = largestError(layers.stridedConvolution(input, kernel, bias, true).values, expected)
                check("\(name): the mirrored padding (2 before, 1 after) is wrong (control)", wrong >= Tolerance.wrongPaddingError,
                      "largest error \(wrong), enforced ≥ \(Tolerance.wrongPaddingError)")
            case "stridedTransposedConvolution":
                guard let kernel = item.kernel?.tensor, let bias = item.bias?.values else { throw TestError("bad case \(item.name)") }
                let out = layers.stridedTransposedConvolution(input, kernel, bias, false)
                let error = largestError(out.values, expected)
                check("\(name): crop 1 before, 2 after", out.shape == item.output.shape && error <= Tolerance.layerAbsoluteError,
                      "largest error \(error), enforced ≤ \(Tolerance.layerAbsoluteError)")
                let wrong = largestError(layers.stridedTransposedConvolution(input, kernel, bias, true).values, expected)
                check("\(name): the mirrored crop (2 before, 1 after) is wrong (control)", wrong >= Tolerance.wrongPaddingError,
                      "largest error \(wrong), enforced ≥ \(Tolerance.wrongPaddingError)")
            case "dilatedConvolution":
                guard let kernel = item.kernel?.tensor, let bias = item.bias?.values else { throw TestError("bad case \(item.name)") }
                let out = layers.dilatedConvolution(input, kernel, bias)
                let error = largestError(out.values, expected)
                check("\(name): pad 3 and 3", out.shape == item.output.shape && error <= Tolerance.layerAbsoluteError,
                      "largest error \(error), enforced ≤ \(Tolerance.layerAbsoluteError)")
            case "batchNorm":
                guard let gamma = item.gamma?.values, let beta = item.beta?.values, let mean = item.mean?.values,
                      let variance = item.variance?.values, let epsilon = item.epsilon
                else { throw TestError("bad case \(item.name)") }
                let folded = StemSeparatorWeights.foldBatchNorm(gamma: gamma, beta: beta, mean: mean, variance: variance, epsilon: epsilon)
                let out = layers.affine(input, folded.scale, folded.offset)
                let scale = expected.map { abs($0) }.max() ?? 1
                let error = largestError(out.values, expected) / scale
                check("\(name): folded scale and offset equal Keras BatchNormalization (statistics not 0 and 1)",
                      error <= Tolerance.foldRelativeError,
                      "largest error / largest output \(error), enforced ≤ \(Tolerance.foldRelativeError)")
                // Without the epsilon the fold is visibly off, so the check has teeth.
                let careless = StemSeparatorWeights.foldBatchNorm(gamma: gamma, beta: beta, mean: mean, variance: variance, epsilon: 0)
                let wrong = largestError(layers.affine(input, careless.scale, careless.offset).values, expected) / scale
                check("\(name): folding without the 0.001 epsilon is wrong (control)", wrong > 100 * Tolerance.foldRelativeError,
                      "largest error / largest output \(wrong)")
            case "elu":
                let out = layers.elu(input)
                let error = largestError(out.values, expected)
                check("\(name): equals Keras ELU from −30 to 30", error <= Tolerance.eluAbsoluteError,
                      "largest error \(error), enforced ≤ \(Tolerance.eluAbsoluteError)")
            default:
                check("\(name): known operation", false, item.operation)
            }
        }
    }
}

func testNetworks(_ context: Context, clip: Stereo) throws {
    section("The four U-Nets against TensorFlow (same weight files, batch norm unfolded there)")
    let fixture = try context.load(NetworkParity.self, "network_parity.json")
    let raw = try Data(contentsOf: context.fixtures.appendingPathComponent(fixture.file))
    func array(_ name: String) throws -> [Float] {
        guard let entry = fixture.arrays.first(where: { $0.name == name }) else { throw TestError("no array \(name)") }
        var values = [Float](repeating: 0, count: entry.count)
        _ = values.withUnsafeMutableBytes { raw.copyBytes(to: $0, from: entry.offset..<entry.offset + 4 * entry.count) }
        return values
    }
    let frames = fixture.frames, bins = fixture.bins
    let input = try array("input")

    // The crop is of the clip's spectrogram: the Swift STFT must give it too.
    let stft = StemSeparatorSTFT()
    var real = [Float](repeating: 0, count: StemSeparatorModel.spectrumBins), imaginary = real
    var window = [Float](repeating: 0, count: StemSeparatorModel.frameLength)
    var d = Difference()
    for channel in 0..<2 {
        let samples = clip[channel]
        for f in 0..<frames {
            let start = (fixture.firstFrame + f) * StemSeparatorModel.frameStep - StemSeparatorModel.frameLength
            for i in 0..<window.count {
                let position = start + i
                window[i] = position >= 0 && position < samples.count ? samples[position] : 0
            }
            stft.forward(frame: window, real: &real, imaginary: &imaginary)
            for b in 0..<bins {
                d.add(Double(input[(f * bins + b) * 2 + channel]), Double(hypot(real[b], imaginary[b])))
            }
        }
    }
    check("Swift STFT magnitudes of the clip equal numpy's (frames \(fixture.firstFrame) ..< \(fixture.firstFrame + frames), \(bins) bins)",
          d.decibels >= Tolerance.magnitudeDB,
          "signal-to-difference \(fmt(d.decibels)) dB; enforced ≥ \(fmt(Tolerance.magnitudeDB)) dB")

    let weights = try StemSeparatorWeights(directory: context.weightsDirectory)
    var networks: [(name: String, network: StemSeparatorNetwork)] = []
    #if !targetEnvironment(simulator)
    networks.append(("GPU", try StemSeparatorMPSGraphNetwork(weights: weights)))
    #endif
    networks.append(("CPU", StemSeparatorAccelerateNetwork(weights: weights)))
    let count = frames * bins * 2
    var estimates: [String: [[Float]]] = [:]
    for (name, network) in networks {
        note(network.summary)
        let outputs = (0..<4).map { _ in UnsafeMutableBufferPointer<Float>.allocate(capacity: count) }
        defer { outputs.forEach { $0.deallocate() } }
        var finished: [Int] = []
        try input.withUnsafeBufferPointer {
            try network.estimate(magnitudes: $0, frames: frames, bins: bins, into: outputs) { finished.append($0) }
        }
        check("\(name): the network reports each stem as it finishes", finished == [0, 1, 2, 3])
        estimates[name] = outputs.map { Array($0) }
        for (index, stem) in StemSeparatorModel.stems.enumerated() {
            let expected = try array(stem.rawValue)
            var d = Difference()
            var peak = 0.0
            for i in 0..<count {
                d.add(Double(expected[i]), Double(outputs[index][i]))
                peak = max(peak, Double(abs(expected[i])))
            }
            check("\(name): \(stem.rawValue) network equals TensorFlow on \(frames) × \(bins) × 2",
                  d.decibels >= Tolerance.networkDB,
                  "signal-to-difference \(fmt(d.decibels)) dB, largest error \(sci(d.largest)) of peak \(fmt(peak, 1)); enforced ≥ \(fmt(Tolerance.networkDB)) dB")
            if name == networks[0].name, let rounding = fixture.float32CheckpointVsShippedWeightsDB[stem.rawValue] {
                note("float16 kernels cost this network \(fmt(rounding)) dB against the float32 checkpoint (TensorFlow, same input)")
            }
        }

        // Running again and again must not pile up memory.
        for _ in 0..<3 {
            try input.withUnsafeBufferPointer { try network.estimate(magnitudes: $0, frames: frames, bins: bins, into: outputs) { _ in } }
        }
        let before = footprintBytes()
        for _ in 0..<12 {
            try input.withUnsafeBufferPointer { try network.estimate(magnitudes: $0, frames: frames, bins: bins, into: outputs) { _ in } }
        }
        let growth = Double(footprintBytes() - before) / 1e6
        check("\(name): twelve more runs of the networks do not accumulate memory", growth <= Tolerance.memoryGrowthMB,
              "footprint grew \(fmt(growth)) MB; enforced ≤ \(fmt(Tolerance.memoryGrowthMB)) MB")

        var refused = false
        do {
            try input.withUnsafeBufferPointer {
                try network.estimate(magnitudes: UnsafeBufferPointer(rebasing: $0[0..<100 * bins * 2]), frames: 100, bins: bins,
                                     into: outputs.map { UnsafeMutableBufferPointer(rebasing: $0[0..<100 * bins * 2]) }) { _ in }
            }
        } catch StemSeparatorNetworkError.unsupportedSize {
            refused = true
        }
        check("\(name): a block that is not a multiple of 64 frames is refused", refused)
    }

    if let gpu = estimates["GPU"], let cpu = estimates["CPU"] {
        var worst = Double.infinity
        for index in 0..<4 {
            var d = Difference()
            for i in 0..<count { d.add(Double(gpu[index][i]), Double(cpu[index][i])) }
            worst = min(worst, d.decibels)
        }
        check("the CPU networks equal the GPU networks", worst >= Tolerance.executorAgreementDB,
              "worst stem \(fmt(worst)) dB; enforced ≥ \(fmt(Tolerance.executorAgreementDB)) dB")
    }
}

func testReader(_ context: Context, clipSamples: [Int16], clip: Stereo) throws {
    section("Decoding with AVFoundation")
    let clipURL = context.scratch.appendingPathComponent("clip.wav")
    try writeWAV16(clipURL, interleaved: clipSamples, channels: 2, sampleRate: 44_100)

    func decode(_ url: URL, chunk: Int) throws -> (audio: Stereo, reader: StemSeparatorAudioReader) {
        let reader = try StemSeparatorAudioReader(url: url)
        var left: [Float] = [], right: [Float] = []
        var l = [Float](repeating: 0, count: chunk), r = l
        while true {
            let count = try reader.read(left: &l, right: &r, capacity: chunk)
            left.append(contentsOf: l[0..<count])
            right.append(contentsOf: r[0..<count])
            if count < chunk { break }
        }
        return (Stereo(left: left, right: right), reader)
    }

    let whole = try decode(clipURL, chunk: 600_000)
    let pieces = try decode(clipURL, chunk: 10_007)
    check("a 44.1 kHz 16-bit stereo file decodes to exactly sample / 32768",
          whole.audio.left == clip.left && whole.audio.right == clip.right && whole.reader.estimatedSampleCount == clip.count,
          "\(whole.audio.count) samples")
    check("reading in pieces of 10,007 gives the same samples", pieces.audio.left == clip.left && pieces.audio.right == clip.right)

    // Mono is doubled.
    let monoURL = context.scratch.appendingPathComponent("mono.wav")
    let mono = (0..<30_000).map { clipSamples[2 * $0] }
    try writeWAV16(monoURL, interleaved: mono, channels: 1, sampleRate: 44_100)
    let doubled = try decode(monoURL, chunk: 8192)
    let expected = mono.map { Float($0) / 32_768 }
    check("mono is copied to both channels", doubled.audio.left == expected && doubled.audio.right == expected)

    // Three channels: the first two are kept.
    let threeURL = context.scratch.appendingPathComponent("three.wav")
    var three = [Int16](repeating: 0, count: 3 * 20_000)
    for i in 0..<20_000 {
        three[3 * i] = clipSamples[2 * i]
        three[3 * i + 1] = clipSamples[2 * i + 1]
        three[3 * i + 2] = 12_345
    }
    try writeWAV16(threeURL, interleaved: three, channels: 3, sampleRate: 44_100)
    do {
        let kept = try decode(threeURL, chunk: 8192)
        check("of three channels the first two are kept",
              kept.audio.left == Array(clip.left[0..<20_000]) && kept.audio.right == Array(clip.right[0..<20_000]))
    } catch {
        check("of three channels the first two are kept", false, "\(error)")
    }

    // 48 kHz is resampled: right length, same tone, no steps where the
    // decoder's chunks meet.
    let rate = 48_000, seconds = 3
    var tone = [Int16](repeating: 0, count: 2 * rate * seconds)
    for i in 0..<rate * seconds {
        let value = Int16((0.5 * sin(2 * Double.pi * 1000 * Double(i) / Double(rate)) * 32_767).rounded())
        tone[2 * i] = value
        tone[2 * i + 1] = value
    }
    let toneURL = context.scratch.appendingPathComponent("tone48.wav")
    try writeWAV16(toneURL, interleaved: tone, channels: 2, sampleRate: rate)
    let resampled = try decode(toneURL, chunk: 4096)
    let wanted = 44_100 * seconds
    // Least-squares fit of a 1 kHz sine away from the ends.
    let body = 4000..<min(resampled.audio.count, wanted) - 4000
    var ss = 0.0, cc = 0.0, sc = 0.0, xs = 0.0, xc = 0.0
    for i in body {
        let phase = 2 * Double.pi * 1000 * Double(i) / 44_100
        let s = sin(phase), c = cos(phase), x = Double(resampled.audio.left[i])
        ss += s * s; cc += c * c; sc += s * c; xs += x * s; xc += x * c
    }
    let determinant = ss * cc - sc * sc
    let a = (xs * cc - xc * sc) / determinant, b = (xc * ss - xs * sc) / determinant
    var fit = Difference()
    for i in body {
        let phase = 2 * Double.pi * 1000 * Double(i) / 44_100
        fit.add(a * sin(phase) + b * cos(phase), Double(resampled.audio.left[i]))
    }
    let amplitude = (a * a + b * b).squareRoot()
    check("48 kHz audio comes out at 44.1 kHz: length, level and tone",
          abs(resampled.audio.count - wanted) <= 64 && abs(amplitude - 0.5) < 0.005 && fit.decibels >= 60
              && resampled.reader.estimatedSampleCount == wanted,
          "\(resampled.audio.count) samples for \(wanted) expected (enforced ±64), 1 kHz amplitude \(fmt(amplitude, 4)) for 0.5, "
              + "signal-to-difference from a pure 1 kHz sine \(fmt(fit.decibels)) dB (enforced ≥ 60.0 dB)")

    var refused = 0
    do { _ = try StemSeparatorAudioReader(url: context.scratch.appendingPathComponent("missing.wav")) }
    catch StemSeparator.Failure.unreadableAudio { refused += 1 }
    let textURL = context.scratch.appendingPathComponent("notes.wav")
    try Data("this is not audio".utf8).write(to: textURL)
    do { _ = try StemSeparatorAudioReader(url: textURL) } catch StemSeparator.Failure.unreadableAudio { refused += 1 }
    check("a missing file and a file that is not audio are reported as unreadable", refused == 2)
}

func testEndToEnd(_ context: Context, clipSamples: [Int16], clip: Stereo) throws {
    section("End to end through the file API against Spleeter's Separator")
    let fixture = try context.load(EndToEnd.self, "end_to_end.json")
    note(fixture.reference)
    let samples = SyntheticClip.sampleCount
    check("the synthetic clip is the one the fixtures were built from",
          sha256Hex(int16Data(clipSamples)) == fixture.inputSHA256 && fixture.samples == samples,
          "SHA-256 \(sha256Hex(int16Data(clipSamples)).prefix(16))…")

    let clipURL = context.scratch.appendingPathComponent("clip.wav")
    try writeWAV16(clipURL, interleaved: clipSamples, channels: 2, sampleRate: 44_100)
    let floatDirectory = context.scratch.appendingPathComponent("stems-float32")
    let options = context.options(.float32)
    let progress = Locked<[Double]>([])
    let output = try waitFor {
        try await StemSeparator.separate(audioFile: clipURL, into: floatDirectory, options: options) { value in
            progress.withValue { $0.append(value) }
        }
    }
    note("\(output.network); weights and networks ready in \(fmt(output.loadSeconds, 2)) s, "
        + "\(fmt(Double(samples) / 44_100, 1)) s of audio separated in \(fmt(output.totalSeconds - output.loadSeconds, 2)) s")
    check("left to choose, the separator runs the networks on the GPU, and in the iOS Simulator on the CPU",
          output.network.hasPrefix(graphAvailable ? "Metal Performance Shaders Graph" : "Accelerate"), output.network)

    let values = progress.current
    check("the async API reports rising progress that ends at 1",
          zip(values, values.dropFirst()).allSatisfy { $0 < $1 } && values.last == 1 && values.count >= 8,
          "\(values.count) values")
    check("it returns four files and the input's length",
          output.files.count == 4 && output.sampleCount == samples && output.sampleRate == 44_100
              && output.statistics.segmentCount == 2,
          "\(output.sampleCount) samples, \(output.statistics.segmentCount) segments")

    // Read the stems back with AVFoundation, not with the code under test.
    var stems: [Stereo] = []
    var headersOK = true
    for stem in StemSeparatorModel.stems {
        let url = floatDirectory.appendingPathComponent(stem.fileName)
        guard output.files[stem] == url else { throw TestError("unexpected file for \(stem.rawValue)") }
        let (info, _) = try parseWAV(url)
        if info.formatTag != 3 || info.channels != 2 || info.sampleRate != 44_100 || info.bitsPerSample != 32
            || info.dataBytes != samples * 8 || info.factFrames != samples || info.riffBytes != info.fileBytes - 8 {
            headersOK = false
        }
        let decoded = try readAudio(url)
        if decoded.audio.count != samples || decoded.sampleRate != 44_100 || decoded.channels != 2 { headersOK = false }
        stems.append(decoded.audio)
    }
    check("each stem is a 44.1 kHz stereo float WAV of \(samples) frames that AVFoundation reads", headersOK)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: floatDirectory.path).sorted()
    check("the directory holds the four stems and nothing else", leftovers == ["bass.wav", "drums.wav", "other.wav", "vocals.wav"],
          leftovers.joined(separator: ", "))

    // No NaN, no clipping.
    var finite = true
    var loudest: Float = 0
    for (index, stem) in stems.enumerated() {
        for channel in 0..<2 {
            for value in stem[channel] {
                if !value.isFinite { finite = false }
                loudest = max(loudest, abs(value))
            }
        }
        if abs((output.peaks[StemSeparatorModel.stems[index]] ?? -1) - max(stem.left.map(abs).max() ?? 0, stem.right.map(abs).max() ?? 0)) > 1e-7 {
            finite = false
        }
    }
    check("every sample of every stem is finite, and the reported peaks are the files' peaks", finite)
    check("no stem reaches full scale", loudest < 1, "largest sample \(fmt(Double(loudest), 4)) for an input peak of "
        + "\(fmt(Double(max(clip.left.map(abs).max() ?? 0, clip.right.map(abs).max() ?? 0)), 4))")

    // Against Separator.separate().
    var references: [Stereo] = []
    var storageOK = true
    for stem in StemSeparatorModel.stems {
        guard let entry = fixture.stems[stem.rawValue] else { throw TestError("no reference for \(stem.rawValue)") }
        let decoded = try readAudio(context.fixtures.appendingPathComponent(entry.file))
        var stored = [Int16](repeating: 0, count: decoded.audio.count * 2)
        for i in 0..<decoded.audio.count {
            stored[2 * i] = Int16(max(-32_768, min(32_767, (decoded.audio.left[i] * 32_768).rounded())))
            stored[2 * i + 1] = Int16(max(-32_768, min(32_767, (decoded.audio.right[i] * 32_768).rounded())))
        }
        if sha256Hex(int16Data(stored)) != entry.storedSHA256 || decoded.audio.count != samples { storageOK = false }
        let scale = Float(entry.scale)
        references.append(Stereo(left: decoded.audio.left.map { $0 * scale }, right: decoded.audio.right.map { $0 * scale }))
    }
    check("the reference stems decode to the samples Python stored", storageOK)

    let standalone = fixture.python.standaloneVsSeparatorDB.values.min() ?? 0
    let folded = fixture.python.foldedVsUnfoldedDB.values.min() ?? 0
    check("Python: the standalone reimplementation the fixtures rest on reproduces Separator.separate()", standalone >= 90,
          "worst stem \(fmt(standalone)) dB as recorded when the fixtures were built; enforced ≥ 90.0 dB")
    check("Python: batch norm folded to scale and offset equals unfolded batch norm, whole pipeline", folded >= 90,
          "worst stem \(fmt(folded)) dB as recorded when the fixtures were built; enforced ≥ 90.0 dB")

    for (index, stem) in StemSeparatorModel.stems.enumerated() {
        guard let entry = fixture.stems[stem.rawValue] else { continue }
        let d = difference(references[index], stems[index])
        let sameWeights = fixture.python.shippedWeightsVsSeparatorDB[stem.rawValue] ?? .nan
        check("\(stem.rawValue) against Separator",
              d.decibels >= Tolerance.endToEndDB && entry.rmsDB > -50,
              "signal-to-difference \(fmt(d.decibels)) dB, largest error \(sci(d.largest)), reference level \(fmt(entry.rmsDB)) dBFS; "
                  + "enforced ≥ \(fmt(Tolerance.endToEndDB)) dB")
        check("\(stem.rawValue): Swift is as close to Separator as Python is with the same weight files",
              abs(d.decibels - sameWeights) <= Tolerance.endToEndAgreementDB,
              "Swift \(fmt(d.decibels)) dB, Python \(fmt(sameWeights)) dB; enforced within \(fmt(Tolerance.endToEndAgreementDB)) dB "
                  + "(the reference file itself is exact to \(fmt(entry.storageSignalToDifferenceDB)) dB)")
        let worst = worstWindow(references[index], stems[index])
        check("\(stem.rawValue): no stretch of 1024 samples strays from Separator",
              worst.dbfs <= Tolerance.worstWindowDBFS,
              "loudest difference \(fmt(worst.dbfs)) dBFS at sample \(worst.sample); enforced ≤ \(fmt(Tolerance.worstWindowDBFS)) dBFS")
    }

    // The silence in the middle of the clip stays silent in every stem.
    let frame = StemSeparatorModel.frameLength
    var quiet: Float = 0
    for stem in stems {
        for channel in 0..<2 {
            for i in SyntheticClip.silence.lowerBound + frame..<SyntheticClip.silence.upperBound - frame {
                quiet = max(quiet, abs(stem[channel][i]))
            }
        }
    }
    check("two seconds of digital silence in the input are exact silence in every stem (one frame in from each end)",
          quiet == 0, "largest sample \(quiet)")

    // Sum of the stems.
    var sum = Stereo(left: [Float](repeating: 0, count: samples), right: [Float](repeating: 0, count: samples))
    for stem in stems {
        for i in 0..<samples {
            sum.left[i] += stem.left[i]
            sum.right[i] += stem.right[i]
        }
    }
    let limited = WholeSignalReference().stems(clip, stemCount: 1) { _, _, _, _, _ in 1 }
    let againstLimited = difference(limited[0], sum)
    check("the four stems sum to the input without its bins from 1536 up (16.5 kHz)",
          againstLimited.decibels >= Tolerance.sumDB,
          "signal-to-difference \(fmt(againstLimited.decibels)) dB, largest error \(sci(againstLimited.largest)); "
              + "enforced ≥ \(fmt(Tolerance.sumDB)) dB")
    let againstRaw = difference(clip, sum)
    check("against the raw input the sum misses exactly what Separator's sum misses",
          abs(againstRaw.decibels - fixture.python.separatorSumVsInputDB) <= Tolerance.sumAgreementDB,
          "Swift \(fmt(againstRaw.decibels, 2)) dB, Separator \(fmt(fixture.python.separatorSumVsInputDB, 2)) dB; "
              + "enforced within \(fmt(Tolerance.sumAgreementDB, 1)) dB")

    // The same clip with the CPU executor asked for by name.
    if graphAvailable {
        var cpuOptions = context.options(.float32)
        cpuOptions.executor = .cpu
        let cpuDirectory = context.scratch.appendingPathComponent("stems-cpu")
        let cpuOutput = try StemSeparator.separateBlocking(audioFile: clipURL, into: cpuDirectory, options: cpuOptions)
        note("\(cpuOutput.network); weights ready in \(fmt(cpuOutput.loadSeconds, 2)) s, "
            + "\(fmt(Double(samples) / 44_100, 1)) s of audio separated in \(fmt(cpuOutput.totalSeconds - cpuOutput.loadSeconds, 2)) s")
        check("asked for the CPU executor, the separator uses it", cpuOutput.network.hasPrefix("Accelerate"), cpuOutput.network)
        for (index, stem) in StemSeparatorModel.stems.enumerated() {
            let decoded = try readAudio(cpuDirectory.appendingPathComponent(stem.fileName))
            let d = difference(references[index], decoded.audio)
            let sameWeights = fixture.python.shippedWeightsVsSeparatorDB[stem.rawValue] ?? .nan
            let worst = worstWindow(references[index], decoded.audio)
            check("CPU executor: \(stem.rawValue) against Separator",
                  decoded.audio.count == samples && d.decibels >= Tolerance.endToEndDB
                      && abs(d.decibels - sameWeights) <= Tolerance.endToEndAgreementDB
                      && worst.dbfs <= Tolerance.worstWindowDBFS,
                  "signal-to-difference \(fmt(d.decibels)) dB (Python with the same weight files \(fmt(sameWeights)) dB), "
                      + "loudest 1024-sample difference \(fmt(worst.dbfs)) dBFS; enforced ≥ \(fmt(Tolerance.endToEndDB)) dB, "
                      + "within \(fmt(Tolerance.endToEndAgreementDB)) dB, ≤ \(fmt(Tolerance.worstWindowDBFS)) dBFS")
            let executors = difference(stems[index], decoded.audio)
            check("CPU executor: \(stem.rawValue) equals the GPU executor's stem",
                  executors.decibels >= Tolerance.executorAgreementDB,
                  "signal-to-difference \(fmt(executors.decibels)) dB, largest difference \(sci(executors.largest)); "
                      + "enforced ≥ \(fmt(Tolerance.executorAgreementDB)) dB")
        }
    }

    // The default 16-bit files, through the blocking entry point.
    let pcmDirectory = context.scratch.appendingPathComponent("stems-pcm16")
    try FileManager.default.createDirectory(at: pcmDirectory, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: pcmDirectory.appendingPathComponent("drums.wav"))
    let pcm = try StemSeparator.separateBlocking(audioFile: clipURL, into: pcmDirectory, options: context.options(.pcm16))
    var pcmOK = true
    var worstStep = 0.0
    for (index, stem) in StemSeparatorModel.stems.enumerated() {
        let (info, data) = try parseWAV(pcmDirectory.appendingPathComponent(stem.fileName))
        if info.formatTag != 1 || info.channels != 2 || info.sampleRate != 44_100 || info.bitsPerSample != 16
            || info.dataBytes != samples * 4 || info.riffBytes != info.fileBytes - 8 {
            pcmOK = false
            continue
        }
        data.withUnsafeBytes { raw in
            let values = raw.baseAddress!.advanced(by: info.dataOffset).assumingMemoryBound(to: Int16.self)
            for i in 0..<samples {
                worstStep = max(worstStep, abs(Double(values[2 * i]) - Double(stems[index].left[i]) * 32_768))
                worstStep = max(worstStep, abs(Double(values[2 * i + 1]) - Double(stems[index].right[i]) * 32_768))
            }
        }
    }
    check("the default output is 16-bit WAV, as the Python runner writes, and replaces a stale file", pcmOK)
    check("each 16-bit sample is the float stem × 32768, rounded", worstStep <= Tolerance.pcm16Steps,
          "largest distance \(fmt(worstStep, 3)) steps; enforced ≤ \(fmt(Tolerance.pcm16Steps, 1))")
    check("nothing clipped in the 16-bit files", pcm.clippedSamples.values.allSatisfy { $0 == 0 } && pcm.clippedSamples.count == 4)
}

func testFailuresAndCancellation(_ context: Context, clipSamples: [Int16]) throws {
    section("Failures and cancellation")
    let clipURL = context.scratch.appendingPathComponent("clip.wav")
    try writeWAV16(clipURL, interleaved: clipSamples, channels: 2, sampleRate: 44_100)
    let manager = FileManager.default

    func attempt(_ audio: URL, _ directory: URL, _ options: StemSeparator.Options) -> Error? {
        do {
            _ = try StemSeparator.separateBlocking(audioFile: audio, into: directory, options: options)
            return nil
        } catch {
            return error
        }
    }

    let out = context.scratch.appendingPathComponent("failures")
    var error = attempt(clipURL, out, StemSeparator.Options())
    if case .some(StemSeparator.Failure.weightsNotFound) = error {
        check("without weight files in the bundle the separator says so", true)
    } else {
        check("without weight files in the bundle the separator says so", false, "\(String(describing: error))")
    }

    let emptyURL = context.scratch.appendingPathComponent("empty.wav")
    try writeWAV16(emptyURL, interleaved: [], channels: 2, sampleRate: 44_100)
    error = attempt(emptyURL, out, context.options(.pcm16))
    var isEmpty = false
    if case .some(StemSeparator.Failure.emptyAudio) = error { isEmpty = true }
    if case .some(StemSeparator.Failure.unreadableAudio) = error { isEmpty = true }
    check("a file with no audio is refused and leaves no files",
          isEmpty && ((try? manager.contentsOfDirectory(atPath: out.path)) ?? []).isEmpty, "\(String(describing: error))")

    if !graphAvailable {
        // Metal Performance Shaders Graph would raise an Objective-C exception
        // here; the separator has to refuse before touching it.
        var gpuOptions = context.options(.pcm16)
        gpuOptions.executor = .gpu
        error = attempt(clipURL, out, gpuOptions)
        var refused = false
        if case .some(StemSeparatorNetworkError.graphUnavailableInSimulator) = error { refused = true }
        check("in the iOS Simulator, asking for the GPU executor is refused with an error and leaves no files",
              refused && ((try? manager.contentsOfDirectory(atPath: out.path)) ?? []).isEmpty, "\(String(describing: error))")
    }

    // Cancel as soon as the first progress value arrives.
    let directory = context.scratch.appendingPathComponent("cancelled")
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    let earlier = Data("an earlier separation".utf8)
    try earlier.write(to: directory.appendingPathComponent("vocals.wav"))

    final class Canceller: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<StemSeparator.Output, Error>?
        private var requested = false
        private(set) var requestedAt: Date?
        func set(_ task: Task<StemSeparator.Output, Error>) {
            lock.lock()
            self.task = task
            let now = requested
            lock.unlock()
            if now { task.cancel() }
        }
        func cancel() {
            lock.lock()
            if !requested {
                requested = true
                requestedAt = Date()
            }
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }
    let canceller = Canceller()
    let options = context.options(.pcm16)
    let task = Task.detached {
        try await StemSeparator.separate(audioFile: clipURL, into: directory, options: options) { _ in canceller.cancel() }
    }
    canceller.set(task)
    var outcome = "finished"
    do {
        _ = try waitFor { try await task.value }
    } catch is CancellationError {
        outcome = "cancelled"
    } catch {
        outcome = "\(error)"
    }
    let delay = canceller.requestedAt.map { Date().timeIntervalSince($0) } ?? -1
    let remaining = try manager.contentsOfDirectory(atPath: directory.path)
    check("cancelling the task stops the separation with CancellationError", outcome == "cancelled" && delay >= 0 && delay < 10,
          "\(outcome) \(fmt(delay, 2)) s after the request; enforced < 10 s")
    check("a cancelled run leaves the earlier stems as they were and no partial files",
          remaining == ["vocals.wav"] && (try? Data(contentsOf: directory.appendingPathComponent("vocals.wav"))) == earlier,
          remaining.joined(separator: ", "))

    // Cancelled before it starts: nothing is loaded.
    let early = Task.detached { () -> StemSeparator.Output in
        try await Task.sleep(nanoseconds: 200_000_000)
        return try await StemSeparator.separate(audioFile: clipURL, into: directory, options: options)
    }
    early.cancel()
    let started = Date()
    outcome = "finished"
    do { _ = try waitFor { try await early.value } } catch is CancellationError { outcome = "cancelled" } catch { outcome = "\(error)" }
    check("a task cancelled before it starts never loads the networks", outcome == "cancelled" && Date().timeIntervalSince(started) < 1,
          "\(outcome) after \(fmt(Date().timeIntervalSince(started), 3)) s")
}

// MARK: - Local measurements (no assertions)

func measureSeparate(_ context: Context, audio: URL, directory: URL, format: StemSeparator.SampleFormat) throws {
    let megabyte = 1e6
    let before = footprintBytes()
    let peak = Locked<Int>(0)
    var chosen = context.options(format)
    chosen.executor = try environmentExecutor()
    let options = chosen
    let started = Date()
    let output = try waitFor {
        try await StemSeparator.separate(audioFile: audio, into: directory, options: options) { _ in
            let now = footprintBytes()
            peak.withValue { $0 = max($0, now) }
        }
    }
    let wall = Date().timeIntervalSince(started)
    let seconds = Double(output.sampleCount) / Double(output.sampleRate)
    let s = output.statistics
    print("input            \(audio.lastPathComponent)")
    print("audio            \(output.sampleCount) samples = \(fmt(seconds, 2)) s, \(s.segmentCount) segments")
    print("network          \(output.network)")
    print("gpu memory       \(fmt(Double(metalDevice.currentAllocatedSize) / megabyte)) MB allocated on \(metalDevice.name) by this process after the run")
    print("wall time        \(fmt(wall, 2)) s in all = \(fmt(seconds / wall, 1)) × real time")
    print("  load           \(fmt(output.loadSeconds, 2)) s (weights read and widened, networks made ready)")
    print("  decode         \(fmt(s.readSeconds, 2)) s")
    print("  stft           \(fmt(s.forwardSeconds, 2)) s")
    print("  networks       \(fmt(s.networkSeconds, 2)) s")
    print("  masks + istft  \(fmt(s.inverseSeconds, 2)) s")
    print("  write          \(fmt(s.writeSeconds, 2)) s")
    print("footprint        \(fmt(Double(before) / megabyte)) MB before, peak \(fmt(Double(peak.current) / megabyte)) MB "
        + "(sampled at each progress report), \(fmt(Double(footprintBytes()) / megabyte)) MB after")
    for stem in StemSeparatorModel.stems {
        print("  \(stem.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) peak \(fmt(Double(output.peaks[stem] ?? 0), 4))"
            + "  clipped samples \(output.clippedSamples[stem] ?? 0)  \(output.files[stem]?.path ?? "")")
    }
}

/// Where the memory goes: the footprint after each stage of a separation.
func measureMemory(_ context: Context) throws {
    func megabytes() -> String { fmt(Double(footprintBytes()) / 1e6) + " MB" }
    print("start                                         \(megabytes())")
    let weights = try StemSeparatorWeights(directory: context.weightsDirectory)
    let network: StemSeparatorNetwork
    let executor = try environmentExecutor()
    if executor == .cpu || (executor == .automatic && !StemSeparatorMPSGraphNetwork.isSupported) {
        let cpu = StemSeparatorAccelerateNetwork(weights: weights)
        try cpu.prepare(frames: StemSeparatorModel.segmentFrames, bins: StemSeparatorModel.frequencyBins)
        network = cpu
    } else {
        let gpu = try StemSeparatorMPSGraphNetwork(weights: weights)
        try gpu.prepare(frames: StemSeparatorModel.segmentFrames, bins: StemSeparatorModel.frequencyBins)
        network = gpu
    }
    print(network.summary)
    print("four networks ready (weights inside them)     \(megabytes())")
    let pipeline = StemSeparationPipeline(network: network)
    print("pipeline allocated (\(fmt(Double(StemSeparationPipeline.workBufferBytes) / 1e6)) MB of buffers)       \(megabytes())")
    var noise = Noise(state: 9)
    var remaining = 3 * 524_288
    var segment = 0
    _ = try pipeline.run(
        source: { left, right, capacity in
            let count = min(capacity, remaining)
            for i in 0..<count {
                left[i] = noise.next() * 0.25
                right[i] = noise.next() * 0.25
            }
            remaining -= count
            return count
        },
        sink: { stem, _, _, _ in
            guard stem == 3 else { return }
            segment += 1
            print("after segment \(segment)                               \(megabytes())")
        })
    print("gpu memory allocated by this process          \(fmt(Double(metalDevice.currentAllocatedSize) / 1e6)) MB on \(metalDevice.name)")
}

func measureCompare(stems: URL, reference: URL) throws {
    print("stems      \(stems.path)")
    print("reference  \(reference.path)")
    for stem in StemSeparatorModel.stems {
        let test = try readAudio(stems.appendingPathComponent(stem.fileName))
        let ref = try readAudio(reference.appendingPathComponent(stem.fileName))
        let (info, _) = try parseWAV(reference.appendingPathComponent(stem.fileName))
        let count = min(test.audio.count, ref.audio.count)
        let asWritten = difference(ref.audio, test.audio)
        // The same stems as 16-bit files, the way the default output writes them.
        func rounded(_ x: [Float]) -> [Float] { x.map { max(-32_768, min(32_767, ($0 * 32_768).rounded())) / 32_768 } }
        let sixteen = difference(ref.audio, Stereo(left: rounded(test.audio.left), right: rounded(test.audio.right)))
        let worst = worstWindow(ref.audio, test.audio)
        // What 16-bit rounding of the reference alone would cost.
        let ceiling = asWritten.referenceDBFS - 10 * log10(1.0 / (12.0 * 32_768.0 * 32_768.0))
        var full = 0
        for channel in 0..<2 { for value in ref.audio[channel] where abs(value) >= 32_767.0 / 32_768.0 { full += 1 } }
        print("\(stem.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) "
            + "\(test.audio.count) vs \(ref.audio.count) samples (compared \(count)); reference \(info.bitsPerSample)-bit, "
            + "level \(fmt(asWritten.referenceDBFS)) dBFS, \(full) samples at full scale")
        print("        signal-to-difference \(fmt(asWritten.decibels, 2)) dB as written, \(fmt(sixteen.decibels, 2)) dB with these stems rounded to 16 bits; "
            + "largest difference \(sci(asWritten.largest)); loudest 1024-sample difference \(fmt(worst.dbfs)) dBFS at \(worst.sample)")
        if info.bitsPerSample == 16 {
            print("        (16-bit rounding of the reference alone allows at most \(fmt(ceiling, 1)) dB)")
        }
    }
}

func measureDecode(audio: URL, reference: URL) throws {
    let reader = try StemSeparatorAudioReader(url: audio)
    var left: [Float] = [], right: [Float] = []
    var l = [Float](repeating: 0, count: 65_536), r = l
    while true {
        let count = try reader.read(left: &l, right: &r, capacity: l.count)
        left.append(contentsOf: l[0..<count])
        right.append(contentsOf: r[0..<count])
        if count < l.count { break }
    }
    let ref = try readAudio(reference)
    print("\(audio.lastPathComponent): AVFoundation gives \(left.count) samples at 44.1 kHz from \(reader.sourceSampleRate) Hz, "
        + "\(reader.sourceChannelCount) channels (header estimate \(reader.estimatedSampleCount))")
    print("\(reference.lastPathComponent): \(ref.audio.count) samples")
    // Best alignment over ±3000 samples on a stretch from the middle.
    let span = 60_000
    let middle = min(left.count, ref.audio.count) / 2
    var best = (lag: 0, db: -Double.infinity)
    for lag in -3000...3000 {
        var d = Difference()
        for i in stride(from: middle, to: middle + span, by: 3) where i + lag >= 0 && i + lag < left.count {
            d.add(Double(ref.audio.left[i]), Double(left[i + lag]))
        }
        if d.decibels > best.db { best = (lag, d.decibels) }
    }
    var whole = Difference(), sixteen = Difference()
    var beyond = 0
    var peak: Float = 0
    func rounded(_ x: Float) -> Double { Double(max(-32_768, min(32_767, (x * 32_768).rounded())) / 32_768) }
    for i in 0..<ref.audio.count where i + best.lag >= 0 && i + best.lag < left.count {
        let l = left[i + best.lag], r = right[i + best.lag]
        whole.add(Double(ref.audio.left[i]), Double(l))
        whole.add(Double(ref.audio.right[i]), Double(r))
        sixteen.add(Double(ref.audio.left[i]), rounded(l))
        sixteen.add(Double(ref.audio.right[i]), rounded(r))
        if abs(l) > 1 { beyond += 1 }
        if abs(r) > 1 { beyond += 1 }
        peak = max(peak, abs(l), abs(r))
    }
    print("best alignment: AVFoundation sample i + \(best.lag) = reference sample i; "
        + "signal-to-difference there \(fmt(whole.decibels, 1)) dB over the overlap, largest difference \(sci(whole.largest))")
    print("AVFoundation's decode peaks at \(fmt(Double(peak), 4)) with \(beyond) samples beyond full scale; "
        + "rounded and clipped to 16 bits like the reference it is \(fmt(sixteen.decibels, 1)) dB from it, "
        + "largest difference \(sci(sixteen.largest))")
}

// MARK: - Main

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("usage: stem_tests <repo root> [emit-clip <wav> | separate <audio> <dir> [pcm16|float32] | compare <stems> <reference> | decode <audio> <wav> | memory]")
    exit(2)
}
let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("mixr-stem-tests-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
let context = Context(root: URL(fileURLWithPath: arguments[1]), scratch: scratch)
func finish(_ code: Int32) -> Never {
    try? FileManager.default.removeItem(at: scratch)
    exit(code)
}

do {
    switch arguments.count > 2 ? arguments[2] : "test" {
    case "emit-clip":
        guard arguments.count == 4 else { throw TestError("emit-clip needs an output path") }
        let samples = SyntheticClip.interleaved()
        try writeWAV16(URL(fileURLWithPath: arguments[3]), interleaved: samples, channels: 2, sampleRate: SyntheticClip.sampleRate)
        print("wrote \(arguments[3]): \(SyntheticClip.sampleCount) frames, SHA-256 of the samples \(sha256Hex(int16Data(samples)))")
    case "separate":
        guard arguments.count >= 5 else { throw TestError("separate needs an audio file and an output directory") }
        let format: StemSeparator.SampleFormat = arguments.count > 5 && arguments[5] == "float32" ? .float32 : .pcm16
        try measureSeparate(context, audio: URL(fileURLWithPath: arguments[3]), directory: URL(fileURLWithPath: arguments[4]), format: format)
    case "compare":
        guard arguments.count == 5 else { throw TestError("compare needs two stem directories") }
        try measureCompare(stems: URL(fileURLWithPath: arguments[3]), reference: URL(fileURLWithPath: arguments[4]))
    case "decode":
        guard arguments.count == 5 else { throw TestError("decode needs an audio file and a reference WAV") }
        try measureDecode(audio: URL(fileURLWithPath: arguments[3]), reference: URL(fileURLWithPath: arguments[4]))
    case "memory":
        try measureMemory(context)
    case "test":
        let clipSamples = SyntheticClip.interleaved()
        let clip = SyntheticClip.stereo(clipSamples)
        try testWeights(context)
        testTransform()
        try testStreaming(clip)
        try testStreamingMemory()
        try testLayers(context)
        try testNetworks(context, clip: clip)
        try testReader(context, clipSamples: clipSamples, clip: clip)
        try testEndToEnd(context, clipSamples: clipSamples, clip: clip)
        try testFailuresAndCancellation(context, clipSamples: clipSamples)
        print("\n\(passed) passed, \(failed) failed")
        print(failed == 0 ? "ALL PASSED" : "FAILED: \(failed)")
        finish(failed == 0 ? 0 : 1)
    default:
        throw TestError("unknown mode \(arguments[2])")
    }
} catch {
    print("ERROR: \(error)")
    finish(1)
}
finish(0)
