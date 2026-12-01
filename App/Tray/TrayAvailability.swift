import Darwin
import Foundation

/// Which file a Tray row holds, taken when it was added (#393): its volume and its number on that
/// volume. Rows follow their file by this rather than by path, so a rename or a move keeps a row
/// on the same file, and a different file saved later under the old name isn't taken for it.
nonisolated struct TrayFileIdentity: Hashable, Sendable {
    /// The file's number on its volume. APFS and HFS+ keep it across ejecting and reconnecting.
    var inode: UInt64
    /// The volume's UUID, which also survives reconnecting; nil on volumes that have none.
    var volumeUUID: String?
    /// The volume as it was mounted then: where, and the file system's id for that mount.
    var mountPoint: String
    var fileSystem: [Int32]
    /// What Finder calls the volume, to say which disk to connect.
    var volumeName: String

    init(inode: UInt64, volumeUUID: String?, mountPoint: String, fileSystem: [Int32], volumeName: String) {
        self.inode = inode
        self.volumeUUID = volumeUUID
        self.mountPoint = mountPoint
        self.fileSystem = fileSystem
        self.volumeName = volumeName
    }

    /// Nil when the item can't be read at all. A link is taken as itself, the way it was dropped,
    /// so its volume is its folder's; anything else is asked directly (a dropped disk is its own volume).
    init?(of url: URL) {
        var info = stat()
        var volume = statfs()
        guard lstat(url.path, &info) == 0 else { return nil }
        let isLink = info.st_mode & S_IFMT == S_IFLNK
        guard statfs(isLink ? url.deletingLastPathComponent().path : url.path, &volume) == 0 else { return nil }
        inode = UInt64(info.st_ino)
        fileSystem = [volume.f_fsid.val.0, volume.f_fsid.val.1]
        mountPoint = TrayLocator.mountPoint(of: volume)
        // A fresh URL each time: resource values are cached per URL object.
        let values = try? URL(filePath: mountPoint, directoryHint: .isDirectory)
            .resourceValues(forKeys: [.volumeUUIDStringKey, .volumeLocalizedNameKey])
        volumeUUID = values?.volumeUUIDString
        volumeName = values?.volumeLocalizedName ?? FileManager.default.displayName(atPath: mountPoint)
    }

    func isSame(as other: TrayFileIdentity) -> Bool {
        guard inode == other.inode else { return false }
        if let volumeUUID, let otherUUID = other.volumeUUID { return volumeUUID == otherUUID }
        return fileSystem == other.fileSystem
    }
}

/// Whether a Tray row's file can be used right now, and if not, why — in the words the row shows.
nonisolated enum TrayAvailability: Hashable, Sendable {
    case available
    /// Deleted, or moved somewhere Stow can't follow.
    case missing
    case inTrash
    /// On a volume that isn't connected (its name).
    case offline(String)
    /// It's there, but Stow may no longer read it: moved where it wasn't given access, or its
    /// permissions changed.
    case noAccess

    var isAvailable: Bool { self == .available }

    /// Under the row's name, in place of its size.
    var brief: String? {
        switch self {
        case .available: nil
        case .missing: String(localized: "Can’t be found")
        case .inTrash: String(localized: "In the Trash")
        case .offline(let volume): String(localized: "“\(volume)” isn’t connected")
        case .noAccess: String(localized: "Stow can’t read it")
        }
    }
}

