import Foundation

/// What a file to pack was when somebody added it, to tell later whether it's still the same (#565).
/// Costs one `lstat`, which neither follows a link nor downloads a file that's only in the cloud.
nonisolated struct InputRevision: Hashable, Sendable {
    enum Kind: UInt8, Sendable { case file, folder, link, other }

    /// A file saved by replacing it has another number, one that was written to another date, also when
    /// it's as long as before. Tags and permissions change neither.
    struct Content: Hashable, Sendable {
        var number: UInt64
        var size: Int64
        /// In nanoseconds since 1970.
        var modified: Int64

        var date: Date { Date(timeIntervalSince1970: Double(modified) / 1e9) }
    }

    let kind: Kind
    /// Nil when only the kind matters: what's in a folder is looked at one by one, and Finder writes
    /// ".DS_Store" by itself.
    var content: Content?

    init(_ info: stat, name: String) {
        kind = switch info.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .folder
        case S_IFLNK: .link
        default: .other
        }
        guard kind == .file || kind == .link, name != ".DS_Store" else { return }
        content = Content(number: info.st_ino, size: Int64(info.st_size),
                          modified: Int64(info.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_mtimespec.tv_nsec))
    }

    /// Nil when nothing can be found at `path`.
    init?(at path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info, name: PathParts.name(of: path))
    }

    /// Whether `now`, found at `path`, is still what this was made from.
    func allows(_ now: InputRevision, at path: String) -> Bool {
        guard kind == now.kind else { return false }
        guard let content, let found = now.content else { return true }
        guard content.size == found.size, content.modified == found.modified else { return false }
        return content.number == found.number || !Self.hasLastingNumbers(path)
    }

    /// Some disks and servers make files' numbers up as they go, and give the same file another one.
    private static func hasLastingNumbers(_ path: String) -> Bool {
        (try? URL(filePath: path).resourceValues(forKeys: [.volumeSupportsPersistentIDsKey]))?.volumeSupportsPersistentIDs == true
    }
}
