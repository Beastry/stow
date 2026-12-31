import AppKit
import SwiftUI

extension AppState {
    var workspace: AppState { workspaceOwner ?? self }
    var archiveSessions: [AppState] { [workspace] + workspace.additionalSessions }

    /// Reading focus state makes command menus refresh when another archive becomes key.
    var focusedArchiveSession: AppState? {
        let root = workspace
        let _ = root.focusedSessionID
        if let window = NSApp.keyWindow { return root.session(owning: window) }
        return root.archiveSessions.first {
            $0.sessionID == root.focusedSessionID && ($0.glance.isShown || $0.browserWindowIsOpen)
        }
    }

    /// With another of Stow's windows in front, Settings for one, the archive used last. The welcome's
    /// commands are its own, and so are those of a new archive, which its session packs.
    var commandSession: AppState {
        if let focusedArchiveSession { return focusedArchiveSession }
        let root = workspace
        if let window = NSApp.keyWindow, window === root.welcomeWindow || ArchiveDraft.focused(in: window) != nil { return root }
        return root.lastUsed(root.archiveSessions.filter(\.isOnScreen)) ?? root
    }

    /// Where something for several archives runs and shows its results: in this window, or, once it has closed
    /// or while the welcome is away, in the archive's used last.
    var sessionInCharge: AppState {
        if workspaceOwner != nil { return isOnScreen ? self : workspace.sessionInCharge }
        return welcomeWindow?.isVisible == true ? self : mostRecentArchiveSession
    }

    private func lastUsed(_ sessions: [AppState]) -> AppState? {
        sessions.first { $0.sessionID == lastArchiveSessionID } ?? sessions.last
    }

    func session(owning window: NSWindow?) -> AppState? {
        guard let window else { return nil }
        let owner = window.sheetParent ?? window
        return archiveSessions.first {
            owner === $0.archiveWindow || owner === $0.glance.window
                || owner === $0.browser?.editingWindow
        }
    }

    /// Resolve identity before starting asynchronous loading, so a multi-file open cannot
    /// replace an in-flight session or create competing editors for one source.
    /// The window already showing (or opening) this archive, if any.
    func archiveSession(for url: URL) -> AppState? {
        let key = RecentArchives.key(for: url)
        return workspace.archiveSessions.first(where: {
            let source = $0.browser?.levels.first?.edits.url ?? ($0.usesBrowserWindow ? $0.openingURL : nil)
            return source.map { RecentArchives.key(for: $0) == key } ?? false
        })
    }

    /// The full window and Glance, as far as they're open. With Stow hidden (⌘H), all of them count.
    var windowsOnScreen: [NSWindow] {
        [archiveWindow, glance.window].compactMap(\.self).filter { $0.isVisible || $0.isMiniaturized || NSApp.isHidden }
    }

    /// A sheet asks something in front of this archive.
    var isUnderSheet: Bool {
        // Says when a sheet comes or goes, for the menus.
        let _ = WindowCloseCommand.shared.isEnabled
        return windowsOnScreen.contains { $0.attachedSheet != nil }
    }

    /// Close Archive is off under a sheet, as Close is (`WindowCloseCommand`).
    var canCloseArchive: Bool { browser != nil && !isUnderSheet }

    private var browserWindowIsOpen: Bool {
        archiveWindow?.isVisible == true || archiveWindow?.isMiniaturized == true
    }

    func shouldBrowseInsteadOfQuickExtracting(_ url: URL) -> Bool {
        guard let session = archiveSession(for: url) else { return false }
        // An invisible retained Glance is available for browsing, but no longer owns Finder
        // extraction requests. Protect pending edits and active work on the same source.
        if case .running = session.browser?.activity?.phase { return true }
        return session.isOpening || session.glance.isShown || session.browserWindowIsOpen
            || session.browser?.asksBeforeClosing == true || session.browser?.isTransferring == true
    }

    func sessionForOpening(_ url: URL) -> AppState {
        let root = workspace
        if let existing = archiveSession(for: url) ?? root.archiveSessions.first(where: { $0.takeBackClosedArchive(at: url) }) {
            return existing
        }
        let session = AppState(workspaceOwner: root)
        session.presentationDefaults = root.presentationDefaults
        session.presentsArchiveWindows = root.presentsArchiveWindows
        session.glance.presentsWindow = root.glance.presentsWindow && root.presentsArchiveWindows
        session.showMainWindow = { [weak session] in session?.showArchiveWindow() }
        session.takeWorkFromWelcome()
        root.additionalSessions.append(session)
        return session
    }

    func showArchiveWindow() {
        prepareToShowMainWindow()
        guard presentsArchiveWindows else { return }
        let controller = archiveWindowController ?? ArchiveWindowController(session: self)
        archiveWindowController = controller
        controller.present(glance.takeMainWindowAnimation())
    }

