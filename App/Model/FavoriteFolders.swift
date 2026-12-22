import Foundation

/// A folder people extract into often (#451), to pick straight from Finder's menu.
nonisolated struct FavoriteFolder: Codable, Hashable, Identifiable, Sendable {
    /// Stays the same when the folder is moved or chosen again.
    var id = UUID().uuidString
    /// Its path to show and the bookmark that gives access, as for a preset's folder.
    var place: PackPreset.Destination
}

/// People's favorite folders, in the order they were added. Its own `UserDefaults` value, and like
/// `PackPresets` it never leaves Stow: Finder's extension gets an identifier and a name for each.
nonisolated struct FavoriteFolders: Equatable, Sendable {
    enum Problem: Error, Equatable, Sendable {
        case tooMany
        /// What's saved can't be read, so nothing is written over it.
        case unreadable
    }

    static let maximumFolders = 20

    private(set) var folders: [FavoriteFolder] = []
    /// What's saved, when it's damaged or from a newer Stow. Kept as it is until someone starts a new list.
    private var unreadable: String?

    var isReadable: Bool { unreadable == nil }

    subscript(id: FavoriteFolder.ID) -> FavoriteFolder? { folders.first { $0.id == id } }

    /// Adds the folder at `place`. One that's already there keeps its identity and gets the new
    /// bookmark, which is how people repair one Stow may no longer write in.
    @discardableResult
    mutating func add(_ place: PackPreset.Destination) throws(Problem) -> FavoriteFolder {
        guard isReadable else { throw .unreadable }
        if let index = folders.firstIndex(where: { $0.place.path == place.path }) {
            folders[index].place = place
            return folders[index]
        }
        guard folders.count < Self.maximumFolders else { throw .tooMany }
        folders.append(FavoriteFolder(place: place))
        return folders[folders.count - 1]
    }

    mutating func remove(_ id: FavoriteFolder.ID) {
        folders.removeAll { $0.id == id }
    }

    /// The same folder with a bookmark that works again, or where it is now.
    mutating func renew(_ id: FavoriteFolder.ID, _ place: PackPreset.Destination) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].place = place
    }

    /// For Finder's menu. Two folders with the same name are told apart by the folder they're in.
    var summaries: [FinderMenuChoice] {
        let names = folders.map(\.place.name)
        return zip(folders, names).map { folder, name in
            let isAmbiguous = names.count { $0 == name } > 1
            let parent = folder.place.url.deletingLastPathComponent()
            return FinderMenuChoice(id: folder.id, name: isAmbiguous
                ? FileManager.default.displayName(atPath: parent.path) + "/" + name : name)
        }
    }
}

// MARK: - Saving

nonisolated extension FavoriteFolders {
    /// `UserDefaults` key; the value is `encoded`. Absent or empty means no folders.
    static let key = "FavoriteFolders"
    /// Raised when a folder can say something an older Stow would misread.
    static let version = 1

    private struct Envelope: Codable {
        var version: Int
        var folders: [FavoriteFolder]
    }

    /// `{"folders":[{"id":…,"place":{"bookmark":…,"path":…}}],"version":1}`, or nothing without folders.
    var encoded: String {
        if let unreadable { return unreadable }
        guard !folders.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(Envelope(version: Self.version, folders: folders)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// All of the saved folders or, when any of it can't be trusted, none (`isReadable`).
    init(encoded: String) {
        guard !encoded.isEmpty else { return }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(encoded.utf8)),
              envelope.version == Self.version, envelope.folders.count <= Self.maximumFolders,
              Set(envelope.folders.map(\.id)).count == envelope.folders.count,
              envelope.folders.allSatisfy({ !$0.id.isEmpty && $0.place.path.hasPrefix("/") }) else {
            unreadable = encoded
            return
        }
        folders = envelope.folders
    }

    static func load(from store: UserDefaults = .standard) -> FavoriteFolders {
        FavoriteFolders(encoded: store.string(forKey: key) ?? "")
    }

    /// Changes the list as it's saved now.
    @discardableResult
    static func edit<Result>(in store: UserDefaults = .standard,
                             _ change: (inout FavoriteFolders) throws(Problem) -> Result) throws(Problem) -> Result {
        var folders = load(from: store)
        let result = try change(&folders)
        guard folders.isReadable else { throw .unreadable }
        store.set(folders.encoded, forKey: key)
        return result
    }
}

// MARK: - Extracting

extension FavoriteFolders {
    enum Unavailable: Error, Equatable {
        /// Taken off the list since Finder showed its menu.
        case removed
        /// Gone, in the Trash, on a disk that isn't connected, or no longer allowed.
        case missing(name: String)
    }

    /// The folder Finder's menu asked for, writable for as long as the result lives. macOS follows one
    /// that was moved or renamed, and the list is brought up to date. No other folder takes its place.
    static func open(_ id: FavoriteFolder.ID?, in store: UserDefaults = .standard,
                     bookmarks: FolderAccess.Bookmarks = .withoutMounting) throws(Unavailable) -> PackDestinationAccess {
        guard let id, let folder = load(from: store)[id] else { throw .removed }
        guard let access = try? PackDestinationAccess(folder.place, bookmarks: bookmarks) else { throw .missing(name: folder.place.name) }
        if let renewed = access.renewed { _ = try? edit(in: store) { $0.renew(id, renewed) } }
        return access
    }
}
