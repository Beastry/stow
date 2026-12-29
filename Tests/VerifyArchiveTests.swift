import Foundation
import Synchronization
import Testing
@testable import Stow

/// Archives to check, made in a folder of their own by the bundled 7-Zip.
@MainActor
struct VerifyFixture {
    let folder: TemporaryFolder
    let sevenZip: SevenZip

    /// Long enough not to be in any header by chance.
    static let marker = Data("stow-verify-payload-0123456789abcdef".utf8)

    init() throws {
        folder = try TemporaryFolder()
        sevenZip = try #require(SevenZip.bundled())
    }

    func cleanUp() { folder.cleanUp() }

    /// Stored, so a byte of a file is a byte of the archive.
    func archive(_ format: PackFormat, named name: String = "Sample", password: String? = nil, hidesNames: Bool = true,
                 volumeSize: Int64? = nil, level: CompressionLevel = .store) async throws -> URL {
        let input = folder.url.appending(path: "in-" + UUID().uuidString), output = folder.url.appending(path: "out-" + UUID().uuidString)
        let work = folder.url.appending(path: "work-" + UUID().uuidString)
        for url in [input.appending(path: "Docs"), output, work] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let filler = Data((0..<4_000).map { UInt8(truncatingIfNeeded: $0 * 37) })
        try (filler + Self.marker + filler).write(to: input.appending(path: "Docs/a.bin"))
        try (filler + filler).write(to: input.appending(path: "b.bin"))
        try Data().write(to: input.appending(path: "empty.txt"))
        let request = CreateRequest(operationID: UUID().uuidString, archiveName: name, format: format, level: level,
                                    password: password, volumeSize: volumeSize, encryptFilenames: hidesNames)
        let report = try await sevenZip.create(request, from: input, into: output, work: work) { _ in }
        return output.appending(path: try #require(report.files.first))
    }

    /// Flips one byte of `marker` in place, leaving every header alone.
    func damage(_ url: URL) throws {
        var data = try Data(contentsOf: url)
        let range = try #require(data.range(of: Self.marker))
        data[range.lowerBound + 5] ^= 0xFF
        try data.write(to: url)
    }

    func damage(_ url: URL, at offset: Int) throws {
        var data = try Data(contentsOf: url)
        data[offset] ^= 0xFF
        try data.write(to: url)
    }

    func truncate(_ url: URL, to fraction: Double) throws {
        let data = try Data(contentsOf: url)
        try data.prefix(Int(Double(data.count) * fraction)).write(to: url)
    }

    /// A copy of a RAR from the fuzz corpus: 7-Zip reads RAR but can't make one.
    func rar(_ name: String) throws -> URL {
        let bundle = try #require(Bundle.allBundles.first { $0.bundleURL.pathExtension == "xctest" })
        let source = try #require(bundle.resourceURL).appending(path: "Fixtures/Fuzz/\(name)")
        let copy = folder.url.appending(path: UUID().uuidString + "-" + name)
        try Data(contentsOf: source).write(to: copy)
        return copy
    }
}

@Suite("Checking archives", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct VerifyArchiveTests {
    @Test(arguments: [PackFormat.zip, .sevenZip])
    func healthyArchivesAreComparedCompletely(format: PackFormat) async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(format)
        let report = try await ArchiveCheck.run(url)
        #expect(report.basis == .files && report.coverage == .all)
        // The folder and the empty file have nothing in them to compare.
        #expect(report.files == 2 && report.checked == 2)
    }

    /// The listing (headers only) is still perfect, so only reading the data can tell.
    @Test(arguments: [PackFormat.zip, .sevenZip])
    func oneFlippedByteFailsAlthoughTheListingIsFine(format: PackFormat) async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(format)
        try fixture.damage(url)
        let listing = try await ArchiveEngine.shared.list(url)
        #expect(listing.entries.contains { $0.path == "Docs/a.bin" && $0.size == 8_036 })
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
        // The names cross XPC with the error.
        #expect(error?.damage?.names == ["Docs/a.bin"] && error?.damage?.count == 1)
        let failure = Failure(try #require(error), .verify, name: "Sample")
        #expect(failure.kind == .damaged && failure.code.description == "VER-120")
        #expect(failure.advice.contains("Docs/a.bin") && failure.brief.contains("a.bin"))
    }

    @Test(arguments: [PackFormat.zip, .sevenZip])
    func truncatedArchivesFail(format: PackFormat) async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(format)
        try fixture.truncate(url, to: 0.6)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
        #expect(Failure(try #require(error), .verify, name: "Sample").kind == .damaged)
    }

