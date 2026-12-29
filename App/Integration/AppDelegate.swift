import AppKit
import OSLog

/// Receives what macOS hands Stow from outside: documents opened from Finder (double-click,
/// Open With, Quick Look's "Open in Stow"), `stow://` hand-offs and Services requests.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var app: AppState? {
        didSet {
            guard oldValue !== app else { return }
            if let app {
                if LegacyTrayAgent.shared.shouldDeferStatusItemAtLaunch() {
                    app.tray.setStatusItemDeferred(true)
                }
                app.tray.applySettings()
            }
            flush()
        }
    }

    /// Arrived before the window (and its AppState) existed — e.g. Stow launched by a double-click
    /// or a Finder action.
    private var pending: [(AppState) -> Void] = []
    private var receivedExternalRequest = false
    private lazy var services = ServicesProvider { [weak self] job in self?.enqueue(job) }
    private let dockMenu = DockMenuController()

    private static let log = Logger(subsystem: "app.stow.Stow", category: "open")

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before launching finishes, or a Services request that launched Stow times out.
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        OpenActivation.shared.install()
        // Before the first window, whichever that is.
        SettingsAppearance.apply()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        IntegrationSettings.shared.keepFinderSettingsPublished()
        TrayHandoffChannel.sweepStaleFiles()
        // Tests share the container with a Stow that may be packing right now.
        if NSClassFromString("XCTestCase") == nil {
            DiskImageCreation.removeLeftovers()
            WorkFolders.shared.sweep(keepingPackages: PackageHandoff.isInstallerOpen)
        }
        // Starts Sparkle only in Developer ID release builds (UpdatePolicy); a relaunch into an
        // update waits until nothing is running.
        AppUpdater.shared.start { [weak self] in self?.app?.isBusy ?? false }
        let openedByItself = AppLifetime.isOpenedByItself(
            isDefault: (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? NSNumber)?.boolValue ?? true,
            event: NSAppleEventManager.shared().currentAppleEvent)
        Task { @MainActor [weak self] in
            guard let self, let app else { return }
            if NSClassFromString("XCTestCase") == nil, UserDefaults.standard.string(forKey: "StowScene") == nil {
                app.tray.restoreAfterRelaunch()
                // Problems kept from before are forgotten once they're old (#455).
                ProblemLog.shared.prune()
                WorkingCopies.shared.start()
            }
            LegacyTrayAgent.shared.start(app: app)
            ApplicationLifecycle.shared.install(app: app, backgroundLaunch: !openedByItself || receivedExternalRequest)
            DemoScene.apply(to: app)
            MemoryRun.start(app: app)
            SpeedRun.start(app: app)
            ReleaseRun.start(app: app)
            // Finder, a hand-off or a Service already chose a window (#372). Don't add Welcome.
            guard !receivedExternalRequest else { return }
            if AppRestart.wasRelaunched() {
                // Back from a language restart: show where the language was chosen, now in it.
                SettingsRouter.shared.show(.general)
            } else if app.archiveSessions.contains(where: \.isOnScreen) {
                // A design scene's archive; others have shown theirs.
                if app.usesBrowserWindow, !app.glance.isShown { app.showMainWindow() }
            } else if openedByItself {
                if Onboarding.shouldShowAutomatically() {
                    OnboardingRouter.shared.isFirstLaunchGuide = true
                    OnboardingRouter.shared.open()
                } else {
                    app.showMainWindow()
                }
            }
        }
    }

    /// Archives may have been renamed, moved or deleted in Finder meanwhile. Open Recent kept their old names
    /// unless the welcome window was there.
    func applicationDidBecomeActive(_ notification: Notification) { app?.recents.refresh() }

    /// The coordinator reevaluates after SwiftUI handovers and any pending work have settled.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private var checkingTermination = false
    // What a quit asks and says; tests put their own in.
    var confirmEdits: (AppState) async -> Bool = { await $0.browser?.confirmDiscardingEdits() ?? true }
    var sayStillRunning: () -> Void = {
        let alert = NSAlert()
        alert.messageText = String(localized: "An operation is still running")
        alert.informativeText = String(localized: "Wait for it to finish, or cancel it in Stow before quitting.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }
    var replyToQuit: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = terminationReply(sender)
        // A refused quit also refuses a language restart (AppRestart); a later ⌘Q only quits.
        if reply == .terminateCancel { AppRestart.cancel() }
        return reply
    }

    /// After Stow's own quit checks, with a language restart (Settings › General) waiting for them.
    /// Quitting to relaunch (that, or Install and Relaunch) keeps the Tray for the new Stow.
    func applicationWillTerminate(_ notification: Notification) {
        if AppRestart.isRequested || AppUpdater.shared.isRelaunchingIntoUpdate {
            app?.tray.saveForRelaunch()
        }
        // Everything was asked: what's decided needn't come back at the next launch (#449).
        for session in app?.archiveSessions ?? [] { session.browser?.externalEdits.close() }
        app?.removeTemporarySources()
        AppRestart.relaunchIfRequested()
    }

    private func terminationReply(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !checkingTermination else { return .terminateLater }
        guard app?.isBusy != true else {
            refuseQuit()
            return .terminateCancel
        }
        if let app, let draft = app.archiveDraft, draft.isEdited {
            app.showCreationWindow()
            guard draft.allowDiscardOrSave(quitting: true) else { return .terminateCancel }
            // Finder still reaches Stow while a question is up, and may have started something.
            guard !app.isBusy else {
                refuseQuit()
                return .terminateCancel
            }
            app.discardArchiveDraft()
        }
        guard app?.archiveSessions.contains(where: { $0.browser?.asksBeforeClosing == true }) == true else { return .terminateNow }
        checkingTermination = true
        Task {
            let confirmed = await confirmAllEdits(), isBusy = app?.isBusy == true
            checkingTermination = false
            if !confirmed || isBusy { AppRestart.cancel() }
            replyToQuit(confirmed && !isBusy)
            if confirmed, isBusy { ApplicationLifecycle.outsideTasks { self.refuseQuit() } }
        }
        return .terminateLater
    }

    /// One archive after the other, also one that's edited while another's question is up.
    private func confirmAllEdits() async -> Bool {
        var asked: Set<UUID> = []
        while let session = app?.archiveSessions.first(where: { !asked.contains($0.sessionID) && $0.browser?.asksBeforeClosing == true }) {
            asked.insert(session.sessionID)
            session.presentArchive()
            guard await confirmEdits(session) else { return false }
        }
        return true
    }

    /// Shows what's running, and says that Stow stays open for it.
    private func refuseQuit() {
        if app?.archiveDraft?.isSaving == true || app?.archiveDraft?.isImporting == true {
            app?.showCreationWindow()
        } else {
            app?.presentWhatRuns()
        }
        sayStillRunning()
    }

    /// Stow is opened again while it runs, from the Dock, Spotlight or Finder: its window comes back, or
    /// comes forward.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Stow reopened itself to show something; that's what comes forward.
        if ApplicationLifecycle.shared.isComingForward { return false }
        guard let app else { return true }
        if hasVisibleWindows, !Self.showsOnlyPanels(sender.windows) {
            // The Dock brings all of Stow's windows forward. From anywhere else macOS only brings the key
            // window, and while the Tray is open that's the Tray: an archive behind another app stayed there.
            if let window = ApplicationLifecycle.frontWindow(among: sender.orderedWindows) {
                ApplicationLifecycle.shared.bringForward(window)
            }
            return true
        }
        app.presentMostRecentArchive()
        // We routed the reopen ourselves. Default handling can also present another scene,
        // briefly showing both Welcome and Browser.
        return false
    }

    /// The progress panel (#419) and the Tray float over other apps. They may be on screen, but they're no
    /// windows to come back to. The menu-bar icon's own window doesn't count.
    static func showsOnlyPanels(_ windows: [NSWindow]) -> Bool {
        let visible = windows.filter { $0.isVisible && [.normal, .floating].contains($0.level) }
        return !visible.isEmpty && visible.allSatisfy { $0 is BackgroundProgressPanel || $0 is TrayPanel }
    }

    /// The keyboard now, and when each kind of input last happened, for Shift on a Finder open (#372).
    private static func keyboardAndMouse() -> QuickExtraction.Input {
        func since(_ type: CGEventType) -> TimeInterval {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
        }
        let flags = NSEvent.modifierFlags
        return QuickExtraction.Input(
            shift: flags.contains(.shift),
            modifier: !flags.isDisjoint(with: [.shift, .control, .option, .command]),
            sinceClick: min(since(.leftMouseDown), since(.rightMouseDown)),
            sinceModifierChange: since(.flagsChanged),
            sinceKeyDown: since(.keyDown))
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // A Tray helper from Stow 0.1.19 or earlier handing the Tray over (`LegacyTrayAgent`): take
        // its stow://tray/<token> URLs while `currentAppleEvent` is live, before cold-start queueing
        // or Finder stow://handoff/ routing (#393).
        if let app {
            switch LegacyTrayAgent.shared.handleIncomingURLs(urls, in: app) {
            case .notAgentPacket:
                break
            case .wake:
                receivedExternalRequest = true
                return
            case .silentHandoff, .rejected:
                return
            }
        } else {
            switch LegacyTrayAgent.shared.classifyIncomingURLs(urls) {
            case .notAgentPacket:
                break
            case .accepted(let received, let isWake):
                if isWake { receivedExternalRequest = true }
                pending.append { app in
                    _ = LegacyTrayAgent.shared.applyVerifiedPacket(received, in: app)
                }
                return
            case .rejected:
                return
            }
        }

        var sender = Self.sender()
        #if DEBUG
        // Testing #328 without Finder: `-StowOpenSender com.apple.finder` treats every open as Finder's.
        if let forced = UserDefaults.standard.string(forKey: "StowOpenSender") { sender = forced }
        #endif
        // Capture both values at document-event delivery, before a cold start queues the request.
        let input = Self.keyboardAndMouse()
        let shift = QuickExtraction.shiftHeld(input)
        if let sender {
            Self.log.info("Open from \(sender, privacy: .public); Shift \(shift ? "counts" : "doesn't count", privacy: .public) (down: \(input.shift); click \(input.sinceClick, format: .fixed(precision: 3)) s ago, modifier change \(input.sinceModifierChange, format: .fixed(precision: 3)) s, key \(input.sinceKeyDown, format: .fixed(precision: 3)) s)")
        }
        let origin = QuickExtraction.Origin(sender: sender, shiftHeld: shift)
        receivedExternalRequest = true
        enqueue { $0.receive(urls, origin: origin) }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let app else { return nil }
        return dockMenu.makeMenu(app: app, windows: sender.windows,
                                 current: sender.keyWindow ?? sender.mainWindow)
    }

    private func enqueue(_ job: @escaping (AppState) -> Void) {
        receivedExternalRequest = true
        pending.append(job)
        flush()
    }

    private func flush() {
        guard let app, !pending.isEmpty else { return }
        let jobs = pending
        pending = []
        jobs.forEach { $0(app) }
    }

    /// Who sent the Apple Event that opened these URLs, when macOS says.
    private static func sender() -> String? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value, pid > 0
        else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
    }
}

