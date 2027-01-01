import Foundation

/// Turns what the engine saw into plain-word Checkup findings — before extracting (from the listing)
/// and after (from what the containment audit removed).
nonisolated enum Checkup {
    struct ListingScan: Sendable {
        var escapingPaths: [String] = []
        var links: [ListedEntry] = []
        var helperFiles = 0
        var installerExtras = 0
        var encryptedFiles = 0
        /// Files whose names a Mac's disk takes for one (`PathParts.diskKey`), together.
        var nameClashes: [[String]] = []
        /// Files with something in them that have the same path as a folder: only the folder is listed.
        var filesNamedLikeFolders: [String] = []
        var totalSize: Int64 = 0
        var archiveSize: Int64 = 0
        /// What the name says and what 7-Zip found inside.
        var format: FormatScan?
    }

    /// The file's name against its real format, and any data around the archive.
    struct FormatScan: Sendable, Equatable {
        /// The file's name, for its extension.
        var name: String
        /// The format the extension promises; nil when the extension isn't an archive's (".exe", ".bin").
        var named: ArchiveFormat?
        /// The format 7-Zip found.
        var real: ArchiveFormat
        /// 7-Zip's own name for it, for formats Stow has no name for ("Cab", "Arj").
        var realType: String
        var startOffset: Int64 = 0
        var tailSize: Int64 = 0
        var end: ArchiveEnd?

        init(name: String, real: ArchiveFormat, realType: String, startOffset: Int64? = nil, tailSize: Int64? = nil, end: ArchiveEnd? = nil) {
            self.name = name
            named = ArchiveFormat.infer(fromName: name)
            self.real = real
            self.realType = realType
            self.startOffset = max(startOffset ?? 0, 0)
            self.tailSize = max(tailSize ?? 0, 0)
            self.end = end
        }

        /// How people know the real format: "7Z", "RAR", "CAB".
        var realName: String { real == .other ? realType.uppercased() : real.displayName }

        /// The extension and the contents disagree. Disk images count as one family: 7-Zip reads a
        /// .dmg's file system as HFS or APFS and some .iso files as UDF.
        var isMismatched: Bool {
            guard let named, named != real else { return false }
            let images: Set<ArchiveFormat> = [.dmg, .iso]
            if images.contains(named), images.contains(real) { return false }
            return true
        }

        /// Data before the archive behind a program's extension (or none): a self-extracting archive.
        var isSelfExtracting: Bool {
            guard startOffset > 0 else { return false }
            let ext = (name as NSString).pathExtension.lowercased()
            return named == nil || ["exe", "com", "bin", "run", "sh", "sfx"].contains(ext)
        }

        var findings: [CheckupFinding] {
            var findings: [CheckupFinding] = []
            let ext = (name as NSString).pathExtension
            if isSelfExtracting {
                findings.append(CheckupFinding(
                    severity: .caution,
                    title: String(localized: "Self-extracting \(realName) archive"),
                    detail: String(localized: "The first \(startOffset.bytes) are a program that unpacks the archive after it. Stow reads only the archive and never runs the program.")
                ))
            } else if startOffset > 0 {
                findings.append(CheckupFinding(
                    severity: .caution,
                    title: String(localized: "Extra data before the archive"),
                    detail: String(localized: "The first \(startOffset.bytes) aren’t part of the \(realName) archive. Self-extracting archives are made this way, but it can also hide something. Only the archive is read and extracted.")
                ))
            }
            if isMismatched, !isSelfExtracting {
                let suggestion = real == .other || real.fileExtension.isEmpty
                    ? String(localized: "Other apps may refuse to open it.")
                    : String(localized: "Other apps may refuse to open it until it ends in “.\(real.fileExtension)”.")
                findings.append(CheckupFinding(
                    severity: .caution,
                    title: String(localized: "Named .\(ext.lowercased()), but it’s really \(realName)"),
                    detail: String(localized: "Stow reads what’s actually inside.") + " " + suggestion
                ))
            }
            if tailSize > 0 {
                findings.append(CheckupFinding(
                    severity: .caution,
                    title: String(localized: "Extra data after the archive"),
                    detail: String(localized: "\(tailSize.bytes) after the end of the \(realName) archive aren’t part of it. They’re left out when you extract.")
                ))
            }
            if let end { findings.append(CheckupFinding(severity: .caution, title: end.title, detail: end.listed)) }
            return findings
        }
    }

    /// Paths that a Mac's disk takes for one, together.
    static func nameClashes(_ paths: [String]) -> [[String]] {
        var seen = Set<String>(minimumCapacity: paths.count), repeated = Set<String>()
        for path in paths {
            let key = PathParts.diskKey(path)
            if !seen.insert(key).inserted { repeated.insert(key) }
        }
        guard !repeated.isEmpty else { return [] }
        return Dictionary(grouping: paths.filter { repeated.contains(PathParts.diskKey($0)) }, by: PathParts.diskKey)
            .values.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    static func findings(for scan: ListingScan) -> [CheckupFinding] {
        var findings: [CheckupFinding] = scan.format?.findings ?? []

        if let first = scan.escapingPaths.first {
            let count = scan.escapingPaths.count
            findings.append(CheckupFinding(
                severity: .handled,
                title: count == 1 ? String(localized: "1 path tried to leave the folder") : String(localized: "\(count) paths tried to leave the folder"),
                detail: count == 1
                    ? String(localized: "“\(first)” will be kept inside the destination folder instead.")
                    : String(localized: "“\(first)” and \(count - 1) more will be kept inside the destination folder instead.")
            ))
        }

        let outsideLinks = scan.links.filter { link in
            link.linkTarget.map { PathContainment.linkEscapes(linkPath: link.path, target: $0) } ?? false
        }
        if !outsideLinks.isEmpty {
            findings.append(CheckupFinding(
                severity: .handled,
                title: String(localized: "\(outsideLinks.count) links point outside the folder"),
                detail: String(localized: "“\(outsideLinks[0].path)” → “\(outsideLinks[0].linkTarget ?? "")”. Links like this aren’t created when you extract.")
            ))
        } else if !scan.links.isEmpty {
            findings.append(CheckupFinding(
                severity: .info,
                title: String(localized: "\(scan.links.count) symbolic links inside"),
                detail: String(localized: "Any that point outside the destination folder are left out when you extract.")
            ))
        }

        if let collision = scan.nameClashes.first, collision.count > 1 {
            let areOnlyCapitals = scan.nameClashes.allSatisfy { Set($0.map { $0.lowercased() }).count == 1 }
            findings.append(CheckupFinding(
                severity: .caution,
                title: areOnlyCapitals ? String(localized: "\(scan.nameClashes.count) names differ only by capital letters")
                    : String(localized: "\(scan.nameClashes.reduce(0) { $0 + $1.count }) names are the same to a Mac’s disk"),
                detail: String(localized: "“\(collision[0])” and “\(collision[1])” can’t sit side by side on this Mac. Both are kept; the second gets a number added.")
            ))
        }

        if let first = scan.filesNamedLikeFolders.first {
            findings.append(CheckupFinding(
                severity: .caution,
                title: String(localized: "A file has the same name as a folder"),
                detail: String(localized: "“\(first)” is also a folder here, so only the folder is listed. They can’t both be extracted to the same place.")
            ))
        }

        let ratio = Double(scan.totalSize) / Double(max(scan.archiveSize, 1))
        if scan.totalSize > 1_000_000_000, ratio > 100 {
            findings.append(CheckupFinding(
                severity: .caution,
                title: String(localized: "Expands to \(scan.totalSize.bytes)"),
                detail: String(localized: "That’s \(Int(ratio))× the size of the archive. Make sure there’s room before extracting.")
            ))
        }

        if scan.encryptedFiles > 0 {
            findings.append(CheckupFinding(
                severity: .info,
                title: String(localized: "Contents are encrypted"),
                detail: String(localized: "You’ll need the password to extract \(scan.encryptedFiles == 1 ? String(localized: "the file") : String(localized: "these files")).")
            ))
        }

        if scan.helperFiles > 0 {
            findings.append(CheckupFinding(
                severity: .info,
                title: String(localized: "\(scan.helperFiles) macOS helper files"),
                detail: String(localized: "While “Leave out system files” is on, extracting skips files like “.DS_Store” and “._”. To keep one, show helper items from the View menu and select it.")
            ))
        }

        if scan.installerExtras > 0 {
            findings.append(CheckupFinding(
                severity: .info,
                title: String(localized: "Installer layout files"),
                detail: String(localized: "The background picture, volume icon and “drag here” shortcuts only lay out this disk image’s window in Finder. They’re shown dimmed and left out of Extract All.")
            ))
        }

        if !findings.contains(where: { $0.severity == .handled || $0.severity == .caution }) {
            findings.append(CheckupFinding(
                severity: .fine,
                title: String(localized: "Names and sizes look normal"),
                detail: String(localized: "Nothing tries to leave the folder, nothing expands unusually and no names collide.")
            ))
        }
        return findings
    }

    /// What opening a damaged ZIP or RAR says: that it's damaged, what was checked, and every file that was
    /// found and left out. It never says how many are missing, since that can't be known (#453).
    static func findings(for recovery: ArchiveRecovery, isRAR: Bool = false) -> [CheckupFinding] {
        // A RAR has no list of files: each is found behind the one before it, and its name has a checksum too.
        var detail = (isRAR ? String(localized: "Stow can only read it up to the place where it was cut off or damaged.")
                            : String(localized: "Its list of files is missing or wrong, so Stow looked for the files themselves.")) + " "
            + String(localized: "It shows the \(recovery.verified) files whose contents match their checksums.") + " "
            + (isRAR ? String(localized: "More may have followed.")
                     : String(localized: "Others may be gone without a trace, and names can’t be checked."))
        if recovery.unreadBytes > 0 {
            detail += " " + String(localized: "The last \(recovery.unreadBytes.bytes) couldn’t be read.")
        }
        detail += " " + String(localized: "The archive is read-only and wasn’t changed. If you can, download it again or ask for another copy.")
        let title = isRAR ? String(localized: "Damaged RAR: files may be missing") : String(localized: "Damaged ZIP: files may be missing")
        var findings = [CheckupFinding(severity: .caution, title: title, detail: detail)]
        if !recovery.damaged.isEmpty {
            findings.append(CheckupFinding(
                severity: .caution,
                title: String(localized: "\(recovery.damaged.count) damaged files left out"),
                detail: String(localized: "The contents don’t match what was packed: \(named(recovery.damaged)).")
            ))
        }
        if !recovery.undecided.isEmpty {
            findings.append(CheckupFinding(
                severity: .caution,
                title: String(localized: "\(recovery.undecided.count) files couldn’t be checked"),
                detail: String(localized: "Left out, because Stow can’t tell whether the contents are intact: \(named(recovery.undecided)).")
            ))
        }
        if recovery.lostAttributes {
            findings.append(CheckupFinding(
                severity: .caution,
                title: String(localized: "Links and permissions are lost"),
                detail: String(localized: "Only the damaged list had them. A link comes back as a small text file, and scripts and programs may need permission to run again.")
            ))
        }
        return findings
    }

    /// The first few names, and how many more there are.
    private static func named(_ names: [String]) -> String {
        let shown = names.prefix(10).map { "“\($0)”" }
        let rest = names.count - shown.count
        return (rest > 0 ? shown + [String(localized: "\(rest) more files")] : shown).formatted(.list(type: .and))
    }

    /// A disk image's checksums, checked in the background after it opens.
    static func diskImageFinding(damaged message: String?) -> CheckupFinding {
        guard let message else {
            return CheckupFinding(severity: .fine, title: String(localized: "Disk image checks out"),
                                  detail: String(localized: "Every block matches the checksums the image was made with."), isIntegrity: true)
        }
        return CheckupFinding(severity: .caution, title: String(localized: "Disk image is damaged"),
                              detail: String(localized: "Some data doesn’t match its checksum (\(message)) — download it again before installing anything from it."),
                              isIntegrity: true)
    }

    /// What a check that found nothing wrong says in Archive Info: exactly what was compared, and
    /// that this is about damage. It never says "safe" (#447).
    static func integrityFinding(_ report: IntegrityReport) -> CheckupFinding {
        let limits = String(localized: "This finds damage. It isn’t a malware scan and doesn’t show who made the archive.")
        if let end = report.end {
            return CheckupFinding(severity: .caution, title: end.title, detail: end.checked + " " + limits, isIntegrity: true)
        }
        switch report.coverage {
        case .all:
            let compared: String
            switch report.basis {
            case .blocks:
                return CheckupFinding(severity: .fine, title: diskImageFinding(damaged: nil).title,
                                      detail: diskImageFinding(damaged: nil).detail + " " + limits, isIntegrity: true)
            case .files: compared = String(localized: "Stow read every file and compared it with the checksum stored in the archive.")
            case .stream: compared = String(localized: "Stow read all the compressed data and compared it with its checksum.")
            }
            return CheckupFinding(severity: .fine, title: String(localized: "Contents match their checksums"),
                                  detail: compared + " " + limits, isIntegrity: true)
        case .some:
            return CheckupFinding(severity: .info, title: String(localized: "Some files have no checksum"),
                                  detail: String(localized: "\(report.checked) of \(report.files) files match their checksums. Stow read the others to the end without errors, but can’t tell whether they changed.")
                                      + " " + limits, isIntegrity: true)
        case .none:
            return CheckupFinding(severity: .info, title: String(localized: "No checksums to compare"),
                                  detail: missingChecksums(report) + " " + String(localized: "Stow read everything to the end without errors, but can’t tell whether a file changed."),
                                  isIntegrity: true)
        case .empty:
            return CheckupFinding(severity: .info, title: String(localized: "Nothing to check"),
                                  detail: String(localized: "None of the files in this archive have contents."), isIntegrity: true)
        }
    }

    /// Whether that's the format's way or this archive's.
    private static func missingChecksums(_ report: IntegrityReport) -> String {
        switch report.type.lowercased() {
        case "tar", "iso", "udf", "cpio", "lzma", "z", "ar":
            let name = report.type == "Udf" ? "ISO" : report.type.uppercased()
            return String(localized: "\(name) archives don’t store checksums for the files in them.")
        case "hfs", "apfs", "gpt", "mbr", "apm", "fat", "ntfs", "ext":
            return String(localized: "This disk image was made without checksums.")
        default:
            return String(localized: "This archive was made without checksums.")
        }
    }

    /// Finder tags, comments and other Mac details put back from AppleDouble files.
    static func findings(for restored: AppleDouble.Restored) -> [CheckupFinding] {
        guard restored.files > 0 else { return [] }
        return [CheckupFinding(
            severity: .info,
            title: String(localized: "Mac details restored"),
            detail: String(localized: "Finder tags, comments and other details packed by a Mac were put back on \(restored.files) files.")
        )]
    }

    /// What the on-disk audit had to remove during an extraction.
    static func findings(for report: ExtractReport) -> [CheckupFinding] {
        var findings: [CheckupFinding] = []
        if let first = report.removedLinks.first {
            findings.append(CheckupFinding(
                severity: .handled,
                title: String(localized: "\(report.removedLinks.count) links pointed outside the folder"),
                detail: String(localized: "“\(first.path)” → “\(first.target)” was left out so nothing outside the folder can be reached.")
            ))
        }
        if let first = report.removedItems.first {
            findings.append(CheckupFinding(
                severity: .handled,
                title: String(localized: "\(report.removedItems.count) special files left out"),
                detail: String(localized: "“\(first)” is a device file or pipe, which can’t be extracted safely.")
            ))
        }
        if let first = report.unwritableItems.first {
            findings.append(CheckupFinding(
                severity: .caution,
                title: String(localized: "\(report.unwritableItems.count) items macOS can’t create"),
                detail: String(localized: "“\(first)” has a name or path that’s too long, or a file in the archive has the same name as one of its folders. The rest was extracted.")
            ))
        }
        return findings
    }

}

nonisolated extension Archive {
    /// Maps an engine listing into the browser's model: names are shown where they will actually be
    /// written, folders are synthesized from file paths, and the listing-time Checkup runs. Names
    /// stored in an older encoding are read with `nameEncoding` (nil: whichever suits each name).
    init(listing: ArchiveListing, url: URL, name: String? = nil, nameEncoding: NameEncoding? = nil,
         aliasDropTargets: [DiskImageLayout.DropTarget] = []) {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let fallbackDate = values?.contentModificationDate ?? .now
        var scan = Checkup.ListingScan(archiveSize: listing.physicalSize ?? Int64(values?.fileSize ?? 0))
        var storedPaths = StoredNames(minimumCapacity: listing.entries.count)
        var renamed: [String: String] = [:]
        var names: [ZipNames.Name] = []
        let isTAR = listing.type == "tar" || SevenZip.isTarball(name: name ?? url.lastPathComponent)
        var hasRepeats = false
        let legacyNames = Array(listing.entries.lazy.compactMap(\.rawPath).filter { String(data: $0, encoding: .utf8) == nil }.prefix(200))
        let usualEncoding = NameEncoding.bestGuess(for: legacyNames)
        // The last of several with one path is the one that's written.
        var files: [ArchiveEntry] = [], filePlaces: [String: Int] = [:]
        filePlaces.reserveCapacity(listing.entries.count)
        var helpers: [String: ArchiveEntry] = [:]
        var explicitFolders: [String: Date] = [:]
        var appleDoublePaths = Set<String>()
        var presentationFiles: [String: Int64] = [:]
        let displayName = name ?? url.lastPathComponent
        let format = ArchiveFormat(sevenZipType: listing.type, name: displayName)
        scan.format = Checkup.FormatScan(name: displayName, real: format, realType: listing.type,
                                         startOffset: listing.startOffset, tailSize: listing.tailSize, end: listing.end)
        let layout = format == .dmg || format == .iso
            ? DiskImageLayout.layout(of: listing.entries.map {
                (PathContainment.containedPath(for: $0.path), $0.isFolder, $0.isSymlink, $0.linkTarget)
            }, aliasDropTargets: aliasDropTargets)
            : DiskImageLayout.Layout()

        for var item in listing.entries {
            var shown = item.path
            if let raw = item.rawPath { shown = NameEncoding.decode(raw, as: nameEncoding, usual: nameEncoding == nil ? usualEncoding : nil) }
            if item.hasBackslashes == true, shown.contains("\\") {
                shown = shown.replacing("\\", with: "/")
                if shown.hasSuffix("/"), item.size == 0 { item.isFolder = true }
            }
            if item.isFolder, PathContainment.isRoot(shown) { continue }
            let path = PathContainment.containedPath(for: shown)
            storedPaths.add(item.path, at: path)
            if layout.isPresentationFile(path), !item.isFolder, !item.isSymlink, presentationFiles.count < 256 {
                presentationFiles[path] = item.size
            }
            if item.rawPath != nil || item.hasBackslashes == true {
                let written = PathContainment.containedPath(for: item.path)
                if written != path { renamed[written] = path }
                // Only a ZIP can be given names (`ZipNames`). A TAR's files get them afterwards.
                if !isTAR, !shown.utf8.elementsEqual(item.path.utf8) {
                    names.append(ZipNames.Name(stored: item.path, raw: item.rawPath ?? Data(item.path.utf8),
                                               path: item.isFolder && !shown.hasSuffix("/") ? shown + "/" : shown))
                }
            }
            if MacHelperFiles.matches(shown) {
                if !item.isFolder {
                    scan.helperFiles += 1
                    helpers[path] = ArchiveEntry(path: path, isFolder: false, size: item.size,
                                                 packedSize: item.packedSize,
                                                 modified: item.modified ?? fallbackDate, isHelper: true)
                    if (shown as NSString).lastPathComponent.hasPrefix("._") {
                        appleDoublePaths.insert(item.path)
                    }
                }
                continue
            }
            if layout.hides(path) {
                if layout.extras.contains(path) { scan.installerExtras += 1 }
                // Listed dimmed, as helper items are; their folders come with them.
                if !item.isFolder, layout.isAuthoredExtra(path) {
                    helpers[path] = ArchiveEntry(path: path, isFolder: false, size: item.size,
                                                 packedSize: item.packedSize,
                                                 modified: item.modified ?? fallbackDate, isHelper: true)
                }
                continue
            }
            if PathContainment.escapes(shown) { scan.escapingPaths.append(shown) }
            if item.isSymlink { scan.links.append(item) }
            if item.isEncrypted { scan.encryptedFiles += 1 }
            if item.isFolder {
                explicitFolders[path] = item.modified ?? fallbackDate
            } else {
                let file = ArchiveEntry(path: path, isFolder: false, size: item.size, packedSize: item.packedSize,
                                        modified: item.modified ?? fallbackDate, isSizeUnknown: item.isSizeUnknown == true)
                if let place = filePlaces[path] {
                    if isTAR { hasRepeats = true }
                    files[place] = file
                } else {
                    filePlaces[path] = files.count
                    files.append(file)
                }
            }
        }

        // Explicit folder entries only matter when empty; the rest are synthesized from file paths.
        var ancestors = Set<String>()
        var last = ""
        for file in files where !PathParts.isItem(file.path, of: last) { // A folder's files come one after another.
            var parent = file.parent
            last = parent
            while !parent.isEmpty, ancestors.insert(parent).inserted {
                parent = ArchiveEntry.parent(of: parent)
            }
        }
        scan.totalSize = files.reduce(0) { $0 &+ $1.size }
        scan.filesNamedLikeFolders = ancestors.compactMap { filePlaces[$0] }.map { files[$0] }.filter { $0.size > 0 }.map(\.path).sorted()
        scan.nameClashes = Checkup.nameClashes(files.map(\.path))
        for (path, modified) in explicitFolders where !ancestors.contains(path) && filePlaces[path] == nil {
            files.append(ArchiveEntry(path: path, isFolder: true, size: 0, packedSize: 0, modified: modified))
        }

        let recovery = listing.recovery.map { Checkup.findings(for: $0, isRAR: format == .rar) } ?? []
        self.init(name: displayName,
                  format: format,
                  isEncrypted: scan.encryptedFiles > 0,
                  files: files,
                  helpers: Array(helpers.values),
                  checkup: recovery + Checkup.findings(for: scan).filter { recovery.isEmpty || $0.severity != .fine },
                  containerPackedSize: (SevenZip.isTarball(name: displayName) || listing.entries.contains { !$0.isFolder && $0.packedSize == nil })
                      ? listing.physicalSize ?? (try? url.resourceValues(forKeys: [.fileSizeKey])).flatMap { $0.fileSize.map(Int64.init) }
                      : nil)
        source = ArchiveSource(url: url, renamed: renamed, names: names, hasRepeats: hasRepeats, legacyNames: legacyNames,
                               usualEncoding: usualEncoding, nameEncoding: nameEncoding,
                               listing: listing,
                               storedPaths: storedPaths)
        volumeRoot = layout.volumeRoot
        installerExtras = layout.extras
        self.appleDoublePaths = appleDoublePaths
        dropTargets = layout.dropTargets
        self.aliasDropTargets = aliasDropTargets
        self.presentationFiles = presentationFiles
        comment = listing.comment.flatMap { ArchiveComment.text(from: $0, encoding: nameEncoding) }
        finderComment = FinderComment.text(at: url)
    }

    /// The archive's own names for these entries; a folder stands for everything under it. That includes
    /// files that may only be named like a Mac's helper files: the engine looks into them.
    func storedPaths(for selection: [ArchiveEntry]) -> [String] {
        source?.storedPaths.names(for: selection) ?? []
    }

    /// Adds findings from an extraction, once each.
    mutating func record(_ findings: [CheckupFinding]) {
        for finding in findings where !checkup.contains(where: { $0.title == finding.title }) {
            checkup.insert(finding, at: checkup.firstIndex { $0.severity == .info || $0.severity == .fine } ?? checkup.endIndex)
        }
        if checkup.contains(where: { $0.severity == .handled }) {
            checkup.removeAll { $0.severity == .fine }
        }
    }

    /// The latest check's finding, in place of an earlier one's.
    mutating func record(integrity finding: CheckupFinding) {
        checkup.removeAll(where: \.isIntegrity)
        record([finding])
    }
}
