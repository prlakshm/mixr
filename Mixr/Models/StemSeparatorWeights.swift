import Accelerate
import CryptoKit
import Foundation

// MARK: - Stem Separation: Model Constants and Weight Files
//
// The model is Deezer's Spleeter `4stems-16kHz` (MIT licence, see
// `Mixr/Resources/StemSeparation/LICENSE-Spleeter.txt`): four U-Nets that
// each estimate one stem's magnitude spectrogram from the mix.
//
// The weights ship as four files, one per stem, written by
// `Scripts/export_stem_weights.py` straight from the TensorFlow checkpoint:
// every tensor is one checkpoint variable in TensorFlow's own element
// order. The seven large kernels are float16, everything small (biases,
// batch-norm vectors, small kernels) is float32. Nothing is folded in the
// file; `foldBatchNorm` below turns the stored batch-norm statistics into
// the per-channel scale and offset the network runs with, and the tests
// check that against TensorFlow's unfolded batch normalisation.

/// Constants of Spleeter's `4stems-16kHz` configuration
/// (`spleeter/resources/4stems-16kHz.json`, `spleeter/model/__init__.py`).
nonisolated enum StemSeparatorModel {
    static let sampleRate = 44_100
    static let channels = 2
    /// STFT frame, hop and bin count (`frame_length`, `frame_step`).
    static let frameLength = 4096
    static let frameStep = 1024
    static let spectrumBins = 2049
    /// The network sees `T` frames of the lowest `F` bins at a time.
    static let segmentFrames = 512
    static let frequencyBins = 1536
    /// Six stride-2 stages: frames and bins must be multiples of 64.
    static let sizeMultiple = 64
    /// `EstimatorSpecBuilder.EPSILON`.
    static let maskEpsilon: Float = 1e-10
    /// `EstimatorSpecBuilder.WINDOW_COMPENSATION_FACTOR`.
    static let windowCompensation = 2.0 / 3.0
    /// Stems in the order the model lists them (`instrument_list`).
    static let stems: [StemSeparator.Stem] = [.vocals, .drums, .bass, .other]
}

nonisolated enum StemSeparatorWeightsError: Error, CustomStringConvertible {
    case missing(String)
    case malformed(String)

    var description: String {
        switch self {
        case .missing(let what): return "Stem separator weights missing: \(what)"
        case .malformed(let what): return "Stem separator weights malformed: \(what)"
        }
    }
}

