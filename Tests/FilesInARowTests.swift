import Foundation
import Testing
import zlib
@testable import Stow

/// CPIO, LZH, ARJ and AR archives are one file after the other, without a list of them. 7-Zip stops at the first thing
/// that isn't a file and calls the rest "data after the end of archive", which is no error to it. Stow took what came
/// before for the whole archive (#569).
@Suite(.serialized) struct FilesInARowTests {
    enum Kind: String, CaseIterable {
        case cpio, lzh, arj, ar

        /// The files' headers and contents, one each, and what comes before and after them all.
        func parts(_ files: [(name: String, data: Data)]) -> (start: Data, files: [Data], end: Data) {
            switch self {
            case .cpio:
                func entry(_ name: String, _ data: Data, number: Int, mode: Int = 0o100644) -> Data {
                    let fields = [number, mode, 501, 20, 1, 0x6770_0000, data.count, 0, 0, 0, 0, name.utf8.count + 1, 0]
                    func padded(_ data: Data) -> Data { data + Data(count: (4 - data.count % 4) % 4) }
                    return padded(Data(("070701" + fields.map { String(format: "%08x", $0) }.joined() + name + "\0").utf8)) + padded(data)
                }
                return (Data(), files.enumerated().map { entry($1.name, $1.data, number: $0 + 1) }, entry("TRAILER!!!", Data(), number: 0, mode: 0))
            case .lzh:
                return (Data(), files.map { name, data in
                    let body = Data("-lh0-".utf8) + bytes(data.count, 4) + bytes(data.count, 4) + bytes(0x5D9F_6000, 4) + Data([0x20, 0, UInt8(name.utf8.count)])
                        + Data(name.utf8) + bytes(Self.crc16(data), 2)
                    return Data([UInt8(body.count), UInt8(truncatingIfNeeded: body.reduce(0) { $0 + Int($1) })]) + body + data
                }, Data([0]))
            case .arj:
                func header(_ body: Data) -> Data { Data([0x60, 0xEA]) + bytes(body.count, 2) + body + bytes(checksum(body), 4) + Data([0, 0]) }
                let start = Data([30, 11, 1, 2, 0, 0, 2, 0]) + bytes(0x5D9F_6000, 4) + bytes(0x5D9F_6000, 4) + Data(count: 14)
                return (header(start + Data("x.arj\0\0".utf8)), files.map { name, data in
                    header(Data([30, 11, 1, 2, 0, 0, 0, 0]) + bytes(0x5D9F_6000, 4) + bytes(data.count, 4) + bytes(data.count, 4) + bytes(checksum(data), 4)
                        + Data([0, 0, 0x20, 0, 0, 0]) + Data((name + "\0\0").utf8)) + data
                }, Data([0x60, 0xEA, 0, 0]))
            case .ar:
                return (Data("!<arch>\n".utf8), files.map { name, data in
                    func field(_ text: String, _ length: Int) -> String { text.padding(toLength: length, withPad: " ", startingAt: 0) }
                    let header = field(name + "/", 16) + field("1735689600", 12) + field("501", 6) + field("20", 6) + field("100644", 8) + field("\(data.count)", 10)
                    return Data((header + "`\n").utf8) + data + Data(data.count.isMultiple(of: 2) ? "".utf8 : "\n".utf8)
                }, Data())
            }
        }

