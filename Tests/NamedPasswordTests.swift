import AppKit
import SwiftUI
import Testing
@testable import Stow

extension VaultTests {
    /// Names, search and new passwords for saved ones, and presets that use one (#324).
    @Suite("Names and new passwords", .serialized)
    @MainActor
    struct NamedPasswordTests {
        private let saved = SavedPasswords.shared
        private var names: [String] { saved.entries.map(\.displayName) }
        private var passwords: [String] { saved.entries.compactMap(ArchivePasswordVault.passwordForPacking).sorted() }

        /// Runs `body` over `store`, saving and unlocking on, with an archive that isn't in the temporary folder.
        private func with(_ store: any ArchivePasswordStoring = MemoryArchivePasswordStore(), unlocks: Bool = true,
                          _ body: (URL) async throws -> Void) async throws {
            let folder = try VaultableFolder()
            let keys = [SettingsKeys.rememberPasswords, SettingsKeys.automaticallyUnlockArchives, SettingsKeys.showPassword]
            let prior = keys.map { UserDefaults.standard.object(forKey: $0) }
            let previous = ArchivePasswordVault.store
            ArchivePasswordVault.store = store
            for (key, value) in zip(keys, [true, unlocks, false]) { UserDefaults.standard.set(value, forKey: key) }
            saved.load()
            defer {
                ArchivePasswordVault.store = previous
                saved.load()
                for (key, value) in zip(keys, prior) {
                    if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
                }
                folder.cleanUp()
            }
            let archive = folder.url.appending(path: "Handoff.7z")
            try Data("as sent".utf8).write(to: archive)
            try await body(archive)
        }

        /// The archive is another file from now on, as after saving edits.
        private func change(_ archive: URL) throws {
            let size = try Data(contentsOf: archive).count
            try Data(repeating: 7, count: size + 1).write(to: archive)
        }

        // MARK: Names

        @Test func aNameReplacesTheArchivesUntilItIsClearedAgain() async throws {
            try await with { archive in
                ArchivePasswordVault.remember("one", for: archive)
                let entry = try #require(saved.entries.first)
                #expect(entry.displayName == "Handoff.7z" && entry.name == nil)
                try ArchivePasswordVault.update(entry, name: "Northwind")
                let named = try #require(saved.entries.first)
                #expect(named.name == "Northwind" && named.archiveName == "Handoff.7z" && named.id == entry.id)
                #expect(ArchivePasswordVault.recalled(for: archive) == "one", "a name changes nothing else")

                // The archive's own name isn't a name.
                try ArchivePasswordVault.update(named, name: "Handoff.7z")
                #expect(saved.entries == [entry])
                try ArchivePasswordVault.update(named, name: "Northwind")
                try ArchivePasswordVault.update(named, name: nil)
                #expect(saved.entries == [entry])
            }
        }

        /// Saving edits makes it another file, with the same password. That could leave an entry for
        /// each version, and would have left the name with one that opens nothing.
        @Test(arguments: [nil, "Northwind"])
        func anArchiveThatChangesKeepsItsOneEntry(name: String?) async throws {
            try await with { archive in
                ArchivePasswordVault.remember("one", for: archive)
                let entry = try #require(saved.entries.first)
                if name != nil { try ArchivePasswordVault.update(entry, name: name) }
                for _ in 1...3 {
                    try change(archive)
                    #expect(ArchivePasswordVault.recalled(for: archive) == nil)
                    ArchivePasswordVault.remember("one", for: archive, isTyped: false)
                    #expect(ArchivePasswordVault.recalled(for: archive) == "one")
                }
                #expect(saved.entries.map(\.id) == [entry.id] && saved.entries.first?.name == name)
            }
        }

        /// From before: several entries for one archive, all but the newest for versions that are gone.
        @Test func leftoversOfTheSameArchiveGoOnceItIsSavedAgain() async throws {
            let store = MemoryArchivePasswordStore()
            try await with(store) { archive in
                let path = try #require(ArchivePasswordIdentity.make(url: archive)).path
                for (account, password) in [("a", "one"), ("b", "one"), ("c", "another")] {
                    try store.save(password, for: .init(account: account, path: path, size: 0, modified: 0), displayName: "Handoff.7z")
                }
                saved.load()
                #expect(saved.entries.count == 3)
                ArchivePasswordVault.remember("one", for: archive)
                #expect(passwords == ["another", "one"], "a password that differs is never dropped")
                #expect(ArchivePasswordVault.recalled(for: archive) == "one")
            }
        }

