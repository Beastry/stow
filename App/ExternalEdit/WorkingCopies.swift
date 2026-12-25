import AppKit
import Observation

/// Every working copy that has no archive window: its archive was closed while the editor was still
/// running, or an earlier Stow left it behind (#449). One with something that never reached its archive is
/// offered in Recovered Edits, and again when the archive opens. The rest go as soon as their editor quits.
@Observable
final class WorkingCopies {
    /// Tests and demo scenes keep theirs apart from the user's.
    static let shared: WorkingCopies = {
        guard NSClassFromString("XCTestCase") == nil, UserDefaults.standard.string(forKey: "StowScene") == nil else {
            let root = FileManager.default.temporaryDirectory
                .appending(path: "Working Copies \(UUID().uuidString)", directoryHint: .isDirectory)
            return WorkingCopies(store: WorkingCopyStore(root: root))
        }
        return WorkingCopies()
    }()

    typealias Editor = WorkingCopyRecord.Editor

    @ObservationIgnored let store: WorkingCopyStore
    @ObservationIgnored let quiet: Duration
    /// Opens a document in an app (nil: the usual one). Tests write to the file instead.
    @ObservationIgnored var openDocument: @MainActor (_ document: URL, _ app: URL?) async throws -> Editor?
    @ObservationIgnored var isRunning: @MainActor (Editor) -> Bool
    /// Shows Recovered Edits.
    @ObservationIgnored var present: () -> Void = {}
    /// Archives already open when the last run's copies were read take theirs over.
    @ObservationIgnored var reconnect: () -> Void = {}
    /// Whether an archive is open or opening: its window offers its own edits.
    @ObservationIgnored var isOpen: (URL) -> Bool = { _ in false }

    private(set) var kept: [WorkingCopy] = []
    /// Edits already brought up once; after that they wait in the File menu.
    @ObservationIgnored private var announced: Set<String> = []
    @ObservationIgnored private var observers: [(NotificationCenter, any NSObjectProtocol)] = []

    init(store: WorkingCopyStore = WorkingCopyStore(), quiet: Duration = .milliseconds(500),
         openDocument: @escaping @MainActor (URL, URL?) async throws -> Editor? = WorkingCopies.open,
         isRunning: @escaping @MainActor (Editor) -> Bool = WorkingCopies.isRunning) {
        self.store = store
        self.quiet = quiet
        self.openDocument = openDocument
        self.isRunning = isRunning
    }

    isolated deinit { for (center, observer) in observers { center.removeObserver(observer) } }

    /// What Recovered Edits lists.
    var offers: [UndecidedEdit] { kept.flatMap(\.offers) }

    // MARK: - Without a window

    /// Takes over a copy whose archive has closed, or deletes it when nothing can come of it any more.
    func keep(_ copy: WorkingCopy) {
        if !isEdited(copy), copy.removeIfDone() { return }
        kept.append(copy)
        copy.lookBeside()
        watch(copy)
        if copy.waiting != nil, copy.trouble == nil { copy.trouble = .recovered }
        // A save made just before closing, which nobody has read yet. It may turn out to be nothing.
        if copy.hasUnreadSave { Task { await sweep() } }
    }

    private func watch(_ copy: WorkingCopy) {
        // Nobody can say where this one goes until its archive is open again.
        copy.onSave = { [weak self] copy in
            copy.trouble = .recovered
            self?.announce()
        }
        copy.onSaveBeside = { [weak self] _ in self?.announce() }
    }

    /// Whether its editor is still running.
    private func isEdited(_ copy: WorkingCopy) -> Bool { copy.record.editor.map(isRunning) == true }

    /// Copies of the archive at `url`, which now has a window.
    func take(for url: URL) -> [WorkingCopy] {
        let key = RecentArchives.key(for: url)
        let taken = kept.filter { copy in
            RecentArchives.key(for: copy.record.archiveURL) == key
                || Self.resolve(copy.record).map { RecentArchives.key(for: $0) == key } == true
        }
        guard !taken.isEmpty else { return [] }
        kept.removeAll { copy in taken.contains { $0 === copy } }
        return taken
    }