/// Reuse Stow's scoped recent-archive records rather than publishing a second, unscoped history.
final class DockMenuController: NSObject {
    private weak var app: AppState?

    func makeMenu(app: AppState, windows: [NSWindow], current: NSWindow?) -> NSMenu {
        self.app = app
        let menu = NSMenu()
        menu.autoenablesItems = false
        app.recents.refresh()
        for entry in app.recents.visible {
            let item = NSMenuItem(title: OpenRecentMenu.title(for: entry, among: app.recents.visible),
                                 action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
            item.toolTip = entry.folderDisplay
            item.isEnabled = app.passwords.question == nil
            menu.addItem(item)
        }
        let visibleWindows = windows.filter(Self.includes)
        if !menu.items.isEmpty && !visibleWindows.isEmpty { menu.addItem(.separator()) }
        for window in visibleWindows {
            let item = NSMenuItem(title: window.title, action: #selector(showWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = window
            item.state = window === current ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    static func includes(_ window: NSWindow) -> Bool {
        guard window.isVisible || window.isMiniaturized else { return false }
        let id = window.identifier?.rawValue ?? ""
        return ["archive", "welcome", "creation", "glance", ApplicationLifecycle.settingsWindow].contains {
            id == $0 || id.hasPrefix($0 + "-")
        }
    }

    @objc func showWindow(_ sender: NSMenuItem) {
        guard let window = sender.representedObject as? NSWindow,
              let id = window.identifier?.rawValue else { return }
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            ApplicationLifecycle.shared.presentWindow(id) {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    @objc func openRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        DispatchQueue.main.async { [weak self] in
            guard let app = self?.app, let entry = app.recents.entries.first(where: { $0.id == id }) else { return }
            app.passwords.performCommand { app.openRecent(entry) }
        }
    }
}
