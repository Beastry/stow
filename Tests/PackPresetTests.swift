import Foundation
import Testing
@testable import Stow

private typealias Settings = PackPreset.Settings
private typealias Problem = PackPresets.Problem

private func options(_ audience: Audience = .mac, _ format: PackFormat = .zip, _ change: (inout PackOptions) -> Void = { _ in }) -> PackOptions {
    var options = PackOptions()
    options.setAudience(audience)
    options.setCustomFormat(format)
    options.hasCustomFormat = !audience.formats.contains(format)
    if !format.isCompressed { options.level = .store }
    change(&options)
    return options
}

private func preset(_ name: String, _ options: PackOptions = options(), template: String? = nil,
                    destination: PackPreset.Destination? = nil) -> PackPreset {
    PackPreset(name: name, settings: Settings(options), nameTemplate: template, destination: destination)
}

private func withStore<Result>(_ body: (UserDefaults) throws -> Result) throws -> Result {
    let name = "PackPresetTests.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }
    return try body(store)
}

@Suite("Pack preset settings")
struct PackPresetSettingsTests {
    /// Every purpose with every format, and More Options changed: picking the preset gives back
    /// exactly the options it was made from.
    @Test(arguments: Audience.allCases, PackFormat.allCases)
    func bringBackTheOptionsTheyWereMadeFrom(audience: Audience, format: PackFormat) throws {
        let changed = options(audience, format) {
            $0.usesPassword = format.supportsPassword
            $0.encryptFilenames = format != .sevenZip
            $0.level = format.isCompressed ? .maximum : .store
            $0.verify = true
            $0.includeMacHelperFiles = audience.dropsMacHelperFiles
            $0.threads = 1
            $0.ignoresExclusions = true
            $0.setSplit(format.supportsSplit ? .custom(5_000_000)! : .none)
        }
        for original in [options(audience, format), changed] {
            var picked = PackOptions()
            let saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(Settings(original)))
            saved.apply(to: &picked)
            #expect(picked == original)
            #expect(Settings(picked) == Settings(original) && saved.conflicts.isEmpty)
        }
    }

    @Test func partsReplaceTheSizeAndDiskImageChoicesBelongToADiskImage() {
        let parts = options(.mac, .sevenZip) { $0.setPartCount(3) }
        #expect(Settings(parts).partCount == 3 && Settings(parts).splitBytes == 0)
        let image = options(.mac, .dmg) { $0.diskImageFilesystem = .apfs; $0.diskImageApplicationsLink = true; $0.diskImageFinderChrome = true }
        #expect(Settings(image).diskImageFilesystem == .apfs && Settings(image).diskImageFinderChrome)
        var asZIP = image
        asZIP.setCustomFormat(.zip)
        #expect(!Settings(asZIP).diskImageApplicationsLink && Settings(asZIP).diskImageFilesystem == .hfsPlus)
    }

    /// Choosing what the purpose does anyway isn't a choice, so it doesn't make a preset look changed.
    @Test func equalChoicesAreEqual() {
        let usual = options(.windows)
        let spelledOut = options(.windows) { $0.includeMacHelperFiles = false; $0.keepsMacMetadata = false; $0.encryptFilenames = false }
        #expect(Settings(usual) == Settings(spelledOut))
        #expect(Settings(usual) != Settings(options(.windows) { $0.includeMacHelperFiles = true }))
    }

    /// The preset turns the shared list on or off. It has no rules of its own.
    @Test func rulesAreReferredToNotCopied() throws {
        let rules = PackExclusions(rules: [.init(kind: .suffix, scope: .anything, pattern: ".secret-suffix")])
        let made = Settings(options { $0.exclusions = rules })
        #expect(!String(decoding: try JSONEncoder().encode(made), as: UTF8.self).contains("secret-suffix"))
        var job = options { $0.exclusions = rules; $0.ignoresExclusions = true }
        made.apply(to: &job)
        #expect(job.exclusions == rules && !job.ignoresExclusions, "The job's own list stays and is used again")
        Settings(options { $0.ignoresExclusions = true }).apply(to: &job)
        #expect(job.ignoresExclusions)
    }

    @Test func aPresetFromABiggerMacUsesAllOfThisOnesCores() {
        var saved = Settings(options { $0.threads = 1 })
        saved.threads = 1_000
        var job = PackOptions()
        saved.apply(to: &job)
        #expect(job.threads == ProcessInfo.processInfo.activeProcessorCount)
    }

    /// What a format can't do goes as it does everywhere in Stow, and it's said.
    @Test func unsupportedCombinationsAreReconciledAndTold() throws {
        var saved = Settings(options(.linux, .tarGz))
        #expect(saved.conflicts.isEmpty && saved.conflictExplanation == nil)
        saved.asksForPassword = true
        saved.partCount = 3
        saved.keepsMacMetadata = true
        saved.diskImageApplicationsLink = true
        #expect(saved.conflicts == [.password, .split, .macMetadata, .diskImage], "Only ZIP and 7Z can be cut into a number of parts")
        let explanation = try #require(saved.conflictExplanation)
        #expect(explanation.contains("TAR.GZ") && explanation.contains("DMG"))
        var job = PackOptions()
        saved.apply(to: &job)
        #expect(job.format == .tarGz && !job.usesPassword && !job.isSplit && !job.effectiveKeepsMacMetadata)

        var image = Settings(options(.mac, .dmg))
        image.splitBytes = 5_000_000
        #expect(image.conflicts == [.split])
        image.apply(to: &job)
        #expect(job.format == .dmg && !job.isSplit)
    }

    @Test func aFormatThePurposeDoesNotSuggestIsKept() {
        var job = PackOptions()
        Settings(options(.web, .sevenZip)).apply(to: &job)
        #expect(job.format == .sevenZip && job.hasCustomFormat)
        job.setAudience(.windows)
        #expect(job.format == .sevenZip)
        Settings(options(.windows, .zip)).apply(to: &job)
        #expect(!job.hasCustomFormat)
    }
}

