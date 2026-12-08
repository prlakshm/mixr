import Foundation

// MARK: - Mashup engine runner
//
// One entry point from two audio files to a gated mashup:
//
//   separate (4 stems) -> beat grid -> song analysis      per song, one song after the other, cached
//   plan (MashupPlanner, first song leads) -> render (MashupRenderer) -> quality gate (+ glitch checks)
//
// with a bounded retry loop: when the gate fails, `Report.saferPlan` names what to try instead, and the runner applies
// the steps for which the planner or renderer ALREADY has an option, at most `maxRetries` (2) times. A step with no
// option is recorded as unsupported on the attempt; nothing is invented. Today none of the five steps has an option
// (see `MashupSaferPlanMapping.shipping`), so a gate failure ends after the first render: the caller sees `gateFailed`
// with the attempt, its failures and the unsupported steps.
//
// The runner never decides what the app shows on `gateFailed`. It returns the mix and the reports either way.
//
// Every stage is a closure in `MashupEngineStages`, so the tests run on synthetic stems without any model, and a caller
// can supply stems or bar grids it already has. `MashupEngineStages.core` is the pure part (analyzer, planner,
// renderer, gate); `MashupEngineStages.live` (MashupEngineRunnerLive.swift) adds the two on-device models.
//
// Memory: the analyzer holds four whole stereo stems (about 350 MB for four minutes) and is the peak. They are loaded
// inside the analyze stage and gone when it returns; the renderer reads the stem files a stretch at a time.
//
// The word text of a transcript is used in memory by the analyzer and is never stored, logged or returned here.

// MARK: Stages, progress, errors

nonisolated enum MashupRunnerStage: String, Sendable, CaseIterable {
    case input, separate, beatGrid, analyze, plan, render, gate, write
}

/// A stage that failed, with the song (0 or 1, in the order given) when the stage is per song.
nonisolated struct MashupRunnerError: Error, Sendable, CustomStringConvertible {
    var stage: MashupRunnerStage
    var song: Int?
    var reason: String
    var description: String { "mashup runner: \(stage.rawValue)\(song.map { " (song \($0 + 1))" } ?? "") failed: \(reason)" }
}

nonisolated struct MashupRunnerProgress: Sendable {
    var stage: MashupRunnerStage
    var song: Int?
    /// 0...1 within the stage (stages without a measure report 0 at the start and 1 at the end).
    var fraction: Double
}

nonisolated struct MashupRunnerTiming: Sendable {
    var stage: MashupRunnerStage
    var song: Int?
    var seconds: Double
    /// The stage's result came from the work directory.
    var cached: Bool
    /// The process's memory footprint right after the stage (bytes; 0 where it cannot be read).
    var footprintBytes: Int
}

/// The stages, as closures. `isCancelled` is polled by stages that can stop in the middle.
nonisolated struct MashupEngineStages: Sendable {
    /// Writes `vocals.wav`, `drums.wav`, `bass.wav` and `other.wav` (44.1 kHz) for `audio` into `directory`.
    var separate: @Sendable (_ audio: URL, _ directory: URL, _ progress: @escaping @Sendable (Double) -> Void, _ isCancelled: () -> Bool) throws -> Void
    /// Bar start times, in seconds, of the full mix.
    var barStarts: @Sendable (_ audio: URL, _ isCancelled: () -> Bool) throws -> [Double]
    var analyze: @Sendable (MashupAnalyzerInput) throws -> MashupSongAnalysis
    var plan: @Sendable (_ first: MashupSongAnalysis, _ second: MashupSongAnalysis, _ options: MashupPlanner.Options) throws -> MashupPlan
    var render: @Sendable (_ input: MashupRenderInput, _ options: MashupRenderer.Options) throws -> MashupRender
    var gate: @Sendable (_ render: MashupRender) -> (gate: AutoRenderQualityGate.Report, glitches: MashupRenderChecks.Result)

    struct Unavailable: Error, CustomStringConvertible { var what: String; var description: String { "\(what) is not available (inject it, or use MashupEngineStages.live)" } }

    /// The analyzer, the planner, the renderer and the gate as the app has them. `separate` and `barStarts` throw until
    /// given (the models live in MashupEngineStages.live).
    static var core: MashupEngineStages {
        MashupEngineStages(
            separate: { _, _, _, _ in throw Unavailable(what: "stem separation") },
            barStarts: { _, _ in throw Unavailable(what: "the beat tracker") },
            analyze: { try MashupSongAnalyzer.analyze($0) },
            plan: { try MashupPlanner.plan($0, $1, options: $2) },
            render: { try MashupRenderer.render($0, options: $1) },
            gate: { (AutoRenderQualityGate.evaluate(MashupRenderChecks.gateInput($0)), MashupRenderChecks.evaluate($0)) })
    }
}

