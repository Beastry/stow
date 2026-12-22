import Foundation

/// A preset's folder, open for writing for as long as this object lives (#448). Each job that writes
/// there holds one, a queued or failed one too, so its Try Again still can.
///
/// It opens the folder people chose or nothing at all. macOS follows a folder that was renamed or
/// moved, and the Pack window shows where it is now. One that's gone, on a disk that isn't connected,
/// in the Trash or no longer allowed isn't replaced by another: the caller asks where to save.
final class PackDestinationAccess {
    enum Unavailable: Error, Equatable { case missing, denied }

    let folder: URL
    /// The folder as it should be saved from now on, when macOS wants a new bookmark or it has moved.
    let renewed: PackPreset.Destination?
    private let stop: @MainActor (URL) -> Void

    init(_ destination: PackPreset.Destination, bookmarks: FolderAccess.Bookmarks = .withoutMounting) throws(Unavailable) {
        guard let (url, stale) = try? bookmarks.resolve(destination.bookmark), !Self.isInTrash(url) else { throw .missing }
        guard bookmarks.start(url) else { throw .denied }
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
        guard exists, FolderAccess.canWrite(url) else {
            bookmarks.stop(url)
            throw exists ? .denied : .missing
        }
        folder = url
        stop = bookmarks.stop
        let hasMoved = url.standardizedFileURL.path != destination.url.standardizedFileURL.path
        renewed = stale || hasMoved ? try? PackPreset.Destination(remembering: url, bookmarks: bookmarks) : nil
    }

    isolated deinit { stop(folder) }

    /// A bookmark follows a folder into the Trash too, where an archive would be lost with it.
    private static func isInTrash(_ url: URL) -> Bool {
        url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }
}

extension PackPreset.Destination {
    /// `folder` must come from an Open panel, which is what lets Stow keep a bookmark to it.
    init(remembering folder: URL, bookmarks: FolderAccess.Bookmarks = .withoutMounting) throws {
        self.init(path: folder.standardizedFileURL.path, bookmark: try bookmarks.create(folder))
    }
}

extension FolderAccess.Bookmarks {
    /// As `live`, but a folder on a server that isn't connected counts as missing instead of holding
    /// up the Pack window while macOS looks for the server.
    static let withoutMounting: Self = {
        var bookmarks = Self.live
        bookmarks.resolve = { data in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              bookmarkDataIsStale: &stale)
            return (url, stale)
        }
        return bookmarks
    }()
}
