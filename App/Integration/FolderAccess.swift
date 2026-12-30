import AppKit

/// Folders people have allowed Stow to write in. Stow is sandboxed: Extract Here and Quick Compress
/// put results next to the original, and installs go to /Applications, ~/Library/Fonts or a disk
/// image's "drag here" folder — all places a sandboxed app can't write by default.
///
/// The first time something needs such a folder, Stow shows an Open panel already pointing at it
/// and says why; choosing Allow grants that folder and everything inside it, remembered as a
/// security-scoped bookmark. Choosing a different folder uses it once and remembers nothing.
/// There is one list of grants for every feature, shown (with Remove) in Settings › Integration.
/// No helper, no Full Disk Access. (See ARCHITECTURE.md › Sandbox and Finder actions, Installing from a sandbox.)
@Observable
final class FolderAccess {
    static let shared = FolderAccess()

    /// Injectable OS boundary for bookmark persistence and balanced scope-lifetime tests.
    struct Bookmarks {
        var resolve: @MainActor (Data) throws -> (url: URL, stale: Bool)
        var create: @MainActor (URL) throws -> Data
        var start: @MainActor (URL) -> Bool
        var stop: @MainActor (URL) -> Void
        /// `create` for a file nobody waits for. macOS asks the file's disk, so not on the main thread: a slow
        /// server would hold up the window.
        var createAside: @Sendable (URL) async -> Data? = { await Self.bookmarkData(for: $0) }
        /// Where a bookmark that doesn't resolve leads, when that's on a disk that isn't connected.
        /// macOS fails for it exactly as for a deleted folder.
        var offline: @MainActor (Data) -> URL? = { _ in nil }

        /// A folder on a disk or server that isn't connected counts as missing: macOS would look for the
        /// server, with Stow standing still meanwhile. It's back with `reconnect()` once its disk is.
        static let live = Bookmarks(resolve: { data in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              bookmarkDataIsStale: &stale)
            return (url, stale)
        }, create: { try $0.bookmarkData(options: .withSecurityScope) },
        start: { $0.startAccessingSecurityScopedResource() }, stop: { $0.stopAccessingSecurityScopedResource() },
        offline: offlineFolder)

        @concurrent private nonisolated static func bookmarkData(for url: URL) async -> Data? {
            try? url.bookmarkData(options: .withSecurityScope)
        }

