import Darwin
import Foundation

/// What can be wrong with an archive file before anything in it is read.
nonisolated enum ArchiveFile {
    /// Whether nothing is at `file`. A folder Stow may not look into doesn't count as empty.
    static func isGone(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    /// Throws for an archive that's gone or empty. Reads only the file's size, so it asks for no
    /// permission and downloads nothing. One part gone from among the others is named, as a gap is.
    @concurrent
    static func check(_ archive: URL) async throws(EngineError) {
        var info = stat()
        guard stat(archive.path, &info) != 0 else {
            if info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 { throw EngineError(.fileEmpty) }
            return
        }
        guard errno == ENOENT || errno == ENOTDIR else { return }
        let name = archive.lastPathComponent
        do {
            let hasOthers = SplitArchive.baseName(name) != nil ? try !SplitArchive.parts(for: archive).isEmpty
                : try LinkedSet.containing(archive) != nil
            if hasOthers { throw EngineError.missingParts([name]) }
        } catch let error as EngineError { throw error } catch {
            // The folder is gone too, or can't be looked into.
        }
        throw EngineError(.fileGone)
    }
}