        @Test func anotherPasswordForTheChangedArchiveLeavesTheNamedOneAlone() async throws {
            try await with { archive in
                ArchivePasswordVault.remember("one", for: archive)
                try ArchivePasswordVault.update(try #require(saved.entries.first), name: "Northwind")
                try change(archive)
                ArchivePasswordVault.remember("two", for: archive)
                #expect(names == ["Handoff.7z", "Northwind"] && passwords == ["one", "two"])
                #expect(ArchivePasswordVault.recalled(for: archive) == "two")
            }
        }

        // MARK: Another password

        @Test func aNewPasswordIsTheOneUsedFromThenOn() async throws {
            try await with { archive in
                ArchivePasswordVault.remember("one", for: archive)
                let entry = try #require(saved.entries.first)
                let before = saved.revision
                try ArchivePasswordVault.update(entry, name: nil, password: "two")
                #expect(saved.revision == before + 1 && saved.entries.map(\.id) == [entry.id])
                #expect(ArchivePasswordVault.recalled(for: archive) == "two")
                // A window that has had the archive open since before.
                ArchivePasswordVault.remember("one", for: archive, isTyped: false)
                #expect(passwords == ["two"], "what a window still knew must not undo it")
            }
        }

        /// A new version arrived with a new password: typed in Settings, it opens that version.
        @Test func aNewPasswordIsForTheArchiveThatIsThereNow() async throws {
            try await with { archive in
                ArchivePasswordVault.remember("one", for: archive)
                try change(archive)
                let entry = try #require(saved.entries.first)
                try ArchivePasswordVault.update(entry, name: "Northwind", password: "two")
                #expect(ArchivePasswordVault.recalled(for: archive) == "two")
                #expect(saved.entries.map(\.id) == [entry.id] && names == ["Northwind"])
            }
        }

        /// Changed for packing: the archive it came from still has the old one. Opening that mustn't throw
        /// the new one away, and typing the old one mustn't put it back where packing takes it from.
        @Test(arguments: [true, false])
        func anArchiveThatRefusesANewPasswordDoesNotUndoIt(unlocks: Bool) async throws {
            try await with(unlocks: unlocks) { archive in
                ArchivePasswordVault.remember("one", for: archive)
                let entry = try #require(saved.entries.first)
                try ArchivePasswordVault.update(entry, name: nil, password: "two")

                let prompt = PasswordPrompt()
                let opening = Task {
                    try await PasswordHook(prompt: prompt).retrying("Handoff.7z", vaultURL: archive) { password in
                        guard password == "one" else { throw EngineError(password == nil ? .passwordRequired : .wrongPassword) }
                    }.password
                }
                let deadline = ContinuousClock.now + .seconds(5)
                while prompt.question == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                prompt.answer("one", to: try #require(prompt.question).id)
                #expect(try await opening.value == "one")

                #expect(passwords == ["one", "two"])
                let kept = try #require(saved[entry.id])
                #expect(ArchivePasswordVault.passwordForPacking(from: kept) == "two")
                #expect(Set(saved.entries.map(\.id)).count == 2, "each can be told apart")
                let identity = try #require(ArchivePasswordIdentity.make(url: archive))
                #expect(ArchivePasswordVault.store.password(for: identity) == "one")
            }
        }

        @Test func whatCannotBeChangedStaysAndSaysWhy() async throws {
            let store = SampleStore("a.zip", "b.7z")
            try await with(store) { _ in
                store.isLocked = true
                #expect(throws: ArchivePasswordVault.UpdateProblem.failed) {
                    try ArchivePasswordVault.update(SampleStore.entry("a.zip"), name: "A", password: "new")
                }
                store.isLocked = false
                store.stuck = [SampleStore.entry("a.zip").id]
                #expect(throws: ArchivePasswordVault.UpdateProblem.failed) {
                    try ArchivePasswordVault.update(SampleStore.entry("a.zip"), name: "A", password: "new")
                }
                #expect(throws: ArchivePasswordVault.UpdateProblem.missing) {
                    try ArchivePasswordVault.update(SampleStore.entry("gone.zip"), name: "A", password: "new")
                }
                #expect(names == ["a.zip", "b.7z"] && !passwords.contains("new"))
            }
        }

        /// The question is still open when another window saves edits to that archive.
        @Test func removingOneThatMovedMeanwhileRemovesIt() async throws {
            try await with { archive in
                ArchivePasswordVault.remember("one", for: archive)
                let asked = saved.entries
                try change(archive)
                ArchivePasswordVault.remember("one", for: archive, isTyped: false)
                #expect(saved.entries != asked && ArchivePasswordVault.remove(asked).isEmpty)
                #expect(saved.entries.isEmpty && ArchivePasswordVault.recalled(for: archive) == nil)
            }
        }