    /// Given up or exported from Recovered Edits.
    func finish(_ edit: UndecidedEdit) {
        edit.copy.giveUp(edit)
        removeIfDone(edit.copy)
    }

    private func removeIfDone(_ copy: WorkingCopy) {
        guard !isEdited(copy), kept.contains(where: { $0 === copy }), copy.removeIfDone() else { return }
        kept.removeAll { $0 === copy }
    }

    /// An editor has quit: what it left unchanged isn't needed.
    func sweep() async {
        for copy in kept where !isEdited(copy) {
            await copy.catchUp()
            removeIfDone(copy)
        }
    }

    // MARK: - Launch

    /// Looks through what the last run left. Unchanged documents are deleted, edits offered.
    func restore() async {
        for record in store.leftovers() where !kept.contains(where: { $0.id == record.id }) {
            let copy = WorkingCopy(record, store: store, quiet: quiet)
            let hasEdits = await copy.recover()
            if !hasEdits, !isEdited(copy), copy.removeIfDone() { continue }
            kept.append(copy)
            watch(copy)
            copy.startWatching(readAlready: false)
        }
        reconnect()
        announce()
    }

    /// Watches for editors quitting and for a moment to bring up edits. The app calls it at launch.
    func start() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.sweep() }
        }))
        observers.append((.default, NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.announce() }
        }))
        Task { await restore() }
    }

    /// Brings up new edits once, and only while someone is at one of Stow's windows: never over the
    /// editor they were made in, nor for a Finder action that needs no window.
    private func announce() {
        guard NSApp.isActive, let window = NSApp.keyWindow, ApplicationLifecycle.countsAsWorkWindow(window) else { return }
        let new = offers.filter { !announced.contains($0.id) && !isOpen($0.copy.record.archiveURL) }
        guard !new.isEmpty else { return }
        announced.formUnion(new.map(\.id))
        present()
    }

    /// Design-review scenes only.
    func offerForDemo(_ copies: [WorkingCopy]) { kept = copies }

    // MARK: - The archive's file

    /// Made while Stow may read the archive, so it can open it again after a relaunch.
    static func bookmark(of url: URL) -> Data? {
        (try? url.bookmarkData(options: .withSecurityScope)) ?? (try? url.bookmarkData())
    }

    /// The archive, also after it was moved or renamed; nil when it's gone. Only `mounting`, for someone who
    /// opens it, connects its disk again: every archive that was opened brought back the disk image a kept
    /// edit's archive is on, after it had been ejected.
    static func resolve(_ record: WorkingCopyRecord, mounting: Bool = false,
                        resolving: RecentArchives.Resolve = RecentArchives.resolve) -> URL? {
        if let bookmark = record.archiveBookmark,
           let found = RecentArchives.find(bookmark, mounting: mounting, resolving: resolving) { return found.url }
        return FileManager.default.fileExists(atPath: record.archivePath) ? record.archiveURL : nil
    }

    /// Where the archive is when its disk isn't connected.
    static func disconnected(_ record: WorkingCopyRecord) -> URL? { record.archiveBookmark.flatMap(FolderAccess.Bookmarks.live.offline) }

    // MARK: - Editors

    static func open(_ document: URL, in app: URL?) async throws -> Editor? {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        // Never an app that only shows or runs such files: a script's usual app is Terminal, which runs it.
        guard let app = app ?? EditorApps.preferred(for: document.lastPathComponent)?.url else {
            throw EngineError(.failed, String(localized: "Stow found no app that edits files like this one. Control-click the file, then choose Edit in Another App › Other…."))
        }
        let running = try await NSWorkspace.shared.open([document], withApplicationAt: app, configuration: configuration)
        return Editor(name: running.localizedName ?? app.deletingPathExtension().lastPathComponent,
                      bundleIdentifier: running.bundleIdentifier, processIdentifier: running.processIdentifier)
    }

    /// The same process: after a restart another app can have its number.
    static func isRunning(_ editor: Editor) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: editor.processIdentifier), !app.isTerminated else { return false }
        return app.bundleIdentifier == editor.bundleIdentifier
    }
}
