import Foundation

/// A file, folder or link to pack. `path` starts with the name of the item people chose.
nonisolated struct PackFile: Hashable, Sendable {
    var path: String
    var size: Int64
    var isFolder = false
    var isLink = false
    /// Nil for sample data: there is nothing on disk to pack.
    var source: URL?
    /// Named like Finder's "._" files but not one of them (`AppleDouble.isLookalike`).
    var isAppleDoubleLookalike = false
    /// What it was when it was added to an archive people are still working on (#565). Nil when nobody was
    /// shown it one by one: the Pack window and Quick Compress take files as they are when they pack them.
    var revision: InputRevision?
    /// A folder made in the new archive (#564): `source` is an empty one of Stow's own, not anybody's original.
    var isMade = false
}

/// What people asked to pack: the items they chose, and everything inside them.
nonisolated struct PackRequest: Identifiable, Sendable {
    let id = UUID()
    var files: [PackFile] { didSet { prepared = nil } }
    /// What the Pack window starts with, if it was worked out before the window opened (`preparing(for:)`).
    private(set) var prepared: PackContents?
    /// Names of the chosen items, as they appear at the top of the archive.
    var roots: [String]
    /// Where the chosen items live; the default place to save the archive. Nil for items from
    /// several folders with no remembered choice (`GatherDestination`): Save Here asks.
    var directory: URL?
    /// The chosen items on disk, so a Save Here choice for a mix can be remembered.
    var origins: [URL] = []
    /// What a root is called on disk, for one that got a number because another has its name.
    var originalNames: [String: String] = [:]
    var suggestedNameOverride: String?
    var cleanupDirectory: URL?
    /// When true, `cleanupDirectory` is removed only after a successful pack (Tray temporary
    /// groups, #179). Extract-and-repack keeps the default (also remove on cancel/failure).
    var cleanupOnlyOnSuccess = false
    /// The folder Stow made only for this, which goes however it ends.
    var temporarySource: URL? { cleanupOnlyOnSuccess ? nil : cleanupDirectory }
    var initialFormat: PackFormat?
    /// The preset picked before the Pack window opened, in Finder's menu (#451).
    var preset: PackPreset.ID?
    /// Asked for in Finder while Stow had no window. Cancel takes the window away again (#572).
    var opensWindow = false
    /// The rules as they were when the items were read (#446). Editing them later changes nothing here.
    var exclusions = PackExclusions()
    /// What those rules left out of `files`, by path.
    var leftOut: [LeftOut] = []
    /// What to know about the files before they're packed: some didn't come out of the archive they were in.
    var notes: [PackReport.Note] = []

    struct LeftOut: Hashable, Sendable {
        /// A folder stands for everything in it, which nobody has looked at.
        var file: PackFile
        var rule: PackExclusions.Rule
    }

    /// Sample files: roots are their top-level names.
    init(files: [PackFile]) {
        self.files = files
        var seen = Set<String>()
        roots = files.compactMap { PathParts.first(of: $0.path).map(String.init) }.filter { seen.insert($0).inserted }
    }

    init(files: [PackFile], roots: [String], directory: URL?) {
        self.files = files
        self.roots = roots
        self.directory = directory
    }

    var isSample: Bool { files.allSatisfy { $0.source == nil } }

    /// "Project" for one folder, "Report" for one file. For several what their names share, otherwise "Archive"
    /// (as Archive Utility does).
    var suggestedName: String {
        if let suggestedNameOverride { return suggestedNameOverride }
        guard roots.count == 1, let root = roots.first else { return Self.sharedName(of: roots) ?? "Archive" }
        let isFolder = files.first { $0.path == root }?.isFolder ?? files.contains { $0.path != root && PathParts.contains($0.path, in: root) }
        let stem = (root as NSString).deletingPathExtension
        return isFolder || stem.isEmpty ? root : stem
    }

    /// What `{name}` stands for in one archive's name (#448): as `suggestedName`, but a file loses
    /// all of a compound extension.
    var sourceName: String {
        guard suggestedNameOverride == nil, roots.count == 1, let root = roots.first, suggestedName != root else { return suggestedName }
        return Self.stem(of: root, isFolder: false)
    }

    /// What separate packing names each input's archive, in order, without building the reports.
    /// These are the ideal stems. The Pack sheet uses `separateNames(audience:format:)` so a known
    /// folder can show the uniquified name publication will actually write.
    func separateNames(audience: Audience, naming: PackNaming = .plain) -> [String] {
        roots.map { root in
            let sourceName = originalNames[root] ?? root
            let folder = files.first { $0.path == root }?.isFolder == true
            return Self.separateName(sourceName, isFolder: folder, audience: audience, naming: naming)
        }
    }

    /// Stems for the separate-output Save as summary. When `directory` is already known, each stem
    /// is the one `ArchiveCreation.place` publishes for `format` (`portableNames`): an existing
    /// `Report.zip` is listed as `Report 2`, and earlier items in this batch reserve their names.
    /// With no directory yet, these are the ideal stems; the folder is chosen after the sheet closes.
    /// `folder` is where a preset saves them (#448), instead of beside the items.
    func separateNames(audience: Audience, format: PackFormat, naming: PackNaming = .plain, in folder: URL? = nil) -> [String] {
        let ideals = separateNames(audience: audience, naming: naming)
        guard let directory = folder ?? directory else { return ideals }
        var reserved: [String] = []
        return ideals.map { ideal in
            let stem = ArchiveCreation.portableStem(named: ideal, format: format, in: directory, reserved: reserved)
            reserved.append(stem + "." + format.fileExtension)
            return stem
        }
    }

    /// Each top-level input keeps its own tree and gets its own compatibility pass.
    func separateReports(options: PackOptions, password: String, overrides: [String: String],
                         naming: PackNaming = .plain) -> [(String, PackReport)] {
        func root(of path: String) -> String { PathParts.first(of: path).map(String.init) ?? "" }
        let grouped = Dictionary(grouping: files) { root(of: $0.path) }
        let groupedLeftOut = Dictionary(grouping: leftOut) { root(of: $0.file.path) }
        return roots.map { root in
            let group = grouped[root] ?? []
            let sourceName = originalNames[root] ?? root
            let folder = group.first { $0.path == root }?.isFolder == true
            let name = Self.separateName(sourceName, isFolder: folder, audience: options.audience, naming: naming)
            // Gathering numbers repeated names so the combined report can tell them apart.
            // Separate archives can restore each input's original name inside its own tree.
            var localOverrides = overrides
            if sourceName != root, localOverrides[root] == nil { localOverrides[root] = sourceName }
            return (name, Compatibility.report(for: group, leftOut: groupedLeftOut[root] ?? [], options: options,
                                               password: password, overrides: localOverrides))
        }
    }

    /// The same request with what the Pack window shows first. With 100,000 files that's worked out beside the window.
    @concurrent
    func preparing(for options: PackOptions) async -> PackRequest {
        var request = self
        request.prepared = PackContents(of: files, leftOut: leftOut, rules: .init(options))
        return request
    }

    /// Everything as one archive.
    func report(options: PackOptions, password: String = "", overrides: [String: String] = [:]) -> PackReport {
        Compatibility.report(on: contents(.init(options), overrides: overrides), of: self, options: options, password: password)
    }

    func contents(_ rules: PackContents.Rules, overrides: [String: String] = [:]) -> PackContents {
        if overrides.isEmpty, let prepared, prepared.rules == rules { return prepared }
        return PackContents(of: files, leftOut: leftOut, rules: rules, overrides: overrides)
    }

    /// "Project" for "Project-01.txt" and "Project-02.txt" (#566), nil for names that have no clear start in common:
    /// either only numbers follow it, or it's at least half of each name. It ends where a word does.
    static func sharedName(of names: [String]) -> String? {
        guard names.count > 1, names.count <= 10_000 else { return nil }
        let stems = names.map { Array(stem(of: $0, isFolder: false)) }
        var shared = stems[0][...]
        for stem in stems.dropFirst() {
            shared = shared[..<zip(shared, stem).prefix { $0 == $1 }.count]
            if shared.isEmpty { return nil }
        }
        // Not within a number or a word: "Project-0", "Holiday B".
        func isCut(_ kind: (Character) -> Bool) -> Bool {
            shared.last.map(kind) == true && stems.contains { $0.count > shared.count && kind($0[shared.count]) }
        }
        while isCut(\.isNumber) { shared.removeLast() }
        if isCut(\.isLetter) { while shared.last?.isLetter == true { shared.removeLast() } }
        let isSeries = stems.allSatisfy { !$0[shared.count...].contains(where: \.isLetter) }
        func isFiller(_ character: Character) -> Bool { !character.isLetter && !character.isNumber }
        while shared.last.map(isFiller) == true { shared.removeLast() }
        while shared.first.map(isFiller) == true { shared.removeFirst() }
        // Two characters say something in Chinese, hardly in English.
        guard shared.contains(where: \.isLetter), shared.count >= (shared.allSatisfy(\.isASCII) ? 3 : 2),
              isSeries || stems.allSatisfy({ shared.count * 2 >= $0.count }) else { return nil }
        return String(shared)
    }

    /// An item's name without its extension, compound ones included. A folder's is all name.
    private static func stem(of sourceName: String, isFolder: Bool) -> String {
        if isFolder { return sourceName }
        let compounds = PackFormat.allCases.map(\.fileExtension).filter { $0.contains(".") } + ["tar.lz", "tar.lzma", "tar.Z"]
        let stem = if let compound = compounds.first(where: { sourceName.lowercased().hasSuffix("." + $0.lowercased()) }) {
            String(sourceName.dropLast(compound.count + 1))
        } else {
            (sourceName as NSString).deletingPathExtension
        }
        return stem.isEmpty ? sourceName : stem
    }

    static func separateName(_ sourceName: String, isFolder: Bool, audience: Audience, naming: PackNaming = .plain) -> String {
        let stem = stem(of: sourceName, isFolder: isFolder)
        let safe = Compatibility.archiveName(naming.name(for: stem) ?? stem, for: audience)
        let clean = safe.replacingOccurrences(of: "[\\p{Cc}]", with: "-", options: .regularExpression)
        // Leave room for the compound extension, split part and collision number.
        return SevenZip.safeName(clean.truncated(toBytes: PackNameTemplate.maximumBytes))
    }

    /// Walks the chosen items (without following links). Two items with the same name get numbered.
    /// `exclusions` is the caller's snapshot of the rules (#446); the folders they leave out aren't
    /// opened. `groups` are folders whose items were picked one by one, as in the Tray.
    @concurrent
    static func gather(_ urls: [URL], exclusions: PackExclusions, groups: [URL] = []) async throws(CancellationError) -> PackRequest {
        try read(urls, exclusions: exclusions, groups: groups, remembered: GatherDestination.remembered())
    }

    /// `gather` for a caller that isn't a task: never cancelled.
    static func collect(_ urls: [URL], exclusions: PackExclusions = PackExclusions(), groups: [URL] = [],
                        remembered: URL? = GatherDestination.remembered()) -> PackRequest {
        // Reading stops only for a cancelled task, whose request nobody waits for.
        (try? read(urls, exclusions: exclusions, groups: groups, remembered: remembered))
            ?? PackRequest(files: [], roots: [], directory: nil)
    }

    /// The same items with nothing left out. Only now are the folders the rules passed over read.
    @concurrent
    func includingLeftOut() async throws(CancellationError) -> PackRequest {
        var request = self
        request.leftOut = []
        request.prepared = nil
        for item in leftOut {
            request.files.append(item.file)
            guard item.file.isFolder, let source = item.file.source else { continue }
            var walk = PackExclusionWalk(.init(PackExclusions()), root: source)
            try Self.read(source, as: item.file.path, walk: &walk, into: &request)
        }
        return request
    }

    private static func read(_ urls: [URL], exclusions: PackExclusions, groups: [URL],
                             remembered: URL?) throws(CancellationError) -> PackRequest {
        let matcher = PackExclusions.Matcher(exclusions)
        let groups = Set(groups.map(\.standardizedFileURL.path))
        var request = PackRequest(files: [], roots: [], directory: GatherDestination.suggestion(for: urls, remembered: remembered))
        request.origins = urls
        request.exclusions = exclusions
        var taken = Set<String>()
        for url in urls {
            var name = url.lastPathComponent
            var attempt = 1
            while !taken.insert(PathParts.diskKey(name)).inserted {
                attempt += 1
                name = PathParts.numbered(url.lastPathComponent, attempt, isFolder: Placement.isPlainFolder(url))
            }
            request.roots.append(name)
            if attempt > 1 { request.originalNames[name] = url.lastPathComponent }
            let root = file(at: url, path: name)
            request.files.append(root)
            guard root.isFolder else { continue }
            var walk = PackExclusionWalk(matcher, root: url, choseChildren: groups.contains(url.standardizedFileURL.path))
            let first = request.files.count
            try read(url, as: name, walk: &walk, into: &request)
            // The report sorts them all, which is quick once these are, and the Pack window waits for it.
            request.files[first...].sort { $0.path < $1.path }
        }
        request.leftOut.sort { $0.file.path < $1.file.path }
        return request
    }

    /// Reads what's inside one folder, leaving out what `walk` says.
    private static func read(_ folder: URL, as name: String, walk: inout PackExclusionWalk,
                             into request: inout PackRequest) throws(CancellationError) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var unlisted: [URL] = []
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, errorHandler: { url, _ in
            unlisted.append(url)
            return true
        }) else { return }
        /// Whether the item goes in.
        func add(_ file: PackFile, level: Int) -> Bool {
            if let rule = walk.rule(for: file, level: level) {
                request.leftOut.append(.init(file: file, rule: rule))
                return false
            }
            request.files.append(file)
            return true
        }
        func addLookalikes(in folder: URL, path: String, level: Int) {
            for item in AppleDouble.lookalikeFiles(in: folder) {
                _ = add(file(at: item, path: path + "/" + item.lastPathComponent), level: level)
            }
        }
        addLookalikes(in: folder, path: name, level: 1)
        for case let child as URL in walker {
            if Task.isCancelled { throw CancellationError() }
            // By its place in the walk: a folder in /tmp or /var is also in /private, and a broken link
            // keeps the longer of the two paths.
            let relative = child.pathComponents.suffix(walker.level).joined(separator: "/")
            let file = file(at: child, path: name + "/" + relative)
            // A disk's own Trash and index, which the system lets nobody read, are nothing to pack. A file with
            // such a name, which keeps macOS from making the folder, is: it's like any other.
            if file.isFolder, MacHelperFiles.isVolumeBookkeeping(child.lastPathComponent),
               !TreeStream.isReadable(child.path, folder: true) {
                walker.skipDescendants()
                continue
            }
            let goesIn = add(file, level: walker.level)
            guard file.isFolder else { continue }
            if goesIn { addLookalikes(in: child, path: file.path, level: walker.level + 1) } else { walker.skipDescendants() }
        }
        // An item whose path is longer than macOS takes. A folder that was listed, but can't be opened, is told
        // when it's packed.
        for url in unlisted {
            var info = stat()
            guard lstat(url.path, &info) != 0 else { continue }
            let relative = PathParts.path(of: url.path, inside: folder.path) ?? url.lastPathComponent
            _ = add(PackFile(path: name + "/" + relative, size: 0, source: url), level: PathParts.names(in: relative).count)
        }
    }

    /// Archive edits accept a source tree only when every item can be staged.
    static func collectForEditing(_ url: URL, named name: String) -> [PackFile]? {
        func readableFile(at url: URL, path: String) -> PackFile? {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]) else { return nil }
            // Before anything else is read, so that a change meanwhile shows.
            let revision = InputRevision(at: url.path)
            var entry = file(at: url, path: path)
            entry.revision = revision
            if entry.isLink {
                guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil else { return nil }
            } else if entry.isFolder {
                guard access(url.path, R_OK | X_OK) == 0 else { return nil }
            } else {
                guard values.isRegularFile == true, access(url.path, R_OK) == 0 else { return nil }
            }
            return entry
        }

        guard let root = readableFile(at: url, path: name) else { return nil }
        guard root.isFolder else { return [root] }
        var failed = false
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, errorHandler: { _, _ in
            failed = true
            return false
        }) else { return nil }
        var files = [root]
        func addLookalikes(in folder: URL, path: String) -> Bool {
            for item in AppleDouble.lookalikeFiles(in: folder) {
                guard let entry = readableFile(at: item, path: path + "/" + item.lastPathComponent) else { return false }
                files.append(entry)
            }
            return true
        }
        guard addLookalikes(in: url, path: name) else { return nil }
        for case let child as URL in walker {
            let path = child.pathComponents.suffix(walker.level).joined(separator: "/")
            guard let entry = readableFile(at: child, path: name + "/" + path) else { return nil }
            files.append(entry)
            // A link isn't followed anyway, and `skipDescendants` after one skips the next folder.
            if entry.isFolder, !addLookalikes(in: child, path: entry.path) { return nil }
        }
        return failed ? nil : files
    }

    /// What can't be looked at stays on the list, as a file: then packing stops and names it.
    private static func file(at url: URL, path: String) -> PackFile {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]) else {
            return PackFile(path: path, size: 0, source: url)
        }
        let isLink = values.isSymbolicLink ?? false
        return PackFile(path: path, size: Int64(values.fileSize ?? 0), isFolder: !isLink && (values.isDirectory ?? false),
                        isLink: isLink, source: url, isAppleDoubleLookalike: AppleDouble.isLookalike(url))
    }
}