@Suite("Pack preset list")
struct PackPresetListTests {
    @Test func namesAreTidiedOrRefused() throws {
        #expect(try PackPresets.name(from: "  Client  Delivery\n") == "Client  Delivery")
        #expect(throws: Problem.noName) { try PackPresets.name(from: " \n ") }
        #expect(throws: Problem.nameCharacters) { try PackPresets.name(from: "a\nb") }
        #expect(throws: Problem.nameCharacters) { try PackPresets.name(from: "a\u{2028}b") }
        #expect(throws: Problem.nameTooLong) { try PackPresets.name(from: String(repeating: "n", count: 61)) }
        #expect(try PackPresets.name(from: String(repeating: "字", count: 60)).count == 60)
    }

    @Test func savingAddsOrReplacesAndKeepsNamesApart() throws {
        var list = PackPresets()
        let first = try list.save(preset(" Client ", template: " {NAME} "))
        #expect(first.name == "Client" && first.nameTemplate == "{name}")
        #expect(throws: Problem.nameTaken) { try list.save(preset("CLIENT")) }
        #expect(throws: Problem.template(.separator)) { try list.save(preset("Other", template: "a/b")) }
        #expect(list.presets == [first])

        var renamed = first
        renamed.name = "client"
        try list.save(renamed)
        #expect(list.presets == [renamed], "Its own name isn't taken, and a rename keeps the identity")
        try list.save(preset("Server"))
        #expect(list.presets.map(\.name) == ["client", "Server"])
    }

    @Test func updateReplacesTheChoicesAndNothingElse() throws {
        var list = PackPresets()
        let made = try list.save(preset("Client", template: "{name} {date}"))
        let folder = PackPreset.Destination(path: "/tmp/Out", bookmark: Data([1]))
        try list.update(made.id, settings: Settings(options(.linux, .tarXz)), destination: folder, passwordReference: nil)
        let updated = try #require(list[made.id])
        #expect(updated.settings.format == .tarXz && updated.destination == folder)
        #expect(updated.name == "Client" && updated.nameTemplate == "{name} {date}")
        list.remove(made.id)
        #expect(list.isEmpty)
        #expect(throws: Problem.missing) { try list.update(made.id, settings: made.settings, destination: nil, passwordReference: nil) }
        #expect(throws: Problem.missing) { try list.duplicate(made.id) }
    }

    @Test func aCopyIsItsOwnPresetRightAfterTheOriginal() throws {
        var list = PackPresets()
        let first = try list.save(preset("Client", template: "{preset}"))
        try list.save(preset("Server"))
        let copy = try list.duplicate(first.id)
        #expect(list.presets.map(\.name) == ["Client", "Client 2", "Server"])
        #expect(copy.id != first.id && copy.settings == first.settings && copy.nameTemplate == "{preset}")
        try list.duplicate(first.id)
        #expect(list.presets.map(\.name) == ["Client", "Client 3", "Client 2", "Server"])
        let long = try list.save(preset(String(repeating: "n", count: 60)))
        #expect(try list.duplicate(long.id).name.count == 60)
    }

    @Test func theListHasALimit() throws {
        var list = PackPresets()
        for number in 1...PackPresets.maximumPresets { try list.save(preset("P\(number)")) }
        #expect(throws: Problem.tooMany) { try list.save(preset("One more")) }
        #expect(throws: Problem.tooMany) { try list.duplicate(list.presets[0].id) }
        var edited = list.presets[0]
        edited.name = "Renamed"
        try list.save(edited)
        #expect(PackPresets(encoded: list.encoded) == list)
    }

