import AppKit
import Observation
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import Stow

@MainActor
@Suite("Independent archive sessions", .serialized)
struct ArchiveWindowsTests {
    @Test func finderMultiOpenKeepsEveryArchiveAndDeduplicatesCanonicalPaths() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let a = temp.url.appending(path: "a.zip"), b = temp.url.appending(path: "b.zip")
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: a)
        try ZipFixture(entries: [.file("b.txt", "b")]).write(to: b)
        let app = AppState()
        app.presentsArchiveWindows = false
        app.glance.presentsWindow = false
        let store = try #require(UserDefaults(suiteName: UUID().uuidString))
        app.presentationDefaults = store
        app.receive([a, b, a])
        try #require(app.additionalSessions.count == 2)
        try await loaded(app)
        let first = app.additionalSessions[0], second = app.additionalSessions[1]
        #expect(first.browser?.archive.name == "a.zip")
        #expect(second.browser?.archive.name == "b.zip")
        #expect(app.browser == nil, "the welcome's")
        #expect(second.tray === app.tray && second.recents === app.recents)
        #expect(second.passwords !== first.passwords)
        #expect(second.browser?.editingUndoManager !== first.browser?.editingUndoManager)
        let alias = temp.url.appending(path: "alias.zip")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        #expect(app.sessionForOpening(alias) === first)
        second.mainWindowDidClose(.browser)
        await second.closingArchive?.value
        #expect(second.browser == nil && first.browser?.archive.name == "a.zip")
        app.releaseFinishedWork()
        #expect(app.additionalSessions.count == 1)
        first.mainWindowDidClose(.browser)
        await first.closingArchive?.value
        app.releaseFinishedWork()
        #expect(app.additionalSessions.isEmpty)
    }

    @Test func finderReopensHiddenGlanceWithTheSameSelection() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let url = temp.url.appending(path: "Recording.mp3.zip")
        try ZipFixture(entries: [.file("Recording.mp3", "sample")]).write(to: url)
        let app = AppState()
        let suite = UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        store.set("lastUsed", forKey: SettingsKeys.archiveWindowMode)
        store.set("glance", forKey: SettingsKeys.lastArchiveWindow)
        app.presentationDefaults = store
        app.presentsArchiveWindows = false
        app.glance.presentsWindow = false
        app.openPreferred(url)
        let session = try #require(app.archiveSession(for: url))
        session.showMainWindow = { Issue.record("Reopening this archive should present Glance") }
        try await loaded(app)
        let model = try #require(session.browser)
        model.select(["Recording.mp3"])
        session.glance.close()
        app.openPreferred(url)
        #expect(session.glance.isShown && session.browser === model)
        #expect(model.selection == ["Recording.mp3"])
        #expect(app.additionalSessions.count == 1)
    }

    /// ApplicationLifecycle observes the sessions and calls this on every evaluation. A pass that
    /// releases nothing must not count as a change, or it re-evaluates forever and rebuilds the
    /// menu bar each time (File › Open Recent flickered and couldn't open).
    @Test func releasingNothingLeavesObserversAlone() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.openArchive(named: "Second.zip")
        #expect(app.additionalSessions.count == 1)

        let changed = Mutex(false)
        withObservationTracking {
            _ = app.additionalSessions
            _ = app.hasLifetimeWork
        } onChange: {
            changed.withLock { $0 = true }
        }
        app.releaseFinishedWork()
        #expect(!changed.withLock { $0 })
        #expect(app.additionalSessions.count == 1)

        other.mainWindowDidClose(.browser)
        await other.closingArchive?.value
        app.releaseFinishedWork()
        #expect(app.additionalSessions.isEmpty)
    }

    @Test func openingAnotherArchiveKeepsDirtySelectionAndUndoInTheOriginal() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let first = try #require(app.browser)
        let path = try #require(first.archive.files.first?.path)
        first.select([path])
        first.editSession.delete([path])
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.openArchive(named: "Second.zip")
        #expect(app.browser === first && first.editSession.isEdited)
        #expect(!other.browser!.editSession.isEdited)
        #expect(other.browser!.editingUndoManager !== first.editingUndoManager)
        other.mainWindowDidClose(.browser)
        await other.closingArchive?.value
        #expect(first.editSession.isEdited)
        first.editingUndoManager.undo()
        #expect(!first.editSession.isEdited)
    }

    /// SwiftUI aborted when a closed window was laid out while its toolbar's items went with the archive
    /// (#460): the window has to lose its toolbar first, and get it back with its next archive.
    @Test func aClosedWindowLosesItsToolbarBeforeItsArchive() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.openArchive(named: "Second.zip")
        let controller = ArchiveWindowController(session: other)
        other.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.orderFront(nil)
        defer { window.close() }
        try await until { (window.toolbar?.items.count ?? 0) > 1 }

        var toolbarOutlastedArchive: Bool?
        withObservationTracking { _ = other.browser } onChange: {
            MainActor.assumeIsolated { toolbarOutlastedArchive = window.isVisible || window.toolbar != nil }
        }
        window.performClose(nil)
        try await until { other.browser == nil }
        #expect(toolbarOutlastedArchive == false)
        #expect(other.mainWindowDismissed && !window.isVisible)

        other.openArchive(named: "Third.zip")
        window.orderFront(nil)
        try await until { (window.toolbar?.items.count ?? 0) > 1 }
        #expect(other.browser?.archive.name == "Third.zip" && !other.mainWindowDismissed)
    }

    /// Close Archive cleared the archive first and then closed its window, with a toolbar whose items had
    /// gone: what SwiftUI aborted on in #460.
    @Test func closeArchiveTakesTheToolbarBeforeTheArchiveToo() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.openArchive(named: "Second.zip")
        let controller = ArchiveWindowController(session: other)
        other.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.orderFront(nil)
        defer { window.close() }
        try await until { (window.toolbar?.items.count ?? 0) > 1 }

        var toolbarOutlastedArchive: Bool?, hadArchive: Bool?
        withObservationTracking { _ = other.browser } onChange: {
            MainActor.assumeIsolated { toolbarOutlastedArchive = window.isVisible || window.toolbar != nil }
        }
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
            MainActor.assumeIsolated { hadArchive = other.browser != nil }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        other.closeArchive()
        try await until { other.browser == nil }
        #expect(toolbarOutlastedArchive == false && hadArchive == true)
        #expect(!window.isVisible && window.toolbar == nil && other.mainWindowDismissed)
        // The close has nothing left to clear.
        await other.closingArchive?.value
        app.releaseFinishedWork()
        #expect(app.additionalSessions.isEmpty && app.browser?.archive.name == "First.zip")
    }

    /// The Browser hides its title bar's background, and SwiftUI passes that on only to windows of its
    /// own: every archive after the first had a lighter band with a line under it.
    @Test func anotherArchivesTitleBarHasNoBandOfItsOwn() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.openArchive(named: "Second.zip")
        let controller = ArchiveWindowController(session: other)
        other.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.orderFront(nil)
        defer { window.close() }
        try await until { (window.toolbar?.items.count ?? 0) > 1 }
        #expect(window.titlebarAppearsTransparent)

        // The toolbar goes with the archive and comes back with the next one (#460).
        window.performClose(nil)
        try await until { other.browser == nil }
        other.openArchive(named: "Third.zip")
        window.orderFront(nil)
        try await until { (window.toolbar?.items.count ?? 0) > 1 }
        #expect(window.titlebarAppearsTransparent)
    }

    /// Close Archive clears the archive while its window is still open, and a click on the close button can
    /// come before SwiftUI has taken that in. The window then closed with its toolbar on, and SwiftUI could
    /// abort in the next layout, as in #460.
    @Test func aWindowClosedRightAfterItsArchiveLosesItsToolbarBeforeTheNextLayout() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.openArchive(named: "Second.zip")
        let controller = ArchiveWindowController(session: other)
        other.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.orderFront(nil)
        defer { window.close() }
        try await until { (window.toolbar?.items.count ?? 0) > 1 }
        let items = window.toolbar?.items.count, size = window.frame.size, titleBar = window.frame.height - window.contentLayoutRect.height

        other.browser = nil
        #expect(window.isVisible && window.toolbar?.items.count == items, "SwiftUI hasn't noticed yet")
        window.performClose(nil)
        #expect(!window.isVisible)
        // Whatever waits for the run loop comes before the next layout.
        let toolbarIsGone = await withCheckedContinuation { done in
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { done.resume(returning: window.toolbar == nil) } }
        }
        #expect(toolbarIsGone)

        other.openArchive(named: "Third.zip")
        window.orderFront(nil)
        try await until { window.toolbar?.items.count == items }
        #expect(window.frame.size == size && window.frame.height - window.contentLayoutRect.height == titleBar)
    }

    /// It had nothing to show and stayed open, empty, once the failure card was dismissed.
    @Test(arguments: [false, true])
    func anotherArchiveThatCannotBeOpenedLeavesNoEmptyWindow(cancelled: Bool) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let url = temp.url.appending(path: "Not an archive.txt")
        try Data("plain words".utf8).write(to: url)
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(url)
        #expect(other !== app)
        other.open(url)
        let controller = ArchiveWindowController(session: other)
        other.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.orderFront(nil)
        defer { window.close() }
        if cancelled {
            other.cancelOpening()
        } else {
            try await until { other.openFailure != nil && window.attachedSheet != nil }
            #expect(window.isVisible)
            other.openFailure = nil
        }
        try await until { !window.isVisible }
        #expect(!window.isVisible && window.attachedSheet == nil)
        app.releaseFinishedWork()
        #expect(app.additionalSessions.isEmpty)
        #expect(app.browser?.archive.name == "First.zip")
    }

    /// Try Again on the failure card opens in the same window, so it has to stay.
    @Test func openingAgainStraightAwayKeepsTheWindow() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.closeWindowWithoutArchive()
        other.openArchive(named: "Second.zip")
        await other.closingEmptyWindow?.value
        #expect(!other.mainWindowDismissed && other.browser != nil)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }

    /// Extraction and check results rise in the window's corner; packing's sit in the middle. They
    /// covered each other wherever the window is too narrow for both.
    @Test func resultsInTheCornerClearPackingsOnlyWhereTheyWouldMeet() {
        let panel = CGSize(width: BatchStack.width, height: 190)
        let welcome = PackActivityAccessory.clearance(size: panel, windowWidth: WelcomeWindow.size.width)
        #expect(welcome == 190 + Space.s)
        #expect(PackActivityAccessory.clearance(size: panel, windowWidth: 1120) == 0)
        #expect(PackActivityAccessory.clearance(size: panel, windowWidth: 900) == 190 + Space.s)
    }

    @Test func focusAndGlanceOwnershipNeverIncludeAnotherArchiveWindow() throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let second = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        second.openArchive(named: "Second.zip")
        let firstWindow = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let secondWindow = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        app.archiveWindow = firstWindow
        second.archiveWindow = secondWindow
        #expect(app.session(owning: firstWindow) === app)
        #expect(app.session(owning: secondWindow) === second)
        #expect(app.session(owning: NSWindow()) == nil)
        second.glance.presentsWindow = false
        second.glance.closeMainWindow = { second.mainWindowDidClose(.browser) }
        second.glance.collapse(near: .zero, animated: false)
        #expect(second.browser != nil && app.browser != nil)
        #expect(second.glance.isShown && !app.glance.isShown)
    }

    @Test func passwordQuestionsAndBusyStateBelongToTheirSessions() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let second = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        let q1 = PasswordPrompt.Question(archiveName: "a", purpose: .open, isRetry: false)
        let q2 = PasswordPrompt.Question(archiveName: "b", purpose: .open, isRetry: false)
        let a = Task { await app.passwords.ask(q1) }, b = Task { await second.passwords.ask(q2) }
        await Task.yield()
        #expect(app.passwords.question?.id == q1.id && second.passwords.question?.id == q2.id)
        app.passwords.answer("first", to: q1.id)
        #expect(second.passwords.question?.id == q2.id)
        #expect(app.isBusy && app.hasLifetimeWork)
        second.passwords.answer(nil, to: q2.id)
        #expect(await a.value == "first")
        #expect(await b.value == nil)
        #expect(!app.isBusy)
    }

    @Test func serviceSelectionRestoresGlanceAndHonorsAnExplicitFullWindow() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let a = temp.url.appending(path: "a.zip"), b = temp.url.appending(path: "b.zip")
        for url in [a, b] { try ZipFixture(entries: [.file("entry", "content")]).write(to: url) }
        let app = AppState()
        app.presentsArchiveWindows = false
        app.glance.presentsWindow = false
        app.glance.closeMainWindow = {}
        let suite = UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        store.set("glance", forKey: SettingsKeys.lastArchiveWindow)
        app.presentationDefaults = store
        app.system.send([a, b, a])
        try await loaded(app)
        #expect(app.additionalSessions.count == 2)
        let first = try #require(app.archiveSession(for: a))
        let second = try #require(app.archiveSession(for: b))
        let model = try #require(second.browser)
        #expect(second.glance.isShown && app.shouldBrowseInsteadOfQuickExtracting(b))
        second.glance.close()
        #expect(!app.shouldBrowseInsteadOfQuickExtracting(b))
        app.lastArchiveSessionID = second.sessionID
        app.presentMostRecentArchive()
        #expect(second.glance.isShown && second.browser === model)
        var fullPresentations = 0
        second.showMainWindow = { fullPresentations += 1 }
        app.openInBrowser(b)
        #expect(fullPresentations == 1 && !second.glance.isShown && second.browser === model)
        #expect(first.glance.isShown)
    }

    @Test func cancelledOpeningNoLongerCountsAsAnOpenDocument() {
        let app = AppState()
        let url = URL(filePath: "/tmp/\(UUID()).zip")
        app.open(url)
        #expect(app.shouldBrowseInsteadOfQuickExtracting(url))
        app.cancelOpening()
        #expect(app.archiveSession(for: url) == nil)
        #expect(!app.shouldBrowseInsteadOfQuickExtracting(url))
    }

    private func loaded(_ app: AppState) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while app.archiveSessions.contains(where: \.isOpening), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(app.archiveSessions.allSatisfy { !$0.isOpening && $0.openFailure == nil })
    }
}

