import Foundation
import Synchronization
import UniformTypeIdentifiers

nonisolated enum ArchiveFormat: String, CaseIterable, Identifiable, Sendable {
    case zip, sevenZip, tarGz, tarXz, tarZst, tarLz4, rar, dmg, iso, tar, gzip, bzip2, xz, lz4, other

    var id: Self { self }

    var badge: String {
        switch self {
        case .zip: "ZIP"
        case .sevenZip: "7Z"
        case .tarGz: "TGZ"
        case .tarXz: "TXZ"
        case .tarZst: "TZST"
        case .tarLz4: "TLZ4"
        case .rar: "RAR"
        case .dmg: "DMG"
        case .iso: "ISO"
        case .tar: "TAR"
        case .gzip: "GZ"
        case .bzip2: "BZ2"
        case .xz: "XZ"
        case .lz4: "LZ4"
        case .other: "ARC"
        }
    }

    var displayName: String {
        switch self {
        case .zip: "ZIP"
        case .sevenZip: "7Z"
        case .tarGz: "TAR.GZ"
        case .tarXz: "TAR.XZ"
        case .tarZst: "TAR.ZST"
        case .tarLz4: "TAR.LZ4"
        case .rar: "RAR"
        case .dmg: String(localized: "Disk Image")
        case .iso: String(localized: "ISO Image")
        case .tar: "TAR"
        case .gzip: "GZIP"
        case .bzip2: "BZIP2"
        case .xz: "XZ"
        case .lz4: "LZ4"
        case .other: String(localized: "Archive")
        }
    }

    var fileExtension: String {
        switch self {
        case .zip: "zip"
        case .sevenZip: "7z"
        case .tarGz: "tar.gz"
        case .tarXz: "tar.xz"
        case .tarZst: "tar.zst"
        case .tarLz4: "tar.lz4"
        case .rar: "rar"
        case .dmg: "dmg"
        case .iso: "iso"
        case .tar: "tar"
        case .gzip: "gz"
        case .bzip2: "bz2"
        case .xz: "xz"
        case .lz4: "lz4"
        case .other: ""
        }
    }

    var supportsPassword: Bool { self == .zip || self == .sevenZip }

    static func infer(fromName name: String) -> ArchiveFormat? {
        let lower = (SplitArchive.baseName(name) ?? name).lowercased()
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") { return .tarGz }
        if lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz") { return .tarXz }
        if lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst") { return .tarZst }
        if lower.hasSuffix(".tar.lz4") || lower.hasSuffix(".tlz4") { return .tarLz4 }
        return allCases.first { $0 != .other && lower.hasSuffix("." + $0.fileExtension) }
    }

    /// From 7-Zip's `Type` ("zip", "7z", "Rar5", "gzip", …); the name tells a .tar.gz from a .gz.
    init(sevenZipType type: String, name: String) {
        let inferred = Self.infer(fromName: name)
        switch type.lowercased() {
        case "zip": self = .zip
        case "7z": self = .sevenZip
        case "rar", "rar5": self = .rar
        case "dmg", "apfs", "hfs": self = .dmg
        case "iso", "udf": self = .iso
        case "tar": self = .tar
        case "gzip": self = inferred == .tarGz ? .tarGz : .gzip
        case "xz": self = inferred == .tarXz ? .tarXz : .xz
        case "bzip2": self = .bzip2
        case "zstd": self = inferred == .tarZst ? .tarZst : .other
        case LZ4.type: self = inferred == .tarLz4 ? .tarLz4 : .lz4 // Stow's own reader, not 7-Zip
        default: self = .other
        }
    }
}

