import Foundation
import Testing
@testable import Stow

/// Archives that hold less than they did, or more than Stow can read. In a compressed TAR nothing said so: Stow showed
/// the files up to there, extracting them counted as complete, and Verify Archive found nothing wrong (#569).
@Suite(.serialized) struct ArchiveEndTests {
    /// "a.txt" and "b.txt" are always whole and come first.
    enum Shape: String, CaseIterable {
        case whole, damaged, damagedLast, unmarked, cutInHeader, emptyHeader, joined

        var tar: Data {
            func file(_ name: String) -> Data { TarFixture.header(name: name, size: 5) + TarFixture.padded(Data("text\n".utf8)) }
            var damaged = file("c.txt")
            damaged[1] ^= 0xff
            let start = file("a.txt") + file("b.txt"), end = Data(count: 1_024)
            return switch self {
            case .whole: start + file("c.txt") + end
            case .damaged: start + damaged + file("d.txt") + end
            case .damagedLast: start + damaged + end
            case .unmarked: start
            case .cutInHeader: start + file("c.txt").prefix(300)
            case .emptyHeader: start + Data(count: 512) + file("c.txt").dropFirst(512) + file("d.txt") + end
            case .joined: start + Data(count: 10_240 - start.count) + file("c.txt") + end
            }
        }

        var end: ArchiveEnd? {
            switch self {
            case .whole: nil
            case .damaged, .damagedLast: .damaged
            case .unmarked, .cutInHeader: .unmarked
            case .emptyHeader, .joined: .moreFiles
            }
        }
    }

    enum Wrapping: String, CaseIterable {
        case none = "tar", gzip = "tar.gz", lz4 = "tar.lz4"

        func wrap(_ tar: Data) -> Data {
            switch self {
            case .none: tar
            case .gzip: Gzip.stored(tar)
            case .lz4: LZ4Fixture.frame(LZ4Fixture.stored(tar))
            }
        }
    }

    @Test(arguments: Shape.allCases, Wrapping.allCases)
    func aTARNeverLosesFilesQuietly(shape: Shape, wrapping: Wrapping) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a." + wrapping.rawValue)
        try wrapping.wrap(shape.tar).write(to: url)

        let listing = try await ArchiveEngine.shared.list(url), archive = Archive(listing: listing, url: url)
        #expect(listing.end == shape.end)
        #expect(archive.files.map(\.path).sorted() == ["a.txt", "b.txt"] + (shape == .whole ? ["c.txt"] : []))
        #expect(archive.checkup.filter { $0.severity == .caution }.map(\.title) == (shape.end.map { [$0.title] } ?? []))
        #expect((EditableFormat(listing: listing, fileName: url.lastPathComponent) != nil) == (shape == .whole && wrapping == .none))

        let (result, files) = try await extract(archive, in: folder)
        #expect(files == Dictionary(uniqueKeysWithValues: archive.files.map { ($0.path, Data("text\n".utf8)) }))
        #expect(result.isComplete == (shape == .whole) && result.report.end == shape.end)
        #expect(result.shortfall?.title == shape.end?.title && result.shortfall?.advice == shape.end?.extracted)