nonisolated enum Audience: String, Codable, CaseIterable, Identifiable, Sendable {
    case general, windows, mac, linux, web
    var id: Self { self }

    var phrase: String {
        switch self {
        case .general: String(localized: "general sharing")
        case .windows: String(localized: "Windows PCs")
        case .mac: String(localized: "Macs")
        case .linux: String(localized: "Linux & servers")
        case .web: String(localized: "uploading to the web")
        }
    }

    var formats: [PackFormat] {
        switch self {
        case .general: [.zip, .sevenZip]
        case .windows: [.zip, .sevenZip]
        case .mac: [.zip, .sevenZip, .dmg]
        case .linux: [.tarXz, .tarGz, .tarZst, .tarBz2, .tar, .zip, .sevenZip]
        case .web: [.zip]
        }
    }

    var dropsMacHelperFiles: Bool { self != .mac }
    /// Windows-safe characters and reserved names.
    var normalizesNames: Bool { self == .general || self == .windows || self == .web }
    /// Precomposed (NFC) names, which is what everything but a Mac expects.
    var composesNames: Bool { self != .mac }
    /// Links stay links. Elsewhere they can't be recreated, so they're left out.
    var keepsLinks: Bool { self == .mac || self == .linux }
    /// Extended attributes travel as AppleDouble files (ZIP).
    var keepsMacMetadata: Bool { self == .mac }
}

