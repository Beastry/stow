import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Captured when editing begins, then passed back to `save(identity:)`.
nonisolated struct FileIdentity: Equatable, @unchecked Sendable {
    private var resourceIdentifier: NSObject
    private var size: Int
    private var modified: Date?
    private var edgeHash: Data

    init(of url: URL) throws(EngineError) {
        // A link has a size and a date of its own.
        var url = ArchiveSaver.file(at: url)
        // The URL may still know what it was told about the file that was there before.
        url.removeAllCachedResourceValues()
        do {
            let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey, .fileSizeKey, .contentModificationDateKey])
            guard let identifier = values.fileResourceIdentifier as? NSObject, let size = values.fileSize else {
                throw EngineError(.failed)
            }
            // Opaque resource identifiers compare by Foundation value equality. Never mutate them.
            resourceIdentifier = identifier
            self.size = size
            modified = values.contentModificationDate
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            hash.update(data: try file.read(upToCount: 65_536) ?? Data())
            try file.seek(toOffset: UInt64(max(0, size - 65_536)))
            hash.update(data: try file.read(upToCount: 65_536) ?? Data())
            edgeHash = Data(hash.finalize())
        } catch { throw EngineError(error) }
    }

    /// The same facts in a form that can be written down. The resource identifier isn't among them:
    /// it doesn't outlive a restart.
    var mark: String {
        let date = modified.map { String($0.timeIntervalSinceReferenceDate) } ?? "-"
        return "\(size)|\(date)|" + edgeHash.map { String(format: "%02x", $0) }.joined()
    }
}

enum ArchiveSaver {
    /// Internal fault injection, available to @testable imports in every build configuration.
    enum Faults: Sendable {
        case none
        /// Hands the engine a descriptor it can't write to, so the transfer itself fails.
        case failWrite
        case failBeforeSwap
        case cancelDuringEngine
        case cancelDuringTransfer
    }

