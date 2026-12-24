import CryptoKit
import Darwin
import Foundation
import OSLog

/// What Stow remembers about one file being edited in another app (#449), so an edit survives a crash.
/// Never a password: it says so if the archive needs one again.
nonisolated struct WorkingCopyRecord: Codable, Equatable, Sendable, Identifiable {
    static let currentVersion = 1

    struct Editor: Codable, Equatable, Sendable {
        var name: String
        var bundleIdentifier: String?
        var processIdentifier: Int32
    }

    var version = currentVersion
    var id = UUID()
    var archivePath: String
    var archiveBookmark: Data?
    /// What the archive on disk looked like (`FileIdentity.mark`) when the edit began, or at the last Save.
    var archiveMark: String?
    var entryPath: String
    var documentName: String
    /// The entry's own permissions, which Save packs again.
    var permissions: Int
    /// The entry's content in the archive on disk; nil when the edit began from an unsaved change.
    var archived: String?
    /// The document needs nothing more while it has this content: the archive holds it, or someone
    /// gave it up. Anything else is an edit that hasn't reached the archive.
    var settled: String
    var started = Date.now
    var editor: Editor?
    /// Which file in the folder is the document (`FileSignature.file`), after an editor renamed it.
    var documentFile: UInt64?
    /// Files saved beside the document that were exported or given up, by `SavedBeside.mark`.
    var decided: [String]?

    var archiveURL: URL { URL(filePath: archivePath, directoryHint: .notDirectory) }
}

/// One save as it was read, never written again: Undo, Redo and Save read it from here.
nonisolated struct WorkingCopyVersion: Equatable, Sendable {
    let url: URL
    let digest: String
    let size: Int64
}

/// Tells one state of a file from the next without reading it.
nonisolated struct FileSignature: Equatable, Sendable {
    private let device: Int32, inode: UInt64, size: Int64
    private let modified: [Int], changed: [Int]
    /// Which file it is, whatever it's called; stays the same across a restart.
    var file: UInt64 { inode }

    /// Nil when there's no regular file there.
    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }
}

