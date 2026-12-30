import Foundation

/// Packing choices saved under a name (#448), to pick for one job at a time in the Pack window.
///
/// A preset holds what the Pack sentence and More Options hold, how to name the archives and,
/// optionally, where they go. It never holds a password: it can only say that one is wanted, and
/// which saved one that is (#324). Without that, the Pack window asks for it as always.
nonisolated struct PackPreset: Codable, Hashable, Identifiable, Sendable {
    /// Stays the same however the preset is edited or renamed.
    var id: String
    var name: String
    var settings: Settings
    /// A `PackNameTemplate`'s text. Without one, archives are named as they are without a preset.
    var nameTemplate: String?
    /// Without one, Stow asks where to save each time.
    var destination: Destination?
    /// The `id` of an entry in `ArchivePasswordVault`: no password, no name, and nothing to anyone
    /// without this Mac's Keychain. Without one, or once the entry is gone, a password is asked for.
    var passwordReference: String?
    /// Picked in Finder's menu, it packs without the Pack window (#567). Absent unless it was turned on; an
    /// older Stow doesn't know it and opens the window.
    private var isDirect: Bool?
    var packsAtOnce: Bool {
        get { isDirect == true }
        set { isDirect = newValue ? true : nil }
    }

    /// It packs at once, and there's nothing it would have to ask for first.
    var asksNothing: Bool { packsAtOnce && destination != nil && (!settings.asksForPassword || passwordReference != nil) }

    init(id: String = UUID().uuidString, name: String, settings: Settings, nameTemplate: String? = nil,
         destination: Destination? = nil, passwordReference: String? = nil, packsAtOnce: Bool = false) {
        self.id = id
        self.name = name
        self.settings = settings
        self.nameTemplate = nameTemplate
        self.destination = destination
        self.passwordReference = passwordReference
        self.packsAtOnce = packsAtOnce
    }

    var template: PackNameTemplate? { nameTemplate.flatMap { try? PackNameTemplate($0) } }

    /// This preset's names, for a job set up at `date`.
    func naming(at date: Date = .now, in timeZone: TimeZone = .autoupdatingCurrent) -> PackNaming {
        template.map { PackNaming(template: $0, preset: name, date: date, timeZone: timeZone) } ?? .plain
    }

    struct Destination: Codable, Hashable, Sendable {
        /// Where the folder was when last seen, to show it and to say which one is missing.
        /// Only `bookmark` gives access; nothing is ever written to this path without it.
        var path: String
        var bookmark: Data

        var url: URL { URL(filePath: path, directoryHint: .isDirectory) }
        var name: String { FileManager.default.displayName(atPath: path) }
    }
}

// MARK: - Settings

