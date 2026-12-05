import Foundation
// The C++ behind the shim runs its FFTs through vDSP. Importing Accelerate here makes Swift link the framework
// wherever this file is compiled, so the app target needs no linker setting for it.
import Accelerate

// MARK: - Time-stretch and pitch for the mashup renderer (Signalsmith Stretch, MIT)
//
// The Swift face of the vendored stretcher (Mixr/ThirdParty/Signalsmith, reached through the C shim declared in
// Mixr-Bridging-Header.h). It mirrors the Python prototype's stretcher switch
// (portfolio-engine/work/stretch-ab/stretch_shim.py, engine `ssf`) and its reference command-line tool
// (work/ss-cli/ss_stretch.cpp), so the same input gives the same samples:
//
//   * a whole buffer goes in, exactly the requested number of frames comes out (SignalsmithStretch::exact);
//   * the analysis window is chosen per instrument: short for drums (sharper hits), long for bass (steadier low
//     notes), the library default for voice and music;
//   * Signalsmith's formant correction is switched on whenever the pitch moves, so a singer's vocal character
//     stays put while the note changes;
//   * an input too short for the stretcher's pre-roll falls back to a plain resample, which keeps the timeline.
//
// The windows and the formant correction are OPTIONS (`Settings`): the owner is still deciding them by ear.
// Nothing here is a statement about how any setting sounds.

/// The four stems every song arrives as. Separation itself happens elsewhere.
nonisolated enum MashupStem: String, Codable, Sendable, CaseIterable {
    case vocals, drums, bass, other
}