// MARK: Input

nonisolated struct MashupRunnerSong: Sendable {
    var audioFile: URL
    /// Names this song's folder in the work directory and is the analysis id (the planner's lead and guest ids), so the
    /// two songs need different keys. Letters, digits, space, dot, dash and underscore only.
    var key: String
    var title: String? = nil
    var artist: String? = nil
    /// Word timings (text is used in memory only). nil: the app has no transcript model.
    var words: [MashupWord]? = nil
    /// Four stem WAVs (44.1 kHz) the caller already has: separation is skipped and the files are read where they are.
    var stemsDirectory: URL? = nil
    /// Bar starts the caller already has: the beat tracker is skipped.
    var barStarts: [Double]? = nil
}

/// What to try for a failed gate check, in terms of options the planner and renderer have today.
nonisolated struct MashupSaferPlanMapping: Sendable {
    nonisolated struct Adjustment: Sendable {
        var planner: (@Sendable (inout MashupPlanner.Options) -> Void)? = nil
        var renderer: (@Sendable (inout MashupRenderer.Options) -> Void)? = nil
    }
    /// nil: no option does this today.
    var adjustment: @Sendable (AutoRenderQualityGate.SaferPlanStep) -> Adjustment?

    /// What ships. Checked against MashupPlanner.Options and MashupRenderer.Options on 2026-12-06:
    ///   reduceGain              the master picks its own headroom gain and loudness step; no option sets a lower bus gain
    ///   continuousPlacement     no option removes cuts or turns
    ///   fewerHandoffs           no option lengthens turns
    ///   switchInsteadOfLayer    the style (layer or switch) is the planner's decision from the analysis; no override
    ///   playRecordEnding        `voiceDrivenEnding` and `voiceNeverCut` already default on; there is nothing stronger
    static let shipping = MashupSaferPlanMapping { _ in nil }
}

nonisolated struct MashupRunnerOptions: Sendable {
    var planner: MashupPlanner.Options = {
        var o = MashupPlanner.Options()
        o.firstPickedLeads = true
        return o
    }()
    var renderer = MashupRenderer.Options()
    /// At most 2 (larger values are clamped).
    var maxRetries = 2
    var saferPlan = MashupSaferPlanMapping.shipping
    /// The riser sound effect (mono or stereo, 44.1 kHz). nil renders without one.
    var riser: [[Float]]? = nil
    /// 24-bit PCM, as the prototype writes its renders; or 32-bit float.
    var floatMix = false
    /// Mixed into the cache fingerprint: change it when a model changes.
    var cacheSalt = ""
    init() {}
}

nonisolated struct MashupRunnerRequest: Sendable {
    var songs: [MashupRunnerSong]
    /// Holds one folder per song key (stems, analysis.json, cache.json). A second run reuses it.
    var workDirectory: URL
    /// Where the mix is written.
    var outputDirectory: URL
    var mixName = "mix"
    var options = MashupRunnerOptions()

    init(first: MashupRunnerSong, second: MashupRunnerSong, workDirectory: URL, outputDirectory: URL, mixName: String = "mix",
         options: MashupRunnerOptions = MashupRunnerOptions()) {
        songs = [first, second]
        self.workDirectory = workDirectory
        self.outputDirectory = outputDirectory
        self.mixName = mixName
        self.options = options
    }
}

