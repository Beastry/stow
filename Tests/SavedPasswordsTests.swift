import AppKit
import Security
import SwiftUI
import Testing
@testable import Stow

/// Every suite that swaps the vault's store, one at a time: the store is shared by the whole process.
@Suite("Saved archive passwords", .serialized)
@MainActor
enum VaultTests {}

/// Saved passwords made up for one test, over an in-memory store. Some can refuse to be removed, and
/// the list can refuse to be read, as a locked Keychain does.
nonisolated final class SampleStore: ArchivePasswordStoring, @unchecked Sendable {
    struct Refused: Error {}
    private let memory = MemoryArchivePasswordStore()
    var stuck: Set<String> = []
    var isLocked = false

    static func entry(_ name: String) -> ArchivePasswordEntry {
        ArchivePasswordEntry(identity: .init(account: "sample-\(name)", path: "/Volumes/Samples/\(name)", size: 1, modified: 0),
                             displayName: name)
    }

    /// Whether this process may keep an item in a Keychain at all, tried under a service of its own.
    static var keychainIsUsable: Bool {
        let store = KeychainArchivePasswordStore(service: "app.stow.StowTests.\(UUID().uuidString)")
        let probe = entry("probe.zip").identity
        defer { try? store.forget(probe) }
        return (try? store.save("sample", for: probe, displayName: "probe.zip")) != nil
    }

    init(_ names: String...) {
        for name in names { set("sample password for \(name)", for: name) }
    }

    func set(_ password: String, for name: String) {
        let entry = Self.entry(name)
        try? memory.save(password, for: entry.identity, displayName: name)
    }

    func password(for identity: ArchivePasswordIdentity) -> String? { isLocked ? nil : memory.password(for: identity) }
    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String, reference: String?) throws {
        try memory.save(password, for: identity, displayName: displayName, reference: reference)
    }
    func change(_ identity: ArchivePasswordIdentity, _ change: ArchivePasswordChange) throws {
        if isLocked || stuck.contains(identity.account) { throw Refused() }
        try memory.change(identity, change)
    }
    func forget(_ identity: ArchivePasswordIdentity) throws {
        if isLocked || stuck.contains(identity.account) { throw Refused() }
        try memory.forget(identity)
    }
    /// Stops at the first one it can't remove, having removed nothing.
    func wipe() throws {
        if isLocked || !stuck.isEmpty { throw Refused() }
        try memory.wipe()
    }
    func entries() throws -> [ArchivePasswordEntry] {
        if isLocked { throw Refused() }
        return memory.entries()
    }
}

extension VaultTests {
    /// Removing several, and the one list every window shows (#324).
    @Suite("Removing and refreshing", .serialized)
    @MainActor
    struct SavedPasswordsTests {
        private let saved = SavedPasswords.shared
        private var names: [String] { saved.entries.map(\.displayName) }
        /// A locked ZIP, what the Pack window starts with once a password is asked for.
        private static let zip: PackOptions = {
            var options = PackOptions()
            options.usesPassword = true
            return options
        }()

        /// Runs `body` over `store`, with the shared list read from it, and puts the test host's store back.
        private func with(_ store: SampleStore, _ body: () async throws -> Void) async throws {
            let previous = ArchivePasswordVault.store
            ArchivePasswordVault.store = store
            saved.load()
            defer {
                ArchivePasswordVault.store = previous
                saved.load()
            }
            try await body()
        }

        // MARK: Removing

        @Test func removesTheChosenOnesAtOnceAndKeepsTheOthers() async throws {
            try await with(SampleStore("a.zip", "b.7z", "c.zip", "d.rar")) {
                let before = saved.revision
                #expect(ArchivePasswordVault.remove(["a.zip", "c.zip", "d.rar"].map(SampleStore.entry)).isEmpty)
                #expect(names == ["b.7z"])
                #expect(saved.revision == before + 1, "one change for the windows to follow, not one for each")
                // Already gone is removed, not a failure.
                #expect(ArchivePasswordVault.remove([SampleStore.entry("a.zip")]).isEmpty)
                #expect(names == ["b.7z"])
            }
        }