@MainActor
@Suite("Cross-archive copying", .serialized)
struct ArchiveTransferTests {
    /// A folder can have more in it than what's listed so far, and only that would be copied.
    @Test func nothingIsCopiedFromAnArchiveThatIsStillBeingRead() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let whole = try await model("source.zip", entries: [.file("Folder/a.txt", "alpha")], in: temp.url)
        let source = BrowserModel(archive: whole.archive, isListing: true)
        let target = try await model("target.zip", entries: [.file("keep.txt", "keep")], in: temp.url)
        let transfer = ArchiveTransfer(source: source, entries: [try #require(source.archive.entry(at: "Folder"))])
        await #expect(throws: EngineError.self) { try await transfer.copy(to: target, level: target.level, folder: "") { _ in } }
        #expect(!target.editSession.isEdited)
    }

    @Test func copiesSelectionAsOneUndoableEditAndSavesExactBytes() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = try await model("source.zip", entries: [.file("Folder/a.txt", "alpha"), .file("b.txt", "beta")], in: temp.url)
        let target = try await model("target.zip", entries: [.file("Dest/keep.txt", "keep")], in: temp.url)
        let original = try Data(contentsOf: source.archive.source!.url)
        let transfer = ArchiveTransfer(source: source, entries: [try #require(source.archive.entry(at: "Folder")), try #require(source.archive.entry(at: "b.txt"))])
        try await transfer.copy(to: target, level: target.level, folder: "Dest") { _ in }
        #expect(target.editSession.operations.count == 1)
        #expect(target.archive.entry(at: "Dest/Folder/a.txt") != nil)
        #expect(target.archive.entry(at: "Dest/b.txt") != nil)
        let staged = try #require(target.editSession.source(for: "Dest/b.txt"))
        target.editingUndoManager.undo()
        #expect(!target.editSession.isEdited)
        #expect(FileManager.default.fileExists(atPath: staged.path))
        target.editingUndoManager.redo()
        #expect(target.archive.entry(at: "Dest/b.txt") != nil)
        #expect(await target.saveEdits())
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        let saved = try await ArchiveEngine.shared.list(target.archive.source!.url)
        let reopened = Archive(listing: saved, url: target.archive.source!.url)
        let output = try await Extraction.stage(reopened, selection: nil, near: temp.url, skipSystemFiles: false) { _ in }
        defer { await output.discard() }
        #expect(try String(contentsOf: output.root.appending(path: "Dest/Folder/a.txt"), encoding: .utf8) == "alpha")
        #expect(try String(contentsOf: output.root.appending(path: "Dest/b.txt"), encoding: .utf8) == "beta")
        #expect(try Data(contentsOf: source.archive.source!.url) == original)
    }

    @Test func copiesPendingRenamesAndAddedFilesWithoutSavingSource() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = try await model("source.zip", entries: [.file("old.txt", "original")], in: temp.url)
        let target = try await model("target.zip", entries: [.file("renamed.txt", "existing")], in: temp.url)
        let original = try Data(contentsOf: source.archive.source!.url)
        source.editSession.rename("old.txt", to: "renamed.txt")
        let extra = temp.url.appending(path: "extra.txt")
        try Data("new".utf8).write(to: extra)
        source.editSession.add([extra], into: "")
        let transfer = ArchiveTransfer(source: source, entries: source.archive.files)
        try await transfer.copy(to: target, level: target.level, folder: "", present: { prompt, _ in
            let primary = prompt.choices.firstIndex { $0.role == .primary }
            #expect(primary.map { prompt.choices[$0].title } == "Keep Both")
            return .init(choice: primary ?? 0, suppress: false)
        }) { _ in }
        #expect(source.editSession.operations.count == 2)
        #expect(try Data(contentsOf: source.archive.source!.url) == original)
        #expect(target.archive.entry(at: "renamed 2.txt") != nil)
        #expect(try String(contentsOf: #require(target.editSession.source(for: "renamed 2.txt")), encoding: .utf8) == "original")
        #expect(try String(contentsOf: #require(target.editSession.source(for: "extra.txt")), encoding: .utf8) == "new")
        target.editSession.discardChanges()
    }

    @Test func rejectsStaleSourceAndClosedDestinationWithoutMutatingEither() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = try await model("source.zip", entries: [.file("a.txt", "a")], in: temp.url)
        let target = try await model("target.zip", entries: [.file("b.txt", "b")], in: temp.url)
        let transfer = ArchiveTransfer(source: source, entries: source.archive.files)
        source.editSession.delete(["a.txt"])
        await #expect(throws: (any Error).self) {
            try await transfer.copy(to: target, level: target.level, folder: "") { _ in }
        }
        #expect(!target.editSession.isEdited)
        source.editingUndoManager.undo()
        let current = ArchiveTransfer(source: source, entries: source.archive.files)
        target.cancelTransfers()
        await #expect(throws: (any Error).self) {
            try await current.copy(to: target, level: target.level, folder: "") { _ in }
        }
        #expect(!target.editSession.isEdited)
    }

    @Test func privateTokenSurvivesNativePasteboardEncodingAndCancellationRevokesIt() throws {
        let declarations = try #require(Bundle.main.object(forInfoDictionaryKey: "UTExportedTypeDeclarations") as? [[String: Any]])
        #expect(declarations.contains { $0["UTTypeIdentifier"] as? String == ArchiveTransfer.typeIdentifier })
        let type = try #require(UTType(ArchiveTransfer.typeIdentifier), "SwiftUI must resolve the native drop type")
        #expect(type.conforms(to: .data))
        let source = BrowserModel(archive: Archive(name: "a.zip", format: .zip, files: [ArchiveEntry(path: "a.txt", isFolder: false, size: 1, packedSize: 1, modified: .now)]))
        let token = ArchiveTransfer.register(source: source, entries: source.archive.files)
        let provider = ArchiveDragPromise(fileType: "public.plain-text", delegate: source.dragOut)
        provider.transferToken = token
        provider.userInfo = "a.txt"
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(pasteboard.writeObjects([provider]))
        let bytes = try #require(pasteboard.data(forType: .init(ArchiveTransfer.typeIdentifier)))
        #expect(String(data: bytes, encoding: .utf8) == token)
        ArchiveTransfer.finish(token)
        #expect(ArchiveTransfer.pending[token] == nil)
    }

    @Test func readOnlyAndSelfDropsDoNotStageAnything() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = try await model("source.zip", entries: [.file("a.txt", "a")], in: temp.url)
        let transfer = ArchiveTransfer(source: source, entries: source.archive.files)
        let readOnly = BrowserModel(archive: Archive(name: "read-only.rar", format: .rar, files: []))
        await #expect(throws: (any Error).self) {
            try await transfer.copy(to: readOnly, level: readOnly.level, folder: "") { _ in }
        }
        #expect(readOnly.editSession.showsReadOnly && !readOnly.editSession.isEdited)
        await #expect(throws: (any Error).self) {
            try await transfer.copy(to: source, level: source.level, folder: "") { _ in }
        }
        #expect(!source.editSession.isEdited)
    }

    @Test func nativeDragSurvivesProviderNormalizationButCannotLeakIntoAnotherGesture() throws {
        let source = BrowserModel(archive: Archive(name: "a.zip", format: .zip, files: []))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        // SwiftUI normalizes a file promise to a file URL provider, dropping its extra UTI.
        // The source delegate's active native gesture is the trusted capability boundary.
        board.setString("file:///tmp/placeholder", forType: .fileURL)
        let first = ArchiveTransfer.register(source: source, entries: [])
        ArchiveTransfer.began(token: first, on: board)
        #expect(ArchiveTransfer.takeNativeDrop()?.source === source)
        #expect(ArchiveTransfer.takeNativeDrop() == nil, "Nested drop targets cannot consume a gesture twice")
        ArchiveTransfer.finish(first)
        #expect(ArchiveTransfer.takeNativeDrop() == nil)
        #expect(ArchiveTransfer.pending[first] == nil)

        let second = ArchiveTransfer.register(source: source, entries: [])
        ArchiveTransfer.began(token: second, on: board)
        board.clearContents()
        board.setString("file:///tmp/external", forType: .fileURL)
        #expect(ArchiveTransfer.takeNativeDrop() == nil, "A new external drag must not reuse the internal capability")
        ArchiveTransfer.finish(second)
        #expect(ArchiveTransfer.pending[second] == nil)
        let unused = ArchiveTransfer.register(source: source, entries: [])
        ArchiveTransfer.began(token: unused, on: board)
        ArchiveTransfer.finish(unused)
        #expect(ArchiveTransfer.pending[unused] == nil, "A completed external drop must not leave a replayable capability")
    }

    @Test func externalSourceChangeIsRejectedEvenBeforeTheWatcherNotifies() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = try await model("source.zip", entries: [.file("a.txt", "a")], in: temp.url)
        let target = try await model("target.zip", entries: [.file("b.txt", "b")], in: temp.url)
        let transfer = ArchiveTransfer(source: source, entries: source.archive.files)
        try ZipFixture(entries: [.file("a.txt", "replaced externally")]).write(to: source.archive.source!.url)
        await #expect(throws: (any Error).self) {
            try await transfer.copy(to: target, level: target.level, folder: "") { _ in }
        }
        #expect(!target.editSession.isEdited)
    }

    @Test(arguments: [false, true])
    func encryptedSourceRequestsItsOwnPasswordAndCanCancel(cancel: Bool) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let files = temp.url.appending(path: "Files"), output = temp.url.appending(path: "Output")
        let work = temp.url.appending(path: "Work")
        for url in [files, output, work] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        try Data("encrypted bytes".utf8).write(to: files.appending(path: "secret.txt"))
        let engine = try #require(SevenZip.bundled())
        let request = CreateRequest(operationID: UUID().uuidString, archiveName: "Encrypted",
                                    format: .zip, password: "drag-secret", verify: true)
        _ = try await engine.create(request, from: files, into: output, work: work) { _ in }
        let url = output.appending(path: "Encrypted.zip")
        let source = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        let target = try await model("target.zip", entries: [.file("b.txt", "b")], in: temp.url)
        let prompt = PasswordPrompt()
        source.passwords = PasswordHook(prompt: prompt)
        target.receiveTransfer(ArchiveTransfer(source: source, entries: source.archive.files), into: "", level: target.level)
        let deadline = ContinuousClock.now + .seconds(15)
        while prompt.question == nil, source.isTransferring, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let question = try #require(prompt.question)
        #expect(question.archiveName == "Encrypted.zip")
        if cancel { source.cancelTransfers() }
        else { prompt.answer("drag-secret", to: question.id) }
        while source.isTransferring, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!source.isTransferring && !target.isTransferring && prompt.question == nil)
        if cancel { #expect(!target.editSession.isEdited) }
        else {
            #expect(target.editSession.isEdited)
            #expect(try String(contentsOf: #require(target.editSession.source(for: "secret.txt")), encoding: .utf8) == "encrypted bytes")
            #expect(source.level.password == "drag-secret")
            target.editSession.discardChanges()
        }
    }

    private func model(_ name: String, entries: [ZipFixture.Entry], in folder: URL) async throws -> BrowserModel {
        let url = folder.appending(path: name)
        try ZipFixture(entries: entries).write(to: url)
        return BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
    }
}
