import Foundation
import Testing
@testable import Stow

/// TAR archives the way the macOS `tar` (libarchive) writes them, through the bundled engine
/// end to end (#329). macOS attaches a binary `com.apple.provenance` attribute to files, which
/// `tar` stores as a pax `SCHILY.xattr` record holding zero bytes, and it stores sparse files in
/// the GNU 1.0 pax layout. Stock 7-Zip dropped every pax record of such a header (names over
/// 100 bytes were cut short) and extracted sparse files in their stored form under a
/// `GNUSparseFile.N` folder. `scripts/patches/7zip/tar-pax-headers.patch` fixes both.
@Suite("TAR pax compatibility", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct TarPaxCompatibilityTests {
    static let provenance = ("SCHILY.xattr.com.apple.provenance", Data([0x01, 0x02, 0x00, 0x4E, 0x15, 0xEB, 0xD6, 0x30]))
    static let longName = "A very long descriptive file name that someone exported from a meeting tool with the full title and date 2026-12-07.txt"

    @Test func aLongNameSurvivesABinaryAttributeInTheSameHeader() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let tar = folder.url.appending(path: "Notes.tar")
        try TarFixture([
            .file(Self.longName, Data("minutes\n".utf8), pax: [("path", Data(Self.longName.utf8)), Self.provenance]),
        ]).data().write(to: tar)

        let listing = try await ArchiveEngine.shared.list(tar)
        #expect(listing.entries.map(\.path) == [Self.longName])
        let placed = try await extractAll(tar, in: folder)
        let file = try #require(placed.first { $0.lastPathComponent == Self.longName })
        #expect(try Data(contentsOf: file) == Data("minutes\n".utf8))
    }

    @Test func aMacOSSparseFileExtractsAsTheRealFile() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let tar = folder.url.appending(path: "Disk.tar")
        let sparse = Self.sparseImage()
        try TarFixture([sparse.entry, .file("after.txt", Data("after\n".utf8))]).data().write(to: tar)

        let listing = try await ArchiveEngine.shared.list(tar)
        let entry = try #require(listing.entries.first { !$0.isFolder && $0.path.hasSuffix("disk.img") })
        #expect(entry.path == "Images/disk.img")
        #expect(entry.size == Int64(sparse.expected.count), "The listing shows the real size, not the stored one")
        #expect(!listing.entries.contains { $0.path.contains("GNUSparseFile") })

        let placed = try await extractAll(tar, in: folder)
        #expect(!placed.contains { $0.path.contains("GNUSparseFile") })
        let image = try #require(placed.first { $0.lastPathComponent == "disk.img" })
        #expect(try Data(contentsOf: image) == sparse.expected)
        let after = try #require(placed.first { $0.lastPathComponent == "after.txt" })
        #expect(try Data(contentsOf: after) == Data("after\n".utf8), "The next member starts where the sparse one ends")
    }

    /// Compressed tarballs are read from standard input; stock 7-Zip crashed there on any sparse member.
    @Test(arguments: [false, true])
    func sparseFilesExtractFromACompressedTarball(oldGNULayout: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let tarball = folder.url.appending(path: "Disk.tar.gz")
        let sparse = oldGNULayout ? Self.oldGNUSparseImage() : Self.sparseImage()
        let tar = TarFixture([sparse.entry, .file("after.txt", Data("after\n".utf8))]).data()
        try Gzip.stored(tar).write(to: tarball)

        let listing = try await ArchiveEngine.shared.list(tarball)
        let entry = try #require(listing.entries.first { $0.path.hasSuffix("disk.img") })
        #expect(entry.size == Int64(sparse.expected.count))

        let placed = try await extractAll(tarball, in: folder)
        let image = try #require(placed.first { $0.lastPathComponent == "disk.img" })
        #expect(try Data(contentsOf: image) == sparse.expected)
        let after = try #require(placed.first { $0.lastPathComponent == "after.txt" })
        #expect(try Data(contentsOf: after) == Data("after\n".utf8))
    }

    @Test func anUnusableSparseMapFailsInsteadOfExtractingTheStoredForm() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let tar = folder.url.appending(path: "Broken.tar")
        // The map promises two blocks but the stored data holds only one.
        try TarFixture([
            .sparse10(stored: "GNUSparseFile.1/broken.bin", real: "broken.bin", size: 4_096,
                      map: "2\n0\n5\n", data: Data("alpha".utf8), pax: []),
            .file("after.txt", Data("after\n".utf8)),
        ]).data().write(to: tar)
        let destination = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(tar), url: tar)

        await expectEngineFailure(.failed) {
            try await Extraction.run(archive, selection: nil, to: destination) { _ in }
        }
        #expect(TemporaryFolder.contents(of: destination).isEmpty, "Nothing is published from a failed extraction")
    }

    // MARK: - Fixtures

    /// Three data blocks in a 3 MiB file that ends in a hole, as `tar` stores a sparse disk image.
    static func sparseImage() -> (entry: TarFixture.Entry, expected: Data) {
        let size = 3 * 1_024 * 1_024 + 4_096
        let blocks = [(0, Data("alpha".utf8)), (1_024 * 1_024, Data(repeating: 0x42, count: 1_500)), (2 * 1_024 * 1_024, Data("omega".utf8))]
        var map = "\(blocks.count + 1)\n"
        for (offset, data) in blocks { map += "\(offset)\n\(data.count)\n" }
        map += "\(size)\n0\n" // libarchive ends a file that ends in a hole with an empty block
        let entry = TarFixture.Entry.sparse10(stored: "Images/GNUSparseFile.0/disk.img", real: "Images/disk.img", size: size,
                                              map: map, data: blocks.reduce(Data()) { $0 + $1.1 }, pax: [Self.provenance])
        return (entry, expected(size: size, blocks: blocks))
    }

    /// The same kind of file in the old GNU layout (type `S`), which stock 7-Zip read only from a file.
    static func oldGNUSparseImage() -> (entry: TarFixture.Entry, expected: Data) {
        let size = 2 * 1_024 * 1_024
        let blocks = [(0, Data(repeating: 0x41, count: 512)), (1_024 * 1_024, Data(repeating: 0x42, count: 1_024)), (size - 512, Data(repeating: 0x43, count: 512))]
        return (.oldGNUSparse(name: "disk.img", size: size, blocks: blocks), expected(size: size, blocks: blocks))
    }

    static func expected(size: Int, blocks: [(Int, Data)]) -> Data {
        var bytes = Data(count: size)
        for (offset, data) in blocks { bytes.replaceSubrange(offset ..< offset + data.count, with: data) }
        return bytes
    }

    /// Extracts everything into a new folder and returns every file placed, links not followed.
    func extractAll(_ archive: URL, in folder: TemporaryFolder) async throws -> [URL] {
        let destination = folder.url.appending(path: "Out-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let listed = Archive(listing: try await ArchiveEngine.shared.list(archive), url: archive)
        _ = try await Extraction.run(listed, selection: nil, to: destination) { _ in }
        return TemporaryFolder.contents(of: destination).map { destination.appending(path: $0) }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }
}

