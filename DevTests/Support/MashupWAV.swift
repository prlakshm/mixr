import Foundation

// Minimal WAV reading and writing for the mashup render tools and tests (DevTests and Scripts only, not the
// app target): PCM 16, 24 and 32 bit and 32-bit float in, 24-bit PCM or 32-bit float out. Samples come back as
// planar Float32 in −1…1, scaled as libsndfile does (integer / 2^(bits−1)).
enum MashupWAV {
    struct Audio {
        var channels: [[Float]]
        var sampleRate: Double
    }

    enum WAVError: Error {
        case notWAV(String)
        case unsupported(String)
    }

    static func read(_ url: URL) throws -> Audio {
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
                let bytes = bits / 8
                let frames = min(size, data.count - body) / (bytes * channelCount)
                var out = [[Float]](repeating: [Float](repeating: 0, count: frames), count: channelCount)
                try data.withUnsafeBytes { raw in
                    let p = raw.baseAddress!.advanced(by: body)
                    for c in 0..<channelCount {
                        try out[c].withUnsafeMutableBufferPointer { o in
                            for i in 0..<frames {
                                let q = p.advanced(by: (i * channelCount + c) * bytes)
                                switch (format, bits) {
                                case (1, 16): o[i] = Float(Int16(littleEndian: q.loadUnaligned(as: Int16.self))) / 32768
                                case (1, 24):
                                    let b = q.assumingMemoryBound(to: UInt8.self)
                                    let v = Int32(b[0]) | Int32(b[1]) << 8 | Int32(Int8(bitPattern: b[2])) << 16
                                    o[i] = Float(v) / 8_388_608
                                case (1, 32): o[i] = Float(Double(Int32(littleEndian: q.loadUnaligned(as: Int32.self))) / 2_147_483_648)
                                case (3, 32): o[i] = Float(bitPattern: UInt32(littleEndian: q.loadUnaligned(as: UInt32.self)))
                                default: throw WAVError.unsupported("format \(format), \(bits) bit in \(url.lastPathComponent)")
                                }
                            }
                        }
                    }
                }
                return Audio(channels: out, sampleRate: rate)
            }
            offset = body + size + (size & 1)
        }
        throw WAVError.notWAV("no data chunk in \(url.lastPathComponent)")
    }

    /// 24-bit PCM, as the prototype writes its renders (soundfile PCM_24).
    static func write24(_ channels: [[Float]], sampleRate: Double, to url: URL) throws {
        let frames = channels.map(\.count).min() ?? 0
        var data = header(channels: channels.count, sampleRate: sampleRate, bits: 24, format: 1, frames: frames)
        var body = [UInt8](repeating: 0, count: frames * channels.count * 3)
        for c in channels.indices {
            for i in 0..<frames {
                let v = Int32(max(-8_388_608, min(8_388_607, (Double(channels[c][i]) * 8_388_608).rounded())))
                let o = (i * channels.count + c) * 3
                body[o] = UInt8(truncatingIfNeeded: v); body[o + 1] = UInt8(truncatingIfNeeded: v >> 8); body[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
            }
        }
        data.append(contentsOf: body)
        try data.write(to: url)
    }

    /// 32-bit float: exactly the samples given.
    static func writeFloat(_ channels: [[Float]], sampleRate: Double, to url: URL) throws {
        let frames = channels.map(\.count).min() ?? 0
        var data = header(channels: channels.count, sampleRate: sampleRate, bits: 32, format: 3, frames: frames)
        var body = [UInt8](repeating: 0, count: frames * channels.count * 4)
        for c in channels.indices {
            for i in 0..<frames {
                let v = channels[c][i].bitPattern
                let o = (i * channels.count + c) * 4
                body[o] = UInt8(truncatingIfNeeded: v); body[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
                body[o + 2] = UInt8(truncatingIfNeeded: v >> 16); body[o + 3] = UInt8(truncatingIfNeeded: v >> 24)
            }
        }
        data.append(contentsOf: body)
        try data.write(to: url)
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
