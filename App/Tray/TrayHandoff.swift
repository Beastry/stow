import AppKit
import Darwin
import Foundation
import Security

/// Pure timing constants shared between Stow's Tray controller and the lightweight menu-bar agent.
nonisolated enum TrayTiming {
    /// How long files are held over the menu-bar icon before the Tray comes out: the system's
    /// spring-loading delay (System Settings › Accessibility › Pointer Control, as Finder uses for
    /// folders), 0.5 s when it isn't set, kept to a range that can't feel stuck or jumpy.
    static func springDelay(system: Double?) -> Duration {
        let seconds = min(max(system ?? 0.5, 0.2), 1.5)
        return .milliseconds(Int((seconds * 1000).rounded()))
    }

    /// How long the menu-bar icon shows a full tray after files are dropped on it.
    static let dropConfirmation: Duration = .seconds(1)
}

/// Whether a Tray menu-bar icon has reached the screen (#393). Stow and the agent hand the icon
/// over by acknowledging a packet, and the sender removes its own icon as soon as the ACK arrives.
/// Each side therefore acknowledges only once its new icon is drawn: acknowledging as soon as the
/// item existed left the menu bar without a Tray icon for a moment, and the icons beside it shifted
/// over and back (for several hundred milliseconds on a cold wake, while Stow was still launching).
@MainActor
enum TrayStatusItemDisplay {
    /// The window reports itself visible a little before the menu bar draws the icon. Without this
    /// pause the icon still went missing for about a frame; with 150 ms both icons showed briefly.
    static let settle = Duration.milliseconds(100)

    /// True while `item` exists but isn't on screen yet.
    static func isPending(_ item: NSStatusItem?) -> Bool {
        guard let item else { return false }
        guard let window = item.button?.window else { return true }
        return window.frame.width <= 0 || !window.occlusionState.contains(.visible)
    }

    /// Returns once the icon `item()` gives is on screen, or after `limit` (the menu bar can be
    /// hidden, in full screen or when it hides itself), then waits `settle`.
    static func waitUntilOnScreen(_ item: () -> NSStatusItem?, within limit: Duration = .seconds(1)) async {
        let deadline = ContinuousClock.now + limit
        while isPending(item()), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: settle)
    }
}

/// Bundle identities, URL schemes, and App Group shared by `Stow.app` and `StowTrayAgent.app` (#393).
nonisolated enum TrayAgentIdentity {
    static let hostBundleIdentifier = "app.stow.Stow"
    static let bundleIdentifier = "app.stow.Stow.TrayAgent"
    static let helperRelativePath = "Contents/Helpers/StowTrayAgent.app"
    /// The Team-ID-prefixed App Group (`Handoff/AppGroup.swift`, #32).
    static let appGroupIdentifier = AppGroup.identifier
    /// `StowTrayAgent` -> `Stow.app`: `stow://tray/<32-hex-token>` (leaves `stow://handoff/...` untouched).
    static let hostURLScheme = "stow"
    /// `Stow.app` -> `StowTrayAgent`: `stow-tray-agent://tray/<32-hex-token>` (distinct so macOS never
    /// routes Finder's `stow://handoff/...` URLs to the agent).
    static let agentURLScheme = "stow-tray-agent"
    static let handoffURLHost = "tray"

    static func embeddedAgentURL(in hostBundleURL: URL) -> URL {
        hostBundleURL.appending(path: helperRelativePath, directoryHint: .isDirectory)
    }

    /// From `Stow.app/Contents/Helpers/StowTrayAgent.app` back up to `Stow.app`.
    static func enclosingHostURL(from agentBundleURL: URL) -> URL {
        agentBundleURL
            .deletingLastPathComponent() // Helpers
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // Stow.app
    }
}

/// 128 random bits as 32 lowercase hex digits identifying one Tray handoff exchange.
nonisolated struct TrayHandoffToken: Hashable, Codable, Sendable, CustomStringConvertible {
    let value: String

    init?(_ value: String) {
        guard value.count == 32, value.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        self.value = value
    }

    static func random() -> TrayHandoffToken {
        var generator = SystemRandomNumberGenerator()
        let hex = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
        return TrayHandoffToken(hex.joined())!
    }

    var description: String { value }
}

