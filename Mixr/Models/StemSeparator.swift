import AVFoundation
import Accelerate
import Foundation

// MARK: - Stem Separation
//
// Splits one song into vocals, drums, bass and other, on device, with
// Deezer's Spleeter `4stems-16kHz` model (MIT). The Python reference is
// `spleeter.separator.Separator('spleeter:4stems-16kHz').separate()`;
// `Scripts/run_stem_tests.sh` measures this port against it.
//
//   StemSeparator            this file: the async entry point, file in,
//                            four stem files out
//   StemSeparationPipeline   framing, masks, overlap-add, one segment at a time
//   StemSeparatorSTFT        the transform pair (vDSP)
//   StemSeparatorNetwork     the four U-Nets on the GPU (Metal Performance
//                            Shaders Graph); StemSeparatorNetworkCPU has the
//                            same networks on the CPU (Accelerate)
//   StemSeparatorWeights     the weight files in the bundle
//
// Nothing in the app calls this yet.

nonisolated enum StemSeparator {

    nonisolated enum Stem: String, CaseIterable, Codable, Sendable {
        case vocals, drums, bass, other

        /// Name of this stem's file inside the output directory.
        nonisolated var fileName: String { "\(rawValue).wav" }
    }

    nonisolated enum SampleFormat: String, Sendable {
        /// 16-bit PCM, clipped at full scale: what the Python reference
        /// runner writes (`soundfile`, `PCM_16`).
        case pcm16
        /// 32-bit float, unclipped.
        case float32
    }

    /// Which code computes the four networks. Both are float32 and are held
    /// to the same TensorFlow fixtures by the tests.
    nonisolated enum Executor: String, Sendable {
        /// The GPU where Metal Performance Shaders Graph can run, the CPU
        /// elsewhere (the iOS Simulator, or no Metal device).
        case automatic
        /// Metal Performance Shaders Graph. Throws in the iOS Simulator.
        case gpu
        /// Accelerate matrix products.
        case cpu
    }

    nonisolated struct Options: Sendable {
        var sampleFormat: SampleFormat
        /// Folder holding `StemSeparatorWeights.json` and the four weight
        /// files. `nil` means the app bundle.
        var weightsDirectory: URL?
        /// Hash every weight file against the manifest before using it.
        var verifyWeightChecksums: Bool
        var executor: Executor

        nonisolated init(
            sampleFormat: SampleFormat = .pcm16,
            weightsDirectory: URL? = nil,
            verifyWeightChecksums: Bool = false,
            executor: Executor = .automatic
        ) {
            self.sampleFormat = sampleFormat
            self.weightsDirectory = weightsDirectory
            self.verifyWeightChecksums = verifyWeightChecksums
            self.executor = executor
        }
    }

    nonisolated struct Output: Sendable {
        /// The four stem files: 44.1 kHz stereo WAV, as long as the input.
        let files: [Stem: URL]
        let sampleRate: Int
        /// Stereo sample frames in the input and in every stem.
        let sampleCount: Int
        /// Largest absolute sample of each stem before any clipping.
        let peaks: [Stem: Float]
        /// Samples that hit full scale in a `pcm16` file (always 0 for `float32`).
        let clippedSamples: [Stem: Int]
        /// Which executor ran the networks.
        let network: String
        /// Seconds spent loading weights and compiling the networks.
        let loadSeconds: Double
        /// Seconds from call to return.
        let totalSeconds: Double
        let statistics: StemSeparationPipeline.Statistics
    }

    nonisolated enum Failure: Error, CustomStringConvertible {
        case weightsNotFound
        case unreadableAudio(URL, String)
        case emptyAudio(URL)
        case cannotWrite(URL, String)
        case nonFiniteOutput(Stem)
        case internalInconsistency(String)

        var description: String {
            switch self {
            case .weightsNotFound: return "The stem separator's weight files are not in the app bundle"
            case .unreadableAudio(let url, let why): return "Cannot read \(url.lastPathComponent): \(why)"
            case .emptyAudio(let url): return "\(url.lastPathComponent) contains no audio"
            case .cannotWrite(let url, let why): return "Cannot write \(url.lastPathComponent): \(why)"
            case .nonFiniteOutput(let stem): return "The \(stem.rawValue) stem came out non-finite"
            case .internalInconsistency(let what): return "Stem separator: \(what)"
            }
        }
    }

    /// Separates `audioFile` into four files in `directory`
    /// (`vocals.wav`, `drums.wav`, `bass.wav`, `other.wav`).
    ///
    /// The audio is decoded with AVFoundation to 44.1 kHz stereo; mono is
    /// doubled and extra channels dropped, as Spleeter does. The work runs
    /// on a background task whatever actor calls this. `progress` receives
    /// strictly rising values that end with 1, on that background task.
    /// Cancelling the calling task stops the work within one stem of one
    /// segment and throws `CancellationError`; existing stem files in
    /// `directory` are only replaced when the separation finishes.
    ///
    /// Stems can exceed full scale even when the song does not. The default
    /// 16-bit files clip there, exactly as the Python reference's files do,
    /// and `Output.clippedSamples` says how often; `.float32` keeps them.
    nonisolated static func separate(
        audioFile: URL,
        into directory: URL,
        options: Options = Options(),
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Output {
        let task = Task.detached(priority: .userInitiated) {
            try separateBlocking(
                audioFile: audioFile, into: directory, options: options,
                progress: progress, isCancelled: { Task.isCancelled })
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The same work on the calling thread. Never call this on the main thread.
    nonisolated static func separateBlocking(
        audioFile: URL,
        into directory: URL,
        options: Options = Options(),
        progress: ((Double) -> Void)? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> Output {
        let started = uptime()
        if isCancelled() { throw CancellationError() }
        guard let weightsDirectory = options.weightsDirectory ?? StemSeparatorWeights.bundledDirectory() else {
            throw Failure.weightsNotFound
        }
        let weights = try StemSeparatorWeights(directory: weightsDirectory)
        let reader = try StemSeparatorAudioReader(url: audioFile)
        // Nothing to separate: say so before the networks are loaded.
        guard reader.estimatedSampleCount > 0 else { throw Failure.emptyAudio(audioFile) }
        let network = try preparedNetwork(weights: weights, options: options, isCancelled: isCancelled)
        let loadSeconds = uptime() - started

        let stems = StemSeparatorModel.stems
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw Failure.cannotWrite(directory, error.localizedDescription)
        }
        // Stems are written beside their final names and moved into place
        // at the end, so a cancelled run leaves earlier stems untouched.
        let partials = stems.map { directory.appendingPathComponent("\($0.fileName).partial") }
        var writers: [StemSeparatorWAVWriter] = []
        do {
            for url in partials {
                writers.append(try StemSeparatorWAVWriter(url: url, sampleFormat: options.sampleFormat))
            }
            let pipeline = StemSeparationPipeline(network: network)
            let statistics = try pipeline.run(
                source: { left, right, capacity in
                    try reader.read(left: left, right: right, capacity: capacity)
                },
                sink: { stem, left, right, count in
                    try writers[stem].append(left: left, right: right, count: count)
                },
                expectedSampleCount: reader.estimatedSampleCount,
                progress: progress,
                isCancelled: isCancelled)
            guard statistics.sampleCount > 0 else { throw Failure.emptyAudio(audioFile) }
            for writer in writers { try writer.finish() }

            var files: [Stem: URL] = [:]
            var peaks: [Stem: Float] = [:]
            var clipped: [Stem: Int] = [:]
            for (index, stem) in stems.enumerated() {
                let destination = directory.appendingPathComponent(stem.fileName)
                do {
                    if manager.fileExists(atPath: destination.path) {
                        try manager.removeItem(at: destination)
                    }
                    try manager.moveItem(at: partials[index], to: destination)
                } catch {
                    throw Failure.cannotWrite(destination, error.localizedDescription)
                }
                files[stem] = destination
                peaks[stem] = statistics.peaks[index]
                clipped[stem] = writers[index].clippedSamples
            }
            return Output(
                files: files,
                sampleRate: StemSeparatorModel.sampleRate,
                sampleCount: statistics.sampleCount,
                peaks: peaks,
                clippedSamples: clipped,
                network: network.summary,
                loadSeconds: loadSeconds,
                totalSeconds: uptime() - started,
                statistics: statistics)
        } catch {
            for writer in writers { writer.abandon() }
            for url in partials { try? manager.removeItem(at: url) }
            throw error
        }
    }

    /// The executor `options` asks for, with its weights loaded.
    private nonisolated static func preparedNetwork(
        weights: StemSeparatorWeights, options: Options, isCancelled: () -> Bool
    ) throws -> StemSeparatorNetwork {
        let frames = StemSeparatorModel.segmentFrames
        let bins = StemSeparatorModel.frequencyBins
        let onGPU: Bool
        switch options.executor {
        case .automatic: onGPU = StemSeparatorMPSGraphNetwork.isSupported
        case .gpu: onGPU = true
        case .cpu: onGPU = false
        }
        if onGPU {
            let network = try StemSeparatorMPSGraphNetwork(
                weights: weights, verifyChecksums: options.verifyWeightChecksums)
            try network.prepare(
                frames: frames, bins: bins,
                stemPrepared: { _ in if isCancelled() { throw CancellationError() } })
            return network
        }
        let network = StemSeparatorAccelerateNetwork(
            weights: weights, verifyChecksums: options.verifyWeightChecksums)
        try network.prepare(
            frames: frames, bins: bins,
            stemPrepared: { _ in if isCancelled() { throw CancellationError() } })
        return network
    }

    private nonisolated static func uptime() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
    }
}

// MARK: - Decoding

/// Pulls a local audio file as 44.1 kHz stereo float, a chunk at a time.
nonisolated final class StemSeparatorAudioReader {

    /// Length at 44.1 kHz as the file's header states it (the decoder may
    /// deliver a few samples more or fewer for compressed files).
    let estimatedSampleCount: Int
    let sourceSampleRate: Double
    let sourceChannelCount: Int

    private static let chunkFrames: AVAudioFrameCount = 32_768

    private let url: URL
    private let file: AVAudioFile
    private let fileBuffer: AVAudioPCMBuffer
    private let converter: AVAudioConverter?
    private let convertedBuffer: AVAudioPCMBuffer?
    private var pendingOffset = 0
    private var pendingCount = 0
    private var fileEnded = false
    private var ended = false

    nonisolated init(url: URL) throws {
        self.url = url
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw StemSeparator.Failure.unreadableAudio(url, error.localizedDescription)
        }
        // AVAudioFile decodes to deinterleaved float32 at the file's rate.
        let format = file.processingFormat
        sourceSampleRate = format.sampleRate
        sourceChannelCount = Int(format.channelCount)
        guard sourceSampleRate > 0, sourceChannelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunkFrames)
        else {
            throw StemSeparator.Failure.unreadableAudio(url, "unsupported audio format")
        }
        fileBuffer = buffer
        let target = Double(StemSeparatorModel.sampleRate)
        estimatedSampleCount = Int((Double(file.length) * target / sourceSampleRate).rounded())

        if sourceSampleRate == target {
            converter = nil
            convertedBuffer = nil
        } else {
            // Resample only; channels are mapped afterwards.
            let resampled: AVAudioFormat?
            if sourceChannelCount <= 2 {
                resampled = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: target,
                    channels: format.channelCount, interleaved: false)
            } else if let layout = format.channelLayout {
                resampled = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: target,
                    interleaved: false, channelLayout: layout)
            } else {
                resampled = nil
            }
            guard let resampled,
                  let converter = AVAudioConverter(from: format, to: resampled),
                  let output = AVAudioPCMBuffer(pcmFormat: resampled, frameCapacity: Self.chunkFrames)
            else {
                throw StemSeparator.Failure.unreadableAudio(url, "cannot resample \(sourceSampleRate) Hz audio")
            }
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            self.converter = converter
            convertedBuffer = output
        }
    }

    /// Writes up to `capacity` samples; fewer only when the file has ended.
    nonisolated func read(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, capacity: Int
    ) throws -> Int {
        var written = 0
        while written < capacity {
            if pendingCount == 0 {
                if ended { break }
                try refill()
                continue
            }
            let current = convertedBuffer ?? fileBuffer
            guard let channels = current.floatChannelData else {
                throw StemSeparator.Failure.unreadableAudio(url, "decoder returned no float samples")
            }
            let count = min(pendingCount, capacity - written)
            // Mono is doubled, channels beyond the second are dropped
            // (`spleeter.audio.convertor.to_stereo`).
            let second = sourceChannelCount > 1 ? 1 : 0
            (left + written).update(from: channels[0] + pendingOffset, count: count)
            (right + written).update(from: channels[second] + pendingOffset, count: count)
            pendingOffset += count
            pendingCount -= count
            written += count
        }
        return written
    }

    private nonisolated func readFile() throws {
        fileBuffer.frameLength = 0
        guard !fileEnded else { return }
        do {
            try file.read(into: fileBuffer, frameCount: Self.chunkFrames)
        } catch {
            // AVAudioFile reports reading at the end of some files as an error.
            guard file.framePosition >= file.length else {
                throw StemSeparator.Failure.unreadableAudio(url, error.localizedDescription)
            }
            fileBuffer.frameLength = 0
        }
        if fileBuffer.frameLength == 0 { fileEnded = true }
    }

    private nonisolated func refill() throws {
        pendingOffset = 0
        guard let converter, let convertedBuffer else {
            try readFile()
            pendingCount = Int(fileBuffer.frameLength)
            if fileEnded { ended = true }
            return
        }
        convertedBuffer.frameLength = 0
        var readError: Error?
        var conversionError: NSError?
        let status = converter.convert(to: convertedBuffer, error: &conversionError) { _, inputStatus in
            do {
                try self.readFile()
            } catch {
                readError = error
                self.fileEnded = true
            }
            if self.fileEnded {
                inputStatus.pointee = .endOfStream
                return nil
            }
            inputStatus.pointee = .haveData
            return self.fileBuffer
        }
        if let readError { throw readError }
        pendingCount = Int(convertedBuffer.frameLength)
        switch status {
        case .haveData, .inputRanDry:
            // Nothing came out and nothing more can go in: that is the end.
            if pendingCount == 0, fileEnded { ended = true }
        case .endOfStream:
            ended = true
        case .error:
            throw StemSeparator.Failure.unreadableAudio(
                url, conversionError?.localizedDescription ?? "sample rate conversion failed")
        @unknown default:
            throw StemSeparator.Failure.unreadableAudio(url, "sample rate conversion failed")
        }
    }
}

