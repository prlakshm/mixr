import Accelerate
import Foundation

// MARK: - Stem Separation: Streaming Pipeline
//
// Spleeter's predict graph (`spleeter/model/__init__.py`,
// `EstimatorSpecBuilder`), one 512-frame segment at a time:
//
//   1. One frame (4096 samples) of zeros goes in front of the audio; frames
//      start every 1024 samples and the tail is zero padded so every hop
//      starts a frame (`tf.signal.stft(pad_end=True)`).
//   2. Frames are grouped into segments of T = 512 (`pad_and_partition`; the
//      last segment is padded with all-zero frames). The network sees the
//      magnitudes of the lowest F = 1536 bins.
//   3. Ratio masks from the four estimates e_i:
//      (e_i² + ε/4) / (Σ e_j² + ε), ε = 1e-10; bins above F get zero.
//   4. Each stem is the inverse STFT of mask × mix STFT, without the
//      leading frame of padding and cut to the input length.
//
// Segments only meet in the overlap-add: three hops (3072 samples) of a
// segment's last frames reach into the next one. So this pipeline keeps one
// segment of input, spectrum, estimates and overlap-add state, hands every
// finished stretch of the four stems to the caller, and never holds a whole
// song.

/// Runs the four U-Nets on one block of magnitudes. Two executors stand
/// behind it: `StemSeparatorMPSGraphNetwork` (Metal Performance Shaders Graph
/// on the GPU) and `StemSeparatorAccelerateNetwork` (Accelerate on the CPU).
nonisolated protocol StemSeparatorNetwork: AnyObject {
    /// One line for diagnostics, e.g. which device computes.
    var summary: String { get }

    /// - Parameters:
    ///   - magnitudes: `frames × bins × 2` values, row-major (frame, bin, channel).
    ///   - frames: multiple of 64.
    ///   - bins: multiple of 64.
    ///   - outputs: four buffers of the same size and layout, in
    ///     `StemSeparatorModel.stems` order; they receive each stem's
    ///     estimated magnitudes.
    ///   - stemFinished: call after each stem's output is complete. It
    ///     throws `CancellationError` when the caller has given up.
    func estimate(
        magnitudes: UnsafeBufferPointer<Float>,
        frames: Int,
        bins: Int,
        into outputs: [UnsafeMutableBufferPointer<Float>],
        stemFinished: (Int) throws -> Void
    ) throws
}

/// Heap storage for the pipeline's fixed-size work buffers.
nonisolated final class StemSeparatorBuffer {
    let pointer: UnsafeMutablePointer<Float>
    let count: Int

    nonisolated init(count: Int) {
        self.count = count
        pointer = .allocate(capacity: count)
        pointer.initialize(repeating: 0, count: count)
    }

    deinit {
        pointer.deallocate()
    }

    nonisolated func clear() {
        vDSP_vclr(pointer, 1, vDSP_Length(count))
    }

    nonisolated var buffer: UnsafeMutableBufferPointer<Float> {
        UnsafeMutableBufferPointer(start: pointer, count: count)
    }
}

