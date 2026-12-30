import Foundation

/// macOS lists the names on an exFAT disk with the accents apart from their letters, whichever way they were
/// written, but deletes an item only under the spelling it was written with. So it finds "Über uns.md", opens and
/// renames it, and says there's no such file when it's to be deleted, along with every folder it's in. Seen in
/// macOS 27.3. Giving the item the name it's listed under, which is also what Finder would have written, cures it.
nonisolated enum ExFATNames {
    static func isExFAT(_ path: String) -> Bool {
        var info = statfs()
        return statfs(path, &info) == 0 && ExclusivePublication.type(of: info) == "exfat"
    }

    /// Gives everything in `folder` the name it's listed under. Folders keep their dates.
    static func respell(in folder: URL) {
        let stream = folder.path.withCString { path in
            var paths = [UnsafeMutablePointer(mutating: path), nil]
            return fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil)
        }
        guard let stream else { return }
        defer { fts_close(stream) }
        var touched: Set<String> = []
        while let item = fts_read(stream)?.pointee {
            guard item.fts_level > 0 || item.fts_info == FTS_DP else { continue }
            let path = String(cString: item.fts_path)
            if item.fts_info == FTS_DP {
                guard touched.remove(path) != nil, let info = item.fts_statp?.pointee else { continue }
                utimensat(AT_FDCWD, path, [info.st_atimespec, info.st_mtimespec], 0)
            } else if let written = spelledTogether(PathParts.name(of: path)) {
                let parent = PathParts.folder(of: path)
                if rename(parent + "/" + written, to: path, in: parent) { touched.insert(parent) }
            }
        }
    }

    /// By way of another name: from one spelling to the other, macOS takes off a download's mark when a sandboxed
    /// app renames the item. Seen in macOS 27.3.
    private static func rename(_ written: String, to path: String, in parent: String) -> Bool {
        let between = parent + "/.stow-name-" + UUID().uuidString
        guard Darwin.rename(written, between) == 0 else { return false }
        if Darwin.rename(between, path) == 0 { return true }
        _ = Darwin.rename(between, written)
        return false
    }

    /// `FileManager.removeItem`, for what may hold such names.
    @discardableResult
    static func remove(_ item: URL) -> Bool {
        if (try? FileManager.default.removeItem(at: item)) != nil { return true }
        guard isExFAT(item.path) else { return false }
        respell(in: item)
        return (try? FileManager.default.removeItem(at: item)) != nil
    }

    /// How another app may have written the name, when that isn't how it's listed.
    private static func spelledTogether(_ name: String) -> String? {
        guard !name.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let together = name.precomposedStringWithCanonicalMapping
        return together.utf8.elementsEqual(name.utf8) ? nil : together
    }
}