    func presentArchive() {
        // The welcome has no archive. Asked to come up while one is open, it brings forward the one used last.
        if workspaceOwner != nil || usesBrowserWindow || glance.isShown { workspace.lastArchiveSessionID = sessionID }
        if glance.isShown {
            glance.bringForward()
        } else if browser != nil, !browserWindowIsOpen,
                  SettingsKeys.archiveWindow(in: presentationDefaults) == .glance {
            glance.presentArchive()
        } else {
            showMainWindow()
        }
    }

    func openInBrowser(_ url: URL) {
        let destination = workspace.sessionForOpening(url)
        let hasArchive = destination.browser != nil || destination.isOpening
        // The sheet that says why it couldn't be opened doesn't count: the file may be all right by now.
        if destination.passwords.question != nil || hasArchive && destination.isUnderSheet {
            destination.presentArchive()
            return
        }
        if destination.glance.isShown, hasArchive {
            destination.glance.expand()
            return
        }
        if !hasArchive {
            destination.glance.close()
            destination.open(url)
        }
        destination.showMainWindow()
    }

    /// The archive used last, or one that has closed and isn't finished. With none, the welcome.
    var mostRecentArchiveSession: AppState {
        let root = workspace
        return root.lastUsed(root.archiveSessions.filter { $0.usesBrowserWindow || $0.glance.isShown })
            ?? root.lastUsed(root.archiveSessions.filter(\.keepsClosedArchive)) ?? root
    }

    func presentMostRecentArchive() {
        mostRecentArchiveSession.presentArchive()
    }
}

/// Where another archive's Browser window opens beside the one in front.
nonisolated enum ArchiveWindowPlacement {
    static let defaultSize = CGSize(width: 1120, height: 700)
    /// Clear of the window in front's title bar edge, so both can be told apart and reached.
    static let step: CGFloat = 28

    /// The front Browser's size, a step down and to the right of it. A step that would leave the
    /// visible area starts again from that side's near edge, as the system's own cascade does,
    /// so the window is never cut off by the screen or the Dock.
    static func frame(after front: CGRect, visible: CGRect) -> CGRect {
        let width = min(front.width, visible.width), height = min(front.height, visible.height)
        var x = front.minX + step
        if x + width > visible.maxX || x < visible.minX { x = visible.minX }
        var top = front.maxY - step
        if top - height < visible.minY || top > visible.maxY { top = visible.maxY }
        return CGRect(x: x, y: top - height, width: width, height: height)
    }
}

/// An archive's window. All of them are alike, and each belongs to its archive's session.
final class ArchiveWindowController: NSWindowController {
    init(session: AppState) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: ArchiveWindowPlacement.defaultSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("archive-" + session.sessionID.uuidString)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        // The Browser hides its title bar's background (#242). SwiftUI does that only in a window of
        // its own; without this, the title bar had a band with a line under it.
        window.titlebarAppearsTransparent = true
        let host = NSHostingController(rootView: RootView().environment(session))
        host.sceneBridgingOptions = [.title, .toolbars]
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.setContentSize(ArchiveWindowPlacement.defaultSize)
        super.init(window: window)
        Self.place(window, among: session.workspace.archiveSessions.compactMap(\.archiveWindow))
        session.archiveWindow = window
    }

    /// With no other archive's window on screen, it opens where one was last left, and its own place is
    /// remembered from then on. Beside others it gets the size of the front one, a step down and to the right
    /// of it, and isn't remembered. Never placed from whichever window happens to be key (Settings, Welcome
    /// and Glance are not Browsers), and never at a size of its own.
    private static func place(_ window: NSWindow, among browsers: [NSWindow]) {
        let front = NSApp.orderedWindows.first { candidate in
            candidate !== window && candidate.isVisible && !candidate.isMiniaturized
                && !candidate.styleMask.contains(.fullScreen) && browsers.contains { $0 === candidate }
        }
        if let front, let visible = (front.screen ?? NSScreen.main)?.visibleFrame {
            window.setFrame(ArchiveWindowPlacement.frame(after: front.frame, visible: visible), display: false)
        } else {
            if !window.setFrameUsingName(RootView.frameName), let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                // `center()` puts it above the middle, SwiftUI's windows are in it.
                window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2, y: visible.midY - window.frame.height / 2))
            }
            if remembersFrame { window.setFrameAutosaveName(RootView.frameName) }
        }
    }

    /// Where a design scene's window or a test's is doesn't count.
    private static var remembersFrame: Bool {
        UserDefaults.standard.string(forKey: "StowScene") == nil && NSClassFromString("XCTestCase") == nil
    }

    required init?(coder: NSCoder) { nil }

    /// `animation` is for when it isn't on screen yet; a window in front of others only comes forward.
    func present(_ animation: NSWindow.AnimationBehavior) {
        guard let window, let id = window.identifier?.rawValue else { return }
        window.animationBehavior = animation
        ApplicationLifecycle.shared.presentWindow(id) { window.makeKeyAndOrderFront(nil) }
        // Whatever shows or closes it next (the Dock, the Window menu, its close button) animates as usual.
        window.animationBehavior = .default
    }
}
