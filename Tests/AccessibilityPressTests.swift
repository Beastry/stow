import AppKit
import SwiftUI
import Testing
@testable import Stow

/// Accessibility presses on files, and the reads that follow them (#93). On macOS 27.2 a press on a
/// locked file or on an archive inside an archive, and reading a failure card, overflowed the stack in
/// SwiftUI's label resolution, which ends the test host here.
///
/// The Browser and Glance are the app's own root views in windows nobody sees. They are read and
/// pressed through the `AXUIElement` calls assistive apps make, aimed at this process, so the whole
/// path below the client runs, down to the label and role resolution that recursed. It isn't VoiceOver:
/// no speech, cursor or focus following.
@MainActor
@Suite("Accessibility presses", .serialized)
struct AccessibilityPressTests {
    enum Place: String, CaseIterable, CustomTestStringConvertible {
        case grid, list, columns, glance
        var testDescription: String { rawValue }
    }

    enum Reported: String, CaseIterable, CustomTestStringConvertible {
        case runningApp, fullDisk
        var testDescription: String { rawValue }

        @MainActor var failure: Failure {
            switch self {
            case .runningApp: Failure(Installer.RunningApp(name: "Harbor"), .install, name: "Harbor")
            case .fullDisk: Failure(EngineError(.diskFull), .extract, name: "Parts.zip")
            }
        }
    }

    private let folder: TemporaryFolder

    init() throws { folder = try TemporaryFolder() }

    // MARK: Files

    @Test(arguments: Place.allCases)
    func lockedFileAsksForItsPasswordAndStaysReadable(in place: Place) async throws {
        defer { folder.cleanUp() }
        try Data("hello".utf8).write(to: folder.url.appending(path: "hello.txt"))
        let url = try sevenZip("locked.zip", ["-tzip", "-mem=ZipCrypto", "-pswordfish"], "hello.txt")
        let stage = try await Stage(url, in: place)
        defer { stage.close() }
        let entry = try #require(stage.model.archive.entry(at: "hello.txt"))
        #expect(stage.model.archive.isEncrypted)

        let tile = try await stage.tile(entry)
        #expect(tile.press() == .success)
        let first = try await stage.question()
        #expect(first.purpose == .unlock && !first.isRetry)
        #expect(stage.model.selection == [entry.id])
        try await stage.reads { $0.contains { $0.subrole == "AXSecureTextField" } }
        tile.readAgain()

        stage.session.passwords.answer("guess", to: first.id)
        let retry = try await stage.question(after: first)
        #expect(retry.isRetry)
        let asked = try await stage.reads { $0.contains { $0.says("That password didn’t work") } }

        let cancel = try #require(asked.first { $0.role == "AXButton" && $0.label == "Cancel" })
        #expect(cancel.press() == .success)
        try await stage.reads { !$0.contains { $0.subrole == "AXSecureTextField" } }
        #expect(stage.session.passwords.question == nil && stage.model.activity == nil)
        tile.readAgain()

        // The same file takes another press.
        #expect(try await stage.tile(entry).press() == .success)
        let again = try await stage.question()
        stage.session.passwords.answer(nil, to: again.id)
        try await stage.reads { !$0.contains { $0.subrole == "AXSecureTextField" } }
    }

