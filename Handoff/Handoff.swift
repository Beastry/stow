import AppKit

/// How Finder (the Finder Sync extension) hands work to Stow without ever putting a path in a URL.
///
/// The extension posts the request — action and paths — into a mailbox under a random one-time
/// token, then opens `stow://handoff/<token>`. Stow takes the request out of the mailbox (which
/// empties it) and refuses tokens it doesn't know, has already used, or that are older than
/// `lifetime`. A web page or another document can open `stow://` URLs too, but without a
/// matching, fresh request in the mailbox the URL does nothing.
///
/// The mailbox is an App Group container when both sides are signed with a Team ID (#32); ad-hoc
/// builds fall back to a private pasteboard because macOS only opens the group to Team-signed
/// binaries.
nonisolated enum HandoffAction: String, Codable, CaseIterable, Sendable {
    case extractHere, extractTo, extractToFolder, open, compress, compressWithPreset, quickCompress, verify, addToTray

    /// Whether Stow comes to the front for it (#417): to show a window or a panel. The others only
    /// leave a result in Finder, or bring the Tray out over it. Opened with activation, Stow would
    /// have its key window raised by macOS over what the person was looking at, and stay the active
    /// app until it's done. If one of them has to ask something, Stow comes forward then
    /// (`SystemActions.receive`).
    var bringsStowForward: Bool {
        switch self {
        case .extractTo, .open, .compress, .compressWithPreset, .verify: true
        case .extractHere, .extractToFolder, .quickCompress, .addToTray: false
        }
    }
}

nonisolated struct HandoffRequest: Codable, Equatable, Sendable {
    var action: HandoffAction
    /// Which preset or folder, for an action that has several: an identifier Stow looks up in its own list.
    var ref: String?
    /// Absolute file paths, as Finder selected them.
    var paths: [String]
    var created: Date

    init(action: HandoffAction, ref: String? = nil, paths: [String], created: Date = .now) {
        self.action = action
        self.ref = ref
        self.paths = paths
        self.created = created
    }

    var urls: [URL] { paths.map { URL(filePath: $0) } }
}

/// 128 random bits as 32 lowercase hex digits.
nonisolated struct HandoffToken: Hashable, Sendable, CustomStringConvertible {
    let value: String

    init?(_ value: String) {
        guard value.count == 32, value.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        self.value = value
    }

    static func random() -> HandoffToken {
        var generator = SystemRandomNumberGenerator()
        let hex = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
        return HandoffToken(hex.joined())!
    }

    var description: String { value }
}

nonisolated enum HandoffError: Error, Equatable, Sendable {
    /// Not a `stow://handoff/<token>` URL at all.
    case notHandoff
    /// No request under this token: never posted, already taken, or posted by something else.
    case unknownToken
    case expired
    case invalidRequest
}

/// Where requests wait between the extension and the app. One read empties it.
nonisolated protocol HandoffMailbox: Sendable {
    func post(_ data: Data, for token: HandoffToken) throws
    func take(_ token: HandoffToken) -> Data?
}

