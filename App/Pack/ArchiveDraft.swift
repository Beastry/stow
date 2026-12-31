import AppKit
import Observation

/// An unsaved plan of real source files. No archive is written until the shared packer succeeds.
@Observable
final class ArchiveDraft: Identifiable {
    let id = UUID()
    var name = String(localized: "Untitled Archive")
    var format: PackFormat
    private let initialOptions: PackOptions
    private(set) var files: [PackFile] = []
    /// What people's rules kept out as files were added (#446). The draft shows exactly what goes
    /// in, so the rules are read at each add and never applied to what it already holds.
    private(set) var leftOut: [PackRequest.LeftOut] = []
    private let rules: () -> PackExclusions
    private var addedWith = PackExclusions()
    /// Selecting something else ends a rename, as a click beside the name does.
    var selection: Set<String> = [] { didSet { if let renamingPath, !selection.contains(renamingPath) { finishRename() } } }
    private(set) var isImporting = false
    private(set) var isSaving = false
    private(set) var isChoosingSources = false
    /// From Pack… until its window opens: the files are looked at again (#565).
    private(set) var isReviewing = false
    @ObservationIgnored private var reviewTask: Task<Void, Never>?
    @ObservationIgnored private var isAsking = false
    /// Files people agreed to take as they've become since they were added. Undo brings back a list that's
    /// older than that, and mustn't ask about them again.
    @ObservationIgnored private var accepted: [URL: PackFile] = [:]
    var quitAfterSave = false
    private var importTask: Task<Contents, Error>?
    var problem: String?
    var configuration: Configuration?
    var packRequest: PackRequest? {
        didSet { if packRequest == nil { keepChoices() } }
    }
    /// What's set up in the open Pack sheet.
    @ObservationIgnored var choices: (() -> Configuration)?
    let undoManager = UndoManager()
    /// Where its window is looking: folder, history, view mode and Search (#302).
    let browsing = DraftBrowsing()
    private var generation = 0
    private var isClosed = false
    private var scopes: [URL] = []
    /// The item whose name is being edited, and what's in its field.
    private(set) var renamingPath: String?
    var renameText = ""
    /// The folder just made, until it has its name: that's one step with making it (#564).
    @ObservationIgnored private var folderBeingNamed: (path: String, step: Step)?
    @ObservationIgnored private var refusedName: String?
    /// Behind the folders people made here (`MadeFolder`).
    @ObservationIgnored private var madeFolders: [URL] = []
    /// What the Move To window is open for.
    var moveRequest: MoveRequest?
    /// What an add just brought in, or Undo put back.
    private(set) var arrival: Arrival?

    struct Arrival: Equatable {
        let id = UUID()
        let paths: Set<String>
    }

    struct Configuration {
        var options: PackOptions
        var name: String
        var overrides: [String: String]
        /// ZIP archive comment typed in the pack sheet (#395). Blank omits it.
        var archiveComment = ""
        /// The preset picked there (#448), what it names the archive and where it saves it.
        var preset: PackPreset?
        var naming = PackNaming.plain
        var nameField: PackNameField?
        var folder: PackPreset.Destination?
    }

    var isEdited: Bool {
        !files.isEmpty || name != String(localized: "Untitled Archive") || format != initialOptions.format
    }
    var canSave: Bool {
        !files.isEmpty && !isImporting && !isChoosingSources && !isReviewing && !isSaving && !isClosed && packRequest == nil
    }

    /// Files, and what the rules left out beside them.
    nonisolated private struct Contents: Sendable {
        var files: [PackFile] = []
        var leftOut: [PackRequest.LeftOut] = []
    }

    typealias Move = MovePlan.Move

    /// What a step does besides changing the contents. Undo does it the other way round.
    private struct Change {
        /// Items that are only elsewhere now: where the window looks and what's selected goes along.
        var moves: [Move] = []
        /// What's selected before and after, and the folder on show in columns.
        var selected: (before: Set<String>, after: Set<String>)?
        var folder: (before: String, after: String)?
        /// New items are shown arriving.
        var brings = true

        var reversed: Change {
            Change(moves: moves.map { Move(from: $0.to, to: $0.from) }, selected: selected.map { ($0.after, $0.before) },
                   folder: folder.map { ($0.after, $0.before) }, brings: brings)
        }
    }