/// Finds where a Tray row's file is now (#393). Pure file-system work, so it runs off the main
/// actor and in tests.
///
/// Measured in a sandboxed probe given a drop's own file grant (2026-11-30, macOS 27.2): the grant
/// follows the path, not the file. After a rename, whatever now sits at the old path is readable
/// and the renamed original isn't, though `fsgetpath` still finds it and `lstat` still describes it.
/// A security-scoped bookmark made at drop time regains the original after a plain rename, but once
/// another file takes the old name it resolves to that file instead. So the file's number decides
/// which file the row is, and the bookmark is only asked for access, and only taken when it lands
/// on that same file.
nonisolated enum TrayLocator {
    struct Request: Sendable {
        var id: UUID
        var url: URL
        var identity: TrayFileIdentity?
        var bookmark: Data?
    }

    struct Found: Equatable, Sendable {
        var url: URL
        var identity: TrayFileIdentity?
        var size: Int64
        var isFolder: Bool
        /// A security scope this check started, to be stopped when the row goes.
        var scope: URL?
    }

    enum Outcome: Equatable, Sendable {
        case available(Found)
        /// `at` is where it is now when that's known (moved, but not readable there).
        case unavailable(TrayAvailability, at: URL?)
    }

    struct Result: Sendable {
        var request: Request
        var outcome: Outcome
    }

    /// Where a file with this number is on that volume, if anywhere.
    enum Lookup: Equatable {
        case found(String)
        case gone
        /// The volume can't be asked (some network and FAT volumes): the path is all there is.
        case unknown
    }

    @concurrent
    static func locateAll(_ requests: [Request]) async -> [Result] {
        requests.map { Result(request: $0, outcome: locate($0.url, identity: $0.identity, bookmark: $0.bookmark)) }
    }

    static func locate(_ url: URL, identity: TrayFileIdentity?, bookmark: Data? = nil,
                       lookup: (TrayFileIdentity) -> Lookup? = Self.lookUp) -> Outcome {
        // Rows from before identities, and browsed folders' children, go by path alone.
        guard let identity else {
            guard exists(url.path) else { return .unavailable(.missing, at: nil) }
            return readable(url, keeping: nil)
        }
        guard let result = lookup(identity) else {
            return .unavailable(.offline(identity.volumeName), at: nil)
        }
        switch result {
        case .found(let path):
            // Still where it was, spelled as the row has it ("/tmp" rather than "/private/tmp").
            let current = canonical(path) == canonical(url.path) ? url
                : URL(filePath: path, directoryHint: url.hasDirectoryPath ? .isDirectory : .notDirectory)
            if isInTrash(current) { return .unavailable(.inTrash, at: current) }
            if isReadable(path) { return found(current, identity: identity) }
            // Moved where the drop's grant doesn't reach: the bookmark may still carry one.
            if let bookmark, let scope = scopedAccess(bookmark, to: identity) {
                return found(current, identity: identity, scope: scope)
            }
            return .unavailable(.noAccess, at: current)
        case .gone:
            // The file itself is gone. Something under its name is a newer copy saved in place
            // (apps save by writing a new file and swapping it in), or another file people put
            // there; Finder's aliases and macOS's bookmarks take it too.
            guard exists(url.path), !isInTrash(url) else { return .unavailable(.missing, at: nil) }
            return readable(url, keeping: nil)
        case .unknown:
            guard exists(url.path) else { return .unavailable(.missing, at: nil) }
            return readable(url, keeping: identity)
        }
    }

    /// The live answer: the volume, found by its UUID wherever it's mounted now, then the file by
    /// its number. Nil when the volume isn't connected.
    static func lookUp(_ identity: TrayFileIdentity) -> Lookup? {
        guard var fileSystem = mounted(identity) else {
            // A volume with no UUID mounted again where it was (a network share, some FAT disks):
            // its new mount can't be proven the same, so the path decides rather than "not connected".
            var volume = statfs()
            if identity.volumeUUID == nil, statfs(identity.mountPoint, &volume) == 0,
               mountPoint(of: volume) == identity.mountPoint, identity.mountPoint != "/" {
                return .unknown
            }
            return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = fsgetpath(&buffer, buffer.count, &fileSystem, identity.inode)
        if length > 0 { return .found(String(cString: buffer)) }
        switch errno {
        case ENOENT, ESTALE: return .gone
        default: return .unknown
        }
    }

    /// The file system id of the identity's volume as mounted now, wherever that is.
    static func mounted(_ identity: TrayFileIdentity) -> fsid_t? {
        // Still where it was.
        var volume = statfs()
        if statfs(identity.mountPoint, &volume) == 0, mountPoint(of: volume) == identity.mountPoint {
            if let uuid = identity.volumeUUID {
                if volumeUUID(at: identity.mountPoint) == uuid { return volume.f_fsid }
            } else if [volume.f_fsid.val.0, volume.f_fsid.val.1] == identity.fileSystem {
                return volume.f_fsid
            }
        }
        // Reconnected, perhaps under another name ("Backup 1"): only a UUID can say it's the same.
        guard let uuid = identity.volumeUUID else { return nil }
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        for url in volumes where volumeUUID(at: url.path) == uuid {
            if statfs(url.path, &volume) == 0 { return volume.f_fsid }
        }
        return nil
    }

    static func mountPoint(of volume: statfs) -> String {
        withUnsafeBytes(of: volume.f_mntonname) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
    }

    private static func volumeUUID(at path: String) -> String? {
        try? URL(filePath: path, directoryHint: .isDirectory).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    /// The Trash on any volume: `~/.Trash`, or `.Trashes` at a volume's root.
    static func isInTrash(_ url: URL) -> Bool {
        url.pathComponents.contains(".Trash") || url.pathComponents.contains(".Trashes")
    }

    /// The path with its folders' links resolved, but not the item's own: a dropped link is itself.
    static func canonical(_ path: String) -> String {
        let url = URL(filePath: path)
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { return url.standardizedFileURL.path }
        defer { free(parent) }
        return (String(cString: parent) as NSString).appendingPathComponent(url.lastPathComponent)
    }

    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// The sandbox answers `access` too, so this is what Stow itself may read.
    private static func isReadable(_ path: String) -> Bool { access(path, R_OK) == 0 }

    /// The item at `url` when Stow can read it. `identity` is kept when it still matches; otherwise
    /// the item there now is described afresh.
    private static func readable(_ url: URL, keeping identity: TrayFileIdentity?) -> Outcome {
        guard isReadable(url.path) else { return .unavailable(.noAccess, at: url) }
        let current = TrayFileIdentity(of: url)
        let kept = identity.flatMap { old in current.map(old.isSame) == true ? old : nil }
        return found(url, identity: kept ?? current)
    }

    private static func found(_ url: URL, identity: TrayFileIdentity?, scope: URL? = nil) -> Outcome {
        let values = try? URL(filePath: url.path).resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey])
        let folder = values?.isDirectory == true && values?.isPackage != true
        return .available(Found(url: url, identity: identity, size: Int64(values?.fileSize ?? 0), isFolder: folder, scope: scope))
    }

    /// Resolves the row's bookmark and starts its scope, but only when it lands on the row's own
    /// file: after a rename, a different file under the old name wins the bookmark's resolution.
    private static func scopedAccess(_ bookmark: Data, to identity: TrayFileIdentity) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 bookmarkDataIsStale: &stale) else { return nil }
        guard url.startAccessingSecurityScopedResource() else { return nil }
        if TrayFileIdentity(of: url)?.isSame(as: identity) == true, isReadable(url.path) { return url }
        url.stopAccessingSecurityScopedResource()
        return nil
    }

    /// Bookmarks that carry access to each file, made while the drop's grant is still good.
    @concurrent
    static func bookmarks(for files: [(id: UUID, url: URL)]) async -> [UUID: Data] {
        var made: [UUID: Data] = [:]
        for file in files {
            if let data = try? file.url.bookmarkData(options: .withSecurityScope) { made[file.id] = data }
        }
        return made
    }
}

