import Foundation

// Minimal WAV reading and writing for the mashup engine runner, the render tools and the tests (moved from
// DevTests/Support unchanged except for the isolation keywords): PCM 16, 24 and 32 bit and 32-bit float in,
// 24-bit PCM or 32-bit float out. Samples come back as
// planar Float32 in −1…1, scaled as libsndfile does (integer / 2^(bits−1)).
nonisolated enum MashupWAV {
    nonisolated struct Audio {
        var channels: [[Float]]
        var sampleRate: Double
    }

    nonisolated enum WAVError: Error {
        case notWAV(String)
        case unsupported(String)
    }

    static func read(_ url: URL) throws -> Audio {
        let reader = try Reader(url)
        return Audio(channels: try reader.read(0..<reader.frames), sampleRate: reader.sampleRate)
    }

    /// A WAV file opened for reading a range of frames at a time. The file is mapped, not read: nothing but the
    /// frames asked for is ever in memory as floats.
    nonisolated final class Reader: @unchecked Sendable {
        let url: URL
        let sampleRate: Double
        let channelCount: Int
        let frames: Int
        private let data: Data
        private let format: Int
        private let bits: Int
        private let body: Int

        init(_ url: URL) throws {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.count >= 12, String(decoding: data[0..<4], as: UTF8.self) == "RIFF", String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else {
                throw WAVError.notWAV(url.lastPathComponent)
            }
            func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
            func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
            var format = 0, channelCount = 0, bits = 0
            var rate = 0.0
            var offset = 12
            while offset + 8 <= data.count {
                let id = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
                let size = u32(offset + 4)
                let body = offset + 8
                if id == "fmt " {
                    format = u16(body); channelCount = u16(body + 2); rate = Double(u32(body + 4)); bits = u16(body + 14)
                    if format == 0xFFFE, size >= 26 { format = u16(body + 24) }  // WAVE_FORMAT_EXTENSIBLE: the real tag
                } else if id == "data" {
                    guard channelCount > 0, bits > 0 else { throw WAVError.unsupported("data before fmt in \(url.lastPathComponent)") }
                    switch (format, bits) {
                    case (1, 16), (1, 24), (1, 32), (3, 32): break
                    default: throw WAVError.unsupported("format \(format), \(bits) bit in \(url.lastPathComponent)")
                    }
                    self.url = url
                    self.data = data
                    self.format = format
                    self.bits = bits
                    self.channelCount = channelCount
                    self.sampleRate = rate
                    self.body = body
                    self.frames = min(size, data.count - body) / (bits / 8 * channelCount)
                    return
                }
                offset = body + size + (size & 1)
            }
            throw WAVError.notWAV("no data chunk in \(url.lastPathComponent)")
        }

        /// Planar Float32 of frames `range` (clamped to the file), scaled as libsndfile does (integer / 2^(bits−1)).
        func read(_ range: Range<Int>) throws -> [[Float]] {
            var out = [[Float]](repeating: [Float](repeating: 0, count: range.clamped(to: 0..<frames).count), count: channelCount)
            decode(range) { c, count, body in out[c].withUnsafeMutableBufferPointer { body($0.baseAddress!) } }
            return out
        }

        /// The same samples in buffers that go back to the system the moment they are released, always two channels
        /// (a mono file's one channel serves both).
        func readBuffers(_ range: Range<Int>) -> [MashupBuffer] {
            let count = range.clamped(to: 0..<frames).count
            var out = (0..<channelCount).map { _ in MashupBuffer(count: count) }
            decode(range) { c, _, body in body(out[c].samples.baseAddress!) }
            if out.count == 1 { out.append(out[0]) }
            return Array(out.prefix(2))
        }

        private func decode(_ range: Range<Int>, into target: (_ channel: Int, _ count: Int, _ body: (UnsafeMutablePointer<Float>) -> Void) -> Void) {
            let r = range.clamped(to: 0..<frames)
            let count = r.count
            let bytes = bits / 8
            guard count > 0 else { return }
            data.withUnsafeBytes { raw in
                let p = raw.baseAddress!.advanced(by: body + r.lowerBound * channelCount * bytes)
                for c in 0..<channelCount {
                    target(c, count) { o in
                        for i in 0..<count {
                            let q = p.advanced(by: (i * channelCount + c) * bytes)
                            switch (format, bits) {
                            case (1, 16): o[i] = Float(Int16(littleEndian: q.loadUnaligned(as: Int16.self))) / 32768
                            case (1, 24):
                                let b = q.assumingMemoryBound(to: UInt8.self)
                                let v = Int32(b[0]) | Int32(b[1]) << 8 | Int32(Int8(bitPattern: b[2])) << 16
                                o[i] = Float(v) / 8_388_608
                            case (1, 32): o[i] = Float(Double(Int32(littleEndian: q.loadUnaligned(as: Int32.self))) / 2_147_483_648)
                            default: o[i] = Float(bitPattern: UInt32(littleEndian: q.loadUnaligned(as: UInt32.self)))
                            }
                        }
                    }
                }
            }
        }
    }

    /// 24-bit PCM, as the prototype writes its renders (soundfile PCM_24). Written a second at a time, so the file is
    /// never held whole in memory a second time.
    static func write24(_ channels: [[Float]], sampleRate: Double, to url: URL) throws {
        try write(channels, bytes: 3, sampleRate: sampleRate, format: 1, to: url) { v, out in
            let q = Int32(max(-8_388_608, min(8_388_607, (Double(v) * 8_388_608).rounded())))
            out[0] = UInt8(truncatingIfNeeded: q); out[1] = UInt8(truncatingIfNeeded: q >> 8); out[2] = UInt8(truncatingIfNeeded: q >> 16)
        }
    }

    /// 32-bit float: exactly the samples given.
    static func writeFloat(_ channels: [[Float]], sampleRate: Double, to url: URL) throws {
        try write(channels, bytes: 4, sampleRate: sampleRate, format: 3, to: url) { v, out in
            let b = v.bitPattern
            out[0] = UInt8(truncatingIfNeeded: b); out[1] = UInt8(truncatingIfNeeded: b >> 8)
            out[2] = UInt8(truncatingIfNeeded: b >> 16); out[3] = UInt8(truncatingIfNeeded: b >> 24)
        }
    }

    private static func write(_ channels: [[Float]], bytes: Int, sampleRate: Double, format: Int, to url: URL,
                              encode: (Float, UnsafeMutablePointer<UInt8>) -> Void) throws {
        let frames = channels.map(\.count).min() ?? 0
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: header(channels: channels.count, sampleRate: sampleRate, bits: bytes * 8, format: format, frames: frames))
        let chunk = 1 << 16
        var body = [UInt8](repeating: 0, count: chunk * channels.count * bytes)
        var start = 0
        while start < frames {
            let m = min(chunk, frames - start)
            body.withUnsafeMutableBufferPointer { out in
                for c in channels.indices {
                    for j in 0..<m { encode(channels[c][start + j], out.baseAddress! + (j * channels.count + c) * bytes) }
                }
            }
            try handle.write(contentsOf: body.prefix(m * channels.count * bytes))
            start += m
        }
    }

    private static func header(channels: Int, sampleRate: Double, bits: Int, format: Int, frames: Int) -> Data {
        var d = Data()
        func u16(_ v: Int) { d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF)) }
        func u32(_ v: Int) { u16(v & 0xFFFF); u16((v >> 16) & 0xFFFF) }
        let bytes = frames * channels * bits / 8
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(format); u16(channels); u32(Int(sampleRate))
        u32(Int(sampleRate) * channels * bits / 8); u16(channels * bits / 8); u16(bits)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        return d
    }
}