nonisolated struct Handoff: Sendable {
    static let scheme = "stow"
    static let host = "handoff"
    /// Finder opens Stow within a second or two; anything older is stale (or replayed).
    static let lifetime: TimeInterval = 60
    /// Everything in a folder of photos or a build can be tens of thousands. For more, Finder shows no menu:
    /// an item that then does nothing would be worse.
    static let maximumPaths = 100_000
    /// Room for that many long paths. A larger request isn't read.
    static let maximumBytes = 16 * 1024 * 1024

    let mailbox: any HandoffMailbox

    /// Uses the App Group container when macOS opens it, otherwise the private pasteboard.
    init(mailbox: (any HandoffMailbox)? = nil) {
        self.mailbox = mailbox ?? Self.defaultMailbox()
    }

    static func defaultMailbox() -> any HandoffMailbox {
        if let root = AppGroup.containerURL {
            return GroupMailbox(file: FileMailbox(root: root), fallback: PasteboardMailbox())
        }
        return PasteboardMailbox()
    }

    static func url(for token: HandoffToken) -> URL {
        URL(string: "\(scheme)://\(host)/\(token.value)")!
    }

    /// Strict: `stow://handoff/<32 hex>` and nothing else — no query, fragment, user or port.
    static func token(in url: URL) -> HandoffToken? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == host,
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil, components.port == nil
        else { return nil }
        let path = components.path
        guard path.hasPrefix("/") else { return nil }
        return HandoffToken(String(path.dropFirst()))
    }

    static func isHandoff(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
    }

    /// Extension side: posts the request and returns the URL to open Stow with.
    func send(_ request: HandoffRequest) throws -> URL {
        let token = HandoffToken.random()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try mailbox.post(try encoder.encode(request), for: token)
        return Self.url(for: token)
    }

    /// App side: the request behind `url`, at most once.
    func receive(_ url: URL, now: Date = .now) throws(HandoffError) -> HandoffRequest {
        guard let token = Self.token(in: url) else { throw .notHandoff }
        guard let data = mailbox.take(token) else { throw .unknownToken }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let request = BoundedJSON.decode(HandoffRequest.self, from: data, maximumBytes: Self.maximumBytes,
                                               decoder: decoder) else { throw .invalidRequest }
        let age = now.timeIntervalSince(request.created)
        guard age <= Self.lifetime, age > -5 else { throw .expired }
        guard request.paths.count <= Self.maximumPaths, request.paths.allSatisfy(Self.isPlausiblePath),
              let selection = FinderSelection(paths: request.paths),
              FinderMenuCommand(request.action, ref: request.ref) != nil,
              request.action.applies(to: selection) else { throw .invalidRequest }
        return request
    }

    private static func isPlausiblePath(_ path: String) -> Bool {
        PathParts.isAbsolute(path) && !path.contains("\0") && !PathParts.names(in: path).contains("..")
    }
}

/// One file per token under `root/handoff/`. Used for the App Group container; tests pass a
/// temporary folder. A take deletes the file, so each token works once.
nonisolated struct FileMailbox: HandoffMailbox {
    let root: URL

    private var directory: URL {
        root.appending(path: "handoff", directoryHint: .isDirectory)
    }

    private func fileURL(for token: HandoffToken) -> URL {
        directory.appending(path: "\(token.value).json")
    }

    func post(_ data: Data, for token: HandoffToken) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        sweep(now: .now)
        let url = fileURL(for: token)
        // Refuse to overwrite an existing token file (collision or replay).
        if fm.fileExists(atPath: url.path) { throw HandoffError.invalidRequest }
        try data.write(to: url, options: .withoutOverwriting)
    }

    func take(_ token: HandoffToken) -> Data? {
        let url = fileURL(for: token)
        defer { try? FileManager.default.removeItem(at: url) }
        return BoundedJSON.read(url, maximumBytes: Handoff.maximumBytes)
    }

    /// Drops request files older than twice the hand-off lifetime (abandoned posts).
    func sweep(now: Date = .now) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }
        let limit = Handoff.lifetime * 2
        for file in files where file.pathExtension == "json" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) > limit {
                try? fm.removeItem(at: file)
            }
        }
    }
}

/// The App Group mailbox, still reading the pasteboard on take: if the extension couldn't open
/// the group (for example, a mismatched or older build), its request is found anyway.
nonisolated struct GroupMailbox: HandoffMailbox {
    let file: FileMailbox
    let fallback: any HandoffMailbox

    func post(_ data: Data, for token: HandoffToken) throws {
        do { try file.post(data, for: token) } catch { try fallback.post(data, for: token) }
    }

    func take(_ token: HandoffToken) -> Data? {
        // Both are emptied so a token can't be replayed through the other one.
        let fromFile = file.take(token)
        let fromFallback = fallback.take(token)
        return fromFile ?? fromFallback
    }
}