/// How large each volume of a split archive should be (#151).
///
/// Presets cover common media limits; any other positive byte count is a custom size
/// (Settings and Pack both persist the raw byte value under `PackVolumeSize`).
nonisolated struct SplitSize: Hashable, Identifiable, Sendable {
    /// Volume size in bytes. Zero means the archive stays one file.
    var rawValue: Int64

    var id: Int64 { rawValue }

    static let none = SplitSize(rawValue: 0)
    static let mb100 = SplitSize(rawValue: 100_000_000)
    static let mb500 = SplitSize(rawValue: 500_000_000)
    static let mb700 = SplitSize(rawValue: 700_000_000)
    static let gb1 = SplitSize(rawValue: 1_000_000_000)
    static let fat32 = SplitSize(rawValue: 4_000_000_000)

    /// Menu and Settings picker choices (presets only). Custom sizes are chosen separately.
    static let allCases: [SplitSize] = [.none, .mb100, .mb500, .mb700, .gb1, .fat32]

    /// Smallest custom volume the engine accepts (1 KB keeps parts usable).
    static let minimumCustomBytes: Int64 = 1_024
    /// Soft upper bound so a typo cannot ask for multi-petabyte volumes.
    static let maximumCustomBytes: Int64 = 100_000_000_000_000

    var isNone: Bool { rawValue == 0 }
    var isPreset: Bool { Self.allCases.contains(self) }
    var isCustom: Bool { rawValue > 0 && !isPreset }

    /// Builds a size from a stored preference. Unknown positive values become custom; ≤0 → none.
    static func stored(_ value: Int64) -> SplitSize {
        guard value > 0 else { return .none }
        return SplitSize(rawValue: value)
    }

    /// Validated custom size, or `nil` when out of range.
    static func custom(_ bytes: Int64) -> SplitSize? {
        guard bytes >= minimumCustomBytes, bytes <= maximumCustomBytes else { return nil }
        return SplitSize(rawValue: bytes)
    }

    /// What the custom part-size field currently holds (#194).
    enum CustomInput: Equatable, Sendable {
        /// Nothing typed yet.
        case empty
        /// Not a number Stow can read, e.g. "abc", or "1,000" where the comma isn't a decimal mark.
        case notANumber
        /// A number, but the size is below 1 KB or above 100 TB.
        case outOfRange
        case size(SplitSize)
    }

    /// Parses a human size such as "250", "1.5", with a unit of MB or GB (decimal).
    static func parseCustom(_ text: String, unit: CustomUnit, locale: Locale = .current) -> SplitSize? {
        if case .size(let size) = readCustom(text, unit: unit, locale: locale) { return size }
        return nil
    }

    /// Reads the custom part-size field, telling "not a number" apart from "out of range".
    static func readCustom(_ text: String, unit: CustomUnit, locale: Locale = .current) -> CustomInput {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard let amount = parseAmount(trimmed, locale: locale) else { return .notANumber }
        let scaled = (amount * Double(unit.bytes)).rounded()
        guard scaled >= Double(minimumCustomBytes), scaled <= Double(maximumCustomBytes),
              let size = custom(Int64(scaled)) else { return .outOfRange }
        return .size(size)
    }

    /// Reads a plain decimal amount.
    ///
    /// Full-width digits and punctuation (an East Asian input method in full-width mode) are
    /// folded to ASCII first. A `.` decimal point is always accepted, so what the editor writes
    /// back ("1.5") reads the same in every language. A `,` is accepted as the decimal mark only
    /// when it is the locale's decimal separator ("1,5" in German or French). Grouping marks,
    /// exponents, signs and other number spellings are rejected rather than guessed at, so
    /// "1,000" under English is not a number instead of silently becoming 1.
    static func parseAmount(_ text: String, locale: Locale = .current) -> Double? {
        var folded = text.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if locale.decimalSeparator == ",", !folded.contains("."),
           folded.filter({ $0 == "," }).count == 1 {
            folded = folded.replacingOccurrences(of: ",", with: ".")
        }
        let parts = folded.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              parts.contains(where: { !$0.isEmpty }),
              let amount = Double(folded), amount.isFinite, amount >= 0 else { return nil }
        return amount
    }

    /// What the custom-size editor starts from, in the unit it reads best in and exactly the same
    /// bytes when parsed back: "1.5" GB, "250" MB, "0.5" MB. Nothing for one file.
    var editableAmount: (text: String, unit: CustomUnit) {
        guard rawValue > 0 else { return ("", .megabyte) }
        let gb = CustomUnit.gigabyte.bytes, mb = CustomUnit.megabyte.bytes
        if rawValue >= gb, rawValue % (gb / 100) == 0 {
            return (Self.plainDecimal(rawValue, per: gb), .gigabyte)
        }
        // A megabyte is a million bytes, so six decimals say any size exactly ("1.234567").
        return (Self.plainDecimal(rawValue, per: mb, digits: 6), .megabyte)
    }

    /// "1.5", not "1.50" or "1,5": what `parseCustom` reads back in every language.
    private static func plainDecimal(_ bytes: Int64, per unit: Int64, digits: Int = 3) -> String {
        let whole = bytes / unit
        var scale: Int64 = 1
        for _ in 0..<digits { scale *= 10 }
        var fraction = String(format: "%0\(digits)lld", (bytes % unit) * scale / unit)
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return fraction.isEmpty ? String(whole) : "\(whole).\(fraction)"
    }

    /// Parts these bytes need at this size: the estimate the sheet, its report and the editor share.
    func parts(for bytes: Int64) -> Int {
        guard rawValue > 0 else { return 1 }
        return max(1, Int((bytes + rawValue - 1) / rawValue))
    }

    enum CustomUnit: String, CaseIterable, Identifiable, Sendable {
        case megabyte, gigabyte
        var id: Self { self }
        var bytes: Int64 {
            switch self {
            case .megabyte: 1_000_000
            case .gigabyte: 1_000_000_000
            }
        }
        var symbol: String {
            switch self {
            case .megabyte: "MB"
            case .gigabyte: "GB"
            }
        }
    }

    var phrase: String {
        switch rawValue {
        case 0: String(localized: "as one file")
        case 100_000_000: String(localized: "in 100 MB parts")
        case 500_000_000: String(localized: "in 500 MB parts")
        case 700_000_000: String(localized: "in 700 MB parts")
        case 1_000_000_000: String(localized: "in 1 GB parts")
        case 4_000_000_000: String(localized: "in 4 GB parts")
        default:
            String(localized: "in \(Self.formatBytes(rawValue)) parts")
        }
    }

    /// Compact decimal label for custom sizes ("250 MB", "1.5 GB").
    static func formatBytes(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 {
            let gb = Double(bytes) / 1_000_000_000
            if gb == floor(gb) { return String(format: "%.0f GB", gb) }
            return String(format: "%g GB", (gb * 100).rounded() / 100)
        }
        let mb = Double(bytes) / 1_000_000
        if mb == floor(mb) { return String(format: "%.0f MB", mb) }
        return String(format: "%g MB", (mb * 100).rounded() / 100)
    }
}

