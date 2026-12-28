import AppKit
import Darwin

/// Takes a copy of a finished Stow through what has only ever gone wrong in finished builds: windows that
/// close while Stow is busy, a new archive's window, the way to Glance and back, extracting, quitting.
/// `scripts/check-release-build.py` starts the copy, opens the archives with it as Finder would, and says
///
///     -StowReleaseRun <folder> -StowReleaseRunSteps close:glance:second:3
///     -StowReleaseRunArchives First.zip,Second.zip -StowExtractFolder <folder>/Out
///
/// The steps are `close:<how>:<which window>:<times>`, `extract`, `pack:<folder in Out>`, `new-archive` and
/// `glance:<times>`. `close`
/// always closes the last archive's window: the first archive's needs one archive, a second one's needs two. The
/// script opens `Out` with the archives, so that Stow may write there with no more rights than a released one
/// has, and names them, because Stow can't list `<folder>`. Before and after each step Stow prints a
/// `release-run` line, and `exited` when it quits in good order: without that one it crashed or was stopped.
/// Nothing here runs without the argument.
@MainActor
enum ReleaseRun {
    static func start(app: AppState) {
        guard let folder = LaunchArguments.folder("StowReleaseRun") else { return }
        func list(_ key: String) -> [String] { (LaunchArguments.string(key) ?? "").split(separator: ",").map(String.init) }
        let session = ReleaseRunSession(app: app, folder: folder)
        Task { await session.run(list("StowReleaseRunSteps"), opening: list("StowReleaseRunArchives").map { folder.appending(path: $0) }) }
    }
}

