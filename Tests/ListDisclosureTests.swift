import AppKit
import SwiftUI
import Testing
@testable import Stow

private func listed(_ paths: [String], helpers: [String] = []) -> Archive {
    func entry(_ path: String, helper: Bool) -> ArchiveEntry {
        ArchiveEntry(path: path, isFolder: path.hasSuffix(".app"), size: 1, packedSize: 1,
                     modified: Date(timeIntervalSince1970: 1_800_000_000), isHelper: helper)
    }
    return Archive(name: "Tree.zip", format: .zip, files: paths.map { entry($0, helper: false) },
                   helpers: helpers.map { entry($0, helper: true) })
}

/// Folders opened under their own row in the Browser's and Glance's lists (#450).
@MainActor
@Suite("Folders open in place", .serialized)
struct ListDisclosureTests {
    private func browser(_ archive: Archive? = nil, mode: BrowserModel.ViewMode = .list) -> BrowserModel {
        let model = BrowserModel(archive: archive ?? listed([
            "Docs/Drafts/one.txt", "Docs/Drafts/two.txt", "Docs/plan.txt", "Photos/pier.jpg", "Photos/rope.jpg", "read me.txt",
        ]))
        model.viewMode = mode
        return model
    }

    private func open(_ paths: String..., in model: BrowserModel) {
        for path in paths { model.setOpenInPlace(true, [model.archive.entry(at: path)!]) }
    }

    private func close(_ path: String, in model: BrowserModel) {
        model.setOpenInPlace(false, [model.archive.entry(at: path)!])
    }

    private func paths(_ model: BrowserModel) -> [String] { model.visibleEntries.map(\.path) }

    // MARK: Rows

