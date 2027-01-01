import Foundation

/// What a finished check (`ArchiveEngine.verify`) read, and what the archive gave it to compare with.
/// A check without errors has read everything to the end; only the parts with a checksum were
/// compared with what was packed. Formats such as TAR store none for file contents, and saying so is
/// the difference between "it matches" and "nothing looked wrong" (#447).
nonisolated struct IntegrityReport: Codable, Hashable, Sendable {
    /// What the checksums cover.
    enum Basis: String, Codable, Sendable {
        /// Each file has its own (ZIP, 7Z, RAR…).
        case files
        /// One for the whole compressed stream (TAR.GZ, GZ, XZ…).
        case stream
        /// The image's own blocks, before any file system (DMG).
        case blocks
    }

    enum Coverage: Sendable {
        /// Everything read was compared with a checksum.
        case all
        /// Some files have none.
        case some
        /// The format, or this archive, stores none.
        case none
        /// Nothing inside has contents to compare.
        case empty
    }

    /// 7-Zip's name for the format it read: "zip", "7z", "Rar5", "Dmg".
    var type: String
    var basis: Basis
    /// Files (or a disk image's partitions) with contents. Folders, empty files and links aren't
    /// counted: there is nothing in them that could be damaged.
    var files = 0
    /// How many of those have a checksum to compare with.
    var checked = 0
    /// `moreFiles` or `moreData`, which weren't read. An archive that ends in another way is damaged.
    var end: ArchiveEnd? = nil

    var coverage: Coverage {
        if files == 0 { return .empty }
        if checked == 0 { return .none }
        return checked < files || end != nil ? .some : .all
    }
}

/// The files a check found damaged: the first names, and how many there were.
nonisolated struct DamagedFiles: Hashable, Sendable {
    static let limit = 20

    let names: [String]
    let count: Int

    init?(_ names: [String], count: Int? = nil) {
        guard !names.isEmpty else { return nil }
        self.names = Array(names.prefix(Self.limit))
        self.count = max(count ?? names.count, self.names.count)
    }
}

