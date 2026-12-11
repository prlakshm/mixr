import Foundation

// The rules for when Auto uses the mashup engine and how a finished mashup lands on the timeline
// (Mixr/Models/MashupAutoLanding.swift). Track-list rules only: no audio is rendered here, so this is not an
// audio-quality test (the engine's rendered-PCM tests are the `mashuprender` and `runner` suites).

var failures = 0
var passes = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    if ok { passes += 1 } else { failures += 1 }
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
}

func song(_ title: String, url: Bool = true, clips: Int = 1, muted: Bool = false, soloed: Bool = false) -> MixrTrack {
    var t = MixrTrack(id: UUID(), title: title, artist: "Someone", duration: "3:00", durationSeconds: 180, bpm: 120, key: "C",
                      color: .pink, volume: 0.75, isMuted: muted, url: url ? URL(fileURLWithPath: "/tmp/\(title).m4a") : nil,
                      artworkData: nil, clips: (0..<clips).map { MixrClip(id: UUID(), start: CGFloat($0) * 50, length: 48) })
    t.isSoloed = soloed
    return t
}
func sfxTrack() -> MixrTrack {
    var t = song("Sound Effects")
    t.trackType = .soundEffect
    return t
}

// MARK: - 1. When the engine applies

do {
    let a = song("First"), b = song("Second"), c = song("Third")
    check("two songs: the engine applies, in track order (the first leads)",
          MashupAutoLanding.pair(in: [a, b]).map { $0.first.id == a.id && $0.second.id == b.id } ?? false)
    check("two songs, order swapped: the other one leads",
          MashupAutoLanding.pair(in: [b, a]).map { $0.first.id == b.id } ?? false)
    check("one song: the 1.0 Auto", MashupAutoLanding.pair(in: [a]) == nil)
    check("three songs: the 1.0 Auto", MashupAutoLanding.pair(in: [a, b, c]) == nil)
    check("no songs: the 1.0 Auto", MashupAutoLanding.pair(in: []) == nil)
    check("the sound-effects track does not count as a song",
          MashupAutoLanding.pair(in: [a, b, sfxTrack()]) != nil && MashupAutoLanding.pair(in: [a, sfxTrack()]) == nil)
    check("a song with no audio file: the 1.0 Auto", MashupAutoLanding.pair(in: [a, song("No file", url: false)]) == nil)
    check("a song with no clips left: the 1.0 Auto", MashupAutoLanding.pair(in: [a, song("Empty", clips: 0)]) == nil)
    check("muted songs still count (a landed mashup mutes them, and Auto can be run again)",
          MashupAutoLanding.pair(in: [song("M1", muted: true), song("M2", muted: true)]) != nil)
}

// MARK: - 2. How a mashup lands

