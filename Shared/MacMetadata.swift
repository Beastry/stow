import Foundation

/// Extended attributes (Finder tags, comments, resource forks) and how they travel in a ZIP: as
/// AppleDouble `._name` files under `__MACOSX/`, the way Archive Utility and `ditto` write them.
nonisolated enum MacMetadata {
    /// Attributes the system adds on its own, or that only mean something on this Mac.
    static let ignoredAttributes: Set<String> = [
        "com.apple.provenance", "com.apple.macl", "com.apple.rootless", "com.apple.lastuseddate#PS",
    ]

    static let folderName = "__MACOSX"
    /// Stands in for `folderName` while 7-Zip writes a ZIP: it sorts after any name people use.
    static let lastFolderName = "\u{10FFFD}MACOSX"

    /// macOS's own tools (Archive Utility, `ditto`) read a ZIP from front to back, and give an item its
    /// details only when they come after it. 7-Zip sorts what it adds to a ZIP and what stays in one by
    /// name, so "__MACOSX" is after "Photos" but before "photos" and "写真", whose tags would be lost.
    /// Then it goes by `lastFolderName` until the ZIP is written; renaming keeps the order.
    static func mustSortLast(among names: some Sequence<String>) -> Bool {
        names.contains { folderName.unicodeScalars.lexicographicallyPrecedes($0.unicodeScalars) }
    }

    /// Renames what `sequester` made in `root` when it has to sort last; false when it's fine as it is.
    static func sortLast(in root: URL) throws(EngineError) -> Bool {
        let manager = FileManager.default
        do {
            let names = try manager.contentsOfDirectory(atPath: root.path)
            guard names.contains(folderName), mustSortLast(among: names) else { return false }
            try manager.moveItem(at: root.appending(path: folderName), to: root.appending(path: lastFolderName))
            return true
        } catch { throw EngineError(error) }
    }

    private static let quarantine = "com.apple.quarantine"
    /// Set on the engine's copy of a file whose original is quarantined. The engine's sandbox marks
    /// every copy it writes, and won't let the original's mark be set, so the copy can't tell by itself.
    private static let quarantineNote = "app.stow.quarantined"

    /// What `TreeStream` hands to the engine: the attributes worth carrying, a quarantine as a note.
    static func attributesToSend(at path: String) -> [(name: String, value: [UInt8])] {
        attributes(at: path).map { $0.name == quarantine ? (quarantineNote, [1]) : $0 }
    }

    /// What not to pack from the engine's copy at `path`.
    private static func ignoredAttributes(ofCopyAt path: String) -> Set<String> {
        let isNoted = getxattr(path, quarantineNote, nil, 0, 0, XATTR_NOFOLLOW) >= 0
        return ignoredAttributes.union(isNoted ? [quarantineNote] : [quarantineNote, quarantine])
    }

    /// The attributes worth carrying, without following links.
    static func attributes(at path: String) -> [(name: String, value: [UInt8])] {
        let length = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: length)
        guard listxattr(path, &buffer, length, XATTR_NOFOLLOW) == length else { return [] }
        let names = buffer.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        return names.filter { !ignoredAttributes.contains($0) }.compactMap { name in
            let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { return nil }
            var value = [UInt8](repeating: 0, count: size)
            guard getxattr(path, name, &value, size, 0, XATTR_NOFOLLOW) == size else { return nil }
            return (name, value)
        }
    }

    /// Writes `__MACOSX/<path>/._<name>` inside `root` for every item there whose attributes are worth
    /// keeping. Links carry none. `root` holds the engine's copies, made from `attributesToSend`.
    static func sequester(in root: URL) throws(EngineError) {
        let fileManager = FileManager.default
        guard let walker = fileManager.enumerator(atPath: root.path) else { return }
        var pending: [(path: String, ignored: Set<String>)] = []
        for case let path as String in walker {
            if path == folderName || path.hasPrefix(folderName + "/") {
                walker.skipDescendants()
                continue
            }
            let full = root.appending(path: path).path
            var info = stat()
            guard lstat(full, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { continue }
            let ignored = ignoredAttributes(ofCopyAt: full)
            guard attributes(at: full).contains(where: { !ignored.contains($0.name) }) else { continue }
            pending.append((path, ignored))
        }
        for (path, ignored) in pending {
            let parent = (path as NSString).deletingLastPathComponent
            let companion = "._" + (path as NSString).lastPathComponent
            // The longest names (255 UTF-16 units) leave no room for the prefix. Such a file goes without
            // its details: every download has some, and one long name mustn't stop the whole archive.
            guard companion.utf16.count <= Int(NAME_MAX) else { continue }
            let folder = root.appending(path: folderName).appending(path: parent, directoryHint: .isDirectory)
            let double = folder.appending(path: companion)
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                throw EngineError(error)
            }
            guard pack(root.appending(path: path).path, into: double.path, ignoring: ignored) else {
                throw EngineError(.failed, String(localized: "Couldn’t keep the Finder details of “\((path as NSString).lastPathComponent)”."))
            }
        }
    }

    /// `copyfile`'s AppleDouble packing, skipping the `ignored` attributes.
    private static func pack(_ source: String, into destination: String, ignoring ignored: Set<String>) -> Bool {
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard what == COPYFILE_COPY_XATTR, stage == COPYFILE_START, let state else { return COPYFILE_CONTINUE }
            var name: UnsafePointer<CChar>?
            copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &name)
            guard let name, let context else { return COPYFILE_CONTINUE }
            let ignored = context.assumingMemoryBound(to: Set<String>.self).pointee
            return ignored.contains(String(cString: name)) ? COPYFILE_SKIP : COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        return withUnsafePointer(to: ignored) { context in
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context)
            return copyfile(source, destination, state, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0
        }
    }
}