nonisolated enum EntryKind: Sendable {
    case folder, image, vector, document, text, data, font, app, installer, archive, audio, video, other

    static func infer(fromName name: String) -> EntryKind {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "tiff", "tif", "webp", "bmp", "avif", "jxl", "ico", "icns",
             "dng", "cr2", "cr3", "nef", "arw", "raf", "orf":
            return .image
        case "svg", "ai", "eps": return .vector
        case "pdf", "pages", "key", "numbers", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "epub":
            return .document
        case "txt", "md", "markdown", "rtf", "log", "readme", "nfo",
             "swift", "c", "h", "m", "mm", "cc", "cpp", "hpp", "cs", "java", "kt", "kts", "go", "rs", "py", "rb",
             "js", "mjs", "cjs", "ts", "tsx", "jsx", "php", "pl", "lua", "r", "scala", "dart", "sh", "zsh", "bash",
             "fish", "ps1", "bat", "cmd", "html", "htm", "css", "scss", "less", "sql", "ini", "cfg", "conf", "toml",
             "env", "gradle", "make", "cmake", "dockerfile", "gitignore", "editorconfig", "srt", "vtt", "tex":
            return .text
        case "json", "yml", "yaml", "xml", "csv", "tsv", "plist", "strings", "geojson": return .data
        case "otf", "ttf", "ttc", "woff", "woff2": return .font
        case "app": return .app
        case "pkg", "mpkg": return .installer
        case "zip", "zipx", "7z", "rar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "lz", "lzma", "zst", "lz4", "tlz4", "tar",
             "cab", "cpio", "xar", "jar", "war", "apk", "itz", "ipa", "cbz", "cbr", "cb7", "lzh", "lha", "arj", "z", "001", "dmg", "iso":
            return .archive
        case "wav", "mp3", "m4a", "aiff", "aif", "flac", "aac", "ogg", "opus", "caf", "m4b", "alac": return .audio
        case "mov", "mp4", "m4v", "avi", "mkv", "webm", "mpg", "mpeg", "3gp", "mts": return .video
        default: return isTextName(name) ? .text : .other
        }
    }

    /// Text files that go by their whole name. ".gitignore" and "LICENSE" have no extension to tell them by.
    private static func isTextName(_ name: String) -> Bool {
        let lower = name.lowercased()
        // ".env.local", ".env.production"…
        return lower.hasPrefix(".env.") || textNames.contains(lower.hasPrefix(".") ? String(lower.dropFirst()) : lower)
    }

    private static let textNames: Set<String> = [
        "readme", "license", "licence", "copying", "copyright", "notice", "authors", "contributors", "maintainers",
        "changelog", "changes", "news", "todo", "version", "codeowners",
        "makefile", "gnumakefile", "dockerfile", "containerfile", "jenkinsfile", "vagrantfile", "gemfile", "rakefile",
        "podfile", "fastfile", "brewfile", "procfile", "justfile",
        "gitignore", "gitattributes", "gitmodules", "gitconfig", "mailmap", "dockerignore", "npmignore", "npmrc", "nvmrc",
        "yarnrc", "editorconfig", "env", "prettierrc", "prettierignore", "eslintrc", "eslintignore", "babelrc",
        "stylelintrc", "browserslistrc", "htaccess", "clang-format", "clang-tidy", "swift-format", "swift-version",
        "profile", "bashrc", "bash_profile", "zshrc", "zshenv", "zprofile", "vimrc", "inputrc",
    ]

    var label: String {
        switch self {
        case .folder: String(localized: "Folder")
        case .image: String(localized: "Image")
        case .vector: String(localized: "Vector Image")
        case .document: String(localized: "Document")
        case .text: String(localized: "Text")
        case .data: String(localized: "Data")
        case .font: String(localized: "Font")
        case .app: String(localized: "Application")
        case .installer: String(localized: "Installer Package")
        case .archive: String(localized: "Archive")
        case .audio: String(localized: "Audio")
        case .video: String(localized: "Movie")
        case .other: String(localized: "File")
        }
    }

    /// Rough packed/unpacked ratio for estimates, until the engine measures real data.
    var typicalCompressionRatio: Double {
        switch self {
        case .image: 0.97
        case .vector: 0.24
        case .document: 0.86
        case .text, .data: 0.28
        case .font: 0.58
        case .app: 0.44
        case .installer: 0.96
        case .archive: 1.0
        case .audio: 0.81
        case .video: 0.99
        case .folder, .other: 0.7
        }
    }

    /// Whether a hover / inspector preview shows the file's real content.
    var isPreviewable: Bool {
        switch self {
        case .image, .vector, .document, .text, .data, .font, .audio, .video: true
        default: false
        }
    }
}

