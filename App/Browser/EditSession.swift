import AppKit
import Observation

/// A window's staged edits. Source scopes live as long as the undoable session does.
@Observable
final class EditSession {
    static var rawPathReason: String {
        String(localized: "This name uses an unknown text encoding, so Stow can’t rename or delete it safely.")
    }
    static var changedOnDiskSummary: String {
        String(localized: "This archive changed on disk.")
    }
    private(set) var base: ArchiveListing
    private(set) var identity: FileIdentity?
    private(set) var operations: [EditOperation] = [] { didSet { returns = [:] } }
    /// The way back from each step that arranged entries, by its place among the operations: every row asks.
    @ObservationIgnored private var returns: [Int: PathMoves] = [:]
    private(set) var staged: [String: URL] = [:]
    private(set) var url: URL?
    private(set) var name: String
    private(set) var format: EditableFormat?
    /// Provisional listings must never become an edit base.
    var isListing = false
    /// True once the file on disk no longer matches `identity` (watcher or a failed Save).
    private(set) var changedOnDisk = false { didSet { if !changedOnDisk { unreadable = nil } } }
    /// Why the changed archive couldn't be read again. What was read before stays on show.
    private(set) var unreadable: EngineError?
    /// Nothing is where the archive was, and it couldn't be followed: it was deleted, or its disk is gone.
    private(set) var isGone = false
    var displayedPaths: [String: String] = [:]
    var undoManager: UndoManager?
    var onChange: (() -> Void)?
    /// Notified after the archive URL changes (rename or Save a Copy) so AppState can refresh scopes.
    var onURLChange: ((URL) -> Void)?
    /// Another app changed the archive, and has left it alone for a moment.
    @ObservationIgnored var onSettledChange: (() -> Void)?
    /// How the staged changes stopped being staged.
    enum Settlement { case saved, discarded, reloaded }
    /// Called just before they go; what it returns runs once the session has its new base (#449).
    @ObservationIgnored var onSettle: ((Settlement) -> () -> Void)?
    /// Counts staged files swapped for newer ones, which leaves the operations as they were.
    private(set) var amendments = 0
    var message: String?
    var showsReadOnly = false
    private(set) var isSaving = false
    /// Whether the last save failed for its password, with a caller that asks for another.
    private(set) var refusedPassword = false
    private(set) var progress = 0.0
    private var rawPaths: [String]
    @ObservationIgnored private var cachedPending: ArchiveListing? { didSet { cachedLinks = nil } }
    @ObservationIgnored private var cachedLinks: Set<String>?
    @ObservationIgnored private var watcher = ArchiveWatcher()
    @ObservationIgnored private let bookmarks: FolderAccess.Bookmarks
    /// Made while Stow may read the archive. macOS says where a moved file is, but lets a sandboxed app
    /// read it there only through one of these.
    @ObservationIgnored private var bookmark: Data?
    @ObservationIgnored private var bookmarking: Task<Void, Never>?
    /// Where the archive was followed to, while Stow may read it there.
    @ObservationIgnored private var followed: URL?
    @ObservationIgnored private var search: Task<Void, Never>?
    /// An inner archive is Stow's own copy, which nobody moves.
    private let isNested: Bool
    /// The archive as a saved password is filed under it, to take the password along when it's moved.
    @ObservationIgnored private var filed: ArchivePasswordIdentity?
    private var scoped: [URL] = []
    private var transferDirectories: [URL] = []
    /// Behind the folders made in the archive (`MadeFolder`), by their staged names.
    private var madeFolders: [String: URL] = [:]

    func retainTransferDirectory(_ url: URL) { transferDirectories.append(url) }

    private func removeTransferDirectories() {
        for url in transferDirectories { try? FileManager.default.removeItem(at: url) }
        transferDirectories = []
        MadeFolder.remove(madeFolders.values)
        madeFolders = [:]
    }

    /// Private export for a drag; the live session, source file and Undo history stay unchanged.
    /// `items` are from `itemsForTransfer`, once for however many passwords are tried.
    func copyForTransfer(to destination: URL, items: [TreeStream.Item], password: String?) async throws -> ArchiveListing {
        guard !isSaving, let url else { throw EngineError(.cancelled) }
        try? FileManager.default.removeItem(at: destination)
        return try await ArchiveSaver.saveCopy(from: url, to: destination, operations: operations,
                                               items: items, password: password,
                                               encryptNewItems: true, identity: identity) { _ in }
    }
    func itemsForTransfer(present: @escaping InputChanges.Present) async throws(EngineError) -> [TreeStream.Item] {
        guard !isSaving else { throw EngineError(.cancelled) }
        return try await reviewedItems(present: present).items
    }
    private var sourceFiles: [String: [PackFile]] = [:]
    /// Non-zero while Archive Info is writing a comment, so the file watcher doesn't treat that
    /// write as an external change.
    private var externalWriteDepth = 0

    init(base: ArchiveListing, url: URL?, name: String? = nil, nested: Bool = false,
         bookmarks: FolderAccess.Bookmarks = .live) {
        self.base = base
        self.bookmarks = bookmarks
        isNested = nested
        rawPaths = base.entries.filter { $0.rawPath != nil }.map(\.path)
        self.url = url
        let resolvedName = name ?? url?.lastPathComponent ?? "Archive"
        self.name = resolvedName
        format = nested ? nil : EditableFormat(listing: base, fileName: resolvedName)
        identity = url.flatMap { try? FileIdentity(of: $0) }
        if let url { startWatching(url) }
    }

    isolated deinit {
        for url in scoped { url.stopAccessingSecurityScopedResource() }
        if let followed { bookmarks.stop(followed) }
        search?.cancel()
        watcher.stop()
        removeTransferDirectories()
    }

    var isEdited: Bool { !operations.isEmpty }
    /// Shared command enablement for menus and toolbar controls.
    var canSave: Bool { isEdited && !isSaving && !changedOnDisk && !isGone }
    /// A copy takes what wasn't edited from the archive, so it needs that too.
    var canSaveCopy: Bool { isEdited && !isSaving && !isGone }
    var canRevert: Bool { isEdited && !isSaving }

    /// Shared Delete command enablement; invocation still explains read-only or path refusals.
    func canDelete(selectionIsEmpty: Bool, archiveOwnsFocus: Bool) -> Bool {
        archiveOwnsFocus && !selectionIsEmpty && !isSaving
    }

