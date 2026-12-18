import AppKit
import Darwin
import Foundation
import Testing
@testable import Stow

/// Unit and integration tests for the production menu-bar Tray Agent (#393):
/// URL + Mailbox (App Group file / private pasteboard) transport, sender verification,
/// per-row fault isolation across missing/deleted/trashed/offline/unreadable files,
/// file identity across renames and replacements, and host suspend/restore/adoption orchestration.
@MainActor
@Suite("Tray agent handoff", .serialized)
struct TrayAgentHandoffTests {
    private func tempFolder(_ label: String = "TrayAgentHandoff") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private func defaultsSuite() throws -> (UserDefaults, String) {
        let name = "TrayAgentHandoffTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        return (store, name)
    }

    private func makeEnabledTray(in store: UserDefaults) -> TrayController {
        store.set(true, forKey: SettingsKeys.trayEnabled)
        store.set(true, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        store.set(false, forKey: SettingsKeys.trayPinned)
        let tray = TrayController(settings: store, monitorsSystemEvents: false)
        tray.applySettings()
        return tray
    }

    // MARK: - 1. Handoff types, URL routing & File/Pasteboard mailboxes

    @Test func handoffTypesAndEveryPacketKindRoundTrip() throws {
        let fixedDate = Date(timeIntervalSinceReferenceDate: 1_700_000_000)
        let rowID1 = UUID()
        let rowID2 = UUID()
        let identityWithUUID = TrayFileIdentity(
            inode: 987_654_321,
            volumeUUID: "11111111-2222-3333-4444-555555555555",
            mountPoint: "/Volumes/Work",
            fileSystem: [12, 34],
            volumeName: "Work"
        )
        let identityWithoutUUID = TrayFileIdentity(
            inode: 42,
            volumeUUID: nil,
            mountPoint: "/Volumes/FATDisk",
            fileSystem: [-7, 99],
            volumeName: "FATDisk"
        )

        // Codable round-trip for TrayFileIdentity and every TrayAvailability case.
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for identity in [identityWithUUID, identityWithoutUUID] {
            let encoded = try encoder.encode(identity)
            let decoded = try decoder.decode(TrayFileIdentity.self, from: encoded)
            #expect(decoded == identity)
        }
        let availabilities: [TrayAvailability] = [
            .available, .missing, .inTrash, .offline("Backup"), .noAccess
        ]
        for availability in availabilities {
            let encoded = try encoder.encode(availability)
            let decoded = try decoder.decode(TrayAvailability.self, from: encoded)
            #expect(decoded == availability)
        }

        // Settings round-trip across explicit languages and system default (nil).
        let settingsVariants: [TrayAgentSettings] = [
            TrayAgentSettings(showWhileDragging: true, preferredLanguage: "zh-Hans"),
            TrayAgentSettings(showWhileDragging: false, preferredLanguage: "en"),
            TrayAgentSettings(showWhileDragging: true, preferredLanguage: nil)
        ]
        for settings in settingsVariants {
            let decoded = try decoder.decode(TrayAgentSettings.self, from: try encoder.encode(settings))
            #expect(decoded == settings)
        }

        // Secondary-display negative coordinates for both panel placement and menu-bar status frame.
        let negativePlacement = CGRect(x: -1280.5, y: -320.25, width: 320, height: 420)
        let negativeStatusFrame = CGRect(x: -940.0, y: -24.0, width: 28, height: 24)
        let row1 = TrayHandoffRow(
            id: rowID1,
            name: "Report.pdf",
            size: 16_384,
            isFolder: false,
            path: "/Volumes/Work/Report.pdf",
            identity: identityWithUUID,
            availability: .available,
            transferBookmark: Data([0x01, 0x02, 0x03]),
            hostBookmark: Data([0x0a, 0x0b]),
            selected: true
        )
        let row2 = TrayHandoffRow(
            id: rowID2,
            name: "Archive Folder",
            size: 0,
            isFolder: true,
            path: "/Volumes/Backup/Archive Folder",
            identity: identityWithoutUUID,
            availability: .offline("Backup"),
            transferBookmark: nil,
            hostBookmark: Data("opaque-host-bookmark".utf8),
            selected: false
        )
        let snapshot = TrayHandoffSnapshot(
            rows: [row1, row2],
            anchorID: rowID1,
            placement: negativePlacement,
            isPinned: true,
            settings: TrayAgentSettings(showWhileDragging: false, preferredLanguage: "zh-Hans")
        )

        let nonce = UUID()
        let kinds: [TrayHandoffPacket.Kind] = [
            .suspend(snapshot),
            .wake(destination: .tray, statusFrame: negativeStatusFrame, snapshot: snapshot),
            .wake(destination: .trayFromDrag, statusFrame: negativeStatusFrame, snapshot: snapshot),
            .wake(destination: .welcome, statusFrame: nil, snapshot: TrayHandoffSnapshot()),
            .wake(destination: .createArchive, statusFrame: CGRect(x: 100, y: 880, width: 26, height: 22), snapshot: snapshot),
            .wake(destination: .settingsTray, statusFrame: nil, snapshot: snapshot),
            .adoptRequest(nonce: nonce),
            .adoptTransfer(nonce: nonce, snapshot: snapshot),
            .appendDrops(rows: [row1, row2]),
            .quit
        ]

        for kind in kinds {
            let packet = TrayHandoffPacket(id: UUID(), created: fixedDate, kind: kind)
            let data = try encoder.encode(packet)
            let decoded = try decoder.decode(TrayHandoffPacket.self, from: data)
            #expect(decoded == packet)
            #expect(decoded.version == TrayHandoffPacket.currentVersion)
        }
    }

    @Test func wakeDestinationActivationPolicyMatchesSurfaceContract() {
        #expect(!TrayWakeDestination.tray.activatesHost, "Tray is a non-activating floating panel")
        #expect(!TrayWakeDestination.trayFromDrag.activatesHost, "Spring-loaded drag must never interrupt the source app")
        #expect(TrayWakeDestination.welcome.activatesHost)
        #expect(TrayWakeDestination.createArchive.activatesHost)
        #expect(TrayWakeDestination.settingsTray.activatesHost)
    }

    @Test func agentIdentityAndTimingConstantsMatchHostRules() {
        let hostURL = URL(filePath: "/Applications/Stow.app", directoryHint: .isDirectory)
        let agentURL = TrayAgentIdentity.embeddedAgentURL(in: hostURL)
        #expect(agentURL.path == "/Applications/Stow.app/Contents/Helpers/StowTrayAgent.app")
        #expect(TrayAgentIdentity.enclosingHostURL(from: agentURL).standardizedFileURL == hostURL.standardizedFileURL)
        #expect(TrayAgentIdentity.appGroupIdentifier == AppGroup.identifier)
        #expect(TrayAgentIdentity.hostURLScheme == "stow")
        #expect(TrayAgentIdentity.agentURLScheme == "stow-tray-agent")

        #expect(TrayTiming.springDelay(system: nil) == .milliseconds(500))
        #expect(TrayTiming.springDelay(system: 0.1) == .milliseconds(200))
        #expect(TrayTiming.springDelay(system: 0.75) == .milliseconds(750))
        #expect(TrayTiming.springDelay(system: 4.0) == .milliseconds(1500))
        #expect(TrayTiming.dropConfirmation == .seconds(1))
    }

    @Test func handoffURLRoutingSeparatesTrayHostAgentAndFinderHandoff() throws {
        let token1 = TrayHandoffToken.random()
        let token2 = TrayHandoffToken.random()
        #expect(token1 != token2)
        #expect(token1.value.count == 32)
        #expect(TrayHandoffToken(token1.value) == token1)
        #expect(TrayHandoffToken(token1.value.uppercased()) == nil, "Uppercase hex must be rejected")
        #expect(TrayHandoffToken(String(token1.value.dropLast())) == nil, "Short tokens must be rejected")
        #expect(TrayHandoffToken(token1.value + "a") == nil, "Overlong tokens must be rejected")
        #expect(TrayHandoffToken(String(repeating: "g", count: 32)) == nil, "Non-hex tokens must be rejected")

        let hostURL = TrayHandoffChannel.url(for: token1, target: .host)
        let agentURL = TrayHandoffChannel.url(for: token1, target: .agent)
        #expect(hostURL.absoluteString == "stow://tray/\(token1.value)")
        #expect(agentURL.absoluteString == "stow-tray-agent://tray/\(token1.value)")

        // Strict target separation: host URLs never match agent target and vice versa.
        #expect(TrayHandoffChannel.isTrayHandoffURL(hostURL, target: .host))
        #expect(!TrayHandoffChannel.isTrayHandoffURL(hostURL, target: .agent))
        #expect(TrayHandoffChannel.token(in: hostURL, target: .host) == token1)
        #expect(TrayHandoffChannel.token(in: hostURL, target: .agent) == nil)
        #expect(TrayAgentCoordinator.isAgentPacketURL(hostURL))

        #expect(TrayHandoffChannel.isTrayHandoffURL(agentURL, target: .agent))
        #expect(!TrayHandoffChannel.isTrayHandoffURL(agentURL, target: .host))
        #expect(TrayHandoffChannel.token(in: agentURL, target: .agent) == token1)
        #expect(TrayHandoffChannel.token(in: agentURL, target: .host) == nil)
        #expect(!TrayAgentCoordinator.isAgentPacketURL(agentURL))

        // FinderSync's stow://handoff/<token> must remain completely untouched by Tray routing.
        let finderURL = Handoff.url(for: HandoffToken.random())
        #expect(!TrayHandoffChannel.isTrayHandoffURL(finderURL, target: .host))
        #expect(!TrayHandoffChannel.isTrayHandoffURL(finderURL, target: .agent))
        #expect(TrayHandoffChannel.token(in: finderURL, target: .host) == nil)
        #expect(!TrayAgentCoordinator.isAgentPacketURL(finderURL))

        // Strict URL hygiene: query, fragment, user, port, or extra path segments are rejected.
        let malformed = [
            "stow://tray/\(token1.value)?x=1",
            "stow://tray/\(token1.value)#frag",
            "stow://user@tray/\(token1.value)",
            "stow://tray:8080/\(token1.value)",
            "stow://tray/\(token1.value)/extra",
            "stow://tray/not-a-hex-token"
        ]
        for raw in malformed {
            let url = try #require(URL(string: raw))
            #expect(TrayHandoffChannel.token(in: url, target: .host) == nil, "Malformed URL must be rejected: \(raw)")
        }
    }

    @Test func fileMailboxUsesPrivatePermissionsSingleUseTakeAndAtomicAck() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let mailbox = TrayFileHandoffMailbox(root: root)

        let now = Date(timeIntervalSinceReferenceDate: 1_700_000_000)
        let packet = TrayHandoffPacket(id: UUID(), created: now, kind: .adoptRequest(nonce: UUID()))
        let token = try TrayHandoffChannel.postPacket(packet, in: mailbox)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: mailbox.directory.path)
        let dirPerms = try #require(dirAttrs[.posixPermissions] as? Int)
        #expect(dirPerms & 0o777 == 0o700)