nonisolated struct ArchiveEntry: Identifiable, Hashable, Sendable {
    let path: String
    let isFolder: Bool
    let size: Int64
    /// Nil when compression is shared or the listing provides no comparable measurement.
    let packedSize: Int64?
    let modified: Date
    /// Finder metadata (`.DS_Store`, `._*`, `__MACOSX`): hidden unless people ask to see it.
    var isHelper = false
    /// The archive doesn't say how big it is, or some file in it: `size` is only what's known.
    var isSizeUnknown = false

    var id: String { path }
    var name: String { PathParts.name(of: path) }
    var parent: String { Self.parent(of: path) }

    /// Paths here are already contained (no leading, trailing or doubled `/`), so this is plain
    /// string work — no bridging, which matters across 100,000 entries.
    static func parent(of path: String) -> String {
        path.utf8.lastIndex(of: PathParts.slash).map { String(path[..<$0]) } ?? ""
    }

    /// `path` from inside `folder` on, or nil when it's somewhere else; "" is the top level.
    static func path(of path: String, inside folder: String) -> String? {
        guard folder.isEmpty else { return PathParts.path(of: path, inside: folder) }
        return path.isEmpty ? nil : path
    }
    var kind: EntryKind { isFolder && !isPackage ? .folder : EntryKind.infer(fromName: name) }

    /// A folder macOS shows as one file: apps, bundles, `.rtfd`. Opened with Show Package Contents.
    var isPackage: Bool { isFolder && Self.isPackageName(name) }

    /// Whether a folder with this name is one macOS shows as a file (`.app`, `.pkg`, `.bundle`,
    /// `.rtfd`). A dotted name like "Tool-v2.7.1" is not: its "extension" names no package type.
    static func isPackageName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext, conformingTo: .directory), !type.isDynamic else {
            return false
        }
        return type.conforms(to: .package) || type.conforms(to: .bundle)
    }

    /// Something to step into: a plain folder, not a package.
    var isNavigable: Bool { isFolder && !isPackage }

    /// Whether Details shows what's in it. Without a kind its name gives away, a small file is read to
    /// see whether it's text, as "Cargo.lock" and "go.mod" are.
    var isPreviewable: Bool {
        kind.isPreviewable || (kind == .other && size > 0 && size <= Self.sniffLimit)
    }

    static let sniffLimit: Int64 = 8 << 20

    /// Finder's words for it ("JPEG image", "Swift Source"), falling back to Stow's own.
    var kindDescription: String {
        if isNavigable { return EntryKind.folder.label }
        // macOS says "data" for a name without an extension.
        if !isFolder, (name as NSString).pathExtension.isEmpty { return kind.label }
        return contentType.localizedDescription ?? kind.label
    }

    var contentType: UTType {
        if isNavigable { return .folder }
        if kind == .app { return .applicationBundle }
        return UTType(filenameExtension: (name as NSString).pathExtension) ?? (isFolder ? .package : .data)
    }
}

nonisolated struct FolderNode: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var children: [FolderNode]?
}

nonisolated struct CheckupFinding: Identifiable, Hashable, Sendable {
    enum Severity: Sendable { case fine, info, handled, caution }

    let id = UUID()
    let severity: Severity
    let title: String
    let detail: String
    /// The result of reading the archive against its checksums; a later one replaces it.
    var isIntegrity = false

    /// Listing-time planned protections and post-extraction reports both remain discoverable.
    /// The finding's own words establish timing; severity alone does not mean work is complete.
    var needsAttention: Bool { severity == .caution || severity == .handled }
}

