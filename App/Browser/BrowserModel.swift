import AppKit
import SwiftUI

@Observable
final class BrowserModel {
    nonisolated enum ViewMode: String, CaseIterable, Identifiable, Sendable {
        case grid, list, columns
        var id: Self { self }
    }

    enum Direction { case up, down, left, right }

    struct Activity: Equatable {
        typealias Phase = ActivityPhase
        let step: NextStep
        let itemCount: Int
        var phase: Phase
        /// What a finished extraction put on disk, for Show in Finder.
        var placed: [URL] = []
        /// Overrides the step's own done wording ("Updated in Applications", "2 fonts installed · 1 already there").
        var title: String?
        /// The one thing being worked on, when there is one ("Harbor Prototype"): the running
        /// capsule names it instead of counting "1 item".
        var name: String?

        var doneTitle: String {
            if let title { return title }
            guard step == .extract, let folder = placed.first?.deletingLastPathComponent() else {
                return step.doneTitle
            }
            return String(localized: "Extracted to \(FileManager.default.displayName(atPath: folder.path))")
        }
    }

    /// One archive in the chain being browsed: the one opened, then any opened inside it.
    @Observable
    final class Level: Identifiable {
        let id = UUID()
        var archive: Archive
        var savedArchive: Archive
        var password: String?
        let edits: EditSession
        /// Where this archive sits in the level above; nil for the archive that was opened.
        fileprivate(set) var entryPath: String?
        /// Folders open in place in the list (#450), by path. They belong to this window's archive:
        /// Browser and Glance share them, and going elsewhere and back keeps them. A path an edit
        /// takes away stays, so Undo brings the folder back open; until then it matches nothing.
        fileprivate(set) var expanded: Set<ArchiveEntry.ID> = []
        fileprivate(set) var search: SearchIndex {
            didSet { indexTask?.cancel(); indexTask = nil }
        }
        fileprivate var indexTask: Task<Void, Never>?
        isolated deinit { indexTask?.cancel() }
        fileprivate(set) var indexed = 0
        /// The archives inside this one, read the first time someone searches (#21).
        fileprivate(set) var nested: NestedSearch?
        fileprivate var nestedTask: Task<Void, Never>?

        init(archive: Archive, password: String? = nil, entryPath: String? = nil) {
            self.archive = archive
            savedArchive = archive
            let base = archive.source?.listing ?? ArchiveListing(type: archive.format == .sevenZip ? "7z" : archive.format.rawValue, entries: (archive.entries + archive.index.helpers).map { ListedEntry(path: $0.path, isFolder: $0.isFolder, size: $0.size, packedSize: $0.packedSize, modified: $0.modified) })
            edits = EditSession(base: base, url: archive.source?.url, name: archive.name, nested: entryPath != nil)
            self.password = password
            self.entryPath = entryPath
            search = SearchIndex(total: archive.index.count + archive.index.helpers.count)
        }
    }

    /// A place in the history and the Browser state to resume there.
    struct Location {
        let levels: [Level]
        var folder: String
        var query = ""
        // Folder visits without an explicit selection retain the Finder-style child fallback.
        var selection: Set<ArchiveEntry.ID>?
        var scrollAnchor: ArchiveEntry.ID?

        func isSamePlace(as other: Location) -> Bool {
            folder == other.folder && levels.map(\.id) == other.levels.map(\.id)
        }
    }

    /// Archives inside archives open up to this deep — enough for real nesting, not for a zip quine.
    static let maxDepth = 8

