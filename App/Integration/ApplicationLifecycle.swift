import AppKit
import Observation

/// Window presentation, background work and residency are separate lifetime decisions.
nonisolated enum AppLifetime {
    enum Decision: Equatable { case regular, resident, wait, terminate }

    /// `isHidden`: hidden with ⌘H, Stow's windows aren't on screen, but they're still open. Nothing
    /// is decided until it's shown again.
    static func decide(hasWindow: Bool, hasWork: Bool, trayEnabled: Bool, mayTerminate: Bool,
                       isHidden: Bool = false) -> Decision {
        if hasWindow { return .regular }
        if isHidden { return .wait }
        if hasWork { return .wait }
        if trayEnabled { return .resident }
        return mayTerminate ? .terminate : .wait
    }

    /// Whether someone opened Stow itself, and so expects a window, rather than a file, a link, a
    /// Service or the login item. `isDefault` alone says no as well when macOS has saved windows to
    /// restore: after a crash, or after any quit with "Close windows when quitting an application"
    /// off. Stow then started and quit at once. `event` is the one that started Stow.
    static func isOpenedByItself(isDefault: Bool, event: NSAppleEventDescriptor?) -> Bool {
        if isDefault { return true }
        guard let event else { return false }
        return event.eventClass == AEEventClass(kCoreEventClass)
            && event.eventID == AEEventID(kAEOpenApplication)
            // Says "login item" or "service" when it's one of those.
            && event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) == nil
    }
}

/// Reevaluate after window handovers and observed operation changes, without an idle polling timer.
final class ApplicationLifecycle {
    static let shared = ApplicationLifecycle()
    private weak var app: AppState?
    private var observers: [NSObjectProtocol] = []
    private var mayTerminate = false
    private var scheduled = false
    private var generation = 0
    private var pendingWindows: Set<String> = []
    private var foregroundTask: Task<Void, Never>?
    private var foregroundRequest = UUID()
    /// One deferred trim per idle period. Reopening a surface cancels it.
    private var idleTrim: Task<Void, Never>?
    private var memoryPressure: DispatchSourceMemoryPressure?

    /// SwiftUI's identifier for the Settings window.
    static let settingsWindow = "com_apple_SwiftUI_Settings_window"

