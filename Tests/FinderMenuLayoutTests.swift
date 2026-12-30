import AppKit
import SwiftUI
import Testing
@testable import Stow

/// Most of these tests are about actions there's one of.
private extension FinderMenuLayout {
    func actions(for selection: FinderSelection) -> [HandoffAction] { commands(for: selection).map(\.action) }
    mutating func set(_ action: HandoffAction, isOn: Bool, for selection: FinderSelection) {
        set(FinderMenuCommand(action)!, isOn: isOn, for: selection)
    }
    mutating func move(_ action: HandoffAction, by step: Int, for selection: FinderSelection) {
        move(FinderMenuCommand(action)!, by: step, for: selection)
    }
    func canMove(_ action: HandoffAction, by step: Int, for selection: FinderSelection) -> Bool {
        canMove(FinderMenuCommand(action)!, by: step, for: selection)
    }
}

private extension FinderMenuLayout.Row {
    var action: HandoffAction { command.action }
}

private extension FinderMenuCommand {
    static func preset(_ id: String) -> FinderMenuCommand { FinderMenuCommand(.compressWithPreset, ref: id)! }
    static func folder(_ id: String) -> FinderMenuCommand { FinderMenuCommand(.extractToFolder, ref: id)! }
}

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
        FinderMenu(for: paths, settings: settings)?.items.map(\.command.action)
    }

    /// Up to 0.1.28 archives had Compress as well (#572).
    @Test func theStandardMenuIsShort() {
        #expect(actions(["/u/a.zip"]) == [.extractHere, .extractTo, .open])
        #expect(actions(["/u/a.zip", "/u/b.tar.xz"]) == [.extractHere, .extractTo])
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
        let one: [HandoffAction] = [.extractHere, .extractTo, .open]
        let several: [HandoffAction] = [.extractHere, .extractTo]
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

    /// #502. What's inside the files isn't known here, so names decide the menu, not what's opened.
    @Test func linkedPartsGetTheMenuOfTheirArchive() {
        let one: [HandoffAction] = [.extractHere, .extractTo, .open]
        for set in [["/u/Movie.part1.rar", "/u/Movie.part2.rar", "/u/Movie.part3.rar"],
                    ["/u/Movie.rar", "/u/Movie.r00", "/u/Movie.r01"], ["/u/Trip.zip", "/u/Trip.z01", "/u/Trip.z02"]] {
            #expect(actions(set) == one && actions(set.reversed()) == one)
            #expect(actions([set[0]]) == one)
            #expect(actions(set + ["/u/notes.txt"]) == [.compress])
        }
        #expect(actions(["/u/Trip.z01"]) == one && actions(["/u/Movie.r00"]) == one)
        #expect(actions(["/u/Trip.zip", "/u/Trip.z01", "/u/Movie.rar"]) == [.extractHere, .extractTo])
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
        #expect(actions(["/u/a.zip"], .init(menu: menu)) == [.extractHere, .extractTo, .open])
    }
}

@Suite("Finder menu layout")
struct FinderMenuLayoutTests {
    private func layout(_ json: String) -> FinderMenuLayout? { FinderMenuLayout(encoded: json) }

    // MARK: Editing

    @Test func rowsListEveryActionThatFits() {
        let menu = FinderMenuLayout.standard
        #expect(menu.rows(for: .files).map(\.action) == [.compress, .quickCompress, .addToTray])
        #expect(menu.rows(for: .archive).map(\.action) == Self.everyAction)
        #expect(menu.rows(for: .archives).map(\.action) == [.extractHere, .extractTo, .verify, .compress, .quickCompress, .addToTray])
        #expect(menu.rows(for: .files).filter(\.isOn).map(\.action) == [.compress])
    }

    /// For one archive, without presets.
    private static let everyAction: [HandoffAction] = [.extractHere, .extractTo, .open, .verify, .compress, .quickCompress, .addToTray]

