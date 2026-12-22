import Foundation
import Testing
@testable import Stow

@Suite("Favorite folders")
struct FavoriteFolderTests {
    private func withStore(_ body: (UserDefaults) throws -> Void) throws {
        let name = "FavoriteFolderTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        try body(store)
    }

    private func place(_ path: String, _ bookmark: String = "one") -> PackPreset.Destination {
        .init(path: path, bookmark: Data(bookmark.utf8))
    }

    @Test func foldersKeepTheirOrderAndIdentity() throws {
        try withStore { store in
            #expect(FavoriteFolders.load(from: store).folders.isEmpty)
            let projects = try FavoriteFolders.edit(in: store) { folders throws(FavoriteFolders.Problem) in try folders.add(place("/tmp/Projects")) }
            let photos = try FavoriteFolders.edit(in: store) { folders throws(FavoriteFolders.Problem) in try folders.add(place("/tmp/Photos")) }
            #expect(FavoriteFolders.load(from: store).folders == [projects, photos])
            // Chosen again: the same folder with the new bookmark.
            let again = try FavoriteFolders.edit(in: store) { folders throws(FavoriteFolders.Problem) in try folders.add(place("/tmp/Projects", "two")) }
            #expect(again.id == projects.id && again.place.bookmark == Data("two".utf8))
            #expect(FavoriteFolders.load(from: store).folders == [again, photos])
            try FavoriteFolders.edit(in: store) { $0.remove(projects.id) }
            #expect(FavoriteFolders.load(from: store).folders == [photos])
            try FavoriteFolders.edit(in: store) { $0.remove(photos.id) }
            #expect(store.string(forKey: FavoriteFolders.key) == "")
        }
    }

    @Test func thereIsRoomForTwenty() throws {
        var folders = FavoriteFolders()
        for number in 1...FavoriteFolders.maximumFolders { try folders.add(place("/tmp/\(number)")) }
        #expect(throws: FavoriteFolders.Problem.tooMany) { try folders.add(place("/tmp/more")) }
        // One that's there can still be repaired.
        #expect(try folders.add(place("/tmp/1", "two")).place.bookmark == Data("two".utf8))
        #expect(folders.folders.count == FavoriteFolders.maximumFolders)
    }

    /// Two folders called the same are told apart; the others keep their short names.
    @Test func sameNamesSayWhereTheyAre() throws {
        var folders = FavoriteFolders()
        for path in ["/tmp/Work/Projects", "/tmp/Home/Projects", "/tmp/Photos"] { try folders.add(place(path)) }
        #expect(folders.summaries.map(\.name) == ["Work/Projects", "Home/Projects", "Photos"])
        #expect(folders.summaries.map(\.id) == folders.folders.map(\.id))
    }

    /// Damaged or from a newer Stow: nothing is offered, and nothing is written over it.
    @Test(arguments: [
        "not JSON", #"{"folders":[],"version":2}"#,
        #"{"folders":[{"id":"","place":{"bookmark":"","path":"/tmp"}}],"version":1}"#,
        #"{"folders":[{"id":"A","place":{"bookmark":"","path":"tmp"}}],"version":1}"#,
        #"{"folders":[{"id":"A","place":{"bookmark":"","path":"/a"}},{"id":"A","place":{"bookmark":"","path":"/b"}}],"version":1}"#
    ])
    func whatCantBeReadIsKept(_ saved: String) throws {
        try withStore { store in
            store.set(saved, forKey: FavoriteFolders.key)
            #expect(!FavoriteFolders.load(from: store).isReadable)
            #expect(FavoriteFolders.load(from: store).summaries.isEmpty)
            #expect(throws: FavoriteFolders.Problem.unreadable) {
                try FavoriteFolders.edit(in: store) { folders throws(FavoriteFolders.Problem) in try folders.add(place("/tmp/Projects")) }
            }
            #expect(throws: FavoriteFolders.Problem.unreadable) { try FavoriteFolders.edit(in: store) { $0.remove("A") } }
            #expect(store.string(forKey: FavoriteFolders.key) == saved)
        }
    }
}

@MainActor
@Suite("Opening a favorite folder")
struct FavoriteFolderAccessTests {
    private func withStore(_ body: (UserDefaults, TemporaryFolder, FakeBookmarks) throws -> Void) throws {
        let name = "FavoriteFolderAccessTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        try body(store, TemporaryFolder(), FakeBookmarks())
    }

    private func add(_ place: PackPreset.Destination, to store: UserDefaults) throws -> FavoriteFolder {
        try FavoriteFolders.edit(in: store) { folders throws(FavoriteFolders.Problem) in try folders.add(place) }
    }

    @Test func itStaysOpenUntilTheExtractionIsDone() throws {
        try withStore { store, temp, fake in
            let folder = try add(fake.folder("Projects", in: temp), to: store)
            var access: PackDestinationAccess? = try FavoriteFolders.open(folder.id, in: store, bookmarks: fake.bookmarks)
            #expect(access?.folder.lastPathComponent == "Projects" && !fake.isBalanced)
            access = nil
            #expect(fake.isBalanced && fake.starts == 1)
        }
    }

    @Test func aMovedFolderIsFollowedAndRemembered() throws {
        try withStore { store, temp, fake in
            let old = try fake.folder("Projects", in: temp), new = try fake.folder("Archive", in: temp)
            let folder = try add(old, to: store)
            fake.moved[old.path] = new.path
            #expect(try FavoriteFolders.open(folder.id, in: store, bookmarks: fake.bookmarks).folder.lastPathComponent == "Archive")
            #expect(FavoriteFolders.load(from: store).folders == [FavoriteFolder(id: folder.id, place: new)])
        }
    }

    /// Never another folder instead: the caller has to ask.
    @Test func oneThatCantBeUsedIsNotReplaced() throws {
        try withStore { store, temp, fake in
            let folder = try add(fake.folder("Projects", in: temp), to: store)
            #expect(throws: FavoriteFolders.Unavailable.removed) { try FavoriteFolders.open("other", in: store, bookmarks: fake.bookmarks) }
            #expect(throws: FavoriteFolders.Unavailable.removed) { try FavoriteFolders.open(nil, in: store, bookmarks: fake.bookmarks) }
            fake.allows = false
            #expect(throws: FavoriteFolders.Unavailable.missing(name: "Projects")) {
                try FavoriteFolders.open(folder.id, in: store, bookmarks: fake.bookmarks)
            }
            fake.allows = true
            try FileManager.default.removeItem(at: folder.place.url)
            #expect(throws: FavoriteFolders.Unavailable.missing(name: "Projects")) {
                try FavoriteFolders.open(folder.id, in: store, bookmarks: fake.bookmarks)
            }
            #expect(FavoriteFolders.load(from: store).folders == [folder], "It stays in the list, to be there when its disk is back")
            #expect(fake.isBalanced)
        }
    }
}
