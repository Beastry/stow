import Compression
import Foundation
import Synchronization
import Testing
@testable import Stow

private final class LZ4FixtureLocator {}

/// Files the reference tools made (Tests/Fixtures/LZ4/README.md), and frames put together by hand for
/// what those tools refuse to write.
nonisolated enum LZ4Fixture {
    /// What every fixture holds.
    static let payload = Data((0 ..< 9_000).map { "\($0 % 97) stow lz4 fixture \($0 * $0 % 10_007)\n" }.joined().utf8)

    static func url(_ name: String) throws -> URL {
        try #require(Bundle(for: LZ4FixtureLocator.self).url(forResource: "Fixtures", withExtension: nil))
            .appending(path: "LZ4/" + name)
    }

    static func hash(_ data: Data) -> UInt32 { data.withUnsafeBytes { XXH32.hash($0) } }

    static func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

    /// A block as macOS's own encoder packs it. Given less room to spare, it returns nothing.
    static func pack(_ data: Data) -> Data {
        var output = [UInt8](repeating: 0, count: data.count + data.count / 255 + 4_096)
        let count = data.withUnsafeBytes {
            compression_encode_buffer(&output, output.count, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), data.count,
                                      nil, COMPRESSION_LZ4_RAW)
        }
        precondition(count > 0)
        return Data(output.prefix(count))
    }

    static func compressed(_ block: Data) -> Data { word(UInt32(block.count)) + block }
    static func stored(_ block: Data) -> Data { word(UInt32(block.count) | 0x8000_0000) + block }

    static let version: UInt8 = 0x40, independent: UInt8 = 0x20, blockChecksums: UInt8 = 0x10
    static let contentSize: UInt8 = 0x08, contentChecksum: UInt8 = 0x04, dictionary: UInt8 = 0x01

    /// The magic number and a header with a valid checksum, whatever is in it.
    static func header(_ flags: UInt8 = version | independent, sizes: UInt8 = 0x40, extra: Data = Data()) -> Data {
        let descriptor = Data([flags, sizes]) + extra
        return word(0x184D_2204) + descriptor + Data([UInt8(truncatingIfNeeded: hash(descriptor) >> 8)])
    }

    static func frame(_ blocks: Data, _ flags: UInt8 = version | independent, extra: Data = Data()) -> Data {
        header(flags, extra: extra) + blocks + word(0)
    }

    static func size(_ value: UInt64) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
}

/// Reads through a file, as the engine does.
private func read(_ data: Data) throws -> (output: Data, summary: LZ4.Summary) {
    let url = FileManager.default.temporaryDirectory.appending(path: "lz4-\(UUID().uuidString)")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    var output = Data()
    let summary = try LZ4.readNow(url.path) { output.append(contentsOf: $0) }
    #expect(summary.size == Int64(output.count))
    return (output, summary)
}

private func failure(_ data: Data) throws -> LZ4.Failure? {
    do {
        _ = try read(data)
        return nil
    } catch let error as LZ4.Failure { return error }
}

@Suite("LZ4 reader")
struct LZ4Tests {
    typealias Make = LZ4Fixture

    @Test func hashesLikeXXHash() {
        // From xxHash's own test vectors and documentation.
        #expect(Make.hash(Data()) == 0x02CC_5D05)
        #expect(Make.hash(Data("abc".utf8)) == 0x32D1_53FF)
        // In any pieces, the same as in one.
        let data = LZ4Fixture.payload.prefix(1_000)
        for step in [1, 3, 15, 16, 17, 400] {
            var hash = XXH32()
            for start in stride(from: 0, to: data.count, by: step) {
                data[start ..< min(start + step, data.count)].withUnsafeBytes { hash.update($0) }
            }
            #expect(hash.digest() == Make.hash(Data(data)), "\(step)")
        }
    }

    /// Independent and linked blocks, block and content checksums, a content size, the legacy frame.
    @Test(arguments: [("independent.lz4", true, nil), ("linked.lz4", true, 223_033), ("unchecked.lz4", false, nil),
                      ("legacy.lz4", false, nil), ("zstd-cli.lz4", true, 223_033)] as [(String, Bool, Int64?)])
    func readsWhatTheReferenceToolsWrite(name: String, isChecked: Bool, size: Int64?) throws {
        let url = try LZ4Fixture.url(name)
        let (output, summary) = try read(Data(contentsOf: url))
        #expect(output == LZ4Fixture.payload)
        #expect(summary.isChecked == isChecked && !summary.hasDataAfterEnd)
        #expect(LZ4.isStream(atPath: url.path))
        #expect(try LZ4.declaredSize(atPath: url.path) == size)
    }