/// A private named pasteboard per request. Works between sandboxed processes signed by anyone —
/// unlike an App Group container, which macOS only opens to builds signed with a Team ID — and
/// `releaseGlobally()` makes each one single-use. Kept as the ad-hoc / CI fallback.
nonisolated struct PasteboardMailbox: HandoffMailbox {
    static let type = NSPasteboard.PasteboardType("app.stow.handoff-request")

    private static func name(for token: HandoffToken) -> NSPasteboard.Name {
        NSPasteboard.Name("app.stow.handoff.\(token.value)")
    }

    func post(_ data: Data, for token: HandoffToken) throws {
        let pasteboard = NSPasteboard(name: Self.name(for: token))
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: Self.type) else { throw HandoffError.invalidRequest }
    }

    func take(_ token: HandoffToken) -> Data? {
        let pasteboard = NSPasteboard(name: Self.name(for: token))
        defer { pasteboard.releaseGlobally() }
        return pasteboard.data(forType: Self.type)
    }
}

/// The few Finder settings the extension needs from the app. Prefer the App Group container
/// (#32); the named pasteboard remains the fallback when the group isn't available, and the
/// extension keeps the last copy it saw for after a restart.
///
/// Extensions from Stow 0.1.22 and earlier read `showsOnExternalDrives` alone and need it to be
/// there. Settings those versions published have no `menu`, which means the standard one (#451).
/// `presets` and `folders` name what the menu refers to, once for all three selections.
nonisolated struct FinderMenuSettings: Codable, Equatable, Sendable {
    var showsOnExternalDrives = false
    var menu = FinderMenuLayout.standard

    /// Far more than Stow writes. Anything larger isn't read into Finder's process.
    static let maximumBytes = 256 * 1024

    private enum CodingKeys: String, CodingKey { case showsOnExternalDrives, menu, presets, folders }

    init(showsOnExternalDrives: Bool = false, menu: FinderMenuLayout = .standard) {
        self.showsOnExternalDrives = showsOnExternalDrives
        self.menu = menu
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        showsOnExternalDrives = try container.decode(Bool.self, forKey: .showsOnExternalDrives)
        func choices(_ key: CodingKeys) -> [FinderMenuChoice] {
            let items = (try? container.decode(ReadableItems<FinderMenuChoice>.self, forKey: key))?.items ?? []
            return Array(items.prefix(FinderMenuLayout.maximumItems))
        }
        menu = ((try? container.decode(FinderMenuLayout.self, forKey: .menu)) ?? .standard)
            .offering(FinderMenuChoices(presets: choices(.presets), folders: choices(.folders)))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(showsOnExternalDrives, forKey: .showsOnExternalDrives)
        try container.encode(menu, forKey: .menu)
        if !menu.choices.presets.isEmpty { try container.encode(menu.choices.presets, forKey: .presets) }
        if !menu.choices.folders.isEmpty { try container.encode(menu.choices.folders, forKey: .folders) }
    }

    private static let pasteboard = NSPasteboard.Name("app.stow.finder-settings")
    private static let type = NSPasteboard.PasteboardType("app.stow.finder-settings")
    private static let fileName = "finder-menu-settings.json"

    private static var settingsFileURL: URL? {
        AppGroup.containerURL?.appending(path: fileName)
    }

    init?(data: Data) {
        guard let settings = BoundedJSON.decode(Self.self, from: data) else { return nil }
        self = settings
    }

    func publish() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        if let url = Self.settingsFileURL {
            try? data.write(to: url, options: .atomic)
        }
        let pasteboard = NSPasteboard(name: Self.pasteboard)
        pasteboard.clearContents()
        pasteboard.setData(data, forType: Self.type)
    }

    static func published() -> FinderMenuSettings? {
        if let url = settingsFileURL, let settings = read(url) { return settings }
        return NSPasteboard(name: pasteboard).data(forType: type).flatMap(Self.init(data:))
    }

    private static func read(_ url: URL) -> FinderMenuSettings? {
        BoundedJSON.read(url, maximumBytes: maximumBytes).flatMap(Self.init(data:))
    }

    /// Test helper: read/write settings through a folder the way the App Group path does.
    static func publish(_ settings: FinderMenuSettings, into root: URL) throws {
        let data = try JSONEncoder().encode(settings)
        try data.write(to: root.appending(path: fileName), options: .atomic)
    }

    static func published(from root: URL) -> FinderMenuSettings? {
        read(root.appending(path: fileName))
    }
}

