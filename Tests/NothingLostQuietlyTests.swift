import Foundation
import Testing
@testable import Stow

/// In each of these a file was missing, or was another one, and Stow said that all had gone well.
@Suite("Nothing is lost quietly", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct NothingLostQuietlyTests {
    private func listed(_ url: URL) async throws -> Archive {
        Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
    }

    private func subfolder(_ name: String, in folder: TemporaryFolder) throws -> URL {
        let url = folder.url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// What's in the files of a folder, in order.
    private func texts(in folder: URL) -> [String] {
        TemporaryFolder.contents(of: folder).compactMap { try? String(contentsOf: folder.appending(path: $0), encoding: .utf8) }.sorted()
    }

    private func until(_ comment: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), comment)
    }

    private func opened(_ url: URL) async throws -> (AppState, BrowserModel) {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.showMainWindow = {}
        app.open(url)
        try await until("the archive") { app.browser?.isListing == false && app.browser?.archive.source != nil }
        return (app, try #require(app.browser))
    }

    // MARK: Extracting a selection

    /// The window shows an archive as it was when it was opened.
    @Test func aChosenFileTheArchiveNoLongerHasIsMissed() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Trip.zip"), out = try subfolder("Out", in: folder)
        try ZipFixture(entries: [.file("a.txt", "a"), .file("b.txt", "b")]).write(to: zip)
        let archive = try await listed(zip)
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: zip)
        let result = try await Extraction.run(archive, selection: archive.files, to: out) { _ in }
        #expect(result.placed.map(\.lastPathComponent) == ["a.txt"])
        #expect(!result.isComplete && result.shortfall != nil)
        #expect(result.findings.contains { $0.detail.contains("b.txt") })
    }

    /// A Mac's disk takes "A.txt" and "a.txt" for one name, so 7-Zip calls the second "a_1.txt". A ZIP can also
    /// have one name twice: the window shows the second, and only the first came out.
    @Test(arguments: [["A.txt", "a.txt"], ["D/x.txt", "d/x.txt"], ["D", "d"], ["a.txt"], ["D/x.txt"], [".hidden"], ["logs.tar.gz"]])
    func chosenFilesWithOneNameToTheDiskBothComeOut(_ paths: [String]) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Trip.zip"), out = try subfolder("Out", in: folder)
        let files = paths[0] == "D" ? ["D/x.txt", "d/x.txt"] : [paths[0], paths.last!]
        try ZipFixture(entries: [.file(files[0], "first"), .file(files[1], "second"), .file("other.txt", "other")]).write(to: zip)
        let archive = try await listed(zip)
        let result = try await Extraction.run(archive, selection: try paths.map { try #require(archive.entry(at: $0)) }, to: out) { _ in }
        #expect(texts(in: out) == ["first", "second"])
        #expect(result.isComplete)
    }

    /// A link that leads outside stays out. Extract says so in the capsule; these two said that all was done.
    @Test func aDropOrACopyThatLacksSomethingSaysSo() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Plugins.zip"), out = try subfolder("Out", in: folder), copies = try subfolder("Copies", in: folder)
        try ZipFixture(entries: [.file("Set/a.txt", "a"), .symlink("Set/out", to: "../../../../etc/hosts")]).write(to: zip)
        let (_, model) = try await opened(zip)
        let entry = try #require(model.archive.entry(at: "Set"))
        let title = String(localized: "Some items were not extracted.")

        try await model.extractForDrop(entry, to: out.appending(path: "Set"))
        #expect(TemporaryFolder.contents(of: out) == ["Set", "Set/a.txt"])
        #expect(model.activity?.phase == .done && model.activity?.doneTitle == title)
        model.cancelActivity()

        model.run(.copyTo(folder: copies.path), on: [entry])
        try await until("the copy") { model.activity?.phase == .done }
        #expect(TemporaryFolder.contents(of: copies) == ["Set", "Set/a.txt"])
        #expect(model.activity?.doneTitle == title)
        model.cancelActivity()
    }

    // MARK: Packing

    /// The new archive lacks what didn't come out of the old one, and nobody would know.
    @Test func extractAndRepackTellsWhatIsMissing() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Trip.zip")
        try ZipFixture(entries: [.file("a.txt", "a"), .symlink("out", to: "../../../../etc/hosts")]).write(to: zip)
        let (app, model) = try await opened(zip)
        app.extractAndRepack(model)
        try await until("the request") { app.packRequest != nil }
        let request = try #require(app.packRequest)
        #expect(request.files.map(\.path) == ["a.txt"])
        let notes = request.report(options: PackOptions()).notes
        #expect(notes.contains { $0.tone == .caution && $0.title == String(localized: "Some items were not extracted.") && $0.detail.contains("out") })
        app.packRequest = nil
    }

    /// A path can be longer than macOS takes one, when it was made folder by folder.
    @Test func whatIsTooDeepToReadStopsThePack() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let project = try subfolder("Project", in: folder), out = try subfolder("Out", in: folder)
        try Data("a".utf8).write(to: project.appending(path: "a.txt"))
        let name = String(repeating: "n", count: 200)
        var places = [Darwin.open(project.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)]
        // Nor does macOS remove by its path what's down there.
        defer {
            unlinkat(places.last!, "deep.txt", 0)
            for place in places.dropLast().reversed() { unlinkat(place, name, AT_REMOVEDIR) }
            for place in places { close(place) }
        }
        for _ in 0..<6 {
            try #require(places.last! >= 0 && mkdirat(places.last!, name, 0o755) == 0)
            places.append(openat(places.last!, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        }
        let file = openat(places.last!, "deep.txt", O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        try #require(file >= 0 && write(file, "deep", 4) == 4)
        close(file)

        let request = try await PackRequest.gather([project], exclusions: PackExclusions())
        let job = PackPlan(request: request, options: PackOptions(), password: "", overrides: [:], name: "Packed", destination: out).job()
        await #expect(throws: EngineError.self) {
            try await ArchiveCreation.run(job.items, totalBytes: job.totalBytes, attributes: job.attributes,
                                          request: job.request, named: job.name, in: out) { _ in }
        }
        #expect(TemporaryFolder.contents(of: out).isEmpty)
    }

    /// A file of someone's own that is only named like a Mac's helper file (#446), in a folder added to an archive.
    @Test func aFileNamedLikeAHelperIsAddedWithItsFolder() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Trip.zip"), docs = try subfolder("Docs", in: folder)
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: zip)
        let deep = docs.appending(path: "Deep", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: false)
        try Data("notes".utf8).write(to: docs.appending(path: "notes.txt"))
        try Data("my own".utf8).write(to: docs.appending(path: "._todo"))
        try Data("too".utf8).write(to: deep.appending(path: "._deep"))
        // What a Mac keeps about "notes.txt" on a disk that has no place for it stays out, as before.
        try Data([0, 5, 0x16, 7, 0, 2, 0, 0]).write(to: docs.appending(path: "._notes.txt"))
        let session = EditSession(base: try await ArchiveEngine.shared.list(zip), url: zip, name: "Trip.zip")
        #expect(session.add([docs], into: ""))
        let isSaved = await session.save(password: nil)
        let paths = try await ArchiveEngine.shared.list(zip).entries.map(\.path)
        #expect(isSaved && paths.sorted() == ["Docs", "Docs/._todo", "Docs/Deep", "Docs/Deep/._deep", "Docs/notes.txt", "a.txt"], "\(paths)")
        let out = try subfolder("Out", in: folder)
        _ = try await #require(SevenZip.bundled()).extract(zip, into: out) { _ in }
        #expect(try String(contentsOf: out.appending(path: "Docs/._todo"), encoding: .utf8) == "my own")
        #expect(try String(contentsOf: out.appending(path: "Docs/Deep/._deep"), encoding: .utf8) == "too")
    }
}