/// A tar written byte by byte: ustar headers, pax records and the GNU sparse layouts.
struct TarFixture {
    enum Entry {
        case file(String, Data, pax: [(String, Data)] = [])
        /// GNU sparse 1.0: pax names the real file and size; the map leads the stored data.
        case sparse10(stored: String, real: String, size: Int, map: String, data: Data, pax: [(String, Data)])
        /// Old GNU sparse: type `S`, the map in the header, the real size at offset 483.
        case oldGNUSparse(name: String, size: Int, blocks: [(Int, Data)])
    }

    var entries: [Entry]

    init(_ entries: [Entry]) { self.entries = entries }

    func data() -> Data {
        var tar = Data()
        for entry in entries {
            switch entry {
            case let .file(name, data, pax):
                if !pax.isEmpty { tar += Self.paxHeader(for: name, pax) }
                tar += Self.header(name: name, size: data.count) + Self.padded(data)
            case let .sparse10(storedPath, real, size, map, data, pax):
                let records = [("GNU.sparse.major", Data("1".utf8)), ("GNU.sparse.minor", Data("0".utf8)),
                               ("GNU.sparse.name", Data(real.utf8)), ("GNU.sparse.realsize", Data(String(size).utf8))] + pax
                let stored = Self.padded(Data(map.utf8)) + data
                tar += Self.paxHeader(for: real, records)
                tar += Self.header(name: storedPath, size: stored.count) + Self.padded(stored)
            case let .oldGNUSparse(name, size, blocks):
                let data = blocks.reduce(Data()) { $0 + $1.1 }
                var header = Self.header(name: name, size: data.count, type: UInt8(ascii: "S"), gnu: true)
                var position = 386
                for (offset, block) in blocks.prefix(4) {
                    header.replaceSubrange(position ..< position + 12, with: Self.octal(offset, width: 12))
                    header.replaceSubrange(position + 12 ..< position + 24, with: Self.octal(block.count, width: 12))
                    position += 24
                }
                header.replaceSubrange(483 ..< 495, with: Self.octal(size, width: 12))
                tar += Self.checksummed(header) + Self.padded(data)
            }
        }
        return tar + Data(count: 1_024)
    }

