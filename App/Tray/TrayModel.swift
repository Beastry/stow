import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// App-managed Tray groups for temporary packing (#179). Ownership is explicit: only folders
/// created under `root` are disposable. User-chosen Collect destinations are never attached.
nonisolated enum TrayTemporaryGroups {
    static let folderName = "TrayGroups"

    static func root(fileManager: FileManager = .default) -> URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let base = caches.appending(path: "Stow", directoryHint: .isDirectory)
            .appending(path: folderName, directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func isOwned(_ url: URL, fileManager: FileManager = .default) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = root(fileManager: fileManager).resolvingSymlinksInPath().standardizedFileURL.path
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    /// Removes owned group folders that are no longer referenced (quit / abandoned).
    static func purgeAbandoned(keeping urls: [URL], fileManager: FileManager = .default) {
        let root = root(fileManager: fileManager)
        let keep = Set(urls.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
        let children = (try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        for child in children {
            let path = child.resolvingSymlinksInPath().standardizedFileURL.path
            guard !keep.contains(path) else { continue }
            try? fileManager.removeItem(at: child)
        }
    }
}

/// Collect stages a complete directory before publication. Unsupported volumes use an exclusive
/// copy, visible while writing; cancellation/error removes only unchanged output owned by this copy.
nonisolated enum TrayCollection {
    struct RetainedCopies: Error {
        let folder: URL
        let copyError: any Error
        let cleanupError: any Error

        var locations: [URL] {
            [folder] + PublicationRecovery.paths(in: copyError, otherwise: [])
        }
    }

    struct RecursiveDestination: LocalizedError {
        var errorDescription: String? {
            String(localized: "Choose a destination outside the folders being collected.")
        }
    }

    /// Off the main actor: a disk that can't clone files takes as long as the files are big.
    @concurrent
    static func collect(_ urls: [URL], named name: String, into parent: URL) async throws -> URL {
        try copy(urls, named: name, into: parent)
    }

    static func copy(_ urls: [URL], named name: String, into parent: URL,
                     fileManager: FileManager = .default,
                     checkCancellation: () throws -> Void = { try Task.checkCancellation() },
                     publicationOptions: ExclusivePublication.Options = .init()) throws -> URL {
        let resolvedParent = parent.resolvingSymlinksInPath().standardizedFileURL.path
        for url in urls {
            let source = url.resolvingSymlinksInPath().standardizedFileURL
            if (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               resolvedParent == source.path || resolvedParent.hasPrefix(source.path + "/") {
                throw RecursiveDestination()
            }
        }
        let destination = parent.appending(path: name, directoryHint: .isDirectory)
        let staging = parent.appending(path: ".stow-collect-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        WorkFolders.shared.note(staging)
        defer { WorkFolders.shared.forget(staging) }
        do {
            for url in urls {
                try checkCancellation()
                // "Notes 2.txt", not "Notes.txt 2"; a folder's dot belongs to its name.
                let isFolder = Placement.isPlainFolder(url)
                var attempt = 1
                var child = staging.appending(path: url.lastPathComponent)
                while fileManager.fileExists(atPath: child.path) || (try? fileManager.destinationOfSymbolicLink(atPath: child.path)) != nil {
                    attempt += 1
                    child = staging.appending(path: Extraction.numbered(url.lastPathComponent, attempt, isFolder: isFolder))
                }
                try fileManager.copyItem(at: url, to: child)
            }
            let receipt = try ExclusivePublication.publishSynchronously(source: staging, to: destination,
                                                                          options: publicationOptions,
                                                                          checkCancellation: checkCancellation)
            receipt.commit()
            if receipt.usedCopyFallback { try? fileManager.removeItem(at: staging) }
            return destination
        } catch {
            let copyError = error
            do { try fileManager.removeItem(at: staging) }
            catch { throw RetainedCopies(folder: staging, copyError: copyError, cleanupError: error) }
            if copyError is ExclusivePublication.Failure { throw PublicationRecovery.engineError(copyError) }
            throw copyError
        }
    }
}

/// Exports one owned result without moving its only copy. Copy into the destination volume,
/// then publish without replacing a destination created by another writer.
nonisolated enum TrayExport {
    static let destinationKey = "tray.lastExportDestination"

    static func isOwnedResult(_ url: URL, root: URL = TrayTemporaryGroups.root()) -> Bool {
        let source = url.resolvingSymlinksInPath().standardizedFileURL
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        return source.path.hasPrefix(root.path + "/") && values?.isSymbolicLink != true
    }

    @concurrent
    static func save(_ source: URL, into parent: URL) async throws -> URL {
        try copy(source, into: parent, checkCancellation: { try Task.checkCancellation() })
    }

    static func copy(_ source: URL, into parent: URL, ownedRoot: URL = TrayTemporaryGroups.root(), fileManager: FileManager = .default,
                     checkCancellation: () throws -> Void = {},
                     publicationOptions: ExclusivePublication.Options = .init()) throws -> URL {
        guard isOwnedResult(source, root: ownedRoot) else { throw CocoaError(.fileReadNoPermission) }
        let rootPath = ownedRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let parentPath = parent.resolvingSymlinksInPath().standardizedFileURL.path
        guard parentPath != rootPath && !parentPath.hasPrefix(rootPath + "/") else {
            throw TrayCollection.RecursiveDestination()
        }
        try checkCancellation()
        let staging = parent.appending(path: ".stow-tray-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        WorkFolders.shared.note(staging)
        defer { WorkFolders.shared.forget(staging) }
        do {
            let staged = staging.appending(path: source.lastPathComponent)
            try fileManager.copyItem(at: source, to: staged)
            try checkCancellation()
            let isFolder = Placement.isPlainFolder(source)
            for attempt in 1...10_000 {
                try checkCancellation()
                let target = parent.appending(path: Extraction.numbered(source.lastPathComponent, attempt, isFolder: isFolder))
                do {
                    let receipt = try ExclusivePublication.publishSynchronously(source: staged, to: target,
                        options: publicationOptions, checkCancellation: checkCancellation)
                    receipt.commit()
                    // Publication is complete; do not report it as failed and invite a duplicate.
                    try? fileManager.removeItem(at: staging)
                    return target
                } catch ExclusivePublication.Failure.collision {
                    continue
                }
            }
            throw CocoaError(.fileWriteFileExists)
        } catch {
            let copyError = error
            do { try fileManager.removeItem(at: staging) }
            catch { throw TrayCollection.RetainedCopies(folder: staging, copyError: copyError, cleanupError: error) }
            if copyError is ExclusivePublication.Failure { throw PublicationRecovery.engineError(copyError) }
            throw copyError
        }
    }
}

/// One thing on the Tray: a real file or folder, or a sample row for design review.
nonisolated struct TrayItem: Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var size: Int64
    var url: URL?
    var isFolder = false
    /// Created under `TrayTemporaryGroups` for packing; Stow may delete it after a successful pack
    /// or when the row leaves the Tray. Never set for user-chosen Collect destinations.
    var isTemporaryGroup = false
    /// The file the row was given (#393), so it follows a rename and isn't fooled by another file
    /// saved under its old name. Nil for samples and for the children of a browsed folder.
    var identity: TrayFileIdentity?
    /// Whether the file can be used now; set by `TrayController.refreshAvailability()`.
    var availability: TrayAvailability = .available
    var isAvailable: Bool { availability.isAvailable }

    init(id: UUID = UUID(), name: String, size: Int64, url: URL? = nil, isFolder: Bool = false,
         isTemporaryGroup: Bool = false, identity: TrayFileIdentity? = nil,
         availability: TrayAvailability = .available) {
        self.id = id
        self.name = name
        self.size = size
        self.url = url
        self.isFolder = isFolder
        self.isTemporaryGroup = isTemporaryGroup
        self.identity = identity
        self.availability = availability
    }

    init(url: URL) {
        self.init(url: url, isTemporaryGroup: false)
    }

    init(url: URL, isTemporaryGroup: Bool, tracksIdentity: Bool = true) {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey])
        let folder = values?.isDirectory == true && values?.isPackage != true
        self.init(name: url.lastPathComponent, size: Int64(values?.fileSize ?? 0), url: url, isFolder: folder,
                  isTemporaryGroup: isTemporaryGroup)
        if tracksIdentity { identity = TrayFileIdentity(of: url) }
    }

    /// One of several files added together. A plain file's `stat`, which says which file it is, also says
    /// how big: asking for that again took longer than everything else.
    init(url: URL, volumes: inout TrayFileIdentity.Volumes) {
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
            self.init(name: url.lastPathComponent, size: Int64(info.st_size), url: url)
        } else {
            self.init(url: url, isTemporaryGroup: false, tracksIdentity: false)
        }
        identity = TrayFileIdentity(of: url, volumes: &volumes)
    }

    /// Takes in what a check found: where the file is now, under what name, and how big.
    mutating func update(to found: TrayLocator.Found) {
        url = found.url
        name = found.url.lastPathComponent
        isFolder = found.isFolder
        if !found.isFolder { size = found.size }
        if let identity = found.identity { self.identity = identity }
        availability = .available
    }

    var contentType: UTType {
        if isFolder { return .folder }
        return UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
    }

    var isArchive: Bool { ArchiveTypes.type(forFileName: name) != nil }
}

/// The Tray's border, chosen in Settings › General.
nonisolated enum TrayBorder: String, CaseIterable, Identifiable, Sendable {
    case accent, blue, green, pink, purple, graphite
    var id: Self { self }

    var title: String {
        switch self {
        case .accent: String(localized: "Accent")
        case .blue: String(localized: "Blue")
        case .green: String(localized: "Green")
        case .pink: String(localized: "Pink")
        case .purple: String(localized: "Purple")
        case .graphite: String(localized: "Graphite")
        }
    }

    var color: Color {
        switch self {
        case .accent: .accentColor
        case .blue: .blue
        case .green: .green
        case .pink: .pink
        case .purple: .purple
        case .graphite: .gray
        }
    }
}

/// Where the Tray lives: what it comes out of. A drag of files finds it at its menu-bar icon.
nonisolated enum TrayHome: Equatable, Sendable {
    /// Under its menu-bar icon.
    case menuBar
    /// At the right edge of the screen, when there's no menu-bar icon.
    case screenEdge
    /// Wherever people dragged it to.
    case placed
}

/// Pure rules the Tray follows; kept apart from AppKit so they can be tested.
nonisolated enum TrayRules {
    // MARK: Drags (#180)

    /// How long files are held over the menu-bar icon before the Tray comes out: the system's
    /// spring-loading delay (System Settings › Accessibility › Pointer Control, as Finder uses for
    /// folders), 0.5 s when it isn't set, kept to a range that can't feel stuck or jumpy.
    /// Passing over the icon, or anywhere else, brings nothing out: ArcZip's Box opens over its
    /// own width ~160 pt down (ArcZip 1.1.5, 2026-10-26), and on a laptop screen an area like that,
    /// or Stow's earlier hint at the screen's edge, caught drags only passing by.
    static func springDelay(system: Double?) -> Duration {
        TrayTiming.springDelay(system: system)
    }

    /// How long the menu-bar icon shows a full tray after files are dropped on it.
    static let dropConfirmation: Duration = TrayTiming.dropConfirmation

    /// How long a Tray that a drag brought out waits after the drag ends before it goes back, if
    /// nothing was dropped on it: long enough to see a drop land, short enough not to linger.
    static let unusedDragGrace: Duration = .milliseconds(800)

    /// Whether a Tray a drag brought out should go back now: the drag is over, nothing was dropped
    /// on it (`revealedByDrag` is cleared by a drop), and it isn't pinned or under the pointer.
    static func shouldTuckAfterDrag(revealedByDrag: Bool, isDragging: Bool, pinned: Bool, isHovered: Bool) -> Bool {
        revealedByDrag && !isDragging && !pinned && !isHovered
    }

    /// The rows once files have been dropped or added, and what became of them.
    struct Addition {
        var rows: [TrayItem]
        /// New, at the end of `rows`.
        var added: [TrayItem] = []
        /// There already under an older path (renamed or moved since, or out of reach there): the row
        /// takes the new path, and the access the drop just gave.
        var relinked: [TrayItem] = []
        /// Every row the files are in, new or not.
        var named: [TrayItem] = []
    }

    /// Adds files that aren't on the Tray yet, by standardized path and by the file itself. Each looks
    /// up its row: comparing it with all of them took 0.9 s for 1,600 files.
    static func add(_ urls: [URL], to items: [TrayItem]) -> Addition {
        var rows = items, relinked: [Int] = [], volumes = TrayFileIdentity.Volumes()
        var paths = items.map { $0.url?.standardizedFileURL.path }
        var files: [UInt64: [Int]] = [:]
        for (index, item) in items.enumerated() {
            if let identity = item.identity { files[identity.inode, default: []].append(index) }
        }
        let dropped = urls.map(\.standardizedFileURL.path)
        var seen = Set(paths.compactMap(\.self))
        for (url, path) in zip(urls, dropped) where seen.insert(path).inserted {
            let item = TrayItem(url: url, volumes: &volumes)
            let same = item.identity.flatMap { files[$0.inode] }?.first { isSameFile(rows[$0], item) }
            if let same, let identity = item.identity {
                // Dropped under two paths at once: one row.
                guard same < items.count else { continue }
                rows[same].update(to: TrayLocator.Found(url: url, identity: identity, size: item.size, isFolder: item.isFolder))
                paths[same] = path
                relinked.append(same)
            } else {
                if let identity = item.identity { files[identity.inode, default: []].append(rows.count) }
                rows.append(item)
                paths.append(path)
            }
        }
        let names = Set(dropped)
        return Addition(rows: rows, added: Array(rows[items.count...]), relinked: relinked.map { rows[$0] },
                        named: zip(rows, paths).filter { $1.map(names.contains) ?? false }.map(\.0))
    }

    /// Whether two rows hold one file: the same file under two paths, since a rename or a move. Two
    /// hard links to it are two files to people (and in an archive), so they get a row each.
    static func isSameFile(_ one: TrayItem, _ other: TrayItem) -> Bool {
        guard let first = one.identity, let second = other.identity, first.isSame(as: second) else { return false }
        guard let here = one.url, let there = other.url else { return true }
        return !(TrayLocator.isHardLink(here, to: first) && TrayLocator.isHardLink(there, to: second)
                 && PathParts.diskKey(TrayLocator.canonical(here.path)) != PathParts.diskKey(TrayLocator.canonical(there.path)))
    }

    /// Click selection, Finder style: plain replaces, ⌘ toggles, ⇧ extends from the anchor.
    static func select(_ id: UUID, in order: [UUID], current: Set<UUID>, anchor: UUID?,
                       command: Bool, shift: Bool) -> (selection: Set<UUID>, anchor: UUID?) {
        if shift, let anchor, let from = order.firstIndex(of: anchor), let to = order.firstIndex(of: id) {
            let range = Set(order[min(from, to)...max(from, to)])
            return (command ? current.union(range) : range, anchor)
        }
        if command {
            var next = current
            if next.contains(id) { next.remove(id) } else { next.insert(id) }
            return (next, id)
        }
        return ([id], id)
    }

    /// "New Folder", "New Folder 2", … — the first name not already in `folder`.
    static func freeName(_ base: String, in folder: URL, fileManager: FileManager = .default) -> String {
        var name = base, number = 1
        while fileManager.fileExists(atPath: folder.appending(path: name).path) {
            number += 1
            name = "\(base) \(number)"
        }
        return name
    }

    /// The folder's children, folders first, then by name — what browsing into a folder shows.
    static func children(of folder: URL, fileManager: FileManager = .default) -> [TrayItem] {
        let urls = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                         options: [.skipsHiddenFiles])) ?? []
        // Shown only while browsed, and listed afresh each time: their paths are enough.
        return urls.map { TrayItem(url: $0, isTemporaryGroup: false, tracksIdentity: false) }.sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