nonisolated final class StemSeparationPipeline {

    /// Fills `left` and `right` with the next `capacity` stereo samples and
    /// returns how many it wrote. Fewer than `capacity` means the audio ended.
    typealias Source = (
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ capacity: Int
    ) throws -> Int

    /// Receives the next `count` finished samples of one stem
    /// (index into `StemSeparatorModel.stems`). The pointers are only valid
    /// during the call.
    typealias Sink = (
        _ stem: Int, _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ count: Int
    ) throws -> Void

    nonisolated struct Statistics: Sendable {
        var sampleCount = 0
        var segmentCount = 0
        /// Largest absolute sample of each stem, model order.
        var peaks = [Float](repeating: 0, count: StemSeparatorModel.stems.count)
        /// Sum of squares of each stem over both channels, model order.
        var energies = [Double](repeating: 0, count: StemSeparatorModel.stems.count)
        var readSeconds = 0.0
        var forwardSeconds = 0.0
        var networkSeconds = 0.0
        var inverseSeconds = 0.0
        var writeSeconds = 0.0

        nonisolated init() {}
    }

    private static let frameLength = StemSeparatorModel.frameLength
    private static let hop = StemSeparatorModel.frameStep
    private static let spectrumBins = StemSeparatorModel.spectrumBins
    private static let frames = StemSeparatorModel.segmentFrames
    private static let bins = StemSeparatorModel.frequencyBins
    private static let channels = StemSeparatorModel.channels
    /// Samples a segment advances by, and how far its last frames reach on.
    private static let segmentAdvance = frames * hop
    private static let overlap = frameLength - hop
    private static let segmentSamples = segmentAdvance + overlap

    private let network: StemSeparatorNetwork
    private let stft = StemSeparatorSTFT()
    private let stemCount = StemSeparatorModel.stems.count

    private let input: [StemSeparatorBuffer]
    private let real: [StemSeparatorBuffer]
    private let imaginary: [StemSeparatorBuffer]
    private let magnitudes: StemSeparatorBuffer
    private let estimates: [StemSeparatorBuffer]
    private let total: StemSeparatorBuffer
    /// Overlap-add state, indexed `stem * channels + channel`.
    private let accumulators: [StemSeparatorBuffer]
    private let maskedReal = StemSeparatorBuffer(count: StemSeparatorModel.spectrumBins)
    private let maskedImaginary = StemSeparatorBuffer(count: StemSeparatorModel.spectrumBins)
    private let frame = StemSeparatorBuffer(count: StemSeparatorModel.frameLength)

    /// Bytes of work buffers one pipeline holds, whatever the song length.
    nonisolated static var workBufferBytes: Int {
        let stems = StemSeparatorModel.stems.count
        let block = frames * bins * channels
        let floats = channels * segmentSamples            // input
            + 2 * channels * frames * spectrumBins        // spectrum
            + block * (stems + 2)                         // magnitudes, estimates, mask sum
            + stems * channels * segmentSamples           // overlap-add
        return floats * MemoryLayout<Float>.stride
    }

    nonisolated init(network: StemSeparatorNetwork) {
        self.network = network
        let block = Self.frames * Self.bins * Self.channels
        input = (0..<Self.channels).map { _ in StemSeparatorBuffer(count: Self.segmentSamples) }
        real = (0..<Self.channels).map { _ in StemSeparatorBuffer(count: Self.frames * Self.spectrumBins) }
        imaginary = (0..<Self.channels).map { _ in StemSeparatorBuffer(count: Self.frames * Self.spectrumBins) }
        magnitudes = StemSeparatorBuffer(count: block)
        estimates = (0..<StemSeparatorModel.stems.count).map { _ in StemSeparatorBuffer(count: block) }
        total = StemSeparatorBuffer(count: block)
        accumulators = (0..<StemSeparatorModel.stems.count * Self.channels).map { _ in
            StemSeparatorBuffer(count: Self.segmentSamples)
        }
    }

    /// Number of STFT frames for `sampleCount` samples of audio.
    nonisolated static func frameCount(sampleCount: Int) -> Int {
        (sampleCount + frameLength + hop - 1) / hop
    }

    /// Number of network segments for `sampleCount` samples of audio.
    nonisolated static func segmentCount(sampleCount: Int) -> Int {
        (frameCount(sampleCount: sampleCount) + frames - 1) / frames
    }

    /// Separates everything `source` delivers. `progress` receives strictly
    /// rising values that end with exactly one 1 (only the 1 when
    /// `expectedSampleCount` is unknown); `isCancelled` is polled between
    /// stems and segments.
    nonisolated func run(
        source: Source,
        sink: Sink,
        expectedSampleCount: Int? = nil,
        progress: ((Double) -> Void)? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> Statistics {
        let frameLength = Self.frameLength, hop = Self.hop, bins = Self.bins
        let frames = Self.frames, channels = Self.channels, spectrumBins = Self.spectrumBins
        let block = vDSP_Length(frames * bins * channels)

        var statistics = Statistics()
        for buffer in input + accumulators { buffer.clear() }
        maskedReal.clear()
        maskedImaginary.clear()

        let expectedSegments = expectedSampleCount.map { max(1, Self.segmentCount(sampleCount: $0)) }
        var lastProgress = 0.0
        func report(segment: Int, fraction: Double) {
            guard let progress, let expectedSegments else { return }
            // Short of 1 until the end: the expected length may be an estimate.
            let value = min(0.99, (Double(segment) + fraction) / Double(expectedSegments))
            if value > lastProgress {
                lastProgress = value
                progress(value)
            }
        }

        var samplesRead = 0
        var totalSamples: Int?
        var emitted = 0
        var segment = 0

        while true {
            if isCancelled() { throw CancellationError() }

            // 1. This segment's stretch of the padded signal.
            var clock = Self.now()
            let carried: Int
            if segment == 0 {
                carried = frameLength // the leading frame of zeros
            } else {
                carried = Self.overlap
                for buffer in input {
                    buffer.pointer.update(from: buffer.pointer + Self.segmentAdvance, count: carried)
                }
            }
            let wanted = Self.segmentSamples - carried
            var got = 0
            if totalSamples == nil {
                got = try source(input[0].pointer + carried, input[1].pointer + carried, wanted)
                guard got >= 0, got <= wanted else {
                    throw StemSeparator.Failure.internalInconsistency("the audio source returned \(got) of \(wanted) samples")
                }
                samplesRead += got
                if got < wanted { totalSamples = samplesRead }
            }
            if got < wanted {
                for buffer in input {
                    vDSP_vclr(buffer.pointer + carried + got, 1, vDSP_Length(wanted - got))
                }
            }
            statistics.readSeconds += Self.now() - clock
            if totalSamples == 0 { break }

            let totalFrames = totalSamples.map(Self.frameCount(sampleCount:))
            let liveFrames = totalFrames.map { min(frames, $0 - segment * frames) } ?? frames
            guard liveFrames > 0 else {
                throw StemSeparator.Failure.internalInconsistency("segment \(segment) has no frames")
            }

            // 2. STFT of the live frames; all-zero frames pad the segment.
            clock = Self.now()
            for channel in 0..<channels {
                let samples = input[channel].pointer
                let re = real[channel].pointer, im = imaginary[channel].pointer
                for f in 0..<liveFrames {
                    stft.forward(frame: samples + f * hop, real: re + f * spectrumBins, imaginary: im + f * spectrumBins)
                    var split = DSPSplitComplex(realp: re + f * spectrumBins, imagp: im + f * spectrumBins)
                    vDSP_zvabs(&split, 1, magnitudes.pointer + f * bins * channels + channel, vDSP_Stride(channels), vDSP_Length(bins))
                }
            }
            if liveFrames < frames {
                vDSP_vclr(magnitudes.pointer + liveFrames * bins * channels, 1,
                          vDSP_Length((frames - liveFrames) * bins * channels))
            }
            statistics.forwardSeconds += Self.now() - clock
            report(segment: segment, fraction: 0.05)

            // 3. The four U-Nets.
            clock = Self.now()
            let currentSegment = segment
            try network.estimate(
                magnitudes: UnsafeBufferPointer(magnitudes.buffer),
                frames: frames,
                bins: bins,
                into: estimates.map(\.buffer),
                stemFinished: { index in
                    if isCancelled() { throw CancellationError() }
                    report(segment: currentSegment, fraction: 0.05 + 0.8 * Double(index + 1) / Double(self.stemCount))
                })
            statistics.networkSeconds += Self.now() - clock

            // 4. Ratio masks, in place of the estimates.
            clock = Self.now()
            for (index, estimate) in estimates.enumerated() {
                vDSP_vsq(estimate.pointer, 1, estimate.pointer, 1, block)
                if index == 0 {
                    total.pointer.update(from: estimate.pointer, count: Int(block))
                } else {
                    vDSP_vadd(total.pointer, 1, estimate.pointer, 1, total.pointer, 1, block)
                }
            }
            var epsilon = StemSeparatorModel.maskEpsilon
            var share = Float(Double(StemSeparatorModel.maskEpsilon) / Double(stemCount))
            vDSP_vsadd(total.pointer, 1, &epsilon, total.pointer, 1, block)
            for estimate in estimates {
                vDSP_vsadd(estimate.pointer, 1, &share, estimate.pointer, 1, block)
                vDSP_vdiv(total.pointer, 1, estimate.pointer, 1, estimate.pointer, 1, block)
            }

            // 5. Masked spectra back to audio, overlap-added per stem.
            for stem in 0..<stemCount {
                let mask = estimates[stem].pointer
                for channel in 0..<channels {
                    let re = real[channel].pointer, im = imaginary[channel].pointer
                    let accumulator = accumulators[stem * channels + channel].pointer
                    for f in 0..<liveFrames {
                        let frameMask = mask + f * bins * channels + channel
                        // Bins above `bins` stay zero (`mask_extension: zeros`).
                        vDSP_vmul(re + f * spectrumBins, 1, frameMask, vDSP_Stride(channels), maskedReal.pointer, 1, vDSP_Length(bins))
                        vDSP_vmul(im + f * spectrumBins, 1, frameMask, vDSP_Stride(channels), maskedImaginary.pointer, 1, vDSP_Length(bins))
                        stft.inverse(real: maskedReal.pointer, imaginary: maskedImaginary.pointer, frame: frame.pointer)
                        vDSP_vadd(accumulator + f * hop, 1, frame.pointer, 1, accumulator + f * hop, 1, vDSP_Length(frameLength))
                    }
                }
            }
            statistics.inverseSeconds += Self.now() - clock
            report(segment: segment, fraction: 0.95)

            // 6. Everything before the next segment's first frame is final.
            clock = Self.now()
            let skipped = segment == 0 ? frameLength : 0
            var count = Self.segmentAdvance - skipped
            if let totalSamples { count = min(count, totalSamples - emitted) }
            for stem in 0..<stemCount {
                let left = accumulators[stem * channels].pointer + skipped
                let right = accumulators[stem * channels + 1].pointer + skipped
                if count > 0 {
                    var peak: Float = 0
                    var energy: Float = 0
                    for pointer in [left, right] {
                        vDSP_maxmgv(pointer, 1, &peak, vDSP_Length(count))
                        vDSP_svesq(pointer, 1, &energy, vDSP_Length(count))
                        guard energy.isFinite, peak.isFinite else {
                            throw StemSeparator.Failure.nonFiniteOutput(StemSeparatorModel.stems[stem])
                        }
                        statistics.peaks[stem] = max(statistics.peaks[stem], peak)
                        statistics.energies[stem] += Double(energy)
                    }
                    try sink(stem, left, right, count)
                }
                for channel in 0..<channels {
                    let accumulator = accumulators[stem * channels + channel].pointer
                    accumulator.update(from: accumulator + Self.segmentAdvance, count: Self.overlap)
                    vDSP_vclr(accumulator + Self.overlap, 1, vDSP_Length(Self.segmentAdvance))
                }
            }
            emitted += count
            statistics.writeSeconds += Self.now() - clock

            segment += 1
            statistics.segmentCount = segment
            report(segment: segment, fraction: 0)
            if let totalFrames, segment * frames >= totalFrames { break }
        }

        let sampleCount = totalSamples ?? samplesRead
        guard emitted == sampleCount else {
            throw StemSeparator.Failure.internalInconsistency("wrote \(emitted) of \(sampleCount) samples")
        }
        statistics.sampleCount = sampleCount
        if sampleCount > 0 { progress?(1) }
        return statistics
    }

    private nonisolated static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
    }
}