    /// Supply the identity captured when the archive was opened. Omitting it captures a baseline
    /// immediately, useful for callers performing a single edit without an editing session.
    static func save(archive url: URL, operations: [EditOperation], items: [TreeStream.Item],
                     password: String? = nil, encryptNewItems: Bool = true, faults: Faults = .none,
                     identity: FileIdentity? = nil,
                     progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws(EngineError) -> ArchiveListing {
        // Put in the place of a link, the new archive would leave the old one where the link points.
        let url = file(at: url)
        do {
            let baseline: FileIdentity
            if let identity { baseline = identity }
            else { baseline = try FileIdentity(of: url) }
            return try await coordinated(url) { coordinatedURL in
                try await saveCoordinated(coordinatedURL, identity: baseline, operations: operations, items: items,
                                          password: password, encryptNewItems: encryptNewItems, faults: faults, progress: progress)
            }
        } catch { throw error is CancellationError || Task.isCancelled ? EngineError(.cancelled) : EngineError(error) }
    }

    private static func saveCoordinated(_ url: URL, identity: FileIdentity, operations: [EditOperation],
                                        items: [TreeStream.Item], password: String?, encryptNewItems: Bool,
                                        faults: Faults, progress: @escaping @Sendable (Double) -> Void) async throws -> ArchiveListing {
        try await writeEdited(url, destination: url, replaceOriginal: true, identity: identity,
                              operations: operations, items: items, password: password,
                              encryptNewItems: encryptNewItems, faults: faults, progress: progress)
    }

    private static func writeEdited(_ url: URL, destination: URL, replaceOriginal: Bool, replacesCopy: Bool = false,
                                    identity: FileIdentity?,
                                    operations: [EditOperation], items: [TreeStream.Item], password: String?,
                                    encryptNewItems: Bool, faults: Faults,
                                    progress: @escaping @Sendable (Double) -> Void) async throws -> ArchiveListing {
        func checkIdentity() throws {
            guard let identity else { return }
            guard (try? FileIdentity(of: url)) == identity else { throw EngineError(.changedOnDisk) }
        }
        try checkIdentity()
        try Task.checkCancellation()
        let manager = FileManager.default
        let engine = ArchiveEngine.shared
        let listing = try await engine.list(url, password: password)
        guard let format = EditableFormat(listing: listing, fileName: url.lastPathComponent) else {
            throw EngineError(.failed, String(localized: "This archive format cannot be edited."))
        }
        let sources = items.compactMap { item -> ListedEntry? in
            guard let values = try? item.source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]) else { return nil }
            return ListedEntry(path: item.path, isFolder: values.isDirectory == true && values.isSymbolicLink != true,
                               isSymlink: values.isSymbolicLink == true, size: Int64(values.fileSize ?? 0))
        }
        _ = try EditPlan.steps(for: operations, listing: listing, format: format, sources: sources)
        // 7-Zip knows an empty TAR, which is nothing but zeros, only by its extension.
        if format == .tar, destination.pathExtension.lowercased() != "tar",
           EditPlan.apply(operations, to: listing, sources: sources).entries.isEmpty {
            throw EngineError(.failed, String(localized: "With nothing in it, this TAR could only be opened again if its name ended in “.tar”. Keep an item, or save a copy with that name."))
        }
        var original = stat()
        let mode = stat(url.path, &original) == 0 ? original.st_mode & 0o777 : 0o644
        let staging = try Self.makeStaging(for: replaceOriginal ? url : destination)
        defer { staging.cleanup() }
        let temporary = staging.file
        // Beside the archive it's there already, empty.
        var fd = open(temporary.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if case .failWrite = faults, fd >= 0 {
            close(fd)
            fd = open(temporary.path, O_RDONLY | O_CLOEXEC)
        }
        guard fd >= 0 else { throw EngineError(errno: errno, String(localized: "Couldn’t create the replacement file.")) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let id = UUID().uuidString
        defer { engine.discard(operation: id) }
        let request = EditRequest(operationID: id, format: format, operations: operations,
                                  password: password, encryptNewItems: encryptNewItems)
        let editing = TaskSlot<EditReport>()
        let editTask = Task {
            try await engine.edit(url, items: items, request: request, onSent: { _ in }, onProgress: { fraction in
                progress(fraction * 0.8)
                if case .cancelDuringEngine = faults, fraction > 0 { editing.cancel() }
            })
        }
        editing.set(editTask)
        let report = try await withTaskCancellationHandler { try await editTask.value } onCancel: { editTask.cancel() }
        if case .cancelDuringEngine = faults { throw EngineError(.cancelled) }
        try Task.checkCancellation()
        let transferring = TaskSlot<Void>()
        let transfer = Task {
            try await engine.sendFile(operation: id, to: handle) { fraction in
                progress(0.8 + fraction * 0.1)
                if case .cancelDuringTransfer = faults { transferring.cancel() }
            }
        }
        transferring.set(transfer)
        try await withTaskCancellationHandler { try await transfer.value } onCancel: { transfer.cancel() }
        if case .cancelDuringTransfer = faults { throw EngineError(.cancelled) }
        try handle.close()
        try Task.checkCancellation()
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size.map(Int64.init) == report.size, report.verified else {
            throw EngineError(.failed, String(localized: "The replacement archive is incomplete. The original was kept."))
        }
        let received = try await engine.list(temporary, as: destination.lastPathComponent, password: password)
        guard received.entries == report.listing.entries else {
            throw EngineError(.failed, String(localized: "The replacement archive is incomplete. The original was kept."))
        }
        progress(0.95)
        try Task.checkCancellation()
        try checkIdentity()
        if case .failBeforeSwap = faults { throw EngineError(.failed, String(localized: "Couldn’t replace the archive. The original was kept.")) }
        if replaceOriginal {
            do {
                _ = try manager.replaceItemAt(url, withItemAt: temporary, backupItemName: nil, options: [])
            } catch {
                try checkIdentity()
                if EngineError(error).failure == .diskFull { throw EngineError(.diskFull) }
                throw EngineError(.failed, String(localized: "Couldn’t replace the archive. The original was kept."))
            }
        } else if replacesCopy, (try? destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            do {
                _ = try manager.replaceItemAt(destination, withItemAt: temporary, backupItemName: nil, options: [])
            } catch {
                if EngineError(error).failure == .diskFull { throw EngineError(.diskFull) }
                throw EngineError(.failed, String(localized: "Couldn’t save a copy of the archive."))
            }
        } else {
            if FileManager.default.fileExists(atPath: destination.path) {
                throw EngineError(.failed, String(localized: "An item named “\(destination.lastPathComponent)” already exists."))
            }
            // It was private while it was being written. Others may read the copy if they may read the original.
            chmod(temporary.path, mode | 0o600)
            do {
                try manager.moveItem(at: temporary, to: destination)
            } catch {
                if EngineError(error).failure == .diskFull { throw EngineError(.diskFull) }
                throw EngineError(.failed, String(localized: "Couldn’t save a copy of the archive."))
            }
        }
        progress(1)
        return report.listing
    }

    /// The file itself, where `url` is a link to it.
    nonisolated static func file(at url: URL) -> URL {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK ? url.resolvingSymlinksInPath() : url
    }

    /// Writes the edited archive to `destination` without touching the original. Used for
    /// "Save a Copy" when the original changed on disk or lives on a volume Stow can't replace in place.
    /// Pass `ignoreIdentity: true` after an external change so the current on-disk bytes are the base,
    /// and `replacing: true` when people agreed to replace a file that's already there.
    static func saveCopy(from archive: URL, to destination: URL, operations: [EditOperation], items: [TreeStream.Item],
                         password: String? = nil, encryptNewItems: Bool = true, faults: Faults = .none,
                         identity: FileIdentity? = nil, ignoreIdentity: Bool = false, replacing: Bool = false,
                         progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws(EngineError) -> ArchiveListing {
        do {
            let baseline: FileIdentity?
            if ignoreIdentity { baseline = nil }
            else if let identity { baseline = identity }
            else { baseline = try FileIdentity(of: archive) }
            return try await coordinated(archive) { coordinatedURL in
                try await writeEdited(coordinatedURL, destination: destination, replaceOriginal: false, replacesCopy: replacing,
                                      identity: baseline, operations: operations, items: items,
                                      password: password, encryptNewItems: encryptNewItems, faults: faults, progress: progress)
            }
        } catch { throw error is CancellationError || Task.isCancelled ? EngineError(.cancelled) : EngineError(error) }
    }

    /// Renames the archive file on disk. Parent-folder write access must already be granted
    /// (see `FolderAccess`). Keeps the same volume; used for File › Rename Archive… including SMB/NAS.
    static func renameArchive(at url: URL, to newName: String) throws(EngineError) -> URL {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !PathParts.hasSlash(trimmed), trimmed != ".", trimmed != ".." else {
            throw EngineError(.failed, String(localized: "Enter a name without a slash."))
        }
        let destination = url.deletingLastPathComponent().appending(path: trimmed)
        guard destination.standardizedFileURL != url.standardizedFileURL else { return url }
        if FileManager.default.fileExists(atPath: destination.path) {
            throw EngineError(.failed, String(localized: "An item named “\(trimmed)” already exists."))
        }
        var coordinationError: NSError?
        var moveError: (any Error)?
        var moved: URL?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forMoving,
                                       writingItemAt: destination, options: .forReplacing,
                                       error: &coordinationError) { from, to in
            do {
                try FileManager.default.moveItem(at: from, to: to)
                moved = to
            } catch {
                moveError = error
            }
        }
        if let moved { return moved }
        if let moveError { throw EngineError(moveError) }
        throw EngineError(coordinationError ?? EngineError(.failed).nsError)
    }

    /// Same-volume staging: prefer the system replacement directory; on SMB/FAT and other volumes
    /// where that lands elsewhere, stage a sibling next to the archive (caller must have write access).
    /// `besideArchive` is for tests, whose disk has a replacement directory.
    nonisolated static func makeStaging(for url: URL, besideArchive: Bool = false, workFolders: WorkFolders = .shared)
        throws(EngineError) -> (file: URL, cleanup: @Sendable () -> Void) {
        let manager = FileManager.default
        // A Save panel can authorize a new file without authorizing sibling creation. Its parent
        // identifies the volume while the destination does not yet exist; keep staging private.
        let volumeURL = manager.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        if !besideArchive,
           let directory = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: volumeURL, create: true) {
            var originalInfo = stat(), stagingInfo = stat()
            if stat(volumeURL.path, &originalInfo) == 0, stat(directory.path, &stagingInfo) == 0,
               originalInfo.st_dev == stagingInfo.st_dev {
                let temporary = directory.appending(path: url.lastPathComponent + ".stow-saving")
                return (temporary, { try? FileManager.default.removeItem(at: directory) })
            }
            try? manager.removeItem(at: directory)
        }
        do {
            let temporary = try workFolders.makeFile(.archive, beside: url)
            return (temporary, { workFolders.remove(temporary) })
        } catch {
            throw EngineError(errno: error.code.rawValue, String(localized: "Stow can’t write a temporary file next to the archive. Save a copy instead."))
        }
    }

