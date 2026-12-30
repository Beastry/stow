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
    var selection: Set<String> = []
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

    func chooseSources() {
        guard !isImporting, !isChoosingSources, !isSaving, !isClosed else { return }
        isChoosingSources = true
        Task {
            let urls = await PackDestination.chooseSources(forAdding: true)
            isChoosingSources = false
            await add(urls)
        }
    }

    @discardableResult
    func receivePromises(_ providers: [NSItemProvider], into folder: URL = OtherAppFiles.receivedFolder) -> Task<Void, Never>? {
        guard !isImporting, !isChoosingSources, !isSaving, !isClosed else { return nil }
        isChoosingSources = true
        return Task {
            let received = await OtherAppFiles.receive(providers, into: folder)
            isChoosingSources = false
            await add(received.urls)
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
    func add(_ urls: [URL]) async {
        guard !isImporting, !isSaving, !isClosed else { return }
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
            var taken = Set(files.compactMap { PathParts.first(of: $0.path).map { PathParts.diskKey(String($0)) } })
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
                file.path = mapped[root]! + rest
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

    private func replaceContents(with replacement: Contents, action: String) {
        let previous = Contents(files: files, leftOut: leftOut)
        let grouping = !undoManager.isUndoing && !undoManager.isRedoing
        if grouping { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { draft in
            MainActor.assumeIsolated { draft.replaceContents(with: previous, action: action) }
        }
        undoManager.setActionName(action)
        if grouping { undoManager.endUndoGrouping() }
        files = current(replacement.files)
        leftOut = replacement.leftOut
        browsing.update(tree: DraftNode.tree(from: files))
        selection.formIntersection(Set(files.map(\.path)))
    }

    /// Opens the Pack window, once every file has been looked at again: one that's gone stops it, and one that
    /// changed is asked about (#565). Nothing is ever left out or swapped without a word.
    @discardableResult
    func prepareSave(present: @escaping InputChanges.Present = Prompts.present) -> Task<Void, Never>? {
        Composition.finish()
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
        let roots = files.filter { !PathParts.hasSlash($0.path) }
        let origins = roots.compactMap(\.source)
        var request = PackRequest(files: files, roots: roots.map(\.path),
                                  directory: GatherDestination.suggestion(for: origins, remembered: GatherDestination.remembered()))
        request.origins = origins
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
        undoManager.removeAllActions()
    }

    isolated deinit { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }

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