    @Test func savedPresetsComeBackAsTheyWere() throws {
        try withStore { store in
            #expect(PackPresets.load(from: store).isEmpty && PackPresets().encoded.isEmpty)
            let saved = [preset("客户", options(.windows) { $0.usesPassword = true }, template: "{name} {date}",
                                destination: .init(path: "/Volumes/Work/客户", bookmark: Data([0, 255, 7]))),
                         preset("Parts", options(.mac, .sevenZip) { $0.setPartCount(4) })]
            try PackPresets.edit(in: store) { presets throws(Problem) in for item in saved { try presets.save(item) } }
            #expect(PackPresets.load(from: store).presets == saved)
            try PackPresets.edit(in: store) { presets in for item in saved { presets.remove(item.id) } }
            #expect(store.string(forKey: PackPresets.key) == "")
        }
    }

    /// What's read is what's saved now, so two windows can't undo each other's presets.
    @Test func editsStartFromWhatIsSavedNow() throws {
        try withStore { store in
            let first = try PackPresets.edit(in: store) { presets throws(Problem) in try presets.save(preset("First")) }
            let seenByAWindow = PackPresets.load(from: store)
            try PackPresets.edit(in: store) { presets throws(Problem) in try presets.save(preset("Second")) }
            try PackPresets.edit(in: store) { presets throws(Problem) in
                try presets.update(first.id, settings: Settings(options(.linux, .tar)), destination: nil, passwordReference: nil)
            }
            #expect(seenByAWindow.presets.count == 1)
            #expect(PackPresets.load(from: store).presets.map(\.name) == ["First", "Second"])
        }
    }

    /// Packing at once (#567) is only in a preset that does, so every other one is written as before.
    @Test func packingAtOnceIsSavedOnlyWhereItIsOn() throws {
        let folder = PackPreset.Destination(path: "/tmp/Out", bookmark: Data([1])), locked = options { $0.usesPassword = true }
        var made = preset("Client", destination: folder), list = PackPresets()
        let usual = String(decoding: try JSONEncoder().encode(made), as: UTF8.self)
        #expect(!usual.contains("isDirect") && !made.packsAtOnce && !made.asksNothing)
        made.packsAtOnce = true
        #expect(made.asksNothing)
        try list.save(made)
        let copy = try list.duplicate(made.id)
        try list.update(made.id, settings: Settings(locked), destination: folder, passwordReference: nil)
        let read = PackPresets(encoded: list.encoded)
        #expect(read == list && read[copy.id]?.asksNothing == true)
        // It would ask for the password, or for the folder.
        #expect(read[made.id]?.packsAtOnce == true && read[made.id]?.asksNothing == false)
        try list.update(made.id, settings: Settings(options()), destination: nil, passwordReference: nil)
        #expect(list.summaries.map(\.asksNothing) == [false, true])
        made.packsAtOnce = false
        #expect(String(decoding: try JSONEncoder().encode(made), as: UTF8.self).contains("isDirect") == false)
    }

    /// What the Pack window says about every such archive is said where the preset is set up.
    @Test func cautionsAreAboutThePresetNotItsFiles() {
        let locked = options(.windows) { $0.usesPassword = true }
        #expect(Compatibility.cautions(for: locked).count == 1)
        #expect(Compatibility.cautions(for: options(.windows, .tarXz)).count == 1)
        #expect(Compatibility.cautions(for: options(.windows)).isEmpty && Compatibility.cautions(for: options { $0.usesPassword = true }).isEmpty)
    }

    /// For #451's Finder menu: names and identities, nothing about files, folders or passwords.
    @Test func otherPartsOfStowSeeOnlyNames() throws {
        try withStore { store in
            let made = try PackPresets.edit(in: store) { presets throws(Problem) in
                try presets.save(preset("Client", options { $0.usesPassword = true }, destination: .init(path: "/tmp/Out", bookmark: Data([1]))))
            }
            let summaries = PackPresets.summaries(in: store)
            #expect(summaries.map(\.id) == [made.id] && summaries.map(\.name) == ["Client"])
            let shared = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(summaries)) as? [[String: Any]])
            #expect(Set(shared[0].keys) == ["id", "name"])
            #expect(PackPresets.preset(made.id, in: store) == made)
            try PackPresets.edit(in: store) { $0.remove(made.id) }
            #expect(PackPresets.preset(made.id, in: store) == nil && PackPresets.summaries(in: store).isEmpty)
        }
    }
}

@Suite("Pack presets and saved settings")
struct PackPresetStorageTests {
    private static let settings: [String: Any] = [
        SettingsKeys.packAudience: "windows", SettingsKeys.lastPackAudience: "linux",
        "PackFormat.windows": "sevenZip", "PackLevel.windows": CompressionLevel.maximum.rawValue,
        "PackVerify": true, "PackCPUCores": 2
    ]