/// What the Tray says when an action needs rows whose files it can't use (#393), in the footer
/// in place of the summary.
nonisolated struct TrayUnavailableNotice: Equatable, Sendable {
    /// Actions that make something, and so ask before going on without some of their rows.
    /// Showing and handing over files (Quick Look, Share, Show in Finder, dragging) leave
    /// unusable rows out quietly and only ask when none is left.
    enum Action: Equatable, Sendable { case pack, extract, collect, openInMainWindow }

    /// Every row the action was about, so the footer counts which are usable now.
    var targets: [UUID]
    /// Nil when there's nothing else to act on.
    var action: Action?

    /// "“Report.pdf” isn’t available", or "3 items aren’t available".
    static func title(for rows: [TrayItem]) -> String {
        if rows.count == 1, let row = rows.first { return String(localized: "“\(row.name)” isn’t available") }
        return String(localized: "\(rows.count) items aren’t available")
    }

    /// Why, in one sentence: one reason when they share it.
    static func detail(for rows: [TrayItem]) -> String {
        let one = rows.count == 1
        let states = Set(rows.map(\.availability))
        let offline = rows.compactMap { row -> String? in
            if case .offline(let volume) = row.availability { volume } else { nil }
        }
        if !offline.isEmpty, offline.count == rows.count {
            guard Set(offline).count == 1, let volume = offline.first else {
                return String(localized: "The disks they’re on aren’t connected.")
            }
            return one ? String(localized: "It’s on “\(volume)”, which isn’t connected.")
                       : String(localized: "They’re on “\(volume)”, which isn’t connected.")
        }
        guard states.count == 1, let state = states.first else {
            return String(localized: "Some were deleted or moved, and some can’t be reached right now.")
        }
        switch state {
        case .available, .offline:
            return ""
        case .missing:
            return one ? String(localized: "It was deleted, or moved somewhere Stow can’t follow.")
                       : String(localized: "They were deleted, or moved somewhere Stow can’t follow.")
        case .inTrash:
            return one ? String(localized: "It’s in the Trash.") : String(localized: "They’re in the Trash.")
        case .noAccess:
            return one ? String(localized: "Stow can’t read it any more. It may have moved, or its permissions changed.")
                       : String(localized: "Stow can’t read them any more. They may have moved, or their permissions changed.")
        }
    }

    /// The button that goes on with the rest. Short, so it sits beside Remove from Tray in the
    /// Tray's narrow footer; the title above has already said what's left out.
    static func continueTitle(_ action: Action) -> String {
        switch action {
        case .pack: String(localized: "Pack the Rest…")
        case .extract: String(localized: "Extract the Rest")
        case .collect: String(localized: "Collect the Rest…")
        case .openInMainWindow: String(localized: "Continue with the Rest")
        }
    }
}