/// Settings mirrored from Stow into the lightweight menu-bar agent during idle handoff.
nonisolated struct TrayAgentSettings: Codable, Equatable, Sendable {
    var showWhileDragging: Bool
    /// Stow's explicit language override ("en" or "zh-Hans"), or nil to follow the system.
    var preferredLanguage: String?

    init(showWhileDragging: Bool = true, preferredLanguage: String? = nil) {
        self.showWhileDragging = showWhileDragging
        self.preferredLanguage = preferredLanguage
    }
}

/// One Tray row transferred between Stow and the menu-bar agent (#393).
///
/// Valid rows carry a fresh implicit `transferBookmark` so the receiving sandbox can read them.
/// Unavailable rows (deleted, trashed, offline volume, or no access) omit `transferBookmark` and
/// keep their identity, metadata, and opaque `hostBookmark` so they never block valid sibling rows.
nonisolated struct TrayHandoffRow: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var size: Int64
    var isFolder: Bool
    var path: String
    var identity: TrayFileIdentity?
    var availability: TrayAvailability
    /// Cross-sandbox implicit bookmark (`bookmarkData(options: [])`), nil when currently unusable.
    var transferBookmark: Data?
    /// App-scoped security bookmark created by `Stow.app` (`.withSecurityScope`), carried opaquely
    /// by the agent so `Stow.app` can recover access after a removable volume reconnects.
    var hostBookmark: Data?
    var selected: Bool

    var url: URL {
        URL(filePath: path, directoryHint: isFolder ? .isDirectory : .notDirectory)
    }
}

/// Complete representable Tray shelf passed across an idle/wake handoff.
nonisolated struct TrayHandoffSnapshot: Codable, Equatable, Sendable {
    var rows: [TrayHandoffRow]
    var anchorID: UUID?
    var placement: CGRect?
    var isPinned: Bool
    var settings: TrayAgentSettings

    init(rows: [TrayHandoffRow] = [], anchorID: UUID? = nil, placement: CGRect? = nil,
         isPinned: Bool = false, settings: TrayAgentSettings = .init()) {
        self.rows = rows
        self.anchorID = anchorID
        self.placement = placement
        self.isPinned = isPinned
        self.settings = settings
    }
}

/// What surface the user asked Stow to present when waking from the menu-bar agent.
nonisolated enum TrayWakeDestination: String, Codable, Equatable, Sendable {
    case tray
    case trayFromDrag
    case welcome
    case createArchive
    case settingsTray

    /// Only full windows bring Stow to the foreground. Tray is a non-activating floating panel, and
    /// spring-loading during a drag must never activate Stow or interrupt the source app's drag.
    var activatesHost: Bool {
        switch self {
        case .tray, .trayFromDrag: false
        case .welcome, .createArchive, .settingsTray: true
        }
    }
}

/// Handoff message exchanged across the two sandboxes via URL + Mailbox (#393).
nonisolated struct TrayHandoffPacket: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum Kind: Codable, Equatable, Sendable {
        /// `Stow.app` going idle -> `StowTrayAgent.app`.
        case suspend(TrayHandoffSnapshot)
        /// `StowTrayAgent.app` waking `Stow.app` for a click, menu command, or spring-loaded drag.
        case wake(destination: TrayWakeDestination, statusFrame: CGRect?, snapshot: TrayHandoffSnapshot)
        /// `Stow.app` launched externally (Dock, Finder, Services, Sparkle) -> asks running agent to hand over and exit.
        case adoptRequest(nonce: UUID)
        /// `StowTrayAgent.app` answering `adoptRequest` silently without disturbing the active window or Finder.
        case adoptTransfer(nonce: UUID, snapshot: TrayHandoffSnapshot)
        /// Extra files dropped onto `StowTrayAgent.app` after a wake/adopt transfer was written but before ACK.
        case appendDrops(rows: [TrayHandoffRow])
        /// `Stow.app` explicit Quit while an agent process is still alive.
        case quit

        /// Packets without files or bookmarks. Only these also travel on the pasteboard, for
        /// Tray helpers from Stow 0.1.16 or earlier, which read nothing else (#434).
        var carriesNoFiles: Bool {
            switch self {
            case .adoptRequest, .quit: true
            case .suspend, .wake, .adoptTransfer, .appendDrops: false
            }
        }
    }

    var version: Int = Self.currentVersion
    var id: UUID
    var created: Date
    var kind: Kind

    init(id: UUID = UUID(), created: Date = .now, kind: Kind) {
        self.version = Self.currentVersion
        self.id = id
        self.created = created
        self.kind = kind
    }
}

