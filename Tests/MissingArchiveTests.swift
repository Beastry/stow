import AppKit
import Testing
@testable import Stow

/// An open archive that somebody renames, moves, deletes or puts back.
@Suite("Archives that go away", .serialized)
@MainActor
struct MissingArchiveTests {
    private static let files: [ZipFixture.Entry] = [.file("Photos/a.txt", "a"), .file("Photos/b.txt", "bb"), .file("c.txt", "ccc")]

    private struct Bench {
        let folder: TemporaryFolder
        let url: URL
        let model: BrowserModel
        var edits: EditSession { model.levels[0].edits }

        init(_ files: [ZipFixture.Entry] = MissingArchiveTests.files) async throws {
            folder = try TemporaryFolder()
            url = folder.url.appending(path: "Harbor.zip")
            try ZipFixture(entries: files).write(to: url)
            model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
            // The bookmark is made once the archive is on show.
            try await Task.sleep(for: .milliseconds(50))
        }

        func place(_ path: String) throws -> URL {
            let place = folder.url.appending(path: path)
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            return place
        }

        func close() {
            model.isClosed = true
            folder.cleanUp()
        }
    }

    private func wait(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Never happened: \(what)", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func isSame(_ url: URL?, _ other: URL) -> Bool {
        url?.resolvingSymlinksInPath().path == other.resolvingSymlinksInPath().path
    }

    /// Everything but the name stays: the folder, the selection and what wasn't saved. The archive is
    /// read, and saved, where it is now.
    @Test(arguments: ["Harbor 2.zip", "Elsewhere/Harbor.zip", "Elsewhere/Other.zip"])
    func aRenamedOrMovedArchiveIsFollowed(to path: String) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let model = bench.model, place = try bench.place(path)
        model.open(try #require(model.archive.entry(at: "Photos")))
        model.editSession.rename("Photos/a.txt", to: "z.txt")
        model.select(["Photos/b.txt"])
        try FileManager.default.moveItem(at: bench.url, to: place)
        try await wait("the window went along") { isSame(model.archive.source?.url, place) }
        #expect(model.archive.name == place.lastPathComponent && model.editSession.name == place.lastPathComponent)
        #expect(model.missingArchiveName == nil && !model.editSession.changedOnDisk)
        #expect(model.folder == "Photos" && model.selection == ["Photos/b.txt"])
        #expect(model.visibleEntries.map(\.path) == ["Photos/b.txt", "Photos/z.txt"])
        #expect(model.editSession.canSave)
        #expect(await model.editSession.save(password: nil))
        let saved = try await ArchiveEngine.shared.list(place)
        #expect(saved.entries.contains { $0.path == "Photos/z.txt" })
        #expect(!FileManager.default.fileExists(atPath: bench.url.path))
    }

