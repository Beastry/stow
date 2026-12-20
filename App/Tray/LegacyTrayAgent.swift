import AppKit
import Foundation
import OSLog

/// Takes the Tray back from a menu-bar helper that Stow 0.1.16–0.1.19 left running (#393, #440).
///
/// Those releases quit Stow when it went idle and kept the Tray in `StowTrayAgent.app`, a helper
/// inside Stow.app. Stow now stays running while the Tray is on and has no helper, but one can
/// still be running after an update, holding the Tray's rows under its own menu-bar icon. The
/// update took its bundle away, so Stow can't open it to ask for them. Instead:
/// - while one runs, Stow keeps its own icon out of the menu bar, so there's one Tray icon;
/// - a click, held drag or menu item on the helper's icon sends its rows to Stow as it always did
///   (`wake`, then `appendDrops`). Stow adds them to its own and shows what was asked for, and the
///   helper quits once Stow's icon is on screen;
/// - once the helper is gone, for whatever reason, Stow's icon comes back.
///
/// Remove this with `TrayHandoff.swift` once updates from 0.1.19 and earlier no longer matter.
@MainActor
final class LegacyTrayAgent {
    static let shared = LegacyTrayAgent()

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
    /// Where an old helper ran from: inside this same Stow.app, before the update removed it.
    private var legacyAgentURL: URL { TrayAgentIdentity.embeddedAgentURL(in: Bundle.main.bundleURL) }

    private(set) var didReceiveWake = false
    /// The old helpers Stow's icon waits for, while it waits.
    private var awaited: [AwaitedAgent] = []
    private weak var waitingTray: TrayController?

    init() {}

    private static var isTestOrScene: Bool {
        NSClassFromString("XCTestCase") != nil || UserDefaults.standard.string(forKey: "StowScene") != nil
    }

    // MARK: - Launch

    /// Whether Stow starts while an old helper shows the Tray's icon, so its own waits.
    func shouldDeferStatusItemAtLaunch() -> Bool {
        guard !Self.isTestOrScene, !didReceiveWake else { return false }
        return !runningTrustedAgents().isEmpty
    }

    /// At launch: keeps Stow's icon out of the menu bar while an old helper runs.
    func start(app: AppState) {
        guard !Self.isTestOrScene else { return }
        holdStatusItem(while: runningTrustedAgents(), tray: app.tray)
    }

    /// Keeps `tray`'s icon away until each of `agents` has quit or one sends Stow the Tray.
    func holdStatusItem(while agents: [NSRunningApplication], tray: TrayController) {
        awaited = []
        let running = agents.filter { !$0.isTerminated }
        guard !didReceiveWake, !running.isEmpty else {
            waitingTray = nil
            tray.setStatusItemDeferred(false)
            return
        }
        Self.log.info("A Tray helper from an earlier Stow is running; Stow's icon waits for it")
        waitingTray = tray
        tray.setStatusItemDeferred(true)
        awaited = running.map { agent in
            AwaitedAgent(agent, exit: agent.observe(\.isTerminated) { [weak self] _, _ in
                Task { @MainActor in self?.agentMayHaveExited() }
            })
        }
        agentMayHaveExited()
    }

    /// Whether Stow's icon is waiting for an old helper.
    var isHoldingStatusItem: Bool { waitingTray != nil }

    private func agentMayHaveExited() {
        guard awaited.allSatisfy(\.agent.isTerminated) else { return }
        releaseStatusItem()
    }

    private func releaseStatusItem() {
        awaited = []
        let tray = waitingTray
        waitingTray = nil
        tray?.setStatusItemDeferred(false)
    }

    // MARK: - Packets from an old helper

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
            expectedBundleURL: legacyAgentURL,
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
            didReceiveWake = true
            return .accepted(received: received, isWake: true)
        case .appendDrops:
            return .accepted(received: received, isWake: false)
        case .suspend, .adoptRequest, .adoptTransfer, .quit:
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
            didReceiveWake = true
            // Stow may have been running all along, with rows of its own: add the helper's to them.
            app.tray.restore(snapshot, replaceExisting: false)
            // The helper quits after the ACK, which waits for this icon, so there's no gap.
            if waitingTray != nil {
                releaseStatusItem()
            } else {
                app.tray.setStatusItemDeferred(false)
            }
            DispatchQueue.main.async { [weak app] in
                guard let app else { return }
                Self.present(destination: destination, statusFrame: statusFrame, in: app)
            }
            acknowledge(packet.id, token: received.token, to: received.replyMailbox, once: app.tray)
            return .wake

        case .appendDrops(let rows):
            app.tray.appendDropsFromAgent(rows)
            writeAck(for: packet.id, token: received.token, to: received.replyMailbox)
            return .silentHandoff

        case .suspend, .adoptRequest, .adoptTransfer, .quit:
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

    /// The helper takes its menu-bar icon away as soon as this ACK arrives, so it's written once
    /// Stow's own icon is on screen (see `TrayStatusItemDisplay`).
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

    /// One helper and the observation of its exit. The observation must end before the process
    /// object it observes is released, or AppKit warns that a crash is likely (and crashes).
    private nonisolated final class AwaitedAgent {
        let agent: NSRunningApplication
        private let exit: NSKeyValueObservation

        init(_ agent: NSRunningApplication, exit: NSKeyValueObservation) {
            self.agent = agent
            self.exit = exit
        }

        deinit { exit.invalidate() }
    }

    // MARK: - Finding an old helper

    private func runningTrustedAgents() -> [NSRunningApplication] {
        let expectedURL = legacyAgentURL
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
