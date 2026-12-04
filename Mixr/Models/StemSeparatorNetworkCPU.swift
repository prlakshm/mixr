import Accelerate
import Foundation

// MARK: - Stem Separation: U-Nets on the CPU (Accelerate)
//
// The same four networks as `StemSeparatorMPSGraphNetwork`
// (`spleeter/model/functions/unet.py`), computed with matrix products on
// the CPU. It exists for the places where Metal Performance Shaders Graph
// cannot run: the iOS Simulator (creating a graph device there raises an
// Objective-C exception in the iOS 26.5 and 27.0 simulators), and any time
// the GPU is off limits to the app.
//
// Images are TensorFlow's [height, width, channels], row-major, so the
// checkpoint's kernels are used in the order they are stored:
//
//   convolution             patches [pixels, 25·in] × kernel [25·in, out]
//   transposed convolution  input [pixels, in] × kernelᵀ [in, 25·out], then
//                           each pixel's 5 × 5 × out patch is added into the
//                           output at twice the pixel's position
//
// Padding is by construction rather than by a "same" mode: a stride-2
// convolution reads rows and columns 2·o − 1 … 2·o + 3 (one before, two
// after on an even-sized image) and its transposed twin writes to the same
// positions. The layer tests hold both against Keras.

nonisolated enum StemSeparatorCPULayers {

    /// Floats in one block of patches (16 MB): large layers go through in
    /// blocks of image rows so the scratch memory stays this size.
    static let blockFloats = 1 << 22

    /// Scratch memory shared by the layers of one network.
    nonisolated final class Workspace {
        let patches = UnsafeMutablePointer<Float>.allocate(capacity: StemSeparatorCPULayers.blockFloats)
        let joined = UnsafeMutablePointer<Float>.allocate(capacity: StemSeparatorCPULayers.blockFloats)

        nonisolated init() {}

        deinit {
            patches.deallocate()
            joined.deallocate()
        }
    }

    // MARK: Layers on raw images

    /// 5 × 5 stride-2 convolution without its bias. `input` is
    /// [height, width, channels] with even height and width, `kernel` is
    /// [5, 5, channels, filters], `output` receives
    /// [height / 2, width / 2, filters]. `padBefore` is 1 for TensorFlow's
    /// "same"; the tests pass 2 as their failing control.
    static func stridedConvolution(
        _ input: UnsafePointer<Float>, height: Int, width: Int, channels: Int,
        kernel: UnsafePointer<Float>, filters: Int,
        into output: UnsafeMutablePointer<Float>,
        padBefore: Int = 1, workspace: Workspace
    ) {
        let outHeight = height / 2, outWidth = width / 2
        let patch = 25 * channels
        let rowFloats = outWidth * patch
        precondition(rowFloats <= blockFloats, "image too wide for the patch block")
        let rowsPerBlock = max(1, blockFloats / rowFloats)
        let patches = workspace.patches
        var first = 0
        while first < outHeight {
            let rows = min(rowsPerBlock, outHeight - first)
            vDSP_vclr(patches, 1, vDSP_Length(rows * rowFloats))
            for r in 0..<rows {
                for ky in 0..<5 {
                    let iy = 2 * (first + r) - padBefore + ky
                    guard iy >= 0, iy < height else { continue }
                    let source = input + iy * width * channels
                    var destination = patches + r * rowFloats + ky * 5 * channels
                    for ox in 0..<outWidth {
                        // Five neighbouring pixels are one run of memory.
                        let ix = 2 * ox - padBefore
                        let low = max(0, -ix), high = min(5, width - ix)
                        if high > low {
                            (destination + low * channels).update(
                                from: source + (ix + low) * channels, count: (high - low) * channels)
                        }
                        destination += patch
                    }
                }
            }
            vDSP_mmul(patches, 1, kernel, 1, output + first * outWidth * filters, 1,
                      vDSP_Length(rows * outWidth), vDSP_Length(filters), vDSP_Length(patch))
            first += rows
        }
    }

    /// 5 × 5 stride-2 transposed convolution without its bias. The input is
    /// `first` and, when given, `second` joined along the channels (the
    /// decoder's skip connection and the layer below), each
    /// [height, width, its channels]. `transposedKernel` is TensorFlow's
    /// [5, 5, filters, inputs] transposed to [inputs, 25 · filters]. `output`
    /// receives [2 · height, 2 · width, filters]. `cropBefore` is 1 for
    /// TensorFlow's "same".
    static func stridedTransposedConvolution(
        _ first: UnsafePointer<Float>, channels firstChannels: Int,
        joinedWith second: UnsafePointer<Float>? = nil, channels secondChannels: Int = 0,
        height: Int, width: Int,
        transposedKernel: UnsafePointer<Float>, filters: Int,
        into output: UnsafeMutablePointer<Float>,
        cropBefore: Int = 1, workspace: Workspace
    ) {
        let inputs = firstChannels + (second == nil ? 0 : secondChannels)
        let patch = 25 * filters
        let outHeight = 2 * height, outWidth = 2 * width
        vDSP_vclr(output, 1, vDSP_Length(outHeight * outWidth * filters))
        let rowFloats = width * max(patch, inputs)
        precondition(rowFloats <= blockFloats, "image too wide for the patch block")
        let rowsPerBlock = max(1, blockFloats / rowFloats)
        let patches = workspace.patches
        var start = 0
        while start < height {
            let rows = min(rowsPerBlock, height - start)
            let pixels = rows * width
            let source: UnsafePointer<Float>
            if let second {
                vDSP_mmov(first + start * width * firstChannels, workspace.joined,
                          vDSP_Length(firstChannels), vDSP_Length(pixels),
                          vDSP_Length(firstChannels), vDSP_Length(inputs))
                vDSP_mmov(second + start * width * secondChannels, workspace.joined + firstChannels,
                          vDSP_Length(secondChannels), vDSP_Length(pixels),
                          vDSP_Length(secondChannels), vDSP_Length(inputs))
                source = UnsafePointer(workspace.joined)
            } else {
                source = first + start * width * firstChannels
            }
            vDSP_mmul(source, 1, transposedKernel, 1, patches, 1,
                      vDSP_Length(pixels), vDSP_Length(patch), vDSP_Length(inputs))
            for r in 0..<rows {
                for ky in 0..<5 {
                    let y = 2 * (start + r) - cropBefore + ky
                    guard y >= 0, y < outHeight else { continue }
                    let row = output + y * outWidth * filters
                    var values = UnsafePointer(patches) + r * width * patch + ky * 5 * filters
                    for ix in 0..<width {
                        let x = 2 * ix - cropBefore
                        let low = max(0, -x), high = min(5, outWidth - x)
                        if high > low {
                            let count = (high - low) * filters
                            let destination = row + (x + low) * filters
                            let run = values + low * filters
                            if count >= 16 {
                                vDSP_vadd(run, 1, destination, 1, destination, 1, vDSP_Length(count))
                            } else {
                                for i in 0..<count { destination[i] += run[i] }
                            }
                        }
                        values += patch
                    }
                }
            }
            start += rows
        }
    }

    /// 4 × 4 dilation-2 convolution with its bias, padded by 3 on every side
    /// (the kernel spans 7). `kernel` is [4, 4, channels, filters].
    static func dilatedConvolution(
        _ input: UnsafePointer<Float>, height: Int, width: Int, channels: Int,
        kernel: UnsafePointer<Float>, filters: Int, bias: UnsafePointer<Float>,
        into output: UnsafeMutablePointer<Float>
    ) {
        let pixels = height * width
        for f in 0..<filters {
            var constant = bias[f]
            vDSP_vfill(&constant, output + f, vDSP_Stride(filters), vDSP_Length(pixels))
        }
        for ky in 0..<4 {
            for kx in 0..<4 {
                let dx = 2 * kx - 3
                let low = max(0, -dx), high = min(width, width - dx)
                guard high > low else { continue }
                for y in 0..<height {
                    let iy = y + 2 * ky - 3
                    guard iy >= 0, iy < height else { continue }
                    for c in 0..<channels {
                        let source = input + (iy * width + low + dx) * channels + c
                        for f in 0..<filters {
                            var weight = kernel[((ky * 4 + kx) * channels + c) * filters + f]
                            let destination = output + (y * width + low) * filters + f
                            vDSP_vsma(source, vDSP_Stride(channels), &weight,
                                      destination, vDSP_Stride(filters),
                                      destination, vDSP_Stride(filters), vDSP_Length(high - low))
                        }
                    }
                }
            }
        }
    }

    /// One value per channel repeated to a run of about 4096 floats, so a
    /// per-channel operation is a few long vDSP calls.
    static func tile(_ perChannel: [Float]) -> [Float] {
        guard !perChannel.isEmpty else { return [] }
        let repeats = max(1, 4096 / perChannel.count)
        var out: [Float] = []
        out.reserveCapacity(perChannel.count * repeats)
        for _ in 0..<repeats { out.append(contentsOf: perChannel) }
        return out
    }

    /// `x` += `tile`, the tile repeating along `x`.
    static func add(_ tile: [Float], to x: UnsafeMutablePointer<Float>, count: Int) {
        guard !tile.isEmpty else { return }
        tile.withUnsafeBufferPointer { t in
            var done = 0
            while done < count {
                let n = min(t.count, count - done)
                vDSP_vadd(x + done, 1, t.baseAddress!, 1, x + done, 1, vDSP_Length(n))
                done += n
            }
        }
    }

    /// `output` = `x` × `scale` + `offset`, the tiles repeating along `x`
    /// (folded batch normalisation). `output` may be `x`.
    static func scaleAndOffset(
        _ x: UnsafePointer<Float>, scale: [Float], offset: [Float],
        into output: UnsafeMutablePointer<Float>, count: Int
    ) {
        guard !scale.isEmpty, scale.count == offset.count else { return }
        scale.withUnsafeBufferPointer { s in
            offset.withUnsafeBufferPointer { o in
                var done = 0
                while done < count {
                    let n = min(s.count, count - done)
                    vDSP_vma(x + done, 1, s.baseAddress!, 1, o.baseAddress!, 1, output + done, 1, vDSP_Length(n))
                    done += n
                }
            }
        }
    }

    /// ELU with alpha 1 in place: x for x > 0, exp(x) − 1 otherwise.
    static func elu(_ x: UnsafeMutablePointer<Float>, count: Int, workspace: Workspace) {
        var lowest = -Float.greatestFiniteMagnitude
        var zero: Float = 0
        let negative = workspace.patches
        var done = 0
        while done < count {
            let n = min(32_768, count - done)
            var length = Int32(n)
            vDSP_vclip(x + done, 1, &lowest, &zero, negative, 1, vDSP_Length(n))
            vvexpm1f(negative, negative, &length)
            vDSP_vthr(x + done, 1, &zero, x + done, 1, vDSP_Length(n))
            vDSP_vadd(x + done, 1, negative, 1, x + done, 1, vDSP_Length(n))
            done += n
        }
    }

    /// `output` = sigmoid(`logits`) × `input`.
    static func sigmoidTimes(
        _ logits: UnsafePointer<Float>, _ input: UnsafePointer<Float>,
        into output: UnsafeMutablePointer<Float>, count: Int, workspace: Workspace
    ) {
        var one: Float = 1
        let scratch = workspace.patches
        var done = 0
        while done < count {
            let n = min(32_768, count - done)
            var length = Int32(n)
            vDSP_vneg(logits + done, 1, scratch, 1, vDSP_Length(n))
            vvexpf(scratch, scratch, &length)
            vDSP_vsadd(scratch, 1, &one, scratch, 1, vDSP_Length(n))
            vDSP_vdiv(scratch, 1, input + done, 1, output + done, 1, vDSP_Length(n))
            done += n
        }
    }

    /// TensorFlow's transposed-convolution kernel [5, 5, filters, inputs]
    /// as the matrix [inputs, 25 · filters] the layer multiplies by.
    static func transposed(_ kernel: StemSeparatorWeights.Tensor) -> [Float] {
        let rows = 25 * kernel.shape[2], columns = kernel.shape[3]
        var out = [Float](repeating: 0, count: rows * columns)
        vDSP_mtrans(kernel.values, 1, &out, 1, vDSP_Length(columns), vDSP_Length(rows))
        return out
    }

    // MARK: Whole layers on tensors (what the layer tests call)

    /// Keras `Conv2D(filters, (5, 5), strides=(2, 2), padding="same")`;
    /// `input` is [1, height, width, channels].
    static func stridedConvolution(
        _ input: StemSeparatorWeights.Tensor, kernel: StemSeparatorWeights.Tensor, bias: [Float], padBefore: Int = 1
    ) -> StemSeparatorWeights.Tensor {
        let height = input.shape[1], width = input.shape[2], channels = input.shape[3]
        let filters = kernel.shape[3]
        let count = (height / 2) * (width / 2) * filters
        var out = [Float](repeating: 0, count: count)
        stridedConvolution(
            input.values, height: height, width: width, channels: channels,
            kernel: kernel.values, filters: filters, into: &out, padBefore: padBefore, workspace: Workspace())
        add(tile(bias), to: &out, count: count)
        return StemSeparatorWeights.Tensor(shape: [1, height / 2, width / 2, filters], values: out)
    }

    /// Keras `Conv2DTranspose(filters, (5, 5), strides=(2, 2), padding="same")`.
    static func stridedTransposedConvolution(
        _ input: StemSeparatorWeights.Tensor, kernel: StemSeparatorWeights.Tensor, bias: [Float], cropBefore: Int = 1
    ) -> StemSeparatorWeights.Tensor {
        let height = input.shape[1], width = input.shape[2], channels = input.shape[3]
        let filters = kernel.shape[2]
        let count = 4 * height * width * filters
        var out = [Float](repeating: 0, count: count)
        stridedTransposedConvolution(
            input.values, channels: channels, height: height, width: width,
            transposedKernel: transposed(kernel), filters: filters, into: &out,
            cropBefore: cropBefore, workspace: Workspace())
        add(tile(bias), to: &out, count: count)
        return StemSeparatorWeights.Tensor(shape: [1, 2 * height, 2 * width, filters], values: out)
    }

    /// Keras `Conv2D(filters, (4, 4), dilation_rate=(2, 2), padding="same")`.
    static func dilatedConvolution(
        _ input: StemSeparatorWeights.Tensor, kernel: StemSeparatorWeights.Tensor, bias: [Float]
    ) -> StemSeparatorWeights.Tensor {
        let height = input.shape[1], width = input.shape[2], channels = input.shape[3]
        let filters = kernel.shape[3]
        var out = [Float](repeating: 0, count: height * width * filters)
        dilatedConvolution(
            input.values, height: height, width: width, channels: channels,
            kernel: kernel.values, filters: filters, bias: bias, into: &out)
        return StemSeparatorWeights.Tensor(shape: [1, height, width, filters], values: out)
    }

    /// Folded batch normalisation over the last axis.
    static func affine(
        _ input: StemSeparatorWeights.Tensor, scale: [Float], offset: [Float]
    ) -> StemSeparatorWeights.Tensor {
        let count = input.values.count
        var out = input.values
        scaleAndOffset(input.values, scale: tile(scale), offset: tile(offset), into: &out, count: count)
        return StemSeparatorWeights.Tensor(shape: input.shape, values: out)
    }

    static func elu(_ input: StemSeparatorWeights.Tensor) -> StemSeparatorWeights.Tensor {
        let count = input.values.count
        var out = input.values
        elu(&out, count: count, workspace: Workspace())
        return StemSeparatorWeights.Tensor(shape: input.shape, values: out)
    }
}

