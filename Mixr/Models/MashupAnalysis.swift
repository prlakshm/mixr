import Foundation

// MARK: - Mashup analysis inputs
//
// What the two-song mashup planner (MashupPlanner.swift) reads about each song. These are the
// measurements the Python engine (portfolio-engine/work/auto1) plans from, kept Codable so a
// Python sidecar or a future on-device analyzer can feed them:
//
//   * a constant-tempo bar grid with its confidence, and per-bar stem levels, sung-word counts,
//     vocal-stem activity and 12-bin chroma (vocals, and bass + other);
//   * hook times (the title wherever it is sung), word TIMESTAMPS with a "closes a line" flag —
//     never word text;
//   * fine chroma at 8 steps per bar (vocals, harmony, vocal weight) for the key-consonance score;
//   * a 10 ms vocal level envelope (mono dB, stereo power, K-weighted power) for phrase gaps, voice
//     levels and the voice-driven ending;
//   * a 10 ms level envelope of the whole record (all four stems summed) for the record's own full stops;
//   * a vocal timbre summary (MFCC mean/std over the chorus vocals) for "same kind of voice".
//
// Every field is a real audio measurement; the planner never seeds or guesses them. Where an input is
// missing (no timbre, no transcript), the planner says so in the decision's reason and lowers that
// decision's confidence instead of inventing a value.

nonisolated struct MashupStemLevels: Codable, Sendable, Equatable {
    var vocals: Double
    var drums: Double
    var bass: Double
    var other: Double

    /// Sum of squared stem RMS, in the engine's stem order (vocals, drums, bass, other).
    var sumOfSquares: Double {
        var s = 0.0
        s += vocals * vocals
        s += drums * drums
        s += bass * bass
        s += other * other
        return s
    }
}

nonisolated struct MashupBar: Codable, Sendable {
    /// Bar start, source seconds.
    var t: Double
    /// Bar length, seconds.
    var dur: Double
    /// RMS of each stem across the bar.
    var rms: MashupStemLevels
    /// Transcribed words starting in the bar.
    var words: Int
    /// Share of the bar where the vocal stem is clearly singing (0…1). Catches effected vocals the
    /// transcript misses.
    var vact: Double
    /// 12-bin chroma of the vocal stem.
    var voc: [Double]
    /// 12-bin chroma of bass + other.
    var harm: [Double]
}

/// Little-endian Float32 values packed as base64 (compact, exact).
nonisolated struct MashupPackedFloats: Codable, Sendable {
    var values: [Float]

    init(_ values: [Float]) { self.values = values }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        guard let data = Data(base64Encoded: s), data.count % 4 == 0 else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad packed Float32 data")
        }
        var out = [Float](repeating: 0, count: data.count / 4)
        data.withUnsafeBytes { raw in
            for i in 0..<out.count {
                out[i] = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
            }
        }
        values = out
    }

    func encode(to encoder: Encoder) throws {
        var data = Data(capacity: values.count * 4)
        for v in values {
            var le = v.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        var c = encoder.singleValueContainer()
        try c.encode(data.base64EncodedString())
    }
}

/// Decibel values stored as little-endian Int16 hundredths of a dB, base64 (0.01 dB resolution).
nonisolated struct MashupPackedDecibels: Codable, Sendable {
    var values: [Double]

    init(_ values: [Double]) { self.values = values }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        guard let data = Data(base64Encoded: s), data.count % 2 == 0 else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad packed dB data")
        }
        var out = [Double](repeating: 0, count: data.count / 2)
        data.withUnsafeBytes { raw in
            for i in 0..<out.count {
                out[i] = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 100
            }
        }
        values = out
    }

    func encode(to encoder: Encoder) throws {
        var data = Data(capacity: values.count * 2)
        for v in values {
            var le = Int16(max(-32768, min(32767, (v * 100).rounded()))).littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        var c = encoder.singleValueContainer()
        try c.encode(data.base64EncodedString())
    }
}