    @Test(arguments: Place.allCases)
    func unlockedFileOpensAndStaysReadable(in place: Place) async throws {
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "plain.zip")
        try ZipFixture(entries: [.file("hello.txt", "hello"), .file("other.txt", "other")]).write(to: url)
        let stage = try await Stage(url, in: place)
        defer { stage.close() }
        let entry = try #require(stage.model.archive.entry(at: "hello.txt"))
        let tile = try await stage.tile(entry)
        // Opening would start another app on this Mac, so it is cancelled before anything is extracted.
        let model = stage.model
        withObservationTracking { _ = model.selection } onChange: {
            Task { @MainActor in model.cancelActivity() }
        }
        #expect(tile.press() == .success)
        try await stage.reads { _ in model.selection == [entry.id] }
        tile.readAgain()
        #expect(stage.session.passwords.question == nil && model.activity == nil)
    }

    // MARK: Archives inside archives

    @Test(arguments: Place.allCases)
    func innerArchiveOpensInPlaceAndStaysReadable(in place: Place) async throws {
        defer { folder.cleanUp() }
        let stage = try await Stage(outer(holding: "inner.zip") { url in
            try ZipFixture(entries: [.file("Nested Needle.md", "needle")]).write(to: url)
        }, in: place)
        defer { stage.close() }
        let entry = try #require(stage.model.archive.entry(at: "inner.zip"))
        let tile = try await stage.tile(entry)
        #expect(tile.press() == .success)
        try await stage.reads { $0.contains { $0.role == "AXButton" && $0.label.hasPrefix("Nested Needle.md, ") } }
        #expect(stage.model.levels.count == 2 && stage.model.activity == nil)
        tile.readAgain()
    }

    @Test(arguments: Place.allCases)
    func lockedInnerArchiveOpensOnceUnlocked(in place: Place) async throws {
        defer { folder.cleanUp() }
        let stage = try await Stage(outer(holding: "inner.7z") { url in
            try Data("needle".utf8).write(to: folder.url.appending(path: "Nested Needle.md"))
            _ = try sevenZip(url.lastPathComponent, ["-t7z", "-mhe=on", "-pswordfish"], "Nested Needle.md")
        }, in: place)
        defer { stage.close() }
        let tile = try await stage.tile(try #require(stage.model.archive.entry(at: "inner.7z")))
        #expect(tile.press() == .success)
        let first = try await stage.question()
        #expect(first.purpose == .open)
        try await stage.reads { $0.contains { $0.subrole == "AXSecureTextField" } }
        stage.session.passwords.answer("guess", to: first.id)
        let retry = try await stage.question(after: first)
        try await stage.reads { $0.contains { $0.says("That password didn’t work") } }
        stage.session.passwords.answer("swordfish", to: retry.id)
        try await stage.reads { $0.contains { $0.role == "AXButton" && $0.label.hasPrefix("Nested Needle.md, ") } }
        #expect(stage.model.levels.count == 2)
        tile.readAgain()
    }

    // MARK: Failure cards

    /// A press that ends in a failure: the card says why, and its actions work.
    @Test(arguments: Place.allCases)
    func failedPressShowsACardThatCanBeReadAndDismissed(in place: Place) async throws {
        defer { folder.cleanUp() }
        let stage = try await Stage(outer(holding: "inner.zip") { url in
            try Data(repeating: 7, count: 400).write(to: url)
        }, in: place)
        defer { stage.close() }
        let tile = try await stage.tile(try #require(stage.model.archive.entry(at: "inner.zip")))
        #expect(tile.press() == .success)
        try await stage.reads { _ in stage.failure != nil }
        let failure = try #require(stage.failure)
        try await stage.checkCard(for: failure)
        tile.readAgain()
    }

    /// The failures the crash was reported with, shown in one window and then in the other.
    @Test(arguments: Reported.allCases)
    func failureCardStaysReadableFromGlanceToTheFullWindow(reported: Reported) async throws {
        defer { folder.cleanUp() }
        let failure = reported.failure
        let url = folder.url.appending(path: "plain.zip")
        try ZipFixture(entries: [.file("hello.txt", "hello")]).write(to: url)
        let stage = try await Stage(url, in: .glance)
        defer { stage.close() }
        stage.model.previewActivity(.init(step: .extract, itemCount: 1, phase: .failed(failure)))
        try await stage.reads { $0.contains { $0.label == AccessibilityText.failure(failure) } }
        try stage.showFullWindow()
        try await stage.reads { $0.contains { $0.label == AccessibilityText.failure(failure) } }
        for mode in [BrowserModel.ViewMode.list, .columns, .grid] {
            stage.model.viewMode = mode
            try await stage.reads { $0.contains { $0.label == AccessibilityText.failure(failure) } }
        }
        try await stage.checkCard(for: failure)
    }

    /// An archive that couldn't be opened reports it in a sheet.
    @Test func openingFailureSheetStaysReadable() async throws {
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "plain.zip")
        try ZipFixture(entries: [.file("hello.txt", "hello")]).write(to: url)
        let stage = try await Stage(url, in: .grid)
        defer { stage.close() }
        let failure = Failure(EngineError(.notAnArchive), .open, name: "Invoice.pdf")
        stage.session.openFailure = AppState.OpenFailure(failure: failure)
        try await stage.reads { $0.contains { $0.says(failure.title) } }
        stage.session.openFailure = nil
        try await stage.reads { !$0.contains { $0.says(failure.title) } }
    }

    // MARK: Fixtures

    private func sevenZip(_ name: String, _ options: [String], _ file: String) throws -> URL {
        let archive = folder.url.appending(path: name)
        let process = Process()
        process.executableURL = try #require(SevenZip.bundled()).executable
        process.arguments = ["a", "-bso0", "-bsp0"] + options + [archive.path, file]
        process.currentDirectoryURL = folder.url
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return archive
    }

    /// An ordinary ZIP with one archive in it, made by `make`.
    private func outer(holding name: String, _ make: (URL) throws -> Void) throws -> URL {
        let inner = folder.url.appending(path: name), url = folder.url.appending(path: "outer.zip")
        try make(inner)
        let data = try Data(contentsOf: inner)
        try ZipFixture(entries: [.init(name: name, data: data, mode: 0o100644), .file("read me.txt", "read me")]).write(to: url)
        return url
    }
}

