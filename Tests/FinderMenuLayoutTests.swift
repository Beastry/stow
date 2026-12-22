import AppKit
import SwiftUI
import Testing
@testable import Stow

@Suite("Finder selections")
struct FinderSelectionTests {
    @Test func archivesAreToldFromFilesByName() {
        #expect(FinderSelection(paths: []) == nil)
        #expect(FinderSelection(paths: ["/u/a.pdf"]) == .files)
        #expect(FinderSelection(paths: ["/u/Folder"]) == .files)
        #expect(FinderSelection(paths: ["/u/a.zip"]) == .archive)
        #expect(FinderSelection(paths: ["/u/A.TAR.XZ"]) == .archive)
        #expect(FinderSelection(paths: ["/u/a.zip", "/u/b.7z"]) == .archives)
        #expect(FinderSelection(paths: ["/u/a.zip", "/u/b.pdf"]) == .files)
    }

    @Test func partsOfOneSplitArchiveAreOneArchive() {
        #expect(FinderSelection(paths: ["/u/a.zip.001"]) == .archive)
        #expect(FinderSelection(paths: ["/u/a.zip.002", "/u/a.zip.001", "/u/a.zip.003"]) == .archive)
        #expect(FinderSelection(paths: ["/u/a.zip.001", "/u/a.zip.002", "/u/b.7z.001"]) == .archives)
        // The same name in another folder is another archive.
        #expect(FinderSelection(paths: ["/u/a.zip.001", "/v/a.zip.001"]) == .archives)
        // Without the first part there's nothing to read.
        #expect(FinderSelection(paths: ["/u/a.zip.002"]) == .files)
        #expect(FinderSelection(paths: ["/u/a.zip.002", "/u/a.zip.003", "/u/b.zip"]) == .files)
        #expect(FinderSelection(paths: ["/u/a.zip.001", "/u/a.zip.002", "/u/notes.txt"]) == .files)
        #expect(FinderSelection(paths: ["/u/notes.002"]) == .files)
    }

    @Test func eachArchiveIsHandedOverOnceAndFilesInFull() {
        let parts = ["/u/a.zip.002", "/u/a.zip.001", "/u/b.zip"]
        #expect(FinderMenu.paths(for: .verify, selected: parts) == ["/u/a.zip.001", "/u/b.zip"])
        #expect(FinderMenu.paths(for: .open, selected: Array(parts.prefix(2))) == ["/u/a.zip.001"])
        #expect(FinderMenu.paths(for: .compress, selected: parts) == parts)
        #expect(FinderMenu.paths(for: .addToTray, selected: parts) == parts)
    }

    /// Finder waits for the menu. This is far more than anyone selects by hand.
    @Test func aHugeSelectionIsClassifiedQuickly() {
        let paths = (0..<Handoff.maximumPaths).map { "/Users/someone/Documents/Folder/Archive \($0).tar.gz" }
        let duration = ContinuousClock().measure { #expect(FinderSelection(paths: paths) == .archives) }
        #expect(duration < .seconds(1))
    }
}

@Suite("Finder menu")
struct FinderMenuTests {
    private func actions(_ paths: [String], _ settings: FinderMenuSettings = .init()) -> [HandoffAction]? {
        FinderMenu(for: paths, settings: settings)?.actions
    }

    /// What every Stow up to 0.1.22 showed.
    @Test func theStandardMenuIsTheOneFromBefore() {
        #expect(actions(["/u/a.zip"]) == [.extractHere, .extractTo, .open, .compress])
        #expect(actions(["/u/a.zip", "/u/b.tar.xz"]) == [.extractHere, .extractTo, .compress])
        #expect(actions(["/u/a.pdf"]) == [.compress])
        #expect(actions(["/u/a.zip", "/u/b.pdf"]) == [.compress])
        #expect(actions([]) == nil)
        #expect(FinderMenu(for: ["/u/a.zip"], settings: .init())?.isSubmenu == false)
    }