        @Test func whatCannotBeRemovedStaysListedAndIsReported() async throws {
            let store = SampleStore("a.zip", "b.7z", "c.zip")
            store.stuck = [SampleStore.entry("b.7z").id]
            try await with(store) {
                let left = ArchivePasswordVault.remove(saved.entries)
                #expect(left.map(\.displayName) == ["b.7z"])
                #expect(names == ["b.7z"], "one failure must not stop the others or hide itself")
                #expect(ArchivePasswordVault.passwordForPacking(from: left[0]) != nil)
            }
        }

        @Test func removingAllReachesPastOneThatIsStuck() async throws {
            let store = SampleStore("a.zip", "b.7z", "c.zip")
            store.stuck = [SampleStore.entry("a.zip").id]
            try await with(store) {
                #expect(ArchivePasswordVault.wipe().map(\.displayName) == ["a.zip"])
                #expect(names == ["a.zip"])
                store.stuck = []
                #expect(ArchivePasswordVault.wipe().isEmpty)
                #expect(names.isEmpty)
            }
        }

        @Test func aLockedKeychainIsNotAnEmptyList() async throws {
            let store = SampleStore("a.zip", "b.7z")
            try await with(store) {
                store.isLocked = true
                #expect(ArchivePasswordVault.wipe().count == 2)
                #expect(names == ["a.zip", "b.7z"] && !saved.isReadable)
                #expect(!saved.hasLost(SampleStore.entry("a.zip")))
                store.isLocked = false
                saved.load()
                #expect(saved.isReadable && names == ["a.zip", "b.7z"])
            }
        }

        // MARK: The Pack window's pick

        @Test func aPickedPasswordThatIsRemovedIsClearedAndSaysSo() async throws {
            try await with(SampleStore("a.zip", "b.7z")) {
                var password = PackPassword()
                password.pick(SampleStore.entry("a.zip"), from: saved)
                #expect(!password.value.isEmpty && password.isChecked && !password.needsConfirmation)

                ArchivePasswordVault.remove([SampleStore.entry("b.7z")])
                let kept = password.follow(saved)
                #expect(kept && !password.value.isEmpty, "somebody else's removal changes nothing")

                ArchivePasswordVault.remove([SampleStore.entry("a.zip")])
                let lost = !password.follow(saved)
                #expect(lost)
                #expect(password.value.isEmpty && password.picked == nil)
                #expect(password.note == .removed(archive: "a.zip"))
                #expect(password.needsConfirmation, "a typed one is checked like any other")
                // Said once; the note goes as soon as there's another password.
                let kept2 = password.follow(saved)
                #expect(kept2)
                password.text = "typed"
                #expect(password.note == nil && !password.isChecked)
            }
        }

        @Test func aPickedPasswordFollowsItsReplacement() async throws {
            let store = SampleStore("a.zip")
            try await with(store) {
                var password = PackPassword()
                password.pick(SampleStore.entry("a.zip"), from: saved)
                store.set("newer sample", for: "a.zip")
                let kept3 = password.follow(saved)
                #expect(kept3)
                #expect(password.value == "newer sample" && password.isChecked && password.picked != nil)
            }
        }

        @Test func aPasswordTypedOrSuggestedOverAPickStaysAsItIs() async throws {
            let store = SampleStore("a.zip")
            try await with(store) {
                for change in [{ (password: inout PackPassword) in password.text += "!" },
                               { $0.suggest("suggested sample") }] as [(inout PackPassword) -> Void] {
                    store.set("sample", for: "a.zip")
                    saved.load()
                    var password = PackPassword()
                    password.pick(SampleStore.entry("a.zip"), from: saved)
                    // A field writes back what it holds; that isn't typing.
                    password.text = password.value
                    #expect(password.picked != nil)
                    change(&password)
                    let own = password.value
                    ArchivePasswordVault.remove([SampleStore.entry("a.zip")])
                    let kept4 = password.follow(saved)
                    #expect(kept4 && password.value == own && password.note == nil)
                }
            }
        }