nonisolated extension PackPreset {
    /// The options a preset keeps, each in one form only, so two that pack alike are equal.
    struct Settings: Codable, Hashable, Sendable {
        var audience: Audience
        var format: PackFormat
        var level: CompressionLevel
        /// A password is wanted. Never the password.
        var asksForPassword: Bool
        /// Only turned off for a 7Z with a password: anywhere else it would wait, unseen, to show the
        /// names of an archive someone gives a password later.
        var encryptsFileNames: Bool
        /// 0 for one file.
        var splitBytes: Int64
        var partCount: Int?
        var verifies: Bool
        /// nil does what's usual for `audience`, as in `PackOptions`.
        var includesMacHelperFiles: Bool?
        var keepsMacMetadata: Bool?
        /// nil follows Settings › Packing.
        var threads: Int?
        /// The list in Settings › Packing as it is when files are read (#446); the preset has no copy.
        var followsRules: Bool
        var diskImageFilesystem: DiskImageFilesystem
        var diskImageApplicationsLink: Bool
        var diskImageFinderChrome: Bool

        init(_ options: PackOptions) {
            audience = options.audience
            format = options.format
            level = format.isCompressed ? options.level : .store
            asksForPassword = format.supportsPassword && options.usesPassword
            encryptsFileNames = options.encryptFilenames || !(format == .sevenZip && asksForPassword)
            partCount = format.supportsPartCount ? options.partCount : nil
            splitBytes = format.supportsSplit && partCount == nil ? options.split.rawValue : 0
            verifies = options.verify
            includesMacHelperFiles = options.includeMacHelperFiles == !audience.dropsMacHelperFiles ? nil : options.includeMacHelperFiles
            keepsMacMetadata = format != .zip || options.keepsMacMetadata == audience.keepsMacMetadata ? nil : options.keepsMacMetadata
            threads = options.threads
            followsRules = !options.ignoresExclusions
            diskImageFilesystem = format == .dmg ? options.diskImageFilesystem : .hfsPlus
            diskImageApplicationsLink = format == .dmg && options.diskImageApplicationsLink
            diskImageFinderChrome = format == .dmg && options.diskImageFinderChrome
        }

        /// Everything the preset says. What `format` can't do goes the way it always does
        /// (`reconcileCapabilities`), and `conflicts` says what that was.
        func apply(to options: inout PackOptions) {
            options.audience = audience
            options.format = format
            options.hasCustomFormat = !audience.formats.contains(format)
            options.usesPassword = asksForPassword
            options.level = format.isCompressed ? level : .store
            applyDetails(to: &options)
        }

        /// More Options' part of it, for a job whose format, purpose and password stay as they are.
        /// The level is the caller's: a TAR's says nothing about a ZIP's.
        func applyDetails(to options: inout PackOptions) {
            options.encryptFilenames = encryptsFileNames
            options.split = .stored(splitBytes)
            options.partCount = partCount
            options.verify = verifies
            options.includeMacHelperFiles = includesMacHelperFiles
            options.keepsMacMetadata = keepsMacMetadata
            // Made on a Mac with more cores, it uses all of this one's.
            options.threads = threads.map { min($0, max(1, ProcessInfo.processInfo.activeProcessorCount)) }
            options.ignoresExclusions = !followsRules
            options.diskImageFilesystem = diskImageFilesystem
            options.diskImageApplicationsLink = diskImageApplicationsLink
            options.diskImageFinderChrome = diskImageFinderChrome
            options.reconcileCapabilities()
        }

        /// Something saved that `format` can't do. Stow never saves one; a preset can still hold one
        /// if a later version changes what a format allows, and dropping a wanted password unsaid
        /// would be the worst way to find out.
        enum Conflict: Hashable, Sendable { case password, split, macMetadata, diskImage }

        var conflicts: [Conflict] {
            var conflicts: [Conflict] = []
            if asksForPassword, !format.supportsPassword { conflicts.append(.password) }
            if (splitBytes > 0 && !format.supportsSplit) || (partCount != nil && !format.supportsPartCount) { conflicts.append(.split) }
            if keepsMacMetadata == true, format != .zip { conflicts.append(.macMetadata) }
            if format != .dmg, diskImageFilesystem != .hfsPlus || diskImageApplicationsLink || diskImageFinderChrome {
                conflicts.append(.diskImage)
            }
            return conflicts
        }

        /// Values no version of Stow writes.
        fileprivate var isValid: Bool {
            let split = splitBytes == 0 || SplitSize.custom(splitBytes) != nil
            let parts = partCount.map { SplitArchive.partCountRange.contains($0) && splitBytes == 0 } ?? true
            return split && parts && threads.map { (1...1_024).contains($0) } ?? true
        }
    }
}

// MARK: - The list

/// People's presets, in the order they were made. Its own `UserDefaults` value: whatever happens to
/// it, the other settings aren't touched, and they aren't moved into it either.
nonisolated struct PackPresets: Equatable, Sendable {
    enum Problem: Error, Equatable, Sendable {
        case noName, nameTooLong, nameCharacters, nameTaken, tooMany
        case template(PackNameTemplate.Problem)
        /// Deleted since.
        case missing
        /// What's saved can't be read, so nothing is written over it.
        case unreadable
    }

    static let maximumPresets = 50
    static let maximumNameLength = 60

    private(set) var presets: [PackPreset] = []
    /// What's saved, when it's damaged or from a newer Stow. It's kept as it is until someone starts
    /// a new list; until then there are no presets and none can be added.
    private var unreadable: String?

    var isReadable: Bool { unreadable == nil }
    var isEmpty: Bool { presets.isEmpty }

    subscript(id: PackPreset.ID) -> PackPreset? { presets.first { $0.id == id } }

    /// The name a preset is saved with, without the spaces around it.
    static func name(from text: String) throws(Problem) -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .noName }
        guard name.count <= maximumNameLength, name.utf8.count <= maximumNameLength * 8 else { throw .nameTooLong }
        guard !name.unicodeScalars.contains(where: {
            [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }) else { throw .nameCharacters }
        return name
    }

    /// Adds `preset`, or puts it in the place of the one with its identity.
    @discardableResult
    mutating func save(_ preset: PackPreset) throws(Problem) -> PackPreset {
        guard isReadable else { throw .unreadable }
        let preset = try checked(preset)
        if let index = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[index] = preset
        } else {
            guard presets.count < Self.maximumPresets else { throw .tooMany }
            presets.append(preset)
        }
        return preset
    }

    /// Update Preset: a job's choices replace the saved ones. Its name and template stay.
    @discardableResult
    mutating func update(_ id: PackPreset.ID, settings: PackPreset.Settings, destination: PackPreset.Destination?,
                         passwordReference: String?) throws(Problem) -> PackPreset {
        guard isReadable else { throw .unreadable }
        guard let index = presets.firstIndex(where: { $0.id == id }) else { throw .missing }
        presets[index].settings = settings
        presets[index].destination = destination
        presets[index].passwordReference = settings.asksForPassword ? passwordReference : nil
        return presets[index]
    }

    /// A copy under the next free name, right after the original.
    @discardableResult
    mutating func duplicate(_ id: PackPreset.ID) throws(Problem) -> PackPreset {
        guard isReadable else { throw .unreadable }
        guard let index = presets.firstIndex(where: { $0.id == id }) else { throw .missing }
        guard presets.count < Self.maximumPresets else { throw .tooMany }
        var copy = presets[index]
        copy.id = UUID().uuidString
        copy.name = availableName(basedOn: copy.name)
        presets.insert(copy, at: index + 1)
        return copy
    }

    mutating func remove(_ id: PackPreset.ID) {
        presets.removeAll { $0.id == id }
    }

    /// "Client", then "Client 2", "Client 3", …
    func availableName(basedOn name: String) -> String {
        for attempt in 1... {
            let number = attempt == 1 ? "" : " \(attempt)"
            let candidate = String(name.prefix(Self.maximumNameLength - number.count)) + number
            if !isTaken(candidate) { return candidate }
        }
        return name
    }

    private func isTaken(_ name: String, except id: PackPreset.ID? = nil) -> Bool {
        presets.contains { $0.id != id && $0.name.lowercased() == name.lowercased() }
    }

    private func checked(_ preset: PackPreset) throws(Problem) -> PackPreset {
        var preset = preset
        preset.name = try Self.name(from: preset.name)
        guard !isTaken(preset.name, except: preset.id) else { throw .nameTaken }
        if let text = preset.nameTemplate {
            do { preset.nameTemplate = try PackNameTemplate(text).text } catch { throw .template(error) }
        }
        // Nothing else gets in here, whatever it was taken for.
        if !preset.settings.asksForPassword || preset.passwordReference.map(ArchivePasswordEntry.isReference) == false {
            preset.passwordReference = nil
        }
        return preset
    }
}