    /// Stow 0.1.22 offered only Compress for all the parts of one split archive, although Extract
    /// Here was there for its first part alone.
    @Test func splitPartsGetTheMenuOfTheirArchive() {
        let movie = ["/u/Movie.7z.001", "/u/Movie.7z.002", "/u/Movie.7z.003"]
        let trip = ["/u/Trip.zip.001", "/u/Trip.zip.002"]
        let one: [HandoffAction] = [.extractHere, .extractTo, .open, .compress]
        let several: [HandoffAction] = [.extractHere, .extractTo, .compress]
        #expect(actions([movie[0]]) == one)
        #expect(actions(movie) == one)
        #expect(actions(movie.reversed()) == one)
        #expect(actions(movie + ["/u/Photos.zip"]) == several)
        #expect(actions(movie + trip) == several)
        #expect(actions(movie + ["/u/notes.txt"]) == [.compress])
        // A part belongs to a first part beside it, with the same name.
        #expect(actions([movie[1]]) == [.compress])
        #expect(actions([movie[0], "/v/Movie.7z.002"]) == [.compress])
        #expect(actions([movie[0], trip[1]]) == [.compress])
    }

    @Test func externalDrivesAreOptIn() {
        #expect(actions(["/Volumes/USB/a.zip"]) == nil)
        #expect(actions(["/Volumes/USB/a.zip"], .init(showsOnExternalDrives: true))?.first == .extractHere)
        #expect(!FinderMenu.isOnExternalVolume("/Users/a/Volumes/b.zip"))
    }

    @Test func aSelectionWithEverythingOffHasNoMenu() {
        var menu = FinderMenuLayout.standard
        menu.set(.compress, isOn: false, for: .files)
        #expect(actions(["/u/a.pdf"], .init(menu: menu)) == nil)
        #expect(actions(["/u/a.zip"], .init(menu: menu)) == [.extractHere, .extractTo, .open, .compress])
    }
}

@Suite("Finder menu layout")
struct FinderMenuLayoutTests {
    private func layout(_ json: String) -> FinderMenuLayout? { FinderMenuLayout(encoded: json) }

    // MARK: Editing

    @Test func rowsListEveryActionThatFits() {
        let menu = FinderMenuLayout.standard
        #expect(menu.rows(for: .files).map(\.action) == [.compress, .quickCompress, .addToTray])
        #expect(menu.rows(for: .archive).map(\.action) == HandoffAction.allCases.sorted { order($0) < order($1) })
        #expect(menu.rows(for: .archives).map(\.action) == [.extractHere, .extractTo, .verify, .compress, .quickCompress, .addToTray])
        #expect(menu.rows(for: .files).filter(\.isOn).map(\.action) == [.compress])
    }

    private func order(_ action: HandoffAction) -> Int {
        [.extractHere, .extractTo, .open, .verify, .compress, .quickCompress, .addToTray].firstIndex(of: action)!
    }

    @Test func turningOnAndOrderingChangeOneSelection() {
        var menu = FinderMenuLayout.standard
        menu.set(.verify, isOn: true, for: .archive)
        // Verify Archive to the top, as the list hands it over.
        menu.move([3], to: 0, for: .archive)
        #expect(menu.actions(for: .archive) == [.verify, .extractHere, .extractTo, .open, .compress])
        menu.move(.verify, by: 1, for: .archive)
        #expect(menu.actions(for: .archive) == [.extractHere, .verify, .extractTo, .open, .compress])
        menu.move([0, 1], to: 4, for: .archive)
        #expect(menu.actions(for: .archive) == [.extractTo, .open, .extractHere, .verify, .compress])
        #expect(menu.actions(for: .archives) == FinderMenuLayout.standardActions(for: .archives))
        // An action that doesn't fit isn't added.
        menu.set(.extractHere, isOn: true, for: .files)
        #expect(menu.actions(for: .files) == [.compress])
    }

    @Test func movesStopAtTheEnds() {
        var menu = FinderMenuLayout.standard
        #expect(!menu.canMove(.extractHere, by: -1, for: .archive) && menu.canMove(.extractHere, by: 1, for: .archive))
        #expect(!menu.canMove(.addToTray, by: 1, for: .archive) && !menu.canMove(.open, by: 1, for: .files))
        menu.move(.extractHere, by: -1, for: .archive)
        menu.move(.addToTray, by: 1, for: .archive)
        menu.move([9], to: 0, for: .archive)
        menu.move([0], to: 9, for: .archive)
        #expect(menu == .standard)
    }