/// Where a real archive lives, and how its entries are named inside it.
nonisolated struct ArchiveSource: Sendable {
    let url: URL
    /// Names in an older encoding or with Windows' backslashes: where 7-Zip writes each (contained
    /// path) → where Stow shows it. Extraction renames after receiving the files if `names` didn't do.
    var renamed: [String: String] = [:]
    /// Those names for the engine, which puts them into its copy of a ZIP before it extracts.
    var names: [ZipNames.Name] = []
    /// A TAR has several files with one name. The last one is listed, and the engine has to extract that one.
    var hasRepeats = false
    /// Up to 200 stored names that aren't valid UTF-8, for the encoding picker's preview.
    var legacyNames: [Data] = []
    /// The encoding that suits those names together, which reading them automatically goes by.
    var usualEncoding: NameEncoding?
    /// How legacy names were read; nil reads each name in the encoding that suits it best.
    var nameEncoding: NameEncoding?
    /// Kept only when there are legacy names, so they can be read again in another encoding.
    var listing: ArchiveListing?
    /// The names the archive stores, by displayed (contained) path.
    let storedPaths: StoredNames
    /// The password that worked, once someone has entered it. Kept in memory for as long as the
    /// archive is open; may also be recalled from / saved to the Keychain vault when that setting
    /// is on (#76).
    var password: String?
    /// Set for a damaged ZIP opened with what could be proven of it: read-only, never complete.
    var recovery: ZipRecovery? { listing?.recovery }
    /// How many files a set of parts is spread over; nil for an archive in one file, joined ones included.
    var volumes: Int? { listing?.volumes }

    /// A legacy name as the archive shows it when its names are read as `encoding`, or automatically.
    func reading(of name: Data, as encoding: NameEncoding?) -> String {
        NameEncoding.decode(name, as: encoding, usual: encoding == nil ? usualEncoding : nil)
    }
}