    @Test func anOpenFolderPutsItsRowsUnderItsOwn() throws {
        let model = browser()
        #expect(paths(model) == ["Docs", "Photos", "read me.txt"])
        open("Docs", in: model)
        #expect(paths(model) == ["Docs", "Docs/Drafts", "Docs/plan.txt", "Photos", "read me.txt"])
        open("Docs/Drafts", "Photos", in: model)
        #expect(paths(model) == ["Docs", "Docs/Drafts", "Docs/Drafts/one.txt", "Docs/Drafts/two.txt", "Docs/plan.txt",
                                 "Photos", "Photos/pier.jpg", "Photos/rope.jpg", "read me.txt"])
        #expect(model.visibleEntries.map(model.depth(of:)) == [0, 1, 2, 2, 1, 0, 1, 1, 0])
        #expect(Set(paths(model)).count == model.visibleEntries.count)
        for (row, entry) in model.visibleEntries.enumerated() { #expect(model.position(of: entry.id) == row) }

        // Closing the outer folder keeps the inner one's state for next time.
        close("Docs", in: model)
        #expect(paths(model) == ["Docs", "Photos", "Photos/pier.jpg", "Photos/rope.jpg", "read me.txt"])
        open("Docs", in: model)
        #expect(paths(model).contains("Docs/Drafts/one.txt"))
    }

    @Test func openingAFolderStillGoesIntoIt() throws {
        let model = browser()
        open("Docs", "Docs/Drafts", in: model)
        model.open(try #require(model.archive.entry(at: "Docs")))
        #expect(model.folder == "Docs")
        // Depth counts from the folder on show, and what's open inside it stays open.
        #expect(paths(model) == ["Docs/Drafts", "Docs/Drafts/one.txt", "Docs/Drafts/two.txt", "Docs/plan.txt"])
        #expect(model.visibleEntries.map(model.depth(of:)) == [0, 1, 1, 0])
        model.goUp()
        #expect(model.folder == "" && model.selection == ["Docs"])
        #expect(paths(model).contains("Docs/Drafts/two.txt"))
    }

    @Test func onlyFoldersWithSomethingToShowOpen() throws {
        let model = browser(listed(["Harbor.app", "Harbor.app/Contents/Info.plist", "inner.zip", "Docs/a.txt"],
                                   helpers: ["Docs/.DS_Store", "Only Helpers/.DS_Store"]))
        func can(_ path: String) throws -> Bool { model.canOpenInPlace(try #require(model.archive.entry(at: path))) }
        #expect(try can("Docs"))
        #expect(try !can("Harbor.app") && !can("inner.zip") && !can("Docs/a.txt"))
        #expect(try !can("Only Helpers"))
        open("Harbor.app", "inner.zip", in: model)
        #expect(!paths(model).contains("Harbor.app/Contents"))
        model.showHelperItems = true
        #expect(try can("Only Helpers"))
    }

    @Test func hiddenHelpersStayHiddenInsideAnOpenFolderAndAreCounted() {
        let model = browser(listed(["Docs/a.txt", "b.txt"], helpers: ["Docs/.DS_Store", ".DS_Store"]))
        #expect(model.helperItemCount == 1)
        open("Docs", in: model)
        #expect(paths(model) == ["Docs", "Docs/a.txt", "b.txt"])
        #expect(model.helperItemCount == 2)
        model.showHelperItems = true
        #expect(paths(model) == ["Docs", "Docs/.DS_Store", "Docs/a.txt", ".DS_Store", "b.txt"])
    }

    // MARK: Selection

    @Test func rangesAndSelectAllFollowTheRowsOnShow() throws {
        let model = browser()
        open("Docs", in: model)
        model.click(try #require(model.archive.entry(at: "Docs/Drafts")), modifiers: [])
        model.click(try #require(model.archive.entry(at: "Photos")), modifiers: .shift)
        #expect(model.selection == ["Docs/Drafts", "Docs/plan.txt", "Photos"])
        model.click(try #require(model.archive.entry(at: "Docs/plan.txt")), modifiers: .command)
        #expect(model.selection == ["Docs/Drafts", "Photos"])
        model.selectAll()
        #expect(model.selection == Set(paths(model)) && model.selection.count == 5)
    }

    @Test func closingAFolderMovesASelectionInsideItToTheFolder() {
        let model = browser()
        open("Docs", "Docs/Drafts", in: model)
        model.select(["Docs/Drafts/one.txt", "Docs/plan.txt"])
        close("Docs/Drafts", in: model)
        // Something else is still selected on show, so nothing is added to it.
        #expect(model.selection == ["Docs/plan.txt"])
        open("Docs/Drafts", in: model)
        model.select(["Docs/Drafts/one.txt", "Docs/Drafts/two.txt"])
        close("Docs", in: model)
        #expect(model.selection == ["Docs"])
        #expect(model.cursor == "Docs" && model.anchor == "Docs")
        // The keyboard goes on from there.
        model.move(.down)
        #expect(model.selection == ["Photos"])
    }

    @Test func closingAFolderKeepsAnUnrelatedSelectionAndStopsARenameInside() throws {
        let model = browser()
        open("Docs", in: model)
        model.select(["read me.txt"])
        model.beginRename(try #require(model.archive.entry(at: "Docs/plan.txt")))
        #expect(model.renamingPath == "Docs/plan.txt")
        close("Docs", in: model)
        #expect(model.selection == ["read me.txt"])
        #expect(model.renamingPath == nil)
    }

    // MARK: Keyboard

    @Test func rightOpensAndStepsInLeftClosesAndStepsOut() {
        let model = browser()
        model.select(["Docs"])
        #expect(model.disclose(.right) && paths(model).contains("Docs/plan.txt") && model.selection == ["Docs"])
        #expect(model.disclose(.right) && model.selection == ["Docs/Drafts"])
        #expect(model.disclose(.right) && model.disclose(.right) && model.selection == ["Docs/Drafts/one.txt"])
        // A file has nothing to open.
        #expect(!model.disclose(.right))
        #expect(model.disclose(.left) && model.selection == ["Docs/Drafts"])
        #expect(model.disclose(.left) && !paths(model).contains("Docs/Drafts/one.txt") && model.selection == ["Docs/Drafts"])
        #expect(model.disclose(.left) && model.selection == ["Docs"])
        #expect(model.disclose(.left) && paths(model) == ["Docs", "Photos", "read me.txt"])
        #expect(!model.disclose(.left))
    }

    @Test func arrowsWorkOnEverySelectedFolder() {
        let model = browser()
        model.select(["Docs", "Photos", "read me.txt"])
        #expect(model.disclose(.right))
        #expect(paths(model).count == 7 && model.selection == ["Docs", "Photos", "read me.txt"])
        // Several are open: there's no one place to step into.
        #expect(!model.disclose(.right))
        #expect(model.disclose(.left) && paths(model).count == 3)
    }

    // MARK: Search and other views

    @Test func searchResultsAreMatchesNotATree() async throws {
        let model = browser()
        open("Docs", in: model)
        model.query = "plan"
        try await wait { self.paths(model) == ["Docs/plan.txt"] }
        // The folder it's in isn't invented as a match, and nothing opens or is indented.
        #expect(!model.opensFoldersInPlace)
        #expect(model.visibleEntries.map(model.depth(of:)) == [0])
        model.query = "docs"
        try await wait { model.visibleEntries.contains { $0.path == "Docs" } }
        model.select(["Docs"])
        #expect(!model.disclose(.right))
        model.query = ""
        #expect(paths(model) == ["Docs", "Docs/Drafts", "Docs/plan.txt", "Photos", "read me.txt"])
    }

    @Test func iconsShowOneFolderAndSelectTheOneTheRowWasIn() {
        let model = browser()
        open("Docs", "Docs/Drafts", in: model)
        model.select(["Docs/Drafts/one.txt"])
        model.viewMode = .grid
        #expect(paths(model) == ["Docs", "Photos", "read me.txt"])
        #expect(model.selection == ["Docs"])
        model.viewMode = .list
        #expect(paths(model).contains("Docs/Drafts/one.txt"))
    }

    @Test func columnsGoToTheRowThatWasSelected() {
        let model = browser()
        open("Docs", "Docs/Drafts", in: model)
        model.select(["Docs/Drafts/one.txt"])
        model.viewMode = .columns
        #expect(model.folder == "Docs/Drafts" && model.selection == ["Docs/Drafts/one.txt"])

        let folders = browser()
        open("Docs", in: folders)
        folders.select(["Docs/Drafts", "Docs/plan.txt"])
        folders.viewMode = .columns
        #expect(folders.folder == "Docs" && folders.selection == ["Docs/Drafts", "Docs/plan.txt"])
    }

    /// A selected folder shows its contents in the next column at once, without another click.
    @Test func columnsOpenTheFolderThatWasSelected() {
        for view in [BrowserModel.ViewMode.grid, .list] {
            let model = browser()
            model.viewMode = view
            model.select(["Docs"])
            model.viewMode = .columns
            #expect(model.folder == "Docs" && model.selection == ["Docs"])
        }
        let model = browser()
        model.select(["read me.txt"])
        model.viewMode = .columns
        #expect(model.folder == "" && model.selection == ["read me.txt"])
    }

    /// One window's archive, so Glance has the same folders open; its own view still decides
    /// whether it shows rows at all.
    @Test func glanceSharesTheOpenFoldersButKeepsItsOwnView() {
        let model = browser()
        model.glanceViewMode = .list
        open("Docs", in: model)
        let app = AppState()
        app.browser = model
        app.glance.presentsWindow = false
        app.glance.closeMainWindow = {}
        app.glance.openMainWindow = {}
        app.glance.collapse(near: .zero, animated: false)
        #expect(model.isInGlance && paths(model).count == 5)
        model.select(["Docs/plan.txt"])
        model.glanceViewMode = .icons
        #expect(paths(model).count == 3 && model.selection == ["Docs"])
        #expect(model.viewMode == .list)
        model.glanceViewMode = .list
        close("Docs", in: model)
        app.glance.expand(byKeyboard: true)
        #expect(!model.isInGlance && paths(model).count == 3)

        // The next archive opened into Glance is in Glance from the start.
        app.glance.collapse(near: .zero, animated: false)
        let next = browser(mode: .grid)
        next.glanceViewMode = .list
        app.browser = next
        #expect(next.opensFoldersInPlace)
        // Another window's archive has its own.
        open("Photos", in: next)
        #expect(!paths(model).contains("Photos/pier.jpg"))
    }

    // MARK: Edits

    @Test func openFoldersFollowRenamesAndComeBackWithUndo() throws {
        let model = browser()
        open("Docs", "Docs/Drafts", in: model)
        model.select(["Docs/Drafts/one.txt"])
        model.editSession.rename("Docs", to: "Papers")
        #expect(paths(model).prefix(3) == ["Papers", "Papers/Drafts", "Papers/Drafts/one.txt"])
        #expect(model.selection == ["Papers/Drafts/one.txt"])
        model.editingUndoManager.undo()
        #expect(paths(model).prefix(3) == ["Docs", "Docs/Drafts", "Docs/Drafts/one.txt"])
        model.editingUndoManager.redo()
        #expect(paths(model).contains("Papers/Drafts/two.txt"))
        model.editSession.delete(["Papers"])
        #expect(paths(model) == ["Photos", "read me.txt"])
        model.editingUndoManager.undo()
        #expect(paths(model).contains("Papers/Drafts/two.txt"))
    }

    @Test func openFoldersOutliveTheListingComingIn() {
        let partial = listed(["Docs/plan.txt", "read me.txt"])
        let model = BrowserModel(archive: partial, isListing: true)
        model.viewMode = .list
        open("Docs", in: model)
        model.select(["Docs/plan.txt"])
        model.applyListing(listed(["Docs/plan.txt", "Docs/Drafts/one.txt", "read me.txt"]), complete: true)
        #expect(paths(model) == ["Docs", "Docs/Drafts", "Docs/plan.txt", "read me.txt"])
        #expect(model.selection == ["Docs/plan.txt"])
    }

    @Test(.enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
    func openFoldersOutliveSaveAndReload() async throws {
        let fixture = try await RealArchive()
        defer { fixture.cleanUp() }
        let model = fixture.model
        open("Docs", "Docs/Drafts", in: model)
        model.editSession.rename("Docs/plan.txt", to: "agreed.txt")
        #expect(await model.saveEdits())
        #expect(!model.editSession.isEdited)
        #expect(paths(model) == ["Docs", "Docs/Drafts", "Docs/Drafts/one.txt", "Docs/agreed.txt", "read me.txt"])

        // The file changes under it: one open folder is gone, the other is still open.
        try ZipFixture(entries: [.file("Docs/agreed.txt", "a"), .file("new.txt", "n")]).write(to: fixture.url)
        #expect(await model.reloadArchive())
        #expect(paths(model) == ["Docs", "Docs/agreed.txt", "new.txt"])
    }

    @Test func filesAddedToAnOpenFolderAreSelectedThere() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "added.txt")
        try Data("added".utf8).write(to: file)
        let model = browser()
        open("Docs", in: model)
        #expect(model.stageImport([file], into: "Docs", level: model.level, resolution: .keepBoth))
        #expect(paths(model).contains("Docs/added.txt"))
        #expect(model.selection == ["Docs/added.txt"])
        // A closed folder takes them without showing them, so the selection stays where it was.
        #expect(model.stageImport([file], into: "Photos", level: model.level, resolution: .keepBoth))
        #expect(model.selection == ["Docs/added.txt"])
    }

    // MARK: A folder and something in it

    @Test func aFolderAndItsOwnFileAreOneThingToActOn() throws {
        let model = browser()
        open("Docs", "Docs/Drafts", in: model)
        model.select(["Docs", "Docs/Drafts", "Docs/Drafts/one.txt", "read me.txt"])
        #expect(model.actionEntries.map(\.path) == ["Docs", "read me.txt"])
        #expect(DragOutController.draggable(model.selectedEntries).map(\.path) == ["Docs", "read me.txt"])
        #expect(model.isInsideSelectedFolder(try #require(model.archive.entry(at: "Docs/Drafts/one.txt"))))
        #expect(!model.isInsideSelectedFolder(try #require(model.archive.entry(at: "Docs"))))
        model.editSession.delete(Array(model.selection))
        guard case .delete(let deleted) = try #require(model.editSession.operations.last) else { Issue.record("not a delete"); return }
        #expect(Set(deleted) == ["Docs", "read me.txt"])
        #expect(model.editSession.operations.count == 1)
        // A name that only starts the same isn't inside.
        #expect(!PathParts.isInside("Docs/plan.txt", anyOf: ["Doc"]))
    }

    @Test(.enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
    func aFolderAndItsOwnFileAreExtractedOnce() async throws {
        let fixture = try await RealArchive()
        defer { fixture.cleanUp() }
        let model = fixture.model
        open("Docs", in: model)
        model.select(["Docs", "Docs/plan.txt", "read me.txt"])
        let destination = fixture.folder.url.appending(path: "Out")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let result = try await Extraction.run(model.archive, selection: model.selectedEntries, to: destination,
                                              options: Extraction.Options()) { _ in }
        #expect(result.placed.map(\.lastPathComponent).sorted() == ["Docs", "read me.txt"])
        let files = FileManager.default.enumerator(atPath: destination.path)?.compactMap { $0 as? String } ?? []
        #expect(Set(files) == ["Docs", "Docs/plan.txt", "Docs/Drafts", "Docs/Drafts/one.txt", "read me.txt"])
    }

    // MARK: Size

    @Test func aHundredThousandEntriesOnlyCostTheFoldersThatAreOpen() {
        let model = browser(listed((0..<100_000).map { "Folder \($0 / 200)/Item \($0).txt" }))
        #expect(model.visibleEntries.count == 500)
        let small = ContinuousClock().measure { open("Folder 0", in: model) }
        #expect(model.visibleEntries.count == 700)
        #expect(small < .milliseconds(250), "one folder took \(small)")
        let all = model.archive.children(of: "")
        let every = ContinuousClock().measure { model.setOpenInPlace(true, all) }
        #expect(model.visibleEntries.count == 100_500)
        model.selectAll()
        let once = ContinuousClock().measure { #expect(model.actionEntries.count == 500) }
        let closing = ContinuousClock().measure { model.setOpenInPlace(false, all) }
        #expect(model.selection.count == 500)
        #expect(every < .seconds(10) && once < .seconds(5) && closing < .seconds(5))
    }

    // MARK: In the tables

    @Test(arguments: [false, true])
    func theChevronOpensItsFolderAndLeavesTheSelection(inGlance: Bool) async throws {
        let model = browser()
        let hosted = Hosted(model, inGlance: inGlance)
        defer { hosted.close() }
        var table = try await hosted.table()
        model.select(["Photos", "read me.txt"])
        try await hosted.settle()
        let chevron = try hosted.chevron(row: 0, depth: 0, in: table)
        try await hosted.click(chevron)
        try await wait { model.visibleEntries.count == 5 }
        table = try await hosted.table()
        #expect(table.numberOfRows == 5)
        try await hosted.settle()
        #expect(model.selection == ["Photos", "read me.txt"])
        // One level in, the chevron is one step further along.
        try await hosted.click(try hosted.chevron(row: 1, depth: 1, in: table))
        try await wait { model.visibleEntries.count == 7 }
        table = try await hosted.table()
        // A selected folder's own chevron isn't a click on its row, so the others stay selected.
        model.select(["Docs", "read me.txt"])
        try await hosted.settle()
        try await hosted.click(try hosted.chevron(row: 0, depth: 0, in: table))
        try await wait { model.visibleEntries.count == 3 }
        try await hosted.settle()
        #expect(model.selection == ["Docs", "read me.txt"])
        // Two quick clicks open and close it; they aren't a double-click on the row.
        table = try await hosted.table()
        let first = try hosted.chevron(row: 0, depth: 0, in: table)
        try await hosted.click(first)
        try await hosted.click(first, count: 2)
        try await wait { model.visibleEntries.count == 3 }
        try await hosted.settle()
        #expect(model.folder == "")
        #expect(model.selection == ["Docs", "read me.txt"])
    }

    /// Past `rebuiltListSize` the table is made again, which must not show.
    @Test(arguments: [false, true])
    func aLongListKeepsItsPlaceAndTheKeyboard(inGlance: Bool) async throws {
        let count = 12_000
        let model = browser(listed((0..<count).map { "Item \($0).txt" }
            + (0..<60).flatMap { folder in (0..<20).map { "Folder \(folder + 10)/Part \($0).txt" } }))
        let hosted = Hosted(model, inGlance: inGlance)
        defer { hosted.close() }
        var table = try await hosted.table()
        let folder = try #require(model.archive.entry(at: "Folder 40"))
        let row = try #require(model.position(of: folder.id))
        /// How far down the window's list the folder's row is.
        func place() -> CGFloat { table.rect(ofRow: row).minY - table.enclosingScrollView!.contentView.bounds.minY }
        hosted.window.makeFirstResponder(table)
        model.select([folder.id])
        try await hosted.settle()
        table.scroll(NSPoint(x: 0, y: table.rect(ofRow: row).minY - 200))
        try await hosted.settle()
        let before = place()
        for key in [Hosted.Key.right, .left, .right] {
            let old = table
            try hosted.press(key)
            try await wait { model.isOpenInPlace(folder) == (key == .right) }
            table = try await hosted.table()
            try await hosted.settle()
            #expect(table !== old)
            #expect(abs(place() - before) < 2, "the row moved by \(place() - before)")
            #expect(hosted.window.firstResponder === table)
            #expect(model.selection == [folder.id])
        }
        #expect(table.numberOfRows == count + 80)
        // Twice before the table is made again.
        model.setOpenInPlace(false, [folder])
        model.setOpenInPlace(true, [folder])
        table = try await hosted.table()
        try await hosted.settle()
        table = try await hosted.table()
        #expect(abs(place() - before) < 2, "the row moved by \(place() - before)")
    }

    /// Editing a long list makes the table again too. The files in view stay where they are, though the
    /// topmost went, and only a table that had the keyboard takes it: someone may be typing a search.
    @Test(arguments: [false, true])
    func editingALongListKeepsItsPlace(tableHasKeyboard: Bool) async throws {
        let entries = (0..<12_000).map { ListedEntry(path: "Item \($0).txt", isFolder: false, size: 1) }
        let model = browser(Archive(listing: ArchiveListing(type: "zip", entries: entries),
                                    url: URL(filePath: "/tmp/ListDisclosure-\(UUID().uuidString).zip")))
        let hosted = Hosted(model, inGlance: false)
        defer { hosted.close() }
        let old = try await hosted.table()
        try await hosted.settle()
        old.scroll(NSPoint(x: 0, y: old.rect(ofRow: 6_000).minY))
        try await hosted.settle()
        let search = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let bar = NSTitlebarAccessoryViewController()
        bar.view = search
        hosted.window.addTitlebarAccessoryViewController(bar)
        hosted.window.makeFirstResponder(tableHasKeyboard ? old : search)
        #expect((search.currentEditor() != nil) == !tableHasKeyboard)
        let shown = old.rows(in: old.visibleRect)
        let gone = model.visibleEntries[shown.location].path, kept = model.visibleEntries[shown.location + 1]
        func place(in table: NSTableView) throws -> CGFloat {
            table.rect(ofRow: try #require(model.position(of: kept.id))).minY - table.enclosingScrollView!.contentView.bounds.minY
        }
        let before = try place(in: old), generation = model.listGeneration
        model.editSession.delete([gone])
        #expect(model.listGeneration == generation + 1, "made again once, not for every step of an edit")
        let table = try await hosted.table()
        try await hosted.settle()
        #expect(table !== old && table.numberOfRows == 11_999)
        let after = try place(in: table)
        // To within half a row: the new table takes 24 points for a row until it's in view, where it
        // measures 26, so its own correction for the few above the kept one moves them all a little.
        #expect(abs(after - before) < 12, "the row moved by \(after - before)")
        #expect(hosted.window.firstResponder === (tableHasKeyboard ? table : search.currentEditor()))
    }

    @Test(arguments: [false, true])
    func theArrowKeysReachTheTable(inGlance: Bool) async throws {
        let model = browser()
        let hosted = Hosted(model, inGlance: inGlance)
        defer { hosted.close() }
        let table = try await hosted.table()
        hosted.window.makeFirstResponder(table)
        model.select(["Docs"])
        try await hosted.settle()
        try hosted.press(.right)
        try await wait { model.visibleEntries.count == 5 }
        _ = try await hosted.table()
        #expect(model.selection == ["Docs"])
        try hosted.press(.right)
        try await wait { model.selection == ["Docs/Drafts"] }
        try await hosted.settle()
        try hosted.press(.left)
        try await wait { model.selection == ["Docs"] }
        try await hosted.settle()
        try hosted.press(.left)
        try await wait { model.visibleEntries.count == 3 }
        #expect(model.selection == ["Docs"])
    }

    @Test func aDropOnAFileInsideAnOpenFolderGoesIntoThatFolder() async throws {
        let model = browser()
        open("Docs", in: model)
        let hosted = Hosted(model, inGlance: true)
        defer { hosted.close() }
        let table = try await hosted.table()
        let source = try #require(table.dataSource as? ArchiveTableDragSource)
        #expect(source.dropFolder(atRow: 0, in: table) == "Docs")
        #expect(source.dropFolder(atRow: 1, in: table) == "Docs/Drafts")
        #expect(source.dropFolder(atRow: 2, in: table) == "Docs", "plan.txt is in Docs")
        #expect(source.dropFolder(atRow: 4, in: table) == "", "a file in the folder on show")
        #expect(source.dropFolder(atRow: -1, in: table) == "")
    }

    @Test func draggingAFolderWithItsOwnFileCarriesTheFolderOnce() async throws {
        // Only a real archive's rows drag; this one is never read.
        let model = browser(Archive(listing: ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "Docs/Drafts/one.txt", isFolder: false, size: 1),
            ListedEntry(path: "Docs/plan.txt", isFolder: false, size: 1),
        ]), url: URL(filePath: "/tmp/ListDisclosure-\(UUID().uuidString).zip")))
        open("Docs", in: model)
        let hosted = Hosted(model, inGlance: true)
        defer { hosted.close() }
        let table = try await hosted.table()
        let source = try #require(table.dataSource as? ArchiveTableDragSource)
        model.select(["Docs", "Docs/plan.txt"])
        func writer(_ row: Int) throws -> String? {
            let item = try #require(table.item(atRow: row))
            return (source.outlineView(table, pasteboardWriterForItem: item) as? ArchiveDragPromise)?.userInfo as? String
        }
        #expect(try writer(0) == "Docs")
        #expect(try writer(2) == nil)
        model.select(["Docs/plan.txt"])
        #expect(try writer(2) == "Docs/plan.txt")
    }

    // MARK: Helpers

    private func wait(_ condition: @escaping () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    /// A ZIP on disk, listed by the engine.
    private final class RealArchive {
        let folder: TemporaryFolder
        let url: URL
        let model: BrowserModel

        init() async throws {
            folder = try TemporaryFolder()
            url = folder.url.appending(path: "Tree.zip")
            try ZipFixture(entries: [.file("Docs/Drafts/one.txt", "one"), .file("Docs/plan.txt", "plan"),
                                     .file("read me.txt", "read me")]).write(to: url)
            let listing = try await ArchiveEngine.shared.list(url, password: nil)
            model = BrowserModel(archive: Archive(listing: listing, url: url))
            model.viewMode = .list
        }

        func cleanUp() {
            model.isClosed = true
            folder.cleanUp()
        }
    }

    /// The Browser's list or Glance's, in a window nobody sees.
    private final class Hosted {
        let window: NSWindow
        private let model: BrowserModel
        private let host: NSViewController

        init(_ model: BrowserModel, inGlance: Bool) {
            self.model = model
            let app = AppState()
            app.browser = model
            let size = inGlance ? NSSize(width: 440, height: 560) : NSSize(width: 1120, height: 700)
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
            // With the display off, a window animation never ends and keeps its thread: enough of them
            // leave none for the engine's replies, and a later test waits forever.
            window.animationBehavior = .none
            if inGlance {
                model.glanceViewMode = .list
                app.glance.presentsWindow = false
                app.glance.closeMainWindow = {}
                app.glance.collapse(near: .zero, animated: false)
                host = NSHostingController(rootView: GlanceView(model: model, glance: app.glance).environment(app))
            } else {
                let host = NSHostingController(rootView: BrowserView(model: model).environment(app))
                host.sceneBridgingOptions = [.toolbars, .title]
                host.sizingOptions = [.minSize]
                self.host = host
            }
            window.contentViewController = host
            window.setContentSize(size)
            host.view.layoutSubtreeIfNeeded()
            // SwiftUI's controls take clicks only in a window that's up. Nobody sees or touches this one.
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
        }

        /// The table once it shows the model's rows.
        func table() async throws -> NSOutlineView {
            func find(in view: NSView) -> NSOutlineView? {
                if let table = view as? NSOutlineView, table.dataSource is ArchiveTableDragSource { return table }
                return view.subviews.lazy.compactMap(find).first
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                host.view.layoutSubtreeIfNeeded()
                if let table = find(in: host.view), table.numberOfRows == model.visibleEntries.count { return table }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(nil as NSOutlineView?)
        }

        func settle() async throws {
            for _ in 0..<3 {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
            }
        }

        /// The middle of a row's chevron, in window coordinates.
        func chevron(row: Int, depth: Int, in table: NSOutlineView) throws -> NSPoint {
            let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true))
            let frame = cell.convert(cell.bounds, to: nil)
            return NSPoint(x: frame.minX + (CGFloat(depth) + 0.5) * RowDisclosure.step, y: frame.midY)
        }

        /// Through the app's own event queue, as a real click comes, so what watches clicks sees it.
        func click(_ point: NSPoint, count: Int = 1) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                            clickCount: count, pressure: type == .leftMouseDown ? 1 : 0))
                NSApp.postEvent(event, atStart: false)
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        enum Key { case left, right }

        func press(_ key: Key) throws {
            let character = String(UnicodeScalar(key == .left ? NSLeftArrowFunctionKey : NSRightArrowFunctionKey)!)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, characters: character,
                                                      charactersIgnoringModifiers: character, isARepeat: false,
                                                      keyCode: key == .left ? 123 : 124))
            window.sendEvent(event)
        }

        func close() {
            window.contentViewController = nil
            window.orderOut(nil)
        }
    }
}