    @Test func framesFollowEachOther() throws {
        let one = Make.frame(Make.stored(Data("one ".utf8))), two = try Data(contentsOf: LZ4Fixture.url("legacy.lz4"))
        let skipped = Make.word(0x184D_2A5F) + Make.word(5) + Data("extra".utf8)
        let empty = Make.frame(Data())
        let (output, _) = try read(skipped + one + two + empty + skipped + one)
        #expect(output == Data("one ".utf8) + LZ4Fixture.payload + Data("one ".utf8))
        #expect(try read(empty).output.isEmpty)
    }

    /// Blocks a few bytes long that refer back across many others, past the point where the reader
    /// moves what it remembers.
    @Test func linkedBlocksReachBackAsFarAsTheFormatAllows() throws {
        var random = SplitMix64(seed: 454)
        let start = Data((0 ..< 65_536).map { _ in UInt8.random(in: 0 ... 255, using: &random) })
        var blocks = Make.stored(start), expected = start
        for index in 0 ..< 40 {
            // No literals, a match of 1,000 from 65,535 back; then five literals.
            let match = Data([0x0F, 0xFF, 0xFF] + [UInt8](repeating: 255, count: 3) + [UInt8(1_000 - 19 - 765)])
            let end = Data("end\(index % 10)\n".utf8)
            blocks += Make.compressed(match + Data([UInt8(end.count) << 4]) + end)
            let from = expected.count - 65_535
            expected += expected[from ..< from + 1_000] + end
            if index % 4 == 0 {
                blocks += Make.stored(start.prefix(60_000))
                expected += start.prefix(60_000)
            }
        }
        #expect(try read(Make.frame(blocks, Make.version)).output == expected)
        // The same blocks can't refer back when the header says they stand alone.
        #expect(try failure(Make.frame(blocks, Make.version | Make.independent)) == .damaged(.data))
    }

    /// Fewer than the four bytes a match has to have.
    @Test(arguments: 1 ... 5) func linkedBlocksReachIntoAVeryShortPast(count: Int) throws {
        let first = Data("abcde".utf8.prefix(count))
        let block = Data([0x00, UInt8(count), 0x00, 0x50]) + Data("fghij".utf8)
        let (output, _) = try read(Make.frame(Make.stored(first) + Make.compressed(block), Make.version))
        let match = Data((0 ..< 4).map { first[$0 % count] })
        #expect(output == first + match + Data("fghij".utf8))
        let further = Data([0x00, UInt8(count + 1), 0x00, 0x50]) + Data("fghij".utf8)
        #expect(try failure(Make.frame(Make.stored(first) + Make.compressed(further), Make.version)) == .damaged(.data))
    }

    @Test func legacyBlocksAreFullExceptTheLast() throws {
        let full = Data(count: 8 << 20), rest = Data("the rest of it".utf8)
        let magic = Make.word(0x184C_2102)
        let blocks = Make.compressed(Make.pack(full)) + Make.compressed(Make.pack(rest))
        #expect(try read(magic + blocks).output == full + rest)
        #expect(try read(magic + blocks + Make.word(0)).output == full + rest) // Linux ends it like this
        let short = Make.compressed(Make.pack(rest))
        #expect(try failure(magic + short + short) == .damaged(.data))
        #expect(try read(magic + short + Data("signature".utf8)).summary.hasDataAfterEnd)
    }

    // MARK: Damage

    /// Wherever the file stops, reading it fails. Only the legacy frame can't tell, when it is cut
    /// between blocks: it has no end mark.
    @Test(arguments: ["seed-linked.lz4", "seed-tarball.tar.lz4"])
    func aCutOffFileNeverReadsAsWhole(name: String) throws {
        let fixtures = try LZ4Fixture.url("").deletingLastPathComponent()
        let whole = try Data(contentsOf: fixtures.appending(path: "Fuzz/" + name))
        #expect(try failure(whole) == nil)
        for count in 0 ..< whole.count {
            #expect(try failure(whole.prefix(count)) != nil, "\(count) of \(whole.count) bytes")
        }
    }

