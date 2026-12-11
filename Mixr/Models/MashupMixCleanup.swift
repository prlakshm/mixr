import Foundation

/// Mashup mixes the engine wrote into the imported-audio store (`<store>/<folder>/mashup-<UUID>.wav`, about 16 MB a
/// minute) that no saved project uses any more: an undone mashup, one a later run replaced, one whose project was
/// deleted, or a file a crash left behind.
///
/// Run at launch only. Undo history is per session, so at launch nothing but the saved projects can still need a
/// mix; during a session an undone mashup must keep its file for Redo. Only files with the engine's own name are
/// ever removed: imported songs are not touched.
nonisolated enum MashupMixCleanup {
    /// True for the engine's own mix name, `mashup-<UUID>.wav`. A song the user imported that merely starts with
    /// "mashup-" does not match.
    static func isMixName(_ name: String) -> Bool {
        guard name.hasPrefix("mashup-"), name.hasSuffix(".wav") else { return false }
        return UUID(uuidString: String(name.dropFirst("mashup-".count).dropLast(".wav".count))) != nil
    }

    /// A mix's place inside the store, `<folder>/mashup-<UUID>.wav`, whatever container the path was saved in
    /// (an app update can move the container). Nil when the path is not an engine mix.
    static func key(forPath path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, let name = parts.last, isMixName(String(name)) else { return nil }
        return parts[parts.count - 2] + "/" + name
    }

    /// Every engine mix in the store's folders.
    static func mixes(in store: URL) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        for folder in (try? fm.contentsOfDirectory(at: store, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where isMixName(file.lastPathComponent) {
                found.append(file)
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// The mixes none of `usedPaths` (the audio paths of every track in every saved project) names.
    static func unused(in store: URL, usedPaths: [String]) -> [URL] {
        let used = Set(usedPaths.compactMap(key(forPath:)))
        return mixes(in: store).filter { key(forPath: $0.path).map(used.contains) != true }
    }

    /// Deletes the unused mixes, and a mix's folder when the mix was all it held. Returns what was freed.
    @discardableResult
    static func removeUnused(in store: URL, usedPaths: [String]) -> (files: Int, bytes: Int64) {
        let fm = FileManager.default
        var files = 0
        var bytes: Int64 = 0
        for file in unused(in: store, usedPaths: usedPaths) {
            let size = ((try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
            guard (try? fm.removeItem(at: file)) != nil else { continue }
            files += 1
            bytes += size
            let folder = file.deletingLastPathComponent()
            if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? fm.removeItem(at: folder) }
        }
        return (files, bytes)
    }
}
