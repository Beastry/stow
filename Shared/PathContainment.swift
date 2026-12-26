import Foundation

/// Keeps every extracted item inside the folder it was extracted into.
///
/// Three layers, outermost first: the engine's sandbox can only write to the staging folder it was
/// handed; 7-Zip rewrites `../` and absolute names and refuses links that point outside; and
/// `audit(staging:)` checks what actually landed on disk before anything is moved into place.
nonisolated enum PathContainment {
    /// The relative path an archive entry is written to: empty and `.` components dropped, `..`
    /// dropped (a trailing `..` becomes `_`), leading `/` removed. This mirrors 7-Zip 26.06 exactly —
    /// a test extracts hostile names with the bundled `7zz` and compares.
    static func containedPath(for archivePath: String) -> String {
        if isPlain(archivePath) { return archivePath }
        let parts = PathParts.names(in: archivePath)
        var result: [Substring] = []
        for (index, part) in parts.enumerated() {
            switch part {
            case ".": continue
            case "..": if index == parts.count - 1 { result.append("_") }
            default: result.append(part)
            }
        }
        return result.isEmpty ? "_" : result.joined(separator: "/")
    }

    /// The archive's own top folder, as `tar czf x.tgz .` stores it (`.` or `./`). 7-Zip writes nothing
    /// for it, so it isn't a folder in the archive.
    static func isRoot(_ archivePath: String) -> Bool {
        archivePath.utf8.first == UInt8(ascii: ".") && PathParts.names(in: archivePath).allSatisfy { $0 == "." }
    }

    /// Whether the stored name tries to leave the destination (`..` anywhere, or absolute).
    static func escapes(_ archivePath: String) -> Bool {
        PathParts.isAbsolute(archivePath) || (hasDoubleDot(archivePath) && PathParts.names(in: archivePath).contains(".."))
    }

    private static func hasDoubleDot(_ path: String) -> Bool {
        var previous: UInt8 = 0
        for byte in path.utf8 {
            if byte == UInt8(ascii: "."), previous == byte { return true }
            previous = byte
        }
        return false
    }

    /// Already relative and clean — no empty, `.` or `..` components — so containment leaves it
    /// as it is. One pass over the bytes; most names in most archives take this path.
    static func isPlain(_ path: String) -> Bool {
        var componentLength = 0, dots = 0
        for byte in path.utf8 {
            if byte == UInt8(ascii: "/") {
                if componentLength == 0 || componentLength == dots { return false }
                componentLength = 0
                dots = 0
            } else {
                componentLength += 1
                if byte == UInt8(ascii: "."), dots == componentLength - 1 { dots += 1 }
            }
        }
        return componentLength > 0 && componentLength != dots
    }

    /// Lexical check for a link stored at `linkPath` (relative to the destination) pointing at
    /// `target`. Used for listing-time Checkup; `audit` does the authoritative on-disk check.
    static func linkEscapes(linkPath: String, target: String) -> Bool {
        if PathParts.isAbsolute(target) { return true }
        var stack = PathParts.names(in: containedPath(for: linkPath)).dropLast()
        for part in PathParts.names(in: target) {
            switch part {
            case ".": continue
            case "..":
                if stack.isEmpty { return true }
                stack.removeLast()
            default: stack.append(part)
            }
        }
        return false
    }

    /// Component-wise containment of two already-resolved absolute paths.
    static func isInside(_ path: String, root: String) -> Bool {
        PathParts.names(in: path).starts(with: PathParts.names(in: root))
    }

    struct Audit: Equatable, Sendable {
        var removedLinks: [RemovedLink] = []
        var removedItems: [String] = []
    }

    /// Walks an extracted tree and removes anything that could reach outside `root`: symbolic links
    /// whose target resolves outside it (following link chains on disk), and device files or pipes.
    /// Clears set-user-ID and set-group-ID bits and keeps files readable by their owner (see
    /// `normalizeMode`). Paths in the result are relative to `root`.
    /// `separatesHardLinks` gives every file contents of its own, as they have after `TreeStream`. The names in a
    /// TAR that share one would change together.
    static func audit(staging root: URL, separatesHardLinks: Bool = false) throws -> Audit {
        let rootPath = resolvedPath(root.path)
        var audit = Audit()
        // Links and what doesn't belong wait until the walk is over: a link is judged by where it leads on
        // disk. Files are most of what there is, and one look at each does.
        var others: [(path: String, relative: String, isLink: Bool)] = [], shared: [String] = []
        try walk(root) { item, relative in
            switch Int32(item.fts_info) {
            case FTS_F:
                try normalizeMode(item.fts_statp.pointee.st_mode & 0o7777, of: item.fts_path)
                if separatesHardLinks, item.fts_statp.pointee.st_nlink > 1 { shared.append(String(cString: item.fts_path)) }
            case FTS_SL, FTS_SLNONE: others.append((String(cString: item.fts_path), String(cString: relative), true))
            case FTS_DEFAULT: others.append((String(cString: item.fts_path), String(cString: relative), false))
            case FTS_NS, FTS_ERR: throw POSIXError(.init(rawValue: item.fts_errno) ?? .EIO)
            default: break
            }
        }
        try shared.forEach(separate)
        for (path, relative, isLink) in others {
            let item = URL(filePath: path, directoryHint: .notDirectory)
            if isLink {
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
                if !linkStaysInside(item, target: target, root: rootPath) {
                    try FileManager.default.removeItem(at: item)
                    audit.removedLinks.append(RemovedLink(path: relative, target: target))
                }
            } else {
                try FileManager.default.removeItem(at: item)
                audit.removedItems.append(relative)
            }
        }
        return audit
    }

    /// Puts a clone in place of a file that others share their contents with.
    private static func separate(_ path: String) throws {
        let folder = (path as NSString).deletingLastPathComponent, copy = folder + "/.stow-" + UUID().uuidString
        var info = stat(), parent = stat()
        guard lstat(path, &info) == 0, info.st_nlink > 1 else { return } // The last of them.
        guard lstat(folder, &parent) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // It can be read-only, and has the date from the archive.
        if parent.st_mode & S_IWUSR == 0 { chmod(folder, parent.st_mode & 0o7777 | S_IWUSR) }
        defer {
            if parent.st_mode & S_IWUSR == 0 { chmod(folder, parent.st_mode & 0o7777) }
            utimensat(AT_FDCWD, folder, [parent.st_atimespec, parent.st_mtimespec], 0)
        }
        guard clonefile(path, copy, UInt32(CLONE_NOFOLLOW)) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard rename(copy, path) == 0 else {
            let error = errno
            unlink(copy)
            throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
    }

    /// Everything in `root`, each folder before what's in it, with its path in there. Follows no links.
    private static func walk(_ root: URL, _ visit: (FTSENT, UnsafePointer<CChar>) throws -> Void) throws {
        let stream = root.path.withCString { path in
            var paths = [UnsafeMutablePointer(mutating: path), nil]
            return fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil)
        }
        guard let stream else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { fts_close(stream) }
        var rootLength = 0
        errno = 0
        while let item = fts_read(stream)?.pointee {
            if item.fts_level == 0 { rootLength = Int(item.fts_pathlen) }
            if item.fts_level > 0 { try visit(item, item.fts_path + rootLength + 1) }
            errno = 0
        }
        guard errno == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private static func linkStaysInside(_ link: URL, target: String, root: String) -> Bool {
        guard !target.isEmpty else { return false }
        let base = PathParts.isAbsolute(target) ? target : link.deletingLastPathComponent().path + "/" + target
        return isInside(resolvedPath(base), root: root)
    }

    /// `realpath` for the longest existing prefix, then lexical for the (nonexistent) rest —
    /// so dangling links are judged by where they would point.
    static func resolvedPath(_ path: String) -> String {
        var existing = path
        var rest: [String] = []
        while !existing.isEmpty, existing != "/" {
            if let real = realpath(existing, nil) {
                defer { free(real) }
                existing = String(cString: real)
                break
            }
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        var parts = PathParts.names(in: existing).map(String.init)
        for part in rest {
            switch part {
            case ".", "": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// 7-Zip lists a line break in a name as "_" (its listing is one name per line) but writes the
    /// real character, so the browser showed one name and extraction made another (#329). Give
    /// the output the listed name; one that's taken keeps the line break rather than replace it.
    static func renameLineBreaks(in root: URL) {
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return }
        let paths = walker.compactMap { $0 as? String }.filter(hasLineBreak)
        // Deepest first: renaming a folder first would move the paths below it.
        for path in paths.sorted(by: { PathParts.names(in: $0).count > PathParts.names(in: $1).count }) {
            let item = root.appending(path: path)
            let name = item.lastPathComponent
            guard hasLineBreak(name) else { continue }
            let listed = item.deletingLastPathComponent().appending(path: PathParts.replacing("\n", in: name, with: "_"))
            _ = renamex_np(item.path, listed.path, UInt32(RENAME_EXCL))
        }
    }

    private static func hasLineBreak(_ path: String) -> Bool { path.utf8.contains(UInt8(ascii: "\n")) }

    /// Clears set-user-ID and set-group-ID, and lets the owner read the file. A ZIP that says it
    /// was made on Unix but records no permissions (some Java and Android tools write these)
    /// gives mode 000, which Stow couldn't hand over at all and nobody could open: such a file
    /// gets the ordinary 644. A file that records some permissions keeps them, owner read added.
    static func normalizeMode(_ file: URL) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try normalizeMode(info.st_mode & 0o7777, of: file.path)
    }

    private static func normalizeMode(_ mode: mode_t, of path: UnsafePointer<CChar>) throws {
        var normalized = mode & ~(S_ISUID | S_ISGID)
        if normalized & 0o777 == 0 { normalized |= 0o644 } else { normalized |= S_IRUSR }
        guard normalized != mode else { return }
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: normalized)], ofItemAtPath: String(cString: path))
    }
}
