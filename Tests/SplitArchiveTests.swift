import Foundation
import Testing
@testable import Stow

@Suite("Split archive discovery")
struct SplitArchiveTests {
    @Test func discoversOnlyMatchingContiguousParts() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for name in ["a.7z.001", "a.7z.002", "other.7z.001", "a.7z.txt"] {
            try Data([1]).write(to: folder.url.appending(path: name))
        }
        let first = folder.url.appending(path: "a.7z.001")
        #expect(try SplitArchive.parts(for: first).map(\.lastPathComponent) == ["a.7z.001", "a.7z.002"])
        #expect(SplitArchive.baseName("a.zip.001") == "a.zip")
        #expect(SplitArchive.baseName("a.7z") == nil)
        #expect(SplitArchive.baseName("notes.001") == nil)
    }

    @Test func everyFormatPackSplitsHasNumberedParts() {
        for format in PackFormat.allCases where format.supportsSplit {
            #expect(SplitArchive.baseName("Trip.\(format.fileExtension).001") == "Trip.\(format.fileExtension)")
            #expect(SplitArchive.isFirstPart(URL(filePath: "/tmp/Trip.\(format.fileExtension).001")))
        }
        #expect(SplitArchive.baseName("Trip.TGZ.012") == "Trip.TGZ")
        #expect(["Trip.gz.001", "Trip.lz4.001", "tar.001", "Trip.tar.01"].allSatisfy { SplitArchive.baseName($0) == nil })
        #expect(ArchiveFormat.infer(fromName: "Trip.tar.gz.002") == .tarGz)
        #expect(ArchiveFormat.infer(fromName: "Trip.zip.001") == .zip)
        #expect(ArchiveFormat(sevenZipType: "gzip", name: "Trip.tar.gz.001") == .tarGz)
        #expect(SevenZip.isTarball(name: "Trip.tar.xz.003") && !SevenZip.isTarball(name: "Trip.tar.003"))
    }

    /// Any part finds the others, and a gap is named.
    @Test func anyPartFindsTheOthers() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        func url(_ name: String) -> URL { folder.url.appending(path: name) }
        let names = (1...4).map { "a.tar.gz.00\($0)" }
        for name in names { try Data([1]).write(to: url(name)) }
        for name in names {
            #expect(try SplitArchive.parts(for: url(name)).map(\.lastPathComponent) == names)
            #expect(LinkedSet.main(of: url(name)).lastPathComponent == names[0])
        }
        #expect(SplitArchive.archives(from: [url(names[2]), url(names[3])]).map(\.lastPathComponent) == [names[0]])
        try FileManager.default.removeItem(at: url(names[2]))
        let gap = try #require(expectEngineFailure(.missingVolume) { try SplitArchive.parts(for: url(names[3])) })
        #expect(gap.message.contains(names[2]) && !gap.message.contains(names[1]))
        try FileManager.default.removeItem(at: url(names[0]))
        #expect(LinkedSet.main(of: url(names[3])) == url(names[3]))
        let gaps = try #require(expectEngineFailure(.missingVolume) { try SplitArchive.parts(for: url(names[3])) })
        #expect(gaps.message.contains(names[0]) && gaps.message.contains(names[2]))
        // Four digits at 1,000, whichever way the first ones are written.
        #expect(SplitArchive.firstNames(for: "a.zip.1000") == ["a.zip.0001", "a.zip.001"])
        // Not a part, but a date: it's no use to list twenty million names.
        try Data([1]).write(to: url("b.zip.001"))
        try Data([1]).write(to: url("b.zip.20261224"))
        let date = try #require(expectEngineFailure(.missingVolume) { try SplitArchive.parts(for: url("b.zip.001")) })
        #expect(date.message.contains("b.zip.002") && date.message.count < 300)
    }

    @Test func missingAndWrongNumberedPartsHaveRecovery() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let first = folder.url.appending(path: "a.zip.001")
        try Data([1]).write(to: first)
        let third = folder.url.appending(path: "a.zip.003")
        try Data([3]).write(to: third)
        expectEngineFailure(.missingVolume) { try SplitArchive.parts(for: first) }
        expectEngineFailure(.missingVolume) { try SplitArchive.parts(for: third) }
        try FileManager.default.moveItem(at: third, to: folder.url.appending(path: "a.zip.0002"))
        expectEngineFailure(.missingVolume) { try SplitArchive.parts(for: first) }
    }

    /// #502: a part of another kind of set that 7-Zip looked for in vain is named.
    @Test func otherKindsOfPartsAreNamed() throws {
        let result = SevenZip.RunResult(status: 2, output: "", errors: "ERROR: a.zip\nMissing volume : a.z01\n")
        let error = try #require(expectEngineFailure(.missingVolume) { try SevenZip.check(result) })
        #expect(error.message.contains("a.z01"))
        #expect(Failure(error, .open, name: "a.zip").kind == .missingParts)
        // Numbered parts keep the advice that helps with those.
        #expect(SplitArchive.recover(error, name: "a.zip.001") == EngineError(.missingVolume))
    }

    /// #465: every part of one archive chosen together is that archive, once.
    @Test func partsChosenTogetherAreOneArchive() {
        func one(_ paths: String...) -> [String] {
            SplitArchive.onePerArchive(paths.map { URL(filePath: "/tmp/" + $0) }).map { String($0.path.dropFirst("/tmp/".count)) }
        }
        #expect(one("a.7z.001", "a.7z.002", "a.7z.003") == ["a.7z.001"])
        // Whatever the order, where the first of them stood, among the others.
        #expect(one("x.zip", "a.7z.003", "y.tar", "a.7z.001", "a.7z.002") == ["x.zip", "a.7z.001", "y.tar"])
        // Without the first part, one of them still says what's missing.
        #expect(one("a.zip.003", "a.zip.002") == ["a.zip.002"])
        // Other archives stay apart: another folder, format or name.
        #expect(one("a.7z.001", "b/a.7z.001", "a.zip.001", "A.7z.001") == ["a.7z.001", "b/a.7z.001", "a.zip.001", "A.7z.001"])
        // Past .999, and names that only look numbered.
        #expect(one("a.7z.1000", "a.7z.999", "a.7z.001") == ["a.7z.001"])
        #expect(one("notes.001", "notes.002", "a.7z", "a.7z") == ["notes.001", "notes.002", "a.7z", "a.7z"])
        #expect(one().isEmpty)
    }

    @Test func onlyPartOneOpensASplitArchive() {
        let names = ["a.7z.001", "a.ZIP.001", "a.7z.0001", "a.7z.002", "notes.001", "a.7z"]
        #expect(names.map { SplitArchive.isFirstPart(URL(filePath: "/tmp/" + $0)) } == [true, true, true, false, false, false])
    }

    @Test func rejectsSymlinkParts() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let target = folder.url.appending(path: "private.txt")
        try Data([1]).write(to: target)
        let link = folder.url.appending(path: "a.7z.001")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        await expectEngineFailure(.missingVolume) { _ = try SplitArchive.openPart(link) }
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.list(link) }
    }

    @Test func recoveryPreservesPasswordCancellationAndEngineErrors() {
        for failure in [EngineFailure.passwordRequired, .wrongPassword, .cancelled, .connectionLost] {
            #expect(SplitArchive.recover(EngineError(failure), name: "a.7z.001").failure == failure)
        }
        #expect(SplitArchive.recover(EngineError(.notAnArchive), name: "a.7z.001").failure == .missingVolume)
        #expect(SplitArchive.recover(EngineError(.notAnArchive), name: "a.7z").failure == .notAnArchive)
    }

    /// Only the end of an archive is shorter than its other parts, so then nothing is missing.
    @Test func aShorterLastPartIsTheLastOne() {
        #expect(SplitArchive.hasEveryPart([3000, 3000, 12]) && SplitArchive.hasEveryPart([3000, 2998]))
        // One part, parts of one size, and "into 3 parts", whose sizes differ by a byte.
        for sizes in [[], [3000], [3000, 3000], [3334, 3333, 3333], [3000, 3001]] as [[Int64]] { #expect(!SplitArchive.hasEveryPart(sizes)) }
        for failure in [EngineError(.notAnArchive), EngineError(.failed, "Data Error"), EngineError(.failed, "Unexpected end of archive")] {
            #expect(SplitArchive.recover(failure, name: "a.7z.001", hasEveryPart: true) == failure)
        }
        #expect(SplitArchive.recover(EngineError(.missingVolume), name: "a.7z.001", hasEveryPart: true).failure == .missingVolume)
    }

    /// When the sizes don't tell, 7-Zip's words do: a wrong checksum means that the end was reached.
    @Test func damageIsToldFromAnEarlyEnd() {
        func recovered(_ message: String, _ name: String) -> EngineFailure { SplitArchive.recover(EngineError(.failed, message), name: name).failure }
        for name in ["a.7z.001", "a.zip.002", "a.tar.gz.001", "a.tar.xz.001"] {
            #expect(recovered("ERROR: Unexpected end of data", name) == .missingVolume)
            #expect(recovered("ERROR: CRC Failed : a.txt", name) == .failed)
        }
        // GZIP can call its missing end a data error.
        #expect(recovered("ERROR: Data Error : a.tar", "a.tar.gz.001") == .missingVolume && recovered("ERROR: Data Error : a.tar", "a.tgz.001") == .missingVolume)
        #expect(recovered("ERROR: Data Error : a.tar", "a.tar.xz.001") == .failed && recovered("ERROR: Data Error : a.txt", "a.7z.001") == .failed)
    }
}