    /// Whether saving over `file` takes access to its folder: to write a file beside it, or because Stow may
    /// only read the archive itself.
    nonisolated static func needsFolder(of file: URL) -> Bool { needsSiblingStaging(for: file) || mayOnlyRead(file) }

    /// An archive opened from its Quick Look preview is Stow's to read, not to replace: a preview has no more
    /// than that to pass on. The sandbox says EPERM. The file's own permissions say EACCES, and like a
    /// locked file they're nothing that access to the folder is asked for.
    nonisolated static func mayOnlyRead(_ file: URL) -> Bool {
        var info = stat()
        guard stat(file.path, &info) == 0, info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0 else { return false }
        return access(file.path, W_OK) != 0 && errno == EPERM
    }

    /// Whether `url`'s parent is on a volume where `itemReplacementDirectory` is same-device.
    nonisolated static func needsSiblingStaging(for url: URL) -> Bool {
        let manager = FileManager.default
        guard let directory = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true) else {
            return true
        }
        defer { try? manager.removeItem(at: directory) }
        var originalInfo = stat(), stagingInfo = stat()
        guard stat(url.path, &originalInfo) == 0, stat(directory.path, &stagingInfo) == 0 else { return true }
        return originalInfo.st_dev != stagingInfo.st_dev
    }

    /// The coordinator's accessor must remain alive across engine awaits. Block only a dedicated
    /// utility queue; the main actor and cooperative executor remain free to service XPC replies.
    private static func coordinated(_ url: URL, operation: @escaping @MainActor @Sendable (URL) async throws -> ArchiveListing)
        async throws -> ArchiveListing {
        let state = CoordinationState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ArchiveListing, any Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    var coordinationError: NSError?
                    var outcome: Result<ArchiveListing, any Error>?
                    NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinatedURL in
                        let task = Task { @MainActor in try await operation(coordinatedURL) }
                        state.start(task)
                        let completed = DispatchSemaphore(value: 0)
                        let box = ResultBox()
                        Task {
                            box.set(await task.result)
                            completed.signal()
                        }
                        completed.wait()
                        outcome = box.get()
                    }
                    if let outcome { continuation.resume(with: outcome) }
                    else { continuation.resume(throwing: coordinationError ?? EngineError(.failed).nsError) }
                }
            }
        } onCancel: { state.cancel() }
    }

    private nonisolated final class CoordinationState: Sendable {
        private let lock = Mutex<(cancelled: Bool, task: Task<ArchiveListing, any Error>?)>((false, nil))
        func start(_ task: Task<ArchiveListing, any Error>) {
            let cancelled = lock.withLock { state in
                state.task = task
                return state.cancelled
            }
            if cancelled { task.cancel() }
        }
        func cancel() {
            lock.withLock { state in
                state.cancelled = true
                return state.task
            }?.cancel()
        }
    }

    private nonisolated final class ResultBox: Sendable {
        private let lock = Mutex<Result<ArchiveListing, any Error>?>(nil)
        func set(_ value: Result<ArchiveListing, any Error>) { lock.withLock { $0 = value } }
        func get() -> Result<ArchiveListing, any Error>? { lock.withLock { $0 } }
    }

    /// Lets a progress callback cancel the task it reports for (fault injection).
    private nonisolated final class TaskSlot<Success: Sendable>: Sendable {
        private let lock = Mutex<Task<Success, any Error>?>(nil)
        func set(_ task: Task<Success, any Error>) { lock.withLock { $0 = task } }
        func cancel() { lock.withLock { $0 }?.cancel() }
    }
}