        private func bytes(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        private func checksum(_ data: Data) -> Int { Int(data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)) }) }
        private static func crc16(_ data: Data) -> Int {
            data.reduce(0) { crc, byte in (0..<8).reduce(crc ^ Int(byte)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0xA001 : value >> 1 } }
        }
    }

    enum Shape: String, CaseIterable {
        /// `paddedABit`: 7-Zip reads 1 or 23 bytes beyond the end mark of an LZH, depending on the first of them.
        case whole, paddedABit, padded, filled, damaged, joined, signed

        func data(_ kind: Kind) -> Data {
            let (start, files, end) = kind.parts(FilesInARowTests.files), whole = start + files.joined() + end
            switch self {
            case .whole: return whole
            case .paddedABit: return whole + Data(count: 10)
            case .padded: return whole + Data(count: 700)
            case .filled: return whole + Data(repeating: 0x1A, count: 100)
            case .damaged: return start + files[0] + files[1] + Data(files[2].map { $0 ^ 0x55 }) + end
            case .joined: return whole + Data(count: kind == .cpio ? 512 - whole.count % 512 : 0) + whole
            case .signed: return whole + Data("-----BEGIN SIGNATURE-----\nabcdefgh\n".utf8)
            }
        }

        var end: ArchiveEnd? {
            switch self {
            case .whole, .paddedABit, .padded, .filled: nil
            case .damaged, .signed: .moreData
            case .joined: .moreFiles
            }
        }
    }

    static let files = ["a.txt", "b.txt", "c.txt"].map { ($0, Data(String(repeating: "\($0) line\n", count: 40).utf8)) }

    @Test(arguments: Kind.allCases, Shape.allCases)
    func nothingIsLostQuietly(kind: Kind, shape: Shape) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.\(kind.rawValue)")
        try shape.data(kind).write(to: url)

        let listing: ArchiveListing
        do {
            listing = try await ArchiveEngine.shared.list(url)
        } catch {
            // 7-Zip itself calls these damaged, and Stow always said so.
            #expect(error.failure == .failed && (kind == .ar || kind == .arj) && shape != .whole && shape != .joined, "\(error)")
            await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
            return
        }
        #expect(listing.end == shape.end)
        #expect(listing.tailSize == nil || listing.end == nil, "It says what follows, not that it doesn't belong there.")
        let archive = Archive(listing: listing, url: url), names = shape == .damaged ? ["a.txt", "b.txt"] : ["a.txt", "b.txt", "c.txt"]
        #expect(archive.files.map(\.path).sorted() == names)
        if let end = shape.end { #expect(archive.checkup.filter { $0.severity == .caution }.map(\.title) == [end.title]) }

        let out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        var options = Extraction.Options()
        options.allFolder = .always
        let result = try await Extraction.run(archive, selection: nil, to: out, options: options) { _ in }
        let root = try #require(result.placed.first)
        #expect(TemporaryFolder.contents(of: root).sorted() == names)
        for (name, data) in Self.files where names.contains(name) { #expect(try Data(contentsOf: root.appending(path: name)) == data) }
        #expect(result.isComplete == (shape.end == nil) && result.report.end == shape.end)
        #expect(result.shortfall?.title == shape.end?.title && result.shortfall?.advice == shape.end?.extracted)

        let report = try await ArchiveCheck.run(url)
        #expect(report.end == shape.end)
        if let end = shape.end {
            #expect(report.coverage != .all)
            #expect(Checkup.integrityFinding(report).title == end.title)
        }
    }

    /// The listing and the extraction look at it separately, and have to say the same.
    @Test(arguments: ["MZ", "#!/bin/sh\n"]) func oneThatUnpacksItselfIsJudgedAlike(start: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for (name, shape) in [("whole.exe", Shape.whole), ("joined.exe", .joined), ("damaged.exe", .damaged)] {
            let url = folder.url.appending(path: name)
            try (Data(start.utf8) + Data((0..<5_000).map { UInt8($0 * 7 % 251) }) + shape.data(.lzh)).write(to: url)
            let listing = try await ArchiveEngine.shared.list(url)
            #expect(listing.type == "Lzh" && listing.startOffset == Int64(5_000 + start.utf8.count) && listing.end == shape.end, "\(name)")
            let out = folder.url.appending(path: "Out-\(name)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let result = try await Extraction.run(Archive(listing: listing, url: url), selection: nil, to: out) { _ in }
            #expect(result.report.end == shape.end && result.isComplete == (shape.end == nil), "\(name)")
            #expect(try await ArchiveCheck.run(url).end == shape.end, "\(name)")
        }
    }

    /// 7-Zip's word for what follows is about the archive it opened, which can be one inside the file.
    @Test func onlyTheFileItselfIsJudged() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.cpio"), data = Shape.signed.data(.cpio)
        try data.write(to: url)
        let input = try SevenZip.Prepared(.file(url))
        let whole = Int64(Shape.whole.data(.cpio).count), tail = Int64(data.count) - whole
        func end(_ type: String, physical: Int64, tail: Int64?) -> ArchiveEnd? {
            SevenZip.end(of: ArchiveListing(type: type, physicalSize: physical, entries: [], tailSize: tail), in: input)
        }
        #expect(end("Cpio", physical: whole, tail: tail) == .moreData)
        #expect(end("Cpio", physical: whole, tail: tail - 1) == nil)
        #expect(end("Cpio", physical: whole, tail: nil) == nil)
        #expect(end("zip", physical: whole, tail: tail) == nil)
    }
}
