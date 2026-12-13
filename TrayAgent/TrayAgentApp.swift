import AppKit
import OSLog

/// Lightweight pure-AppKit menu-bar agent embedded at `Stow.app/Contents/Helpers/StowTrayAgent.app` (#393).
///
/// Runs only while Stow's windows and work are closed with Tray and its menu-bar icon enabled.
/// Keeps the status item, accepts direct file drops, handles spring-loaded drags and the status
/// menu, and wakes `Stow.app` on demand without SwiftUI, WebKit, Sparkle, or engine overhead.
@main
@MainActor
final class TrayAgentApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSDraggingDestination {
    private nonisolated static let log = Logger(subsystem: TrayAgentIdentity.bundleIdentifier, category: "agent")

    private let shelf = TrayAgentShelf()
    private var statusItem: NSStatusItem?
    private var isDragging = false
    private var dragChangeCount = -1
    private var dragMonitor: Any?
    private var dragEndMonitor: Any?
    private var springTask: Task<Void, Never>?
    private var confirmTask: Task<Void, Never>?
    private var idleOrphanTask: Task<Void, Never>?

    private var receivedInitialPacket = false
    private var isHandingOff = false
    private var pendingMenuDestination: TrayWakeDestination?
    private var pendingQuitFromMenu = false

    private let ownTeamID = TrayHandoffChannel.currentTeamIdentifier()
    private var hostBundleURL: URL { TrayAgentIdentity.enclosingHostURL(from: Bundle.main.bundleURL) }

    static func main() {
        let delegate = TrayAgentApp()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        TrayHandoffChannel.sweepStaleFiles()
        // Guard against an accidental direct launch of the embedded helper without a handoff packet.
        idleOrphanTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !self.receivedInitialPacket, !Task.isCancelled else { return }
            Self.log.info("No handoff packet arrived after launch; exiting idle helper.")
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        teardownStatusItem()
        TrayHandoffChannel.sweepStaleFiles()
    }

    // MARK: - Incoming packets from Stow.app

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.count == 1, let url = urls.first,
              TrayHandoffChannel.isTrayHandoffURL(url, target: .agent) else { return }
        let sender = TrayHandoffChannel.currentAppleEventSender()
        guard TrayHandoffChannel.isTrustedSender(
            sender,
            expectingBundleID: TrayAgentIdentity.hostBundleIdentifier,
            expectedBundleURL: hostBundleURL,
            ownTeamID: ownTeamID
        ) else {
            Self.log.warning("Ignoring untrusted handoff URL from \(sender?.bundleIdentifier ?? "unknown", privacy: .public)")
            return
        }

        guard let token = TrayHandoffChannel.token(in: url, target: .agent),
              let received = TrayHandoffChannel.takePacket(for: token) else {
            Self.log.error("Could not decode handoff packet for incoming URL")
            return
        }

        receivedInitialPacket = true
        idleOrphanTask?.cancel()
        idleOrphanTask = nil