@Suite("Split archive engine", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor
struct SplitArchiveEngineTests {
    @Test(arguments: [PackFormat.zip, .sevenZip], [false, true])
    func sizeSplitNamesFollowTheFinishedSize(format: PackFormat, encrypted: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let input = folder.url.appending(path: "input")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
        let bytes = Data(repeating: 37, count: 4096)
        try bytes.write(to: input.appending(path: "payload"))
        let tool = try #require(SevenZip.bundled())
        var request = CreateRequest(operationID: UUID().uuidString, archiveName: "sample",
                                    format: format, level: .store, password: encrypted ? "sample" : nil,
                                    verify: true)
        // Measure a real volume before checking the exact boundary. An ordinary ZIP and a
        // volume can have different headers even with identical input.
        let ordinary = "sample." + format.fileExtension
        var limit: Int64 = 1 << 20
        for index in 0..<3 {
            let output = folder.url.appending(path: "out-\(index)")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            request.volumeSize = limit
            let report = try await tool.create(request, from: input, into: output, work: folder.url) { _ in }
            #expect(report.verified)
            if index == 2 {
                #expect(report.files == [ordinary + ".001", ordinary + ".002"])
            } else {
                #expect(report.files == [ordinary])
                let back = folder.url.appending(path: "back-\(index)")
                try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
                _ = try await tool.extract(output.appending(path: ordinary), into: back, password: request.password) { _ in }
                #expect(try Data(contentsOf: back.appending(path: "payload")) == bytes)
            }
            limit = report.size - Int64(index)
        }
    }

    @Test(arguments: [PackFormat.zip, .sevenZip], [false, true])
    func reopensAndExtractsStowCreatedVolumes(format: PackFormat, encrypted: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let input = folder.url.appending(path: "input")
        let output = folder.url.appending(path: "parts")
        let work = folder.url.appending(path: "work")
        for url in [input, output, work] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        let bytes = Data((0..<16_384).map { UInt8(truncatingIfNeeded: $0 * 37) })
        try bytes.write(to: input.appending(path: "payload.bin"))
        let password = encrypted ? "swordfish" : nil
        let sevenZip = SevenZip.bundled()!
        let report = try await sevenZip.create(CreateRequest(operationID: UUID().uuidString, archiveName: "small",
                                                              format: format, level: .store, password: password,
                                                              volumeSize: 1024),
                                                from: input, into: output, work: work) { _ in }
        try #require(report.files.count > 2)
        let first = output.appending(path: report.files[0])
        #expect(first.pathExtension == "001")
        if encrypted && format == .sevenZip {
            await expectEngineFailure(.passwordRequired) { _ = try await ArchiveEngine.shared.list(first) }
        }
        let listing = try await ArchiveEngine.shared.list(first, password: password)
        #expect(listing.type.lowercased() == (format == .zip ? "zip" : "7z"))
        #expect(listing.entries.map(\.path) == ["payload.bin"])
        if encrypted {
            #expect(listing.entries.allSatisfy { $0.isEncrypted })
            await expectEngineFailure(.passwordRequired) { try await ArchiveEngine.shared.verify(first) }
            await expectEngineFailure(.wrongPassword) { try await ArchiveEngine.shared.verify(first, password: "wrong") }
        }
        let extracted = try await ArchiveEngine.shared.extract(first, paths: [], password: password) { _ in }
        defer { ArchiveEngine.shared.discard(extracted) }
        let received = folder.url.appending(path: "received")
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: false)
        try await ArchiveEngine.shared.receive(extracted, into: received)
        #expect(try Data(contentsOf: received.appending(path: "payload.bin")) == bytes)
        // Missing tails must also report recovery, even without a numbering gap.
        let last = output.appending(path: report.files.last!)
        let tail = try Data(contentsOf: last)
        try FileManager.default.removeItem(at: last)
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.verify(first, password: password) }
        try tail.write(to: last)
        // Removing an interior volume must fail before a format/password error can obscure it.
        try FileManager.default.removeItem(at: output.appending(path: report.files[1]))
        await expectEngineFailure(.missingVolume) { _ = try await ArchiveEngine.shared.list(first, password: password) }
    }

    /// Every TAR Pack splits: the TAR in it is what opens, from whichever part.
    @Test(arguments: PackFormat.allCases.filter { $0.supportsSplit && !$0.supportsPassword })
    func opensSplitTars(format: PackFormat) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let input = folder.url.appending(path: "input"), output = folder.url.appending(path: "parts")
        let work = folder.url.appending(path: "work"), received = folder.url.appending(path: "received")
        for url in [input, output, work, received] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        var random = SystemRandomNumberGenerator()
        let files = Dictionary(uniqueKeysWithValues: (1...3).map { ("file \($0).bin", Data((0..<6_000).map { _ in random.next() as UInt8 })) })
        for (name, bytes) in files { try bytes.write(to: input.appending(path: name)) }
        let report = try await SevenZip.bundled()!.create(
            CreateRequest(operationID: UUID().uuidString, archiveName: "Trip", format: format, volumeSize: 3_000, verify: true),
            from: input, into: output, work: work) { _ in }
        try #require(report.files.count > 4 && report.files[0] == "Trip.\(format.fileExtension).001")
        let parts = report.files.map { output.appending(path: $0) }

        for part in [parts[0], parts[2], parts[parts.count - 1]] {
            let listing = try await ArchiveEngine.shared.list(part)
            #expect(listing.entries.filter { !$0.isFolder }.map(\.path).sorted() == files.keys.sorted())
            let archive = Archive(listing: listing, url: part)
            #expect(archive.format == ArchiveFormat.infer(fromName: "Trip." + format.fileExtension))
            #expect(EditableFormat(listing: listing, fileName: part.lastPathComponent) == nil)
        }
        let check = try await ArchiveEngine.shared.verify(parts[1])
        #expect(check.basis == .stream || check.type == "tar")
        let extracted = try await ArchiveEngine.shared.extract(parts[1], paths: []) { _ in }
        defer { ArchiveEngine.shared.discard(extracted) }
        try await ArchiveEngine.shared.receive(extracted, into: received)
        for (name, bytes) in files { #expect(try Data(contentsOf: received.appending(path: name)) == bytes) }

        // Without the last part there's no gap to see, only an archive that ends early.
        try FileManager.default.removeItem(at: parts[parts.count - 1])
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.list(parts[0]) }
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.verify(parts[0]) }
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.extract(parts[0], paths: []) { _ in } }
        try FileManager.default.removeItem(at: parts[2])
        let gap = try #require(await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.list(parts[0]) })
        #expect(gap.message.contains(report.files[2]))
        // The first one alone looks like a whole archive that is cut off.
        for part in parts.dropFirst() { try? FileManager.default.removeItem(at: part) }
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.list(parts[0]) }
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.verify(parts[0]) }
    }

    /// A damaged set showed nothing, where the same archive in one piece still shows what can be read.
    @Test(arguments: PackFormat.allCases.filter { $0.supportsSplit && !$0.supportsPassword && $0 != .tar }, [false, true])
    func aDamagedSplitTarShowsWhatAWholeOneDoes(format: PackFormat, isEven: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let input = folder.url.appending(path: "input"), output = folder.url.appending(path: "out"), work = folder.url.appending(path: "work")
        for url in [input, output, work] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        var random = SystemRandomNumberGenerator()
        for name in ["a.bin", "b.bin", "c.bin"] { try Data((0..<6_000).map { _ in random.next() as UInt8 }).write(to: input.appending(path: name)) }
        let report = try await SevenZip.bundled()!.create(
            CreateRequest(operationID: UUID().uuidString, archiveName: "Trip", format: format, verify: true), from: input, into: output, work: work) { _ in }
        let whole = output.appending(path: try #require(report.files.first))
        let intact = try Data(contentsOf: whole)
        var bytes = intact
        // GZIP's own checksum is what tells its damage from a missing end when the sizes don't. So is BZIP2's, at the
        // start: with one byte changed in the middle, 7-Zip reads past the end in 1 archive of 500.
        let place = format == .tarBz2 ? 10 : isEven && format == .tarGz ? bytes.count - 6 : bytes.count / 2
        bytes[place] ^= 0xff
        try bytes.write(to: whole)
        // Even parts could be followed by another one; a short last one couldn't.
        let size = isEven ? bytes.count / 3 : 5_000
        var starts = Array(stride(from: 0, to: bytes.count, by: size))
        if isEven { starts = Array(starts.prefix(3)) }
        let parts = starts.indices.map { output.appending(path: "Trip.\(format.fileExtension).00\($0 + 1)") }
        func cut(_ bytes: Data) throws {
            for (index, start) in starts.enumerated() {
                try bytes[start..<(index + 1 < starts.count ? starts[index + 1] : bytes.count)].write(to: parts[index])
            }
        }
        try cut(bytes)

        let expected = try await ArchiveEngine.shared.list(whole), listing = try await ArchiveEngine.shared.list(parts[0])
        #expect(!expected.entries.isEmpty && listing.entries.map(\.path) == expected.entries.map(\.path))
        for damaged in [whole, parts[0]] {
            let check = try #require(await expectEngineFailure(.failed) { try await ArchiveEngine.shared.verify(damaged) })
            #expect(Failure(check, .verify, name: damaged.lastPathComponent).kind == .damaged)
            let extraction = try #require(await expectEngineFailure(.failed) { try await ArchiveEngine.shared.extract(damaged, paths: []) { _ in } })
            #expect(Failure(extraction, .extract, name: damaged.lastPathComponent).kind == .damaged)
        }
        // And a good one without its end still says that a part is missing.
        try cut(intact)
        try FileManager.default.removeItem(at: parts[parts.count - 1])
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.list(parts[0]) }
        await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.verify(parts[0]) }
    }
}
