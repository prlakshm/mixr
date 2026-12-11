import CoreML
import Foundation

nonisolated struct BeatTrackerResult {
    var beats: [Double]
    var downbeats: [Double]
    var grid: BarGrid
}

nonisolated enum BeatTrackerError: Error { case modelMissing, badOutput(String) }

/// Beats, downbeats and a constant-tempo bar grid from PCM, with the beat_this network (final0, MIT)
/// converted to Core ML. Everything around the network is Swift: resampling, log-mel, 1500-frame
/// chunking with a 6-frame border, peak picking and the bar-grid fit. No network access.
nonisolated final class BeatTracker {
    static let chunkFrames = 1500
    static let borderFrames = 6
    static let modelName = "BeatThis-w8"

    private let model: MLModel
    /// Run the network on one 1500-frame chunk at a time instead of on all chunks as one batch (less memory).
    /// On by default: same beats, downbeats and bars as the batch on every song measured, peak 641 MB against 1388 MB.
    var oneChunkAtATime = true

    /// `modelURL` may be a compiled .mlmodelc or a .mlpackage (compiled on load).
    init(modelURL: URL, computeUnits: MLComputeUnits = .all) throws {
        var url = modelURL
        let compiledHere = url.pathExtension != "mlmodelc"
        if compiledHere { url = try MLModel.compileModel(at: url) }
        // compileModel writes a 20 MB copy into the temporary folder on every call; it is not needed once loaded.
        defer { if compiledHere { try? FileManager.default.removeItem(at: url) } }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    convenience init(bundle: Bundle = .main, computeUnits: MLComputeUnits = .all) throws {
        guard let url = bundle.url(forResource: Self.modelName, withExtension: "mlmodelc")
                ?? bundle.url(forResource: Self.modelName, withExtension: "mlpackage") else { throw BeatTrackerError.modelMissing }
        try self.init(modelURL: url, computeUnits: computeUnits)
    }

    /// `channels`: one array (mono) or several (averaged), at any sample rate.
    func analyze(channels: [[Float]], sampleRate: Double) throws -> BeatTrackerResult {
        let mono = BeatTrackerDSP.mixToMono(channels)
        let resampled = BeatTrackerDSP.resample(mono, from: sampleRate)
        let mel = BeatTrackerDSP.logMel(resampled)
        return try analyze(mel: mel.values, frames: mel.frames)
    }

    /// From a log-mel spectrogram (frames x 128, row-major).
    func analyze(mel: [Float], frames: Int) throws -> BeatTrackerResult {
        let logits = try frameLogits(mel: mel, frames: frames)
        let picked = BeatTrackerPeaks.pick(beat: logits.beat, downbeat: logits.downbeat)
        return BeatTrackerResult(beats: picked.beats, downbeats: picked.downbeats,
                                 grid: BeatTrackerGrid.fit(downbeats: picked.downbeats))
    }

    /// Chunked network pass over the whole piece (beat_this `split_piece` and `aggregate_prediction`, keep-first).
    func frameLogits(mel: [Float], frames total: Int) throws -> (beat: [Float], downbeat: [Float]) {
        let size = Self.chunkFrames, border = Self.borderFrames, bins = BeatTrackerDSP.melCount
        guard total > 0 else { return ([], []) }
        var starts = Array(stride(from: -border, to: total - border, by: size - 2 * border))
        if total > size - 2 * border { starts[starts.count - 1] = total - (size - border) }

        func input(_ start: Int) throws -> MLFeatureProvider {
            let array = try MLMultiArray(shape: [1, NSNumber(value: size), NSNumber(value: bins)], dataType: .float32)
            let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: size * bins)
            pointer.initialize(repeating: 0, count: size * bins)   // zero padding: borders and short pieces
            let from = max(start, 0), to = min(start + size, total)
            if to > from {
                mel.withUnsafeBufferPointer { src in
                    (pointer + max(0, -start) * bins).update(from: src.baseAddress! + from * bins, count: (to - from) * bins)
                }
            }
            return try MLDictionaryFeatureProvider(dictionary: ["spectrogram": MLFeatureValue(multiArray: array)])
        }
        // All chunks in one batch keeps every chunk's activations alive at once; one chunk at a time holds one.
        let batch: MLBatchProvider? = oneChunkAtATime ? nil : try model.predictions(fromBatch: MLArrayBatchProvider(array: try starts.map(input)))

        func read(_ output: MLFeatureProvider, _ name: String) throws -> [Float] {
            guard let a = output.featureValue(for: name)?.multiArrayValue else { throw BeatTrackerError.badOutput(name) }
            let step = a.strides.last!.intValue
            if a.dataType == .float16 {
                let p = a.dataPointer.bindMemory(to: Float16.self, capacity: a.count)
                return (0..<size).map { Float(p[$0 * step]) }
            }
            let p = a.dataPointer.bindMemory(to: Float.self, capacity: a.count)
            return (0..<size).map { p[$0 * step] }
        }
        var beat = [Float](repeating: -1000, count: total), downbeat = beat
        // Later chunks first, so earlier chunks overwrite them where they overlap ("keep first").
        for index in stride(from: starts.count - 1, through: 0, by: -1) {
            let start = starts[index]
            let output = try batch?.features(at: index) ?? model.prediction(from: input(start))
            let b = try read(output, "beat"), d = try read(output, "downbeat")
            for i in border..<(size - border) {
                let frame = start + i
                if frame >= 0 && frame < total { beat[frame] = b[i]; downbeat[frame] = d[i] }
            }
        }
        return (beat, downbeat)
    }
}
