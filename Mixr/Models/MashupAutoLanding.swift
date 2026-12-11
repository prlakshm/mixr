import Foundation

// MARK: - Mashup engine behind Auto: when it applies, and how a finished mashup lands on the timeline
//
// Decided by the owner on 2026-12-11:
//   - Entire Project with exactly two songs uses the mashup engine; everything else keeps the 1.0 Auto.
//   - A mashup that passed the quality check lands as one clip on a new track above the songs; the two songs stay on
//     the timeline, muted. One Undo puts everything back.
//
// Reversed by the owner later the same day: Auto must mix the songs already on the timeline (split, effects, SFX,
// tune) and must not add a rendered track. `landsRenderedMix` is therefore off: Entire Project with two songs runs the
// plan pipeline, which edits the existing clips. The engine and the landing below stay in the tree, switched off.
//
// Pure functions over the track list, so the rules are tested without the app (DevTests/MashupAutoLandingTests.swift).

enum MashupAutoLanding {
    /// Whether Auto renders a two-song mashup onto a new track. Off: Auto edits the existing tracks instead.
    static let landsRenderedMix = false

    /// The two songs a mashup is made from, in track order (the first one leads): the project's song tracks that hold
    /// audio and at least one clip, leaving out sound effects and earlier mashups. nil unless there are exactly two.
    static func pair(in tracks: [MixrTrack]) -> (first: MixrTrack, second: MixrTrack)? {
        let songs = tracks.filter { !$0.isSFXTrack && $0.mashupOf == nil }
        guard songs.count == 2, songs.allSatisfy({ $0.url != nil && !$0.clips.isEmpty }) else { return nil }
        return (songs[0], songs[1])
    }

    static func title(_ first: MixrTrack, _ second: MixrTrack) -> String { "\(first.title) × \(second.title)" }

    /// The track list with the mashup landed:
    ///   - a new track first in the list, with one clip from the start holding the whole mix at full level (the mix is
    ///     already mastered);
    ///   - the two songs it was made from muted and no longer soloed, their clips untouched;
    ///   - an earlier mashup of the same two songs replaced; every other track left as it is.
    static func land(mix: URL, seconds: Double, bpm: Int?, color: MixrWaveformColor, first: MixrTrack, second: MixrTrack,
                     in tracks: [MixrTrack], trackID: UUID = UUID(), clipID: UUID = UUID()) -> [MixrTrack] {
        let sources = [first.id, second.id]
        var out = tracks.filter { $0.mashupOf.map { Set($0) != Set(sources) } ?? true }
        for i in out.indices where sources.contains(out[i].id) {
            out[i].isMuted = true
            out[i].isSoloed = false
        }
        let whole = Int(seconds.rounded())
        var track = MixrTrack(
            id: trackID,
            title: title(first, second),
            artist: "Mashup",
            duration: String(format: "%d:%02d", whole / 60, whole % 60),
            durationSeconds: seconds,
            bpm: bpm,
            key: nil,
            color: color,
            volume: 1.0,
            isMuted: false,
            url: mix,
            artworkData: nil,
            clips: [MixrClip(id: clipID, start: 0, length: max(MixrTimeline.minClipLengthUnits, MixrTimeline.units(fromSeconds: seconds)))]
        )
        track.mashupOf = sources
        out.insert(track, at: 0)
        return out
    }
}