nonisolated extension PackFormat {
    var displayName: String {
        switch self {
        case .zip: "ZIP"
        case .sevenZip: "7Z"
        case .tar: "TAR"
        case .tarGz: "TAR.GZ"
        case .tarBz2: "TAR.BZ2"
        case .tarXz: "TAR.XZ"
        case .tarZst: "TAR.ZST"
        case .dmg: "DMG"
        }
    }
}

nonisolated extension CompressionLevel {
    var title: String {
        switch self {
        case .store: String(localized: "Store")
        case .fastest: String(localized: "Fastest")
        case .fast: String(localized: "Fast")
        case .balanced: String(localized: "Balanced")
        case .maximum: String(localized: "Maximum")
        case .smallest: String(localized: "Smallest")
        }
    }

    var detail: String {
        switch self {
        case .store: String(localized: "No compression — quickest, largest.")
        case .fastest: String(localized: "Light compression, very quick.")
        case .fast: String(localized: "Good compression, quick.")
        case .balanced: String(localized: "Smaller files at a good speed.")
        case .maximum: String(localized: "Smaller still, noticeably slower.")
        case .smallest: String(localized: "Smallest files, slowest.")
        }
    }

    /// Packed size relative to Balanced, for estimates.
    var sizeFactor: Double {
        switch self {
        case .store: 1
        case .fastest: 1.1
        case .fast: 1.04
        case .balanced: 1
        case .maximum: 0.97
        case .smallest: 0.95
        }
    }
}