    private func saved(_ change: (inout [String: Any]) -> Void = { _ in }, settings: (inout [String: Any]) -> Void = { _ in },
                       version: Any = PackPresets.version) throws -> String {
        var list = PackPresets()
        try list.save(preset("Client", options(.windows) { $0.usesPassword = true }, template: "{name}"))
        var file = try #require(JSONSerialization.jsonObject(with: Data(list.encoded.utf8)) as? [String: Any])
        var item = try #require((file["presets"] as? [[String: Any]])?.first)
        var values = try #require(item["settings"] as? [String: Any])
        settings(&values)
        item["settings"] = values
        change(&item)
        file["presets"] = [item]
        file["version"] = version
        return String(decoding: try JSONSerialization.data(withJSONObject: file), as: UTF8.self)
    }

    /// Someone who already uses Stow finds everything as it was: no preset appears, and making,
    /// using or deleting one leaves the format, level and purpose they had.
    @Test @MainActor func existingDefaultsStayWhereTheyAre() throws {
        try withStore { store in
            for (key, value) in Self.settings { store.set(value, forKey: key) }
            let before = PackPreferences.options(in: store)
            @MainActor func unchanged() -> Bool {
                Self.settings.allSatisfy { (store.object(forKey: $0.key) as? NSObject)?.isEqual($0.value) == true }
                    && PackPreferences.options(in: store) == before
            }
            #expect(PackPresets.load(from: store).isEmpty && unchanged())
            let made = try PackPresets.edit(in: store) { presets throws(Problem) in try presets.save(preset("Server", options(.linux, .tarZst))) }
            #expect(unchanged())
            try PackPresets.edit(in: store) { $0.remove(made.id) }
            #expect(unchanged())
            for value in ["damaged", try saved(version: 2)] {
                store.set(value, forKey: PackPresets.key)
                #expect(!PackPresets.load(from: store).isReadable && unchanged())
            }
        }
    }

    @Test func wellFormedPresetsAreRead() throws {
        #expect(PackPresets(encoded: try saved()).presets.map(\.name) == ["Client"])
        #expect(PackPresets(encoded: try saved { $0["later"] = "ignored" }).isReadable)
    }

    /// Nothing is guessed at or thrown away: the text stays as it is until someone starts a new list.
    @Test func presetsThatCannotBeTrustedAreKeptButNotUsed() throws {
        let valid = try saved()
        let damaged = [
            "x", "{", "[]", "{}", String(valid.dropLast(20)),
            try saved(version: 2), try saved(version: 0), try saved(version: "1"),
            try saved { $0["name"] = "" }, try saved { $0["name"] = " Client" }, try saved { $0["name"] = "a\nb" },
            try saved { $0["id"] = "" }, try saved { $0["id"] = nil },
            try saved { $0["nameTemplate"] = "../{name}" }, try saved { $0["nameTemplate"] = "{later}" },
            try saved { $0["destination"] = ["path": "/tmp"] },
            try saved(settings: { $0["format"] = "rar7" }), try saved(settings: { $0["audience"] = "moon" }),
            try saved(settings: { $0["level"] = 77 }), try saved(settings: { $0["splitBytes"] = -5 }),
            try saved(settings: { $0["splitBytes"] = 1 }), try saved(settings: { $0["partCount"] = 1 }),
            try saved(settings: { $0["partCount"] = 100_000 }), try saved(settings: { $0["partCount"] = 3; $0["splitBytes"] = 5_000_000 }),
            try saved(settings: { $0["threads"] = 0 }), try saved(settings: { $0["asksForPassword"] = nil })
        ]
        for text in damaged {
            try withStore { store in
                store.set(text, forKey: PackPresets.key)
                let list = PackPresets.load(from: store)
                #expect(!list.isReadable && list.isEmpty && list.encoded == text, "\(text)")
                #expect(throws: Problem.unreadable) { try PackPresets.edit(in: store) { presets throws(Problem) in try presets.save(preset("New")) } }
                #expect(throws: Problem.unreadable) { try PackPresets.edit(in: store) { $0.remove("anything") } }
                #expect(store.string(forKey: PackPresets.key) == text)
                #expect(PackPresets.summaries(in: store).isEmpty)
            }
        }
    }

    @Test func oneBadPresetOrADuplicateDistrustsTheList() throws {
        var list = PackPresets()
        let first = try list.save(preset("First"))
        try list.save(preset("Second"))
        let second = try #require(list.presets.last)
        #expect(!PackPresets(encoded: list.encoded.replacingOccurrences(of: second.id, with: first.id)).isReadable)
        #expect(!PackPresets(encoded: list.encoded.replacingOccurrences(of: "Second", with: "first")).isReadable)
    }

