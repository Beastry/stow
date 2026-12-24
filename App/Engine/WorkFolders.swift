import Foundation

/// The hidden folders Stow works in beside people's files (`.stow-staging-…`), noted while they
/// exist. Each operation removes its own; what a crash, a force quit or a power cut leaves goes the
/// next time Stow opens, and nobody else would ever find it.
///
/// A note is a small file of its own in Stow's container, so that operations on any thread, and
/// another Stow, never wait for each other here.
nonisolated struct WorkFolders: Sendable {
    static let shared = WorkFolders()

    /// Only names Stow gives, whatever a note says. Everything in them is a copy.
    static let prefixes = [".stow-staging-", ".stow-collect-", ".stow-tray-export-", packagePrefix]
    /// Installer may still be reading what's in these.
    static let packagePrefix = ".stow-installer-"

    private struct Note: Codable {
        var path: String
        /// Gives access again after a relaunch, wherever the folder was chosen.
        var bookmark: Data?
        var process: Int32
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

    /// The folders' own names are unique.
    private func file(for folder: URL) -> URL {
        notes.appending(path: folder.lastPathComponent.trimmingPrefix(".") + ".json")
    }

    /// `folder` exists and is Stow's. Failing to note it is no reason to fail the work.
    func note(_ folder: URL) {
        let note = Note(path: folder.path, bookmark: try? folder.bookmarkData(options: .withSecurityScope), process: process)
        try? FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try? JSONEncoder().encode(note).write(to: file(for: folder), options: .atomic)
    }

    /// Its work is over.
    func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
        // Still there (a disk that went away): the next launch tries again.
        var info = stat()
        if lstat(folder.path, &info) != 0, errno == ENOENT { forget(folder) }
    }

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
            guard let note = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode(Note.self, from: $0) }) else {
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
        guard Self.prefixes.contains(where: folder.lastPathComponent.hasPrefix) else { return true }
        let scoped = resolved?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { resolved?.stopAccessingSecurityScopedResource() } }
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            // On a disk that isn't connected it is still there.
            return FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().path)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { return true }
        return (try? FileManager.default.removeItem(at: folder)) != nil
    }
}