    /// With checksums over everything, no changed byte gets through.
    @Test func aChangedByteNeverReadsAsWhole() throws {
        let fixtures = try LZ4Fixture.url("").deletingLastPathComponent()
        let whole = try Data(contentsOf: fixtures.appending(path: "Fuzz/seed-linked.lz4"))
        #expect(whole[4] & Make.independent == 0) // two blocks, the second made from the first
        for index in whole.indices {
            var changed = whole
            changed[index] ^= 0x10
            #expect(try failure(changed) != nil, "byte \(index)")
        }
    }

    @Test func malformedBlocksAreDamage() throws {
        let literals = Data("abcdefgh".utf8), end = Data([0x50]) + Data("vwxyz".utf8)
        func block(_ bytes: Data) -> Data { Make.frame(Make.compressed(bytes)) }
        #expect(try read(block(Data([0x84]) + literals + Data([8, 0]) + end)).output == Data("abcdefghabcdefghvwxyz".utf8))
        let bad: [(String, Data)] = [
            // The system decoder alone returns 16 bytes for this one, as if it were whole.
            ("ends after a match", Data([0x84]) + literals + Data([8, 0])),
            ("offset 0", Data([0x84]) + literals + Data([0, 0]) + end),
            ("before the start", Data([0x84]) + literals + Data([9, 0]) + end),
            ("half an offset", Data([0x84]) + literals + Data([8])),
            ("missing literals", Data([0x90]) + literals),
            ("endless length", Data([0xF0]) + Data(repeating: 255, count: 400)),
            ("more than a block holds", Data([0x1F, 0x61, 1, 0]) + Data(repeating: 255, count: 300) + Data([0]) + end),
        ]
        for (label, bytes) in bad { #expect(try failure(block(bytes)) == .damaged(.data), "\(label)") }
        // 64 KB is this frame's largest block, packed or not.
        #expect(try failure(Make.frame(Make.stored(Data(count: 65_537)))) == .damaged(.data))
        #expect(try failure(Make.header() + Make.word(0x7FFF_FFFF) + literals) == .damaged(.data))
        #expect(try failure(Make.header() + Make.word(5_000) + literals) == .damaged(.cutOff))
    }

    @Test func checksumsAndSizesMustAgree() throws {
        let text = Data("some text".utf8), stored = Make.stored(text)
        let right = Make.word(Make.hash(text)), wrong = Make.word(Make.hash(text) ^ 1)
        let content = Make.version | Make.independent | Make.contentChecksum
        #expect(try read(Make.frame(stored, content) + right).summary.isChecked)
        #expect(try failure(Make.frame(stored, content) + wrong) == .damaged(.checksum))
        #expect(try failure(Make.frame(stored, content)) == .damaged(.cutOff))
        let blocks = Make.version | Make.independent | Make.blockChecksums
        #expect(try read(Make.frame(stored + right, blocks)).summary.isChecked)
        #expect(try failure(Make.frame(stored + wrong, blocks)) == .damaged(.checksum))

        let sized = Make.version | Make.independent | Make.contentSize
        #expect(try read(Make.frame(stored, sized, extra: Make.size(9))).output == text)
        for size in [0, 8, 10] as [UInt64] {
            #expect(try failure(Make.frame(stored, sized, extra: Make.size(size))) == .damaged(.data), "\(size)")
        }
        // More than LZ4 could ever unpack from a file this small.
        for size in [1 << 40, .max] as [UInt64] {
            #expect(try failure(Make.frame(stored, sized, extra: Make.size(size))) == .damaged(.header), "\(size)")
        }
        var header = Make.frame(stored)
        header[6] ^= 1
        #expect(try failure(header) == .damaged(.header))
    }

    /// A sound header that asks for something Stow can't do isn't damage.
    @Test func otherVersionsAndDictionariesAreUnsupported() throws {
        let stored = Make.stored(Data("text".utf8))
        let both = Make.version | Make.dictionary | Make.contentSize
        for frame in [Make.frame(stored, 0x80 | Make.independent), Make.frame(stored, Make.version | 0x02),
                      Make.frame(stored, Make.version | Make.dictionary, extra: Make.word(7)),
                      Make.frame(stored, both, extra: Make.size(4) + Make.word(7)),
                      Make.header(sizes: 0x30) + stored, Make.header(sizes: 0x41) + stored, Make.header(sizes: 0xC0) + stored] {
            #expect(try failure(frame) == .unsupported)
        }
        let error = Failure(LZ4.Failure.unsupported.engineError(for: "a.txt"), .open, name: "a.txt.lz4")
        #expect(error.kind == .unsupportedMethod)
    }

    @Test func onlyTheStartDecidesWhatIsLZ4() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        func isStream(_ data: Data) throws -> Bool {
            let url = folder.url.appending(path: UUID().uuidString)
            try data.write(to: url)
            return LZ4.isStream(atPath: url.path)
        }
        let skipped = Make.word(0x184D_2A50) + Make.word(2) + Data("ab".utf8)
        #expect(try isStream(Make.word(0x184D_2204)) && isStream(skipped + skipped + Make.word(0x184C_2102)))
        // Zstandard files can start with the same skippable frames.
        #expect(try !isStream(skipped + Make.word(0xFD2F_B528)) && !isStream(skipped))
        #expect(try !isStream(Data()) && !isStream(Data([4, 0x22, 0x4D])) && !isStream(Data("PK\u{3}\u{4}".utf8)))
        #expect(!LZ4.isStream(atPath: folder.url.appending(path: "missing").path))
    }

