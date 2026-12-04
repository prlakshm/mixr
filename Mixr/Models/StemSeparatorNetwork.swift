import Foundation
import Metal
import MetalPerformanceShadersGraph

// MARK: - Stem Separation: U-Nets on Metal Performance Shaders Graph
//
// `spleeter/model/functions/unet.py`, `apply_unet`, in inference, once per
// stem (data is [1, frames, bins, channels], float32 throughout):
//
//   encoder ×6   5×5 stride-2 convolution → batch norm → ELU
//   decoder ×6   5×5 stride-2 transposed convolution → ELU → batch norm
//                → concatenate after the matching encoder output
//   output       4×4 dilation-2 convolution → sigmoid → × input
//
// Three details of the reference that are easy to get wrong:
//   • the skip connections, and the decoder's first input, are the RAW
//     convolution outputs, before batch norm and ELU (the batch norm after
//     the sixth convolution is computed and thrown away);
//   • in the decoder the batch norm comes AFTER the activation;
//   • dropout is the identity in inference.
//
// Padding is written out explicitly instead of relying on a "same" mode:
// TensorFlow pads a 5×5 stride-2 convolution over an even-sized input with
// 1 before and 2 after, crops its transposed twin the same way, and pads the
// 4×4 dilation-2 convolution (effective size 7) with 3 and 3. The layer
// tests compare each of these against Keras and show the mirrored padding
// failing.

nonisolated enum StemSeparatorNetworkError: Error, CustomStringConvertible {
    case noMetalDevice
    case graphUnavailableInSimulator
    case unsupportedSize(frames: Int, bins: Int)
    case graph(String)

    var description: String {
        switch self {
        case .noMetalDevice: return "Stem separation needs a Metal device"
        case .graphUnavailableInSimulator:
            return "Metal Performance Shaders Graph does not run in the iOS Simulator; use the CPU executor"
        case .unsupportedSize(let frames, let bins):
            return "Stem separator network: \(frames)×\(bins) is not a multiple of 64 in both directions"
        case .graph(let what): return "Stem separator network: \(what)"
        }
    }
}

