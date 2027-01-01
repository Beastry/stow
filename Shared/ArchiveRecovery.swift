import Foundation

/// What could be read of a ZIP whose list of files (the central directory, or the record that ends
/// it) is damaged or gone (#453), or of a RAR that was cut off or has a damaged header, which never
/// had a list. 7-Zip makes one from the header in front of each file and exits with an error; Stow
/// accepts that only within the boundary in `SevenZip.recover`.
///
/// A listing that carries one of these holds only files whose contents matched their own checksum.
/// Files that were found but couldn't be proven are named here. A file whose header is gone too
/// leaves no trace, so nothing here ever says the archive is complete.
nonisolated struct ArchiveRecovery: Codable, Hashable, Sendable {
    /// Files whose contents matched their checksum. Folders aren't counted: they have no contents.
    var verified: Int
    /// Stored names of files that don't match their checksum or can't be unpacked.
    var damaged: [String] = []
    /// Stored names of files nothing can be said about: no checksum was found for them, Stow can't
    /// unpack their method, or they share a name with a file that was left out.
    var undecided: [String] = []
    /// A ZIP's list also held permissions and which files are links, and they weren't read from it.
    var lostAttributes = false
    /// Bytes at the end 7-Zip made nothing of. They may hold more files.
    var unreadBytes: Int64 = 0

    /// What the listing leaves out, for an extraction to leave out as well.
    var leftOut: [String] { damaged + undecided }
}

