import AppKit

/// Archives people opened, newest first: the welcome window's Recent list and File › Open Recent.
///
/// Stow is sandboxed, so each entry keeps a security-scoped bookmark made while the archive was
/// open; reopening resolves it, which also follows a file that was moved or renamed. Entries whose
/// file is gone (or in the Trash) are hidden rather than forgotten: a disconnected drive can come back.
/// NSDocumentController's recents aren't used: Stow has no NSDocument, and its list can't be read
/// back for the welcome window without going through its own menu.
@Observable
final class RecentArchives {
    struct Entry: Codable, Identifiable, Equatable {
        var path: String
        var openedAt: Date
        var bookmark: Data?

        var id: String { path }
        var url: URL { URL(filePath: path) }
        var name: String { url.lastPathComponent }
        var folder: URL { url.deletingLastPathComponent() }
    }

    static let limit = 10
    static let key = "recent.archives"

    /// Every remembered archive, newest first, including ones that are missing right now.
    private(set) var entries: [Entry] = []
    /// Paths found missing at the last `refresh()`.
    private var missing: Set<String> = []
    /// Nil keeps the list in memory only (demo scenes, previews).
    private let defaults: UserDefaults?
    /// Showing `preview` entries: their files don't exist, so they're never checked.
    private var isPreview = false
    typealias Resolve = @MainActor (Data, URL.BookmarkResolutionOptions) throws -> (url: URL, isStale: Bool)
    private let resolveBookmark: Resolve