        /// Two entries for one archive: removing the old one doesn't say anything about the other.
        @Test func removingALeftoverDoesNotStopTheArchivesOwnFromFollowing() async throws {
            let store = MemoryArchivePasswordStore()
            try await with(store) { archive in
                let path = try #require(ArchivePasswordIdentity.make(url: archive)).path
                try store.save("old", for: .init(account: "old", path: path, size: 0, modified: 0), displayName: "Handoff.7z")
                ArchivePasswordVault.remember("one", for: archive)
                ArchivePasswordVault.remove(saved.entries.filter { $0.id == "old" })
                try change(archive)
                ArchivePasswordVault.remember("one", for: archive, isTyped: false)
                #expect(ArchivePasswordVault.recalled(for: archive) == "one" && passwords == ["one"])
            }
        }

        // MARK: Finding one

        @Test func searchLooksAtTheNameTheArchiveAndItsFolder() async throws {
            let store = MemoryArchivePasswordStore()
            try await with(store) { _ in
                let home = FolderAccess.home.path(percentEncoded: false)
                for (index, place) in ["/Volumes/Clients/Café/Handoff.7z", "/Volumes/Work/Reports.zip", home + "Documents/Photos.zip"].enumerated() {
                    let identity = ArchivePasswordIdentity(account: "\(index)", path: place, size: 0, modified: 0)
                    try store.save("sample", for: identity, displayName: (place as NSString).lastPathComponent)
                }
                saved.load()
                try ArchivePasswordVault.update(try #require(saved["1"]), name: "Northwind quarterly")
                @MainActor func found(_ query: String) -> Set<String> { Set(saved.matching(query).map(\.id)) }
                #expect(found("") == ["0", "1", "2"] && found("  ") == ["0", "1", "2"])
                #expect(found("north") == ["1"] && found("REPORTS") == ["1"] && found("quarterly work") == ["1"])
                #expect(found("cafe") == ["0"] && found("ｈａｎｄ") == ["0"])
                #expect(found("documents") == ["2"] && found("zip") == ["1", "2"])
                #expect(found((home as NSString).lastPathComponent).isEmpty, "everything is somewhere in the home folder")
                #expect(found("north photos").isEmpty)
            }
        }

        @Test func twoWithOneNameAreToldApartInAMenu() async throws {
            let store = SampleStore("a.zip", "b.7z", "c.zip")
            try await with(store) { _ in
                try ArchivePasswordVault.update(SampleStore.entry("a.zip"), name: "Client")
                #expect(saved.entries.map(saved.title) == ["b.7z", "c.zip", "Client"])
                try ArchivePasswordVault.update(SampleStore.entry("b.7z"), name: "Client")
                #expect(Set(saved.entries.map(saved.title)) == ["c.zip", "Client · /Volumes/Samples/a.zip", "Client · /Volumes/Samples/b.7z"])
            }
        }

        // MARK: Settings

        @Test func searchingNarrowsTheListWithoutMovingWhatIsUnderIt() async throws {
            let store = SampleStore()
            for number in 1...9 { store.set("sample", for: "\(number).zip") }
            store.set("sample", for: "Client.7z")
            try await with(store) { _ in
                let window = HostedWindow(Form { SavedPasswordsSection(remembers: true) }.formStyle(.grouped),
                                          size: CGSize(width: 560, height: 700))
                defer { window.close() }
                let table = try await window.table(rows: 10)
                try await window.click(row: 2, in: table)
                let height = try #require(table.enclosingScrollView).frame.height
                try window.typePlain("client")
                let narrowed = try await window.table(rows: 1)
                #expect(try #require(narrowed.enclosingScrollView).frame.height == height)
                #expect(narrowed.selectedRowIndexes.isEmpty, "a row that's out of sight isn't what Remove removes")
                try await window.click(row: 0, in: narrowed)
                try window.pressDelete()
                let sheet = try await window.sheet()
                #expect(HostedWindow.words(in: sheet).contains("Remove the saved password for “Client.7z”?"))
                try HostedWindow.button("Cancel", in: sheet).performClick(nil)
            }
        }

        @Test func aShortListHasNoSearch() async throws {
            try await with(SampleStore("a.zip", "b.7z")) { _ in
                let window = HostedWindow(Form { SavedPasswordsSection(remembers: true) }.formStyle(.grouped),
                                          size: CGSize(width: 560, height: 600))
                defer { window.close() }
                _ = try await window.table(rows: 2)
                #expect(window.plainFields == 0)
            }
        }

        /// A double-click on a row, a name, the new password twice, Return.
        @Test func editingARowNamesItAndReplacesItsPassword() async throws {
            let store = SampleStore("a.zip", "b.7z")
            try await with(store) { _ in
                let window = HostedWindow(Form { SavedPasswordsSection(remembers: true) }.formStyle(.grouped),
                                          size: CGSize(width: 560, height: 600))
                defer { window.close() }
                let table = try await window.table(rows: 2)
                try await window.click(row: 1, in: table)
                try await window.click(row: 1, in: table, count: 2)
                let sheet = try await window.sheet()
                try await window.wait { HostedWindow.secureFields(in: sheet) == 2 }
                try window.typePlain("Northwind", in: sheet)
                try window.type("new sample", in: sheet)
                try window.type("new sampel", in: sheet, field: 1)
                try await window.settle()
                try window.pressReturn(in: sheet)
                try await window.settle()
                #expect(window.window.attachedSheet != nil && names == ["a.zip", "b.7z"], "not while the two differ")
                try window.type("new sample", in: sheet, field: 1, replacing: true)
                try await window.settle()
                try window.pressReturn(in: sheet)
                try await window.wait { window.window.attachedSheet == nil }
                #expect(names == ["a.zip", "Northwind"])
                #expect(ArchivePasswordVault.passwordForPacking(from: SampleStore.entry("b.7z")) == "new sample")
                #expect(ArchivePasswordVault.passwordForPacking(from: SampleStore.entry("a.zip")) == "sample password for a.zip")
            }
        }

        /// Someone who removes one that a preset uses should know what that does to the preset.
        @Test(arguments: [true, false])
        func removingOneThatAPresetUsesSaysSo(isUsed: Bool) async throws {
            let store = MemoryArchivePasswordStore(), id = UUID().uuidString
            try store.save("sample", for: SampleStore.entry("a.zip").identity, displayName: "a.zip", reference: id)
            let prior = UserDefaults.standard.object(forKey: PackPresets.key)
            defer { if let prior { UserDefaults.standard.set(prior, forKey: PackPresets.key) } else { UserDefaults.standard.removeObject(forKey: PackPresets.key) } }
            var options = PackOptions(), presets = PackPresets()
            options.usesPassword = true
            try presets.save(PackPreset(name: "Client", settings: .init(options), passwordReference: isUsed ? id : UUID().uuidString))
            UserDefaults.standard.set(presets.encoded, forKey: PackPresets.key)
            try await with(store) { _ in
                let window = HostedWindow(Form { SavedPasswordsSection(remembers: true) }.formStyle(.grouped),
                                          size: CGSize(width: 560, height: 600))
                defer { window.close() }
                try await window.click(row: 0, in: try await window.table(rows: 1))
                try window.pressDelete()
                let sheet = try await window.sheet()
                let isSaid = HostedWindow.words(in: sheet).contains { $0.contains("Packing presets that use a removed password will ask for one instead.") }
                #expect(isSaid == isUsed)
                try HostedWindow.button("Cancel", in: sheet).performClick(nil)
            }
        }

        @Test func aNameAloneLeavesThePasswordAsItIs() async throws {
            let store = SampleStore("a.zip")
            try await with(store) { _ in
                let window = HostedWindow(SavedPasswordEditor(SampleStore.entry("a.zip")), size: CGSize(width: 460, height: 420))
                defer { window.close() }
                try await window.wait { window.secureFields == 2 }
                #expect(HostedWindow.values(in: window.window).allSatisfy { !$0.contains("sample password") }, "it never shows what's saved")
                try window.typePlain("Northwind")
                try await window.settle()
                try window.pressReturn()
                try await window.wait { names == ["Northwind"] }
                #expect(passwords == ["sample password for a.zip"])
            }
        }

        // MARK: The Pack window and presets

        @Test func aPresetBringsItsPasswordAndTakesItAlong() async throws {
            let store = SampleStore("a.zip", "b.7z")
            try await with(store) { _ in
                let first = SampleStore.entry("a.zip"), second = SampleStore.entry("b.7z")
                var password = PackPassword()
                password.reveal(true)
                password.follow(preset: first.id, after: nil, from: saved)
                #expect(password.picked == first && password.value == "sample password for a.zip")
                #expect(password.isChecked && !password.isRevealed, "a preset puts no password on screen")
                password.follow(preset: second.id, after: first.id, from: saved)
                #expect(password.picked == second)
                // The next one asks: that field is empty, not filled with the last preset's.
                password.follow(preset: nil, after: second.id, from: saved)
                #expect(password.value.isEmpty && password.picked == nil && password.note == nil)
                // What somebody typed or picked themselves stays.
                password.text = "typed"
                password.follow(preset: nil, after: second.id, from: saved)
                #expect(password.value == "typed")
                password.pick(first, from: saved)
                password.follow(preset: nil, after: nil, from: saved)
                #expect(password.picked == first)
            }
        }

        @Test func aPresetWhosePasswordIsGoneLeavesTheFieldEmptyAndSaysSo() async throws {
            let store = SampleStore("a.zip")
            try await with(store) { _ in
                var password = PackPassword()
                password.text = "typed"
                password.follow(preset: SampleStore.entry("gone.zip").id, after: nil, from: saved)
                var zip = PackOptions()
                zip.usesPassword = true
                let ready = password.isReady(for: zip, checking: saved)
                #expect(password.value.isEmpty && password.note == .removedFromPreset && !ready, "never packed with another one, or none")
                password.follow(preset: nil, after: SampleStore.entry("gone.zip").id, from: saved)
                #expect(password.note == nil)
                store.isLocked = true
                password.follow(preset: SampleStore.entry("a.zip").id, after: nil, from: saved)
                #expect(password.note == .unreadable && password.value.isEmpty)
            }
        }

        /// Picked, then renamed, replaced and moved along with its archive in other windows.
        @Test func aPickStaysWithItsEntryWhateverHappensToIt() async throws {
            try await with { archive in
                ArchivePasswordVault.remember("one", for: archive)
                let entry = try #require(saved.entries.first)
                var password = PackPassword()
                password.pick(entry, from: saved)
                try change(archive)
                ArchivePasswordVault.remember("one", for: archive)
                let followed = password.follow(saved)
                #expect(followed && password.value == "one" && password.picked?.identity != entry.identity)
                try ArchivePasswordVault.update(entry, name: "Northwind", password: "two")
                let renamed = password.follow(saved)
                #expect(renamed && password.value == "two" && password.picked?.displayName == "Northwind")
                ArchivePasswordVault.remove(saved.entries)
                let left = password.follow(saved)
                #expect(!left && password.note == .removed(archive: "Northwind"))
            }
        }
    }

