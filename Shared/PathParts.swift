import Foundation

/// Paths taken apart at their slashes, byte by byte. To Swift a slash and a mark after it are one
/// character, so `split`, `hasPrefix` and `contains` miss the slash before a name that begins with an
/// accent or a joiner. The names themselves are compared as text, as a Mac's disk does: "é" is one
/// name, however it's stored.
nonisolated enum PathParts {
    static let slash = UInt8(ascii: "/")

    /// The names a path is made of; doubled, leading and trailing slashes add none.
    static func names(in path: some StringProtocol) -> [Substring] {
        Substring(path).utf8.split(separator: slash).map(Substring.init)
    }

    /// The first of them: the top-level item a path belongs to.
    static func first(of path: some StringProtocol) -> Substring? {
        Substring(path).utf8.split(separator: slash, maxSplits: 1).first.map(Substring.init)
    }

    /// What follows the last slash, or all of it.
    static func name(of path: String) -> String {
        path.utf8.lastIndex(of: slash).map { String(path[path.utf8.index(after: $0)...]) } ?? path
    }

    static func hasSlash(_ text: String) -> Bool { text.utf8.contains(slash) }
    static func isAbsolute(_ path: some StringProtocol) -> Bool { path.utf8.first == slash }

    static func replacing(_ mark: Unicode.Scalar, in name: String, with other: Unicode.Scalar) -> String {
        var result = String.UnicodeScalarView()
        for scalar in name.unicodeScalars { result.append(scalar == mark ? other : scalar) }
        return String(result)
    }

    /// What the `attempt`th of several items with one name is called: "Report.pdf" → "Report 2.pdf". The number
    /// goes after all of a plain folder's name ("v1.2" → "v1.2 2"), as after ".hidden" and "README". An app is
    /// a folder, but not a plain one, and keeps its ".app" (`Placement.isPlainFolder`).
    static func numbered(_ name: String, _ attempt: Int, isFolder: Bool) -> String {
        guard attempt > 1 else { return name }
        let ending = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        return isFolder || ending.isEmpty || stem.isEmpty ? "\(name) \(attempt)" : "\(stem) \(attempt).\(ending)"
    }

    /// Whether `name` is what `numbered` makes of `original`.
    static func isNumbered(_ name: String, from original: String, isFolder: Bool) -> Bool {
        let ending = isFolder ? "" : (original as NSString).pathExtension
        let stem = ending.isEmpty ? name : (name as NSString).deletingPathExtension
        guard let number = stem.split(separator: " ").last.flatMap({ Int($0) }), number > 1 else { return false }
        return numbered(original, number, isFolder: isFolder) == name
    }

    /// Where `path` is inside `root`, seen from there; nil for `root` itself and for a path elsewhere.
    static func path(of path: String, inside root: String) -> String? {
        guard let rest = rest(of: path, after: root), rest.utf8.count > 1 else { return nil }
        return String(rest[rest.utf8.index(after: rest.startIndex)...])
    }

    /// The folder a path is in; empty at the top.
    static func folder(of path: String) -> String {
        path.utf8.lastIndex(of: slash).map { String(path[..<$0]) } ?? ""
    }

    /// Whether `path` is an item of `folder` itself. Goes by the bytes, so "é" stored another way is a no:
    /// for passing over what's the same as the last time, not for telling paths apart.
    static func isItem(_ path: String, of folder: String) -> Bool {
        path.utf8.withContiguousStorageIfAvailable { path in
            folder.utf8.withContiguousStorageIfAvailable { folder in
                guard path.count > folder.count + 1, path[folder.count] == slash,
                      memcmp(path.baseAddress!, folder.baseAddress!, folder.count) == 0 else { return false }
                return memchr(path.baseAddress! + folder.count + 1, Int32(slash), path.count - folder.count - 1) == nil
            } ?? false
        } ?? false
    }

    /// The longest name a Mac's disk takes, in UTF-16 units.
    static let longestName = 255

    /// The same for names a Mac's disk usually takes for one: "A" and "a", and also "ß" and "ss".
    static func diskKey(_ name: String) -> String {
        if name.utf8.allSatisfy({ $0 < 0x80 }) { return name.lowercased() }
        return name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping // folding can leave an accent apart
    }

    /// Whether `path`, or a folder it's in, is one of `roots`. As quick with many of them as with one.
    static func contains(_ path: String, inAnyOf roots: Set<String>) -> Bool {
        roots.contains(path) || isInside(path, anyOf: roots)
    }

    /// Whether a folder `path` is in is one of `roots`.
    static func isInside(_ path: String, anyOf roots: Set<String>) -> Bool {
        if roots.isEmpty { return false }
        var folder = folder(of: path)
        while !folder.isEmpty {
            if roots.contains(folder) { return true }
            folder = Self.folder(of: folder)
        }
        return false
    }

    /// The folders `path` is in, the innermost first: "a/b" and "a" for "a/b/c".
    static func folders(of path: String) -> [String] {
        let bytes = path.utf8
        return bytes.indices.reversed().filter { bytes[$0] == slash && $0 != path.startIndex }.map { String(path[..<$0]) }
    }

    /// Whether `path` is `root` or somewhere in it. The one answer for everything in Stow, on disk and in an
    /// archive: asked with `hasPrefix(root + "/")`, "Docs/\u{301}x" isn't in "Docs". For places on disk, both have
    /// to be written the same way first (`resolvingSymlinksInPath`, `PathContainment.resolvedPath`).
    static func contains(_ path: String, in root: String) -> Bool { rest(of: path, after: root) != nil }

    /// What comes after `root`, from the slash on: empty for `root` itself, nil for a path elsewhere. A slash at
    /// the end of `root` makes no difference, so everything on a Mac is in "/".
    static func rest(of path: String, after root: String) -> Substring? {
        if root.utf8.last == slash { return path == root ? "" : rest(of: path, after: String(root.utf8.dropLast()) ?? "") }
        let bytes = path.utf8
        var end = bytes.firstIndex(of: slash)
        // As deep as `root`: with "é" stored in two ways, the same name can have more or fewer bytes.
        for _ in 0..<root.utf8.count(where: { $0 == slash }) {
            guard let index = end else { return nil }
            end = bytes[bytes.index(after: index)...].firstIndex(of: slash)
        }
        let cut = end ?? path.endIndex
        return path[..<cut] == root ? path[cut...] : nil
    }
}