    @Test(arguments: ["seed-rar4.rar", "seed-rar5-stored.rar"])
    func rarIsReadToo(name: String) async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let healthy = try fixture.rar(name)
        let report = try await ArchiveCheck.run(healthy)
        #expect(report.coverage == .all && report.type.hasPrefix("Rar"))

        // Both store their text uncompressed. The last file's data ends before the closing headers.
        let output = folderFor(fixture)
        let listing = try await ArchiveEngine.shared.list(healthy)
        _ = try await Extraction.run(Archive(listing: listing, url: healthy), selection: nil, to: output) { _ in }
        let file = try #require(listing.entries.first { !$0.isFolder && !$0.isSymlink })
        let text = try Data(contentsOf: output.appending(path: TemporaryFolder.contents(of: output)
            .first { $0.hasSuffix(file.path) } ?? file.path))
        let bytes = try Data(contentsOf: healthy)
        let payload = try #require(bytes.range(of: text))

        let damaged = try fixture.rar(name)
        try fixture.damage(damaged, at: payload.lowerBound + 3)
        _ = try await ArchiveEngine.shared.list(damaged)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(damaged) }
        #expect(error?.damage?.names == [file.path])

        let truncated = try fixture.rar(name)
        try bytes.prefix(payload.lowerBound + 10).write(to: truncated)
        let cut = await expectEngineFailure(.failed) { try await ArchiveCheck.run(truncated) }
        #expect(Failure(try #require(cut), .verify, name: name).kind == .damaged)
    }

    private func folderFor(_ fixture: VerifyFixture) -> URL {
        let url = fixture.folder.url.appending(path: "extracted-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Encryption

    @Test(arguments: [(PackFormat.zip, true), (.sevenZip, true), (.sevenZip, false)])
    func encryptedArchivesTellDamageFromAWrongPassword(format: PackFormat, hidesNames: Bool) async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(format, password: "swordfish", hidesNames: hidesNames)
        await expectEngineFailure(.passwordRequired) { try await ArchiveCheck.run(url) }
        await expectEngineFailure(.wrongPassword) { try await ArchiveCheck.run(url, password: "herring") }
        let report = try await ArchiveCheck.run(url, password: "swordfish")
        #expect(report.coverage == .all && report.files == 2)

        // Encrypted, so the marker can't be found: well inside the first file's data.
        try fixture.damage(url, at: 2_000)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url, password: "swordfish") }
        #expect(error?.damage?.count == 1)
        await expectEngineFailure(.wrongPassword) { try await ArchiveCheck.run(url, password: "herring") }
    }

    @Test func filesWithDifferentPasswordsAreNotAskedForForever() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = fixture.folder.url.appending(path: "Mixed.zip")
        for (name, password) in [("one.txt", "first"), ("two.txt", "second")] {
            let file = fixture.folder.url.appending(path: name)
            try Data((name + " contents").utf8).write(to: file)
            let result = try await fixture.sevenZip.run(["a", "-tzip", "-mem=AES256", "-p", url.path, file.path], password: password)
            try #require(result.status == 0)
        }
        await expectEngineFailure(.wrongPassword) { try await ArchiveCheck.run(url, password: "neither") }
        let error = await expectEngineFailure(.severalPasswords) { try await ArchiveCheck.run(url, password: "first") }
        #expect(Failure(try #require(error), .verify, name: "Mixed.zip").code.description == "VER-110")
    }

    // MARK: Split archives

    @Test(arguments: [PackFormat.zip, .sevenZip])
    func splitArchivesAreReadAcrossTheirParts(format: PackFormat) async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let first = try await fixture.archive(format, volumeSize: 3_000)
        let parts = try await ArchiveEngine.parts(of: first)
        try #require(parts.count > 4)
        #expect(try await ArchiveCheck.run(first).coverage == .all)

        // A part from another copy, or damaged in place: every part is there, so nothing is "missing".
        let second = try Data(contentsOf: parts[1])
        try fixture.damage(parts[1], at: 1_500)
        let error = try #require(await expectEngineFailure(.failed) { try await ArchiveCheck.run(first) })
        #expect(error.damage?.names == ["Docs/a.bin"])
        let failure = Failure(error, .verify, name: first.lastPathComponent)
        #expect(failure.kind == .damaged && failure.advice.contains("another copy"))
        try second.write(to: parts[1])

        let removed = try Data(contentsOf: parts[2])
        try FileManager.default.removeItem(at: parts[2])
        await expectEngineFailure(.missingVolume) { try await ArchiveCheck.run(first) }
        try removed.write(to: parts[2])
        try FileManager.default.removeItem(at: parts[parts.count - 1])
        await expectEngineFailure(.missingVolume) { try await ArchiveCheck.run(first) }
    }

    // MARK: Formats without checksums

    /// Why the report matters: the same flipped byte goes unnoticed in a TAR.
    @Test func tarSaysItHasNothingToCompare() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(.tar)
        #expect(try await ArchiveCheck.run(url).coverage == .none)
        try fixture.damage(url)
        let report = try await ArchiveCheck.run(url)
        #expect(report.coverage == .none && report.files == 2 && report.checked == 0)
        let finding = Checkup.integrityFinding(report)
        #expect(finding.severity == .info && finding.detail.contains("TAR"))
    }

    @Test(arguments: [PackFormat.tarGz, .tarBz2, .tarXz])
    func compressedTarballsAreComparedAsOneStream(format: PackFormat) async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(format)
        let report = try await ArchiveCheck.run(url)
        #expect(report.basis == .stream && report.coverage == .all)
        let size = try #require(url.fileSize)
        try fixture.damage(url, at: Int(size) / 2)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
        #expect(Failure(try #require(error), .verify, name: url.lastPathComponent).kind == .damaged)
    }

    /// The compressed stream is perfect, but the TAR in it was cut off before it was compressed.
    @Test func aTarCutOffInsideAHealthyStreamFails() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let tar = try await fixture.archive(.tar)
        try fixture.truncate(tar, to: 0.5)
        let url = fixture.folder.url.appending(path: "Cut.tar.gz")
        try #require(try await fixture.sevenZip.run(["a", "-tgzip", url.path, tar.path], password: nil).status == 0)
        await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
    }

    @Test func diskImagesAreComparedByBlockAndRawOnesSayTheyCannotBe() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let bundle = try #require(Bundle.allBundles.first { $0.bundleURL.pathExtension == "xctest" })
        let image = fixture.folder.url.appending(path: "Image.dmg")
        try FileManager.default.copyItem(at: #require(bundle.resourceURL).appending(path: "Fixtures/Fixture-HFS.dmg"), to: image)
        let report = try await ArchiveCheck.run(image)
        #expect(report.basis == .blocks && report.coverage == .all)
        try fixture.truncate(image, to: 0.75)
        await expectEngineFailure(.notAnArchive) { try await ArchiveCheck.run(image) }

        // A raw image: one partition behind a boot record, no blocks and no checksums. `-tdmg`
        // refuses it, which used to read as damage.
        var raw = Data(count: 1 << 20)
        raw.replaceSubrange(446..<462, with: [0, 0, 2, 0, 0x83, 0x20, 1, 0, 1, 0, 0, 0, 0xFF, 7, 0, 0])
        raw.replaceSubrange(510..<512, with: [0x55, 0xAA])
        let plain = fixture.folder.url.appending(path: "Raw.dmg")
        try raw.write(to: plain)
        let found = try await ArchiveCheck.run(plain)
        #expect(found.type == "MBR" && found.coverage == .none)
    }

    // MARK: Other results

    @Test func unsupportedMethodsAndOtherFilesAreNotDamage() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = fixture.folder.url.appending(path: "Odd.zip")
        try ZipFixture(entries: [.file("a.txt", "some text")]).write(to: url)
        var data = try Data(contentsOf: url)
        for (signature, offset) in [([0x50, 0x4B, 3, 4], 8), ([0x50, 0x4B, 1, 2], 10)] as [([UInt8], Int)] {
            let header = try #require(data.range(of: Data(signature)))
            data[header.lowerBound + offset] = 77
        }
        try data.write(to: url)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
        let failure = Failure(try #require(error), .verify, name: "Odd.zip")
        #expect(failure.kind == .unsupportedMethod && failure.code.description == "VER-104")

        let text = fixture.folder.url.appending(path: "Notes.zip")
        try Data("just some notes".utf8).write(to: text)
        await expectEngineFailure(.notAnArchive) { try await ArchiveCheck.run(text) }
    }

    @Test func aSourceThatChangesDuringTheCheckHasNoResult() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(.zip)
        let other = try await fixture.archive(.sevenZip)
        // Replaced, rewritten in place, or gone; whether the check itself passed or not.
        for change in [{ try Data(contentsOf: other).write(to: url, options: .atomic) },
                       { try fixture.damage(url, at: 100) },
                       { try FileManager.default.removeItem(at: url) }] as [() throws -> Void] {
            let healthy = try? Data(contentsOf: url)
            await expectEngineFailure(.changedOnDisk) {
                try await ArchiveCheck.run(url, using: { checked, password, progress in
                    let report = try await ArchiveEngine.shared.verify(checked, password: password, onProgress: progress)
                    try change()
                    return report
                })
            }
            try healthy?.write(to: url)
        }
        await expectEngineFailure(.changedOnDisk) {
            try await ArchiveCheck.run(url, using: { _, _, _ in
                try FileManager.default.removeItem(at: url)
                throw EngineError(.failed, "CRC Failed : a")
            })
        }

        let split = try await fixture.archive(.zip, volumeSize: 3_000)
        let parts = try await ArchiveEngine.parts(of: split)
        await expectEngineFailure(.changedOnDisk) {
            try await ArchiveCheck.run(split, using: { checked, password, progress in
                let report = try await ArchiveEngine.shared.verify(checked, password: password, onProgress: progress)
                try fixture.damage(parts[2], at: 10)
                return report
            })
        }
    }

    @Test func nothingIsWrittenNextToTheArchive() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let healthy = try await fixture.archive(.sevenZip, level: .balanced)
        let folder = healthy.deletingLastPathComponent()
        let damaged = folder.appending(path: "Damaged.zip")
        try FileManager.default.copyItem(at: try await fixture.archive(.zip), to: damaged)
        try fixture.damage(damaged)
        func state() throws -> [String: [AnyHashable]] {
            var state: [String: [AnyHashable]] = [:]
            for name in TemporaryFolder.contents(of: folder) {
                let url = folder.appending(path: name)
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                state[name] = [try Data(contentsOf: url), attributes[.modificationDate] as? Date, attributes[.systemFileNumber] as? Int]
            }
            return state
        }
        let before = try state()
        _ = try await ArchiveCheck.run(healthy)
        await expectEngineFailure(.failed) { try await ArchiveCheck.run(damaged) }
        #expect(try state() == before && before.count == 2)
    }

    /// The engine's own copy goes whatever happens, and a stopped check leaves the engine usable.
    @Test func cancellingStopsTheEngineAndLeavesNothingBehind() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = fixture.folder.url.appending(path: "Large.7z"), input = fixture.folder.url.appending(path: "large.bin")
        // PPMd takes as long to read back as to make: about a second here, on one core.
        try Data(repeating: 7, count: 128 << 20).write(to: input)
        try #require(try await fixture.sevenZip.run(["a", "-m0=PPMd", url.path, input.path], password: nil).status == 0)
        try FileManager.default.removeItem(at: input)

        let started = AsyncStream<Void>.makeStream()
        let task = Task { try await ArchiveCheck.run(url) { _ in started.continuation.yield(()) } }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        let clock = ContinuousClock.now
        await expectEngineFailure(.cancelled) { try await task.value }
        #expect(ContinuousClock.now - clock < .seconds(2))
        // Cancelled before it began.
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ArchiveCheck.run(url)
        }
        await expectEngineFailure(.cancelled) { try await early.value }
        #expect(try await ArchiveCheck.run(try await fixture.archive(.zip)).coverage == .all)

        // The same steps in this process, where the working copy can be seen.
        let name = "Sample-\(UUID().uuidString).zip"
        let sample = fixture.folder.url.appending(path: name)
        try FileManager.default.copyItem(at: try await fixture.archive(.zip), to: sample)
        func copies() -> [String] {
            let temporary = FileManager.default.temporaryDirectory.path
            return ((try? FileManager.default.contentsOfDirectory(atPath: temporary)) ?? [])
                .filter { $0.hasPrefix("stow-in-") && FileManager.default.fileExists(atPath: "\(temporary)/\($0)/\(name)") }
        }
        for isDamaged in [false, true] {
            if isDamaged { try fixture.damage(sample) }
            let handle = try FileHandle(forReadingFrom: sample)
            defer { try? handle.close() }
            _ = try? await fixture.sevenZip.test(.descriptor(handle, name: name)) { _ in }
            #expect(copies().isEmpty)
        }
    }

    // MARK: Reading 7-Zip

    @Test func problemsAreReadFromTheStartOfTheLine() {
        let problems = SevenZip.TestProblems("""
        ERROR: CRC Failed : Docs/a.txt
        ERROR: Data Error in encrypted file. Wrong password? : b.txt
        ERROR: Wrong password : c.txt
        ERROR: CRC Failed : Wrong password : d.txt
        ERROR: Unsupported Method : e.txt
        CRC Failed : f.txt
        """)
        #expect(problems.damaged == ["Docs/a.txt", "Wrong password : d.txt"])
        #expect(problems.unclear == ["b.txt"] && problems.refused == ["c.txt"] && problems.reason == "CRC Failed")
    }

    /// "ERROR: Data Error : #0", which is what 7-Zip says after the files of a block. It was taken for a damaged file.
    @Test func aBlocksNumberIsNoDamagedFile() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        func archive(_ name: String, _ base64: String) throws -> URL {
            let url = fixture.folder.url.appending(path: name + ".7z")
            try #require(Data(base64Encoded: base64)).write(to: url)
            return url
        }
        // Read with "stale", this one ends right after its files, as one in 256 does. "swordfish" opens it.
        let locked = try archive("Locked", """
        N3q8ryccAARtawE5uQAAAAAAAAAiAAAAAAAAAOsZrw+k/I0MuRrePvlRLCL6Hc/jbXiS5XMrzKvJwia/VmmQgAAAgTMHrg/QDrA8nzkQnJ+m\
        1TPasi6wf1ocog9+uHG2SGh8bUU67mOz90hI3K2mvXymvODQIRVzjfoTRpH/E1dLeb+JtUpX0uyElDTKPrPGi35tiy9Nxdw3Z0aQMVVjLxQ2\
        icCHlpNveWEj/SRdq+gyRsrjb0hGTQUJKBjcLZqHX7TOlv60Atz7P3ekTycnz8mMmdKLgAAAABcGIAEJgJkABwsBAAEjAwEBBV0AEAAADIDK\
        CgEnsPLLAAA=
        """)
        await expectEngineFailure(.wrongPassword) { try await ArchiveCheck.run(locked, password: "stale") }
        #expect(try await ArchiveCheck.run(locked, password: "swordfish").coverage == .all)

        // Really damaged, and "swordfish" is right: it opens the other file.
        let damaged = try archive("Damaged", """
        N3q8ryccAATEEDEuugAAAAAAAAAiAAAAAAAAAB778AhKpnrfJczbyEfNSJiQfE1ujIRk84FaJnnKEt4WiqOHIAAAgTMHrg/QDrA8nzkQnJ+m\
        1TPasi6wyNuAi6hfEAJVj9uRGR6GNitqU3i5mvvf98l9qzmlbVvCYfuLfshhYTfHd3CYjrAbHjHrAXYM0IHxFxzLaa65beTkSJmouXbYzTaS\
        XsDHIsTCsNa+6H3vrTOzF4pfHm1trDtAIYQNj8JELK9m8jeBllUIUrlb012q6s7noQwKabgAAAAXBiABCYCaAAcLAQABIwMBAQVdABAAAAyA\
        ygoBLp88VQAA
        """)
        let named = await expectEngineFailure(.failed) { try await ArchiveCheck.run(damaged, password: "swordfish") }
        #expect(named?.damage?.names == ["Docs/secret.txt"] && named?.damage?.count == 1)

        // Its files are all right, and only what follows them isn't.
        let unnamed = try archive("Unnamed", """
        N3q8ryccAASJwMIzlgAAAAAAAAAhAAAAAAAAABBrb68BARRhbHNvIHNlY3JldHRvcCBzZWNyZXQAAACBMweuD8+SbmAP6+qcvzY9/nHKUfIB\
        ttljND19I62fZ+k3h2In+U8ea4QbCpYcKD8ZwgGe85HttYwuHYgAoJjF+vvfISu77JwvdKNalWreChq5Bk0cwP80uGd5Zt8xszfIbDJMqJmP\
        1plHce7T2fPYhGWAtkRISgAAAAAXBhkBCX0ABwsBAAEjAwEBBV0AEAAADICqCgFvSjiCAAA=
        """)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(unnamed) }
        #expect(error?.damage == nil)
        let failure = Failure(try #require(error), .verify, name: "Unnamed.7z")
        #expect(failure.kind == .damaged && failure.code.description == "VER-120")
        #expect(!failure.advice.contains("#0") && !failure.brief.contains("#0"))
    }

    @Test func aDamagedFileCalledLikeABlockIsNamed() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = fixture.folder.url.appending(path: "Numbered.zip")
        try ZipFixture(entries: [.file("#0", String(decoding: VerifyFixture.marker, as: UTF8.self))]).write(to: url)
        try fixture.damage(url)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
        #expect(error?.damage?.names == ["#0"])
    }

    @Test(arguments: [("ERROR: Data Error : #0", "ERROR: Data Error"),
                      ("ERROR: Data Error : #0\nERROR: CRC Failed : Docs/a.txt", "ERROR: CRC Failed : Docs/a.txt"),
                      ("ERROR: CRC Failed : #1 best.txt", "ERROR: CRC Failed : #1 best.txt")])
    func extractingNamesAFileOrNone(errors: String, message: String) {
        let error = #expect(throws: EngineError.self) {
            try SevenZip.check(SevenZip.RunResult(status: 2, output: "", errors: errors))
        }
        #expect(error?.failure == .failed && error?.message == message)
    }

    @Test func aDamagedFileNamedLikeAPasswordErrorIsDamage() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = fixture.folder.url.appending(path: "Tricky.zip")
        try ZipFixture(entries: [.file("Wrong password.txt", String(decoding: VerifyFixture.marker, as: UTF8.self))]).write(to: url)
        try fixture.damage(url)
        let error = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
        #expect(error?.damage?.names == ["Wrong password.txt"])
    }

    @Test func streamsSayWhetherTheyHaveAChecksum() {
        for (type, method, expected) in [("xz", "LZMA2:23 CRC64", true), ("xz", "LZMA2:23 NoCheck", false),
                                         ("zstd", "header-open-only: XXH64 single-segments", true),
                                         ("zstd", "header-open-only: NO-XXH64 single-segments", false),
                                         ("gzip", "", true), ("bzip2", "", true), ("lzma", "LZMA:23", false), ("Z", "", false)] {
            #expect(SevenZip.streamHasChecksum(type: type, method: method) == expected, "\(type) \(method)")
        }
    }

    @Test func entriesWithoutContentsAreNotCounted() {
        func entry(_ fields: [String: String]) -> SevenZip.ChecksumEntry? { SevenZip.ChecksumEntry(["Path": "a"].merging(fields) { $1 }) }
        #expect(SevenZip.ChecksumEntry(["Size": "3"]) == nil)
        #expect(entry(["Size": "0", "CRC": ""])?.hasContents == false)
        #expect(entry(["Size": "0", "Folder": "+"])?.hasContents == false)
        #expect(entry(["Size": "8", "Attributes": " lrwxr-xr-x", "Symbolic Link": "b", "CRC": "00000000"])?.hasContents == false)
        #expect(entry(["Size": "8", "CRC": "95A043B4"]).map { $0.hasContents && $0.hasChecksum } == true)
        #expect(entry(["Size": "8", "CRC": ""])?.hasChecksum == false)
        // AES in a ZIP: no CRC on purpose, the encrypted bytes are authenticated instead.
        #expect(entry(["Size": "8", "CRC": "", "Encrypted": "+", "Method": "AES-256 Deflate"])?.hasChecksum == true)
    }

    @Test func damagedNamesAreBounded() throws {
        let damage = try #require(DamagedFiles((1...50).map { "\($0).txt" }))
        #expect(damage.names.count == 20 && damage.count == 50)
        var error = EngineError(.failed, "CRC Failed : 1.txt")
        error.damage = damage
        #expect(EngineError(error.nsError as any Error) == error)
        let failure = Failure(error, .verify, name: "Many.zip")
        #expect(failure.advice.contains("“3.txt”") && !failure.advice.contains("“4.txt”") && failure.advice.contains("47"))
        #expect(failure.brief.contains("50") && failure.report.contains("Damaged files (50): 1.txt, 2.txt"))
    }
}