    /// Items of a service of its own in the real Keychain, with made-up passwords.
    @Suite("Keychain store, changed in place", .enabled(if: SampleStore.keychainIsUsable, "No Keychain to write to here"))
    struct KeychainChangeTests {
        @Test func namesPasswordsAndArchivesChangeInOneStep() throws {
            let store = KeychainArchivePasswordStore(service: "app.stow.StowTests.\(UUID().uuidString)")
            defer { try? store.wipe() }
            let entry = SampleStore.entry("a.zip"), other = SampleStore.entry("b.7z")
            try store.save("one", for: entry.identity, displayName: entry.displayName)
            try store.save("other", for: other.identity, displayName: other.displayName)
            func current(_ id: String) throws -> ArchivePasswordEntry? { try store.entries().first { $0.id == id } }
            #expect(try current(entry.id)?.name == nil && current(entry.id)?.reference == nil, "as every version so far has saved them")

            try store.change(entry.identity, .init(displayName: "Northwind (客户)"))
            #expect(try current(entry.id)?.name == "Northwind (客户)" && store.password(for: entry.identity) == "one")

            let moved = ArchivePasswordIdentity(account: "moved", path: "/Volumes/Samples/new.zip", size: 0, modified: 0)
            try store.change(entry.identity, .init(password: "пароль", displayName: "Client", reference: entry.id, identity: moved))
            let now = try #require(try current(entry.id))
            #expect(now.identity == moved && now.name == "Client" && now.archiveName == "new.zip")
            #expect(store.password(for: moved) == "пароль" && store.password(for: entry.identity) == nil)
            #expect(try store.entries().count == 2 && store.password(for: other.identity) == "other")

            // Onto an account that's taken: refused, and nothing is half changed.
            #expect(throws: (any Error).self) { try store.change(moved, .init(password: "x", displayName: "X", identity: other.identity)) }
            #expect(store.password(for: moved) == "пароль" && store.password(for: other.identity) == "other")
            #expect(throws: ArchivePasswordMissing.self) { try store.change(entry.identity, .init(displayName: "Y")) }
        }
    }
}