    private(set) var levels: [Level] {
        didSet { updateRepresentedURL() }
    }
    var folder = "" { didSet { if folder != oldValue { refresh() } } }
    var selection: Set<ArchiveEntry.ID> = [] {
        didSet {
            selected = nil
            if isSearching, !selection.isEmpty, selection != oldValue { pendingSearchRestore = nil }
        }
    }
    var viewMode: ViewMode {
        didSet { if viewMode != oldValue { presentationChanged() } }
    }
    /// Glance shows this archive (`GlanceController`), so its own view decides between rows and icons.
    var isInGlance = false {
        didSet { if isInGlance != oldValue { presentationChanged() } }
    }
    /// Per archive window, retained when switching between the Browser and Glance.
    var glanceViewMode: SettingsKeys.GlanceViewMode {
        didSet {
            if glanceViewMode != oldValue { presentationChanged() }
        }
    }
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            pendingSearchRestore = nil
            searchScrollAnchor = nil
            historyScrollTarget = nil
            shownQuery = ""
            // The file being renamed may not be among the results: a name that can't be used is dropped.
            if isSearching, !finishRename() { renamingPath = nil }
            runSearch()
        }
    }
    /// Edit › Find… (⌘F) asks the Browser's search field for the keyboard; it counts, so each
    /// press is a new request.
    private(set) var searchFocusRequest = 0
    /// Whether Actions' stack is fanned out. Esc folds it before it clears the selection.
    var isActionStackOpen = false
    /// Whether the stack's frame holds the fanned-out actions: from opening until they've sunk
    /// back, a moment after it folds. The Browser keeps the room below the files meanwhile.
    var isActionStackGrown = false
    var showHelperItems = false { didSet { if showHelperItems != oldValue { refresh(); runSearch() } } }

    /// Someone shows or hides the hidden items (the switch beside the path, View › Show macOS
    /// Helper Items): in a disk image, the next image opens the same way.
    func setShowsHelperItems(_ shown: Bool, rememberingIn store: UserDefaults = .standard) {
        showHelperItems = shown
        if archive.isDiskImage { store.set(shown, forKey: SettingsKeys.diskImageHelpers) }
    }
    var isChoosingEncoding = false

    /// The list's order, in the Browser and Glance alike. The next archive opens with the last choice.
    private(set) var listSort: ListSort
    private let notes: UserDefaults

    /// A click on a column's header, or View › Sort By.
    func sortList(by sort: ListSort) {
        guard sort != listSort, finishRename() else { return }
        listSort = sort
        notes.set(sort.stored, forKey: SettingsKeys.listSort)
        guard isListOnShow else { return }
        refresh()
        // As in Finder: what's selected stays in sight, or the list starts over at its top.
        scrollToSelection()
        if scrollTarget == nil { scrollToTop() }
    }

    /// What the list's Kind column says.
    func kind(of entry: ArchiveEntry) -> String {
        archive.dropTarget(at: entry.path) != nil ? String(localized: "Shortcut") : entry.kindDescription.capitalizedFirst
    }

    /// Folders already sorted: the rows are put together again for each folder opened under its row.
    @ObservationIgnored private var sortedFolders: (archive: Archive.ID, sort: ListSort, helpers: Bool, items: [String: [ArchiveEntry]])?

    /// `items` of `folder`, which come in name order, as the list shows them.
    private func listed(_ items: [ArchiveEntry], in folder: String, helpers: Bool) -> [ArchiveEntry] {
        guard isListOnShow, listSort != .standard else { return items }
        if let known = sortedFolders, known.archive != archive.id || known.sort != listSort || known.helpers != helpers { sortedFolders = nil }
        if let known = sortedFolders?.items[folder] { return known }
        let sorted = sorted(items)
        sortedFolders = sortedFolders ?? (archive.id, listSort, helpers, [:])
        sortedFolders?.items[folder] = sorted
        return sorted
    }

    /// Looks each kind up once: macOS takes a while to name one, and a big folder has few.
    private func sorted(_ items: [ArchiveEntry]) -> [ArchiveEntry] {
        var kinds: [String: String] = [:]
        let hasShortcuts = !archive.dropTargets.isEmpty
        return listSort.sorted(items) { entry in
            guard !hasShortcuts else { return self.kind(of: entry) }
            let key = entry.isNavigable ? "/" : (entry.name as NSString).pathExtension + (entry.isFolder ? "/" : "")
            if let known = kinds[key] { return known }
            let kind = self.kind(of: entry)
            kinds[key] = kind
            return kind
        }
    }

    /// The results as the list shows them. In its usual order the best matches come first.
    private var listedResults: [ArchiveEntry] {
        guard isListOnShow, listSort != .standard else { return searchResults }
        if let known = sortedResults, known.sort == listSort { return known.items }
        let byName = NameOrder.order(of: searchResults.map(\.name)).map { searchResults[$0] }
        let items = sorted(byName)
        sortedResults = (listSort, items)
        return items
    }
    @ObservationIgnored private var sortedResults: (sort: ListSort, items: [ArchiveEntry])?
    /// A hover preview to show without a pointer (design review: `-StowHover`).
    var demoHover: ArchiveEntry.ID?
    private(set) var visibleEntries: [ArchiveEntry] = []
    /// Helper items in the folder on show, listed or not: what the hidden-items switch counts.
    private(set) var helperItemCount = 0
    private(set) var activity: Activity?
    /// Non-blocking bookmark warning belonging only to this opened archive.
    var sourceAccessNotice: Failure?
    /// Code signature verdicts for app entries, by path (from an install or the inspector's check).
    private(set) var signatures: [String: CodeSignature.Verdict] = [:]
    private(set) var checkingSignature: String?
    /// Set by `AppState`: the archive went to the Trash / the window should close after a step.
    var onArchiveGone: (() -> Void)?
    var onCloseWindow: (() -> Void)?
    /// A step has failed, and the capsule says so.
    var onStepFailed: (() -> Void)?
    /// The archive's file has another name or place.
    var onArchiveMoved: (() -> Void)?
    /// Set by `AppState`: Pack… staged the selection; show the Pack sentence for it.
    var onPack: ((PackRequest) -> Void)?

    /// Where Shift-selection extends from, and where the keyboard is.
    private(set) var anchor: ArchiveEntry.ID?
    private(set) var cursor: ArchiveEntry.ID?
    /// Set when the keyboard moved somewhere off screen; views scroll to it without animating.
    var scrollTarget: ArchiveEntry.ID?
    /// The first visible match from a prior visit, aligned at the top when the view returns.
    var historyScrollTarget: ArchiveEntry.ID?
    private var searchScrollAnchor: ArchiveEntry.ID?
    /// The search whose results are on show.
    @ObservationIgnored private var shownQuery = ""
    private var pendingSearchRestore: Location?
    /// Columns in the icon grid right now, for Up and Down.
    var gridColumns = 1

    private(set) var history: [Location] = []
    private(set) var historyIndex = 0

    let previews: PreviewService
    let quickLook = QuickLookController()
    // History belongs to the archive browser, not a disposable full/Glance view delegate.
    let editingUndoManager = EditingUndoManager()
    let dragOut = DragOutController()
    /// Files of this archive that are being edited in other apps (#449).
    let externalEdits: ExternalEdits
    var passwords: PasswordHook = .none
    private(set) var isUnlocking = false
    private(set) var previewRevision = 0
    private var unlockTask: Task<Void, Never>?

    isolated deinit {
        unlockTask?.cancel()
        installerCanvasTask?.cancel()
        searchTask?.cancel()
        rereading?.cancel()
    }

    /// A disk image's own window (#344), once read: nil while it's read, for other archives, and
    /// for images without a usable layout. It belongs to the archive it was read from.
    private(set) var installerCanvas: InstallerCanvas? {
        didSet { refresh() }
    }
    /// The archive arrived after the opening card had shown: the window takes over from the card
    /// rather than cutting to the files (`ArchiveArrival`).
    var arrivesAfterWait = false
    private var installerCanvasTask: Task<Void, Never>?
    /// The view the window opened in; an image with a layout opens on it unless someone has
    /// picked another view meanwhile.
    private var openingViewMode: ViewMode?

    private var positions: [ArchiveEntry.ID: Int] = [:]
    private var searchResults: [ArchiveEntry] = [] { didSet { sortedResults = nil } }
    /// Results that sit inside an inner archive, by the id they show under.
    private(set) var nestedHits: [ArchiveEntry.ID: NestedHit] = [:]
    /// Reads an inner archive for search. Real archives extract it to the preview cache; nil
    /// (the sample archive) leaves search at the open level. Demo scenes and tests swap it.
    var nestedLoader: NestedSearch.Loader?
    private var searchTask: Task<Void, Never>?
    private var activityTask: Task<Void, Never>?
    /// Opening files, which goes on beside a running step.
    private var openTask: Task<Void, Never>?
    /// Tells a run of `perform` from the ones before it, whose last progress can arrive late.
    private var runCount = 0
    /// A step that does something with the files is running. Nothing but Stop ends one part-way
    /// (#161): other steps wait for it, and opening or dragging out a file goes on beside it.
    /// Opening an archive inside this one is only on the way somewhere; going elsewhere replaces it.
    var isRunningStep: Bool {
        guard let activity, case .running = activity.phase else { return false }
        return activity.step != .openInside && activity.step != .quickLook
    }
    var isClosed = false
    /// A drag over the list or Glance table would land in the folder on show: the files
    /// surface draws its drop edge, as it does over the path and floating controls.
    var listDropTargetsFolder = false
    var transferTasks: [UUID: Task<Void, Never>] = [:]
    var isTransferring: Bool { !transferTasks.isEmpty }

    func cancelTransfers() {
        isClosed = true
        rereading?.cancel()
        installerCanvasTask?.cancel()
        searchTask?.cancel()
        for level in levels + history.flatMap(\.levels) { level.nestedTask?.cancel() }
        for task in transferTasks.values { task.cancel() }
    }

    func receiveTransfer(_ transfer: ArchiveTransfer, into folder: String, level destination: Level) {
        if transfer.source === self {
            guard transfer.sourceIsCurrent, level === destination else { return }
            dragOut.forgetSelection()
            moveItems(transfer.entries.map(\.path), into: folder)
            return
        }
        guard transfer.sourceIsCurrent, !isClosed,
              level === destination, destination.edits.requireEditable(), !isTransferring else { return }
        if case .running = activity?.phase { return }
        activityTask?.cancel()
        let id = UUID()
        activity = Activity(step: .copyTo(folder: archive.name), itemCount: transfer.entries.count, phase: .running(0))
        let task = Task { @MainActor in
            defer {
                self.transferTasks[id] = nil
                transfer.source.transferTasks[id] = nil
            }
            do {
                try await transfer.copy(to: self, level: destination, folder: folder) { fraction in
                    Task { @MainActor in
                        if self.transferTasks[id] != nil { self.advance(to: fraction) }
                    }
                }
                self.activity?.phase = .done
                self.dismissLater()
            } catch {
                if Task.isCancelled || EngineError(error).failure == .cancelled { self.activity = nil }
                else {
                    self.report(EngineError(error), step: .copyTo(folder: destination.archive.name), count: transfer.entries.count) { [weak self] in
                        self?.receiveTransfer(transfer, into: folder, level: destination)
                    }
                }
            }
        }
        transferTasks[id] = task
        transfer.source.transferTasks[id] = task
        activityTask = task
    }
    /// What a failure's Try Again / Choose Another Folder does: the last step run, or what `report`
    /// was given. A preview is no step, and leaves it as it is.
    private var lastRun: (() -> Void)?
    /// While "Choose Another Folder" starts the step again: it asks where, instead of using its usual folder (#570).
    private var asksForFolder = false
    /// The Open panel; tests answer it themselves.
    var chooseFolder: (String) async -> URL? = { await PackDestination.chooseOther(for: $0) }
    private var typeahead = (text: "", at: Date.distantPast)

    private(set) var isListing = false
    private(set) var listedCount = 0

    init(archive: Archive, previews: PreviewService = PreviewService(), isListing: Bool = false,
         installerCanvas start: InstallerCanvasStart = .load, settings: UserDefaults = .standard, notes: UserDefaults = .noted,
         workingCopies: WorkingCopies = .shared) {
        externalEdits = ExternalEdits(library: workingCopies)
        viewMode = SettingsKeys.browserView(in: settings)
        glanceViewMode = SettingsKeys.glanceView(in: settings)
        listSort = SettingsKeys.listSort(in: notes)
        self.notes = notes
        self.isListing = isListing
        listedCount = archive.source?.listing?.entries.count ?? archive.entries.count
        let root = Level(archive: archive, password: archive.source?.password)
        root.edits.isListing = isListing
        levels = [root]
        self.previews = previews
        // A disk image opens at its volume, with the one thing to install already selected.
        folder = archive.volumeRoot
        // An archive tool shows what's in an image, its window dressing too (dimmed), as ArcZip
        // does; View › Show macOS Helper Items hides it again.
        showHelperItems = archive.isDiskImage && SettingsKeys.showsDiskImageHelpers()
        history = [Location(levels: levels, folder: folder)]
        previews.password = { [weak self] archive in
            self?.levels.first { $0.archive.id == archive.id }?.password
        }
        quickLook.model = self
        dragOut.model = self
        editingUndoManager.groupsByEvent = false
        editingUndoManager.isLocked = { [weak self] in self?.levels.contains { $0.edits.isSaving } == true }
        connectEdits(root)
        externalEdits.hasWindow = { [weak self] in
            self?.editingWindow.map { $0.isVisible || $0.isMiniaturized || NSApp.isHidden } ?? false
        }
        externalEdits.ask = { [weak self] prompt in await self?.askOnWindow(prompt) }
        if archive.source != nil {
            nestedLoader = { [weak self] entry, archive in
                guard let self else { throw EngineError(.cancelled) }
                let url = try await self.previews.file(for: entry, in: archive)
                self.previews.cache.pin(url)
                let listing = try await ArchiveEngine.shared.list(url, password: nil)
                let inner = await Self.makeArchive(listing, url: url, name: entry.name)
                return inner.index.visible + inner.index.helpers
            }
        }
        refresh()
        if let suggested = Self.suggestedSelection(in: archive) { select([suggested]) }
        openingViewMode = viewMode
        if !isListing {
            loadInstallerCanvas(start)
        } else {
            start.cancel()
        }
    }

    /// Keep navigation and selection while replacing provisional metadata with the final listing.
    func applyListing(_ archive: Archive, complete: Bool, installerCanvas start: InstallerCanvasStart = .load) {
        let oldFolder = folder
        let oldSelection = selection
        let root = Level(archive: archive, password: archive.source?.password)
        root.edits.isListing = !complete
        // Folders opened while the listing was still coming in stay open.
        root.expanded = levels[0].expanded
        levels = [root]
        isListing = !complete
        listedCount = archive.source?.listing?.entries.count ?? archive.entries.count
        connectEdits(root)
        folder = oldFolder.isEmpty || archive.entry(at: oldFolder) != nil ? oldFolder : archive.volumeRoot
        // Where someone went while the listing came in is still behind them (or ahead) when it ends.
        history = history.map {
            Location(levels: levels, folder: $0.folder, query: $0.query, selection: $0.selection, scrollAnchor: $0.scrollAnchor)
        }
        history[historyIndex].folder = folder
        selection = oldSelection.filter { archive.entry(at: $0) != nil }
        refresh()
        if complete {
            quickLook.prepareSelectedPreview()
            if isSearching { runSearch() }
            loadInstallerCanvas(start)
        } else {
            start.cancel()
        }
    }

    /// Shows the image's authored window: at once when it was read while the window was opening,
    /// else once it's read in the background. Closing the window, or another listing replacing
    /// this archive, drops the result.
    private func loadInstallerCanvas(_ start: InstallerCanvasStart = .load) {
        installerCanvasTask?.cancel()
        installerCanvas = nil
        let level = levels[0]
        let archive = level.archive
        guard InstallerCanvasLoader.wantsCanvas(archive) else {
            start.cancel()
            return
        }
        switch start {
        case .ready(let canvas):
            // The window's first frame: nothing to fade from.
            if let canvas { show(canvas, for: level, animated: false) }
        case .pending(let pending):
            installerCanvasTask = Task { [weak self] in
                let canvas = await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
                guard let canvas, !Task.isCancelled else { return }
                self?.show(canvas, for: level, animated: true)
            }
        case .load:
            installerCanvasTask = Task { [weak self, password = level.password] in
                let canvas = await InstallerCanvasLoader.load(archive, password: password)
                guard let canvas, !Task.isCancelled else { return }
                self?.show(canvas, for: level, animated: true)
            }
        }
    }

    private func show(_ canvas: InstallerCanvas, for level: Level, animated: Bool) {
        guard !isClosed, levels.first === level, level.archive.id == canvas.archiveID else { return }
        // The grid, list and Details show the same apps: they needn't read their icons again.
        previews.remember(appIcons: canvas.icons, in: level.archive)
        if animated {
            withTransaction(Motion.keyboardAware) {
                withAnimation(Motion.current(Motion.status)) { installerCanvas = canvas }
            }
        } else {
            installerCanvas = canvas
        }
        if viewMode == openingViewMode, folder == level.archive.volumeRoot { viewMode = .grid }
        openingViewMode = nil
    }

    /// Whether the files show as the image's own window: Icons, at the volume's top, not searching.
    var showsInstallerCanvas: Bool {
        guard let installerCanvas, levels.count == 1, installerCanvas.archiveID == levels[0].archive.id else { return false }
        return viewMode == .grid && !isSearching && folder == archive.volumeRoot
    }

    /// The step dropping `entries` on an image's "drag here" shortcut runs: Install App for one app
    /// on Applications, Copy to for one plug-in on its folder. Nil for anything else.
    func installStep(for entries: [ArchiveEntry], onto target: DiskImageLayout.DropTarget) -> NextStep? {
        guard entries.count == 1, let entry = entries.first, !entry.isHelper,
              archive.dropTargets.contains(target), entry.parent == ArchiveEntry.parent(of: target.path) else { return nil }
        if entry.kind == .app {
            return target.folder.hasSuffix("/Applications") ? .moveToApplications : nil
        }
        let step = NextStep.copyTo(folder: target.folder)
        return NextStep.applicable(for: entries, dropTargets: [target]).contains(step) ? step : nil
    }

    var editSession: EditSession { level.edits }
    var renamingPath: String? { didSet { if renamingPath != folderBeingNamed { folderBeingNamed = nil } } }
    var renameText = ""
    /// The folder just made, until it has its name: that's one step with making it (#564).
    @ObservationIgnored private var folderBeingNamed: String?
    /// What the Move To window is open for.
    var moveRequest: MoveRequest?
    weak var editingWindow: NSWindow? {
        didSet { updateRepresentedURL() }
    }

    /// Nested archives use cache files; the window continues to represent the outer document.
    private func updateRepresentedURL() {
        editingWindow?.representedURL = levels.first?.archive.source?.url
    }

    var level: Level { levels[levels.count - 1] }

    var archive: Archive {
        get { level.archive }
        set { level.archive = newValue }
    }

    private func connectEdits(_ target: Level) {
        // Streaming replaces Level/EditSession before SwiftUI can reattach the window.
        target.edits.undoManager = editingUndoManager
        let isRoot = target.entryPath == nil
        if isRoot { externalEdits.connect(target.edits) }
        var previousOperations = target.edits.operations
        var previousAmendments = target.edits.amendments
        target.edits.displayedPaths = target.archive.source?.storedPaths.shown ?? [:]
        target.edits.onURLChange = { [weak self, weak target] url in
            guard let self, let target else { return }
            self.adoptArchiveURL(url, on: target)
            if isRoot { self.externalEdits.archiveMoved(to: url) }
            if self.level === target, !target.edits.isSaving { self.refresh() }
        }
        target.edits.onChange = { [weak self, weak target] in
            guard let self, let target else { return }
            let old = target.archive
            let nextOperations = target.edits.operations
            let preservesBytes = nextOperations == previousOperations && target.edits.amendments == previousAmendments
                && !target.edits.isSaving && !target.edits.changedOnDisk
            previousAmendments = target.edits.amendments
            let common = zip(previousOperations, nextOperations).prefix { pair in pair.0 == pair.1 }.count
            let moves: [EditOperation]
            if target.edits.isSaving {
                moves = []
            } else if case let (.arrange(old)?, .arrange(new)?) = (previousOperations.last, nextOperations.last),
                      let before = old.folder, let now = new.folder, before.source == now.source, before.path != now.path {
                // The folder that was just made got its name, and what's in it stays there.
                moves = [.rename(from: before.path, to: now.path)]
            } else {
                moves = previousOperations.dropFirst(common).reversed().compactMap(\.movingBack) + Array(nextOperations.dropFirst(common))
            }
            previousOperations = nextOperations
            if isRoot { self.externalEdits.entriesMoved(moves) }
            let mapped = EditSession.mapping(through: moves)
            if self.level === target {
                self.folder = mapped(self.folder)
                self.selection = Set(self.selection.map(mapped))
            }
            if !moves.isEmpty, !target.expanded.isEmpty { target.expanded = Set(target.expanded.map(mapped)) }
            let chains = self.history.map(\.levels) + [self.levels]
            var updatedChildren: Set<UUID> = []
            for chain in chains {
                guard let parent = chain.firstIndex(where: { $0 === target }),
                      let child = chain.dropFirst(parent + 1).first,
                      let path = child.entryPath, updatedChildren.insert(child.id).inserted else { continue }
                child.entryPath = mapped(path)
            }
            self.history = self.history.map { location in
                guard location.levels.last === target else { return location }
                var location = location
                location.folder = mapped(location.folder)
                location.selection = location.selection.map { Set($0.map(mapped)) }
                location.scrollAnchor = location.scrollAnchor.map(mapped)
                return location
            }
            if let url = old.source?.url {
                var updated = Archive(listing: target.edits.pending, url: url, name: old.name,
                                      nameEncoding: old.source?.nameEncoding, aliasDropTargets: old.aliasDropTargets)
                updated.source?.password = target.password
                if preservesBytes { updated.record(old.checkup) }
                target.archive = updated
                if target.edits.isSaving { target.savedArchive = updated }
            } else {
                target.archive = Archive(name: old.name, format: old.format, files: target.edits.pending.entries.map {
                    ArchiveEntry(path: $0.path, isFolder: $0.isFolder, size: $0.size, packedSize: $0.packedSize, modified: $0.modified ?? .distantPast)
                })
            }
            target.nestedTask?.cancel()
            target.nested = nil
            target.search = SearchIndex(total: target.archive.index.count + target.archive.index.helpers.count)
            target.indexed = 0
            if self.level === target {
                self.folder = EditSession.nearestExistingParent(self.folder, in: target.edits.pending)
                self.selection = self.selection.filter { target.archive.entry(at: $0) != nil }
                self.refresh()
                self.runSearch()
            }
            self.editingWindow?.isDocumentEdited = self.levels.contains { $0.edits.isEdited }
            // Edits that were given up no longer stand in the way of what's on disk.
            if isRoot, target.edits.canReadAgain { self.readAgainOnceIdle() }
        }
        if isRoot { target.edits.onSettledChange = { [weak self] in self?.readAgainOnceIdle() } }
        previews.originalFile = { [weak self] entry, archive in
            guard let target = self?.levels.first(where: { $0.archive.id == archive.id }), target.edits.isEdited else { return nil }
            let original = target.edits.originalPath(for: entry.path)
            guard let originalEntry = target.savedArchive.entry(at: original) else { return nil }
            return (originalEntry, target.savedArchive)
        }
        previews.stagedSource = { [weak self] entry, archive in
            self?.levels.first { $0.archive.id == archive.id }?.edits.source(for: entry.path)
        }
    }

    /// Asks for files and adds them to `destination`, or to the folder on show.
    func chooseAddFiles(into destination: String? = nil) {
        guard !isListing, editSession.requireEditable() else { return }
        let target = level, destination = destination ?? folder
        Task {
            let urls = await PackDestination.chooseSources(forAdding: true)
            await importFiles(urls, into: destination, level: target)
        }
    }

    private(set) var resolvingImport = false

    @discardableResult
    func importFiles(_ urls: [URL], into folder: String, level target: Level,
                     present: (Prompt, NSWindow?) async -> Prompt.Answer = Prompts.present) async -> Bool {
        guard !isClosed, level === target, !Task.isCancelled, !urls.isEmpty,
              !resolvingImport, target.edits.requireEditable() else { return false }
        let edits = target.edits
        var resolution = EditSession.ImportResolution.keepBoth
        let conflicts = edits.importConflicts(urls, into: folder)
        if !conflicts.names.isEmpty {
            let archiveID = target.archive.id
            resolvingImport = true
            defer { resolvingImport = false }
            let prompt = Self.importConflictPrompt(conflicts,
                                                   in: folder.isEmpty ? target.archive.name : (folder as NSString).lastPathComponent)
            let answer = await present(prompt, editingWindow)
            guard !isClosed, level === target, target.archive.id == archiveID else { return false }
            resolution = switch answer.choice {
            case 1: .replace
            case 2: .keepBoth
            default: .cancel
            }
        }

        return stageImport(urls, into: folder, level: target, resolution: resolution)
    }

    /// The signature warning's form: caution yellow, and Cancel is the default, so Return alone
    /// never writes an archive Java may refuse; Escape answers it too.
    static func signedJARPrompt(saveTitle: String, isWAR: Bool = false) -> Prompt {
        Prompt(symbol: "exclamationmark.shield.fill", tint: .yellow,
               title: isWAR ? String(localized: "Save changes to a signed WAR?") : String(localized: "Save changes to a signed JAR?"),
               message: isWAR
                   ? String(localized: "Editing a signed WAR can invalidate its signature. A server may refuse to deploy the edited archive.")
                   : String(localized: "Editing a signed JAR can invalidate its signature. Java may reject the edited archive."),
               choices: [.init(title: saveTitle),
                         .init(title: String(localized: "Cancel"), role: .primary)])
    }

    /// Names what collides and where, as the extraction conflict prompt does, and says exactly
    /// what each choice does: the names Keep Both will give, that Replace takes a whole folder's
    /// contents with it, and that either one is an edit (one Undo, nothing written until Save).
    /// A single clash compares the item in the archive with the one coming in, so Replace is
    /// chosen knowing which is newer or bigger.
    static func importConflictPrompt(_ conflicts: EditSession.ImportConflicts, in place: String) -> Prompt {
        let names = conflicts.names
        let title: String
        if conflicts.hasRepeatedInputs {
            title = String(localized: "Some items you’re adding have the same name.")
        } else {
            title = switch names.count {
            case 0, 1: String(localized: "“\(names.first ?? "")” is already in “\(place)”.")
            case 2: String(localized: "“\(names[0])” and “\(names[1])” are already in “\(place)”.")
            default: String(localized: "“\(names[0])” and \(names.count - 1) other items are already in “\(place)”.")
            }
        }
        let undo = String(localized: "You can undo either one. Nothing changes on disk until you save.")
        let symbol = conflicts.replacesFolder ? "folder.fill" : "doc.on.doc.fill"
        let choices: [Prompt.Choice] = [.init(title: String(localized: "Cancel"), role: .cancel),
                                        .init(title: String(localized: "Replace")),
                                        .init(title: String(localized: "Keep Both"), role: .primary)]
        let kept = conflicts.keptNames.map { "“\($0)”" }

        if !conflicts.hasRepeatedInputs, conflicts.keptNames.count == 1, let renamed = kept.first {
            // One clash: the two items side by side, and each choice in one sentence.
            let keepBoth = String(localized: "Keep Both adds the new one as \(renamed).")
            let replace = conflicts.replacesFolder
                ? String(localized: "Replace removes the folder here, with everything in it, and puts the new one in its place.")
                : String(localized: "Replace puts it in place of the one here.")
            var details: [(label: String, value: String)] = []
            if let existing = conflicts.existing {
                let value = existing.isFolder
                    ? String(localized: "Folder with \(existing.itemCount) items")
                    : String(localized: "\(existing.size.bytes), \(existing.modified.formatted(date: .abbreviated, time: .shortened))")
                details.append((String(localized: "In the archive"), value))
            }
            if let incoming = conflicts.incoming {
                details.append((String(localized: "Adding"), Self.describeIncoming(incoming)))
            }
            return Prompt(symbol: symbol, title: title,
                          message: String(localized: "import.conflict.message", defaultValue: "\(keepBoth) \(replace) \(undo)",
                                           comment: "Three sentences in a row (Chinese has no space between them)."),
                          details: details, choices: choices)
        }

        // Several: a row per choice, so its consequence sits beside its name before anyone confirms.
        let shown = kept.prefix(2).joined(separator: String(localized: "list.separator", defaultValue: ", ",
                                                            comment: "Between names in a short list (Chinese uses 、)."))
        let keepBoth = kept.count > 2 ? String(localized: "Adds them as \(shown) and \(kept.count - 2) more")
                                      : String(localized: "Adds them as \(shown)")
        let replace: String
        if conflicts.hasRepeatedInputs {
            replace = conflicts.replacesFolder
                ? String(localized: "Uses the last incoming item for each name, replacing matching items and their folder contents")
                : String(localized: "Uses the last incoming item for each name, replacing any matching items in the archive")
        } else {
            replace = conflicts.replacesFolder
                ? String(localized: "Takes the place of the existing items, and of everything inside a replaced folder")
                : String(localized: "Takes the place of the existing items")
        }
        return Prompt(symbol: symbol, title: title, message: undo,
                      details: [(String(localized: "Keep Both"), keepBoth), (String(localized: "Replace"), replace)],
                      choices: choices)
    }

    /// A file as the extraction prompt describes it; a folder by what's in it, as the archive's
    /// side says, counted no further than the prompt needs.
    private static func describeIncoming(_ url: URL) -> String {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return Prompts.describe(url) }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else {
            return Prompts.describe(url)
        }
        var count = 0
        while walker.nextObject() != nil {
            count += 1
            if count == 10_000 { return String(localized: "Folder with at least 10,000 items") }
        }
        return String(localized: "Folder with \(count) items")
    }

    @discardableResult
    func stageImport(_ urls: [URL], into folder: String, level target: Level, resolution: EditSession.ImportResolution) -> Bool {
        let previousFolder = self.folder
        let previousSelection = selection
        return target.edits.add(urls, into: folder, resolving: resolution, select: { [weak self, weak target] paths in
            guard let self, let target, self.level === target, self.showsContents(of: folder) else { return }
            self.selection = paths.filter { target.archive.entry(at: $0) != nil }
        }, undoSelection: { [weak self, weak target] in
            guard let self, let target, self.level === target, self.folder == previousFolder else { return }
            self.selection = previousSelection.filter { target.archive.entry(at: $0) != nil }
        })
    }

    func beginRename(_ entry: ArchiveEntry) {
        guard !isListing else { return }
        guard editSession.requireEditable() else { return }
        if let reason = editSession.refusal(for: [entry.path]) { editSession.message = reason; return }
        renamingPath = entry.path
        renameText = entry.name
    }

    /// What was typed takes hold, as Tab makes it, before something else has the keyboard or the files
    /// change place. False when the name can't be used: the field stays, and the window says why.
    /// `clicked` is what the click that ended it selected; nothing, or the file itself, keeps the file
    /// selected under its new name. Other files that were selected all along stay so.
    @discardableResult func finishRename(selecting clicked: Set<ArchiveEntry.ID> = []) -> Bool {
        guard let path = renamingPath else { return true }
        let kept = clicked.isEmpty && !selection.contains(path) ? selection : clicked
        commitRename()
        guard renamingPath == nil else { return false }
        if !kept.isEmpty, kept != [path], let renamed = selection.first {
            select(Set(kept.map { PathParts.rest(of: $0, after: path).map { renamed + $0 } ?? $0 }))
        }
        return true
    }

    func commitRename() {
        guard !isListing else { return }
        guard let path = renamingPath else { return }
        RenameField.finishComposing()
        let newPath = MovePlan.path(of: renameText, in: ArchiveEntry.parent(of: path))
        if folderBeingNamed == path { editSession.nameMadeFolder(path, to: renameText) } else { editSession.rename(path, to: renameText) }
        guard editSession.message == nil else { return }
        renamingPath = nil
        selection = [newPath]
        // Arrow keys go on from here under its new name; from the old one they started over at the top.
        anchor = newPath
        cursor = newPath
    }

    // MARK: - Moving and grouping (#564)

    /// Makes a folder in the one on show, or around `entries` where they are, and has it named in place.
    func makeFolder(in place: String? = nil, holding entries: [ArchiveEntry] = []) {
        guard !isListing, !resolvingImport, finishRename(), editSession.requireEditable() else { return }
        let paths = entries.map(\.path).filter { archive.entry(at: $0) != nil }
        guard entries.isEmpty || !paths.isEmpty else { return }
        let parent = paths.isEmpty ? place ?? folder : MovePlan.commonFolder(of: MovePlan.outermost(paths))
        let target = level
        guard let path = editSession.makeFolder(in: parent, holding: paths, select: { [weak self, weak target] made in
            guard let self, let target, self.level === target else { return }
            self.selectArrived([made], in: ArchiveEntry.parent(of: made))
        }, undoSelection: restoringSelection(from: parent)) else { return }
        // A search shows matches from everywhere, and the new folder may not be one.
        if !isOnShow(path) { navigate(to: parent, selecting: [path]) }
        folderBeingNamed = path
        renamingPath = path
        renameText = PathParts.name(of: path)
    }

    /// Moves items to another folder of this archive, once it's settled what happens to names that are taken there.
    @discardableResult
    func moveItems(_ paths: [String], into folder: String,
                   present: @escaping (Prompt, NSWindow?) async -> Prompt.Answer = Prompts.present) -> Task<Void, Never>? {
        guard !isClosed, !isListing, !resolvingImport, finishRename(), let plan = editSession.movePlan(paths, into: folder) else { return nil }
        guard !plan.clashes.isEmpty else {
            stageMove(plan, replacing: false)
            return nil
        }
        let target = level, archiveID = target.archive.id, operations = target.edits.operations
        resolvingImport = true
        return Task {
            let prompt = Prompt.moveConflict(plan, in: folder.isEmpty ? target.archive.name : PathParts.name(of: folder),
                                             replacesFolder: target.edits.replacesFolder(plan),
                                             undoNote: String(localized: "You can undo either one. Nothing changes on disk until you save."))
            let answer = await present(prompt, editingWindow)
            resolvingImport = false
            // The plan holds for the archive as it was when the question came up.
            guard !isClosed, level === target, target.archive.id == archiveID, target.edits.operations == operations,
                  let replacing = prompt.replaces(answer) else { return }
            stageMove(plan, replacing: replacing)
        }
    }

    private func stageMove(_ plan: MovePlan, replacing: Bool) {
        let target = level
        target.edits.move(plan, replacing: replacing, select: { [weak self, weak target] paths in
            guard let self, let target, self.level === target else { return }
            self.selectArrived(paths, in: plan.folder)
        }, undoSelection: restoringSelection(from: plan.folder))
    }

    /// Selects what a step brought into `folder`: the items where they show, otherwise the folder they went into
    /// or the nearest one in sight that holds it.
    private func selectArrived(_ paths: Set<String>, in folder: String) {
        if isOnShow(folder: folder) {
            // In columns the one they're in becomes the last.
            if shownAs == .columns, self.folder != folder { self.folder = folder }
            select(paths.filter { archive.entry(at: $0) != nil }, scroll: true)
        } else {
            // Redone from somewhere else, it leaves what's selected there alone.
            let shown = isOnShow(folder) ? folder : rowOnShow(over: folder)
            select(shown.map { [$0] } ?? selection.filter { isOnShow($0) })
        }
    }

    /// What a step's Undo selects again, unless people have gone elsewhere since. In columns the step itself may
    /// have gone to where it put things, `arrival`.
    private func restoringSelection(from arrival: String) -> () -> Void {
        let selection = selection, folder = folder
        return { [weak self, weak target = level] in
            guard let self, let target, self.level === target,
                  self.folder == folder || self.shownAs == .columns && self.folder == arrival else { return }
            if self.folder != folder { self.folder = folder }
            self.select(selection.filter { target.archive.entry(at: $0) != nil })
        }
    }

    /// Whether the items of `folder` show: columns have the folders on the way as well.
    private func isOnShow(folder: String) -> Bool {
        shownAs == .columns && !isSearching ? folder.isEmpty || PathParts.contains(self.folder, in: folder) : !isSearching && showsContents(of: folder)
    }

    private func isOnShow(_ path: String) -> Bool { positions[path] != nil || isOnShow(folder: ArchiveEntry.parent(of: path)) }

    /// Opens the Move To window for items of this archive: any folder in it, from the keyboard.
    func chooseMove(_ entries: [ArchiveEntry]) {
        guard !isListing, !resolvingImport, finishRename(), editSession.requireEditable() else { return }
        let paths = MovePlan.outermost(entries.map(\.path).filter { archive.entry(at: $0) != nil })
        guard !paths.isEmpty else { return }
        if let reason = editSession.refusal(for: paths) { editSession.message = reason; return }
        moveRequest = MoveRequest(items: paths, archiveName: archive.name, folders: archive.index.folders.lazy.filter { !$0.isHelper }.map(\.path)) { [weak self] folder in
            self?.moveItems(paths, into: folder)
        }
    }

    func chooseReplacement(_ entry: ArchiveEntry) {
        guard !isListing else { return }
        guard editSession.requireEditable() else { return }
        Task {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            let response = if let window = editingWindow { await panel.beginSheetModal(for: window) } else { panel.runModal() }
            if response == .OK, let url = panel.url { editSession.replace(entry.path, with: url) }
        }
    }

    private var confirmingJARSave = false

    private func confirmJARSave(for target: Level, title: String,
                                present: (Prompt, NSWindow?) async -> Prompt.Answer) async -> Bool {
        guard target.edits.hasJARSignature else { return true }
        guard !confirmingJARSave else { return false }
        confirmingJARSave = true
        defer { confirmingJARSave = false }
        let archiveID = target.archive.id
        let prompt = Self.signedJARPrompt(saveTitle: title, isWAR: target.edits.isWAR)
        let answer = await present(prompt, editingWindow)
        return answer.choice == 0 && !Task.isCancelled && !isClosed
            && level === target && target.archive.id == archiveID
    }

    /// Nil when the question is cancelled.
    private func askForPassword(toSave target: Level, refused: Set<String> = []) async -> PasswordHook.Answer? {
        let question = PasswordHook.Question(archiveName: archive.name, purpose: .extract, isRetry: !refused.isEmpty,
                                             vaultURL: target.savedArchive.source?.url, refused: refused)
        let answer = await passwords.answer(question)
        if let answer { target.password = answer.password }
        return answer
    }

    /// Only the engine can tell whether an `answer` given for `write` is right. When it refuses one,
    /// the question comes back, and `answer` is the one that worked.
    private func writing(_ target: Level, _ answer: inout PasswordHook.Answer?,
                         _ write: (_ asksAgain: Bool) async -> Bool) async -> Bool {
        var refused: Set<String> = []
        while !(await write(answer != nil)) {
            guard let given = answer, target.edits.refusedPassword else { return false }
            refused.insert(given.password)
            // As when extracting: a saved one that doesn't open its archive isn't kept for it.
            if given.isSaved, let url = target.savedArchive.source?.url { ArchivePasswordVault.forget(given.password, for: url) }
            guard let another = await askForPassword(toSave: target, refused: refused) else { return false }
            answer = another
        }
        return true
    }

    @discardableResult func saveEdits(present: @escaping (Prompt, NSWindow?) async -> Prompt.Answer = Prompts.present) async -> Bool {
        if renamingPath != nil {
            commitRename()
            guard renamingPath == nil else { return false }
        }
        let target = level
        // A save made in another app a moment ago belongs in this one.
        if target === levels.first { await externalEdits.catchUp() }
        if target.edits.canSave,
           !(await confirmJARSave(for: target, title: String(localized: "Save"), present: present)) { return false }
        // One given here is only tried by saving. Unless that works, the next save asks again.
        var answer: PasswordHook.Answer?, isProven = false
        defer { if answer != nil, !isProven { target.password = nil } }
        if target.savedArchive.isEncrypted, target.password == nil {
            answer = await askForPassword(toSave: target)
            guard answer != nil else { return false }
        }
        let oldFolder = folder, oldSelection = selection, oldHistory = history
        let before = target.edits.url.flatMap(ArchivePasswordIdentity.make)
        guard await writing(target, &answer, { asksAgain in
            await target.edits.save(password: target.password, asksAgain: asksAgain, present: present)
        }) else { return false }
        isProven = true
        if let url = target.edits.url {
            if let before { ArchivePasswordVault.follow(url, from: before) }
            // The engine tried it on the whole archive before changing anything.
            if let answer, !answer.isSaved { ArchivePasswordVault.remember(answer.password, for: url) }
        }
        func mapped(_ path: String) -> String {
            EditSession.nearestExistingParent(path, in: target.edits.base)
        }
        // Live positions and history already use staged names; discard missing descendants.
        folder = EditSession.nearestExistingParent(oldFolder, in: target.edits.base)
        selection = Set(oldSelection.filter { target.archive.entry(at: $0) != nil })
        history = oldHistory.map { location in
            var location = location
            if location.levels.last === target { location.folder = mapped(location.folder) }
            return location
        }
        refresh()
        return true
    }

    func revertEdits() {
        renamingPath = nil
        editSession.revert()
    }

    /// Reloads the open archive from disk and discards staged edits (external-change banner).
    @discardableResult func reloadArchive() async -> Bool {
        renamingPath = nil
        let target = level, edits = target.edits
        guard !edits.isSaving, let source = edits.url else { return false }
        let reading: EditSession.Reading
        do {
            // Another app may have given it another password.
            (reading, target.password) = try await passwords.retrying(edits.name, known: target.password,
                                                                      vaultURL: target.entryPath == nil ? source : nil) { password in
                try await edits.read(password: password)
            }
        } catch {
            if error.failure != .cancelled { edits.message = error.message }
            return false
        }
        guard !edits.isSaving, let url = edits.url else { return false }
        // Edits that go take their names with them first.
        edits.adopt(reading, refreshing: false)
        // Shown at once, before the next suspension: what's on show must never keep an install
        // destination from a file that changed on disk.
        let fresh = Self.archive(reading.listing, url: url, in: target)
        replaceArchive(of: target, with: fresh)
        guard !isClosed, level === target else { return false }
        let archive = await DiskImageAliasLoader.prepare(fresh, password: target.password)
        guard !Task.isCancelled, !isClosed, level === target, target.archive.id == fresh.id else { return false }
        if archive.id != fresh.id { replaceArchive(of: target, with: archive) }
        if levels.first === target { loadInstallerCanvas() }
        return true
    }

    // MARK: - An archive that another app changed

    @ObservationIgnored private var rereading: Task<Void, Never>?
    /// The icons' first row on show, to keep them in their place.
    @ObservationIgnored private var topEntry: ArchiveEntry.ID?

    /// Nobody is in the middle of something here that new files would pull away.
    private var isIdle: Bool {
        if case .running = activity?.phase { return false }
        return levels.count == 1 && !isListing && !isSearching && renamingPath == nil && !isChoosingEncoding
            && !isTransferring && !resolvingImport && !isUnlocking && !passwords.isAsking && checkingSignature == nil
            && !externalEdits.isPlacing && !quickLook.isActive && !dragOut.started && NSEvent.pressedMouseButtons == 0
    }

    /// As Finder and Preview do: with nothing unsaved, the changed archive is read again without a word, once
    /// nobody is in the middle of something. What can't be read leaves the files as they are, and a bar says so.
    private func readAgainOnceIdle() {
        rereading?.cancel()
        rereading = Task { [weak self] in
            // Idle on two looks in a row, so not between two clicks either.
            var wasIdle = false
            while !Task.isCancelled, let isIdle = self?.isIdleForReading {
                if isIdle, wasIdle {
                    if await self?.readAgain() != false { return }
                    wasIdle = false
                } else {
                    wasIdle = isIdle
                }
                try? await Task.sleep(for: .milliseconds(500), tolerance: .milliseconds(100))
            }
        }
    }

    /// Nil: there's nothing to read again any more.
    private var isIdleForReading: Bool? { !isClosed && levels[0].edits.canReadAgain ? isIdle : nil }

    /// False when somebody began something meanwhile, so it waits for them.
    private func readAgain() async -> Bool {
        let target = levels[0], edits = target.edits
        let reading: EditSession.Reading
        do {
            guard let found = try await edits.readSettled(password: target.password) else { return true }
            reading = found
        } catch {
            if error.failure != .cancelled, !Task.isCancelled { edits.noteUnreadable(error) }
            return true
        }
        guard let url = edits.url else { return true }
        let archive = await Self.preparedArchive(reading.listing, url: url, name: edits.name,
                                                 encoding: target.archive.source?.nameEncoding, password: target.password)
        let canvas = await InstallerCanvasLoader.prepare(archive, password: target.password)
        guard !Task.isCancelled, levels[0] === target, edits.url == url, isIdleForReading == true else {
            canvas.cancel()
            return Task.isCancelled
        }
        edits.adopt(reading, refreshing: false)
        replaceArchive(of: target, with: archive)
        loadInstallerCanvas(canvas)
        verifyDiskImage()
        return true
    }

    private static func archive(_ listing: ArchiveListing, url: URL, in target: Level) -> Archive {
        var archive = Archive(listing: listing, url: url, name: target.edits.name, nameEncoding: target.archive.source?.nameEncoding)
        archive.source?.password = target.password
        return archive
    }

    @concurrent
    private static func preparedArchive(_ listing: ArchiveListing, url: URL, name: String, encoding: NameEncoding?,
                                        password: String?) async -> Archive {
        var archive = Archive(listing: listing, url: url, name: name, nameEncoding: encoding)
        archive.source?.password = password
        return await DiskImageAliasLoader.prepare(archive, password: password)
    }

    /// `archive`, read from the same file again, takes the place of `target`'s. The folder, the selection, the
    /// folders open in place and the scroll position stay as far as they still exist.
    private func replaceArchive(of target: Level, with archive: Archive) {
        var archive = archive
        // Without anything locked in it, files added later mustn't be locked with the old password.
        if !archive.isEncrypted {
            target.password = nil
            archive.source?.password = nil
        }
        let previous = target.archive
        target.archive = archive
        target.savedArchive = archive
        target.edits.displayedPaths = archive.source?.storedPaths.shown ?? [:]
        target.search = SearchIndex(total: archive.index.count + archive.index.helpers.count)
        target.indexed = 0
        target.nestedTask?.cancel()
        target.nested = nil
        func nearest(_ folder: String) -> String {
            if folder == previous.volumeRoot { return archive.volumeRoot }
            var folder = folder
            while !folder.isEmpty, archive.entry(at: folder)?.isNavigable != true { folder = ArchiveEntry.parent(of: folder) }
            return folder
        }
        history = history.map { location in
            guard location.levels.last === target else { return location }
            var location = location
            location.folder = nearest(location.folder)
            return location
        }
        editingWindow?.isDocumentEdited = levels.contains { $0.edits.isEdited }
        guard level === target else { return }
        // They were about the old files.
        signatures = [:]
        selection = selection.filter { archive.entry(at: $0) != nil }
        if nearest(folder) == folder {
            refreshInPlace()
        } else {
            folder = nearest(folder)
            scrollToTop()
        }
        if let id = cursor, positions[id] == nil { cursor = selection.min { (positions[$0] ?? .max) < (positions[$1] ?? .max) } }
        if let id = anchor, positions[id] == nil { anchor = cursor }
        if isSearching { runSearch() }
    }

    /// Rows that came or went leave the others where they are on screen. At the very top, the top stays.
    private func refreshInPlace() {
        let before = visibleEntries, rowOf = positions
        refresh(keepingPlace: true)
        guard shownAs == .grid, gridColumns > 0, let top = topEntry.flatMap({ rowOf[$0] }), top >= gridColumns,
              let kept = before[top...].first(where: { positions[$0.id] != nil }), let now = positions[kept.id],
              now / gridColumns != top / gridColumns else { return }
        historyScrollTarget = kept.id
    }

    /// Writes the archive comment shown in Archive Info (#396). Nil when the file now holds that
    /// text (or already did). A message means nothing was written: the original file is unchanged.
    /// Cancel and dismissing the inspector never call this.
    func saveArchiveComment(_ draft: String) async -> String? {
        guard archive.format == .zip, let url = archive.source?.url else {
            return String(localized: "This file isn’t a ZIP archive, so its comment wasn’t changed.")
        }
        let plain = ArchiveComment.plain(draft)
        if plain == (archive.comment ?? "") { return nil }
        if archive.source?.recovery != nil || archive.source?.volumes != nil { return editSession.readOnlyReason }
        if archive.isEncrypted {
            return String(localized: "This archive is encrypted, so its comment can’t be changed.")
        }
        if editSession.isEdited || editSession.isSaving {
            return String(localized: "Save or discard the other changes to this archive before changing its comment.")
        }
        if editSession.isGone { return EngineError(.fileGone).message }
        if editSession.changedOnDisk {
            return String(localized: "This archive changed on disk. Reload it before changing its comment.")
        }
        let stored = Data(plain.utf8)
        guard stored.count <= ZipComment.maximumLength else {
            return String(localized: "This comment is too long for a ZIP archive.")
        }
        let tail = archive.source?.listing?.tailSize ?? 0
        let bytes: Data? = plain.isEmpty ? nil : stored
        let file = ArchiveSaver.file(at: url)
        if ArchiveSaver.needsFolder(of: file) {
            guard await FolderAccess.shared.writableFolder(
                file.deletingLastPathComponent(),
                for: .explained(String(localized: "Stow needs access to this folder to save your changes."))
            ) != nil else { return String(localized: "Couldn’t save the comment. The original archive was kept.") }
        }
        editSession.beginExternalWrite()
        defer { editSession.endExternalWrite() }
        do {
            try await Task.detached {
                try ZipCommentSave.replace(comment: bytes ?? Data(), at: url, tailSize: tail)
            }.value
        } catch let failure as ZipCommentSave.Failure {
            return Self.commentSaveMessage(failure, for: url)
        } catch {
            return String(localized: "Couldn’t save the comment. The original archive was kept.")
        }
        editSession.noteOwnComment(bytes)
        let text = plain.isEmpty ? nil : plain
        level.archive.setStoredComment(text: text, bytes: bytes)
        level.savedArchive.setStoredComment(text: text, bytes: bytes)
        return nil
    }

    static func commentSaveMessage(_ failure: ZipCommentSave.Failure, for archive: URL) -> String {
        switch failure {
        case .notAZip:
            String(localized: "This file isn’t a ZIP archive, so its comment wasn’t changed.")
        case .encrypted:
            String(localized: "This archive is encrypted, so its comment can’t be changed.")
        case .unsafe:
            String(localized: "This archive can’t be changed safely, so its comment was left as it is.")
        case .tooLong:
            String(localized: "This comment is too long for a ZIP archive.")
        case .diskFull:
            Failure.volumeName(archive).map {
                String(localized: "There isn’t enough space on “\($0)”. Free up some space, then try again. The original archive was kept.")
            } ?? EngineError(.diskFull).message
        case .io:
            String(localized: "Couldn’t save the comment. The original archive was kept.")
        }
    }

    /// Saves pending edits to a new file chosen by the user; the original stays byte-identical.
    @discardableResult func saveCopyOfArchive(present: @escaping (Prompt, NSWindow?) async -> Prompt.Answer = Prompts.present) async -> Bool {
        guard editSession.isEdited, let source = archive.source?.url else { return false }
        if renamingPath != nil {
            commitRename()
            guard renamingPath == nil else { return false }
        }
        let target = level
        guard target.edits.canSaveCopy,
              await confirmJARSave(for: target, title: String(localized: "Save a Copy"), present: present) else { return false }
        // As when saving: one given here isn't known to be right until the copy is made.
        var answer: PasswordHook.Answer?, isProven = false
        defer { if answer != nil, !isProven { target.password = nil } }
        if target.savedArchive.isEncrypted, target.password == nil {
            answer = await askForPassword(toSave: target)
            guard answer != nil else { return false }
        }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let ext = source.pathExtension
        let stem = source.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = ext.isEmpty ? stem + " copy" : stem + " copy." + ext
        panel.directoryURL = source.deletingLastPathComponent()
        panel.title = String(localized: "Save a Copy")
        let response = if let window = editingWindow { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        guard response == .OK, let destination = panel.url else { return false }
        let oldFolder = folder, oldSelection = selection, oldHistory = history
        guard await writing(target, &answer, { asksAgain in
            // The panel asked before it returned the name of a file that's already there.
            await target.edits.saveCopy(to: destination, password: target.password, asksAgain: asksAgain, replacing: true, present: present)
        }) else { return false }
        isProven = true
        adoptArchiveURL(destination, on: target)
        folder = EditSession.nearestExistingParent(oldFolder, in: target.edits.base)
        selection = Set(oldSelection.filter { target.archive.entry(at: $0) != nil })
        history = oldHistory.map { location in
            var location = location
            if location.levels.last === target {
                location.folder = EditSession.nearestExistingParent(location.folder, in: target.edits.base)
            }
            return location
        }
        refresh()
        return true
    }

    /// Renames the archive file on disk (File › Rename Archive…), including SMB/NAS after a folder grant.
    @discardableResult func renameArchive() async -> Bool {
        guard !isListing else { return false }
        guard levels.count == 1, archive.source?.url != nil else { return false }
        let prompt = Prompt.renameArchive(archive.name)
        let answer = await Prompts.present(prompt, on: editingWindow)
        guard prompt.choices[answer.choice].role == .primary else { return false }
        let newName = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != archive.name else { return false }
        let folderBefore = folder, selectionBefore = selection
        guard await editSession.renameArchive(to: newName) else { return false }
        guard let url = editSession.url else { return false }
        adoptArchiveURL(url, on: level)
        folder = folderBefore
        selection = selectionBefore
        refresh()
        return true
    }

    private func adoptArchiveURL(_ url: URL, on target: Level) {
        let previous = target.archive
        let encoding = previous.source?.nameEncoding
        let listing = target.edits.isEdited ? target.edits.pending : target.edits.base
        let aliasTargets = target.archive.aliasDropTargets
        var archive = Archive(listing: listing, url: url, name: url.lastPathComponent,
                              nameEncoding: encoding, aliasDropTargets: aliasTargets)
        archive.source?.password = target.password
        if !target.edits.isSaving { archive.record(previous.checkup) }
        target.archive = archive
        if !target.edits.isEdited {
            target.savedArchive = archive
        } else {
            var saved = Archive(listing: target.edits.base, url: url, name: url.lastPathComponent,
                                nameEncoding: encoding, aliasDropTargets: aliasTargets)
            saved.source?.password = target.password
            if !target.edits.isSaving { saved.record(target.savedArchive.checkup) }
            target.savedArchive = saved
        }
        updateRepresentedURL()
        if levels.first === target { loadInstallerCanvas() }
        if level === target { editingWindow?.title = url.lastPathComponent }
        if levels.first === target { onArchiveMoved?() }
    }

    /// The archive's name while its file is gone, also with an archive inside it on show.
    var missingArchiveName: String? { levels.first.flatMap { $0.edits.isGone ? $0.edits.name : nil } }

    /// Whether closing or quitting has something to ask first.
    var asksBeforeClosing: Bool { externalEdits.needsReview || levels.contains { $0.edits.isEdited } }

    func confirmDiscardingEdits() async -> Bool {
        guard !levels.contains(where: { $0.edits.isSaving }) else { return false }
        // Saves from other apps first: they may still join the changes asked about next.
        guard await externalEdits.reviewBeforeClosing() else { return false }
        guard let editedIndex = levels.firstIndex(where: { $0.edits.isEdited }) else { return true }
        guard !levels[editedIndex].edits.isSaving else { return false }
        let originalLevels = levels, originalFolder = folder, originalSelection = selection
        if editedIndex != levels.count - 1 {
            navigate(to: "", levels: Array(levels.prefix(editedIndex + 1)), record: false)
        }
        let answer = await Prompts.present(.saveChanges(archive.name), on: editingWindow)
        let decision: EditSession.CloseDecision = switch answer.choice {
        case Prompt.SaveChoice.save: .save
        case Prompt.SaveChoice.discard: .discard
        default: .cancel
        }
        let saved = decision == .save ? await saveEdits() : false
        let allowed = EditSession.canClose(decision, saved: saved)
        if decision == .discard { editSession.discardChanges() }
        if originalLevels.map(\.id) != levels.map(\.id) {
            navigate(to: originalFolder, levels: originalLevels, selecting: originalSelection, record: false)
        }
        return allowed
    }

    /// Disk images are checked against their checksums in the background; browsing doesn't wait.
    @discardableResult
    func verifyDiskImage(using verify: @escaping (URL) async throws -> IntegrityReport = { try await ArchiveEngine.shared.verify($0) }) -> Task<Void, Never>? {
        let target = level
        guard target.archive.format == .dmg, let url = target.archive.source?.url else { return nil }
        let archiveID = target.archive.id
        let identity = target.edits.identity
        return Task { [weak self, weak target] in
            let finding: CheckupFinding
            do {
                let report = try await verify(url)
                // Raw images have no block checksums: never say they match.
                finding = report.basis == .blocks && report.coverage == .all ? Checkup.diskImageFinding(damaged: nil)
                    : Checkup.integrityFinding(report)
            } catch {
                let error = EngineError(error)
                // Only bad data is damage; not a full disk, or an image without blocks to test.
                guard error.failure == .failed else { return }
                finding = Checkup.diskImageFinding(damaged: error.message)
            }
            guard !Task.isCancelled, let self, !self.isClosed, let target,
                  self.levels.contains(where: { $0 === target }), target.archive.source?.url == url,
                  target.archive.format == .dmg, !target.edits.changedOnDisk else { return }
            if let identity {
                guard target.edits.identity == identity, (try? FileIdentity(of: url)) == identity else { return }
            } else {
                guard target.archive.id == archiveID else { return }
            }
            target.archive.record(integrity: finding)
            target.savedArchive.record(integrity: finding)
        }
    }

    /// The single app or installer package at the top of a disk image (or archive), if that's
    /// clearly what it's for.
    static func suggestedSelection(in archive: Archive) -> ArchiveEntry.ID? {
        archive.installable?.id
    }

    /// With nothing selected, what Actions works on: the archive's one app or package, if that's
    /// what it's for (`Archive.installable`, the same item opening selects). Not while the listing
    /// is still coming in, when the top level may not be complete.
    var archiveTarget: ArchiveEntry? {
        guard selection.isEmpty, !isListing else { return nil }
        return archive.installable
    }

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Edit › Find…: put the keyboard in the search field (opening it if the toolbar folded it).
    func focusSearch() { searchFocusRequest += 1 }

    /// Selected entries in path order (looked up, not filtered: the list may hold 100,000 rows).
    var selectedEntries: [ArchiveEntry] { selectedNow.all }

    /// What an action on the selection works on: a file selected along with the folder it's in
    /// goes with the folder, once.
    var actionEntries: [ArchiveEntry] { selectedNow.outermost }

    /// A row by its ID: an entry of this archive, or a search result inside an inner one.
    func listed(_ id: ArchiveEntry.ID) -> ArchiveEntry? { archive.entry(at: id) ?? nestedHits[id]?.entry }

    /// What a file's menu works on: everything selected when the file is part of that.
    func menuEntries(for entry: ArchiveEntry) -> [ArchiveEntry] {
        selection.count > 1 && selection.contains(entry.id) ? actionEntries : [entry]
    }

    /// Both of those, worked out once for each selection: Details, Actions, the menus and Quick Look
    /// all ask, and after ⌘A among 100,000 files each answer took a moment of its own.
    @ObservationIgnored private var selected: (archive: Archive.ID, all: [ArchiveEntry], outermost: [ArchiveEntry])?

    private var selectedNow: (archive: Archive.ID, all: [ArchiveEntry], outermost: [ArchiveEntry]) {
        // Read either way, so whoever shows them hears when they change.
        let selection = selection, archive = archive
        if let selected, selected.archive == archive.id { return selected }
        let all = selection.compactMap(archive.entry(at:)).sorted { $0.path < $1.path }
        let now = (archive.id, all, all.outermost)
        selected = now
        return now
    }

    /// Whether a folder that's also selected brings this entry along.
    func isInsideSelectedFolder(_ entry: ArchiveEntry) -> Bool {
        var parent = entry.parent
        while !parent.isEmpty {
            if selection.contains(parent), archive.entry(at: parent)?.isFolder == true { return true }
            parent = ArchiveEntry.parent(of: parent)
        }
        return false
    }

    /// The window is the archive's (#160): its name in the title (the inner one, inside a nested
    /// archive), what it is in the subtitle. Where you are inside it is the header's breadcrumbs.
    var title: String { archive.name }

    /// "ZIP archive · 17 files".
    var subtitle: String {
        [archive.kindName,
         String(localized: "\(archive.files.count) files")].joined(separator: " · ")
    }

    /// Where something in this archive sits, archive by archive and folder by folder, the way the
    /// breadcrumbs go: "Showcase.zip › Showcase › Docs", or "Outer.zip › Packages › Inner.zip"
    /// inside a nested archive. `folder` is a folder of the innermost archive ("" for its top level).
    func location(ofFolder folder: String) -> String {
        var parts: [String] = []
        for (index, level) in levels.enumerated() {
            parts.append(level.archive.name)
            let inside = index == levels.count - 1 ? folder
                : ((levels[index + 1].entryPath ?? "") as NSString).deletingLastPathComponent
            parts += PathParts.names(in: inside).map(String.init)
        }
        return parts.joined(separator: " › ")
    }

    /// A search result's place under its name: its folders inside this archive ("Showcase › Docs"),
    /// or the archive's name for its top level, never an abstract "Top level".
    func searchLocation(of entry: ArchiveEntry) -> String {
        entry.parent.isEmpty ? archive.name : PathParts.names(in: entry.parent).joined(separator: " › ")
    }

    /// A search result inside an inner archive: the way to that archive, then the folders inside it.
    func location(of hit: NestedHit) -> String {
        ([location(ofFolder: hit.container.parent), hit.container.name] + PathParts.names(in: hit.inner.parent).map(String.init))
            .joined(separator: " › ")
    }

    /// The selected search result, when it sits inside an inner archive.
    var selectedNestedHit: NestedHit? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return nestedHits[id]
    }

    /// Completed nested inspection only; never present partial coverage as complete.
    var searchOmissions: [NestedSearchOmission] {
        guard isSearching, let nested = level.nested, !nested.isLoading else { return [] }
        return nested.omissions.sorted { $0.container.path < $1.container.path }
    }

    var searchCoverageSummary: String? {
        let count = searchOmissions.count
        guard count > 0 else { return nil }
        return count == 1 ? String(localized: "1 inner archive was not searched.")
            : String(localized: "\(count) inner archives were not searched.")
    }

    /// Locating is deliberately separate from opening: no password UI or extraction here.
    func locateSearchOmission(_ omission: NestedSearchOmission) {
        guard searchOmissions.contains(omission) else { return }
        navigate(to: omission.container.parent, selecting: [omission.container.id])
    }

    /// "Indexing… 12,000 of 40,000" while a big archive's search index builds.
    var indexingProgress: String? {
        if isListing { return String(localized: "Listing… \(listedCount.formatted())") }
        let search = level.search
        if isSearching, let nested = level.nested, nested.isLoading {
            return nested.pending == 1 ? String(localized: "Looking inside 1 more archive…")
                : String(localized: "Looking inside \(nested.pending) more archives…")
        }
        guard level.indexTask != nil, level.indexed < search.total, search.total > 2_000 else { return nil }
        return String(localized: "Indexing… \(level.indexed.formatted()) of \(search.total.formatted())")
    }

    // MARK: - Contents

    /// `keepingPlace`: however short the list, its rows stay where they are on screen.
    private func refresh(keepingPlace: Bool = false) {
        // The canvas renders install destinations separately, not as selectable archive files.
        // Keep keyboard, range selection and Select All on the same entries as its file controls.
        let showsHelpers = showHelperItems && !showsInstallerCanvas
        // Folders open in place put their rows under their own, in the one list everything else
        // (ranges, Select All, dragging, scrolling) already works on. Only open folders are visited.
        let expanded = opensFoldersInPlace ? level.expanded : []
        var rows: [ArchiveEntry] = [], helpers = 0
        func add(_ folder: String) {
            let all = archive.children(of: folder, includingHelpers: true)
            helpers += all.reduce(0) { $0 + ($1.isHelper ? 1 : 0) }
            let shown = listed(showsHelpers ? all : all.filter { !$0.isHelper }, in: folder, helpers: showsHelpers)
            guard !expanded.isEmpty else { rows = shown; return }
            // Folders sort first, so the files after them need no look.
            let files = shown.firstIndex { !$0.isNavigable } ?? shown.endIndex
            for entry in shown[..<files] {
                rows.append(entry)
                if expanded.contains(entry.path) { add(entry.path) }
            }
            rows += shown[files...]
        }
        add(folder)
        helperItemCount = helpers
        if isSearching { rows = listedResults }
        // However the rows changed (an edit, another folder, a search), a long list is built again.
        // So is a shorter one in another order: moving its rows one by one takes longer still.
        let isReordered = shownSort != listSort
        shownSort = listSort
        if isListOnShow, keepingPlace || max(rows.count, visibleEntries.count) > (isReordered ? Self.reorderedListSize : Self.rebuiltListSize),
           !rows.lazy.map(\.id).elementsEqual(visibleEntries.lazy.map(\.id)) {
            NotificationCenter.default.post(name: Self.rowsWillChange, object: self, userInfo: [Self.rowsAreSorted: isReordered])
            listGeneration += 1
        }
        visibleEntries = rows
        positions = Dictionary(visibleEntries.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A layout can arrive after browsing began, or a person can return from List/Search
        // with a helper selected. Hidden selections must not survive that handoff.
        if showsInstallerCanvas, selection.contains(where: { archive.entry(at: $0)?.isHelper == true }) {
            select(selection.filter { archive.entry(at: $0)?.isHelper != true })
        }
    }

    /// Another view of the same place. Rows inside a folder open in the list have no place of
    /// their own in icons, so the selection moves to the folder; Columns can show them, so it does.
    /// A selected folder's contents stand in the next column there, as they do after a click on it.
    private func presentationChanged() {
        refresh()
        if !isInGlance, viewMode == .columns, !isSearching {
            let inside = selection.filter { positions[$0] == nil && rowOnShow(over: $0) != nil }
            let parents = Set(inside.map(ArchiveEntry.parent(of:)))
            if inside.count == selection.count, parents.count == 1, let parent = parents.first {
                if inside.count == 1, let entry = inside.first.flatMap(archive.entry(at:)) { columnSelect(entry) }
                else { folder = parent; scrollToSelection() }
                return
            }
            if selection.count == 1, let entry = selection.first.flatMap(archive.entry(at:)),
               entry.isNavigable, positions[entry.id] != nil {
                columnSelect(entry)
                return
            }
        }
        keepSelectionOnShow(scroll: true)
        scrollToSelection()
    }

    /// Changing views keeps the place: the new one would start at its top. It scrolls to the file the
    /// keyboard is on, or the first one selected.
    private func scrollToSelection() {
        historyScrollTarget = nil
        scrollTarget = cursor.flatMap { selection.contains($0) ? $0 : nil }
            ?? selection.min { (positions[$0] ?? .max) < (positions[$1] ?? .max) }
    }

    /// Other files in the same view stay scrolled to where the last ones were: a folder opened from
    /// far down a long one began in its middle. Columns have a view for each folder.
    private func scrollToTop() {
        if shownAs != .columns { historyScrollTarget = visibleEntries.first?.id }
    }

    // MARK: - Folders open in place

    /// The files show as a list, where a folder can open under its own row (#450). Search results
    /// are matches from everywhere, not a tree, and the other views show one folder at a time.
    var opensFoldersInPlace: Bool { !isSearching && showsList }

    private var showsList: Bool { !showsInstallerCanvas && (isInGlance ? glanceViewMode == .list : viewMode == .list) }

    /// A folder with something to show under it. An empty one, or one with only hidden helper
    /// items, has nothing to open; packages and inner archives open as places of their own.
    func canOpenInPlace(_ entry: ArchiveEntry) -> Bool {
        entry.isNavigable && archive.index.hasChildren(entry.path, includingHelpers: showHelperItems)
    }

    /// Changes when the list should be built again rather than updated. SwiftUI's `Table` (macOS 27)
    /// updates every row it has when any come or go, in time that grows with the square of their
    /// number: one folder opening among 100,000 rows took 6 s, and building that list takes 0.1 s.
    /// `TableClickSelection` keeps the scroll position and the keyboard where they were.
    private(set) var listGeneration = 0
    /// Posted by a model before its long list is built again, while the rows are still as they were.
    nonisolated static let rowsWillChange = Notification.Name("StowListRowsWillChange")
    /// Its detail: whether the rows are only put in another order.
    nonisolated static let rowsAreSorted = "sorted"
    /// Past this many rows, building the list is quicker than updating it.
    static let rebuiltListSize = 10_000
    /// The same for a list whose rows all change places.
    static let reorderedListSize = 500
    @ObservationIgnored private var shownSort = ListSort.standard

    func isOpenInPlace(_ entry: ArchiveEntry) -> Bool { level.expanded.contains(entry.path) }

    /// How far a row sits under the folder on show: 0 for its own items.
    func depth(of entry: ArchiveEntry) -> Int {
        guard opensFoldersInPlace else { return 0 }
        func slashes(_ path: String) -> Int { path.utf8.reduce(0) { $0 + ($1 == UInt8(ascii: "/") ? 1 : 0) } }
        return max(0, slashes(entry.path) - (folder.isEmpty ? 0 : slashes(folder) + 1))
    }

    /// Opens or closes folders under their rows. Folders inside a closed one keep their own state.
    func setOpenInPlace(_ isOpen: Bool, _ entries: [ArchiveEntry]) {
        guard opensFoldersInPlace, finishRename() else { return }
        let paths = entries.filter { isOpenInPlace($0) != isOpen && (!isOpen || canOpenInPlace($0)) }.map(\.path)
        guard !paths.isEmpty else { return }
        if isOpen { level.expanded.formUnion(paths) } else { level.expanded.subtract(paths) }
        refresh()
        keepSelectionOnShow()
    }

    /// Right opens the selected folders, then steps into an open one; Left closes them, then steps
    /// out to the folder a row is in. False when there's nothing for the key to do.
    func disclose(_ direction: Direction) -> Bool {
        guard opensFoldersInPlace, direction == .left || direction == .right else { return false }
        let folders = selectedEntries.filter { $0.isNavigable && positions[$0.id] != nil }
        let open = folders.filter(isOpenInPlace).filter(canOpenInPlace)
        let only = selection.count == 1 ? selection.first : nil
        if direction == .right {
            let closed = folders.filter { !isOpenInPlace($0) && canOpenInPlace($0) }
            if !closed.isEmpty {
                setOpenInPlace(true, closed)
            } else if !open.isEmpty, let only, let row = positions[only], row + 1 < visibleEntries.count {
                select([visibleEntries[row + 1].id], scroll: true)
            } else {
                return false
            }
        } else if !open.isEmpty {
            setOpenInPlace(false, open)
        } else if let only, let parent = rowOnShow(over: only) {
            select([parent], scroll: true)
        } else {
            return false
        }
        return true
    }

    /// Whether `folder`'s own items are rows here: it's the folder on show, or open under its row.
    func showsContents(of folder: String) -> Bool {
        folder == self.folder || (level.expanded.contains(folder) && opensFoldersInPlace && positions[folder] != nil)
    }

    /// The nearest folder above `path` that has a row here.
    private func rowOnShow(over path: String) -> String? {
        var parent = ArchiveEntry.parent(of: path)
        while !parent.isEmpty, parent != folder {
            if positions[parent] != nil { return parent }
            parent = ArchiveEntry.parent(of: parent)
        }
        return nil
    }

    /// Selected rows that went away with the folder they were in leave the selection, so no action
    /// works on something out of sight. If they were all of it, their folder takes their place.
    private func keepSelectionOnShow(scroll: Bool = false) {
        if let path = renamingPath, positions[path] == nil, rowOnShow(over: path) != nil { renamingPath = nil }
        var gone: Set<ArchiveEntry.ID> = [], folders: Set<ArchiveEntry.ID> = []
        for id in selection where positions[id] == nil {
            guard let folder = rowOnShow(over: id) else { continue }
            gone.insert(id)
            folders.insert(folder)
        }
        if !gone.isEmpty {
            let left = selection.subtracting(gone)
            select(left.isEmpty ? folders : left, scroll: scroll)
        } else if let cursor, positions[cursor] == nil, rowOnShow(over: cursor) != nil {
            select(selection)
        }
    }

    private func runSearch() {
        // Nothing is searched until every name is known, but what's typed still decides what shows.
        guard !isListing else { refresh(); return }
        searchTask?.cancel()
        guard isSearching else {
            let hadResults = !searchResults.isEmpty
            searchResults = []
            nestedHits = [:]
            refresh()
            if hadResults {
                scrollToSelection()
                if scrollTarget == nil { scrollToTop() }
            }
            return
        }
        prepareSearch()
        let level = level, query = query, helpers = showHelperItems
        let index = level.search
        startNestedSearch(level)
        let nested = level.nested
        searchTask = Task { [weak self] in
            let complete = index.isComplete && nested?.isLoading != true
            let results = await index.search(query, includingHelpers: helpers)
            guard !Task.isCancelled else { return }
            let hits = await nested?.search(query, includingHelpers: helpers) ?? []
            guard let self, !Task.isCancelled, !self.isClosed, level === self.level,
                  index === level.search, nested === level.nested, query == self.query else { return }
            self.nestedHits = Dictionary(hits.map { ($0.entry.id, $0) }, uniquingKeysWith: { first, _ in first })
            self.searchResults = results + hits.map(\.entry)
            self.refresh()
            // Best matches first, for each new search; not again as its results grow. A first look that
            // found nothing doesn't count: what comes next would stay where the folder was scrolled to.
            if self.shownQuery != query, !self.visibleEntries.isEmpty {
                self.scrollToTop()
                self.shownQuery = query
            }
            if let restore = self.pendingSearchRestore {
                // A restored target may be missing from a partial index. Resolve the whole
                // snapshot once indexing and nested inspection finish.
                if complete {
                    self.pendingSearchRestore = nil
                    self.select((restore.selection ?? []).filter { self.positions[$0] != nil })
                    self.historyScrollTarget = restore.scrollAnchor.flatMap { self.positions[$0] != nil ? $0 : nil }
                    self.searchScrollAnchor = self.historyScrollTarget
                }
            } else {
                let valid = self.selection.filter { self.positions[$0] != nil }
                if valid != self.selection { self.select(valid) }
            }
        }
    }

    /// The first search in a level reads the archives inside it, once; results grow as each is read.
    private func startNestedSearch(_ level: Level) {
        guard level.nested == nil, let loader = nestedLoader else { return }
        let nested = NestedSearch(archive: level.archive)
        level.nested = nested
        guard !nested.isEmpty else { return }
        let archive = level.archive
        level.nestedTask = Task { [weak self, weak level] in
            await nested.load(in: archive, with: loader) {
                guard let self, let level, level.nested === nested, self.level === level, self.isSearching else { return }
                self.runSearch()
            }
        }
    }

    /// Opens the inner archive a search result sits in, with the result selected.
    func showNested(_ hit: NestedHit) {
        openInside(hit.container, revealing: hit.inner)
    }

    /// Folding every path can cost more than the listing itself. Start when Search opens,
    /// or when a query arrives directly (including a restored history location).
    func prepareSearch() {
        let level = level
        guard !isClosed, !isListing, level.indexTask == nil, !level.search.isComplete else { return }
        let entries = level.archive.index.visible + level.archive.index.helpers
        let search = level.search
        level.indexTask = Task { [weak self, weak level] in
            var lastSearch = ContinuousClock.now
            await search.build(entries) { count in
                await MainActor.run {
                    guard level?.search === search else { return }
                    level?.indexed = count
                    // Results grow as the index does. Search the newly indexed part now and then,
                    // not every chunk: replacing 100,000 results costs the list a moment each time.
                    let complete = count >= search.total
                    guard let self, self.isSearching, self.level === level,
                          complete || ContinuousClock.now - lastSearch > .milliseconds(750) else { return }
                    lastSearch = .now
                    self.runSearch()
                }
            }
        }
    }

    // MARK: - Navigation

    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex < history.count - 1 }
    var canGoUp: Bool { !folder.isEmpty || levels.count > 1 }

    private var location: Location { Location(levels: levels, folder: folder) }

    func recordSearchScrollAnchor(_ id: ArchiveEntry.ID) {
        topEntry = id
        guard isSearching, pendingSearchRestore == nil, historyScrollTarget == nil, positions[id] != nil else { return }
        searchScrollAnchor = id
    }

    private func rememberLocation() {
        var current = pendingSearchRestore ?? location
        if pendingSearchRestore == nil {
            current.query = query
            current.selection = isSearching || !selection.isEmpty ? selection : nil
            current.scrollAnchor = searchScrollAnchor
        }
        history[historyIndex] = current
    }

    /// Shows `folder` (in `levels`, default the current chain), selecting `selecting`.
    func navigate(to folder: String, levels newLevels: [Level]? = nil, selecting: Set<ArchiveEntry.ID> = [],
                  record: Bool = true) {
        guard finishRename() else { return }
        let from = location
        let target = Location(levels: newLevels ?? levels, folder: folder,
                              selection: selecting.isEmpty ? nil : selecting)
        // Revealing a result in the current folder is still a distinct history visit.
        if record, !target.isSamePlace(as: from) || isSearching {
            rememberLocation()
            history = Array(history.prefix(historyIndex + 1)) + [target]
            if history.count > 200 { history.removeFirst(history.count - 200) }
            historyIndex = history.count - 1
        }
        apply(target)
    }

    private func apply(_ target: Location, fallbackSelection: Set<ArchiveEntry.ID> = [], restoringHistory: Bool = false) {
        searchTask?.cancel()
        pendingSearchRestore = nil
        searchScrollAnchor = nil
        historyScrollTarget = nil
        scrollTarget = nil
        query = ""
        searchResults = []
        nestedHits = [:]

        // A saved inner level is only reachable while its container remains in its parent.
        var reachable = [target.levels[0]]
        for child in target.levels.dropFirst() {
            if restoringHistory {
                guard let path = child.entryPath, reachable.last?.archive.entry(at: path) != nil else { break }
            }
            reachable.append(child)
        }
        let levelChanged = reachable.map(\.id) != levels.map(\.id)
        levels = reachable
        editingWindow?.isDocumentEdited = levels.contains { $0.edits.isEdited }
        let reachesTarget = reachable.count == target.levels.count
        if !reachesTarget {
            folder = ""
        } else if target.folder.isEmpty || archive.entry(at: target.folder)?.isNavigable == true {
            folder = target.folder
        } else {
            folder = EditSession.nearestExistingParent(target.folder, in: level.edits.pending)
        }
        refresh()
        if levelChanged { quickLook.close() }

        if reachesTarget, !target.query.isEmpty {
            select([])
            query = target.query
            if isSearching { pendingSearchRestore = target }
        } else {
            let ids = reachesTarget ? target.selection ?? fallbackSelection : []
            select(ids.filter { positions[$0] != nil }, scroll: true)
            if scrollTarget == nil { scrollToTop() }
        }
    }

    private func visitHistory(_ index: Int) {
        guard finishRename() else { return }
        let from = location
        rememberLocation()
        historyIndex = index
        let target = history[index]
        apply(target, fallbackSelection: cameFrom(from, to: target), restoringHistory: true)
    }

    func goBack() {
        guard canGoBack else { return }
        visitHistory(historyIndex - 1)
    }

    func goForward() {
        guard canGoForward else { return }
        visitHistory(historyIndex + 1)
    }

    /// Up One Level: the enclosing folder, or out of a nested archive to where it sits.
    /// When the parent is already behind us in history, move the index there so Forward
    /// can restore the deeper folder (unlike a fresh navigate, which would truncate).
    func goUp() {
        if !folder.isEmpty {
            let parent = (folder as NSString).deletingLastPathComponent
            let levelIDs = levels.map(\.id)
            if let idx = history[..<historyIndex].lastIndex(where: {
                $0.folder == parent && $0.levels.map(\.id) == levelIDs
            }) {
                visitHistory(idx)
                return
            }
            navigate(to: parent, selecting: [folder])
        } else if levels.count > 1, let entryPath = level.entryPath {
            navigate(to: (entryPath as NSString).deletingLastPathComponent, levels: Array(levels.dropLast()),
                     selecting: [entryPath])
        }
    }

    /// Going back out of somewhere selects the thing you went into, like Finder.
    private func cameFrom(_ from: Location, to: Location) -> Set<ArchiveEntry.ID> {
        if from.levels.count > to.levels.count, from.levels.prefix(to.levels.count).map(\.id) == to.levels.map(\.id),
           let path = from.levels[to.levels.count].entryPath {
            return Set([childOnTheWay(to: path, from: to.folder)].compactMap(\.self))
        }
        guard from.levels.map(\.id) == to.levels.map(\.id) else { return [] }
        return Set([childOnTheWay(to: from.folder, from: to.folder)].compactMap(\.self))
    }

    private func childOnTheWay(to path: String, from folder: String) -> String? {
        guard let first = ArchiveEntry.path(of: path, inside: folder).flatMap(PathParts.first) else { return nil }
        return folder.isEmpty ? String(first) : folder + "/" + first
    }

    /// The path bar: each archive in the chain, then the folders inside it.
    struct PathSegment: Identifiable {
        let id: String
        let title: String
        let isArchive: Bool
        let levelCount: Int
        let folder: String
        let format: ArchiveFormat?
    }

    var pathSegments: [PathSegment] {
        var segments: [PathSegment] = []
        for (index, level) in levels.enumerated() {
            segments.append(PathSegment(id: "\(index):", title: level.archive.name, isArchive: true,
                                        levelCount: index + 1, folder: "", format: level.archive.format))
            let inside = index == levels.count - 1 ? folder
                : ((levels[index + 1].entryPath ?? "") as NSString).deletingLastPathComponent
            var path = ""
            for component in PathParts.names(in: inside).map(String.init) {
                path = path.isEmpty ? component : path + "/" + component
                segments.append(PathSegment(id: "\(index):\(path)", title: component, isArchive: false,
                                            levelCount: index + 1, folder: path, format: nil))
            }
        }
        return segments
    }

    func go(to segment: PathSegment) {
        let target = Array(levels.prefix(segment.levelCount))
        let inside = segment.levelCount < levels.count ? levels[segment.levelCount].entryPath : (folder.isEmpty ? nil : folder)
        let came = inside.flatMap { childOnTheWay(to: $0, from: segment.folder) }
        navigate(to: segment.folder, levels: target, selecting: Set([came].compactMap(\.self)))
    }

    // MARK: - Selection

    func select(_ ids: Set<ArchiveEntry.ID>, scroll: Bool = false) {
        selection = ids
        let first = ids.min { (positions[$0] ?? .max) < (positions[$1] ?? .max) }
        anchor = first
        cursor = first
        if scroll { scrollTarget = first }
    }

    /// A click on a file in icons or columns. False leaves the keyboard where it is: `inName` places
    /// the cursor in the name being edited, and a name that can't be used keeps its field.
    func clickFile(_ entry: ArchiveEntry, modifiers: NSEvent.ModifierFlags = [], inName: Bool = false, inColumns: Bool = false) -> Bool {
        guard renamingPath != entry.path || !inName, finishRename() else { return false }
        // Its own name may be the one that just changed: it stays selected.
        guard let entry = archive.entry(at: entry.path) ?? nestedHits[entry.id]?.entry else { return true }
        if inColumns { columnSelect(entry, modifiers: modifiers) } else { click(entry, modifiers: modifiers) }
        return true
    }

    /// A click beside the files finishes a rename, with the file still selected, or selects nothing.
    /// In columns it's in the column of `folder`, which becomes the last one.
    func clickEmptySpace(inColumn folder: String? = nil) -> Bool {
        let wasRenaming = renamingPath != nil
        guard finishRename() else { return false }
        guard !wasRenaming else { return true }
        if let folder { self.folder = folder }
        select([])
        return true
    }

    /// A click, with Finder's modifiers: ⌘ toggles, ⇧ extends from the anchor.
    func click(_ entry: ArchiveEntry, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            if selection.contains(entry.id) { selection.remove(entry.id) } else { selection.insert(entry.id) }
            anchor = entry.id
            cursor = entry.id
        } else if modifiers.contains(.shift), let anchor, let from = positions[anchor], let to = positions[entry.id] {
            selection = Set(visibleEntries[min(from, to)...max(from, to)].map(\.id))
            cursor = entry.id
        } else {
            select([entry.id])
        }
    }

    /// A marquee drag: `ids` under the rectangle, added to `base` when ⇧ or ⌘ was held.
    func marquee(_ ids: Set<ArchiveEntry.ID>, base: Set<ArchiveEntry.ID>, toggling: Bool) {
        selection = toggling ? base.symmetricDifference(ids) : ids
        if let first = ids.min(by: { (positions[$0] ?? .max) < (positions[$1] ?? .max) }) {
            cursor = first
            if anchor == nil || !toggling { anchor = first }
        }
    }

    func position(of id: ArchiveEntry.ID) -> Int? { positions[id] }

    /// The list's table changed the selection itself; keep the keyboard's place in step.
    func selectionDidChange() {
        if let cursor, selection.contains(cursor) { return }
        let first = selection.min { (positions[$0] ?? .max) < (positions[$1] ?? .max) }
        cursor = first
        anchor = first
    }

    /// How the files show right now. Glance has rows or icons of its own, and a search in Columns is a
    /// list of matches. Whoever moves the selection without being one of those views goes by it: the
    /// Quick Look panel's arrow keys followed the Browser's view in Glance, and ended a search.
    private var shownAs: ViewMode {
        if isInGlance { return glanceViewMode == .list ? .list : .grid }
        return viewMode == .columns && isSearching ? .list : viewMode
    }

    /// A table is what's on show, a search in Columns included.
    var isListOnShow: Bool { shownAs == .list && !showsInstallerCanvas }

    /// Edit > Select All: everything in the folder; in columns, everything in the column the
    /// selection is in.
    func selectAll(in presentation: ViewMode? = nil) {
        guard (presentation ?? shownAs) == .columns,
              let current = cursor.flatMap(archive.entry(at:)) else {
            selection = Set(visibleEntries.map(\.id))
            return
        }
        folder = current.parent
        selection = Set(archive.children(of: current.parent, includingHelpers: showHelperItems).map(\.id))
    }

    /// Arrow keys: in the grid by rows and columns, in the list by rows. ⇧ extends.
    func move(_ direction: Direction, extending: Bool = false, in presentation: ViewMode? = nil) {
        let viewMode = presentation ?? shownAs
        if viewMode == .columns {
            // The folder on show may be empty: the keyboard is in the column it was picked from.
            moveInColumns(direction, extending: extending)
            return
        }
        guard !visibleEntries.isEmpty else { return }
        let step: Int
        switch (viewMode, direction) {
        case (.grid, .left): step = -1
        case (.grid, .right): step = 1
        case (_, .up): step = viewMode == .grid ? -gridColumns : -1
        case (_, .down): step = viewMode == .grid ? gridColumns : 1
        default: return
        }
        let current = cursor.flatMap { positions[$0] }
        let last = visibleEntries.count - 1
        var next = current.map { max(0, min(last, $0 + step)) } ?? (step > 0 ? 0 : last)
        // Up from the first row of icons and Down from the last have nowhere to go. Down onto a short
        // last row, where nothing is right below, goes to its end.
        if viewMode == .grid, direction == .up || direction == .down, let current,
           current / gridColumns == (step < 0 ? 0 : last / gridColumns) { next = current }
        let id = visibleEntries[next].id
        if extending, let anchor, let from = positions[anchor] {
            selection = Set(visibleEntries[min(from, next)...max(from, next)].map(\.id))
            cursor = id
        } else {
            selection = [id]
            anchor = id
            cursor = id
        }
        scrollTarget = id
    }

    /// Column view: Up/Down within the column, Right into a folder, Left back to its parent.
    private func moveInColumns(_ direction: Direction, extending: Bool) {
        guard let current = cursor.flatMap(archive.entry(at:)) ?? visibleEntries.first else { return }
        let siblings = archive.children(of: current.parent, includingHelpers: showHelperItems)
        guard cursor != nil else {
            columnSelect(current)
            return
        }
        switch direction {
        case .up, .down:
            guard let index = siblings.firstIndex(where: { $0.id == current.id }) else { return }
            let next = max(0, min(siblings.count - 1, index + (direction == .down ? 1 : -1)))
            columnSelect(siblings[next], modifiers: extending ? .shift : [])
            scrollTarget = siblings[next].id
        case .right:
            if current.isNavigable, let first = archive.children(of: current.path, includingHelpers: showHelperItems).first {
                columnSelect(first)
            }
        case .left:
            if !current.parent.isEmpty, let parent = archive.entry(at: current.parent) { columnSelect(parent) }
        }
    }

    /// In column view a selected folder opens as the next column; a file shows beside its column.
    func columnSelect(_ entry: ArchiveEntry, modifiers: NSEvent.ModifierFlags = []) {
        if !modifiers.intersection([.command, .shift]).isEmpty, entry.parent == cursor.flatMap(archive.entry(at:))?.parent {
            let siblings = archive.children(of: entry.parent, includingHelpers: showHelperItems)
            if modifiers.contains(.command) {
                if selection.contains(entry.id) { selection.remove(entry.id) } else { selection.insert(entry.id) }
            } else if let anchor, let from = siblings.firstIndex(where: { $0.id == anchor }),
                      let to = siblings.firstIndex(where: { $0.id == entry.id }) {
                selection = Set(siblings[min(from, to)...max(from, to)].map(\.id))
            }
            cursor = entry.id
            folder = entry.parent
            return
        }
        query = ""
        folder = entry.isNavigable ? entry.path : entry.parent
        selection = [entry.id]
        anchor = entry.id
        cursor = entry.id
        scrollTarget = entry.id
    }

    /// Typing a name's first letters selects it.
    func typeSelect(_ text: String, in presentation: ViewMode? = nil) {
        let viewMode = presentation ?? shownAs
        let now = Date.now
        typeahead.text = now.timeIntervalSince(typeahead.at) > 1 ? text : typeahead.text + text
        typeahead.at = now
        let prefix = SearchIndex.fold(typeahead.text)
        let pool = viewMode == .columns
            ? archive.children(of: cursor.flatMap(archive.entry(at:))?.parent ?? folder, includingHelpers: showHelperItems)
            : visibleEntries
        guard let match = pool.first(where: { SearchIndex.fold($0.name).hasPrefix(prefix) }) else { return }
        if viewMode == .columns { columnSelect(match) } else { select([match.id], scroll: true) }
    }

    // MARK: - Opening

    func open(_ entry: ArchiveEntry) {
        if let hit = nestedHits[entry.id] {
            showNested(hit)
        } else if entry.isNavigable {
            navigate(to: entry.path)
        } else if archive.dropTargets.contains(where: { $0.path == entry.path }) {
            // The image's "drag here" shortcut points at this Mac's folder, not at anything inside.
            select([entry.id])
        } else if archive.source == nil {
            entry.kind == .archive ? run(.openInside, on: [entry]) : run(.quickLook, on: [entry])
        } else if entry.kind == .archive {
            openInside(entry)
        } else if entry.isPackage {
            select([entry.id])
            toggleQuickLook()
        } else {
            openWithDefaultApp([entry])
        }
    }

    func showPackageContents(_ entry: ArchiveEntry) {
        if entry.isFolder {
            navigate(to: entry.path)
        } else {
            openInside(entry) // .docx, .epub, .jar …: ZIPs by another name
        }
    }

    /// Space / ⌘Y. Shows the selection in the Quick Look panel; arrow keys keep moving the selection.
    func toggleQuickLook() {
        if quickLook.isActive {
            quickLook.close()
        } else if !selection.isEmpty, !passwords.isAsking {
            quickLook.show()
        }
    }

    /// Extracts to Stow's preview folder and opens with the default app, read-only.
    func openWithDefaultApp(_ entries: [ArchiveEntry]) {
        let files = entries.filter { !$0.isFolder }
        guard !files.isEmpty, archive.source != nil else { return }
        let archive = archive
        // A large one shows its progress, unless a running step has the capsule.
        let showsProgress = !isRunningStep && files.reduce(Int64(0)) { $0 + $1.size } > 24 << 20
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                var urls: [URL] = []
                for entry in files {
                    urls.append(try await previewFile(for: entry, in: archive) { fraction in
                        if showsProgress { Task { @MainActor in self.advance(to: fraction) } }
                    })
                }
                guard !Task.isCancelled else { return }
                for url in urls { NSWorkspace.shared.open(url) }
                if showsProgress { withAnimation(Motion.current(Motion.exit)) { activity = nil } }
            } catch {
                report(error, step: .quickLook, count: files.count) { [weak self] in self?.openWithDefaultApp(entries) }
            }
        }
        if showsProgress {
            activityTask?.cancel()
            activity = Activity(step: .quickLook, itemCount: files.count, phase: .running(0))
            activityTask = task
        } else {
            openTask?.cancel()
            openTask = task
        }
    }

    // MARK: - Editing in another app

    /// Whether the entry can be edited in another app: a file of an open ZIP or 7Z that Stow can change
    /// itself. Archives inside archives and everything read-only keep the ordinary Open.
    func canEditExternally(_ entry: ArchiveEntry) -> Bool {
        guard levels.count == 1, !isListing, archive.source != nil, nestedHits[entry.id] == nil,
              !entry.isFolder, ![.archive, .app, .installer].contains(entry.kind),
              ExternalEdits.accepts(editSession.format), !editSession.isSaving, !editSession.isLink(entry.path) else { return false }
        return editSession.refusal(for: [entry.path]) == nil
    }

    /// Opens a working copy in `app`, or in the usual one. What's saved there becomes an unsaved change
    /// here; the archive is written only by Save.
    func editExternally(_ entry: ArchiveEntry, in app: URL? = nil) {
        guard canEditExternally(entry) else { return }
        if case .running = activity?.phase { return }
        activityTask?.cancel()
        // Its timer has just been stopped with it.
        if activity?.phase == .done { activity = nil }
        activityTask = Task { [weak self] in
            guard let self else { return }
            let isLarge = entry.size > 24 << 20
            if isLarge { activity = Activity(step: .quickLook, itemCount: 1, phase: .running(0), name: entry.name) }
            do {
                try await externalEdits.edit(entry, in: app) { id, store in
                    try await self.extractForEditing(entry, near: store.folder(id))
                }
                if isLarge { withAnimation(Motion.current(Motion.exit)) { activity = nil } }
            } catch {
                report(error, step: .quickLook, count: 1, name: entry.name) { [weak self] in self?.editExternally(entry, in: app) }
            }
        }
    }

    /// The entry as it is now, unsaved changes included, with its own permissions and Mac details.
    private func extractForEditing(_ entry: ArchiveEntry, near folder: URL) async throws -> (file: URL, discard: () async -> Void) {
        let root = levels[0]
        if let staged = root.edits.source(for: entry.path) { return (staged, {}) }
        let archive = root.savedArchive
        guard let saved = archive.entry(at: root.edits.originalPath(for: entry.path)) else { throw EngineError(.failed) }
        let (staged, password) = try await passwords.retrying(archive.name, for: .unlock, known: root.password ?? archive.source?.password,
                                                              vaultURL: archive.source?.url) { password in
            var input = archive
            input.source?.password = password
            return try await Extraction.stage(input, selection: [saved], near: folder, skipSystemFiles: false) { fraction in
                Task { @MainActor in self.advance(to: fraction) }
            }
        }
        if let password { rememberPassword(password, in: root) }
        guard FileManager.default.fileExists(atPath: staged.url(for: saved).path) else {
            await staged.discard()
            throw EngineError(.failed, String(localized: "“\(entry.name)” couldn’t be read from the archive."))
        }
        return (staged.url(for: saved), staged.discard)
    }

    /// A question about a save from another app waits on this archive's window, after any sheet that's
    /// up. Nil without a window to see it on.
    private func askOnWindow(_ prompt: Prompt) async -> Int? {
        while !isClosed, let window = editingWindow, window.isVisible {
            guard window.attachedSheet != nil else { return await Prompts.present(prompt, on: window).choice }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        return nil
    }

    /// Opens an archive inside this one in place; the path bar shows the chain.
    func openInside(_ entry: ArchiveEntry, revealing target: ArchiveEntry? = nil) {
        guard !isListing else { return }
        guard archive.source != nil else { return run(.openInside, on: [entry]) }
        guard !isRunningStep else { return NSSound.beep() }
        guard levels.count < Self.maxDepth else {
            activity = Activity(step: .openInside, itemCount: 1,
                                phase: failed(Failure(String(localized: "Stow opens archives up to \(Self.maxDepth) levels deep"),
                                                      advice: String(localized: "Extract this one first, then open it from Finder."),
                                                      code: ErrorCode(.open, .limit))))
            return
        }
        let archive = archive, parentLevels = levels
        let origin = location, originQuery = query, originHistoryIndex = historyIndex
        activityTask?.cancel()
        activityTask = Task { [weak self] in
            guard let self else { return }
            activity = Activity(step: .openInside, itemCount: 1, phase: .running(0))
            do {
                let url = try await previewFile(for: entry, in: archive) { fraction in
                    Task { @MainActor in self.advance(to: fraction * 0.9) }
                }
                previews.cache.pin(url)
                let (listing, password) = try await passwords.retrying(entry.name) { password in
                    try await ArchiveEngine.shared.list(url, password: password)
                }
                let inner = await Self.makeArchive(listing, url: url, name: entry.name, password: password)
                guard !Task.isCancelled else { return }
                guard !isClosed, location.isSamePlace(as: origin), query == originQuery,
                      historyIndex == originHistoryIndex, self.archive.id == archive.id else {
                    activity = nil
                    return
                }
                let level = Level(archive: inner, password: password, entryPath: entry.path)
                connectEdits(level)
                activity = nil
                if let target, target.isFolder {
                    navigate(to: target.path, levels: parentLevels + [level])
                } else {
                    navigate(to: target?.parent ?? "", levels: parentLevels + [level], selecting: target.map { [$0.id] } ?? [])
                }
            } catch {
                report(error, step: .openInside, count: 1, name: entry.name) { [weak self] in
                    self?.openInside(entry, revealing: target)
                }
            }
        }
    }

    @concurrent
    private static func makeArchive(_ listing: ArchiveListing, url: URL, name: String, password: String? = nil) async -> Archive {
        var archive = Archive(listing: listing, url: url, name: name)
        archive.source?.password = password
        return await DiskImageAliasLoader.prepare(archive, password: password)
    }

    /// The failed phase, kept for a problem report with where the task was (#455).
    private func failed(_ failure: Failure) -> Activity.Phase {
        ProblemLog.shared.record(failure, in: .browser, format: ProblemFormat(fileName: archive.name),
                                 progress: activity?.phase.progress, depth: levels.count - 1)
        // It may only have moved, with a folder above it; then Try Again finds it.
        if failure.kind == .fileGone { levels.first?.edits.lookForFile() }
        // Once the capsule has it, which a file opened beside a running step doesn't get.
        Task { if case .failed = activity?.phase { onStepFailed?() } }
        return .failed(failure)
    }

    /// `again` is what Try Again does: `run` didn't start this, so what it remembers is something else.
    private func report(_ error: any Error, step: NextStep, count: Int, name: String? = nil, again: @escaping () -> Void) {
        // Stopped, or replaced: whoever did that has the capsule now.
        guard !Task.isCancelled else { return }
        let error = EngineError(error)
        if isRunningStep, activity?.step != step {
            // Opening a file beside a running step, which keeps the capsule.
            guard error.failure != .cancelled else { return }
            _ = failed(Failure(error, step.failureOperation, name: name ?? archive.name))
            return NSSound.beep()
        }
        lastRun = again
        withAnimation(Motion.current(Motion.status)) {
            if error.failure == .cancelled {
                activity = nil
            } else {
                activity = Activity(step: step, itemCount: count,
                                    phase: failed(Failure(error, step.failureOperation, name: name ?? archive.name)))
            }
        }
    }

    // MARK: - Names

    /// Names stored in an older encoding, if any — the browser offers to read them another way.
    var legacyNames: [Data] { archive.source?.legacyNames ?? [] }

    func readNames(as encoding: NameEncoding?) {
        guard let source = archive.source, let listing = source.listing else { return }
        let aliasTargets = archive.aliasDropTargets
        var reread = Archive(listing: listing, url: source.url, name: archive.name,
                             nameEncoding: encoding, aliasDropTargets: aliasTargets)
        reread.record(archive.checkup.filter { finding in !reread.checkup.contains { $0.title == finding.title } })
        let level = level
        reread.source?.password = level.password
        level.savedArchive = Archive(listing: level.edits.base, url: source.url, name: archive.name,
                                     nameEncoding: encoding, aliasDropTargets: aliasTargets)
        level.savedArchive.source?.password = level.password
        level.edits.displayedPaths = reread.source?.storedPaths.shown ?? [:]
        level.archive = reread
        level.search = SearchIndex(total: reread.index.count + reread.index.helpers.count)
        level.indexed = 0
        level.nestedTask?.cancel()
        level.nested = nil
        selection = []
        if !folder.isEmpty, reread.entry(at: folder) == nil { folder = "" } else { refresh() }
        runSearch()
        if levels.first === level { loadInstallerCanvas() }
    }

    // MARK: - Next steps

    /// Runs a Next Step on the selection (or on `entries`); Extract with nothing selected extracts all.
    func run(_ step: NextStep, on entries: [ArchiveEntry]? = nil) {
        guard !isListing, !passwords.isAsking else { return }
        guard step == .quickLook || !isRunningStep else { return NSSound.beep() }
        // Only results inside other archives are selected: nothing here to act on, and not "everything".
        let selected = selectedEntries
        if entries == nil, selected.isEmpty, !selection.isEmpty { return }
        // Kept whole for extracting: a hidden helper item someone picked is wanted, though its
        // folder is picked too (`Extraction.stage`). Everything else works on each thing once.
        let again = entries ?? (selected.isEmpty ? nil : selected)
        let items = again?.outermost ?? archive.files
        if step != .quickLook { lastRun = { [weak self] in self?.run(step, on: again) } }
        guard archive.source != nil else {
            if step == .pack { return packSample(items) }
            // The sample's files are in the app: Quick Look shows them for real.
            if step == .quickLook {
                if let entries { select(Set(entries.map(\.id))) }
                return quickLook.show()
            }
            simulate(step, itemCount: items.count)
            return
        }
        switch step {
        case .extract: extract(again)
        case .moveToApplications: if let app = items.first { installApp(app) }
        case .installFonts: installFonts(items)
        case .openInstaller: if let package = items.first { openInstaller(package) }
        case .copyTo(let folder): copy(items, to: URL(filePath: folder, directoryHint: .isDirectory), step: step)
        case .quickLook:
            if let entries { select(Set(entries.map(\.id))) }
            quickLook.show()
        case .openInside: if let first = items.first { openInside(first) }
        case .pack: pack(again ?? items)
        }
    }

    func extractAll() {
        guard !isListing, !passwords.isAsking else { return }
        guard !isRunningStep else { return NSSound.beep() }
        lastRun = { [weak self] in self?.extractAll() }
        if archive.source != nil {
            extract(nil)
        } else {
            simulate(.extract, itemCount: archive.files.count)
        }
    }

    /// What a finished step leaves behind, for the done capsule.
    private struct Finished {
        var placed: [URL] = []
        var title: String?
        var findings: [CheckupFinding] = []
        /// Extract All and installs: keep/trash the archive and maybe close the window afterwards.
        var aftercare: (setting: Preferences.AfterwardsArchive, key: String, action: String)?

        init(placed: [URL] = [], title: String? = nil, findings: [CheckupFinding] = [],
             aftercare: (setting: Preferences.AfterwardsArchive, key: String, action: String)? = nil) {
            (self.placed, self.title, self.findings, self.aftercare) = (placed, title, findings, aftercare)
        }

        /// The capsule never says that all is done when something is missing.
        init(_ result: Extraction.Result, hasSelection: Bool) {
            self.init(placed: result.placed, title: BrowserModel.title(of: result, hasSelection: hasSelection), findings: result.findings)
        }
    }

    /// What the capsule says of an extraction instead of where it went; nil when all of it is there.
    private static func title(of result: Extraction.Result, hasSelection: Bool) -> String? {
        // Files chosen from a TAR are whole however it ended; only the archive may lack some.
        let hasChosen = hasSelection && result.report.end.map { $0 != .moreData } == true && result.hasEverythingAsked
        return result.isComplete || hasChosen ? nil : result.incompleteTitle
    }

    /// Progress → done (or failed) → gone, shared by every real step. Cancelling leaves nothing behind.
    /// `name` is what the step works on; `destination` and `needs` let a failure tell a full or
    /// read-only folder apart from a damaged archive.
    private func perform(_ step: NextStep, itemCount: Int, name: String? = nil, destination: @escaping () -> URL? = { nil },
                         needs bytes: Int64 = 0, prepare: (() async throws(EngineError) -> Void)? = nil,
                         _ work: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Finished) {
        activityTask?.cancel()
        runCount += 1
        let run = runCount
        activityTask = Task { [weak self] in
            guard let self else { return }
            let sourceForAftercare = archive.source.flatMap { ArchiveAftercare.Source.capture($0.url, volumes: $0.volumes) }
            let finished: Finished
            do {
                try await prepare?()
                guard !Task.isCancelled else { return }
                activity = Activity(step: step, itemCount: itemCount, phase: .running(0), name: name)
                finished = try await work { fraction in
                    Task { @MainActor in if self.runCount == run { self.advance(to: fraction) } }
                }
                // Stopped at the last moment, too, it leaves the archive where it is.
                guard !Task.isCancelled else { return }
            } catch {
                // Stopping takes the engine a moment, and the next step may have the capsule by now.
                guard !Task.isCancelled else { return }
                let failure = Failure(error, step.failureOperation, name: name ?? archive.name,
                                      destination: destination(), needs: bytes)
                withAnimation(Motion.current(Motion.status)) {
                    if EngineError(error).failure == .cancelled {
                        activity = nil
                    } else {
                        let phase = failed(failure)
                        activity?.phase = phase
                        if activity == nil {
                            activity = Activity(step: step, itemCount: itemCount, phase: phase, name: name)
                        }
                    }
                }
                return
            }
            archive.record(finished.findings)
            activity?.placed = finished.placed
            activity?.title = finished.title
            withAnimation(Motion.current(Motion.status)) { activity?.phase = .done }

            if let aftercare = finished.aftercare {
                let trashed = await ArchiveAftercare.apply(aftercare.setting, key: aftercare.key, sources: sourceForAftercare.map { [$0] } ?? [],
                                                           action: aftercare.action)
                if !trashed.isEmpty {
                    try? await Task.sleep(for: .seconds(1.2))
                    onArchiveGone?()
                    return
                }
                if Preferences.current.closeWindowAfter {
                    try? await Task.sleep(for: .seconds(1.2))
                    onCloseWindow?()
                    return
                }
            }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.current(Motion.exit)) { activity = nil }
        }
    }

    /// Asks where, then extracts through the engine; nil extracts everything.
    private func extract(_ selection: [ArchiveEntry]?) {
        var destination: URL?
        let archive = archive
        let counted = selection?.outermost ?? archive.files
        let bytes = counted.reduce(Int64(0)) { $0 + $1.size }
        perform(.extract, itemCount: counted.count, destination: { destination }, needs: bytes,
                prepare: { () async throws(EngineError) in
            destination = await ExtractDestination.choose(for: archive)
            if destination == nil { throw EngineError(.cancelled) }
        }) { [weak self, passwords] progress throws(EngineError) in
            guard let destination else { throw EngineError(.cancelled) }
            let options = Extraction.Options.current(resolve: ConflictPolicy().resolver)
            // Encrypted contents only need the password now; one that worked before is tried first.
            let result: Extraction.Result
            if archive.format == .zip, archive.isEncrypted, passwords.isWired {
                var attempt = archive
                if attempt.source?.password == nil, let url = attempt.source?.url {
                    attempt.source?.password = ArchivePasswordVault.recalled(for: url)
                }
                result = try await Extraction.run(attempt, selection: selection, to: destination, options: options,
                                                  passwords: passwords, onProgress: progress)
            } else {
                let (extracted, password) = try await passwords.retrying(archive.name, for: .extract,
                                                                      known: archive.source?.password,
                                                                      vaultURL: archive.source?.url) { password in
                    var attempt = archive
                    attempt.source?.password = password
                    return try await Extraction.run(attempt, selection: selection, to: destination, options: options,
                                                    onProgress: progress)
                }
                if let password { self?.rememberPassword(password) }
                result = extracted
            }
            var finished = Finished(result, hasSelection: selection != nil)
            if finished.title == nil, result.placed.isEmpty { finished.title = String(localized: "Nothing new — everything was already there") }
            if selection == nil && result.isComplete {
                finished.aftercare = (Preferences.current.afterExtractAll, Preferences.Key.afterExtractAll, String(localized: "Everything was extracted."))
            }
            return finished
        }
    }

    /// A file promise from a drag to Finder: extract `entries` into `folder` as they're dropped.
    func extractForDrop(_ entry: ArchiveEntry, to target: URL) async throws(EngineError) {
        guard !isRunningStep else { return try await place(entry, at: target, showsProgress: false) }
        // Stop reaches it through the task every step runs in.
        let work = Task { () async -> Result<Void, EngineError> in
            do throws(EngineError) { return .success(try await self.place(entry, at: target, showsProgress: true)) }
            catch { return .failure(error) }
        }
        activityTask?.cancel()
        activity = Activity(step: .extract, itemCount: 1, phase: .running(0))
        activityTask = Task { await withTaskCancellationHandler { _ = await work.value } onCancel: { work.cancel() } }
        try await work.value.get()
    }

    private func place(_ entry: ArchiveEntry, at target: URL, showsProgress: Bool) async throws(EngineError) {
        let scoped = target.startAccessingSecurityScopedResource()
        defer { if scoped { target.stopAccessingSecurityScopedResource() } }
        let sourceArchive = archive
        do {
            let staged = try await Extraction.stage(sourceArchive, selection: [entry],
                                                    near: target.deletingLastPathComponent(),
                                                    skipSystemFiles: Preferences.current.skipSystemFiles) { fraction in
                if showsProgress { Task { @MainActor in self.advance(to: fraction) } }
            }
            defer { await staged.discard() }
            try await Extraction.publishPromise(staged.url(for: entry), to: target,
                                                mark: await Quarantine.mark(of: sourceArchive.source?.url))
            let result = staged.result(one: true)
            if archive.id == sourceArchive.id {
                archive.record(result.findings)
            }
            guard showsProgress, !Task.isCancelled else { return }
            activity?.placed = [target]
            activity?.title = Self.title(of: result, hasSelection: true)
            withAnimation(Motion.current(Motion.status)) { activity?.phase = .done }
            dismissLater()
        } catch {
            // Finder is told either way. Its drop is over, and with it the leave to write there:
            // Try Again extracts the file, and asks where to.
            if showsProgress { report(error, step: .extract, count: 1) { [weak self] in self?.run(.extract, on: [entry]) } }
            throw EngineError(error)
        }
    }

    private func dismissLater() {
        activityTask?.cancel()
        activityTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.current(Motion.exit)) { self?.activity = nil }
        }
    }

    /// A password that worked stays with the open archive (memory only) for later steps and previews.
    private func rememberPassword(_ password: String) {
        rememberPassword(password, in: level)
    }

    func rememberPassword(_ password: String, in target: Level) {
        let changed = target.password != password
        target.password = password
        target.archive.source?.password = password
        target.savedArchive.source?.password = password
        if changed {
            previews.passwordDidChange()
            previewRevision += 1
        }
    }

    /// User-requested previews may ask; background thumbnails and hover previews never do.
    func previewFile(for entry: ArchiveEntry, in archive: Archive,
                     onProgress: (@Sendable (Double) -> Void)? = nil) async throws(EngineError) -> URL {
        let target = levels.first { $0.archive.id == archive.id }
        let (url, password) = try await passwords.retrying(archive.name, for: .unlock,
                                                          known: target?.password ?? archive.source?.password,
                                                          vaultURL: archive.source?.url) { password in
            try await self.previews.file(for: entry, in: archive, using: password, onProgress: onProgress)
        }
        if !Task.isCancelled, let password, let target { rememberPassword(password, in: target) }
        return url
    }

    /// Verify actual encrypted data: listing an ordinary ZIP doesn't test its password.
    /// Read one encrypted file inside the engine and discard its output, without writing to a
    /// user destination. A requested file takes precedence for ZIPs with different passwords.
    func unlockArchive(for entry: ArchiveEntry? = nil) {
        let target = level
        guard !isUnlocking, !isListing, let source = target.savedArchive.source,
              target.savedArchive.isEncrypted else { return }
        let encrypted = source.listing?.entries.filter { $0.isEncrypted && !$0.isFolder && !$0.isSymlink } ?? []
        let path = entry.flatMap { source.storedPaths[$0.path]?.first }
            ?? encrypted.min(by: { $0.size < $1.size })?.path
        guard let path else { return }
        isUnlocking = true
        unlockTask = Task { [weak self, passwords] in
            defer { self?.isUnlocking = false; self?.unlockTask = nil }
            do {
                let (_, password) = try await passwords.retrying(target.archive.name, for: .unlock,
                                                                  known: target.password, vaultURL: source.url) { password in
                    guard password != nil else { throw EngineError(.passwordRequired) }
                    let output = try await ArchiveEngine.shared.extract(source.url, paths: [path], password: password,
                                                                         excludeMacHelperFiles: false) { _ in }
                    ArchiveEngine.shared.discard(output)
                }
                guard !Task.isCancelled, let password, let self else { return }
                rememberPassword(password, in: target)
                quickLook.selectionChanged()
            } catch {
                if !Task.isCancelled {
                    self?.report(error, step: .quickLook, count: 1, name: target.archive.name) { [weak self] in
                        if self?.level === target { self?.unlockArchive(for: entry) }
                    }
                }
            }
        }
    }

    func cancelUnlocking() {
        unlockTask?.cancel()
    }

    /// Design review: the lock's checking state without an archive to check (`-StowLock checking`).
    func showUnlockingForDemo() {
        isUnlocking = true
    }

    /// Design review: back to locked, as when unlocking is cancelled (`-StowBurst lock`).
    func endUnlockingForDemo() {
        isUnlocking = false
    }

    /// Design review and layout tests: a step's capsule in any state, without running the step.
    func showActivityForDemo(_ activity: Activity?) {
        self.activity = activity
    }

    /// Design review: Details' Developer Verification with a verdict, for the sample's fictional app
    /// (`-StowScene details-app`).
    func showSignatureForDemo(_ verdict: CodeSignature.Verdict, for path: String) {
        signatures[path] = verdict
    }

    /// Where an app goes: the disk image's own "drag to Applications" shortcut, or /Applications.
    private func installFolder(for entry: ArchiveEntry) -> URL {
        if let override = FolderAccess.override { return override }
        let sibling = archive.dropTargets.first { $0.folder.hasSuffix("Applications") && ($0.path as NSString).deletingLastPathComponent == entry.parent }
        return sibling?.url ?? FolderAccess.applications
    }

    /// Access to the folder a step always uses, or to one chosen now after "Choose Another Folder". Call it before
    /// the step waits for anything.
    private func access(to usual: URL, for name: String, purpose: String) -> () async throws(EngineError) -> FolderAccess.Grant {
        guard asksForFolder else {
            return { () async throws(EngineError) in try await FolderAccess.request(usual, purpose: purpose) }
        }
        let chooseFolder = chooseFolder
        return { () async throws(EngineError) in
            guard let chosen = await chooseFolder(name) else { throw EngineError(.cancelled) }
            return try FolderAccess.use(chosen)
        }
    }

    private func installApp(_ entry: ArchiveEntry) {
        let archive = archive
        let target = installFolder(for: entry)
        var grant: FolderAccess.Grant?
        let access = access(to: target, for: Installer.displayName(entry.name),
                            purpose: String(localized: "To install “\(Installer.displayName(entry.name))”, Stow needs permission to add apps to this folder."))
        perform(.moveToApplications, itemCount: 1, name: Installer.displayName(entry.name), destination: { grant?.url ?? target },
                needs: entry.size, prepare: { () async throws(EngineError) in grant = try await access() }) { [weak self] progress in
            guard let grant else { throw EngineError(.cancelled) }
            defer { grant.release() }
            let outcome = try await Installer.installApp(entry, from: archive, into: grant.url,
                                                         removeQuarantine: Preferences.current.removeQuarantine,
                                                         ask: Prompts.ask, onProgress: progress)
            self?.signatures[entry.path] = outcome.verdict
            var findings = [Self.finding(outcome.verdict, app: entry.name)] + outcome.result.findings
            if outcome.quarantineRemoved == false {
                findings.append(CheckupFinding(severity: .info, title: String(localized: "Quarantine flag kept"),
                                               detail: String(localized: "macOS doesn’t let a sandboxed app remove it, so Gatekeeper checks “\(Installer.displayName(entry.name))” the first time it opens.")))
            }
            if !outcome.runInPlacePrepared {
                findings.append(CheckupFinding(severity: .caution, title: String(localized: "Move the app in Finder"),
                                               detail: String(localized: "“\(Installer.displayName(entry.name))” is installed, but macOS couldn’t prepare it to run from this folder. In Finder, move it to another folder and back before opening it.")))
            }
            let folder = FileManager.default.displayName(atPath: grant.url.path)
            return Finished(placed: [outcome.app],
                            title: outcome.title(in: folder),
                            findings: findings,
                            aftercare: outcome.isComplete
                                ? (Preferences.current.afterInstall, Preferences.Key.afterInstall, String(localized: "“\(Installer.displayName(entry.name))” is installed.")) : nil)
        }
    }

    private func installFonts(_ entries: [ArchiveEntry]) {
        let archive = archive
        let target = FolderAccess.override ?? FolderAccess.userFonts
        var grant: FolderAccess.Grant?
        perform(.installFonts(count: entries.count), itemCount: entries.count,
                name: entries.count == 1 ? entries[0].name : nil, destination: { grant?.url ?? target },
                prepare: { () async throws(EngineError) in
            grant = try await FolderAccess.request(target, purpose: String(localized: "To install fonts, Stow needs permission to add them to your font library."))
        }) { progress throws(EngineError) in
            guard let grant else { throw EngineError(.cancelled) }
            defer { grant.release() }
            let outcome = try await Installer.installFonts(entries, from: archive, into: grant.url, ask: Prompts.ask,
                                                           onProgress: progress)
            var title = outcome.installed.count == 1 ? String(localized: "Font installed") : String(localized: "\(outcome.installed.count) fonts installed")
            if !outcome.skipped.isEmpty { title += String(localized: " · \(outcome.skipped.count) already there") }
            if !outcome.unusable.isEmpty { title += String(localized: " · \(outcome.unusable.count) not installable") }
            return Finished(placed: outcome.installed, title: title,
                            aftercare: outcome.isComplete
                                ? (Preferences.current.afterInstall, Preferences.Key.afterInstall, String(localized: "The fonts are installed.")) : nil)
        }
    }

    private func openInstaller(_ entry: ArchiveEntry) {
        let archive = archive
        let beside = FolderAccess.override ?? archive.source?.url.deletingLastPathComponent() ?? FolderAccess.home
        var grant: FolderAccess.Grant?
        let access = access(to: beside, for: entry.name,
                            purpose: String(localized: "To open “\(entry.name)” in Installer, Stow unpacks it next to the archive for a moment."))
        perform(.openInstaller, itemCount: 1, name: entry.name, destination: { grant?.url ?? beside }, needs: entry.size,
                prepare: { () async throws(EngineError) in grant = try await access() }) { progress throws(EngineError) in
            guard let grant else { throw EngineError(.cancelled) }
            defer { grant.release() }
            _ = try await Installer.openInstaller(entry, from: archive, near: grant.url, onProgress: progress)
            return Finished()
        }
    }

    /// A disk image's "drag here" folder (plug-ins, screen savers…), asked for once like Applications.
    private func copy(_ entries: [ArchiveEntry], to folder: URL, step: NextStep) {
        let archive = archive
        var grant: FolderAccess.Grant?
        let access = access(to: FolderAccess.override ?? folder, for: entries.count == 1 ? entries[0].name : archive.name,
                            purpose: String(localized: "The disk image asks for this to be copied here."))
        perform(step, itemCount: entries.count, destination: { grant?.url ?? folder },
                needs: entries.reduce(Int64(0)) { $0 + $1.size }, prepare: { () async throws(EngineError) in grant = try await access() }) { progress throws(EngineError) in
            guard let grant else { throw EngineError(.cancelled) }
            defer { grant.release() }
            let options = Extraction.Options.current(resolve: ConflictPolicy().resolver)
            let result = try await Extraction.run(archive, selection: entries, to: grant.url, options: options,
                                                  onProgress: progress)
            return Finished(result, hasSelection: true)
        }
    }

    /// Checks an app's signature without installing it (inspector), and notes it in Checkup.
    func checkSignature(_ entry: ArchiveEntry) {
        // With only some of its files listed, a good app would look changed.
        guard archive.source != nil, !isListing, signatures[entry.path] == nil else { return }
        let archive = archive
        checkingSignature = entry.path
        Task { [weak self] in
            defer { self?.checkingSignature = nil }
            do {
                let folder = TemporaryOpen.makeFolder()
                defer { try? FileManager.default.removeItem(at: folder) }
                let staged = try await Extraction.stage(archive, selection: [entry], near: folder) { _ in }
                defer { await staged.discard() }
                let verdict = await Self.assess(staged.url(for: entry))
                self?.signatures[entry.path] = verdict
                self?.archive.record([Self.finding(verdict, app: entry.name)])
            } catch {
                self?.signatures[entry.path] = nil
            }
        }
    }

    @concurrent
    private static func assess(_ bundle: URL) async -> CodeSignature.Verdict { CodeSignature.assess(bundle) }

    /// The verdict as a Checkup line naming the app.
    static func finding(_ verdict: CodeSignature.Verdict, app: String) -> CheckupFinding {
        let base = verdict.finding
        return CheckupFinding(severity: base.severity == .fine ? .info : base.severity,
                              title: verdict.headline(app: Installer.displayName(app)),
                              detail: base.detail)
    }

    private func advance(to fraction: Double) {
        guard case .running(let current) = activity?.phase, fraction > current else { return }
        withAnimation(Motion.current(.linear(duration: 0.1))) { activity?.phase = .running(fraction) }
    }

    /// Pack…: the selection is staged in a temporary folder, then the Pack sentence takes over.
    private func pack(_ entries: [ArchiveEntry]) {
        let name = archive.name
        stageToPack(entries, as: .pack, itemCount: entries.outermost.count, name: entries.count == 1 ? entries[0].name : name) { staged in
            await staged.items(allFolder: .automatic, folderName: name).map(\.0)
        } then: { [weak self] request in
            self?.onPack?(request)
        }
    }

    /// Extract and Repack: the same with everything in the archive, for a new one that can be changed.
    func extractAndRepack(then ask: @escaping (PackRequest) -> Void) {
        // Samples and snapshots must never start extraction or packing work.
        guard !isListing, !passwords.isAsking, archive.source != nil else { return }
        guard !isRunningStep else { return NSSound.beep() }
        lastRun = { [weak self] in self?.extractAndRepack(then: ask) }
        let folderName = Extraction.folderName(for: archive)
        stageToPack(nil, as: .extract, itemCount: archive.files.count, name: archive.name) { staged in
            await staged.contents()
        } then: { request in
            var request = request
            request.suggestedNameOverride = folderName
            request.initialFormat = .zip
            ask(request)
        }
    }

    /// Extracts `entries` (everything when nil) for a Pack sheet, whose request then owns the folder.
    /// Stop works meanwhile, as for any step. `name` is what a failure is about.
    private func stageToPack(_ entries: [ArchiveEntry]?, as step: NextStep, itemCount: Int, name: String,
                             items: @escaping (Extraction.Staged) async -> [URL], then ask: @escaping (PackRequest) -> Void) {
        let archive = archive
        let directory = levels.first?.archive.source?.url.deletingLastPathComponent()
        activityTask?.cancel()
        runCount += 1
        let run = runCount
        activity = Activity(step: step, itemCount: itemCount, phase: .running(0))
        activityTask = Task { [weak self, passwords] in
            do throws(EngineError) {
                let (staged, password) = try await passwords.retrying(archive.name, for: .extract,
                                                                      known: archive.source?.password,
                                                                      vaultURL: archive.source?.url) { password in
                    var attempt = archive
                    attempt.source?.password = password
                    return try await Extraction.stage(attempt, selection: entries, near: FileManager.default.temporaryDirectory,
                                                      skipSystemFiles: false) { fraction in
                        Task { @MainActor in if self?.runCount == run { self?.advance(to: fraction) } }
                    }
                }
                guard let self, !Task.isCancelled else { return await staged.discard() }
                if let password { rememberPassword(password) }
                let packed = await items(staged)
                guard var request = try? await PackRequest.gather(packed, exclusions: .load()) else { return await staged.discard() }
                request.directory = directory
                request.cleanupDirectory = staged.folder
                let result = staged.result()
                request.notes = Self.notes(on: result, hasSelection: entries != nil)
                if self.archive.id == archive.id { self.archive.record(result.findings) }
                activity = nil
                ask(request)
            } catch {
                guard let self, !Task.isCancelled else { return }
                // The password wasn't given.
                guard error.failure != .cancelled else { activity = nil; return }
                let phase = failed(Failure(error, step.failureOperation, name: name))
                withAnimation(Motion.current(Motion.status)) { activity?.phase = phase }
            }
        }
    }

    /// What the Pack window says about files that didn't come out: the new archive goes without them, and the
    /// old one may not be kept.
    private static func notes(on result: Extraction.Result, hasSelection: Bool) -> [PackReport.Note] {
        guard let title = title(of: result, hasSelection: hasSelection) else { return [] }
        let details = result.findings.filter { $0.severity != .info && $0.severity != .fine }.map(\.detail)
        return [.init(tone: .caution, title: title,
                      detail: (details + [String(localized: "What didn’t come out of the archive won’t be in the new one.")]).joined(separator: "\n"))]
    }

    /// Sample archives have nothing on disk: Pack… shows the sentence for the selection's names and sizes.
    private func packSample(_ entries: [ArchiveEntry]) {
        let files = entries.flatMap { entry in
            let inside = archive.files.filter { PathParts.path(of: $0.path, inside: entry.path) != nil }
            return ([entry] + inside).map {
                PackFile(path: ArchiveEntry.path(of: $0.path, inside: entry.parent) ?? $0.path, size: $0.size, isFolder: $0.isFolder)
            }
        }
        onPack?(PackRequest(files: files))
    }

    /// Steps that don't have an engine behind them yet (and every step on sample data) run a
    /// stand-in progress so the capsule's states can be designed and reviewed.
    private func simulate(_ step: NextStep, itemCount: Int) {
        activityTask?.cancel()
        activity = Activity(step: step, itemCount: itemCount, phase: .running(0))
        activityTask = Task { [weak self] in
            for tick in 1...20 {
                try? await Task.sleep(for: .milliseconds(55))
                guard !Task.isCancelled else { return }
                withAnimation(Motion.current(.linear(duration: 0.055))) {
                    self?.activity?.phase = .running(Double(tick) / 20)
                }
            }
            withAnimation(Motion.current(Motion.status)) { self?.activity?.phase = .done }
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.current(Motion.exit)) { self?.activity = nil }
        }
    }

    /// Stops a running step; a cancelled extraction leaves nothing behind.
    func cancelActivity() {
        activityTask?.cancel()
        withAnimation(Motion.current(Motion.exit)) { activity = nil }
    }

    func showInFinder() {
        if let placed = activity?.placed, !placed.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(placed)
        }
        dismissActivity()
    }

    func dismissActivity() {
        activityTask?.cancel()
        activity = nil
        lastRun = nil // may hold on to another archive's files
    }

    /// A failed step's one next step.
    func follow(_ action: Failure.Action) {
        let again = lastRun
        var wasGone = false
        if case .failed(let failure)? = activity?.phase { wasGone = failure.kind == .fileGone }
        dismissActivity()
        switch action {
        case .tryAgain where wasGone:
            // It may just have been put back or moved, which macOS tells a moment later.
            Task {
                await levels.first?.edits.findFile()
                if activity == nil { again?() }
            }
        case .tryAgain: again?()
        case .chooseFolder:
            asksForFolder = true
            defer { asksForFolder = false }
            again?()
        case .showInFinder:
            if let url = archive.source?.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .openInStow, .openInFinder: break
        }
    }

    /// Design review only: shows a capsule state without running anything.
    func previewActivity(_ activity: Activity) {
        activityTask?.cancel()
        self.activity = activity
    }
}
