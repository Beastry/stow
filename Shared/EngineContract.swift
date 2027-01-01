import Foundation

/// The XPC contract between Stow and its sandboxed archive engine (`StowEngine.xpc`).
///
/// The Objective-C surface stays tiny and stable; requests and replies travel as versioned JSON so
/// fields can be added without touching it. Bump `version` for any change an older peer can't read.
///
/// Stow opens the archive and sends it as read-only `FileHandle`s, with access to a private folder that has
/// clones of the files for 7-Zip to open (`SentFiles`). The engine extracts into an empty folder that Stow lets
/// it into and takes back (`ExtractRequest.destination`), or into its own container, from where it streams the
/// result back as an Apple Archive over a pipe Stow provides. Either way it audits the result first. Creating
/// works like the stream in reverse: Stow streams the files to pack as an Apple Archive, the engine compresses
/// them in its container and streams the finished archive back. Beside those folders of Stow's the engine
/// reaches nothing.
///
/// A request is one message with everything that belongs to it. Up to version 11 some of it went ahead, and a
/// cancellation or a new engine in between left the rest without it.
nonisolated enum EngineContract {
    /// Where the engine is in Stow.app. To connect to it, see `EngineHost`.
    static let bundlePath = "Contents/Frameworks/StowEngineHost.framework/Versions/A/XPCServices/StowEngine.xpc"
    /// 2: `create`.
    /// 3: `edit`, `sendFile`.
    /// 5: streaming list chunks.
    /// 7: `addPart`.
    /// 8: `addPart` for numbered parts, which used to arrive joined.
    /// 9: `PackedEntries`, and listings without the entries that went ahead (`ArchiveListing.sentAhead`).
    /// 10: `addClones`.
    /// 11: `addDestination`.
    /// 12: one message for each operation: `SentFiles` and `ExtractRequest.destination` for the three above.
    ///     The replies say which way the engine took (`EngineRoute`).
    /// 13: `openInStow`.
    /// 14: `EditOperation.arrange`.
    /// 15: `ArchiveEnd` in place of `lacksEnd`: without it, an archive with files missing would count as complete.
    static let version = 15

    /// The Stow.app that `bundle`, the engine's or an extension's, is in.
    static func app(around bundle: URL) -> URL? {
        var url = bundle.standardizedFileURL
        while url.pathComponents.count > 1 {
            if url.pathExtension == "app" { return url }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// What both sides speak. A list has to say what's in it, or nothing arrives.
    static var interface: NSXPCInterface {
        let interface = NSXPCInterface(with: EngineXPCProtocol.self)
        guard let files = NSSet(array: [NSArray.self, FileHandle.self]) as? Set<AnyHashable> else { return interface }
        for request in [#selector(EngineXPCProtocol.listArchive(_:request:reply:)), #selector(EngineXPCProtocol.extract(_:request:reply:))] {
            interface.setClasses(files, for: request, argumentIndex: 0, ofReply: false)
        }
        return interface
    }
}

@objc(StowEngineProtocol)
nonisolated protocol EngineXPCProtocol {
    /// Replies with the engine's contract version; the client refuses to talk to a mismatch.
    func handshake(clientVersion: Int, reply: @escaping @Sendable (Int) -> Void)

    /// `files`: the archive, or every part of a split one, the one 7-Zip opens first at the front. `request`: JSON
    /// `ListRequest`. Replies with JSON `ArchiveListing`; its entries go ahead of it in `didListChunk`.
    func listArchive(_ files: [FileHandle], request: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)

    /// Extracts and audits the result. `files` as above. `request`: JSON `ExtractRequest`. Replies with JSON
    /// `ExtractReport`; progress goes to the connection's `EngineClientXPCProtocol`. Files that aren't in the
    /// folder Stow sent (`EngineRoute.isInPlace`) stay in the engine until `send` streams them or `discard`
    /// drops them. After a failure the engine keeps nothing, and Stow clears its folder away.
    func extract(_ files: [FileHandle], request: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)

    /// Reads the files to pack from `tree` (an Apple Archive, as `TreeStream.write(_:to:)` sends it) and
    /// compresses them. `request`: JSON `CreateRequest`. Replies with JSON `CreateReport`; progress goes
    /// to the connection's `EngineClientXPCProtocol`. The archive stays in the engine until `send`
    /// streams it or `discard` drops it.
    func create(from tree: FileHandle, request: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)

    func edit(_ archive: FileHandle, named name: String, tree: FileHandle?, request: Data,
              reply: @escaping @Sendable (Data?, NSError?) -> Void)

    /// Writes an edited archive's raw bytes to the app's replacement descriptor, then removes it.
    func sendFile(operation: String, to destination: FileHandle, reply: @escaping @Sendable (NSError?) -> Void)

    /// Writes an extraction's (or creation's) output to `stream` as an uncompressed Apple Archive, closes it, replies.
    func send(operation: String, to stream: FileHandle, reply: @escaping @Sendable (NSError?) -> Void)

    /// Deletes an operation's output.
    func discard(operation: String)

    /// Stops a running listing, extraction or creation; its reply arrives with `EngineFailure.cancelled`. One that
    /// gets here before the request stops nothing, so Stow sends it after the request in any case.
    func cancel(operation: String)

    /// Opens a file in the Stow.app this engine is in. For the Quick Look preview: macOS lets a preview open
    /// nothing itself, neither a file nor a link nor an app. `file`: a bookmark that carries access to it.
    func openInStow(_ file: Data, reply: @escaping @Sendable (NSError?) -> Void)
}

/// Exported by the app on the same connection so the engine can report progress.
@objc(StowEngineClientProtocol)
nonisolated protocol EngineClientXPCProtocol {
    /// `data`: the next entries, as `PackedEntries`.
    func operation(_ id: String, didListChunk data: Data)
    func operation(_ id: String, didProgress fraction: Double)
}

// MARK: - Payloads

/// What belongs to the files that go along with a request.
nonisolated struct SentFiles: Codable, Sendable {
    /// One for each file, in the same order: what 7-Zip goes by, for the format and to find the other parts.
    var names: [String]
    /// A folder with clones of them all, under these names (`ArchiveClones`), as a bookmark that carries access
    /// to it. Without one, the engine copies the files to read them.
    var clones: Data? = nil
}

/// Which way the engine took. It finds out what it can use, and Stow goes by this.
nonisolated struct EngineRoute: Codable, Equatable, Sendable {
    /// 7-Zip read Stow's clones. If not, the engine copied the files first.
    var readsClones = true
    /// The files are in `ExtractRequest.destination`. If not, they wait for `send`.
    var isInPlace = false
    /// Why it's the slower way, for macOS's log: no names of files, no paths.
    var reasons: [String] = []
}

nonisolated struct ListRequest: Codable, Sendable {
    var operationID: String
    var version = EngineContract.version
    var files: SentFiles
    var password: String?
    /// Lists what can be proven of a damaged ZIP or RAR (`ArchiveRecovery`), instead of failing.
    /// Optional, like the fields below that came after the version was set, so either side reads the other's.
    var recovering: Bool? = nil
    /// The file is numbered as a part, though it's the only one there.
    var isPart: Bool? = nil
}

/// `PackedEntries` holds every one of these fields: a new one goes there as well.
nonisolated struct ListedEntry: Hashable, Sendable {
    /// Exactly as stored in the archive — may be hostile (`../../x`, `/etc/x`).
    var path: String
    var isFolder: Bool
    var isSymlink: Bool = false
    var linkTarget: String?
    var size: Int64
    /// Missing for files that share a solid block with an earlier file, and without a size to compare with.
    var packedSize: Int64?
    var modified: Date?
    var isEncrypted: Bool = false
    /// The stored name's bytes, when the archive doesn't say how they're encoded (ZIP entries
    /// without the UTF-8 flag whose names aren't ASCII). `path` is then 7-Zip's lossy reading of
    /// them — still the name to ask for when extracting — and Stow decodes these bytes for display.
    var rawPath: Data?
    /// The ZIP entry was made on DOS or Windows and its name has a backslash, which separates folders
    /// there. Some tools write it although ZIP asks for "/". Decode the name before replacing them:
    /// in Shift JIS and Big5 the same byte can be the second half of a character.
    var hasBackslashes: Bool? = nil
    /// The archive doesn't say how big the file is, as BZIP2 never does: `size` is 0 then.
    var isSizeUnknown: Bool? = nil
}

/// How an archive ended, when there may have been more in it than Stow can read. What came before is whole, but
/// extracting it never counts as complete, so the original is kept.
nonisolated enum ArchiveEnd: String, Codable, Sendable {
    /// A TAR without the empty blocks that mark its end. Some tools leave them out, and one that was cut off has none.
    case unmarked
    /// A TAR with something in it that should be the next file, and isn't.
    case damaged
    /// A TAR with more files after its end mark, as when one is added to another with `cat`.
    case moreFiles
    /// A compressed file with something behind it that's more than padding: a signature, or the rest of a file that was
    /// written in pieces (`pbzip2`, `bgzip`), with a damaged start.
    case moreData
}

nonisolated struct ArchiveListing: Sendable {
    var version = EngineContract.version
    /// 7-Zip's format name: "zip", "7z", "Rar5", "gzip", …
    var type: String
    var physicalSize: Int64?
    var entries: [ListedEntry]
    /// Only between the engine and `ArchiveEngine`: the listing is exactly the entries that were sent
    /// while it was read, this many, and `entries` is empty. Nil when they had to be sent again.
    var sentAhead: Int? = nil
    /// Bytes before the archive starts: a self-extracting stub or other prepended data.
    var startOffset: Int64? = nil
    /// Bytes after the archive ends that aren't part of it.
    var tailSize: Int64? = nil
    /// How many files the archive is spread over, for a set 7-Zip read part by part (`LinkedSet`).
    var volumes: Int? = nil
    /// A ZIP's archive comment as stored (`ZipComment`); the app decodes it for display.
    var comment: Data? = nil
    /// Set when the ZIP's list of files is damaged: `entries` are then only the files that were proven.
    var recovery: ArchiveRecovery? = nil
    /// Every file listed is whole, but there may be more.
    var end: ArchiveEnd? = nil
    /// Set by the engine.
    var route: EngineRoute? = nil
}

/// Written out only for the entries, which travel packed.
nonisolated extension ArchiveListing: Codable {
    private enum CodingKeys: CodingKey {
        case version, type, physicalSize, entries, sentAhead, startOffset, tailSize, volumes, comment, recovery, end, route
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(version: try values.decode(Int.self, forKey: .version),
                  type: try values.decode(String.self, forKey: .type),
                  physicalSize: try values.decodeIfPresent(Int64.self, forKey: .physicalSize),
                  entries: try values.decode(PackedEntries.self, forKey: .entries).entries,
                  sentAhead: try values.decodeIfPresent(Int.self, forKey: .sentAhead),
                  startOffset: try values.decodeIfPresent(Int64.self, forKey: .startOffset),
                  tailSize: try values.decodeIfPresent(Int64.self, forKey: .tailSize),
                  volumes: try values.decodeIfPresent(Int.self, forKey: .volumes),
                  comment: try values.decodeIfPresent(Data.self, forKey: .comment),
                  recovery: try values.decodeIfPresent(ArchiveRecovery.self, forKey: .recovery),
                  end: try values.decodeIfPresent(ArchiveEnd.self, forKey: .end),
                  route: try values.decodeIfPresent(EngineRoute.self, forKey: .route))
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(type, forKey: .type)
        try values.encodeIfPresent(physicalSize, forKey: .physicalSize)
        try values.encode(PackedEntries(entries: entries), forKey: .entries)
        try values.encodeIfPresent(sentAhead, forKey: .sentAhead)
        try values.encodeIfPresent(startOffset, forKey: .startOffset)
        try values.encodeIfPresent(tailSize, forKey: .tailSize)
        try values.encodeIfPresent(volumes, forKey: .volumes)
        try values.encodeIfPresent(comment, forKey: .comment)
        try values.encodeIfPresent(recovery, forKey: .recovery)
        try values.encodeIfPresent(end, forKey: .end)
        try values.encodeIfPresent(route, forKey: .route)
    }
}

nonisolated struct ExtractRequest: Codable, Sendable {
    var version = EngineContract.version
    var operationID: String
    var files: SentFiles
    /// Raw archive paths to extract (folders include their contents). Empty means everything.
    var paths: [String] = []
    var password: String?
    /// Leaves out `.DS_Store`, `._*` and `__MACOSX` — Checkup tells people they're hidden.
    var excludeMacHelperFiles = true
    /// Explicit helper selections, separate from automatically included metadata companions.
    var preservedHelperPaths: [String]? = nil
    /// Only checks the archive's data against its checksums (`7zz t`); nothing is kept.
    var testOnly = false
    /// The archive has Mac AppleDouble companions (`__MACOSX/…/._name`): reads them into `ExtractReport.macMetadata`.
    var restoreMacMetadata = false
    /// For an archive listed with `ArchiveListing.recovery`: its `leftOut`. Nil keeps damage a failure.
    var leavingOut: [String]? = nil
    /// The names of a ZIP's entries that Stow reads differently from 7-Zip. See `ZipNames`.
    var names: [ZipNames.Name]? = nil
    /// A TAR's listing had several files with one name (`SevenZip.replacesRepeats`).
    var hasRepeats: Bool? = nil
    /// An empty folder to extract into, as a bookmark that carries access to it. Without one, or if the engine can't
    /// get there, the output waits for `send`.
    var destination: Data? = nil
}

/// A symbolic link that would have pointed outside the destination. It is not created.
nonisolated struct RemovedLink: Codable, Hashable, Sendable {
    var path: String
    var target: String
}

nonisolated struct ExtractReport: Codable, Sendable {
    var version = EngineContract.version
    var removedLinks: [RemovedLink] = []
    /// Anything that escaped the staging folder some other way and was removed.
    var removedItems: [String] = []
    /// Entries whose name or path this Mac can't create, left out while the rest extracted.
    var unwritableItems: [String] = []
    /// Relative path → extended attributes from the archive's AppleDouble files (Finder tags,
    /// comments, Finder info, resource forks), for Stow to put back. Quarantine never included.
    var macMetadata: [String: [String: Data]] = [:]
    /// What a `testOnly` request compared; nil for an extraction.
    var integrity: IntegrityReport?
    /// These files came out of a damaged ZIP or RAR, or an archive with an `end`, which may have held more: never a
    /// complete extraction.
    var isRecovered: Bool? = nil
    /// `isRecovered` because of how the archive ended. These files are all whole.
    var end: ArchiveEnd? = nil
    /// The files already have the names in `ExtractRequest.names`; otherwise they have 7-Zip's.
    var hasShownNames: Bool? = nil
    /// Set by the engine.
    var route: EngineRoute? = nil
}

/// What `create` can write. Compressed TARs are a TAR compressed as a second step. DMG is made by
/// Stow itself with `hdiutil` (`DiskImageCreation`), not by the engine.
nonisolated enum PackFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case zip, sevenZip, tar, tarGz, tarBz2, tarXz, tarZst, dmg

    var id: Self { self }

    var fileExtension: String {
        switch self {
        case .zip: "zip"
        case .sevenZip: "7z"
        case .tar: "tar"
        case .tarGz: "tar.gz"
        case .tarBz2: "tar.bz2"
        case .tarXz: "tar.xz"
        case .tarZst: "tar.zst"
        case .dmg: "dmg"
        }
    }

    /// ZIP and 7Z by the engine, a DMG as a whole by `hdiutil convert` (#84).
    var supportsPassword: Bool { self == .zip || self == .sevenZip || self == .dmg }
    var isCompressed: Bool { self != .tar }
    /// A disk image is always one file.
    var supportsSplit: Bool { self != .dmg }
    /// Split into a number of parts (#322): ZIP and 7Z, whose parts any 7-Zip-style joiner reads.
    var supportsPartCount: Bool { self == .zip || self == .sevenZip }
}

/// 7-Zip's `-mx` levels under names people understand.
nonisolated enum CompressionLevel: Int, Codable, CaseIterable, Identifiable, Sendable {
    case store = 0, fastest = 1, fast = 3, balanced = 5, maximum = 7, smallest = 9

    var id: Self { self }
}

/// File system for Pack › DMG (#77). Default keeps the HFS+ hybrid path from #23.
nonisolated enum DiskImageFilesystem: String, Codable, CaseIterable, Identifiable, Sendable {
    case hfsPlus
    case apfs

    var id: Self { self }

    var title: String {
        switch self {
        case .hfsPlus: "HFS+"
        case .apfs: "APFS"
        }
    }

    var detail: String {
        switch self {
        case .hfsPlus:
            String(localized: "Works on every Mac. Made without mounting, so it works in the sandbox.")
        case .apfs:
            String(localized: "Modern Macs. Falls back to HFS+ if the system can’t make an APFS image here.")
        }
    }
}

nonisolated struct CreateRequest: Codable, Sendable {
    var version = EngineContract.version
    var operationID: String
    /// The archive's name without extension, e.g. "Project". Stow names the file it places itself.
    var archiveName: String
    var format: PackFormat
    var level: CompressionLevel = .balanced
    /// ZIP: AES-256. 7Z: AES-256 (file-list encryption controlled by `encryptFilenames`). DMG: AES-256 for the whole image.
    var password: String?
    /// Bytes per volume; nil for one file.
    var volumeSize: Int64?
    /// ZIP and 7Z (#322): cut the finished archive into this many nearly equal parts, sized from
    /// its final size rather than an estimate. Ignored when `volumeSize` is set.
    var partCount: Int? = nil
    /// Adds `__MACOSX/…/._name` AppleDouble files carrying extended attributes (ZIP only).
    var keepsMacMetadata = false
    /// 7Z + password: encrypt the header/file list (`-mhe=on`). Ignored for ZIP/TAR/DMG. Default on (#152).
    var encryptFilenames = true
    /// Tests the finished archive before replying.
    var verify = false
    /// Compression threads; nil lets 7-Zip use every core.
    var threads: Int?
    /// DMG only (#77). Default is the HFS+ hybrid path from #23.
    var diskImageFilesystem: DiskImageFilesystem = .hfsPlus
    /// DMG only (#77). Adds `Applications → /Applications` for drag-to-install.
    var diskImageApplicationsLink = false
    /// DMG only (#85). Writes Finder layout into staging without mounting.
    var diskImageFinderChrome = false
    /// ZIP only (#395). Archive-comment bytes (UTF-8 of the plain text). Nil or empty omits the
    /// comment; other formats ignore it. ZIP64 uses the same end-of-central-directory field.
    var archiveComment: Data? = nil
    /// Paths to give other names once they're in the archive: old and new in turn, deepest first
    /// (`StagedNames`). DMG ignores them.
    var renames: [String]? = nil
}

nonisolated struct CreateReport: Codable, Sendable {
    var version = EngineContract.version
    /// The archive's file names, in order — several for split volumes.
    var files: [String]
    var size: Int64
    var verified = false
}

// MARK: - Errors

nonisolated enum EngineFailure: Int, Sendable {
    case incompatibleVersion = 1
    case engineMissing
    case connectionLost
    case notAnArchive
    case passwordRequired
    case wrongPassword
    case cancelled
    case failed
    case changedOnDisk
    case missingVolume
    /// The disk being written to filled up.
    case diskFull
    /// The same, where Stow works before anything reaches its destination: the engine's container,
    /// on the startup disk. Another destination doesn't help (#426).
    case workingDiskFull
    /// The files in it are locked with more than one password, and checking takes one.
    case severalPasswords
    /// Nothing is where the archive was.
    case fileGone
    /// The archive is a file without a single byte.
    case fileEmpty
    /// A file to pack isn't what people added, or was written to while it was read (#565).
    case inputChanged
}

nonisolated struct EngineError: LocalizedError, Sendable, Equatable {
    static let domain = "app.stow.engine"

    let failure: EngineFailure
    let message: String
    /// The files a check found damaged.
    var damage: DamagedFiles?
    /// The item to pack that Stow may not read, by name.
    private(set) var unreadableItem: String?
    /// What's already there and was to be replaced, but can't be moved to the Trash (#570), by name.
    private(set) var immovableItem: String?
    /// The message says where something was left that Stow couldn't put back or clear away.
    var namesLeftovers = false

    private static let damagedNamesKey = "StowDamagedNames", damagedCountKey = "StowDamagedCount"

    init(_ failure: EngineFailure, _ message: String? = nil) {
        self.failure = failure
        self.message = message ?? Self.defaultMessage(for: failure)
    }

    init(_ error: any Error) {
        if let error = error as? EngineError {
            self = error
            return
        }
        // Stop, noticed by Swift before the work began.
        if error is CancellationError {
            self.init(.cancelled)
            return
        }
        let error = error as NSError
        if error.domain == Self.domain, let failure = EngineFailure(rawValue: error.code) {
            self.init(failure, error.localizedDescription)
            damage = DamagedFiles(error.userInfo[Self.damagedNamesKey] as? [String] ?? [],
                                  count: error.userInfo[Self.damagedCountKey] as? Int)
        } else if error.domain == NSCocoaErrorDomain, error.code == NSUserCancelledError {
            self.init(.cancelled)
        } else {
            self.init(Self.isOutOfSpace(error) ? .diskFull : .failed, error.localizedDescription)
        }
    }

    /// A system call's error code. A full disk is told apart; `message` is for everything else.
    init(errno code: Int32, _ message: String? = nil) {
        if code == ENOSPC || code == EDQUOT { self.init(.diskFull) } else { self.init(.failed, message ?? String(cString: strerror(code))) }
    }

    /// Packing stops at an item it can't read, and says which one.
    static func unreadable(_ name: String) -> EngineError {
        var error = EngineError(.failed, String(localized: "You don’t have permission to read “\(name)”."))
        error.unreadableItem = name
        return error
    }

    /// The old item stays, so the new one can't take its place.
    static func immovable(_ name: String) -> EngineError {
        var error = EngineError(.failed, String(localized: "Couldn’t move the old “\(name)” to the Trash."))
        error.immovableItem = name
        return error
    }

    /// Packing stops at a file that changed, and says which one.
    static func changedInput(_ name: String) -> EngineError {
        EngineError(.inputChanged, String(localized: "“\(name)” changed while it was being packed. Nothing was written. Try again to use it as it is now."))
    }

    /// Whether `error`, or one it was made from, says the disk (or the user's share of it) is full.
    /// By code: the words are in the user's language.
    private static func isOutOfSpace(_ error: NSError) -> Bool {
        var current: NSError? = error
        while let error = current {
            if error.domain == NSPOSIXErrorDomain, [Int(ENOSPC), Int(EDQUOT)].contains(error.code) { return true }
            if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// The same error, when what it was writing is on the disk Stow works on.
    var onWorkingDisk: EngineError { failure == .diskFull ? EngineError(.workingDiskFull) : self }

    var errorDescription: String? { message }

    var nsError: NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: message]
        if let damage {
            info[Self.damagedNamesKey] = damage.names
            info[Self.damagedCountKey] = damage.count
        }
        return NSError(domain: Self.domain, code: failure.rawValue, userInfo: info)
    }

    private static func defaultMessage(for failure: EngineFailure) -> String {
        switch failure {
        case .incompatibleVersion: String(localized: "Stow’s archive engine is out of date. Reinstall Stow.")
        case .engineMissing: String(localized: "Stow’s archive engine is missing. Reinstall Stow.")
        case .connectionLost: String(localized: "Stow’s archive engine stopped unexpectedly.")
        case .missingVolume: String(localized: "Archive parts are missing or inconsistent. Put every numbered part in the same folder and open the .001 part again.")
        case .notAnArchive: String(localized: "This file isn’t an archive Stow can open.")
        case .passwordRequired: String(localized: "This archive needs a password.")
        case .wrongPassword: String(localized: "The password is incorrect.")
        case .severalPasswords: String(localized: "Its files are locked with more than one password.")
        case .fileGone: String(localized: "The file is no longer there.")
        case .fileEmpty: String(localized: "This file is empty.")
        case .cancelled: String(localized: "Cancelled.")
        case .changedOnDisk: String(localized: "The archive changed on disk. Reload it or save a copy.")
        case .diskFull, .workingDiskFull: String(localized: "There isn’t enough space on the disk. Free up some space, then try again.")
        case .failed: String(localized: "Something went wrong reading the archive.")
        case .inputChanged: String(localized: "A file changed while it was being packed.")
        }
    }
}

extension JSONEncoder {
    nonisolated static var engine: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }
}

extension JSONDecoder {
    nonisolated static var engine: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
