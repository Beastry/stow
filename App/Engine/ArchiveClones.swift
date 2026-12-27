import Darwin
import Foundation
import Synchronization

/// Clones of the files an operation reads, in a private folder that the engine is let into. A clone takes no
/// time and no space, however large the archive is (#508).
///
/// Stow makes them because Stow is who was given the files. The engine has none of that access, and macOS
/// would ask the person about an archive in Downloads (`SevenZip.Prepared`).
nonisolated final class ArchiveClones: Sendable {
    private let folder: URL?
    private let failed = Mutex<String?>(nil)

    /// Why there's no clone of a file, or nothing the engine could get at them with. For macOS's log.
    var problem: String? { folder == nil ? "no folder for clones" : failed.withLock { $0 } }

    init() {
        guard let staging = try? Self.staging.get() else { folder = nil; return }
        let folder = staging.directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        self.folder = mkdir(folder.path, 0o700) == 0 ? folder : nil
    }

    private static let staging = Result { try StagingFolder(named: "ArchiveClones") }

    /// For an extraction, Stow's own disk can be another one than the archive's, and not every disk can clone.
    /// False then: the engine copies the files instead.
    func add(_ file: FileHandle, named name: String) -> Bool {
        guard let folder else { return false }
        var info = stat()
        // A folder could be cloned as well. Copying one says what's wrong.
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            failed.withLock { $0 = "not a file" }
            return false
        }
        let place = SevenZip.Prepared.place(of: name, in: folder).path
        guard fclonefileat(file.fileDescriptor, AT_FDCWD, place, UInt32(CLONE_NOOWNERCOPY)) == 0 else {
            let code = errno
            failed.withLock { $0 = "clonefile \(code)" }
            return false
        }
        // It's as locked as the original, and as closed to its owner. No other flag may go: some say
        // how the contents are stored.
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        if lstat(place, &info) == 0, info.st_flags & locks != 0 { chflags(place, info.st_flags & ~locks) }
        chmod(place, 0o600)
        return true
    }

    /// Nil when macOS can't make one, or when there isn't a clone of every file.
    var bookmark: Data? {
        guard let folder, problem == nil else { return nil }
        do { return try SharedFolder.bookmark(for: folder) } catch {
            failed.withLock { $0 = "bookmark of the clones: " + SharedFolder.problem(error) }
            return nil
        }
    }

    /// The engine is done with them.
    func remove() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    deinit { remove() }
}