// MARK: - Writing

/// Appends stereo float samples to a WAV file and fixes the header at the end.
nonisolated final class StemSeparatorWAVWriter {

    let url: URL
    let sampleFormat: StemSeparator.SampleFormat
    private(set) var frameCount = 0
    /// Samples at or beyond full scale, which a 16-bit file cannot hold.
    private(set) var clippedSamples = 0

    private static let blockFrames = 16_384
    private static let channels = StemSeparatorModel.channels

    private var handle: FileHandle?
    private var interleaved = [Float](repeating: 0, count: blockFrames * channels)
    private var integers = [Int16](repeating: 0, count: blockFrames * channels)

    nonisolated init(url: URL, sampleFormat: StemSeparator.SampleFormat) throws {
        self.url = url
        self.sampleFormat = sampleFormat
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) { try? manager.removeItem(at: url) }
        guard manager.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url)
        else { throw StemSeparator.Failure.cannotWrite(url, "cannot create the file") }
        self.handle = handle
        try write(header(frames: 0))
    }

    nonisolated func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) throws {
        let channels = Self.channels
        var done = 0
        while done < count {
            let frames = min(Self.blockFrames, count - done)
            let samples = vDSP_Length(frames * channels)
            var scale: Float = sampleFormat == .pcm16 ? 32_768 : 1
            let data: Data = interleaved.withUnsafeMutableBufferPointer { mixed in
                let base = mixed.baseAddress!
                vDSP_vsmul(left + done, 1, &scale, base, vDSP_Stride(channels), vDSP_Length(frames))
                vDSP_vsmul(right + done, 1, &scale, base + 1, vDSP_Stride(channels), vDSP_Length(frames))
                guard sampleFormat == .pcm16 else {
                    return Data(buffer: UnsafeBufferPointer(start: base, count: Int(samples)))
                }
                // libsndfile's float → PCM_16 with clipping, as python-soundfile
                // writes it: round(x · 32768), held inside −32768 … 32767.
                var low: Float = -32_768, high: Float = 32_767
                var below: vDSP_Length = 0, above: vDSP_Length = 0
                vDSP_vclipc(base, 1, &low, &high, base, 1, samples, &below, &above)
                clippedSamples += Int(below + above)
                return integers.withUnsafeMutableBufferPointer { whole in
                    vDSP_vfixr16(base, 1, whole.baseAddress!, 1, samples)
                    return Data(buffer: UnsafeBufferPointer(start: whole.baseAddress!, count: Int(samples)))
                }
            }
            try write(data)
            done += frames
        }
        frameCount += count
    }

    /// Writes the final header and closes the file.
    nonisolated func finish() throws {
        guard let handle else { return }
        do {
            try handle.seek(toOffset: 0)
        } catch {
            throw StemSeparator.Failure.cannotWrite(url, error.localizedDescription)
        }
        try write(header(frames: frameCount))
        try? handle.close()
        self.handle = nil
    }

    /// Closes the file without finishing it; the caller removes it.
    nonisolated func abandon() {
        try? handle?.close()
        handle = nil
    }

    private nonisolated func write(_ data: Data) throws {
        guard let handle else { throw StemSeparator.Failure.cannotWrite(url, "the file is closed") }
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw StemSeparator.Failure.cannotWrite(url, error.localizedDescription)
        }
    }

    private nonisolated func header(frames: Int) throws -> Data {
        let channels = Self.channels
        let bytesPerSample = sampleFormat == .pcm16 ? 2 : 4
        let blockAlign = channels * bytesPerSample
        let dataBytes = frames * blockAlign
        let isFloat = sampleFormat == .float32
        // Float WAV carries an 18-byte format chunk and a `fact` chunk.
        let formatBytes = isFloat ? 18 : 16
        let riffBytes = 4 + (8 + formatBytes) + (isFloat ? 12 : 0) + (8 + dataBytes)
        guard riffBytes <= Int(UInt32.max) else {
            throw StemSeparator.Failure.cannotWrite(url, "longer than a WAV file can hold")
        }
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: Array(value.utf8)) }
        func u16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        func u32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(riffBytes); text("WAVE")
        text("fmt "); u32(formatBytes)
        u16(isFloat ? 3 : 1)
        u16(channels)
        u32(StemSeparatorModel.sampleRate)
        u32(StemSeparatorModel.sampleRate * blockAlign)
        u16(blockAlign)
        u16(bytesPerSample * 8)
        if isFloat {
            u16(0)
            text("fact"); u32(4); u32(frames)
        }
        text("data"); u32(dataBytes)
        return data
    }
}
