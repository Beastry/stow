import AppKit
import Darwin
import Foundation
import Testing
@testable import Stow

/// Taking the Tray back from a menu-bar helper that Stow 0.1.16–0.1.19 left running (#393, #440):
/// the packet format and transports it speaks, sender verification, and how Stow takes its rows.
@MainActor
@Suite("Legacy Tray helper", .serialized)
struct LegacyTrayAgentTests {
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
        #expect(LegacyTrayAgent.isAgentPacketURL(hostURL))

        #expect(TrayHandoffChannel.isTrayHandoffURL(agentURL, target: .agent))
        #expect(!TrayHandoffChannel.isTrayHandoffURL(agentURL, target: .host))
        #expect(TrayHandoffChannel.token(in: agentURL, target: .agent) == token1)
        #expect(TrayHandoffChannel.token(in: agentURL, target: .host) == nil)
        #expect(!LegacyTrayAgent.isAgentPacketURL(agentURL))

        // FinderSync's stow://handoff/<token> must remain completely untouched by Tray routing.
        let finderURL = Handoff.url(for: HandoffToken.random())
        #expect(!TrayHandoffChannel.isTrayHandoffURL(finderURL, target: .host))
        #expect(!TrayHandoffChannel.isTrayHandoffURL(finderURL, target: .agent))
        #expect(TrayHandoffChannel.token(in: finderURL, target: .host) == nil)
        #expect(!LegacyTrayAgent.isAgentPacketURL(finderURL))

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
        let received = await TrayHandoffChannel.waitForAck(id: packet.id, token: token, in: mailbox, timeout: .seconds(20))
        let elapsed = ContinuousClock.now - started
        await writer.value

        #expect(received == expectedAck)
        // Far from the timeout, with room for a slow machine: CI once took 2.8 seconds.
        #expect(elapsed < .seconds(10), "waitForAck should wake promptly on file mailbox write")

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

    // MARK: - 3. Bookmarks and placement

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

    // MARK: - 4. What Stow does with an old helper

    private func enabledApp(in store: UserDefaults) -> AppState {
        store.set(true, forKey: SettingsKeys.trayEnabled)
        store.set(true, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        let app = AppState(traySettings: store)
        app.tray.applySettings()
        return app
    }

    /// An old helper running from inside this Stow.app, as it did before the update.
    private var trustedHelper: TrayHandoffChannel.SenderInfo {
        TrayHandoffChannel.SenderInfo(
            pid: getpid(),
            bundleIdentifier: TrayAgentIdentity.bundleIdentifier,
            bundleURL: TrayAgentIdentity.embeddedAgentURL(in: Bundle.main.bundleURL),
            teamIdentifier: TrayHandoffChannel.currentTeamIdentifier()
        )
    }

    /// A file on an old helper's shelf, as the helper sends it.
    private func helperRow(_ url: URL, selected: Bool = false) throws -> TrayHandoffRow {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return TrayHandoffRow(
            id: UUID(),
            name: url.lastPathComponent,
            size: Int64(size),
            isFolder: false,
            path: url.path,
            identity: TrayFileIdentity(of: url),
            availability: .available,
            transferBookmark: TrayHandoffChannel.makeTransferBookmark(for: url),
            hostBookmark: nil,
            selected: selected
        )
    }

    private func post(_ kind: TrayHandoffPacket.Kind, in mailbox: TrayFileHandoffMailbox) throws
        -> (packet: TrayHandoffPacket, token: TrayHandoffToken, url: URL) {
        let packet = TrayHandoffPacket(kind: kind)
        let token = try TrayHandoffChannel.postPacket(packet, in: mailbox)
        return (packet, token, TrayHandoffChannel.url(for: token, target: .host))
    }

    @Test func packetsFromAnOldHelperAreVerifiedTakenOnceAndAcknowledged() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }
        let mailbox = TrayFileHandoffMailbox(root: root)
        let agent = LegacyTrayAgent()

        let mine = root.appending(path: "Mine.txt")
        let dropped = root.appending(path: "Dropped.txt")
        let extra = root.appending(path: "Extra.txt")
        for file in [mine, dropped, extra] { try write(file.lastPathComponent, to: file) }

        let app = enabledApp(in: store)
        defer { app.tray.setEnabled(false) }
        var presentedWelcome = false
        app.showMainWindow = { presentedWelcome = true }
        let untrusted = TrayHandoffChannel.SenderInfo(
            pid: getpid(),
            bundleIdentifier: "com.evil.Impostor",
            bundleURL: root.appending(path: "Evil.app", directoryHint: .isDirectory),
            teamIdentifier: nil
        )

        // 1. Files and Finder's stow://handoff/ URLs aren't the helper's.
        let finderURL = Handoff.url(for: HandoffToken.random())
        #expect(agent.handleIncomingURLs([mine], in: app, sender: untrusted, mailbox: mailbox) == .notAgentPacket)
        #expect(agent.handleIncomingURLs([finderURL], in: app, sender: untrusted, mailbox: mailbox) == .notAgentPacket)

        // Stow has been running with a row of its own.
        app.tray.add([mine])
        let droppedRow = try helperRow(dropped)
        let wake = try post(.wake(destination: .welcome, statusFrame: nil,
                                  snapshot: TrayHandoffSnapshot(rows: [droppedRow])), in: mailbox)
        defer { mailbox.removeAll(for: wake.token) }