    init(defaults: UserDefaults? = .standard, resolving: @escaping Resolve = RecentArchives.resolve) {
        self.defaults = defaults
        resolveBookmark = resolving
        if let data = defaults?.data(forKey: Self.key),
           let stored = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = stored
        }
        refresh()
    }

    /// Test-host and design-scene archive opens must never read, overwrite or evict real history.
    /// Explicitly injected stores remain available to persistence tests through the initializer.
    static func forApplication(defaults: UserDefaults = .standard,
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               testCaseClassPresent: Bool = NSClassFromString("XCTestCase") != nil) -> RecentArchives {
        let ephemeral = testCaseClassPresent || environment["XCTestConfigurationFilePath"] != nil
            || defaults.string(forKey: "StowScene") != nil
        return RecentArchives(defaults: ephemeral ? nil : defaults)
    }

    /// What the welcome window and the menu show.
    var visible: [Entry] { entries.filter { !missing.contains($0.path) } }

    /// Puts `url` at the top. Call while the archive's security scope is active, so the bookmark
    /// can carry it.
    func add(_ url: URL, at date: Date = .now) {
        let path = Self.key(for: url)
        let known = entries.first { $0.path == path }
        // Opened from its preview this time, where Stow may only read it: what it was given before is more.
        let bookmark = Self.bookmark(of: url, .withSecurityScope) ?? known.flatMap { scopedBookmark(of: $0) } ?? Self.bookmark(of: url)
        entries.removeAll { $0.path == path }
        entries.insert(Entry(path: path, openedAt: date, bookmark: bookmark), at: 0)
        entries = Array(entries.prefix(Self.limit))
        missing.remove(path)
        save()
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0.path == entry.path }
        save()
    }

    func clear() {
        isPreview = false
        entries = []
        missing = []
        save()
    }

    /// Follows moved files and notes which ones are gone. Cheap: at most `limit` bookmarks.
    func refresh() {
        guard !isPreview else { return }
        var seen: Set<String> = []
        var changed = false
        var refreshed: [Entry] = [], gone: Set<String> = []
        for var entry in entries {
            let found = resolve(entry)
            if let (url, isStale) = found {
                let path = Self.key(for: url)
                if path != entry.path || isStale {
                    entry.path = path
                    if let fresh = Self.withScope(url, { Self.bookmark(of: $0, .withSecurityScope) ?? Self.bookmark(of: $0, Self.readOnly) }) {
                        entry.bookmark = fresh
                    }
                    changed = true
                }
            }
            // Two entries can end up pointing at the same file once a move is followed.
            guard seen.insert(entry.path).inserted else { changed = true; continue }
            if !Self.exists(found?.url ?? entry.url) { gone.insert(entry.path) }
            refreshed.append(entry)
        }
        // Only what's new: each of these builds the menus again.
        if missing != gone { missing = gone }
        if entries != refreshed { entries = refreshed }
        if changed { save() }
    }

    /// The URL to open, with its security scope ready to be claimed. Nil when the file is gone.
    func url(for entry: Entry) -> URL? {
        let url = resolve(entry, mounting: true)?.url ?? entry.url
        guard Self.exists(url) else {
            missing.insert(entry.path)
            return nil
        }
        return url
    }

    /// Fake entries for design review; nothing is saved and nothing is checked on disk.
    func preview(_ items: [(path: String, openedAt: Date)]) {
        entries = items.map { Entry(path: $0.path, openedAt: $0.openedAt) }
        missing = []
        isPreview = true
    }

    private func save() {
        guard let defaults else { return }
        if entries.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.key)
        }
    }

    // MARK: - Files

    /// One spelling per file: /var and /private/var, `..` and `.` all name the same archive.
    static func key(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Remembers a file with the access Stow has to it now. One it may only read, as when it was opened from its
    /// Quick Look preview, macOS refuses to remember any other way than for reading. Without either, the file
    /// is still found, but Stow doesn't get into it after a relaunch.
    static func bookmark(of url: URL) -> Data? {
        bookmark(of: url, .withSecurityScope) ?? bookmark(of: url, readOnly) ?? bookmark(of: url, [])
    }

    private static let readOnly: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]

    private static func bookmark(of url: URL, _ options: URL.BookmarkCreationOptions) -> Data? {
        try? url.bookmarkData(options: options)
    }

    /// The bookmark `entry` has, when it still leads to its file and carries access to it.
    private func scopedBookmark(of entry: Entry) -> Data? {
        guard let bookmark = entry.bookmark,
              let found = try? resolveBookmark(bookmark, [.withSecurityScope, .withoutUI, .withoutMounting]),
              Self.key(for: found.url) == entry.path else { return nil }
        return bookmark
    }

    /// Only opening an archive connects its disk again. Merely listing it mustn't: macOS would mount a
    /// disk image that was just ejected, and Stow would stand still until it had.
    private func resolve(_ entry: Entry, mounting: Bool = false) -> (url: URL, isStale: Bool)? {
        entry.bookmark.flatMap { Self.find($0, mounting: mounting, resolving: resolveBookmark) }
    }

    /// Where a remembered archive is now, also after it was moved or renamed.
    static func find(_ bookmark: Data, mounting: Bool, resolving: Resolve = RecentArchives.resolve) -> (url: URL, isStale: Bool)? {
        for options: URL.BookmarkResolutionOptions in [[.withSecurityScope, .withoutUI], [.withoutUI]] {
            if let found = try? resolving(bookmark, mounting ? options : options.union(.withoutMounting)) { return found }
        }
        return nil
    }

    static func resolve(_ bookmark: Data, _ options: URL.BookmarkResolutionOptions) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &isStale)
        return (url, isStale)
    }

    private static func exists(_ url: URL) -> Bool {
        !isInTrash(url) && withScope(url) { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// A trashed archive's bookmark still resolves; people think of it as gone.
    private static func isInTrash(_ url: URL) -> Bool {
        url.pathComponents.contains(".Trash") || url.pathComponents.contains(".Trashes")
    }

    private static func withScope<T>(_ url: URL, _ body: (URL) -> T) -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return body(url)
    }
}

extension RecentArchives.Entry {
    /// "~/Downloads" — the real home, not the sandbox container's.
    var folderDisplay: String {
        let home = FolderAccess.home.standardizedFileURL.path
        let path = folder.path
        if let rest = PathParts.rest(of: path, after: home) { return "~" + rest }
        return path
    }

    /// Relative date; anything under a minute reads "now" rather than counting seconds.
    func openedDisplay(now: Date = .now) -> String {
        let date = now.timeIntervalSince(openedAt) < 60 ? now : openedAt
        return date.formatted(.relative(presentation: .named, unitsStyle: .wide))
    }
}