/// Confirmation written by the receiver once it has loaded state and installed its status item.
nonisolated struct TrayHandoffAck: Codable, Equatable, Sendable {
    var id: UUID
    var pid: Int32
    var accepted: Bool
    var uptimeNanoseconds: UInt64

    init(id: UUID, pid: Int32 = getpid(), accepted: Bool = true,
         uptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        self.id = id
        self.pid = pid
        self.accepted = accepted
        self.uptimeNanoseconds = uptimeNanoseconds
    }
}

// MARK: - Mailbox transports

/// Transport backend carrying one Tray handoff packet and its corresponding ACK under a random token.
nonisolated protocol TrayHandoffMailbox: Sendable {
    /// Directory to watch via kqueue for faster ACK wakeup when file-backed, or nil for pasteboard polling.
    var watchDirectory: URL? { get }
    func postPacket(_ data: Data, for token: TrayHandoffToken) throws
    func takePacket(for token: TrayHandoffToken) -> Data?
    func postAck(_ data: Data, for token: TrayHandoffToken) throws
    func readAck(for token: TrayHandoffToken) -> Data?
    func removeAll(for token: TrayHandoffToken)
}

/// App Group file-backed mailbox (`<root>/tray-handoff/<token>.pkt` / `<token>.ack`, `0600`).
/// Used in Developer ID signed builds; tests pass a temporary directory.
nonisolated struct TrayFileHandoffMailbox: TrayHandoffMailbox {
    let root: URL

    var directory: URL {
        root.appending(path: "tray-handoff", directoryHint: .isDirectory)
    }

    var watchDirectory: URL? { directory }

    func packetURL(for token: TrayHandoffToken) -> URL {
        directory.appending(path: "\(token.value).pkt")
    }

    func ackURL(for token: TrayHandoffToken) -> URL {
        directory.appending(path: "\(token.value).ack")
    }

    private func tempAckURL(for token: TrayHandoffToken) -> URL {
        directory.appending(path: "\(token.value).ack.tmp")
    }

    func postPacket(_ data: Data, for token: TrayHandoffToken) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Self.writeExclusivePrivate(data, to: packetURL(for: token))
    }

    func takePacket(for token: TrayHandoffToken) -> Data? {
        let url = packetURL(for: token)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return data
    }

    func postAck(_ data: Data, for token: TrayHandoffToken) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let tmp = tempAckURL(for: token)
        let final = ackURL(for: token)
        try? FileManager.default.removeItem(at: tmp)
        try Self.writeExclusivePrivate(data, to: tmp)
        let renamed = tmp.withUnsafeFileSystemRepresentation { src in
            final.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { errno = EINVAL; return Int32(-1) }
                return rename(src, dst)
            }
        }
        if renamed != 0 {
            let err = errno
            try? FileManager.default.removeItem(at: tmp)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    func readAck(for token: TrayHandoffToken) -> Data? {
        try? Data(contentsOf: ackURL(for: token))
    }

    func removeAll(for token: TrayHandoffToken) {
        let fm = FileManager.default
        try? fm.removeItem(at: packetURL(for: token))
        try? fm.removeItem(at: ackURL(for: token))
        try? fm.removeItem(at: tempAckURL(for: token))
    }

    /// Removes abandoned packet/ACK files older than `age` while preserving fresh and unrelated files.
    func sweepStaleFiles(olderThan age: TimeInterval = TrayHandoffChannel.staleAge,
                         now: Date = .now,
                         fileManager: FileManager = .default) {
        let items = (try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [])) ?? []
        let extensions: Set<String> = ["pkt", "ack", "tmp"]
        for url in items where extensions.contains(url.pathExtension) {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) >= age {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private static func writeExclusivePrivate(_ data: Data, to url: URL) throws {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        try data.withUnsafeBytes { bytes in
            var remaining = bytes.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, bytes.baseAddress!.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
        _ = fsync(fd)
    }
}

/// Private named pasteboard mailbox (`app.stow.tray.pkt.<token>` / `app.stow.tray.ack.<token>`).
/// Works between sandboxed processes in ad-hoc/CI builds where macOS restricts App Group containers
/// to Team-ID-signed binaries; `releaseGlobally()` makes each pasteboard single-use.
nonisolated struct TrayPasteboardHandoffMailbox: TrayHandoffMailbox {
    static let packetType = NSPasteboard.PasteboardType("app.stow.tray-handoff-packet")
    static let ackType = NSPasteboard.PasteboardType("app.stow.tray-handoff-ack")

    var watchDirectory: URL? { nil }

    static func packetPasteboardName(for token: TrayHandoffToken) -> NSPasteboard.Name {
        NSPasteboard.Name("app.stow.tray.pkt.\(token.value)")
    }

    static func ackPasteboardName(for token: TrayHandoffToken) -> NSPasteboard.Name {
        NSPasteboard.Name("app.stow.tray.ack.\(token.value)")
    }

    func postPacket(_ data: Data, for token: TrayHandoffToken) throws {
        let pasteboard = NSPasteboard(name: Self.packetPasteboardName(for: token))
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: Self.packetType) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func takePacket(for token: TrayHandoffToken) -> Data? {
        let pasteboard = NSPasteboard(name: Self.packetPasteboardName(for: token))
        defer { pasteboard.releaseGlobally() }
        return pasteboard.data(forType: Self.packetType)
    }

    func postAck(_ data: Data, for token: TrayHandoffToken) throws {
        let pasteboard = NSPasteboard(name: Self.ackPasteboardName(for: token))
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: Self.ackType) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func readAck(for token: TrayHandoffToken) -> Data? {
        let pasteboard = NSPasteboard(name: Self.ackPasteboardName(for: token))
        return pasteboard.data(forType: Self.ackType)
    }

    func removeAll(for token: TrayHandoffToken) {
        NSPasteboard(name: Self.packetPasteboardName(for: token)).releaseGlobally()
        NSPasteboard(name: Self.ackPasteboardName(for: token)).releaseGlobally()
    }
}

/// Prefers the App Group file mailbox when accessible, automatically falling back to the private
/// pasteboard mailbox (matching `Handoff/Handoff.swift`). Reads check both and return the exact
/// backend so ACKs travel on the matching transport.
nonisolated struct TrayGroupHandoffMailbox: TrayHandoffMailbox {
    let file: TrayFileHandoffMailbox
    let fallback: any TrayHandoffMailbox

    var watchDirectory: URL? { file.watchDirectory }

    func postPacket(_ data: Data, for token: TrayHandoffToken) throws {
        do {
            try file.postPacket(data, for: token)
        } catch {
            try fallback.postPacket(data, for: token)
        }
    }

    /// Posts one packet to the file and to the pasteboard (`TrayHandoffChannel.postControlPacket`).
    /// A current receiver takes the file and empties the pasteboard copy; a helper from 0.1.16 or
    /// earlier takes the pasteboard copy, and the sender's `removeAll(for:)` clears the file.
    func postPacketOnBothTransports(_ data: Data, for token: TrayHandoffToken) throws {
        let postedFile = (try? file.postPacket(data, for: token)) != nil
        do {
            try fallback.postPacket(data, for: token)
        } catch {
            if !postedFile { throw error }
        }
    }

    func takePacket(for token: TrayHandoffToken) -> Data? {
        let fromFile = file.takePacket(for: token)
        let fromFallback = fallback.takePacket(for: token)
        return fromFile ?? fromFallback
    }

    /// Takes the packet and identifies which backend delivered it so the ACK writes back to the
    /// matching transport (while emptying the other backend so tokens cannot replay).
    func takePacketWithBackend(for token: TrayHandoffToken) -> (data: Data, replyMailbox: any TrayHandoffMailbox)? {
        let fromFile = file.takePacket(for: token)
        let fromFallback = fallback.takePacket(for: token)
        if let fromFile { return (fromFile, file) }
        if let fromFallback { return (fromFallback, fallback) }
        return nil
    }

    func postAck(_ data: Data, for token: TrayHandoffToken) throws {
        do {
            try file.postAck(data, for: token)
        } catch {
            try fallback.postAck(data, for: token)
        }
    }

    func readAck(for token: TrayHandoffToken) -> Data? {
        file.readAck(for: token) ?? fallback.readAck(for: token)
    }

    func removeAll(for token: TrayHandoffToken) {
        file.removeAll(for: token)
        fallback.removeAll(for: token)
    }
}

// MARK: - Handoff channel

/// URL + Mailbox Launch Services handoff channel between `Stow.app` and `StowTrayAgent.app`.
///
/// Opening a custom URL (`stow://tray/<token>` / `stow-tray-agent://tray/<token>`) instead of a
/// sandbox-container document avoids macOS `CoreServicesUIAgent` quarantine/XProtect alerts while
/// preserving `GURL` Apple Event sender PID verification and cross-sandbox implicit bookmarks.
nonisolated enum TrayHandoffChannel {
    /// Reject stale handoff packets older than 5 minutes (e.g. left after an unexpected crash).
    static let staleAge: TimeInterval = 300

    enum URLTarget: Equatable, Sendable {
        case host
        case agent

        var scheme: String {
            switch self {
            case .host: TrayAgentIdentity.hostURLScheme
            case .agent: TrayAgentIdentity.agentURLScheme
            }
        }
    }

    struct ReceivedPacket: Sendable {
        var packet: TrayHandoffPacket
        var token: TrayHandoffToken
        var replyMailbox: any TrayHandoffMailbox
    }

    /// The shared App Group container in builds signed by Stow's team (`AppGroup.containerURL`).
    static var appGroupContainerURL: URL? { AppGroup.containerURL }

    static func defaultMailbox() -> any TrayHandoffMailbox {
        if let root = appGroupContainerURL {
            return TrayGroupHandoffMailbox(file: TrayFileHandoffMailbox(root: root),
                                           fallback: TrayPasteboardHandoffMailbox())
        }
        return TrayPasteboardHandoffMailbox()
    }

    static func url(for token: TrayHandoffToken, target: URLTarget) -> URL {
        URL(string: "\(target.scheme)://\(TrayAgentIdentity.handoffURLHost)/\(token.value)")!
    }

    /// Strict: `<scheme>://tray/<32 lowercase hex>` — no query, fragment, user, password, or port.
    static func token(in url: URL, target: URLTarget) -> TrayHandoffToken? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == target.scheme,
              components.host?.lowercased() == TrayAgentIdentity.handoffURLHost,
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil, components.port == nil
        else { return nil }
        let path = components.path
        guard path.hasPrefix("/") else { return nil }
        return TrayHandoffToken(String(path.dropFirst()))
    }

    /// True for any URL addressing `<scheme>://tray/...` (leaves `stow://handoff/...` untouched).
    static func isTrayHandoffURL(_ url: URL, target: URLTarget) -> Bool {
        url.scheme?.lowercased() == target.scheme
            && url.host?.lowercased() == TrayAgentIdentity.handoffURLHost
    }

    static func sweepStaleFiles(olderThan age: TimeInterval = staleAge, now: Date = .now) {
        if let root = appGroupContainerURL {
            TrayFileHandoffMailbox(root: root).sweepStaleFiles(olderThan: age, now: now)
        }
    }

    /// Encodes and posts `packet` into `mailbox` under `token`, returning `token`.
    @discardableResult
    static func postPacket(_ packet: TrayHandoffPacket,
                           for token: TrayHandoffToken = .random(),
                           in mailbox: any TrayHandoffMailbox = defaultMailbox()) throws -> TrayHandoffToken {
        let data = try JSONEncoder().encode(packet)
        try mailbox.postPacket(data, for: token)
        return token
    }

    /// Posts a packet that carries no files (`adoptRequest`, `quit`). With the App Group mailbox it
    /// goes on the pasteboard too: a Tray helper from Stow 0.1.16 or earlier reads only the
    /// pasteboard, and an automatic update can install while that helper is still running (#434).
    /// Packets with files stay in the container.
    @discardableResult
    static func postControlPacket(_ packet: TrayHandoffPacket,
                                  for token: TrayHandoffToken = .random(),
                                  in mailbox: any TrayHandoffMailbox = defaultMailbox()) throws -> TrayHandoffToken {
        guard packet.kind.carriesNoFiles, let group = mailbox as? TrayGroupHandoffMailbox else {
            return try postPacket(packet, for: token, in: mailbox)
        }
        try group.postPacketOnBothTransports(try JSONEncoder().encode(packet), for: token)
        return token
    }

    /// Consumes and decodes a single-use packet for `token`, checking version and freshness.
    static func takePacket(for token: TrayHandoffToken,
                           from mailbox: any TrayHandoffMailbox = defaultMailbox(),
                           now: Date = .now) -> ReceivedPacket? {
        let raw: Data
        let replyMailbox: any TrayHandoffMailbox
        if let group = mailbox as? TrayGroupHandoffMailbox {
            guard let taken = group.takePacketWithBackend(for: token) else { return nil }
            raw = taken.data
            replyMailbox = taken.replyMailbox
        } else {
            guard let data = mailbox.takePacket(for: token) else { return nil }
            raw = data
            replyMailbox = mailbox
        }
        guard let packet = try? JSONDecoder().decode(TrayHandoffPacket.self, from: raw),
              packet.version == TrayHandoffPacket.currentVersion else {
            return nil
        }
        let age = now.timeIntervalSince(packet.created)
        guard age <= staleAge, age >= -30 else { return nil }
        return ReceivedPacket(packet: packet, token: token, replyMailbox: replyMailbox)
    }

    /// Writes `ack` for `token` into `mailbox`.
    static func writeAck(_ ack: TrayHandoffAck,
                         for token: TrayHandoffToken,
                         to mailbox: any TrayHandoffMailbox = defaultMailbox()) throws {
        let data = try JSONEncoder().encode(ack)
        try mailbox.postAck(data, for: token)
    }

    /// Reads and decodes a `TrayHandoffAck` for `token` from `mailbox`, if present.
    static func readAck(for token: TrayHandoffToken,
                        from mailbox: any TrayHandoffMailbox = defaultMailbox()) -> TrayHandoffAck? {
        guard let data = mailbox.readAck(for: token) else { return nil }
        return try? JSONDecoder().decode(TrayHandoffAck.self, from: data)
    }

    /// Waits for a matching `TrayHandoffAck` in `mailbox` using kqueue directory watch (when
    /// file-backed) plus a short fallback poll (supporting both App Group and pasteboard).
    static func waitForAck(id: UUID,
                           token: TrayHandoffToken,
                           in mailbox: any TrayHandoffMailbox = defaultMailbox(),
                           timeout: Duration = .seconds(5)) async -> TrayHandoffAck? {
        if let ack = readAck(for: token, from: mailbox), ack.id == id { return ack }
        let deadline = ContinuousClock.now + timeout
        let fd: Int32 = mailbox.watchDirectory?.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_EVTONLY | O_CLOEXEC)
        } ?? -1
        let stream = AsyncStream<Void> { continuation in
            let source: DispatchSourceFileSystemObject?
            if fd >= 0 {
                let watched = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd, eventMask: [.write, .extend, .attrib], queue: .global(qos: .userInteractive))
                watched.setEventHandler { continuation.yield(()) }
                watched.setCancelHandler { close(fd) }
                watched.resume()
                source = watched
            } else {
                source = nil
            }
            let poller = Task {
                while !Task.isCancelled && ContinuousClock.now < deadline {
                    continuation.yield(())
                    try? await Task.sleep(for: .milliseconds(15))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                poller.cancel()
                source?.cancel()
            }
        }
        for await _ in stream {
            if let ack = readAck(for: token, from: mailbox), ack.id == id {
                return ack
            }
            if ContinuousClock.now >= deadline { break }
        }
        if let ack = readAck(for: token, from: mailbox), ack.id == id { return ack }
        return nil
    }

    // MARK: - Cross-sandbox bookmarks

    /// Creates an implicit bookmark for passing a currently accessible file to the sibling sandbox.
    static func makeTransferBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    struct ResolvedTransfer: Sendable {
        var url: URL
        var scopedURL: URL?
        var identity: TrayFileIdentity?
    }

    /// Resolves a cross-sandbox transfer bookmark without prompting or mounting offline volumes.
    /// Consumes a security scope only when the file isn't already readable, and rejects resolution
    /// if the resolved file's identity differs from `expectedIdentity` (a replacement at an old path).
    static func resolveTransferBookmark(_ data: Data, expectedIdentity: TrayFileIdentity?) -> ResolvedTransfer? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.isFileURL else { return nil }

        // Only consume a security-scoped extension when the sandbox doesn't already grant read access;
        // avoids spurious `sandbox_extension_consume` failures on already-accessible files.
        var scopedURL: URL?
        if !TrayLocator.isReadable(url.path) {
            if url.startAccessingSecurityScopedResource() {
                scopedURL = url
            }
        }

        let releaseScope = { scopedURL?.stopAccessingSecurityScopedResource() }
        guard TrayLocator.isReadable(url.path) else {
            releaseScope()
            return nil
        }

        let actualIdentity = TrayFileIdentity(of: url)
        if let expectedIdentity {
            guard let actualIdentity, actualIdentity.isSame(as: expectedIdentity) else {
                releaseScope()
                return nil
            }
        }

        return ResolvedTransfer(url: url, scopedURL: scopedURL, identity: actualIdentity ?? expectedIdentity)
    }

    // MARK: - Sender verification

    struct SenderInfo: Equatable, Sendable {
        var pid: Int32
        var bundleIdentifier: String?
        var bundleURL: URL?
        var teamIdentifier: String?
    }

    @MainActor
    static func currentAppleEventSender() -> SenderInfo? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
              pid > 0 else { return nil }
        let app = NSRunningApplication(processIdentifier: pid)
        return SenderInfo(pid: pid, bundleIdentifier: app?.bundleIdentifier,
                          bundleURL: app?.bundleURL, teamIdentifier: teamIdentifier(of: pid))
    }

    /// Verifies that a Tray handoff URL came from our exact paired process inside the same
    /// `Stow.app` bundle (or, during a signed Sparkle update, a validly signed binary with the same
    /// bundle ID and non-empty Developer ID Team ID).
    static func isTrustedSender(_ sender: SenderInfo?,
                                expectingBundleID: String,
                                expectedBundleURL: URL,
                                ownTeamID: String?) -> Bool {
        guard let sender, sender.pid > 0, sender.bundleIdentifier == expectingBundleID else { return false }
        if let actualURL = sender.bundleURL {
            let lhs = actualURL.resolvingSymlinksInPath().standardizedFileURL.path
            let rhs = expectedBundleURL.resolvingSymlinksInPath().standardizedFileURL.path
            if lhs == rhs { return true }
        }
        if let ownTeamID, !ownTeamID.isEmpty, sender.teamIdentifier == ownTeamID {
            return true
        }
        return false
    }

    static func currentTeamIdentifier() -> String? {
        AppGroup.currentTeamIdentifier()
    }

    static func teamIdentifier(of pid: Int32) -> String? {
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else { return nil }
        guard SecCodeCheckValidity(guest, [], nil) == errSecSuccess else { return nil }
        return teamIdentifier(of: guest)
    }

    private static func teamIdentifier(of code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let dictionary = information as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Current process physical memory footprint in bytes (matching Activity Monitor / `footprint`).
    static func physicalFootprint() -> UInt64 {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
            }
        }
        return result == 0 ? info.ri_phys_footprint : 0
    }
}