        @Test func aPickSurvivesALockedKeychainButAMissingOneIsNamed() async throws {
            let store = SampleStore("a.zip")
            try await with(store) {
                var password = PackPassword()
                password.pick(SampleStore.entry("a.zip"), from: saved)
                let picked = password.value
                store.isLocked = true
                saved.load()
                let kept5 = password.follow(saved)
                #expect(kept5 && password.value == picked)

                var other = PackPassword()
                other.text = "typed"
                other.pick(SampleStore.entry("a.zip"), from: saved)
                #expect(other.note == .unreadable && other.value == "typed")
                store.isLocked = false
                // Removed outside Stow while the menu was open.
                other.pick(SampleStore.entry("gone.zip"), from: saved)
                #expect(other.note == .removed(archive: "gone.zip") && other.value.isEmpty)
            }
        }

        /// Pack looks again once the folder is chosen. By then the pick may be gone, or already cleared.
        @Test(arguments: [true, false])
        func packingNeverGoesAheadWithoutTheRemovedPassword(windowFollowed: Bool) async throws {
            let store = SampleStore("a.zip")
            try await with(store) {
                var password = PackPassword()
                password.pick(SampleStore.entry("a.zip"), from: saved)
                let before = password.isReady(for: Self.zip, checking: saved)
                #expect(before)
                if windowFollowed {
                    ArchivePasswordVault.remove([SampleStore.entry("a.zip")])
                    _ = password.follow(saved)
                } else {
                    // In Keychain Access: nothing tells Stow.
                    try store.forget(SampleStore.entry("a.zip").identity)
                }
                let after = password.isReady(for: Self.zip, checking: saved)
                #expect(!after && password.value.isEmpty && password.note == .removed(archive: "a.zip"))
                password.text = "typed"
                let unconfirmed = password.isReady(for: Self.zip, checking: saved)
                password.confirmation = "typed"
                let confirmed = password.isReady(for: Self.zip, checking: saved)
                #expect(!unconfirmed && confirmed)
            }
        }

        /// Replaced from another window while the folder was being chosen, by one 7-Zip can't put on a ZIP.
        @Test func packingAZIPStopsWhenThePickWasReplacedByOneItCantUse() async throws {
            let store = SampleStore("a.zip")
            try await with(store) {
                var sevenZip = Self.zip
                sevenZip.setFormat(.sevenZip)
                var password = PackPassword()
                password.pick(SampleStore.entry("a.zip"), from: saved)
                let before = password.isReady(for: Self.zip, checking: saved)
                #expect(before && password.isUsable(for: Self.zip))
                store.set("пример", for: "a.zip")
                let after = password.isReady(for: Self.zip, checking: saved)
                #expect(!after && !password.isUsable(for: Self.zip))
                let asSevenZip = password.isReady(for: sevenZip, checking: saved)
                #expect(asSevenZip)
            }
        }

        // MARK: Windows

        /// A click, Shift-click, Command-click, Select All and Delete, as events, then the confirmation.
        @Test func theSettingsListSelectsLikeAMacListAndConfirmsOnce() async throws {
            let store = SampleStore("a.zip", "b.7z", "c.zip", "d.rar", "e.zip")
            try await with(store) {
                let window = HostedWindow(Form { SavedPasswordsSection(remembers: true) }.formStyle(.grouped),
                                          size: CGSize(width: 560, height: 600))
                defer { window.close() }
                let table = try await window.table(rows: 5)
                try await window.click(row: 1, in: table)
                #expect(table.selectedRowIndexes == [1])
                try await window.click(row: 3, in: table, .shift)
                #expect(table.selectedRowIndexes == [1, 2, 3])
                try await window.click(row: 2, in: table, .command)
                #expect(table.selectedRowIndexes == [1, 3])
                // Somebody else's window removes a selected one: it leaves the list and the selection.
                ArchivePasswordVault.remove([SampleStore.entry("d.rar")])
                try await window.wait { table.numberOfRows == 4 && table.selectedRowIndexes == [1] }

                store.stuck = [SampleStore.entry("c.zip").id]
                table.selectAll(nil)
                try await window.wait { table.selectedRowIndexes.count == 4 }
                try window.pressDelete()
                let sheet = try await window.sheet()
                #expect(HostedWindow.words(in: sheet).contains("Remove 4 saved passwords?"))
                #expect(names.count == 4, "nothing goes before the answer")
                try HostedWindow.button("Remove", in: sheet).performClick(nil)
                try await window.wait { table.numberOfRows == 1 && window.window.attachedSheet == nil }
                #expect(names == ["c.zip"])
                try await window.wait { table.selectedRowIndexes == [0] }
            }
        }