    var changeCount: Int { operations.count }
    var summary: String { String(localized: "\(changeCount) unsaved changes") }
    /// Banner: the file on disk no longer matches what Stow opened, and somebody has to say what now: there
    /// are edits, or undone ones that can come back, or the new file can't be read.
    var showsExternalChange: Bool { changedOnDisk && !isSaving && !isGone && (isEdited || hasUndoneEdits || unreadable != nil) }
    /// The changed archive can take the place of what was read before, with nothing of anybody's lost.
    var canReadAgain: Bool { changedOnDisk && !isSaving && !isGone && !isEdited && !hasUndoneEdits }
    private var hasUndoneEdits: Bool { !isEdited && undoManager.map { $0.canUndo || $0.canRedo } ?? false }

    private var sourceEntries: [ListedEntry] {
        sourceFiles.values.flatMap { $0 }.map {
            ListedEntry(path: $0.path, isFolder: $0.isFolder, isSymlink: $0.isLink, size: $0.size, modified: sourceDates[$0.path])
        }
    }
    /// Added files' modification dates on disk, read once when they're staged.
    private var sourceDates: [String: Date] = [:]
    var pending: ArchiveListing {
        if operations.isEmpty { return base }
        if let cachedPending { return cachedPending }
        let listing = EditPlan.apply(operations, to: base, sources: sourceEntries)
        cachedPending = listing
        return listing
    }

    /// Whether the entry is a symbolic link, which has no content of its own to edit.
    func isLink(_ path: String) -> Bool {
        let listing = pending
        if cachedLinks == nil { cachedLinks = Set(listing.entries.filter(\.isSymlink).map(\.path)) }
        return cachedLinks?.contains(path) == true
    }

    /// Recognizes the conventional JAR signature metadata, which a WAR has too, without asserting it is valid.
    var hasJARSignature: Bool {
        guard format == .zip, isWAR || (name as NSString).pathExtension.lowercased() == "jar" else { return false }
        let names = Set(base.entries.compactMap { entry -> String? in
            guard !entry.isFolder, !entry.isSymlink else { return nil }
            let components = PathParts.names(in: entry.path.uppercased())
            guard components.count == 2, components[0] == "META-INF" else { return nil }
            return String(components[1])
        })
        return names.contains { name in
            let file = name as NSString
            return ["RSA", "DSA", "EC"].contains(file.pathExtension)
                && names.contains(file.deletingPathExtension + ".SF")
        }
    }

    var isWAR: Bool { (name as NSString).pathExtension.lowercased() == "war" }

    var readOnlyReason: String {
        if base.recovery != nil, base.type == "zip" {
            return String(localized: "This ZIP is damaged, so it’s read-only. Extract the files, or pack them into a new archive.")
        }
        let lower = name.lowercased()
        if base.volumes != nil || SavedArchiveDrag.isSplitPart(name) {
            return String(localized: "Split archives are read-only.")
        }
        if lower.contains(".tar.") || ["tgz", "tbz", "tbz2", "txz"].contains((lower as NSString).pathExtension) {
            return String(localized: "Compressed TAR archives are read-only in Stow for now.")
        }
        if base.type.lowercased().hasPrefix("rar") {
            return String(localized: "“\(name)” is a RAR archive, which Stow can open but not change.")
        }
        return String(localized: "“\(name)” is read-only in Stow. Extract and repack it to make changes.")
    }

    func beginExternalWrite() { externalWriteDepth += 1 }

    func endExternalWrite() { externalWriteDepth = max(0, externalWriteDepth - 1) }

    /// The comment save swapped the file in place. There are no staged content edits, so this file
    /// is the new baseline and the archive did not change out from under the session.
    func noteOwnComment(_ comment: Data?) {
        base.comment = comment
        guard let url else { return }
        identity = try? FileIdentity(of: url)
        if !isEdited { changedOnDisk = false }
        // The new file took the old one's place, and that one was being watched.
        startWatching(url)
    }

    private func startWatching(_ url: URL) {
        watcher.onChange = { [weak self] in
            guard let self, !self.isSaving, self.externalWriteDepth == 0 else { return }
            guard let current = self.url, current.standardizedFileURL == url.standardizedFileURL else { return }
            if self.identity != nil, !self.isNested, self.isGone || ArchiveFile.isGone(current) || self.renamedInPlace(current) != nil {
                self.lookForFile(after: Self.settling)
                return
            }
            guard let identity = self.identity else {
                self.markChangedOnDisk()
                return
            }
            let now = try? FileIdentity(of: current)
            if now != identity {
                if let now, now.mark != identity.mark { self.markChangedOnDisk() }
                // It may be another file, to be watched instead of the old one, or readable by then.
                self.lookForFile(after: Self.settling)
            }
        }
        watcher.onPlaceChange = { [weak self] in self?.lookForFile() }
        watcher.watch(url)
        filed = ArchivePasswordIdentity.make(url: url)
        bookmarking?.cancel()
        guard !isNested, identity != nil else { return }
        // Once the archive is on show, which needn't wait for this.
        bookmarking = Task { [weak self, create = bookmarks.createAside] in
            guard let made = await create(url), !Task.isCancelled, let self, self.url == url else { return }
            self.bookmark = made
        }
    }

    // MARK: - An archive that goes away

    /// An app that writes the archive again may move the old file aside before the new one is in its place.
    private static let settling = Duration.milliseconds(500)

