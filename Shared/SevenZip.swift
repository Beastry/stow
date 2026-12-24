import Foundation
import Synchronization

/// What 7-Zip reads: a path (tests, tools), or a descriptor Stow opened and sent over XPC.
nonisolated enum ArchiveInput: Sendable {
    case file(URL)
    /// Materialized from this authorized handle inside the engine before launching 7-Zip.
    case descriptor(FileHandle, name: String)
    /// Every file of a set that 7-Zip puts together itself (`LinkedSet`), the one it opens first.
    case parts([Part])

    struct Part: Sendable {
        let handle: FileHandle
        /// What 7-Zip looks for.
        let name: String
    }
}

/// Drives the bundled 7-Zip console binary (official source + Stow decoder registration) (`7zz`, LGPL — see THIRD_PARTY_NOTICES.md).
/// Runs inside the sandboxed engine; the child process inherits that sandbox.
nonisolated struct SevenZip: Sendable {
    let executable: URL
    /// The locale 7-Zip runs under; nil keeps the engine's (UTF-8 for names).
    var locale: String?

    init(executable: URL) {
        self.executable = executable
    }

    /// `7zz` sits next to the engine's executable; from the app (tests) it's inside the engine bundle.
    static func bundled(in bundle: Bundle = .main) -> SevenZip? {
        let candidates = [
            bundle.url(forAuxiliaryExecutable: "7zz"),
            bundle.bundleURL.appending(path: "Contents/XPCServices/StowEngine.xpc/Contents/MacOS/7zz"),
        ]
        return candidates.compactMap(\.self)
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
            .map(SevenZip.init(executable:))
    }

    func list(_ archive: URL, password: String? = nil) async throws(EngineError) -> ArchiveListing {
        try await list(.file(archive), password: password)
    }

    /// `streamed` (the default) parses 7-Zip's output while it lists (#22); false parses it after,
    /// the way Stow did before, for the benchmark in PerformanceTests. `recovering` lists what can be
    /// proven of a ZIP whose list of files is damaged (`ZipRecovery`); entries handed over on the way
    /// are provisional then, as they are for any listing that hasn't finished.
    func list(_ archive: ArchiveInput, password: String? = nil, streamed: Bool = true, recovering: Bool = false,
              onEntries: (@Sendable ([ListedEntry]) -> Void)? = nil) async throws(EngineError) -> ArchiveListing {
        if Task.isCancelled { throw EngineError(.cancelled) }
        let input = try Prepared(archive)
        defer { input.cleanUp() }
        if LZ4.isStream(atPath: input.path) {
            let listing = try Self.listLZ4(input.path)
            if let tarball = try await tarballListing(listing, input: input, onEntries: onEntries) { return tarball }
            onEntries?(listing.entries)
            return listing
        }
        let stream = ListingStream()
        let cancelled = Mutex(false)
        var onOutput: (@Sendable (Data) -> Void)?
        if streamed {
            onOutput = { @Sendable chunk in
                guard !cancelled.withLock({ $0 }) else { return }
                stream.consume(chunk)
                if let onEntries {
                    while !cancelled.withLock({ $0 }) {
                        let entries = stream.takeEntries(minimum: 2_048)
                        guard !entries.isEmpty else { break }
                        onEntries(entries)
                    }
                }
            }
        }
        let result: RunResult
        do {
            result = try await withTaskCancellationHandler {
                try await read(["l", "-slt", "-sccUTF-8", input.path], input: input,
                               password: password, onRetry: { stream.reset() }, onOutput: onOutput)
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
        } catch { throw EngineError(error) }
        var recovered: (recovery: ZipRecovery, keeps: [Bool])?
        do {
            try Self.check(result)
        } catch {
            guard recovering, error.failure == .failed else { throw error }
            recovered = try await recoverZIP(result, input: input)
            if recovered == nil { throw error }
        }
        let fast = streamed ? stream.finish() : Self.parseListingFast(result.output)
        guard var listing = fast?.listing ?? Self.parseListing(result.output) else {
            throw EngineError(.notAnArchive)
        }
        if listing.type == "zip", recovered == nil {
            listing.comment = ZipComment.read(atPath: input.path, tailSize: listing.tailSize ?? 0)
        }
        if let tarball = try await tarballListing(listing, input: input, onEntries: onEntries) { return tarball }
        if let onEntries, recovered == nil {
            let remaining = streamed && fast != nil ? stream.takeEntries() : listing.entries
            if !remaining.isEmpty { onEntries(remaining) }
        }
        if Task.isCancelled { throw EngineError(.cancelled) }
        let legacy = fast?.legacy ?? []
        if !legacy.isEmpty {
            // Under a Latin-1 locale 7-Zip maps each byte of an unflagged name to the character with
            // the same number, so the bytes come back intact. Only for reading: the file system
            // rejects those names, so extraction keeps the UTF-8 locale and Stow renames afterwards.
            var latin1 = self
            latin1.locale = "en_US.ISO8859-1"
            let raw = try await latin1.read(["l", "-slt", "-sccUTF-8", input.path], input: input,
                                            password: password)
            if raw.status == 0 || recovered != nil, let rawListing = Self.parseListing(raw.output),
               rawListing.entries.count == listing.entries.count {
                for index in legacy {
                    listing.entries[index].rawPath = rawListing.entries[index].path.data(using: .isoLatin1)
                }
            }
        }
        if let recovered {
            guard recovered.keeps.count == listing.entries.count else { throw EngineError(.failed) }
            listing.entries = zip(listing.entries, recovered.keeps).filter(\.1).map(\.0)
            listing.tailSize = nil // Not foreign data: `ZipRecovery.unreadBytes`.
            listing.recovery = recovered.recovery
        }
        return listing
    }

    /// The tar inside a compressed stream's listing; nil when the name or the contents say it isn't one.
    private func tarballListing(_ stream: ArchiveListing, input: Prepared,
                                onEntries: (@Sendable ([ListedEntry]) -> Void)?) async throws(EngineError) -> ArchiveListing? {
        guard Self.isTarball(name: (input.path as NSString).lastPathComponent) else { return nil }
        let entries = try? await tarballEntries(path: input.path, descriptor: input.descriptor)
        if Task.isCancelled { throw EngineError(.cancelled) }
        guard let entries else { return nil }
        var listing = stream // still "gzip", "xz"…: the format reads as TAR.GZ, TAR.XZ
        listing.entries = entries.map { entry in
            var entry = entry
            entry.packedSize = nil // TAR blocks are not compressed entry sizes.
            return entry
        }
        onEntries?(listing.entries)
        return listing
    }

    func extract(_ archive: URL, into directory: URL, paths: [String] = [], password: String? = nil,
                 progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Extracted {
        try await extract(.file(archive), into: directory, paths: paths, password: password, progress: progress)
    }

    /// What an extraction left out without the archive being at fault.
    struct Extracted: Sendable {
        /// Links 7-Zip refused and Stow could not safely restore.
        var refusedLinks: [RemovedLink] = []
        /// Entries this Mac can't create (see `unwritableOutputs`); 7-Zip went on with the rest.
        var unwritable: [String] = []
        /// The files have the names asked for with `names`, not 7-Zip's reading of them.
        var hasShownNames = false
    }

    /// Extracts with full paths into `directory`. `paths` empty means everything. 7-Zip refuses
    /// contained parent-relative links; verified ones are restored without enabling its unsafe-link
    /// extraction switch. `leavingOut` is set for a recovered ZIP (`ZipRecovery.leftOut`): the damage
    /// it was opened with is accepted, a problem with any file that isn't left out isn't.
    /// `names` are the ones Stow shows, for a ZIP whose own say something else to 7-Zip (`ZipNames`).
    func extract(_ archive: ArchiveInput, into directory: URL, paths: [String] = [], leavingOut: [String]? = nil,
                 names: [ZipNames.Name] = [], password: String? = nil,
                 progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Extracted {
        if Self.isTarball(name: archive.name) {
            return try await extractTarball(archive, into: directory, paths: paths, progress: progress)
        }

        let input = try Prepared(archive)
        defer { input.cleanUp() }
        if LZ4.isStream(atPath: input.path) {
            try await Self.extractLZ4(input.path, into: directory, paths: paths, progress: progress)
            return Extracted()
        }
        var paths = paths, hasShownNames = false
        if !names.isEmpty, leavingOut == nil, input.isPrivate, try ZipNames.write(names, toArchiveAt: input.path) {
            hasShownNames = true
            let listed = Dictionary(grouping: names, by: \.stored).mapValues { $0.map(\.listed) }
            paths = paths.flatMap { listed[$0] ?? [$0] }
        }
        let restoration = ContainedLinkRestoration(in: directory)
        // `-sns-`: on macOS 7-Zip would write HFS+/APFS extended attributes as extra files named
        // "file:com.apple.quarantine", which breaks the seal of every signed app in a disk image.
        var arguments = ["x", "-y", "-aou", "-sns-", "-bso0", "-bsp1", "-sccUTF-8", "-o" + directory.path]
        // A list file instead of arguments: selections can exceed ARG_MAX. 7-Zip refuses the switch
        // that makes `*` and `?` literal when it is given twice.
        var lists: [NameList] = []
        defer { lists.forEach { $0.remove() } }
        if !paths.isEmpty || leavingOut?.isEmpty == false { arguments += NameList.literally }
        arguments.append(input.path)
        if !paths.isEmpty {
            let list = try NameList(paths)
            arguments += list.including
            lists.append(list)
        }
        if let leavingOut, !leavingOut.isEmpty {
            let list = try NameList(leavingOut)
            arguments += list.excluding
            lists.append(list)
        }

        let parser = ProgressParser()
        let result = try await read(arguments, input: input, password: password, onOutput: { chunk in
            if let fraction = parser.consume(chunk) { progress(fraction) }
        })
        let refused = Self.refusedLinks(in: result.errors)
        let unwritable = Self.unwritableOutputs(in: result.errors, under: directory)
        // 7-Zip exits 2 when it refused a link; that alone is containment working, not a failure.
        if leavingOut == nil { try Self.check(result, leaving: refused, unwritable) } else { try Self.check(recovering: result) }
        Self.removeEmptyFolders(leading: unwritable, in: directory)
        guard !refused.isEmpty, let restoration else {
            return Extracted(refusedLinks: refused, unwritable: unwritable, hasShownNames: hasShownNames)
        }
        let verified = try await verifiedRefusedLinks(refused, input: input, password: password, recovering: leavingOut != nil)
        return Extracted(refusedLinks: restoration.finish(refused, verified: verified), unwritable: unwritable, hasShownNames: hasShownNames)
    }

    /// Never trust a diagnostic to replace a file. Confirm a unique clean listed symlink and
    /// compare its actual bounded bytes; HFS+ listings do not include symbolic-link targets.
    private func verifiedRefusedLinks(_ refused: [RemovedLink], input: Prepared, password: String?,
                                      recovering: Bool = false) async throws(EngineError) -> Set<RemovedLink> {
        guard refused.count <= 2_048 else { return [] }
        let result: RunResult
        do {
            result = try await read(["l", "-slt", "-sccUTF-8", input.path], input: input, password: password)
        } catch {
            if error.failure == .cancelled { throw error }
            return []
        }
        guard result.status == 0 || recovering, let listing = Self.parseListing(result.output) else { return [] }
        let entries = Dictionary(grouping: listing.entries) {
            ContainedLinkRestoration.collisionKey(PathContainment.containedPath(for: $0.path))
        }
        var verified = Set<RemovedLink>()
        for link in refused {
            guard !link.path.contains(where: \.isNewline), !link.path.contains("\0"),
                  PathContainment.containedPath(for: link.path) == link.path,
                  let matches = entries[ContainedLinkRestoration.collisionKey(link.path)], matches.count == 1,
                  let entry = matches.first, entry.path == link.path, entry.isSymlink, !entry.isFolder,
                  (1...4_096).contains(entry.size),
                  !link.target.contains("\u{FFFD}"),
                  entry.linkTarget == nil || entry.linkTarget == link.target else { continue }
            do {
                // An include switch keeps a leading '-' or '@' in the entry name literal.
                let bytes = try await read(["x", "-so", "-bd", "-sns-", "-spd", input.path, "-i!" + entry.path],
                                           input: input, password: password, outputLimit: 4_096)
                if recovering { try Self.check(recovering: bytes) }
                if bytes.status == 0 || recovering, Self.refusedLinkBytesMatch(link, entry: entry, bytes: bytes.output) {
                    verified.insert(link)
                }
            } catch {
                if error.failure == .cancelled { throw error }
            }
        }
        return verified
    }

    /// APFS stores a terminating NUL in the symlink data fork and counts it in Size. Its explicit
    /// Symbolic Link field names the actual POSIX target. HFS+/ZIP targets need no terminator.
    static func refusedLinkBytesMatch(_ link: RemovedLink, entry: ListedEntry, bytes: String) -> Bool {
        guard !link.target.isEmpty, !link.target.contains("\0"),
              entry.size == bytes.utf8.count else { return false }
        if bytes == link.target { return true }
        return entry.linkTarget == link.target && bytes == link.target + "\0"
    }

    // MARK: - Output parsing

    /// Parses `7zz l -slt`. Returns nil when the output has no archive section.
    static func parseListing(_ text: String) -> ArchiveListing? {
        guard let (archiveFields, entries) = parseSections(text, item: entry(from:)),
              let type = archiveFields["Type"] else { return nil }
        return ArchiveListing(
            type: type,
            physicalSize: (archiveFields["Total Physical Size"] ?? archiveFields["Physical Size"]).flatMap { Int64($0) },
            entries: archiveFields["Solid"] == "+" ? entries.map { entry in
                var entry = entry
                entry.packedSize = nil
                return entry
            } : entries,
            startOffset: startOffset(archiveFields),
            tailSize: archiveFields["Tail Size"].flatMap { Int64($0) },
            volumes: volumes(archiveFields)
        )
    }

    /// The archive's own fields and what `item` makes of each entry's; nil without an archive section.
    static func parseSections<Item>(_ text: String, item: ([String: String]) -> Item?) -> (archive: [String: String], items: [Item])? {
        var archiveFields: [String: String] = [:]
        var entries: [Item] = []
        var current: [String: String] = [:]
        var section = 0 // 0: preamble, 1: archive properties ("--"), 2: entries ("----------")
        var blocks = HeaderBlocks()

        func flush() {
            // Single-stream formats (xz, gzip, bzip2…) list their one item without a name.
            if section == 2, !current.isEmpty, current["Path"] == nil, let archive = archiveFields["Path"] {
                current["Path"] = innerName(of: archive)
            }
            if section == 2, let entry = item(current) { entries.append(entry) }
            current = [:]
        }

        // Split on the byte: as Characters, "\r\n" is one unit, and names can end in "\r" ("Icon\r",
        // HFS+'s private folder) — those keep it; other lines lose a stray carriage return.
        for raw in text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            let decoded = Substring(decoding: raw, as: UTF8.self)
            let line = decoded.hasSuffix("\r") && !decoded.hasPrefix("Path = ") ? decoded.dropLast() : decoded
            if line == "--" && section == 0 {
                section = 1
                continue
            }
            if section == 1 {
                if blocks.skips(isOpening: line == "{", isClosing: line == "}") { continue }
            } else if section == 2, line == "}" || line == "----------" {
                // Not an entry's line: the entries so far were text inside a several-line archive
                // property that closed itself early (`HeaderBlocks`).
                entries = []
                current = [:]
                blocks.sealed = true
                if line == "}" { section = 1 }
                continue
            }
            if line == "----------" && section == 1 {
                section = 2
                continue
            }
            guard section > 0 else { continue }
            if line.isEmpty {
                flush()
                continue
            }
            guard let separator = line.range(of: " = ") ?? line.range(of: " =", options: .anchored.union(.backwards)) else {
                continue
            }
            let key = String(line[..<separator.lowerBound])
            let value = String(line[separator.upperBound...])
            if section == 1 {
                blocks.sawProperty(isEmpty: value.isEmpty, isDiagnostic: key == "ERROR" || key == "WARNING")
                if blocks.sealed { continue }
                archiveFields[key] = archiveFields[key] ?? value
            } else {
                if key == "Path" { flush() }
                current[key] = value
            }
        }
        flush()
        return archiveFields["Type"] == nil ? nil : (archiveFields, entries)
    }

    /// Where the archive starts in the file. 7-Zip says "Offset" when it found the archive after
    /// other data, and "Embedded Stub Size" for a ZIP whose offsets already count a stub (SFX). In a
    /// set of ZIP parts that is the marker the first one starts with, not data of someone else's.
    static func startOffset(_ fields: [String: String]) -> Int64? {
        if volumes(fields) != nil { return nil }
        let offset = (fields["Offset"].flatMap { Int64($0) } ?? 0) + (fields["Embedded Stub Size"].flatMap { Int64($0) } ?? 0)
        return offset > 0 ? offset : nil
    }

    /// How many files 7-Zip read the archive from. It counts 1 for an ordinary RAR.
    static func volumes(_ fields: [String: String]) -> Int? {
        fields["Volumes"].flatMap { Int($0) }.flatMap { $0 > 1 ? $0 : nil }
    }

    /// What 7-Zip names a compressed stream's content: "logs.tar.xz" → "logs.tar", "a.tgz" → "a.tar".
    static func innerName(of archive: String) -> String {
        let name = (archive as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let stem = (name as NSString).deletingPathExtension
        if ["tgz", "tbz", "tbz2", "txz", "tzst", "taz", "tlz4"].contains(ext) { return stem + ".tar" }
        return stem.isEmpty || stem == "." || stem == ".." ? name : stem
    }

    private static func entry(from fields: [String: String]) -> ListedEntry? {
        guard let path = fields["Path"], !path.isEmpty else { return nil }
        let attributes = fields["Attributes"] ?? ""
        // "D drwxr-xr-x", " lrwxr-xr-x", "A -rw-r--r--": DOS flags, then a Unix mode string.
        // HFS+ and APFS images report the mode on its own ("Mode = lrwxr-xr-x") instead.
        let mode = fields["Mode"] ?? attributes.split(separator: " ").last.map(String.init) ?? ""
        let isFolder = fields["Folder"] == "+" || attributes.hasPrefix("D") || mode.hasPrefix("d")
        let link = fields["Symbolic Link"].flatMap { $0.isEmpty ? nil : $0 }
        return ListedEntry(
            path: path,
            isFolder: isFolder,
            isSymlink: link != nil || (mode.count == 10 && mode.hasPrefix("l")),
            linkTarget: link,
            size: fields["Size"].flatMap { Int64($0) } ?? 0,
            packedSize: fields["Packed Size"].flatMap { Int64($0) },
            modified: fields["Modified"].flatMap(parseDate),
            isEncrypted: fields["Encrypted"] == "+",
            hasBackslashes: hasBackslashes(path, hostOS: fields["Host OS"])
        )
    }

    /// Whether an entry's name uses "\\" between folders: only names written on DOS or Windows do.
    static func hasBackslashes(_ path: String, hostOS: String?) -> Bool? {
        guard let hostOS, ["FAT", "VFAT", "NTFS", "HPFS"].contains(hostOS), path.utf8.contains(UInt8(ascii: "\\")) else { return nil }
        return true
    }

    /// "2026-10-20 00:13:47" or "2026-10-20 00:13:47.2028110", local time.
    static func parseDate(_ text: String) -> Date? {
        let parts = text.split(whereSeparator: { $0 == "-" || $0 == " " || $0 == ":" || $0 == "." })
        guard parts.count >= 6 else { return nil }
        let numbers = parts.prefix(6).compactMap { Int($0) }
        guard numbers.count == 6 else { return nil }
        var components = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2],
                                        hour: numbers[3], minute: numbers[4], second: numbers[5])
        if parts.count > 6, let fraction = Double("0." + parts[6]) {
            components.nanosecond = Int(fraction * 1_000_000_000)
        }
        return Calendar(identifier: .gregorian).date(from: components)
    }

    /// "ERROR: Dangerous link path was ignored : Docs/link : ../../../etc/passwd"
    static func refusedLinks(in errors: String) -> [RemovedLink] {
        errors.split(whereSeparator: \.isNewline).compactMap { line in
            guard let range = line.range(of: "Dangerous link path was ignored : ") else { return nil }
            let rest = line[range.upperBound...]
            guard let separator = rest.range(of: " : ") else { return nil }
            return RemovedLink(path: PathContainment.containedPath(for: String(rest[..<separator.lowerBound])),
                               target: String(rest[separator.upperBound...]))
        }
    }

    /// "ERROR: Cannot open output file : errno=63 : File name too long : /…/Extract-…/a/b.txt".
    /// Names and paths this Mac can't create stop only that entry: a path over 1,024 bytes, a file
    /// where the path needs a folder of the same name, or a name the volume refuses. Disk full,
    /// permissions and the rest still fail the extraction.
    static func unwritableOutputs(in errors: String, under directory: URL) -> [String] {
        let roots = Set([directory.path, PathContainment.resolvedPath(directory.path)]).map { $0 + "/" }
        return errors.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard isUnwritable(line), let start = line.range(of: " : /") else { return nil }
            let path = String(line[line.index(after: start.lowerBound)...].dropFirst(2))
            guard let root = roots.first(where: path.hasPrefix) else { return nil }
            return String(path.dropFirst(root.count))
        }
    }

    /// 7-Zip makes an entry's folders before it finds it can't create the entry itself. Take away
    /// the ones left empty, so a path that was too long leaves nothing behind. `rmdir` never
    /// removes anything with contents, nor the file that stood in a folder's way.
    static func removeEmptyFolders(leading unwritable: [String], in directory: URL) {
        for path in unwritable {
            var folders = path.split(separator: "/").dropLast()
            while !folders.isEmpty {
                let folder = directory.path + "/" + folders.joined(separator: "/")
                if rmdir(folder) != 0, errno != ENOENT, errno != ENAMETOOLONG { break }
                folders.removeLast()
            }
        }
    }

    static func isUnwritable(_ line: Substring) -> Bool {
        let prefix = "ERROR: Cannot open output file : errno="
        guard line.hasPrefix(prefix), let digits = line.dropFirst(prefix.count).split(separator: " ").first,
              let code = Int32(digits) else { return false }
        return [ENAMETOOLONG, ENOTDIR, EISDIR, EILSEQ].contains(code)
    }

    /// What stopped 7-Zip altogether, rather than one entry ("ERROR: …"): the line below
    /// "System ERROR:", such as "errno=28 : No space left on device", or an error of its own. It exits
    /// 2 either way, and whatever it hadn't written yet is missing.
    static func stoppingError(in errors: String) -> String? {
        let lines = errors.split(whereSeparator: \.isNewline)
        guard let index = lines.firstIndex(where: { line in
            ["System ERROR:", "Internal Error", "Unknown Error"].contains(where: line.hasPrefix)
        }) else { return nil }
        let reason = lines[index].hasPrefix("System ERROR:") ? index + 1 : index
        return String(lines[min(reason, lines.count - 1)])
    }

    /// A full disk, as what stopped 7-Zip or as what kept one entry from being created:
    /// "ERROR: Cannot open output file : errno=28 : No space left on device : /…/b.txt".
    static func ranOutOfSpace(_ errors: String) -> Bool {
        let codes = [ENOSPC, EDQUOT].map { "errno=\($0)" }
        if let reason = stoppingError(in: errors), codes.contains(where: { reason.hasPrefix($0 + " ") }) { return true }
        return errors.split(whereSeparator: \.isNewline).contains { line in
            // The code comes before the path, whose name could hold anything.
            let parts = line.split(separator: " : ", maxSplits: 2)
            return line.hasPrefix("ERROR:") && parts.count == 3 && codes.contains { parts[1] == $0 }
        }
    }

    /// `check`, except that refused links and unwritable entries alone (7-Zip exits 2 for them)
    /// are what's left out of the output, not a failure. Stopped early, it left out more than those.
    static func check(_ result: RunResult, leaving refused: [RemovedLink], _ unwritable: [String]) throws(EngineError) {
        let otherErrors = result.errors.split(whereSeparator: \.isNewline).filter {
            $0.hasPrefix("ERROR:") && !$0.contains("Dangerous link path was ignored") && !isUnwritable($0)
        }
        let accounted = (!refused.isEmpty || !unwritable.isEmpty) && stoppingError(in: result.errors) == nil
        guard result.status != 0, !(result.status == 2 && otherErrors.isEmpty && accounted) else { return }
        try check(result)
    }

    /// The part 7-Zip looked for beside the others: "Missing volume : Name.part4.rar", with "ERROR = "
    /// before it in a listing. Numbered parts are joined before 7-Zip sees them (`SplitArchive`).
    static func missingVolume(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            for start in ["Missing volume : ", "ERROR = Missing volume : "] where line.hasPrefix(start) {
                return (String(line.dropFirst(start.count)) as NSString).lastPathComponent
            }
        }
        return nil
    }

    /// The archive itself is cut off or broken, not only a file in it.
    static let structuralErrors = ["Unexpected end of archive", "Headers Error"]

    static func check(_ result: RunResult) throws(EngineError) {
        guard result.status != 0 else { return }
        if ranOutOfSpace(result.errors) { throw EngineError(.diskFull) }
        let all = result.output + "\n" + result.errors
        // Before the password: a file cut off by a missing part reads as a wrong one.
        if let name = missingVolume(in: all) { throw EngineError.missingParts([name]) }
        // Before damage: a wrong password on encrypted 7z contents reads
        // "Data Error in encrypted file. Wrong password? : …".
        if all.contains("Wrong password") { throw EngineError(.wrongPassword) }
        if all.contains("Missing volume") { throw EngineError(.missingVolume) }
        if let structural = structuralErrors.first(where: all.contains) {
            throw EngineError(.failed, structural)
        }
        if let damaged = result.errors.split(whereSeparator: \.isNewline).first(where: { line in
            ["Data Error", "CRC Failed", "Unexpected end of data"].contains(where: line.contains)
        }) {
            throw EngineError(.failed, String(damaged))
        }
        // With `-bso0` the prompt itself isn't printed; 7-Zip reads EOF from standard input (the
        // only thing it reads there) and stops with "Break signaled". Cancelling never gets here.
        if all.contains("Enter password") || all.contains("Can not open encrypted archive")
            || all.contains("Break signaled") {
            throw EngineError(.passwordRequired)
        }
        if all.contains("Cannot open the file as") || all.contains("Can not open the file as")
            || all.contains("Is not archive") {
            throw EngineError(.notAnArchive)
        }
        let detail = stoppingError(in: result.errors) ?? result.errors.split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("ERROR:") }
            .map { String($0.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces) }
        throw EngineError(.failed, detail.map { String(localized: "7-Zip couldn’t finish: \($0)") })
    }

    // MARK: - Process

    /// Some ZIPs retain ZIP-relative offsets after a media prefix is prepended (#207).
    /// Normal autodetection refuses them under an archive extension. Only after an open failure,
    /// ask the ZIP handler to search the prepared file; it still validates the archive itself.
    /// Keep this in the sandboxed read path, never in archive creation or mutation.
    func read(_ arguments: [String], input: Prepared, password: String?,
              onRetry: (@Sendable () -> Void)? = nil,
              onOutput: (@Sendable (Data) -> Void)? = nil,
              outputLimit: Int? = nil) async throws(EngineError) -> RunResult {
        if Task.isCancelled { throw EngineError(.cancelled) }
        input.rewind()
        let result = try await run(arguments, input: input.descriptor, parts: input.parts, password: password, onOutput: onOutput,
                                   outputLimit: outputLimit)
        if !input.parts.isEmpty {
            guard Self.refusesInput(result), try input.copyParts() else { return result }
            onRetry?()
            return try await run(arguments, input: nil, password: password, onOutput: onOutput, outputLimit: outputLimit)
        }
        guard Self.shouldScanForZIP(result),
              arguments.filter({ $0.hasPrefix("-t") }).allSatisfy({ $0 == "-tzip" }),
              let size = try? URL(filePath: input.path).resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0 else { return result }
        if Task.isCancelled { throw EngineError(.cancelled) }
        onRetry?()
        return try await run(arguments.filter { $0 != "-tzip" } + ["-tzip:s\(size)b"],
                             input: input.descriptor, password: password, onOutput: onOutput, outputLimit: outputLimit)
    }

    /// Whether macOS kept 7-Zip from opening the archive, before anything in it was read.
    static func refusesInput(_ result: RunResult) -> Bool {
        result.status != 0 && ["errno=\(EPERM) : ", "errno=\(EACCES) : "].contains(where: result.errors.contains)
            && [" : opening : ", "Cannot open the file as archive"].contains(where: result.errors.contains)
    }

    static func shouldScanForZIP(_ result: RunResult) -> Bool {
        // A recognized archive (including a damaged one) must not be replaced by another archive
        // found in its payload. In particular, do not merge failed listing chunks into a retry.
        guard !result.output.contains("\nType = "), !result.output.contains("\n----------") else { return false }
        do {
            try check(result)
            return false
        } catch {
            return error.failure == .notAnArchive
        }
    }

    struct RunResult: Sendable {
        var status: Int32
        var output: String
        var errors: String
        /// What Stow's own reader found when the tar came out of an LZ4 file.
        var lz4: LZ4.Summary? = nil
    }

    /// Runs `7zz` to completion. Cancelling the calling task terminates it. A password, when given,
    /// is answered on standard input rather than put on the command line where `ps` could see it.
    /// `posix_spawn` rather than `Process`, which closes every descriptor but 0–2 in the child.
    /// `directory` is the child's working directory.
    /// The child gets the descriptors of `parts` under the numbers they have here.
    func run(_ arguments: [String], input: Int32?, parts: [ArchiveInput.Part] = [], password: String?, in directory: URL? = nil,
             onOutput: (@Sendable (Data) -> Void)? = nil, outputLimit: Int? = nil) async throws(EngineError) -> RunResult {
        var stdinPipe: [Int32] = [-1, -1], stdoutPipe: [Int32] = [-1, -1], stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            throw EngineError(.failed, String(cString: strerror(errno)))
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], 2)
        // Duplicated above 3 first, so dup2 onto 3 never collides with the source.
        let spare = input.map { fcntl($0, F_DUPFD_CLOEXEC, 10) } ?? -1
        if spare >= 0 { posix_spawn_file_actions_adddup2(&actions, spare, 3) }
        for part in parts { posix_spawn_file_actions_addinherit_np(&actions, part.handle.fileDescriptor) }
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory.path) }
        var attributes = Self.childAttributes()
        defer { posix_spawnattr_destroy(&attributes) }

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.merging(locale.map { ["LC_ALL": $0, "LANG": $0] } ?? [:]) { $1 }
            .map { strdup("\($0)=\($1)") } + [nil]
        defer { (argv + environment).forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable.path, &actions, &attributes, argv, environment)
        for fd in [stdinPipe[0], stdoutPipe[1], stderrPipe[1], spare] where fd >= 0 { close(fd) }
        let toChild = FileHandle(fileDescriptor: stdinPipe[1], closeOnDealloc: true)
        let fromChild = FileHandle(fileDescriptor: stdoutPipe[0], closeOnDealloc: true)
        let errorsFromChild = FileHandle(fileDescriptor: stderrPipe[0], closeOnDealloc: true)
        guard spawned == 0 else {
            throw spawned == ENOENT || spawned == EACCES
                ? EngineError(.engineMissing)
                : EngineError(.failed, String(cString: strerror(spawned)))
        }

        // Without a password, EOF makes 7-Zip give up at its prompt instead of waiting forever.
        if let password { try? toChild.write(contentsOf: Data((password + "\n").utf8)) }
        try? toChild.close()

        let collected = Mutex((output: Data(), errors: Data()))
        let child = ChildProcess(pid)
        let outputDone = drain(fromChild) { chunk in
            let overflow = collected.withLock { data in
                if let outputLimit {
                    data.output.append(chunk.prefix(max(0, outputLimit + 1 - data.output.count)))
                    return data.output.count > outputLimit
                }
                data.output.append(chunk)
                return false
            }
            if overflow { child.terminate() }
            onOutput?(chunk)
        }
        let errorsDone = drain(errorsFromChild) { chunk in
            collected.withLock { $0.errors.append(chunk) }
        }

        let status = await withTaskCancellationHandler {
            if Task.isCancelled { child.terminate() }
            let status = await child.exitStatus()
            await outputDone.value
            await errorsDone.value
            return status
        } onCancel: {
            child.terminate()
        }

        if Task.isCancelled { throw EngineError(.cancelled) }
        let (out, err) = collected.withLock { ($0.output, $0.errors) }
        return RunResult(status: status, output: String(decoding: out, as: UTF8.self),
                         errors: String(decoding: err, as: UTF8.self))
    }

    /// What every 7zz starts with: no descriptor but the ones it's given, and SIGTERM let through.
    /// macOS blocks signals on the threads tasks run on, and a child inherits that. Left alone, a
    /// cancelled 7zz never sees SIGTERM and works on to the end (#419).
    static func childAttributes() -> posix_spawnattr_t? {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        var blocked = sigset_t()
        pthread_sigmask(SIG_BLOCK, nil, &blocked)
        sigdelset(&blocked, SIGTERM)
        posix_spawnattr_setsigmask(&attributes, &blocked)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK))
        return attributes
    }

    /// Reads a pipe until EOF on GCD's handler queue; the returned task finishes at EOF.
    private func drain(_ handle: FileHandle, _ onChunk: @escaping @Sendable (Data) -> Void) -> Task<Void, Never> {
        let stream = AsyncStream<Data> { continuation in
            handle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(chunk)
                }
            }
        }
        return Task {
            for await chunk in stream { onChunk(chunk) }
        }
    }

    /// What 7-Zip opens. A real engine-owned file lets the sandboxed child reopen app-private XPC
    /// inputs: resolving /dev/fd took path access the child lacked (#112). A set's parts can be many
    /// gigabytes, so those are links to the descriptors first, and files only if that is refused.
    struct Prepared {
        let path: String
        let descriptor: Int32?
        /// The descriptors that `folder` has links to.
        let parts: [ArchiveInput.Part]
        private let folder: URL?

        init(_ input: ArchiveInput) throws(EngineError) {
            switch input {
            case .file(let url):
                path = url.path
                descriptor = nil
                parts = []
                folder = nil
            case .descriptor(let handle, let name):
                let folder = try Self.makeFolder()
                let copy = folder.appending(path: Self.fileName(name))
                do { try Self.copy(handle, to: copy) } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
                path = copy.path
                descriptor = nil
                parts = []
                self.folder = folder
            case .parts(let parts):
                guard let first = parts.first else { throw EngineError(.failed) }
                let folder = try Self.makeFolder()
                for part in parts where symlink("/dev/fd/\(part.handle.fileDescriptor)", folder.appending(path: Self.fileName(part.name)).path) != 0 {
                    let error = EngineError(errno: errno)
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
                path = folder.appending(path: Self.fileName(first.name)).path
                descriptor = nil
                self.parts = parts
                self.folder = folder
            }
        }

        /// A copy only this operation uses, which may be changed.
        var isPrivate: Bool { folder != nil && parts.isEmpty }

        /// A link opens with the position its descriptor has, wherever the last reader left that.
        func rewind() { for part in parts { lseek(part.handle.fileDescriptor, 0, SEEK_SET) } }

        /// Puts a file in the place of every link. False when there are none (any more).
        func copyParts() throws(EngineError) -> Bool {
            guard let folder else { return false }
            var copied = false
            for part in parts {
                let url = folder.appending(path: Self.fileName(part.name))
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { continue }
                unlink(url.path)
                try Self.copy(part.handle, to: url)
                copied = true
            }
            return copied
        }

        func cleanUp() {
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }

        private static func makeFolder() throws(EngineError) -> URL {
            let folder = FileManager.default.temporaryDirectory
                .appending(path: "stow-in-\(UUID().uuidString)", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw EngineError(error) }
            return folder
        }

        private static func fileName(_ name: String) -> String {
            let name = (name as NSString).lastPathComponent
            return name.isEmpty || name == "." || name == ".." ? "archive" : name
        }

        private static func copy(_ handle: FileHandle, to url: URL) throws(EngineError) {
            do {
                let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw EngineError(errno: errno) }
                let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? output.close() }
                var offset: off_t = 0
                var buffer = [UInt8](repeating: 0, count: 1_048_576)
                while true {
                    if Task.isCancelled { throw EngineError(.cancelled) }
                    let count = buffer.withUnsafeMutableBytes {
                        pread(handle.fileDescriptor, $0.baseAddress, $0.count, offset)
                    }
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw EngineError(.failed, String(cString: strerror(errno)))
                    }
                    if count == 0 { break }
                    try output.write(contentsOf: Data(buffer.prefix(count)))
                    offset += off_t(count)
                }
                try output.close()
            } catch { throw EngineError(error) }
        }
    }
}

