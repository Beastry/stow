import Foundation
import Observation

/// One file from an archive that another app has open (#449). It notices what's saved there, reads each
/// save once it has settled, and hands it over (`onSave`). `ExternalEdits` decides what becomes of it.
@Observable
final class WorkingCopy: Identifiable {
    /// Why an edit isn't in the archive's changes yet and waits for someone.
    enum Trouble: Equatable {
        /// The entry holds something else now, and nobody has chosen yet.
        case undecided
        /// Kept from before: the archive was closed, or Stow quit or crashed.
        case recovered
        case failed(Failure)
    }

    private(set) var record: WorkingCopyRecord
    let store: WorkingCopyStore
    nonisolated var id: UUID { identity }
    private nonisolated let identity: UUID

    /// Where the entry is among the archive's pending changes, and where it was when that was last
    /// agreed: they differ after a rename in Stow.
    var path: String
    var agreedPath: String
    /// The contents the entry can have without this copy being out of date, with their digests: staged
    /// files, by URL, and the archive's own, while `basePath` names it there.
    var sources: [URL: String] = [:]
    var basePath: String?
    /// The archive on disk isn't the one the file came from.
    var hasOtherArchive = false
    /// Someone has already answered for the archive having changed on disk.
    var acceptsDiskChange = false
    /// This copy's saves that Undo may still need, oldest first.
    var steps: [URL] = []

    /// The last content dealt with: opened, staged or given up.
    private(set) var handled: String
    /// Saved in the other app and not in the archive's changes yet.
    private(set) var waiting: WorkingCopyVersion?
    var trouble: Trouble?
    /// The document isn't in its folder: moved or deleted in the other app. It may come back.
    private(set) var isMissing = false

    @ObservationIgnored var onSave: ((WorkingCopy) -> Void)?
    @ObservationIgnored private var document: URL
    @ObservationIgnored private var fileID: [UInt64]?
    @ObservationIgnored private var readSignature: FileSignature?
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var changes = 0
    @ObservationIgnored private var settling: Task<Void, Never>?
    /// How long a file must be left alone before it's read.
    private let quiet: Duration

    init(_ record: WorkingCopyRecord, store: WorkingCopyStore, quiet: Duration = .milliseconds(500)) {
        self.record = record
        self.store = store
        self.quiet = quiet
        identity = record.id
        path = record.entryPath
        agreedPath = record.entryPath
        handled = record.settled
        document = store.document(record)
    }

    isolated deinit { settling?.cancel() }

    var name: String { ArchiveEntry.name(of: path) }
    /// The newest content there is, for Export.
    var latest: URL { waiting?.url ?? document }
    var documentURL: URL { document }
    /// Something here isn't in the archive's changes, and nothing will put it there by itself.
    var isUnresolved: Bool { trouble != nil }
    /// Also counts a save made a moment ago, which hasn't been read yet.
    var needsAttention: Bool { trouble != nil || waiting != nil || hasUnreadSave }

    var hasUnreadSave: Bool {
        guard let now = locate().flatMap(FileSignature.init) else { return false }
        return now != readSignature
    }

    // MARK: - Watching

    /// The document as it is now is what's in the archive's changes: only what follows is news.
    func startWatching(readAlready: Bool = true) {
        if readAlready { readSignature = FileSignature(document) }
        fileID = FileSignature(document)?.file ?? fileID
        watcher = FolderWatcher(store.documentFolder(id)) { [weak self] in self?.noticed() }
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
        settling?.cancel()
        settling = nil
    }

    /// Looks for a save without waiting for the folder to report it.
    func check() { if hasUnreadSave { noticed() } }

    /// Reads what has been saved until now. A file still being written after a few seconds is left
    /// for later; `needsAttention` stays true.
    func catchUp() async {
        check()
        let deadline = ContinuousClock.now + max(.seconds(5), quiet * 10)
        while settling != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func noticed() {
        changes += 1
        guard settling == nil else { return }
        settling = Task { [weak self, quiet] in
            while let seen = self?.changes {
                try? await Task.sleep(for: quiet)
                guard !Task.isCancelled else { return }
                if self?.changes != seen { continue }
                await self?.read()
                if self?.changes == seen { break }
            }
            self?.settling = nil
        }
    }

    /// The document, also under the name an editor gave it: the same file, still in the folder.
    private func locate() -> URL? {
        if FileSignature(document) != nil { return document }
        let original = store.document(record)
        if FileSignature(original) != nil { return original }
        guard let fileID else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(at: store.documentFolder(id), includingPropertiesForKeys: nil)) ?? []
        return files.first { FileSignature($0)?.file == fileID }
    }