        @Test func cancellingKeepsEverything() async throws {
            try await with(SampleStore("a.zip", "b.7z")) {
                let window = HostedWindow(Form { SavedPasswordsSection(remembers: false) }.formStyle(.grouped),
                                          size: CGSize(width: 560, height: 600))
                defer { window.close() }
                let table = try await window.table(rows: 2)
                try await window.click(row: 0, in: table)
                try window.pressDelete()
                let sheet = try await window.sheet()
                #expect(HostedWindow.words(in: sheet).contains("Remove the saved password for “a.zip”?"))
                try HostedWindow.button("Cancel", in: sheet).performClick(nil)
                try await window.wait { window.window.attachedSheet == nil }
                #expect(names == ["a.zip", "b.7z"] && table.selectedRowIndexes == [0])
            }
        }

        /// However many there are, the list keeps to its place and the buttons stay under it.
        @Test(arguments: [(3, 3.0), (7, 7.0), (40, 6.5)])
        func theListIsAsTallAsItsRowsUpToSeven(count: Int, shown: Double) async throws {
            let store = SampleStore()
            for number in 1...count { store.set("sample", for: "\(number).zip") }
            try await with(store) {
                let window = HostedWindow(Form { SavedPasswordsSection(remembers: true) }.formStyle(.grouped),
                                          size: CGSize(width: 560, height: 600))
                defer { window.close() }
                let table = try await window.table(rows: count)
                let visible = try #require(table.enclosingScrollView).contentView.bounds.height
                #expect(abs(visible - shown * table.rect(ofRow: 0).height) <= 1.5, "\(visible) for \(table.rect(ofRow: 0).height)-pt rows")
            }
        }

        /// The Pack window's menu comes and goes with what other windows save and remove.
        @Test func thePackWindowsMenuFollowsWithoutReopening() async throws {
            let store = SampleStore()
            try await with(store) {
                let draft = ArchiveDraft()
                defer { draft.close() }
                var options = PackOptions()
                options.setCustomFormat(.sevenZip)
                options.usesPassword = true
                draft.configuration = .init(options: options, name: "Follow", overrides: [:])
                let window = HostedWindow(PackSheet(request: PackRequest(files: SampleArchive.packCandidates), draft: draft).environment(AppState()),
                                          size: CGSize(width: 580, height: 700))
                defer { window.close() }
                try await window.wait { window.secureFields == 2 }
                try await window.settle()
                let without = window.formHeight
                store.set("sample", for: "new.zip")
                saved.changed()
                try await window.wait { window.formHeight > without + 15 }
                ArchivePasswordVault.wipe()
                // Within a point: the form may still have been easing into place when it was measured.
                try await window.wait { abs(window.formHeight - without) < 1 }
            }
        }
    }