nonisolated struct Archive: Identifiable, Sendable {
    let id = UUID()
    var name: String
    var format: ArchiveFormat
    var isEncrypted: Bool
    var checkup: [CheckupFinding]
    /// Everything but macOS helper items, folders included.
    var entries: [ArchiveEntry] { index.visible }
    /// Nil for sample data: there is nothing on disk to extract.
    var source: ArchiveSource?
    /// Children, lookups and totals, built once — archives can hold hundreds of thousands of entries.
    let index: ArchiveIndex

    /// Disk images: the folder that stands for the volume ("" when the image lists its contents at
    /// the top), the window dressing left out (see `DiskImageLayout`), and "drag here" shortcuts.
    var volumeRoot = ""
    var installerExtras: [String] = []
    /// Stored paths of the AppleDouble files a Mac packed (`__MACOSX/…/._name`, `._name`).
    var appleDoublePaths: Set<String> = []
    var dropTargets: [DiskImageLayout.DropTarget] = []
    /// Finder bookmark destinations verified from archive-contained bytes. Reused when only
    /// the archive's name/encoding changes; an on-disk reload reads the metadata again.
    var aliasDropTargets: [DiskImageLayout.DropTarget] = []
    /// Hidden files that dress the volume's window — its `.DS_Store` and what sits in the hidden
    /// folders beside it — with their listed sizes, by contained path. Read for the installer
    /// canvas (#344); never browsed or extracted with the contents.
    var presentationFiles: [String: Int64] = [:]

    /// The comment stored for the whole archive, as plain text (`ArchiveComment`); ZIP only.
    var comment: String?
    /// Finder's comment on the archive file (`FinderComment`), as plain text. Not `comment`, and
    /// not a comment stored on an entry inside the archive. Read-only.
    var finderComment: String?

    /// Records a comment just written into this archive (#396). `text` is what people see;
    /// `bytes` are what the file now holds. Nil clears it. The listing is updated too, so reading
    /// the names in another encoding still shows this comment.
    mutating func setStoredComment(text: String?, bytes: Data?) {
        comment = text
        guard var source else { return }
        source.listing?.comment = bytes
        self.source = source
    }

    var isDiskImage: Bool { format == .dmg || format == .iso }

    /// The single app or installer package at the top (a disk image's volume), if that's clearly
    /// what the archive is for: the only one there, beside at most two other items unless it's a
    /// disk image. Helper items don't count. Opening selects it, and with nothing selected Actions
    /// offers to install it. Stops early, so a flat archive of 100,000 files costs a few lookups.
    var installable: ArchiveEntry? {
        var found: ArchiveEntry?
        var count = 0
        // With helpers, the children come straight from the index's cache; they're skipped here.
        for entry in children(of: volumeRoot, includingHelpers: true) where !entry.isHelper {
            count += 1
            if count > 3, !isDiskImage { return nil }
            guard entry.kind == .app || entry.kind == .installer else { continue }
            if found != nil { return nil }
            found = entry
        }
        return found
    }

    /// "ZIP archive". A format Stow has no name for goes by the file's extension: "CAB archive", "TAR.LZ archive".
    var kindName: String {
        guard format == .other else { return String(localized: "\(format.displayName) archive") }
        let parts = name.split(separator: ".").dropFirst().map(String.init)
        guard let last = parts.last, (1...5).contains(last.count), last.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              last.contains(where: \.isLetter) else { return format.displayName }
        let isTAR = parts.count > 1 && parts[parts.count - 2].lowercased() == "tar"
        return String(localized: "\((isTAR ? "tar." + last : last).uppercased()) archive")
    }

    /// Builds folder entries (with aggregated sizes) from a flat list of files,
    /// the same shape a real archive listing comes in. `helpers` are macOS helper items.
    init(name: String, format: ArchiveFormat, isEncrypted: Bool = false,
         files: [ArchiveEntry], helpers: [ArchiveEntry] = [], checkup: [CheckupFinding] = [], containerPackedSize: Int64? = nil) {
        self.name = name
        self.format = format
        self.isEncrypted = isEncrypted
        self.checkup = checkup

        index = ArchiveIndex(files: files, helpers: helpers, containerPackedSize: containerPackedSize)
    }

    /// The same archive with names read another way (entries, Checkup and source replaced).
    init(_ other: Archive, files: [ArchiveEntry], helpers: [ArchiveEntry], source: ArchiveSource) {
        self.init(name: other.name, format: other.format, isEncrypted: other.isEncrypted,
                  files: files, helpers: helpers, checkup: other.checkup, containerPackedSize: other.index.containerPackedSize)
        self.source = source
    }

    var files: [ArchiveEntry] { index.files }
    var totalSize: Int64 { index.totalSize }
    /// `totalSize` leaves out files whose size the archive doesn't say.
    var isTotalSizePartial: Bool { index.isTotalSizePartial }
    var packedSize: Int64? { index.packedSize }
    var packedSizeIncludesContainer: Bool { index.containerPackedSize != nil }
    var hasHelpers: Bool { !index.helpers.isEmpty }

    /// The image's "drag here" shortcut at this path, if it is one.
    func dropTarget(at path: String) -> DiskImageLayout.DropTarget? {
        dropTargets.first { $0.path == path }
    }

    var hasCautions: Bool { checkup.contains { $0.severity == .caution } }

    func children(of folder: String, includingHelpers: Bool = false) -> [ArchiveEntry] {
        index.children(of: folder, includingHelpers: includingHelpers)
    }

    func entry(at path: String) -> ArchiveEntry? {
        index.entry(at: path)
    }

    /// Every term must appear in the name or the path; name matches come first.
    func search(_ query: String, includingHelpers: Bool = false) -> [ArchiveEntry] {
        let terms = SearchIndex.terms(in: query)
        guard !terms.isEmpty else { return [] }
        let all = includingHelpers ? index.visible + index.helpers : index.visible
        let pool = NameOrder.order(ofPaths: all.map(\.path)).map { all[$0] }
        let matches = pool.compactMap { entry -> (ArchiveEntry, Bool)? in
            let path = SearchIndex.fold(entry.path)
            guard terms.allSatisfy(path.contains) else { return nil }
            let name = SearchIndex.fold(entry.name)
            return (entry, terms.allSatisfy(name.contains))
        }
        return SearchIndex.ranked(matches)
    }

    func folderTree(under folder: String = "", includingHelpers: Bool = false) -> [FolderNode] {
        index.folderTree(under: folder, includingHelpers: includingHelpers)
    }
}

