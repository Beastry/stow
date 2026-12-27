import Foundation

/// When a Mac packs files into a ZIP (Finder's Compress, `ditto -c -k --sequesterRsrc`), each
/// file's extended attributes — Finder tags, comments, Finder info, resource forks — travel as an
/// AppleDouble file in `__MACOSX/…/._name` (or `._name` beside it). Archive Utility puts them back;
/// so does Stow, then drops the helper files.
///
/// Format: Apple's AppleSingle/AppleDouble (RFC 1740), version 2, with macOS's extended-attribute
/// block appended to the Finder-info entry. Everything is big-endian.
nonisolated enum AppleDouble {
    static let magic: UInt32 = 0x0005_1607
    private static let finderInfoID: UInt32 = 9
    private static let resourceForkID: UInt32 = 2
    private static let attributesMagic: UInt32 = 0x4154_5452 // "ATTR"

    /// Never restored: security and provenance markers belong to this Mac, not the archive.
    static let skipped: Set<String> = [
        "com.apple.quarantine", "com.apple.provenance", "com.apple.macl", "com.apple.rootless",
    ]

    /// Whether an item whose name starts with "._" is demonstrably something else (#446): a folder,
    /// a link, or a file that begins with other bytes than AppleDouble's. An empty or zeroed file is
    /// what's left when metadata is lost on the way to a network disk, so that still counts as
    /// Finder's, and so does one that can't be read, or only by downloading it.
    static func isLookalike(_ item: URL) -> Bool {
        guard item.lastPathComponent.hasPrefix("._") else { return false }
        var info = stat()
        guard lstat(item.path, &info) == 0 else { return false }
        guard info.st_mode & S_IFMT == S_IFREG else { return true }
        let isDataless = info.st_flags & 0x4000_0000 != 0 // SF_DATALESS
        guard info.st_size > 0, !isDataless else { return false }
        let file = open(item.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var start = [UInt8](repeating: 0, count: 4)
        let count = read(file, &start, start.count)
        guard count > 0, start.contains(where: { $0 != 0 }) else { return false }
        return count < start.count || u32(start, 0) != magic
    }

    /// `isLookalike` for what was just extracted. Some tools store a file without any permissions, and
    /// nobody can tell what's in it before it has those `PathContainment.audit` would give it.
    static func isExtractedLookalike(_ item: URL) -> Bool {
        var info = stat()
        if lstat(item.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & S_IRUSR == 0 {
            try? PathContainment.normalizeMode(item)
        }
        return isLookalike(item)
    }

    /// The files right inside `folder` that are only named like AppleDouble (#446). `FileManager`
    /// never lists a file whose name starts with "._", whatever it holds, so a scan has to ask for
    /// these by itself or lose them without a word. Folders and links it does list.
    static func lookalikeFiles(in folder: URL) -> [URL] { files(in: folder).filter(isLookalike) }

    /// The files right inside `folder` that `FileManager` doesn't list and that aren't another file's
    /// details, which macOS itself moves along where a disk keeps them in such files.
    static func ownFiles(in folder: URL) -> [URL] {
        files(in: folder).filter { file in
            let partner = folder.appending(path: String(file.lastPathComponent.dropFirst(2))).path
            var info = stat()
            return isLookalike(file) || lstat(partner, &info) != 0
        }
    }

    /// The files right inside `folder` whose names start with "._", whatever they hold.
    static func files(in folder: URL) -> [URL] {
        guard let directory = opendir(folder.path) else { return [] }
        defer { closedir(directory) }
        var found: [URL] = []
        while let entry = readdir(directory) {
            // Most folders have none, so nothing but the first two bytes is looked at until one does.
            guard entry.pointee.d_name.0 == 0x2E, entry.pointee.d_name.1 == 0x5F else { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            let item = folder.appending(path: name, directoryHint: .notDirectory)
            var info = stat()
            guard lstat(item.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            found.append(item)
        }
        return found
    }

    /// Attribute name → value. Nil if `data` isn't AppleDouble.
    static func attributes(in data: Data) -> [String: Data]? {
        let bytes = [UInt8](data)
        guard bytes.count >= 26, u32(bytes, 0) == magic else { return nil }
        let count = Int(u16(bytes, 24))
        var result: [String: Data] = [:]
        for index in 0..<count {
            let base = 26 + index * 12
            guard base + 12 <= bytes.count else { return nil }
            let id = u32(bytes, base), offset = Int(u32(bytes, base + 4)), length = Int(u32(bytes, base + 8))
            guard offset >= 0, length >= 0, offset + length <= bytes.count else { return nil }
            switch id {
            case finderInfoID:
                let info = Data(bytes[offset..<(offset + min(32, length))])
                if info.count == 32, info.contains(where: { $0 != 0 }) { result["com.apple.FinderInfo"] = info }
                if length > 32 { extended(bytes, at: offset + 34, into: &result) }
            case resourceForkID where length > 0:
                result["com.apple.ResourceFork"] = Data(bytes[offset..<(offset + length)])
            default:
                break
            }
        }
        return result
    }

    /// The extended-attribute block after the 32 bytes of Finder info (and 2 bytes of padding).
    private static func extended(_ bytes: [UInt8], at start: Int, into result: inout [String: Data]) {
        guard start + 36 <= bytes.count, u32(bytes, start) == attributesMagic else { return }
        let count = Int(u16(bytes, start + 34))
        var cursor = start + 36
        for _ in 0..<count {
            guard cursor + 11 <= bytes.count else { return }
            let offset = Int(u32(bytes, cursor)), length = Int(u32(bytes, cursor + 4))
            let nameLength = Int(bytes[cursor + 10])
            guard nameLength > 0, cursor + 11 + nameLength <= bytes.count,
                  offset + length <= bytes.count else { return }
            let nameBytes = bytes[(cursor + 11)..<(cursor + 11 + nameLength)].prefix { $0 != 0 }
            let name = String(decoding: nameBytes, as: UTF8.self)
            result[name] = Data(bytes[offset..<(offset + length)])
            cursor = (cursor + 11 + nameLength + 3) & ~3
        }
    }

    struct Restored: Equatable, Sendable {
        var files = 0
        var attributes = 0
    }

    /// At most this much attribute data travels back from the engine (resource forks can be big).
    static let transferLimit = 32 << 20

    /// Engine side. Reads AppleDouble companions and deletes those not explicitly selected. A file that
    /// is only named like one is somebody's own and stays (#446).
    /// Companions are found by exact path: inside a sandbox, directory listings hide `._` files
    /// even though they exist. Keys are paths relative to `root`, which is "" itself.
    static func collect(in root: URL, preserving paths: [String] = []) -> [String: [String: Data]] {
        let fileManager = FileManager.default
        guard let walker = fileManager.enumerator(at: root, includingPropertiesForKeys: nil) else { return [:] }
        // By their place in the walk, as in `MacHelperFiles.remove`.
        let items = walker.compactMap { item in
            (item as? URL).map { (path: $0.pathComponents.suffix(walker.level).joined(separator: "/"), isFolder: $0.hasDirectoryPath) }
        }.filter { !PathParts.contains($0.path, in: MacMetadata.folderName) }
        var collected: [String: [String: Data]] = [:]
        var budget = transferLimit
        for (relative, isFolder) in [("", true)] + items {
            let name = (relative as NSString).lastPathComponent
            let parent = (relative as NSString).deletingLastPathComponent
            let inline = parent.isEmpty ? "._\(name)" : "\(parent)/._\(name)"
            var companions = relative.isEmpty ? [] : ["__MACOSX/" + inline, inline]
            // `tar -C Docs .` stores the folder as ".", so its details are inside it, as "._.".
            if isFolder { companions.append(relative.isEmpty ? "._." : relative + "/._.") }
            for companion in companions {
                let url = root.appending(path: companion)
                guard access(url.path, F_OK) == 0, !isExtractedLookalike(url), let data = try? Data(contentsOf: url) else { continue }
                let explicitlySelected = paths.contains {
                    let selected = PathContainment.containedPath(for: $0)
                    return PathParts.contains(companion, in: selected)
                }
                if !explicitlySelected { try? fileManager.removeItem(at: url) }
                guard var attributes = attributes(in: data) else { continue }
                attributes = attributes.filter { !skipped.contains($0.key) }
                let size = attributes.values.reduce(0) { $0 + $1.count }
                guard !attributes.isEmpty, size <= budget else { continue }
                budget -= size
                collected[relative, default: [:]].merge(attributes) { _, new in new }
            }
        }
        return collected
    }

    /// App side. Puts collected details back on the staged files under `root`.
    @discardableResult
    static func apply(_ metadata: [String: [String: Data]], in root: URL) -> Restored {
        var restored = Restored()
        for (relative, attributes) in metadata {
            let target = relative.isEmpty ? root : root.appending(path: relative)
            var applied = 0
            // The system lets nobody add attributes to a locked file, not even its owner.
            let locked = readOnlyMode(of: target.path)
            if let locked { chmod(target.path, locked | S_IWUSR) }
            defer { if let locked { chmod(target.path, locked) } }
            for (name, value) in attributes where !skipped.contains(name) {
                let status = value.withUnsafeBytes {
                    setxattr(target.path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW)
                }
                if status == 0 { applied += 1 }
            }
            if applied > 0 {
                restored.files += 1
                restored.attributes += applied
            }
        }
        return restored
    }

    /// The permissions of a file or folder its owner may not write to; nil for others, and for links.
    private static func readOnlyMode(of path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0, [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT),
              info.st_mode & S_IWUSR == 0 else { return nil }
        return info.st_mode & 0o7777
    }

    /// Whether the archive's listing shows it was packed on a Mac.
    static func cameFromMac(_ storedPaths: some Sequence<String>) -> Bool {
        storedPaths.contains { path in
            PathParts.path(of: path, inside: MacMetadata.folderName) != nil || (path as NSString).lastPathComponent.hasPrefix("._")
        }
    }

    private static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        bytes[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func u16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
    }
}
