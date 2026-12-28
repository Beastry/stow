import Foundation

/// The hidden folders Stow works in beside people's files (`.stow-staging-…`), and the files a save
/// writes beside an archive (`.Name.zip.stow-saving-…`), noted while they exist. Each operation
/// removes its own; what a crash, a force quit or a power cut leaves goes the next time Stow opens,
/// and nobody else would ever find it.
///
/// A note is a small file of its own in Stow's container, so that operations on any thread, and
/// another Stow, never wait for each other here.
nonisolated struct WorkFolders: Sendable {
    static let shared = WorkFolders()

    /// Only names Stow gives, whatever a note says. Everything in them is a copy.
    static let prefixes = [".stow-staging-", ".stow-collect-", ".stow-tray-export-", packagePrefix]
    /// Installer may still be reading what's in these.
    static let packagePrefix = ".stow-installer-"

    /// What a save writes beside an archive until it takes the archive's place, on a disk with no
    /// folder of its own for that.
    enum SaveFile: String, CaseIterable {
        case archive = ".stow-saving-", comment = ".stow-comment-"

        /// The archive's name in `.Name.zip.stow-saving-<UUID>`, and the part after it; nil for any other name.
        static func parts(of name: String) -> (archive: String, id: String)? {
            guard name.hasPrefix(".") else { return nil }
            for kind in allCases {
                guard let marker = name.range(of: kind.rawValue, options: .backwards),
                      UUID(uuidString: String(name[marker.upperBound...])) != nil else { continue }
                let archive = name[..<marker.lowerBound].dropFirst()
                return archive.isEmpty ? nil : (String(archive), String(name[marker.lowerBound...].dropFirst()))
            }
            return nil
        }
    }

    private struct Note: Codable {
        var path: String
        /// Gives access again after a relaunch, wherever the folder was chosen.
        var bookmark: Data?
        var process: Int32
        /// A save's file: whether the archive it's for was there already.
        var replaces: Bool?
    }

    private let notes: URL
    private let process: Int32
    private let isRunning: @Sendable (Int32) -> Bool

    init(notes: URL = .applicationSupportDirectory.appending(path: "Stow/WorkFolders", directoryHint: .isDirectory),
         process: Int32 = getpid(), isRunning: @escaping @Sendable (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) {
        self.notes = notes
        self.process = process
        self.isRunning = isRunning
    }

    /// The folders' own names are unique, and so is the end of a save's file. Its whole name can be too long.
    private func file(for folder: URL) -> URL {
        let name = folder.lastPathComponent
        return notes.appending(path: (SaveFile.parts(of: name)?.id ?? String(name.trimmingPrefix("."))) + ".json")
    }

    /// `folder` exists and is Stow's. Failing to note it is no reason to fail the work.
    func note(_ folder: URL) { note(folder, replaces: nil) }

    private func note(_ folder: URL, replaces: Bool?) {
        let note = Note(path: folder.path, bookmark: try? folder.bookmarkData(options: .withSecurityScope), process: process,
                        replaces: replaces)
        try? FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try? JSONEncoder().encode(note).write(to: file(for: folder), options: .atomic)
    }

    /// An empty file to save `archive` in, beside it. `remove` it afterwards, also when it has taken
    /// the archive's place: nothing is left under its name then.
    func makeFile(_ kind: SaveFile, beside archive: URL) throws(POSIXError) -> URL {
        let file = archive.deletingLastPathComponent()
            .appending(path: ".\(archive.lastPathComponent)\(kind.rawValue)\(UUID().uuidString)", directoryHint: .notDirectory)
        let made = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard made >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(made)
        note(file, replaces: Self.exists(archive.path))
        return file
    }

    private static func note(in file: URL) -> Note? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Note.self, from: $0) }
    }

    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Its work is over.
    func remove(_ folder: URL) {
        if (try? FileManager.default.removeItem(at: folder)) != nil { return forget(folder) }
        // It may have another name by now, as what it was for; have been moved, along with the folder it's in; or be
        // on a disk that went away. What can't be removed now is tried again at the next launch.
        let file = file(for: folder)
        guard let note = Self.note(in: file), clear(note) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// `remove`, off the main thread: what a stopped extraction leaves can be 100,000 files.
    @concurrent
    func discard(_ folder: URL) async { remove(folder) }

    /// Nothing is left of it, or people have been told where it is and what for.
    func forget(_ folder: URL) {
        try? FileManager.default.removeItem(at: file(for: folder))
    }

    /// Call at launch, before Stow has any work of its own: removes what Stows that are gone left.
    /// The notes are listed before this returns, so work that starts meanwhile is never among them.
    @discardableResult
    func sweep(keepingPackages: Bool) -> Task<Void, Never> {
        let files = (try? FileManager.default.contentsOfDirectory(at: notes, includingPropertiesForKeys: nil)) ?? []
        return Task { await clear(files, keepingPackages: keepingPackages) }
    }

    @concurrent
    private func clear(_ files: [URL], keepingPackages: Bool) async {
        for file in files {
            guard let note = Self.note(in: file) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            // This process's number on an older note is a number used again.
            guard note.process == process || !isRunning(note.process) else { continue }
            if keepingPackages, URL(filePath: note.path).lastPathComponent.hasPrefix(Self.packagePrefix) { continue }
            if clear(note) { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Whether the note is settled: its folder removed, already gone, or not something to remove.
    private func clear(_ note: Note) -> Bool {
        var stale = false
        let resolved = note.bookmark.flatMap {
            try? URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
        }
        // A folder published by renaming it has another name by now, and is people's own.
        let folder = resolved ?? URL(filePath: note.path, directoryHint: .isDirectory)
        let saved = SaveFile.parts(of: folder.lastPathComponent)
        guard saved != nil || Self.prefixes.contains(where: folder.lastPathComponent.hasPrefix) else { return true }
        let scoped = resolved?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { resolved?.stopAccessingSecurityScopedResource() } }
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            // On a disk that isn't connected it is still there.
            return FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().path)
        }
        guard info.st_mode & S_IFMT == (saved == nil ? S_IFDIR : S_IFREG) else { return true }
        // The archive it was to replace is gone, perhaps halfway through being replaced. What was
        // saved can then be all there is of it, so it stays, and is looked at again next time.
        if let saved, note.replaces != false,
           !Self.exists(folder.deletingLastPathComponent().appending(path: saved.archive).path) { return false }
        return (try? FileManager.default.removeItem(at: folder)) != nil
    }
}