    /// A preset can point to a saved password (#324). What it keeps is that entry's id, which no
    /// password can pass for, and only where a password is wanted at all.
    @Test func aSavedPasswordIsKeptAsAReferenceAndNothingElse() throws {
        let locked = options { $0.usesPassword = true }, id = UUID().uuidString, account = String(repeating: "0a", count: 32)
        var list = PackPresets()
        var made = preset("Client", locked)
        for reference in [id, account] {
            made.passwordReference = reference
            #expect(try list.save(made).passwordReference == reference)
            #expect(PackPresets(encoded: list.encoded)[made.id]?.passwordReference == reference)
        }
        made.passwordReference = "harbor-sample"
        #expect(try list.save(made).passwordReference == nil)
        #expect(!list.encoded.contains("harbor-sample"))
        var open = preset("Open")
        open.passwordReference = id
        #expect(try list.save(open).passwordReference == nil)

        #expect(try list.update(made.id, settings: Settings(locked), destination: nil, passwordReference: id).passwordReference == id)
        #expect(try list.duplicate(made.id).passwordReference == id)
        #expect(try list.update(made.id, settings: Settings(options()), destination: nil, passwordReference: id).passwordReference == nil)
        #expect(PackPresets(encoded: list.encoded) == list)
        // Presets from before have none, and still read.
        #expect(PackPresets(encoded: try saved()).presets.first?.passwordReference == nil)
        #expect(!PackPresets(encoded: try saved { $0["passwordReference"] = "harbor-sample" }).isReadable)
    }

    /// A preset can say that a password is wanted. There's nowhere in it to put one.
    @Test func noPasswordIsEverSaved() throws {
        let made = preset("Client", options(.windows, .sevenZip) { $0.usesPassword = true }, template: "{name}",
                          destination: .init(path: "/tmp/Out", bookmark: Data([1])))
        let item = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(made)) as? [String: Any])
        #expect(Set(item.keys) == ["id", "name", "settings", "nameTemplate", "destination"])
        let settings = try #require(item["settings"] as? [String: Any])
        #expect(settings["asksForPassword"] as? Bool == true)
        #expect(settings.keys.filter { $0.lowercased().contains("password") } == ["asksForPassword"])
        // Strings are the only values that could hold one, and these two come from fixed lists.
        #expect(Set(settings.filter { $0.value is String }.keys).isSubset(of: ["audience", "format", "diskImageFilesystem"]))
    }
}

// MARK: - Folders

/// Bookmarks to plain temporary folders. The data is the path; `moved` says where one leads now.
@MainActor
final class FakeBookmarks {
    var moved: [String: String] = [:]
    var stale = false, allows = true
    private(set) var open: [String: Int] = [:]
    private(set) var starts = 0

    var isBalanced: Bool { open.values.allSatisfy { $0 == 0 } }

    var bookmarks: FolderAccess.Bookmarks {
        .init(resolve: { [self] data in
            let saved = String(decoding: data, as: UTF8.self), path = moved[saved] ?? saved
            guard FileManager.default.fileExists(atPath: path) else { throw CocoaError(.fileNoSuchFile) }
            return (URL(filePath: path), stale)
        }, create: { Data($0.path.utf8) }, start: { [self] url in
            guard allows else { return false }
            starts += 1
            open[url.path, default: 0] += 1
            return true
        }, stop: { [self] url in open[url.path, default: 0] -= 1 })
    }

    func folder(_ name: String, in temp: TemporaryFolder) throws -> PackPreset.Destination {
        let url = temp.url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try .init(remembering: url, bookmarks: bookmarks)
    }
}

@MainActor
@Suite("Pack preset folders")
struct PackPresetFolderTests {
    @Test func aFolderIsOpenForAsLongAsItIsUsed() throws {
        let temp = try TemporaryFolder(), fake = FakeBookmarks()
        defer { temp.cleanUp() }
        let saved = try fake.folder("Out", in: temp)
        var access: PackDestinationAccess? = try PackDestinationAccess(saved, bookmarks: fake.bookmarks)
        var second = access
        #expect(access?.folder.path == saved.path && access?.renewed == nil)
        access = nil
        #expect(!fake.isBalanced, "Someone still uses it")
        #expect(second != nil)
        second = nil
        #expect(fake.isBalanced && fake.starts == 1)
        #expect(temp.contents() == ["Out"], "Checking a folder leaves nothing in it")
    }

    @Test func aMovedOrStaleFolderIsFollowedAndRemembered() throws {
        let temp = try TemporaryFolder(), fake = FakeBookmarks()
        defer { temp.cleanUp() }
        let old = try fake.folder("Old", in: temp), new = try fake.folder("New", in: temp)
        fake.moved[old.path] = new.path
        #expect(try PackDestinationAccess(old, bookmarks: fake.bookmarks).renewed == new)
        fake.moved = [:]
        fake.stale = true
        #expect(try PackDestinationAccess(old, bookmarks: fake.bookmarks).renewed == old)
        #expect(fake.isBalanced)
    }