    /// One in the Undo history. A folder's name comes after the step that made it, and changes that.
    private final class Step {
        var change: Change
        init(_ change: Change) { self.change = change }
    }

    init(options: PackOptions = PackPreferences.options(), rules: @escaping () -> PackExclusions = { .load() }) {
        initialOptions = options
        self.rules = rules
        format = options.format
        configuration = Configuration(options: options, name: name, overrides: [:])
        undoManager.groupsByEvent = false
        browsing.locationChanged = { [weak self] in
            guard let self else { return }
            selection.formIntersection(browsing.selectablePaths)
        }
    }

    /// Asks for files and adds them to the folder on show.
    func chooseSources() {
        guard !isImporting, !isChoosingSources, !isSaving, !isClosed else { return }
        isChoosingSources = true
        let destination = browsing.folder
        Task {
            let urls = await PackDestination.chooseSources(forAdding: true)
            isChoosingSources = false
            await add(urls, into: destination)
        }
    }

    @discardableResult
    func receivePromises(_ providers: [NSItemProvider], addingTo destination: String = "",
                         into folder: URL = OtherAppFiles.receivedFolder) -> Task<Void, Never>? {
        guard !isImporting, !isChoosingSources, !isSaving, !isClosed else { return nil }
        isChoosingSources = true
        return Task {
            let received = await OtherAppFiles.receive(providers, into: folder)
            isChoosingSources = false
            await add(received.urls, into: destination)
            // After `add`, which clears the last message. One of its own says that nothing was added.
            if let failure = received.failure, !isClosed, received.urls.isEmpty || problem == nil {
                problem = failure.title + "\n" + failure.advice
            }
        }
    }