    /// Has `findFile` look, on any word of the archive or when a step couldn't read it. A wait that has
    /// begun isn't cut short, or Stow would go along with the old file.
    func lookForFile(after delay: Duration = .zero) {
        guard identity != nil, !isNested else { return }
        let delay = search == nil ? delay : max(delay, Self.settling)
        search?.cancel()
        search = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.findFile()
            if !Task.isCancelled { self?.search = nil }
        }
    }

    /// Looks whether the archive is still where it was and the same file, and where it went if not.
    func findFile() async {
        guard let known = identity, !isNested, let url else { return }
        let (isThere, now) = await Self.look(at: url)
        // Stow itself may have written it meanwhile.
        guard !Task.isCancelled, self.url == url, identity == known, !isSaving, externalWriteDepth == 0 else { return }
        followMove()
        if !isThere {
            if !follow(), !isGone { isGone = true }
        } else if let now {
            if let renamed = renamedInPlace(url) {
                move(to: renamed, as: now)
            } else if isGone || changedOnDisk || now != known {
                isGone = false
                settle(at: url, as: now)
            }
        }
        // There, but not to be read just now, as on a disk that doesn't answer: that says nothing about
        // what's in it, so all stays as it is until Stow looks again.
    }

    /// Off the main thread: a server that went away can take a while to say so.
    @concurrent private static func look(at url: URL) async -> (isThere: Bool, identity: FileIdentity?) {
        ArchiveFile.isGone(url) ? (false, nil) : (true, try? FileIdentity(of: url))
    }

    /// The new name, when it's the old one to a disk (`PathParts.diskKey`), which still finds the file under that.
    private func renamedInPlace(_ url: URL) -> URL? {
        guard let name = watcher.current?.url.lastPathComponent, name != url.lastPathComponent,
              PathParts.diskKey(name) == PathParts.diskKey(url.lastPathComponent) else { return nil }
        return url.deletingLastPathComponent().appending(path: name, directoryHint: .notDirectory)
    }

    /// Goes along with an archive that was renamed or moved, if macOS says where it is and lets Stow read
    /// it there. Not into the Trash: whoever put it there is done with it.
    private func follow() -> Bool {
        if let bookmark, let place = try? bookmarks.resolve(bookmark).url {
            let isScoped = bookmarks.start(place)
            if let now = identity(followingTo: place) {
                if let followed { bookmarks.stop(followed) }
                followed = isScoped ? place : nil
                move(to: place, as: now)
                return true
            }
            if isScoped { bookmarks.stop(place) }
        }
        // In a folder Stow may read anyway.
        guard let place = watcher.current?.url, let now = identity(followingTo: place) else { return false }
        move(to: place, as: now)
        return true
    }

    /// The file at `place`, if the archive can be followed there.
    private func identity(followingTo place: URL) -> FileIdentity? {
        guard !place.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) else { return nil }
        return try? FileIdentity(of: place)
    }

    private func move(to place: URL, as now: FileIdentity) {
        isGone = false
        url = place
        name = place.lastPathComponent
        settle(at: place, as: now)
        onURLChange?(place)
    }

    /// The archive is at `url`, after it was away, moved or written again. A disk that's connected again gives
    /// its files other identifiers, so this goes by what's in the file.
    private func settle(at url: URL, as now: FileIdentity) {
        if now.mark == identity?.mark {
            identity = now
            changedOnDisk = false
        } else {
            // It may lead to the old file, wherever that is.
            bookmark = nil
            markChangedOnDisk()
        }
        startWatching(url)
        if changedOnDisk { onSettledChange?() }
    }

    /// Moved or renamed in Finder: the saved password goes along, also where the window can't, or Stow would
    /// ask for it when the archive is opened again. A file that took its place means another app replaced
    /// the archive: that one keeps the name and the password's entry.
    private func followMove() {
        guard let before = filed, let (place, file) = watcher.current, let now = before.moved(to: place), now != before else { return }
        let modified = Double(file.st_mtimespec.tv_sec) + Double(file.st_mtimespec.tv_nsec) / 1_000_000_000
        guard Int64(file.st_size) == before.size, abs(modified - before.modified) < 0.001 else { return }
        // Still there under other capitals is the same file.
        var there = stat()
        if stat(before.path, &there) == 0, (there.st_dev, there.st_ino) != (file.st_dev, file.st_ino) { return }
        ArchivePasswordVault.follow(now, from: before)
        filed = now
    }

    private func markChangedOnDisk() {
        guard !changedOnDisk else { return }
        changedOnDisk = true
        // Without edits, all that's on show stays as it is until the archive is read again.
        if isEdited { onChange?() }
    }

    func noteUnreadable(_ error: EngineError) {
        guard changedOnDisk else { return }
        unreadable = error
    }

    /// Snapshot scenes: show Save part-way through, as the progress the engine reports would.
    func showSavingForDemo(progress: Double) {
        isSaving = true
        self.progress = progress
    }

    /// Snapshot scenes: the archive changed, and what's there now can't be read.
    func revealUnreadableForDemo() {
        markChangedOnDisk()
        noteUnreadable(EngineError(.notAnArchive))
    }

    /// Sample / snapshot scenes have no real file to watch; flip the same flag the watcher would.
    func revealExternalChangeForDemo() {
        markChangedOnDisk()
    }

    func revealGoneForDemo() { isGone = true }

    @discardableResult func requireEditable() -> Bool {
        guard !isListing else { return false }
        guard format != nil else { showsReadOnly = true; return false }
        return !isSaving
    }

    func refusal(for paths: [String]) -> String? {
        rawPaths.contains { raw in
            paths.contains { Self.contains(displayedPaths[raw] ?? raw, in: $0) }
        } ? Self.rawPathReason : nil
    }

    private func accept(_ operation: EditOperation, action: String) {
        guard requireEditable() else { return }
        do {
            let next = operations + [operation]
            restore(next, to: try EditPlan.listing(after: next, of: base, sources: sourceEntries), action: action)
        } catch { message = error.message }
    }

    /// `listing` is what `next` makes of the archive, where that's known already.
    private func restore(_ next: [EditOperation], to listing: ArchiveListing? = nil, action: String,
                         select: (() -> Void)? = nil, undoSelection: (() -> Void)? = nil) {
        let previous = operations
        let manager = undoManager
        let grouping = manager != nil && manager?.isUndoing == false && manager?.isRedoing == false
        if grouping { manager?.beginUndoGrouping() }
        manager?.registerUndo(withTarget: self) { session in
            MainActor.assumeIsolated { session.restore(previous, action: action, select: undoSelection, undoSelection: select) }
        }
        manager?.setActionName(action)
        cachedPending = listing
        operations = next
        onChange?()
        select?()
        if grouping { manager?.endUndoGrouping() }
    }

    enum ImportResolution { case keepBoth, replace, cancel }

    private struct StagedSource {
        let url: URL
        let files: [PackFile]
        let scoped: Bool

        func releaseScope() {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    private static func nameKey(_ name: String) -> String { PathParts.diskKey(name) }

    private func importRoots(in folder: String) -> [String: Set<String>] {
        let prefix = folder.isEmpty ? "" : folder + "/"
        var roots: [String: Set<String>] = [:]
        for entry in pending.entries {
            guard let inside = folder.isEmpty ? entry.path[...] : PathParts.rest(of: entry.path, after: folder),
                  let name = PathParts.first(of: inside) else { continue }
            roots[Self.nameKey(String(name)), default: []].insert(prefix + name)
        }
        return roots
    }

    /// What the collision prompt says (#367): the incoming names that collide, once each; the
    /// names Keep Both will give them (the same numbering `add` uses); whether Replace swaps out a
    /// whole folder; and, for a single clash, the item in the archive and the one coming in.
    struct ImportConflicts {
        struct Existing {
            let isFolder: Bool
            let size: Int64
            let modified: Date
            /// Everything inside, for a folder.
            let itemCount: Int
        }

        var names: [String] = []
        var keptNames: [String] = []
        var replacesFolder = false
        var hasRepeatedInputs = false
        var existing: Existing?
        var incoming: URL?
    }

    func importConflicts(_ urls: [URL], into folder: String) -> ImportConflicts {
        let roots = importRoots(in: folder)
        let incomingNames = urls.map { Self.nameKey($0.lastPathComponent) }
        let reserved = Set(incomingNames)
        var taking = Set(roots.keys), reported = Set<String>()
        var result = ImportConflicts(hasRepeatedInputs: reserved.count != incomingNames.count)
        var clashing: [(url: URL, key: String)] = []
        for (url, key) in zip(urls, incomingNames) {
            guard taking.contains(key) else { taking.insert(key); continue }
            clashing.append((url, key))
            if reported.insert(key).inserted { result.names.append(url.lastPathComponent) }
            let isFolder = Placement.isPlainFolder(url)
            var attempt = 2
            var name = PathParts.numbered(url.lastPathComponent, attempt, isFolder: isFolder)
            while taking.contains(Self.nameKey(name)) || reserved.contains(Self.nameKey(name)) {
                attempt += 1
                name = PathParts.numbered(url.lastPathComponent, attempt, isFolder: isFolder)
            }
            taking.insert(Self.nameKey(name))
            result.keptNames.append(name)
            if let matches = roots[key], pending.entries.contains(where: { matches.contains($0.path) && $0.isFolder && !$0.isSymlink }) {
                result.replacesFolder = true
            }
        }
        if clashing.count == 1, let clash = clashing.first, let path = roots[clash.key]?.first {
            let inside = pending.entries.filter { $0.path != path && Self.contains($0.path, in: path) }
            let entry = pending.entries.first { $0.path == path }
            if entry != nil || !inside.isEmpty {
                let newestInside: Date = inside.compactMap(\.modified).max() ?? .distantPast
                let modified: Date = entry?.modified ?? newestInside
                result.existing = .init(isFolder: entry?.isFolder ?? true, size: entry?.size ?? 0,
                                        modified: modified, itemCount: inside.count)
            }
            result.incoming = clash.url
        }
        return result
    }

    func importHasConflicts(_ urls: [URL], into folder: String) -> Bool {
        var names = Set(importRoots(in: folder).keys)
        return urls.map { Self.nameKey($0.lastPathComponent) }.filter { !names.insert($0).inserted }.count > 0
    }

    /// A batch uses the supplied order. Explicitly selected ancestor and descendant sources
    /// each get a top-level entry; Replace keeps the last source for each equivalent name.
    @discardableResult
    func add(_ urls: [URL], into folder: String, resolving resolution: ImportResolution = .keepBoth,
             select: ((Set<String>) -> Void)? = nil, undoSelection: (() -> Void)? = nil) -> Bool {
        guard resolution != .cancel, !Task.isCancelled, requireEditable(), !urls.isEmpty else { return false }
        let prefix = folder.isEmpty ? "" : folder + "/"
        guard folder.isEmpty || pending.entries.contains(where: {
            $0.path == folder ? $0.isFolder && !$0.isSymlink : Self.contains($0.path, in: folder)
        }) else { return false }

        let roots = importRoots(in: folder)
        var taking = Set(roots.keys)
        let incomingNames = urls.map { Self.nameKey($0.lastPathComponent) }
        let reserved = Set(incomingNames)
        let lastIndex = Dictionary(zip(incomingNames, urls.indices), uniquingKeysWith: { _, later in later })
        var replaced = Set<String>()
        var items: [EditOperation.ImportItem] = []
        var prepared: [String: StagedSource] = [:]
        defer { prepared.values.forEach { $0.releaseScope() } }

        for (index, url) in urls.enumerated() {
            guard !Task.isCancelled else { return false }
            let original = url.lastPathComponent
            var name = original
            let source = UUID().uuidString
            guard let candidate = prepare(url, named: source) else { return false }
            if resolution == .replace {
                guard index == lastIndex[incomingNames[index]] else {
                    candidate.releaseScope()
                    continue
                }
                replaced.formUnion(roots[incomingNames[index]] ?? [])
            } else if taking.contains(incomingNames[index]) {
                let isFolder = Placement.isPlainFolder(url)
                var attempt = 2
                name = PathParts.numbered(original, attempt, isFolder: isFolder)
                while taking.contains(Self.nameKey(name)) || reserved.contains(Self.nameKey(name)) {
                    attempt += 1
                    name = PathParts.numbered(original, attempt, isFolder: isFolder)
                }
            }
            taking.insert(Self.nameKey(name))
            items.append(.init(name: name, source: source))
            prepared[source] = candidate
        }

        let paths = Set(items.map { prefix + $0.name })
        let operation = EditOperation.importItems(destinationFolder: folder, items: items, replacing: replaced.sorted())
        guard commit(operation, sources: prepared, action: String(localized: "Add \(items.count) Items"),
                     select: { select?(paths) }, undoSelection: undoSelection) else { return false }
        prepared.removeAll()
        return true
    }

    private func prepare(_ url: URL, named name: String) -> StagedSource? {
        let scoped = url.startAccessingSecurityScopedResource()
        if let files = PackRequest.collectForEditing(url, named: name) {
            return StagedSource(url: url, files: files, scoped: scoped)
        }
        if scoped { url.stopAccessingSecurityScopedResource() }
        message = String(localized: "“\(url.lastPathComponent)” couldn’t be read. Choose the file again.")
        return nil
    }

    /// Transfers ownership of the prepared scopes only after the complete plan validates.
    private func commit(_ operation: EditOperation, sources: [String: StagedSource], action: String,
                        select: (() -> Void)? = nil, undoSelection: (() -> Void)? = nil) -> Bool {
        guard !Task.isCancelled, format != nil else { return false }
        do {
            try stage(operations + [operation], sources: sources, action: action, select: select, undoSelection: undoSelection)
            return true
        } catch {
            message = error.message
            return false
        }
    }

    private func stage(_ next: [EditOperation], sources: [String: StagedSource], action: String,
                       select: (() -> Void)? = nil, undoSelection: (() -> Void)? = nil) throws(EngineError) {
        guard format != nil else { throw EngineError(.failed, readOnlyReason) }
        let (entries, dates) = Self.listed(sources.values.flatMap(\.files))
        let listing = try EditPlan.listing(after: next, of: base, sources: sourceEntries + entries)
        for (name, source) in sources {
            staged[name] = source.url
            sourceFiles[name] = source.files
            if source.scoped { scoped.append(source.url) }
        }
        sourceDates.merge(dates) { _, new in new }
        restore(next, to: listing, action: action, select: select, undoSelection: undoSelection)
    }

    private static func listed(_ files: [PackFile]) -> (entries: [ListedEntry], dates: [String: Date]) {
        var dates: [String: Date] = [:]
        let entries = files.map { file in
            let modified = try? file.source?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            dates[file.path] = modified
            return ListedEntry(path: file.path, isFolder: file.isFolder, isSymlink: file.isLink, size: file.size, modified: modified)
        }
        return (entries, dates)
    }

    // MARK: - Saves from other apps (#449)

    /// Stages a file saved in another app as the entry's content: one Undo step, without a message of
    /// its own when it can't. The file must stay as it is for as long as Undo can reach it. An earlier
    /// save out of `own` that nothing else has built on makes way, so a file counts as one change
    /// however often it's saved; Undo still goes back to it.
    func stageSave(_ url: URL, of path: String, superseding own: Set<URL>) throws(EngineError) {
        let (item, source) = try prepareSave(url)
        var next = operations
        let last = next.lastIndex {
            if case let .replace(target, item) = $0 { target == path && staged[item].map(own.contains) == true } else { false }
        }
        if let last, !next[(last + 1)...].contains(where: { $0.concerns(path) }) { next.remove(at: last) }
        next.append(.replace(path: path, item: item))
        try stage(next, sources: [item: source],
                  action: String(localized: "Edit “\(ArchiveEntry.name(of: path))”"))
    }

    /// Stages it as a new entry in `folder`, or in what's left of that. Returns the entry's path.
    func stageBeside(_ url: URL, named original: String, in folder: String) throws(EngineError) -> String {
        let (item, source) = try prepareSave(url)
        let folder = Self.nearestExistingParent(folder, in: pending)
        let name = nameBeside(original, in: folder)
        try stage(operations + [.importItems(destinationFolder: folder, items: [.init(name: name, source: item)], replacing: [])],
                  sources: [item: source], action: String(localized: "Add “\(name)”"))
        return folder.isEmpty ? name : folder + "/" + name
    }

    /// The name `stageBeside` gives the entry: `original`, numbered when it's taken.
    func nameBeside(_ original: String, in folder: String) -> String {
        let taken = Set(importRoots(in: Self.nearestExistingParent(folder, in: pending)).keys)
        var name = original, attempt = 1
        while taken.contains(Self.nameKey(name)) {
            attempt += 1
            name = PathParts.numbered(original, attempt, isFolder: false)
        }
        return name
    }

    /// Puts `url` in the place of a staged file without an Undo step of its own: Undo then goes back
    /// to what was there before `old`.
    func amendStaged(_ old: URL, with url: URL) throws(EngineError) {
        let (name, source) = try prepareSave(url)
        guard let item = staged.first(where: { $0.value == old })?.key else {
            throw EngineError(.failed, String(localized: "An edit refers to an entry that no longer exists."))
        }
        let files = source.files.map { file in
            var file = file
            file.path = item + (PathParts.rest(of: file.path, after: name) ?? "")
            return file
        }
        staged[item] = url
        sourceFiles[item] = files
        sourceDates.merge(Self.listed(files).dates) { _, new in new }
        cachedPending = nil
        amendments += 1
        onChange?()
    }

    private func prepareSave(_ url: URL) throws(EngineError) -> (item: String, source: StagedSource) {
        guard format != nil, !isListing, !isSaving else { throw EngineError(.cancelled) }
        let item = UUID().uuidString
        guard let files = PackRequest.collectForEditing(url, named: item) else {
            throw EngineError(.failed, String(localized: "“\(url.lastPathComponent)” couldn’t be read. Choose the file again."))
        }
        return (item, StagedSource(url: url, files: files, scoped: false))
    }

    func delete(_ paths: [String]) {
        guard requireEditable(), !paths.isEmpty else { return }
        let selected = Set(paths)
        let roots = paths.filter { !PathParts.isInside($0, anyOf: selected) }
        if let reason = refusal(for: roots) { message = reason; return }
        let action = roots.count == 1 ? String(localized: "Delete “\((roots[0] as NSString).lastPathComponent)”") : String(localized: "Delete \(roots.count) Items")
        accept(.delete(paths: roots), action: action)
    }

    func rename(_ path: String, to newName: String) {
        guard requireEditable(), let target = target(renaming: path, to: newName), target != path else { return }
        accept(.rename(from: path, to: target), action: String(localized: "Rename"))
    }

    /// Where the item is under its new name, or nil with a word to the window when it can't have that.
    private func target(renaming path: String, to newName: String) -> String? {
        if let reason = refusal(for: [path]) ?? MovePlan.problem(with: newName) { message = reason; return nil }
        let target = MovePlan.path(of: newName, in: ArchiveEntry.parent(of: path))
        guard target != path else { return path }
        // The item's own name doesn't stand in the way of writing it with other capitals.
        let key = Self.nameKey(target)
        guard !pending.entries.contains(where: { $0.path != path && Self.nameKey($0.path) == key }) else {
            message = String(localized: "That name is already taken."); return nil
        }
        return target
    }

    // MARK: - Moving and grouping (#564)

    /// Where `paths` would go in `folder`, or nil with a word to the window when they can't.
    func movePlan(_ paths: [String], into folder: String) -> MovePlan? {
        guard requireEditable(), !paths.isEmpty else { return nil }
        let paths = withoutCompanions(paths)
        if let reason = refusal(for: paths) ?? refusal(into: folder) { message = reason; return nil }
        let folders = allFolders
        let plan = MovePlan(paths, into: folder, among: importRoots(in: folder)) {
            folders.contains($0) && !ArchiveEntry.isPackageName(PathParts.name(of: $0))
        }
        if let reason = plan.intoItselfMessage { message = reason; return nil }
        return plan.isPossible ? plan : nil
    }

    /// Whether replacing takes a folder away, with everything in it.
    func replacesFolder(_ plan: MovePlan) -> Bool {
        let taken = Set(plan.clashes.flatMap(\.existing))
        return pending.entries.contains { PathParts.isInside($0.path, anyOf: taken) || ($0.isFolder && taken.contains($0.path)) }
    }

    /// One step, whatever there is to move.
    @discardableResult
    func move(_ plan: MovePlan, replacing: Bool = false, select: ((Set<String>) -> Void)? = nil,
              undoSelection: (() -> Void)? = nil) -> Bool {
        guard requireEditable(), plan.isPossible, !replacing || plan.canReplace else { return false }
        let (moves, replaced) = plan.moves(replacing: replacing)
        let paths = Set(moves.map(\.to))
        return commit(.arrange(.init(moves: moves, replacing: replaced)), sources: [:], action: MovePlan.title(for: plan.items),
                      select: { select?(paths) }, undoSelection: undoSelection)
    }

    /// Makes an empty folder in `folder`, and takes `paths` into it: one step. Returns where it is.
    func makeFolder(in folder: String, holding paths: [String] = [], select: ((String) -> Void)? = nil,
                    undoSelection: (() -> Void)? = nil) -> String? {
        guard requireEditable() else { return nil }
        let items = withoutCompanions(paths)
        if let reason = refusal(for: items) ?? refusal(into: folder) { message = reason; return nil }
        let path = MovePlan.path(of: MovePlan.newFolderName(among: Set(importRoots(in: folder).keys)), in: folder)
        // Items from several folders can share a name; in an empty folder nothing else is in their way.
        let folders = allFolders
        let moves = MovePlan(items, into: path, among: [:]) {
            folders.contains($0) && !ArchiveEntry.isPackageName(PathParts.name(of: $0))
        }.moves(replacing: false).moves
        let item = UUID().uuidString
        do {
            let source = try MadeFolder.make()
            madeFolders[item] = source
            // Without a revision: nobody can have changed it, and it's put back when it's gone.
            let files = [PackFile(path: item, size: 0, isFolder: true, source: source)]
            guard commit(.arrange(.init(folder: .init(path: path, source: item), moves: moves)),
                         sources: [item: StagedSource(url: source, files: files, scoped: false)],
                         action: items.isEmpty ? String(localized: "New Folder") : String(localized: "New Folder with Selection"),
                         select: { [weak self] in if let made = self?.madeFolder { select?(made) } }, undoSelection: undoSelection) else { return nil }
        } catch {
            message = error.localizedDescription
            return nil
        }
        return path
    }

    /// The folder the last step made.
    var madeFolder: String? { if case let .arrange(last)? = operations.last { last.folder?.path } else { nil } }

    /// Gives the folder made a moment ago its name. That belongs to making it: Undo takes both back at once.
    func nameMadeFolder(_ path: String, to newName: String) {
        guard case var .arrange(last)? = operations.last, last.folder?.path == path else { return rename(path, to: newName) }
        guard requireEditable(), let target = target(renaming: path, to: newName), target != path else { return }
        last.folder?.path = target
        last.moves = last.moves.map { .init(from: $0.from, to: target + (PathParts.rest(of: $0.to, after: path) ?? "")) }
        do {
            let next = Array(operations.dropLast()) + [.arrange(last)]
            let listing = try EditPlan.listing(after: next, of: base, sources: sourceEntries)
            cachedPending = listing
            operations = next
            onChange?()
        } catch { message = EngineError(error).message }
    }

    /// The outermost of them, without the Finder details of others there: those go along anyway.
    private func withoutCompanions(_ paths: [String]) -> [String] {
        let companions = Set(paths.flatMap(EditPlan.companions))
        return MovePlan.outermost(paths.filter { !companions.contains($0) })
    }

    /// Why nothing can go into `folder`; nil for the top of the archive and for a folder in it.
    private func refusal(into folder: String) -> String? {
        if folder.isEmpty { return nil }
        // Its name in the archive isn't the one Stow shows: what went there would be in another folder.
        if !folder.utf8.allSatisfy({ $0 < 0x80 }),
           rawPaths.contains(where: { Self.contains(displayedPaths[$0] ?? $0, in: folder) }) { return Self.rawPathReason }
        let isFolder = pending.entries.contains {
            $0.path == folder ? $0.isFolder && !$0.isSymlink : Self.contains($0.path, in: folder)
        }
        return isFolder ? nil : String(localized: "An edit refers to an entry that no longer exists.")
    }

    /// Every folder, also those the archive has no entry for, only files in them.
    private var allFolders: Set<String> {
        var folders = Set<String>()
        for entry in pending.entries {
            if entry.isFolder { folders.insert(entry.path) }
            var folder = PathParts.folder(of: entry.path)
            while !folder.isEmpty, folders.insert(folder).inserted { folder = PathParts.folder(of: folder) }
        }
        return folders
    }

    func replace(_ path: String, with url: URL) {
        guard requireEditable() else { return }
        let item = UUID().uuidString
        guard let source = prepare(url, named: item) else { return }
        if !commit(.replace(path: path, item: item), sources: [item: source], action: String(localized: "Replace")) {
            source.releaseScope()
        }
    }

    func revert() {
        guard !isSaving, isEdited else { return }
        restore([], action: String(localized: "Revert"))
    }

    func discardChanges() {
        guard !isSaving else { return }
        let settled = onSettle?(.discarded)
        defer { settled?() }
        cachedPending = nil
        operations = []
        undoManager?.removeAllActions(withTarget: self)
        staged = [:]; sourceFiles = [:]; sourceDates = [:]
        removeTransferDirectories()
        for url in scoped { url.stopAccessingSecurityScopedResource() }
        scoped = []
        onChange?()
    }

    /// The files to add, looked at again (#565): one that's gone stops it, and one that changed is asked about.
    /// What people agree to goes in as it's found a moment later, or a log would never get in.
    private func reviewedItems(present: @escaping InputChanges.Present) async throws(EngineError)
        -> (items: [TreeStream.Item], changed: [String: PackFile]) {
        let files = filesToAdd()
        let advice = String(localized: "Put back what you added, or undo adding it, then try again.")
        switch await InputChanges.review(files, advice: advice, present: present) {
        case .stays: throw EngineError(.cancelled)
        case .lost(let what): throw EngineError(.failed, what)
        case .goesOn(let changed):
            let now = Dictionary(changed.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
            let items = files.compactMap { file -> TreeStream.Item? in
                guard let source = file.source else { return nil }
                var expected = file.revision
                if now[file.path] != nil { expected?.content = nil }
                return TreeStream.Item(source: source, path: file.path, expected: expected)
            }
            return (items, now)
        }
    }

    private func itemsToSave(present: @escaping InputChanges.Present) async -> [TreeStream.Item]? {
        do {
            let (items, changed) = try await reviewedItems(present: present)
            if !changed.isEmpty {
                for item in sourceFiles.keys { sourceFiles[item] = sourceFiles[item]?.map { changed[$0.path] ?? $0 } }
                sourceDates.merge(Self.listed(Array(changed.values)).dates) { _, new in new }
                cachedPending = nil
                amendments += 1
                onChange?()
            }
            return items
        } catch {
            if error.failure != .cancelled { message = error.message }
            return nil
        }
    }

    private func filesToAdd() -> [PackFile] {
        let referenced = Set(operations.flatMap { operation -> [String] in
            switch operation {
            case let .add(_, items): items
            case let .importItems(_, items, _): items.map(\.source)
            case let .replace(_, item): [item]
            case let .arrange(arrangement): [arrangement.folder?.source].compactMap(\.self)
            default: []
            }
        })
        MadeFolder.restore(madeFolders.filter { referenced.contains($0.key) }.values)
        return sourceFiles.filter { referenced.contains($0.key) }.values.flatMap { $0 }
    }

    private func clearAfterSuccessfulWrite(listing: ArchiveListing, at url: URL) {
        let settled = onSettle?(.saved)
        base = listing
        // It leads to the archive this is a copy of.
        if self.url != url { bookmark = nil }
        self.url = url
        name = url.lastPathComponent
        identity = try? FileIdentity(of: url)
        changedOnDisk = false
        cachedPending = nil
        operations = []
        undoManager?.removeAllActions(withTarget: self)
        staged = [:]; sourceFiles = [:]; sourceDates = [:]
        removeTransferDirectories()
        for scopedURL in scoped { scopedURL.stopAccessingSecurityScopedResource() }
        scoped = []
        startWatching(url)
        settled?()
        onChange?()
        onURLChange?(url)
    }

    /// `asksAgain`: a refused password is left to the caller (`refusedPassword`), without a message.
    func save(password: String?, asksAgain: Bool = false, present: @escaping InputChanges.Present = Prompts.present) async -> Bool {
        refusedPassword = false
        guard requireEditable(), isEdited, let url else { return false }
        if isGone {
            message = EngineError(.fileGone).message
            return false
        }
        if changedOnDisk {
            message = String(localized: "The archive changed on disk. Reload it or save a copy.")
            return false
        }
        guard identity != nil else {
            message = String(localized: "The archive changed on disk. Reload it or save a copy.")
            changedOnDisk = true
            onChange?()
            return false
        }
        let file = ArchiveSaver.file(at: url)
        if ArchiveSaver.needsFolder(of: file) {
            let parent = file.deletingLastPathComponent()
            guard await FolderAccess.shared.writableFolder(
                parent,
                for: .explained(String(localized: "Stow needs access to this folder to save your changes."))
            ) != nil else { return false }
        }
        progress = 0
        isSaving = true
        defer { isSaving = false }
        guard let items = await itemsToSave(present: present) else { return false }
        do {
            let listing = try await ArchiveSaver.save(archive: url, operations: operations, items: items,
                password: password, encryptNewItems: true, identity: identity) { [weak self] fraction in
                    Task { @MainActor in self?.progress = fraction }
                }
            clearAfterSuccessfulWrite(listing: listing, at: url)
            return true
        } catch {
            if error.failure == .changedOnDisk {
                changedOnDisk = true
                message = String(localized: "The archive changed on disk. Reload it or save a copy.")
                onChange?()
            } else if asksAgain, error.needsPassword {
                refusedPassword = true
            } else {
                if error.failure != .cancelled {
                    var failure = Failure(error, .pack, name: url.lastPathComponent)
                    // Retry stays on Save, with the staged plan intact.
                    failure.action = nil
                    _ = await Prompts.explain(failure, in: .editing)
                }
            }
            lookForFile()
            return false
        }
    }

    /// The archive as it is on disk now, and which file that was.
    struct Reading {
        let listing: ArchiveListing
        let identity: FileIdentity?
    }

    func read(password: String?) async throws(EngineError) -> Reading {
        guard let url else { throw EngineError(.cancelled) }
        let identity = await Self.look(at: url).identity
        // One that opened damaged may still be: another download may have got further.
        let listing = try await ArchiveEngine.shared.list(url, password: password, recovering: base.recovery != nil)
        return Reading(listing: listing, identity: identity)
    }

    /// The same for a window that does it by itself. Nil while the file is still being written or can't be
    /// reached: Stow looks again, or on the next word of it.
    func readSettled(password: String?) async throws(EngineError) -> Reading? {
        guard let url, let before = await Self.look(at: url).identity else { return nil }
        let result: Result<Reading, EngineError>
        do { result = .success(try await read(password: password)) } catch { result = .failure(error) }
        guard let now = await Self.look(at: url).identity else { return nil }
        guard now == before else {
            lookForFile(after: Self.settling)
            return nil
        }
        return Reading(listing: try result.get().listing, identity: before)
    }

    /// Discards staged edits and reloads the archive from disk.
    @discardableResult func reload(password: String?) async -> Bool {
        guard !isSaving else { return false }
        do {
            adopt(try await read(password: password))
            return true
        } catch {
            message = error.message
            return false
        }
    }

    /// `reading` takes the place of what was read before, and of staged edits. Without `refreshing`, a
    /// caller that shows it itself hears only of edits that went.
    func adopt(_ reading: Reading, refreshing: Bool = true) {
        guard !isSaving, let url else { return }
        let settled = onSettle?(.reloaded), wasEdited = isEdited
        base = reading.listing
        rawPaths = base.entries.filter { $0.rawPath != nil }.map(\.path)
        // It may be another kind of archive under the same name.
        if !isNested { format = EditableFormat(listing: base, fileName: name) }
        identity = reading.identity
        isGone = false
        changedOnDisk = false
        cachedPending = nil
        operations = []
        undoManager?.removeAllActions(withTarget: self)
        staged = [:]; sourceFiles = [:]; sourceDates = [:]
        removeTransferDirectories()
        for scopedURL in scoped { scopedURL.stopAccessingSecurityScopedResource() }
        scoped = []
        startWatching(url)
        if refreshing || wasEdited { onChange?() }
        // After `onChange`, which moves renamed entries back.
        settled?()
        // Nobody watched the file between reading and now.
        lookForFile(after: Self.settling)
    }

    /// Writes the pending edits to a new file; the original is left byte-identical. `replacing`: people
    /// agreed to replace a file that's already there.
    @discardableResult func saveCopy(to destination: URL, password: String?, asksAgain: Bool = false,
                                     replacing: Bool = false, present: @escaping InputChanges.Present = Prompts.present) async -> Bool {
        refusedPassword = false
        guard requireEditable(), isEdited, let url else { return false }
        if isGone {
            message = EngineError(.fileGone).message
            return false
        }
        progress = 0
        isSaving = true
        defer { isSaving = false }
        guard let items = await itemsToSave(present: present) else { return false }
        do {
            let listing = try await ArchiveSaver.saveCopy(
                from: url, to: destination, operations: operations, items: items,
                password: password, encryptNewItems: true, identity: identity,
                ignoreIdentity: changedOnDisk, replacing: replacing
            ) { [weak self] fraction in
                Task { @MainActor in self?.progress = fraction }
            }
            clearAfterSuccessfulWrite(listing: listing, at: destination)
            return true
        } catch {
            if asksAgain, error.needsPassword { refusedPassword = true } else { message = error.message }
            return false
        }
    }

    /// Renames the archive file itself (including on SMB/NAS once the parent folder is writable).
    @discardableResult func renameArchive(to newName: String) async -> Bool {
        guard !isListing else { return false }
        guard !isSaving, let url else { return false }
        if isGone {
            message = EngineError(.fileGone).message
            return false
        }
        let parent = url.deletingLastPathComponent()
        guard await FolderAccess.shared.writableFolder(
            parent,
            for: .explained(String(localized: "Stow needs access to this folder to rename the archive."))
        ) != nil else { return false }
        let before = ArchivePasswordIdentity.make(url: url)
        do {
            let destination = try ArchiveSaver.renameArchive(at: url, to: newName)
            if let before { ArchivePasswordVault.follow(destination, from: before) }
            self.url = destination
            name = destination.lastPathComponent
            identity = try? FileIdentity(of: destination)
            startWatching(destination)
            onChange?()
            onURLChange?(destination)
            return true
        } catch {
            message = EngineError(error).message
            return false
        }
    }

    /// What the last step that had to do with an entry did to it. An entry's path before that step doesn't matter.
    func state(for path: String) -> String? {
        for (index, operation) in operations.enumerated().reversed() {
            switch operation {
            case let .add(folder, items):
                if items.contains(where: { Self.contains(path, in: MovePlan.path(of: $0, in: folder)) }) { return String(localized: "New") }
            case let .importItems(folder, items, replacing):
                for item in items {
                    let root = MovePlan.path(of: item.name, in: folder)
                    guard Self.contains(path, in: root) else { continue }
                    let replaced = replacing.contains { Self.nameKey($0) == Self.nameKey(root) }
                    return replaced ? String(localized: "Replaced") : String(localized: "New")
                }
            case let .rename(_, to):
                if Self.contains(path, in: to) { return String(localized: "Renamed") }
            case let .arrange(arrangement):
                if arrangement.folder?.path == path { return String(localized: "New") }
                // Back where the saved archive has it, it hasn't moved; it can still be new.
                if wayBack(from: index).target(of: path) != nil, originalPath(for: path) != path { return String(localized: "Moved") }
            case let .replace(target, _):
                if path == target { return String(localized: "Replaced") }
            case .delete: break
            }
        }
        return nil
    }

    /// Where entries were before the arrangement at `index`, their Finder details with them.
    private func wayBack(from index: Int) -> PathMoves {
        if let known = returns[index] { return known }
        guard case let .arrange(arrangement) = operations[index] else { return PathMoves([]) }
        let way = PathMoves(arrangement.moves.flatMap { move in
            zip([move.to] + EditPlan.companions(of: move.to), [move.from] + EditPlan.companions(of: move.from)).map { (from: $0, to: $1) }
        })
        returns[index] = way
        return way
    }

    func source(for path: String) -> URL? {
        var current = path
        for (index, operation) in operations.enumerated().reversed() {
            switch operation {
            case let .rename(from, to): if let rest = PathParts.rest(of: current, after: to) { current = from + rest }
            case let .arrange(arrangement):
                if let folder = arrangement.folder, current == folder.path { return staged[folder.source] }
                if let before = wayBack(from: index).target(of: current) { current = before }
                else if arrangement.replacing.contains(where: { Self.contains(current, in: $0) }) { return nil }
            case let .replace(target, item): if current == target { return staged[item] }
            case let .importItems(folder, items, replacing):
                for item in items {
                    let root = folder.isEmpty ? item.name : folder + "/" + item.name
                    if Self.contains(current, in: root), let source = staged[item.source] {
                        return PathParts.path(of: current, inside: root).map { source.appending(path: $0) } ?? source
                    }
                }
                if replacing.contains(where: { Self.contains(current, in: $0) }) { return nil }
            case let .delete(paths):
                if paths.contains(where: { Self.contains(current, in: $0) }) { return nil }
            case let .add(folder, items):
                for item in items {
                    let root = folder.isEmpty ? item : folder + "/" + item
                    if Self.contains(current, in: root), let source = staged[item] {
                        return PathParts.path(of: current, inside: root).map { source.appending(path: $0) } ?? source
                    }
                }
            }
        }
        return nil
    }

    func originalPath(for path: String) -> String {
        operations.enumerated().reversed().reduce(path) { path, step in
            switch step.element {
            case let .rename(from, to):
                // The item, or its Finder details, which went along.
                let moved = zip([to] + EditPlan.companions(of: to), [from] + EditPlan.companions(of: from))
                return moved.lazy.compactMap { now, before in PathParts.rest(of: path, after: now).map { before + $0 } }.first ?? path
            case .arrange: return wayBack(from: step.offset)(path)
            default: return path
            }
        }
    }

    nonisolated static func contains(_ path: String, in root: String) -> Bool { PathParts.contains(path, in: root) }
    nonisolated static func map(path: String, through operations: [EditOperation]) -> String { mapping(through: operations)(path) }

    /// Where paths are after `operations`: made once, for however many there are.
    nonisolated static func mapping(through operations: [EditOperation]) -> (String) -> String {
        let steps = operations.compactMap { operation -> PathMoves? in
            switch operation {
            case let .rename(from, to): PathMoves([(from: from, to: to)])
            case let .arrange(arrangement): PathMoves(arrangement.moves)
            default: nil
            }
        }
        return { path in steps.reduce(path) { $1($0) } }
    }
    nonisolated static func nearestExistingParent(_ path: String, in listing: ArchiveListing) -> String {
        var result = path
        while !result.isEmpty {
            if listing.entries.contains(where: { contains($0.path, in: result) }) { return result }
            result = ArchiveEntry.parent(of: result)
        }
        return ""
    }
    nonisolated enum CloseDecision { case save, discard, cancel }
    nonisolated static func canClose(_ decision: CloseDecision, saved: Bool) -> Bool {
        switch decision { case .save: saved; case .discard: true; case .cancel: false }
    }
}

extension EditOperation {
    /// Takes what this moved back to where it was; nil when nothing moved.
    nonisolated var movingBack: EditOperation? {
        switch self {
        case let .rename(from, to): .rename(from: to, to: from)
        case let .arrange(arrangement): .arrange(.init(moves: arrangement.moves.map { .init(from: $0.to, to: $0.from) }))
        default: nil
        }
    }
}

private extension EditOperation {
    /// Whether it changes what's at `path`, or where that is.
    func concerns(_ path: String) -> Bool {
        func touches(_ other: String) -> Bool { EditSession.contains(path, in: other) || EditSession.contains(other, in: path) }
        return switch self {
        case let .importItems(folder, items, replacing):
            replacing.contains(where: touches) || items.contains { touches(folder.isEmpty ? $0.name : folder + "/" + $0.name) }
        case let .add(folder, items): items.contains { touches(folder.isEmpty ? $0 : folder + "/" + $0) }
        case let .replace(target, _): touches(target)
        case let .delete(paths): paths.contains(where: touches)
        case let .rename(from, to): touches(from) || touches(to)
        case let .arrange(arrangement):
            arrangement.folder.map { touches($0.path) } == true || arrangement.replacing.contains(where: touches)
                || arrangement.moves.contains { touches($0.from) || touches($0.to) }
        }
    }
}
