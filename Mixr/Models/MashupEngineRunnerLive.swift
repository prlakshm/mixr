import AVFoundation
import CoreML
import Foundation

// MARK: - The on-device stages of the mashup engine runner
//
// Stem separation (Spleeter, StemSeparator) and the beat tracker (beat_this on Core ML, BeatTracker), as the closures
// MashupEngineRunner takes. Kept apart from MashupEngineRunner.swift so the runner's tests do not need the two models.

nonisolated struct MashupLiveStageConfig: Sendable {
    /// nil: the app bundle.
    var stemWeightsDirectory: URL? = nil
    /// The .mlpackage or .mlmodelc; nil: the app bundle.
    var beatModelURL: URL? = nil
    /// The stem files' sample format. 16-bit is what the Python reference writes (and clips at full scale).
    var stemFormat: StemSeparator.SampleFormat = .pcm16
    var stemExecutor: StemSeparator.Executor = .automatic
    var beatComputeUnits: MLComputeUnits = .all
}

nonisolated extension MashupEngineStages {
    /// Separation and beat tracking on the device; analyzer, planner, renderer and gate as `core`.
    static func live(_ config: MashupLiveStageConfig = MashupLiveStageConfig()) -> MashupEngineStages {
        var stages = MashupEngineStages.core
        stages.separate = { audio, directory, progress, isCancelled in
            let options = StemSeparator.Options(sampleFormat: config.stemFormat, weightsDirectory: config.stemWeightsDirectory, executor: config.stemExecutor)
            _ = try StemSeparator.separateBlocking(audioFile: audio, into: directory, options: options, progress: progress, isCancelled: isCancelled)
        }
        let tracker = LazyBeatTracker(config)
        stages.barStarts = { audio, isCancelled in
            let decoded = try decode(audio, isCancelled: isCancelled)
            if isCancelled() { throw CancellationError() }
            return try tracker.get().analyze(channels: decoded.channels, sampleRate: decoded.sampleRate).grid.bars
        }
        return stages
    }

    /// Every channel of a file AVFoundation reads, at the file's own rate (the beat tracker resamples).
    private static func decode(_ url: URL, isCancelled: () -> Bool) throws -> (channels: [[Float]], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let chunk: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { throw MashupEngineStages.Unavailable(what: "an audio buffer") }
        var channels = [[Float]](repeating: [], count: Int(format.channelCount))
        for c in channels.indices { channels[c].reserveCapacity(Int(file.length)) }
        while file.framePosition < file.length {
            if isCancelled() { throw CancellationError() }
            try file.read(into: buffer, frameCount: chunk)
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            for c in channels.indices { channels[c].append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![c], count: count)) }
        }
        return (channels, format.sampleRate)
    }
}

/// The tracker is created on first use (an .mlpackage is compiled when loaded) and shared by both songs of a run.
private nonisolated final class LazyBeatTracker: @unchecked Sendable {
    private let config: MashupLiveStageConfig
    private let lock = NSLock()
    private var tracker: BeatTracker?

    init(_ config: MashupLiveStageConfig) { self.config = config }

    func get() throws -> BeatTracker {
        lock.lock(); defer { lock.unlock() }
        if let tracker { return tracker }
        let made = try config.beatModelURL.map { try BeatTracker(modelURL: $0, computeUnits: config.beatComputeUnits) }
            ?? BeatTracker(bundle: .main, computeUnits: config.beatComputeUnits)
        tracker = made
        return made
    }
}
