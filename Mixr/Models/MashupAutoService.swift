import Foundation

// MARK: - Mashup engine behind Auto: what the caller gets back
//
// Runs the engine runner on two songs and turns its result into the one decision the app needs: a mix that passed the
// quality gate, or "use the 1.0 Auto arrangement instead", with a short line to show when the gate is the reason.
//
//   passed the gate (first try or after a safer step)  -> .mashup
//   passed the gate but is far shorter than the lead   -> .fallBack(.qualityCheck), with a notice
//   no attempt passed the gate                         -> .fallBack(.qualityCheck), with a notice
//   a stage failed (decode, model, disk)               -> .fallBack(.engineError), with a notice
//   cancelled                                          -> throws CancellationError
//
// A mix that failed the gate is deleted and never returned, so no caller can present it. Reporting a failure is the
// caller's job, and only when the fallback arrangement cannot be produced either.
//
// NOT connected to the Auto button. How a passing mix lands on the timeline, and which Auto scopes use the engine, are
// open product questions.

nonisolated struct MashupAutoSong: Sendable {
    var id: UUID
    var audioFile: URL
    var title: String?
    var artist: String?
}

nonisolated enum MashupAutoOutcome: Sendable {
    enum FallBackReason: Sendable, Equatable {
        /// Names of the checks the last attempt failed.
        case qualityCheck([String])
        case engineError(String)
    }
    case mashup(MashupRunnerResult)
    case fallBack(FallBackReason)

    /// One short line for the user, or nil when there is nothing to explain.
    var notice: String? {
        switch self {
        case .mashup: nil
        case .fallBack(.qualityCheck): "The automatic mashup didn’t pass its quality check, so Mixr made a standard arrangement."
        case .fallBack(.engineError): "The automatic mashup couldn’t be made, so Mixr made a standard arrangement."
        }
    }
}

nonisolated enum MashupAutoService {
    /// `songs` in the order the user picked them: the first one leads. Stems and analyses are cached in `cacheDirectory`
    /// for these two songs only; folders of other songs are removed first (a song's stems take 100 to 200 MB).
    /// A mashup keeps the song: the mix must run at least this share of the lead song's length. On the six real test
    /// pairs the share is 0.85 to 1.06. Two songs with no singing came out at 0.39 (the mix ends after the last sung
    /// line, and there was none past the first minute): that is not a mashup of the songs, so it falls back.
    static let minimumShareOfLead = 0.6
    static let keepsTheSongCheck = "keepsTheSong"

    static func run(first: MashupAutoSong, second: MashupAutoSong, cacheDirectory: URL, outputDirectory: URL, options: MashupRunnerOptions = MashupRunnerOptions(),
                    stages: MashupEngineStages, minimumShareOfLead: Double = MashupAutoService.minimumShareOfLead,
                    progress: (@Sendable (MashupRunnerProgress) -> Void)? = nil) async throws -> MashupAutoOutcome {
        let keys = [first.id.uuidString, second.id.uuidString]
        pruneCache(cacheDirectory, keeping: Set(keys))
        func song(_ s: MashupAutoSong, _ key: String) -> MashupRunnerSong { MashupRunnerSong(audioFile: s.audioFile, key: key, title: s.title, artist: s.artist) }
        var options = options
        options.planner.firstPickedLeads = true
        let request = MashupRunnerRequest(first: song(first, keys[0]), second: song(second, keys[1]), workDirectory: cacheDirectory,
                                          outputDirectory: outputDirectory, mixName: "mashup-\(UUID().uuidString)", options: options)
        let mix = outputDirectory.appendingPathComponent("\(request.mixName).wav")
        do {
            let result = try await MashupEngineRunner.run(request, stages: stages, progress: progress)
            if result.outcome == .passed {
                if let lead = result.analyses.first(where: { $0.id == result.plan.settings.lead }), lead.duration > 0,
                   let reader = try? MashupWAV.Reader(mix), reader.sampleRate > 0,
                   Double(reader.frames) / reader.sampleRate < minimumShareOfLead * lead.duration {
                    try? FileManager.default.removeItem(at: mix)
                    return .fallBack(.qualityCheck([keepsTheSongCheck]))
                }
                return .mashup(result)
            }
            try? FileManager.default.removeItem(at: mix)
            let last = result.attempts[result.attempts.count - 1]
            return .fallBack(.qualityCheck(last.gate.failures.map(\.id.rawValue) + last.failedGlitchChecks))
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: mix)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: mix)
            return .fallBack(.engineError(String(describing: error)))
        }
    }

    /// Removes song folders (named by a UUID) other than `keeping`. Anything else in the folder is left alone.
    static func pruneCache(_ directory: URL, keeping: Set<String>) {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            let name = url.lastPathComponent
            if UUID(uuidString: name) != nil && !keeping.contains(name) { try? fm.removeItem(at: url) }
        }
    }
}