    /// Each of these makes the Pack window ask. None gives another folder, and none keeps one open.
    @Test func aFolderThatCannotBeUsedIsNeverReplaced() throws {
        let temp = try TemporaryFolder(), fake = FakeBookmarks()
        defer { temp.cleanUp() }
        func problem(_ destination: PackPreset.Destination) -> PackDestinationAccess.Unavailable? {
            do throws(PackDestinationAccess.Unavailable) {
                _ = try PackDestinationAccess(destination, bookmarks: fake.bookmarks)
                return nil
            } catch { return error }
        }
        let gone = try fake.folder("Gone", in: temp)
        try FileManager.default.removeItem(at: gone.url)
        #expect(problem(gone) == .missing)
        #expect(!FileManager.default.fileExists(atPath: gone.path), "A missing folder isn't made again")

        let trashed = try fake.folder("Out", in: temp), trash = try fake.folder(".Trash/Out", in: temp)
        fake.moved[trashed.path] = trash.path
        #expect(problem(trashed) == .missing)

        let file = temp.url.appending(path: "file")
        try Data().write(to: file)
        #expect(problem(.init(path: file.path, bookmark: Data(file.path.utf8))) == .missing)

        let locked = try fake.folder("Locked", in: temp)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        #expect(problem(locked) == .denied)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        #expect(problem(locked) == nil)

        #expect(fake.isBalanced)
        fake.allows = false
        #expect(problem(locked) == .denied)
        #expect(fake.isBalanced)
    }

    @Test func aDamagedBookmarkCountsAsMissing() {
        #expect(throws: PackDestinationAccess.Unavailable.missing) {
            try PackDestinationAccess(.init(path: "/Users/Shared", bookmark: Data([1, 2, 3])))
        }
    }
}

// MARK: - Jobs