        // 2. Another sender is turned away before the packet is taken, and gets no ACK.
        #expect(agent.handleIncomingURLs([wake.url], in: app, sender: untrusted, mailbox: mailbox) == .rejected)
        #expect(FileManager.default.fileExists(atPath: mailbox.packetURL(for: wake.token).path))
        #expect(TrayHandoffChannel.readAck(for: wake.token, from: mailbox) == nil)
        #expect(!agent.didReceiveWake)

        // 3. So is a batch mixing it with a file.
        #expect(agent.handleIncomingURLs([wake.url, mine], in: app, sender: trustedHelper, mailbox: mailbox) == .rejected)

        // 4. Stow no longer asks the helper for anything, so it takes no answers or orders from it.
        for kind: TrayHandoffPacket.Kind in [
            .adoptTransfer(nonce: UUID(), snapshot: TrayHandoffSnapshot(rows: [try helperRow(extra)])),
            .suspend(TrayHandoffSnapshot(rows: [try helperRow(extra)])),
            .adoptRequest(nonce: UUID()),
            .quit
        ] {
            let other = try post(kind, in: mailbox)
            defer { mailbox.removeAll(for: other.token) }
            #expect(agent.handleIncomingURLs([other.url], in: app, sender: trustedHelper, mailbox: mailbox) == .rejected)
            #expect(TrayHandoffChannel.readAck(for: other.token, from: mailbox) == nil)
        }
        #expect(app.tray.items.map(\.name) == ["Mine.txt"])

        // 5. A click on the helper's icon: its rows join Stow's, Stow's icon comes back before the
        // ACK, and what was asked for comes out.
        app.tray.setStatusItemDeferred(true)
        #expect(!app.tray.hasMenuBarIcon)
        #expect(agent.handleIncomingURLs([wake.url], in: app, sender: trustedHelper, mailbox: mailbox) == .wake)
        #expect(agent.didReceiveWake)
        #expect(app.tray.items.map(\.name) == ["Mine.txt", "Dropped.txt"])
        #expect(app.tray.items[1].id == droppedRow.id)
        #expect(app.tray.hasMenuBarIcon)
        let wakeAck = await TrayHandoffChannel.waitForAck(id: wake.packet.id, token: wake.token, in: mailbox, timeout: .seconds(8))
        #expect(wakeAck?.id == wake.packet.id)
        let deadline = ContinuousClock.now + .seconds(1)
        while !presentedWelcome && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(presentedWelcome)

        // The same URL again finds nothing to take.
        #expect(agent.handleIncomingURLs([wake.url], in: app, sender: trustedHelper, mailbox: mailbox) == .rejected)

        // 6. Files dropped on the helper while it handed over follow, without showing anything.
        let append = try post(.appendDrops(rows: [try helperRow(extra), droppedRow]), in: mailbox)
        defer { mailbox.removeAll(for: append.token) }
        #expect(agent.handleIncomingURLs([append.url], in: app, sender: trustedHelper, mailbox: mailbox) == .silentHandoff)
        #expect(app.tray.items.map(\.name) == ["Mine.txt", "Dropped.txt", "Extra.txt"])
        #expect(TrayHandoffChannel.readAck(for: append.token, from: mailbox)?.id == append.packet.id)
    }

    /// While an old helper shows the Tray's icon, Stow's own stays away, so there's only one.
    @Test func stowsIconWaitsWhileAnOldHelperRunsAndReturnsWhenItHandsOver() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suiteName) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suiteName) }
        let mailbox = TrayFileHandoffMailbox(root: root)
        let app = enabledApp(in: store)
        defer { app.tray.setEnabled(false) }
        app.showMainWindow = {}

        // The test host never looks for a real helper.
        #expect(!LegacyTrayAgent.shared.shouldDeferStatusItemAtLaunch())

        let agent = LegacyTrayAgent()
        #expect(app.tray.hasMenuBarIcon)
        agent.holdStatusItem(while: [], tray: app.tray)
        #expect(app.tray.hasMenuBarIcon && !agent.isHoldingStatusItem, "No helper: nothing to wait for")

        // This process stands in for a helper that keeps running.
        agent.holdStatusItem(while: [NSRunningApplication.current], tray: app.tray)
        #expect(!app.tray.hasMenuBarIcon && agent.isHoldingStatusItem)
        app.tray.setEnabled(false)
        app.tray.setEnabled(true)
        #expect(!app.tray.hasMenuBarIcon, "Turning the Tray off and on doesn't add a second icon")

        let wake = try post(.wake(destination: .welcome, statusFrame: nil, snapshot: TrayHandoffSnapshot()), in: mailbox)
        defer { mailbox.removeAll(for: wake.token) }
        #expect(agent.handleIncomingURLs([wake.url], in: app, sender: trustedHelper, mailbox: mailbox) == .wake)
        #expect(app.tray.hasMenuBarIcon && !agent.isHoldingStatusItem)
        let ack = await TrayHandoffChannel.waitForAck(id: wake.packet.id, token: wake.token, in: mailbox, timeout: .seconds(8))
        #expect(ack?.id == wake.packet.id)

        // Once a helper has handed over, it's on its way out: the icon doesn't wait again.
        agent.holdStatusItem(while: [NSRunningApplication.current], tray: app.tray)
        #expect(app.tray.hasMenuBarIcon && !agent.isHoldingStatusItem)
    }
}