    /// Thousands of changed files, read here rather than in the engine, so a crash would end the tests.
    @Test func mutantsAreReadOrRefusedButNeverWrong() throws {
        let fixtures = try LZ4Fixture.url("").deletingLastPathComponent().appending(path: "Fuzz")
        let url = FileManager.default.temporaryDirectory.appending(path: "lz4-mutant-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        var refused = 0
        for name in ["seed-linked.lz4", "seed-legacy.lz4", "seed-tarball.tar.lz4"] {
            let seed = try Data(contentsOf: fixtures.appending(path: name))
            let whole = try read(seed).output
            for index in 0 ..< 1_000 {
                var data = Mutator.mutant(of: seed, name: name, index: index, seed: 0x454).data
                if index % 2 == 0, data.count > 20 {
                    // Past the header's checksum, to what it guards.
                    let flags = data[4], count = 2 + (flags & 8 != 0 ? 8 : 0) + (flags & 1 != 0 ? 4 : 0)
                    data[4 + count] = UInt8(truncatingIfNeeded: Make.hash(data[4 ..< 4 + count]) >> 8)
                }
                try data.write(to: url)
                _ = try? LZ4.declaredSize(atPath: url.path)
                var output = Data()
                do {
                    let summary = try LZ4.readNow(url.path) { output.append(contentsOf: $0) }
                    if summary.isChecked, !summary.hasDataAfterEnd {
                        #expect(output == whole, "\(name) #\(index) passed with other contents")
                    }
                } catch { refused += 1 }
            }
        }
        #expect(refused > 1_500)
    }

    @Test func aFullDiskIsNotDamage() {
        #expect(LZ4.Failure.system(ENOSPC).engineError(for: "a").failure == .diskFull)
        #expect(LZ4.Failure.system(EDQUOT).engineError(for: "a").failure == .diskFull)
        #expect(LZ4.Failure.system(EIO).engineError(for: "a").failure == .failed)
        for damage in [LZ4.Failure.Damage.header, .data, .checksum, .cutOff] {
            #expect(Failure(LZ4.Failure.damaged(damage).engineError(for: "a.txt"), .extract, name: "a.txt.lz4").kind == .damaged)
        }
    }
}

@Suite("LZ4 files", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct LZ4ArchiveTests {
    private func copy(_ fixture: String, as name: String, in folder: TemporaryFolder) throws -> URL {
        let url = folder.url.appending(path: name)
        try Data(contentsOf: LZ4Fixture.url(fixture)).write(to: url)
        return url
    }

    private func newFolder(_ folder: TemporaryFolder) throws -> URL {
        let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        return out
    }

    /// The name doesn't matter, as with 7-Zip's formats: what's inside does.
    @Test(arguments: [("independent.lz4", "notes.txt.lz4", "notes.txt"), ("legacy.lz4", "notes.txt.LZ4", "notes.txt"),
                      ("linked.lz4", "Photos.zip", "Photos")])
    func opensPreviewsExtractsAndVerifies(fixture: String, name: String, inner: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let cache = PreviewCache() // its files go when it does
        let url = try copy(fixture, as: name, in: folder)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(archive.format == .lz4 && archive.files.map(\.path) == [inner])
        #expect(archive.checkup.contains { $0.title.contains("really LZ4") } == (name == "Photos.zip"))
        #expect(EditableFormat(listingType: LZ4.type, fileName: name) == nil)

        let preview = try await cache.file(for: archive.entry(at: inner)!, in: archive)
        #expect(try Data(contentsOf: preview) == LZ4Fixture.payload)
        for selection in [nil, [archive.entry(at: inner)!]] {
            let out = try newFolder(folder)
            _ = try await Extraction.run(archive, selection: selection, to: out) { _ in }
            let file = try #require(TemporaryFolder.contents(of: out).first { $0.hasSuffix(inner) })
            #expect(try Data(contentsOf: out.appending(path: file)) == LZ4Fixture.payload)
        }
        let report = try await ArchiveCheck.run(url)
        #expect(report.basis == .stream && report.coverage == (fixture == "legacy.lz4" ? .none : .all))
        let content = try await ArchivePreviewLoader.load(url) { try await ArchiveEngine.shared.list($0) }
        guard case .listed(let model) = content else { Issue.record("expected a listing, got \(content)"); return }
        #expect(model.visible(expanded: []).rows.map(\.id) == [inner])
    }

    @Test(arguments: ["sample.tar.lz4", "sample.tlz4"])
    func aTarballOpensAsTheTarInside(name: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try copy("sample.tar.lz4", as: name, in: folder)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(archive.format == .tarLz4 && Set(archive.files.map(\.path)) == ["Docs/payload.txt", "b.md"])
        #expect(archive.files.allSatisfy { $0.packedSize == nil } && archive.packedSize == 66_297)
        #expect(Extraction.folderName(for: archive) == "sample")
        let out = try newFolder(folder)
        _ = try await Extraction.run(archive, selection: [archive.entry(at: "Docs/payload.txt")!], to: out) { _ in }
        #expect(try Data(contentsOf: out.appending(path: "payload.txt")) == LZ4Fixture.payload)
        let report = try await ArchiveCheck.run(url)
        #expect(report.basis == .stream && report.coverage == .all)
    }

    /// 7-Zip puts numbered parts together itself, but reads neither format. Stow's readers get them joined.
    @Test(arguments: ["LZ4/sample.tar.lz4", "LZIP/sample.tar.lz"])
    func numberedPartsOpenFromAnyOfThem(fixture: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let whole = try LZ4Fixture.url("").deletingLastPathComponent().appending(path: fixture), data = try Data(contentsOf: whole)
        let wanted = try await ArchiveEngine.shared.list(whole), size = data.count / 3 + 100
        let parts = try stride(from: 0, to: data.count, by: size).enumerated().map { index, start in
            let url = folder.url.appending(path: "Trip." + whole.lastPathComponent.split(separator: ".").dropFirst().joined(separator: ".") + ".00\(index + 1)")
            try data[start ..< min(start + size, data.count)].write(to: url)
            return url
        }
        try #require(parts.count == 3 && wanted.entries.count { !$0.isFolder } == 2)
        for part in parts {
            let listing = try await ArchiveEngine.shared.list(part)
            #expect(listing.entries.map(\.path) == wanted.entries.map(\.path) && listing.type == wanted.type)
        }
        let archive = Archive(listing: try await ArchiveEngine.shared.list(parts[0]), url: parts[0])
        #expect(archive.packedSize == Int64(data.count) && Extraction.folderName(for: archive) == "Trip")
        let out = try newFolder(folder), other = try newFolder(folder)
        _ = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        _ = try await Extraction.run(Archive(listing: wanted, url: whole), selection: nil, to: other) { _ in }
        #expect(try Data(contentsOf: out.appending(path: "Trip/Docs/payload.txt")) == Data(contentsOf: other.appending(path: "sample/Docs/payload.txt")))
        #expect(try await ArchiveCheck.run(parts[1]).coverage == .all)

        // One in the middle that's damaged isn't one that's missing.
        var middle = try Data(contentsOf: parts[1])
        middle[middle.count / 2] ^= 0xFF
        try middle.write(to: parts[1])
        let damaged = await expectEngineFailure(.failed) { try await ArchiveCheck.run(parts[0]) }
        #expect(Failure(try #require(damaged), .verify, name: parts[0].lastPathComponent).kind == .damaged)
        await #expect(throws: Never.self) { try await ArchiveEngine.shared.list(parts[0]) }
        try data[size ..< size * 2].write(to: parts[1])

        // Without the last one, and with the first alone. All of one size, so only the end tells.
        for part in parts.reversed().dropLast() {
            try FileManager.default.removeItem(at: part)
            await expectEngineFailure(.missingVolume) { try await ArchiveEngine.shared.list(parts[0]) }
            await expectEngineFailure(.missingVolume) { try await ArchiveCheck.run(parts[0]) }
        }
    }

    /// As `aDamagedTarballNeverExtracts` for the formats 7-Zip reads (#423).
    @Test(arguments: ["independent.lz4", "sample.tar.lz4"], TarballTests.Damage.allCases)
    func damageNeverExtractsOrVerifies(fixture: String, damage: TarballTests.Damage) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try copy(fixture, as: fixture, in: folder)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        try damage.apply(to: url)
        let out = try newFolder(folder)
        let error = await expectEngineFailure(.failed) { _ = try await Extraction.run(archive, selection: nil, to: out) { _ in } }
        #expect(Failure(try #require(error), .extract, name: fixture).kind == .damaged)
        #expect(TemporaryFolder.contents(of: out).isEmpty)
        let checked = await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
        #expect(Failure(try #require(checked), .verify, name: fixture).kind == .damaged)
        if fixture == "independent.lz4" { #expect(checked?.damage?.names == ["independent"]) }
    }

    /// The TAR says where it ends, so a signature behind it is harmless. A lone file can't, and what
    /// follows could be the rest of it.
    @Test func dataAfterTheEnd() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for (name, passes) in [("sample.tar.lz4", true), ("independent.lz4", false)] {
            let url = try copy(name, as: name, in: folder)
            try (Data(contentsOf: url) + Data("-----SIGNATURE-----\n".utf8)).write(to: url)
            let out = try newFolder(folder)
            let tool = try #require(SevenZip.bundled())
            if passes {
                _ = try await tool.extract(url, into: out) { _ in }
                #expect(try Data(contentsOf: out.appending(path: "Docs/payload.txt")) == LZ4Fixture.payload)
            } else {
                await expectEngineFailure(.failed) { _ = try await tool.extract(url, into: out) { _ in } }
                #expect(TemporaryFolder.contents(of: out).isEmpty)
            }
        }
    }

    /// A healthy LZ4 file around a TAR that was cut off before.
    @Test func aCutOffTarInsideFails() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let whole = try copy("sample.tar.lz4", as: "sample.tar.lz4", in: folder)
        let tar = try read(Data(contentsOf: whole)).output.prefix(100_000)
        let url = folder.url.appending(path: "cut.tar.lz4")
        let blocks = stride(from: 0, to: tar.count, by: 65_536).map { LZ4Fixture.stored(tar[$0 ..< min($0 + 65_536, tar.count)]) }
        try LZ4Fixture.frame(blocks.reduce(Data(), +)).write(to: url)
        await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
    }