// MARK: - Saving

nonisolated extension PackPresets {
    /// `UserDefaults` key; the value is `encoded`. Absent or empty means no presets.
    static let key = "PackPresets"
    /// Raised when a preset can say something an older Stow would misread.
    static let version = 1

    private struct Envelope: Codable {
        var version: Int
        var presets: [PackPreset]
    }

    /// `{"presets":[{"id":…,"name":…,"settings":{…}}],"version":1}`, or nothing without presets.
    var encoded: String {
        if let unreadable { return unreadable }
        guard !presets.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(Envelope(version: Self.version, presets: presets)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// All of the saved presets or, when any of it can't be trusted, none (`isReadable`).
    init(encoded: String) {
        guard !encoded.isEmpty else { return }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(encoded.utf8)),
              envelope.version == Self.version, envelope.presets.count <= Self.maximumPresets else {
            unreadable = encoded
            return
        }
        var list = PackPresets()
        for preset in envelope.presets {
            guard !preset.id.isEmpty, list[preset.id] == nil, preset.settings.isValid,
                  (try? list.save(preset)) == preset else {
                unreadable = encoded
                return
            }
        }
        self = list
    }

    static func load(from store: UserDefaults = .standard) -> PackPresets {
        PackPresets(encoded: store.string(forKey: key) ?? "")
    }

    /// Changes the list as it's saved now, not as some window last saw it.
    @discardableResult
    static func edit<Result>(in store: UserDefaults = .standard,
                             _ change: (inout PackPresets) throws(Problem) -> Result) throws(Problem) -> Result {
        var presets = load(from: store)
        let result = try change(&presets)
        guard presets.isReadable else { throw .unreadable }
        store.set(presets.encoded, forKey: key)
        return result
    }
}

// MARK: - For other parts of Stow

nonisolated extension PackPresets {
    /// All that a menu outside the Pack window needs to offer a preset, and all it's given: no
    /// settings and no folder, only whether something will be asked. `id` is what it asks for again (#451).
    var summaries: [FinderMenuChoice] { presets.map { FinderMenuChoice(id: $0.id, name: $0.name, asksNothing: $0.asksNothing) } }

    static func summaries(in store: UserDefaults = .standard) -> [FinderMenuChoice] { load(from: store).summaries }

    /// A preset's folder with a bookmark that works again, or where it is now. That's no change to the preset,
    /// so nobody is asked, and one that has another folder by now keeps that.
    static func renewFolder(of id: PackPreset.ID, from old: PackPreset.Destination, to renewed: PackPreset.Destination,
                            in store: UserDefaults = .standard) {
        _ = try? edit(in: store) { presets throws(Problem) in
            guard var saved = presets[id], saved.destination == old else { return }
            saved.destination = renewed
            try presets.save(saved)
        }
    }

    /// The preset as it's saved now; nil once it's deleted.
    static func preset(_ id: PackPreset.ID, in store: UserDefaults = .standard) -> PackPreset? {
        load(from: store)[id]
    }
}
