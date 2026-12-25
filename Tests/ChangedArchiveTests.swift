import AppKit
import Testing
@testable import Stow

/// An open archive that another app writes again while nothing in it is unsaved.
@Suite("Archives that change on disk", .serialized)
@MainActor
struct ChangedArchiveTests {
    private static let files: [ZipFixture.Entry] = [
        .file("Notes/a.txt", "a"), .file("Notes/b.txt", "bb"), .file("Photos/Trip/x.txt", "x"), .file("Photos/y.txt", "y"), .file("c.txt", "ccc"),
    ]
    /// `Photos/Trip` is gone, `b.txt` too; the rest is there, and more.
    private static let next: [ZipFixture.Entry] = [
        .file("Notes/a.txt", "another a"), .file("Notes/new.txt", "new"), .file("Photos/y.txt", "y"), .file("c.txt", "ccc"), .file("d.txt", "dddd"),
    ]

    private final class Bench {
        let folder: TemporaryFolder
        let url: URL
        let model: BrowserModel
        var edits: EditSession { model.levels[0].edits }

        init(_ files: [ZipFixture.Entry] = ChangedArchiveTests.files, through link: Bool = false) async throws {
            folder = try TemporaryFolder()
            url = folder.url.appending(path: "Harbor.zip")
            try ZipFixture(entries: files).write(to: url)
            let opened = link ? folder.url.appending(path: "Link.zip") : url
            if link { try FileManager.default.createSymbolicLink(at: opened, withDestinationURL: url) }
            model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(opened), url: opened),
                                 notes: UserDefaults(suiteName: "ChangedArchiveTests-\(UUID().uuidString)")!)
            model.viewMode = .list
            try await Task.sleep(for: .milliseconds(50))
        }

        func write(_ files: [ZipFixture.Entry], _ way: Way = .inItsPlace) async throws {
            let new = folder.url.appending(path: "New-\(UUID().uuidString).zip")
            try ZipFixture(entries: files).write(to: new)
            try await put(new, way)
        }

        func put(_ new: URL, _ way: Way = .inItsPlace) async throws {
            switch way {
            case .inItsPlace:
                try #require(rename(new.path, url.path) == 0)
            case .over:
                try Data(contentsOf: new).write(to: url)
            case .afterMovingItAside:
                try FileManager.default.moveItem(at: url, to: folder.url.appending(path: "Harbor.zip.old"))
                try await Task.sleep(for: .milliseconds(60))
                try FileManager.default.moveItem(at: new, to: url)
            }
        }

        func close() {
            model.cancelTransfers()
            folder.cleanUp()
        }
    }

    enum Way: CaseIterable { case inItsPlace, over, afterMovingItAside }

    private func wait(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Never happened: \(what)", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func paths(_ model: BrowserModel) -> [String] { model.visibleEntries.map(\.path) }

    /// Long enough for Stow to have read it, had it wanted to.
    private func giveItTime() async throws { try await Task.sleep(for: .seconds(2.5)) }

    /// The new files are there without a word, and the window is where it was: the order, the folder open in
    /// place and what's selected. What it says about a file is about the new one.
    @Test(arguments: Way.allCases)
    func itIsReadAgainWithoutAWord(_ way: Way) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let model = bench.model
        model.sortList(by: ListSort(.name, .reverse))
        model.setOpenInPlace(true, [try #require(model.archive.entry(at: "Notes"))])
        #expect(paths(model) == ["Photos", "Notes", "Notes/b.txt", "Notes/a.txt", "c.txt"])
        model.select(["Notes/a.txt", "Notes/b.txt"])
        model.showSignatureForDemo(.unsigned, for: "c.txt")
        try await bench.write(Self.next, way)
        try await wait("the new files show") { model.archive.entry(at: "d.txt") != nil }
        #expect(paths(model) == ["Photos", "Notes", "Notes/new.txt", "Notes/a.txt", "d.txt", "c.txt"])
        #expect(model.selection == ["Notes/a.txt"] && model.cursor == "Notes/a.txt" && model.anchor == "Notes/a.txt")
        #expect(!bench.edits.changedOnDisk && !bench.edits.showsExternalChange && bench.edits.message == nil)
        #expect(model.signatures.isEmpty)
        let entry = try #require(model.archive.entry(at: "Notes/a.txt"))
        let preview = try await model.previews.file(for: entry, in: model.archive)
        #expect(try String(contentsOf: preview, encoding: .utf8) == "another a")
        // It can be changed and saved, and the next change is noticed too.
        bench.edits.delete(["d.txt"])
        #expect(await bench.edits.save(password: nil))
        try await bench.write(Self.files, way == .over ? .over : .inItsPlace)
        try await wait("the first files show again") { model.archive.entry(at: "Notes/b.txt") != nil }
    }

    /// Icons, Columns and Back, which the folder that went may be in.
    @Test(arguments: [BrowserModel.ViewMode.grid, .columns])
    func aFolderThatWentGivesWayToTheOneAboveIt(view: BrowserModel.ViewMode) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let model = bench.model
        model.viewMode = view
        model.navigate(to: "Photos/Trip")
        model.navigate(to: "Notes")
        model.goBack()
        model.select(["Photos/Trip/x.txt"])
        try await bench.write(Self.next)
        try await wait("the new files show") { model.archive.entry(at: "d.txt") != nil }
        #expect(model.folder == "Photos" && paths(model) == ["Photos/y.txt"] && model.selection.isEmpty)
        model.goForward()
        #expect(model.folder == "Notes" && paths(model) == ["Notes/a.txt", "Notes/new.txt"])
    }

    enum Occupation: CaseIterable { case search, rename, runningStep, innerArchive, namesEncoding }

    /// Nobody loses what they're in the middle of. Once they're done, the new files show.
    @Test(arguments: Occupation.allCases)
    func itWaitsUntilNobodyIsInTheMiddleOfSomething(_ occupation: Occupation) async throws {
        let inner = ZipFixture(entries: [.file("inside.txt", "inside")])
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let innerURL = folder.url.appending(path: "Inner.zip")
        try inner.write(to: innerURL)
        let bench = try await Bench(Self.files + [.init(name: "Inner.zip", data: Data(contentsOf: innerURL), mode: 0o100644)])
        defer { bench.close() }
        let model = bench.model
        switch occupation {
        case .search:
            model.query = "b.txt"
            try await wait("the result shows") { paths(model) == ["Notes/b.txt"] }
            model.select(["Notes/b.txt"])
        case .rename: model.beginRename(try #require(model.archive.entry(at: "c.txt")))
        case .runningStep: model.transferTasks[UUID()] = Task {}
        case .innerArchive:
            model.openInside(try #require(model.archive.entry(at: "Inner.zip")))
            try await wait("the inner archive shows") { model.levels.count == 2 }
        case .namesEncoding: model.isChoosingEncoding = true
        }
        let shown = paths(model), selection = model.selection, before = model.levels[0].archive.id
        try await bench.write(Self.next)
        try await wait("Stow noticed") { bench.edits.changedOnDisk }
        try await giveItTime()
        #expect(model.levels[0].archive.id == before && paths(model) == shown && model.selection == selection)
        #expect(!bench.edits.showsExternalChange)
        switch occupation {
        case .search:
            #expect(model.query == "b.txt")
            model.query = ""
        case .rename:
            #expect(model.renamingPath == "c.txt")
            model.renamingPath = nil
        case .runningStep: model.transferTasks = [:]
        case .innerArchive:
            #expect(paths(model) == ["inside.txt"])
            model.goUp()
        case .namesEncoding: model.isChoosingEncoding = false
        }
        try await wait("the new files show") { model.archive.entry(at: "d.txt") != nil }
        #expect(paths(model) == ["Notes", "Photos", "c.txt", "d.txt"] && !bench.edits.changedOnDisk)
    }

    enum Trouble: CaseIterable { case empty, noArchive, cutShort, locked }

    /// What was read before stays, and a bar says why, until there's something to read again.
    @Test(arguments: Trouble.allCases)
    func whatCantBeReadLeavesTheFilesAsTheyAre(_ trouble: Trouble) async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let model = bench.model, shown = paths(model), new = bench.folder.url.appending(path: "New.zip")
        model.select(["c.txt"])
        switch trouble {
        case .empty: try Data().write(to: new)
        case .noArchive: try Data("These are just some words.".utf8).write(to: new)
        case .cutShort: try Data(contentsOf: bench.url).dropLast(60).write(to: new)
        case .locked: try lock(new, in: bench.folder.url)
        }
        try await bench.put(new)
        try await wait("the bar shows") { bench.edits.showsExternalChange }
        #expect(paths(model) == shown && model.selection == ["c.txt"])
        #expect(bench.edits.unreadable?.needsPassword == (trouble == .locked) && bench.edits.message == nil)
        #expect(!bench.edits.canSave && !bench.edits.isEdited)
        if trouble == .locked {
            // Reload asks for the password.
            var asked = 0
            model.passwords = PasswordHook { _, _ in asked += 1; return "swordfish" }
            #expect(await model.reloadArchive())
            #expect(asked == 1 && paths(model) == ["secret.txt"] && !bench.edits.showsExternalChange)
        } else {
            #expect(await !model.reloadArchive())
            #expect(bench.edits.message != nil && paths(model) == shown && bench.edits.showsExternalChange)
            bench.edits.message = nil
        }
        try await bench.write(Self.next)
        try await wait("the new files show") { model.archive.entry(at: "d.txt") != nil }
        #expect(!bench.edits.showsExternalChange && bench.edits.unreadable == nil)
        // Unlocked now: a file added later isn't to be locked with the old password.
        #expect(model.level.password == nil && model.archive.source?.password == nil)
    }

    private func lock(_ archive: URL, in folder: URL) throws {
        try Data("secret".utf8).write(to: folder.appending(path: "secret.txt"))
        let process = Process()
        process.executableURL = SevenZip.bundled()!.executable
        process.arguments = ["a", "-t7z", "-bso0", "-bsp0", "-pswordfish", "-mhe=on", archive.path, "secret.txt"]
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    /// A slow app writes it bit by bit. That isn't a broken archive, and it's read once.
    @Test func anArchiveThatIsStillBeingWrittenIsLeftAlone() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let new = bench.folder.url.appending(path: "New.zip"), before = bench.model.archive.id
        try ZipFixture(entries: Self.next).write(to: new)
        let bytes = try Data(contentsOf: new), step = bytes.count / 10 + 1
        let file = try FileHandle(forWritingTo: bench.url)
        try file.truncate(atOffset: 0)
        for start in stride(from: 0, to: bytes.count, by: step) {
            try file.write(contentsOf: bytes[start..<min(bytes.count, start + step)])
            try await Task.sleep(for: .milliseconds(200))
            #expect(bench.edits.unreadable == nil && bench.model.archive.id == before)
        }
        try file.close()
        try await wait("the new files show") { bench.model.archive.entry(at: "d.txt") != nil }
    }

    /// With edits, only the person knows. Undone ones can still come back, so they count until they're given up.
    @Test func editsAndUndoneOnesAreNeverTaken() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let model = bench.model, undo = model.editingUndoManager
        model.editSession.delete(["c.txt"])
        try await bench.write(Self.next)
        try await wait("the bar shows") { bench.edits.showsExternalChange }
        undo.undo()
        #expect(!bench.edits.isEdited)
        try await giveItTime()
        #expect(bench.edits.showsExternalChange && model.archive.entry(at: "d.txt") == nil)
        undo.redo()
        #expect(bench.edits.isEdited && model.archive.entry(at: "c.txt") == nil)
        model.editSession.discardChanges()
        try await wait("the new files show") { model.archive.entry(at: "d.txt") != nil && model.archive.entry(at: "c.txt") != nil }
        #expect(!bench.edits.showsExternalChange && !undo.canUndo && !undo.canRedo)
    }

    /// Through a link it's the file it leads to that is read, and that gets the comment.
    @Test func aLinkToTheArchive() async throws {
        let bench = try await Bench(through: true)
        defer { bench.close() }
        let model = bench.model, link = try #require(model.archive.source?.url)
        #expect(link.lastPathComponent == "Link.zip")
        #expect(await model.saveArchiveComment("Hello") == nil)
        #expect(model.archive.comment == "Hello" && ZipComment.read(atPath: bench.url.path) == Data("Hello".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == bench.url.path)
        try await Task.sleep(for: .milliseconds(700))
        #expect(!bench.edits.changedOnDisk)
        try await bench.write(Self.next, .over)
        try await wait("the new files show") { model.archive.entry(at: "d.txt") != nil }
        #expect(model.archive.comment == nil && model.archive.source?.url == link)
    }

    /// A model nobody holds any more isn't kept by its wait.
    @Test func aClosedWindowDoesntWait() async throws {
        weak var model: BrowserModel?
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        do {
            let bench = try await Bench()
            model = bench.model
            bench.model.query = "a"
            try await bench.write(Self.next)
            try await wait("Stow noticed") { bench.edits.changedOnDisk }
            try await giveItTime()
            bench.close()
        }
        try await wait("the model is gone") { model == nil }
    }

    // MARK: In a window

    private func list(_ names: [String], to url: URL) async throws -> Archive {
        let new = url.deletingLastPathComponent().appending(path: "New.zip")
        try ZipFixture(entries: names.map { .file($0, $0) }).write(to: new)
        try #require(rename(new.path, url.path) == 0)
        return Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
    }

    /// Files that came in above leave the ones on show where they are. At the very top, the new ones show.
    @Test(arguments: ["list", "grid", "glance"], [true, false])
    func theFilesStayWhereTheyAreOnScreen(view: String, scrolled: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "Long.zip"), items = (0..<400).map { "Item \($0).txt" }
        let browsing = try await BrowsingWindow(try await list(items, to: url), in: view == "grid" ? .grid : view == "list" ? .list : .glanceList)
        defer { browsing.close() }
        let model = browsing.model, window = browsing.window
        model.sortList(by: .standard)
        model.select(["Item 1.txt"])
        for _ in 0..<4 { try await window.settle() }
        let scroll = try browsing.files(), start = scroll.contentView.bounds.minY
        if scrolled {
            // Within a row, as after a turn of the wheel.
            let height = view == "grid" ? scroll.documentView!.frame.height / 3 : browsing.table!.rect(ofRow: 200).minY + 9
            scroll.contentView.scroll(to: NSPoint(x: 0, y: height))
            scroll.reflectScrolledClipView(scroll.contentView)
            for _ in 0..<4 { try await window.settle() }
        }
        // The inspector lies over the scrolling area, so its width doesn't say how many icons a row has.
        let metrics = GridMetrics(width: scroll.bounds.width), rowHeight = metrics.tileHeight + metrics.spacing, columns = model.gridColumns
        /// How far down in the window a file is.
        func y(of path: String) throws -> CGFloat {
            let index = try #require(model.position(of: path)), top = try browsing.offset()
            return (browsing.table?.rect(ofRow: index).minY ?? metrics.inset + CGFloat(index / columns) * rowHeight) - top
        }
        /// The icons in the first row below the path.
        func firstRow() -> [String] {
            let row = Int((scroll.contentView.bounds.minY + scroll.contentInsets.top - metrics.inset + 1) / rowHeight)
            return model.visibleEntries.dropFirst(row * columns).prefix(columns).map(\.path)
        }
        /// One in the middle of what's in view.
        let middle = scroll.contentView.bounds.midY
        let index = browsing.table?.row(at: NSPoint(x: 5, y: middle)) ?? Int((middle - metrics.inset) / rowHeight) * columns
        let seen = model.visibleEntries[index].path, before = try y(of: seen), first = firstRow().first
        _ = try await list(items.filter { $0 != "Item 7.txt" } + (0..<24).map { "A \($0).txt" }, to: url)
        try await window.wait("the new files show") { model.archive.entry(at: "A 3.txt") != nil }
        for _ in 0..<8 { try await window.settle() }
        try await Task.sleep(for: .milliseconds(300))
        if scrolled {
            let after = try y(of: seen)
            // Icons go by rows: the first one below the path is still in the first row, which now shows whole.
            #expect(abs(after - before) <= (view == "grid" ? rowHeight : 1))
            if view == "grid" { #expect(firstRow().contains(try #require(first))) }
        } else {
            let offset = try browsing.offset()
            #expect(model.visibleEntries.first?.path == "A 0.txt" && abs(offset - start) <= 1)
        }
        #expect(model.selection == ["Item 1.txt"] && window.isHeld)
    }
}
