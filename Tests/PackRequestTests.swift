import AppKit
import Testing
@testable import Stow

/// Finder, the Tray and an archive's own window can all ask to pack something while a Pack sheet is
/// open. What's set up in it stays.
@Suite("Pack requests", .serialized)
@MainActor
struct PackRequestTests {
    private func until(_ comment: Comment? = nil, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), comment)
    }

    /// Esc, which is the sheet's Cancel.
    private func cancel(_ sheet: NSWindow) throws {
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        #expect(sheet.performKeyEquivalent(with: key))
    }

    private func files(_ names: [String], in folder: TemporaryFolder) throws -> [URL] {
        try names.map {
            let url = folder.url.appending(path: $0)
            try Data($0.utf8).write(to: url)
            return url
        }
    }

    private func request(_ url: URL) -> PackRequest {
        var request = PackRequest(files: [PackFile(path: url.lastPathComponent, size: 1, isFolder: false, source: url)])
        request.origins = [url]
        return request
    }

    /// The first thing to type in a Pack window is the archive's name. A ZIP's comment had the keyboard, and the
    /// place right under the sentence (#572).
    @Test func theNameHasTheKeyboard() async throws {
        let app = AppState(), draft = ArchiveDraft()
        defer { draft.close() }
        var request = PackRequest(files: SampleArchive.packCandidates)
        request.suggestedNameOverride = "Harbor"
        let window = TestWindow(PackSheet(request: request, draft: draft).environment(app), size: CGSize(width: 580, height: 700))
        defer { window.close() }
        try await window.orderIn()
        try await window.wait("a field has the keyboard") { window.isEditingText }
        let editor = try #require(window.editor)
        #expect(editor.string == "Harbor" && editor.selectedRange().length == 6)
    }

    @Test func anotherRequestWaitsUntilTheSheetHasClosed() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let items = try files(["a.txt", "b.txt", "c.txt"], in: folder)
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.openArchive(named: "Second.zip")
        let controller = ArchiveWindowController(session: session)
        session.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.close() }
        app.lastArchiveSessionID = session.sessionID

        app.pack([items[0]])
        try await until("the first sheet") { window.attachedSheet != nil }
        let first = try #require(window.attachedSheet)
        app.pack([items[1]])
        try await until { app.pendingCommands == 0 }
        app.pack([items[2]])
        try await until { app.pendingCommands == 0 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.attachedSheet === first, "it's the same sheet, with what was typed in it")
        #expect(session.packRequest?.origins == [items[0]])

        // Then one after the other, in the order they were asked for.
        var previous = first
        for item in items.dropFirst() {
            try cancel(previous)
            try await until("the sheet for \(item.lastPathComponent)") {
                session.packRequest?.origins == [item] && window.attachedSheet.map { $0 !== previous } == true
            }
            previous = try #require(window.attachedSheet)
        }
        #expect(session.hasLifetimeWork)
        try cancel(previous)
        try await until("nothing left") { window.attachedSheet == nil && session.packRequests.isEmpty }
        #expect(!session.hasLifetimeWork)
    }

    /// SwiftUI never opens a sheet it's asked for while the last one is still on the window. How long that
    /// lasts after Cancel is a matter of luck, so here it's a window that goes when it's told to.
    @Test func theNextRequestWaitsForTheWindowOfTheLastSheet() async throws {
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        for window in [parent, sheet] {
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
        }
        parent.orderFront(nil)
        defer { parent.close() }
        parent.beginSheet(sheet, completionHandler: nil)
        try await until { sheet.sheetParent === parent }
        let app = AppState(), urls = ["a.txt", "b.txt"].map { URL(filePath: "/tmp/\($0)") }
        app.presentsArchiveWindows = false
        app.askToPack(request(urls[0]))
        app.packSheetWindow = sheet
        app.askToPack(request(urls[1]))

        app.packRequest = nil
        try await Task.sleep(for: .milliseconds(400))
        #expect(app.packRequest == nil && app.packRequests.map(\.origins) == [[urls[1]]])
        parent.endSheet(sheet)
        try await until("the next request") { app.packRequest?.origins == [urls[1]] }
        #expect(sheet.sheetParent == nil)
    }

    /// An archive opened from Finder took over the welcome's session, and the sheet open on it.
    @Test func anArchiveOpenedMeanwhileGetsAWindowOfItsOwn() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let item = try files(["a.txt"], in: folder)[0]
        let app = AppState()
        app.presentsArchiveWindows = false
        app.showMainWindow = {}
        app.pack([item])
        try await until { app.packRequest != nil }
        let archive = folder.url.appending(path: "Other.zip")
        #expect(app.sessionForOpening(archive) !== app)
        #expect(!app.usesBrowserWindow && app.packRequest?.origins == [item])
        app.packRequest = nil
    }

    /// They would have waited for good, out of sight. The first one's sheet hadn't come up yet either: an
    /// archive doesn't close under one.
    @Test func aWaitingRequestOutlivesItsWindow() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.openArchive(named: "Second.zip")
        let urls = ["a.txt", "b.txt", "c.txt"].map { URL(filePath: "/tmp/\($0)") }
        for url in urls { session.askToPack(request(url)) }
        session.closeArchive()
        try await until("the next request in the other window") { app.packRequest != nil }
        #expect(app.packRequests.map(\.origins) == urls.map { [$0] })
        #expect(session.packRequests.isEmpty)
        app.releaseFinishedWork()
        #expect(app.additionalSessions.isEmpty)
    }

    /// Taking a group off the Tray deletes its files, which a request that waits still needs.
    @Test func aWaitingRequestKeepsItsTrayGroup() throws {
        // First: starting Stow clears the groups an earlier one left.
        let app = AppState()
        let group = TrayTemporaryGroups.root().appending(path: "Waiting-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: group) }
        let item = TrayItem(name: "Group", size: 0, url: group, isFolder: true, isTemporaryGroup: true)
        app.tray.items = [item]
        app.askToPack(request(URL(filePath: "/tmp/other")))
        app.askToPack(request(group))
        app.tray.remove(item)
        #expect(FileManager.default.fileExists(atPath: group.path) && app.tray.items == [item])
        #expect(app.tray.temporaryResultToSave == nil)
    }

    // MARK: The folder Stow extracted to

    private func isThere(_ request: PackRequest) -> Bool {
        request.cleanupDirectory.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// As Extract and Repack asks: the files are in a folder of Stow's own.
    private func extracted(_ name: String) throws -> PackRequest {
        let folder = FileManager.default.temporaryDirectory.appending(path: ".stow-staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appending(path: name)
        try Data(name.utf8).write(to: file)
        var request = request(file)
        request.cleanupDirectory = folder
        return request
    }

    /// A second archive's window, on screen but not to be seen.
    private func window(for session: AppState) throws -> NSWindow {
        let controller = ArchiveWindowController(session: session)
        session.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.alphaValue = 0
        window.orderFront(nil)
        return window
    }

    private func archive(_ name: String, in folder: TemporaryFolder) throws -> URL {
        let url = folder.url.appending(path: name)
        try ZipFixture(entries: [.init(name: "Inside.txt", data: Data("inside".utf8), mode: 0o100644)]).write(to: url)
        return url
    }

    /// The closed sheet deleted it in its `onDisappear`, which comes when the next sheet opens.
    @Test func cancelRemovesWhatWasExtracted() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.openArchive(named: "Second.zip")
        let window = try window(for: session)
        defer { window.close() }
        let request = try extracted("a.txt")
        session.askToPack(request)
        try await until("the sheet") { window.attachedSheet != nil }
        #expect(isThere(request))
        try cancel(try #require(window.attachedSheet))
        try await until("its folder is gone") { !isThere(request) }
    }

    @Test func theFolderGoesHoweverTheRequestEnds() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        // Another one in its place.
        var requests = [try extracted("a.txt"), try extracted("b.txt")]
        app.packRequest = requests[0]
        app.packRequest = requests[1]
        try await until("replaced") { !isThere(requests[0]) }
        #expect(isThere(requests[1]))

        // Its window gone before its sheet came up: it comes up elsewhere, with its folder, and the one
        // that waited after it. Then it's cancelled there.
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.openArchive(named: "Second.zip")
        app.packRequest = nil
        requests = [try extracted("c.txt"), try extracted("d.txt")]
        requests.forEach(session.askToPack)
        session.closeArchive()
        try await until("both in the other window") { app.packRequests.map(\.id) == requests.map(\.id) }
        #expect(requests.allSatisfy(isThere))
        app.packRequest = nil
        try await until("the next one") { app.packRequest?.id == requests[1].id }
        try await until("closed") { !isThere(requests[0]) }
        #expect(isThere(requests[1]))

        // Stow quits, with one open and one waiting.
        requests[0] = try extracted("e.txt")
        app.askToPack(requests[0])
        let delegate = AppDelegate()
        delegate.app = app
        #expect(!app.isBusy)
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(!requests.contains(where: isThere))
        app.packRequest = nil
    }

    /// The sheet closes as the pack begins, and the files are what it packs. After a failure they're
    /// still there for Try Again, until nobody can ask for that any more.
    @Test func aPackThatHasBegunKeepsItsFiles() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.openArchive(named: "Second.zip")
        let request = try extracted("a.txt")
        session.askToPack(request)
        chmod(folder.url.path, 0o555)
        defer { chmod(folder.url.path, 0o755) }
        session.packing.start(PackPlan(request: request, options: PackOptions(), name: "Packed", destination: folder.url).job())
        session.packRequest = nil
        try await until("the pack has failed") { !session.packing.isRunning }
        try await Task.sleep(for: .milliseconds(200))
        #expect(isThere(request) && session.packing.hasActivity)

        // The archive closes, and the welcome has the failure from then on.
        session.closeArchive()
        try await until("the window is closed") { session.mainWindowDismissed }
        app.releaseFinishedWork()
        #expect(app.additionalSessions.isEmpty)
        #expect(isThere(request) && app.packing.hasActivity)
        app.packing.dismiss()
        try await until("nobody can try again") { !isThere(request) }
    }

    /// The window can close while Stow still extracts. The sheet then never came up, for good: Stow kept
    /// the files, and took itself to be at work.
    @Test(arguments: [true, false]) func whatWasExtractedComesUpInAnotherWindow(fromTheSecondWindow: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let app = AppState()
        app.presentsArchiveWindows = false
        app.showMainWindow = {}
        app.open(try archive("First.zip", in: folder))
        let second = app.sessionForOpening(folder.url.appending(path: "Second.zip"))
        second.open(try archive("Second.zip", in: folder))
        try await until("both archives") { [app, second].allSatisfy { $0.browser?.isListing == false && $0.browser?.archive.source != nil } }
        let closed = fromTheSecondWindow ? second : app, open = fromTheSecondWindow ? app : second
        closed.extractAndRepack(try #require(closed.browser))
        if fromTheSecondWindow { closed.closeArchive() } else { closed.mainWindowDidClose(.browser) }
        try await until("the sheet in the window that's left") { open.packRequest != nil }
        let request = try #require(open.packRequest)
        #expect(request.suggestedName == (fromTheSecondWindow ? "Second" : "First"))
        #expect(isThere(request) && closed.packRequests.isEmpty && !closed.hasLifetimeWork == fromTheSecondWindow)
        open.packRequest = nil
        try await until("its folder is gone") { !isThere(request) }
    }

    private func opened(_ url: URL) async throws -> (app: AppState, model: BrowserModel) {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.showMainWindow = {}
        app.open(url)
        try await until("the archive") { app.browser?.isListing == false && app.browser?.archive.source != nil }
        return (app, try #require(app.browser))
    }

    /// Nothing said that Stow was extracting, and nothing could stop it, however long it took.
    @Test func extractAndRepackShowsItsProgressAndCanBeStopped() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (app, model) = try await opened(try archive("Big.zip", in: folder))
        app.extractAndRepack(model)
        #expect(model.activity?.step == .extract && model.activity?.phase == .running(0) && model.isRunningStep)
        #expect(app.isBusy)
        model.cancelActivity()
        #expect(model.activity == nil)
        try await Task.sleep(for: .seconds(2))
        #expect(app.packRequests.isEmpty)

        // Left alone, the Pack sheet takes over from the capsule.
        app.extractAndRepack(model)
        try await until("the request") { app.packRequest != nil }
        #expect(model.activity == nil)
        let request = try #require(app.packRequest)
        #expect(request.suggestedName == "Big" && request.initialFormat == .zip && request.files.map(\.path) == ["Inside.txt"])
        #expect(request.directory?.standardizedFileURL.path == folder.url.standardizedFileURL.path)
        app.packRequest = nil
    }

    /// Someone's own "._notes" at the top of the archive wasn't among the files to pack.
    @Test func extractAndRepackTakesFilesNamedLikeAMacsHelpers() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "Trip.zip")
        try ZipFixture(entries: [.file("notes", "notes"), .file("._notes", "my own"), .file("Docs/._deep", "deep")]).write(to: url)
        let (app, model) = try await opened(url)
        app.extractAndRepack(model)
        try await until("the request") { app.packRequest != nil }
        #expect(try #require(app.packRequest).files.map(\.path).sorted() == ["._notes", "Docs", "Docs/._deep", "notes"])
        app.packRequest = nil
    }

    /// It only said what was wrong, in a card without a next step.
    @Test func aFailedExtractAndRepackCanBeTriedAgain() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try archive("Away.zip", in: folder)
        let (app, model) = try await opened(url)
        let bytes = try Data(contentsOf: url)
        try Data("no archive any more".utf8).write(to: url)
        app.extractAndRepack(model)
        try await until("the failure") { if case .failed? = model.activity?.phase { true } else { false } }
        #expect(model.editSession.message == nil && app.packRequests.isEmpty)
        try bytes.write(to: url)
        model.follow(.tryAgain)
        try await until("the request") { app.packRequest != nil }
        app.packRequest = nil
    }

    /// After a crash the next launch removes it: `WorkFolders` has a note of it from the start.
    @Test func theNextLaunchRemovesWhatACrashLeft() async throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let app = AppState()
        app.presentsArchiveWindows = false
        app.showMainWindow = {}
        app.open(try archive("First.zip", in: folder))
        try await until("the archive") { app.browser?.isListing == false && app.browser?.archive.source != nil }
        app.extractAndRepack(try #require(app.browser))
        try await until("the request") { app.packRequest != nil }
        let request = try #require(app.packRequest), name = try #require(request.cleanupDirectory).lastPathComponent
        // Stow's own notes, but only the one of this folder: others can be at work right now.
        let note = String(name.dropFirst()) + ".json"
        let kept = URL.applicationSupportDirectory.appending(path: "Stow/WorkFolders/\(note)")
        try FileManager.default.copyItem(at: kept, to: notes.url.appending(path: note))
        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(!isThere(request) && notes.contents().isEmpty)
        app.packRequest = nil
    }

    /// Packing something from Finder while an archive's window says it can't be opened: closing that
    /// closed the window, and the request stayed behind unseen.
    @Test func aRequestBehindAFailureCardComesUpElsewhere() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.askToPack(request(URL(filePath: "/tmp/a.txt")))
        session.packRequest = request(URL(filePath: "/tmp/b.txt"))
        session.closeWindowWithoutArchive()
        try await until("the request in the other window") { app.packRequest != nil }
        #expect(session.packRequests.isEmpty)
        app.packRequest = nil
    }
}