/// A spawned 7zz: waits for it off the cooperative pool, and stops it at most once while running.
nonisolated final class ChildProcess: Sendable {
    private let pid: pid_t
    private let running = Mutex(true)

    init(_ pid: pid_t) { self.pid = pid }

    func exitStatus() async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                // Wait without collecting it first. Once a child is collected, the system may give its
                // number to another process, and a cancellation arriving then would stop that one.
                var info = siginfo_t()
                while waitid(P_PID, id_t(self.pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
                let status = self.running.withLock { running in
                    var status: Int32 = 0
                    while waitpid(self.pid, &status, 0) == -1, errno == EINTR {}
                    running = false
                    return status
                }
                // Normal exit → its code; killed by a signal → -1.
                continuation.resume(returning: status & 0x7f == 0 ? (status >> 8) & 0xff : -1)
            }
        }
    }

    func terminate() {
        running.withLock { if $0 { kill(pid, SIGTERM) } }
    }
}

/// `-bsp1` progress is a stream of backspace-erased fragments like "  4% 3 - big.bin".
nonisolated final class ProgressParser: Sendable {
    private let state = Mutex((pending: "", last: -1))

    /// Returns a new fraction when the percentage advanced.
    func consume(_ chunk: Data) -> Double? {
        state.withLock { state in
            state.pending += String(decoding: chunk, as: UTF8.self)
            let fragments = state.pending.split(omittingEmptySubsequences: false) {
                $0 == "\u{8}" || $0 == "\r" || $0 == "\n"
            }
            state.pending = fragments.last.map(String.init) ?? ""
            var latest: Int?
            for fragment in fragments.dropLast() {
                if let percent = Self.percent(in: fragment) { latest = percent }
            }
            guard let latest, latest > state.last else { return nil }
            state.last = latest
            return Double(latest) / 100
        }
    }

    private static func percent(in fragment: Substring) -> Int? {
        let trimmed = fragment.drop { $0 == " " }
        guard let end = trimmed.firstIndex(of: "%") else { return nil }
        return Int(trimmed[..<end]).flatMap { (0...100).contains($0) ? $0 : nil }
    }
}