@MainActor
@Suite("Packing with a preset", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
struct PackPresetJobTests {
    /// Doesn't compress, so parts come out as they're asked for.
    private static let noise: Data = {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<60_000).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }()

    private func write(_ files: [String: Data], in temp: TemporaryFolder) throws {
        for (path, data) in files {
            let url = temp.url.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    /// The way the Pack window does it: pick the preset, name the archive, open its folder.
    private func plan(_ preset: PackPreset, _ request: PackRequest, password: String = "", in destination: URL,
                      access: PackDestinationAccess? = nil) -> PackPlan {
        var options = PackOptions()
        preset.settings.apply(to: &options)
        let naming = preset.naming(at: evening, in: .gmt)
        var field = PackNameField(for: request)
        field.fill(with: naming)
        return PackPlan(request: request, options: options, password: password,
                        name: Compatibility.archiveName(field.text, for: options.audience), naming: naming,
                        destination: access?.folder ?? destination, access: access)
    }

    private let evening = Date(timeIntervalSince1970: 1_797_940_800) // 2026-12-22 in UTC

    private func run(_ job: PackController.Job) async throws -> [URL] {
        let packing = PackController()
        return try await withCheckedThrowingContinuation { continuation in
            packing.start(job, allowsRetry: false) { continuation.resume(with: $0) }
        }
    }

    private func finish(_ queue: SeparatePackQueue) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while queue.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!queue.isRunning)
    }

    private func read(_ archive: URL, _ path: String, password: String? = nil, in temp: TemporaryFolder) async throws -> Data {
        let operation = try await ArchiveEngine.shared.extract(archive, paths: [], password: password) { _ in }
        defer { ArchiveEngine.shared.discard(operation) }
        let folder = temp.url.appending(path: "Opened \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try await ArchiveEngine.shared.receive(operation, into: folder)
        return try Data(contentsOf: folder.appending(path: path))
    }

    /// Submitted jobs hold values: changing, renaming or deleting the preset while they wait, or
    /// before one is tried again, changes nothing about them. Their folder stays open until they're done.
    @Test func queuedJobsKeepWhatTheyWereSubmittedWith() async throws {
        let temp = try TemporaryFolder(), fake = FakeBookmarks()
        defer { temp.cleanUp() }
        try write(["a.txt": Data("a".utf8), "b.txt": Data("b".utf8)], in: temp)
        let out = try fake.folder("Out", in: temp), elsewhere = try fake.folder("Elsewhere", in: temp)
        let missing = temp.url.appending(path: "c.txt")
        try Data("c".utf8).write(to: missing)
        var list = PackPresets()
        let made = try list.save(preset("Client", options(.linux, .tarGz), template: "{preset} {name} {date}", destination: out))
        let request = PackRequest.collect([temp.url.appending(path: "a.txt"), temp.url.appending(path: "b.txt"), missing])
        try FileManager.default.removeItem(at: missing)

        let queue = SeparatePackQueue()
        do {
            let access = try PackDestinationAccess(out, bookmarks: fake.bookmarks)
            queue.start(plan(made, request, in: temp.url, access: access).separateJobs(),
                        cleanupDirectory: nil, cleanupOnlyOnSuccess: false, cleaned: { _ in }, completion: { _ in })
        }
        var renamed = made
        renamed.name = "Renamed"
        renamed.nameTemplate = "changed"
        try list.save(renamed)
        try list.update(made.id, settings: Settings(options(.windows, .zip)), destination: elsewhere, passwordReference: nil)
        list.remove(made.id)
        try await finish(queue)
        #expect(queue.rows.map(\.name) == ["Client a 2026-12-22.tar.gz", "Client b 2026-12-22.tar.gz", "Client c 2026-12-22.tar.gz"])
        #expect(queue.rows.prefix(2).allSatisfy { $0.phase == .completed })
        #expect(!fake.isBalanced, "The one that failed can be tried again, so its folder is still open")

        try Data("c".utf8).write(to: missing)
        queue.retry(queue.rows[2].id)
        try await finish(queue)
        #expect(queue.rows[2].phase == .completed)
        #expect(queue.rows.flatMap(\.placed).allSatisfy { $0.deletingLastPathComponent().path == out.path })
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        #expect(try await read(try #require(queue.rows[0].placed.first), "a.txt", in: temp) == Data("a".utf8))
        #expect(fake.isBalanced)
    }

    @Test func oneArchiveHoldsItsFolderOpenAndLetsGo() async throws {
        let temp = try TemporaryFolder(), fake = FakeBookmarks()
        defer { temp.cleanUp() }
        try write(["Site.tar.gz": Data("site".utf8)], in: temp)
        let out = try fake.folder("Out", in: temp)
        let request = PackRequest.collect([temp.url.appending(path: "Site.tar.gz")])
        let made = preset("Client", options(.mac, .zip), template: "{name}", destination: out)
        do {
            let access = try PackDestinationAccess(out, bookmarks: fake.bookmarks)
            let placed = try await run(plan(made, request, in: temp.url, access: access).job())
            #expect(placed.map(\.path) == [out.path + "/Site.zip"])
            #expect(!fake.isBalanced)
        }
        // The controller's task still winds down after it has reported.
        let deadline = ContinuousClock.now + .seconds(10)
        while !fake.isBalanced, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(fake.isBalanced)
    }

    /// The name that's taken is kept whatever its case or accents, as without a preset.
    @Test func templateNamesNeverReplaceAnArchive() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let old = Data("already here".utf8)
        try write(["a.txt": Data("a".utf8), "b.txt": Data("b".utf8), "Out/CAFE\u{301} 2026-12-22.ZIP": old], in: temp)
        let out = temp.url.appending(path: "Out", directoryHint: .isDirectory)
        let request = PackRequest.collect(["a.txt", "b.txt"].map { temp.url.appending(path: $0) })
        let made = preset("Café", options(.mac, .zip), template: "{preset} {date}")
        let queue = SeparatePackQueue()
        queue.start(plan(made, request, in: out).separateJobs(), cleanupDirectory: nil, cleanupOnlyOnSuccess: false,
                    cleaned: { _ in }, completion: { _ in })
        try await finish(queue)
        #expect(queue.rows.map(\.name) == ["Café 2026-12-22 2.zip", "Café 2026-12-22 3.zip"])
        #expect(try Data(contentsOf: out.appending(path: "CAFE\u{301} 2026-12-22.ZIP")) == old)
        #expect(try await read(try #require(queue.rows[1].placed.first), "b.txt", in: temp) == Data("b".utf8))
    }

    @Test(arguments: [PackFormat.zip, .sevenZip])
    func splitArchivesAreNamedByTheTemplate(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["photo.raw": Self.noise], in: temp)
        let request = PackRequest.collect([temp.url.appending(path: "photo.raw")])
        let made = preset("Client", options(.windows, format) { $0.setSplit(.custom(25_000)!) }, template: "{name}.{date}")
        let placed = try await run(plan(made, request, in: temp.url).job())
        #expect(placed.count == 3)
        #expect(placed.map(\.lastPathComponent).sorted() == (1...3).map { "photo.2026-12-22.\(format.fileExtension).00\($0)" })
        #expect(try await read(try #require(placed.first), "photo.raw", in: temp) == Self.noise)
    }

    /// The preset asks for a password, the window supplies it, and only the archive ever has it.
    @Test(arguments: [PackFormat.zip, .sevenZip])
    func encryptedArchivesOpenWithThePasswordTheJobWasGiven(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let secret = "preset-fixture-\(UUID().uuidString)"
        try write(["note.txt": Data("private".utf8)], in: temp)
        let request = PackRequest.collect([temp.url.appending(path: "note.txt")])
        var list = PackPresets()
        let made = try list.save(preset("Client", options(.windows, format) { $0.usesPassword = true }, template: "{name} {preset}"))
        let plan = plan(made, request, password: secret, in: temp.url)
        #expect(PackPreset.Settings(plan.options) == made.settings, "Typing a password doesn't change the preset")
        let archive = try #require(try await run(plan.job()).first)
        #expect(archive.lastPathComponent == "note Client." + format.fileExtension)
        #expect(try await read(archive, "note.txt", password: secret, in: temp) == Data("private".utf8))
        await #expect(throws: (any Error).self) { try await read(archive, "note.txt", password: "wrong", in: temp) }
        if format == .sevenZip {
            await expectEngineFailure(.passwordRequired) { _ = try await ArchiveEngine.shared.list(archive) }
        }
        try list.update(made.id, settings: .init(plan.options), destination: nil, passwordReference: nil)
        #expect(!list.encoded.contains(secret))
    }

    /// A Tray group's temporary folder goes once it's packed, and stays when the preset's folder fails it.
    @Test func aTrayGroupIsKeptUntilItIsPacked() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["Group/Photos/a.txt": Data("a".utf8)], in: temp)
        let group = temp.url.appending(path: "Group", directoryHint: .isDirectory)
        var request = PackRequest.collect([group.appending(path: "Photos", directoryHint: .isDirectory)])
        request.cleanupDirectory = group
        request.cleanupOnlyOnSuccess = true
        let made = preset("Client", options(.mac, .zip), template: "{name} {date}")

        await #expect(throws: (any Error).self) {
            try await run(plan(made, request, in: temp.url.appending(path: "Gone/Out")).job())
        }
        #expect(FileManager.default.fileExists(atPath: group.path))
        let placed = try await run(plan(made, request, in: temp.url).job())
        #expect(placed.map(\.lastPathComponent) == ["Photos 2026-12-22.zip"])
        #expect(!FileManager.default.fileExists(atPath: group.path))
    }

    /// The rules are the ones the items were read with; the preset only turns them off.
    @Test func theSharedRulesApplyUnlessThePresetTurnsThemOff() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["Site/a.txt": Data("a".utf8), "Site/debug.log": Data("log".utf8)], in: temp)
        let rules = PackExclusions(rules: [.init(kind: .suffix, scope: .anything, pattern: ".log")])
        let site = temp.url.appending(path: "Site", directoryHint: .isDirectory)
        let request = try await PackRequest.gather([site], exclusions: rules)
        let following = plan(preset("Rules"), request, in: temp.url).job()
        #expect(following.items.map(\.path).contains("Site/a.txt") && !following.items.map(\.path).contains("Site/debug.log"))
        let everything = try await PackRequest.gather([site], exclusions: PackExclusions())
        let ignoring = preset("All", options { $0.ignoresExclusions = true })
        #expect(ignoring.settings.followsRules == false)
        #expect(plan(ignoring, everything, in: temp.url).job().items.map(\.path).contains("Site/debug.log"))
    }

    /// A new archive keeps its preset for the next Save, even one that has since been deleted.
    @Test func aDraftKeepsItsPresetBetweenSaves() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["a.txt": Data("a".utf8), "b.txt": Data("b".utf8)], in: temp)
        let draft = ArchiveDraft(options: options(.mac, .zip))
        defer { draft.close() }
        await draft.add(["a.txt", "b.txt"].map { temp.url.appending(path: $0) })
        draft.name = "Harbor"
        await draft.prepareSave()?.value
        let request = try #require(draft.packRequest)
        let made = preset("Client", options(.windows, .sevenZip), template: "{name} {date}",
                          destination: .init(path: "/tmp/Out", bookmark: Data([1])))
        let plan = plan(made, request, in: temp.url)
        #expect(plan.name == "Harbor 2026-12-22")
        var field = PackNameField(for: request)
        field.fill(with: plan.naming)
        draft.configuration = .init(options: plan.options, name: field.text, overrides: [:], preset: made,
                                    naming: plan.naming, nameField: field, folder: made.destination)
        draft.name = field.text
        draft.packRequest = nil
        await draft.prepareSave()?.value
        let kept = try #require(draft.configuration)
        #expect(kept.preset == made && kept.options.format == .sevenZip && kept.folder == made.destination)
        #expect(draft.packRequest?.suggestedName == "Harbor 2026-12-22")
        var again = try #require(kept.nameField)
        again.text = draft.packRequest?.suggestedName ?? ""
        again.fill(with: .plain)
        #expect(again.text == "Harbor", "The date isn't taken for part of the name")
    }
}