/// The graph pieces the U-Net is assembled from. Kept separate so the tests
/// can run each one alone against TensorFlow.
nonisolated enum StemSeparatorGraphLayers {

    static func constant(_ graph: MPSGraph, _ values: [Float], shape: [Int]) -> MPSGraphTensor {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return graph.constant(data, shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
    }

    private static func descriptor(
        stride: Int, dilation: Int, before: Int, after: Int
    ) -> MPSGraphConvolution2DOpDescriptor {
        // Stride, dilation and padding are the same along time and frequency.
        MPSGraphConvolution2DOpDescriptor(
            strideInX: stride, strideInY: stride,
            dilationRateInX: dilation, dilationRateInY: dilation,
            groups: 1,
            paddingLeft: before, paddingRight: after, paddingTop: before, paddingBottom: after,
            paddingStyle: .explicit,
            dataLayout: .NHWC,
            weightsLayout: .HWIO)!
    }

    private static func addBias(_ graph: MPSGraph, _ tensor: MPSGraphTensor, _ bias: [Float]) -> MPSGraphTensor {
        graph.addition(tensor, constant(graph, bias, shape: [bias.count]), name: nil)
    }

    /// Keras `Conv2D(filters, (5, 5), strides=(2, 2), padding="same")` on an
    /// even-sized input. `kernel` is [5, 5, in, out]. `padding` is exposed
    /// for the tests' negative control only.
    static func stridedConvolution(
        _ graph: MPSGraph, _ input: MPSGraphTensor,
        kernel: StemSeparatorWeights.Tensor, bias: [Float],
        padding: (before: Int, after: Int) = (1, 2)
    ) -> MPSGraphTensor {
        let weights = constant(graph, kernel.values, shape: kernel.shape)
        let convolved = graph.convolution2D(
            input, weights: weights,
            descriptor: descriptor(stride: 2, dilation: 1, before: padding.before, after: padding.after),
            name: nil)
        return addBias(graph, convolved, bias)
    }

    /// Keras `Conv2DTranspose(filters, (5, 5), strides=(2, 2), padding="same")`:
    /// the output is twice the input in both directions. `kernel` is
    /// TensorFlow's [5, 5, out, in], which is the forward convolution's
    /// [5, 5, in, out] that this operation is the transpose of.
    static func stridedTransposedConvolution(
        _ graph: MPSGraph, _ input: MPSGraphTensor,
        outputHeight: Int, outputWidth: Int,
        kernel: StemSeparatorWeights.Tensor, bias: [Float],
        padding: (before: Int, after: Int) = (1, 2)
    ) -> MPSGraphTensor {
        let weights = constant(graph, kernel.values, shape: kernel.shape)
        let shape = [1, outputHeight, outputWidth, kernel.shape[2]].map { NSNumber(value: $0) }
        let convolved = graph.convolutionTranspose2D(
            input, weights: weights, outputShape: shape,
            descriptor: descriptor(stride: 2, dilation: 1, before: padding.before, after: padding.after),
            name: nil)
        return addBias(graph, convolved, bias)
    }

    /// Keras `Conv2D(2, (4, 4), dilation_rate=(2, 2), padding="same")`.
    static func dilatedConvolution(
        _ graph: MPSGraph, _ input: MPSGraphTensor,
        kernel: StemSeparatorWeights.Tensor, bias: [Float]
    ) -> MPSGraphTensor {
        let weights = constant(graph, kernel.values, shape: kernel.shape)
        let convolved = graph.convolution2D(
            input, weights: weights,
            descriptor: descriptor(stride: 1, dilation: 2, before: 3, after: 3),
            name: nil)
        return addBias(graph, convolved, bias)
    }

    /// Folded batch normalisation: one scale and one offset per channel.
    static func affine(
        _ graph: MPSGraph, _ input: MPSGraphTensor, scale: [Float], offset: [Float]
    ) -> MPSGraphTensor {
        let scaled = graph.multiplication(input, constant(graph, scale, shape: [scale.count]), name: nil)
        return graph.addition(scaled, constant(graph, offset, shape: [offset.count]), name: nil)
    }

    /// ELU with alpha 1: x for x > 0, exp(x) − 1 otherwise.
    static func elu(_ graph: MPSGraph, _ input: MPSGraphTensor) -> MPSGraphTensor {
        let zero = graph.constant(0, dataType: .float32)
        let one = graph.constant(1, dataType: .float32)
        let positive = graph.maximum(input, zero, name: nil)
        let negative = graph.subtraction(
            graph.exponent(with: graph.minimum(input, zero, name: nil), name: nil), one, name: nil)
        return graph.addition(positive, negative, name: nil)
    }

    /// One stem's U-Net. `input` is [1, frames, bins, 2]; so is the result.
    static func unet(
        _ graph: MPSGraph, _ input: MPSGraphTensor, frames: Int, bins: Int,
        weights: StemSeparatorWeights.Network
    ) throws -> MPSGraphTensor {
        let encoderFilters = [16, 32, 64, 128, 256, 512]
        let decoderFilters = [256, 128, 64, 32, 16, 1]

        var skips: [MPSGraphTensor] = []
        var hidden = input
        var channels = StemSeparatorModel.channels
        for (index, filters) in encoderFilters.enumerated() {
            let name = "enc\(index + 1)"
            let convolved = stridedConvolution(
                graph, hidden,
                kernel: try weights.tensor("\(name).kernel", shape: [5, 5, channels, filters]),
                bias: try weights.tensor("\(name).bias", shape: [filters]).values)
            skips.append(convolved)
            if index < encoderFilters.count - 1 {
                let norm = try weights.foldedBatchNorm(name)
                hidden = elu(graph, affine(graph, convolved, scale: norm.scale, offset: norm.offset))
            }
            channels = filters
        }

        hidden = skips[encoderFilters.count - 1]
        var height = frames / StemSeparatorModel.sizeMultiple
        var width = bins / StemSeparatorModel.sizeMultiple
        for (index, filters) in decoderFilters.enumerated() {
            let name = "dec\(index + 1)"
            height *= 2
            width *= 2
            let raised = stridedTransposedConvolution(
                graph, hidden, outputHeight: height, outputWidth: width,
                kernel: try weights.tensor("\(name).kernel", shape: [5, 5, filters, channels]),
                bias: try weights.tensor("\(name).bias", shape: [filters]).values)
            let norm = try weights.foldedBatchNorm(name)
            let normalised = affine(graph, elu(graph, raised), scale: norm.scale, offset: norm.offset)
            if index < decoderFilters.count - 1 {
                let skip = skips[encoderFilters.count - 2 - index]
                hidden = graph.concatTensors([skip, normalised], dimension: 3, name: nil)
                channels = 2 * filters
            } else {
                hidden = normalised
            }
        }

        let logits = dilatedConvolution(
            graph, hidden,
            kernel: try weights.tensor("out.kernel", shape: [4, 4, 1, StemSeparatorModel.channels]),
            bias: try weights.tensor("out.bias", shape: [StemSeparatorModel.channels]).values)
        return graph.multiplication(graph.sigmoid(with: logits, name: nil), input, name: nil)
    }
}

/// The four U-Nets compiled for the GPU, float32. One instance serves one
/// separation at a time; it is not safe to share between threads.
nonisolated final class StemSeparatorMPSGraphNetwork: StemSeparatorNetwork {

    private nonisolated struct Size: Hashable {
        let frames: Int
        let bins: Int
    }

    private let weights: StemSeparatorWeights
    private let verifyChecksums: Bool
    private let device: MTLDevice
    private let graphDevice: MPSGraphDevice
    private let queue: MTLCommandQueue
    /// One executable per stem, model order, for each block size in use.
    private var executables: [Size: [MPSGraphExecutable]] = [:]

    var summary: String { "Metal Performance Shaders Graph, float32, GPU \(device.name)" }

    /// Whether this executor can run in this process. Never in the iOS
    /// Simulator: any use of Metal Performance Shaders Graph there (seen in
    /// the iOS 26.5 and 27.0 simulators on an Apple M5 Mac) raises an
    /// Objective-C exception from `MPSGraphDevice`, which Swift cannot catch,
    /// so the question must be asked before a graph is touched.
    nonisolated static var isSupported: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return MTLCreateSystemDefaultDevice() != nil
        #endif
    }

    nonisolated init(weights: StemSeparatorWeights, verifyChecksums: Bool = false, device: MTLDevice? = nil) throws {
        #if targetEnvironment(simulator)
        throw StemSeparatorNetworkError.graphUnavailableInSimulator
        #else
        guard let device = device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else { throw StemSeparatorNetworkError.noMetalDevice }
        self.weights = weights
        self.verifyChecksums = verifyChecksums
        self.device = device
        self.graphDevice = MPSGraphDevice(mtlDevice: device)
        self.queue = queue
        #endif
    }

    /// Reads the weights and compiles the four graphs for one block size.
    /// `estimate` does this on first use; calling it earlier moves the cost.
    /// `stemPrepared` runs after each stem's graph is ready and may throw
    /// (`CancellationError`) to stop.
    nonisolated func prepare(
        frames: Int, bins: Int, stemPrepared: (Int) throws -> Void = { _ in }
    ) throws {
        _ = try compiled(Size(frames: frames, bins: bins), stemPrepared: stemPrepared)
    }

    private nonisolated func compiled(
        _ size: Size, stemPrepared: (Int) throws -> Void = { _ in }
    ) throws -> [MPSGraphExecutable] {
        if let ready = executables[size] { return ready }
        let multiple = StemSeparatorModel.sizeMultiple
        guard size.frames > 0, size.bins > 0,
              size.frames % multiple == 0, size.bins % multiple == 0
        else { throw StemSeparatorNetworkError.unsupportedSize(frames: size.frames, bins: size.bins) }

        let shape = [1, size.frames, size.bins, StemSeparatorModel.channels].map { NSNumber(value: $0) }
        var built: [MPSGraphExecutable] = []
        for (index, stem) in StemSeparatorModel.stems.enumerated() {
            // One stem at a time: its float32 tensors are released as soon
            // as the graph has been compiled.
            let executable: MPSGraphExecutable = try autoreleasepool {
                let network = try weights.network(for: stem, verifyChecksum: verifyChecksums)
                let graph = MPSGraph()
                let input = graph.placeholder(shape: shape, dataType: .float32, name: "magnitudes")
                let output = try StemSeparatorGraphLayers.unet(
                    graph, input, frames: size.frames, bins: size.bins, weights: network)
                return graph.compile(
                    with: graphDevice,
                    feeds: [input: MPSGraphShapedType(shape: shape, dataType: .float32)],
                    targetTensors: [output],
                    targetOperations: nil,
                    compilationDescriptor: nil)
            }
            built.append(executable)
            try stemPrepared(index)
        }
        executables[size] = built
        return built
    }

    nonisolated func estimate(
        magnitudes: UnsafeBufferPointer<Float>,
        frames: Int,
        bins: Int,
        into outputs: [UnsafeMutableBufferPointer<Float>],
        stemFinished: (Int) throws -> Void
    ) throws {
        let count = frames * bins * StemSeparatorModel.channels
        guard magnitudes.count == count,
              outputs.count == StemSeparatorModel.stems.count,
              outputs.allSatisfy({ $0.count == count }),
              let source = magnitudes.baseAddress
        else { throw StemSeparatorNetworkError.graph("buffer sizes do not match \(frames)×\(bins)") }

        let stems = try compiled(Size(frames: frames, bins: bins))
        let shape = [1, frames, bins, StemSeparatorModel.channels].map { NSNumber(value: $0) }
        for (index, executable) in stems.enumerated() {
            try autoreleasepool {
                let data = Data(
                    bytesNoCopy: UnsafeMutableRawPointer(mutating: source),
                    count: count * MemoryLayout<Float>.stride,
                    deallocator: .none)
                let feed = MPSGraphTensorData(device: graphDevice, data: data, shape: shape, dataType: .float32)
                let results = executable.run(with: queue, inputs: [feed], results: nil, executionDescriptor: nil)
                guard let result = results.first, let destination = outputs[index].baseAddress else {
                    throw StemSeparatorNetworkError.graph("no output for stem \(index)")
                }
                let produced = result.shape.map(\.intValue)
                guard produced == [1, frames, bins, StemSeparatorModel.channels] else {
                    throw StemSeparatorNetworkError.graph("output shape \(produced)")
                }
                result.mpsndarray().readBytes(destination, strideBytes: nil)
            }
            try stemFinished(index)
        }
    }
}