nonisolated struct PackOptions: Equatable, Sendable {
    var audience: Audience = .windows
    var format: PackFormat = .zip
    /// An explicit advanced choice survives purpose changes; recommendations are not restrictions.
    var hasCustomFormat = false
    var usesPassword = false
    /// Not every password can lock a ZIP.
    func canUse(_ password: String) -> Bool {
        !usesPassword || format != .zip || SevenZip.canLockZIP(with: password)
    }
    var split: SplitSize = .none
    /// ZIP and 7Z (#322): this many nearly equal parts, cut once the archive is made. Set, it
    /// replaces `split`; a per-job choice, never a remembered default.
    var partCount: Int? = nil
    var level: CompressionLevel = .balanced
    var verify = false
    /// DMG only (#77). HFS+ hybrid by default; APFS when the system allows.
    var diskImageFilesystem: DiskImageFilesystem = .hfsPlus
    /// DMG only (#77). Adds an Applications → /Applications shortcut.
    var diskImageApplicationsLink = false
    /// DMG only (#85). Writes Finder layout into staging without mounting.
    var diskImageFinderChrome = false

    /// The rules these options were read with (#446), for a job without a Pack window (Quick
    /// Compress). A request that's already been gathered carries its own.
    var exclusions = PackExclusions()
    /// Takes everything into this one archive, whatever the rules say.
    var ignoresExclusions = false
    /// Per-job Mac helper-file policy (#152). `nil` follows the audience default.
    var includeMacHelperFiles: Bool? = nil
    /// Per-job AppleDouble metadata for ZIP (#152). `nil` follows the audience default.
    var keepsMacMetadata: Bool? = nil
    /// 7Z + password: encrypt the file list (`-mhe`). Default on; ignored for other formats.
    var encryptFilenames = true
    /// Per-job compression thread cap (#152). `nil` uses Settings › PackCPUCores.
    var threads: Int? = nil

    /// Bytes to store as this ZIP's archive comment (#395), or nil when the format isn't ZIP or
    /// `text` is blank. The text is the plain comment Archive Info shows and copies.
    func storedZipComment(_ text: String) -> Data? {
        guard format == .zip else { return nil }
        return ZipComment.encoded(ArchiveComment.plain(text))
    }

    /// Effective helper-drop policy for this job.
    var dropsMacHelperFiles: Bool {
        if let includeMacHelperFiles { return !includeMacHelperFiles }
        return audience.dropsMacHelperFiles
    }

    /// Effective ZIP AppleDouble policy for this job (only meaningful for ZIP).
    var effectiveKeepsMacMetadata: Bool {
        let wants = keepsMacMetadata ?? audience.keepsMacMetadata
        return wants && format == .zip
    }

    /// The Mac support files checkbox (#153). Choosing what the purpose does anyway follows the
    /// purpose again (`nil`), so a later change of purpose brings its own default; only a choice
    /// that differs from the purpose is kept as an override.
    mutating func setIncludesMacHelperFiles(_ include: Bool) {
        includeMacHelperFiles = include == !audience.dropsMacHelperFiles ? nil : include
    }

    /// The Mac metadata checkbox (#153), stored the same way as `setIncludesMacHelperFiles`.
    mutating func setKeepsMacMetadata(_ keeps: Bool) {
        keepsMacMetadata = keeps == audience.keepsMacMetadata ? nil : keeps
    }

    /// Effective thread count for CreateRequest (`nil` = all cores / engine default).
    /// Pass `PackPreferences.threads` (or a test double) as `global` — that preference is MainActor-isolated.
    func effectiveThreads(global: Int?) -> Int? {
        guard let threads else { return global }
        let cap = max(1, ProcessInfo.processInfo.activeProcessorCount)
        return min(max(1, threads), cap)
    }

    /// Restores purpose-driven defaults for the current audience/format without clearing format itself.
    /// Reads remembered Pack/Settings defaults on the main actor.
    @MainActor
    mutating func resetToPurposeDefaults() {
        includeMacHelperFiles = nil
        keepsMacMetadata = nil
        encryptFilenames = true
        threads = nil
        ignoresExclusions = false
        level = format.isCompressed ? PackPreferences.level(for: audience) : .store
        verify = PackPreferences.verify
        split = format.supportsSplit ? SettingsKeys.splitSize() : .none
        partCount = nil
        diskImageFilesystem = .hfsPlus
        diskImageApplicationsLink = false
        diskImageFinderChrome = false
    }

    /// A part size from the menu or the size editor: the part count gives way.
    mutating func setSplit(_ size: SplitSize) {
        split = size
        partCount = nil
    }

    /// A number of parts from its editor (#322): the part size gives way.
    mutating func setPartCount(_ count: Int) {
        guard format.supportsPartCount, SplitArchive.partCountRange.contains(count) else { return }
        partCount = count
        split = .none
    }

    /// The sentence's last words: "as one file", "in 700 MB parts", "in 5 equal parts".
    var splitPhrase: String {
        if let partCount { return String(localized: "in \(partCount) equal parts") }
        return split.phrase
    }

    var isSplit: Bool { partCount != nil || !split.isNone }

    /// About how many parts these items come out in, from the estimate.
    func estimatedParts(for estimated: Int64) -> Int {
        if let partCount { return SplitArchive.partCount(total: estimated, requested: partCount) }
        return split.parts(for: estimated)
    }

    /// Keeps format and password consistent when the audience changes.
    mutating func setAudience(_ newValue: Audience) {
        audience = newValue
        if !hasCustomFormat, !newValue.formats.contains(format) { format = newValue.formats[0] }
        reconcileCapabilities()
    }

    mutating func setFormat(_ newValue: PackFormat) {
        format = newValue
        hasCustomFormat = false
        reconcileCapabilities()
    }

    mutating func setCustomFormat(_ newValue: PackFormat) {
        format = newValue
        hasCustomFormat = true
        reconcileCapabilities()
    }

    /// Clears options the current format cannot honour, without silently turning encryption off.
    mutating func reconcileCapabilities() {
        if !format.supportsPassword { usesPassword = false }
        if !format.supportsSplit { split = .none }
        if !format.supportsPartCount { partCount = nil }
        if format != .dmg {
            diskImageFilesystem = .hfsPlus
            diskImageApplicationsLink = false
            diskImageFinderChrome = false
        }
        if format != .zip { keepsMacMetadata = nil }
        // encryptFilenames is only applied for password-protected 7Z; keep the preference for when
        // people switch back so we never silently downgrade encryption.
    }
}

nonisolated struct PackReport: Equatable, Sendable {
    /// An item whose own name changes. `path` is where it sits in the original tree.
    struct Rename: Equatable, Identifiable, Sendable {
        let path: String
        let from: String
        /// What Stow would choose; `to` differs when people edited it (or it was numbered).
        let suggested: String
        let to: String
        var id: String { path }
    }

    enum Tone: Sendable { case fine, info, caution }
    struct Note: Equatable, Sendable {
        let tone: Tone
        let title: String
        let detail: String
    }

    /// Everything that goes in, under its archive path.
    var included: [PackFile]
    /// Mac helper files left out.
    var excluded: [PackFile]
    /// Links the audience can't recreate.
    var leftOutLinks: [PackFile]
    var renames: [Rename]
    var estimatedSize: Int64
    var parts: Int
    var notes: [Note]
    /// Mac helper files that go in anyway, because More Options kept them (#152).
    var includedMacHelperFiles = 0
    /// What people's own rules left out (#446). None of it is counted or checked anywhere else here.
    var leftOut: [PackRequest.LeftOut] = []
    /// Chosen folders, by their names in the archive, with nothing in them once the rules are applied.
    var emptied: [String] = []

    /// Nothing but empty folders would go in, because of the rules.
    var isEmptiedByRules: Bool { !emptied.isEmpty && emptied.count == included.count }

    /// "“Logs” and “Cache”", for a sentence about them.
    var emptiedNames: String {
        let names = emptied.map { "“\($0)”" }
        guard names.count > 3 else { return names.formatted(.list(type: .and)) }
        let shown = names.prefix(2).joined(separator: String(localized: "list.separator", defaultValue: ", ",
                                                            comment: "Between names in a short list (Chinese uses 、)."))
        return String(localized: "\(shown) and \(names.count - 2) more")
    }

    /// How many items each rule left out, the busiest rule first.
    var leftOutByRule: [(rule: PackExclusions.Rule, files: [PackFile])] {
        var order: [PackExclusions.Rule] = []
        var files: [PackExclusions.Rule: [PackFile]] = [:]
        for item in leftOut {
            if files[item.rule] == nil { order.append(item.rule) }
            files[item.rule, default: []].append(item.file)
        }
        return order.map { ($0, files[$0] ?? []) }
            .enumerated().sorted { ($1.element.1.count, $0.offset) < ($0.element.1.count, $1.offset) }.map(\.element)
    }

    var fileCount: Int { included.count { !$0.isFolder } }
    /// File data to hand over, for progress.
    var totalBytes: Int64 { included.reduce(0) { $0 + ($1.isFolder || $1.isLink ? 0 : $1.size) } }

    /// What to stream to the engine.
    var items: [TreeStream.Item] {
        included.compactMap { file in file.source.map { TreeStream.Item(source: $0, path: file.path, expected: file.revision) } }
    }
}

