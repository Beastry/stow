import AppKit
import SwiftUI
import Testing
@testable import Stow

/// The Browser and Glance with a listing no engine has read, in a window nobody sees.
@MainActor
final class BrowsingWindow {
    let model: BrowserModel
    let window: TestWindow
    private let app: AppState
    private let root = AppState()

    convenience init(_ paths: [String], in place: KeyboardFocusTests.Place) async throws {
        try await self.init(Archive(listing: ArchiveListing(type: "zip", entries: paths.map {
            ListedEntry(path: $0, isFolder: $0.hasSuffix("/"), size: 10, packedSize: 10)
        }), url: URL(filePath: "/tmp/BrowsingWindow-\(UUID().uuidString).zip")), in: place)
    }

    init(_ archive: Archive, in place: KeyboardFocusTests.Place) async throws {
        app = AppState(workspaceOwner: root)
        root.additionalSessions.append(app)
        app.glance.presentsWindow = false
        app.glance.closeMainWindow = {}
        app.openDemo(archive)
        model = try #require(app.browser)
        if place.isGlance {
            model.glanceViewMode = place == .glanceList ? .list : .icons
            model.isInGlance = true
            app.glance.collapse(near: .zero, animated: false)
            window = TestWindow(GlanceRoot(glance: app.glance).environment(app), size: CGSize(width: 440, height: 560))
        } else {
            model.viewMode = place == .grid ? .grid : place == .list ? .list : .columns
            window = TestWindow(BrowserView(model: model).environment(app), size: CGSize(width: 1120, height: 700))
        }
        try await window.orderIn()
        try await window.wait("the files have the keyboard") { [window] in window.isHeld && !window.isEditingText }
    }

    func close() {
        model.isClosed = true
        window.close()
    }

    var table: NSTableView? { window.descendant(NSTableView.self) { $0.dataSource is ArchiveTableDragSource } }

    /// The scrolling area the files are in: the tallest document.
    func files() throws -> NSScrollView {
        var all: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView, scroll.hasVerticalScroller || scroll.documentView.map({ $0.frame.height > scroll.frame.height }) == true { all.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(window.root)
        return try #require(all.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
    }

    /// How far down the files are scrolled, from 0 to 1.
    func position() throws -> CGFloat {
        let scroll = try files()
        let document = try #require(scroll.documentView)
        let room = document.frame.height - scroll.contentView.bounds.height
        return room > 0 ? scroll.contentView.bounds.minY / room : 0
    }

    func offset() throws -> CGFloat { try files().contentView.bounds.minY }

    /// The top of a row of the list, below what lies over it: the path, the notices and the list's header.
    func room(aboveRow row: Int) throws -> CGFloat {
        let table = try #require(table), scroll = try #require(table.enclosingScrollView)
        return table.rect(ofRow: row).minY - scroll.contentView.bounds.minY - scroll.contentInsets.top - (table.headerView?.frame.height ?? 0)
    }

    /// The middle of a file, in window coordinates.
    func point(of index: Int) throws -> NSPoint {
        if let table { return table.convert(NSPoint(x: 60, y: table.rect(ofRow: index).midY), to: nil) }
        let scroll = try files(), document = try #require(scroll.documentView)
        if model.viewMode == .columns, !model.isInGlance {
            return document.convert(NSPoint(x: 80, y: Space.xs + 22 * (CGFloat(index) + 0.5)), to: nil)
        }
        let frame = GridMetrics(width: scroll.bounds.width, density: model.isInGlance ? .compact : .regular).frame(of: index)
        return document.convert(NSPoint(x: frame.midX, y: frame.minY + 30), to: nil)
    }
}

@Suite("Browsing in the windows", .serialized)
@MainActor
struct BrowsingWindowTests {
    private static let many = (0..<20_000).map { "Item \($0).txt" }

    @Test(arguments: [("grid", "list"), ("grid", "columns"), ("list", "grid"), ("list", "columns"), ("columns", "grid"), ("columns", "list")])
    func anotherViewKeepsTheSelectionInView(from: String, to: String) async throws {
        let place: KeyboardFocusTests.Place = from == "grid" ? .grid : from == "list" ? .list : .columns
        let browsing = try await BrowsingWindow(Self.many, in: place)
        defer { browsing.close() }
        let model = browsing.model
        model.select(["Item 15000.txt"], scroll: true)
        for _ in 0..<4 { try await browsing.window.settle() }
        #expect(abs(try browsing.position() - 0.75) < 0.05)
        model.viewMode = try #require(BrowserModel.ViewMode(rawValue: to))
        for _ in 0..<6 { try await browsing.window.settle() }
        #expect(abs(try browsing.position() - 0.75) < 0.05)
    }