        let pktURL = mailbox.packetURL(for: token)
        let pktAttrs = try FileManager.default.attributesOfItem(atPath: pktURL.path)
        let pktPerms = try #require(pktAttrs[.posixPermissions] as? Int)
        #expect(pktPerms & 0o777 == 0o600, "Mailbox packet files must be owner-only (0600)")

        // O_EXCL refuses posting a second packet under the same token.
        #expect(throws: (any Error).self) {
            _ = try TrayHandoffChannel.postPacket(packet, for: token, in: mailbox)
        }

        // takePacket consumes the packet once (replay returns nil).
        let received = try #require(TrayHandoffChannel.takePacket(for: token, from: mailbox, now: now))
        #expect(received.packet == packet)
        #expect(received.token == token)
        #expect(!FileManager.default.fileExists(atPath: pktURL.path))
        #expect(TrayHandoffChannel.takePacket(for: token, from: mailbox, now: now) == nil)
        #expect(TrayHandoffChannel.readAck(for: token, from: mailbox) == nil)

        // writeAck publishes an atomic 0600 .ack file with no leftover .ack.tmp.
        let ack = TrayHandoffAck(id: packet.id, pid: 4242, accepted: true, uptimeNanoseconds: 123_456)
        try TrayHandoffChannel.writeAck(ack, for: token, to: received.replyMailbox)

        let ackURL = mailbox.ackURL(for: token)
        let ackAttrs = try FileManager.default.attributesOfItem(atPath: ackURL.path)
        let ackPerms = try #require(ackAttrs[.posixPermissions] as? Int)
        #expect(ackPerms & 0o777 == 0o600, "Mailbox ACK files must be owner-only (0600)")
        #expect(TrayHandoffChannel.readAck(for: token, from: mailbox) == ack)

        mailbox.removeAll(for: token)
        #expect(!FileManager.default.fileExists(atPath: ackURL.path))
    }

    @Test func takePacketRejectsCorruptUnsupportedVersionAndStaleOrFuturePackets() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let mailbox = TrayFileHandoffMailbox(root: root)
        let now = Date(timeIntervalSinceReferenceDate: 1_700_000_000)

        // Unsupported version.
        var badVersion = TrayHandoffPacket(id: UUID(), created: now, kind: .quit)
        badVersion.version = TrayHandoffPacket.currentVersion + 1
        let badVersionToken = try TrayHandoffChannel.postPacket(badVersion, in: mailbox)
        #expect(TrayHandoffChannel.takePacket(for: badVersionToken, from: mailbox, now: now) == nil)

        // Stale packet (> staleAge).
        let stale = TrayHandoffPacket(id: UUID(), created: now.addingTimeInterval(-(TrayHandoffChannel.staleAge + 1)), kind: .quit)
        let staleToken = try TrayHandoffChannel.postPacket(stale, in: mailbox)
        #expect(TrayHandoffChannel.takePacket(for: staleToken, from: mailbox, now: now) == nil)

        // Far-future packet (> 30s ahead).
        let future = TrayHandoffPacket(id: UUID(), created: now.addingTimeInterval(60), kind: .quit)
        let futureToken = try TrayHandoffChannel.postPacket(future, in: mailbox)
        #expect(TrayHandoffChannel.takePacket(for: futureToken, from: mailbox, now: now) == nil)

        // Corrupt JSON payload.
        let corruptToken = TrayHandoffToken.random()
        try mailbox.postPacket(Data("not json".utf8), for: corruptToken)
        #expect(TrayHandoffChannel.takePacket(for: corruptToken, from: mailbox, now: now) == nil)
    }

    @Test func fileMailboxWaitForAckAndSweepStaleFilesWorkDeterministically() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let mailbox = TrayFileHandoffMailbox(root: root)

        // 1. Prompt kqueue wakeup when ACK is written asynchronously.
        let packet = TrayHandoffPacket(kind: .quit)
        let token = try TrayHandoffChannel.postPacket(packet, in: mailbox)
        defer { mailbox.removeAll(for: token) }
        let expectedAck = TrayHandoffAck(id: packet.id, pid: 1234, accepted: true, uptimeNanoseconds: 500)

        let writer = Task.detached {
            try? await Task.sleep(for: .milliseconds(30))
            try? TrayHandoffChannel.writeAck(expectedAck, for: token, to: mailbox)
        }
        let started = ContinuousClock.now
        let received = await TrayHandoffChannel.waitForAck(id: packet.id, token: token, in: mailbox, timeout: .seconds(3))
        let elapsed = ContinuousClock.now - started
        await writer.value

        #expect(received == expectedAck)
        #expect(elapsed < .seconds(2), "waitForAck should wake promptly on file mailbox write")

        // 2. Immediate return when ACK already exists.
        let immediate = await TrayHandoffChannel.waitForAck(id: packet.id, token: token, in: mailbox, timeout: .milliseconds(50))
        #expect(immediate == expectedAck)

        // 3. Timeout returns nil when no ACK arrives.
        let silentToken = TrayHandoffToken.random()
        let timedOut = await TrayHandoffChannel.waitForAck(id: UUID(), token: silentToken, in: mailbox, timeout: .milliseconds(70))
        #expect(timedOut == nil)

        // 4. Mismatched packet ID returns nil.
        let mismatchToken = TrayHandoffToken.random()
        defer { mailbox.removeAll(for: mismatchToken) }
        try TrayHandoffChannel.writeAck(TrayHandoffAck(id: UUID(), pid: 1234, accepted: true), for: mismatchToken, to: mailbox)
        let mismatched = await TrayHandoffChannel.waitForAck(id: UUID(), token: mismatchToken, in: mailbox, timeout: .milliseconds(70))
        #expect(mismatched == nil)

        // 5. sweepStaleFiles removes old .pkt/.ack/.tmp files while keeping fresh and unrelated files.
        let now = Date(timeIntervalSinceReferenceDate: 1_700_000_000)
        try FileManager.default.createDirectory(at: mailbox.directory, withIntermediateDirectories: true)
        let oldPkt = mailbox.directory.appending(path: "old.pkt")
        let boundaryAck = mailbox.directory.appending(path: "boundary.ack")
        let oldTmp = mailbox.directory.appending(path: "orphan.ack.tmp")
        let freshPkt = mailbox.directory.appending(path: "fresh.pkt")
        let unrelated = mailbox.directory.appending(path: "notes.txt")
        for url in [oldPkt, boundaryAck, oldTmp, freshPkt, unrelated] {
            try write("payload", to: url)
        }
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-600)], ofItemAtPath: oldPkt.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: boundaryAck.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-400)], ofItemAtPath: oldTmp.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: freshPkt.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-600)], ofItemAtPath: unrelated.path)

        mailbox.sweepStaleFiles(olderThan: 300, now: now)
        #expect(!FileManager.default.fileExists(atPath: oldPkt.path))
        #expect(!FileManager.default.fileExists(atPath: boundaryAck.path))
        #expect(!FileManager.default.fileExists(atPath: oldTmp.path))
        #expect(FileManager.default.fileExists(atPath: freshPkt.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func pasteboardAndGroupFallbackMailboxesRoutePacketsAndMatchingAcks() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Standalone TrayPasteboardHandoffMailbox: single-use take + async waitForAck + cleanup.
        let pbMailbox = TrayPasteboardHandoffMailbox()
        let pbPacket = TrayHandoffPacket(kind: .quit)
        let pbToken = try TrayHandoffChannel.postPacket(pbPacket, in: pbMailbox)
        defer { pbMailbox.removeAll(for: pbToken) }

        let taken = try #require(TrayHandoffChannel.takePacket(for: pbToken, from: pbMailbox))
        #expect(taken.packet.id == pbPacket.id)
        #expect(TrayHandoffChannel.takePacket(for: pbToken, from: pbMailbox) == nil, "Pasteboard packet must be single-use")

        let expectedAck = TrayHandoffAck(id: pbPacket.id, pid: 888, accepted: true, uptimeNanoseconds: 777)
        let writer = Task.detached {
            try? await Task.sleep(for: .milliseconds(25))
            try? TrayHandoffChannel.writeAck(expectedAck, for: pbToken, to: pbMailbox)
        }
        let receivedAck = await TrayHandoffChannel.waitForAck(id: pbPacket.id, token: pbToken, in: pbMailbox, timeout: .seconds(2))
        await writer.value
        #expect(receivedAck == expectedAck)

        pbMailbox.removeAll(for: pbToken)
        #expect(TrayHandoffChannel.readAck(for: pbToken, from: pbMailbox) == nil)

        // 2. TrayGroupHandoffMailbox routes ACK back to whichever backend delivered the packet.
        let fileMailbox = TrayFileHandoffMailbox(root: root)
        let groupMailbox = TrayGroupHandoffMailbox(file: fileMailbox, fallback: pbMailbox)

        // Case A: Posted only to pasteboard fallback -> group takePacket delivers it and routes ACK to pasteboard.
        let fallbackPacket = TrayHandoffPacket(kind: .adoptRequest(nonce: UUID()))
        let fallbackToken = try TrayHandoffChannel.postPacket(fallbackPacket, in: pbMailbox)
        defer { groupMailbox.removeAll(for: fallbackToken) }

        let receivedFallback = try #require(TrayHandoffChannel.takePacket(for: fallbackToken, from: groupMailbox))
        #expect(receivedFallback.packet.id == fallbackPacket.id)
        let fallbackAck = TrayHandoffAck(id: fallbackPacket.id, pid: 901, accepted: true)
        try TrayHandoffChannel.writeAck(fallbackAck, for: fallbackToken, to: receivedFallback.replyMailbox)
        #expect(TrayHandoffChannel.readAck(for: fallbackToken, from: pbMailbox) == fallbackAck)
        #expect(TrayHandoffChannel.readAck(for: fallbackToken, from: fileMailbox) == nil)

        // Case B: When file backend cannot write (root is a file, not a directory), postPacket falls back to pasteboard.
        let blockerFile = root.appending(path: "not-a-directory")
        try write("block", to: blockerFile)
        let brokenGroup = TrayGroupHandoffMailbox(file: TrayFileHandoffMailbox(root: blockerFile), fallback: pbMailbox)
        let autoFallbackPacket = TrayHandoffPacket(kind: .quit)
        let autoFallbackToken = try TrayHandoffChannel.postPacket(autoFallbackPacket, in: brokenGroup)
        defer { brokenGroup.removeAll(for: autoFallbackToken) }

        let autoReceived = try #require(TrayHandoffChannel.takePacket(for: autoFallbackToken, from: pbMailbox))
        #expect(autoReceived.packet.id == autoFallbackPacket.id)
    }

    /// An automatic update can install 0.1.17 or later while a helper from 0.1.16 or earlier, which
    /// reads only the pasteboard, keeps the Tray (#434).
    @Test func controlPacketsAlsoReachPasteboardOnlyHelpers() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let pbMailbox = TrayPasteboardHandoffMailbox()
        let fileMailbox = TrayFileHandoffMailbox(root: root)
        let groupMailbox = TrayGroupHandoffMailbox(file: fileMailbox, fallback: pbMailbox)

        #expect(TrayHandoffPacket.Kind.adoptRequest(nonce: UUID()).carriesNoFiles)
        #expect(TrayHandoffPacket.Kind.quit.carriesNoFiles)
        #expect(!TrayHandoffPacket.Kind.suspend(TrayHandoffSnapshot()).carriesNoFiles)
        #expect(!TrayHandoffPacket.Kind.appendDrops(rows: []).carriesNoFiles)

        // A helper from 0.1.16 or earlier takes the pasteboard copy; the sender's cleanup removes the file.
        let adopt = TrayHandoffPacket(kind: .adoptRequest(nonce: UUID()))
        let adoptToken = try TrayHandoffChannel.postControlPacket(adopt, in: groupMailbox)
        defer { groupMailbox.removeAll(for: adoptToken) }
        let legacy = try #require(TrayHandoffChannel.takePacket(for: adoptToken, from: pbMailbox))
        #expect(legacy.packet == adopt)
        groupMailbox.removeAll(for: adoptToken)
        #expect(TrayHandoffChannel.takePacket(for: adoptToken, from: fileMailbox) == nil)

        // A current helper takes the file, empties the pasteboard copy and replies on the file.
        let quit = TrayHandoffPacket(kind: .quit)
        let quitToken = try TrayHandoffChannel.postControlPacket(quit, in: groupMailbox)
        defer { groupMailbox.removeAll(for: quitToken) }
        let current = try #require(TrayHandoffChannel.takePacket(for: quitToken, from: groupMailbox))
        #expect(current.packet == quit)
        #expect(current.replyMailbox is TrayFileHandoffMailbox)
        #expect(TrayHandoffChannel.takePacket(for: quitToken, from: pbMailbox) == nil,
                "The pasteboard copy must not deliver the same packet again")

        // The Tray's rows and bookmarks stay in the container.
        let suspend = TrayHandoffPacket(kind: .suspend(TrayHandoffSnapshot()))
        let suspendToken = try TrayHandoffChannel.postControlPacket(suspend, in: groupMailbox)
        defer { groupMailbox.removeAll(for: suspendToken) }
        #expect(TrayHandoffChannel.takePacket(for: suspendToken, from: pbMailbox) == nil)
        #expect(TrayHandoffChannel.takePacket(for: suspendToken, from: fileMailbox)?.packet == suspend)

        // When the container can't be written, the pasteboard copy still gets through.
        let blockerFile = root.appending(path: "not-a-directory")
        try write("block", to: blockerFile)
        let brokenGroup = TrayGroupHandoffMailbox(file: TrayFileHandoffMailbox(root: blockerFile), fallback: pbMailbox)
        let brokenToken = try TrayHandoffChannel.postControlPacket(quit, in: brokenGroup)
        defer { brokenGroup.removeAll(for: brokenToken) }
        #expect(TrayHandoffChannel.takePacket(for: brokenToken, from: pbMailbox)?.packet == quit)

        // Without the App Group (unsigned builds), the packet uses the one mailbox there is.
        let pbToken = try TrayHandoffChannel.postControlPacket(quit, in: pbMailbox)
        defer { pbMailbox.removeAll(for: pbToken) }
        #expect(TrayHandoffChannel.takePacket(for: pbToken, from: pbMailbox)?.packet == quit)
    }

    // MARK: - 2. Sender verification

    @Test func senderVerificationAcceptsExactBundleOrSymlinkOrMatchingTeamID() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let hostBundle = root.appending(path: "Stow.app", directoryHint: .isDirectory)
        let agentBundle = TrayAgentIdentity.embeddedAgentURL(in: hostBundle)
        try FileManager.default.createDirectory(at: agentBundle, withIntermediateDirectories: true)

        let symlinkHost = root.appending(path: "SymlinkStow.app")
        try FileManager.default.createSymbolicLink(at: symlinkHost, withDestinationURL: hostBundle)
        let symlinkAgent = TrayAgentIdentity.embeddedAgentURL(in: symlinkHost)

        let otherLocation = root.appending(path: "Updated/Stow.app/Contents/Helpers/StowTrayAgent.app", directoryHint: .isDirectory)

        // Exact paired bundle ID + exact bundle URL (even when unsigned / ad-hoc).
        let exactSender = TrayHandoffChannel.SenderInfo(
            pid: 501,
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: agentBundle,
            teamIdentifier: nil
        )
        #expect(TrayHandoffChannel.isTrustedSender(
            exactSender,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: agentBundle,
            ownTeamID: nil
        ))

        // Symlinked sender bundle URL resolves to the exact paired bundle URL.
        let symlinkSender = TrayHandoffChannel.SenderInfo(
            pid: 502,
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: symlinkAgent,
            teamIdentifier: nil
        )
        #expect(TrayHandoffChannel.isTrustedSender(
            symlinkSender,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: agentBundle,
            ownTeamID: nil
        ))
        #expect(TrayHandoffChannel.isTrustedSender(
            exactSender,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: symlinkAgent,
            ownTeamID: nil
        ))

        // Matching non-empty Team ID + paired bundle ID (Sparkle in-place replacement case).
        let sparkleReplacedSender = TrayHandoffChannel.SenderInfo(
            pid: 503,
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: otherLocation,
            teamIdentifier: "TEAM123456"
        )
        #expect(TrayHandoffChannel.isTrustedSender(
            sparkleReplacedSender,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: agentBundle,
            ownTeamID: "TEAM123456"
        ))
    }

    @Test func senderVerificationRejectsUntrustedImpostorsAndInvalidPIDs() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let expectedAgent = TrayAgentIdentity.embeddedAgentURL(in: root.appending(path: "Stow.app", directoryHint: .isDirectory))
        let impostorAgent = TrayAgentIdentity.embeddedAgentURL(in: root.appending(path: "Evil.app", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: expectedAgent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: impostorAgent, withIntermediateDirectories: true)

        // nil sender.
        #expect(!TrayHandoffChannel.isTrustedSender(
            nil,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: expectedAgent,
            ownTeamID: "TEAM123456"
        ))

        // pid <= 0.
        for badPID: Int32 in [0, -1, -42] {
            let sender = TrayHandoffChannel.SenderInfo(
                pid: badPID,
                bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
                bundleURL: expectedAgent,
                teamIdentifier: "TEAM123456"
            )
            #expect(!TrayHandoffChannel.isTrustedSender(
                sender,
                expectingBundleID: TrayAgentIdentity.bundleIdentifier,
                expectedBundleURL: expectedAgent,
                ownTeamID: "TEAM123456"
            ))
        }

        // Wrong or nil bundle ID (even when URL and Team ID match).
        for badBundleID: String? in ["com.evil.Agent", TrayAgentIdentity.hostBundleIdentifier, nil] {
            let sender = TrayHandoffChannel.SenderInfo(
                pid: 600,
                bundleIdentifier: badBundleID,
                bundleURL: expectedAgent,
                teamIdentifier: "TEAM123456"
            )
            #expect(!TrayHandoffChannel.isTrustedSender(
                sender,
                expectingBundleID: TrayAgentIdentity.bundleIdentifier,
                expectedBundleURL: expectedAgent,
                ownTeamID: "TEAM123456"
            ))
        }

        // Wrong bundle URL when unsigned / ad-hoc (ownTeamID == nil) or empty team ID.
        let wrongLocationUnsigned = TrayHandoffChannel.SenderInfo(
            pid: 601,
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: impostorAgent,
            teamIdentifier: nil
        )
        #expect(!TrayHandoffChannel.isTrustedSender(
            wrongLocationUnsigned,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: expectedAgent,
            ownTeamID: nil
        ))
        let emptyTeamSender = TrayHandoffChannel.SenderInfo(
            pid: 602,
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: impostorAgent,
            teamIdentifier: ""
        )
        #expect(!TrayHandoffChannel.isTrustedSender(
            emptyTeamSender,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: expectedAgent,
            ownTeamID: ""
        ))

        // Mismatched Team ID when bundle URL differs.
        let wrongTeamSender = TrayHandoffChannel.SenderInfo(
            pid: 603,
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: impostorAgent,
            teamIdentifier: "OTHER99999"
        )
        #expect(!TrayHandoffChannel.isTrustedSender(
            wrongTeamSender,
            expectingBundleID: TrayAgentIdentity.bundleIdentifier,
            expectedBundleURL: expectedAgent,
            ownTeamID: "TEAM123456"
        ))
    }

    // MARK: - 3. Fault isolation: missing / deleted / trashed / offline / unreadable rows

    @Test func deletedSiblingRowNeverBlocksValidRowInAgentExportAndHostRestore() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        let keep = root.appending(path: "Keep.txt")
        let gone = root.appending(path: "Gone.txt")
        try write("kept payload", to: keep)
        try write("will vanish", to: gone)

        let shelf = TrayAgentShelf()
        shelf.acceptDrops([keep, gone])
        #expect(shelf.entries.count == 2)
        let keepID = shelf.entries[0].id
        let goneID = shelf.entries[1].id
        let goneIdentity = try #require(shelf.entries[1].identity)

        // Delete the second file while the agent sits idle.
        try FileManager.default.removeItem(at: gone)

        let snapshot = shelf.exportSnapshot()
        #expect(snapshot.rows.count == 2)

        let keepRow = snapshot.rows[0]
        #expect(keepRow.id == keepID)
        #expect(keepRow.name == "Keep.txt")
        #expect(keepRow.availability == .available)
        let bookmark = try #require(keepRow.transferBookmark)
        let resolved = try #require(TrayHandoffChannel.resolveTransferBookmark(bookmark, expectedIdentity: keepRow.identity))
        defer { resolved.scopedURL?.stopAccessingSecurityScopedResource() }
        #expect(try String(contentsOf: resolved.url, encoding: .utf8) == "kept payload")

        let goneRow = snapshot.rows[1]
        #expect(goneRow.id == goneID)
        #expect(goneRow.name == "Gone.txt")
        #expect(goneRow.availability == .missing)
        #expect(goneRow.transferBookmark == nil)
        #expect(goneRow.identity == goneIdentity)

        // Restoring into TrayController keeps BOTH rows: valid row readable, deleted row .missing with identity intact.
        let tray = TrayController(settings: store, monitorsSystemEvents: false)
        tray.restoreFromAgent(snapshot, replaceExisting: true)
        #expect(tray.items.map(\.id) == [keepID, goneID])
        #expect(tray.items[0].availability == .available)
        #expect(tray.items[1].availability == .missing)
        #expect(tray.items[1].name == "Gone.txt")
        #expect(tray.items[1].identity == goneIdentity)
        let restoredKeepURL = try #require(tray.items[0].url)
        #expect(try String(contentsOf: restoredKeepURL, encoding: .utf8) == "kept payload")
        #expect(tray.targetURLs.map(\.lastPathComponent) == ["Keep.txt"])

        await tray.refreshAvailability()
        #expect(tray.items.map(\.id) == [keepID, goneID])
        #expect(tray.items[0].availability == .available)
        #expect(tray.items[1].availability == .missing)
    }

    @Test func offlineVolumeRowPreservesIdentityAndHostBookmarkAcrossFullCycle() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        let local = root.appending(path: "Local.txt")
        try write("local data", to: local)
        let localIdentity = try #require(TrayFileIdentity(of: local))
        let localBookmark = try #require(TrayHandoffChannel.makeTransferBookmark(for: local))

        let offlineIdentity = TrayFileIdentity(
            inode: 77_001,
            volumeUUID: UUID().uuidString,
            mountPoint: "/Volumes/Backup-\(UUID().uuidString)",
            fileSystem: [3, 4],
            volumeName: "Backup"
        )
        let opaqueHostBookmark = Data("stow-host-security-scoped-bookmark-bytes".utf8)
        let localID = UUID()
        let offlineID = UUID()

        let incoming = TrayHandoffSnapshot(
            rows: [
                TrayHandoffRow(
                    id: localID,
                    name: "Local.txt",
                    size: 10,
                    isFolder: false,
                    path: local.path,
                    identity: localIdentity,
                    availability: .available,
                    transferBookmark: localBookmark,
                    hostBookmark: nil,
                    selected: false
                ),
                TrayHandoffRow(
                    id: offlineID,
                    name: "Archive.zip",
                    size: 4096,
                    isFolder: false,
                    path: offlineIdentity.mountPoint + "/Archive.zip",
                    identity: offlineIdentity,
                    availability: .available, // Simulate volume disconnecting during handoff
                    transferBookmark: nil,
                    hostBookmark: opaqueHostBookmark,
                    selected: true
                )
            ],
            anchorID: offlineID,
            placement: CGRect(x: -500, y: 120, width: 320, height: 380),
            isPinned: false,
            settings: TrayAgentSettings(showWhileDragging: true, preferredLanguage: "en")
        )

        let lookup: (TrayFileIdentity) -> TrayLocator.Lookup? = { candidate in
            if candidate == offlineIdentity { return nil }
            return TrayLocator.lookUp(candidate)
        }

        let shelf = TrayAgentShelf()
        shelf.load(incoming, lookup: lookup)
        #expect(shelf.entries.count == 2)
        #expect(shelf.entries[0].availability == .available)
        #expect(shelf.entries[1].availability == .offline("Backup"))
        #expect(shelf.entries[1].hostBookmark == opaqueHostBookmark)

        let exported = shelf.exportSnapshot(lookup: lookup)
        #expect(exported.rows.count == 2)
        #expect(exported.rows[0].id == localID && exported.rows[0].availability == .available && exported.rows[0].transferBookmark != nil)
        #expect(exported.rows[1].id == offlineID)
        #expect(exported.rows[1].name == "Archive.zip")
        #expect(exported.rows[1].availability == .offline("Backup"))
        #expect(exported.rows[1].transferBookmark == nil)
        #expect(exported.rows[1].identity == offlineIdentity)
        #expect(exported.rows[1].hostBookmark == opaqueHostBookmark)
        #expect(exported.rows[1].selected)
        #expect(exported.anchorID == offlineID)
        #expect(exported.placement == incoming.placement)

        // Restore into TrayController, refresh availability, and re-export: opaque hostBookmark must survive untouched.
        let tray = TrayController(settings: store, monitorsSystemEvents: false)
        tray.restoreFromAgent(exported, replaceExisting: true)
        await tray.refreshAvailability()
        #expect(tray.items.map(\.id) == [localID, offlineID])
        #expect(tray.items[0].availability == .available)
        #expect(tray.items[1].availability == .offline("Backup"))
        #expect(tray.items[1].identity == offlineIdentity)
        #expect(tray.selection == [offlineID])
        #expect(tray.anchor == offlineID)

        let reExported = tray.exportSnapshotForAgent()
        #expect(reExported.rows.count == 2)
        #expect(reExported.rows[0].availability == .available && reExported.rows[0].transferBookmark != nil)
        #expect(reExported.rows[1].availability == .offline("Backup"))
        #expect(reExported.rows[1].transferBookmark == nil)
        #expect(reExported.rows[1].identity == offlineIdentity)
        #expect(reExported.rows[1].hostBookmark == opaqueHostBookmark)
    }

    @Test func trashedAndUnreadableRowsArePreservedAcrossAgentAndHostRestore() async throws {
        let root = try tempFolder()
        let locked = root.appending(path: "Locked.txt")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        let trash = root.appending(path: ".Trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)

        let keep = root.appending(path: "Keep.txt")
        let trashed = root.appending(path: "Draft.txt")
        try write("healthy", to: keep)
        try write("discarded", to: trashed)
        try write("secret", to: locked)

        let shelf = TrayAgentShelf()
        shelf.acceptDrops([keep, trashed, locked])
        let keepID = shelf.entries[0].id
        let trashedID = shelf.entries[1].id
        let lockedID = shelf.entries[2].id
        let trashedIdentity = try #require(shelf.entries[1].identity)
        let lockedIdentity = try #require(shelf.entries[2].identity)

        // Move one to Trash and lock permissions on another.
        try FileManager.default.moveItem(at: trashed, to: trash.appending(path: "Draft.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let enforcedNoAccess = access(locked.path, R_OK) != 0

        let snapshot = shelf.exportSnapshot()
        #expect(snapshot.rows.count == 3)
        #expect(snapshot.rows[0].id == keepID && snapshot.rows[0].availability == .available && snapshot.rows[0].transferBookmark != nil)
        #expect(snapshot.rows[1].id == trashedID && snapshot.rows[1].availability == .inTrash && snapshot.rows[1].transferBookmark == nil)
        #expect(snapshot.rows[1].identity == trashedIdentity)
        #expect(snapshot.rows[2].id == lockedID && snapshot.rows[2].identity == lockedIdentity)
        if enforcedNoAccess {
            #expect(snapshot.rows[2].availability == .noAccess)
            #expect(snapshot.rows[2].transferBookmark == nil)
        }

        let tray = TrayController(settings: store, monitorsSystemEvents: false)
        tray.restoreFromAgent(snapshot, replaceExisting: true)
        await tray.refreshAvailability()
        #expect(tray.items.map(\.id) == [keepID, trashedID, lockedID])
        #expect(tray.items[0].availability == .available)
        #expect(tray.items[1].availability == .inTrash)
        #expect(tray.items[1].identity == trashedIdentity)
        #expect(tray.items[2].identity == lockedIdentity)
        if enforcedNoAccess {
            #expect(tray.items[2].availability == .noAccess)
            #expect(tray.targetURLs.map(\.lastPathComponent) == ["Keep.txt"])
        }
    }

    /// Regression for #16 Gate 1: `TrayAgentShelf.load(_:)` must release previous entries (and their
    /// security scopes via `deinit`) BEFORE resolving transfer bookmarks for the replacement snapshot.
    @Test func shelfLoadReleasesPreviousEntriesBeforeMappingNewSnapshot() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appending(path: "First.txt")
        try write("first", to: fileA)
        let identityA = try #require(TrayFileIdentity(of: fileA))

        let shelf = TrayAgentShelf()
        shelf.acceptDrops([fileA])
        weak var previousEntry: TrayAgentShelf.Entry?
        do {
            previousEntry = shelf.entries.first
        }
        #expect(previousEntry != nil)

        // Load a replacement snapshot whose row invokes `lookup`: by that point `previousEntry` must already be deallocated.
        let replacementID = UUID()
        let replacementSnapshot = TrayHandoffSnapshot(rows: [
            TrayHandoffRow(
                id: replacementID,
                name: "First.txt",
                size: 5,
                isFolder: false,
                path: fileA.path,
                identity: identityA,
                availability: .available,
                transferBookmark: nil,
                hostBookmark: nil,
                selected: false
            )
        ])

        var previousWasReleasedBeforeMapping = false
        shelf.load(replacementSnapshot) { candidate in
            previousWasReleasedBeforeMapping = (previousEntry == nil)
            return TrayLocator.lookUp(candidate)
        }

        #expect(previousWasReleasedBeforeMapping, "Old entries must be deallocated before resolving fresh rows")
        #expect(shelf.entries.map(\.id) == [replacementID])
        #expect(shelf.entries[0].availability == .available)
    }

    // MARK: - 4. File identity across renames, replacements, and mid-wake drops

    @Test func shelfFollowsRenamedFileAndIgnoresUnrelatedReplacementAtOldPath() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let original = root.appending(path: "Original.txt")
        let renamed = root.appending(path: "Renamed.txt")
        let originalText = "28 bytes of original content"
        try write(originalText, to: original)

        let shelf = TrayAgentShelf()
        shelf.acceptDrops([original])
        let rowID = try #require(shelf.entries.first?.id)
        let originalIdentity = try #require(shelf.entries.first?.identity)

        // Rename A -> B, then write a brand-new unrelated file at A's old path.
        try FileManager.default.moveItem(at: original, to: renamed)
        try write("impostor", to: original)

        let snapshot = shelf.exportSnapshot()
        #expect(snapshot.rows.count == 1)
        let row = snapshot.rows[0]
        #expect(row.id == rowID)
        #expect(row.name == "Renamed.txt")
        #expect(row.size == Int64(originalText.utf8.count))
        #expect(row.availability == .available)
        #expect(row.identity?.isSame(as: originalIdentity) == true)

        let bookmark = try #require(row.transferBookmark)
        let resolved = try #require(TrayHandoffChannel.resolveTransferBookmark(bookmark, expectedIdentity: originalIdentity))
        defer { resolved.scopedURL?.stopAccessingSecurityScopedResource() }
        #expect(resolved.url.lastPathComponent == "Renamed.txt")
        #expect(try String(contentsOf: resolved.url, encoding: .utf8) == originalText)
    }

    @Test func resolveTransferBookmarkRejectsMismatchedIdentityAndCorruptData() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appending(path: "Alpha.txt")
        let fileB = root.appending(path: "Beta.txt")
        try write("alpha", to: fileA)
        try write("beta", to: fileB)

        let identityA = try #require(TrayFileIdentity(of: fileA))
        let identityB = try #require(TrayFileIdentity(of: fileB))
        #expect(!identityA.isSame(as: identityB))

        let bookmarkA = try #require(TrayHandoffChannel.makeTransferBookmark(for: fileA))

        // Explicit mismatch against another file's identity must be rejected.
        #expect(TrayHandoffChannel.resolveTransferBookmark(bookmarkA, expectedIdentity: identityB) == nil)

        // Valid match and nil expectedIdentity succeed.
        let valid = try #require(TrayHandoffChannel.resolveTransferBookmark(bookmarkA, expectedIdentity: identityA))
        valid.scopedURL?.stopAccessingSecurityScopedResource()
        #expect(valid.identity?.isSame(as: identityA) == true)

        let unrestricted = try #require(TrayHandoffChannel.resolveTransferBookmark(bookmarkA, expectedIdentity: nil))
        unrestricted.scopedURL?.stopAccessingSecurityScopedResource()
        #expect(unrestricted.identity?.isSame(as: identityA) == true)

        // Delete A and place a brand-new file at A's old path: bookmark must NOT accept the replacement.
        try FileManager.default.removeItem(at: fileA)
        try write("replacement", to: fileA)
        let replacementIdentity = try #require(TrayFileIdentity(of: fileA))
        #expect(!replacementIdentity.isSame(as: identityA))
        #expect(TrayHandoffChannel.resolveTransferBookmark(bookmarkA, expectedIdentity: identityA) == nil)

        // Corrupt bookmark data returns nil cleanly.
        #expect(TrayHandoffChannel.resolveTransferBookmark(Data("corrupt".utf8), expectedIdentity: identityA) == nil)
    }

    @Test func duplicateAndRelinkedDropsUpdateInPlaceAndExportMidWakeDrops() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        let fileA = root.appending(path: "A.txt")
        let fileB = root.appending(path: "B.txt")
        let fileC = root.appending(path: "C.txt")
        let folderD = root.appending(path: "FolderD", directoryHint: .isDirectory)
        try write("aaa", to: fileA)
        try write("bbb", to: fileB)
        try write("ccc", to: fileC)
        try FileManager.default.createDirectory(at: folderD, withIntermediateDirectories: false)

        let shelf = TrayAgentShelf()

        // Non-file URLs are ignored without bumping dropRevision.
        let nonFiles = shelf.acceptDrops([URL(string: "https://example.com")!])
        #expect(nonFiles.isEmpty)
        #expect(shelf.dropRevision == 0)

        // Initial drop deduplicates repeated paths within one drop.
        let dupA = URL(filePath: root.path + "/./A.txt")
        let firstTouched = shelf.acceptDrops([fileA, fileB, dupA, fileA])
        #expect(firstTouched.count == 2)
        #expect(shelf.entries.count == 2)
        #expect(shelf.dropRevision == 1)

        let idA = shelf.entries[0].id
        let idB = shelf.entries[1].id

        // Stage a wake snapshot at revision 1 and restore it into Stow's TrayController.
        let stagedRevision = shelf.dropRevision
        let initialSnapshot = shelf.exportSnapshot()
        let tray = TrayController(settings: store, monitorsSystemEvents: false)
        tray.restoreFromAgent(initialSnapshot, replaceExisting: true)
        #expect(shelf.exportDrops(after: stagedRevision).isEmpty)

        // Simulate mid-wake drops arriving on the agent before ACK completes:
        // 1. Rename fileA and re-drop it -> relinks existing row idA without duplicating it.
        let fileARenamed = root.appending(path: "A-renamed.txt")
        try FileManager.default.moveItem(at: fileA, to: fileARenamed)
        let relinked = shelf.acceptDrops([fileARenamed])
        #expect(relinked.count == 1)
        #expect(shelf.entries.count == 2, "Re-dropping a renamed file must relink, not duplicate")
        #expect(shelf.entries[0].id == idA)
        #expect(shelf.entries[0].name == "A-renamed.txt")

        // 2. Drop a new file and folder while wake is still in flight.
        let added = shelf.acceptDrops([fileC, folderD])
        #expect(added.count == 2)
        #expect(shelf.entries.count == 4)
        let idC = shelf.entries[2].id
        let idD = shelf.entries[3].id

        // exportDrops(after: stagedRevision) captures both the relinked row and new drops, not untouched idB.
        let midWakeDrops = shelf.exportDrops(after: stagedRevision)
        #expect(midWakeDrops.map(\.id) == [idA, idC, idD])
        #expect(!midWakeDrops.contains(where: { $0.id == idB }))
        #expect(midWakeDrops[0].name == "A-renamed.txt" && midWakeDrops[0].transferBookmark != nil)
        #expect(midWakeDrops[1].name == "C.txt" && midWakeDrops[1].transferBookmark != nil)
        #expect(midWakeDrops[2].name == "FolderD" && midWakeDrops[2].isFolder && midWakeDrops[2].size == 0)
        #expect(shelf.exportDrops(after: shelf.dropRevision).isEmpty)

        // Appending those mid-wake drops into TrayController relinks idA in place and appends idC + idD.
        tray.appendDropsFromAgent(midWakeDrops)
        #expect(tray.items.map(\.id) == [idA, idB, idC, idD])
        #expect(tray.items[0].name == "A-renamed.txt")
        #expect(tray.items[2].name == "C.txt")
        #expect(tray.items[3].name == "FolderD" && tray.items[3].isFolder)

        // Re-dropping an unavailable row restores availability in place without duplicating it.
        let snapshotWithMissing = TrayHandoffSnapshot(rows: [
            TrayHandoffRow(
                id: idB,
                name: "B.txt",
                size: 3,
                isFolder: false,
                path: fileB.path,
                identity: TrayFileIdentity(of: fileB),
                availability: .missing,
                transferBookmark: nil,
                hostBookmark: nil,
                selected: false
            )
        ])
        let recoveryShelf = TrayAgentShelf()
        recoveryShelf.load(snapshotWithMissing)
        #expect(recoveryShelf.entries[0].availability == .missing)
        recoveryShelf.acceptDrops([fileB])
        #expect(recoveryShelf.entries.count == 1)
        #expect(recoveryShelf.entries[0].id == idB)
        #expect(recoveryShelf.entries[0].availability == .available)
    }

    // MARK: - 5. Host suspend eligibility matrix, fallback switch, round-trip & adoption races

    @Test func backgroundAgentFallbackSettingDefaultsOnAndSurvivesPreferenceResets() throws {
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        #expect(SettingsKeys.trayBackgroundAgent == "tray.backgroundAgent")
        #expect(!SettingsKeys.resettable.contains(where: { $0.key == SettingsKeys.trayBackgroundAgent }),
                "Opt-out switch must stay out of SettingsKeys.resettable")
        #expect(SettingsKeys.usesBackgroundTrayAgent(in: store), "Enabled by default when unset")

        store.set(false, forKey: SettingsKeys.trayBackgroundAgent)
        #expect(!SettingsKeys.usesBackgroundTrayAgent(in: store))

        SettingsKeys.reset(.pane(.tray), in: store)
        #expect(!SettingsKeys.usesBackgroundTrayAgent(in: store), "Resetting Tray pane must preserve explicit opt-out")

        SettingsKeys.reset(.all, in: store)
        #expect(!SettingsKeys.usesBackgroundTrayAgent(in: store), "Resetting all preferences must preserve explicit opt-out")

        store.set(true, forKey: SettingsKeys.trayBackgroundAgent)
        #expect(SettingsKeys.usesBackgroundTrayAgent(in: store))
    }

    @Test func coordinatorCanSuspendMatrixRejectsEveryBlockingCondition() throws {
        func decide(
            trayEligible: Bool = true,
            hasLifetimeWork: Bool = false,
            isBusy: Bool = false,
            hasArchiveDraft: Bool = false,
            hasRetainedSessionState: Bool = false,
            hasActiveUpdateWork: Bool = false,
            isRestartRequested: Bool = false,
            isHidden: Bool = false,
            hasModalOrSheet: Bool = false,
            agentEnabled: Bool = true,
            agentBundleExists: Bool = true
        ) -> Bool {
            TrayAgentCoordinator.canSuspend(
                trayEligible: trayEligible,
                hasLifetimeWork: hasLifetimeWork,
                isBusy: isBusy,
                hasArchiveDraft: hasArchiveDraft,
                hasRetainedSessionState: hasRetainedSessionState,
                hasActiveUpdateWork: hasActiveUpdateWork,
                isRestartRequested: isRestartRequested,
                isHidden: isHidden,
                hasModalOrSheet: hasModalOrSheet,
                agentEnabled: agentEnabled,
                agentBundleExists: agentBundleExists
            )
        }

        // Clean idle state allows suspension.
        #expect(decide())

        // Every single gate independently vetoes suspension.
        #expect(!decide(trayEligible: false), "Ineligible Tray state")
        #expect(!decide(hasLifetimeWork: true), "Lifetime work / failed background work")
        #expect(!decide(isBusy: true), "Busy operation")
        #expect(!decide(hasArchiveDraft: true), "Unsaved archive creation draft")
        #expect(!decide(hasRetainedSessionState: true), "Open work window or retained archive session")
        #expect(!decide(hasActiveUpdateWork: true), "Active or postponed Sparkle update")
        #expect(!decide(isRestartRequested: true), "Pending language restart")
        #expect(!decide(isHidden: true), "Application hidden with Cmd-H")
        #expect(!decide(hasModalOrSheet: true), "Modal window or visible sheet")
        #expect(!decide(agentEnabled: false), "tray.backgroundAgent opt-out")
        #expect(!decide(agentBundleExists: false), "Embedded StowTrayAgent.app missing")

        // Live coordinator always refuses suspension inside XCTestCase so tests never terminate the host.
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }
        store.set(true, forKey: SettingsKeys.trayEnabled)
        store.set(true, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        let app = AppState(traySettings: store)
        app.tray.applySettings()
        defer { app.tray.setEnabled(false) }
        #expect(app.tray.canSuspendToAgent)
        #expect(!TrayAgentCoordinator().canSuspend(app: app), "Test host must never auto-suspend")
    }

    /// Install and Relaunch and the language restart hand the Tray to the helper as Stow quits,
    /// whatever is on screen, when the helper can hold its rows (#437).
    @Test func relaunchHandsOffTheTrayWheneverTheHelperCanHoldIt() throws {
        func decide(
            isRelaunching: Bool = true,
            hasRows: Bool = true,
            rowsCanMove: Bool = true,
            hasMenuBarIcon: Bool = true,
            agentEnabled: Bool = true,
            agentBundleExists: Bool = true
        ) -> Bool {
            TrayAgentCoordinator.handsOffBeforeRelaunch(
                isRelaunching: isRelaunching,
                hasRows: hasRows,
                rowsCanMove: rowsCanMove,
                hasMenuBarIcon: hasMenuBarIcon,
                agentEnabled: agentEnabled,
                agentBundleExists: agentBundleExists
            )
        }

        #expect(decide())
        #expect(!decide(isRelaunching: false), "An ordinary Quit still empties the Tray")
        #expect(!decide(hasRows: false), "Nothing to keep")
        #expect(!decide(rowsCanMove: false), "Temporary group, sample row or a save into the Tray")
        #expect(!decide(hasMenuBarIcon: false), "The helper lives in the menu bar")
        #expect(!decide(agentEnabled: false), "tray.backgroundAgent opt-out")
        #expect(!decide(agentBundleExists: false), "Embedded StowTrayAgent.app missing")

        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }
        let file = root.appending(path: "Doc.txt")
        let folder = root.appending(path: "Docs", directoryHint: .isDirectory)
        try write("hello", to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        let tray = makeEnabledTray(in: store)
        defer { tray.setEnabled(false) }
        tray.add([file])
        #expect(tray.rowsCanMoveToAgent)

        // What holds back an idle handoff doesn't hold back a relaunch.
        tray.show()
        tray.collectingName = "My Folder"
        #expect(!tray.canSuspendToAgent && tray.rowsCanMoveToAgent, "A shown Tray closes anyway")
        tray.collectingName = nil
        tray.hide()

        // Rows the helper can't carry.
        tray.items.append(TrayItem(url: folder, isTemporaryGroup: true))
        #expect(!tray.rowsCanMoveToAgent && !tray.canSuspendToAgent, "Owned temporary group (#179)")
        tray.items.removeLast()
        tray.items.append(TrayItem(name: "Sample.pdf", size: 100, url: nil))
        #expect(!tray.rowsCanMoveToAgent && !tray.canSuspendToAgent, "Sample row without a file")
        tray.items.removeLast()
        #expect(tray.rowsCanMoveToAgent && tray.canSuspendToAgent)

        // The test host never hands off, so tests never leave a helper running.
        let app = AppState(traySettings: store)
        app.tray.applySettings()
        defer { app.tray.setEnabled(false) }
        app.tray.add([file])
        #expect(!TrayAgentCoordinator().handsOffBeforeRelaunch(app: app))
    }

    @Test func trayControllerSuspendEligibilityTracksEveryBlockerAndMutationCount() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        let file = root.appending(path: "Doc.txt")
        let folder = root.appending(path: "Docs", directoryHint: .isDirectory)
        try write("hello", to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try write("inside", to: folder.appending(path: "Child.txt"))

        let tray = makeEnabledTray(in: store)
        defer { tray.setEnabled(false) }

        #expect(tray.isEnabled && tray.hasMenuBarIcon)
        #expect(tray.canSuspendToAgent, "Clean idle Tray with menu-bar icon is eligible")

        // 1. Tray disabled.
        tray.setEnabled(false)
        #expect(!tray.canSuspendToAgent)
        tray.setEnabled(true)
        #expect(tray.canSuspendToAgent)

        // 2. Menu-bar icon hidden or deferred.
        store.set(false, forKey: SettingsKeys.trayMenuBarIcon)
        tray.applySettings()
        #expect(!tray.hasMenuBarIcon && !tray.canSuspendToAgent)
        store.set(true, forKey: SettingsKeys.trayMenuBarIcon)
        tray.applySettings()
        #expect(tray.hasMenuBarIcon && tray.canSuspendToAgent)

        tray.setStatusItemDeferred(true)
        #expect(!tray.hasMenuBarIcon && !tray.canSuspendToAgent)
        tray.setStatusItemDeferred(false)
        #expect(tray.hasMenuBarIcon && tray.canSuspendToAgent)

        // 3. Tray shown, and pinned while shown (resists outside dismissal).
        let mutationsBeforeShow = tray.mutationCount
        tray.show()
        #expect(tray.mutationCount > mutationsBeforeShow)
        #expect(!tray.canSuspendToAgent)
        tray.isPinned = true
        tray.dismissForOutsideInteraction()
        #expect(tray.isShown && !tray.canSuspendToAgent, "Pinned open Tray stays shown and cannot suspend")
        tray.hide()
        tray.isPinned = false
        #expect(tray.canSuspendToAgent)

        // 4. Related interaction token (menu, picker, share).
        let token = tray.beginRelatedInteraction()
        #expect(!tray.canSuspendToAgent)
        tray.endRelatedInteraction(token)
        #expect(tray.canSuspendToAgent)

        // 5. File drag and drop targeting.
        tray.beginFileDrag()
        #expect(!tray.canSuspendToAgent)
        tray.endFileDrag(overTray: false)
        #expect(tray.canSuspendToAgent)

        tray.isDropTargeted = true
        #expect(!tray.canSuspendToAgent)
        tray.isDropTargeted = false
        #expect(tray.canSuspendToAgent)

        // 6. Collecting into a folder prompt active.
        let mutationsBeforeCollect = tray.mutationCount
        tray.collectingName = "My Folder"
        #expect(tray.mutationCount > mutationsBeforeCollect)
        #expect(!tray.canSuspendToAgent)
        tray.collectingName = nil
        #expect(tray.canSuspendToAgent)

        // 7. Browsed folder path non-empty.
        tray.add([folder, file])
        #expect(tray.canSuspendToAgent)
        tray.open(tray.items[0])
        #expect(!tray.path.isEmpty && !tray.canSuspendToAgent)
        tray.goBack()
        #expect(tray.path.isEmpty && tray.canSuspendToAgent)

        // 8. Undo / Redo history doesn't hold Stow back; handing off drops it.
        tray.remove(tray.items[1])
        #expect(tray.undoManager.canUndo && tray.canSuspendToAgent)
        tray.undoManager.undo()
        #expect(tray.undoManager.canRedo && tray.canSuspendToAgent)
        tray.suspendStatusItemForAgent()
        // The icon stays until Stow exits, so macOS keeps the place the user gave it.
        #expect(!tray.undoManager.canUndo && !tray.undoManager.canRedo && tray.hasMenuBarIcon)
        tray.setStatusItemDeferred(false)
        #expect(tray.hasMenuBarIcon && tray.canSuspendToAgent)

        // 9. App-owned temporary group row.
        tray.items.append(TrayItem(url: folder, isTemporaryGroup: true))
        #expect(!tray.canSuspendToAgent)
        tray.items.removeLast()
        #expect(tray.canSuspendToAgent)

        // 10. Sample / nil-URL row.
        tray.items.append(TrayItem(name: "Sample.pdf", size: 100, url: nil))
        #expect(!tray.canSuspendToAgent)
        tray.items.removeLast()
        #expect(tray.canSuspendToAgent)

        // 11. Failure banner present.
        tray.failure = Failure(EngineError(.failed, "fixture"), .pack, name: "Tray.zip")
        #expect(!tray.canSuspendToAgent)
        tray.failure = nil
        #expect(tray.canSuspendToAgent)

        // 12. Unavailable-file notice present.
        let ephemeral = root.appending(path: "Ephemeral.txt")
        try write("bye", to: ephemeral)
        tray.add([ephemeral])
        try FileManager.default.removeItem(at: ephemeral)
        let missingRow = try #require(tray.items.last)
        tray.open(missingRow)
        #expect(tray.notice != nil && !tray.canSuspendToAgent)
        tray.dismissNotice()
        #expect(tray.notice == nil && tray.canSuspendToAgent)
    }

    @Test func hostWorkStateSignalsFeedSuspendGate() throws {
        // 1. Sparkle update work via UpdateInstallGate.
        let gate = AppUpdater.shared.installGate
        let previousIsBusy = gate.isBusy
        let previousPoll = gate.pollInterval
        defer {
            gate.isBusy = { false }
            gate.resumeIfIdle()
            gate.isBusy = previousIsBusy
            gate.pollInterval = previousPoll
        }
        gate.pollInterval = .seconds(60)
        gate.isBusy = { true }
        var resumedInstall = false
        #expect(!AppUpdater.shared.hasActiveUpdateWork)
        #expect(gate.postpone { resumedInstall = true })
        #expect(AppUpdater.shared.hasActiveUpdateWork)
        gate.isBusy = { false }
        #expect(gate.resumeIfIdle())
        #expect(resumedInstall)
        #expect(!AppUpdater.shared.hasActiveUpdateWork)

        // 2. Archive draft, busy work, and failed background work on AppState.
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }
        let app = AppState(traySettings: store)
        #expect(app.archiveDraft == nil && !app.isBusy && !app.hasLifetimeWork)

        app.archiveDraft = ArchiveDraft()
        #expect(app.archiveDraft != nil)
        app.archiveDraft = nil

        app.openArchive(named: "Working.zip")
        let model = try #require(app.browser)
        model.previewActivity(.init(step: .extract, itemCount: 1, phase: .running(0.5)))
        #expect(app.isBusy && app.hasLifetimeWork)

        // Close window while running, then transition to failed: no longer busy, but still lifetime work!
        app.mainWindowDidClose(.browser)
        let failure = Failure(EngineError(.failed, "fixture failure"), .extract, name: "Working.zip")
        model.previewActivity(.init(step: .extract, itemCount: 1, phase: .failed(failure)))
        app.releaseFinishedWork()
        #expect(!app.isBusy && app.hasLifetimeWork)
    }

    @Test func hostToAgentToHostRoundTripPreservesOrderUUIDsSelectionAnchorPlacementPinAndHostBookmark() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store1, suite1) = try defaultsSuite()
        let (store2, suite2) = try defaultsSuite()
        defer {
            store1.removePersistentDomain(forName: suite1)
            store2.removePersistentDomain(forName: suite2)
        }

        let file1 = root.appending(path: "First.txt")
        let file2 = root.appending(path: "Second.txt")
        try write("one", to: file1)
        try write("two", to: file2)

        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let offlineIdentity = TrayFileIdentity(
            inode: 55_555,
            volumeUUID: UUID().uuidString,
            mountPoint: "/Volumes/External-\(UUID().uuidString)",
            fileSystem: [8, 9],
            volumeName: "External"
        )
        let opaqueHostBookmark = Data("opaque-host-bookmark-for-external-drive".utf8)
        let secondaryPlacement = CGRect(x: -1120, y: 140, width: 320, height: 420)

        // Seed tray1 with 2 valid files + 1 offline row carrying an opaque hostBookmark.
        let seedSnapshot = TrayHandoffSnapshot(
            rows: [
                TrayHandoffRow(
                    id: id1,
                    name: "First.txt",
                    size: 3,
                    isFolder: false,
                    path: file1.path,
                    identity: TrayFileIdentity(of: file1),
                    availability: .available,
                    transferBookmark: TrayHandoffChannel.makeTransferBookmark(for: file1),
                    hostBookmark: nil,
                    selected: false
                ),
                TrayHandoffRow(
                    id: id2,
                    name: "Second.txt",
                    size: 3,
                    isFolder: false,
                    path: file2.path,
                    identity: TrayFileIdentity(of: file2),
                    availability: .available,
                    transferBookmark: TrayHandoffChannel.makeTransferBookmark(for: file2),
                    hostBookmark: nil,
                    selected: false
                ),
                TrayHandoffRow(
                    id: id3,
                    name: "Movie.mkv",
                    size: 9_000_000,
                    isFolder: false,
                    path: offlineIdentity.mountPoint + "/Movie.mkv",
                    identity: offlineIdentity,
                    availability: .offline("External"),
                    transferBookmark: nil,
                    hostBookmark: opaqueHostBookmark,
                    selected: false
                )
            ]
        )

        let tray1 = TrayController(settings: store1, monitorsSystemEvents: false)
        tray1.restoreFromAgent(seedSnapshot, replaceExisting: true)
        tray1.click(tray1.items[0], command: false, shift: false)
        tray1.click(tray1.items[2], command: true, shift: false)
        tray1.placedFrame = secondaryPlacement
        tray1.isPinned = true

        // 1. Host -> Agent snapshot.
        let toAgent = tray1.exportSnapshotForAgent()
        #expect(toAgent.rows.map(\.id) == [id1, id2, id3])
        #expect(toAgent.rows.map(\.selected) == [true, false, true])
        #expect(toAgent.anchorID == id3)
        #expect(toAgent.placement == secondaryPlacement)
        #expect(toAgent.isPinned)
        #expect(toAgent.rows[0].transferBookmark != nil)
        #expect(toAgent.rows[1].transferBookmark != nil)
        #expect(toAgent.rows[2].transferBookmark == nil)
        #expect(toAgent.rows[2].hostBookmark == opaqueHostBookmark)

        // 2. Agent load -> export.
        let shelf = TrayAgentShelf()
        shelf.load(toAgent)
        let fromAgent = shelf.exportSnapshot()
        #expect(fromAgent.rows.map(\.id) == [id1, id2, id3])
        #expect(fromAgent.anchorID == id3)
        #expect(fromAgent.placement == secondaryPlacement)
        #expect(fromAgent.isPinned)
        #expect(fromAgent.rows[2].hostBookmark == opaqueHostBookmark)

        // 3. Agent -> Fresh Host restore.
        let tray2 = TrayController(settings: store2, monitorsSystemEvents: false)
        tray2.restoreFromAgent(fromAgent, replaceExisting: true)
        #expect(tray2.items.map(\.id) == [id1, id2, id3])
        #expect(tray2.items.map(\.name) == ["First.txt", "Second.txt", "Movie.mkv"])
        #expect(tray2.selection == [id1, id3])
        #expect(tray2.anchor == id3)
        #expect(tray2.placedFrame == secondaryPlacement)
        #expect(tray2.isPinned)
        #expect(tray2.items[0].availability == .available)
        #expect(tray2.items[1].availability == .available)
        #expect(tray2.items[2].availability == .offline("External"))

        // 4. Re-exporting from tray2 confirms the offline row's opaque hostBookmark survived intact.
        let roundTripped = tray2.exportSnapshotForAgent()
        #expect(roundTripped.rows[2].hostBookmark == opaqueHostBookmark)
    }

    @Test func anchoredFrameSupportsSecondaryDisplayNegativeCoordinatesAndEdgeClamping() {
        let visible = CGRect(x: -1440, y: -100, width: 1440, height: 875)
        let size = CGSize(width: 320, height: 400)

        // Centered under an icon on the left-hand negative-X secondary display.
        let centeredIcon = CGRect(x: -720, y: 775, width: 28, height: 24)
        let centered = TrayController.anchoredFrame(under: centeredIcon, on: visible, size: size)
        #expect(centered.origin.x == centeredIcon.midX - size.width / 2)
        #expect(centered.origin.y == visible.maxY - size.height - 8)
        #expect(centered.size == size)

        // Clamped to left margin on negative display.
        let farLeftIcon = CGRect(x: -1435, y: 775, width: 28, height: 24)
        let leftClamped = TrayController.anchoredFrame(under: farLeftIcon, on: visible, size: size)
        #expect(leftClamped.minX == visible.minX + 8)

        // Clamped to right margin on negative display.
        let farRightIcon = CGRect(x: -12, y: 775, width: 28, height: 24)
        let rightClamped = TrayController.anchoredFrame(under: farRightIcon, on: visible, size: size)
        #expect(rightClamped.maxX == visible.maxX - 8)
    }

    @Test func coordinatorIncomingURLHandlingEnforcesTrustSingleUseAndWritesAcks() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        let mailbox = TrayFileHandoffMailbox(root: root)
        let coordinator = TrayAgentCoordinator()

        let file1 = root.appending(path: "Dropped.txt")
        let file2 = root.appending(path: "Extra.txt")
        try write("one", to: file1)
        try write("two", to: file2)

        store.set(true, forKey: SettingsKeys.trayEnabled)
        store.set(true, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        let app = AppState(traySettings: store)
        app.tray.applySettings()
        defer { app.tray.setEnabled(false) }

        let trustedSender = TrayHandoffChannel.SenderInfo(
            pid: getpid(),
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: TrayAgentIdentity.embeddedAgentURL(in: Bundle.main.bundleURL),
            teamIdentifier: TrayHandoffChannel.currentTeamIdentifier()
        )
        let untrustedSender = TrayHandoffChannel.SenderInfo(
            pid: getpid(),
            bundleIdentifier: "com.evil.Impostor",
            bundleURL: root.appending(path: "Evil.app", directoryHint: .isDirectory),
            teamIdentifier: nil
        )

        // 1. Ordinary file URLs and FinderSync stow://handoff/ URLs pass through as .notAgentPacket.
        let finderURL = Handoff.url(for: HandoffToken.random())
        #expect(coordinator.handleIncomingURLs([file1], in: app, sender: untrustedSender, mailbox: mailbox) == .notAgentPacket)
        #expect(coordinator.handleIncomingURLs([finderURL], in: app, sender: untrustedSender, mailbox: mailbox) == .notAgentPacket)

        // 2. Build a real snapshot from TrayAgentShelf.
        let shelf = TrayAgentShelf()
        shelf.acceptDrops([file1])
        let snapshot = shelf.exportSnapshot()
        let droppedID = try #require(snapshot.rows.first?.id)

        // 3. Untrusted stow://tray/ URL is rejected without consuming the legitimate packet or writing an ACK.
        let adoptPacket = TrayHandoffPacket(kind: .adoptTransfer(nonce: UUID(), snapshot: snapshot))
        let adoptToken = try TrayHandoffChannel.postPacket(adoptPacket, in: mailbox)
        defer { mailbox.removeAll(for: adoptToken) }
        let adoptURL = TrayHandoffChannel.url(for: adoptToken, target: .host)

        #expect(coordinator.handleIncomingURLs([adoptURL], in: app, sender: untrustedSender, mailbox: mailbox) == .rejected)
        #expect(app.tray.items.isEmpty)
        #expect(TrayHandoffChannel.readAck(for: adoptToken, from: mailbox) == nil)
        #expect(FileManager.default.fileExists(atPath: mailbox.packetURL(for: adoptToken).path),
                "Untrusted sender must be rejected before consuming a real mailbox packet")

        // 4. Multi-URL batch mixing stow://tray/ and a normal file is rejected.
        #expect(coordinator.handleIncomingURLs([adoptURL, file1], in: app, sender: trustedSender, mailbox: mailbox) == .rejected)

        // 5. Trusted .adoptTransfer restores silently (does not show Tray), releases deferred icon, and writes ACK.
        app.tray.setStatusItemDeferred(true)
        #expect(!app.tray.hasMenuBarIcon)
        #expect(coordinator.handleIncomingURLs([adoptURL], in: app, sender: trustedSender, mailbox: mailbox) == .silentHandoff)
        #expect(app.tray.items.map(\.id) == [droppedID])
        #expect(!app.tray.isShown)
        #expect(app.tray.hasMenuBarIcon, "Status item must be installed before acknowledging adoption")
        // The ACK waits until Stow's menu-bar icon is drawn, so the agent never leaves the menu bar without one.
        let adoptTokenAck = await TrayHandoffChannel.waitForAck(id: adoptPacket.id, token: adoptToken, in: mailbox, timeout: .seconds(3))
        #expect(adoptTokenAck?.id == adoptPacket.id)

        // Replaying the same URL a second time fails because the token was already taken.
        #expect(coordinator.handleIncomingURLs([adoptURL], in: app, sender: trustedSender, mailbox: mailbox) == .rejected)

        // 6. Trusted .appendDrops merges mid-wake drops silently and writes ACK.
        let revBeforeExtra = shelf.dropRevision
        shelf.acceptDrops([file2])
        let extraRows = shelf.exportDrops(after: revBeforeExtra)
        let appendPacket = TrayHandoffPacket(kind: .appendDrops(rows: extraRows))
        let appendToken = try TrayHandoffChannel.postPacket(appendPacket, in: mailbox)
        defer { mailbox.removeAll(for: appendToken) }
        let appendURL = TrayHandoffChannel.url(for: appendToken, target: .host)
        #expect(coordinator.handleIncomingURLs([appendURL], in: app, sender: trustedSender, mailbox: mailbox) == .silentHandoff)
        #expect(app.tray.items.map(\.name) == ["Dropped.txt", "Extra.txt"])
        #expect(TrayHandoffChannel.readAck(for: appendToken, from: mailbox)?.id == appendPacket.id)

        // 7. Trusted .wake restores shelf, installs deferred status item immediately, writes ACK, and presents destination.
        var presentedWelcome = false
        app.showMainWindow = { presentedWelcome = true }
        app.tray.setStatusItemDeferred(true)
        let wakePacket = TrayHandoffPacket(kind: .wake(destination: .welcome, statusFrame: nil, snapshot: snapshot))
        let wakeToken = try TrayHandoffChannel.postPacket(wakePacket, in: mailbox)
        defer { mailbox.removeAll(for: wakeToken) }
        let wakeURL = TrayHandoffChannel.url(for: wakeToken, target: .host)
        #expect(coordinator.handleIncomingURLs([wakeURL], in: app, sender: trustedSender, mailbox: mailbox) == .wake)
        #expect(app.tray.items.map(\.id) == [droppedID])
        #expect(app.tray.hasMenuBarIcon, "Status item must be installed before acknowledging wake")
        // The ACK waits until Stow's menu-bar icon is drawn, so the agent never leaves the menu bar without one.
        let wakeTokenAck = await TrayHandoffChannel.waitForAck(id: wakePacket.id, token: wakeToken, in: mailbox, timeout: .seconds(3))
        #expect(wakeTokenAck?.id == wakePacket.id)

        let deadline = ContinuousClock.now + .seconds(1)
        while !presentedWelcome && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(presentedWelcome)
    }

    /// Regression for #16 Gate 1: `.wake` must cancel both a queued and an in-flight startup adoption
    /// task immediately so adoption never re-defers Stow's status item or stalls for 3 seconds.
    @Test func wakeCancelsQueuedAndInFlightStartupAdoptionWithoutRemovingStatusItem() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }

        let mailbox = TrayFileHandoffMailbox(root: root)
        store.set(true, forKey: SettingsKeys.trayEnabled)
        store.set(true, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        let app = AppState(traySettings: store)
        app.tray.applySettings()
        defer { app.tray.setEnabled(false) }

        let trustedSender = TrayHandoffChannel.SenderInfo(
            pid: getpid(),
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: TrayAgentIdentity.embeddedAgentURL(in: Bundle.main.bundleURL),
            teamIdentifier: TrayHandoffChannel.currentTeamIdentifier()
        )

        // Case A: `.wake` arrives while startup `adoptTask` is queued (before `performAdoption` starts).
        let coordinatorA = TrayAgentCoordinator()
        var presentedA = false
        app.showMainWindow = { presentedA = true }
        app.tray.setStatusItemDeferred(true)
        #expect(!app.tray.hasMenuBarIcon)

        var queuedSendCount = 0
        let queuedTask = coordinatorA.startAdoption(app: app, deferStatusItem: true) { _ in
            queuedSendCount += 1
            return true
        }
        let wakePacketA = TrayHandoffPacket(kind: .wake(destination: .welcome, statusFrame: nil, snapshot: TrayHandoffSnapshot()))
        let wakeTokenA = try TrayHandoffChannel.postPacket(wakePacketA, in: mailbox)
        defer { mailbox.removeAll(for: wakeTokenA) }
        let wakeURLA = TrayHandoffChannel.url(for: wakeTokenA, target: .host)

        #expect(coordinatorA.handleIncomingURLs([wakeURLA], in: app, sender: trustedSender, mailbox: mailbox) == .wake)
        #expect(coordinatorA.didReceiveWake)
        #expect(!coordinatorA.isAdopting)
        #expect(app.tray.hasMenuBarIcon)

        await queuedTask?.value
        #expect(queuedSendCount == 0, "Queued adoption must be cancelled before running")
        #expect(app.tray.hasMenuBarIcon, "Cancelled startup adoption must never re-defer Stow's status item")
        // The ACK waits until Stow's menu-bar icon is drawn, so the agent never leaves the menu bar without one.
        let wakeTokenAAck = await TrayHandoffChannel.waitForAck(id: wakePacketA.id, token: wakeTokenA, in: mailbox, timeout: .seconds(3))
        #expect(wakeTokenAAck?.id == wakePacketA.id)

        // Case B: `.wake` arrives while startup adoption is suspended awaiting `.adoptTransfer`.
        let coordinatorB = TrayAgentCoordinator()
        var presentedB = false
        app.showMainWindow = { presentedB = true }
        var sentInFlight = false
        let inFlightTask = coordinatorB.startAdoption(app: app, deferStatusItem: true) { _ in
            sentInFlight = true
            return true
        }

        // Wait until performAdoption has sent the request and parked on adoptContinuation.
        let waitDeadline = ContinuousClock.now + .seconds(1)
        while (!sentInFlight || !coordinatorB.isAdopting) && ContinuousClock.now < waitDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(sentInFlight && coordinatorB.isAdopting)
        #expect(!app.tray.hasMenuBarIcon)

        let wakePacketB = TrayHandoffPacket(kind: .wake(destination: .welcome, statusFrame: nil, snapshot: TrayHandoffSnapshot()))
        let wakeTokenB = try TrayHandoffChannel.postPacket(wakePacketB, in: mailbox)
        defer { mailbox.removeAll(for: wakeTokenB) }
        let wakeURLB = TrayHandoffChannel.url(for: wakeTokenB, target: .host)

        let cancelStarted = ContinuousClock.now
        #expect(coordinatorB.handleIncomingURLs([wakeURLB], in: app, sender: trustedSender, mailbox: mailbox) == .wake)
        await inFlightTask?.value
        let cancelElapsed = ContinuousClock.now - cancelStarted

        #expect(cancelElapsed < .seconds(1), ".wake must resume adoption waiter immediately instead of hitting the 3s timeout")
        #expect(!coordinatorB.isAdopting)
        #expect(app.tray.hasMenuBarIcon)
        // The ACK waits until Stow's menu-bar icon is drawn, so the agent never leaves the menu bar without one.
        let wakeTokenBAck = await TrayHandoffChannel.waitForAck(id: wakePacketB.id, token: wakeTokenB, in: mailbox, timeout: .seconds(3))
        #expect(wakeTokenBAck?.id == wakePacketB.id)

        // Drain the scheduled presentation turns cleanly.
        let presentDeadline = ContinuousClock.now + .seconds(1)
        while (!presentedA || !presentedB) && ContinuousClock.now < presentDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(presentedA && presentedB)
    }
}
