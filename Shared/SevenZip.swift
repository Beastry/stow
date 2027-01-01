import Foundation
import Synchronization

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
            bundle.bundleURL.appending(path: EngineContract.bundlePath + "/Contents/MacOS/7zz"),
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
    /// proven of a damaged ZIP or RAR (`ArchiveRecovery`); entries handed over on the way
    /// are provisional then, as they are for any listing that hasn't finished.
    /// `isPart`: the archive is all there is of a numbered set, so when it ends early, parts can be missing.
    func list(_ archive: ArchiveInput, password: String? = nil, streamed: Bool = true, recovering: Bool = false,
              isPart: Bool = false, onEntries: (@Sendable ([ListedEntry]) -> Void)? = nil) async throws(EngineError) -> ArchiveListing {
        try await reading(archive) { input throws(EngineError) in
            try await list(input, password: password, streamed: streamed, recovering: recovering,
                           isPart: isPart || input.isNumbered, onEntries: onEntries)
        }
    }

    private func list(_ input: Prepared, password: String?, streamed: Bool, recovering: Bool, isPart: Bool,
                      onEntries: (@Sendable ([ListedEntry]) -> Void)?) async throws(EngineError) -> ArchiveListing {
        if input.isLZ4 {
            let listing = try Self.listLZ4(input.path)
            if let tarball = try await tarballListing(listing, input: input, isPart: isPart, onEntries: onEntries) { return tarball }
            onEntries?(listing.entries)
            return listing
        }
        let arguments = ["l", "-slt", "-sccUTF-8", input.path]
        let stream = streamed ? ListingStream(onEntries: onEntries) : nil
        var result = try await read(arguments, input: input, password: password, listing: stream)
        let parsed = stream?.finish()
        if stream?.isCut == true, result.status != 0 || parsed == nil {
            // Rare: 7-Zip had something to say about the archive, or its text isn't what it seemed
            // to be. Everything below goes by the whole text then.
            result = try await read(arguments, input: input, password: password)
        }
        var recovered: (recovery: ArchiveRecovery, keeps: [Bool])?
        // Of numbered parts, the last one could be missing.
        let end = !isPart || input.hasEveryPart ? Self.tarEnd(of: result, size: input.size) : nil
        do {
            if end == nil { try Self.check(result) }
        } catch {
            guard recovering, error.failure == .failed else { throw error }
            recovered = try await recover(result, input: input, mayLackParts: isPart && !input.hasEveryPart)
            if recovered == nil { throw error }
        }
        let fast = parsed ?? (streamed ? nil : Self.parseListingFast(result.output))
        guard var listing = fast?.listing ?? Self.parseListing(result.output) else {
            throw EngineError(.notAnArchive)
        }
        if Self.isOnlyPartitions(listing, output: result.output, name: input.path) { throw EngineError(.notAnArchive) }
        if listing.type == "zip", recovered == nil {
            listing.comment = input.zipComment(tailSize: listing.tailSize ?? 0)
        }
        if let tarball = try await tarballListing(listing, input: input, isPart: isPart, onEntries: onEntries) { return tarball }
        if listing.type == "tar" { Self.addStoredNames(to: &listing.entries) }
        if let end = end ?? (recovered == nil ? Self.end(of: listing, in: input) : nil) {
            listing.end = end
            listing.tailSize = nil // Not foreign data.
        }
        if let onEntries, recovered == nil {
            if let stream, parsed != nil { stream.deliverRest() } else if !listing.entries.isEmpty { onEntries(listing.entries) }
        }
        if Task.isCancelled { throw EngineError(.cancelled) }
        let legacy = fast?.legacy ?? []
        if !legacy.isEmpty {
            // Under a Latin-1 locale 7-Zip maps each byte of an unflagged name to the character with
            // the same number, so the bytes come back intact. Only for reading: the file system
            // rejects those names, so extraction keeps the UTF-8 locale and Stow renames afterwards.
            var latin1 = self
            latin1.locale = "en_US.ISO8859-1"
            let raw = try await latin1.read(arguments, input: input, password: password)
            if raw.status == 0 || recovered != nil,
               let rawListing = Self.parseListingFast(raw.output)?.listing ?? Self.parseListing(raw.output),
               rawListing.entries.count == listing.entries.count {
                for index in legacy {
                    listing.entries[index].rawPath = rawListing.entries[index].path.data(using: .isoLatin1)
                }
            }
        }
        if let recovered {
            guard recovered.keeps.count == listing.entries.count else { throw EngineError(.failed) }
            listing.entries = zip(listing.entries, recovered.keeps).filter(\.1).map(\.0)
            listing.tailSize = nil // Not foreign data: `ArchiveRecovery.unreadBytes`.
            listing.recovery = recovered.recovery
        }
        return listing
    }

    /// A disk image with several volumes, or one 7-Zip can't read (ExFAT), lists as its raw parts,
    /// "0.MBR" and "4.hfs". 7-Zip puts a "----" line before the volume it did open. People who look
    /// for partitions in other files (".img") still get them.
    private static func isOnlyPartitions(_ listing: ArchiveListing, output: String, name: String) -> Bool {
        ["Dmg", "GPT", "MBR", "APM"].contains(listing.type) && DiskImageCheck.isDiskImage(URL(filePath: name))
            && !output.contains("\n----\n")
    }

    /// The tar inside a compressed stream's listing; nil when the name or the contents say it isn't one.
    /// A damaged stream that no tar can be read from shows as the one file it is, also in numbered parts,
    /// unless they could be cut off: then a part is missing.
    private func tarballListing(_ stream: ArchiveListing, input: Prepared, isPart: Bool,
                                onEntries: (@Sendable ([ListedEntry]) -> Void)?) async throws(EngineError) -> ArchiveListing? {
        guard Self.isTarball(input, named: (input.path as NSString).lastPathComponent) else { return nil }
        let entries: [ListedEntry]?, end: ArchiveEnd?
        do {
            (entries, end) = try await tarballEntries(input, mayLackParts: isPart && !input.hasEveryPart, onEntries: onEntries)
        } catch {
            if isPart, error.failure != .failed { throw error }
            (entries, end) = (nil, nil)
        }
        if Task.isCancelled { throw EngineError(.cancelled) }
        guard let entries else { return nil }
        var listing = stream // still "gzip", "xz"…: the format reads as TAR.GZ, TAR.XZ
        listing.entries = entries
        listing.end = end
        Self.addStoredNames(to: &listing.entries)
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
        var end: ArchiveEnd?
    }

    /// What 7-Zip says of a link it doesn't make: one that leads out or up ("../lib/a" too), and one that goes
    /// through another link, as in every framework. Its `-snld` switch would allow them, and must stay out: from
    /// 10 on, a TAR can have links made *through* links, which puts them and hard links outside the folder.
    /// `ContainedLinkRestoration` makes the ones that stay inside.
    static let refusals = ["Dangerous link path was ignored", "Dangerous link via another link was ignored"]

    /// Extracts with full paths into `directory`. `paths` empty means everything. 7-Zip refuses
    /// links like "a/../b" even when they stay inside; verified ones are restored without enabling its
    /// unsafe-link extraction switch (`refusals`). `leavingOut` is set for a recovered archive (`ArchiveRecovery.leftOut`): the damage
    /// it was opened with is accepted, a problem with any file that isn't left out isn't.
    /// `names` are the ones Stow shows, for a ZIP whose own say something else to 7-Zip (`ZipNames`).
    /// `hasRepeats`: `ExtractRequest.hasRepeats`.
    func extract(_ archive: ArchiveInput, into directory: URL, paths: [String] = [], leavingOut: [String]? = nil,
                 names: [ZipNames.Name] = [], hasRepeats: Bool = false, password: String? = nil,
                 progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Extracted {
        try await reading(archive) { input throws(EngineError) in
            if Self.isTarball(input, named: archive.name),
               let extracted = try await extractTarball(input, into: directory, paths: paths, hasRepeats: hasRepeats, progress: progress) {
                return extracted
            }
            return try await extract(input, into: directory, paths: paths, leavingOut: leavingOut, names: names, hasRepeats: hasRepeats,
                                     password: password, progress: progress)
        }
    }

    private func extract(_ input: Prepared, into directory: URL, paths: [String], leavingOut: [String]?,
                         names: [ZipNames.Name], hasRepeats: Bool, password: String?,
                         progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Extracted {
        if input.isLZ4 {
            try await Self.extractLZ4(input.path, into: directory, paths: paths, progress: progress)
            return Extracted()
        }
        var input = input, paths = paths, hasShownNames = false
        // Writing names changes the file, so never the one that was opened.
        let copy = names.isEmpty || leavingOut != nil ? nil : try input.privateCopy()
        defer { copy?.cleanUp() }
        if let copy, try ZipNames.write(names, toArchiveAt: copy.path) {
            input = copy
            hasShownNames = true
            let listed = Dictionary(grouping: names, by: \.stored).mapValues { $0.map(\.listed) }
            paths = paths.flatMap { listed[$0] ?? [$0] }
        }
        let restoration = ContainedLinkRestoration(in: directory)
        // `-sns-`: on macOS 7-Zip would write HFS+/APFS extended attributes as extra files named
        // "file:com.apple.quarantine", which breaks the seal of every signed app in a disk image.
        let listing = ["l", "-slt", "-sccUTF-8", input.path]
        let replaces = hasRepeats ? Self.replacesRepeats(in: try await read(listing, input: input, password: password).output) : false
        var arguments = ["x", "-y", replaces ? "-aoa" : "-aou", "-sns-", "-bso0", "-bsp1", "-sccUTF-8", "-o" + directory.path]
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
        // Nor is what follows a compressed file: gunzip leaves out padding and signatures as well.
        let isWhole = input.start == .stream && Self.isIntact(result)
        var end: ArchiveEnd?
        if leavingOut == nil, Self.end(in: result.errors) != nil || Self.mayBeFilesInARow(input.head(16)) {
            let listed = try await read(listing, input: input, password: password)
            end = Self.tarEnd(of: listed, size: input.size) ?? (listed.status == 0 ? Self.end(of: Self.parseListing(listed.output), in: input) : nil)
        }
        if isWhole, result.status == 2, !input.endsInZeros { end = .moreData }
        if let leavingOut { try Self.check(recovering: result, leavingOut: leavingOut) } else if !isWhole {
            do {
                try Self.check(result, leaving: refused, unwritable, end: end)
            } catch {
                guard try await areOnlyOthersDamaged(in: result, input: input, paths: paths, password: password) else {
                    throw try await reason(for: error, in: result, input: input, paths: paths, password: password)
                }
            }
        }
        Self.removeEmptyFolders(leading: unwritable, in: directory)
        guard !refused.isEmpty, let restoration else {
            return Extracted(refusedLinks: refused, unwritable: unwritable, hasShownNames: hasShownNames, end: end)
        }
        let listed = try await confirm(refused, input: input, password: password, leavingOut: leavingOut, end: end)
        return Extracted(refusedLinks: restoration.finish(refused, listed), unwritable: unwritable, hasShownNames: hasShownNames, end: end)
    }

    /// Never trust a diagnostic to replace a file. Confirm a unique clean listed symlink and
    /// compare its actual bounded bytes; HFS+ listings do not include symbolic-link targets.
    private func confirm(_ refused: [RemovedLink], input: Prepared, password: String?,
                         leavingOut: [String]?, end: ArchiveEnd?) async throws(EngineError) -> ListedLinks {
        do {
            let result = try await read(["l", "-slt", "-sccUTF-8", input.path], input: input, password: password)
            guard result.status == 0 || leavingOut != nil || end != nil else { return ListedLinks() }
            var links = Self.listed(refused, in: result.output)
            if !links.areTargetsListed {
                let unread = links.symbolic.count > 2_048 ? [] : links.symbolic
                links.symbolic = try await matching(unread[...], input: input, password: password, leavingOut: leavingOut)
            }
            return links
        } catch {
            if error.failure == .cancelled { throw error }
            return ListedLinks()
        }
    }

    /// Refused links that the archive's own listing knows, in its order.
    struct ListedLinks: Sendable {
        var symbolic: [(link: RemovedLink, entry: ListedEntry)] = []
        /// Not restored: one 7-Zip refuses is to a symbolic link, or stored through one.
        var hard: [RemovedLink] = []
        /// A TAR has the target in the entry's header, which is what the listing shows.
        var areTargetsListed = false
    }

    /// Only where the archive has one entry for the place, as a disk sees it: 7-Zip numbers the second.
    static func listed(_ refused: [RemovedLink], in output: String) -> ListedLinks {
        let links = Dictionary(grouping: refused) { PathParts.diskKey($0.path) }
        guard refused.count <= 50_000, let (archive, entries) = parseSections(output, item: { fields in
            entry(from: fields).map { (entry: $0, isHardLink: fields["Hard Link"]?.isEmpty == false) }
        }) else { return ListedLinks() }
        let keys = entries.map { PathParts.diskKey(PathContainment.containedPath(for: $0.entry.path)) }
        let counts = Dictionary(keys.lazy.filter { links[$0] != nil }.map { ($0, 1) }, uniquingKeysWith: +)
        var listed = ListedLinks(areTargetsListed: archive["Type"] == "tar")
        for ((entry, isHardLink), key) in zip(entries, keys) where counts[key] == 1 {
            guard let link = links[key], link.count == 1, let link = link.first,
                  !link.path.contains(where: \.isNewline), !link.path.contains("\0"), !link.target.contains("\u{FFFD}"),
                  PathContainment.containedPath(for: entry.path) == link.path, !entry.isFolder else { continue }
            if isHardLink {
                listed.hard.append(link)
            } else if entry.isSymlink, (1...4_096).contains(entry.size),
                      entry.linkTarget == link.target || (entry.linkTarget == nil && !listed.areTargetsListed) {
                listed.symbolic.append((link, entry))
            }
        }
        return listed
    }

    /// The links whose stored bytes are the target 7-Zip named. Read in one go, since in a solid archive
    /// one costs as much as all of them; in halves when they don't add up, to find the wrong one.
    private func matching(_ links: ArraySlice<(link: RemovedLink, entry: ListedEntry)>, input: Prepared, password: String?,
                          leavingOut: [String]?) async throws(EngineError) -> [(link: RemovedLink, entry: ListedEntry)] {
        guard !links.isEmpty else { return [] }
        let size = links.reduce(0) { $0 + Int($1.entry.size) }
        do {
            let list = try NameList(links.map(\.entry.path))
            defer { list.remove() }
            let result = try await read(["x", "-so", "-bd", "-sns-"] + NameList.literally + [input.path] + list.including,
                                        input: input, password: password, outputLimit: size)
            if let leavingOut { try Self.check(recovering: result, leavingOut: leavingOut) }
            var bytes = Array(result.output.utf8)[...]
            if result.status == 0 || leavingOut != nil, bytes.count == size {
                return links.filter { link, entry in
                    defer { bytes = bytes.dropFirst(Int(entry.size)) }
                    return Self.refusedLinkBytesMatch(link, entry: entry, bytes: String(decoding: bytes.prefix(Int(entry.size)), as: UTF8.self))
                }
            }
        } catch {
            if error.failure == .cancelled { throw error }
        }
        guard links.count > 1 else { return [] }
        let middle = links.startIndex + links.count / 2
        return try await matching(links[..<middle], input: input, password: password, leavingOut: leavingOut)
            + matching(links[middle...], input: input, password: password, leavingOut: leavingOut)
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

        // Numbered parts are listed as an archive of their own first, with the joined file in it. What
        // Stow lists is the archive in that.
        func skipsSplit(_ line: Substring) -> Bool {
            guard section == 1, line == "----", archiveFields["Type"] == "Split" else { return false }
            archiveFields = [:]
            blocks = HeaderBlocks()
            section = 0
            return true
        }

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
                if blocks.skips(isOpening: line == "{", isClosing: line == "}") || skipsSplit(line) { continue }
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
        let isSymlink = link != nil || (mode.count == 10 && mode.hasPrefix("l"))
        let size = fields["Size"].flatMap { Int64($0) }, isUnknown = size == nil && !isFolder && !isSymlink
        return ListedEntry(
            path: path,
            isFolder: isFolder,
            isSymlink: isSymlink,
            linkTarget: link,
            size: size ?? 0,
            packedSize: isUnknown ? nil : fields["Packed Size"].flatMap { Int64($0) },
            modified: fields["Modified"].flatMap(parseDate),
            isEncrypted: fields["Encrypted"] == "+",
            hasBackslashes: hasBackslashes(path, hostOS: fields["Host OS"]),
            isSizeUnknown: isUnknown ? true : nil
        )
    }

    /// Whether an entry's name uses "\\" between folders: only names written on DOS or Windows do.
    static func hasBackslashes(_ path: String, hostOS: String?) -> Bool? {
        guard let hostOS, isWindows(hostOS), path.utf8.contains(UInt8(ascii: "\\")) else { return nil }
        return true
    }

    /// 7-Zip's "Host OS" for DOS and Windows.
    static func isWindows(_ hostOS: String) -> Bool { ["FAT", "VFAT", "NTFS", "HPFS"].contains(hostOS) }

    /// "2026-10-20 00:13:47" or "2026-10-20 00:13:47.2028110", local time.
    static func parseDate(_ text: String) -> Date? {
        var reader = DateReader(), text = text
        return text.withUTF8 { reader.date($0) }
    }

    /// "ERROR: Dangerous link path was ignored : Docs/link : ../../../etc/passwd"
    static func refusedLinks(in errors: String) -> [RemovedLink] {
        errors.split(whereSeparator: \.isNewline).compactMap { line in
            guard let range = refusals.lazy.compactMap({ line.range(of: $0 + " : ") }).first else { return nil }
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
        let roots = Set([directory.path, PathContainment.resolvedPath(directory.path)])
        return errors.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard isUnwritable(line), let start = line.range(of: " : /") else { return nil }
            let path = String(line[line.index(after: start.lowerBound)...].dropFirst(2))
            return roots.lazy.compactMap { PathParts.path(of: path, inside: $0) }.first
        }
    }

    /// 7-Zip makes an entry's folders before it finds it can't create the entry itself. Take away
    /// the ones left empty, so a path that was too long leaves nothing behind. `rmdir` never
    /// removes anything with contents, nor the file that stood in a folder's way.
    static func removeEmptyFolders(leading unwritable: [String], in directory: URL) {
        for path in unwritable {
            var folders = PathParts.names(in: path).dropLast()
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
    /// `end` is what's accepted of how the archive ended.
    static func check(_ result: RunResult, leaving refused: [RemovedLink], _ unwritable: [String], end: ArchiveEnd? = nil) throws(EngineError) {
        let accepted = end.map(words(for:)) ?? []
        let otherErrors = result.errors.split(whereSeparator: \.isNewline).filter {
            !accepted.contains(String($0)) && ($0.hasPrefix("ERROR:") ? !refusals.contains(where: $0.contains) && !isUnwritable($0)
                : structuralErrors.contains(String($0)))
        }
        let accounted = (!refused.isEmpty || !unwritable.isEmpty || end != nil) && stoppingError(in: result.errors) == nil
        guard result.status != 0, !(result.status == 2 && otherErrors.isEmpty && accounted) else { return }
        try check(result)
    }

    /// The part 7-Zip looked for beside the others: "Missing volume : Name.part4.rar", with "ERROR = "
    /// before it in a listing. It doesn't miss a numbered part: there the archive just ends early.
    static func missingVolume(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            for start in ["Missing volume : ", "ERROR = Missing volume : "] where line.hasPrefix(start) {
                return (String(line.dropFirst(start.count)) as NSString).lastPathComponent
            }
        }
        return nil
    }

    /// The archive itself is cut off or broken, not only a file in it.
    static let structuralErrors = [earlyEnd, "Headers Error"]
    static let earlyEnd = "Unexpected end of archive"

    static let dataAfterEnd = "There are data after the end of archive"

    /// 7-Zip's lines for the way a TAR ended: of one in a file, and of one it reads from a stream (Stow's own addition,
    /// `tar-stream-end.patch`). Of other archives it says them too, so the format decides what they mean.
    static func words(for end: ArchiveEnd) -> [String] {
        switch end {
        case .damaged: ["Headers Error", "ERROR: Headers Error"]
        case .unmarked: [earlyEnd, "ERROR: Unexpected end of data"]
        case .moreFiles: [dataAfterEnd, "ERROR: There are some data after the end of the payload data"]
        case .moreData: []
        }
    }

    /// What some text of 7-Zip's says about that. Damage comes first: there's always something after it.
    static func end(in text: some StringProtocol) -> ArchiveEnd? {
        let lines = Set(text.split(whereSeparator: \.isNewline).map { String($0) })
        return [ArchiveEnd.damaged, .unmarked, .moreFiles].first { !lines.isDisjoint(with: words(for: $0)) }
    }

    /// How a TAR ended, from its listing, if every file in that is whole. Two empty blocks end a TAR. Some tools leave
    /// them out, and `tar` doesn't mind. 7-Zip lists every file and then says that the archive ended early, or what else
    /// is wrong. A file that reaches past the archive's end was cut off, and that's damage: nil.
    static func tarEnd(of listing: RunResult, size: Int64) -> ArchiveEnd? {
        guard listing.status == 2, stoppingError(in: listing.errors) == nil else { return nil }
        // 7-Zip says so before the first entry. Going through 100,000 of those as well took two seconds.
        let start = listing.output.range(of: "\n----------\n").map { String(listing.output[..<$0.lowerBound]) } ?? listing.output
        guard let end = Self.end(in: start), let archive = parseSections(start, item: { _ in () })?.archive, archive["Type"] == "tar",
              let last = archive["Physical Size"].flatMap({ Int64($0) }), last <= size else { return nil }
        return end
    }

    /// Archives that are one file after the other, with no list of them. 7-Zip reads these up to the first thing that
    /// isn't a file, and takes the rest for something that doesn't belong to them. It isn't an error to 7-Zip, also when
    /// that's the next file, with a damaged start. TARs are the exception, see `tarEnd`.
    static let filesInARow: Set<String> = ["Cpio", "Lzh", "Arj", "Ar"]

    /// Whether that's how one of them begins. The next archive behind the end of one begins the same way.
    static func isFilesInARow(_ bytes: [UInt8]) -> Bool {
        let starts = [Array("070701".utf8), Array("070702".utf8), Array("070707".utf8), [0xC7, 0x71], [0x71, 0xC7],
                      Array("!<arch>\n".utf8), [0x60, 0xEA]]
        return starts.contains { bytes.starts(with: $0) } || bytes.dropFirst(2).starts(with: "-lh".utf8)
    }

    /// The same for one that unpacks itself: a program or a script comes first then.
    static func mayBeFilesInARow(_ bytes: [UInt8]) -> Bool {
        isFilesInARow(bytes) || bytes.starts(with: "MZ".utf8) || bytes.starts(with: "#!".utf8)
    }

    /// What follows the files 7-Zip found in one of them, other than padding. Only if the sizes add up to the file's:
    /// 7-Zip also opens an archive inside another.
    static func end(of listing: ArchiveListing?, in input: Prepared) -> ArchiveEnd? {
        guard let listing, filesInARow.contains(listing.type), let physical = listing.physicalSize, let tail = listing.tailSize, tail > 0,
              (listing.startOffset ?? 0) + physical + tail == input.size,
              let rest = input.contents(ofLast: tail) else { return nil }
        // Of an LZH, it can have read 24 bytes before it saw that the first is the end mark. The others are the next one's.
        let isNext = isFilesInARow(rest) || listing.type == "Lzh" && input.contents(ofLast: tail + 23).map(isFilesInARow) == true
        return isNext ? .moreFiles : .moreData
    }

    /// What 7-Zip says, without the names in it, which somebody else chose: a file can be called "Wrong password.txt",
    /// and so can the archive.
    static func ownWords(_ result: RunResult) -> String {
        var words: [Substring] = []
        for line in result.errors.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("ERROR: ") else {
                // An archive that doesn't open has a line with its path.
                if !PathParts.isAbsolute(line) { words.append(line) }
                continue
            }
            // "ERROR: Data Error : a.txt", but "ERROR: /…/a.7z : Cannot open encrypted archive. Wrong password?".
            let rest = line.dropFirst("ERROR: ".count)
            // Literal: a name can begin with an accent, which Swift takes for a part of the space before it.
            if !PathParts.isAbsolute(rest) { words.append(rest.range(of: " : ", options: .literal).map { rest[..<$0.lowerBound] } ?? rest) }
            else if let last = rest.range(of: " : ", options: [.backwards, .literal]) { words.append(rest[last.upperBound...]) }
        }
        // Of a listing, what's said of the archive. Its files are below the line.
        var isComment = false
        for line in (result.output.range(of: "\n----------\n").map { result.output[..<$0.lowerBound] } ?? result.output[...])
            .split(whereSeparator: { $0.isNewline || $0 == "\u{8}" }) {
            if isComment { isComment = line != "}"; continue }
            if line == "Comment = " { isComment = true; continue }
            let isProgress = line.drop { $0 == " " }.drop { $0.isASCII && $0.isNumber }.first == "%"
            if !isProgress, !["Path = ", "Comment = ", "Listing archive: ", "/"].contains(where: line.hasPrefix) { words.append(line) }
        }
        return words.joined(separator: "\n")
    }

    static func check(_ result: RunResult) throws(EngineError) {
        guard result.status != 0 else { return }
        if ranOutOfSpace(result.errors) { throw EngineError(.diskFull) }
        // Before the password: a file cut off by a missing part reads as a wrong one.
        if let name = missingVolume(in: result.output + "\n" + result.errors) { throw EngineError.missingParts([name]) }
        let said = ownWords(result)
        // So does one that's cut off with the archive. That is broken whatever the password is.
        if !said.contains("Cannot open encrypted archive"), let structural = structuralErrors.first(where: said.contains) {
            throw EngineError(.failed, structural)
        }
        // Before damage: a wrong password on encrypted 7z contents reads
        // "Data Error in encrypted file. Wrong password? : …".
        if said.contains("Wrong password") { throw EngineError(.wrongPassword) }
        if said.contains("Missing volume") { throw EngineError(.missingVolume) }
        let damaged = result.errors.split(whereSeparator: \.isNewline).map { $0.split(separator: " : ", maxSplits: 1) }.filter { line in
            ["Data Error", "CRC Failed", "Unexpected end of data"].contains(where: line[0].contains)
        }
        // A block's number is no name to show people.
        if let file = damaged.first(where: { $0.count == 2 && !TestProblems.mayBeBlock($0[1]) }) {
            throw EngineError(.failed, file.joined(separator: " : "))
        } else if let block = damaged.first {
            throw EngineError(.failed, String(block[0]))
        }
        // With `-bso0` the prompt itself isn't printed; 7-Zip reads EOF from standard input (the
        // only thing it reads there) and stops with "Break signaled". Cancelling never gets here.
        if said.contains("Enter password") || said.contains("Can not open encrypted archive")
            || said.contains("Break signaled") {
            throw EngineError(.passwordRequired)
        }
        if said.contains("Cannot open the file as") || said.contains("Can not open the file as")
            || said.contains("Is not archive") {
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
    func read(_ arguments: [String], input: Prepared, password: String?, listing: ListingStream? = nil,
              onOutput: (@Sendable (Data) -> Void)? = nil,
              outputLimit: Int? = nil) async throws(EngineError) -> RunResult {
        if Task.isCancelled { throw EngineError(.cancelled) }
        let result = try await run(arguments, password: password, listing: listing, onOutput: onOutput, outputLimit: outputLimit)
        let size = input.size
        guard Self.shouldScanForZIP(result), size > 0, input.parts.count < 2 || input.isNumbered,
              arguments.filter({ $0.hasPrefix("-t") }).allSatisfy({ $0 == "-tzip" }) else { return result }
        if Task.isCancelled { throw EngineError(.cancelled) }
        listing?.reset()
        return try await run(arguments.filter { $0 != "-tzip" } + ["-tzip:s\(size)b" + (input.isNumbered ? ".split" : "")],
                             password: password, listing: listing, onOutput: onOutput, outputLimit: outputLimit)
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
        /// The TAR came out of a compressed stream that's damaged.
        var isStreamDamaged = false
    }

    /// Runs `7zz` to completion. Cancelling the calling task terminates it. A password, when given,
    /// is answered on standard input rather than put on the command line where `ps` could see it.
    /// `posix_spawn` rather than `Process`, which closes every descriptor but 0–2 in the child.
    /// `directory` is the child's working directory.
    /// `listing` reads the output as it comes, and what it has read of the entries isn't in the result.
    func run(_ arguments: [String], password: String?, in directory: URL? = nil, listing: ListingStream? = nil,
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
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory.path) }
        var attributes = Self.childAttributes()
        defer { posix_spawnattr_destroy(&attributes) }

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.merging(locale.map { ["LC_ALL": $0, "LANG": $0] } ?? [:]) { $1 }
            .map { strdup("\($0)=\($1)") } + [nil]
        defer { (argv + environment).forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable.path, &actions, &attributes, argv, environment)
        for fd in [stdinPipe[0], stdoutPipe[1], stderrPipe[1]] { close(fd) }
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
            if let listing, !listing.consume(chunk) { return }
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
            listing?.cancel()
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

    /// Reads a pipe until EOF on GCD's handler queue; the returned task finishes at EOF. The next piece
    /// is only read once `onChunk` is done with the last: 7-Zip waits when it's ahead.
    private func drain(_ handle: FileHandle, _ onChunk: @escaping @Sendable (Data) -> Void) -> Task<Void, Never> {
        let (ended, continuation) = AsyncStream<Never>.makeStream()
        handle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                onChunk(chunk)
            }
        }
        return Task { for await _ in ended {} }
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
