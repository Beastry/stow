import Foundation
import Testing
@testable import Stow

/// LZIP files: Stow takes the format apart, 7-Zip unpacks the LZMA in it.
@Suite("LZIP files", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct LzipTests {
    private static let payload = Data(LZ4Fixture.payload.split(separator: 10, omittingEmptySubsequences: false).prefix(600).joined(separator: [10])) + [10]

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: LZ4Fixture.url("").deletingLastPathComponent().appending(path: "LZIP/" + name))
    }

    private func extracted(_ archive: Archive, in folder: TemporaryFolder) async throws -> [String: Data] {
        let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let result = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        #expect(result.isComplete)
        let root = archive.files.count == 1 ? out : result.placed[0]
        return try Dictionary(uniqueKeysWithValues: archive.files.map { ($0.path, try Data(contentsOf: root.appending(path: $0.path))) })
    }

    @Test(arguments: ["one.lz", "members.lz"])
    func opensExtractsAndVerifies(name: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "notes.txt.lz")
        try fixture(name).write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(archive.files.map(\.path) == ["notes.txt"] && archive.files[0].size == Int64(Self.payload.count) && !archive.files[0].isSizeUnknown)
        #expect(!archive.checkup.contains { $0.severity != .fine })
        #expect(try await extracted(archive, in: folder) == ["notes.txt": Self.payload])
        #expect(try await #require(SevenZip.bundled()).test(.file(url)) { _ in } == IntegrityReport(type: "lzip", basis: .stream, files: 1, checked: 1))
    }

    @Test func aTarballShowsTheTarInside() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "Trip.tar.lz")
        // Padding, as on a tape. Anything else behind it doesn't matter to a TAR either.
        try (fixture("sample.tar.lz") + Data(count: 700)).write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(try await extracted(archive, in: folder) == ["Docs/payload.txt": Self.payload, "b.md": Data("bravo".utf8)])
    }

    /// The checksum, the size, the data, a missing end and a member that's gone: none passes for the whole.
    @Test func damageIsFound() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "notes.txt.lz"), whole = try fixture("members.lz"), sevenZip = try #require(SevenZip.bundled())
        func failure(_ data: Data) async throws -> String {
            try data.write(to: url)
            let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let error = await #expect(throws: EngineError.self) { try await sevenZip.extract(url, into: out) { _ in } }
            #expect(TemporaryFolder.contents(of: out).isEmpty)
            #expect(try await sevenZip.list(url).entries.map(\.path) == ["notes.txt"])
            return error?.message ?? ""
        }
        func changed(_ offsetFromEnd: Int) -> Data {
            var data = whole
            data[data.count - offsetFromEnd] ^= 0x10
            return data
        }
        #expect(try await failure(changed(20)) == "CRC Failed : notes.txt")
        // The size. Which of the two 7-Zip notices first makes no difference to what Stow says.
        #expect(try await ["Data Error : notes.txt", "CRC Failed : notes.txt"].contains(failure(changed(16))))
        #expect(try await failure(changed(200)).hasSuffix(" : notes.txt"))
        #expect(try await failure(whole.dropLast(300)) == "Unexpected end of data : notes.txt")
        #expect(try await failure(whole + Data("LZIP".utf8)).contains("data after the end"))
    }

    /// `tarlz --no-solid` writes a member for every file in a TAR. Starting 7-Zip for each of these took
    /// 17 seconds, every time the archive was read.
    @Test func thousandsOfMembersGoTogether() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "notes.txt.lz"), three = try fixture("members.lz"), sevenZip = try #require(SevenZip.bundled())
        let empty = Data("LZIP".utf8) + [1, 12, 0, 0x83, 0xFF, 0xFB, 0xFF, 0xFF, 0xC0, 0, 0, 0] + Data(count: 12) + [36] + Data(count: 7)
        let members = Data((0 ..< 1_000).map { _ in empty + three }.joined()) + empty
        func read(_ data: Data) async throws -> (contents: Data?, error: String?) {
            try data.write(to: url)
            let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            do { try await sevenZip.extract(url, into: out) { _ in } } catch { return (nil, error.message) }
            return (try Data(contentsOf: out.appending(path: "notes.txt")), nil)
        }
        let start = ContinuousClock.now
        let whole = try await read(members)
        #expect(whole.contents == Data((0 ..< 1_000).map { _ in Self.payload }.joined()) && whole.error == nil)
        #expect(ContinuousClock.now - start < .seconds(8))
        // One in the middle: its checksum, and its data.
        let middle = (empty.count + three.count) * 500
        for offset in [middle - 20, middle - 200] {
            var data = members
            data[offset] ^= 0x10
            #expect(try await read(data).error?.hasSuffix(" : notes.txt") == true)
        }
        // The last one breaks off.
        #expect(try await read(members + three.dropLast(300)).error == "Unexpected end of data : notes.txt")
        // Nothing but empty ones.
        #expect(try await read(empty + empty + empty).contents == Data())
    }

    @Test func otherFilesAreNotLzip() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.lz")
        // Version 2, a dictionary of 2 KB and of 1 GB, and a file that ends too soon.
        for bytes in [[2, 16], [1, 11], [1, 30], [1]] as [[UInt8]] {
            try (Data("LZIP".utf8) + bytes).write(to: url)
            #expect(!Lzip.isStream(atPath: url.path))
        }
        try (Data("LZIP".utf8) + [1, 29]).write(to: url)
        #expect(Lzip.isStream(atPath: url.path) && !Lzip.isStream(atPath: url.path + "x"))
    }
}
