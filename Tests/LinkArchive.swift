import Foundation
import Testing
@testable import Stow

/// An archive of links, in the order given: TAR, TAR.GZ or, without its hard links, ZIP. `tar` and `zip`
/// only pack what a disk can have, and links stored through other links aren't that. Nor are two files of one name.
nonisolated struct LinkArchive: Sendable, CustomTestStringConvertible {
    enum Entry: Sendable {
        case file(String, String), folder(String), symbolic(String, String), hard(String, String)

        /// Name, TAR type, link target and contents.
        fileprivate var parts: (name: String, type: UInt8, target: String, text: String) {
            switch self {
            case .file(let name, let text): (name, UInt8(ascii: "0"), "", text)
            case .folder(let name): (name + "/", UInt8(ascii: "5"), "", "")
            case .symbolic(let name, let target): (name, UInt8(ascii: "2"), target, "")
            case .hard(let name, let target): (name, UInt8(ascii: "1"), target, "")
            }
        }
    }

    var entries: [Entry]
    /// Of the names, in a TAR.
    var encoding = String.Encoding.utf8
    /// The two empty blocks at the end of a TAR.
    var hasEnd = true

    init(_ entries: [Entry], encoding: String.Encoding = .utf8, hasEnd: Bool = true) {
        self.entries = entries
        self.encoding = encoding
        self.hasEnd = hasEnd
    }

    var testDescription: String { entries.map { $0.parts.name + " → " + $0.parts.target }.joined(separator: ", ") }

    /// "a/c/d" stays inside by its name. Made through "a/c", it's at "a/d" and leads to "v", beside the destination.
    private static let through: [Entry] = [.symbolic("a/c", "."), .symbolic("a/c/d", "../../v")]
    static let attacks = [
        LinkArchive(through), LinkArchive(through + [.symbolic("a/c/d/new", "zzz")]), LinkArchive(through + [.symbolic("a/c/d/full", "zzz")]),
        LinkArchive(through + [.symbolic("a/c/d/empty", "zzz")]), LinkArchive(through + [.symbolic("a/c/d/dir", "zzz")]),
        LinkArchive(through + [.file("a/c/d/file", "mine")]), LinkArchive([.file("real", "mine")] + through + [.hard("a/c/d/hard", "real")]),
        LinkArchive([.symbolic("a/c", "."), .symbolic("a/c/c/c/d", "../../../../box/v"), .symbolic("a/c/c/c/d/new", "zzz")]),
    ]

    @MainActor func write(to url: URL) throws {
        guard url.pathExtension != "zip" else {
            return try ZipFixture(entries: entries.compactMap { entry in
                switch entry {
                case .file(let name, let text): .file(name, text)
                case .folder(let name): .folder(name)
                case .symbolic(let name, let target): .symlink(name, to: target)
                case .hard: nil
                }
            }).write(to: url)
        }
        var data = Data()
        for entry in entries {
            let (name, type, target, text) = entry.parts
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int) {
                let bytes = text.data(using: encoding)!
                header.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
            }
            for (text, offset) in [(name, 0), ("0000755", 100), ("0000000", 108), ("0000000", 116), (String(text.utf8.count, radix: 8), 124),
                                   ("0", 136), ("        ", 148), (target, 157), ("ustar", 257), ("00", 263)] { put(text, at: offset) }
            header[156] = type
            put(String(header.reduce(0) { $0 + Int($1) }, radix: 8) + "\0", at: 148)
            data += header + Data(text.utf8) + Data(count: (512 - text.utf8.count % 512) % 512)
        }
        if hasEnd { data += Data(count: 1_024) }
        guard url.pathExtension == "gz" else { return try data.write(to: url) }
        let tar = url.deletingPathExtension()
        try data.write(to: tar)
        let gzip = try Process.run(URL(filePath: "/usr/bin/gzip"), arguments: ["-f", tar.path])
        gzip.waitUntilExit()
        try #require(gzip.terminationStatus == 0)
    }

    /// What's at every path in `folder`, following no link.
    @MainActor static func items(in folder: URL) -> [String: String] {
        var items: [String: String] = [:]
        for path in TemporaryFolder.contents(of: folder) {
            let url = folder.appending(path: path)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            items[path] = switch info.st_mode & S_IFMT {
            case S_IFLNK: "link " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? "?")
            case S_IFDIR: "folder"
            default: "file \(info.st_nlink) " + ((try? String(contentsOf: url, encoding: .utf8)) ?? "?")
            }
        }
        return items
    }
}
