import AppKit
import Foundation
import OSLog

/// Coordinates idle handoff, wake, startup adoption, and shutdown between `Stow.app` and the
/// embedded pure-AppKit menu-bar helper `StowTrayAgent.app` (#393).
@MainActor
final class TrayAgentCoordinator {
    static let shared = TrayAgentCoordinator()

    enum IncomingResult: Equatable, Sendable {
        case notAgentPacket
        case wake
        case silentHandoff
        case rejected
    }

    enum ClassifiedIncoming {
        case notAgentPacket
        case accepted(received: TrayHandoffChannel.ReceivedPacket, isWake: Bool)
        case rejected
    }

    private nonisolated static let log = Logger(subsystem: TrayAgentIdentity.hostBundleIdentifier, category: "tray-agent")

    private let ownTeamID = TrayHandoffChannel.currentTeamIdentifier()
    private var embeddedAgentURL: URL { TrayAgentIdentity.embeddedAgentURL(in: Bundle.main.bundleURL) }

    private var isSuspending = false
    private var isSuspendingToAgent = false
    private(set) var didReceiveWake = false

    private var adoptTask: Task<Void, Never>?
    private(set) var isAdopting = false
    private var pendingAdoptNonce: UUID?
    private var adoptCompleted = false
    private var adoptContinuation: CheckedContinuation<Void, Never>?

    init() {}

    // MARK: - Suspend eligibility

    /// Pure decision rule for unit-testing every condition that gates suspending Stow to the agent.
    nonisolated static func canSuspend(
        trayEligible: Bool,
        hasLifetimeWork: Bool,
        isBusy: Bool,
        hasArchiveDraft: Bool,
        hasRetainedSessionState: Bool,
        hasActiveUpdateWork: Bool,
        isRestartRequested: Bool,
        isHidden: Bool,
        hasModalOrSheet: Bool,
        agentEnabled: Bool,
        agentBundleExists: Bool
    ) -> Bool {
        trayEligible
            && !hasLifetimeWork
            && !isBusy
            && !hasArchiveDraft
            && !hasRetainedSessionState
            && !hasActiveUpdateWork
            && !isRestartRequested
            && !isHidden
            && !hasModalOrSheet
            && agentEnabled
            && agentBundleExists
    }

    func canSuspend(app: AppState) -> Bool {
        guard NSClassFromString("XCTestCase") == nil,
              UserDefaults.standard.string(forKey: "StowScene") == nil else {
            return false
        }
        let hasWorkWindow = NSApp.windows.contains(where: ApplicationLifecycle.countsAsWorkWindow)
        let hasModalOrSheet = NSApp.modalWindow != nil
            || NSApp.windows.contains { $0.isVisible && $0.sheetParent != nil }
        let sessionsClean = app.archiveSessions.allSatisfy { session in
            !session.usesBrowserWindow
                && !session.glance.isShown
                && session.openFailure == nil
                && !session.packing.hasActivity
                && !session.batch.isActive
                && !session.batch.jobs.contains(where: {
                    if case .failed = $0.phase { return true }
                    return false
                })
                && session.passwords.question == nil
                && session.cloudDownload == nil
        }
        let agentBundleExists = FileManager.default.fileExists(atPath: embeddedAgentURL.path)

        return Self.canSuspend(
            trayEligible: app.tray.canSuspendToAgent,
            hasLifetimeWork: app.hasLifetimeWork,
            isBusy: app.isBusy,
            hasArchiveDraft: app.archiveDraft != nil,
            hasRetainedSessionState: hasWorkWindow || !sessionsClean,
            hasActiveUpdateWork: AppUpdater.shared.hasActiveUpdateWork,
            isRestartRequested: AppRestart.isRequested,
            isHidden: NSApp.isHidden,
            hasModalOrSheet: hasModalOrSheet,
            agentEnabled: SettingsKeys.usesBackgroundTrayAgent(),
            agentBundleExists: agentBundleExists
        )
    }

