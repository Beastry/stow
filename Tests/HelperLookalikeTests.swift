import Foundation
import Testing
@testable import Stow

/// A file someone named "._notes" is theirs, not a Mac's helper file (#446). Extraction went by the
/// name, deleted it and said nothing.
@Suite("Files named like a Mac's helper files", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct HelperLookalikeTests {
    enum Form: String, CaseIterable, Sendable {
        case zip, sevenZip = "7z", tar, tarGz = "tar.gz"
    }

    /// AppleDouble holding a file type, as a Mac writes it.
    private static let details = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]) + Data(count: 16)
        + Data([0, 1, 0, 0, 0, 9, 0, 0, 0, 38, 0, 0, 0, 32]) + Data("TEXTttxt".utf8) + Data(count: 24)

    private static let files: [String: Data] = [
        "notes": Data("notes".utf8), "._notes": Data("my own".utf8),
        "Docs/notes.txt": Data("notes".utf8), "Docs/._notes.txt": Data("mine too".utf8), "Docs/._alone": Data("alone".utf8),
        "Docs/photo": Data("photo".utf8), "Docs/._photo": details, "Docs/._gone": details, "Docs/._empty": Data(),
        "Docs/._folder/inside.txt": Data("inside".utf8), "Docs/._folder/._deep": Data("deep".utf8),
    ]
    private static let ownInDocs = ["Docs", "Docs/._alone", "Docs/._folder", "Docs/._folder/._deep", "Docs/._folder/inside.txt",
                                    "Docs/._notes.txt", "Docs/notes.txt", "Docs/photo"]

    private func run(_ tool: String, _ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(tool) \(arguments.joined(separator: " "))")
    }

    /// Without entries for the folders, as many tools write them. The files are named one by one, since
    /// no tool on a Mac takes them all.
    private func archive(_ form: Form, _ files: [String: Data], in folder: TemporaryFolder) async throws -> Archive {
        let source = folder.url.appending(path: "Source", directoryHint: .isDirectory)
        for (path, data) in files {
            let file = source.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let sevenZip = try #require(SevenZip.bundled()).executable.path, url = folder.url.appending(path: "Trip." + form.rawValue)
        let packed = form == .tarGz ? folder.url.appending(path: "Trip.tar") : url
        try run(sevenZip, ["a", "-t" + packed.pathExtension, "-bso0", "-bsp0", packed.path] + files.keys.sorted(), in: source)
        if form == .tarGz { try run(sevenZip, ["a", "-tgzip", "-bso0", "-bsp0", url.path, packed.path], in: folder.url) }
        return Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
    }

    private func out(in folder: TemporaryFolder) throws -> URL {
        let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        return out
    }

    private func hasDetails(_ file: URL) -> Bool { getxattr(file.path, "com.apple.FinderInfo", nil, 0, 0, 0) == 32 }

    /// Whether the folder has a row of its own in the archive or not, and whatever else is in it.
    @Test(arguments: Form.allCases, [true, false])
    func comeOutWithTheRest(form: Form, skipsSystemFiles: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = try await archive(form, Self.files, in: folder), out = try out(in: folder)
        let result = try await Extraction.run(archive, selection: nil, to: out, options: .init(skipSystemFiles: skipsSystemFiles)) { _ in }
        // Nothing tells an empty file from what's left of a Mac's details, so packing leaves it out as well.
        let helpers = skipsSystemFiles ? [] : ["Docs/._empty", "Docs/._gone"]
        #expect(TemporaryFolder.contents(of: out) == (["Trip"] + (["._notes", "notes"] + Self.ownInDocs + helpers).map { "Trip/" + $0 }).sorted())
        for (path, data) in Self.files where data != Self.details && !data.isEmpty {
            #expect(try Data(contentsOf: out.appending(path: "Trip/" + path)) == data, "\(path)")
        }
        #expect(hasDetails(out.appending(path: "Trip/Docs/photo")) && result.restoredMetadata.files == 1)
    }

    @Test(arguments: Form.allCases)
    func comeOutWithTheirFolder(form: Form) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = try await archive(form, Self.files, in: folder), out = try out(in: folder)
        let docs = try #require(archive.entry(at: "Docs"))
        _ = try await Extraction.run(archive, selection: [docs], to: out) { _ in }
        #expect(TemporaryFolder.contents(of: out) == Self.ownInDocs)
    }

    @Test func comeOutIntoAFolderThatIsThere() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = try await archive(.zip, Self.files, in: folder), out = try out(in: folder)
        try FileManager.default.createDirectory(at: out.appending(path: "Trip/Docs"), withIntermediateDirectories: true)
        try Data("older".utf8).write(to: out.appending(path: "Trip/Docs/._alone"))
        _ = try await Extraction.run(archive, selection: nil, to: out, options: .init(resolve: { $0.canMerge ? .merge : .replace })) { _ in }
        #expect(TemporaryFolder.contents(of: out) == (["Trip"] + (["._notes", "notes"] + Self.ownInDocs).map { "Trip/" + $0 }).sorted())
        #expect(try Data(contentsOf: out.appending(path: "Trip/Docs/._alone")) == Data("alone".utf8))
    }

    @Test func comeOutAlone() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = try await archive(.zip, ["._notes": Data("my own".utf8)], in: folder), out = try out(in: folder)
        _ = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        #expect(TemporaryFolder.contents(of: out) == ["._notes"])
    }

    /// "__MACOSX" is a Mac's own folder and goes with everything in it, as when packing. If it stays,
    /// so does what isn't a Mac's.
    @Test(arguments: [true, false])
    func areNobodysInAMacsOwnFolder(skipsSystemFiles: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let files = ["notes": Data("notes".utf8), "photo": Data("photo".utf8), "__MACOSX/._notes": Data("odd".utf8), "__MACOSX/._photo": Self.details]
        let archive = try await archive(.zip, files, in: folder), out = try out(in: folder)
        _ = try await Extraction.run(archive, selection: nil, to: out, options: .init(skipSystemFiles: skipsSystemFiles)) { _ in }
        #expect(TemporaryFolder.contents(of: out) == ["Trip"] + (skipsSystemFiles ? [] : ["Trip/__MACOSX", "Trip/__MACOSX/._notes"]) + ["Trip/notes", "Trip/photo"])
        #expect(hasDetails(out.appending(path: "Trip/photo")))
    }

    /// Some tools store a file without any permissions, and what it holds can't be told until it has some.
    @Test func havePermissionsLikeOthers() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "Trip.zip")
        func entry(_ name: String, _ data: Data, _ mode: UInt32) -> ZipFixture.Entry { .init(name: name, data: data, mode: 0o100000 | mode) }
        try ZipFixture(entries: [entry("notes", Data("notes".utf8), 0o644), entry("._notes", Data("my own".utf8), 0),
                                 entry("photo", Data("photo".utf8), 0o644), entry("._photo", Self.details, 0),
                                 entry("._tool", Data("tool".utf8), 0o6755)]).write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url), out = try out(in: folder)
        _ = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        #expect(TemporaryFolder.contents(of: out) == ["Trip", "Trip/._notes", "Trip/._tool", "Trip/notes", "Trip/photo"])
        #expect(hasDetails(out.appending(path: "Trip/photo")))
        for (name, mode) in [("._notes", 0o644), ("._tool", 0o755)] as [(String, mode_t)] {
            var info = stat()
            #expect(lstat(out.appending(path: "Trip/" + name).path, &info) == 0 && info.st_mode & 0o7777 == mode, "\(name)")
        }
    }

    @Test func areCheckedLikeOthers() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try FileManager.default.createDirectory(at: folder.url.appending(path: "Docs"), withIntermediateDirectories: false)
        for (path, mode, expected) in [("._shut", 0, 0o644), ("Docs/._tool", 0o4755, 0o755)] as [(String, mode_t, mode_t)] {
            let file = folder.url.appending(path: path).path
            try Data("own".utf8).write(to: URL(filePath: file))
            try #require(chmod(file, mode) == 0)
            #expect(try PathContainment.audit(staging: folder.url) == PathContainment.Audit())
            var info = stat()
            #expect(lstat(file, &info) == 0 && info.st_mode & 0o7777 == expected, "\(path)")
        }
    }

    /// Items with passwords of their own are extracted one by one.
    @Test func comeOutOfAZIPWithTwoPasswords() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "Trip.zip")
        for (name, data, password) in [("a.txt", Data("a".utf8), "one"), ("._mine", Data("my own".utf8), "two"), ("._shut", Data("shut".utf8), "three"),
                                       ("photo", Data("photo".utf8), "two"), ("._photo", Self.details, "two")] {
            try data.write(to: folder.url.appending(path: name))
            try run("/usr/bin/zip", ["-q", "-P", password, url.lastPathComponent, name], in: folder.url)
        }
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url), out = try out(in: folder)
        var asked: [String] = []
        let result = try await Extraction.run(archive, selection: nil, to: out, options: .init(), passwords: PasswordHook { name, _ in
            asked.append(name)
            return nil
        }, candidates: ["one", "two"]) { _ in }
        #expect(TemporaryFolder.contents(of: out) == ["Trip", "Trip/._mine", "Trip/a.txt", "Trip/photo"])
        #expect(hasDetails(out.appending(path: "Trip/photo")))
        // Nobody is asked about a file that may be a Mac's, but the result says it's missing.
        #expect(result.passwordSkipped == ["._shut"] && result.unplacedZIPEntries.isEmpty && asked.isEmpty)
    }

    @Test func showInPreviews() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = try await archive(.zip, ["notes": Data("notes".utf8), "._notes": Data("my own".utf8), "Note.rtfd/TXT.rtf": Data("{\\rtf1 }".utf8),
                                               "Note.rtfd/._own": Data("mine".utf8)], in: folder)
        let cache = PreviewCache()
        let own = try #require(archive.index.helpers.first { $0.path == "._notes" }), package = try #require(archive.entry(at: "Note.rtfd"))
        #expect(try await Data(contentsOf: cache.file(for: own, in: archive)) == Data("my own".utf8))
        #expect(try await TemporaryFolder.contents(of: cache.file(for: package, in: archive)) == ["._own", "TXT.rtf"])
    }

    /// What came out of a download carries its mark, these files as well, whatever folder they're in. A test
    /// can't look at the marks: the sandbox puts one on everything that's written here.
    @Test func getTheMarkOfADownload() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let files = Self.files.merging(["Docs/Note.rtfd/TXT.rtf": Data("{\\rtf1 }".utf8), "Docs/Note.rtfd/._in": Data("in".utf8)]) { $1 }
        let archive = try await archive(.zip, files, in: folder), out = try out(in: folder), outside = try self.out(in: folder)
        let placed = try await Extraction.run(archive, selection: nil, to: out, options: .init()) { _ in }.placed
        try Data("outside".utf8).write(to: outside.appending(path: "._outside"))
        try FileManager.default.createSymbolicLink(at: out.appending(path: "Trip/Docs/link"), withDestinationURL: outside)
        var marked: [String] = []
        Quarantine.forEachItem(in: placed) { marked.append($0.path.components(separatedBy: "/Trip/").last ?? "") }
        #expect(marked.sorted() == ["._notes", "Docs/._alone", "Docs/._folder/._deep", "Docs/._folder/inside.txt", "Docs/._notes.txt",
                                    "Docs/Note.rtfd", "Docs/notes.txt", "Docs/photo", "notes"])
    }
}
