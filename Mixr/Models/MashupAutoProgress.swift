import Foundation
import Combine

// MARK: - What the wait for an automatic mashup shows
//
// The engine reports a stage, the song it is on and how far that stage is. This turns the reports into one line of
// text and one overall fraction. The weights are each stage's share of a whole run as measured on the six test pairs
// (separation dominates); they only shape the bar, nothing is decided from them.

nonisolated enum MashupAutoProgressText {
    static func line(_ p: MashupRunnerProgress) -> String {
        // Every line fits on one line of the card and says what is being done right now (the owner's rules,
        // 2026-12-11): keep each under about 32 characters.
        let song = p.song.map { ", song \($0 + 1) of 2" } ?? ""
        switch p.stage {
        case .input: return "Reading your songs…"
        case .separate: return "Separating vocals\(song)…"
        case .beatGrid: return "Finding the beat\(song)…"
        case .analyze: return "Finding the chorus\(song)…"
        case .plan: return "Planning who sings when…"
        case .render:
            switch p.renderPhase {
            case .weaving: return "Weaving the two songs together…"
            case .introAndEnding: return "Shaping the intro and ending…"
            case .loudness: return "Balancing the loudness…"
            case .tempoAndKey, nil: return "Matching tempo and key…"
            }
        case .gate: return "Checking for clicks and gaps…"
        case .write: return "Saving your mashup…"
        }
    }

    /// Share of a run, per song for the per-song stages.
    static func weight(_ stage: MashupRunnerStage) -> Double {
        switch stage {
        case .input: 0
        case .separate: 0.30
        case .beatGrid: 0.07
        case .analyze: 0.06
        case .plan: 0
        case .render: 0.11
        case .gate: 0.02
        case .write: 0.01
        }
    }

    /// 0...1 over the whole run. The per-song stages run song by song (separate, beat grid, analyze for the first song,
    /// then for the second), then plan, render, gate and write once.
    static func overall(_ p: MashupRunnerProgress) -> Double {
        let perSong: [MashupRunnerStage] = [.separate, .beatGrid, .analyze]
        let songTotal = perSong.map(weight).reduce(0, +)
        let fraction = min(max(p.fraction, 0), 1)
        if let i = perSong.firstIndex(of: p.stage) {
            let before = perSong[..<i].map(weight).reduce(0, +)
            return Double(p.song ?? 0) * songTotal + before + weight(p.stage) * fraction
        }
        let tail: [MashupRunnerStage] = [.plan, .render, .gate, .write]
        guard let i = tail.firstIndex(of: p.stage) else { return 0 }
        return min(1, 2 * songTotal + tail[..<i].map(weight).reduce(0, +) + weight(p.stage) * fraction)
    }
}

/// Published to the overlay. The bar never moves backwards (a safer second attempt renders and checks again).
@MainActor
final class MashupAutoProgress: ObservableObject {
    @Published private(set) var line = MashupAutoProgressText.line(MashupRunnerProgress(stage: .input, song: nil, fraction: 0))
    @Published private(set) var fraction = 0.0

    func reset() {
        line = MashupAutoProgressText.line(MashupRunnerProgress(stage: .input, song: nil, fraction: 0))
        fraction = 0
    }

    func update(_ p: MashupRunnerProgress) {
        line = MashupAutoProgressText.line(p)
        fraction = max(fraction, MashupAutoProgressText.overall(p))
    }
}
