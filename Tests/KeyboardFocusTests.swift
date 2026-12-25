import AppKit
import SwiftUI
import Testing
@testable import Stow

/// The arrow keys keep working once a name, a password or a control that had the keyboard is done
/// (#161). Before, the keyboard stayed with nobody and the files needed a click or Tab first.
///
/// The app's own views in a window nobody sees, which counts as the key window for SwiftUI, driven
/// with real key events.
@MainActor
@Suite("Keyboard focus", .serialized)
struct KeyboardFocusTests {
    enum Place: String, CaseIterable, CustomTestStringConvertible {
        case grid, list, columns, glanceList, glanceIcons
        var testDescription: String { rawValue }
        var isGlance: Bool { self == .glanceList || self == .glanceIcons }
        /// The key for the item after this one: icons go along the row.
        var next: TestWindow.Key { self == .grid || self == .glanceIcons ? .right : .down }
    }

    enum Ending: String, CaseIterable, CustomTestStringConvertible {
        case enter, escape, tab
        var testDescription: String { rawValue }
    }

    // MARK: Browser and Glance

    @Test(arguments: Place.allCases, Ending.allCases)
    func arrowsWorkOnceARenameIsDone(in place: Place, ending: Ending) async throws {
        let archive = try await OpenArchive(in: place)
        defer { archive.close() }
        try await archive.window.press(place.next)
        #expect(archive.model.selection == ["alpha.txt"])
        archive.model.beginRename(try #require(archive.model.selectedEntries.first))
        try await archive.window.wait("the name field has the keyboard") { archive.window.isEditingText }
        archive.model.renameText = "aaa.txt"
        switch ending {
        case .enter: try await archive.window.press(.enter)
        case .escape: try await archive.window.press(.escape)
        case .tab: try await archive.window.press(.tab)
        }
        #expect(archive.model.renamingPath == nil)
        #expect(archive.model.selection == [ending == .escape ? "alpha.txt" : "aaa.txt"])
        try await archive.window.wait("the files have the keyboard") { archive.window.isHeld && !archive.window.isEditingText }
        try await archive.window.press(place.next)
        #expect(archive.model.selection == ["beta.txt"])
    }

    @Test(arguments: [Place.glanceList, .glanceIcons], [true, false])
    func arrowsWorkOnceGlancesPasswordCardIsDone(in place: Place, answers: Bool) async throws {
        let archive = try await OpenArchive(in: place)
        defer { archive.close() }
        try await archive.window.press(place.next)
        let passwords = archive.app.passwords
        let asked = Task { await passwords.ask(.init(archiveName: "Keys.zip", purpose: .unlock, isRetry: false)) }
        defer { asked.cancel() }
        try await archive.window.wait("the password field has the keyboard") { archive.window.isEditingText }
        if answers { passwords.answer("synthetic", to: try #require(passwords.question).id) } else { try archive.window.cancel() }
        try await archive.window.wait("the card is gone") { passwords.question == nil }
        try await archive.window.wait("the files have the keyboard") { archive.window.isHeld && !archive.window.isEditingText }
        try await archive.window.press(place.next)
        #expect(archive.model.selection == ["beta.txt"])
    }

    /// Typing the start of a name selects it, in every view of the files.
    @Test(arguments: Place.allCases)
    func typingANameSelectsIt(in place: Place) async throws {
        let archive = try await OpenArchive(in: place)
        defer { archive.close() }
        try await archive.window.press(.character("g"))
        #expect(archive.model.selection == ["gamma.txt"])
    }

    /// Edit > Select All, which ⌘A is the key for. Only the lists had it, from their table.
    @Test(arguments: Place.allCases)
    func selectAllSelectsTheFolder(in place: Place) async throws {
        let archive = try await OpenArchive(in: place)
        defer { archive.close() }
        try await archive.window.press(place.next)
        #expect(archive.model.selection == ["alpha.txt"])
        #expect(archive.window.selectAll())
        try await archive.window.settle()
        #expect(archive.model.selection == ["alpha.txt", "beta.txt", "gamma.txt"])
    }

    // MARK: New Archive

    @Test(arguments: [BrowserModel.ViewMode.grid, .list, .columns])
    func arrowsWorkInANewArchiveAfterNamingItAndAfterAddingMore(mode: BrowserModel.ViewMode) async throws {
        // Icons go along the row.
        let next: TestWindow.Key = mode == .grid ? .right : .down
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        func file(_ name: String) throws -> URL {
            let url = folder.url.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let draft = ArchiveDraft()
        draft.browsing.viewMode = mode
        let app = AppState()
        app.archiveDraft = draft
        let window = TestWindow(ArchiveDraftView(draft: draft).environment(app), size: CGSize(width: 1000, height: 640))
        defer { window.close(); draft.close() }
        try await window.settle()
        await draft.add([try file("one.txt"), try file("two.txt")])
        try await window.wait("the files have the keyboard") { window.isHeld && !window.isEditingText }
        try await window.press(next)
        #expect(draft.selection == ["one.txt"])

        // Adding more keeps it with the files.
        await draft.add([try file("three.txt")])
        try await window.settle()
        #expect(!window.isEditingText)
        try await window.press(next)
        #expect(draft.selection == ["two.txt"])

        let name = try #require(window.descendant(NSTextField.self) { $0.isEditable })
        window.makeFirstResponder(name)
        try await window.wait("the name has the keyboard") { window.isEditingText }
        try await window.press(.enter)
        try await window.wait("the files have the keyboard") { window.isHeld && !window.isEditingText }
        try await window.press(next)
        #expect(draft.selection == ["three.txt"])

        // And typing the start of a name selects it, as in the Browser.
        try await window.press(.character("o"))
        #expect(draft.selection == ["one.txt"])
        try await Task.sleep(for: .seconds(1.2)) // a new word
        try await window.press(.character("t"))
        try await window.press(.character("h"))
        #expect(draft.selection == ["three.txt"])
    }

    // MARK: Tray

    /// The arrow keys selected rows below the fold and left them there, out of sight.
    @Test func arrowsKeepTheTraysRowInView() async throws {
        let app = AppState(), tray = app.tray
        tray.items = (1...20).map { TrayItem(name: "File \($0).txt", size: 1) }
        tray.isPresented = true // its rows are there only then
        let window = TestWindow(TrayView(tray: tray).environment(app), size: CGSize(width: 348, height: 488))
        defer { window.close(); tray.items = [] }
        try await window.orderIn()
        let list = try #require(window.descendant(NSScrollView.self))
        window.makeFirstResponder(try #require(window.firstRow(of: list)))
        for _ in 1..<20 { try await window.press(.down) }
        #expect(tray.selection == [tray.items[19].id])
        #expect(window.isFocusInView(of: list))
        for _ in 1..<20 { try await window.press(.up) }
        #expect(tray.selection == [tray.items[0].id])
        #expect(window.isFocusInView(of: list))
    }

    /// Return on a folder took the row that had the keyboard away, and the arrow keys with it.
    @Test func arrowsWorkInATraysFolder() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for name in ["one.txt", "two.txt"] { try Data(name.utf8).write(to: folder.url.appending(path: name)) }
        let app = AppState(), tray = app.tray
        tray.items = [TrayItem(url: folder.url)]
        tray.isPresented = true // its rows are there only then
        let window = TestWindow(TrayView(tray: tray).environment(app), size: CGSize(width: 348, height: 488))
        defer { window.close(); tray.items = [] }
        try await window.orderIn()
        let list = try #require(window.descendant(NSScrollView.self))
        window.makeFirstResponder(try #require(window.firstRow(of: list)))
        try await window.press(.enter)
        try await window.wait("the folder is open with the keyboard on it") { tray.folderTitle != nil && window.isHeld }
        try await window.press(.down)
        #expect(tray.selection == [tray.visibleItems[1].id])
    }

    // MARK: Start window

    /// Create Archive is where the window starts with macOS's keyboard navigation on. Without it no
    /// button takes the keyboard, so none shows a ring.
    @Test func theStartWindowGivesNoButtonTheKeyboardUnasked() async throws {
        let window = TestWindow(WelcomeView().environment(AppState()), size: CGSize(width: 640, height: 600))
        defer { window.close() }
        try await window.settle()
        #expect(window.isHeld == NSApp.isFullKeyboardAccessEnabled)
    }
}

// MARK: - The windows

/// A window that counts as the key window for the views in it, without being shown or activated.
@MainActor
final class TestWindow {
    enum Key: Equatable { case down, up, left, right, home, end, pageUp, pageDown, tab, backTab, enter, escape, space, character(Character) }

    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    private let window: KeyWindow
    private let host: NSViewController

    init(_ view: some View, size: CGSize) {
        window = KeyWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                           backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: view)
        // As `ArchiveWindowController`: the title bar carries the view's toolbar, and the window keeps its size.
        host.sceneBridgingOptions = [.toolbars, .title]
        host.sizingOptions = [.minSize]
        self.host = host
        window.contentViewController = host
        window.setContentSize(size)
        host.view.layoutSubtreeIfNeeded()
    }

    /// Somebody has the keyboard, rather than the window itself.
    var isHeld: Bool { window.firstResponder != nil && window.firstResponder !== window }
    var isEditingText: Bool { window.firstResponder is NSTextView }
    /// What the keyboard types into.
    var editor: NSTextView? { window.firstResponder as? NSTextView }
    /// All of what has the keyboard is within the part of the list that shows.
    func isFocusInView(of list: NSScrollView) -> Bool {
        guard let focused = window.firstResponder as? NSView else { return false }
        return list.convert(list.bounds, to: nil).contains(focused.convert(focused.bounds, to: nil))
    }
    func makeFirstResponder(_ view: NSView) { window.makeFirstResponder(view) }
    /// Everything in the window.
    var root: NSView { window.contentView?.superview ?? host.view }

    /// Through the app's own event queue, as a real click comes, so what watches clicks sees it.
    /// `point` is in window coordinates.
    func click(_ point: NSPoint, count: Int = 1, _ flags: NSEvent.ModifierFlags = []) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                            clickCount: count, pressure: type == .leftMouseDown ? 1 : 0)), atStart: false)
            try await Task.sleep(for: .milliseconds(50))
        }
        try await settle()
    }

    /// One update of the views and their layout, without waiting for anything else.
    func draw() async {
        await Task.yield()
        host.view.layoutSubtreeIfNeeded()
        host.view.displayIfNeeded()
    }

    /// In the content or the title bar.
    func descendant<V: NSView>(_ type: V.Type, where matches: @escaping (V) -> Bool = { _ in true }) -> V? {
        func find(in view: NSView) -> V? {
            if let match = view as? V, matches(match) { return match }
            for subview in view.subviews { if let match = find(in: subview) { return match } }
            return nil
        }
        return window.contentView?.superview.flatMap(find)
    }

    func press(_ key: Key, _ flags: NSEvent.ModifierFlags = []) async throws {
        let (code, characters, own): (UInt16, String, NSEvent.ModifierFlags) = switch key {
        case .down: (125, "\u{F701}", [.function, .numericPad])
        case .up: (126, "\u{F700}", [.function, .numericPad])
        case .right: (124, "\u{F703}", [.function, .numericPad])
        case .left: (123, "\u{F702}", [.function, .numericPad])
        case .home: (115, "\u{F729}", .function)
        case .end: (119, "\u{F72B}", .function)
        case .pageUp: (116, "\u{F72C}", .function)
        case .pageDown: (121, "\u{F72D}", .function)
        case .tab: (48, "\t", [])
        case .backTab: (48, "\u{19}", .shift)
        case .enter: (36, "\r", [])
        case .escape: (53, "\u{1b}", [])
        case .space: (49, " ", [])
        // The key code isn't looked at for a letter.
        case .character(let letter): (5, String(letter), [])
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSApp.postEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags.union(own),
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)), atStart: true)
            // Taken off the queue as the app takes it, so it's the current event while it's handled:
            // what a key press changes is told from what a click does by that.
            if let event = NSApp.nextEvent(matching: type == .keyDown ? .keyDown : .keyUp, until: .distantPast, inMode: .default, dequeue: true) {
                window.sendEvent(event)
            }
            try await settle()
        }
    }

    /// SwiftUI gives rows of its own something that can hold the keyboard only in a window that's
    /// ordered in. Nobody sees it, or can click it.
    func orderIn() async throws {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        for _ in 0..<3 { try await settle() }
    }

    /// The topmost row of a list drawn by SwiftUI: what holds the keyboard for it is as wide as the row.
    func firstRow(of list: NSScrollView) -> NSView? {
        func rows(in view: NSView) -> [NSView] {
            (view.acceptsFirstResponder && !(view is NSScroller) && view.bounds.width > list.bounds.width / 2 ? [view] : [])
                + view.subviews.flatMap(rows)
        }
        return rows(in: list).max { $0.convert($0.bounds, to: nil).maxY < $1.convert($1.bounds, to: nil).maxY }
    }

    /// Edit > Select All, sent to whatever has the keyboard as the menu does.
    /// SwiftUI's views answer through their host's supplemental target.
    func selectAll() -> Bool {
        let action = #selector(NSResponder.selectAll(_:))
        var responder = window.firstResponder
        while let current = responder {
            if current.responds(to: action) { return NSApp.sendAction(action, to: current, from: nil) }
            if let target = current.supplementalTarget(forAction: action, sender: nil) { return NSApp.sendAction(action, to: target, from: nil) }
            responder = current.nextResponder
        }
        return false
    }

    /// Esc, for a card's Cancel button: the window offers it to its buttons.
    func cancel() throws { try pressButton("\u{1b}", 53) }

    /// The default button itself. Return typed into a field goes to the field first.
    func pressDefaultButton() throws { try pressButton("\r", 36) }

    private func pressButton(_ characters: String, _ code: UInt16) throws {
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, characters: characters,
                                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        #expect(window.performKeyEquivalent(with: key))
    }

    func settle() async throws {
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.view.layoutSubtreeIfNeeded()
    }

    func wait(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await settle() }
        let holder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nobody"
        try #require(condition(), "Never happened: \(what). The keyboard is with \(holder).", sourceLocation: sourceLocation)
        try await settle()
    }

    func close() {
        window.contentViewController = nil
        window.orderOut(nil)
    }
}