nonisolated extension Collection where Element == ArchiveEntry {
    /// These without the ones inside a folder that's also here: the folder brings them along.
    var outermost: [ArchiveEntry] {
        let folders = Set(lazy.filter(\.isFolder).map(\.path))
        guard !folders.isEmpty else { return Array(self) }
        return filter { !ArchiveEntry.isInside(folders, $0.path) }
    }
}

nonisolated extension ArchiveEntry {
    /// Whether any folder above `path` is one of `folders`.
    static func isInside(_ folders: Set<String>, _ path: String) -> Bool {
        guard !folders.isEmpty else { return false }
        var folder = parent(of: path)
        while !folder.isEmpty {
            if folders.contains(folder) { return true }
            folder = parent(of: folder)
        }
        return false
    }
}

/// Lookups over an archive's entries. Built once, read from any thread; children are sorted the
/// first time a folder is shown, so opening a huge archive doesn't sort folders nobody visits.
/// Everything but the three lists refers to an entry by its place in them: an archive can hold
/// 500,000, and each copy of those takes 32 MB.
nonisolated final class ArchiveIndex: Sendable {
    let files: [ArchiveEntry]
    let folders: [ArchiveEntry]
    let helpers: [ArchiveEntry]
    let totalSize: Int64
    let isTotalSizePartial: Bool
    let packedSize: Int64?
    let containerPackedSize: Int64?
    /// Path → place in `files`, or past its end in `folders`, or past theirs in `helpers`.
    private let places: [String: Int32]
    /// Folder → place in `children`, which has the places of what's in it.
    private let childLists: [String: Int32]
    private let children: [[Int32]]
    private let sorted = Mutex<[String: [ArchiveEntry]]>([:])
    private let trees = Mutex<[Bool: [String: [FolderNode]]]>([:])

    /// `files` are the archive's files and the folders it stores that have nothing in them. The other
    /// folders come from their paths, with what's in them added up.
    init(files listed: [ArchiveEntry], helpers listedHelpers: [ArchiveEntry], containerPackedSize: Int64? = nil) {
        var files = listed, folders: [ArchiveEntry] = []
        if listed.contains(where: \.isFolder) {
            files = listed.filter { !$0.isFolder }
            folders = listed.filter(\.isFolder)
        }
        var table = FolderTable()
        for item in files + folders { table.add(item) }
        // One row for each path. Some tools store a folder as an empty file, and an archive can hold a
        // file named like one of its folders: the folder shows, since what's in it is only there.
        files.removeAll { table.has($0.path) }
        folders.removeAll { table.has($0.path) }
        var inside = (files + folders).map { Int32(table.place(ofFolderOf: $0.path)) }
        for folder in table.summedUp() {
            folders.append(ArchiveEntry(path: folder.path, isFolder: true, size: folder.size, packedSize: folder.packed,
                                        modified: folder.modified, isSizeUnknown: folder.isPartial))
            inside.append(folder.parent)
        }
        var places: [String: Int32] = [:]
        places.reserveCapacity(files.count + folders.count + listedHelpers.count)
        for (index, item) in files.enumerated() { places[item.path] = Int32(index) }
        for (index, item) in folders.enumerated() { places[item.path] = Int32(files.count + index) }

        // Helper items may sit in folders of their own (`__MACOSX/…`); those folders are helpers too.
        // They add up what's in them, as other folders do.
        var helpers = listedHelpers
        var helperFolders: [String: (size: Int64, packed: Int64?, modified: Date)] = [:]
        for helper in listedHelpers where !helper.isFolder {
            var parent = helper.parent
            while !parent.isEmpty, places[parent] == nil {
                let current = helperFolders[parent] ?? (0, 0, .distantPast)
                helperFolders[parent] = (current.size &+ helper.size,
                                         current.packed.flatMap { packed in helper.packedSize.map { packed &+ $0 } },
                                         max(current.modified, helper.modified))
                parent = ArchiveEntry.parent(of: parent)
            }
        }
        if !helperFolders.isEmpty {
            let helperPaths = Set(helpers.map(\.path))
            for (path, info) in helperFolders where !helperPaths.contains(path) {
                helpers.append(ArchiveEntry(path: path, isFolder: true, size: info.size, packedSize: info.packed,
                                            modified: info.modified, isHelper: true))
            }
        }
        var children: [[Int32]] = []
        let shown = files.count + folders.count
        for (index, helper) in helpers.enumerated() {
            let place = Int32(shown + index), folder = table.place(ofFolderOf: helper.path)
            if places[helper.path].map({ $0 >= shown }) != false { places[helper.path] = place }
            while children.count <= folder { children.append([]) }
            children[folder].append(place)
        }
        while children.count < table.folders.count { children.append([]) }
        for (index, folder) in inside.enumerated() { children[Int(folder)].append(Int32(index)) }

        self.files = files
        self.folders = folders
        self.helpers = helpers
        self.containerPackedSize = containerPackedSize
        self.places = places
        childLists = table.places
        self.children = children
        totalSize = files.reduce(0) { $0 &+ $1.size }
        isTotalSizePartial = files.contains(where: \.isSizeUnknown)
        packedSize = containerPackedSize ?? files.reduce(Optional<Int64>(0)) { total, file in
            total.flatMap { value in file.packedSize.map { value &+ $0 } }
        }
    }

    /// Everything but the helpers. Puts them together each time; `count` doesn't.
    var visible: [ArchiveEntry] { files + folders }
    var count: Int { files.count + folders.count }

    private func entry(_ place: Int32) -> ArchiveEntry {
        let place = Int(place)
        if place < files.count { return files[place] }
        return place < count ? folders[place - files.count] : helpers[place - count]
    }

    func entry(at path: String) -> ArchiveEntry? { places[path].map(entry) }

    private func unsorted(_ folder: String) -> LazyMapSequence<[Int32], ArchiveEntry> {
        (childLists[folder].map { children[Int($0)] } ?? []).lazy.map(entry)
    }

    func children(of folder: String, includingHelpers: Bool) -> [ArchiveEntry] {
        let all = sorted.withLock { cache in
            if let hit = cache[folder] { return hit }
            let result = Self.sort(Array(unsorted(folder)))
            cache[folder] = result
            return result
        }
        return includingHelpers ? all : all.filter { !$0.isHelper }
    }

    /// Whether a folder has anything to list, without sorting it.
    func hasChildren(_ folder: String, includingHelpers: Bool) -> Bool {
        unsorted(folder).contains { includingHelpers || !$0.isHelper }
    }

    func folderTree(under folder: String, includingHelpers: Bool) -> [FolderNode] {
        if let hit = trees.withLock({ $0[includingHelpers]?[folder] }) { return hit }
        func build(_ folder: String) -> [FolderNode] {
            Self.sort(unsorted(folder).filter { $0.isNavigable && (includingHelpers || !$0.isHelper) })
                .map { entry in
                    let sub = build(entry.path)
                    return FolderNode(id: entry.path, name: entry.name, children: sub.isEmpty ? nil : sub)
                }
        }
        let tree = build(folder)
        trees.withLock { $0[includingHelpers, default: [:]][folder] = tree }
        return tree
    }

    /// Folders first, then Finder's order ("File 2" before "File 10").
    static func sort(_ entries: [ArchiveEntry]) -> [ArchiveEntry] {
        let ordered = NameOrder.order(of: entries.map(\.name)).map { (entry: entries[$0], isFolder: entries[$0].isNavigable) }
        return ordered.filter(\.isFolder).map(\.entry) + ordered.filter { !$0.isFolder }.map(\.entry)
    }
}