    /// The view that takes the list's place scrolls to the selection. While the list was still going
    /// away, that ended the app, in a folder of any size.
    @Test(arguments: ["grid", "columns", "glance", "search"])
    func theListGoesAwayWithAFileSelected(to: String) async throws {
        let place: KeyboardFocusTests.Place = to == "glance" ? .glanceList : to == "search" ? .columns : .list
        let browsing = try await BrowsingWindow((0..<5).map { "Item \($0).txt" }, in: place)
        defer { browsing.close() }
        let model = browsing.model
        // A search in Columns shows a list of matches.
        if to == "search" {
            model.query = "Item"
            try await browsing.window.wait("the results show") { browsing.table != nil }
        }
        model.select(["Item 3.txt"], scroll: true)
        for _ in 0..<4 { try await browsing.window.settle() }
        #expect(browsing.table != nil)
        switch to {
        case "grid": model.viewMode = .grid
        case "columns": model.viewMode = .columns
        case "glance": model.glanceViewMode = .icons
        default: model.query = ""
        }
        for _ in 0..<4 { try await browsing.window.settle() }
        #expect(browsing.table == nil && model.selection == ["Item 3.txt"])
    }

    @Test(arguments: KeyboardFocusTests.Place.allCases)
    func showingAResultInABigFolderScrollsToIt(place: KeyboardFocusTests.Place) async throws {
        let browsing = try await BrowsingWindow(Self.many.map { "Big/\($0)" } + ["other.txt"], in: place)
        defer { browsing.close() }
        browsing.model.navigate(to: "Big", selecting: ["Big/Item 15000.txt"])
        for _ in 0..<8 { try await browsing.window.settle() }
        #expect(abs(try browsing.position() - 0.75) < 0.05)
        browsing.model.goUp()
        for _ in 0..<3 { try await browsing.window.settle() }
        #expect(browsing.model.selection == ["Big"])
    }