// MARK: Result

nonisolated struct MashupRunnerAttempt: Sendable {
    var index: Int
    var plan: MashupPlan
    var gate: AutoRenderQualityGate.Report
    var glitches: MashupRenderChecks.Result
    var renderSeconds: Double
    /// Names of the glitch checks that failed (they have no safer-plan step).
    var failedGlitchChecks: [String]
    /// Steps the gate asked for that an option supports, applied to the next attempt.
    var appliedSteps: [AutoRenderQualityGate.SaferPlanStep]
    /// Steps the gate asked for that no option supports: recorded, not acted on.
    var unsupportedSteps: [AutoRenderQualityGate.SaferPlanStep]
    /// Steps an option supports but that were not applied because the retries were used up.
    var skippedSteps: [AutoRenderQualityGate.SaferPlanStep] = []
    var passed: Bool { gate.passed && glitches.passed }
}

nonisolated enum MashupRunnerOutcome: String, Sendable { case passed, gateFailed }

nonisolated struct MashupRunnerResult: Sendable {
    var outcome: MashupRunnerOutcome
    /// The last attempt's mix.
    var mixURL: URL
    var plan: MashupPlan
    var renderReport: MashupRenderReport
    /// Every attempt, in order; the last one is the one above.
    var attempts: [MashupRunnerAttempt]
    var timings: [MashupRunnerTiming]
    var peakFootprintBytes: Int
    var totalSeconds: Double
    var analyses: [MashupSongAnalysis]
    var finalGate: AutoRenderQualityGate.Report { attempts[attempts.count - 1].gate }
}

// MARK: The runner

