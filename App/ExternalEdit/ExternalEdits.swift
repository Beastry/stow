import AppKit
import SwiftUI

/// The files of one open archive that are being edited in other apps (#449). A save there becomes a
/// change in the archive's `EditSession`, or a question when the entry isn't what it was any more.
/// Nothing here writes to the archive: that takes Save. The design is in ARCHITECTURE.md.
@Observable
final class ExternalEdits {
    /// What a save can't simply replace.
    enum Conflict: Equatable {
        /// The entry holds something this copy didn't come from.
        case changed
        case renamed(from: String)
        case deleted
        case archiveChanged
    }

    /// Saves of one file that Undo steps through one by one. After that a new one takes the last one's place.
    static let maximumSteps = 20

    private(set) var copies: [WorkingCopy] = []
    @ObservationIgnored let library: WorkingCopies
    /// The archive's own changes, not those of an archive opened inside it.
    @ObservationIgnored private(set) weak var edits: EditSession?
    /// Asks on the archive's window; nil when there's no window to ask on now.
    @ObservationIgnored var ask: (Prompt) async -> Int? = { _ in nil }
    /// Whether the archive is on show: a closed Glance keeps its archive, and a change nobody sees
    /// mustn't be staged there.
    @ObservationIgnored var hasWindow: () -> Bool = { true }
    @ObservationIgnored private var applying: Task<Void, Never>?
    @ObservationIgnored private var activation: (any NSObjectProtocol)?
    private(set) var isClosed = false