nonisolated struct MashupFineChroma: Codable, Sendable {
    var stepsPerBar: Int
    var steps: Int
    /// steps × 12, row-major.
    var vocals: MashupPackedFloats
    /// steps × 12, row-major.
    var harmony: MashupPackedFloats
    /// Vocal RMS per step.
    var weight: MashupPackedFloats
}

nonisolated struct MashupVocalEnvelope: Codable, Sendable {
    /// Seconds per frame (0.01).
    var hop: Double
    var frames: Int
    /// 20·log10(RMS + 1e-9) of the mono vocal stem per frame.
    var monoDb: MashupPackedDecibels
    /// 10·log10(mean square) over both channels per frame.
    var stereoPowerDb: MashupPackedDecibels
    /// 10·log10(mean square) of the K-weighted (BS.1770) mono vocal per frame.
    var kWeightedPowerDb: MashupPackedDecibels
    /// 95th percentile of the sample-level vocal dB (every hop-th sample): the "still singing"
    /// reference for finishing a line at a stop.
    var samplePeakRefDb: Double
}

/// A 10 ms level envelope of the whole record: 10·log10(mean square) of the four stems' mono signals summed.
/// The ending rule reads it to find a record's own full stop (every stem under −50 dB together).
nonisolated struct MashupLevelEnvelope: Codable, Sendable {
    var hop: Double
    var frames: Int
    var powerDb: MashupPackedDecibels
}

nonisolated struct MashupVocalTimbre: Codable, Sendable {
    var mean: [Double]
    var std: [Double]
}

nonisolated struct MashupKey: Codable, Sendable {
    var pitchClass: Int?
    var mode: String?
    var confidence: Double?
}

nonisolated struct MashupSongAnalysis: Codable, Sendable {
    var schema: Int
    /// Stable song identifier (the stem folder name in the Python prototype).
    var id: String
    var provenance: [String: String]?
    /// Record length, seconds.
    var duration: Double
    /// Source bar length of the fitted constant-tempo grid, seconds.
    var barSeconds: Double
    var bpm: Double
    /// Confidence of the beat grid (0…1).
    var gridConfidence: Double
    var key: MashupKey?
    /// Share of clearly sung time the transcript covers (0…1), when measured.
    var lyricCoverage: Double?
    /// Source seconds where the hook (title) is sung.
    var hooks: [Double]
    var bars: [MashupBar]
    /// Word start times, source seconds. No text.
    var wordTimes: [Double]
    /// Per word: does it close a line (ends with . , ? or !).
    var wordEndsLine: [Bool]
    var fineChroma: MashupFineChroma
    var vocalEnvelope: MashupVocalEnvelope
    /// Whole-record level (rule 34). Without it the planner cannot see a record's own stop and says so.
    var recordLevel: MashupLevelEnvelope?
    var vocalTimbre: MashupVocalTimbre?

    // Fields the on-device analysis adds (all optional, so earlier fixtures still decode).
    /// How far the best key's profile correlation leads the runner-up. A small margin means the key is not
    /// evidence for the "same key" shortcut.
    var keyMargin: Double? = nil
    /// Title and artist as the app reads them from the file's tags or name. Two songs with the same artist tag
    /// are treated as the same voice.
    var title: String? = nil
    var artist: String? = nil
    /// "title" when the hook times are places where the title is sung; nil when no hook was found.
    var hookKind: String? = nil
    var hookConfidence: Double? = nil
    /// Block alignment (source bar index modulo the block length) when it was measured; nil lets the planner
    /// take it from the first hook, else 0.
    var phase: Int? = nil

    /// Start of source bar `i`; past the end the grid continues at the fitted bar length.
    func t(_ i: Int) -> Double {
        let i = max(0, i)
        if i < bars.count { return bars[i].t }
        return bars[bars.count - 1].t + Double(i - bars.count + 1) * barSeconds
    }
}