nonisolated enum MashupEngineRunner {
    static let stemNames = ["vocals", "drums", "bass", "other"]
    /// Bump when the analyzer's output changes meaning.
    static let cacheVersion = 1

    /// The same work on a background task; cancelling the caller stops it at the next stage boundary (and inside
    /// stem separation).
    static func run(_ request: MashupRunnerRequest, stages: MashupEngineStages = .core,
                    progress: (@Sendable (MashupRunnerProgress) -> Void)? = nil) async throws -> MashupRunnerResult {
        let task = Task.detached(priority: .userInitiated) {
            try runBlocking(request, stages: stages, progress: progress, isCancelled: { Task.isCancelled })
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// The work on the calling thread. Never call this on the main thread. `isCancelled` is polled between stages and
    /// inside stages that support it; a cancelled run throws `CancellationError`.
    static func runBlocking(_ request: MashupRunnerRequest, stages: MashupEngineStages = .core,
                            progress: (@Sendable (MashupRunnerProgress) -> Void)? = nil,
                            isCancelled: @escaping () -> Bool = { false }) throws -> MashupRunnerResult {
        let started = Date()
        let session = Session(progress: progress, isCancelled: isCancelled)

        // Input checks.
        try session.timed(.input, nil) {
            guard request.songs.count == 2 else { throw MashupRunnerError(stage: .input, song: nil, reason: "two songs are needed") }
            guard request.songs[0].key != request.songs[1].key else { throw MashupRunnerError(stage: .input, song: nil, reason: "the two songs need different keys") }
            for (i, song) in request.songs.enumerated() {
                guard isSafeKey(song.key) else { throw MashupRunnerError(stage: .input, song: i, reason: "the key must be letters, digits, space, dot, dash or underscore") }
                guard FileManager.default.fileExists(atPath: song.audioFile.path) else { throw MashupRunnerError(stage: .input, song: i, reason: "the audio file does not exist") }
            }
            try FileManager.default.createDirectory(at: request.workDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
        }

        // Songs one after the other: the first one's whole-stem arrays are gone before the second's are loaded.
        var prepared: [PreparedSong] = []
        for (i, song) in request.songs.enumerated() {
            prepared.append(try prepare(song, index: i, request: request, stages: stages, session: session))
        }
        let analyses = prepared.map(\.analysis)

        var options = request.options
        var plan = try session.timed(.plan, nil) { try stages.plan(analyses[0], analyses[1], options.planner) }

        var attempts: [MashupRunnerAttempt] = []
        var lastRender: MashupRenderReport? = nil
        let mixURL = request.outputDirectory.appendingPathComponent("\(request.mixName).wav")
        let retries = max(0, min(2, options.maxRetries))
        for index in 0...retries {
            guard let lead = prepared.first(where: { $0.analysis.id == plan.settings.lead }), let guest = prepared.first(where: { $0.analysis.id == plan.settings.guest }) else {
                throw MashupRunnerError(stage: .plan, song: nil, reason: "the plan names songs (\(plan.settings.lead), \(plan.settings.guest)) the run does not have")
            }
            var renderOptions = options.renderer
            renderOptions.keepTaps = true  // the gate reads the voice taps
            let input = MashupRenderInput(plan: plan, lead: lead.analysis, guest: guest.analysis, leadSource: lead.source, guestSource: guest.source, riser: options.riser)
            let renderStart = Date()
            let render = try session.timed(.render, nil) { try stages.render(input, renderOptions) }
            let renderSeconds = Date().timeIntervalSince(renderStart)
            try session.timed(.write, nil) {
                if options.floatMix {
                    try MashupWAV.writeFloat(render.channels, sampleRate: render.sampleRate, to: mixURL)
                } else {
                    try MashupWAV.write24(render.channels, sampleRate: render.sampleRate, to: mixURL)
                }
            }
            let (gate, glitches) = try session.timed(.gate, nil) { stages.gate(render) }
            lastRender = render.report

            var attempt = MashupRunnerAttempt(index: index, plan: plan, gate: gate, glitches: glitches, renderSeconds: renderSeconds,
                                              failedGlitchChecks: glitches.checks.filter { !$0.passed }.map(\.name), appliedSteps: [], unsupportedSteps: [])
            var plannerChanges: [@Sendable (inout MashupPlanner.Options) -> Void] = []
            var rendererChanges: [@Sendable (inout MashupRenderer.Options) -> Void] = []
            var supported: [AutoRenderQualityGate.SaferPlanStep] = []
            for step in (attempt.passed ? [] : gate.saferPlan) {
                if let adjustment = options.saferPlan.adjustment(step) {
                    supported.append(step)
                    if let p = adjustment.planner { plannerChanges.append(p) }
                    if let r = adjustment.renderer { rendererChanges.append(r) }
                } else {
                    attempt.unsupportedSteps.append(step)
                }
            }
            // An identical re-render would fail the same way, so a retry needs at least one supported step.
            let retry = !attempt.passed && index < retries && !supported.isEmpty
            if retry { attempt.appliedSteps = supported } else { attempt.skippedSteps = supported }
            attempts.append(attempt)
            guard retry else { break }
            for change in plannerChanges { change(&options.planner) }
            for change in rendererChanges { change(&options.renderer) }
            if !plannerChanges.isEmpty { plan = try session.timed(.plan, nil) { try stages.plan(analyses[0], analyses[1], options.planner) } }
        }

        let last = attempts[attempts.count - 1]
        return MashupRunnerResult(outcome: last.passed ? .passed : .gateFailed, mixURL: mixURL, plan: last.plan, renderReport: lastRender!, attempts: attempts,
                                  timings: session.timings, peakFootprintBytes: MashupMemory.footprint().peak, totalSeconds: Date().timeIntervalSince(started), analyses: analyses)
    }

    // MARK: Bookkeeping

    /// Timings, progress and cancellation for one run (single thread).
    private nonisolated final class Session {
        var timings: [MashupRunnerTiming] = []
        let progress: (@Sendable (MashupRunnerProgress) -> Void)?
        let isCancelled: () -> Bool
        init(progress: (@Sendable (MashupRunnerProgress) -> Void)?, isCancelled: @escaping () -> Bool) { self.progress = progress; self.isCancelled = isCancelled }

        func report(_ stage: MashupRunnerStage, _ song: Int?, _ fraction: Double) { progress?(MashupRunnerProgress(stage: stage, song: song, fraction: fraction)) }

        /// Cancellation is checked before the stage; errors other than cancellation are typed by stage.
        func timed<T>(_ stage: MashupRunnerStage, _ song: Int?, cached: Bool = false, _ body: () throws -> T) throws -> T {
            if isCancelled() { throw CancellationError() }
            report(stage, song, 0)
            let t0 = Date()
            do {
                let value = try body()
                timings.append(MashupRunnerTiming(stage: stage, song: song, seconds: Date().timeIntervalSince(t0), cached: cached,
                                                  footprintBytes: MashupMemory.footprint().current))
                report(stage, song, 1)
                return value
            } catch is CancellationError {
                throw CancellationError()
            } catch var error as MashupRunnerError {
                if error.song == nil { error.song = song }
                throw error
            } catch {
                throw MashupRunnerError(stage: stage, song: song, reason: String(describing: error))
            }
        }
    }

    // MARK: One song

    private nonisolated struct PreparedSong {
        var analysis: MashupSongAnalysis
        var source: MashupStemSource
    }

    private nonisolated struct SourceFingerprint: Codable, Equatable {
        var version: Int
        var salt: String
        var audioBytes: Int
        var audioModified: Double
        var stemsDirectory: String?
    }

    private nonisolated struct AnalysisFingerprint: Codable, Equatable {
        var source: SourceFingerprint
        var title: String?
        var artist: String?
        var wordCount: Int
        /// A hash of the word times and text, so a different transcript recomputes the analysis. The text never leaves memory.
        var wordsHash: UInt64
        var barStarts: UInt64?
    }

    private nonisolated struct Manifest: Codable {
        var source: SourceFingerprint
        var analysis: AnalysisFingerprint?
    }

    private static func prepare(_ song: MashupRunnerSong, index: Int, request: MashupRunnerRequest, stages: MashupEngineStages,
                                session: Session) throws -> PreparedSong {
        let fm = FileManager.default
        let folder = request.workDirectory.appendingPathComponent(song.key, isDirectory: true)
        let stemsDirectory = song.stemsDirectory ?? folder.appendingPathComponent("stems", isDirectory: true)
        let manifestURL = folder.appendingPathComponent("cache.json"), analysisURL = folder.appendingPathComponent("analysis.json")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let attributes = try? fm.attributesOfItem(atPath: song.audioFile.path)
        let sourcePrint = SourceFingerprint(version: cacheVersion, salt: request.options.cacheSalt, audioBytes: (attributes?[.size] as? Int) ?? 0,
                                            audioModified: ((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970) ?? 0,
                                            stemsDirectory: song.stemsDirectory?.standardizedFileURL.path)
        let analysisPrint = AnalysisFingerprint(source: sourcePrint, title: song.title, artist: song.artist, wordCount: song.words?.count ?? 0,
                                                wordsHash: hash(song.words), barStarts: song.barStarts.map { hash($0) })
        var manifest = (try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))).flatMap { $0.source == sourcePrint ? $0 : nil }
        func stemsPresent() -> Bool { stemNames.allSatisfy { fm.fileExists(atPath: stemsDirectory.appendingPathComponent("\($0).wav").path) } }

        // Stems.
        if song.stemsDirectory != nil {
            guard stemsPresent() else { throw MashupRunnerError(stage: .separate, song: index, reason: "the given stems folder lacks one of the four stem files") }
        } else if manifest == nil || !stemsPresent() {
            manifest = nil
            try? fm.removeItem(at: analysisURL)
            try? fm.removeItem(at: stemsDirectory)
            try fm.createDirectory(at: stemsDirectory, withIntermediateDirectories: true)
            try session.timed(.separate, index) {
                try stages.separate(song.audioFile, stemsDirectory, { session.report(.separate, index, $0) }, session.isCancelled)
            }
            manifest = Manifest(source: sourcePrint, analysis: nil)
            try JSONEncoder().encode(manifest).write(to: manifestURL)
        } else {
            try session.timed(.separate, index, cached: true) {}
        }

        // Analysis.
        let analysis: MashupSongAnalysis
        if let m = manifest, m.analysis == analysisPrint, let cached = try? JSONDecoder().decode(MashupSongAnalysis.self, from: Data(contentsOf: analysisURL)) {
            try session.timed(.beatGrid, index, cached: true) {}
            try session.timed(.analyze, index, cached: true) {}
            analysis = cached
        } else {
            let bars = try session.timed(.beatGrid, index) {
                if let given = song.barStarts { return given }
                return try stages.barStarts(song.audioFile, session.isCancelled)
            }
            let computed = try session.timed(.analyze, index) {
                // The four whole stems live only inside this call.
                let input = try loadForAnalysis(stemsDirectory, id: song.key, title: song.title, artist: song.artist, barStarts: bars, words: song.words)
                return try stages.analyze(input)
            }
            // Plan from the analysis as the file holds it, so a first run and a cached run plan from the same numbers
            // (a value read back from JSON can differ from the computed one in its last bits).
            let stored = try JSONEncoder().encode(computed)
            try stored.write(to: analysisURL)
            analysis = try JSONDecoder().decode(MashupSongAnalysis.self, from: stored)
            try JSONEncoder().encode(Manifest(source: sourcePrint, analysis: analysisPrint)).write(to: manifestURL)
        }
        return PreparedSong(analysis: analysis, source: try MashupStemSource.files(in: stemsDirectory))
    }

    private static func loadForAnalysis(_ directory: URL, id: String, title: String?, artist: String?, barStarts: [Double], words: [MashupWord]?) throws -> MashupAnalyzerInput {
        var channels: [String: [[Float]]] = [:]
        for name in stemNames {
            let audio = try MashupWAV.read(directory.appendingPathComponent("\(name).wav"))
            guard audio.sampleRate == 44_100 else { throw MashupRunnerError(stage: .analyze, song: nil, reason: "\(name).wav is \(Int(audio.sampleRate)) Hz; 44.1 kHz is needed") }
            channels[name] = audio.channels
        }
        return MashupAnalyzerInput(id: id, title: title, artist: artist, sampleRate: 44_100, vocals: channels["vocals"]!, drums: channels["drums"]!,
                                   bass: channels["bass"]!, other: channels["other"]!, barStarts: barStarts, words: words)
    }

    static func isSafeKey(_ key: String) -> Bool {
        !key.isEmpty && key != "." && key != ".." && key.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || " .-_".unicodeScalars.contains($0)) }
    }

    /// FNV-1a over the bit patterns, for the cache fingerprint only.
    private static func hash(_ values: [Double]) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for v in values { for byte in withUnsafeBytes(of: v.bitPattern.littleEndian, Array.init) { h = (h ^ UInt64(byte)) &* 0x100_0000_01b3 } }
        return h
    }

    private static func hash(_ words: [MashupWord]?) -> UInt64 {
        guard let words else { return 0 }
        var h = hash(words.map(\.t))
        for w in words { for byte in w.text.utf8 { h = (h ^ UInt64(byte)) &* 0x100_0000_01b3 } }
        return h
    }
}

nonisolated extension MashupStemSource {
    /// The four stems of a song as files that are read a stretch at a time (mapped, never loaded whole).
    static func files(in directory: URL) throws -> MashupStemSource {
        var opened: [MashupStem: MashupWAV.Reader] = [:]
        for stem in MashupStem.allCases {
            let reader = try MashupWAV.Reader(directory.appendingPathComponent("\(stem.rawValue).wav"))
            guard reader.sampleRate == 44_100 else { throw MashupRunnerError(stage: .render, song: nil, reason: "\(stem.rawValue).wav is \(Int(reader.sampleRate)) Hz; 44.1 kHz is needed") }
            opened[stem] = reader
        }
        let readers = opened
        return MashupStemSource(frames: { readers[$0]!.frames }, read: { stem, range in MashupDSP.stereo(try readers[stem]!.read(range)) },
                                readBuffers: { stem, range in readers[stem]!.readBuffers(range) })
    }
}