    /// The question for an archive's password, while another window saves it (#324).
    @Suite("The password question follows", .serialized)
    @MainActor
    struct PasswordQuestionTests {
        /// The sheet for an archive whose password isn't saved yet, over its own settings and store.
        private func asking(automatically: Bool, _ body: (HostedWindow, URL, () -> String?) async throws -> Void) async throws {
            let folder = try VaultableFolder()
            let keys = [SettingsKeys.rememberPasswords, SettingsKeys.automaticallyUnlockArchives]
            let prior = keys.map { UserDefaults.standard.object(forKey: $0) }
            let previous = ArchivePasswordVault.store
            ArchivePasswordVault.store = MemoryArchivePasswordStore()
            defer {
                ArchivePasswordVault.store = previous
                for (key, value) in zip(keys, prior) {
                    if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
                }
                folder.cleanUp()
            }
            UserDefaults.standard.set(true, forKey: keys[0])
            UserDefaults.standard.set(automatically, forKey: keys[1])
            let archive = folder.url.appending(path: "locked.7z")
            try Data("bytes".utf8).write(to: archive)
            var answer: String?
            let question = PasswordPrompt.Question(archiveName: "locked.7z", purpose: .open, isRetry: false, vaultURL: archive)
            let window = HostedWindow(PasswordSheet(question: question) { answer = $0 }, size: CGSize(width: 460, height: 320))
            defer { window.close() }
            try await window.wait { window.secureFields == 1 }
            try await body(window, archive) { answer }
        }

        @Test func aPasswordSavedElsewhereAnswersIt() async throws {
            try await asking(automatically: true) { window, archive, answer in
                let other = archive.deletingLastPathComponent().appending(path: "other.7z")
                try Data("other".utf8).write(to: other)
                ArchivePasswordVault.remember("other sample", for: other)
                try await window.settle()
                #expect(answer() == nil, "another archive's password isn't this one's")
                ArchivePasswordVault.remember("saved sample", for: archive)
                try await window.wait { answer() == "saved sample" }
            }
        }

        @Test func itKeepsAskingWhenUnlockingIsNotAutomatic() async throws {
            try await asking(automatically: false) { window, archive, answer in
                ArchivePasswordVault.remember("saved sample", for: archive)
                try await window.settle()
                #expect(answer() == nil)
            }
        }

        @Test func itLeavesSomeoneWhoIsTypingAlone() async throws {
            try await asking(automatically: true) { window, archive, answer in
                try window.type("half")
                try await window.settle()
                ArchivePasswordVault.remember("saved sample", for: archive)
                try await window.settle()
                #expect(answer() == nil)
            }
        }
    }

    /// The Keychain itself, under a service of its own with made-up items; the app's is never touched.
    @Suite("Keychain store", .enabled(if: SampleStore.keychainIsUsable, "No Keychain to write to here"))
    struct KeychainStoreTests {
        @Test func removesOneOrAll() throws {
            let store = KeychainArchivePasswordStore(service: "app.stow.StowTests.\(UUID().uuidString)")
            let entries = ["a.zip", "b.7z", "c.zip", "d.rar"].map(SampleStore.entry)
            defer { for entry in entries { try? store.forget(entry.identity) } }
            #expect(try store.entries().isEmpty)
            for entry in entries { try store.save("sample \(entry.displayName)", for: entry.identity, displayName: entry.displayName) }
            #expect(Set(try store.entries().map(\.displayName)) == ["a.zip", "b.7z", "c.zip", "d.rar"])
            #expect(store.password(for: entries[1].identity) == "sample b.7z")

            try store.save("newer sample", for: entries[1].identity, displayName: "b.7z")
            #expect(try store.entries().count == 4 && store.password(for: entries[1].identity) == "newer sample")

            try store.forget(entries[0].identity)
            try store.forget(entries[0].identity)
            #expect(try store.entries().count == 3)
            // Deleting by service alone used to remove one item and report success.
            try store.wipe()
            #expect(try store.entries().isEmpty)
        }
    }
}

/// A SwiftUI view in a window nobody sees, driven by real events.
@MainActor
final class HostedWindow {
    let window: NSWindow
    private let host: NSView

    /// The test host isn't the front app, and AppKit keeps the first click in a window that isn't key.
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    init(_ view: some View, size: CGSize) {
        window = KeyWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        host = NSHostingView(rootView: view)
        window.contentView = host
        window.setContentSize(size)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.contentView = nil
        window.orderOut(nil)
    }