do {
    let a = song("First", clips: 3, soloed: true), b = song("Second", clips: 2), sfx = sfxTrack()
    let before = [a, b, sfx]
    let mix = URL(fileURLWithPath: "/tmp/mashup.wav")
    let trackID = UUID(), clipID = UUID()
    let after = MashupAutoLanding.land(mix: mix, seconds: 187.4, bpm: 118, color: .red, first: a, second: b, in: before, trackID: trackID, clipID: clipID)

    check("one track is added, first in the list", after.count == 4 && after[0].id == trackID)
    let m = after[0]
    check("the new track holds the mix: its file, both songs' names, the mix's tempo and length",
          m.url == mix && m.title == "First × Second" && m.bpm == 118 && m.durationSeconds == 187.4 && m.duration == "3:07",
          "\(m.title), \(m.duration)")
    check("one clip from the start, as long as the mix, at full level, unmuted",
          m.clips.count == 1 && m.clips[0].id == clipID && m.clips[0].start == 0
            && abs(MixrTimeline.seconds(fromUnits: m.clips[0].length) - 187.4) < 1e-6
            && m.clips[0].volume == 1 && m.clips[0].playbackSpeed == 1 && m.clips[0].sourceOffsetSeconds == 0
            && m.volume == 1 && !m.isMuted && !m.isSoloed)
    check("the new track is marked as a mashup of the two songs, lead first", m.mashupOf == [a.id, b.id])
    check("the two songs stay, in order, muted and no longer soloed",
          after[1].id == a.id && after[2].id == b.id && after[1].isMuted && after[2].isMuted && !after[1].isSoloed && !after[2].isSoloed)
    check("the songs' clips, level, name and file are untouched",
          after[1].clips == a.clips && after[2].clips == b.clips && after[1].volume == a.volume && after[1].url == a.url && after[1].title == a.title)
    check("the sound-effects track is untouched and stays last", after[3] == sfx)
    check("the input list is not changed (Undo restores it)", before[0] == a && before[1] == b && !before[0].isMuted)

    // Auto run again on the landed project: the same two songs are found, and the earlier mashup is replaced.
    let again = MashupAutoLanding.pair(in: after)
    check("with a mashup landed, the same two songs are still the pair", again.map { $0.first.id == a.id && $0.second.id == b.id } ?? false)
    if let again {
        let second = MashupAutoLanding.land(mix: URL(fileURLWithPath: "/tmp/mashup2.wav"), seconds: 190, bpm: 118, color: .red,
                                            first: again.first, second: again.second, in: after)
        check("a second mashup of the same songs replaces the first one",
              second.count == 4 && second.filter { $0.mashupOf != nil }.count == 1 && second[0].url?.lastPathComponent == "mashup2.wav")
    }

    // Saved and loaded: the mark survives, and a project saved before the mark existed still loads.
    let data = try JSONEncoder().encode(after)
    let loaded = try JSONDecoder().decode([MixrTrack].self, from: data)
    check("the mashup mark survives saving and loading", loaded[0].mashupOf == [a.id, b.id] && loaded[1].mashupOf == nil)
    var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as! [String: Any]
    old.removeValue(forKey: "mashupOf")
    let oldTrack = try JSONDecoder().decode(MixrTrack.self, from: JSONSerialization.data(withJSONObject: old))
    check("a track saved by 1.0 (no mark) loads as an ordinary song", oldTrack.mashupOf == nil && oldTrack.title == a.title)
} catch {
    check("landing", false, "\(error)")
}

// MARK: - 3. An export stops where the last audible clip ends

do {
    // 48 timeline units is a song's placeholder length here; the mix is shorter than the two muted songs under it.
    let a = song("First"), b = song("Second")
    let landed = MashupAutoLanding.land(mix: URL(fileURLWithPath: "/tmp/m.wav"), seconds: 20, bpm: 120, color: .red, first: a, second: b, in: [a, b])
    let songEnd = MixrTimeline.seconds(fromUnits: 48)
    check("fixture: the muted songs run longer than the mix", songEnd > 20.5, "\(songEnd) s")
    check("the old length (every clip, muted or not) is the longer song's: an export would end in silence",
          abs(MixrTimeline.remixDurationSeconds(tracks: landed) - songEnd) < 1e-6)
    check("the export length is the mix's: muted songs add nothing", abs(MixrTimeline.audibleDurationSeconds(tracks: landed) - 20) < 1e-6,
          "\(MixrTimeline.audibleDurationSeconds(tracks: landed)) s")
    check("no mute, no solo: the same length as before", MixrTimeline.audibleDurationSeconds(tracks: [a, b]) == MixrTimeline.remixDurationSeconds(tracks: [a, b]))
    var soloShort = landed
    soloShort[1].isMuted = false; soloShort[2].isMuted = false; soloShort[0].isSoloed = true
    check("a solo leaves the other tracks out of the length", abs(MixrTimeline.audibleDurationSeconds(tracks: soloShort) - 20) < 1e-6)
    var allMuted = [a, b]
    allMuted[0].isMuted = true; allMuted[1].isMuted = true
    check("everything muted: the whole timeline's length, as before", MixrTimeline.audibleDurationSeconds(tracks: allMuted) == MixrTimeline.remixDurationSeconds(tracks: allMuted))
}

// MARK: - 4. Mixes no saved project uses are deleted at launch, and nothing else is