nonisolated extension SevenZip {
    /// 7-Zip's complaints about single files during a test, by what they mean. Read from the start of
    /// each line: the rest is a name the archive's author chose.
    struct TestProblems {
        /// "ERROR: CRC Failed : a.txt"
        var damaged: [String] = []
        /// "ERROR: Data Error in encrypted file. Wrong password? : a.txt". 7-Zip can't tell which.
        var unclear: [String] = []
        /// "ERROR: Wrong password : a.txt". The archive's own password check said no.
        var refused: [String] = []
        /// "ERROR: Unsupported Method : a.txt". It says so of a method it knows, too (`correct`).
        var unsupported: [String] = []
        /// Some of those were damaged, or locked with another password.
        private(set) var isCorrected = false
        /// The reason 7-Zip gave for the first damaged file.
        private(set) var reason = "Data Error"

        /// "ERROR: Data Error : #0" is about a block of a 7z, by its number: after the files in it came something
        /// that makes no sense. A wrong password does that to one archive in 256. A file can be called "#0" too.
        static func mayBeBlock(_ name: some StringProtocol) -> Bool {
            name.first == "#" && name.count > 1 && name.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
        }

        init(_ errors: String) {
            for line in errors.split(whereSeparator: \.isNewline) where line.hasPrefix("ERROR: ") {
                let parts = line.dropFirst("ERROR: ".count).split(separator: " : ", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let name = String(parts[1])
                let problem = parts[0].replacingOccurrences(of: " in encrypted file. Wrong password?", with: "")
                if problem == "Wrong password" {
                    refused.append(name)
                } else if problem == "Unsupported Method" {
                    unsupported.append(name)
                } else if ["Data Error", "CRC Failed", "Unexpected end of data"].contains(problem) {
                    if damaged.isEmpty, unclear.isEmpty { reason = problem }
                    if problem.count == parts[0].count { damaged.append(name) } else { unclear.append(name) }
                }
            }
        }

        /// Puts right what 7-Zip words like something else, by what the archive lists.
        mutating func correct(by entries: [ChecksumEntry], isZIP: Bool) {
            // Of a locked file it would have asked "Wrong password?", and an empty one, which no lock is on, can't be damaged.
            let unlocked = Set(entries.lazy.filter { $0.hasContents && !$0.isEncrypted }.map(\.path))
            damaged.removeAll { Self.mayBeBlock($0) && !unlocked.contains($0) }
            // In a 7z the properties aren't in the data, and have a checksum. What it doesn't know there, it doesn't know.
            guard isZIP, !unsupported.isEmpty else { return }
            // Files can share a name. Then all of them have to be ones it knows.
            let unknown = Set(entries.lazy.filter { !$0.canLookUnsupported }.map(\.path))
            let locked = Set(entries.lazy.filter(\.isEncrypted).map(\.path))
            let known = Set(entries.lazy.filter(\.canLookUnsupported).map(\.path)).subtracting(unknown).intersection(unsupported)
            damaged += unsupported.filter { known.contains($0) && !locked.contains($0) }
            unclear += unsupported.filter { known.contains($0) && locked.contains($0) }
            unsupported.removeAll(where: known.contains)
            isCorrected = !known.isEmpty
        }
    }

    /// Whether 7-Zip knows how a file in a ZIP is packed, and says it doesn't when the first bytes of the data make no
    /// sense. LZMA and PPMd say there how they're packed. One changed byte is enough for that, or a wrong password that
    /// the ZIP's own check lets through, as it does one in 256.
    ///
    /// `method` is what the listing says, with the lock in front: "LZMA:eos", "AES-256 PPMd". 7-Zip doesn't know every
    /// lock ("Blowfish LZMA"). Zstandard isn't here: a file that's all right can ask for a dictionary, or for more memory
    /// than 7-Zip gives it. PPMd has something like that on paper, a third way to start over ("freeze") that 7-Zip leaves
    /// out and doesn't write. One changed bit looks the same, and that's what it's taken for.
    static func canLookUnsupported(_ method: String) -> Bool {
        let words = method.split(separator: " ")
        guard (1...2).contains(words.count), ["LZMA", "PPMd"].contains(words[words.count - 1].prefix { $0 != ":" }) else { return false }
        return words.count == 1 || ["ZipCrypto", "AES-128", "AES-192", "AES-256", "pkAES-128", "pkAES-192", "pkAES-256"].contains(words[0])
    }

    /// What a listing says about one entry's checksum.
    struct ChecksumEntry: Sendable {
        var path: String
        var size: Int64?
        var hasContents: Bool
        var hasChecksum: Bool
        var isEncrypted: Bool
        /// AES in a ZIP: a wrong password is refused before any data is read.
        var refusesWrongPasswords: Bool
        /// `SevenZip.canLookUnsupported`, for a file in a ZIP.
        var canLookUnsupported: Bool

        init?(_ fields: [String: String]) {
            guard let path = fields["Path"], !path.isEmpty else { return nil }
            self.path = path
            size = fields["Size"].flatMap { Int64($0) }
            let attributes = fields["Attributes"] ?? ""
            let mode = fields["Mode"] ?? attributes.split(separator: " ").last.map(String.init) ?? ""
            let isFolder = fields["Folder"] == "+" || attributes.hasPrefix("D") || mode.hasPrefix("d")
                || fields["Type"] == "directory"
            let isLink = !(fields["Symbolic Link"] ?? "").isEmpty || (mode.count == 10 && mode.hasPrefix("l"))
            // Streams such as BZ2 don't say how much is in them.
            hasContents = !isFolder && !isLink && size != 0
            isEncrypted = fields["Encrypted"] == "+"
            let method = fields["Method"] ?? ""
            refusesWrongPasswords = isEncrypted && method.hasPrefix("AES-")
            canLookUnsupported = SevenZip.canLookUnsupported(method)
            // AES in a ZIP leaves the CRC out and authenticates the encrypted bytes instead.
            // RAR5 mixes the password into the checksum of an encrypted file. 7-Zip compares it all the
            // same, but only says that there is one.
            let traits = (fields["Characteristics"] ?? "").split(separator: " ")
            hasChecksum = refusesWrongPasswords || (isEncrypted && traits.contains { $0 == "CRC" || $0 == "Hash" })
                || ["CRC", "Checksum", "SHA-1", "SHA-256", "SHA1", "SHA256", "BLAKE2sp"].contains { !(fields[$0] ?? "").isEmpty }
        }
    }

    /// Single streams list the checksum as part of the method, or have one by definition.
    static func streamHasChecksum(type: String, method: String) -> Bool {
        let words = method.split(separator: " ")
        switch type.lowercased() {
        case "bzip2", "lzip", "gzip": return true
        case "xz": return words.contains { ["CRC32", "CRC64", "SHA256"].contains($0) }
        case "zstd": return words.contains("XXH64")
        default: return false
        }
    }

    /// Reads every byte of the archive and compares it with the archive's checksums, writing nothing.
    /// Throws when data is damaged; otherwise says what there was to compare with.
    ///
    /// `type` "dmg" checks a disk image's own block checksums (like `hdiutil verify`) rather than
    /// only the files inside its file system. Images without blocks of their own (raw ones) are read
    /// as the volume they are.
    @discardableResult
    func test(_ archive: ArchiveInput, type: String? = nil, password: String? = nil,
              progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> IntegrityReport {
        try await reading(archive) { input throws(EngineError) in
            try await test(input, named: archive.name, type: type, password: password, progress: progress)
        }
    }

    private func test(_ input: Prepared, named name: String, type: String?, password: String?,
                      progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> IntegrityReport {
        let parser = ProgressParser()
        let onOutput: @Sendable (Data) -> Void = { chunk in
            if let fraction = parser.consume(chunk) { progress(fraction) }
        }
        let arguments = ["t", "-bso0", "-bsp1", "-sccUTF-8"]
        var types = type.map { ["-t" + $0] } ?? [], end: ArchiveEnd?, isTarball = type == nil && Self.isTarball(input, named: name)
        if isTarball {
            let result = try await testTarball(input, progress: progress)
            end = Self.streamEnd(result)
            isTarball = try await !isNoTar(input, end: end)
            if isTarball {
                // In the words for a TAR that isn't compressed.
                if let end, end != .moreFiles { throw EngineError(.failed, Self.words(for: end)[0]) }
                if end == nil { try await check(result, input: input, types: [], password: password) }
                if var stream = result.lz4.map(IntegrityReport.init) {
                    stream.end = end
                    return stream
                }
            }
        }
        if isTarball {
            // Read to its end already.
        } else if type == nil, input.isLZ4 {
            return IntegrityReport(try await Self.testLZ4(input.path, progress: progress))
        } else {
            var result = try await read(arguments + types + [input.path], input: input, password: password, onOutput: onOutput)
            if !types.isEmpty, Self.isUnrecognized(result) {
                let plain = try await read(arguments + [input.path], input: input, password: password, onOutput: onOutput)
                let volume = try await read(["l", "-slt", "-sccUTF-8", input.path], input: input, password: password)
                // Only a volume from the first byte on: something found inside a cut-off image isn't it.
                if let listing = Self.parseListing(volume.output), listing.startOffset == nil,
                   Self.volumeTypes.contains(listing.type) {
                    types = []
                    result = plain
                }
            }
            end = nil
            if input.start == .stream, Self.isIntact(result) {
                if result.status == 2, !input.endsInZeros { end = .moreData }
            } else if Self.end(in: result.errors) != .moreFiles { // `report` sees what that means.
                try await check(result, input: input, types: types, password: password)
            }
        }
        var report = try await report(input: input, types: types, password: password)
        report.end = report.end ?? end
        return report
    }

    /// What a raw disk image turns out to hold.
    private static let volumeTypes: Set<String> = ["HFS", "APFS", "GPT", "MBR", "APM", "FAT", "NTFS", "Ext", "Iso", "Udf"]

    private static func isUnrecognized(_ result: RunResult) -> Bool {
        do {
            try check(result)
            return false
        } catch { return error.failure == .notAnArchive }
    }

    /// What there was to compare with, from the listing: 7-Zip's test only reports what went wrong.
    private func report(input: Prepared, types: [String], password: String?) async throws(EngineError) -> IntegrityReport {
        let result = try await read(["l", "-slt", "-sccUTF-8"] + types + [input.path], input: input, password: password)
        let end = Self.tarEnd(of: result, size: input.size)
        if end != .moreFiles { try Self.check(result) }
        guard let sections = Self.parseSections(result.output, item: ChecksumEntry.init),
              let type = sections.archive["Type"] else { throw EngineError(.failed) }
        let streams: Set<String> = ["gzip", "bzip2", "xz", "zstd", "lzip", "lzma", "lzma86", "z"]
        if streams.contains(type.lowercased()) {
            // With something behind an XZ, 7-Zip doesn't say which checksum it has. Its eighth byte does.
            let isChecked = Self.streamHasChecksum(type: type, method: sections.archive["Method"] ?? "")
                || type == "xz" && input.head(8).last.map { $0 & 0xF != 0 } == true
            return IntegrityReport(type: type, basis: .stream, files: 1, checked: isChecked ? 1 : 0)
        }
        let entries = sections.items.filter(\.hasContents)
        return IntegrityReport(type: type, basis: types == ["-tdmg"] ? .blocks : .files,
                               files: entries.count, checked: entries.count(where: \.hasChecksum),
                               end: end ?? (Self.filesInARow.contains(type) ? Self.end(of: Self.parseListing(result.output), in: input) : nil))
    }

    /// `check`, with the damaged files named and a wrong password told apart from damage. 7-Zip says
    /// "Wrong password?" for any encrypted file that doesn't decode, damaged or not.
    private func check(_ result: RunResult, input: Prepared, types: [String], password: String?) async throws(EngineError) {
        do {
            try Self.check(result)
        } catch {
            let problems = try await problems(in: result, input: input, types: types, password: password)
            let isDamage = error.failure == .failed || (error.failure == .wrongPassword && problems.refused.isEmpty)
            if error.failure == .wrongPassword, !problems.refused.isEmpty,
               try await opensSome(password, of: input, types: types, failed: problems.refused.count + problems.unclear.count) {
                throw EngineError(.severalPasswords)
            }
            guard isDamage, let names = DamagedFiles(problems.damaged + problems.unclear) else { throw error }
            // Damage to the archive's structure says more than the files it cut off.
            if error.failure == .failed, Self.structuralErrors.contains(error.message) { throw error }
            if problems.damaged.isEmpty, !(try await isRight(password, for: input, types: types, failed: problems.unclear)) {
                throw EngineError(.wrongPassword)
            }
            var damage = EngineError(.failed, "\(problems.reason) : \(names.names[0])")
            damage.damage = names
            throw damage
        }
    }

    /// What 7-Zip complained of, with what it words like something else put right.
    private func problems(in result: RunResult, input: Prepared, types: [String] = [], password: String?) async throws(EngineError) -> TestProblems {
        var problems = TestProblems(result.errors)
        guard problems.damaged.contains(where: TestProblems.mayBeBlock) || !problems.unsupported.isEmpty else { return problems }
        let listing = try await listing(of: input, types: types, password: password)
        problems.correct(by: listing.entries, isZIP: listing.type == "zip")
        return problems
    }

    /// What an extraction that failed with `error` really failed for. 7-Zip says "Wrong password?" for any locked file
    /// that doesn't decode. It's damage if something shows that the password is right: up to 0.1.27 Stow kept asking
    /// for the password of a damaged archive, and forgot the saved one. `paths` are what was to be extracted, empty for
    /// everything.
    func reason(for error: EngineError, in result: RunResult, input: Prepared, paths: [String], password: String?) async throws(EngineError) -> EngineError {
        guard error.failure == .wrongPassword || error.failure == .failed else { return error }
        let problems = try await problems(in: result, input: input, password: password)
        guard problems.refused.isEmpty, let file = (problems.damaged + problems.unclear).first,
              error.failure == .wrongPassword || !problems.unclear.isEmpty
                || problems.isCorrected && !Self.structuralErrors.contains(error.message) else { return error }
        if problems.damaged.isEmpty, !(try await isRight(password, for: input, types: [], failed: problems.unclear, among: paths)) {
            return EngineError(.wrongPassword)
        }
        return EngineError(.failed, "\(problems.reason) : \(file)")
    }

    /// To get at one file of a solid 7z, 7-Zip reads those before it, and complains of them too. What was asked for is
    /// all right then: 7-Zip would have named it. Up to 0.1.27 nothing could be taken out of a damaged one.
    func areOnlyOthersDamaged(in result: RunResult, input: Prepared, paths: [String], password: String?) async throws(EngineError) -> Bool {
        guard !paths.isEmpty, result.status == 2, Self.stoppingError(in: result.errors) == nil else { return false }
        let problems = TestProblems(result.errors), named = Set(problems.damaged + problems.unclear)
        let lines = result.errors.split(whereSeparator: \.isNewline)
        // Nothing else was wrong.
        guard !named.isEmpty, problems.refused.isEmpty, lines.count == problems.damaged.count + problems.unclear.count else { return false }
        // Only a name that's in the archive just like that is surely another file's.
        let chosen = Set(paths)
        guard !problems.damaged.contains(where: TestProblems.mayBeBlock), !named.contains(where: { PathParts.contains($0, inAnyOf: chosen) }) else { return false }
        return named.isSubset(of: try await listing(of: input, types: [], password: password).entries.map(\.path))
    }

    /// 7-Zip's name for the format, and what's in the archive; empty when it doesn't list with `password`.
    private func listing(of input: Prepared, types: [String], password: String?) async throws(EngineError) -> (type: String?, entries: [ChecksumEntry]) {
        let result = try await read(["l", "-slt", "-sccUTF-8"] + types + [input.path], input: input, password: password)
        guard let sections = Self.parseSections(result.output, item: ChecksumEntry.init) else { return (nil, []) }
        return (sections.archive["Type"], sections.items)
    }

    /// A ZIP can lock each file with its own password: this one fits some of them.
    private func opensSome(_ password: String?, of input: Prepared, types: [String], failed: Int) async throws(EngineError) -> Bool {
        guard let entries = try await lockedEntries(in: input, types: types, password: password) else { return false }
        return failed < entries.count
    }

    /// Whether something in the archive proves the password, although files failed with it. `paths` are what was
    /// asked for, empty for everything.
    private func isRight(_ password: String?, for input: Prepared, types: [String], failed: [String],
                         among paths: [String] = []) async throws(EngineError) -> Bool {
        guard let entries = try await lockedEntries(in: input, types: types, password: password) else { return false }
        let chosen = Set(paths), asked = paths.isEmpty ? entries : entries.filter { PathParts.contains($0.path, inAnyOf: chosen) }
        // Another file opened with it, or a wrong one would have been refused outright.
        if !asked.isEmpty, failed.count < asked.count || asked.allSatisfy(\.refusesWrongPasswords) { return true }
        // It unlocked the names: without it the archive doesn't even list.
        let locked = try await read(["l", "-slt", "-sccUTF-8"] + types + [input.path], input: input, password: nil)
        do {
            try Self.check(locked)
        } catch { return error.failure == .passwordRequired }
        // One that wasn't asked for may open with it: the first is the quickest to get at in a solid 7z, the smallest elsewhere.
        let others = paths.isEmpty ? [] : entries.filter { !PathParts.contains($0.path, inAnyOf: chosen) }
        guard let first = others.first, let smallest = others.min(by: { $0.size ?? .max < $1.size ?? .max }) else { return false }
        for path in Set([first.path, smallest.path]) {
            let list = try NameList([path])
            defer { list.remove() }
            let test = try await read(["t", "-bso0", "-bsp0", "-sccUTF-8"] + types + NameList.literally + [input.path] + list.including, input: input, password: password)
            if test.status == 0 { return true }
        }
        return false
    }

    /// The encrypted files with contents; nil when the archive doesn't list with `password`.
    private func lockedEntries(in input: Prepared, types: [String], password: String?) async throws(EngineError) -> [ChecksumEntry]? {
        let result = try await read(["l", "-slt", "-sccUTF-8"] + types + [input.path], input: input, password: password)
        guard result.status == 0 else { return nil }
        return Self.parseSections(result.output, item: ChecksumEntry.init)?.items.filter { $0.isEncrypted && $0.hasContents }
    }
}