    /// Return true only when the caller may close; Save presents configuration and keeps the draft.
    func allowDiscardOrSave(quitting: Bool = false) -> Bool {
        if isClosed { return true }
        guard !isSaving, !isChoosingSources, !isAsking, packRequest == nil else { return false }
        stopReviewing()
        guard isEdited else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Pack this new archive?")
        alert.informativeText = String(localized: "If you don’t pack it, this new archive is discarded. The files you added aren’t changed.")
        // Metadata alone can mark an empty draft edited, but Save still needs real contents.
        alert.addButton(withTitle: String(localized: "Pack…")).isEnabled = canSave
        alert.addButton(withTitle: String(localized: "Discard"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            quitAfterSave = quitting
            prepareSave()
            return false
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    static func focused(in window: NSWindow?) -> ArchiveDraft? {
        guard let window else { return nil }
        if let draft = (window.delegate as? CreationWindowDelegate)?.draft { return draft }
        return focused(in: window.sheetParent ?? window.parent)
    }

    /// A failed or cancelled import is atomic; previous draft rows stay intact.
    func add(_ urls: [URL], into folder: String = "") async {
        guard !isImporting, !isSaving, !isClosed else { return }
        finishRename()
        let existing = Set(files.compactMap(\.source).map(\.standardizedFileURL))
        var seen = existing
        let urls = urls.filter { seen.insert($0.standardizedFileURL).inserted }
        guard !urls.isEmpty else { return }
        isImporting = true
        problem = nil
        let token = generation
        let acquired = urls.filter { $0.startAccessingSecurityScopedResource() }
        var kept = false
        defer {
            if !kept { acquired.forEach { $0.stopAccessingSecurityScopedResource() } }
            if token == generation { isImporting = false }
        }
        do {
            let rules = rules()
            let task = Task { try await Self.scan(urls, leavingOut: rules) }
            importTask = task
            let incoming = try await task.value
            try Task.checkCancellation()
            guard token == generation, !isClosed else { return }
            // Nothing here changes while files are read, but what was asked for may not have been a folder.
            let folder = browsing.nodes[folder]?.file.isFolder == true ? folder : ""
            var taken = Set(names(in: folder).keys)
            var mapped: [String: String] = [:]
            func placed(_ file: PackFile) -> PackFile {
                guard let root = PathParts.first(of: file.path).map(String.init),
                      let rest = PathParts.rest(of: file.path, after: root) else { return file }
                if mapped[root] == nil {
                    var candidate = root
                    var index = 1
                    while !taken.insert(PathParts.diskKey(candidate)).inserted {
                        index += 1
                        candidate = PathParts.numbered(root, index, isFolder: rest.isEmpty && file.source.map(Placement.isPlainFolder) ?? false)
                    }
                    mapped[root] = candidate
                }
                var file = file
                file.path = MovePlan.path(of: mapped[root]! + rest, in: folder)
                return file
            }
            let added = Contents(files: files + incoming.files.map(placed),
                                 leftOut: leftOut + incoming.leftOut.map { .init(file: placed($0.file), rule: $0.rule) })
            addedWith = rules
            for file in incoming.files { file.source.map { accepted[$0] = nil } }
            replaceContents(with: added, action: String(localized: "Add Files"))
            scopes += acquired
            kept = true
        } catch is CancellationError {
        } catch {
            guard token == generation, !isClosed else { return }
            problem = error.localizedDescription
        }
    }

    func removeSelection() {
        guard !isImporting, !isSaving else { return }
        finishRename()
        let removed = selection
        guard !removed.isEmpty else { return }
        func stays(_ file: PackFile) -> Bool {
            !removed.contains { PathParts.contains(file.path, in: $0) }
        }
        replaceContents(with: .init(files: files.filter(stays), leftOut: leftOut.filter { stays($0.file) }),
                        action: String(localized: "Remove"))
    }

    func open(_ node: DraftNode) {
        guard browsing.nodes[node.id] != nil else { return }
        browsing.open(node)
        // Search navigation may have cleared an old selection before revealing this item.
        selection = browsing.selectablePaths.contains(node.id) ? [node.id] : []
    }

    private func replaceContents(with replacement: Contents, action: String, step: Step = Step(Change()), isReversed: Bool = false) {
        let previous = Contents(files: files, leftOut: leftOut)
        let grouping = !undoManager.isUndoing && !undoManager.isRedoing
        if grouping { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { draft in
            MainActor.assumeIsolated { draft.replaceContents(with: previous, action: action, step: step, isReversed: !isReversed) }
        }
        undoManager.setActionName(action)
        if grouping { undoManager.endUndoGrouping() }
        show(replacement, after: isReversed ? step.change.reversed : step.change)
    }

    private func show(_ contents: Contents, after change: Change) {
        let before = change.brings ? Set(files.map(\.path)) : []
        let ways = PathMoves(change.moves), chosen = Set(selection.map { ways($0) })
        files = current(contents.files)
        leftOut = contents.leftOut
        browsing.follow(ways, to: DraftNode.tree(from: files))
        if browsing.viewMode == .columns, !browsing.isSearching, let folder = change.folder, browsing.folder == folder.before {
            browsing.go(to: folder.after)
        }
        let selectable = browsing.selectablePaths
        let wanted = change.selected.map { $0.after.intersection(selectable) } ?? []
        // Somewhere else by now: what's selected there stays.
        selection = wanted.isEmpty ? chosen.intersection(selectable) : wanted
        guard change.brings else { return }
        let new = MovePlan.outermost(files.lazy.map(\.path).filter { !before.contains($0) })
        if !new.isEmpty { arrival = Arrival(paths: Set(new)) }
    }

    // MARK: - Folders, names and moving (#564)

    /// Nothing else is going on, so items can change places. Only paths do: the originals are never touched.
    var canArrange: Bool { !isImporting && !isChoosingSources && !isSaving && !isClosed && !isAsking && packRequest == nil }

    var canAdd: Bool { !isImporting && !isChoosingSources && !isSaving && !isClosed }

    /// A name being edited has the keys to itself.
    var takesFileKeys: Bool { !isImporting && !isSaving && renamingPath == nil }

    /// Makes a folder in the one on show, or around `paths` where they are, and has it named in place.
    func makeFolder(holding paths: Set<String> = []) {
        guard canArrange else { return }
        finishRename()
        let items = MovePlan.outermost(inOrder(paths))
        guard paths.isEmpty || !items.isEmpty else { return }
        let parent = items.isEmpty ? browsing.folder : MovePlan.commonFolder(of: items)
        let source: URL
        do { source = try MadeFolder.make() } catch { return problem = error.localizedDescription }
        madeFolders.append(source)
        let name = MovePlan.newFolderName(among: Set(names(in: parent).keys)), path = MovePlan.path(of: name, in: parent)
        // Items from several folders can share a name; in an empty folder nothing else is in their way.
        let moves = MovePlan(items, into: path, among: [:], isPlainFolder: isPlainFolder).moves(replacing: false).moves
        var folder = PackFile(path: path, size: 0, isFolder: true, source: source)
        folder.isMade = true
        if browsing.isSearching || !browsing.shows(contentsOf: parent) {
            browsing.query = ""
            browsing.go(to: parent)
        }
        let step = Step(Change(moves: moves, selected: (selection.isEmpty ? Set(items) : selection, [path]),
                               folder: (browsing.folder, parent), brings: false))
        replaceContents(with: contents(after: moves, making: folder),
                        action: items.isEmpty ? String(localized: "New Folder") : String(localized: "New Folder with Selection"), step: step)
        folderBeingNamed = (path, step)
        renameText = name
        renamingPath = path
        browsing.scrollTarget = path
    }

    /// Moves items to another folder here, once it's settled what happens to names that are taken there.
    @discardableResult
    func moveItems(_ paths: Set<String>, into folder: String,
                   present: @escaping InputChanges.Present = Prompts.present) -> Task<Void, Never>? {
        guard canArrange, folder.isEmpty || browsing.nodes[folder]?.file.isFolder == true else { return nil }
        finishRename()
        let plan = MovePlan(inOrder(paths), into: folder, among: names(in: folder), isPlainFolder: isPlainFolder)
        if let reason = plan.intoItselfMessage { problem = reason; return nil }
        guard plan.isPossible else { return nil }
        guard !plan.clashes.isEmpty else {
            move(plan, replacing: false)
            return nil
        }
        isAsking = true
        return Task {
            let replacesFolder = plan.clashes.contains { $0.existing.contains { browsing.nodes[$0]?.file.isFolder == true } }
            let prompt = Prompt.moveConflict(plan, in: folder.isEmpty ? fileName : PathParts.name(of: folder), replacesFolder: replacesFolder,
                                             undoNote: String(localized: "You can undo either one. The originals stay where they are."))
            let answer = await present(prompt, nil)
            isAsking = false
            guard canArrange, let replacing = prompt.replaces(answer) else { return }
            move(plan, replacing: replacing)
        }
    }

    private func move(_ plan: MovePlan, replacing: Bool) {
        let (moves, replaced) = plan.moves(replacing: replacing)
        // What's gone from sight leaves the folder it went into selected, or the nearest one in sight that holds it.
        let isShown = !browsing.isSearching && browsing.shows(contentsOf: plan.folder), selectable = browsing.selectablePaths
        let holder = sequence(first: plan.folder) { $0.isEmpty ? nil : PathParts.folder(of: $0) }.first(where: selectable.contains)
        let change = Change(moves: moves, selected: (selection.isEmpty ? Set(plan.items) : selection, isShown ? Set(moves.map(\.to)) : Set([holder].compactMap(\.self))),
                            folder: isShown ? (browsing.folder, plan.folder) : nil, brings: false)
        replaceContents(with: contents(after: moves, replacing: replaced), action: MovePlan.title(for: plan.items), step: Step(change))
    }

    /// Whether moving `paths` into `folder` would do anything, for a drag that's over it.
    func wouldMove(_ paths: Set<String>, into folder: String) -> Bool {
        canArrange && MovePlan.wouldMove(paths, from: Set(paths.map(PathParts.folder(of:))), into: folder)
    }

    /// Opens the Move To window: any folder here, from the keyboard.
    func chooseMove(_ paths: Set<String>) {
        guard canArrange else { return }
        finishRename()
        let items = MovePlan.outermost(inOrder(paths))
        guard !items.isEmpty else { return }
        moveRequest = MoveRequest(items: items, archiveName: fileName, folders: files.lazy.filter(\.isFolder).map(\.path)) { [weak self] folder in
            self?.moveItems(Set(items), into: folder)
        }
    }

    func beginRename(_ path: String) {
        guard canArrange, browsing.nodes[path] != nil else { return }
        finishRename()
        selection = [path]
        renameText = PathParts.name(of: path)
        renamingPath = path
    }

    func cancelRename() {
        renamingPath = nil
        folderBeingNamed = nil
        forgetRefusal()
    }

    /// What was typed takes hold. A name that can't be used keeps its field, and the window says why.
    func commitRename() {
        guard let path = renamingPath else { return }
        RenameField.finishComposing()
        let name = renameText, target = MovePlan.path(of: name, in: PathParts.folder(of: path))
        // The item's own name doesn't stand in the way of writing it with other capitals.
        let isTaken = names(in: PathParts.folder(of: path))[PathParts.diskKey(name)]?.contains { $0 != path } == true
        if let reason = MovePlan.problem(with: name) ?? (isTaken ? String(localized: "That name is already taken.") : nil) {
            refusedName = reason
            problem = reason
            return
        }
        let made = folderBeingNamed.flatMap { $0.path == path ? $0.step : nil }
        cancelRename()
        guard target != path, browsing.nodes[path] != nil else { return }
        let moves = [Move(from: path, to: target)]
        let renamed = contents(after: moves, keepingOrder: true)
        guard let made else {
            return replaceContents(with: renamed, action: String(localized: "Rename"), step: Step(Change(moves: moves, brings: false)))
        }
        // As if it had been made with that name: Undo takes both back at once.
        let way = PathMoves(moves)
        made.change.moves = made.change.moves.map { Move(from: $0.from, to: way($0.to)) }
        made.change.selected?.after = [target]
        show(renamed, after: Change(moves: moves, brings: false))
    }

    /// The same before something else has the keyboard. A name that can't be used is given up, and the window says why.
    func finishRename() {
        guard renamingPath != nil else { return }
        commitRename()
        guard renamingPath != nil else { return }
        renamingPath = nil
        folderBeingNamed = nil
    }

    private func forgetRefusal() {
        if refusedName != nil, problem == refusedName { problem = nil }
        refusedName = nil
    }

    /// The items after some went elsewhere, others made way and a folder was made. A folder still comes before
    /// what's in it, and the top of the archive keeps its order: what comes there goes to its end, and a new folder
    /// takes the place of the first item it's for.
    private func contents(after moves: [Move], replacing: [String] = [], making folder: PackFile? = nil, keepingOrder: Bool = false) -> Contents {
        let ways = PathMoves(moves), replaced = Set(replacing)
        var staying: [PackFile] = [], moved: [PackFile] = [], place: Int?
        for var file in files where !PathParts.contains(file.path, inAnyOf: replaced) {
            guard let target = ways.target(of: file.path) else { staying.append(file); continue }
            file.path = target
            if keepingOrder { staying.append(file); continue }
            if place == nil { place = staying.count }
            moved.append(file)
        }
        if let folder { staying.insert(contentsOf: [folder] + moved, at: place ?? staying.count) } else { staying += moved }
        return Contents(files: staying, leftOut: leftOut.compactMap { item in
            guard !PathParts.contains(item.file.path, inAnyOf: replaced) else { return nil }
            var item = item
            item.file.path = ways(item.file.path)
            return item
        })
    }

    /// What's in a folder, by the name a Mac's disk would go by.
    private func names(in folder: String) -> [String: Set<String>] {
        Dictionary(browsing.children(of: folder).map { (PathParts.diskKey($0.name), [$0.id]) }, uniquingKeysWith: { $0.union($1) })
    }

    /// As the draft lists them.
    private func inOrder(_ paths: Set<String>) -> [String] { files.lazy.map(\.path).filter(paths.contains) }

    private func isPlainFolder(_ path: String) -> Bool {
        browsing.nodes[path]?.file.isFolder == true && !ArchiveEntry.isPackageName(PathParts.name(of: path))
    }

    /// Opens the Pack window, once every file has been looked at again: one that's gone stops it, and one that
    /// changed is asked about (#565). Nothing is ever left out or swapped without a word.
    @discardableResult
    func prepareSave(present: @escaping InputChanges.Present = Prompts.present) -> Task<Void, Never>? {
        Composition.finish()
        finishRename()
        guard canSave else { return nil }
        isReviewing = true
        let task = Task {
            let changed = await review(files, present: present)
            // Closed meanwhile, or stopped by closing it.
            guard !Task.isCancelled else { return }
            isReviewing = false
            guard changed != nil, canSave else { return quitAfterSave = false }
            openPackWindow()
        }
        reviewTask = task
        return task
    }

    private func stopReviewing() {
        reviewTask?.cancel()
        reviewTask = nil
        isReviewing = false
    }

    private func openPackWindow() {
        MadeFolder.restore(madeFolders)
        let roots = files.filter { !PathParts.hasSlash($0.path) }
        // A folder made here is in no place of its own: what's in it says where the archive may go.
        let made = Set(files.lazy.filter(\.isMade).map(\.path))
        let origins = files.lazy.filter { !$0.isMade && ($0.path.utf8.contains(PathParts.slash) ? made.contains(PathParts.folder(of: $0.path)) : true) }
            .compactMap(\.source)
        var request = PackRequest(files: files, roots: roots.map(\.path),
                                  directory: GatherDestination.suggestion(for: Array(origins), remembered: GatherDestination.remembered()))
        request.origins = Array(origins)
        // One that got a number here goes back to its own name in an archive of its own; one that was renamed doesn't.
        request.originalNames = Dictionary(uniqueKeysWithValues: roots.compactMap { root in
            guard let name = root.source?.lastPathComponent, !root.isMade,
                  PathParts.isNumbered(root.path, from: name, isFolder: isPlainFolder(root.path)) else { return nil }
            return (root.path, name)
        })
        // Until it has a name of its own.
        request.suggestedNameOverride = name == String(localized: "Untitled Archive") ? PackRequest.sharedName(of: request.roots) ?? name : name
        request.initialFormat = format
        request.exclusions = addedWith
        request.leftOut = leftOut
        packRequest = request
        problem = nil
    }

    /// `files` for the pack that starts now, or nil when it doesn't. The Pack window can have been open for long.
    /// What people agree to here goes in as it's found a moment later, or a log would never get in.
    func reviewed(_ files: [PackFile], present: @escaping InputChanges.Present = Prompts.present) async -> [PackFile]? {
        MadeFolder.restore(madeFolders)
        guard let changed = await review(files, present: present) else { return nil }
        guard !changed.isEmpty else { return files }
        let now = Dictionary(changed.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
        return files.map { file in
            guard var file = now[file.path] else { return file }
            file.revision?.content = nil
            return file
        }
    }

    /// The files that are another version now, once people have agreed to them. Nil when they don't, or when something
    /// is gone, which `problem` says.
    private func review(_ files: [PackFile], present: @escaping InputChanges.Present) async -> [PackFile]? {
        let advice = String(localized: "Put back what you added, or delete it here, then try again.")
        let outcome = await InputChanges.review(files, advice: advice) { prompt, window in
            isAsking = true
            defer { isAsking = false }
            return await present(prompt, window)
        }
        guard !isClosed else { return nil }
        switch outcome {
        case .stays: return nil
        case .lost(let what):
            problem = what
            return nil
        case .goesOn(let changed):
            for file in changed { file.source.map { accepted[$0] = file } }
            if !changed.isEmpty {
                self.files = current(self.files)
                browsing.update(tree: DraftNode.tree(from: self.files))
            }
            return changed
        }
    }

    private func current(_ files: [PackFile]) -> [PackFile] {
        guard !accepted.isEmpty else { return files }
        return files.map { file in
            guard let now = file.source.flatMap({ accepted[$0] }) else { return file }
            var file = file
            file.size = now.size
            file.revision = now.revision
            return file
        }
    }

    /// The next Pack sheet starts from what was chosen in this one. Called when its request ends, and
    /// not by the sheet: SwiftUI calls a closed one's `onDisappear` only when the next one opens.
    private func keepChoices() {
        guard let choices else { return }
        self.choices = nil
        let configuration = choices()
        self.configuration = configuration
        name = configuration.name
        format = configuration.options.format
    }

    func beganSaving() {
        keepChoices()
        isSaving = true
    }
    func finishedSaving(_ result: Result<[URL], Error>) {
        isSaving = false
        switch result {
        case .success:
            files = []
            leftOut = []
            accepted = [:]
            removeMadeFolders()
            browsing.update(tree: [])
            selection = []
            name = String(localized: "Untitled Archive")
            format = initialOptions.format
            configuration = Configuration(options: initialOptions, name: name, overrides: [:])
            undoManager.removeAllActions()
        case .failure(let error):
            // A failed/cancelled Save-and-Quit ends that quit attempt. A later ordinary Save
            // must not inherit permission to terminate the app.
            quitAfterSave = false
            if EngineError(error).failure != .cancelled { problem = error.localizedDescription }
        }
    }

    func close() {
        guard !isSaving else { return }
        isClosed = true
        stopReviewing()
        choices = nil
        importTask?.cancel()
        generation += 1
        isImporting = false
        scopes.forEach { $0.stopAccessingSecurityScopedResource() }
        scopes = []
        removeMadeFolders()
        undoManager.removeAllActions()
    }

    private func removeMadeFolders() {
        MadeFolder.remove(madeFolders)
        madeFolders = []
    }

    isolated deinit {
        scopes.forEach { $0.stopAccessingSecurityScopedResource() }
        MadeFolder.remove(madeFolders)
    }

    @concurrent
    private static func scan(_ urls: [URL], leavingOut rules: PackExclusions) async throws -> Contents {
        try scanFiles(urls, leavingOut: PackExclusions.Matcher(rules))
    }

    nonisolated private static func scanFiles(_ urls: [URL], leavingOut rules: PackExclusions.Matcher) throws -> Contents {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var result = Contents()
        var taken = Set<String>()
        /// Returns whether there's more inside to read. `rule` says why something stays out; that
        /// comes first, since it doesn't matter whether Stow could read what isn't going in.
        func append(_ url: URL, path: String, unless rule: (PackFile) -> PackExclusions.Rule? = { _ in nil }) throws -> Bool {
            try Task.checkCancellation()
            // Before anything else is read, so that a change meanwhile shows.
            let revision = InputRevision(at: url.path)
            let value = try url.resourceValues(forKeys: keys)
            let link = value.isSymbolicLink == true
            let folder = !link && value.isDirectory == true
            let file = PackFile(path: path, size: Int64(value.fileSize ?? 0), isFolder: folder,
                                isLink: link, source: url, isAppleDoubleLookalike: AppleDouble.isLookalike(url),
                                revision: revision)
            if let rule = rule(file) {
                result.leftOut.append(.init(file: file, rule: rule))
                return false
            }
            if !link, !manager.isReadableFile(atPath: url.path) {
                throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: url.path])
            }
            result.files.append(file)
            return folder
        }
        for url in urls {
            var name = url.lastPathComponent
            var index = 1
            while !taken.insert(PathParts.diskKey(name)).inserted {
                index += 1
                name = PathParts.numbered(url.lastPathComponent, index, isFolder: Placement.isPlainFolder(url))
            }
            guard try append(url, path: name) else { continue }
            var failure: Error?
            guard let enumerator = manager.enumerator(at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                failure = error
                return false
            }) else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
            var walk = PackExclusionWalk(rules, root: url)
            /// The enumerator doesn't list these (`AppleDouble.lookalikeFiles`).
            func appendLookalikes(in folder: URL, path: String, level: Int) throws {
                for item in AppleDouble.lookalikeFiles(in: folder) {
                    _ = try append(item, path: path + "/" + item.lastPathComponent, unless: { walk.rule(for: $0, level: level) })
                }
            }
            try appendLookalikes(in: url, path: name, level: 1)
            for case let child as URL in enumerator {
                // By its place in the walk, as in `PackRequest.read`.
                let level = enumerator.level
                let path = name + "/" + child.pathComponents.suffix(level).joined(separator: "/")
                let kept = result.files.count
                if try append(child, path: path, unless: { walk.rule(for: $0, level: level) }) {
                    try appendLookalikes(in: child, path: path, level: level + 1)
                } else if result.files.count == kept, result.leftOut.last?.file.isFolder == true {
                    // Only a folder's: after a link or a file this skips the next folder. No link is followed anyway.
                    enumerator.skipDescendants()
                }
            }
            if let failure { throw failure }
        }
        return result
    }
}