        /// The bookmark remembers its volume, which is or isn't mounted now.
        private static func offlineFolder(_ data: Data) -> URL? {
            guard let values = URL.resourceValues(forKeys: [.pathKey, .volumeURLKey, .volumeUUIDStringKey], fromBookmarkData: data),
                  let path = values.path, let volume = values.volume, volume.path != "/" else { return nil }
            let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey]) ?? []
            let isMounted = mounted.contains {
                if let uuid = values.volumeUUIDString { return (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString == uuid }
                return $0.standardizedFileURL.path == volume.standardizedFileURL.path
            }
            return isMounted ? nil : URL(filePath: path, directoryHint: .isDirectory)
        }
    }

    enum Purpose {
        case extract(String)
        case compress
        case open(String)
        /// Installs and other one-off writes say what they're for in their own words.
        case explained(String)

        func message(for folder: URL) -> String {
            switch self {
            case .extract(let name): String(localized: "Stow can only write in folders you allow. Choose Allow to let Stow extract “\(name)” here — and next time, extract anything in this folder without asking.")
            case .compress: String(localized: "Stow can only write in folders you allow. Choose Allow to let Stow save the archive here — and next time, compress anything in this folder without asking.")
            case .open(let name): String(localized: "Choose Allow to let Stow open “\(name)” and other archives in this folder.")
            case .explained(let reason): String(localized: "\(reason) Stow asks once for “\(FileManager.default.displayName(atPath: folder.path))” and remembers it.")
            }
        }
    }

    /// Granted folders whose scope is active (they stay active while Stow runs).
    private(set) var grants: [URL] = []
    /// Folders allowed earlier whose disk isn't connected: kept for when it is.
    private var offline: [(data: Data, folder: URL)] = []

    /// The Settings demo substitutes only the displayed list, never active authorization.
    private var demoGrants: [URL]?
    var displayedGrants: [URL] { demoGrants ?? grants + offline.map(\.folder).filter { !grants.contains($0) } }

    /// The `settings` scene's `-StowLongLists YES`: fictional grants to lay out, never stored.
    func showGrantsForDemo(_ folders: [URL]) {
        demoGrants = folders
    }

    func removeDisplayedGrant(_ folder: URL) {
        if demoGrants != nil {
            demoGrants?.removeAll { $0 == folder }
        } else {
            revoke(folder)
        }
    }
    private let defaults: UserDefaults
    private let bookmarks: Bookmarks
    private static let key = "FolderGrants"
    /// Where the install flow kept its grants before there was one list.
    private static let legacyInstallKey = "install.folderBookmarks"

    /// The Open panel; tests answer it themselves.
    private let choose: (URL, Purpose) async -> URL?

    init(defaults: UserDefaults = .standard, bookmarks: Bookmarks = .live,
         choose: @escaping (URL, Purpose) async -> URL? = { await FolderAccess.showPanel(for: $0, purpose: $1) }) {
        self.defaults = defaults
        self.bookmarks = bookmarks
        self.choose = choose
        var stored = defaults.array(forKey: Self.key) as? [Data] ?? []
        let legacy = (defaults.dictionary(forKey: Self.legacyInstallKey) as? [String: Data]).map { Array($0.values) } ?? []
        stored += legacy
        var dropped = !legacy.isEmpty
        for data in stored {
            guard let resolved = try? bookmarks.resolve(data),
                  !grants.contains(resolved.url), bookmarks.start(resolved.url) else {
                if let folder = bookmarks.offline(data) { offline.append((data, folder)) } else { dropped = true }
                continue
            }
            if resolved.stale { dropped = true }
            grants.append(resolved.url)
        }
        if dropped {
            save()
            defaults.removeObject(forKey: Self.legacyInstallKey)
        }
    }

    /// Takes up the folders whose disk has been connected since.
    func reconnect() {
        guard !offline.isEmpty else { return }
        var waiting: [(data: Data, folder: URL)] = [], changed = false
        for entry in offline {
            // Asked first: resolving can try to mount a server.
            guard bookmarks.offline(entry.data) == nil else { waiting.append(entry); continue }
            changed = true
            // The disk may be back without the folder.
            guard let resolved = try? bookmarks.resolve(entry.data), !grants.contains(resolved.url),
                  bookmarks.start(resolved.url) else { continue }
            grants.append(resolved.url)
        }
        guard changed else { return }
        offline = waiting
        save()
    }

    /// Whether Stow can write in `folder` right now — the sandbox's answer, not the permission
    /// bits, so it tries.
    func canWrite(in folder: URL) -> Bool { Self.canWrite(folder) }

    /// Makes `folder` writable, asking once if needed. Returns the folder to use: `folder` itself,
    /// or — if people chose a different folder in the panel — that one, for this time only.
    func writableFolder(_ folder: URL, for purpose: Purpose) async -> URL? {
        if canWrite(in: folder) { return folder }
        reconnect()
        // Nobody can allow writing on a read-only disk: the action fails there and says why.
        if canWrite(in: folder) || Self.isReadOnly(folder) { return folder }
        return await ask(for: folder, purpose: purpose) { canWrite(in: folder) }
    }

    /// Makes `file` readable, asking for its folder if needed.
    func readable(_ file: URL, for purpose: Purpose) async -> Bool {
        func isReadable() -> Bool { FileManager.default.isReadableFile(atPath: file.path) }
        if isReadable() { return true }
        reconnect()
        // A file that's gone needs no permission: the action says it's missing.
        if isReadable() || Self.isGone(file) { return true }
        let folder = file.deletingLastPathComponent()
        // Its folder is allowed, so the file's own permissions are in the way: no panel changes those, and
        // the action says so.
        if covers(folder) { return true }
        return await ask(for: folder, purpose: purpose, unless: isReadable) == folder
    }

    /// A first-volume grant does not authorize its siblings. The system panel grants the folder.
    func readableParts(in folder: URL) async -> Bool {
        let reason = String(localized: "Choose the folder containing all archive parts so Stow can read the complete archive.")
        guard let granted = await ask(for: folder, purpose: .explained(reason), unless: { false }) else { return false }
        return granted.standardizedFileURL == folder.standardizedFileURL
    }

    /// Whether a remembered grant covers `folder`.
    func covers(_ folder: URL) -> Bool {
        grants.contains { PathParts.contains(folder.standardizedFileURL.path, in: $0.standardizedFileURL.path) }
    }

    func revoke(_ folder: URL) {
        let path = folder.standardizedFileURL.path
        let kept = offline.filter { $0.folder.standardizedFileURL.path != path }
        let index = grants.firstIndex { $0.standardizedFileURL.path == path }
        guard index != nil || kept.count < offline.count else { return }
        offline = kept
        if let index {
            bookmarks.stop(grants[index])
            grants.remove(at: index)
        }
        save()
    }

    /// Called only after source read-back succeeds. Build bookmarks before changing active grants,
    /// so a serialization failure leaves existing access intact and can be reported to the user.
    func rememberSourceFolder(_ folder: URL) throws {
        // An ancestor's sandbox grant does not supersede a protected descendant's explicit grant.
        // Replace only the same path, using the fresh picker URL when reauthorizing stale access.
        let retained = grants.filter { $0.standardizedFileURL.path != folder.standardizedFileURL.path } + [folder]
        let data = try retained.map(bookmarks.create)
        guard bookmarks.start(folder) else {
            throw CocoaError(.fileReadNoPermission)
        }
        for old in grants where old.standardizedFileURL.path == folder.standardizedFileURL.path { bookmarks.stop(old) }
        grants = retained
        defaults.set(data + offline.map(\.data), forKey: Self.key)
    }

    /// The panel that's open now. Another request waits for its answer, which may be its own as well.
    @ObservationIgnored private var asking: Task<URL?, Never>?

    /// `isAllowed`: whether an answer given to another request meanwhile was enough for this one.
    private func ask(for folder: URL, purpose: Purpose, unless isAllowed: () -> Bool) async -> URL? {
        while let other = asking {
            _ = await other.value
            if isAllowed() { return folder }
        }
        let panel = Task {
            defer { asking = nil }
            return await choose(folder, purpose)
        }
        asking = panel
        guard let chosen = await panel.value else { return nil }
        guard PathParts.contains(folder.standardizedFileURL.path, in: chosen.standardizedFileURL.path) else {
            return chosen // a different place: use it once, remember nothing
        }
        remember(chosen)
        return folder
    }

    private static func showPanel(for folder: URL, purpose: Purpose) async -> URL? {
        BackgroundJobs.current?.pause()
        defer { BackgroundJobs.current?.resume() }
        await ApplicationLifecycle.shared.comeForward()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = String(localized: "Allow")
        panel.title = String(localized: "Allow Access to “\(FileManager.default.displayName(atPath: folder.path))”")
        panel.message = purpose.message(for: folder)
        NSApp.activate()
        let response = if let window = NSApp.keyWindow {
            await panel.beginSheetModal(for: window)
        } else {
            panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }

    private func remember(_ folder: URL) {
        guard !grants.contains(folder), bookmarks.start(folder) else { return }
        grants.append(folder)
        save()
    }

    private func save() {
        let data = grants.compactMap { try? bookmarks.create($0) } + offline.map(\.data)
        defaults.set(data, forKey: Self.key)
    }

    /// Whether nothing is at `file`. A folder Stow may not look into doesn't count as empty.
    static func isGone(_ file: URL) -> Bool { ArchiveFile.isGone(file) }

    /// Whether Stow can see something at `file`, a link that leads nowhere included.
    static func isThere(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0
    }

    /// A mounted disk image, a DVD: no permission changes that.
    static func isReadOnly(_ folder: URL) -> Bool {
        var volume = statfs()
        return statfs(folder.path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0
    }

    /// The sandbox's answer, not the file system's permission bits: try it.
    static func canWrite(_ folder: URL) -> Bool {
        let probe = folder.appending(path: ".stow-access-\(UUID().uuidString)")
        guard mkdir(probe.path, 0o700) == 0 else { return false }
        rmdir(probe.path)
        return true
    }
}

// MARK: - Installing

/// The install flows' view of the same grants: a folder to write into for the length of one step.
extension FolderAccess {
    /// A folder Stow may write to until `release()`.
    struct Grant {
        let url: URL
        fileprivate let scoped: Bool

        func release() {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    /// The person's real home (the sandbox points `NSHomeDirectory()` into the container).
    static var home: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(filePath: String(cString: dir), directoryHint: .isDirectory)
        }
        return URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
    }

    static var applications: URL { URL(filePath: "/Applications", directoryHint: .isDirectory) }
    static var userFonts: URL { home.appending(path: "Library/Fonts", directoryHint: .isDirectory) }

    /// Tests and design review install into a scratch folder instead (`-StowInstallFolder <path>`).
    static var override: URL? { LaunchArguments.folder("StowInstallFolder") }

    /// Write access to `folder`: already writable (granted earlier), or asked for now. Declining
    /// throws `.cancelled`; a folder this account can't change (not an administrator) says so.
    static func request(_ folder: URL, purpose: String) async throws(EngineError) -> Grant {
        if canWrite(folder) { return Grant(url: folder, scoped: false) }
        shared.reconnect()
        guard let url = await shared.ask(for: folder, purpose: .explained(purpose), unless: { canWrite(folder) }) else {
            throw EngineError(.cancelled)
        }
        let scoped = url != folder && url.startAccessingSecurityScopedResource()
        guard canWrite(url) else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            shared.revoke(folder)
            let name = FileManager.default.displayName(atPath: url.path)
            throw EngineError(.failed, String(localized: "This account can’t add things to “\(name)”. Ask an administrator, or install somewhere else."))
        }
        return Grant(url: url, scoped: scoped)
    }

    /// The same for a folder that was just chosen in a panel, for this once.
    static func use(_ chosen: URL) throws(EngineError) -> Grant {
        let scoped = chosen.startAccessingSecurityScopedResource()
        guard canWrite(chosen) else {
            if scoped { chosen.stopAccessingSecurityScopedResource() }
            throw EngineError(errno: EACCES)
        }
        return Grant(url: chosen, scoped: scoped)
    }

    /// Whether a grant for `folder` is remembered.
    static func isRemembered(_ folder: URL) -> Bool { shared.covers(folder) }

    static func forget(_ folder: URL) { shared.revoke(folder) }
}