nonisolated enum MashupStretcher {

    /// The stretcher's analysis window: block length and the interval between blocks, in milliseconds.
    struct Window: Codable, Sendable, Equatable {
        var blockMilliseconds: Double
        var intervalMilliseconds: Double

        init(blockMilliseconds: Double, intervalMilliseconds: Double) {
            self.blockMilliseconds = blockMilliseconds
            self.intervalMilliseconds = intervalMilliseconds
        }

        /// Signalsmith's default preset (`presetDefault`): 120 ms blocks every 30 ms.
        static let standard = Window(blockMilliseconds: 120, intervalMilliseconds: 30)

        /// Block and interval in samples, truncated exactly as the reference tool does
        /// (`int(sr * blockMs * 0.001)`).
        func samples(sampleRate: Double) -> (block: Int, interval: Int) {
            (Int(sampleRate * blockMilliseconds * 0.001), Int(sampleRate * intervalMilliseconds * 0.001))
        }
    }

    /// How each stem is stretched. The defaults are the configuration the owner auditioned (Python engine `ssf`).
    struct Settings: Codable, Sendable, Equatable {
        var vocals = Window.standard
        /// Short blocks keep drum hits sharp.
        var drums = Window(blockMilliseconds: 60, intervalMilliseconds: 15)
        /// Long blocks keep low notes steady.
        var bass = Window(blockMilliseconds: 180, intervalMilliseconds: 45)
        var other = Window.standard
        /// Signalsmith's formant correction (`setFormantSemitones(0, true)`) whenever the pitch moves.
        var formantCorrection = true

        init() {}

        /// A move smaller than this many semitones does not count as a pitch move (Python: `abs(semis) > 0.01`).
        static let pitchMoveThreshold = 0.01

        func window(for stem: MashupStem) -> Window {
            switch stem {
            case .vocals: vocals
            case .drums: drums
            case .bass: bass
            case .other: other
            }
        }

        /// Whether a clip moved by `semitones` gets the formant correction.
        func correctsFormants(semitones: Double) -> Bool {
            formantCorrection && abs(semitones) > Settings.pitchMoveThreshold
        }
    }

    enum Method: String, Sendable, Equatable {
        /// Signalsmith stretched it.
        case stretched
        /// Too short for the stretcher: a plain resample kept the length (pitch follows the length change).
        case resampled
    }

    struct Output: Sendable {
        /// One array per channel, each exactly the requested number of frames.
        var channels: [[Float]]
        var method: Method
    }

    enum StretchError: Error, Equatable {
        /// No channels, no input frames, or a requested output length that is not positive.
        case emptyInput
        /// The window is shorter than one sample at this sample rate.
        case badWindow
        /// The library failed (out of memory).
        case libraryFailed(Int32)
    }

    /// The vendored library's version (major * 10000 + minor * 100 + patch).
    static var libraryVersion: Int { Int(mixr_signalsmith_stretch_version()) }

    // MARK: Stretch to an exact length

    /// Stretches `input` (planar Float32, one array per channel) to exactly `outputFrames` frames per channel,
    /// moving the pitch by `semitones`.
    ///
    /// `frames` selects part of the input without copying it (default: all of it). Deterministic: the same
    /// arguments give the same samples.
    static func stretch(
        _ input: [[Float]],
        frames: Range<Int>? = nil,
        outputFrames: Int,
        sampleRate: Double = 44_100,
        semitones: Double = 0,
        window: Window = .standard,
        formantCorrection: Bool = false
    ) throws -> Output {
        let total = input.map(\.count).min() ?? 0
        let range = (frames ?? 0..<total).clamped(to: 0..<total)
        let channels = input.count
        guard channels > 0, !range.isEmpty, outputFrames > 0 else { throw StretchError.emptyInput }
        var inputPointers: [UnsafePointer<Float>?] = []
        inputPointers.reserveCapacity(channels)
        return try withChannelPointers(input, offset: range.lowerBound, 0, &inputPointers) { ins in
            try stretchCore(inputs: ins, frames: range.count, outputFrames: outputFrames, sampleRate: sampleRate, semitones: semitones, window: window,
                            formantCorrection: formantCorrection, tooShort: { input.map { Array($0[range]) } })
        }
    }

    /// The same stretch of input as one pointer per channel, each `frames` long and valid for the call (a source that reads
    /// from files hands over memory the system takes back the moment it is released). The same samples the arrays give.
    static func timeStretch(
        pointers: [UnsafePointer<Float>?],
        frames: Int,
        sampleRate: Double = 44_100,
        stretchFactor: Double,
        semitones: Double,
        stem: MashupStem,
        settings: Settings = Settings()
    ) throws -> Output {
        let outputFrames = Int((Double(frames) / stretchFactor).rounded(.toNearestOrEven))
        guard !pointers.isEmpty, pointers.allSatisfy({ $0 != nil }), frames > 0, outputFrames > 0 else { throw StretchError.emptyInput }
        return try stretchCore(inputs: pointers, frames: frames, outputFrames: outputFrames, sampleRate: sampleRate, semitones: semitones,
                               window: settings.window(for: stem), formantCorrection: settings.correctsFormants(semitones: semitones),
                               tooShort: { pointers.map { Array(UnsafeBufferPointer(start: $0!, count: frames)) } })
    }

    /// The library call, on input that is already pinned (`inputs`: one pointer per channel, `frames` long).
    private static func stretchCore(
        inputs ins: [UnsafePointer<Float>?], frames: Int, outputFrames: Int, sampleRate: Double, semitones: Double,
        window: Window, formantCorrection: Bool, tooShort: () -> [[Float]]
    ) throws -> Output {
        let channels = ins.count
        let (block, interval) = window.samples(sampleRate: sampleRate)
        guard block > 0, interval > 0 else { throw StretchError.badWindow }
        var code: Int32 = 0
        var out: [[Float]] = []
        if channels == 2 {
            // The library writes straight into the two channel arrays: no second, interleaved copy of the output.
            var left = [Float](repeating: 0, count: outputFrames), right = [Float](repeating: 0, count: outputFrames)
            code = left.withUnsafeMutableBufferPointer { l -> Int32 in
                right.withUnsafeMutableBufferPointer { r -> Int32 in
                    let outs: [UnsafeMutablePointer<Float>?] = [l.baseAddress!, r.baseAddress!]
                    return mixr_signalsmith_stretch_exact(
                        ins, Int32(channels), Int32(frames), outs, Int32(outputFrames),
                        Int32(block), Int32(interval), Float(semitones), formantCorrection ? 1 : 0)
                }
            }
            out = [left, right]
        } else {
            var flat = [Float](repeating: 0, count: channels * outputFrames)
            code = flat.withUnsafeMutableBufferPointer { out -> Int32 in
                let outs: [UnsafeMutablePointer<Float>?] = (0..<channels).map { out.baseAddress! + $0 * outputFrames }
                return mixr_signalsmith_stretch_exact(
                    ins, Int32(channels), Int32(frames), outs, Int32(outputFrames),
                    Int32(block), Int32(interval), Float(semitones), formantCorrection ? 1 : 0)
            }
            out = (0..<channels).map { Array(flat[($0 * outputFrames)..<(($0 + 1) * outputFrames)]) }
        }
        switch code {
        case MIXR_STRETCH_OK:
            return Output(channels: out, method: .stretched)
        case MIXR_STRETCH_TOO_SHORT:
            return Output(channels: tooShort().map { fourierResample($0, to: outputFrames) }, method: .resampled)
        default:
            throw StretchError.libraryFailed(code)
        }
    }

    /// The Python engine's call (`pedalboard.time_stretch` behind stretch_shim.py): `stretchFactor` is source
    /// seconds per output second, the output length is `round(frames / stretchFactor)` (half to even, as Python
    /// rounds), the window is the stem's, and the formant correction follows `settings`.
    static func timeStretch(
        _ input: [[Float]],
        frames: Range<Int>? = nil,
        sampleRate: Double = 44_100,
        stretchFactor: Double,
        semitones: Double,
        stem: MashupStem,
        settings: Settings = Settings()
    ) throws -> Output {
        let total = input.map(\.count).min() ?? 0
        let range = (frames ?? 0..<total).clamped(to: 0..<total)
        let outputFrames = Int((Double(range.count) / stretchFactor).rounded(.toNearestOrEven))
        return try stretch(input, frames: range, outputFrames: outputFrames, sampleRate: sampleRate, semitones: semitones,
                           window: settings.window(for: stem), formantCorrection: settings.correctsFormants(semitones: semitones))
    }

    /// Pins every channel's storage and hands the shim one base pointer per channel, moved `offset` frames in.
    private static func withChannelPointers<R>(
        _ channels: [[Float]], offset: Int, _ index: Int, _ pointers: inout [UnsafePointer<Float>?],
        _ body: ([UnsafePointer<Float>?]) throws -> R
    ) rethrows -> R {
        if index == channels.count { return try body(pointers) }
        return try channels[index].withUnsafeBufferPointer { buffer in
            pointers.append(buffer.baseAddress.map { $0 + offset })
            return try withChannelPointers(channels, offset: offset, index + 1, &pointers, body)
        }
    }

    // MARK: Plain resample (the too-short fallback)

    /// Fourier-method resample of `x` to `count` samples: `scipy.signal.resample(x, count)`, which the Python
    /// shim falls back to. The spectrum is truncated (shorter output) or zero-padded (longer), with the Nyquist
    /// bin split or joined as scipy does. Meant for the short inputs the stretcher refuses: the cost grows with
    /// input length times the smaller of the two lengths.
    static func fourierResample(_ x: [Float], to count: Int) -> [Float] {
        let nx = x.count
        guard count > 0 else { return [] }
        guard nx > 0 else { return [Float](repeating: 0, count: count) }
        if nx == count { return x }
        let n = min(count, nx)
        let bins = n / 2 + 1  // positive frequencies, Nyquist included when present
        // Forward real DFT of the bins that survive.
        let twoPi = 2 * Double.pi
        let cosIn = (0..<nx).map { cos(twoPi * Double($0) / Double(nx)) }
        let sinIn = (0..<nx).map { sin(twoPi * Double($0) / Double(nx)) }
        var re = [Double](repeating: 0, count: bins), im = [Double](repeating: 0, count: bins)
        for k in 0..<bins {
            var phase = 0, sr = 0.0, si = 0.0
            for j in 0..<nx {
                let v = Double(x[j])
                sr += v * cosIn[phase]
                si -= v * sinIn[phase]
                phase += k
                if phase >= nx { phase -= nx }
            }
            re[k] = sr
            im[k] = si
        }
        if n % 2 == 0 {
            if count < nx {         // downsampling: the kept Nyquist bin stands for both halves
                re[n / 2] *= 2; im[n / 2] *= 2
            } else if nx < count {  // upsampling: the old Nyquist bin is shared between the two halves
                re[n / 2] *= 0.5; im[n / 2] *= 0.5
            }
        }
        // Inverse real DFT to `count` samples, scaled by count / nx (so the level is kept).
        let cosOut = (0..<count).map { cos(twoPi * Double($0) / Double(count)) }
        let sinOut = (0..<count).map { sin(twoPi * Double($0) / Double(count)) }
        let nyquistOut = count % 2 == 0 ? count / 2 : -1
        var out = [Float](repeating: 0, count: count)
        let scale = 1 / Double(nx)
        for m in 0..<count {
            var acc = re[0], phase = 0
            for k in 1..<max(bins, 1) {
                phase += m
                if phase >= count { phase -= count }
                if k == nyquistOut {
                    acc += re[k] * cosOut[phase]  // an even-length inverse reads the Nyquist bin as real
                } else {
                    acc += 2 * (re[k] * cosOut[phase] - im[k] * sinOut[phase])
                }
            }
            out[m] = Float(acc * scale)
        }
        return out
    }
}
