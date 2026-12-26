import AppKit
import Testing
@testable import Stow

/// The list sorted by its columns: rows, folders open in place, search results, and what's remembered.
@Suite("List sorting", .serialized)
@MainActor
struct ListSortTests {
    private let store = UserDefaults(suiteName: "ListSortTests-\(UUID().uuidString)")!

    private static let day: TimeInterval = 86_400

    private static func entry(_ path: String, _ size: Int64, day: Double) -> ListedEntry {
        ListedEntry(path: path, isFolder: false, size: size, packedSize: size, modified: Date(timeIntervalSince1970: day * Self.day))
    }

    /// "Big" holds 900 bytes, "Little" 3; `b.txt` and `a.txt` tie in size.
    private static let archive = Archive(listing: ArchiveListing(type: "zip", entries: [
        entry("Big/2 small.png", 100, day: 1), entry("Big/10 large.txt", 800, day: 9),
        entry("Little/x.txt", 3, day: 20),
        entry("b.txt", 50, day: 5), entry("a.txt", 50, day: 3), entry("c.png", 7, day: 8), entry("File 10.pdf", 400, day: 2), entry("File 2.pdf", 500, day: 4)
    ]), url: URL(filePath: "/tmp/ListSort.zip"))

    private func browser(_ view: BrowserModel.ViewMode = .list) -> BrowserModel {
        let model = BrowserModel(archive: Self.archive, notes: store)
        model.viewMode = view
        return model
    }

    private func paths(_ model: BrowserModel) -> [String] { model.visibleEntries.map(\.path) }

    @Test func eachColumnSortsBothWaysWithFoldersFirst() {
        let model = browser()
        let byName = ["Big", "Little", "a.txt", "b.txt", "c.png", "File 2.pdf", "File 10.pdf"]
        #expect(paths(model) == byName)
        model.sortList(by: ListSort(.name, .reverse))
        #expect(paths(model) == ["Little", "Big", "File 10.pdf", "File 2.pdf", "c.png", "b.txt", "a.txt"])
        // The biggest and the newest first, as a first click in Finder does it. Ties stay by name.
        model.sortList(by: ListSort(.size))
        #expect(paths(model) == ["Big", "Little", "File 2.pdf", "File 10.pdf", "a.txt", "b.txt", "c.png"])
        model.sortList(by: ListSort(.size, .forward))
        #expect(paths(model) == ["Little", "Big", "c.png", "a.txt", "b.txt", "File 10.pdf", "File 2.pdf"])
        model.sortList(by: ListSort(.modified))
        #expect(paths(model) == ["Little", "Big", "c.png", "b.txt", "File 2.pdf", "a.txt", "File 10.pdf"])
        model.sortList(by: ListSort(.kind))
        let kinds = model.visibleEntries.filter { !$0.isNavigable }.map(model.kind(of:))
        #expect(kinds == kinds.sorted { $0.localizedStandardCompare($1) == .orderedAscending } && Set(kinds).count == 3)
        #expect(paths(model).filter { $0.hasSuffix(".txt") } == ["a.txt", "b.txt"])
        #expect(paths(model).filter { $0.hasSuffix(".pdf") } == ["File 2.pdf", "File 10.pdf"])
        model.sortList(by: .standard)
        #expect(paths(model) == byName)
    }