        // What a check found wrong is damage. What comes after the end mark wasn't checked, and it says so.
        switch shape.end {
        case nil: #expect(try await ArchiveCheck.run(url).end == nil)
        case .moreFiles?:
            let report = try await ArchiveCheck.run(url)
            #expect(report.end == .moreFiles && report.coverage != .all)
            #expect(Checkup.integrityFinding(report).title == ArchiveEnd.moreFiles.title)
        default:
            let error = try #require(await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) })
            #expect(Failure(error, .verify, name: url.lastPathComponent).kind == .damaged)
        }
    }

    /// Chosen files are all there, however the archive ended.
    @Test(arguments: Wrapping.allCases) func filesBeforeTheDamageCanBeChosen(wrapping: Wrapping) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a." + wrapping.rawValue)
        try wrapping.wrap(Shape.damaged.tar).write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        let (result, files) = try await extract(archive, selection: [try #require(archive.entry(at: "b.txt"))], in: folder)
        #expect(files == ["b.txt": Data("text\n".utf8)] && result.hasEverythingAsked)
    }

    /// The end of a stream that was cut off ends the TAR too. That's damage, and nothing is extracted from it.
    @Test func aStreamCutOffBetweenTwoFilesIsDamaged() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.tar.gz"), tar = Shape.whole.tar
        // Ten bytes of header and five before the block. Each file takes 1,024 in the TAR.
        try Gzip.stored(tar).prefix(15 + 2_048).write(to: url)
        let listing = try await ArchiveEngine.shared.list(url), archive = Archive(listing: listing, url: url)
        #expect(listing.entries.map(\.path) == ["a.txt", "b.txt"] && listing.end == .damaged)
        await #expect(throws: EngineError.self) { try await extract(archive, in: folder) }
        await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }
    }

    /// A text with a TAR's name was an empty archive, and extracting it gave nothing.
    @Test(arguments: [Wrapping.gzip, .lz4]) func aStreamWithoutATARIsTheFileItIs(wrapping: Wrapping) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "notes." + wrapping.rawValue), text = Data(String(repeating: "Some notes. ", count: 100).utf8)
        try wrapping.wrap(text).write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(archive.files.map(\.path) == ["notes.tar"] && archive.source?.listing?.end == nil)
        let (result, files) = try await extract(archive, in: folder)
        #expect(result.isComplete && files == ["notes.tar": text])
        #expect(try await ArchiveCheck.run(url).end == nil)
    }

    /// Several streams in a row are one file (`pbzip2`, `bgzip`, `cat`). When a later one is damaged at its start, only
    /// what came before is there. Stow took that for the whole file.
    @Test(arguments: ["gz", "bz2", "xz"]) func whatFollowsACompressedFileIsSaid(kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let parts = ["one ", "two ", "three "].map { Data(String(repeating: $0, count: 2_000).utf8) }
        var streams: [Data] = []
        for (index, part) in parts.enumerated() {
            let file = folder.url.appending(path: "\(index)")
            try part.write(to: file)
            streams.append(try packed(file, as: kind))
        }
        var damaged = streams[1]
        damaged[1] ^= 0xff
        let cases: [(name: String, data: Data, expected: Data, isComplete: Bool)] = [
            ("whole", streams[0] + streams[1] + streams[2], parts[0] + parts[1] + parts[2], true),
            ("padded", streams[0] + Data(count: 1_000), parts[0], true),
            ("signed", streams[0] + Data("-----SIGNATURE-----\n".utf8), parts[0], false),
            ("damaged", streams[0] + damaged + streams[2], parts[0], false),
        ]
        for one in cases {
            let url = folder.url.appending(path: "\(one.name).txt.\(kind)")
            try one.data.write(to: url)
            let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
            let (result, files) = try await extract(archive, in: folder)
            #expect(files == ["\(one.name).txt": one.expected], "\(one.name)")
            #expect(result.isComplete == one.isComplete && result.report.end == (one.isComplete ? nil : .moreData), "\(one.name)")
            #expect(result.shortfall?.title == (one.isComplete ? nil : ArchiveEnd.moreData.title))
            let report = try await ArchiveCheck.run(url)
            #expect(report.end == (one.isComplete ? nil : .moreData) && report.coverage == (one.isComplete ? .all : .some), "\(one.name)")
            // 7-Zip doesn't name an XZ's checksum when something follows it. Stow said there was none.
            #expect(report.checked == 1, "\(one.name)")
        }
    }

    /// The parts are all there when the stream in them is whole. What the TAR lacks isn't a part.
    @Test func partsOfATARWithoutItsEndAreNotMissing() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let data = Gzip.stored(Shape.unmarked.tar), half = data.count / 2
        try data.prefix(half).write(to: folder.url.appending(path: "a.tar.gz.001"))
        try data.dropFirst(half).write(to: folder.url.appending(path: "a.tar.gz.002"))
        let listing = try await ArchiveEngine.shared.list(folder.url.appending(path: "a.tar.gz.001"))
        #expect(listing.entries.map(\.path) == ["a.txt", "b.txt"] && listing.end == .unmarked)
    }

    /// Only what 7-Zip says in lines of its own, and only of a TAR whose files are all whole.
    @Test func anEndIsReadFromWhatSevenZipSays() {
        func end(_ said: String, type: String = "tar", physical: Int = 3_072, size: Int64 = 10_240, name: String = "a.tar") -> ArchiveEnd? {
            SevenZip.tarEnd(of: .init(status: 2, output: "--\nPath = \(name)\nType = \(type)\n\(said)Physical Size = \(physical)\n\n----------\nPath = Headers Error\n",
                                      errors: ""), size: size)
        }
        #expect(end("ERRORS:\nHeaders Error\nWARNINGS:\nThere are data after the end of archive\n") == .damaged)
        #expect(end("ERRORS:\nUnexpected end of archive\n", physical: 10_240) == .unmarked)
        #expect(end("ERRORS:\nUnexpected end of archive\n", physical: 10_752) == nil, "The last file reaches past the end.")
        #expect(end("ERRORS:\nThere are data after the end of archive\n") == .moreFiles)
        #expect(end("ERRORS:\nHeaders Error\n", type: "zip") == nil)
        #expect(end("", name: "Headers Error") == nil)
        #expect(SevenZip.streamEnd(.init(status: 2, output: "", errors: "ERROR: Headers Error\n")) == .damaged)
        #expect(SevenZip.streamEnd(.init(status: 2, output: "", errors: "ERROR: Data Error : a.txt\nERROR: Unexpected end of data\n")) == nil)
        #expect(SevenZip.streamEnd(.init(status: 2, output: "", errors: "ERROR: Headers Error : a.txt\n")) == nil, "That's one file.")
    }

    private func packed(_ file: URL, as kind: String) throws -> Data {
        // `gzip` would keep the file's own name. macOS has no `xz`, but its `tar` packs one file as it is, with a checksum.
        let (tool, arguments) = switch kind {
        case "gz": ("/usr/bin/gzip", ["-nkf", file.path])
        case "bz2": ("/usr/bin/bzip2", ["-kf", file.path])
        default: ("/usr/bin/bsdtar", ["-cf", file.path + ".xz", "--xz", "--format=raw", "-C", file.deletingLastPathComponent().path, file.lastPathComponent])
        }
        let process = try Process.run(URL(filePath: tool), arguments: arguments)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try Data(contentsOf: file.appendingPathExtension(kind))
    }

    private func extract(_ archive: Archive, selection: [ArchiveEntry]? = nil, in folder: TemporaryFolder) async throws -> (Extraction.Result, [String: Data]) {
        let out = folder.url.appending(path: "Out-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        var options = Extraction.Options()
        options.allFolder = .always
        let result = try await Extraction.run(archive, selection: selection, to: out, options: options) { _ in }
        // Everything goes into one folder with the archive's name, chosen files don't.
        let root = selection == nil ? try #require(result.placed.first) : out
        var files: [String: Data] = [:]
        for path in TemporaryFolder.contents(of: root) { files[path] = try Data(contentsOf: root.appending(path: path)) }
        return (result, files)
    }
}
