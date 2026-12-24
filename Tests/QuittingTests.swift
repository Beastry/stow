import AppKit
import Synchronization
import Testing
@testable import Stow

/// ⌘Q while something has to be asked first. macOS keeps delivering what Finder sends meanwhile.
@Suite("Quitting", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor
struct QuittingTests {
    private func until(_ comment: Comment? = nil, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), comment)
    }

    /// Packs until it's told that it's done.
    @MainActor
    private final class SlowPacker: ArchivePacking {
        var isDone = false

        func pack(_ items: [URL], options: PackOptions, to archive: URL,
                  onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> [URL] {
            while !isDone { try? await Task.sleep(for: .milliseconds(5)) }
            return [archive]
        }
    }

    private final class Answers {
        var replies: [Bool] = [], refusals = 0, asked: [UUID] = []
    }

    private func delegate(for app: AppState) -> (AppDelegate, Answers) {
        app.presentsArchiveWindows = false
        app.showMainWindow = {}
        let delegate = AppDelegate(), answers = Answers()
        delegate.app = app
        delegate.replyToQuit = { answers.replies.append($0) }
        delegate.sayStillRunning = { answers.refusals += 1 }
        return (delegate, answers)
    }

    private func edit(_ session: AppState) throws {
        let browser = try #require(session.browser)
        browser.editSession.delete([try #require(browser.archive.files.first?.path)])
        #expect(browser.asksBeforeClosing)
    }

    @Test func workThatFinderStartedMeanwhileIsNotCutOff() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: file)
        let app = AppState(), packer = SlowPacker()
        app.system.packer = packer
        app.system.reveal = { _ in }
        app.openArchive(named: "First.zip")
        try edit(app)
        let (delegate, answers) = delegate(for: app)
        delegate.confirmEdits = { session in
            app.system.perform(.quickCompress, on: [file])
            session.browser?.editSession.discardChanges()
            return true
        }
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        try await until("an answer") { answers.replies.count == 1 }
        #expect(answers.replies == [false], "quitting now would end the compression")
        try await until("people are told why") { answers.refusals == 1 }
        #expect(app.system.pendingRequests == 1)

        packer.isDone = true
        try await until { app.system.pendingRequests == 0 }
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
        #expect(answers.refusals == 1)
    }

    /// The save itself is work too, but it's over by then.
    @Test func savingOnTheWayOutStillQuits() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "Photos.zip")
        try ZipFixture(entries: [.file("a.txt", "a"), .file("b.txt", "b")]).write(to: url)
        let app = AppState()
        let (delegate, answers) = delegate(for: app)
        app.open(url)
        try await until("the archive") { !app.isOpening && app.browser?.archive.files.count == 2 }
        try edit(app)
        delegate.confirmEdits = { await $0.browser?.saveEdits() ?? false }
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        try await until("an answer") { answers.replies.count == 1 }
        #expect(answers.replies == [true] && answers.refusals == 0)
        #expect(try await ArchiveEngine.shared.list(url).entries.count == 1)
    }

    @Test func anArchiveEditedMeanwhileIsAskedAboutToo() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let other = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        other.openArchive(named: "Second.zip")
        try edit(app)
        let (delegate, answers) = delegate(for: app)
        delegate.confirmEdits = { session in
            answers.asked.append(session.sessionID)
            if session === app { try? edit(other) }
            // Another app's copy can keep a question open however it was answered: once is enough.
            return true
        }
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        try await until("an answer") { answers.replies.count == 1 }
        #expect(answers.asked == [app.sessionID, other.sessionID] && answers.replies == [true])
    }

    @Test func cancellingTheQuestionKeepsStowOpen() async throws {
        let app = AppState()
        app.openArchive(named: "First.zip")
        try edit(app)
        let (delegate, answers) = delegate(for: app)
        delegate.confirmEdits = { _ in false }
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        try await until("an answer") { answers.replies.count == 1 }
        #expect(answers.replies == [false] && answers.refusals == 0)
    }

    /// AppKit waits inside `terminate` for the answers, and the tasks that ask have to run meanwhile.
    @MainActor
    private final class Waiting {
        private(set) var othersRan: Bool?

        func terminate() {
            var ran = false
            Task { ran = true }
            let deadline = Date.now + 2
            while !ran, .now < deadline { RunLoop.main.run(mode: .modalPanel, before: .now + 0.02) }
            othersRan = ran
        }
    }

    enum Caller: String, CaseIterable, CustomTestStringConvertible {
        /// "Pack…" on the way out quits from the task that packed.
        case task
        /// Quit in the menu-bar icon's menu, performed from the main queue once the menu has closed.
        case menuBar
        var testDescription: String { rawValue }
    }

    /// Stow hung with something to ask, until it was forced to quit.
    @Test(arguments: Caller.allCases) func theTasksThatAskCanRunMeanwhile(quittingFrom caller: Caller) async throws {
        let original = ApplicationLifecycle.terminate, waiting = Waiting()
        defer { ApplicationLifecycle.terminate = original }
        ApplicationLifecycle.terminate = { waiting.terminate() }
        let menu = StatusTarget(tray: TrayController(monitorsSystemEvents: false))
        switch caller {
        case .task: Task { ApplicationLifecycle.quit() }
        case .menuBar: DispatchQueue.main.async { menu.perform(.quit) }
        }
        try await until { waiting.othersRan != nil }
        #expect(waiting.othersRan == true)
    }
}