    @Test func namesDecideNothingButTheInnerName() async throws {
        #expect(SevenZip.innerName(of: "logs.tlz4") == "logs.tar" && SevenZip.innerName(of: "logs.tar.lz4") == "logs.tar")
        #expect(SevenZip.innerName(of: ".lz4") == ".lz4")
        // Never the folder itself or the one above.
        #expect(SevenZip.innerName(of: "..lz4") == "..lz4" && SevenZip.innerName(of: "...lz4") == "...lz4")
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "really.lz4")
        try ZipFixture(entries: [.file("a.txt", "zip")]).write(to: zip)
        #expect(try await ArchiveEngine.shared.list(zip).type == "zip")
        let text = folder.url.appending(path: "text.lz4")
        try Data("just some notes".utf8).write(to: text)
        await expectEngineFailure(.notAnArchive) { _ = try await ArchiveEngine.shared.list(text) }
        let dictionary = folder.url.appending(path: "dictionary.lz4")
        try LZ4Fixture.frame(Data(), LZ4Fixture.version | LZ4Fixture.dictionary, extra: LZ4Fixture.word(1)).write(to: dictionary)
        let error = await expectEngineFailure(.failed) { _ = try await ArchiveEngine.shared.list(dictionary) }
        #expect(Failure(try #require(error), .open, name: "dictionary.lz4").kind == .unsupportedMethod)
    }

    @Test func opensInsideAnotherArchive() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let cache = PreviewCache() // its files go when it does
        let outer = folder.url.appending(path: "outer.zip")
        let source = folder.url.appending(path: "in", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try Data(contentsOf: LZ4Fixture.url("sample.tar.lz4")).write(to: source.appending(path: "logs.tar.lz4"))
        let tool = try #require(SevenZip.bundled())
        try #require(try await tool.run(["a", "-tzip", outer.path, source.path + "/."], password: nil).status == 0)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(outer), url: outer)
        let entry = try #require(archive.entry(at: "logs.tar.lz4"))
        #expect(entry.kind == .archive)
        let inner = try await cache.file(for: entry, in: archive)
        let listing = try await ArchiveEngine.shared.list(inner)
        #expect(Set(listing.entries.filter { !$0.isFolder }.map(\.path)) == ["Docs/payload.txt", "b.md"])
    }

    /// 2 GB of zeros in 8 MB of file: long enough to be stopped halfway.
    private func long(_ name: String, in folder: TemporaryFolder) throws -> URL {
        let block = LZ4Fixture.compressed(LZ4Fixture.pack(Data(count: 4 << 20)))
        var data = LZ4Fixture.header(sizes: 0x70)
        for _ in 0 ..< 512 { data += block }
        let url = folder.url.appending(path: name)
        try (data + LZ4Fixture.word(0)).write(to: url)
        return url
    }

    @Test(.timeLimit(.minutes(2)), arguments: ["zeros.bin.lz4", "zeros.tar.lz4"])
    func cancellingStopsAndLeavesNothing(name: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try long(name, in: folder)
        let out = try newFolder(folder)
        let tool = try #require(SevenZip.bundled())
        let started = AsyncStream<Void>.makeStream()
        let work = Task.detached {
            _ = try await tool.extract(url, into: out) { _ in started.continuation.yield() }
        }
        for await _ in started.stream { break }
        work.cancel()
        await expectEngineFailure(.cancelled) { try await work.value }
        if name == "zeros.bin.lz4" { #expect(TemporaryFolder.contents(of: out).isEmpty) }
        let checking = Task { try await ArchiveEngine.shared.verify(url) }
        checking.cancel()
        await expectEngineFailure(.cancelled) { _ = try await checking.value }
    }
}

