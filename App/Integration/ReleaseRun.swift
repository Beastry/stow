import AppKit
import CryptoKit
import Darwin
import Quartz

/// Takes a copy of a finished Stow through what has only ever gone wrong in finished builds: windows that
/// close while Stow is busy, a new archive's window, the way to Glance and back, extracting, quitting.
/// `scripts/check-release-build.py` starts the copy, opens the archives with it as Finder would, and says
///
///     -StowReleaseRun <folder> -StowReleaseRunSteps close:glance:second:3
///     -StowReleaseRunArchives First.zip,Second.zip -StowExtractFolder <folder>/Out
///
/// The steps are `close:<how>:<which window>:<times>`, `extract`, `everyday`, `group:<archive in Out>`, `install`,
/// `pack:<folder in Out>`, `pack-at-once:<folder in Out>`, `cancel-pack:<folder in Out>`, `new-archive`,
/// `glance:<times>`, `recent:<archive>`, `forward:again`, `forward:file` and `forward:tray`. `close` always closes
/// the last archive's window: the first archive's needs one archive, a second one's needs two. `recent` opens what an
/// earlier run had open. `forward` asks the script for help: at `behind` it brings another app forward, and at
/// `again` or `file` it opens Stow, or the archive; `tray` is Stow's own doing.
/// The script opens `Out` with the archives, so that Stow may write there with no more rights than a released one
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

    /// What Stow looks like when it's opened again, behind another app. Later ones use what the ones before left.
    enum Before: String, CaseIterable {
        /// As it started, with nothing done to it yet.
        case start
        case window, glance, minimized, hidden, windowAndTray = "window-tray", glanceAndTray = "glance-tray"
        /// No window at all, and then the welcome that came for it.
        case closed, welcome, closedWithTray = "closed-tray"
        var hasTray: Bool { [.windowAndTray, .glanceAndTray, .closedWithTray].contains(self) }
    }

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
                case "everyday": for url in archives { try await everyday(url) }
                case "group": try await group(words.dropFirst().joined(separator: ":"))
                case "install": for url in archives { try await install(from: url) }
                case "pack": try await pack(words.dropFirst().joined(separator: ":"))
                case "pack-at-once": try await packAtOnce(words.dropFirst().joined(separator: ":"))
                case "cancel-pack": try await cancelPack(words.dropFirst().joined(separator: ":"))
                case "new-archive": try await newArchive()
                case "glance": try await glance(times: words.count > 1 ? Int(words[1]) ?? 1 : 1)
                case "recent": try await openRecent(words.dropFirst().joined(separator: ":"))
                case "forward":
                    guard words.count == 2, ["again", "file", "tray"].contains(words[1]), let url = archives.first else { return fail("no such step: \(step)") }
                    for before in Before.allCases { try await comeForward(from: before, by: words[1], url) }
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

    /// What people do with an archive (#570): look into a folder, preview a file, close it, open it again and extract
    /// some of it. It holds one folder with `make_tree`'s files in it.
    private func everyday(_ url: URL) async throws {
        guard let first = app.archiveSession(for: url), let model = first.browser,
              let top = model.archive.children(of: "").first(where: { $0.isFolder }) else { throw Stuck(what: "no folder in the archive") }
        report("everyday \(url.lastPathComponent)")
        func entry(_ path: String, in archive: Archive) throws -> ArchiveEntry {
            guard let entry = archive.entry(at: top.path + "/" + path) else { throw Stuck(what: "no \(path) in \(url.lastPathComponent)") }
            return entry
        }
        let note = try entry("Notes/会议记录.txt", in: model.archive)
        model.open(try entry("Notes", in: model.archive))
        try await until("the folder didn't open") { model.folder == top.path + "/Notes" }
        model.select([note.id])
        model.run(.quickLook)
        try await until("the preview didn't open") { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }
        await settle(.milliseconds(500))
        let file = try await model.previewFile(for: note, in: model.archive)
        report("previewed \(SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined())")
        QLPreviewPanel.shared().orderOut(nil)
        try await until("the preview didn't close") { !QLPreviewPanel.shared().isVisible }
        first.archiveWindow?.performClose(nil)
        try await until("the window didn't close") { !isOpen(url) }

        guard let again = try await open(url).browser else { throw Stuck(what: "it didn't open again") }
        again.run(.extract, on: try ["Notes", "Read Me.txt", "Tools/run.sh"].map { try entry($0, in: again.archive) })
        var failure: Failure?
        try await until("the selection wasn't extracted", within: .seconds(60)) {
            if case .failed(let reason) = again.activity?.phase { failure = reason }
            return failure != nil || again.activity?.phase == .done
        }
        if let failure { throw Stuck(what: "the selection wasn't extracted: \(failure.title)") }
        report("extracted-some \(url.lastPathComponent)")
    }

    /// Files put into a new folder of an archive in `Out`, which is saved, and a new archive packed beside it from what
    /// `everyday` left there, with a folder around it and an empty one (#564).
    private func group(_ name: String) async throws {
        let out = folder.appending(path: "Out", directoryHint: .isDirectory)
        report("group \(name)")
        guard let model = try await open(out.appending(path: name)).browser,
              let top = model.archive.children(of: "").first(where: { $0.isFolder }) else { throw Stuck(what: "no folder in \(name)") }
        model.open(top)
        try await until("the folder didn't open") { model.folder == top.path }
        // Not "Notes": `zip` doesn't say how it writes the names in there, and Stow leaves such items where they are.
        model.makeFolder(holding: ["Tools", "Read Me.txt"].compactMap { model.archive.entry(at: top.path + "/" + $0) })
        model.renameText = "Together"
        model.commitRename()
        guard model.selection == [top.path + "/Together"], await model.saveEdits(present: { prompt, _ in
            fail("a question came up while saving: \(prompt.title)")
            return .init(choice: 0, suppress: false)
        }) else { throw Stuck(what: "\(name) wasn't saved: \(model.editSession.message ?? "no reason given")") }
        report("grouped \(name)")

        app.beginNewArchive()
        guard let draft = app.archiveDraft else { throw Stuck(what: "no new archive") }
        draft.name = "Grouped"
        let chosen = ["Notes", "Read Me.txt"]
        await draft.add(chosen.map { out.appending(path: $0) })
        draft.makeFolder(holding: Set(chosen))
        draft.renameText = "Together"
        draft.commitRename()
        draft.makeFolder()
        draft.renameText = "Empty"
        draft.commitRename()
        await draft.prepareSave()?.value
        guard let request = draft.packRequest else { throw Stuck(what: "the new archive didn't get to the Pack window: \(draft.problem ?? "no reason given")") }
        MemoryRunSession.startPacking(request, into: out, with: app)
        var failure: Failure?
        try await until("the new archive wasn't packed", within: .seconds(60)) {
            if case .failed(let reason) = app.packing.activity?.phase { failure = reason }
            return failure != nil || app.packing.activity?.phase == .done
        }
        if let failure { throw Stuck(what: "the new archive wasn't packed: \(failure.title)") }
        // Its Pack window would have shown that; here it would stay in Stow's window as a result to look at.
        app.packing.dismiss()
        let window = ApplicationLifecycle.window(for: "creation", in: NSApp.windows)
        draft.packRequest = nil
        try await until("the Pack window didn't close") { window?.attachedSheet == nil }
        app.discardArchiveDraft()
        try await until("the new archive's window didn't close") { window?.isVisible != true }
        report("packed-group Grouped")
    }

    /// Its app into `Out`, where an older one is: no is no, and yes replaces it (#570).
    private func install(from url: URL) async throws {
        guard let archive = app.archiveSession(for: url)?.browser?.archive, let entry = archive.installable else { throw Stuck(what: "no app to install") }
        let out = folder.appending(path: "Out", directoryHint: .isDirectory), target = out.appending(path: entry.name)
        let old = Installer.version(of: target)
        report("install \(entry.name) over \(old ?? "nothing")")
        do {
            _ = try await Installer.installApp(entry, from: archive, into: out, removeQuarantine: false,
                                               ask: { if case .replaceApp = $0 { .cancel } else { .proceed } }, onProgress: { _ in })
            throw Stuck(what: "the app was installed without a yes")
        } catch let error as EngineError where error.failure == .cancelled {}
        guard let old, Installer.version(of: target) == old else { throw Stuck(what: "the old app went although nobody said yes") }
        let outcome = try await Installer.installApp(entry, from: archive, into: out, removeQuarantine: false, ask: { _ in .proceed }, onProgress: { _ in })
        guard outcome.isComplete, outcome.replaced, outcome.app == target else { throw Stuck(what: "the new app isn't in the old one's place") }
        report("installed \(Installer.version(of: target) ?? "?")")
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

    /// Something in `Out` packed beside it by a preset picked in Finder's menu (#567): from the request Finder's
    /// extension posts to the folder's bookmark, with no window and nothing asked.
    private func packAtOnce(_ name: String) async throws {
        let out = folder.appending(path: "Out", directoryHint: .isDirectory), system = app.system, defaults = UserDefaults.standard
        report("pack-at-once \(name)")
        var presets = PackPresets()
        let preset = try presets.save(PackPreset(name: "Check", settings: .init(PackOptions()), nameTemplate: "{name} {preset}",
                                                 destination: .init(remembering: out), packsAtOnce: true))
        // Over the settings, and only for this.
        let settings = defaults.volatileDomain(forName: UserDefaults.argumentDomain), reveal = system.reveal, explainer = system.explainer
        defaults.setVolatileDomain(settings.merging([PackPresets.key: presets.encoded]) { $1 }, forName: UserDefaults.argumentDomain)
        defer {
            defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
            (system.reveal, system.explainer) = (reveal, explainer)
        }
        var made: [URL] = [], failure: Failure?
        system.reveal = { made = $0 }
        system.explainer = { problem, _ in failure = problem; return nil }
        system.receive(try Handoff().send(HandoffRequest(action: .compressWithPreset, ref: preset.id, paths: [out.appending(path: name).path])))
        try await until("\(name) wasn't packed at once", within: .seconds(60)) { system.pendingRequests == 0 }
        if let failure { throw Stuck(what: "\(name) wasn't packed at once: \(failure.title)") }
        guard let archive = made.first else { throw Stuck(what: "\(name) wasn't packed at once: the Pack window or a question came instead") }
        report("packed-at-once \(archive.lastPathComponent)")
    }

    /// Compress with Stow… in Finder's menu while Stow has no window, and then Cancel: the window it brought is
    /// gone again, and Finder is in front (#572).
    private func cancelPack(_ name: String) async throws {
        report("cancel-pack \(name)")
        for session in app.archiveSessions { session.archiveWindow?.performClose(nil) }
        app.welcomeWindow?.performClose(nil)
        try await until("windows didn't close: \(Self.workWindows)") { !ApplicationLifecycle.hasWorkWindow }
        await settle(.milliseconds(500))
        let item = folder.appending(path: "Out", directoryHint: .isDirectory).appending(path: name)
        app.system.receive(try Handoff().send(HandoffRequest(action: .compress, paths: [item.path])))
        try await until("the Pack window didn't open") { app.welcomeWindow?.attachedSheet != nil }
        await settle(.seconds(1))
        guard let sheet = app.welcomeWindow?.attachedSheet,
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}",
                                            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53),
              sheet.performKeyEquivalent(with: escape) else { throw Stuck(what: "Esc didn't reach the Pack window") }
        try await until("Cancel left Stow's window behind: \(Self.workWindows)") { !ApplicationLifecycle.hasWorkWindow }
        try await until("Cancel didn't go back to Finder") { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" }
        report("cancelled-pack \(name)")
    }

    /// After an update, what the version before knew is still there.
    private func openRecent(_ name: String) async throws {
        report("recent \(name)")
        guard let entry = app.recents.visible.first(where: { $0.name == name }) else { throw Stuck(what: "\(name) isn't in Open Recent any more") }
        app.openRecent(entry)
        try await until("\(name) didn't open from Open Recent") { isOpen(entry.url) }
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

    // MARK: - Opened again

    /// `way`: "again" is Stow itself, as from the Dock or Spotlight, "file" the archive, as from Finder, and "tray"
    /// Open Stow in the menu of the menu-bar icon. What was there has to be in front then, by what macOS says of all
    /// windows. A Tray that was opened meanwhile kept Glance behind the other app up to 0.1.27. What's wrong is said,
    /// and the next one tried.
    private func comeForward(from before: Before, by way: String, _ url: URL) async throws {
        let name = "\(before.rawValue) \(way)"
        app.tray.hide()
        NSApp.unhideWithoutActivation()
        if ![.welcome, .closedWithTray].contains(before) {
            let session = try await open(url)
            if session.glance.isShown {
                session.glance.expand(byKeyboard: false)
                try await until("the full window didn't come back") { session.archiveWindow?.isVisible == true && !session.glance.isShown }
                await settle(.milliseconds(400))
            }
        }
        let session = app.archiveSession(for: url)
        switch before {
        case .glance, .glanceAndTray:
            session?.glance.collapse(animated: true)
            try await until("Glance didn't open") { session?.glance.window?.isVisible == true && session?.archiveWindow?.isVisible != true }
        case .minimized:
            session?.archiveWindow?.miniaturize(nil)
            try await until("the window wasn't minimized") { session?.archiveWindow?.isMiniaturized == true }
        case .closed, .closedWithTray:
            session?.archiveWindow?.performClose(nil)
            app.welcomeWindow?.performClose(nil)
            try await until("the windows didn't close") { !NSApp.windows.contains(where: ApplicationLifecycle.countsAsWorkWindow) }
        case .welcome where session?.archiveWindow?.isVisible == true:
            // The one before opened the archive.
            session?.archiveWindow?.performClose(nil)
            try await until("the window didn't close") { !NSApp.windows.contains(where: ApplicationLifecycle.countsAsWorkWindow) }
            // SwiftUI loses a request that comes in the same turn as the close. Nobody is that quick.
            await settle(.milliseconds(300))
            app.presentMostRecentArchive()
            try await until("the welcome didn't come") { app.welcomeWindow?.isVisible == true }
        default: break
        }
        await settle(.milliseconds(500))
        report("behind \(name)")
        if before == .hidden { NSApp.hide(nil) }
        try await until("the other app didn't come forward") { !NSApp.isActive && !Self.isInFront(NSApp.windows) }
        if before.hasTray {
            app.tray.show()
            try await until("the Tray didn't open") { NSApp.windows.contains { $0 is TrayPanel && $0.isVisible } }
        }
        await settle(.milliseconds(500))

        report("\(way) \(name)")
        if way == "tray" { app.presentMostRecentArchive() }
        let started = ContinuousClock.now
        func expected() -> NSWindow? {
            // Closed, Stow has only the welcome to show. An archive that's opened again may come in either window.
            if way != "file", [.closed, .welcome, .closedWithTray].contains(before) { return app.welcomeWindow }
            let session = app.archiveSession(for: url)
            return [session?.archiveWindow, session?.glance.window].compactMap { $0 }.first { $0.isVisible }
        }
        func isThere() -> Bool { expected().map { NSApp.isActive && $0.isVisible && Self.isInFront([$0]) } ?? false }
        do {
            try await until("nothing came", within: .seconds(8), isThere)
            let time = Int((ContinuousClock.now - started) / .milliseconds(1))
            // And it stays: nothing else comes over it, and no second window beside it.
            await settle(.milliseconds(700))
            let windows = NSApp.windows.filter { ApplicationLifecycle.countsAsWorkWindow($0) || $0 === expected() }
            guard isThere() else { return report("wrong \(name): it came forward and went again") }
            guard Set(windows.map(\.windowNumber)).count == 1 else { return report("wrong \(name): \(windows.count) windows are open") }
            report("came \(name) \(time)")
        } catch {
            let window = expected()
            report("wrong \(name): \(window == nil ? "its window isn't there" : NSApp.isActive ? "its window is behind another one" : "Stow stayed behind the other app")")
        }
    }

    /// Whether one of `windows` is the first of all apps' on the screen, not counting what floats over them.
    private static var workWindows: String {
        NSApp.windows.filter(ApplicationLifecycle.countsAsWorkWindow).map { $0.identifier?.rawValue ?? $0.title }.joined(separator: ", ")
    }

    private static func isInFront(_ windows: [NSWindow]) -> Bool {
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let front = all.first { $0[kCGWindowLayer as String] as? Int == 0 && $0[kCGWindowAlpha as String] as? Double != 0 }
        return windows.contains { $0.windowNumber == front?[kCGWindowNumber as String] as? Int }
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