/// The weight files on disk. Tensors are read one stem at a time so the
/// four stems' float32 copies never sit in memory together.
nonisolated struct StemSeparatorWeights: Sendable {

    nonisolated struct Tensor: Sendable {
        var shape: [Int]
        var values: [Float]

        nonisolated init(shape: [Int], values: [Float]) {
            self.shape = shape
            self.values = values
        }
    }

    /// One stem's tensors, widened to float32.
    nonisolated struct Network: Sendable {
        let stem: StemSeparator.Stem
        let batchNormEpsilon: Double
        fileprivate let tensors: [String: Tensor]

        nonisolated func tensor(_ name: String, shape expected: [Int]? = nil) throws -> Tensor {
            guard let tensor = tensors[name] else {
                throw StemSeparatorWeightsError.missing("\(stem.rawValue)/\(name)")
            }
            if let expected, tensor.shape != expected {
                throw StemSeparatorWeightsError.malformed(
                    "\(stem.rawValue)/\(name) has shape \(tensor.shape), expected \(expected)")
            }
            return tensor
        }

        /// Scale and offset of the batch norm stored under `prefix`
        /// (`enc1` … `enc5`, `dec1` … `dec6`).
        nonisolated func foldedBatchNorm(_ prefix: String) throws -> (scale: [Float], offset: [Float]) {
            let gamma = try tensor("\(prefix).bn.gamma")
            let count = gamma.values.count
            return StemSeparatorWeights.foldBatchNorm(
                gamma: gamma.values,
                beta: try tensor("\(prefix).bn.beta", shape: [count]).values,
                mean: try tensor("\(prefix).bn.mean", shape: [count]).values,
                variance: try tensor("\(prefix).bn.variance", shape: [count]).values,
                epsilon: batchNormEpsilon)
        }
    }

    static let manifestName = "StemSeparatorWeights.json"

    let directory: URL
    /// Batch-norm epsilon of the Keras layers the checkpoint was trained with.
    let batchNormEpsilon: Double
    private let manifest: Manifest

    /// Weight files in the app bundle (resources land flat in the bundle root).
    nonisolated static func bundledDirectory(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "StemSeparatorWeights", withExtension: "json")?
            .deletingLastPathComponent()
    }

    /// Reads and checks the manifest. Tensor data is read by `network(for:)`.
    nonisolated init(directory: URL) throws {
        let url = directory.appendingPathComponent(Self.manifestName)
        guard let data = try? Data(contentsOf: url) else {
            throw StemSeparatorWeightsError.missing(url.path)
        }
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: data)
        } catch {
            throw StemSeparatorWeightsError.malformed("\(Self.manifestName): \(error)")
        }
        guard manifest.format == "mixr.stem-weights.v1", manifest.byteOrder == "little" else {
            throw StemSeparatorWeightsError.malformed("unknown format \(manifest.format)")
        }
        let model = manifest.model
        guard model.sampleRate == StemSeparatorModel.sampleRate,
              model.frameLength == StemSeparatorModel.frameLength,
              model.frameStep == StemSeparatorModel.frameStep,
              model.segmentFrames == StemSeparatorModel.segmentFrames,
              model.frequencyBins == StemSeparatorModel.frequencyBins,
              model.channels == StemSeparatorModel.channels,
              model.separationExponent == 2,
              model.maskExtension == "zeros",
              model.activation == "ELU"
        else {
            throw StemSeparatorWeightsError.malformed("the manifest describes a different model")
        }
        guard manifest.instruments.map(\.name) == StemSeparatorModel.stems.map(\.rawValue) else {
            throw StemSeparatorWeightsError.malformed("stems are not vocals, drums, bass, other")
        }
        self.directory = directory
        self.batchNormEpsilon = model.batchNormEpsilon
        self.manifest = manifest
    }

    /// Size on disk of each stem's weight file, as the manifest states it.
    nonisolated var fileByteCounts: [StemSeparator.Stem: Int] {
        var out: [StemSeparator.Stem: Int] = [:]
        for (stem, entry) in zip(StemSeparatorModel.stems, manifest.instruments) {
            out[stem] = entry.byteCount
        }
        return out
    }

    /// Reads one stem's weight file and widens it to float32.
    /// `verifyChecksum` also hashes the file against the manifest's SHA-256.
    nonisolated func network(for stem: StemSeparator.Stem, verifyChecksum: Bool = false) throws -> Network {
        guard let index = StemSeparatorModel.stems.firstIndex(of: stem) else {
            throw StemSeparatorWeightsError.missing(stem.rawValue)
        }
        let entry = manifest.instruments[index]
        let url = directory.appendingPathComponent(entry.file)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw StemSeparatorWeightsError.missing(url.path)
        }
        guard data.count == entry.byteCount else {
            throw StemSeparatorWeightsError.malformed(
                "\(entry.file) is \(data.count) bytes, the manifest says \(entry.byteCount)")
        }
        if verifyChecksum {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == entry.sha256 else {
                throw StemSeparatorWeightsError.malformed("\(entry.file) does not match its SHA-256")
            }
        }
        var tensors: [String: Tensor] = [:]
        tensors.reserveCapacity(entry.tensors.count)
        for item in entry.tensors {
            let width: Int
            switch item.dtype {
            case "float16": width = 2
            case "float32": width = 4
            default:
                throw StemSeparatorWeightsError.malformed("\(item.name): unknown dtype \(item.dtype)")
            }
            guard item.count > 0,
                  item.shape.reduce(1, *) == item.count,
                  item.offset >= 0,
                  item.offset + width * item.count <= data.count
            else {
                throw StemSeparatorWeightsError.malformed("\(entry.file)/\(item.name): bad extent")
            }
            var values = [Float](repeating: 0, count: item.count)
            data.withUnsafeBytes { raw in
                let source = raw.baseAddress!.advanced(by: item.offset)
                values.withUnsafeMutableBytes { destination in
                    if width == 4 {
                        destination.copyMemory(from: UnsafeRawBufferPointer(start: source, count: 4 * item.count))
                    } else {
                        var half = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: source),
                            height: 1, width: vImagePixelCount(item.count), rowBytes: 2 * item.count)
                        var full = vImage_Buffer(
                            data: destination.baseAddress!,
                            height: 1, width: vImagePixelCount(item.count), rowBytes: 4 * item.count)
                        vImageConvert_Planar16FtoPlanarF(&half, &full, vImage_Flags(kvImageNoFlags))
                    }
                }
            }
            tensors[item.name] = Tensor(shape: item.shape, values: values)
        }
        return Network(stem: stem, batchNormEpsilon: batchNormEpsilon, tensors: tensors)
    }

    /// Inference batch normalisation as one multiply and one add per channel:
    /// `gamma * (x - mean) / sqrt(variance + epsilon) + beta == x * scale + offset`.
    nonisolated static func foldBatchNorm(
        gamma: [Float], beta: [Float], mean: [Float], variance: [Float], epsilon: Double
    ) -> (scale: [Float], offset: [Float]) {
        var scale = [Float](repeating: 0, count: gamma.count)
        var offset = [Float](repeating: 0, count: gamma.count)
        for i in 0..<gamma.count {
            let s = Double(gamma[i]) / (Double(variance[i]) + epsilon).squareRoot()
            scale[i] = Float(s)
            offset[i] = Float(Double(beta[i]) - Double(mean[i]) * s)
        }
        return (scale, offset)
    }

    // MARK: Manifest (`StemSeparatorWeights.json`)

    private nonisolated struct Manifest: Decodable, Sendable {
        nonisolated struct Model: Decodable, Sendable {
            let sampleRate: Int
            let frameLength: Int
            let frameStep: Int
            let segmentFrames: Int
            let frequencyBins: Int
            let channels: Int
            let separationExponent: Int
            let maskExtension: String
            let activation: String
            let batchNormEpsilon: Double
        }

        nonisolated struct Entry: Decodable, Sendable {
            let name: String
            let dtype: String
            let shape: [Int]
            let offset: Int
            let count: Int
        }

        nonisolated struct Instrument: Decodable, Sendable {
            let name: String
            let file: String
            let byteCount: Int
            let sha256: String
            let tensors: [Entry]
        }

        let format: String
        let byteOrder: String
        let model: Model
        let instruments: [Instrument]
    }
}