/// A real ZIP in the Browser or in Glance.
@MainActor
private final class OpenArchive {
    let app: AppState
    let model: BrowserModel
    let window: TestWindow
    private let root = AppState()
    private let folder: TemporaryFolder

    init(in place: KeyboardFocusTests.Place) async throws {
        folder = try TemporaryFolder()
        let url = folder.url.appending(path: "Keys.zip")
        try ZipFixture(entries: [.file("alpha.txt", "a"), .file("beta.txt", "b"), .file("gamma.txt", "c")]).write(to: url)
        app = AppState(workspaceOwner: root)
        root.additionalSessions.append(app)
        app.glance.presentsWindow = false
        app.glance.closeMainWindow = {}
        app.openDemo(Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        model = try #require(app.browser)
        if place.isGlance {
            model.glanceViewMode = place == .glanceList ? .list : .icons
            app.glance.collapse(near: .zero, animated: false)
            window = TestWindow(GlanceRoot(glance: app.glance).environment(app), size: CGSize(width: 440, height: 560))
        } else {
            model.viewMode = place == .grid ? .grid : place == .list ? .list : .columns
            window = TestWindow(BrowserView(model: model).environment(app), size: CGSize(width: 1120, height: 700))
        }
        try await window.wait("the files have the keyboard") { [window] in window.isHeld && !window.isEditingText }
    }

    func close() {
        model.isClosed = true
        window.close()
        folder.cleanUp()
    }
}
