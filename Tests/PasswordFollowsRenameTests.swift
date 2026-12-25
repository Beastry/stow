import AppKit
import Testing
@testable import Stow

extension VaultTests {
    /// A saved password belongs to a file at a path. Renaming or moving the archive takes it along.
    @Suite("Saved passwords of archives that move", .serialized)
    @MainActor
    struct PasswordFollowsRenameTests {
        private let saved = SavedPasswords.shared

        /// Runs `body` with an archive that's open in Stow and has a saved password, and its folder.
        private func with(name: String? = nil, _ body: (EditSession, URL, URL) async throws -> Void) async throws {
            let folder = try VaultableFolder()
            let settings = TestSettings([SettingsKeys.rememberPasswords: true, SettingsKeys.automaticallyUnlockArchives: true])
            let previous = ArchivePasswordVault.store
            ArchivePasswordVault.store = MemoryArchivePasswordStore()
            saved.load()
            defer {
                ArchivePasswordVault.store = previous
                saved.load()
                settings.close()
                folder.cleanUp()
            }
            let archive = folder.url.appending(path: "Handoff.zip")
            try ZipFixture(entries: [.file("a.txt", "a")]).write(to: archive)
            ArchivePasswordVault.remember("one", for: archive)
            if let name { try ArchivePasswordVault.update(try #require(saved.entries.first), name: name) }
            let session = EditSession(base: try await ArchiveEngine.shared.list(archive), url: archive)
            try await body(session, archive, folder.url)
        }

        private func eventually(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }

        /// The one entry, now `archive`'s, with its name. Packing presets find it by its `id`.
        private func expectOne(_ id: String, for archive: URL, name: String?) {
            #expect(ArchivePasswordVault.recalled(for: archive) == "one")
            #expect(saved.entries.map(\.id) == [id])
            #expect(saved.entries.first?.name == name)
            #expect(saved.entries.first?.archiveName == archive.lastPathComponent)
            #expect(saved.entries.first?.displayName == name ?? archive.lastPathComponent)
        }

        @Test(arguments: [nil, "Northwind"])
        func renamingInStowTakesThePasswordAlong(name: String?) async throws {
            try await with(name: name) { session, archive, folder in
                let id = try #require(saved.entries.first).id
                for next in ["Renamed.zip", "Handoff.zip", "Again.zip"] {
                    #expect(await session.renameArchive(to: next))
                    expectOne(id, for: folder.appending(path: next), name: name)
                }
                #expect(session.message == nil && !FileManager.default.fileExists(atPath: archive.path))
            }
        }

        /// The entry could be given to whatever archive is at its path when its password is changed in Settings.
        @Test func anotherArchiveAtTheOldPathGetsNothing() async throws {
            try await with { session, archive, folder in
                #expect(await session.renameArchive(to: "Renamed.zip"))
                try ZipFixture(entries: [.file("b.txt", "another archive")]).write(to: archive)
                try ArchivePasswordVault.update(try #require(saved.entries.first), name: nil, password: "two")
                #expect(ArchivePasswordVault.recalled(for: archive) == nil)
                #expect(ArchivePasswordVault.recalled(for: folder.appending(path: "Renamed.zip")) == "two")
            }
        }

        /// A window that still knows a removed password must not save it again, whatever the archive is called.
        @Test func aRemovedPasswordStaysRemovedAfterRenaming() async throws {
            try await with { session, _, folder in
                ArchivePasswordVault.remove(saved.entries)
                #expect(await session.renameArchive(to: "Renamed.zip"))
                let renamed = folder.appending(path: "Renamed.zip")
                ArchivePasswordVault.remember("one", for: renamed, isTyped: false)
                #expect(saved.entries.isEmpty)
                ArchivePasswordVault.remember("one", for: renamed)
                #expect(ArchivePasswordVault.recalled(for: renamed) == "one", "typing it saves it again")
            }
        }

        // MARK: In Finder, while it's open in Stow

        @Test(arguments: [nil, "Northwind"])
        func movingInFinderTakesThePasswordAlong(name: String?) async throws {
            try await with(name: name) { session, archive, folder in
                let id = try #require(saved.entries.first).id
                let inside = folder.appending(path: "Projects", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)
                var place = archive
                // Moved, renamed, given other capitals, and back.
                for next in [inside.appending(path: "Handoff.zip"), inside.appending(path: "Sent.zip"),
                             inside.appending(path: "SENT.zip"), archive] {
                    try FileManager.default.moveItem(at: place, to: next)
                    place = next
                    #expect(try await eventually { ArchivePasswordVault.recalled(for: next) == "one" }, "\(next.lastPathComponent)")
                    expectOne(id, for: next, name: name)
                }
                withExtendedLifetime(session) {}
            }
        }

        /// From the Trash it's put back where it was, so that's where its password stays.
        @Test func theTrashIsNotAPlaceToFollowTo() async throws {
            try await with { session, archive, folder in
                let trash = folder.appending(path: ".Trash", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
                let trashed = trash.appending(path: "Handoff.zip")
                try FileManager.default.moveItem(at: archive, to: trashed)
                #expect(try await eventually { session.isGone })
                #expect(ArchivePasswordVault.recalled(for: trashed) == nil)
                try FileManager.default.moveItem(at: trashed, to: archive)
                #expect(ArchivePasswordVault.recalled(for: archive) == "one")
            }
        }

        /// The file hears nothing of that, so Stow looks when it comes to the front.
        @Test func aMovedFolderTakesThePasswordAlong() async throws {
            try await with { session, archive, folder in
                let id = try #require(saved.entries.first).id
                let inside = folder.appending(path: "Projects", directoryHint: .isDirectory), moved = folder.appending(path: "Done")
                try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)
                let first = inside.appending(path: "Handoff.zip")
                try FileManager.default.moveItem(at: archive, to: first)
                #expect(try await eventually { ArchivePasswordVault.recalled(for: first) == "one" })
                try FileManager.default.moveItem(at: inside, to: moved)
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                let place = moved.appending(path: "Handoff.zip")
                #expect(try await eventually { ArchivePasswordVault.recalled(for: place) == "one" })
                expectOne(id, for: place, name: nil)
                withExtendedLifetime(session) {}
            }
        }

        /// Another app saves by moving the old file aside. The new one, there at once or a moment later, is
        /// the archive people know.
        @Test(arguments: [0, 80])
        func aFileMovedAsideForANewOneIsNotFollowed(milliseconds: Int) async throws {
            try await with { session, archive, folder in
                let aside = folder.appending(path: "Handoff (old).zip")
                let path = saved.entries.first?.identity.path
                try FileManager.default.moveItem(at: archive, to: aside)
                try await Task.sleep(for: .milliseconds(milliseconds))
                try ZipFixture(entries: [.file("a.txt", "a newer version")]).write(to: archive)
                #expect(try await eventually { session.changedOnDisk })
                #expect(saved.entries.map(\.identity.path) == [path])
                #expect(ArchivePasswordVault.recalled(for: aside) == nil)
            }
        }
    }
}