// MARK: - The windows

/// One archive in the app's Browser window or in Glance, as a session of its own.
@MainActor
private final class Stage {
    let session: AppState
    let model: BrowserModel
    private let root = AppState()
    private var controller: ArchiveWindowController?
    private var window: NSWindow
    private var sheets: (any NSObjectProtocol)?
    private let listener = AXListener()

    init(_ url: URL, in place: AccessibilityPressTests.Place) async throws {
        session = AppState(workspaceOwner: root)
        root.additionalSessions.append(session)
        session.glance.presentsWindow = false
        session.glance.closeMainWindow = {}
        session.openDemo(Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        model = try #require(session.browser)
        window = NSWindow()
        #expect(listener.isListening)
        switch place {
        case .grid: model.viewMode = .grid
        case .list: model.viewMode = .list
        case .columns: model.viewMode = .columns
        case .glance: break
        }
        // A sheet is a window of its own, and nobody should see it either.
        sheets = NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideSheets() }
        }
        if place == .glance {
            session.glance.collapse(near: .zero, animated: false)
            let glance = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 560),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            glance.identifier = NSUserInterfaceItemIdentifier("glance-test-" + UUID().uuidString)
            glance.contentViewController = NSHostingController(rootView: GlanceRoot(glance: session.glance).environment(session))
            glance.setContentSize(NSSize(width: 440, height: 560))
            show(glance)
        } else {
            try showFullWindow()
        }
    }

    func showFullWindow() throws {
        session.glance.close()
        let controller = ArchiveWindowController(session: session)
        self.controller = controller
        show(try #require(controller.window))
    }

    private func show(_ next: NSWindow) {
        window.orderOut(nil)
        window = next
        next.isReleasedWhenClosed = false
        next.animationBehavior = .none
        next.alphaValue = 0
        next.ignoresMouseEvents = true
        next.orderFrontRegardless()
    }

    private func hideSheets() {
        for sheet in window.sheets { sheet.alphaValue = 0 }
    }

    func close() {
        if let sheets { NotificationCenter.default.removeObserver(sheets) }
        listener.stop()
        if let question = session.passwords.question { session.passwords.answer(nil, to: question.id) }
        model.cancelActivity()
        model.isClosed = true
        window.orderOut(nil)
    }

    var failure: Failure? {
        if case .failed(let failure) = model.activity?.phase { failure } else { nil }
    }

    /// Every element of the window and its sheet, with every attribute read.
    @discardableResult
    func read(together: Bool = false) -> [AXElement] {
        hideSheets()
        window.contentView?.layoutSubtreeIfNeeded()
        let app = AXElement(AXUIElementCreateApplication(getpid()))
        guard let id = window.identifier?.rawValue,
              let shown = app.elements("AXWindows").first(where: { $0.string("AXIdentifier") == id }) else { return [] }
        return shown.tree(together: together)
    }

    /// Reads the tree again and again, through whatever animates meanwhile, until `condition`, then once
    /// more. Returns the tree that met it.
    @discardableResult
    func reads(sourceLocation: SourceLocation = #_sourceLocation,
               until condition: ([AXElement]) -> Bool) async throws -> [AXElement] {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            let elements = read()
            if condition(elements) {
                read(together: true)
                return elements
            }
            // Reading keeps the main thread, which the app needs to get on.
            try await Task.sleep(for: .milliseconds(30))
        }
        Issue.record("The window never showed it: \(read().map(\.summary))", sourceLocation: sourceLocation)
        throw CancellationError()
    }

    func tile(_ entry: ArchiveEntry, sourceLocation: SourceLocation = #_sourceLocation) async throws -> AXElement {
        let label = AccessibilityText.entry(entry)
        let elements = try await reads(sourceLocation: sourceLocation) { $0.contains { $0.role == "AXButton" && $0.label == label } }
        let tile = try #require(elements.first { $0.role == "AXButton" && $0.label == label }, sourceLocation: sourceLocation)
        #expect(tile.actions.contains("AXPress"), sourceLocation: sourceLocation)
        return tile
    }

    func question(after previous: PasswordPrompt.Question? = nil,
                  sourceLocation: SourceLocation = #_sourceLocation) async throws -> PasswordPrompt.Question {
        try await reads(sourceLocation: sourceLocation) { _ in
            session.passwords.question != nil && session.passwords.question?.id != previous?.id
        }
        return try #require(session.passwords.question, sourceLocation: sourceLocation)
    }

    /// The card is one element that says the failure and offers its actions; Dismiss takes it away.
    func checkCard(for failure: Failure, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let spoken = AccessibilityText.failure(failure)
        let elements = try await reads(sourceLocation: sourceLocation) { $0.contains { $0.label == spoken } }
        let card = try #require(elements.first { $0.label == spoken }, sourceLocation: sourceLocation)
        #expect(card.namedAction("Copy Details") != nil, sourceLocation: sourceLocation)
        let dismiss = try #require(card.namedAction("Dismiss"), sourceLocation: sourceLocation)
        #expect(card.perform(dismiss) == .success, sourceLocation: sourceLocation)
        try await reads(sourceLocation: sourceLocation) { !$0.contains { $0.label == spoken } }
        #expect(model.activity == nil, sourceLocation: sourceLocation)
        card.readAgain()
    }
}