/// What goes into an archive and what each item is called there: the part of a report that takes long with
/// very many files. It depends on few of the choices.
nonisolated struct PackContents: Equatable, Sendable {
    /// All it depends on, besides the files and the names people typed.
    struct Rules: Hashable, Sendable {
        /// Windows stands for everyone whose names follow its rules.
        let audience: Audience
        let dropsMacHelperFiles: Bool
        /// Linux tells names apart that differ only in capitals. A disk image is made on a disk that
        /// can't, and the files with a Mac's own details go by their names.
        let tellsCapitalsApart: Bool

        init(_ options: PackOptions) {
            audience = options.audience.normalizesNames ? .windows : options.audience
            dropsMacHelperFiles = options.dropsMacHelperFiles
            tellsCapitalsApart = options.audience == .linux && options.format != .dmg && !options.effectiveKeepsMacMetadata
        }
    }

    let rules: Rules
    /// These are the report's.
    private(set) var included: [PackFile] = []
    private(set) var excluded: [PackFile] = []
    private(set) var leftOutLinks: [PackFile] = []
    private(set) var renames: [PackReport.Rename] = []
    private(set) var includedMacHelperFiles = 0
    private(set) var emptied: [String] = []
    /// How many bytes compress how well (`EntryKind.typicalCompressionRatio`).
    private(set) var sizes: [Double: Int64] = [:]

    init(of files: [PackFile], leftOut: [PackRequest.LeftOut] = [], rules: Rules, overrides: [String: String] = [:]) {
        self.rules = rules
        // Told by name, a file someone called "._notes" would pass for Finder's (#446).
        var helpers = HelperFolders(lookalikes: Set(files.lazy.filter(\.isAppleDoubleLookalike).map(\.path)))
        var kept: [PackFile] = []
        kept.reserveCapacity(files.count)
        for file in files {
            let isHelper = helpers.hold(file.path)
            if isHelper, rules.dropsMacHelperFiles {
                if !file.isFolder { excluded.append(file) }
            } else if file.isLink, !rules.audience.keepsLinks {
                leftOutLinks.append(file)
            } else {
                kept.append(file)
                if isHelper, !file.isFolder { includedMacHelperFiles += 1 }
            }
        }

        let emptied = Compatibility.emptied(kept, leftOut: leftOut) // in the order they were chosen

        // Parents before children, so a folder's new name is settled before anything inside it.
        kept.sort { $0.path < $1.path }
        var naming = Naming(rules: rules, overrides: overrides, kept: kept)
        var kinds = Kinds()
        included = kept
        for index in included.indices {
            let file = included[index], path = naming.path(for: file.path, isFolder: file.isFolder)
            if !path.utf8.elementsEqual(file.path.utf8) { included[index].path = path }
            if !file.isFolder, !file.isLink { sizes[kinds.ratio(of: path), default: 0] += file.size }
        }
        self.emptied = emptied.map { naming.path(for: $0, isFolder: true) }
        renames = naming.renames
    }

    /// Which items are Mac-only, or are in a folder that is (`__MACOSX/…`, `.Trashes/…`).
    private struct HelperFolders {
        /// Paths known not to be.
        let lookalikes: Set<String>
        private var folders = ["": false]
        /// The last item's folder: the next one is mostly in the same.
        private var folder = "", isHelper = false

        init(lookalikes: Set<String>) { self.lookalikes = lookalikes }

        mutating func hold(_ path: String) -> Bool {
            if !PathParts.isItem(path, of: folder) {
                folder = PathParts.folder(of: path)
                isHelper = holds(folder: folder)
            }
            return isHelper || isOne(path)
        }

        private mutating func holds(folder: String) -> Bool {
            if let known = folders[folder] { return known }
            let result = holds(folder: PathParts.folder(of: folder)) || isOne(folder)
            folders[folder] = result
            return result
        }

        private func isOne(_ path: String) -> Bool { Compatibility.isMacHelperFile(path) && !lookalikes.contains(path) }
    }

    /// Gives each item its name in the archive: one the audience can have, that nothing else has.
    private struct Naming {
        let rules: Rules
        let overrides: [String: String]
        let kept: [PackFile]
        private(set) var renames: [PackReport.Rename] = []
        /// How the paths of a folder's items begin, in the archive and in `owners`.
        private struct Place {
            var path = "", key = ""
        }
        private var folders = ["": Place()]
        private var folder = "", place = Place()
        /// Who has a path, by its key.
        private var owners: [String: String] = [:]
        private var sources: [String: URL] = [:] // filled once names clash

        init(rules: Rules, overrides: [String: String], kept: [PackFile]) {
            self.rules = rules
            self.overrides = overrides
            self.kept = kept
            owners.reserveCapacity(kept.count)
        }

        private func key(_ name: String) -> String { rules.tellsCapitalsApart ? name : PathParts.diskKey(name) }

        mutating func path(for original: String, isFolder: Bool) -> String {
            if isFolder {
                let path = place(of: original).path
                return String(path[..<path.utf8.index(before: path.endIndex)]) // without the slash
            }
            if !PathParts.isItem(original, of: folder) {
                folder = PathParts.folder(of: original)
                place = place(of: folder)
            }
            return name(original, in: place).path
        }

        private mutating func place(of folder: String) -> Place {
            if let known = folders[folder] { return known }
            var result = name(folder, in: place(of: PathParts.folder(of: folder)))
            result.path += "/"
            result.key += "/"
            folders[folder] = result
            return result
        }

        private mutating func name(_ original: String, in folder: Place) -> Place {
            let name = PathParts.name(of: original), audience = rules.audience
            let suggested = Compatibility.component(name, for: audience)
            let typed = overrides.isEmpty ? nil
                : overrides[original].map { Compatibility.component($0.trimmingCharacters(in: .whitespaces), for: audience) }
            let wanted = typed.flatMap { $0 == "_" ? nil : $0 } ?? suggested
            var candidate = wanted, place = folder.key + key(wanted)
            var attempt = 1
            while let owner = owners[place] {
                if owner == original { return Place(path: folder.path + candidate, key: place) }
                attempt += 1
                if sources.isEmpty { for file in kept { sources[file.path] = file.source } }
                candidate = PathParts.numbered(wanted, attempt, isFolder: sources[original].map(Placement.isPlainFolder) ?? false)
                place = folder.key + key(candidate)
            }
            owners[place] = original
            if candidate != name { // the same letters stored in another way are no new name
                renames.append(.init(path: original, from: name, suggested: suggested, to: candidate))
            }
            return Place(path: folder.path + candidate, key: place)
        }
    }

    /// Looks each extension up once.
    private struct Kinds {
        private var known: [String: Double] = [:]

        mutating func ratio(of path: String) -> Double {
            let name = PathParts.name(of: path), bytes = name.utf8
            // ".gitignore" and "Makefile" go by their whole names.
            guard let dot = bytes.lastIndex(of: UInt8(ascii: ".")), bytes.first != UInt8(ascii: ".") else {
                return EntryKind.infer(fromName: name).typicalCompressionRatio
            }
            let ending = String(name[dot...])
            if let ratio = known[ending] { return ratio }
            let ratio = EntryKind.infer(fromName: name).typicalCompressionRatio
            known[ending] = ratio
            return ratio
        }
    }
}