@Suite("WAR and ITZ files", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct ZIPNamedDifferentlyTests {
    private func copy(_ name: String, in folder: TemporaryFolder) throws -> URL {
        let fixtures = try LZ4Fixture.url("").deletingLastPathComponent()
        let url = folder.url.appending(path: name)
        try FileManager.default.copyItem(at: fixtures.appending(path: "WAR/" + name), to: url)
        return url
    }

    @Test func aWARBrowsesPreviewsAndExtracts() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let cache = PreviewCache() // its files go when it does
        let url = try copy("Plain.war", in: folder)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(archive.format == .zip && !archive.checkup.contains { $0.severity == .caution })
        let page = try await cache.file(for: archive.entry(at: "index.jsp")!, in: archive)
        #expect(try String(contentsOf: page, encoding: .utf8).contains("<p>Stow fixture</p>"))
        // The library in it opens in turn.
        let library = try #require(archive.entry(at: "WEB-INF/lib/dependency.jar"))
        #expect(library.kind == .archive)
        let inner = try await ArchiveEngine.shared.list(cache.file(for: library, in: archive))
        #expect(inner.entries.contains { $0.path == "dep.txt" })
        let out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        _ = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        #expect(TemporaryFolder.contents(of: out).contains { $0.hasSuffix("WEB-INF/web.xml") })
        #expect(try await ArchiveCheck.run(url).coverage == .all)
    }

    @Test func editingAWARKeepsItsNameAndItsLibraries() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let cache = PreviewCache() // its files go when it does
        let url = try copy("Plain.war", in: folder)
        let session = EditSession(base: try await ArchiveEngine.shared.list(url), url: url)
        #expect(session.format == .zip && session.isWAR && !session.hasJARSignature)
        let before = Archive(listing: session.base, url: url)
        let library = try Data(contentsOf: await cache.file(for: before.entry(at: "WEB-INF/lib/dependency.jar")!, in: before))
        let page = folder.url.appending(path: "new.jsp")
        try Data("<p>Edited</p>\n".utf8).write(to: page)
        session.replace("index.jsp", with: page)
        #expect(await session.save(password: nil))
        #expect(session.url?.lastPathComponent == "Plain.war")

        let after = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(Set(after.files.map(\.path)) == Set(before.files.map(\.path)))
        #expect(try Data(contentsOf: await cache.file(for: after.entry(at: "index.jsp")!, in: after)) == Data("<p>Edited</p>\n".utf8))
        #expect(try Data(contentsOf: await cache.file(for: after.entry(at: "WEB-INF/lib/dependency.jar")!, in: after)) == library)
    }

    @Test func savingASignedWARAsksFirst() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try copy("Signed.war", in: folder)
        let before = try Data(contentsOf: url)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        #expect(model.editSession.hasJARSignature)
        let page = folder.url.appending(path: "new.jsp")
        try Data("<p>Edited</p>\n".utf8).write(to: page)
        model.editSession.replace("index.jsp", with: page)
        var titles: [String] = []
        let cancelled = await model.saveEdits { prompt, _ in
            titles.append(prompt.title)
            #expect(prompt.choices[1].role == .primary) // Return cancels
            return .init(choice: 1, suppress: false)
        }
        #expect(!cancelled)
        #expect(titles == ["Save changes to a signed WAR?"])
        #expect(try Data(contentsOf: url) == before)
        #expect(await model.saveEdits { _, _ in .init(choice: 0, suppress: false) })
        #expect(try Data(contentsOf: url) != before)
    }

    /// Whatever container is behind the name; anything else isn't an archive.
    @Test func anITZIsReadByItsContents() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let cache = PreviewCache() // its files go when it does
        let module = folder.url.appending(path: "song.it")
        try (Data("IMPM".utf8) + Data(count: 300)).write(to: module)
        let zipped = folder.url.appending(path: "zipped.itz"), gzipped = folder.url.appending(path: "gzipped.itz")
        for (tool, arguments) in [("/usr/bin/zip", ["-q", "-j", zipped.path, module.path]), ("/usr/bin/gzip", ["-k", module.path])] {
            let process = try Process.run(URL(filePath: tool), arguments: arguments)
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try FileManager.default.moveItem(at: folder.url.appending(path: "song.it.gz"), to: gzipped)
        for url in [zipped, gzipped] {
            let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
            #expect(archive.files.map(\.path) == ["song.it"])
            #expect(try Data(contentsOf: await cache.file(for: archive.files[0], in: archive)) == Data(contentsOf: module))
        }
        let fuzz = try LZ4Fixture.url("").deletingLastPathComponent().appending(path: "Fuzz")
        for (name, type) in [("seed-rar4.rar", "Rar"), ("seed-rar5-stored.rar", "Rar5")] {
            let url = folder.url.appending(path: name + ".itz")
            try FileManager.default.copyItem(at: fuzz.appending(path: name), to: url)
            let listing = try await ArchiveEngine.shared.list(url)
            #expect(listing.type == type && Archive(listing: listing, url: url).format == .rar)
            #expect(EditableFormat(listingType: listing.type, fileName: url.lastPathComponent) == nil)
        }
        let bare = folder.url.appending(path: "bare.itz")
        try Data(contentsOf: module).write(to: bare)
        await expectEngineFailure(.notAnArchive) { _ = try await ArchiveEngine.shared.list(bare) }
    }

    /// Stow never takes these over by itself; LZ4 follows Zstandard.
    @Test func onlyLZ4IsSuggested() {
        #expect(ArchiveTypes.type(forFileName: "logs.tar.lz4")?.suggested == true)
        #expect(ArchiveTypes.type(forFileName: "app.war")?.suggested == false)
        #expect(ArchiveTypes.type(forFileName: "song.itz")?.suggested == false)
    }
}