// MARK: - The client

/// Asks to be told of changes, as an assistive app does, so the app works them out and posts them, and
/// reads each element it hears about at once.
@MainActor
private final class AXListener {
    private var observer: AXObserver?
    private(set) var isListening = false

    init() {
        let app = AXUIElementCreateApplication(getpid())
        AXObserverCreate(getpid(), { _, element, _, _ in
            // The observer's source is on the main run loop.
            nonisolated(unsafe) let element = element
            MainActor.assumeIsolated { AXElement(element).readAgain() }
        }, &observer)
        guard let observer else { return }
        let results = [kAXCreatedNotification, kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                       kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification, kAXSelectedRowsChangedNotification,
                       kAXSheetCreatedNotification, kAXTitleChangedNotification, kAXValueChangedNotification].map {
            AXObserverAddNotification(observer, app, $0 as CFString, nil)
        }
        isListening = results.allSatisfy { $0 == .success }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func stop() {
        guard let observer else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.observer = nil
    }
}

/// An element as an assistive app holds it: a reference it asks again, across processes or, as here, in one.
@MainActor
private struct AXElement {
    let reference: AXUIElement
    private(set) var values: [String: CFTypeRef] = [:]
    private(set) var actions: [String] = []

    init(_ reference: AXUIElement) { self.reference = reference }

    var role: String { values["AXRole"] as? String ?? "" }
    var subrole: String { values["AXSubrole"] as? String ?? "" }
    /// What's spoken for it.
    var label: String {
        [values["AXDescription"], values["AXTitle"]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
    }
    var summary: String { "\(role) “\(label)” \(values["AXValue"] as? String ?? "")" }

    func says(_ text: String) -> Bool { label.contains(text) || (values["AXValue"] as? String)?.contains(text) == true }

    func string(_ attribute: String) -> String? { copy(attribute) as? String }
    func elements(_ attribute: String) -> [AXElement] { (copy(attribute) as? [AXUIElement] ?? []).map(AXElement.init) }

    /// This element and everything under it, each read in full; `together` asks a second time, for
    /// all of an element's attributes in one request.
    func tree(together: Bool = false, depth: Int = 0) -> [AXElement] {
        guard depth < 60 else { return [] }
        var element = self
        element.readAll(together: together)
        return [element] + element.elements("AXChildren").flatMap { $0.tree(together: together, depth: depth + 1) }
    }

    /// Asks for all of it again, as a client does with an element it kept. It may be gone by now.
    func readAgain() { _ = tree(together: true) }

    func press() -> AXError { perform("AXPress") }
    func perform(_ action: String) -> AXError { AXUIElementPerformAction(reference, action as CFString) }
    /// Named actions arrive as "Name:Dismiss\nTarget:…".
    func namedAction(_ name: String) -> String? { actions.first { $0.hasPrefix("Name:\(name)\n") } }

    private func copy(_ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(reference, attribute as CFString, &value) == .success ? value : nil
    }

    /// Every attribute it lists, one at a time, and its actions.
    private mutating func readAll(together: Bool) {
        var names: CFArray?, all: CFArray?, performable: CFArray?
        AXUIElementCopyAttributeNames(reference, &names)
        // SwiftUI answers for the label without listing it.
        for name in ["AXDescription", "AXTitle"] + (names as? [String] ?? []) { values[name] = copy(name) }
        if together, let names { AXUIElementCopyMultipleAttributeValues(reference, names, [], &all) }
        AXUIElementCopyActionNames(reference, &performable)
        actions = performable as? [String] ?? []
    }
}