/// The working copies on disk: one private folder each, outside the preview cache, so no cache limit
/// or cleanup takes them. ARCHITECTURE.md › Editing in another app has the layout and the rules.
nonisolated final class WorkingCopyStore: Sendable {
    static let defaultLimit: Int64 = 2 << 30
    private static let log = Logger(subsystem: "app.stow.Stow", category: "external-edit")

    /// ".noindex" keeps Spotlight out.
    static var defaultRoot: URL {
        URL.applicationSupportDirectory.appending(path: "Working Copies.noindex", directoryHint: .isDirectory)
    }

    let root: URL
    /// All copies together. A new edit above it is refused; a save into an open one never is.
    let limit: Int64
    /// Copies a file; tests let it fail as a full disk would.
    private let copyFile: @Sendable (URL, URL) throws -> Void

    init(root: URL = defaultRoot, limit: Int64 = defaultLimit,
         copyFile: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        self.root = root
        self.limit = limit
        self.copyFile = copyFile
    }

    // MARK: - Places

    func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }
    func documentFolder(_ id: UUID) -> URL { folder(id).appending(path: "Document", directoryHint: .isDirectory) }
    func document(_ record: WorkingCopyRecord) -> URL {
        documentFolder(record.id).appending(path: record.documentName, directoryHint: .notDirectory)
    }
    private func versions(_ id: UUID) -> URL { folder(id).appending(path: "Versions", directoryHint: .isDirectory) }
    private func recordURL(_ id: UUID) -> URL { folder(id).appending(path: "Record.json", directoryHint: .notDirectory) }

    // MARK: - Creating

    /// The copy's empty folder, which also takes what's extracted on the way to the document.
    func makeFolder(_ id: UUID) throws {
        let manager = FileManager.default
        let isNew = !manager.fileExists(atPath: root.path)
        for folder in [root, folder(id), documentFolder(id), versions(id)] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if isNew {
            // Decrypted files don't belong in a backup.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var root = root
            try? root.setResourceValues(values)
        }
    }

    /// Puts `source` in the copy's folder as its document. Returns its permissions and digest.
    @concurrent
    func place(_ source: URL, as name: String, in id: UUID, quarantinedLike archive: URL) async throws -> (permissions: Int, digest: String) {
        guard !name.isEmpty, name != ".", name != "..", !PathParts.hasSlash(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        let document = documentFolder(id).appending(path: name, directoryHint: .notDirectory)
        try copyFile(source, document)
        guard FileSignature(document) != nil else { throw CocoaError(.fileReadUnknown) }
        let manager = FileManager.default
        let permissions = (try manager.attributesOfItem(atPath: document.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        // Writable for the editor; only its folder keeps others out, so the entry's own permissions stay.
        try manager.setAttributes([.posixPermissions: permissions | 0o600], ofItemAtPath: document.path)
        await Quarantine.propagate(from: archive, to: [document])
        return (permissions, try Self.digest(of: document))
    }

    // MARK: - Versions

    /// A copy of `document` as it is now, with its digest.
    @concurrent
    func snapshot(of document: URL, for record: WorkingCopyRecord) async throws -> WorkingCopyVersion {
        let folder = versions(record.id).appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = folder.appending(path: record.documentName, directoryHint: .notDirectory)
            try copyFile(document, url)
            // An editor that writes a new file and swaps it in may not carry the permissions over.
            try manager.setAttributes([.posixPermissions: record.permissions | 0o400], ofItemAtPath: url.path)
            return try Self.version(at: url)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    /// The last save read before a crash, for a document that's gone.
    @concurrent
    func newestVersion(of id: UUID) async -> WorkingCopyVersion? {
        let manager = FileManager.default
        let folders = (try? manager.contentsOfDirectory(at: versions(id), includingPropertiesForKeys: [.creationDateKey])) ?? []
        func created(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        for folder in folders.sorted(by: { created($0) > created($1) }) {
            guard let file = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?.first,
                  let version = try? Self.version(at: file) else { continue }
            return version
        }
        return nil
    }

    func remove(_ version: WorkingCopyVersion) { remove(version: version.url) }

    func remove(version url: URL) {
        guard owns(url) else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Every version but `kept`: what they were staged for is saved or given up.
    func removeVersions(of id: UUID, keeping kept: WorkingCopyVersion?) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: versions(id), includingPropertiesForKeys: nil)) ?? []
        for folder in folders where folder.lastPathComponent != kept?.url.deletingLastPathComponent().lastPathComponent {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Whether `url` is a version in this store, so it may be deleted.
    private func owns(_ url: URL) -> Bool { PathParts.path(of: url.path, inside: root.path) != nil }

    // MARK: - Records

    func write(_ record: WorkingCopyRecord) throws {
        let data = try JSONEncoder().encode(record)
        let manager = FileManager.default
        let partial = folder(record.id).appending(path: ".Record.\(UUID().uuidString)", directoryHint: .notDirectory)
        guard manager.createFile(atPath: partial.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(partial.path, recordURL(record.id).path) == 0 else {
            let code = errno
            try? manager.removeItem(at: partial)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    func remove(_ id: UUID) { try? FileManager.default.removeItem(at: folder(id)) }

    /// What earlier runs left. A folder without a record was never opened in an editor, so it goes.
    /// One this Stow can't read stays: it may hold somebody's edits, from a newer version for one.
    func leftovers() -> [WorkingCopyRecord] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            guard let data = try? Data(contentsOf: recordURL(id)) else {
                if !FileManager.default.fileExists(atPath: recordURL(id).path) { remove(id) }
                return nil
            }
            guard let record = try? JSONDecoder().decode(WorkingCopyRecord.self, from: data),
                  record.version == WorkingCopyRecord.currentVersion, record.id == id else {
                Self.log.error("Kept a working copy whose record can’t be read")
                return nil
            }
            return record
        }
    }

    // MARK: - Reading

    var usedBytes: Int64 {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        return walker.reduce(Int64(0)) { total, item in
            guard let values = try? (item as? URL)?.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    private static func version(at url: URL) throws -> WorkingCopyVersion {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return WorkingCopyVersion(url: url, digest: try digest(of: url), size: Int64(size))
    }

    static func digest(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            let more = try autoreleasepool {
                guard let data = try file.read(upToCount: 1 << 20), !data.isEmpty else { return false }
                hash.update(data: data)
                return true
            }
            if !more { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