    func wait(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition(), comment, sourceLocation: sourceLocation)
    }

    func settle() async throws {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Lists

    func table(rows: Int) async throws -> NSTableView {
        func find() -> NSTableView? { Self.views(NSTableView.self, in: host).first { $0.numberOfRows == rows } }
        try await wait { find() != nil }
        return try #require(find())
    }

    /// Straight to the table, which is what turns clicks and their modifiers into a selection: an app
    /// that isn't in front doesn't pass posted clicks on to its rows. The release waits in the queue
    /// for the table's tracking loop.
    func click(row: Int, in table: NSTableView, _ modifiers: NSEvent.ModifierFlags = [], count: Int = 1) async throws {
        let frame = table.convert(table.rect(ofRow: row), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: frame.midX, y: frame.midY), modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: count, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        table.mouseDown(with: try event(.leftMouseDown))
        try await settle()
    }

    func pressDelete() throws { try press("\u{7F}", 51) }

    /// Return, which is also the default button's key. False if nothing took it as one.
    @discardableResult
    func pressReturn(in sheet: NSWindow? = nil) throws -> Bool {
        let window = sheet ?? window
        let event = try key("\r", 36, in: window)
        if window.performKeyEquivalent(with: event) { return true }
        window.sendEvent(event)
        return false
    }

    private func press(_ characters: String, _ code: UInt16) throws {
        window.sendEvent(try key(characters, code, in: window))
    }

    private func key(_ characters: String, _ code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
    }

    // MARK: Alerts

    func sheet() async throws -> NSWindow {
        try await wait { window.attachedSheet != nil }
        return try #require(window.attachedSheet)
    }

    static func words(in window: NSWindow) -> [String] {
        window.contentView.map { views(NSTextField.self, in: $0).map(\.stringValue) } ?? []
    }

    static func button(_ title: String, in window: NSWindow) throws -> NSButton {
        try #require(window.contentView.flatMap { views(NSButton.self, in: $0).first { $0.title == title } })
    }

    // MARK: Fields

    var secureFields: Int { Self.fields(in: host, secure: true).count }
    var plainFields: Int { Self.fields(in: host, secure: false).count }
    static func secureFields(in window: NSWindow) -> Int { window.contentView.map { fields(in: $0, secure: true).count } ?? 0 }
    /// What every field holds, password fields included.
    static func values(in window: NSWindow) -> [String] {
        window.contentView.map { root in [true, false].flatMap { fields(in: root, secure: $0).map(\.stringValue) } } ?? []
    }

    private static func fields(in root: NSView, secure: Bool) -> [NSTextField] {
        views(NSTextField.self, in: root).filter { $0.isEditable && ($0 is NSSecureTextField) == secure }
    }

    /// How tall the form around the password fields is. SwiftUI draws its own menus and buttons, so
    /// this is how a row that comes or goes shows in the view tree.
    var formHeight: CGFloat {
        Self.views(NSSecureTextField.self, in: host).first?.enclosingScrollView?.documentView?.frame.height ?? 0
    }

    /// Into a password field, the first unless `index` says otherwise, here or in `sheet`.
    func type(_ text: String, in sheet: NSWindow? = nil, field index: Int = 0, replacing: Bool = false) throws {
        try type(text, into: Self.fields(in: sheet?.contentView ?? host, secure: true), index, in: sheet, replacing: replacing)
    }

    /// Into a field that shows what's typed. Password fields don't count.
    func typePlain(_ text: String, in sheet: NSWindow? = nil, field index: Int = 0) throws {
        try type(text, into: Self.fields(in: sheet?.contentView ?? host, secure: false), index, in: sheet, replacing: false)
    }

    private func type(_ text: String, into fields: [NSTextField], _ index: Int, in sheet: NSWindow?, replacing: Bool) throws {
        let field = try #require(fields.indices.contains(index) ? fields[index] : nil)
        #expect((sheet ?? window).makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: replacing ? NSRange(location: 0, length: editor.string.utf16.count)
                                                            : NSRange(location: NSNotFound, length: 0))
    }

    private static func views<View: NSView>(_ type: View.Type, in root: NSView) -> [View] {
        ((root as? View).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }
}