    @Test func aFolderOpenInPlaceKeepsItsContentsUnderIt() throws {
        let model = browser()
        model.sortList(by: ListSort(.size))
        model.setOpenInPlace(true, [try #require(model.archive.entry(at: "Big"))])
        #expect(paths(model).prefix(4) == ["Big", "Big/10 large.txt", "Big/2 small.png", "Little"])
        model.sortList(by: ListSort(.size, .forward))
        #expect(paths(model).prefix(4) == ["Little", "Big", "Big/2 small.png", "Big/10 large.txt"])
    }

    @Test func iconsAndColumnsStayInNameOrderAndGlancesListFollows() {
        let model = browser()
        let byName = paths(model)
        model.sortList(by: ListSort(.size))
        let bySize = paths(model)
        model.viewMode = .grid
        #expect(paths(model) == byName && !model.isListOnShow)
        model.viewMode = .columns
        #expect(paths(model) == byName)
        model.glanceViewMode = .icons
        model.isInGlance = true
        model.glanceViewMode = .list
        #expect(paths(model) == bySize)
        model.isInGlance = false
        model.viewMode = .list
        #expect(paths(model) == bySize)
    }

    @Test func searchResultsFollowOnceAColumnIsPicked() async throws {
        let model = browser()
        model.query = "txt"
        let deadline = ContinuousClock.now + .seconds(5)
        while model.visibleEntries.count != 4, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let best = paths(model)
        #expect(best == ["a.txt", "b.txt", "Big/10 large.txt", "Little/x.txt"])
        model.sortList(by: ListSort(.modified))
        #expect(paths(model) == ["Little/x.txt", "Big/10 large.txt", "b.txt", "a.txt"])
        model.sortList(by: .standard)
        #expect(paths(model) == best)
    }

    @Test func theNextArchiveOpensInTheSameOrder() {
        browser().sortList(by: ListSort(.modified, .forward))
        #expect(browser().listSort == ListSort(.modified, .forward))
        for sort in ListSort.Column.allCases.flatMap({ [ListSort($0, .forward), ListSort($0, .reverse)] }) {
            #expect(ListSort(stored: sort.stored) == sort)
        }
        store.set("colour.reverse", forKey: SettingsKeys.listSort)
        #expect(browser().listSort == .standard)
    }

    @Test func theSelectionStaysAndAnEditFindsItsPlace() throws {
        let model = browser()
        model.select(["a.txt"])
        model.sortList(by: ListSort(.name, .reverse))
        #expect(model.selection == ["a.txt"] && model.cursor == "a.txt" && model.scrollTarget == "a.txt")
        // The arrow keys go by the rows as they are.
        model.move(.up)
        #expect(model.selection == ["b.txt"])
        // A name being edited is kept, and its row goes where the new name belongs.
        model.beginRename(try #require(model.archive.entry(at: "b.txt")))
        model.renameText = "z.txt"
        model.sortList(by: .standard)
        #expect(model.renamingPath == nil && paths(model).last == "z.txt" && model.selection == ["z.txt"])
    }

    /// A long list is built again for both. Only after an edit do its rows go back to where they were: sorted, the
    /// list scrolls elsewhere, and going back first took a second with 50,000 files.
    @Test func aSortedListSaysSoBeforeItsBuiltAgain() throws {
        let model = BrowserModel(archive: Archive(listing: ArchiveListing(type: "zip", entries: (0..<BrowserModel.reorderedListSize + 1).map {
            Self.entry("Item \($0).txt", Int64($0), day: 1)
        }), url: URL(filePath: "/tmp/Long.zip")), notes: store)
        model.viewMode = .list
        nonisolated(unsafe) var said: [Bool?] = []
        let observer = NotificationCenter.default.addObserver(forName: BrowserModel.rowsWillChange, object: model, queue: nil) {
            said.append($0.userInfo?[BrowserModel.rowsAreSorted] as? Bool)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        model.sortList(by: ListSort(.size))
        #expect(said == [true] && model.scrollTarget ?? model.historyScrollTarget != nil)
        _ = model.editSession.rename("Item 7.txt", to: "Item 7 b.txt")
        #expect(said == [true, false])
    }

    // MARK: In a window

    /// A short list moves its rows, a long one is built again. Either way what's selected stays in
    /// sight, the files keep the keyboard, and the arrow in the header says which way it goes.
    @Test(arguments: [40, 2_000, 20_000])
    func aClickOnAHeaderSortsAndAnotherTurnsItRound(count: Int) async throws {
        let browsing = try await BrowsingWindow((0..<count).map { "Item \($0).txt" }, in: .list)
        defer { browsing.close() }
        let model = browsing.model, window = browsing.window
        /// AppKit follows the mouse in the header until the button is up, so that event waits already.
        func clickHeader(_ column: Int) async throws {
            let header = try #require(browsing.table?.headerView)
            let frame = header.headerRect(ofColumn: column)
            let point = header.convert(NSPoint(x: frame.minX + 30, y: frame.midY), to: nil)
            // Nothing lies over it, so a real click gets there too.
            let hit = window.root.hitTest(window.root.superview?.convert(point, from: nil) ?? point)
            #expect(hit === header, "\(hit.map { String(describing: type(of: $0)) } ?? "nothing") is there, frame \(frame), point \(point)")
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: header.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1,
                                                pressure: type == .leftMouseDown ? 1 : 0))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            header.mouseDown(with: try event(.leftMouseDown))
            for _ in 0..<4 { try await window.settle() }
        }
        func arrow() throws -> NSSortDescriptor? { try #require(browsing.table).sortDescriptors.first }
        /// The selected row is between the header and the bottom of the list.
        func isInSight() throws -> Bool {
            let table = try #require(browsing.table), row = try #require(model.position(of: "Item 3.txt"))
            let clip = try #require(table.enclosingScrollView).contentView.bounds
            return try browsing.room(aboveRow: row) >= -1 && table.rect(ofRow: row).maxY <= clip.maxY + 1
        }
        // Windows here share what's remembered, so the case before may have left another order.
        model.sortList(by: .standard)
        model.select(["Item 3.txt"])
        try await window.settle()
        #expect(try arrow()?.ascending == true)
        let clock = ContinuousClock(), start = clock.now
        try await clickHeader(0)
        print("Sorted \(count) files in \(clock.now - start)")
        #expect(model.listSort == ListSort(.name, .reverse) && model.visibleEntries.first?.path == "Item \(count - 1).txt")
        #expect(try arrow()?.ascending == false)
        #expect(try browsing.table?.numberOfRows == count && isInSight())
        #expect(model.selection == ["Item 3.txt"] && window.isHeld)
        try await clickHeader(0)
        #expect(model.listSort == .standard && model.visibleEntries.first?.path == "Item 0.txt")
        #expect(try isInSight())
        try await clickHeader(1)
        #expect(model.listSort == ListSort(.size))
        #expect(model.selection == ["Item 3.txt"] && window.isHeld)
    }
}