    init(library: WorkingCopies = .shared) {
        self.library = library
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // An editor may have been installed meanwhile.
                EditorApps.forget()
                self?.copies.forEach { $0.check() }
            }
        }
    }

    isolated deinit {
        if let activation { NotificationCenter.default.removeObserver(activation) }
        applying?.cancel()
    }

    /// Edits that wait for someone to put them into the archive.
    var unresolved: [WorkingCopy] { copies.filter(\.isUnresolved) }
    /// What the bar under the files offers, one after the other: those edits, then files saved beside them.
    var offers: [UndecidedEdit] { unresolved.map(\.documentEdit) + copies.flatMap(\.besideEdits) }
    /// Whether closing or quitting has something to settle first, a save made a moment ago included.
    var needsReview: Bool { copies.contains(where: \.needsAttention) }

    /// A saved file is on its way into the archive's changes, or somebody is being asked about one.
    var isPlacing: Bool { applying != nil }

    // MARK: - The archive's changes

    /// The streaming listing replaces the session; copies exist only once it's complete.
    func connect(_ edits: EditSession) {
        self.edits = edits
        edits.onSettle = { [weak self] settlement in self?.settling(settlement) ?? {} }
    }

    /// Entries moved in Stow, or moved back by Undo.
    func entriesMoved(_ moves: [EditOperation]) {
        for copy in copies {
            let path = EditSession.map(path: copy.path, through: moves)
            if path != copy.path { copy.path = path }
        }
    }

    func archiveMoved(to url: URL) {
        let bookmark = WorkingCopies.bookmark(of: url)
        for copy in copies {
            copy.update {
                $0.archivePath = url.path
                $0.archiveBookmark = bookmark ?? $0.archiveBookmark
            }
        }
    }

    /// The staged changes are about to go: saved, given up, or dropped by a reload. Whatever this
    /// copy had staged is settled with them. The rest runs once the session has its new base.
    private func settling(_ settlement: EditSession.Settlement) -> () -> Void {
        let contents = copies.map { copy in (copy, content(of: copy.path).flatMap { digest(of: $0, for: copy) }) }
        let before = edits?.identity
        return { [weak self] in
            guard let self, let edits else { return }
            let isSameFile = edits.identity != nil && edits.identity == before
            for (copy, digest) in contents {
                switch settlement {
                case .saved:
                    copy.basePath = digest == nil ? nil : copy.path
                    copy.hasOtherArchive = false
                case .discarded, .reloaded:
                    if !isSameFile {
                        copy.basePath = nil
                        copy.hasOtherArchive = true
                    }
                }
                copy.sources = [:]
                copy.steps = []
                copy.acceptsDiskChange = false
                copy.store.removeVersions(of: copy.id, keeping: copy.waiting)
                copy.update {
                    $0.settled = copy.handled
                    if settlement == .saved, let digest {
                        $0.archived = digest
                        $0.entryPath = copy.path
                        $0.archiveMark = edits.identity?.mark
                    }
                }
            }
        }
    }

    /// What the entry at `path` holds among the pending changes: a staged file, or the archive's own.
    private enum Content: Equatable { case staged(URL), archive(path: String) }

    private func content(of path: String) -> Content? {
        guard let edits, let entry = edits.pending.entries.first(where: { $0.path == path }),
              !entry.isFolder, !entry.isSymlink else { return nil }
        return edits.source(for: path).map(Content.staged) ?? .archive(path: edits.originalPath(for: path))
    }

    /// The content's digest, if it's one `copy` came from; nil when it's somebody else's.
    private func digest(of content: Content, for copy: WorkingCopy) -> String? {
        switch content {
        case .staged(let url): copy.sources[url]
        // Content older than an unsaved change the copy began from is no news either.
        case .archive(let path): path == copy.basePath ? copy.record.archived ?? "older" : nil
        }
    }

    func conflict(of copy: WorkingCopy) -> Conflict? {
        guard let content = content(of: copy.path) else { return .deleted }
        if edits?.changedOnDisk == true, !copy.acceptsDiskChange { return .archiveChanged }
        if digest(of: content, for: copy) == nil { return copy.hasOtherArchive ? .archiveChanged : .changed }
        return copy.path == copy.agreedPath ? nil : .renamed(from: ArchiveEntry.name(of: copy.agreedPath))
    }

    // MARK: - Starting

    /// Opens the entry in `app` (nil: the usual one for its kind). A file that's already being edited,
    /// and still has the entry's content, comes back in its editor. One that's behind keeps its own
    /// copy, and the entry gets a new one.
    func edit(_ entry: ArchiveEntry, in app: URL?,
              extract: (_ id: UUID, _ store: WorkingCopyStore) async throws -> (file: URL, discard: () async -> Void)) async throws {
        guard let edits, let archive = edits.url, let content = content(of: entry.path) else { throw EngineError(.cancelled) }
        if let copy = copies.first(where: { $0.path == entry.path && digest(of: content, for: $0) == $0.handled
            && $0.waiting == nil && FileSignature($0.documentURL) != nil }) {
            copy.agreedPath = copy.path
            try await open(copy, in: app)
            return
        }
        let store = library.store
        guard store.usedBytes + entry.size <= store.limit else {
            throw EngineError(.failed, copies.isEmpty && entry.size > store.limit
                ? String(localized: "It’s larger than the \(store.limit.bytes) Stow keeps for files open in other apps. Extract it, edit it, then use Replace….")
                : String(localized: "Files open in other apps already take up the \(store.limit.bytes) Stow keeps for them. Save your changes and close an archive, then try again."))
        }
        let id = UUID()
        do {
            try store.makeFolder(id)
            let (file, discard) = try await extract(id, store)
            defer { await discard() }
            let (permissions, digest) = try await store.place(file, as: entry.name, in: id, quarantinedLike: archive)
            // The entry may have been edited, or the archive closed, while the file was on its way.
            guard !isClosed, !Task.isCancelled, self.content(of: entry.path) == content, edits.url == archive else {
                throw EngineError(.cancelled)
            }
            let isFromArchive = if case .archive = content { true } else { false }
            let record = WorkingCopyRecord(id: id, archivePath: archive.path, archiveBookmark: WorkingCopies.bookmark(of: archive),
                                           archiveMark: edits.identity?.mark, entryPath: entry.path,
                                           documentName: entry.name, permissions: permissions,
                                           archived: isFromArchive ? digest : nil, settled: digest)
            try store.write(record)
            let copy = WorkingCopy(record, store: store, quiet: library.quiet)
            switch content {
            case .staged(let url): copy.sources = [url: digest]
            case .archive(let path): copy.basePath = path
            }
            add(copy)
            do { try await open(copy, in: app) } catch {
                copies.removeAll { $0 === copy }
                throw error
            }
        } catch {
            store.remove(id)
            throw error
        }
    }

    private func open(_ copy: WorkingCopy, in app: URL?) async throws {
        let editor = try await library.openDocument(copy.documentURL, app)
        copy.update { $0.editor = editor }
    }

    private func add(_ copy: WorkingCopy, readAlready: Bool = true) {
        copy.onSave = { [weak self] _ in self?.apply() }
        copy.onSaveBeside = nil
        copies.append(copy)
        copy.startWatching(readAlready: readAlready)
    }

    /// Copies that outlived this archive's last window, or an earlier run, belong to it again.
    func adopt() {
        guard !isClosed, let edits, let url = edits.url, Self.accepts(edits.format) else { return }
        for copy in library.take(for: url) {
            // Only the same bytes on disk are known to hold nothing newer than what the copy came from.
            if let mark = edits.identity?.mark, mark == copy.record.archiveMark {
                copy.basePath = copy.record.entryPath
                copy.hasOtherArchive = false
            } else {
                copy.basePath = nil
                copy.hasOtherArchive = true
            }
            copy.path = copy.record.entryPath
            copy.agreedPath = copy.path
            copy.acceptsDiskChange = false
            copy.sources = [:]
            copy.steps = []
            add(copy, readAlready: false)
        }
    }

    static func accepts(_ format: EditableFormat?) -> Bool { format == .zip || format == .sevenZip }

    // MARK: - Staging

    /// Puts what's waiting into the archive's changes, one at a time.
    private func apply() {
        guard applying == nil, !isClosed else { return }
        applying = Task { [weak self] in
            while !Task.isCancelled, let self, edits != nil, let copy = copies.first(where: { $0.waiting != nil && $0.trouble == nil }) {
                await place(copy)
            }
            self?.applying = nil
        }
    }

    private func place(_ copy: WorkingCopy) async {
        while edits?.isSaving == true, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
        guard let edits, !isClosed, !Task.isCancelled else { return }
        guard hasWindow() else {
            copy.trouble = .undecided
            return
        }
        guard let conflict = conflict(of: copy) else {
            stage(copy)
            return
        }
        guard let prompt = prompt(conflict, for: copy), let choice = await ask(prompt), !isClosed else {
            copy.trouble = .undecided
            return
        }
        // Not what was asked about any more: look again. A newer save meanwhile is still the same question.
        guard copy.waiting != nil, self.conflict(of: copy) == conflict, !edits.isSaving else { return }
        switch choice {
        case 0:
            copy.trouble = .undecided
        case 1 where conflict != .deleted:
            if edits.changedOnDisk { copy.acceptsDiskChange = true }
            stage(copy)
        default:
            if edits.changedOnDisk { copy.acceptsDiskChange = true }
            keepBoth(copy, named: Self.nameKept(conflict, for: copy))
        }
    }

    private func stage(_ copy: WorkingCopy) {
        guard let edits, let version = copy.waiting else { return }
        do {
            let store = copy.store
            let isFull = copy.steps.count >= Self.maximumSteps || store.usedBytes > store.limit
            if isFull, case .staged(let last)? = content(of: copy.path), copy.steps.contains(last) {
                try edits.amendStaged(last, with: version.url)
                copy.sources[last] = nil
                copy.steps.removeAll { $0 == last }
                store.remove(version: last)
            } else {
                try edits.stageSave(version.url, of: copy.path, superseding: Set(copy.steps))
            }
            copy.agreedPath = copy.path
            copy.staged(version)
        } catch {
            copy.fail(error)
        }
    }

    /// A renamed entry leaves its old name to the version that was opened under it.
    private static func nameKept(_ conflict: Conflict, for copy: WorkingCopy) -> String {
        if case .renamed(let old) = conflict { old } else { copy.name }
    }

    private func keepBoth(_ copy: WorkingCopy, named name: String) {
        guard let edits, let version = copy.waiting else { return }
        do {
            let path = try edits.stageBeside(version.url, named: name, in: ArchiveEntry.parent(of: copy.path))
            // From here on the editor's file belongs to the new entry, not to the one it started from.
            copy.sources = [:]
            copy.steps = []
            copy.basePath = nil
            copy.path = path
            copy.agreedPath = path
            copy.staged(version)
        } catch {
            copy.fail(error)
        }
    }

    // MARK: - Deciding later

    /// Add Changes, Review… or Try Again in the bar.
    func resume(_ copy: WorkingCopy) {
        if copy.waiting == nil {
            copy.readAgain()
        } else {
            copy.trouble = nil
            apply()
        }
    }

    /// Reads and stages what was saved until now, asking where it has to.
    func catchUp() async {
        for copy in copies { await copy.catchUp() }
        while let applying { await applying.value }
    }

    /// Before the archive closes or Stow quits. False: stay open.
    func reviewBeforeClosing() async -> Bool {
        guard needsReview else { return true }
        await catchUp()
        let open = copies.flatMap(\.undecided)
        guard !open.isEmpty, let edits else { return true }
        switch await ask(.keepExternalEdits(open.map(\.name), archive: edits.name, isBeside: open.allSatisfy { $0.beside != nil })) {
        case Prompt.KeepChoice.discard:
            open.forEach { $0.copy.giveUp($0) }
            return true
        case Prompt.KeepChoice.cancel: return false
        // With no window to ask on, keeping them is the safe answer.
        default: return true
        }
    }

    /// The archive's window has closed, after its questions. The copies someone still needs go on without it.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        applying?.cancel()
        for copy in copies {
            copy.onSave = nil
            copy.onSaveBeside = nil
            // Undone, saved or not saved: whichever it was, that was decided.
            if !copy.hasEditedDocument { copy.settle() }
            library.keep(copy)
        }
        copies = []
    }

    /// The archive's window is back, before its work was done or from a closed Glance.
    func reopen() {
        guard isClosed else { return }
        isClosed = false
        adopt()
    }

    // MARK: - Questions

    private func prompt(_ conflict: Conflict, for copy: WorkingCopy) -> Prompt? {
        guard let edits, let version = copy.waiting else { return nil }
        let folder = ArchiveEntry.parent(of: copy.path)
        let kept = edits.nameBeside(Self.nameKept(conflict, for: copy), in: folder)
        let entry = edits.pending.entries.first { $0.path == copy.path }
        return .externalConflict(conflict, name: copy.name, keptAs: kept, archive: edits.name,
                                 existing: entry.map { ($0.size, $0.modified) }, incoming: version.url)
    }

    /// Design-review scenes and tests: a copy that's already there.
    func addForDemo(_ copy: WorkingCopy) { copies.append(copy) }
}