    /// And again from there, after it was followed once.
    @Test func itIsFollowedMoreThanOnce() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        var from = bench.url
        for path in ["One.zip", "Two/One.zip", "Harbor.zip"] {
            let place = try bench.place(path)
            try FileManager.default.moveItem(at: from, to: place)
            try await wait("it's at \(path)") { isSame(bench.edits.url, place) }
            try await Task.sleep(for: .milliseconds(50))
            from = place
        }
        #expect(!bench.edits.isGone && !bench.edits.changedOnDisk)
    }

    /// Most disks find a file whatever the capitals, so the old address still works.
    @Test func onlyOtherCapitalsAreANewNameToo() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        try FileManager.default.moveItem(at: bench.url, to: bench.folder.url.appending(path: "HARBOR.zip"))
        try await wait("the window has the new name") { bench.model.archive.name == "HARBOR.zip" }
        #expect(!bench.edits.changedOnDisk && !bench.edits.isGone)
    }

    /// The same goes for "ß" and "ss", which are more than other capitals.
    @Test func aNameTheDiskTakesForTheOldOneIsANewNameToo() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        for name in ["Straße.zip", "STRASSE.zip", "Strasse.zip"] {
            try FileManager.default.moveItem(at: bench.edits.url ?? bench.url, to: bench.folder.url.appending(path: name))
            try await wait("the window has the name \(name)") { bench.model.archive.name == name }
            #expect(!bench.edits.changedOnDisk && !bench.edits.isGone)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The file itself doesn't hear of that, so Stow looks when it comes to the front.
    @Test func anArchiveInAMovedFolderIsFollowedOnceStowIsBack() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let first = try bench.place("Inside/Harbor.zip")
        try FileManager.default.moveItem(at: bench.url, to: first)
        try await wait("it's in the folder") { isSame(bench.edits.url, first) }
        try await Task.sleep(for: .milliseconds(50))
        try FileManager.default.moveItem(at: bench.folder.url.appending(path: "Inside"), to: bench.folder.url.appending(path: "Renamed"))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await wait("it's in the renamed folder") { isSame(bench.edits.url, bench.folder.url.appending(path: "Renamed/Harbor.zip")) }
        #expect(!bench.edits.isGone)
    }

    /// Still in front, Stow finds out when it needs the file. Try Again reads it where it is now.
    @Test func aStepThatMissesTheArchiveFindsItForTryAgain() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let model = bench.model, first = try bench.place("Inside/Harbor.zip"), output = try bench.place("Out/x").deletingLastPathComponent()
        let settings = TestSettings(["StowExtractFolder": output.path])
        defer { settings.close() }
        try FileManager.default.moveItem(at: bench.url, to: first)
        try await wait("it's in the folder") { isSame(bench.edits.url, first) }
        try await Task.sleep(for: .milliseconds(50))
        try FileManager.default.moveItem(at: bench.folder.url.appending(path: "Inside"), to: bench.folder.url.appending(path: "Renamed"))
        model.run(.extract, on: [try #require(model.archive.entry(at: "c.txt"))])
        try await wait("the extraction failed") { if case .failed(let failure) = model.activity?.phase { failure.kind == .fileGone } else { false } }
        try await wait("it's in the renamed folder") { isSame(bench.edits.url, bench.folder.url.appending(path: "Renamed/Harbor.zip")) }
        model.follow(.tryAgain)
        try await wait("it was extracted") { model.activity?.phase == .done }
        #expect(FileManager.default.fileExists(atPath: output.appending(path: "c.txt").path))
    }

    /// The window says so by itself, keeps what it has read, and is as before once the file is back.
    @Test(arguments: [false, true])
    func aDeletedArchiveIsNamedUntilItIsBack(edited: Bool) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let model = bench.model, copy = bench.folder.url.appending(path: "Copy.zip")
        try FileManager.default.copyItem(at: bench.url, to: copy)
        if edited { model.editSession.delete(["c.txt"]) }
        let shown = model.visibleEntries.map(\.path)
        try FileManager.default.removeItem(at: bench.url)
        try await wait("the window says it's gone") { model.missingArchiveName == "Harbor.zip" }
        #expect(model.visibleEntries.map(\.path) == shown && !model.editSession.changedOnDisk && !model.editSession.showsExternalChange)
        #expect(!model.editSession.canSave && !model.editSession.canSaveCopy)
        if !edited { #expect(await model.saveArchiveComment("Hello") == EngineError(.fileGone).message) }
        if edited {
            #expect(await !model.editSession.save(password: nil))
            #expect(model.editSession.message == EngineError(.fileGone).message && model.editSession.isEdited)
        }
        // The same archive as another file, as macOS sees one whose disk was connected again.
        try FileManager.default.moveItem(at: copy, to: bench.url)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await wait("the notice is gone") { model.missingArchiveName == nil }
        #expect(!model.editSession.changedOnDisk && model.editSession.canSave == edited)
        if edited { #expect(await model.editSession.save(password: nil)) }
    }

    /// Something else under the old name isn't the archive that's on show.
    @Test func anotherFileInItsPlaceIsAChangedArchive() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        bench.edits.delete(["c.txt"])
        try FileManager.default.removeItem(at: bench.url)
        try await wait("it's gone") { bench.edits.isGone }
        try ZipFixture(entries: [.file("other.txt", "other")]).write(to: bench.url)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await wait("the notice says it changed") { bench.edits.showsExternalChange }
        #expect(!bench.edits.isGone)
    }

    /// Many apps save that way: the old file steps aside, the new one takes its name. The window stays with
    /// the name, says that the archive changed, and watches the new file from then on. Coming to the front
    /// makes Stow look at once, but not while it waits for the new file.
    @Test(arguments: [false, true], ["", "while it's aside", "afterwards"])
    func anArchiveWrittenAgainIsntFollowedToItsOldFile(edited: Bool, comesToFront: String) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        func comeToFront() { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
        if edited { bench.edits.delete(["c.txt"]) }
        try FileManager.default.moveItem(at: bench.url, to: bench.folder.url.appending(path: "Harbor.zip.old"))
        // Well within Stow's half second, also on a busy machine.
        try await Task.sleep(for: .milliseconds(40))
        if comesToFront == "while it's aside" { comeToFront() }
        try await Task.sleep(for: .milliseconds(40))
        try ZipFixture(entries: [.file("new.txt", "new")]).write(to: bench.url)
        if comesToFront == "afterwards" { comeToFront() }
        try await wait("it changed") { bench.edits.changedOnDisk }
        #expect(isSame(bench.edits.url, bench.url) && !bench.edits.isGone)
        #expect(bench.edits.showsExternalChange == edited && !bench.edits.canSave)
        try await Task.sleep(for: .milliseconds(100))
        let place = try bench.place("Elsewhere/Harbor.zip")
        try FileManager.default.moveItem(at: bench.url, to: place)
        try await wait("the new file is followed") { isSame(bench.edits.url, place) }
        if edited { #expect(bench.edits.changedOnDisk) }
        else { try await wait("it's read again there") { bench.model.archive.entry(at: "new.txt") != nil && !bench.edits.changedOnDisk } }
    }

    /// Others put the new file in its place in one step. That changes the archive at once, unless it's the
    /// same one again, and either way it's the new file that is watched.
    @Test(arguments: [false, true])
    func aFilePutInItsPlaceIsWatchedFromThenOn(isSameArchive: Bool) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        bench.edits.delete(["c.txt"])
        let new = bench.folder.url.appending(path: "New.zip")
        if isSameArchive { try FileManager.default.copyItem(at: bench.url, to: new) }
        else { try ZipFixture(entries: [.file("new.txt", "new")]).write(to: new) }
        try #require(rename(new.path, bench.url.path) == 0)
        try await Task.sleep(for: .seconds(1))
        #expect(bench.edits.changedOnDisk == !isSameArchive && bench.edits.canSave == isSameArchive && !bench.edits.isGone)
        let place = try bench.place("Elsewhere/Harbor.zip")
        try FileManager.default.moveItem(at: bench.url, to: place)
        try await wait("the new file is followed") { isSame(bench.edits.url, place) }
        #expect(bench.edits.changedOnDisk == !isSameArchive)
    }

    /// There but not to be read just then, as on a network disk that doesn't answer, says nothing about
    /// what's in it: neither that it changed, nor that a missing one is back.
    @Test(arguments: [false, true])
    func anArchiveThatCantBeReadForAMomentIsAsItWas(wasGone: Bool) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        func comeToFront() { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
        func allowReading(_ isAllowed: Bool, _ url: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: isAllowed ? 0o644 : 0], ofItemAtPath: url.path)
        }
        bench.edits.delete(["c.txt"])
        if wasGone {
            let trash = try bench.place(".Trash/Harbor.zip")
            try FileManager.default.moveItem(at: bench.url, to: trash)
            try await wait("it's gone") { bench.edits.isGone }
            try allowReading(false, trash)
            try FileManager.default.moveItem(at: trash, to: bench.url)
        } else {
            try allowReading(false, bench.url)
        }
        // Once by what the file reports, and once more by coming to the front.
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(800))
            #expect(!bench.edits.changedOnDisk && bench.edits.isGone == wasGone)
            comeToFront()
        }
        try await Task.sleep(for: .milliseconds(100))
        try allowReading(true, bench.url)
        comeToFront()
        try await wait("it's as before") { !bench.edits.isGone && bench.edits.canSave }
        #expect(!bench.edits.changedOnDisk && isSame(bench.edits.url, bench.url))
        #expect(await bench.edits.save(password: nil))
    }

    /// macOS would lead there, but whoever put it in the Trash is done with it. Put Back is another matter.
    @Test func anArchiveInTheTrashIsGoneUntilItsPutBack() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let trash = try bench.place(".Trash/Harbor.zip")
        try FileManager.default.moveItem(at: bench.url, to: trash)
        try await wait("it's gone") { bench.edits.isGone }
        #expect(isSame(bench.edits.url, bench.url))
        try FileManager.default.moveItem(at: trash, to: bench.url)
        try await wait("it's back") { !bench.edits.isGone }
        #expect(!bench.edits.changedOnDisk)
    }

    /// An archive inside is Stow's own copy, which stays readable; the notice is about the one around it.
    @Test func theOuterArchiveIsNamedWhileAnInnerOneIsOnShow() async throws {
        let inner = try TemporaryFolder()
        defer { inner.cleanUp() }
        let file = inner.url.appending(path: "inner.zip")
        try ZipFixture(entries: [.file("deep.txt", "deep")]).write(to: file)
        let bench = try await Bench([.init(name: "inner.zip", data: try Data(contentsOf: file), mode: 0o100644), .file("c.txt", "c")])
        defer { bench.close() }
        let model = bench.model
        model.openInside(try #require(model.archive.entry(at: "inner.zip")))
        try await wait("the inner archive is open") { model.levels.count == 2 }
        try FileManager.default.removeItem(at: bench.url)
        try await wait("the outer one is named") { model.missingArchiveName == "Harbor.zip" }
        #expect(!model.editSession.isGone && model.archive.entry(at: "deep.txt") != nil)
    }

    /// Access that a bookmark gave is given back: at the next move, or with the window.
    @Test func accessToAFollowedArchiveIsBalanced() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        var place = bench.url, open: [String] = [], most = 0
        let bookmarks = FolderAccess.Bookmarks(resolve: { _ in (place, false) }, create: { Data($0.path.utf8) },
                                               start: { open.append($0.lastPathComponent); most = max(most, open.count); return true },
                                               stop: { url in if let index = open.lastIndex(of: url.lastPathComponent) { open.remove(at: index) } })
        var session: EditSession? = EditSession(base: bench.edits.base, url: bench.url, bookmarks: bookmarks)
        for name in ["One.zip", "Two.zip"] {
            try await Task.sleep(for: .milliseconds(50))
            let from = place
            place = bench.folder.url.appending(path: name)
            try FileManager.default.moveItem(at: from, to: place)
            try await wait("it's called \(name)") { session?.name == name }
            #expect(open == [name])
        }
        // One that can't be read there isn't held on to.
        try FileManager.default.removeItem(at: place)
        try await wait("it's gone") { session?.isGone == true }
        #expect(open == ["Two.zip"])
        session = nil
        #expect(open.isEmpty && most == 2)
    }
}