/// The four U-Nets on the CPU, float32. One instance serves one separation
/// at a time; it is not safe to share between threads.
nonisolated final class StemSeparatorAccelerateNetwork: StemSeparatorNetwork {

    private nonisolated struct Encoder {
        let kernel: [Float]
        let channels: Int
        let filters: Int
        /// Per-channel values as tiles (`StemSeparatorCPULayers.tile`).
        let bias: [Float]
        let scale: [Float]
        let offset: [Float]
    }

    private nonisolated struct Decoder {
        let transposedKernel: [Float]
        let inputs: Int
        let filters: Int
        let bias: [Float]
        let scale: [Float]
        let offset: [Float]
    }

    private nonisolated struct Stem {
        let encoders: [Encoder]
        let decoders: [Decoder]
        let outputKernel: [Float]
        let outputBias: [Float]
    }

    private static let encoderFilters = [16, 32, 64, 128, 256, 512]
    private static let decoderFilters = [256, 128, 64, 32, 16, 1]

    private let weights: StemSeparatorWeights
    private let verifyChecksums: Bool
    private let workspace = StemSeparatorCPULayers.Workspace()
    private var stems: [Stem] = []

    /// Activations for the block size in use.
    private var frames = 0
    private var bins = 0
    private var skips: [StemSeparatorBuffer] = []
    private var hidden: StemSeparatorBuffer?
    private var raised: [StemSeparatorBuffer] = []
    private var logits: StemSeparatorBuffer?

    var summary: String { "Accelerate (vDSP matrix products), float32, CPU" }

    nonisolated init(weights: StemSeparatorWeights, verifyChecksums: Bool = false) {
        self.weights = weights
        self.verifyChecksums = verifyChecksums
    }

    /// Reads the weights (all four stems stay in memory, about 157 MB as
    /// float32) and allocates the activations for one block size. `estimate`
    /// does this on first use; calling it earlier moves the cost.
    /// `stemPrepared` runs after each stem's weights are ready and may throw
    /// (`CancellationError`) to stop.
    nonisolated func prepare(
        frames: Int, bins: Int, stemPrepared: (Int) throws -> Void = { _ in }
    ) throws {
        let multiple = StemSeparatorModel.sizeMultiple
        guard frames > 0, bins > 0, frames % multiple == 0, bins % multiple == 0 else {
            throw StemSeparatorNetworkError.unsupportedSize(frames: frames, bins: bins)
        }
        while stems.count < StemSeparatorModel.stems.count {
            stems.append(try Self.load(
                weights.network(for: StemSeparatorModel.stems[stems.count], verifyChecksum: verifyChecksums)))
            try stemPrepared(stems.count - 1)
        }
        guard frames != self.frames || bins != self.bins else { return }
        let area = frames * bins
        skips = Self.encoderFilters.enumerated().map { index, filters in
            StemSeparatorBuffer(count: (area >> (2 * (index + 1))) * filters)
        }
        // The largest encoder output and the largest decoder output are
        // both a quarter of the area times 16 channels.
        hidden = StemSeparatorBuffer(count: 4 * area)
        raised = [StemSeparatorBuffer(count: 4 * area), StemSeparatorBuffer(count: 4 * area)]
        logits = StemSeparatorBuffer(count: area * StemSeparatorModel.channels)
        self.frames = frames
        self.bins = bins
    }

    private nonisolated static func load(_ network: StemSeparatorWeights.Network) throws -> Stem {
        let layers = StemSeparatorCPULayers.self
        var encoders: [Encoder] = []
        var channels = StemSeparatorModel.channels
        for (index, filters) in encoderFilters.enumerated() {
            let name = "enc\(index + 1)"
            // The batch norm after the sixth convolution is never used.
            let norm = index < encoderFilters.count - 1 ? try network.foldedBatchNorm(name) : (scale: [], offset: [])
            encoders.append(Encoder(
                kernel: try network.tensor("\(name).kernel", shape: [5, 5, channels, filters]).values,
                channels: channels, filters: filters,
                bias: layers.tile(try network.tensor("\(name).bias", shape: [filters]).values),
                scale: layers.tile(norm.scale), offset: layers.tile(norm.offset)))
            channels = filters
        }
        var decoders: [Decoder] = []
        for (index, filters) in decoderFilters.enumerated() {
            let name = "dec\(index + 1)"
            let norm = try network.foldedBatchNorm(name)
            decoders.append(Decoder(
                transposedKernel: layers.transposed(
                    try network.tensor("\(name).kernel", shape: [5, 5, filters, channels])),
                inputs: channels, filters: filters,
                bias: layers.tile(try network.tensor("\(name).bias", shape: [filters]).values),
                scale: layers.tile(norm.scale), offset: layers.tile(norm.offset)))
            channels = 2 * filters
        }
        return Stem(
            encoders: encoders, decoders: decoders,
            outputKernel: try network.tensor("out.kernel", shape: [4, 4, 1, StemSeparatorModel.channels]).values,
            outputBias: try network.tensor("out.bias", shape: [StemSeparatorModel.channels]).values)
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
              let input = magnitudes.baseAddress
        else { throw StemSeparatorNetworkError.graph("buffer sizes do not match \(frames)×\(bins)") }
        try prepare(frames: frames, bins: bins)
        guard let hidden, let logits else {
            throw StemSeparatorNetworkError.graph("the CPU network has no buffers")
        }
        let layers = StemSeparatorCPULayers.self

        for (index, stem) in stems.enumerated() {
            guard let output = outputs[index].baseAddress else {
                throw StemSeparatorNetworkError.graph("no output for stem \(index)")
            }

            // Encoder: convolution, then batch norm and ELU for the next
            // layer; the raw convolution outputs are kept as the skips.
            var height = frames, width = bins
            var current = input
            for (level, layer) in stem.encoders.enumerated() {
                let raw = skips[level].pointer
                layers.stridedConvolution(
                    current, height: height, width: width, channels: layer.channels,
                    kernel: layer.kernel, filters: layer.filters, into: raw, workspace: workspace)
                height /= 2
                width /= 2
                let values = height * width * layer.filters
                layers.add(layer.bias, to: raw, count: values)
                if level < stem.encoders.count - 1 {
                    layers.scaleAndOffset(raw, scale: layer.scale, offset: layer.offset, into: hidden.pointer, count: values)
                    layers.elu(hidden.pointer, count: values, workspace: workspace)
                    current = UnsafePointer(hidden.pointer)
                }
            }

            // Decoder: transposed convolution, ELU, then batch norm; each
            // layer after the first also reads the matching skip.
            var below = UnsafePointer(skips[stem.encoders.count - 1].pointer)
            for (level, layer) in stem.decoders.enumerated() {
                let up = raised[level % 2].pointer
                if level == 0 {
                    layers.stridedTransposedConvolution(
                        below, channels: layer.inputs, height: height, width: width,
                        transposedKernel: layer.transposedKernel, filters: layer.filters,
                        into: up, workspace: workspace)
                } else {
                    let skip = stem.encoders.count - 1 - level
                    layers.stridedTransposedConvolution(
                        skips[skip].pointer, channels: stem.encoders[skip].filters,
                        joinedWith: below, channels: layer.inputs - stem.encoders[skip].filters,
                        height: height, width: width,
                        transposedKernel: layer.transposedKernel, filters: layer.filters,
                        into: up, workspace: workspace)
                }
                height *= 2
                width *= 2
                let values = height * width * layer.filters
                layers.add(layer.bias, to: up, count: values)
                layers.elu(up, count: values, workspace: workspace)
                layers.scaleAndOffset(up, scale: layer.scale, offset: layer.offset, into: up, count: values)
                below = UnsafePointer(up)
            }

            // Output: dilated convolution, sigmoid, times the input.
            layers.dilatedConvolution(
                below, height: frames, width: bins, channels: 1,
                kernel: stem.outputKernel, filters: StemSeparatorModel.channels, bias: stem.outputBias,
                into: logits.pointer)
            layers.sigmoidTimes(logits.pointer, input, into: output, count: count, workspace: workspace)
            try stemFinished(index)
        }
    }
}