    private func read() async {
        guard let found = locate(), let before = FileSignature(found) else {
            if !isMissing { isMissing = true }
            return
        }
        document = found
        fileID = before.file
        if isMissing { isMissing = false }
        guard before != readSignature else { return }
        do {
            let version = try await store.snapshot(of: found, for: record)
            guard FileSignature(found) == before else {
                // Written while it was being read. What was read may be half of each.
                store.remove(version)
                changes += 1
                return
            }
            readSignature = before
            took(version)
        } catch {
            // Gone or replaced meanwhile: the folder reports that too.
            guard FileSignature(found) == before else { changes += 1; return }
            trouble = .failed(Self.failure(error, name: name))
            log()
        }
    }

    private func took(_ version: WorkingCopyVersion) {
        guard version.digest != waiting?.digest else { return store.remove(version) }
        if let waiting { store.remove(waiting) }
        if version.digest == handled {
            // Nothing new, or back to what's already there.
            store.remove(version)
            waiting = nil
            trouble = nil
            return
        }
        waiting = version
        // A newer save gets another try by itself. A question that was put off isn't asked again.
        if case .failed = trouble { trouble = nil }
        onSave?(self)
    }

    // MARK: - What became of a save

    /// `waiting` is in the archive's changes.
    func staged(_ version: WorkingCopyVersion) {
        handled = version.digest
        sources[version.url] = version.digest
        steps.append(version.url)
        // Unless a newer one arrived meanwhile.
        if waiting == version { waiting = nil }
        trouble = nil
    }

    func fail(_ error: any Error) {
        trouble = .failed(Self.failure(error, name: name))
        log()
    }

    /// Try Again after a save couldn't be read.
    func readAgain() {
        trouble = nil
        noticed()
    }

    /// Gives up what's waiting; the document stays open in the other app.
    func giveUpWaiting() {
        if let waiting {
            handled = waiting.digest
            store.remove(waiting)
            self.waiting = nil
        } else if let digest = try? WorkingCopyStore.digest(of: document) {
            handled = digest
            readSignature = FileSignature(document)
        }
        trouble = nil
        settle()
    }

    /// The content dealt with last needs nothing more, also after a crash.
    func settle() { update { $0.settled = handled } }

    /// A failed write leaves the older record, which at worst offers an edit again.
    func update(_ change: (inout WorkingCopyRecord) -> Void) {
        var next = record
        change(&next)
        guard next != record else { return }
        record = next
        try? store.write(next)
    }

    // MARK: - After a relaunch

    /// Finds an edit an earlier run left behind: in the document, or in the last save read when the
    /// document is gone. False when there's nothing to keep.
    func recover() async -> Bool {
        if locate() == nil {
            // Renamed by an editor in that run.
            let files = (try? FileManager.default.contentsOfDirectory(at: store.documentFolder(id), includingPropertiesForKeys: nil,
                                                                      options: .skipsHiddenFiles)) ?? []
            if files.count == 1, FileSignature(files[0]) != nil { document = files[0] }
        }
        if locate() != nil {
            store.removeVersions(of: id, keeping: nil)
            readSignature = nil
            await read()
            if trouble == nil, waiting == nil { return hasUnreadSave }
        } else if let version = await store.newestVersion(of: id), version.digest != record.settled {
            isMissing = true
            waiting = version
        }
        if waiting != nil { trouble = .recovered }
        return trouble != nil
    }

    func remove() {
        stopWatching()
        store.remove(id)
    }

    // MARK: - Words

    static func failure(_ error: any Error, name: String) -> Failure {
        var failure = Failure(error, .copy, name: name)
        failure.title = String(localized: "The changes to “\(name)” couldn’t be added")
        let next = failure.code.reason == .diskFull
            ? String(localized: "There isn’t enough space on the disk. Free up some space, then try again.")
            : String(localized: "Try again, or export the edited file.")
        failure.advice = String(localized: "The edited file is kept.") + " " + next
        failure.action = .tryAgain
        return failure
    }

    private func log() {
        if case .failed(let failure) = trouble { ProblemLog.shared.record(failure, in: .editing) }
    }
}

extension ArchiveEntry {
    nonisolated static func name(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
    }
}