/// The contents the Pack window last showed. The window asks for its report each time it's drawn, a password
/// being typed included, and with 100,000 files their part of it takes long.
final class LastPackReport {
    private var last: (request: PackRequest.ID, files: Int, overrides: [String: String], contents: PackContents)?

    func report(for request: PackRequest, options: PackOptions, password: String, overrides: [String: String]) -> PackReport {
        let rules = PackContents.Rules(options)
        // The same request has more files once what the rules left out is read.
        if let last, last.request == request.id, last.files == request.files.count, last.overrides == overrides, last.contents.rules == rules {
            return Compatibility.report(on: last.contents, of: request, options: options, password: password)
        }
        let contents = request.contents(rules, overrides: overrides)
        last = (request.id, request.files.count, overrides, contents)
        return Compatibility.report(on: contents, of: request, options: options, password: password)
    }
}

nonisolated enum Compatibility {
    private static let reservedWindowsNames: Set<String> = {
        var names: Set<String> = ["CON", "PRN", "AUX", "NUL"]
        for n in 1...9 { names.insert("COM\(n)"); names.insert("LPT\(n)") }
        return names
    }()

    private static let invalidWindowsCharacters = CharacterSet(charactersIn: "<>:\"\\|?*/")
        .union(CharacterSet(charactersIn: Unicode.Scalar(UInt8(0))...Unicode.Scalar(UInt8(0x1F))))

    /// Finder metadata and AppleDouble files that mean nothing off a Mac.
    static func isMacHelperFile(_ path: String) -> Bool {
        MacHelperFiles.matches(path)
    }

    /// A single path component made safe for Windows, or the same string if it already is.
    static func windowsSafeComponent(_ component: String) -> String {
        if isPlainlySafe(component) { return component }
        var name = component.precomposedStringWithCanonicalMapping
        name = String(name.unicodeScalars.map { invalidWindowsCharacters.contains($0) ? "-" : Character($0) })

        while let last = name.last, last == "." || last == " " { name.removeLast() }
        if name.isEmpty { name = "_" }

        let stem = name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? name
        if reservedWindowsNames.contains(stem.uppercased()) { name = "_" + name }
        return name
    }

    /// Whether Windows takes the name as it is, told from its bytes: most names, and the rest takes long.
    /// Those it reserves are three or four letters, before any dot.
    private static func isPlainlySafe(_ name: String) -> Bool {
        var stem: Int?, length = 0, last: UInt8 = 0
        for byte in name.utf8 {
            guard (0x20..<0x7F).contains(byte), !"<>:\"\\|?*/".utf8.contains(byte) else { return false }
            if byte == UInt8(ascii: "."), stem == nil { stem = length }
            length += 1
            last = byte
        }
        return length > 0 && last != UInt8(ascii: ".") && last != UInt8(ascii: " ") && !(0...4).contains(stem ?? length)
    }

    static func windowsSafePath(_ path: String) -> String {
        path.utf8.split(separator: PathParts.slash, omittingEmptySubsequences: false)
            .map { windowsSafeComponent(String(Substring($0))) }
            .joined(separator: "/")
    }

    /// How one name looks for `audience`.
    static func component(_ name: String, for audience: Audience) -> String {
        if audience.normalizesNames { return windowsSafeComponent(name) }
        let composed = audience.composesNames && !name.utf8.allSatisfy({ $0 < 0x80 }) ? name.precomposedStringWithCanonicalMapping : name
        let clean = PathParts.hasSlash(composed) ? PathParts.replacing("/", in: composed, with: "-") : composed
        // The last two mean a folder, not a name.
        return ["", ".", ".."].contains(clean) ? "_" : clean
    }

    /// The archive's own file name (without extension).
    static func archiveName(_ name: String, for audience: Audience) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "Archive" }
        // As when packing one by one: leave room for the extension, a part number and " 2".
        return PathParts.replacing(":", in: component(trimmed, for: audience), with: "-")
            .truncated(toBytes: PackNameTemplate.maximumBytes)
    }

    /// `overrides`: names people typed, by original path.
    /// `leftOut`: what people's rules already took out of `files`, to be told beside the rest.
    static func report(for files: [PackFile], leftOut: [PackRequest.LeftOut] = [], options: PackOptions,
                       password: String = "", overrides: [String: String] = [:]) -> PackReport {
        report(on: PackContents(of: files, leftOut: leftOut, rules: .init(options), overrides: overrides),
               leftOut: leftOut, options: options, password: password)
    }

    static func report(on contents: PackContents, of request: PackRequest, options: PackOptions, password: String) -> PackReport {
        var report = report(on: contents, leftOut: request.leftOut, options: options, password: password)
        report.notes = request.notes + report.notes
        return report
    }

    /// The rest of a report, which takes no time.
    static func report(on contents: PackContents, leftOut: [PackRequest.LeftOut], options: PackOptions, password: String) -> PackReport {
        let compresses = options.format.isCompressed && options.level != .store
        let raw = contents.sizes.reduce(Int64(0)) { total, size in
            total + Int64(Double(size.value) * (compresses ? min(1, size.key * options.level.sizeFactor) : 1))
        }
        let factor: Double = switch options.format {
        case .sevenZip: 0.9
        case .tarXz: 0.92
        case .tarBz2: 0.96
        case .tarZst: 0.98
        default: 1.0
        }
        let estimated = Int64(Double(raw) * (options.level == .store ? 1 : factor))
        let parts = options.estimatedParts(for: estimated)

        return PackReport(
            included: contents.included,
            excluded: contents.excluded,
            leftOutLinks: contents.leftOutLinks,
            renames: contents.renames,
            estimatedSize: estimated,
            parts: parts,
            notes: notes(for: options, password: password),
            includedMacHelperFiles: contents.includedMacHelperFiles,
            leftOut: leftOut,
            emptied: contents.emptied
        )
    }

    /// Chosen folders that are empty because of the rules. One whose only loss is a Finder file
    /// looked empty before, so it doesn't count.
    fileprivate static func emptied(_ kept: [PackFile], leftOut: [PackRequest.LeftOut]) -> [String] {
        guard !leftOut.isEmpty else { return [] }
        func root(_ path: String) -> String { PathParts.first(of: path).map(String.init) ?? path }
        let filled = Set(kept.filter { PathParts.hasSlash($0.path) }.map { root($0.path) })
        let reduced = Set(leftOut.filter { $0.file.isAppleDoubleLookalike || !isMacHelperFile($0.file.path) }.map { root($0.file.path) })
        return kept.filter { $0.isFolder && !PathParts.hasSlash($0.path) && reduced.contains($0.path) && !filled.contains($0.path) }.map(\.path)
    }

    /// What a split archive comes out as (#153): its numbered names, and what opening it takes.
    /// Nothing for one file. `archiveName` is the archive's own name, without its extension.
    static func partsNote(for options: PackOptions, parts: Int, archiveName: String) -> PackReport.Note? {
        guard options.format.supportsSplit, options.isSplit else { return nil }
        let names = partNames(archiveName: archiveName, format: options.format, parts: parts)
        if let count = options.partCount {
            // #322: parts are cut from the finished archive, so only a tiny one gets fewer.
            guard parts < count else {
                return .init(
                    tone: .info,
                    title: String(localized: "Comes out in \(count) parts"),
                    detail: String(localized: "\(names), nearly equal in size, measured once the archive is made. Opening it needs every part in one folder, and an app that joins split archives, such as 7-Zip.")
                )
            }
            return .init(
                tone: .info,
                title: String(localized: "Too small for \(count) parts"),
                detail: String(localized: "Each part is at least 1 KB, so these items probably come out in \(parts == 1 ? String(localized: "one part") : String(localized: "\(parts) parts")): \(names).")
            )
        }
        guard parts > 1 else {
            if options.format == .zip || options.format == .sevenZip {
                let filename = archiveName + "." + options.format.fileExtension
                return .init(tone: .info, title: String(localized: "Probably fits in one part"),
                             detail: String(localized: "If the finished archive fits in one part, it’s saved as \(filename)."))
            }
            return .init(
                tone: .info,
                title: String(localized: "Probably fits in one part"),
                detail: String(localized: "Saved as \(names), which opens in an app that joins split archives, such as 7-Zip. Choose “as one file” for a plain \(options.format.displayName).")
            )
        }
        return .init(
            tone: .info,
            title: String(localized: "Comes out in about \(parts) parts"),
            detail: String(localized: "\(names), each at most \(SplitSize.formatBytes(options.split.rawValue)). Opening it needs every part in one folder, and an app that joins split archives, such as 7-Zip.")
        )
    }

    /// The parts `ArchiveCreation` writes: "Project.zip.001", or "Project.zip.001 – .003".
    static func partNames(archiveName: String, format: PackFormat, parts: Int) -> String {
        let first = archiveName + "." + format.fileExtension + ".001"
        return parts > 1 ? first + " – " + String(format: ".%03d", parts) : first
    }

    /// What's worth knowing about every archive made with these options, whatever goes in it: where they're saved
    /// to be used without the Pack window (#567).
    static func cautions(for options: PackOptions) -> [PackReport.Note] {
        // Any password a ZIP takes: there's none yet to say anything about.
        notes(for: options, password: "x").filter { $0.tone == .caution }
    }

    private static func notes(for options: PackOptions, password: String) -> [PackReport.Note] {
        var notes: [PackReport.Note] = []
        if !options.audience.formats.contains(options.format) {
            notes.append(.init(tone: .caution,
                title: String(localized: "Check the recipient’s archive app"),
                detail: String(localized: "This format is outside the recommendations for \(options.audience.phrase). The recipient may need another app to open it.")))
        }
        switch (options.audience, options.format) {
        case (.windows, .zip) where options.usesPassword,
             (.general, .zip) where options.usesPassword:
            notes.append(.init(
                tone: .caution,
                title: String(localized: "File Explorer may not open it"),
                detail: String(localized: "Windows’ built-in ZIP support can’t always read AES-encrypted ZIPs. Suggest 7-Zip to the recipient.")
            ))
        case (.windows, .sevenZip):
            notes.append(.init(
                tone: .info,
                title: String(localized: "Recent Windows 11 opens 7Z"),
                detail: String(localized: "Older versions need 7-Zip. Choose ZIP if you’re not sure.")
            ))
        case (.mac, .dmg):
            notes.append(.init(
                tone: .info,
                title: String(localized: "Opens like a disk on any Mac"),
                detail: options.usesPassword
                    ? String(localized: "Finder asks for the password, then shows the files; permissions and links stay, Finder tags don’t. Stow can’t look inside a disk image with a password yet, and Windows and Linux rarely can.")
                    : String(localized: "Double-clicking it shows the files in Finder; permissions and links stay, Finder tags don’t. Windows and Linux need an extra app to open it.")
            ))
            if options.diskImageFilesystem == .apfs {
                notes.append(.init(
                    tone: .info,
                    title: String(localized: "APFS when the system allows"),
                    detail: String(localized: "Falls back to HFS+ if making an APFS image isn’t possible here (for example in the App Sandbox).")
                ))
            }
            if options.diskImageFinderChrome {
                notes.append(.init(
                    tone: .info,
                    title: String(localized: "Finder window layout"),
                    detail: String(localized: "Adds icon positions, a solid window background, and a volume icon when an app icon is available, without mounting. Stow hides these extras when browsing.")
                ))
            }
            if options.diskImageApplicationsLink {
                notes.append(.init(
                    tone: .fine,
                    title: String(localized: "Includes an Applications shortcut"),
                    detail: String(localized: "People can drag apps onto it in Finder. Stow hides the shortcut when browsing and offers install into /Applications.")
                ))
            }
        case (.mac, .zip) where options.effectiveKeepsMacMetadata:
            notes.append(.init(
                tone: .fine,
                title: String(localized: "Keeps everything a Mac cares about"),
                detail: String(localized: "Finder tags, extended attributes, permissions and links stay intact.")
            ))
        case (.mac, .zip):
            // More Options turned Mac metadata off for this archive (#152).
            notes.append(.init(
                tone: .info,
                title: String(localized: "Keeps permissions and links"),
                detail: String(localized: "Finder tags and other extended attributes are left out of this archive.")
            ))
        case (.mac, _):
            notes.append(.init(
                tone: .info,
                title: String(localized: "Keeps permissions and links"),
                detail: String(localized: "Finder tags and other extended attributes only travel in a ZIP.")
            ))
        case (.linux, _):
            notes.append(.init(
                tone: .fine,
                title: String(localized: "Keeps permissions and symlinks"),
                detail: String(localized: "Executable bits and links survive, so scripts still run after extracting.")
            ))
        default:
            break
        }
        if options.audience != .mac, options.effectiveKeepsMacMetadata {
            // More Options turned Mac metadata on for another system's ZIP (#152).
            notes.append(.init(
                tone: .info,
                title: String(localized: "Includes Finder tags and extended attributes"),
                detail: String(localized: "They travel in a “__MACOSX” folder, which other systems show as an extra folder.")
            ))
        }
        if options.format == .tarZst {
            notes.append(.init(
                tone: .info,
                title: String(localized: "Needs a recent tar to open"),
                detail: String(localized: "Current Linux and macOS open TAR.ZST with tar. Older systems and Windows need zstd or 7-Zip.")
            ))
        }
        if options.usesPassword {
            if !options.canUse(password) {
                notes.append(.init(
                    tone: .caution,
                    title: String(localized: "Use plain letters and numbers for a ZIP password"),
                    detail: SevenZip.zipPasswordRule
                ))
            }
            if options.format == .sevenZip {
                if options.encryptFilenames {
                    notes.append(.init(
                        tone: .fine,
                        title: String(localized: "Contents and file names are encrypted"),
                        detail: String(localized: "Without the password, nobody can see what’s inside.")
                    ))
                } else {
                    notes.append(.init(
                        tone: .info,
                        title: String(localized: "Contents are encrypted; file names stay visible"),
                        detail: String(localized: "Anyone can see the list of files. Turn on Encrypt File Names to hide them.")
                    ))
                }
            } else if options.format == .dmg {
                notes.append(.init(
                    tone: .fine,
                    title: String(localized: "Contents and file names are encrypted"),
                    detail: String(localized: "Without the password, nobody can see what’s inside.")
                ))
            } else {
                notes.append(.init(
                    tone: .fine,
                    title: String(localized: "Contents are encrypted with AES-256"),
                    detail: String(localized: "File names stay visible. Choose 7Z to hide them too.")
                ))
            }
        }
        return notes
    }
}