/// Stow's part of Finder's context menu for one selection.
nonisolated struct FinderMenu: Equatable, Sendable {
    let selection: FinderSelection
    let items: [Item]
    /// In one "Stow" item. A single action stays in the menu itself, as macOS does with Services.
    let isSubmenu: Bool

    struct Item: Equatable, Sendable {
        let command: FinderMenuCommand
        let title: String
        var symbol: String { FinderMenu.symbol(for: command.action) }
    }

    /// Nil when there's nothing to show.
    init?(for paths: [String], settings: FinderMenuSettings) {
        if !settings.showsOnExternalDrives, paths.contains(where: Self.isOnExternalVolume) { return nil }
        guard paths.count <= Handoff.maximumPaths else { return nil }
        guard let selection = FinderSelection(paths: paths) else { return nil }
        self.selection = selection
        items = settings.menu.commands(for: selection).map { command in
            Item(command: command, title: Self.title(for: command.action, selection: selection, choice: settings.menu.choice(for: command)))
        }
        guard !items.isEmpty else { return nil }
        isSubmenu = settings.menu.usesSubmenu && items.count > 1
    }

    /// A folder's path ends with a slash, as Finder's URL says it: a folder called "Photos.zip" is no archive.
    static func path(of url: URL) -> String {
        url.hasDirectoryPath && url.path != "/" ? url.path + "/" : url.path
    }

    /// What Stow is handed: everything selected, or one path for each archive it should read. An
    /// older Stow opens the first path it's given, which might be a later part.
    static func paths(for action: HandoffAction, selected paths: [String]) -> [String] {
        guard !action.applies(to: .files), let archives = FinderSelection.archives(in: paths) else { return paths }
        // ".part1.rar" and ".part2.rar" can be two whole archives. Stow can look into them, this can't.
        return archives + paths.filter { path in
            LinkedPart((path as NSString).lastPathComponent)?.kind == .numberedRAR && !archives.contains(path)
        }
    }

    /// Other volumes mount under /Volumes; the startup disk's data volume is firmlinked into "/".
    static func isOnExternalVolume(_ path: String) -> Bool {
        PathParts.path(of: path, inside: "/Volumes") != nil
    }

    /// `choice` is the preset or folder, for an action about one of several.
    static func title(for action: HandoffAction, selection: FinderSelection, choice: FinderMenuChoice? = nil) -> String {
        let name = (choice?.name ?? "").shortened(to: 32)
        return switch action {
        case .extractHere: String(localized: "Extract Here")
        case .extractTo: String(localized: "Extract To…")
        case .extractToFolder: String(localized: "Extract to “\(name)”", comment: "Finder menu: extracts into the favorite folder of this name")
        case .open: String(localized: "Open in Stow")
        case .compress: String(localized: "Compress with Stow…")
        case .compressWithPreset where choice?.asksNothing == true:
            String(localized: "Compress with “\(name)”", comment: "Finder menu: packs at once with the packing preset of this name")
        case .compressWithPreset: String(localized: "Compress with “\(name)”…",
                                         comment: "Finder menu: opens the Pack window with the packing preset of this name")
        case .quickCompress: String(localized: "Quick Compress")
        case .verify: selection == .archives ? String(localized: "Verify Archives") : String(localized: "Verify Archive")
        case .addToTray: String(localized: "Add to Tray")
        }
    }

    static func symbol(for action: HandoffAction) -> String {
        switch action {
        case .extractHere: "arrow.down.doc"
        case .extractTo: "folder.badge.plus"
        case .extractToFolder: "folder"
        case .open: "eye"
        case .compress, .compressWithPreset: "archivebox"
        case .quickCompress: "doc.zipper"
        case .verify: "checkmark.circle"
        case .addToTray: "tray"
        }
    }
}

nonisolated extension String {
    /// Whole when it fits, else its two ends.
    func shortened(to length: Int) -> String {
        count <= length ? self : prefix(length * 2 / 3) + "…" + suffix(length / 3)
    }
}