extension Prompt {
    /// A save from another app that would replace something it wasn't made from. Laid out as the
    /// prompt for adding files (`importConflictPrompt`): Cancel, Replace, and Keep Both as the default.
    static func externalConflict(_ conflict: ExternalEdits.Conflict, name: String, keptAs kept: String, archive: String,
                                 existing: (size: Int64, modified: Date?)?, incoming: URL) -> Prompt {
        let title: String, reason: String
        switch conflict {
        case .changed:
            title = String(localized: "“\(name)” has changed in Stow too.")
            reason = String(localized: "It was replaced after you opened it in the other app.")
        case .renamed(let old):
            title = String(localized: "“\(old)” is now called “\(name)”.")
            reason = String(localized: "It was renamed or moved after you opened it in the other app.")
        case .deleted:
            title = String(localized: "“\(name)” is no longer in “\(archive)”.")
            reason = String(localized: "Add Back puts the version you just saved in the other app into the archive.")
        case .archiveChanged:
            title = String(localized: "“\(archive)” changed on disk while you were editing “\(name)”.")
            reason = String(localized: "The archive may hold a newer version of this file.")
        }
        let undo = String(localized: "You can undo either one. Nothing changes on disk until you save.")
        let cancel = Choice(title: String(localized: "Cancel"), role: .cancel)
        var details: [(label: String, value: String)] = []
        if let existing {
            let date = existing.modified?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "unknown date")
            details.append((String(localized: "In the archive"), String(localized: "\(existing.size.bytes), \(date)")))
        }
        details.append((String(localized: "Edited"), Prompts.describe(incoming)))
        guard conflict != .deleted else {
            return Prompt(symbol: "doc.on.doc.fill", title: title,
                          message: reason + " " + String(localized: "Nothing changes on disk until you save."), details: details,
                          choices: [cancel, Choice(title: String(localized: "Add Back"), role: .primary)])
        }
        let keepBoth = String(localized: "Keep Both adds your version as “\(kept)”.")
        return Prompt(symbol: "doc.on.doc.fill", title: title,
                      message: [reason, keepBoth, undo].joined(separator: " "), details: details,
                      choices: [cancel, Choice(title: String(localized: "Replace")),
                                Choice(title: String(localized: "Keep Both"), role: .primary)])
    }

    /// Closing or quitting with edits from another app that never reached the archive. `isBeside`: all of
    /// them are files of their own, not versions of ones in the archive.
    static func keepExternalEdits(_ names: [String], archive: String, isBeside: Bool = false) -> Prompt {
        let isOneBeside = isBeside && names.count == 1
        return Prompt(symbol: "square.and.pencil",
               title: isOneBeside ? String(localized: "Keep “\(names[0])”?")
                   : names.count == 1 ? String(localized: "Keep the changes to “\(names[0])”?")
                   : String(localized: "Keep the changes to \(names.count) files?"),
               message: isOneBeside
                   ? String(localized: "It was saved in another app but isn’t in “\(archive)”. Stow can keep it and offer it again when you open the archive.")
                   : String(localized: "They were saved in another app but aren’t in “\(archive)” yet. Stow can keep them and offer them again when you open the archive."),
               choices: [Choice(title: String(localized: "Discard"), shortcut: KeyboardShortcut("d", modifiers: .command)),
                         Choice(title: String(localized: "Cancel"), role: .cancel),
                         Choice(title: String(localized: "Keep"), role: .primary)])
    }

    /// Indexes into `keepExternalEdits`' choices.
    enum KeepChoice { static let discard = 0, cancel = 1, keep = 2 }
}