    @Test func turningOnAndOrderingChangeOneSelection() {
        var menu = FinderMenuLayout.standard
        menu.set(.verify, isOn: true, for: .archive)
        // Verify Archive to the top, as the list hands it over.
        menu.move([3], to: 0, for: .archive)
        #expect(menu.actions(for: .archive) == [.verify, .extractHere, .extractTo, .open])
        menu.move(.verify, by: 1, for: .archive)
        #expect(menu.actions(for: .archive) == [.extractHere, .verify, .extractTo, .open])
        menu.move([0, 1], to: 4, for: .archive)
        #expect(menu.actions(for: .archive) == [.extractTo, .open, .extractHere, .verify])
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

    /// As 0.1.28 saved it after Verify Archive was turned on. Compress was in the standard menu then (#572).
    @Test func aMenuPeopleChangedKeepsItsCompress() throws {
        let saved = #"""
        {"archive":[{"action":"extractHere","isOn":true},{"action":"extractTo","isOn":true},{"action":"open","isOn":true},{"action":"verify","isOn":true},{"action":"compress","isOn":true},{"action":"quickCompress","isOn":false},{"action":"addToTray","isOn":false}],"archives":[{"action":"extractHere","isOn":true},{"action":"extractTo","isOn":true},{"action":"verify","isOn":false},{"action":"compress","isOn":true},{"action":"quickCompress","isOn":false},{"action":"addToTray","isOn":false}],"files":[{"action":"compress","isOn":true},{"action":"quickCompress","isOn":false},{"action":"addToTray","isOn":false}],"submenu":false,"version":1}
        """#
        var menu = try #require(layout(saved))
        #expect(menu.actions(for: .archive) == [.extractHere, .extractTo, .open, .verify, .compress])
        #expect(menu.actions(for: .archives) == [.extractHere, .extractTo, .compress])
        // It isn't the standard menu, so Restore Defaults is there. Turned off by hand, it is.
        #expect(menu != .standard)
        menu.set(.verify, isOn: false, for: .archive)
        menu.set(.compress, isOn: false, for: .archive)
        menu.set(.compress, isOn: false, for: .archives)
        #expect(menu == .standard && menu.encoded.isEmpty)
    }

    /// Finder keeps an extension running after an update. What it gets says which actions there are, one by one.
    @Test func anOlderExtensionIsToldTheWholeMenu() throws {
        let data = try JSONEncoder().encode(FinderMenuSettings(menu: FinderMenuLayout.standard.published { _ in true }))
        let menu = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["menu"] as? [String: Any])
        let items = try #require(menu["archive"] as? [[String: Any]])
        #expect(items.filter { $0["isOn"] as? Bool == true }.map { $0["action"] as? String } == ["extractHere", "extractTo", "open"])
        #expect(items.contains { $0["action"] as? String == "compress" && $0["isOn"] as? Bool == false })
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
        #expect(Set(menu.rows(for: .archive).map(\.action)) == Set(Self.everyAction))
    }

    @Test func listsAreCutAtTheLimit() throws {
        let filler = (0..<FinderMenuLayout.maximumItems).map { #"{"action":"later\#($0)","isOn":false}"# }
        let menu = try #require(layout(#"{"version":1,"files":[\#(filler.joined(separator: ",")),{"action":"quickCompress","isOn":true}]}"#))
        #expect(menu.actions(for: .files).isEmpty)
        #expect(menu.rows(for: .files).allSatisfy { !$0.isOn })
    }

    /// Favorite folders can come as a new action, without a new version.
    @Test func laterActionsKeepTheirPlace() throws {
        var menu = try #require(layout(#"""
        {"version":1,"submenu":false,"files":[
          {"action":"compress","isOn":true},{"action":"moveToFolder","isOn":true,"ref":"A1"},
          {"action":"quickCompress","isOn":true},{"action":"moveToFolder","isOn":true,"ref":"B2"}]}
        """#))
        #expect(menu.actions(for: .files) == [.compress, .quickCompress])
        menu.move(.quickCompress, by: -1, for: .files)
        #expect(menu.actions(for: .files) == [.quickCompress, .compress])
        let saved = try #require(JSONSerialization.jsonObject(with: Data(menu.encoded.utf8)) as? [String: Any])
        let files = try #require(saved["files"] as? [[String: Any]])
        #expect(files.prefix(4).map { $0["action"] as? String } == ["quickCompress", "moveToFolder", "compress", "moveToFolder"])
        #expect(files.prefix(4).map { $0["ref"] as? String } == [nil, "A1", nil, "B2"])
    }

    @Test func aMenuOfOnlyLaterActionsFallsBackToTheStandardOne() throws {
        let menu = try #require(layout(#"{"version":1,"files":[{"action":"moveToFolder","isOn":true,"ref":"A1"}]}"#))
        #expect(menu.actions(for: .files) == [.compress])
    }

    // MARK: Presets

    private let presets = FinderMenuChoices(presets: [.init(id: "A1", name: "Client"), .init(id: "B2", name: "Web")])

    @Test func newPresetsAreListedLastAndOff() {
        let menu = FinderMenuLayout.standard.offering(presets)
        for selection in FinderSelection.allCases {
            #expect(menu.rows(for: selection).suffix(2) == [.init(command: .preset("A1"), isOn: false), .init(command: .preset("B2"), isOn: false)])
            #expect(menu.actions(for: selection) == FinderMenuLayout.standardActions(for: selection))
        }
        #expect(menu.offering(presets) == menu)
    }

    @Test func presetsAreOrderedAmongTheActionsAndKeptWhenSaved() throws {
        var menu = FinderMenuLayout.standard.offering(presets)
        menu.set(.preset("B2"), isOn: true, for: .files)
        for _ in 0..<4 { menu.move(.preset("B2"), by: -1, for: .files) }
        #expect(menu.commands(for: .files) == [.preset("B2"), FinderMenuCommand(.compress)!])
        #expect(menu.canMove(.preset("A1"), by: -1, for: .files) && !menu.canMove(.preset("A1"), by: 1, for: .files))
        // The names aren't saved with the menu: they'd be out of date after a rename.
        #expect(!menu.encoded.contains("Web"))
        let saved = try #require(layout(menu.encoded))
        #expect(saved.offering(presets) == menu)
        var renamed = presets
        renamed.presets[1] = .init(id: "B2", name: "Website")
        #expect(saved.offering(renamed).commands(for: .files) == menu.commands(for: .files))
    }

    @Test func aDeletedPresetLeavesTheMenuAndTheOthersStay() throws {
        var menu = FinderMenuLayout.standard.offering(presets)
        for preset in presets.presets { menu.set(.preset(preset.id), isOn: true, for: .files) }
        let after = menu.offering(FinderMenuChoices(presets: [presets.presets[1]]))
        #expect(after.commands(for: .files) == [FinderMenuCommand(.compress)!, .preset("B2")])
        #expect(!after.encoded.contains("A1"))
        // It was the only thing turned on: nothing takes its place.
        menu.set(.compress, isOn: false, for: .files)
        #expect(menu.offering(.init()).commands(for: .files).isEmpty)
    }

    /// Presets from a newer Stow can't be read, but they're still there.
    @Test func presetsThatCannotBeReadKeepTheirPlaces() throws {
        var menu = FinderMenuLayout.standard.offering(presets)
        menu.set(.preset("A1"), isOn: true, for: .files)
        menu.move(.preset("A1"), by: -1, for: .files)
        var without = menu.offering(FinderMenuChoices(unreadable: [.compressWithPreset]))
        #expect(without.actions(for: .files) == [.compress])
        #expect(!without.rows(for: .files).contains { $0.action == .compressWithPreset })
        without.usesSubmenu = true
        let back = try #require(layout(without.encoded)).offering(presets)
        #expect(back.usesSubmenu && back.rows(for: .files) == menu.rows(for: .files))
    }

    @Test func aPresetActionWithoutOneOrAnActionWithOneIsNotShown() throws {
        let menu = try #require(layout(#"""
        {"version":1,"files":[{"action":"compressWithPreset","isOn":true},{"action":"compress","isOn":true,"ref":"A1"},
          {"action":"compressWithPreset","isOn":true,"ref":""},{"action":"compressWithPreset","isOn":true,"ref":"C3"},{"action":"quickCompress","isOn":true}]}
        """#)).offering(presets)
        #expect(menu.actions(for: .files) == [.quickCompress])
    }

    // MARK: Folders

    @Test func foldersAreForArchivesAndANewOneGoesUnderTheLast() {
        let choices = FinderMenuChoices(presets: presets.presets, folders: [.init(id: "F1", name: "Projects"), .init(id: "F2", name: "Photos")])
        var menu = FinderMenuLayout.standard.offering(choices)
        for selection in FinderSelection.allCases {
            menu.add(.folder("F1"), under: .extractTo, for: selection)
            menu.add(.folder("F2"), under: .extractTo, for: selection)
        }
        let extract = [HandoffAction.extractHere, .extractTo].map { FinderMenuCommand($0)! }
        #expect(menu.commands(for: .archive) == extract + [.folder("F1"), .folder("F2"), FinderMenuCommand(.open)!])
        #expect(menu.commands(for: .archives) == extract + [.folder("F1"), .folder("F2")])
        #expect(menu.commands(for: .files) == [FinderMenuCommand(.compress)!])
        #expect(!menu.rows(for: .files).contains { $0.action == .extractToFolder })
        // Taking one away leaves the presets and the other folder.
        let after = menu.offering(FinderMenuChoices(presets: presets.presets, folders: [choices.folders[1]]))
        #expect(after.commands(for: .archives) == extract + [.folder("F2")])
        #expect(after.rows(for: .archives).suffix(2).map(\.command) == [.preset("A1"), .preset("B2")])
    }

    /// The same identifier under the other action is something else.
    @Test func aPresetIsNotAFolder() {
        let menu = FinderMenuLayout.standard.offering(FinderMenuChoices(presets: [.init(id: "X", name: "Client")]))
        #expect(menu.choice(for: .preset("X"))?.name == "Client")
        #expect(menu.choice(for: .folder("X")) == nil)
    }

    // MARK: Publishing

    @Test func onlyThePresetsInTheMenuArePublished() {
        var menu = FinderMenuLayout.standard.offering(presets)
        menu.set(.preset("B2"), isOn: true, for: .archives)
        let published = menu.published { _ in true }
        #expect(published.choices == FinderMenuChoices(presets: [presets.presets[1]]))
        #expect(published.commands(for: .archives) == menu.commands(for: .archives))
        #expect(published.commands(for: .files) == menu.commands(for: .files))
        #expect(menu.published { !$0.takesRef }.choices == FinderMenuChoices())
    }

    @Test func onlyWhatStowCanDoIsPublished() throws {
        var menu = try #require(layout(#"""
        {"version":1,"submenu":true,"files":[{"action":"addToTray","isOn":true},{"action":"later","isOn":true},{"action":"compress","isOn":true}]}
        """#))
        menu.set(.addToTray, isOn: true, for: .archive)
        let without = menu.published { $0 != .addToTray }
        #expect(without.usesSubmenu)
        #expect(without.actions(for: .files) == [.compress])
        #expect(without.actions(for: .archive) == [.extractHere, .extractTo, .open])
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

    @Test func presetsArriveWithTheirNames() throws {
        var menu = edited.offering(FinderMenuChoices(presets: [.init(id: "A1", name: "Client"), .init(id: "B2", name: "Web")],
                                                     folders: [.init(id: "F1", name: "Projects")]))
        menu.set(.preset("B2"), isOn: true, for: .archives)
        menu.set(.folder("F1"), isOn: true, for: .archives)
        try folder { root in
            let settings = FinderMenuSettings(menu: menu.published { _ in true })
            try FinderMenuSettings.publish(settings, into: root)
            let read = try #require(FinderMenuSettings.published(from: root))
            #expect(read == settings)
            #expect(FinderMenu(for: ["/u/a.zip", "/u/b.zip"], settings: read)?.items.suffix(2).map(\.title)
                == ["Extract to “Projects”", "Compress with “Web”…"])
        }
    }

    /// The extension shows names as they are, so it takes only what Stow would write.
    @Test func presetsWithNamesStowWouldNotWriteAreLeftOut() throws {
        let names = ["Fine", "", "two\nlines", "tab\t", String(repeating: "x", count: FinderMenuChoice.maximumNameBytes + 1)]
        let presets = names.enumerated().map { ["id": "P\($0.offset)", "name": $0.element] as Any }
            + [["id": "", "name": "No identity"], ["id": String(repeating: "x", count: 129), "name": "Long"], ["name": "None"], 7, "text"]
        let items = ((0..<names.count).map { "P\($0)" } + ["Q"]).map { ["action": "compressWithPreset", "isOn": true, "ref": $0] as [String: Any] }
        let data = try JSONSerialization.data(withJSONObject: [
            "showsOnExternalDrives": false, "menu": ["version": 1, "files": items], "presets": presets,
        ])
        let settings = try #require(FinderMenuSettings(data: data))
        let menu = try #require(FinderMenu(for: ["/u/a.pdf"], settings: settings))
        #expect(menu.items.map(\.title) == ["Compress with “Fine”…"])
    }

    /// The ellipsis says that something will be asked (#567). Only a preset that packs at once has none, and older
    /// settings, which don't say, keep it.
    @Test func aPresetThatAsksNothingHasNoEllipsis() throws {
        let presets: [[String: Any]] = [["id": "P1", "name": "Usual"], ["id": "P2", "name": "Direct", "isDirect": true],
                                        ["id": "P3", "name": "Odd", "isDirect": "yes"]]
        let items = presets.map { ["action": "compressWithPreset", "isOn": true, "ref": $0["id"]!] as [String: Any] }
        let data = try JSONSerialization.data(withJSONObject: [
            "showsOnExternalDrives": false, "menu": ["version": 1, "files": items], "presets": presets,
        ])
        let settings = try #require(FinderMenuSettings(data: data))
        let menu = try #require(FinderMenu(for: ["/u/a.pdf"], settings: settings))
        #expect(menu.items.map(\.title) == ["Compress with “Usual”…", "Compress with “Direct”", "Compress with “Odd”…"])
        #expect(menu.items.map { settings.menu.choice(for: $0.command)?.asksNothing } == [false, true, false])
        let choice = FinderMenuChoice(id: "P2", name: "Direct", asksNothing: true)
        #expect(try JSONDecoder().decode(FinderMenuChoice.self, from: JSONEncoder().encode(choice)) == choice)
    }

    /// A folder can have a line break in its name, which a menu can't show.
    @Test func aFoldersNameIsMadeFitToShow() throws {
        let choice = FinderMenuChoice(id: "F1", name: "Two\nlines\u{2028}here")
        #expect(choice.name == "Two lines here")
        #expect(try JSONDecoder().decode(FinderMenuChoice.self, from: JSONEncoder().encode(choice)) == choice)
    }

    /// As much as people can turn on, with the longest names there are, still fits.
    @Test func aFullMenuIsRead() throws {
        let presets = (0..<PackPresets.maximumPresets).map {
            FinderMenuChoice(id: UUID().uuidString, name: String(String(repeating: "👩‍👩‍👧‍👦", count: 18) + "\($0)"))
        }
        let folders = (0..<FavoriteFolders.maximumFolders).map {
            FinderMenuChoice(id: UUID().uuidString, name: String(repeating: "界", count: 84) + "/" + String(repeating: "界", count: 84) + "\($0)")
        }
        var menu = FinderMenuLayout.standard.offering(FinderMenuChoices(presets: presets, folders: folders))
        for selection in FinderSelection.allCases {
            for row in menu.rows(for: selection) { menu.set(row.command, isOn: true, for: selection) }
        }
        let settings = FinderMenuSettings(menu: menu.published { _ in true })
        let data = try JSONEncoder().encode(settings)
        #expect(FinderMenuSettings(data: data) == settings)
        #expect(settings.menu.commands(for: .archive).count == PackPresets.maximumPresets + FavoriteFolders.maximumFolders + 7)
        #expect(settings.menu.commands(for: .archive).count < FinderMenuLayout.maximumItems)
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

    @Test func presetsFollowTheListInPackingSettings() throws {
        try withStore { store in
            let settings = IntegrationSettings(defaults: store)
            #expect(settings.isStandardFinderMenu)
            let client = try PackPresets.edit(in: store) { presets throws(PackPresets.Problem) in
                try presets.save(PackPreset(name: "Client", settings: .init(PackOptions())))
            }
            settings.reloadPreferences()
            // Listed, but the menu is still the standard one and nothing is saved for it.
            var menu = try #require(settings.finderMenu)
            #expect(menu.rows(for: .files).last == .init(command: .preset(client.id), isOn: false))
            #expect(settings.isStandardFinderMenu)
            menu.set(.preset(client.id), isOn: true, for: .files)
            settings.setFinderMenu(menu)
            #expect(!settings.isStandardFinderMenu)
            #expect(settings.finderSettings.menu.choices.presets == [FinderMenuChoice(id: client.id, name: "Client")])

            try PackPresets.edit(in: store) { presets throws(PackPresets.Problem) in
                var renamed = client
                renamed.name = "Client Delivery"
                try presets.save(renamed)
            }
            settings.reloadPreferences()
            #expect(settings.finderSettings.menu.choices.presets.map(\.name) == ["Client Delivery"])
            #expect(settings.finderSettings.menu.commands(for: .files).last == .preset(client.id))

            try PackPresets.edit(in: store) { $0.remove(client.id) }
            settings.reloadPreferences()
            #expect(settings.finderSettings.menu.actions(for: .files) == [.compress])
            #expect(settings.finderSettings.menu.choices.presets.isEmpty)

            menu = try #require(settings.finderMenu)
            menu.set(.compress, isOn: true, for: .files)
            settings.setFinderMenu(menu)
            #expect(store.object(forKey: SettingsKeys.finderMenu) == nil)
        }
    }

    @Test func aFavoriteFolderIsInTheMenuUntilItIsRemoved() throws {
        try withStore { store in
            let settings = IntegrationSettings(defaults: store)
            let place = PackPreset.Destination(path: "/tmp/Work/Projects", bookmark: Data("secret".utf8))
            try settings.addFavoriteFolder(place)
            let folder = try #require(settings.favoriteFolders.folders.first)
            #expect(folder.place == place)
            for selection in [FinderSelection.archive, .archives] {
                #expect(settings.finderSettings.menu.commands(for: selection)[2] == .folder(folder.id))
            }
            #expect(settings.finderSettings.menu.actions(for: .files) == [.compress])
            // Neither the path nor the bookmark leaves Stow.
            let published = String(decoding: try JSONEncoder().encode(settings.finderSettings), as: UTF8.self)
            #expect(published.contains(folder.id) && published.contains("Projects"))
            #expect(!published.contains("Work") && !published.contains(place.bookmark.base64EncodedString()))

            // Turned off, it stays in the list. Chosen again, it's back.
            var menu = try #require(settings.finderMenu)
            menu.set(.folder(folder.id), isOn: false, for: .archive)
            settings.setFinderMenu(menu)
            #expect(!settings.finderSettings.menu.commands(for: .archive).contains(.folder(folder.id)))
            try settings.addFavoriteFolder(place)
            #expect(settings.favoriteFolders.folders.count == 1)
            #expect(settings.finderSettings.menu.commands(for: .archive)[2] == .folder(folder.id))

            settings.removeFavoriteFolder(folder.id)
            #expect(settings.isStandardFinderMenu && settings.finderSettings.menu.choices.folders.isEmpty)
        }
    }

    /// A menu that can't be read isn't written over because someone added a folder.
    @Test func addingAFolderLeavesAnUnreadableMenuAlone() throws {
        try withStore { store in
            let newer = #"{"version":2}"#
            store.set(newer, forKey: SettingsKeys.finderMenu)
            let settings = IntegrationSettings(defaults: store)
            try settings.addFavoriteFolder(.init(path: "/tmp/Projects", bookmark: Data()))
            #expect(settings.favoriteFolders.folders.count == 1)
            #expect(store.string(forKey: SettingsKeys.finderMenu) == newer && settings.finderMenu == nil)
        }
    }

    /// The list is as tall as its rows, because the page scrolls and the list doesn't: a row that
    /// doesn't fit couldn't be reached.
    @Test(arguments: FinderSelection.allCases, [false, true])
    func everyRowFitsInTheList(_ selection: FinderSelection, withChoices: Bool) async throws {
        let name = "FinderMenuPreferencesTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        if withChoices {
            for name in ["Client", "Web"] {
                try PackPresets.edit(in: store) { presets throws(PackPresets.Problem) in
                    try presets.save(PackPreset(name: name, settings: .init(PackOptions())))
                }
            }
            try FavoriteFolders.edit(in: store) { folders throws(FavoriteFolders.Problem) in
                try folders.add(.init(path: "/tmp/Projects", bookmark: Data()))
            }
        }
        let editor = Form { FinderMenuEditor(settings: IntegrationSettings(defaults: store), selection: selection) }
            .formStyle(.grouped).defaultAppStorage(store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: editor)
        window.contentView = host
        defer { window.contentView = nil }
        let rows = FinderMenuLayout.standard.rows(for: selection).count + (withChoices ? selection == .files ? 2 : 3 : 0)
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

    /// The Pack window opens with the preset. What it does with it is in `PackPresetTests`.
    @Test func aPresetOpensThePackWindowWithIt() async throws {
        let (store, name) = try store(tray: false)
        defer { store.removePersistentDomain(forName: name) }
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "notes.txt")
        try Data("x".utf8).write(to: file)
        let app = AppState(traySettings: store), actions = SystemActions()
        actions.app = app
        actions.perform(.compressWithPreset, ref: "A1", on: [file])
        let deadline = ContinuousClock.now + .seconds(5)
        while app.packRequest == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let request = try #require(app.packRequest)
        app.packRequest = nil
        #expect(request.preset == "A1" && request.roots == ["notes.txt"])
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