do {
    let fm = FileManager.default
    let store = fm.temporaryDirectory.appendingPathComponent("mixr-cleanup-\(UUID().uuidString)/ImportedAudio", isDirectory: true)
    defer { try? fm.removeItem(at: store.deletingLastPathComponent()) }
    func put(_ folder: String, _ name: String, bytes: Int = 1000) -> URL {
        let dir = store.appendingPathComponent(folder, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        fm.createFile(atPath: url.path, contents: Data(count: bytes))
        return url
    }
    func there(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    func mixName() -> String { "mashup-\(UUID().uuidString).wav" }

    let songA = put("A", "Arlo Vance - Night Signals.m4a")
    let unusedSong = put("B", "Nobody - Left Behind.mp3")
    let lookalike = put("C", "mashup-live at the lake.wav")                    // a song the user imported
    let usedMix = put("D", mixName())
    let movedMix = put("E", mixName())                                         // saved under an older container path
    let undone = put("F", mixName(), bytes: 4000)
    let replaced = put("G", mixName(), bytes: 6000)
    let sharedFolderMix = put("H", mixName(), bytes: 500)
    let sharedFolderOther = put("H", "notes.txt")
    let rootFile = store.appendingPathComponent(mixName())                     // not in a folder: not the engine's layout
    fm.createFile(atPath: rootFile.path, contents: Data(count: 10))

    let used = [songA.path, usedMix.path, "/var/mobile/Containers/Data/Application/OLD-CONTAINER/Library/Application Support/ImportedAudio/E/" + movedMix.lastPathComponent]

    check("mix names: only mashup-<UUID>.wav is the engine's", MashupMixCleanup.isMixName(usedMix.lastPathComponent)
          && !MashupMixCleanup.isMixName("mashup-live at the lake.wav") && !MashupMixCleanup.isMixName("mashup-.wav") && !MashupMixCleanup.isMixName("song.wav"))
    check("before: the store holds five mixes, three of them unused (nothing ever deleted them)",
          MashupMixCleanup.mixes(in: store).count == 5 && MashupMixCleanup.unused(in: store, usedPaths: used).count == 3,
          "\(MashupMixCleanup.mixes(in: store).count) mixes, \(MashupMixCleanup.unused(in: store, usedPaths: used).count) unused")
    let freed = MashupMixCleanup.removeUnused(in: store, usedPaths: used)
    check("the three unused mixes are deleted and their sizes counted", freed.files == 3 && freed.bytes == 10500 && !there(undone) && !there(replaced) && !there(sharedFolderMix), "\(freed)")
    check("a mix a saved project uses stays", there(usedMix))
    check("a mix saved under an older container path still counts as used", there(movedMix))
    check("imported songs are never touched, used or not, even one named mashup-…", there(songA) && there(unusedSong) && there(lookalike))
    check("a folder that held only the mix goes with it; a folder with anything else stays", !there(undone.deletingLastPathComponent()) && there(sharedFolderOther))
    check("a file outside the engine's layout is left alone", there(rootFile))
    let again = MashupMixCleanup.removeUnused(in: store, usedPaths: used)
    check("a second pass deletes nothing", again.files == 0 && again.bytes == 0)
    let none = MashupMixCleanup.removeUnused(in: store.appendingPathComponent("missing"), usedPaths: [])
    check("no store folder: nothing happens", none.files == 0)
}

// MARK: - 5. Auto mixes the songs already on the timeline: no rendered track
//
// The owner's rule (2026-12-11): Auto splits, treats and arranges the existing tracks; it never adds a rendered mix.

do {
    check("Auto does not land a rendered mix on a new track", MashupAutoLanding.landsRenderedMix == false)
    let a = song("Song A"), b = song("Song B")
    switch AutoRemixRunner.runEntireProject(tracks: [a, b], seed: 7) {
    case .success(let tracks, _, _):
        let songs = tracks.filter { !$0.isSFXTrack }
        check("the same two song tracks come back, in order, and nothing else holds a song", songs.map(\.id) == [a.id, b.id])
        check("no track is a rendered mashup", tracks.allSatisfy { $0.mashupOf == nil })
        check("both songs still play: neither is muted", songs.allSatisfy { !$0.isMuted })
        check("both songs still point at their own audio", songs.map(\.url) == [a.url, b.url])
        check("the edit is on the clips: both songs hold clips after Auto", songs.allSatisfy { !$0.clips.isEmpty })
        let edited = songs.contains { t in
            t.clips.count > 1 || t.clips.contains { $0.transitionIn.type != .none || $0.transitionOut.type != .none || $0.sourceOffsetSeconds > 0 }
        }
        check("at least one song was cut or joined with a transition", edited)
    case .failure(let message):
        check("Auto on two songs produces an arrangement", false, message)
    }
}

print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