    func install(app: AppState, backgroundLaunch: Bool) {
        // Test hosts and screenshot scenes must never terminate the host or alter Dock policy.
        guard NSClassFromString("XCTestCase") == nil,
              UserDefaults.standard.string(forKey: "StowScene") == nil else { return }
        self.app = app
        mayTerminate = backgroundLaunch
        guard observers.isEmpty else { schedule(); return }
        ClosedWindows.shared.install()
        // Under memory pressure, what can be rebuilt goes at once, even with windows open (#441).
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.relieveMemoryPressure() }
        }
        pressure.activate()
        memoryPressure = pressure
        for name in [NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let identifier = (notification.object as? NSWindow)?.identifier?.rawValue
                MainActor.assumeIsolated {
                    self?.mayTerminate = true
                    if let identifier {
                        self?.pendingWindows = self?.pendingWindows.filter {
                            identifier != $0 && !identifier.hasPrefix($0 + "-")
                        } ?? []
                    }
                    self?.schedule()
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didUnhideNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule() }
        })
        schedule()
    }

    func presenting(_ identifier: String) {
        // A closed window gets its content back before it's shown (`ClosedWindows`).
        if let scene = ClosedWindows.scene(named: identifier) { ClosedWindows.shared.restore(scene) }
        guard app != nil else { return }
        if !NSApp.windows.contains(where: {
            let actual = $0.identifier?.rawValue ?? ""
            return ($0.isVisible || $0.isMiniaturized) && (actual == identifier || actual.hasPrefix(identifier + "-"))
        }) {
            pendingWindows.insert(identifier)
        }
        schedule()
    }

    func schedule() {
        guard app != nil, !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            scheduled = false
            evaluate()
        }
    }

    private func evaluate() {
        guard let app else { return }
        generation += 1
        let current = generation
        let state = withObservationTracking {
            // For `releaseFinishedWork`: says when the welcome's own results have gone.
            _ = app.hasWorkToTakeBack
            return residency(of: app)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.schedule()
            }
        }
        app.releaseFinishedWork()
        if !state.canTrim {
            idleTrim?.cancel()
            idleTrim = nil
        } else if idleTrim == nil {
            idleTrim = Task { [weak self, weak app] in
                // Let a quick reopen reuse its presentation and the last close finish animating.
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, let app else { return }
                guard residency(of: app).canTrim else { idleTrim = nil; return }
                app.releaseIdleResources()
                // Give AppKit a turn to drain autoreleased views before returning free pages.
                await Task.yield()
                guard !Task.isCancelled else { return }
                await Self.returnFreePages()
            }
        }
        switch state.decision {
        case .regular:
            if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        case .resident:
            if NSApp.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
        case .wait: break
        case .terminate:
            Self.quit()
        }
    }

    /// `NSApp.terminate` for code that runs in a task or a block on the main queue. When something has
    /// to be asked first, AppKit waits for the answer inside `terminate`; called from there, that keeps
    /// every other task waiting as well, the one that asks included, and Stow hangs.
    static func quit() { outsideTasks { terminate() } }
    /// Tests put their own in.
    static var terminate: () -> Void = { NSApp.terminate(nil) }

    /// Runs `action` from the run loop, once the task or block that's running lets go.
    static func outsideTasks(_ action: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { action() } }
    }

    /// Caches always; with nothing on screen and nothing running, everything the idle trim lets go.
    private func relieveMemoryPressure() {
        guard let app else { return }
        if residency(of: app).canTrim { app.releaseIdleResources() } else { app.releaseCaches() }
        Task { await Self.returnFreePages() }
    }

    /// Hands free malloc pages back to the system, off the main thread.
    private static func returnFreePages() async {
        await Task.detached(priority: .utility) { _ = malloc_zone_pressure_relief(nil, 0) }.value
    }

    private func residency(of app: AppState) -> (decision: AppLifetime.Decision, canTrim: Bool) {
        let window = app.archiveSessions.contains { $0.glance.isShown } || Self.hasWorkWindow
        let work = app.hasLifetimeWork || PackageHandoff.isWaiting || NSApp.modalWindow != nil
            || NSApp.windows.contains { $0.isVisible && $0.sheetParent != nil }
            || !pendingWindows.isEmpty
        let decision = AppLifetime.decide(hasWindow: window, hasWork: work,
                                          trayEnabled: app.tray.isEnabled, mayTerminate: mayTerminate,
                                          isHidden: NSApp.isHidden)
        return (decision, decision == .resident && !app.tray.isShown)
    }

    static var hasWorkWindow: Bool { NSApp.windows.contains(where: countsAsWorkWindow) }

    static func countsAsWorkWindow(_ window: NSWindow) -> Bool {
        guard window.isVisible || window.isMiniaturized else { return false }
        // Settings can be a utility/key-only window depending on the macOS/SwiftUI host.
        if window.identifier?.rawValue == settingsWindow { return true }
        return !(window is NSPanel) && (window.canBecomeMain || window.canBecomeKey)
    }

    static func activateForWindow() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate()
    }

    /// Set while Stow reopens itself to come forward, so that the reopen doesn't present a window as well.
    private var comingForwardUntil: ContinuousClock.Instant?
    var isComingForward: Bool { comingForwardUntil.map { ContinuousClock.now < $0 } ?? false }

    /// Makes Stow active to ask something when another app is in front, as after a quick extraction
    /// gave Finder its place back (#413). macOS turns down `NSApp.activate()` then; opening the
    /// running app through Launch Services, as the Dock does, still works.
    func comeForward() async {
        // Right after giving back, Stow can still read as active while Finder already is (#421).
        guard NSClassFromString("XCTestCase") == nil,
              !NSApp.isActive || OpenActivation.shared.isGivingBack else { return }
        let deadline = ContinuousClock.now + .seconds(2)
        comingForwardUntil = deadline
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        // The key window is back once Stow is active, so a sheet finds its window.
        while !NSApp.isActive, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
    }

    /// Explicit user requests must order the requested window after SwiftUI creates it and
    /// after any status/Dock menu finishes tracking. Never pick an unrelated visible window.
    func presentWindow(_ identifier: String, open: () -> Void) {
        Self.activateForWindow()
        presenting(identifier)
        open()
        orderFront { Self.window(for: identifier, in: NSApp.windows) }
    }

    /// The same for a window that's open already, wherever it is.
    func bringForward(_ window: NSWindow) {
        Self.activateForWindow()
        orderFront { [weak window] in window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }
    }

    /// The window that someone opening Stow again comes back to: the front one, not counting the panels
    /// that float over other apps.
    static func frontWindow(among windows: [NSWindow]) -> NSWindow? {
        windows.first { $0.isVisible && $0.sheetParent == nil && countsAsWorkWindow($0) }
    }

    /// `find` may have to wait for the window: SwiftUI takes a moment to make one.
    private func orderFront(_ find: @escaping @MainActor () -> NSWindow?) {
        guard NSClassFromString("XCTestCase") == nil,
              UserDefaults.standard.string(forKey: "StowScene") == nil else { return }
        foregroundTask?.cancel()
        let request = UUID()
        foregroundRequest = request
        foregroundTask = Task { @MainActor in
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                await Task.yield()
                guard !Task.isCancelled else { return }
                if let window = find() {
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    Self.foregroundSurface(for: window, modal: NSApp.modalWindow).makeKeyAndOrderFront(nil)
                    NSApp.activate()
                    if !NSApp.isActive {
                        // Use the same Launch Services activation path as an explicit Dock open;
                        // this reuses the running process and does not open a second document.
                        let configuration = NSWorkspace.OpenConfiguration()
                        configuration.activates = true
                        configuration.createsNewApplicationInstance = false
                        comingForwardUntil = ContinuousClock.now + .seconds(2)
                        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] _, _ in
                            Task { @MainActor in
                                guard self?.foregroundRequest == request, let destination = find() else { return }
                                // The reopen event can choose the main window; restore the actual
                                // requested destination (notably Settings) after activation completes.
                                Self.foregroundSurface(for: destination, modal: NSApp.modalWindow).makeKeyAndOrderFront(nil)
                            }
                        }
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
        }
    }

    static func window(for identifier: String, in windows: [NSWindow]) -> NSWindow? {
        windows.first {
            let actual = $0.identifier?.rawValue ?? ""
            return (actual == identifier || actual.hasPrefix(identifier + "-"))
                && ($0.isVisible || $0.isMiniaturized)
        }
    }

    /// Presentation may finish inside an alert's nested run loop. Never raise its parent above
    /// an active quit/discard confirmation or a picker that arrived after the original request.
    static func foregroundSurface(for window: NSWindow, modal: NSWindow?) -> NSWindow {
        var surface = modal ?? window
        while let sheet = surface.attachedSheet { surface = sheet }
        return surface
    }
}
