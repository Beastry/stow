import Foundation
import Testing
@testable import Stow

/// Edits and packs that failed for no good reason, or did less than they said.
@Suite("Saving what others can't", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct SavingLeftoversTests {
    // MARK: Helpers

    @discardableResult
    private static func tool(_ path: String, _ arguments: [String], in folder: URL? = nil) throws -> (status: Int32, output: Data) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// An archive of `files`, each holding its own path, as another Mac app writes it.
    private func archive(_ files: [String], as format: PackFormat, named name: String = "Archive", in folder: URL) throws -> URL {
        let source = folder.appending(path: "Source-" + UUID().uuidString, directoryHint: .isDirectory)
        for path in files { try write(path, to: source.appending(path: path)) }
        let archive = folder.appending(path: name + "." + format.fileExtension)
        let tops = try FileManager.default.contentsOfDirectory(atPath: source.path).sorted()
        let made = switch format {
        case .zip: try Self.tool("/usr/bin/zip", ["-qr", archive.path, "--"] + tops, in: source)
        case .tar: try Self.tool("/usr/bin/tar", ["--no-mac-metadata", "-cf", archive.path, "--"] + tops, in: source)
        default: try Self.tool(try #require(SevenZip.bundled()).executable.path, ["a", "-t7z", "-bso0", "-bsp0", "--", archive.path] + tops, in: source)
        }
        try #require(made.status == 0)
        return archive
    }

    private func session(_ archive: URL) async throws -> EditSession {
        EditSession(base: try await ArchiveEngine.shared.list(archive), url: archive)
    }

    /// Saves in place without the alert `EditSession.save` shows for a failure.
    @discardableResult
    private func save(_ operations: [EditOperation], of archive: URL, adding items: [TreeStream.Item] = []) async throws(EngineError) -> [String] {
        try await ArchiveSaver.save(archive: archive, operations: operations, items: items).entries
            .filter { !$0.isFolder }.map(\.path).sorted()
    }

    /// What's in the archive, by path, as 7-Zip reads it.
    private func contents(of archive: URL, in folder: URL) async throws -> [String: String] {
        let out = folder.appending(path: "Out-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        _ = try await SevenZip.bundled()!.extract(archive, into: out) { _ in }
        var result: [String: String] = [:]
        for path in TemporaryFolder.contents(of: out) {
            let url = out.appending(path: path)
            if let text = try? String(contentsOf: url, encoding: .utf8) { result[path] = text }
        }
        return result
    }

    // MARK: A folder's own icon

    /// Finder keeps a folder's icon in "Icon\r". Nothing in such an archive could be edited.
    @Test(arguments: [PackFormat.zip, .sevenZip, .tar])
    func anArchiveWithAFoldersIconCanBeEdited(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try archive(["Docs/Icon\r", "Docs/a.txt", "Icon\r", "b.txt", "c.txt"], as: format, in: temp.url)
        #expect(try await save([.delete(paths: ["b.txt"]), .rename(from: "Docs", to: "Papers"), .rename(from: "c.txt", to: "d.txt")], of: archive)
            == ["Icon\r", "Papers/Icon\r", "Papers/a.txt", "d.txt"])
        #expect(try await contents(of: archive, in: temp.url)
            == ["Icon\r": "Icon\r", "Papers/Icon\r": "Docs/Icon\r", "Papers/a.txt": "Docs/a.txt", "d.txt": "c.txt"])
    }

    @Test(arguments: [PackFormat.zip, .sevenZip, .tar])
    func theIconItselfCanBeEdited(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try archive(["Docs/Icon\r", "Docs/a.txt", "-x\r", "Icon\r", "Old\r", "b.txt"], as: format, in: temp.url)
        // Together with ordinary names, and swapped, which takes the names in the right order.
        #expect(try await save([.delete(paths: ["Icon\r", "b.txt"]), .rename(from: "Docs/a.txt", to: "t"), .rename(from: "Docs/Icon\r", to: "Docs/a.txt"),
                                .rename(from: "t", to: "Docs/Icon\r"), .rename(from: "-x\r", to: "@y\r")], of: archive)
            == ["@y\r", "Docs/Icon\r", "Docs/a.txt", "Old\r"])
        let added = temp.url.appending(path: "Added", directoryHint: .isDirectory)
        try write("new icon", to: added.appending(path: "Icon\r"))
        let session = try await session(archive)
        #expect(session.add([added, added.appending(path: "Icon\r")], into: ""), "\(session.message ?? "")")
        session.replace("Old\r", with: added.appending(path: "Icon\r"))
        let copy = temp.url.appending(path: "Copy." + format.fileExtension)
        #expect(await session.saveCopy(to: copy, password: nil), "\(session.message ?? "")")
        #expect(try await contents(of: copy, in: temp.url)
            == ["@y\r": "-x\r", "Docs/Icon\r": "Docs/a.txt", "Docs/a.txt": "Docs/Icon\r", "Added/Icon\r": "new icon", "Icon\r": "new icon", "Old\r": "new icon"])
    }

    /// The icon is in the file's resource fork, which Finder's ZIPs keep in "__MACOSX".
    @Test func aFoldersIconSurvivesAnEdit() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = temp.url.appending(path: "Source"), icon = "Docs/Icon\r"
        for path in [icon, "Docs/a.txt", "b.txt"] { try write("", to: source.appending(path: path)) }
        let fork = Array("the icon".utf8)
        try #require(setxattr(source.appending(path: icon).path, XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, 0) == 0)
        let archive = temp.url.appending(path: "Finder.zip"), back = temp.url.appending(path: "Back")
        try #require(try Self.tool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", source.path, archive.path]).status == 0)
        try await save([.delete(paths: ["b.txt"]), .rename(from: "Docs", to: "Papers")], of: archive)
        #expect(try Self.tool("/usr/bin/ditto", ["-x", "-k", archive.path, back.path]).status == 0)
        #expect(TemporaryFolder.contents(of: back) == ["Papers", "Papers/Icon\r", "Papers/a.txt"])
        #expect(getxattr(back.appending(path: "Papers/Icon\r").path, XATTR_RESOURCEFORK_NAME, nil, 0, 0, 0) == fork.count)
    }

    /// 7-Zip lists a line feed in a name as "_", and doesn't find the item by that name. It then changes
    /// nothing and calls that a success.
    @Test(arguments: [EditOperation.delete(paths: ["a_b.txt"]), .rename(from: "a_b.txt", to: "new.txt"), .replace(path: "a_b.txt", item: "x")])
    func anEditThatChangesNothingIsNotASuccess(operation: EditOperation) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = temp.url.appending(path: "Break.zip"), other = temp.url.appending(path: "x")
        try ZipFixture(entries: [.file("a\nb.txt", "1"), .file("c.txt", "2")]).write(to: archive)
        try write("3", to: other)
        let before = try Data(contentsOf: archive)
        let error = await expectEngineFailure(.failed) {
            try await save([operation], of: archive, adding: [.init(source: other, path: "x")])
        }
        #expect(error?.message.contains("a_b.txt") == true)
        #expect(try Data(contentsOf: archive) == before)
        #expect(try await save([.delete(paths: ["c.txt"])], of: archive) == ["a_b.txt"], "what isn't edited doesn't matter")
    }

    // MARK: Files that go away

    /// Between adding a folder and saving.
    @Test func aFileThatWentAwayBeforeSavingIsNamed() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try archive(["b.txt"], as: .zip, in: temp.url), copy = temp.url.appending(path: "Copy.zip")
        for gone in ["Added/sub/gone.txt", "Added/sub", "Added"] {
            let added = temp.url.appending(path: "Added", directoryHint: .isDirectory)
            for path in ["Added/kept.txt", "Added/sub/gone.txt"] { try write(path, to: temp.url.appending(path: path)) }
            let session = try await session(archive)
            #expect(session.add([added], into: ""))
            try FileManager.default.removeItem(at: temp.url.appending(path: gone))
            #expect(await !session.saveCopy(to: copy, password: nil))
            #expect(session.message?.contains((gone as NSString).lastPathComponent) == true, "\(session.message ?? "no message")")
            #expect(!FileManager.default.fileExists(atPath: copy.path) && session.isEdited)
        }
    }

    // MARK: Nothing left

    @Test(arguments: [PackFormat.zip, .sevenZip, .tar])
    func everythingInAnArchiveCanBeDeleted(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try archive(["Docs/a.txt", "b.txt"], as: format, in: temp.url), added = temp.url.appending(path: "c.txt")
        #expect(try await save([.delete(paths: ["Docs", "b.txt"])], of: archive).isEmpty)
        #expect(try await ArchiveEngine.shared.list(archive).entries.isEmpty)
        if format == .tar { #expect(try Self.tool("/usr/bin/tar", ["-tf", archive.path]) == (0, Data())) }
        // And something put in again.
        try write("c", to: added)
        #expect(try await save([.add(destinationFolder: "", items: ["c.txt"])], of: archive, adding: [.init(source: added, path: "c.txt")]) == ["c.txt"])
    }

    /// 7-Zip knows an empty TAR only by its extension: under another one Stow couldn't open it again.
    @Test func anEmptyTARNeedsItsExtension() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = temp.url.appending(path: "Backup.old")
        try FileManager.default.moveItem(at: try self.archive(["b.txt"], as: .tar, in: temp.url), to: archive)
        let before = try Data(contentsOf: archive)
        let error = await expectEngineFailure(.failed) { try await save([.delete(paths: ["b.txt"])], of: archive) }
        #expect(error?.message.contains(".tar") == true)
        #expect(try Data(contentsOf: archive) == before)
    }

    // MARK: Links to an archive

    @Test func anArchiveOpenedThroughALinkIsSavedWhereItIs() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try archive(["a.txt", "b.txt"], as: .zip, in: temp.url)
        let real = temp.url.appending(path: "Elsewhere/Real.zip"), link = temp.url.appending(path: "Link.zip"), second = temp.url.appending(path: "Second.zip")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: archive, to: real)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "Elsewhere/Real.zip")
        try FileManager.default.createSymbolicLink(atPath: second.path, withDestinationPath: "Link.zip")
        for (name, url) in [("1.txt", link), ("2.txt", second)] {
            let session = try await session(url)
            session.rename(name == "1.txt" ? "a.txt" : "1.txt", to: name)
            #expect(try await save(session.operations, of: url) == [name, "b.txt"])
        }
        let session = try await session(link)
        session.delete(["b.txt"])
        #expect(await session.save(password: nil))
        #expect(session.url == link && session.name == "Link.zip" && !session.changedOnDisk && !session.isEdited)
        #expect(try await ArchiveEngine.shared.list(real).entries.map(\.path) == ["2.txt"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "Elsewhere/Real.zip")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: second.path) == "Link.zip")
        #expect(TemporaryFolder.contents(of: temp.url).filter { !$0.hasPrefix("Source-") } == ["Elsewhere", "Elsewhere/Real.zip", "Link.zip", "Second.zip"])
    }

    /// Only the link's own size and date were compared, and the file's first 64 KB.
    @Test func aChangeBehindALinkIsNoticed() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let real = temp.url.appending(path: "Real.zip"), link = temp.url.appending(path: "Link.zip")
        let first = ZipFixture.Entry.file("a.txt", String(repeating: "a", count: 100_000))
        try ZipFixture(entries: [first, .file("b.txt", "b")]).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let identity = try FileIdentity(of: link)
        #expect(try FileIdentity(of: link) == identity)
        try ZipFixture(entries: [first, .file("other.txt", "c")]).write(to: real)
        #expect(try FileIdentity(of: link) != identity)
        let error = await expectEngineFailure(.changedOnDisk) {
            try await ArchiveSaver.save(archive: link, operations: [.delete(paths: ["a.txt"])], items: [], identity: identity)
        }
        #expect(error != nil)
        #expect(try await ArchiveEngine.shared.list(real).entries.map(\.path) == ["a.txt", "other.txt"])
    }

    // MARK: Names

    /// A Mac's disk takes 255 UTF-16 units. An emoji is two of them.
    @Test func aNameNoMacCanUnpackIsRefused() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try archive(["a.txt"], as: .zip, in: temp.url), session = try await session(archive)
        for name in [String(repeating: "n", count: 256), String(repeating: "😀", count: 128), "n\r" + String(repeating: "é", count: 254)] {
            session.message = nil
            session.rename("a.txt", to: name)
            #expect(!session.isEdited && session.message != nil, "\(name.utf16.count) units")
        }
        let longest = String(repeating: "写", count: 251) + ".txt"
        session.message = nil
        session.rename("a.txt", to: longest)
        #expect(session.message == nil)
        #expect(try await save(session.operations, of: archive) == [longest])
        #expect(try await contents(of: archive, in: temp.url) == [longest: "a.txt"])
    }

    /// "._" before it makes a name longer than a disk takes, and `ditto` gives up on the whole ZIP.
    @Test func aLongNameGoesWithoutItsDetails() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = temp.url.appending(path: "Source"), archive = temp.url.appending(path: "Finder.zip"), back = temp.url.appending(path: "Back")
        for path in ["a.txt", "b.txt"] {
            try write(path, to: source.appending(path: path))
            try #require(setxattr(source.appending(path: path).path, "com.example.note", "x", 1, 0, 0) == 0)
        }
        try #require(try Self.tool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", source.path, archive.path]).status == 0)
        let long = String(repeating: "n", count: 254)
        try await save([.rename(from: "a.txt", to: long)], of: archive)
        #expect(try Self.tool("/usr/bin/ditto", ["-x", "-k", archive.path, back.path]).status == 0)
        #expect(TemporaryFolder.contents(of: back) == ["b.txt", long])
        #expect(getxattr(back.appending(path: "b.txt").path, "com.example.note", nil, 0, 0, 0) == 1)
    }

    /// Files as they can be together on a disk that tells capitals apart, from two folders here.
    private func files(_ files: [(path: String, text: String)], in folder: URL) throws -> PackRequest {
        try PackRequest(files: files.enumerated().map { index, file in
            let url = folder.appending(path: "In/\(index)/" + (file.path as NSString).lastPathComponent)
            try write(file.text, to: url)
            return PackFile(path: file.path, size: Int64(file.text.utf8.count), source: url)
        })
    }

    private func pack(_ request: PackRequest, for audience: Audience, as format: PackFormat, into folder: URL, password: String = "",
                      configure: (inout PackOptions) -> Void = { _ in }) async throws -> [URL] {
        var options = PackOptions()
        options.setAudience(audience)
        options.setCustomFormat(format)
        configure(&options)
        let out = folder.appending(path: "Packed-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let job = PackPlan(request: request, options: options, password: password, overrides: [:], name: "Packed", destination: out).job()
        return try await ArchiveCreation.run(job.items, totalBytes: job.totalBytes, attributes: job.attributes,
                                             request: job.request, named: job.name, in: out) { _ in }.placed
    }

    /// `path: size` of each file, as Stow lists it, without a Mac's own details.
    private func sizes(_ archive: URL, password: String? = nil) async throws -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: try await ArchiveEngine.shared.list(archive, password: password).entries
            .filter { !$0.isFolder && !$0.path.hasPrefix("__MACOSX/") }.map { ($0.path, $0.size) })
    }

    private static let kernel = [(path: "net/xt_MARK.h", text: "1"), (path: "net/xt_mark.h", text: "22"), (path: "Net/xt_mark.h", text: "333"),
                                 (path: "Net/sub/a", text: "4444"), (path: "net/SUB/a", text: "55555"), (path: "Makefile", text: "666666"),
                                 (path: "net/.stow-1.h", text: "7777777")]
    private static var kernelSizes: [String: Int64] { Dictionary(uniqueKeysWithValues: kernel.map { ($0.path, Int64($0.text.count)) }) }

    /// Linux tells "xt_MARK.h" from "xt_mark.h", and its programs ask for one or the other.
    @Test(arguments: [PackFormat.zip, .sevenZip, .tar, .tarGz, .tarBz2, .tarXz, .tarZst])
    func namesThatDifferOnlyInCapitalsStayForLinux(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try #require(try await pack(try files(Self.kernel, in: temp.url), for: .linux, as: format, into: temp.url) { $0.verify = true }.first)
        #expect(try await sizes(archive) == Self.kernelSizes)
        // What other programs find under the name.
        for file in Self.kernel where format != .sevenZip && format != .tarZst {
            let read = try format == .zip ? Self.tool("/usr/bin/unzip", ["-p", archive.path, file.path])
                : Self.tool("/usr/bin/tar", ["-xOf", archive.path, file.path])
            #expect(read == (0, Data(file.text.utf8)), "\(file.path)")
        }
    }

    @Test(arguments: [PackFormat.zip, .sevenZip])
    func suchNamesStayWithAPassword(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let request = try files(Self.kernel, in: temp.url)
        let archive = try #require(try await pack(request, for: .linux, as: format, into: temp.url, password: "secret") {
            $0.usesPassword = true
            $0.verify = true
        }.first)
        #expect(try await sizes(archive, password: "secret") == Self.kernelSizes)
        #expect(try await ArchiveEngine.shared.list(archive, password: "secret").entries.filter { !$0.isFolder }.allSatisfy(\.isEncrypted))
        if format == .sevenZip { await expectEngineFailure(.passwordRequired) { try await ArchiveEngine.shared.list(archive) } }
        await #expect(throws: EngineError.self) { try await ArchiveEngine.shared.verify(archive, password: "wrong") }
        try await ArchiveEngine.shared.verify(archive, password: "secret")
    }

    @Test(arguments: [PackFormat.zip, .sevenZip, .tar])
    func suchNamesStayInParts(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<150_000).map { _ in String(UnicodeScalar(UInt8.random(in: 33...126, using: &generator))) }.joined()
        let request = try files(Self.kernel + [(path: "big", text: noise)], in: temp.url)
        let parts = try await pack(request, for: .linux, as: format, into: temp.url) {
            $0.split = SplitSize(rawValue: 50_000)
            $0.verify = true
        }
        #expect(parts.count > 2, "\(parts.map(\.lastPathComponent))")
        let whole = temp.url.appending(path: "Whole." + format.fileExtension)
        try parts.reduce(into: Data()) { try $0.append(Data(contentsOf: $1)) }.write(to: whole)
        #expect(try await sizes(whole) == Self.kernelSizes.merging(["big": 150_000]) { $1 })
    }

    /// Everyone else still gets numbers, and so does a disk image, which is a Mac's disk itself.
    @Test func othersStillGetNumbers() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let request = try files([(path: "a.txt", text: "1"), (path: "A.txt", text: "22")], in: temp.url)
        for (audience, format) in [(Audience.mac, PackFormat.zip), (.windows, .zip), (.linux, .dmg)] {
            var options = PackOptions()
            options.setAudience(audience)
            options.setCustomFormat(format)
            #expect(Set(request.report(options: options).included.map(\.path)) == ["A.txt", "a 2.txt"], "\(audience) \(format)")
        }
    }

    /// A folder from a disk that tells capitals apart, added to an archive. One of the files was left out.
    @Test func twoFilesADiskTakesForOneAreNotAddedAsOne() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try archive(["b.txt"], as: .zip, in: temp.url), before = try Data(contentsOf: archive)
        let request = try files([(path: "U/Makefile", text: "1"), (path: "U/makefile", text: "22")], in: temp.url)
        let items = [TreeStream.Item(source: temp.url, path: "U")] + request.files.map { TreeStream.Item(source: $0.source!, path: $0.path) }
        let error = await expectEngineFailure(.failed) {
            try await save([.importItems(destinationFolder: "", items: [.init(name: "src", source: "U")], replacing: [])], of: archive, adding: items)
        }
        #expect(error?.message.contains("Makefile") == true && error?.message.contains("makefile") == true, "\(error?.message ?? "")")
        #expect(try Data(contentsOf: archive) == before)
        let session = EditSession(base: ArchiveListing(type: "zip", entries: ["Strasse", "x"].map { ListedEntry(path: $0, isFolder: false, size: 1) }), url: nil, name: "a.zip")
        session.rename("x", to: "Straße")
        #expect(!session.isEdited && session.message != nil)
    }

    /// To a Mac's disk "ß" is "ss" with other capitals, and "ς" is "σ". One such file replaced the other.
    @Test(arguments: [Audience.mac, .windows, .linux])
    func namesADiskTakesForTheSameAreAllPacked(audience: Audience) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let request = try files([(path: "Straße.txt", text: "1"), (path: "Strasse.txt", text: "22"), (path: "λόγος", text: "333"), (path: "λόγοσ", text: "4444")],
                                in: temp.url)
        let archive = try #require(try await pack(request, for: audience, as: .zip, into: temp.url).first)
        #expect(try await sizes(archive).values.sorted() == [1, 2, 3, 4])
    }
}