    @Test func changingItBackIsTheStandardMenuAgain() throws {
        var menu = FinderMenuLayout.standard
        #expect(menu.encoded.isEmpty)
        menu.usesSubmenu = true
        menu.move(.open, by: -1, for: .archive)
        let saved = try #require(layout(menu.encoded))
        #expect(saved == menu && saved != .standard)
        menu.usesSubmenu = false
        menu.move(.open, by: 1, for: .archive)
        #expect(menu.encoded.isEmpty)
    }

    // MARK: What it can't use

    @Test(arguments: [
        "nonsense", "[]", "{}", #"{"version":"1"}"#, #"{"version":2,"files":[]}"#, #"{"version":0}"#,
        #"{"version":1,"files":[}"#,
        "{\"version\":1,\"x\":" + String(repeating: "[", count: 20) + String(repeating: "]", count: 20) + "}",
        "{\"version\":1,\"x\":\"" + String(repeating: "x", count: FinderMenuSettings.maximumBytes) + "\"}",
    ])
    func damagedNewerDeepOrOversizedLayoutsAreNotRead(_ json: String) {
        #expect(layout(json) == nil)
    }

    @Test func whatCannotBeUsedIsLeftOutAndTheRestStays() throws {
        let long = String(repeating: "x", count: 65)
        let menu = try #require(layout(#"""
        {"version":1,"submenu":"yes","files":"all","archive":[
          {"action":"verify","isOn":true}, 7, null, ["extractTo"], {"action":"extractTo"}, {"action":"open","isOn":"yes"},
          {"action":"formatDisk","isOn":true}, {"action":"\#(long)","isOn":true},
          {"action":"compress","isOn":true,"ref":"preset-1"},
          {"action":"extractHere","isOn":true}, {"action":"verify","isOn":false}
        ],"archives":[{"action":"open","isOn":true},{"action":"compress","isOn":true}]}
        """#))
        #expect(!menu.usesSubmenu)
        #expect(menu.actions(for: .files) == [.compress])
        #expect(menu.actions(for: .archive) == [.verify, .extractHere])
        #expect(menu.actions(for: .archives) == [.compress])
        // Everything that fits can still be turned on.
        #expect(Set(menu.rows(for: .archive).map(\.action)) == Set(HandoffAction.allCases))
    }

    @Test func listsAreCutAtTheLimit() throws {
        let filler = (0..<FinderMenuLayout.maximumItems).map { #"{"action":"later\#($0)","isOn":false}"# }
        let menu = try #require(layout(#"{"version":1,"files":[\#(filler.joined(separator: ",")),{"action":"quickCompress","isOn":true}]}"#))
        #expect(menu.actions(for: .files).isEmpty)
        #expect(menu.rows(for: .files).allSatisfy { !$0.isOn })
    }

    /// Presets (#448) and favorite folders can come as new actions, without a new version.
    @Test func laterActionsKeepTheirPlace() throws {
        var menu = try #require(layout(#"""
        {"version":1,"submenu":false,"files":[
          {"action":"compress","isOn":true},{"action":"compressWithPreset","isOn":true,"ref":"A1"},
          {"action":"quickCompress","isOn":true},{"action":"compressWithPreset","isOn":true,"ref":"B2"}]}
        """#))
        #expect(menu.actions(for: .files) == [.compress, .quickCompress])
        menu.move(.quickCompress, by: -1, for: .files)
        #expect(menu.actions(for: .files) == [.quickCompress, .compress])
        let saved = try #require(JSONSerialization.jsonObject(with: Data(menu.encoded.utf8)) as? [String: Any])
        let files = try #require(saved["files"] as? [[String: Any]])
        #expect(files.prefix(4).map { $0["action"] as? String } == ["quickCompress", "compressWithPreset", "compress", "compressWithPreset"])
        #expect(files.prefix(4).map { $0["ref"] as? String } == [nil, "A1", nil, "B2"])
    }

    @Test func aMenuOfOnlyLaterActionsFallsBackToTheStandardOne() throws {
        let menu = try #require(layout(#"{"version":1,"files":[{"action":"compressWithPreset","isOn":true,"ref":"A1"}]}"#))
        #expect(menu.actions(for: .files) == [.compress])
    }

    // MARK: Publishing

    @Test func onlyWhatStowCanDoIsPublished() throws {
        var menu = try #require(layout(#"""
        {"version":1,"submenu":true,"files":[{"action":"addToTray","isOn":true},{"action":"later","isOn":true},{"action":"compress","isOn":true}]}
        """#))
        menu.set(.addToTray, isOn: true, for: .archive)
        let without = menu.published { $0 != .addToTray }
        #expect(without.usesSubmenu)
        #expect(without.actions(for: .files) == [.compress])
        #expect(without.actions(for: .archive) == [.extractHere, .extractTo, .open, .compress])
        #expect(!without.encoded.contains("later"))
        #expect(menu.published { _ in true }.actions(for: .files) == [.addToTray, .compress])
    }
}

/// Finder keeps an extension running after Stow is updated, and people go back to an older Stow, so
/// each side meets the other's format (#451).
@Suite("Finder menu settings across versions")
struct FinderMenuSettingsTests {
    /// `FinderMenuSettings` as Stow 0.1.22 and earlier read and wrote it.
    private struct Released: Codable, Equatable { var showsOnExternalDrives = false }

    private func folder(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stow-settings-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private var edited: FinderMenuLayout {
        var menu = FinderMenuLayout.standard
        menu.usesSubmenu = true
        menu.set(.verify, isOn: true, for: .archives)
        return menu
    }

    @Test func settingsRoundTripThroughAFolder() throws {
        try folder { root in
            let settings = FinderMenuSettings(showsOnExternalDrives: true, menu: edited)
            try FinderMenuSettings.publish(settings, into: root)
            #expect(FinderMenuSettings.published(from: root) == settings)
        }
    }

    @Test func anOlderExtensionStillReadsItsSwitch() throws {
        let data = try JSONEncoder().encode(FinderMenuSettings(showsOnExternalDrives: true, menu: edited))
        #expect(try JSONDecoder().decode(Released.self, from: data) == Released(showsOnExternalDrives: true))
    }

    @Test func settingsFromAnOlderStowMeanTheStandardMenu() throws {
        let data = try JSONEncoder().encode(Released(showsOnExternalDrives: true))
        #expect(FinderMenuSettings(data: data) == FinderMenuSettings(showsOnExternalDrives: true, menu: .standard))
    }

    @Test func aNewerMenuFormatKeepsTheStandardMenuAndTheSwitch() {
        let data = Data(#"{"showsOnExternalDrives":true,"theme":{"a":[1]},"menu":{"version":2,"rows":[]}}"#.utf8)
        #expect(FinderMenuSettings(data: data) == FinderMenuSettings(showsOnExternalDrives: true, menu: .standard))
    }

    @Test func damagedOrOversizedSettingsAreNotRead() throws {
        #expect(FinderMenuSettings(data: Data("{".utf8)) == nil)
        #expect(FinderMenuSettings(data: Data()) == nil)
        try folder { root in
            let padding = String(repeating: " ", count: FinderMenuSettings.maximumBytes)
            try Data((#"{"showsOnExternalDrives":true}"# + padding).utf8).write(to: root.appending(path: "finder-menu-settings.json"))
            #expect(FinderMenuSettings.published(from: root) == nil)
        }
    }
}

@Suite("Finder menu preferences")
@MainActor
struct FinderMenuPreferencesTests {
    private func withStore(_ body: (UserDefaults) throws -> Void) throws {
        let name = "FinderMenuPreferencesTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        try body(store)
    }

    @Test func anExistingInstallKeepsItsMenuAndSwitch() throws {
        try withStore { store in
            store.set(true, forKey: "FinderMenuOnExternalDrives")
            let settings = IntegrationSettings(defaults: store)
            #expect(settings.finderSettings.showsOnExternalDrives)
            for selection in FinderSelection.allCases {
                #expect(settings.finderSettings.menu.actions(for: selection) == FinderMenuLayout.standardActions(for: selection))
            }
            #expect(store.object(forKey: SettingsKeys.finderMenu) == nil)
        }
    }

    @Test func theTrayActionFollowsTheTray() throws {
        try withStore { store in
            var menu = FinderMenuLayout.standard
            menu.set(.addToTray, isOn: true, for: .files)
            store.set(menu.encoded, forKey: SettingsKeys.finderMenu)
            let settings = IntegrationSettings(defaults: store)
            #expect(settings.finderSettings.menu.actions(for: .files) == [.compress])
            store.set(true, forKey: SettingsKeys.trayEnabled)
            #expect(settings.finderSettings.menu.actions(for: .files) == [.compress, .addToTray])
        }
    }

    @Test func aPageResetRestoresTheMenu() throws {
        try withStore { store in
            var menu = FinderMenuLayout.standard
            menu.usesSubmenu = true
            store.set(menu.encoded, forKey: SettingsKeys.finderMenu)
            let settings = IntegrationSettings(defaults: store)
            #expect(settings.finderMenu == menu)
            SettingsKeys.reset(.pane(.integration), in: store)
            settings.reloadPreferences()
            #expect(settings.finderMenu == .standard)
        }
    }

    @Test func aMenuThatCannotBeReadIsKeptAndTheStandardOneShown() throws {
        try withStore { store in
            let newer = #"{"version":2}"#
            store.set(newer, forKey: SettingsKeys.finderMenu)
            let settings = IntegrationSettings(defaults: store)
            #expect(settings.finderMenu == nil)
            #expect(settings.finderSettings.menu.actions(for: .archive) == FinderMenuLayout.standardActions(for: .archive))
            settings.reloadPreferences()
            #expect(store.string(forKey: SettingsKeys.finderMenu) == newer)
            settings.setFinderMenu(.standard)
            #expect(store.object(forKey: SettingsKeys.finderMenu) == nil)
        }
    }

    /// The list is as tall as its rows, because the page scrolls and the list doesn't: a row that
    /// doesn't fit couldn't be reached.
    @Test(arguments: FinderSelection.allCases) func everyRowFitsInTheList(_ selection: FinderSelection) async throws {
        let name = "FinderMenuPreferencesTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let editor = Form { FinderMenuEditor(settings: IntegrationSettings(defaults: store), selection: selection) }
            .formStyle(.grouped).defaultAppStorage(store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: editor)
        window.contentView = host
        defer { window.contentView = nil }
        let rows = FinderMenuLayout.standard.rows(for: selection).count
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap(table).first
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while table(in: host)?.numberOfRows != rows, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let list = try #require(table(in: host))
        #expect(list.numberOfRows == rows)
        let visible = try #require(list.enclosingScrollView).contentView.bounds.height
        #expect(abs(list.rect(ofRow: rows - 1).maxY - visible) <= 1, "\(list.rect(ofRow: rows - 1)) in \(visible)")
    }
}

/// The two actions Finder's menu gained. Who comes forward for them is in `HandoffTests`.
@Suite("Verify and Add to Tray from Finder", .serialized)
@MainActor
struct FinderMenuNewActionTests {
    private func store(tray: Bool) throws -> (UserDefaults, String) {
        let name = "FinderMenuNewActionTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        store.set(tray, forKey: SettingsKeys.trayEnabled)
        store.set(false, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        return (store, name)
    }

    @Test func addToTrayAddsTheSelectionAndBringsTheTrayOut() async throws {
        let (store, name) = try store(tray: true)
        defer { store.removePersistentDomain(forName: name) }
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let files = ["notes.txt", "Photos.zip"].map { folder.url.appending(path: $0) }
        for file in files { try Data("x".utf8).write(to: file) }
        let app = AppState(traySettings: store), actions = SystemActions()
        actions.app = app
        defer { app.tray.hide() }
        actions.perform(.addToTray, on: files)
        let deadline = ContinuousClock.now + .seconds(5)
        while actions.pendingRequests > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(app.tray.items.map(\.name) == ["notes.txt", "Photos.zip"])
        #expect(app.tray.isShown)
    }

    /// One check for a split archive, however many of its parts are selected.
    @Test func verifyChecksEachArchiveOnce() async throws {
        let (store, name) = try store(tray: false)
        defer { store.removePersistentDomain(forName: name) }
        let app = AppState(traySettings: store), actions = SystemActions()
        actions.app = app
        app.verify.check = { _, _, _ in
            try await Task.sleep(for: .seconds(60))
            throw EngineError(.cancelled)
        }
        app.verify.access = { _ in nil }
        actions.perform(.verify, on: ["Trip.7z.002", "Trip.7z.001", "Photos.zip"].map { URL(filePath: "/tmp/\($0)") })
        #expect(app.verify.jobs.map(\.url.lastPathComponent).sorted() == ["Photos.zip", "Trip.7z.001"])
        app.verify.cancelAll()
    }
}
