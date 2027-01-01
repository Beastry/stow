import Foundation
import Synchronization
import Testing
@testable import Stow

/// Reading what is left of a ZIP whose list of files is damaged (#453). What each case holds and why it is
/// in or out: Handoff/zip-recovery-2026-12-22.md.
@Suite("Damaged ZIP recovery", .enabled(if: SevenZip.bundled() != nil))
struct ZipRecoveryTests {
    let sevenZip = SevenZip.bundled()!

    // MARK: - The corpus

    @Test(arguments: DamagedZIP.Writer.allCases)
    func intactArchivesNeedNoRecovery(_ writer: DamagedZIP.Writer) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "intact.zip")
        try DamagedZIP(writer).data.write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        #expect(listing.recovery == nil)
        #expect(EditableFormat(listing: listing, fileName: "intact.zip") == .zip)
        #expect(try await extracted(zip, listing, into: folder) == DamagedZIP.contents)
    }

    /// Every way to damage every writer's archive: exact bytes where it is recovered, the same failure as
    /// before where it isn't, and nothing at all recovered without being asked to.
    @Test(arguments: DamagedZIP.Writer.allCases, DamagedZIP.Damage.allCases)
    func recoversExactlyWhatIsProven(_ writer: DamagedZIP.Writer, _ damage: DamagedZIP.Damage) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "damaged.zip")
        let bytes = try DamagedZIP(writer).damaged(damage)
        try bytes.write(to: zip)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: zip.path)

        switch DamagedZIP.outcome(of: damage, for: writer) {
        case .opens:
            let listing = try await sevenZip.list(.file(zip), recovering: true)
            #expect(listing.recovery == nil)
            #expect(listing.entries == (try await sevenZip.list(.file(zip)).entries))
            await #expect(throws: EngineError.self) { try await extracted(zip, listing, into: folder) }
        case .refused:
            let strict = await failure(zip)
            #expect(strict != nil)
            #expect(await failure(zip, recovering: true) == strict)
        case .recovered(let damaged, let undecided, let missing):
            #expect(await failure(zip)?.failure == .failed)
            let listing = try await sevenZip.list(.file(zip), recovering: true)
            let recovery = try #require(listing.recovery)
            var expected = DamagedZIP.contents.filter { !missing.contains($0.key) && !(damaged + undecided).contains($0.key) }
            if damage == .nameAndMissingDirectory {
                // Contents have a checksum, names don't. This is why the notice says names can't be checked.
                expected["Eocs/raw.bin"] = expected.removeValue(forKey: "Docs/raw.bin")
            }
            #expect(recovery.damaged == damaged)
            #expect(recovery.undecided == undecided)
            #expect(recovery.verified == expected.count)
            #expect(Set(listing.entries.filter { !$0.isFolder }.map(\.path)) == Set(expected.keys))
            #expect(EditableFormat(listing: listing, fileName: "damaged.zip") == nil)
            #expect(try await extracted(zip, listing, into: folder) == expected)
            // Without the listing's consent the same extraction still fails.
            await #expect(throws: EngineError.self) { try await extracted(zip, nil, into: folder) }
        }
        #expect(try Data(contentsOf: zip) == bytes)
        #expect(try zip.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func saysHowMuchWasNotRead() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "header.zip")
        let base = try DamagedZIP(.infozip)
        try base.damaged(.headerAndMissingDirectory).write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        // Everything after the damaged header's signature.
        #expect(listing.recovery?.unreadBytes == Int64(base.directory - base.entries[1].header - 4))
        #expect(listing.tailSize == nil)
    }

    // MARK: - Names, links and duplicates

    @Test func linksAndPermissionsAreLostOnlyWithTheirRecords() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let entries: [ZipFixture.Entry] = [.file("a.txt", "hello"), .symlink("inside", to: "a.txt"), .symlink("outside", to: "../../elsewhere")]
        let base = try fixture(entries, in: folder)

        let count = folder.url.appending(path: "count.zip")
        try base.damaged(.wrongCount).write(to: count)
        var listing = try await sevenZip.list(.file(count), recovering: true)
        #expect(listing.recovery?.lostAttributes == false)
        #expect(listing.entries.map(\.isSymlink) == [false, true, true])
        let out = try folderToExtractInto(folder)
        let result = try await sevenZip.extract(.file(count), into: out, leavingOut: []) { _ in }
        #expect(result.refusedLinks.map(\.path) == ["outside"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: out.appending(path: "inside").path) == "a.txt")
        #expect(TemporaryFolder.contents(of: out) == ["a.txt", "inside"])

        let gone = folder.url.appending(path: "gone.zip")
        try base.damaged(.missingDirectory).write(to: gone)
        listing = try await sevenZip.list(.file(gone), recovering: true)
        #expect(listing.recovery?.lostAttributes == true)
        #expect(listing.entries.allSatisfy { !$0.isSymlink })
        #expect(try await extracted(gone, listing, into: folder)
            == ["a.txt": Data("hello".utf8), "inside": Data("a.txt".utf8), "outside": Data("../../elsewhere".utf8)])
    }

    @Test func unsafeNamesStayInsideTheFolder() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "unsafe.zip")
        try fixture([.file("../../outside.txt", "contained"), .file("/absolute.txt", "rooted"), .file("ok.txt", "fine")], in: folder)
            .damaged(.missingDirectory).write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        #expect(listing.recovery?.verified == 3)
        let files = try await extracted(zip, listing, into: folder)
        #expect(files == ["outside.txt": Data("contained".utf8), "absolute.txt": Data("rooted".utf8), "ok.txt": Data("fine".utf8)])
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "outside.txt").path))
    }

    /// 7-Zip reports and leaves out files by name, so a name shared with a damaged file decides nothing.
    @Test(arguments: [
        (["same.txt", "same.txt", "other.txt"], [], ["same.txt", "same.txt"]),
        (["Same.txt", "same.TXT", "other.txt"], ["Same.txt"], ["same.TXT"]),
        (["caf\u{E9}.txt", "cafe\u{301}.txt", "other.txt"], [], ["caf\u{E9}.txt", "cafe\u{301}.txt"]),
        (["folder", "folder/inside.txt", "other.txt"], ["folder"], ["folder/inside.txt"]),
    ])
    func filesSharingADamagedNameAreUndecided(_ names: [String], _ damaged: [String], _ undecided: [String]) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let base = try fixture(names.map { .file($0, "contents of \($0)") }, in: folder)
        let zip = folder.url.appending(path: "shared.zip")
        try base.flipping(base.entries[0].data).prefix(base.directory).write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        #expect(listing.recovery?.damaged.map { Array($0.utf8) } == damaged.map { Array($0.utf8) })
        #expect(listing.recovery?.undecided.map { Array($0.utf8) } == undecided.map { Array($0.utf8) })
        #expect(listing.entries.map(\.path) == ["other.txt"])
        #expect(try await extracted(zip, listing, into: folder) == ["other.txt": Data("contents of other.txt".utf8)])
    }

    @Test func provenFilesSharingANameAreAllKept() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "twice.zip")
        try fixture([.file("a.txt", "older"), .file("a.txt", "newer")], in: folder).damaged(.missingDirectory).write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        #expect(listing.recovery == ArchiveRecovery(verified: 2, lostAttributes: true))
        #expect(Set(try await extracted(zip, listing, into: folder).values) == [Data("older".utf8), Data("newer".utf8)])
    }

    /// Leaving out takes the name literally: nothing in it is a pattern, a switch or a list.
    @Test(arguments: ["*", "?.txt", "@b.txt", "-x", " b.txt ", "\"b.txt\"", "../b.txt", "/b.txt", "Docs\\b.txt", "Docs//b.txt", "日本.txt", "tab\t.txt"])
    func leavesOutOddNamesOnly(_ name: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let base = try fixture([.file("a.txt", "one"), .file(name, "two"), .file("b.txt", "three"), .file("Docs/c.txt", "four")], in: folder)
        let zip = folder.url.appending(path: "odd.zip")
        try base.flipping(base.entries[1].data).prefix(base.directory).write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        #expect(listing.recovery?.leftOut.count == 1)
        #expect(listing.entries.map(\.path) == ["a.txt", "b.txt", "Docs/c.txt"])
        #expect(try await extracted(zip, listing, into: folder)
            == ["a.txt": Data("one".utf8), "b.txt": Data("three".utf8), "Docs/c.txt": Data("four".utf8)])
    }

    @Test func aMethodStowCannotUnpackDecidesNothing() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let base = try fixture([.file("a.txt", "one"), .file("new.txt", "two")], in: folder)
        var bytes = [UInt8](base.data.prefix(base.directory))
        bytes[base.entries[1].header + 8] = 97
        let zip = folder.url.appending(path: "method.zip")
        try Data(bytes).write(to: zip)
        let recovery = try #require(try await sevenZip.list(.file(zip), recovering: true).recovery)
        #expect(recovery.damaged.isEmpty)
        #expect(recovery.undecided == ["new.txt"])
    }

    /// LZMA and PPMd start with how they're packed. 7-Zip says "Unsupported Method" when that's what is damaged.
    @Test(arguments: [("LZMA", 2), ("PPMd", 1)]) func aDamagedStartIsDamage(method: String, offset: Int) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for name in ["a.txt", "b.txt"] { try DamagedZIP.contents["last.txt"]!.write(to: folder.url.appending(path: name)) }
        let zip = folder.url.appending(path: "start.zip")
        try SevenZip.check(await sevenZip.run(["a", "-mm=\(method)", zip.path, folder.url.path + "/a.txt", folder.url.path + "/b.txt"], password: nil))
        let base = try DamagedZIP(Data(contentsOf: zip))
        try base.flipping(base.entry("a.txt").data + offset, by: 0x20).prefix(base.directory).write(to: zip)
        try #require(await sevenZip.run(["t", zip.path], password: nil).errors.contains("ERROR: Unsupported Method : a.txt\n"))
        let listing = try await sevenZip.list(.file(zip), recovering: true), recovery = try #require(listing.recovery)
        #expect(recovery.damaged == ["a.txt"] && recovery.undecided.isEmpty && recovery.verified == 1)
        #expect(try await extracted(zip, listing, into: folder) == ["b.txt": DamagedZIP.contents["last.txt"]!])
    }

    @Test func legacyNamesKeepTheirBytes() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "legacy.zip")
        try fixture([.file("a.txt", "one"), .legacy("café.txt", encoding: .isoLatin1, "coffee")], in: folder)
            .damaged(.missingDirectory).write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        #expect(listing.entries.last?.rawPath == "café.txt".data(using: .isoLatin1))
    }

    /// The names 7-Zip is to leave out go through a file: none stays behind, whatever happens.
    @Test func removesItsListsOfNames() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let name = "\(UUID().uuidString).txt"
        let base = try fixture([.file("a.txt", "one"), .file(name, "two")], in: folder)
        let zip = folder.url.appending(path: "damaged.zip")
        try base.flipping(base.entries[1].data).prefix(base.directory).write(to: zip)
        let listing = try await sevenZip.list(.file(zip), recovering: true)
        #expect(listing.recovery?.damaged == [name])
        _ = try await extracted(zip, listing, into: folder)
        try base.flipping(base.entries[0].data).prefix(base.directory).write(to: zip)
        await #expect(throws: EngineError.self) { try await extracted(zip, listing, into: folder) }
        let temporary = FileManager.default.temporaryDirectory
        let lists = try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("stow-") && $0.hasSuffix(".txt") }
        #expect(!lists.contains { (try? String(contentsOf: temporary.appending(path: $0), encoding: .utf8))?.contains(name) == true })
    }

    // MARK: - Outside the boundary

    /// Each fails the way it did before Stow could recover anything.
    @Test func everythingElseFailsAsBefore() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let base = try fixture([.file("a.txt", "one"), .file("b.txt", "two")], in: folder)
        let plain = folder.url.appending(path: "Plain", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: false)
        for (name, data) in DamagedZIP.contents where !name.contains("/") { try data.write(to: plain.appending(path: name)) }
        try DamagedZIP.contents["Docs/raw.bin"]!.write(to: plain.appending(path: "raw.bin"))
        func pack(_ name: String, _ options: [String], password: String? = nil) async throws -> URL {
            let url = folder.url.appending(path: name)
            try SevenZip.check(await sevenZip.run(["a"] + options + [url.path, plain.path + "/."], password: password))
            return url
        }
        func damaged(_ url: URL, _ damage: DamagedZIP.Damage) throws -> Data { try DamagedZIP(Data(contentsOf: url)).damaged(damage) }

        // One of several volumes: the last says so in its end record, the first in its signature.
        var lastVolume = [UInt8](base.data)
        lastVolume[base.end + 4] = 1
        lastVolume[base.end + 6] = 1
        // 7-Zip writes this name with "_", so nothing can leave out exactly this file.
        let newline = try fixture([.file("new\nline.txt", "one"), .file("b.txt", "two")], in: folder)

        var cases: [(name: String, data: Data)] = [
            ("nothing-proven.zip", base.flipping(base.entries[0].data).prefix(base.entries[1].header)),
            ("only-folders.zip", try fixture([.folder("Docs"), .folder("More")], in: folder).damaged(.missingEnd)),
            ("first-header.zip", base.flipping(base.entries[0].header).prefix(base.directory)),
            ("prefix.zip", Data("#!/bin/sh\n".utf8) + (try base.damaged(.missingDirectory))),
            ("prefix-and-count.zip", Data("#!/bin/sh\n".utf8) + (try base.damaged(.wrongCount))),
            ("empty.zip", Data()),
            ("text.zip", Data("Not an archive".utf8)),
            ("last-volume.zip", Data(lastVolume)),
            ("first-volume.zip", Data([0x50, 0x4B, 7, 8]) + (try base.damaged(.missingDirectory))),
            ("newline.zip", newline.flipping(newline.entries[0].data).prefix(newline.directory)),
        ]
        for method in ["ZipCrypto", "AES256"] {
            let encrypted = try await pack("\(method).zip", ["-tzip", "-mem=\(method)", "-p"], password: "swordfish\nswordfish")
            for damage in [DamagedZIP.Damage.missingEnd, .missingDirectory, .wrongCount] {
                cases.append(("\(method)-\(damage.rawValue).zip", try damaged(encrypted, damage)))
            }
        }
        let split = try await pack("split.zip", ["-tzip", "-v1k"])
        for part in ["001", "002"] {
            cases.append(("part.zip.\(part)", try Data(contentsOf: split.appendingPathExtension(part))))
        }
        for (name, options) in [("other.7z", ["-t7z"]), ("other.tar", ["-ttar"])] {
            let data = try Data(contentsOf: await pack(name, options))
            cases += [("cut-\(name)", data.prefix(data.count / 2)), ("cut-\(name).zip", data.prefix(data.count / 2))]
        }

        for (name, data) in cases {
            let url = folder.url.appending(path: "case-\(name)")
            try data.write(to: url)
            for password in [nil, "swordfish"] {
                let strict = await failure(url, password: password)
                #expect(await failure(url, password: password, recovering: true) == strict, "\(name)")
                #expect(strict != nil, "\(name)")
            }
            // The way the app asks.
            var viaEngine: EngineError?
            do { _ = try await ArchiveEngine.shared.list(url, recovering: true) { _ in } } catch { viaEngine = error }
            #expect(viaEngine != nil, "\(name)")
            #expect(try Data(contentsOf: url) == data)
            // Each part on its own: together they are a whole archive, which opens from either.
            try FileManager.default.removeItem(at: url)
        }
    }

    @Test func aTarballOfAnyNameIsNeverRecovered() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "really-a-zip.tar.gz")
        try DamagedZIP(.infozip).damaged(.missingEnd).write(to: zip)
        #expect(await failure(zip) != nil)
        #expect(await failure(zip, recovering: true) != nil)
    }

    @Test func acceptsOnlyMessagesItKnows() throws {
        let known = try #require(SevenZip.RecoveryProblems("""

            ERRORS:
            Unexpected end of archive

            ERROR: CRC Failed : a : b.txt
            ERROR: Cannot open output file : errno=92 : Illegal byte sequence : /tmp/x
            """))
        #expect(known.files.map(\.reason) == ["CRC Failed", "Cannot open output file"])
        #expect(known.files.map(\.path) == ["a : b.txt", "errno=92 : Illegal byte sequence : /tmp/x"])
        #expect(known.files.map(\.isUnwritable) == [false, true])
        for other in ["", "ERROR: CRC Failed : a.txt", // No damage of the archive's own.
                      "ERRORS:\nHeaders Error\nUnavailable start of archive",
                      "ERRORS:\nHeaders Error\nMissing volume : x.zip.002",
                      "ERRORS:\nHeaders Error\n\nBreak signaled",
                      "ERRORS:\nHeaders Error\nERROR: no path",
                      "ERRORS:\nHeaders Error\n\nSystem ERROR:\nE_OUTOFMEMORY"] {
            #expect(SevenZip.RecoveryProblems(other) == nil, "\(other)")
        }
    }

    // MARK: - Cancelling

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func cancellingTheCheckStopsIt(throughTheEngine: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        // Four sparse 3 GB files: found at once, and many seconds to read.
        let zip = folder.url.appending(path: "large.zip")
        #expect(FileManager.default.createFile(atPath: zip.path, contents: nil))
        let handle = try FileHandle(forWritingTo: zip)
        let size = 3_000_000_000
        var offset = 0
        for index in 0 ..< 4 {
            let one = try fixture([.file("large-\(index).bin", "x")], in: folder)
            var header = [UInt8](one.data.prefix(one.entries[0].data))
            for field in [18, 22] { header.replaceSubrange(field ..< field + 4, with: (0 ..< 4).map { UInt8(truncatingIfNeeded: size >> ($0 * 8)) }) }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: header)
            offset += header.count + size
        }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.close()

        let clock = ContinuousClock()
        let listed = try await sevenZip.run(["l", "-slt", zip.path], password: nil)
        #expect(listed.status == 2)
        let sevenZip = sevenZip
        let task = Task {
            if throughTheEngine { return try await ArchiveEngine.shared.list(zip, recovering: true) { _ in } }
            return try await sevenZip.list(.file(zip), recovering: true)
        }
        try await Task.sleep(for: .milliseconds(700))
        let cancelled = clock.now
        task.cancel()
        await #expect(throws: EngineError(.cancelled)) { _ = try await task.value }
        #expect(clock.now - cancelled < .seconds(5))
        let attributes = try FileManager.default.attributesOfItem(atPath: zip.path)
        #expect(attributes[.size] as? Int == offset)
    }

    // MARK: - In the app

    /// Opening an archive to look inside recovers it; everything that acts on a whole archive doesn't.
    @Test @MainActor func onlyOpeningToBrowseRecovers() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "download.zip")
        try DamagedZIP(.infozip).damaged(.missingEnd).write(to: zip)
        let app = AppState()
        app.open(zip)
        for _ in 0 ..< 2_000 where app.browser == nil && app.openFailure == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(app.openFailure == nil)
        let archive = try #require(app.browser?.archive)
        #expect(archive.source?.recovery?.verified == 5)
        #expect(archive.checkup.first?.title == String(localized: "Damaged ZIP: files may be missing"))

        let queue = BatchQueue()
        var cleaned: [URL]?
        queue.aftercare = { sources, _ in cleaned = sources.map(\.archive) }
        let out = try folderToExtractInto(folder)
        queue.enqueue([zip], into: out)
        for _ in 0 ..< 2_000 where queue.summary.failed == 0 && queue.summary.completed == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(queue.summary.failed == 1 && queue.summary.completed == 0)
        #expect(cleaned?.isEmpty != false)
        #expect(TemporaryFolder.contents(of: out).isEmpty)
        await #expect(throws: EngineError.self) { try await sevenZip.test(.file(zip)) { _ in } }
        #expect(FileManager.default.fileExists(atPath: zip.path))
    }

    @Test @MainActor func extractingInTheAppIsExactAndNeverComplete() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "damaged.zip")
        let bytes = try DamagedZIP(.descriptors).damaged(.contentsAndMissingDirectory)
        try bytes.write(to: zip)
        await #expect(throws: EngineError.self) { try await ArchiveEngine.shared.list(zip) }
        let listing = try await ArchiveEngine.shared.list(zip, recovering: true) { _ in }
        #expect(listing.recovery?.leftOut == ["Docs/plan.txt", "last.txt"])
        let archive = Archive(listing: listing, url: zip)
        #expect(archive.source?.recovery == listing.recovery)

        func extract(_ paths: [String]?) async throws -> [String: Data] {
            let out = try folderToExtractInto(folder)
            let selection = try paths?.map { try #require(archive.entry(at: $0)) }
            let result = try await Extraction.run(archive, selection: selection, to: out) { _ in }
            #expect(result.report.isRecovered == true)
            // Nothing that trashes an archive after a complete extraction may run.
            #expect(!result.isComplete)
            #expect(result.incompleteTitle == String(localized: "Extracted from a damaged archive"))
            #expect(result.shortfall?.brief == String(localized: "Extracted, but files may be missing"))
            return try files(in: result.placed.count == 1 ? result.placed[0] : out)
        }
        let good = DamagedZIP.contents.filter { !["Docs/plan.txt", "last.txt"].contains($0.key) }
        #expect(try await extract(nil) == good)
        #expect(try await extract(["Docs"]) == ["raw.bin": good["Docs/raw.bin"]!, "empty.txt": Data()])
        let one = try folderToExtractInto(folder)
        _ = try await Extraction.run(archive, selection: [try #require(archive.entry(at: "Café.txt"))], to: one) { _ in }
        #expect(try files(in: one) == ["Café.txt": good["Café.txt"]!])
        #expect(try Data(contentsOf: zip) == bytes)
    }

    /// The files are compared with their checksums again while they're written.
    @Test @MainActor func damageSinceOpeningFailsTheExtraction() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "damaged.zip")
        let base = try DamagedZIP(.infozip)
        try base.damaged(.missingDirectory).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip, recovering: true) { _ in }, url: zip)
        #expect(archive.source?.recovery?.leftOut == [])
        try base.damaged(.contentsAndMissingDirectory).write(to: zip)
        let out = try folderToExtractInto(folder)
        await #expect(throws: (any Error).self) { try await Extraction.run(archive, selection: nil, to: out) { _ in } }
        #expect(TemporaryFolder.contents(of: out).isEmpty)
    }

    @Test @MainActor func aRecoveredArchiveIsReadOnlyUntilItIsWhole() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "download.zip")
        let base = try DamagedZIP(.infozip)
        try base.damaged(.missingEnd).write(to: zip)
        let listing = try await ArchiveEngine.shared.list(zip, recovering: true) { _ in }
        let session = EditSession(base: listing, url: zip)
        #expect(session.format == nil)
        #expect(session.readOnlyReason == String(localized: "This ZIP is damaged, so it’s read-only. Extract the files, or pack them into a new archive."))
        let model = BrowserModel(archive: Archive(listing: listing, url: zip))
        #expect(await model.saveArchiveComment("Mine") == session.readOnlyReason)
        #expect(try Data(contentsOf: zip) == base.damaged(.missingEnd))

        // Still damaged, differently.
        try base.damaged(.contentsAndMissingDirectory).write(to: zip)
        #expect(await session.reload(password: nil))
        #expect(session.base.recovery?.damaged == ["Docs/plan.txt"])
        // Downloaded again.
        try base.data.write(to: zip)
        #expect(await session.reload(password: nil))
        #expect(session.base.recovery == nil)
        #expect(session.format == .zip)
        // An archive that opened whole and is damaged now fails, as ever.
        try base.damaged(.missingEnd).write(to: zip)
        #expect(await !session.reload(password: nil))
    }

    @Test @MainActor func anAppIsNotInstalledFromADamagedArchive() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "app.zip")
        try fixture([.file("Tool.app/Contents/Info.plist", "<plist/>"), .file("Tool.app/Contents/MacOS/Tool", "x")], in: folder)
            .damaged(.missingEnd).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip, recovering: true) { _ in }, url: zip)
        let app = try #require(archive.entry(at: "Tool.app"))
        let applications = try folderToExtractInto(folder)
        await #expect(throws: EngineError.self) {
            try await Installer.installApp(app, from: archive, into: applications, removeQuarantine: false,
                                           ask: { _ in .proceed }, onProgress: { _ in })
        }
        #expect(TemporaryFolder.contents(of: applications).isEmpty)
    }

    @Test func theNoticeSaysWhatWasChecked() throws {
        func archive(_ recovery: ArchiveRecovery?) -> Archive {
            Archive(listing: ArchiveListing(type: "zip", entries: [ListedEntry(path: "a.txt", isFolder: false, size: 3)], recovery: recovery),
                    url: URL(filePath: "/tmp/a.zip"))
        }
        #expect(archive(nil).checkup.contains { $0.severity == .fine })
        var recovery = ArchiveRecovery(verified: 1)
        let least = archive(recovery).checkup
        #expect(!least.contains { $0.severity == .fine }, "nothing is fine about it")
        #expect(least.map(\.title) == [String(localized: "Damaged ZIP: files may be missing")])
        #expect(least[0].severity == .caution)

        recovery.damaged = (1 ... 12).map { "broken-\($0).txt" }
        recovery.undecided = ["unknown.txt"]
        recovery.lostAttributes = true
        recovery.unreadBytes = 4096
        let findings = Checkup.findings(for: recovery)
        #expect(findings.count == 4)
        #expect(findings.allSatisfy { $0.severity == .caution })
        #expect(findings[0].detail.contains(Int64(4096).bytes))
        #expect(findings[1].detail.contains("“broken-10.txt”"))
        #expect(!findings[1].detail.contains("broken-11"), "the rest are counted")
        #expect(findings[2].detail.contains("“unknown.txt”"))
    }

    // MARK: - Fuzzing

    /// Damage nobody thought of: whatever is recovered is one of the files that went in, byte for byte.
    @Test(.timeLimit(.minutes(5)), arguments: DamagedZIP.Writer.allCases)
    func mutantsNeverYieldWrongContents(_ writer: DamagedZIP.Writer) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let base = try DamagedZIP(writer)
        let originals = Set(DamagedZIP.contents.values)
        var recovered = 0
        for index in 0 ..< 42 {
            // Half of them have lost the directory as well, so the files' own headers are all there is.
            let seed = index % 2 == 0 ? base.data : base.data.prefix(base.directory)
            let mutant = Mutator.mutant(of: Data(seed), name: writer.rawValue, index: index / 2, seed: 453)
            let zip = folder.url.appending(path: "mutant-\(index).zip")
            try mutant.data.write(to: zip)
            guard let listing = try? await sevenZip.list(.file(zip), recovering: true), let recovery = listing.recovery else { continue }
            recovered += 1
            let files = try await extracted(zip, listing, into: folder)
            #expect(files.values.allSatisfy(originals.contains), "\(mutant.label)")
            #expect(files.count <= recovery.verified, "\(mutant.label)")
            #expect(await failure(zip) != nil, "\(mutant.label) was recovered without need")
            #expect(try Data(contentsOf: zip) == mutant.data)
        }
        #expect(recovered > 5)
    }

    // MARK: - Helpers

    private func failure(_ zip: URL, password: String? = nil, recovering: Bool = false) async -> EngineError? {
        do { _ = try await sevenZip.list(.file(zip), password: password, recovering: recovering) } catch { return error }
        return nil
    }

    private func fixture(_ entries: [ZipFixture.Entry], in folder: TemporaryFolder) throws -> DamagedZIP {
        let url = folder.url.appending(path: "fixture.zip")
        try ZipFixture(entries: entries).write(to: url)
        return try DamagedZIP(Data(contentsOf: url))
    }

    private func folderToExtractInto(_ folder: TemporaryFolder) throws -> URL {
        let out = folder.url.appending(path: "out-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        return out
    }

    /// Extracts everything the way the engine does for `listing`, and reads it back.
    private func extracted(_ zip: URL, _ listing: ArchiveListing?, into folder: TemporaryFolder) async throws -> [String: Data] {
        let out = try folderToExtractInto(folder)
        _ = try await sevenZip.extract(.file(zip), into: out, leavingOut: listing?.recovery?.leftOut) { _ in }
        return try files(in: out)
    }

    /// Every file below `folder` by its path there.
    private func files(in folder: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in TemporaryFolder.contents(of: folder) {
            let url = folder.appending(path: path)
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { continue }
            result[path.precomposedStringWithCanonicalMapping] = try Data(contentsOf: url)
        }
        return result
    }
}
