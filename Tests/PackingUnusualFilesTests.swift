import Foundation
import Testing
@testable import Stow

/// Files and names people have now and then. Each of these once failed, or lost something quietly.
@Suite("Packing unusual files", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct PackingUnusualFilesTests {
    /// A folder to pack ("Project"), one to pack into, and what they need to go away again.
    private struct Place {
        let folder: TemporaryFolder
        var project: URL { folder.url.appending(path: "Project", directoryHint: .isDirectory) }
        var out: URL { folder.url.appending(path: "Out", directoryHint: .isDirectory) }

        init(_ files: [String: String] = [:]) throws {
            folder = try TemporaryFolder()
            for url in [project, out] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            for (path, text) in files { try write(text, to: path) }
        }

        @discardableResult
        func write(_ text: String, to path: String) throws -> URL {
            let url = project.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }

        func cleanUp() {
            _ = try? PackingUnusualFilesTests.tool("/bin/chmod", ["-R", "u+rwx", folder.url.path])
            folder.cleanUp()
        }

        var written: [String] { TemporaryFolder.contents(of: out) }
    }

    private static let tagName = "com.apple.metadata:_kMDItemUserTags"

    private static func tag(_ url: URL) {
        let tag = Array("bplist00-tag".utf8)
        setxattr(url.path, tagName, tag, tag.count, 0, 0)
    }

    private static func isTagged(_ url: URL) -> Bool { getxattr(url.path, tagName, nil, 0, 0, XATTR_NOFOLLOW) > 0 }

    private static func mode(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    private static func date(_ url: URL) -> Int {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mtimespec.tv_sec : 0
    }

    @discardableResult
    fileprivate nonisolated static func tool(_ path: String, _ arguments: [String]) throws -> Int32 {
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

    /// Packs as the Pack window does.
    private func pack(_ sources: [URL], for audience: Audience, as format: PackFormat, into out: URL,
                      renaming overrides: [String: String] = [:],
                      configure: (inout PackOptions) -> Void = { _ in }) async throws -> [URL] {
        let request = try await PackRequest.gather(sources, exclusions: PackExclusions())
        var options = PackOptions()
        options.setAudience(audience)
        options.setCustomFormat(format)
        configure(&options)
        let job = PackPlan(request: request, options: options, password: "", overrides: overrides, name: "Packed", destination: out).job()
        return try await ArchiveCreation.run(job.items, totalBytes: job.totalBytes, attributes: job.attributes,
                                             request: job.request, named: job.name, in: out) { _ in }.placed
    }

    private func unpack(_ archive: URL, in place: Place) async throws -> URL {
        let folder = place.folder.url.appending(path: "Unpacked-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await Extraction.run(Archive(listing: try await ArchiveEngine.shared.list(archive), url: archive),
                                     selection: nil, to: folder) { _ in }
        return folder.appending(path: "Project", directoryHint: .isDirectory)
    }

    // MARK: Finder details in a ZIP

    /// `ditto` and Archive Utility read a ZIP from front to back, and 7-Zip sorts it by name: with
    /// "__MACOSX" before "photos", they left out every tag.
    @Test(arguments: ["Project", "photos", "写真", "😀"])
    func otherMacAppsFindTheTags(name: String) async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let source = place.folder.url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: source.appending(path: "a.txt"))
        Self.tag(source.appending(path: "a.txt"))
        let archive = try #require(try await pack([source], for: .mac, as: .zip, into: place.out).first)
        let back = place.folder.url.appending(path: "Back", directoryHint: .isDirectory)
        #expect(try Self.tool("/usr/bin/ditto", ["-x", "-k", archive.path, back.path]) == 0)
        #expect(Self.isTagged(back.appending(path: name + "/a.txt")))
        #expect(TemporaryFolder.contents(of: back) == [name, name + "/a.txt"], "nothing under a name of Stow's own")
    }

    @Test func aZIPWithItsTagsLastIsStillCutIntoParts() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let source = place.folder.url.appending(path: "photo.raw")
        try Data((0..<5000).map { _ in UInt8.random(in: 0...255) }).write(to: source)
        Self.tag(source)
        let parts = try await pack([source], for: .mac, as: .zip, into: place.out) {
            $0.split = SplitSize(rawValue: 2048)
            $0.verify = true
        }
        #expect(parts.map(\.lastPathComponent) == ["Packed.zip.001", "Packed.zip.002", "Packed.zip.003"])
        #expect(try parts.dropLast().allSatisfy { try Data(contentsOf: $0).count == 2048 })
        let listing = try await ArchiveEngine.shared.list(parts[0])
        #expect(listing.entries.filter { !$0.isFolder }.map(\.path) == ["photo.raw", "__MACOSX/._photo.raw"])
        let whole = try await pack([source], for: .mac, as: .zip, into: place.project) { $0.split = SplitSize(rawValue: 1 << 20) }
        #expect(whole.map(\.lastPathComponent) == ["Packed.zip"], "one part is a file of its own")
    }

    /// A name can be 255 characters long; with "._" before it, it can't be written any more.
    @Test func theLongestNamesArePackedWithoutTheirDetails() async throws {
        let place = try Place(["short.txt": "s"])
        defer { place.cleanUp() }
        let name = String(repeating: "n", count: 255)
        Self.tag(try place.write("long", to: name))
        Self.tag(place.project.appending(path: "short.txt"))
        let archive = try #require(try await pack([place.project], for: .mac, as: .zip, into: place.out).first)
        let paths = Set(try await ArchiveEngine.shared.list(archive).entries.map(\.path))
        #expect(paths.isSuperset(of: ["Project/" + name, "Project/short.txt", "__MACOSX/Project/._short.txt"]))
    }

    @Test func aReadOnlyFileKeepsItsTagsWhenUnpacked() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let file = try place.write("locked", to: "locked.txt")
        Self.tag(file)
        chmod(file.path, 0o444)
        let archive = try #require(try await pack([place.project], for: .mac, as: .zip, into: place.out).first)
        let back = try await unpack(archive, in: place).appending(path: "locked.txt")
        #expect(Self.isTagged(back))
        #expect(Self.mode(back) == 0o444)
    }

    // MARK: Disk images

    @Test func aDiskImageTakesReadOnlyFoldersPipesAndDates() async throws {
        let place = try Place(["sealed/inside.txt": "in"])
        defer { place.cleanUp() }
        try #require(mkfifo(place.project.appending(path: "pipe").path, 0o644) == 0)
        let sealed = place.project.appending(path: "sealed")
        chmod(sealed.path, 0o555)
        for folder in [sealed, place.project] {
            lutimes(folder.path, [timeval(tv_sec: 1_500_000_010, tv_usec: 0), timeval(tv_sec: 1_500_000_010, tv_usec: 0)])
        }
        let archive = try #require(try await pack([place.project], for: .mac, as: .dmg, into: place.out).first)
        // The disk is the folder itself, so what was in it is at the top.
        let back = try await unpack(archive, in: place).deletingLastPathComponent()
        let paths = TemporaryFolder.contents(of: back)
        #expect(!paths.contains { $0.hasSuffix("pipe") })
        let inside = try #require(paths.first { $0.hasSuffix("sealed/inside.txt") })
        #expect(Self.date(back.appending(path: inside).deletingLastPathComponent()) == 1_500_000_010)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: DiskImageCreation.privateParent.path)) ?? []
        #expect(leftovers.isEmpty, "a read-only folder is cleared away too")
    }

    // MARK: Files Stow may not read

    @Test(arguments: [PackFormat.zip, .tarGz, .dmg])
    func anUnreadableItemIsNamed(format: PackFormat) async throws {
        let place = try Place(["a.txt": "a", "secret/b.txt": "b"])
        defer { place.cleanUp() }
        chmod(place.project.appending(path: "secret").path, 0)
        let error = await expectEngineFailure(.failed) { try await pack([place.project], for: .mac, as: format, into: place.out) }
        #expect(error?.unreadableItem == "secret")
        #expect(error?.message.contains("“secret”") == true)
        #expect(place.written.isEmpty)
    }

    /// It belongs to someone else, and used to be packed as an empty folder, with success.
    @Test func aFolderOfSomeoneElsesIsNotPackedEmpty() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let root = URL(filePath: "/private/var/root", directoryHint: .isDirectory)
        try #require(access(root.path, R_OK) != 0)
        await expectEngineFailure(.failed) { try await pack([root], for: .linux, as: .tarGz, into: place.out) }
        #expect(place.written.isEmpty)
    }

    @Test func aFileThatCannotBeReadIsNotBlamedOnTheDestination() {
        let failure = Failure.packing(EngineError.unreadable("diary.txt"), name: "Packed.zip",
                                      destination: FileManager.default.temporaryDirectory, sources: [])
        #expect(failure.kind == .sourceUnreadable)
        #expect(failure.title == String(localized: "Stow can’t read “\("diary.txt")”"))
        #expect(failure.action == .tryAgain)
        #expect(failure.code.description == "PCK-101")
    }

    /// macOS keeps these at the top of every disk, and only it may read them.
    @Test func aDisksOwnFoldersDoNotStopThePack() async throws {
        let place = try Place(["a.txt": "a", ".Trashes/501/x": "x"])
        defer { place.cleanUp() }
        chmod(place.project.appending(path: ".Trashes").path, 0o1333)
        let archive = try #require(try await pack([place.project], for: .mac, as: .zip, into: place.out).first)
        #expect(try await ArchiveEngine.shared.list(archive).entries.map(\.path).contains("Project/a.txt"))
    }

    /// An empty `.Trashes` file keeps macOS from making the folder on a USB stick. It was taken for one that can't
    /// be read, and the folder listed after it was left out along with it.
    @Test func aFileNamedLikeADisksOwnFolderTakesNoOtherWithIt() throws {
        let own = [".Trashes", ".Spotlight-V100", ".fseventsd", ".TemporaryItems"]
        var files: [String: String] = [:]
        // The disk decides on the order: some of these come before a folder wherever it is.
        for number in 0..<6 {
            files["d\(number)/file.txt"] = "\(number)"
            for name in own { files["d\(number)/\(name)"] = ""; files["d\(number)/e/\(name)"] = "" }
        }
        for name in own { files[name] = "" }
        let place = try Place(files)
        defer { place.cleanUp() }
        let inside = try FileManager.default.subpathsOfDirectory(atPath: place.project.path)
        #expect(PackRequest.collect([place.project]).files.map(\.path).sorted() == (["Project"] + inside.map { "Project/" + $0 }).sorted())
    }

    // MARK: Nothing is left out quietly

    /// The engine's own disk takes "a.txt" and "A.txt" for one file, so one replaced the other.
    @Test(arguments: [PackFormat.zip, .tarGz])
    func namesThatDifferOnlyInCapitalsAreBothPacked(format: PackFormat) async throws {
        let place = try Place(["a.txt": "first", "b.txt": "second!"])
        defer { place.cleanUp() }
        let archive = try #require(try await pack([place.project], for: .linux, as: format, into: place.out,
                                                  renaming: ["Project/b.txt": "A.txt"]).first)
        let files = try await ArchiveEngine.shared.list(archive).entries.filter { !$0.isFolder }
        #expect(Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.size) }) == ["Project/a.txt": 5, "Project/A.txt": 7])
    }

    @Test func aChosenFileThatWentAwayStopsThePack() async throws {
        let place = try Place(["a.txt": "a"])
        defer { place.cleanUp() }
        let gone = place.folder.url.appending(path: "gone.txt")
        let error = await expectEngineFailure(.failed) { try await pack([place.project, gone], for: .mac, as: .zip, into: place.out) }
        #expect(error?.message.contains("gone.txt") == true)
        await expectEngineFailure(.failed) {
            try await EnginePacker().pack([place.project, gone], options: PackOptions(), to: place.out.appending(path: "Quick.zip")) { _ in }
        }
        #expect(place.written.isEmpty)
    }

    /// Only a link, which isn't packed for Windows: that was an empty ZIP, and success.
    @Test func quickCompressRefusesToWriteAnEmptyArchive() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let link = place.folder.url.appending(path: "link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "Project")
        var options = PackOptions()
        options.setAudience(.windows)
        await expectEngineFailure(.failed) {
            try await EnginePacker().pack([link], options: options, to: place.out.appending(path: "Quick.zip")) { _ in }
        }
        #expect(place.written.isEmpty)
    }

    // MARK: Names

    @Test(arguments: [Audience.mac, .linux, .windows], [".", ".."])
    func aNameOfOnlyDotsIsReplaced(audience: Audience, typed: String) async throws {
        let place = try Place(["sub/b.txt": "b"])
        defer { place.cleanUp() }
        let archive = try #require(try await pack([place.project], for: audience, as: .zip, into: place.out,
                                                  renaming: ["Project/sub": typed]).first)
        let paths = try await ArchiveEngine.shared.list(archive).entries.map(\.path)
        #expect(paths.contains { $0.hasPrefix("Project/") && $0.hasSuffix("/b.txt") })
    }

    /// The extension, a part's number and " 2" need room as well.
    @Test(arguments: [String(repeating: "n", count: 255), String(repeating: "名", count: 85)])
    func theLongestFolderNameMakesAnArchive(name: String) async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let source = place.folder.url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: source.appending(path: "a.txt"))
        let suggested = Compatibility.archiveName(PackRequest.collect([source]).suggestedName, for: .mac)
        #expect(suggested.utf8.count <= PackNameTemplate.maximumBytes && name.hasPrefix(suggested))
        let job = PackPlan(request: PackRequest.collect([source]), options: PackOptions(), password: "", overrides: [:],
                           name: suggested, destination: place.out).job()
        let result = try await ArchiveCreation.run(job.items, totalBytes: job.totalBytes, attributes: job.attributes,
                                                   request: job.request, named: job.name, in: place.out) { _ in }
        #expect(result.placed.count == 1)
    }

    /// "v1.2" has no extension: the second one was called "v1 2.2".
    @Test func aFoldersNumberGoesAfterItsWholeName() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        var chosen: [URL] = []
        for name in ["v1.2", "Tool.app", "a.txt"] {
            for parent in ["one", "two"] {
                let url = place.project.appending(path: "\(parent)/\(name)")
                if name == "a.txt" { try place.write(parent, to: "\(parent)/\(name)") }
                else { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
                chosen.append(url)
            }
        }
        #expect(PackRequest.collect(chosen).roots == ["v1.2", "v1.2 2", "Tool.app", "Tool 2.app", "a.txt", "a 2.txt"])
        let renamed = Compatibility.report(for: PackRequest.collect([place.project]).files, options: PackOptions(),
                                           overrides: ["Project/one/v1.2": "Tool.app"])
        #expect(renamed.items.map(\.path).contains("Project/one/Tool.app 2"))
    }

    /// `/var` is a link to `/private/var`: a broken link's place was measured against the other name.
    @Test func aBrokenLinkInATemporaryFolderStaysInPlace() async throws {
        // The app's own temporary folder is in its container; of what it may write to, this is in `/var`.
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        try #require(confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count) > 0)
        let caches = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        try #require(caches.hasPrefix("/var/"))
        let folder = URL(filePath: caches).appending(path: "StowTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project.appending(path: "broken").path, withDestinationPath: "nowhere")
        #expect(PackRequest.collect([project]).files.map(\.path).sorted() == ["Project", "Project/broken"])
        #expect(PackRequest.collectForEditing(project, named: "Added")?.map(\.path).sorted() == ["Added", "Added/broken"])
        let draft = ArchiveDraft(rules: { PackExclusions() })
        defer { draft.close() }
        await draft.add([project])
        #expect(draft.problem == nil && draft.files.map(\.path).sorted() == ["Project", "Project/broken"])
    }

    /// After a link, `skipDescendants()` skips the next folder instead. The frameworks in an app are full of links,
    /// and lost their `Versions` without a word when the app was added to an archive or to a new one's window.
    @Test func foldersNextToLinksGoInWithEverythingInThem() async throws {
        var files: [String: String] = [:]
        for number in 0..<6 { files["d\(number)/file.txt"] = "\(number)"; files["d0/e\(number)/deep.txt"] = "\(number)" }
        let place = try Place(files)
        defer { place.cleanUp() }
        // The order things are listed in is the disk's own, so there are links to come before any of them.
        for folder in ["", "d0/", "d1/"] {
            for (number, target) in ["d1", "d2", "nowhere", "d3/file.txt", ".", "d0/e1"].enumerated() {
                try FileManager.default.createSymbolicLink(atPath: place.project.appending(path: folder + "link\(number)").path,
                                                           withDestinationPath: target)
            }
        }
        let inside = try FileManager.default.subpathsOfDirectory(atPath: place.project.path)
        try #require(inside.count == 42)
        let wanted = (["Project"] + inside.map { "Project/" + $0 }).sorted()
        #expect(PackRequest.collect([place.project]).files.map(\.path).sorted() == wanted)
        #expect(PackRequest.collectForEditing(place.project, named: "Project")?.map(\.path).sorted() == wanted)
        let draft = ArchiveDraft(rules: { PackExclusions() })
        defer { draft.close() }
        await draft.add([place.project])
        #expect(draft.problem == nil && draft.files.map(\.path).sorted() == wanted)

        // All the way into an archive.
        let archive = place.out.appending(path: "Trip.zip")
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: archive)
        let session = EditSession(base: try await ArchiveEngine.shared.list(archive), url: archive, name: "Trip.zip")
        #expect(session.add([place.project], into: ""))
        #expect(await session.save(password: nil), "\(session.message ?? "")")
        #expect(try await ArchiveEngine.shared.list(archive).entries.map(\.path).sorted() == (wanted + ["a.txt"]).sorted())
    }

    /// What the rules leave out is passed over with everything in it, and nothing else is.
    @Test func aRuleLeavesOutItsOwnFolderAndNoOther() async throws {
        var files: [String: String] = [:]
        for number in 0..<6 { files["d\(number)/file.txt"] = "\(number)"; files["skip\(number)/file.txt"] = "\(number)" }
        let place = try Place(files)
        defer { place.cleanUp() }
        for number in 0..<6 {
            try FileManager.default.createSymbolicLink(atPath: place.project.appending(path: "skiplink\(number)").path, withDestinationPath: "d1")
        }
        let rules = PackExclusions(rules: [.init(kind: .wildcard, pattern: "skip*")])
        let draft = ArchiveDraft(rules: { rules })
        defer { draft.close() }
        await draft.add([place.project])
        let wanted = (["Project"] + (0..<6).flatMap { ["Project/d\($0)", "Project/d\($0)/file.txt"] }).sorted()
        #expect(draft.problem == nil && draft.files.map(\.path).sorted() == wanted)
        #expect(draft.leftOut.count == 12)
        #expect(PackRequest.collect([place.project], exclusions: rules).files.map(\.path).sorted() == wanted)
    }

    // MARK: Stop and Try Again

    @Test func stoppingBeforeItBeginsIsNotAFailure() async throws {
        let place = try Place(["a.txt": "a"])
        defer { place.cleanUp() }
        let task = Task { try await pack([place.project], for: .mac, as: .zip, into: place.out) }
        task.cancel()
        let result = await task.result
        #expect(throws: (any Error).self) { try result.get() }
        if case let .failure(error) = result { #expect(EngineError(error).failure == .cancelled) }
        #expect(place.written.isEmpty)
    }

    /// Extract and repack puts the files in a folder of Stow's own first; Try Again needs them.
    @Test func tryAgainStillHasTheFilesOfARepack() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let owned = place.folder.url.appending(path: "Owned", directoryHint: .isDirectory)
        func job() throws -> PackController.Job {
            try FileManager.default.createDirectory(at: owned, withIntermediateDirectories: true)
            let file = owned.appending(path: "a.txt")
            try Data("a".utf8).write(to: file)
            var job = PackController.Job(items: [.init(source: file, path: "a.txt")], totalBytes: 1, attributes: false,
                                         request: CreateRequest(operationID: UUID().uuidString, archiveName: "Packed", format: .zip),
                                         name: "Packed", destination: place.out)
            job.cleanupDirectory = owned
            return job
        }
        func settled(_ controller: PackController) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while controller.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!controller.isRunning)
        }
        chmod(place.out.path, 0o555)
        let controller = PackController()
        controller.start(try job())
        try await settled(controller)
        #expect(FileManager.default.fileExists(atPath: owned.path))
        chmod(place.out.path, 0o755)
        controller.follow(.tryAgain)
        try await settled(controller)
        #expect(place.written == ["Packed.zip"])
        #expect(!FileManager.default.fileExists(atPath: owned.path))

        chmod(place.out.path, 0o555)
        controller.start(try job())
        try await settled(controller)
        controller.dismiss()
        #expect(!FileManager.default.fileExists(atPath: owned.path), "nobody can ask for them any more")
    }
}