/// The folders a run of paths is in, each once and after the one it's in.
nonisolated private struct FolderTable {
    struct Folder {
        let path: String
        let parent: Int32
        var size: Int64 = 0
        var packed: Int64? = 0
        var modified = Date.distantPast
        var isPartial = false

        /// Adds a file, or a folder in this one.
        mutating func add(size: Int64, packed: Int64?, modified: Date, isPartial: Bool) {
            self.size &+= size
            self.packed = self.packed.flatMap { sum in packed.map { sum &+ $0 } }
            self.modified = max(self.modified, modified)
            self.isPartial = self.isPartial || isPartial
        }
    }

    private(set) var folders = [Folder(path: "", parent: 0)]
    private(set) var places: [String: Int32] = ["": 0]
    /// Where the last path was: archives list a folder's files one after another.
    private var last = 0

    mutating func add(_ file: ArchiveEntry) {
        folders[place(ofFolderOf: file.path)].add(size: file.size, packed: file.packedSize, modified: file.modified,
                                                  isPartial: file.isSizeUnknown)
    }

    /// Whether something is in a folder at `path`. The top level has none.
    func has(_ path: String) -> Bool { places[path, default: 0] != 0 }

    mutating func place(ofFolderOf path: String) -> Int {
        if !PathParts.isItem(path, of: folders[last].path) { last = place(of: ArchiveEntry.parent(of: path)) }
        return last
    }

    private mutating func place(of folder: String) -> Int {
        if let place = places[folder] { return Int(place) }
        var missing = [folder], parent = ArchiveEntry.parent(of: folder)
        while places[parent] == nil {
            missing.append(parent)
            parent = ArchiveEntry.parent(of: parent)
        }
        var place = places[parent] ?? 0
        for path in missing.reversed() {
            folders.append(Folder(path: path, parent: place))
            place = Int32(folders.count - 1)
            places[path] = place
        }
        return Int(place)
    }

    /// The folders without the top level, each with everything under it.
    func summedUp() -> ArraySlice<Folder> {
        var folders = folders
        for index in folders.indices.dropFirst().reversed() {
            let folder = folders[index]
            folders[Int(folder.parent)].add(size: folder.size, packed: folder.packed, modified: folder.modified, isPartial: folder.isPartial)
        }
        return folders.dropFirst()
    }
}

nonisolated extension Int64 {
    /// "4.2 MB"; an empty file is "Zero bytes", as Finder says, not "Zero KB".
    var bytes: String { self == 0 ? formatted(.byteCount(style: .file, allowedUnits: .bytes)) : formatted(.byteCount(style: .file)) }
}

nonisolated extension Int64 {
    /// `bytes` for a sum or a size that may not be all: "At least 4.2 MB", or "Unknown".
    func bytes(isPartial: Bool) -> String {
        guard isPartial else { return bytes }
        return self == 0 ? String(localized: "Unknown") : String(localized: "At least \(bytes)")
    }
}

nonisolated extension ArchiveEntry {
    /// Its size where a label or a column says that's what it is.
    var sizeFigure: String { size.bytes(isPartial: isSizeUnknown) }
    /// The same among other words.
    var sizeText: String { isSizeUnknown && size == 0 ? String(localized: "Unknown size") : sizeFigure }
}