/// Keeps the main thread busy for 4 ms out of every 12, as a Mac with a lot to do does. A closed window is laid
/// out a few more times, and what comes in between decides whether SwiftUI trips over it (#460): with this,
/// Stow from before #529 crashed in 18 of 26 closes, and in 3 of 10 when the main thread was only woken.
nonisolated private final class BusyMainThread: Sendable {
    init() {
        let thread = Thread { [weak self] in
            while self != nil {
                DispatchQueue.main.async { usleep(4_000) }
                usleep(8_000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }
}

@MainActor
struct ReleaseRunSession {
    /// How an archive's window goes: the rows of the table in #529.
    enum Closing: String {
        case small, many, extracted, button, reopened, glance, quit
        case closeArchive = "close-archive", closeArchiveInGlance = "close-archive-in-glance"
    }

    /// Alone, or beside another archive's window.
    enum Place: String { case first, second }

    private struct Stuck: Error { let what: String }

    let app: AppState
    let folder: URL

    func run(_ steps: [String], opening archives: [URL]) async {
        report("started \(getpid())")
        atexit { _ = "release-run exited\n".withCString { write(STDOUT_FILENO, $0, strlen($0)) } }
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return fail("the display is asleep, and nothing is drawn then") }
        do {
            try await settleIn(archives)
            for step in steps {
                let words = step.split(separator: ":").map(String.init)
                switch words.first {
                case "close":
                    guard words.count == 4, let way = Closing(rawValue: words[1]), let place = Place(rawValue: words[2]),
                          let rounds = Int(words[3]) else { return fail("no such step: \(step)") }
                    let busy = BusyMainThread()
                    for round in 0..<rounds { try await close(archives, way, place, round) }
                    withExtendedLifetime(busy) {}
                case "extract": try await extract()
                case "pack": try await pack(words.dropFirst().joined(separator: ":"))
                case "new-archive": try await newArchive()
                case "glance": try await glance(times: words.count > 1 ? Int(words[1]) ?? 1 : 1)
                default: return fail("no such step: \(step)")
                }
            }
        } catch { return fail((error as? Stuck)?.what ?? "\(error)") }
        quit()
    }

    /// Everything the script opened is there. The folder it opened, for Stow to extract into, asks to be packed.
    private func settleIn(_ archives: [URL]) async throws {
        try await until("the archives didn't open") { archives.allSatisfy { isOpen($0) } }
        try await until("the folder to extract into didn't arrive") { app.archiveSessions.contains { $0.packRequest != nil } }
        for session in app.archiveSessions { session.packRequest = nil }
        try await until("the Pack sheet didn't close") { !NSApp.windows.contains { $0.isVisible && $0.sheetParent != nil } }
        report("ready")
    }

    // MARK: - Closing

    /// The first round takes the window that came with the launch: that one crashed most often (#460).
    private func close(_ archives: [URL], _ way: Closing, _ place: Place, _ round: Int) async throws {
        for url in archives where !isOpen(url) { try await open(url) }
        guard let url = archives.last, let session = app.archiveSession(for: url),
              (app.archiveSessions.count { $0.browser != nil } == 1) == (place == .first) else { throw Stuck(what: "the archives came up in other windows") }
        switch way {
        case .extracted:
            guard let model = session.browser else { throw Stuck(what: "no archive") }
            try await extractAll(model)
        case .glance, .closeArchiveInGlance:
            session.glance.collapse(animated: true)
            try await until("Glance didn't open") { session.glance.window?.isVisible == true && session.archiveWindow?.isVisible != true }
            await settle(.milliseconds(400))
            guard way == .glance else { break }
            session.glance.expand(byKeyboard: false)
            try await until("the full window didn't come back") { session.archiveWindow?.isVisible == true && !session.glance.isShown }
            await settle(.milliseconds(400))
        default: break
        }
        // The last line before a crash says which way the window was closed.
        report("close \(way.rawValue) \(place.rawValue) \(round)")
        switch way {
        case .button: session.archiveWindow?.standardWindowButton(.closeButton)?.performClick(nil)
        case .closeArchive, .closeArchiveInGlance: session.closeArchive()
        case .reopened:
            session.archiveWindow?.performClose(nil)
            await settle(.milliseconds(120))
            try await open(url).archiveWindow?.performClose(nil)
        case .quit:
            session.archiveWindow?.performClose(nil)
            await settle(.milliseconds(50))
            return quit()
        default: session.archiveWindow?.performClose(nil)
        }
        var wasClosed = false, again = way == .reopened
        try await until(session.archiveWindow?.isVisible == true ? "the window didn't close" : "the window closed, and its archive stayed") {
            guard isOpen(url) else { return true }
            // Behind another app, Stow reopens itself to bring a window forward (`presentWindow`). When that
            // arrives after the window has closed, the archive is shown again. Said here, and closed once more.
            if session.mainWindowDismissed { wasClosed = true }
            if wasClosed, !again, let window = session.archiveWindow, window.isVisible {
                again = true
                report("came-back \(way.rawValue) \(place.rawValue) \(round)")
                window.performClose(nil)
            }
            return false
        }
        await settle(.milliseconds(350))
        report("closed \(way.rawValue) \(place.rawValue) \(round)")
    }

    // MARK: - A new archive, extracting, Glance

    /// It opens in front of the archive. The first one after a launch with an archive opened behind it, because
    /// closing a welcome window that wasn't there brought the archive forward.
    private func newArchive() async throws {
        func window() -> NSWindow? { ApplicationLifecycle.window(for: "creation", in: NSApp.windows) }
        report("new-archive")
        app.beginNewArchive()
        try await until("the new archive's window didn't open") { window() != nil }
        // Whatever comes forward after it has done so by then.
        await settle(.milliseconds(700))
        guard let window = window(), NSApp.orderedWindows.first(where: { $0.isVisible && $0.canBecomeMain }) === window else {
            throw Stuck(what: "the new archive's window was behind another one")
        }
        app.discardArchiveDraft()
        try await until("the new archive's window didn't close") { !window.isVisible }
        await settle(.milliseconds(350))
    }

    private func extract() async throws {
        for session in app.archiveSessions {
            if let model = session.browser { try await extractAll(model) }
        }
    }

    /// The script waits longer for the next line after `extract`.
    private func extractAll(_ model: BrowserModel) async throws {
        let name = model.archive.name
        report("extract \(name)")
        let started = ContinuousClock.now
        model.extractAll()
        var failure: Failure?
        try await until("Extract All didn't finish", within: .seconds(120)) {
            if case .failed(let reason) = model.activity?.phase { failure = reason }
            return failure != nil || model.activity?.phase == .done
        }
        if let failure { throw Stuck(what: "\(name) wasn't extracted: \(failure.title)") }
        report("extracted \(Int((ContinuousClock.now - started) / .milliseconds(1))) \(name)")
    }

    /// Something in `Out`, packed beside it, as Pack does once a folder is chosen.
    private func pack(_ name: String) async throws {
        let out = folder.appending(path: "Out", directoryHint: .isDirectory)
        report("pack \(name)")
        await MemoryRunSession.startPacking(out.appending(path: name), into: out, with: app)
        var failure: Failure?
        try await until("\(name) wasn't packed", within: .seconds(120)) {
            if case .failed(let reason) = app.packing.activity?.phase { failure = reason }
            return failure != nil || app.packing.activity?.phase == .done
        }
        if let failure { throw Stuck(what: "\(name) wasn't packed: \(failure.title)") }
        report("packed \(name)")
    }

    private func glance(times: Int) async throws {
        let session = app.archiveSessions.first { $0.browser != nil }
        guard let session else { throw Stuck(what: "no archive") }
        for time in 0..<times {
            report("glance \(time)")
            session.glance.collapse(animated: true)
            try await until("Glance didn't open") { session.glance.window?.isVisible == true && session.archiveWindow?.isVisible != true }
            await settle(.milliseconds(400))
            report("full-window \(time)")
            session.glance.expand(byKeyboard: false)
            try await until("the full window didn't come back") { session.archiveWindow?.isVisible == true && !session.glance.isShown }
            await settle(.milliseconds(400))
        }
        guard session.browser?.visibleEntries.isEmpty == false else { throw Stuck(what: "the files were gone after Glance") }
    }

    // MARK: -

    private func isOpen(_ url: URL) -> Bool {
        guard let session = app.archiveSession(for: url), let browser = session.browser else { return false }
        return !browser.isListing && !session.isOpening
    }

    @discardableResult
    private func open(_ url: URL) async throws -> AppState {
        app.openInBrowser(url)
        try await until("\(url.lastPathComponent) didn't open") { isOpen(url) && app.archiveSession(for: url)?.archiveWindow?.isVisible == true }
        guard let session = app.archiveSession(for: url) else { throw Stuck(what: "no window for \(url.lastPathComponent)") }
        await settle(.milliseconds(300))
        return session
    }

    /// As ⌘Q does.
    private func quit() {
        report("quitting")
        ApplicationLifecycle.quit()
    }

    private func fail(_ reason: String) {
        report("stuck \(reason)")
        exit(1)
    }

    private func report(_ line: String) {
        print("release-run \(line)")
        fflush(stdout)
    }

    private func settle(_ duration: Duration) async { try? await Task.sleep(for: duration) }

    private func until(_ problem: @autoclosure () -> String, within limit: Duration = .seconds(20), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Stuck(what: problem()) }
            await settle(.milliseconds(10))
        }
    }
}