    /// A new folder starts at its top, wherever the last one was scrolled to.
    @Test(arguments: KeyboardFocusTests.Place.allCases)
    func aFolderOpensAtItsTop(place: KeyboardFocusTests.Place) async throws {
        let browsing = try await BrowsingWindow((0..<400).map { "A/a\($0).txt" } + (0..<400).map { "B/b\($0).txt" }, in: place)
        defer { browsing.close() }
        browsing.model.navigate(to: "A", selecting: ["A/a390.txt"])
        for _ in 0..<6 { try await browsing.window.settle() }
        let before = try browsing.position()
        browsing.model.navigate(to: "B")
        for _ in 0..<6 { try await browsing.window.settle() }
        #expect(before > 0.8)
        #expect(try browsing.offset() <= 0)
        if browsing.table != nil { #expect(try browsing.room(aboveRow: 0) >= 0) }
        // So do a search's results, and the folder once the search is over.
        browsing.model.navigate(to: "A", selecting: ["A/a390.txt"])
        for _ in 0..<6 { try await browsing.window.settle() }
        browsing.model.query = "b"
        try await browsing.window.wait("the results show") { browsing.model.visibleEntries.first?.path.hasPrefix("B") == true }
        for _ in 0..<4 { try await browsing.window.settle() }
        #expect(try browsing.offset() <= 0)
        if browsing.table != nil { #expect(try browsing.room(aboveRow: 0) >= 0) }
    }

    /// Icons at their top already were asked to go there again when a folder opened. That waited for the
    /// next scroll, and undid it.
    @Test(arguments: [KeyboardFocusTests.Place.grid, .glanceIcons])
    func theFirstPageDownInAFolderCounts(place: KeyboardFocusTests.Place) async throws {
        let browsing = try await BrowsingWindow((0..<400).map { "A/a\($0).txt" }, in: place)
        defer { browsing.close() }
        browsing.model.navigate(to: "A")
        for _ in 0..<6 { try await browsing.window.settle() }
        let start = try browsing.offset()
        #expect(start <= 0)
        try await browsing.window.press(.pageDown)
        for _ in 0..<4 { try await browsing.window.settle() }
        #expect(try browsing.offset() > start + 200)
    }

    /// Going back to a search shows the results from the same one down, however often.
    @Test(arguments: KeyboardFocusTests.Place.allCases)
    func aSearchComesBackWhereItWas(place: KeyboardFocusTests.Place) async throws {
        let browsing = try await BrowsingWindow((0..<400).map { "A/a\($0).txt" }, in: place)
        defer { browsing.close() }
        let model = browsing.model
        model.query = "txt"
        try await browsing.window.wait("the results show") { model.visibleEntries.count == 400 }
        for _ in 0..<4 { try await browsing.window.settle() }
        /// The first row of results below what lies over them. Heights of rows out of view are estimates,
        /// so the lists go by the row, not by how far they're scrolled.
        func top() throws -> Int {
            let scroll = try browsing.files(), y = scroll.contentView.bounds.minY + scroll.contentInsets.top + 1
            if let table = browsing.table { return table.row(at: NSPoint(x: 1, y: y + (table.headerView?.frame.height ?? 0))) }
            let metrics = GridMetrics(width: scroll.bounds.width, density: model.isInGlance ? .compact : .regular)
            return Int((y - metrics.inset) / (metrics.tileHeight + metrics.spacing))
        }
        let scroll = try browsing.files()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: try #require(scroll.documentView).frame.height / 2))
        scroll.reflectScrolledClipView(scroll.contentView)
        for _ in 0..<4 { try await browsing.window.settle() }
        let start = try top()
        #expect(start > 20)
        for _ in 0..<3 {
            model.navigate(to: "A")
            for _ in 0..<4 { try await browsing.window.settle() }
            model.goBack()
            try await browsing.window.wait("the results are back") { model.isSearching && model.visibleEntries.count == 400 }
            for _ in 0..<6 { try await browsing.window.settle() }
            #expect(try top() == start)
        }
    }

    /// In the lists: made-up clicks don't reach SwiftUI's gestures, which icons and columns use, so
    /// `BrowsingFaultTests` asks the model about those.
    @Test(arguments: [KeyboardFocusTests.Place.list, .glanceList])
    func aClickElsewhereFinishesARename(place: KeyboardFocusTests.Place) async throws {
        let browsing = try await BrowsingWindow(["a.txt", "b.txt", "c.txt"], in: place)
        defer { browsing.close() }
        let model = browsing.model, window = browsing.window
        func rename(_ path: String, to name: String) async throws {
            model.select([path])
            model.beginRename(try #require(model.archive.entry(at: path)))
            try await window.wait("the name has the keyboard") { window.isEditingText }
            model.renameText = name
        }
        // Empty space, near the bottom of the files.
        let files = try browsing.files()
        let empty = files.convert(NSPoint(x: files.bounds.midX, y: files.isFlipped ? files.bounds.maxY * 0.7 : files.bounds.maxY * 0.3), to: nil)
        try await rename("a.txt", to: "a2.txt")
        try await window.click(empty)
        #expect(model.renamingPath == nil && model.selection == ["a2.txt"], "\(place)")
        #expect(window.isHeld && !window.isEditingText)
        // Another file, which the click selects.
        try await rename("a2.txt", to: "a3.txt")
        try await window.click(try browsing.point(of: 2))
        #expect(model.renamingPath == nil && model.archive.entry(at: "a3.txt") != nil, "\(place)")
        #expect(model.selection == ["c.txt"], "\(place)")
        // A name that's taken keeps its field.
        try await rename("a3.txt", to: "b.txt")
        try await window.click(empty)
        #expect(model.renamingPath == "a3.txt" && model.selection == ["a3.txt"], "\(place)")
    }

    /// Return and a double-click on a result inside an inner archive go there from every view; the
    /// list's looked for it in the outer archive, and did nothing.
    @Test(arguments: KeyboardFocusTests.Place.allCases)
    func returnOpensAResultInsideAnInnerArchive(place: KeyboardFocusTests.Place) async throws {
        let browsing = try await BrowsingWindow(["Inner.zip", "plain.txt"], in: place)
        defer { browsing.close() }
        let model = browsing.model
        model.nestedLoader = { _, _ in [ArchiveEntry(path: "Deep/hidden.txt", isFolder: false, size: 1, packedSize: 1, modified: .now)] }
        model.query = "hidden"
        try await browsing.window.wait("the result shows") { model.visibleEntries.count == 1 }
        for _ in 0..<2 { try await browsing.window.settle() }
        model.select([model.visibleEntries[0].id])
        try await browsing.window.settle()
        try await browsing.window.press(.enter)
        for _ in 0..<2 { try await browsing.window.settle() }
        #expect(model.activity != nil || model.levels.count == 2 || model.query.isEmpty)
    }

    @Test func aFileAndAFolderOfOneNameDrawInEveryView() async throws {
        let browsing = try await BrowsingWindow(["a", "a/b.txt", "c.txt"], in: .list)
        defer { browsing.close() }
        for mode in [BrowserModel.ViewMode.grid, .columns, .list] {
            browsing.model.viewMode = mode
            for _ in 0..<2 { try await browsing.window.settle() }
            browsing.model.move(.down)
            for _ in 0..<2 { try await browsing.window.settle() }
            #expect(browsing.model.visibleEntries.map(\.path) == ["a", "c.txt"] && browsing.model.selection.count == 1)
        }
    }

    /// The list is a table, which has these keys from macOS.
    @Test(arguments: [KeyboardFocusTests.Place.grid, .columns, .glanceIcons])
    func pageKeysScrollTheFiles(place: KeyboardFocusTests.Place) async throws {
        let browsing = try await BrowsingWindow((0..<2_000).map { "Item \($0).txt" }, in: place)
        defer { browsing.close() }
        let window = browsing.window
        browsing.model.select(["Item 3.txt"])
        try await window.settle()
        let start = try browsing.offset()
        try await window.press(.pageDown); try await Task.sleep(for: .milliseconds(600))
        let one = try browsing.offset()
        try await window.press(.end); try await Task.sleep(for: .milliseconds(600))
        let end = try browsing.position()
        try await window.press(.pageUp); try await Task.sleep(for: .milliseconds(600))
        let back = try browsing.position()
        try await window.press(.home); try await Task.sleep(for: .milliseconds(600))
        let home = try browsing.offset()
        #expect(one > start + 200 && one < start + 700)
        #expect(end > 0.98 && back < end && home <= start)
        #expect(browsing.model.selection == ["Item 3.txt"])
    }
}