    // MARK: - Idle suspend to agent

    /// Returns false when it declines without trying (`ApplicationLifecycle` tries again once the
    /// blocker clears), true once it has tried, whether or not the helper took the Tray.
    @discardableResult
    func suspendIfPossible(app: AppState) async -> Bool {
        guard !isSuspending, !isAdopting, canSuspend(app: app) else { return false }
        isSuspending = true
        defer { isSuspending = false }

        let mutationBefore = app.tray.mutationCount
        switch await sendSuspend(app.tray.exportSnapshotForAgent()) {
        case .notSent:
            return true
        case .unanswered:
            if !runningTrustedAgents().isEmpty {
                startRecoveryAdoption(app: app)
            }
            return true
        case .accepted:
            break
        }

        if !Task.isCancelled, canSuspend(app: app), app.tray.mutationCount == mutationBefore {
            isSuspendingToAgent = true
            app.tray.suspendStatusItemForAgent()
            NSApp.terminate(nil)
            return true
        }

        // Stow woke or mutated while the agent was launching: stay alive and ask the agent to hand back and exit.
        startRecoveryAdoption(app: app)
        return true
    }

    private enum SuspendResult { case notSent, unanswered, accepted }

    /// Posts the Tray as a `.suspend` packet, opens the embedded helper with it and waits for its ACK.
    private func sendSuspend(_ snapshot: TrayHandoffSnapshot) async -> SuspendResult {
        let packet = TrayHandoffPacket(kind: .suspend(snapshot))
        let mailbox = TrayHandoffChannel.defaultMailbox()
        let token: TrayHandoffToken
        do {
            token = try TrayHandoffChannel.postPacket(packet, in: mailbox)
        } catch {
            Self.log.error("Could not post suspend handoff packet: \(error.localizedDescription, privacy: .public)")
            return .notSent
        }
        defer { mailbox.removeAll(for: token) }

        let url = TrayHandoffChannel.url(for: token, target: .agent)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = false
        let targetURL = embeddedAgentURL

        let launched: Bool = await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([url], withApplicationAt: targetURL, configuration: config) { runningApp, error in
                if let error {
                    Self.log.error("Could not launch Tray agent: \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume(returning: runningApp != nil && error == nil)
            }
        }
        guard launched else { return .notSent }

        let ack = await TrayHandoffChannel.waitForAck(id: packet.id, token: token, in: mailbox, timeout: .seconds(5))
        mailbox.removeAll(for: token)
        guard let ack, ack.accepted else {
            Self.log.error("Timed out waiting for Tray agent suspend ACK")
            return .unanswered
        }
        return .accepted
    }

    // MARK: - Handoff before a relaunch (#437)

    /// Whether the Tray goes to the helper as Stow quits to relaunch itself: Install and Relaunch
    /// for an update, or a language restart. Rows aren't saved across a quit, so without this they
    /// are lost. Unlike an idle handoff, open windows, a shown Tray or a sheet don't hold it back:
    /// they close anyway. The helper lives in the menu bar, so it needs Stow's menu-bar icon.
    nonisolated static func handsOffBeforeRelaunch(
        isRelaunching: Bool,
        hasRows: Bool,
        rowsCanMove: Bool,
        hasMenuBarIcon: Bool,
        agentEnabled: Bool,
        agentBundleExists: Bool
    ) -> Bool {
        isRelaunching && hasRows && rowsCanMove && hasMenuBarIcon && agentEnabled && agentBundleExists
    }

    func handsOffBeforeRelaunch(app: AppState) -> Bool {
        guard NSClassFromString("XCTestCase") == nil,
              UserDefaults.standard.string(forKey: "StowScene") == nil,
              !isSuspending, !isSuspendingToAgent, !isAdopting else {
            return false
        }
        return Self.handsOffBeforeRelaunch(
            isRelaunching: AppRestart.isRequested || AppUpdater.shared.isRelaunchingIntoUpdate,
            hasRows: !app.tray.items.isEmpty,
            rowsCanMove: app.tray.rowsCanMoveToAgent,
            hasMenuBarIcon: app.tray.isEnabled && app.tray.hasMenuBarIcon,
            agentEnabled: SettingsKeys.usesBackgroundTrayAgent(),
            agentBundleExists: FileManager.default.fileExists(atPath: embeddedAgentURL.path)
        )
    }

    /// From `applicationShouldTerminate`, once Stow's quit checks have passed. When the helper takes
    /// the Tray, `willTerminate` leaves it running and the new Stow adopts it at launch, as after an
    /// idle handoff. When it doesn't answer, Stow quits anyway and the Tray is lost, as before.
    func handOffBeforeRelaunch(app: AppState) async {
        guard handsOffBeforeRelaunch(app: app) else { return }
        isSuspending = true
        defer { isSuspending = false }
        guard await sendSuspend(app.tray.exportSnapshotForAgent()) == .accepted else { return }
        isSuspendingToAgent = true
        app.tray.suspendStatusItemForAgent()
    }

    /// Reverts a pending suspend if `applicationShouldTerminate` unexpectedly cancels quit.
    func cancelPendingSuspend(app: AppState) {
        guard isSuspendingToAgent else { return }
        isSuspendingToAgent = false
        app.tray.setStatusItemDeferred(false)
        if !runningTrustedAgents().isEmpty {
            startRecoveryAdoption(app: app)
        }
    }

    private func startRecoveryAdoption(app: AppState) {
        _ = startAdoption(app: app, deferStatusItem: false) { [weak self] nonce in
            await self?.sendAdoptRequest(nonce: nonce) ?? false
        }
    }

    // MARK: - Incoming handoff URLs from StowTrayAgent.app

    /// True only for `stow://tray/...` URLs (never intercepts FinderSync's `stow://handoff/...`).
    static func isAgentPacketURL(_ url: URL) -> Bool {
        TrayHandoffChannel.isTrayHandoffURL(url, target: .host)
    }

    /// Classifies and verifies incoming URLs while `NSAppleEventManager.shared().currentAppleEvent`
    /// is still live. Used directly by `AppDelegate` when a URL arrives before `AppState` attaches.
    func classifyIncomingURLs(
        _ urls: [URL],
        sender: TrayHandoffChannel.SenderInfo? = TrayHandoffChannel.currentAppleEventSender(),
        mailbox: any TrayHandoffMailbox = TrayHandoffChannel.defaultMailbox()
    ) -> ClassifiedIncoming {
        guard urls.contains(where: Self.isAgentPacketURL) else { return .notAgentPacket }
        guard urls.count == 1, let url = urls.first,
              let token = TrayHandoffChannel.token(in: url, target: .host) else {
            Self.log.warning("Rejected malformed or multi-URL handoff batch targeting stow://tray/")
            return .rejected
        }
        guard TrayHandoffChannel.isTrustedSender(
            sender,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: embeddedAgentURL,
            ownTeamID: ownTeamID
        ) else {
            Self.log.warning("Rejected untrusted stow://tray/ URL from \(sender?.bundleIdentifier ?? "unknown", privacy: .public)")
            return .rejected
        }

        guard let received = TrayHandoffChannel.takePacket(for: token, from: mailbox) else {
            Self.log.error("Missing, expired, or corrupt Tray handoff packet for incoming URL")
            return .rejected
        }

        switch received.packet.kind {
        case .wake:
            cancelStartupAdoptionForWake()
            return .accepted(received: received, isWake: true)
        case .adoptTransfer, .appendDrops:
            return .accepted(received: received, isWake: false)
        case .suspend, .adoptRequest, .quit:
            return .rejected
        }
    }

    /// Handles incoming URLs from `AppDelegate.application(_:open:)`.
    func handleIncomingURLs(
        _ urls: [URL],
        in app: AppState,
        sender: TrayHandoffChannel.SenderInfo? = TrayHandoffChannel.currentAppleEventSender(),
        mailbox: any TrayHandoffMailbox = TrayHandoffChannel.defaultMailbox()
    ) -> IncomingResult {
        switch classifyIncomingURLs(urls, sender: sender, mailbox: mailbox) {
        case .notAgentPacket:
            return .notAgentPacket
        case .rejected:
            return .rejected
        case .accepted(let received, _):
            return applyVerifiedPacket(received, in: app)
        }
    }

    @discardableResult
    func applyVerifiedPacket(_ received: TrayHandoffChannel.ReceivedPacket, in app: AppState) -> IncomingResult {
        let packet = received.packet
        switch packet.kind {
        case .wake(let destination, let statusFrame, let snapshot):
            cancelStartupAdoptionForWake()
            app.tray.restoreFromAgent(snapshot, replaceExisting: true)
            // Ensure Stow's menu-bar icon is installed before acknowledging so there is no gap.
            app.tray.setStatusItemDeferred(false)
            DispatchQueue.main.async { [weak app] in
                guard let app else { return }
                Self.present(destination: destination, statusFrame: statusFrame, in: app)
            }
            acknowledge(packet.id, token: received.token, to: received.replyMailbox, once: app.tray)
            return .wake

        case .adoptTransfer(let nonce, let snapshot):
            if let expected = pendingAdoptNonce, expected != nonce {
                Self.log.warning("Ignored adoptTransfer with unexpected nonce")
                return .rejected
            }
            app.tray.restoreFromAgent(snapshot, replaceExisting: app.tray.items.isEmpty)
            app.tray.setStatusItemDeferred(false)
            acknowledge(packet.id, token: received.token, to: received.replyMailbox, once: app.tray)
            if pendingAdoptNonce == nonce {
                adoptCompleted = true
                resumeAdoptionWaiter()
            }
            return .silentHandoff

        case .appendDrops(let rows):
            app.tray.appendDropsFromAgent(rows)
            writeAck(for: packet.id, token: received.token, to: received.replyMailbox)
            return .silentHandoff

        case .suspend, .adoptRequest, .quit:
            return .rejected
        }
    }

    private static func present(destination: TrayWakeDestination, statusFrame: CGRect?, in app: AppState) {
        switch destination {
        case .tray:
            app.tray.showFromAgent(at: statusFrame, fromDrag: false)
        case .trayFromDrag:
            app.tray.showFromAgent(at: statusFrame, fromDrag: true)
        case .welcome:
            app.showMainWindow()
        case .createArchive:
            app.beginNewArchive()
        case .settingsTray:
            SettingsRouter.shared.show(.tray)
        }
    }

    /// The agent takes its menu-bar icon away as soon as this ACK arrives, so a hand-back is
    /// acknowledged once Stow's own icon is on screen (see `TrayController.statusItemOnScreen`).
    private func acknowledge(_ packetID: UUID, token: TrayHandoffToken, to mailbox: any TrayHandoffMailbox,
                             once tray: TrayController) {
        guard tray.isStatusItemPending else {
            writeAck(for: packetID, token: token, to: mailbox)
            return
        }
        Task { @MainActor [weak self, weak tray] in
            await tray?.statusItemOnScreen()
            self?.writeAck(for: packetID, token: token, to: mailbox)
        }
    }

    private func writeAck(for packetID: UUID, token: TrayHandoffToken, to mailbox: any TrayHandoffMailbox) {
        do {
            try TrayHandoffChannel.writeAck(TrayHandoffAck(id: packetID), for: token, to: mailbox)
        } catch {
            Self.log.error("Failed to write handoff ACK: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Startup adoption & shutdown

    /// True when Stow launched externally while a trusted `StowTrayAgent` is already showing the
    /// menu-bar icon, so Stow defers creating its own `NSStatusItem` until adoption completes.
    func shouldDeferStatusItemAtLaunch() -> Bool {
        guard NSClassFromString("XCTestCase") == nil,
              UserDefaults.standard.string(forKey: "StowScene") == nil,
              !didReceiveWake else {
            return false
        }
        return !runningTrustedAgents().isEmpty
    }

    func adoptRunningAgentIfNeeded(app: AppState) {
        guard NSClassFromString("XCTestCase") == nil,
              UserDefaults.standard.string(forKey: "StowScene") == nil else {
            return
        }
        if didReceiveWake {
            app.tray.setStatusItemDeferred(false)
            return
        }
        guard adoptTask == nil else { return }
        guard !runningTrustedAgents().isEmpty else {
            app.tray.setStatusItemDeferred(false)
            return
        }
        app.tray.setStatusItemDeferred(true)
        _ = startAdoption(app: app, deferStatusItem: true) { [weak self] nonce in
            // A language restart opens this copy while the old one is still quitting. The helper
            // sends the Tray to whichever Stow runs from its bundle path, so ask once the old one
            // is gone (#437).
            await Self.waitForEarlierCopiesToExit()
            guard !Task.isCancelled else { return false }
            return await self?.sendAdoptRequest(nonce: nonce) ?? false
        }
    }

    /// Waits up to `timeout` for other running copies of this same Stow.app to exit.
    private static func waitForEarlierCopiesToExit(timeout: Duration = .seconds(3)) async {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownPath = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let earlier = NSRunningApplication
                .runningApplications(withBundleIdentifier: TrayAgentIdentity.hostBundleIdentifier)
                .contains { other in
                    other.processIdentifier != ownPID && !other.isTerminated
                        && other.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == ownPath
                }
            guard earlier else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Starts one adoption task, exposed internally so unit tests can inject `sendRequest` and
    /// verify `.wake` cancellation races without launching a real helper process.
    @discardableResult
    func startAdoption(
        app: AppState,
        deferStatusItem: Bool,
        sendRequest: @escaping @MainActor (UUID) async -> Bool
    ) -> Task<Void, Never>? {
        guard adoptTask == nil else { return nil }
        let task = Task { @MainActor [weak self, weak app] in
            guard let self, let app else { return }
            await self.performAdoption(app: app, deferStatusItem: deferStatusItem, sendRequest: sendRequest)
        }
        adoptTask = task
        return task
    }

    private func cancelStartupAdoptionForWake() {
        didReceiveWake = true
        adoptTask?.cancel()
        adoptTask = nil
        isAdopting = false
        pendingAdoptNonce = nil
        adoptCompleted = true
        resumeAdoptionWaiter()
    }

    private func performAdoption(
        app: AppState,
        deferStatusItem: Bool,
        sendRequest: @escaping @MainActor (UUID) async -> Bool
    ) async {
        guard !Task.isCancelled, !(deferStatusItem && didReceiveWake) else {
            app.tray.setStatusItemDeferred(false)
            return
        }
        let nonce = UUID()
        isAdopting = true
        pendingAdoptNonce = nonce
        adoptCompleted = false
        adoptContinuation = nil
        if deferStatusItem {
            app.tray.setStatusItemDeferred(true)
        }

        defer {
            if pendingAdoptNonce == nonce {
                adoptTask = nil
                isAdopting = false
                pendingAdoptNonce = nil
                adoptCompleted = false
                resumeAdoptionWaiter()
            }
            app.tray.setStatusItemDeferred(false)
            // An idle handoff declined during the adoption can try again now (#434).
            ApplicationLifecycle.shared.idleHandoffBlockerCleared()
        }

        guard await sendRequest(nonce) else { return }

        if !adoptCompleted && !Task.isCancelled {
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.pendingAdoptNonce == nonce else { return }
                self.resumeAdoptionWaiter()
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if self.adoptCompleted || Task.isCancelled {
                        continuation.resume()
                    } else {
                        self.adoptContinuation = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.pendingAdoptNonce == nonce else { return }
                    self.resumeAdoptionWaiter()
                }
            }
            timeoutTask.cancel()
        }
    }

    private func sendAdoptRequest(nonce: UUID) async -> Bool {
        let agents = runningTrustedAgents()
        guard let agent = agents.first else { return false }

        let packet = TrayHandoffPacket(kind: .adoptRequest(nonce: nonce))
        let mailbox = TrayHandoffChannel.defaultMailbox()
        let token: TrayHandoffToken
        do {
            // Also on the pasteboard: the running helper may predate the App Group mailbox (#434).
            token = try TrayHandoffChannel.postControlPacket(packet, in: mailbox)
        } catch {
            Self.log.error("Could not post adoptRequest handoff packet: \(error.localizedDescription, privacy: .public)")
            return false
        }
        defer { mailbox.removeAll(for: token) }

        let url = TrayHandoffChannel.url(for: token, target: .agent)
        let targetURL = agent.bundleURL ?? embeddedAgentURL
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = false

        let opened: Bool = await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([url], withApplicationAt: targetURL, configuration: config) { runningApp, error in
                if let error {
                    Self.log.error("Could not send adoptRequest to Tray agent: \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume(returning: runningApp != nil && error == nil)
            }
        }
        guard opened else { return false }

        _ = await TrayHandoffChannel.waitForAck(id: packet.id, token: token, in: mailbox, timeout: .seconds(2))
        mailbox.removeAll(for: token)
        return true
    }

    private func resumeAdoptionWaiter() {
        let continuation = adoptContinuation
        adoptContinuation = nil
        continuation?.resume()
    }

    func willTerminate() {
        adoptTask?.cancel()
        adoptTask = nil
        resumeAdoptionWaiter()
        TrayHandoffChannel.sweepStaleFiles()
        guard !isSuspendingToAgent else { return }
        guard NSClassFromString("XCTestCase") == nil,
              UserDefaults.standard.string(forKey: "StowScene") == nil else {
            return
        }
        let agents = runningTrustedAgents()
        guard !agents.isEmpty else { return }

        let mailbox = TrayHandoffChannel.defaultMailbox()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = false

        for agent in agents {
            let packet = TrayHandoffPacket(kind: .quit)
            guard let token = try? TrayHandoffChannel.postControlPacket(packet, in: mailbox) else { continue }
            defer { mailbox.removeAll(for: token) }
            let url = TrayHandoffChannel.url(for: token, target: .agent)
            let targetURL = agent.bundleURL ?? embeddedAgentURL
            let sent = DispatchSemaphore(value: 0)
            NSWorkspace.shared.open([url], withApplicationAt: targetURL, configuration: config) { _, _ in
                sent.signal()
            }
            _ = sent.wait(timeout: .now() + 1.0)
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline {
                if let ack = TrayHandoffChannel.readAck(for: token, from: mailbox), ack.id == packet.id { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }

    private func runningTrustedAgents() -> [NSRunningApplication] {
        let expectedURL = embeddedAgentURL
        return NSRunningApplication
            .runningApplications(withBundleIdentifier: TrayAgentIdentity.bundleIdentifier)
            .filter { candidate in
                guard !candidate.isTerminated else { return false }
                let info = TrayHandoffChannel.SenderInfo(
                    pid: candidate.processIdentifier,
                    bundleIdentifier: candidate.bundleIdentifier,
                    bundleURL: candidate.bundleURL,
                    teamIdentifier: TrayHandoffChannel.teamIdentifier(of: candidate.processIdentifier)
                )
                return TrayHandoffChannel.isTrustedSender(
                    info,
                    expectingBundleID: TrayAgentIdentity.bundleIdentifier,
                    expectedBundleURL: expectedURL,
                    ownTeamID: ownTeamID
                )
            }
    }
}