        switch received.packet.kind {
        case .suspend(let snapshot):
            handleSuspend(snapshot, packetID: received.packet.id, token: received.token, replyMailbox: received.replyMailbox)

        case .adoptRequest(let nonce):
            try? TrayHandoffChannel.writeAck(TrayHandoffAck(id: received.packet.id), for: received.token, to: received.replyMailbox)
            if !isHandingOff {
                Task { @MainActor [weak self] in
                    await self?.sendAdoptTransfer(nonce: nonce)
                }
            }

        case .quit:
            try? TrayHandoffChannel.writeAck(TrayHandoffAck(id: received.packet.id), for: received.token, to: received.replyMailbox)
            teardownStatusItem()
            NSApp.terminate(nil)

        case .wake, .adoptTransfer, .appendDrops:
            break
        }
    }

    private func handleSuspend(_ snapshot: TrayHandoffSnapshot,
                               packetID: UUID,
                               token: TrayHandoffToken,
                               replyMailbox: any TrayHandoffMailbox) {
        shelf.load(snapshot)
        applySettings()
        installStatusItem()
        // Wait until AppKit attaches the status item window with a valid frame so the very first
        // drag or click lands cleanly right after Stow.app removes its own icon.
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.waitForStatusItemReady()
            self.registerStatusDropTarget()
            do {
                try TrayHandoffChannel.writeAck(TrayHandoffAck(id: packetID), for: token, to: replyMailbox)
            } catch {
                Self.log.error("Failed to write suspend ACK: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Stow.app removes its own icon as soon as this ACK arrives, so it waits until the agent's is
    /// drawn (see `TrayStatusItemDisplay`).
    private func waitForStatusItemReady() async {
        await TrayStatusItemDisplay.waitUntilOnScreen { [weak self] in self?.statusItem }
    }

    // MARK: - Localization & settings

    private func localized(_ key: String) -> String {
        if let lang = shelf.settings.preferredLanguage,
           let path = Bundle.main.path(forResource: lang, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle.localizedString(forKey: key, value: nil, table: nil)
        }
        return Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    }

    private func applySettings() {
        if let lang = shelf.settings.preferredLanguage {
            UserDefaults.standard.set([lang], forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
        statusItem?.button?.toolTip = localized("Tray — gather files from anywhere")
        updateIcon(receiving: isDragging)
        if shelf.settings.showWhileDragging {
            startWatchingDrags()
        } else {
            stopWatchingDrags()
        }
    }

    // MARK: - Status item & menu

    private func installStatusItem() {
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.target = self
            item.button?.action = #selector(statusItemClicked)
            item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
            statusItem = item
        }
        statusItem?.button?.toolTip = localized("Tray — gather files from anywhere")
        updateIcon(receiving: isDragging)
        registerStatusDropTarget()
    }

    private func registerStatusDropTarget() {
        guard let window = statusItem?.button?.window else { return }
        window.registerForDraggedTypes([.fileURL])
        window.delegate = self
    }

    private func teardownStatusItem() {
        springTask?.cancel()
        springTask = nil
        confirmTask?.cancel()
        confirmTask = nil
        stopWatchingDrags()
        // Only ever called on the way out. The icon goes when the agent exits: removing it makes
        // macOS forget where the user put it (see `TrayController.suspendStatusItemForAgent`).
        statusItem?.button?.window?.delegate = nil
    }

    private func updateIcon(receiving: Bool) {
        let symbol = confirmTask != nil ? "tray.full" : receiving ? "tray.and.arrow.down" : "tray"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: localized("Tray"))
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showStatusMenu()
        } else {
            triggerWake(.tray)
        }
    }

    private func showStatusMenu() {
        guard let statusItem, let button = statusItem.button else { return }
        // Exact match to TrayController.showStatusMenu() (#290).
        let menu = NSMenu()
        let groups: [[(String, Selector)]] = [
            [(localized("Open Stow"), #selector(menuOpenStow)),
             (localized("Create Archive"), #selector(menuCreateArchive))],
            [(localized("Settings…"), #selector(menuSettings))],
            [(localized("Quit Stow"), #selector(menuQuit))]
        ]
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for (title, action) in group {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
        }
        pendingMenuDestination = nil
        pendingQuitFromMenu = false
        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil

        if pendingQuitFromMenu {
            pendingQuitFromMenu = false
            teardownStatusItem()
            NSApp.terminate(nil)
            return
        }
        if let destination = pendingMenuDestination {
            pendingMenuDestination = nil
            DispatchQueue.main.async { [weak self] in
                self?.triggerWake(destination)
            }
        }
    }

    @objc private func menuOpenStow() { pendingMenuDestination = .welcome }
    @objc private func menuCreateArchive() { pendingMenuDestination = .createArchive }
    @objc private func menuSettings() { pendingMenuDestination = .settingsTray }
    @objc private func menuQuit() { pendingQuitFromMenu = true }

    // MARK: - Global drag watching & drops on the icon

    private func startWatchingDrags() {
        guard dragMonitor == nil else { return }
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouseDragged() }
        }
        dragEndMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouseUp() }
        }
    }

    private func stopWatchingDrags() {
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        if let dragEndMonitor { NSEvent.removeMonitor(dragEndMonitor) }
        dragMonitor = nil
        dragEndMonitor = nil
        if isDragging { mouseUp() }
    }

    private func mouseDragged() {
        let pasteboard = NSPasteboard(name: .drag)
        guard pasteboard.changeCount != dragChangeCount else { return }
        dragChangeCount = pasteboard.changeCount
        guard pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            if isDragging { mouseUp() }
            return
        }
        isDragging = true
        updateIcon(receiving: true)
    }

    private func mouseUp() {
        guard isDragging else { return }
        isDragging = false
        updateIcon(receiving: false)
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pasteboard = sender.draggingPasteboard
        guard pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            return []
        }
        statusItem?.button?.highlight(true)
        springTask?.cancel()
        if shelf.settings.showWhileDragging {
            let delay = TrayTiming.springDelay(system: UserDefaults.standard.object(forKey: "com.apple.springing.delay") as? Double)
            springTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled else { return }
                self.springTask = nil
                self.triggerWake(.trayFromDrag)
            }
        }
        return .copy
    }

    func draggingExited(_ sender: NSDraggingInfo?) {
        springTask?.cancel()
        springTask = nil
        statusItem?.button?.highlight(false)
    }

    func draggingEnded(_ sender: NSDraggingInfo) {
        springTask?.cancel()
        springTask = nil
        statusItem?.button?.highlight(false)
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        springTask?.cancel()
        springTask = nil
        statusItem?.button?.highlight(false)

        let pasteboard = sender.draggingPasteboard
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }

        let touched = shelf.acceptDrops(urls)
        guard !touched.isEmpty else { return false }

        confirmTask?.cancel()
        confirmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: TrayTiming.dropConfirmation)
            guard let self, !Task.isCancelled else { return }
            self.confirmTask = nil
            self.updateIcon(receiving: self.isDragging)
        }
        updateIcon(receiving: isDragging)
        return true
    }

    // MARK: - Waking / handing back to Stow.app

    private func triggerWake(_ destination: TrayWakeDestination) {
        guard !isHandingOff else { return }
        let frame = statusItem?.button?.window?.frame
        Task { @MainActor [weak self] in
            await self?.wakeHost(destination: destination, statusFrame: frame)
        }
    }

    private func wakeHost(destination: TrayWakeDestination, statusFrame: CGRect?) async {
        guard !isHandingOff else { return }
        isHandingOff = true

        let stagedRevision = shelf.dropRevision
        let snapshot = shelf.exportSnapshot()
        let packet = TrayHandoffPacket(kind: .wake(destination: destination, statusFrame: statusFrame, snapshot: snapshot))

        let succeeded = await sendAndAwaitAck(packet, activates: destination.activatesHost)
        guard succeeded else {
            // Keep the agent, its status item, and all shelf rows intact so the user can retry.
            isHandingOff = false
            return
        }

        await flushExtraDrops(after: stagedRevision)
        teardownStatusItem()
        NSApp.terminate(nil)
    }

    private func sendAdoptTransfer(nonce: UUID) async {
        guard !isHandingOff else { return }
        isHandingOff = true

        let stagedRevision = shelf.dropRevision
        let snapshot = shelf.exportSnapshot()
        let packet = TrayHandoffPacket(kind: .adoptTransfer(nonce: nonce, snapshot: snapshot))

        let succeeded = await sendAndAwaitAck(packet, activates: false)
        guard succeeded else {
            isHandingOff = false
            return
        }

        await flushExtraDrops(after: stagedRevision)
        teardownStatusItem()
        NSApp.terminate(nil)
    }

    /// Any files dropped onto the agent while Launch Services was waking `Stow.app` are sent before exit.
    private func flushExtraDrops(after initialRevision: UInt64) async {
        var cursor = initialRevision
        for _ in 0..<3 {
            let current = shelf.dropRevision
            guard current > cursor else { break }
            let extra = shelf.exportDrops(after: cursor)
            cursor = current
            guard !extra.isEmpty else { break }
            let packet = TrayHandoffPacket(kind: .appendDrops(rows: extra))
            _ = await sendAndAwaitAck(packet, activates: false)
        }
    }

    private func sendAndAwaitAck(_ packet: TrayHandoffPacket, activates: Bool) async -> Bool {
        let mailbox = TrayHandoffChannel.defaultMailbox()
        let token: TrayHandoffToken
        do {
            token = try TrayHandoffChannel.postPacket(packet, in: mailbox)
        } catch {
            Self.log.error("Could not post handoff packet: \(error.localizedDescription, privacy: .public)")
            return false
        }
        defer { mailbox.removeAll(for: token) }

        let url = TrayHandoffChannel.url(for: token, target: .host)
        let targetURL = resolvedHostURL()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = false

        let launched: Bool = await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([url], withApplicationAt: targetURL, configuration: config) { app, error in
                if let error {
                    Self.log.error("Could not open Stow host: \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume(returning: app != nil && error == nil)
            }
        }
        guard launched else { return false }

        guard let ack = await TrayHandoffChannel.waitForAck(id: packet.id, token: token, in: mailbox, timeout: .seconds(8)),
              ack.accepted else {
            Self.log.error("Timed out waiting for Stow host handoff ACK")
            return false
        }
        return true
    }

    /// Prefers an already-running trusted `Stow.app` (e.g. after a Sparkle replacement), otherwise
    /// opens the enclosing `Stow.app` bundle.
    private func resolvedHostURL() -> URL {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: TrayAgentIdentity.hostBundleIdentifier)
        for candidate in running where !candidate.isTerminated {
            let info = TrayHandoffChannel.SenderInfo(
                pid: candidate.processIdentifier,
                bundleIdentifier: candidate.bundleIdentifier,
                bundleURL: candidate.bundleURL,
                teamIdentifier: TrayHandoffChannel.teamIdentifier(of: candidate.processIdentifier)
            )
            if TrayHandoffChannel.isTrustedSender(info,
                                                  expectingBundleID: TrayAgentIdentity.hostBundleIdentifier,
                                                  expectedBundleURL: hostBundleURL,
                                                  ownTeamID: ownTeamID),
               let url = candidate.bundleURL {
                return url
            }
        }
        return hostBundleURL
    }
}