nonisolated extension SevenZip {
    /// The damage recovery covers. 7-Zip has more to say about archives that begin before the file
    /// does, miss a volume or aren't ZIPs at all; those stay failures.
    static let recoverableDamage: Set<String> = [
        "Unexpected end of archive", "Headers Error",
        // No list of files at all, so nothing confirms where the archive starts. `recover` takes
        // only those that start with the file.
        "Unconfirmed start of archive",
    ]

    /// What 7-Zip prints to standard error for a damaged ZIP or RAR it could open: the archive's own damage,
    /// then a line for each file with a problem. Nil when it says anything else.
    struct RecoveryProblems: Sendable {
        struct Problem: Sendable {
            var reason: String
            var path: String
            /// Only this entry couldn't be created here: nothing is wrong with the archive.
            var isUnwritable = false
        }

        private(set) var files: [Problem] = []

        init?(_ errors: String) {
            var isDamaged = false
            // Split on the byte: other line separators can be part of a name.
            for raw in errors.utf8.split(separator: UInt8(ascii: "\n")) {
                let line = String(decoding: raw, as: UTF8.self)
                if line == "ERRORS:" { continue }
                if SevenZip.recoverableDamage.contains(line) {
                    isDamaged = true
                    continue
                }
                guard line.hasPrefix("ERROR: ") else { return nil }
                let parts = line.dropFirst("ERROR: ".count).split(separator: " : ", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                files.append(Problem(reason: String(parts[0]), path: String(parts[1]),
                                     isUnwritable: SevenZip.isUnwritable(Substring(line))))
            }
            guard isDamaged else { return nil }
        }
    }

    /// One entry of a damaged archive's listing, with the fields that say what can be proven about it.
    private struct FoundEntry {
        var path: String
        var isFolder: Bool
        var isEncrypted: Bool
        /// 7-Zip leaves the size out when the header didn't have it and no data descriptor turned up.
        /// It prints a checksum of zero then, which isn't one.
        var hasChecksum: Bool
        /// What a RAR's entry takes its contents from, and whether it's any kind of link. Those are in the header,
        /// which has a checksum of its own.
        var source: String?
        var isLink: Bool
        /// `SevenZip.canLookUnsupported`.
        var canLookUnsupported: Bool
        var hasAttributes: Bool
        /// Where the entry's header is: tells entries with one name apart. 7-Zip doesn't say it of a RAR's.
        var offset: Int64?

        init?(_ fields: [String: String]) {
            guard let path = fields["Path"], !path.isEmpty else { return nil }
            self.path = path
            isFolder = fields["Folder"] == "+" || (fields["Attributes"] ?? "").hasPrefix("D")
            isEncrypted = fields["Encrypted"] == "+"
            func field(_ name: String) -> String? { fields[name].flatMap { $0.isEmpty ? nil : $0 } }
            hasChecksum = field("Size") != nil && (field("CRC") ?? field("Checksum")) != nil
            source = field("Hard Link") ?? field("Copy Link")
            isLink = source != nil || field("Symbolic Link") != nil
            canLookUnsupported = SevenZip.canLookUnsupported(fields["Method"] ?? "")
            hasAttributes = !(fields["Attributes"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            offset = fields["Offset"].flatMap { Int64($0) }
        }
    }

    /// Reads everything in a ZIP or RAR that `listed` (`7zz l -slt`) failed on, and says which of the
    /// listed entries to keep. Nil when the archive is outside what Stow recovers, and the failure stands:
    ///
    /// - only ZIPs and RARs, only the damage in `recoverableDamage`, and only when the archive starts with
    ///   the file. One found further in can be one of the damaged archive's own files, and its names
    ///   would pass for the archive's.
    /// - nothing encrypted and nothing in several volumes, or what could be (`mayLackParts`).
    /// - every complaint names a file that was listed, and leaving files out leaves exactly those out.
    /// - at least one file is proven. A ZIP's names have no checksum, so a changed name can't be noticed.
    ///
    /// Nothing is written: `7zz t` unpacks each file in memory and compares it with its checksum.
    func recover(_ listed: RunResult, input: Prepared, mayLackParts: Bool) async throws(EngineError)
        -> (recovery: ArchiveRecovery, keeps: [Bool])? {
        guard listed.status == 2, !mayLackParts, !Self.isTarball(name: (input.path as NSString).lastPathComponent),
              let sections = Self.parseSections(listed.output, item: FoundEntry.init),
              let type = sections.archive["Type"], ["zip", "Rar", "Rar5"].contains(type),
              ["Offset", "Embedded Stub Size", "ERROR"].allSatisfy({ sections.archive[$0] == nil }),
              // It says so of every RAR, and only of a ZIP that is in several.
              sections.archive["Multivolume"] == (type == "zip" ? nil : "-") else { return nil }
        let entries = sections.items, isZIP = type == "zip"
        let offsets = entries.compactMap(\.offset)
        guard !entries.isEmpty, !entries.contains(where: \.isEncrypted),
              // Listed twice from one place: 7-Zip lost its bearings in the list.
              !isZIP || offsets.count == entries.count && Set(offsets).count == entries.count else { return nil }

        let tested = try await read(["t", "-bso0", "-bsp0", "-sccUTF-8", input.path], input: input, password: nil)
        guard tested.status == 2, Self.stoppingError(in: tested.errors) == nil,
              let problems = RecoveryProblems(tested.errors) else { return nil }

        let names = Dictionary(grouping: entries.indices) { entries[$0].path }
        var reasons: [String: Set<String>] = [:]
        for problem in problems.files {
            guard names[problem.path] != nil else { return nil }
            reasons[problem.path, default: []].insert(problem.reason)
        }
        var recovery = ArchiveRecovery(verified: 0)
        var keeps = entries.map { entry in
            guard let reasons = reasons[entry.path] else { return entry.isFolder || entry.hasChecksum || (!isZIP && entry.isLink) }
            // Of several files with this name, which one is damaged isn't known. Without the data
            // descriptor that says where a file ends, neither is whether all of it is here.
            var open: Set<String> = entry.hasChecksum ? [] : ["Unexpected end of data", "There are some data after the end of the payload data"]
            if !entry.canLookUnsupported { open.insert("Unsupported Method") }
            let isUndecided = names[entry.path]?.count != 1 || reasons.isSubset(of: open)
            if !isUndecided { recovery.damaged.append(entry.path) }
            return false
        }
        // A second name for a file that's left out, or a copy of it. The file comes first, maybe as another's.
        var lost = Set(entries.indices.filter { !keeps[$0] }.map { entries[$0].path })
        if !isZIP {
            for index in entries.indices where keeps[index] && entries[index].source.map(lost.contains) == true {
                keeps[index] = false
                lost.insert(entries[index].path)
            }
        }
        // 7-Zip leaves out by name, ignoring case, and a folder's name takes its contents along.
        let leftOut = Set(entries.indices.filter { !keeps[$0] }.map { Self.nameKey(entries[$0].path) })
        for index in entries.indices where keeps[index] && !leftOut.isEmpty {
            keeps[index] = !PathParts.contains(Self.nameKey(entries[index].path), inAnyOf: leftOut)
        }
        let damaged = Set(recovery.damaged)
        recovery.undecided = entries.indices.filter { !keeps[$0] && !damaged.contains(entries[$0].path) }.map { entries[$0].path }

        let kept = entries.indices.filter { keeps[$0] }.map { entries[$0] }
        recovery.verified = kept.count { !$0.isFolder }
        guard recovery.verified > 0 else { return nil }
        recovery.lostAttributes = isZIP && kept.contains { !$0.isFolder && !$0.hasAttributes }
        recovery.unreadBytes = max(sections.archive["Tail Size"].flatMap { Int64($0) } ?? 0, 0)

        if !recovery.leftOut.isEmpty {
            // An extraction leaves the same files out by name. Prove now that it can.
            let list = try NameList(recovery.leftOut)
            defer { list.remove() }
            let rest = try await read(["l", "-slt", "-sccUTF-8"] + NameList.literally + list.excluding + [input.path], input: input, password: nil)
            let left = Self.parseSections(rest.output, item: FoundEntry.init)?.items
            guard left?.map(\.offset) == kept.map(\.offset), left?.map(\.path) == kept.map(\.path) else { return nil }
        }
        return (recovery, keeps)
    }

    /// Names 7-Zip may take for one another. Folds more than it does, so a doubt leaves a file out.
    private static func nameKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.uppercased().lowercased()
    }

    /// `check` for an extraction from a recovered archive: its own damage is known, so only a file with a
    /// problem fails it. Every file asked for was proven before, and is compared again here. To get at a file in a
    /// solid RAR, 7-Zip unpacks those before it, and complains about them too: `leavingOut` were damaged all along.
    static func check(recovering result: RunResult, leavingOut: [String]) throws(EngineError) {
        guard result.status == 2, stoppingError(in: result.errors) == nil, !ranOutOfSpace(result.errors),
              let problems = RecoveryProblems(result.errors) else { return try check(result) }
        // Refused links and entries this Mac can't create are reported on their own, as ever.
        let leftOut = Set(leavingOut)
        if let problem = problems.files.first(where: { !$0.isUnwritable && !refusals.contains($0.reason) && !leftOut.contains($0.path) }) {
            throw EngineError(.failed, "\(problem.reason) : \(problem.path)")
        }
    }

    /// Names handed to 7-Zip in a file: there can be more than fit on a command line. Quoted, since it
    /// trims the lines and takes a name that is itself in quotes out of them. A name with a line break
    /// (a Mac's "Icon\r") can't be a line, so that one goes on the command line.
    struct NameList {
        /// Goes with it, once: `*` and `?` are literal, and the file is UTF-8.
        static let literally = ["-spd", "-scsUTF-8"]

        private let file: URL
        private let broken: [String]
        private var pairs: [String] = []

        /// `inOrder` for the pairs `rn` takes, of which the first that covers an item counts. One with a
        /// line break brings all of them onto the command line, where there's room for fewer.
        init(_ names: [String], inOrder: Bool = false) throws(EngineError) {
            let isBroken = { (name: String) in name.utf8.contains { $0 == 10 || $0 == 13 } }
            let listed = Set(names)
            // There's room for only so many there; a folder's name covers what's in it.
            broken = names.filter { name in
                isBroken(name) && !PathParts.folders(of: name).contains { listed.contains($0) || listed.contains($0 + "/") }
            }
            if inOrder, !broken.isEmpty { pairs = names }
            let names = names.filter { !isBroken($0) }
            file = FileManager.default.temporaryDirectory.appending(path: "stow-\(UUID().uuidString).txt")
            do {
                try names.map { "\"\($0)\"\n" }.joined().write(to: file, atomically: true, encoding: .utf8)
            } catch {
                throw EngineError(error)
            }
        }

        var excluding: [String] { ["-x@" + file.path] + broken.map { "-x!" + $0 } }
        var including: [String] { ["-i@" + file.path] + broken.map { "-i!" + $0 } }
        /// For commands that change an archive, after its name.
        var arguments: [String] {
            pairs.isEmpty ? ["@" + file.path] + broken.map { "-i!" + $0 } : ["--"] + pairs
        }

        func remove() { try? FileManager.default.removeItem(at: file) }
    }
}
