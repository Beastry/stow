import Foundation
import Testing
@testable import Stow

/// What an edited archive keeps besides names and contents: tags, permissions, dates.
@Suite("Editing details", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct EditingDetailsTests {
    private static let tagName = "com.apple.metadata:_kMDItemUserTags"

    private static func isTagged(_ url: URL) -> Bool { getxattr(url.path, tagName, nil, 0, 0, XATTR_NOFOLLOW) > 0 }

    private static func mode(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    @discardableResult
    private static func tool(_ path: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// The files, each with a tag, in a ZIP as Finder's Compress makes it.
    private func finderZIP(_ files: [String], in folder: URL) throws -> URL {
        let source = folder.appending(path: "Source")
        for path in files {
            let url = source.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
            let tag = Array("bplist00-tag".utf8)
            setxattr(url.path, Self.tagName, tag, tag.count, 0, 0)
        }
        let archive = folder.appending(path: "Finder.zip")
        try #require(try Self.tool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", source.path, archive.path]) == 0)
        return archive
    }

    private func unpack(_ archive: URL, with tool: String = "ditto", in folder: URL) throws -> URL {
        let back = folder.appending(path: "Back-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        let status = tool == "ditto" ? try Self.tool("/usr/bin/ditto", ["-x", "-k", archive.path, back.path])
            : try Self.tool("/usr/bin/tar", ["-xpf", archive.path, "-C", back.path])
        #expect(status == 0)
        return back
    }

    private func session(_ archive: URL) async throws -> EditSession {
        EditSession(base: try await ArchiveEngine.shared.list(archive), url: archive)
    }

    // MARK: Tags in a Mac's ZIP

    @Test func tagsFollowARenamedItem() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try finderZIP(["a.txt", "bin/run.sh", "other/z.txt"], in: temp.url)
        let session = try await session(archive)
        session.rename("a.txt", to: "b.txt")
        session.rename("bin", to: "tools")
        #expect(session.message == nil)
        #expect(await session.save(password: nil))
        let back = try unpack(archive, in: temp.url)
        #expect(["b.txt", "tools/run.sh", "other/z.txt"].filter { !Self.isTagged(back.appending(path: $0)) } == [])
    }

    /// Deleting and adding sort a ZIP by name, which puts "__MACOSX" before "bin": `ditto` and
    /// Archive Utility then leave out the tags of everything that comes after it.
    @Test func tagsOfWhatStaysSurviveDeletingAndAdding() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try finderZIP(["a.txt", "bin/run.sh", "写真/1.txt"], in: temp.url)
        let added = temp.url.appending(path: "added.txt")
        try Data("new".utf8).write(to: added)
        let session = try await session(archive)
        session.delete(["a.txt"])
        session.add([added], into: "bin")
        #expect(session.message == nil)
        #expect(await session.save(password: nil))
        let back = try unpack(archive, in: temp.url)
        #expect(["bin/run.sh", "写真/1.txt"].filter { !Self.isTagged(back.appending(path: $0)) } == [])
        #expect(try String(contentsOf: back.appending(path: "bin/added.txt"), encoding: .utf8) == "new")
        #expect(!TemporaryFolder.contents(of: back).contains { $0.contains("MACOSX") || $0 == "a.txt" })
    }

    /// Left behind, they turned up on the next item to get the name.
    @Test func aDeletedItemTakesItsDetailsAlong() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try finderZIP(["a.txt", "bin/run.sh"], in: temp.url)
        let another = temp.url.appending(path: "a.txt")
        try Data("untagged".utf8).write(to: another)
        let session = try await session(archive)
        session.delete(["a.txt", "bin"])
        #expect(await session.save(password: nil))
        #expect(!session.base.entries.contains { $0.path.contains("_a.txt") || $0.path.contains("run.sh") })
        session.add([another], into: "")
        #expect(await session.save(password: nil))
        #expect(!Self.isTagged(try unpack(archive, in: temp.url).appending(path: "a.txt")))
    }

    @Test func detailsAreKeptLastInTheFewestSteps() throws {
        func listing(_ names: [String]) -> ArchiveListing {
            ArchiveListing(type: "zip", entries: (names + ["__MACOSX/._" + names[0]]).map { ListedEntry(path: $0, isFolder: false, size: 1) })
        }
        let delete = [EditOperation.delete(paths: ["x"])]
        let last = MacMetadata.lastFolderName
        #expect(try EditPlan.steps(for: delete, listing: listing(["a", "x"]), format: .zip).map(\.names)
            == [["__MACOSX", last], ["x"], [last, "__MACOSX"], []])
        // Capitals sort before "__MACOSX" anyway, and renaming doesn't sort.
        #expect(try EditPlan.steps(for: delete, listing: listing(["A", "x"]), format: .zip).map(\.names) == [["x"], []])
        #expect(try EditPlan.steps(for: [.rename(from: "x", to: "y")], listing: listing(["a", "x"]), format: .zip).map(\.names)
            == [["x", "y"], []])
    }

    // MARK: Permissions and dates

    @Test(arguments: [PackFormat.zip, .sevenZip, .tar])
    func anAddedFolderKeepsItsPermissionsAndDates(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let first = temp.url.appending(path: "first.txt")
        try Data("first".utf8).write(to: first)
        let archive = try #require(try await ArchiveCreation.run([.init(source: first, path: "first.txt")], totalBytes: 5, attributes: false,
                                                                 request: CreateRequest(operationID: UUID().uuidString, archiveName: "Edited", format: format),
                                                                 named: "Edited", in: temp.url) { _ in }.placed.first)
        let folder = temp.url.appending(path: "Added", directoryHint: .isDirectory)
        let inner = folder.appending(path: "private", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("in".utf8).write(to: inner.appending(path: "in.txt"))
        chmod(inner.path, 0o700)
        for url in [inner, folder] {
            lutimes(url.path, [timeval(tv_sec: 1_500_000_010, tv_usec: 0), timeval(tv_sec: 1_500_000_010, tv_usec: 0)])
        }
        let session = try await session(archive)
        session.add([folder], into: "")
        #expect(await session.save(password: nil))
        let back = try unpack(archive, with: format == .zip ? "ditto" : "tar", in: temp.url)
        #expect(Self.mode(back.appending(path: "Added/private")) == 0o700)
        for path in ["Added", "Added/private"] {
            var info = stat()
            #expect(lstat(back.appending(path: path).path, &info) == 0 && info.st_mtimespec.tv_sec == 1_500_000_010, "\(path)")
        }
    }

    /// The copy was for its owner only, whatever the original allowed.
    @Test func aSavedCopyHasTheOriginalsPermissions() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try finderZIP(["a.txt"], in: temp.url)
        chmod(archive.path, 0o664)
        let session = try await session(archive)
        session.rename("a.txt", to: "b.txt")
        let copy = temp.url.appending(path: "Copy.zip")
        #expect(await session.saveCopy(to: copy, password: nil))
        #expect(Self.mode(copy) == 0o664)
    }

    /// The save panel had asked "Replace?" and got a yes, and then the copy was refused.
    @Test func aCopyReplacesAFileOnlyWhenPeopleAgreed() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try finderZIP(["a.txt"], in: temp.url)
        let original = try Data(contentsOf: archive), old = Data("an older copy".utf8)
        let copy = temp.url.appending(path: "Copy.zip")
        try old.write(to: copy)
        let session = try await session(archive)
        session.rename("a.txt", to: "b.txt")
        #expect(!(await session.saveCopy(to: copy, password: nil)))
        #expect(try Data(contentsOf: copy) == old)
        #expect(await session.saveCopy(to: copy, password: nil, replacing: true))
        #expect(try await ArchiveEngine.shared.list(copy).entries.map(\.path).contains("b.txt"))
        #expect(try Data(contentsOf: archive) == original)
        #expect(TemporaryFolder.contents(of: temp.url).filter { $0.hasSuffix(".zip") } == ["Copy.zip", "Finder.zip"])
    }

    // MARK: Names and passwords

    @Test func capitalsCanBeChanged() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archive = try finderZIP(["readme.txt", "docs/a.txt"], in: temp.url)
        let session = try await session(archive)
        session.rename("readme.txt", to: "README.txt")
        session.rename("docs", to: "Docs")
        #expect(session.message == nil)
        #expect(await session.save(password: nil))
        #expect(Set(session.base.entries.map(\.path)).isSuperset(of: ["README.txt", "Docs/a.txt"]))
        session.rename("Docs", to: "readme.TXT")
        #expect(session.message == String(localized: "That name is already taken."), "another item still has it")
    }

    /// A mistyped password was kept, and every later save failed with it.
    @Test func aWrongPasswordAtSaveIsAskedForAgain() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let file = temp.url.appending(path: "a.txt")
        try Data("a".utf8).write(to: file)
        var request = CreateRequest(operationID: UUID().uuidString, archiveName: "Locked", format: .zip)
        request.password = "right"
        let archive = try #require(try await ArchiveCreation.run([.init(source: file, path: "a.txt")], totalBytes: 1, attributes: false,
                                                                 request: request, named: "Locked", in: temp.url) { _ in }.placed.first)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(archive), url: archive))
        var retries: [Bool] = [], answers = ["right", "wrong"]
        model.passwords = PasswordHook { _, isRetry in
            retries.append(isRetry)
            return answers.popLast()
        }
        model.editSession.rename("a.txt", to: "b.txt")
        #expect(await model.saveEdits())
        #expect(retries == [false, true])
        #expect(model.editSession.message == nil)
        #expect(try await ArchiveEngine.shared.list(archive).entries.map(\.path) == ["b.txt"])
        model.editSession.rename("b.txt", to: "c.txt")
        #expect(await model.saveEdits(), "the right one is remembered")
        #expect(retries.count == 2)
    }
}