    static func paxHeader(for name: String, _ records: [(String, Data)]) -> Data {
        let body = records.reduce(Data()) { $0 + record($1.0, $1.1) }
        return header(name: "PaxHeader/" + String(name.suffix(80)), size: body.count, type: UInt8(ascii: "x")) + padded(body)
    }

    /// "<length> <key>=<value>\n", the length counting itself.
    static func record(_ key: String, _ value: Data) -> Data {
        let body = Data(" \(key)=".utf8) + value + Data("\n".utf8)
        var length = body.count + 1
        while String(length).utf8.count + body.count != length { length = String(length).utf8.count + body.count }
        return Data(String(length).utf8) + body
    }

    /// A ustar header; a long name keeps its first 100 bytes, as libarchive leaves it for pax.
    static func header(name: String, size: Int, type: UInt8 = UInt8(ascii: "0"), gnu: Bool = false) -> Data {
        var header = Data(count: 512)
        let nameBytes = Data(name.utf8).prefix(100)
        header.replaceSubrange(0 ..< nameBytes.count, with: nameBytes)
        header.replaceSubrange(100 ..< 108, with: octal(0o644, width: 8))
        header.replaceSubrange(108 ..< 116, with: octal(501, width: 8))
        header.replaceSubrange(116 ..< 124, with: octal(20, width: 8))
        header.replaceSubrange(124 ..< 136, with: octal(size, width: 12))
        header.replaceSubrange(136 ..< 148, with: octal(1_796_700_000, width: 12))
        header[156] = type
        header.replaceSubrange(257 ..< 265, with: Data((gnu ? "ustar  \0" : "ustar\u{0}00").utf8))
        return gnu ? header : checksummed(header)
    }

    static func checksummed(_ header: Data) -> Data {
        var header = header
        header.replaceSubrange(148 ..< 156, with: Data("        ".utf8))
        let sum = header.reduce(0) { $0 + Int($1) }
        header.replaceSubrange(148 ..< 156, with: Data(String(format: "%06o", sum).utf8) + Data([0, 0x20]))
        return header
    }

    static func octal(_ value: Int, width: Int) -> Data {
        Data(String(format: "%0\(width - 1)o", value).utf8) + Data([0])
    }

    static func padded(_ data: Data) -> Data {
        data + Data(count: (512 - data.count % 512) % 512)
    }
}

/// A gzip member of stored (uncompressed) deflate blocks: enough for 7-Zip to read it as a
/// compressed tarball without a compression library.
enum Gzip {
    static func stored(_ data: Data) -> Data {
        var out = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0x03])
        var offset = 0
        repeat {
            let count = min(65_535, data.count - offset)
            let final: UInt8 = offset + count == data.count ? 1 : 0
            out.append(final)
            out.append(contentsOf: [UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8((~count >> 8) & 0xFF)])
            out.append(data[data.startIndex + offset ..< data.startIndex + offset + count])
            offset += count
        } while offset < data.count
        out.append(contentsOf: littleEndian(crc32(data)) + littleEndian(UInt32(truncatingIfNeeded: data.count)))
        return out
    }

    private static func littleEndian(_ value: UInt32) -> [UInt8] {
        (0 ..< 4).map { UInt8((value >> (8 * $0)) & 0xFF) }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        let table: [UInt32] = (0 ..< 256).map { index in
            (0 ..< 8).reduce(UInt32(index)) { crc, _ in crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
        }
        return ~data.reduce(~UInt32(0)) { crc, byte in table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    }
}
