import Foundation
import Synchronization
import Testing
@testable import Stow
import StowEngineHost

/// 7-Zip reads clones that Stow makes of the files it opened, which take no time and no space (#508).
@Suite("Reading archives without copying them", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
struct ArchiveInputTests {
    /// Something to pack, and archives of it.
    private struct Fixture {
        let folder: TemporaryFolder
        let sevenZip: SevenZip
        var source: URL { folder.url.appending(path: "source") }

        /// Contents that compress in part and take 7-Zip several blocks.
        init(kilobytes: Int = 400) throws {
            folder = try TemporaryFolder()
            sevenZip = try #require(SevenZip.bundled())
            var state: UInt32 = 7
            func bytes(_ count: Int) -> Data {
                Data((0..<count).map { index in
                    state = state &* 1_664_525 &+ 1_013_904_223
                    return index % 512 < 100 ? UInt8(ascii: "a") : index % 97 == 0 ? 0xE8 : UInt8(truncatingIfNeeded: state >> 24)
                })
            }
            for (name, count) in [("one.bin", kilobytes << 10), ("Docs/two.bin", kilobytes << 9), ("Docs/three.txt", 900), ("文件.txt", 5)] {
                let url = folder.url.appending(path: "source/" + name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes(count).write(to: url)
            }
        }

        /// The archive's files, in order. More than one with "-v".
        func pack(_ name: String, _ options: [String], password: String? = nil) async throws -> [URL] {
            let result = try await sevenZip.run(["a"] + options + [folder.url.appending(path: name).path, source.path + "/."], password: password)
            try #require(result.status == 0, "\(result.errors)")
            let files = try FileManager.default.contentsOfDirectory(at: folder.url, includingPropertiesForKeys: nil)
            return files.filter { $0.lastPathComponent.hasPrefix(name) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        /// Opened the way Stow sends them, with another reader's place in them.
        func open(_ files: [URL]) throws -> ArchiveInput {
            let handles = try files.map { url in
                let handle = try FileHandle(forReadingFrom: url)
                try handle.seek(toOffset: 11)
                return ArchiveInput.Part(handle: handle, name: url.lastPathComponent)
            }
            return handles.count == 1 ? .descriptor(handles[0].handle, name: handles[0].name) : .parts(handles)
        }

        func extract(_ input: ArchiveInput, password: String? = nil) async throws -> [String: Data] {
            let output = folder.url.appending(path: "out-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: output) }
            _ = try await sevenZip.extract(input, into: output, password: password) { _ in }
            return try Self.files(in: output)
        }

        static func files(in folder: URL) throws -> [String: Data] {
            var result: [String: Data] = [:]
            for path in TemporaryFolder.contents(of: folder) {
                let url = folder.appending(path: path)
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { result[path] = try Data(contentsOf: url) }
            }
            return result
        }
    }

    /// The names in the folder 7-Zip reads from.
    private static func names(in input: SevenZip.Prepared) -> [String] {
        TemporaryFolder.contents(of: URL(filePath: input.path).deletingLastPathComponent())
    }

    /// Where a file's contents start on the disk. The same for a clone, until one of them is written to.
    private static func place(of file: URL) throws -> off_t {
        let handle = try FileHandle(forReadingFrom: file)
        var place = log2phys(l2p_flags: 0, l2p_contigbytes: 1, l2p_devoffset: 0)
        try #require(fcntl(handle.fileDescriptor, F_LOG2PHYS_EXT, &place) != -1, "\(String(cString: strerror(errno)))")
        return place.l2p_devoffset
    }

    // MARK: No copies

    private static func bundled(_ paths: [String]) throws -> (files: [URL], input: ArchiveInput) {
        let fixtures = try SplitFixture.folder().deletingLastPathComponent()
        let files = paths.map { fixtures.appending(path: $0) }
        let parts = try files.map { url in
            let handle = try FileHandle(forReadingFrom: url)
            try handle.seek(toOffset: 5)
            return ArchiveInput.Part(handle: handle, name: url.lastPathComponent)
        }
        return (files, parts.count == 1 ? .descriptor(parts[0].handle, name: parts[0].name) : .parts(parts))
    }

    @Test(arguments: [
        ["JAR/Ordinary.jar"], ["LZ4/linked.lz4"], ["LZ4/sample.tar.lz4"], ["Split/Relay.zip.001", "Split/Relay.zip.002", "Split/Relay.zip.003"],
        ["Split/Harbor.part1.rar", "Split/Harbor.part2.rar", "Split/Harbor.part3.rar", "Split/Harbor.part4.rar"],
    ])
    func filesAreClonedNotCopied(paths: [String]) async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let (files, sent) = try Self.bundled(paths), names = files.map(\.lastPathComponent)
        let clones = ArchiveClones(), opened = try Self.cloned(sent, in: clones)
        defer { clones.remove() }
        let input = try SevenZip.Prepared(opened)
        defer { input.cleanUp() }
        #expect(input.isNumbered == names[0].hasSuffix(".001") && input.parts.count == names.count)
        // Files of their own, not links: opening the original again can have macOS ask the person, and wait.
        let folderRead = URL(filePath: input.path).deletingLastPathComponent()
        for _ in 0..<2 {
            #expect(Self.names(in: input) == names.sorted())
            for file in files {
                let clone = folderRead.appending(path: file.lastPathComponent)
                let kind = try FileManager.default.attributesOfItem(atPath: clone.path)
                #expect(kind[.type] as? FileAttributeType == .typeRegular)
                #expect(try Self.place(of: clone) == Self.place(of: file))
            }
            // Nor is anything copied when it's read.
            if !names[0].hasSuffix(".lz4") { #expect(try await sevenZip.read(["t", input.path], input: input, password: nil).status == 0) }
        }
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        #expect(try await !sevenZip.list(opened).entries.isEmpty)
        #expect(try await sevenZip.test(opened) { _ in }.coverage == .all)
        _ = try await sevenZip.extract(opened, into: folder.url) { _ in }
        if names[0].hasPrefix("Relay") || names[0].hasPrefix("Harbor") {
            #expect(try Data(contentsOf: folder.url.appending(path: "notes.txt")) == SplitFixture.notes)
        }
        // They're Stow's to remove, after the operation.
        input.cleanUp()
        #expect(FileManager.default.fileExists(atPath: input.path))
        clones.remove()
        #expect(!FileManager.default.fileExists(atPath: folderRead.path))
    }

    /// The opened files with clones of them, as Stow hands them to the engine.
    private static func cloned(_ input: ArchiveInput, in clones: ArchiveClones) throws -> ArchiveInput {
        let parts: [ArchiveInput.Part] = switch input {
        case .descriptor(let handle, let name): [.init(handle: handle, name: name)]
        case .parts(let parts, _): parts
        case .file: []
        }
        for part in parts { try #require(clones.add(part.handle, named: part.name)) }
        return .parts(parts, clones: try SharedFolder(bookmark: try #require(clones.bookmark)))
    }

    /// The engine must not reach for a file it wasn't let into: for one in Downloads macOS asks the person
    /// first, and it waits (0.1.24). Nor copy it, however large it is (#508). The contents of the opened file are
    /// gone here, so only the clone can be read.
    @Test func theSandboxedEngineReadsStowsClone() async throws {
        let fixture = try Fixture(kilobytes: 40)
        defer { fixture.folder.cleanUp() }
        let file = try await fixture.pack("a.zip", [])[0], handle = try FileHandle(forReadingFrom: file)
        let clones = ArchiveClones()
        defer { clones.remove() }
        try #require(clones.add(handle, named: "a.zip"))
        var info = stat()
        try #require(fstat(handle.fileDescriptor, &info) == 0)
        let writing = try FileHandle(forWritingTo: file)
        try writing.write(contentsOf: Data(count: Int(info.st_size)))
        let times = [info.st_atimespec, info.st_mtimespec]
        try #require(futimens(writing.fileDescriptor, times) == 0)
        try writing.close()

        let connection = NSXPCConnection(serviceName: EngineHost.serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: EngineXPCProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: EngineClientXPCProtocol.self)
        connection.exportedObject = Listener()
        connection.resume()
        defer { connection.invalidate() }
        let cloned = await Self.count(handle, named: "a.zip", clones: try #require(clones.bookmark), on: connection)
        let copied = await Self.count(handle, named: "a.zip", clones: nil, on: connection)
        #expect(cloned == 5 && copied == nil)
    }

    /// The engine drops a connection that nobody listens to.
    private nonisolated final class Listener: NSObject, EngineClientXPCProtocol {
        func operation(_ id: String, didListChunk data: Data) {}
        func operation(_ id: String, didProgress fraction: Double) {}
    }

    /// How many entries the engine lists. Nil when it can't.
    private static func count(_ file: FileHandle, named name: String, clones: Data?, on connection: NSXPCConnection) async -> Int? {
        let id = UUID().uuidString
        guard let request = try? JSONEncoder.engine.encode(ListRequest(operationID: id)) else { return nil }
        return await withCheckedContinuation { continuation in
            let waiting = Mutex<CheckedContinuation<Int?, Never>?>(continuation)
            let finish: @Sendable (Int?) -> Void = { count in waiting.withLock { $0.take() }?.resume(returning: count) }
            let engine = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                Issue.record(error)
                finish(nil)
            } as? EngineXPCProtocol
            if let clones {
                engine?.addClones(in: clones, operation: id) { @Sendable error in
                    guard let error else { return }
                    Issue.record(error)
                    finish(nil)
                }
            }
            engine?.listArchive(file, named: name, request: request) { @Sendable data, _ in
                let listing = data.flatMap { try? JSONDecoder.engine.decode(ArchiveListing.self, from: $0) }
                finish(listing.map { $0.sentAhead ?? $0.entries.count })
            }
        }
    }

    /// macOS lets a process have only so many such folders at a time. With one left behind each time,
    /// the 2,100th fails, and the engine copies every archive from then on.
    @Test func accessToAFolderEndsWithIt() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for round in 0..<2_500 {
            try autoreleasepool {
                let shared = folder.url.appending(path: "\(round)")
                try #require(mkdir(shared.path, 0o700) == 0)
                defer { rmdir(shared.path) }
                _ = try SharedFolder(bookmark: SharedFolder.bookmark(for: shared))
            }
        }
    }

    /// A clone of anything but the file as it is now is no good, and the file is copied.
    @Test func onlyAnExactCloneIsRead() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "a.zip"), other = folder.url.appending(path: "b.zip")
        try Data("first".utf8).write(to: file)
        try Data("other one".utf8).write(to: other)
        let handle = try FileHandle(forReadingFrom: file), wrong = ArchiveClones(), none = ArchiveClones(), link = ArchiveClones()
        defer { [wrong, none, link].forEach { $0.remove() } }
        try #require(wrong.add(try FileHandle(forReadingFrom: other), named: "a.zip"))
        let linked = try SharedFolder(bookmark: try #require(link.bookmark))
        try FileManager.default.createSymbolicLink(at: linked.url.appending(path: "a.zip"), withDestinationURL: file)
        for clones in [wrong, none, link] {
            let shared = try SharedFolder(bookmark: try #require(clones.bookmark))
            let input = try SevenZip.Prepared(.parts([.init(handle: handle, name: "a.zip")], clones: shared))
            defer { input.cleanUp() }
            #expect(URL(filePath: input.path).deletingLastPathComponent().lastPathComponent.hasPrefix("stow-in-"))
            #expect(try Data(contentsOf: URL(filePath: input.path)) == Data("first".utf8))
        }
    }

    /// Through Stow and its engine as well.
    @Test func numberedPartsOutsideTheContainerOpen() async throws {
        let part = try SplitFixture.folder().appending(path: "Relay.zip.001"), engine = ArchiveEngine.shared
        #expect(try await engine.list(part).entries.count { !$0.isFolder } == 2)
        #expect(try await engine.verify(part).coverage == .all)
    }

    /// Formats 7-Zip reads with several threads, several streams of one file at a time (BCJ2), or
    /// through a second 7-Zip, whole and in numbered parts. Twice from the same open files.
    @Test(arguments: [
        ("a.zip", ["-mmt8"]), ("lzma.zip", ["-mm=LZMA", "-mmt8"]), ("bzip2.zip", ["-mm=BZip2", "-mmt8"]),
        ("blocks.7z", ["-m0=LZMA2:d64k:c128k", "-mmt8"]), ("apart.7z", ["-ms=off", "-mx1"]),
        ("bcj2.7z", ["-m0=BCJ2", "-m1=LZMA:d64k", "-m2=LZMA:d64k", "-m3=LZMA:d64k", "-mb0:1", "-mb0s1:2", "-mb0s2:3"]),
        ("a.tar", []), ("a.wim", []),
    ] as [(String, [String])], [false, true])
    func everyByteArrives(archive: (name: String, options: [String]), inParts: Bool) async throws {
        // Stow opens only ZIP and 7Z in numbered parts.
        if inParts, !["zip", "7z"].contains((archive.name as NSString).pathExtension) { return }
        let fixture = try Fixture()
        defer { fixture.folder.cleanUp() }
        let files = try await fixture.pack(archive.name, archive.options + (inParts ? ["-v64k"] : []))
        #expect((files.count > 3) == inParts)
        let input = try fixture.open(files), wanted = try Fixture.files(in: fixture.source)
        for _ in 0..<2 {
            let listing = try await fixture.sevenZip.list(input)
            #expect(Set(listing.entries.filter { !$0.isFolder }.map { $0.path.hasPrefix("./") ? String($0.path.dropFirst(2)) : $0.path }) == Set(wanted.keys))
            #expect(listing.volumes == nil && listing.type.lowercased() == (archive.name as NSString).pathExtension)
            #expect(try listing.physicalSize == files.reduce(0) { try $0 + Int64(Data(contentsOf: $1).count) })
            let slow = try await fixture.sevenZip.list(input, streamed: false)
            #expect(slow.entries == listing.entries && slow.type == listing.type && slow.physicalSize == listing.physicalSize)
            #expect(try await fixture.sevenZip.test(input) { _ in }.files == 4)
            #expect(try await fixture.extract(input) == wanted)
        }
    }

    @Test(arguments: ["a.tar.gz", "a.tar.xz", "a.tar.bz2"])
    func tarballsArriveWhole(name: String) async throws {
        let fixture = try Fixture()
        defer { fixture.folder.cleanUp() }
        let tar = try await fixture.pack("a.tar", [])[0], url = fixture.folder.url.appending(path: name)
        let packed = try await fixture.sevenZip.run(["a", "-mmt8", url.path, tar.path], password: nil)
        try #require(packed.status == 0)
        let input = try fixture.open([url])
        for _ in 0..<2 {
            #expect(try await fixture.sevenZip.list(input).entries.count { !$0.isFolder } == 4)
            #expect(try await fixture.sevenZip.test(input) { _ in }.basis == .stream)
            #expect(try await fixture.extract(input) == Fixture.files(in: fixture.source))
        }
    }

    @Test func lz4IsReadFromItsStart() async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = try LZ4Fixture.url("linked.lz4")
        let handle = try FileHandle(forReadingFrom: file)
        try handle.seekToEnd()
        let input = ArchiveInput.descriptor(handle, name: "notes.lz4")
        let listing = try await sevenZip.list(input)
        #expect(try listing.physicalSize == Int64(Data(contentsOf: file).count) && listing.type == LZ4.type)
        #expect(try await sevenZip.test(input) { _ in }.coverage == .all)
        _ = try await sevenZip.extract(input, into: folder.url) { _ in }
        #expect(try Data(contentsOf: folder.url.appending(path: "notes")) == LZ4Fixture.payload)
    }

    // MARK: Numbered parts

    /// 7-Zip goes on after .999 by itself.
    @Test func moreThanAThousandParts() async throws {
        let fixture = try Fixture(kilobytes: 80)
        defer { fixture.folder.cleanUp() }
        let whole = try Data(contentsOf: try await fixture.pack("whole.7z", ["-mx1"])[0]), size = whole.count / 1_010
        let files = try (0..<((whole.count + size - 1) / size)).map { index in
            let url = fixture.folder.url.appending(path: "many.7z." + String(format: "%03d", index + 1))
            try whole[(index * size)..<min((index + 1) * size, whole.count)].write(to: url)
            return url
        }
        #expect(files.count > 1_000)
        let engine = ArchiveEngine.shared
        #expect(try await engine.list(files[0]).entries.count { !$0.isFolder } == 4)
        #expect(try await engine.verify(files[0]).coverage == .all)
    }

    @Test(arguments: ["zip", "7z"])
    func numberedPartsBehaveAsBefore(format: String) async throws {
        let fixture = try Fixture(kilobytes: 60)
        defer { fixture.folder.cleanUp() }
        let engine = ArchiveEngine.shared, wanted = try Fixture.files(in: fixture.source)
        let files = try await fixture.pack("locked." + format, ["-v20k", "-p"] + (format == "7z" ? ["-mhe=on"] : ["-mem=AES256"]), password: "pw")
        #expect(files.count > 3)
        if format == "7z" { await expectEngineFailure(.passwordRequired) { try await engine.list(files[0]) } }
        await expectEngineFailure(.wrongPassword) { try await engine.verify(files[0], password: "no") }
        #expect(try await engine.verify(files[0], password: "pw").coverage == .all)
        #expect(try await fixture.extract(try fixture.open(files), password: "pw") == wanted)

        // Damage inside a part names the file; a part that ends early or isn't there is a missing part.
        let plain = try await fixture.pack("plain." + format, ["-v20k", "-mx0"])
        let original = try Data(contentsOf: plain[1])
        let hit = try #require(wanted.first { $0.value.range(of: original[8_990..<9_010]) != nil })
        var damaged = original
        damaged[9_000] ^= 0xFF
        try damaged.write(to: plain[1])
        #expect(await expectEngineFailure(.failed) { try await engine.verify(plain[0]) }?.damage?.names == [hit.key])
        try original.write(to: plain[1])
        #expect(try await engine.verify(plain[0]).coverage == .all)
        for _ in 0..<2 {
            try FileManager.default.removeItem(at: try #require(FileManager.default.contentsOfDirectory(at: fixture.folder.url, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("plain.") }.max { $0.lastPathComponent < $1.lastPathComponent }))
            await expectEngineFailure(.missingVolume) { try await engine.list(plain[0]) }
        }
    }

    /// One part is the whole archive, and goes by the archive's name.
    @Test func aSinglePartOpens() async throws {
        let fixture = try Fixture(kilobytes: 10)
        defer { fixture.folder.cleanUp() }
        let part = fixture.folder.url.appending(path: "b.7z.001")
        try FileManager.default.moveItem(at: try await fixture.pack("a.7z", [])[0], to: part)
        #expect(try await ArchiveEngine.shared.list(part).type == "7z")
        #expect(try await ArchiveEngine.shared.verify(part).files == 4)
    }

    /// The record with the comment can be cut in two, and other data can stand before and after the ZIP.
    @Test func commentsAndWrappersAreFoundAcrossParts() async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let whole = folder.url.appending(path: "c.zip")
        let comment = Data(String(repeating: "Notes about this archive.\n", count: 90).utf8)
        try ZipFixture(entries: [.file("a.txt", "a"), .file("b.txt", "b")]).write(to: whole)
        try ZipComment.attach(comment, toFileAt: whole.path)
        func parts(of url: URL, size: Int) throws -> ArchiveInput {
            let data = try Data(contentsOf: url)
            return .parts(try stride(from: 0, to: data.count, by: size).enumerated().map { index, start in
                let part = folder.url.appending(path: url.lastPathComponent + String(format: ".%03d", index + 1))
                try data[start..<min(start + size, data.count)].write(to: part)
                return .init(handle: try FileHandle(forReadingFrom: part), name: part.lastPathComponent)
            })
        }
        for size in [100, 700, 2_000] {
            #expect(try await sevenZip.list(try parts(of: whole, size: size)).comment == comment)
        }

        let media = folder.url.appending(path: "media.zip")
        try ZipFixture(entries: [.file("a.txt", "a"), .file("b.txt", "b")], prefix: Data(repeating: 0x31, count: 90_000),
                       suffix: Data(repeating: 7, count: 300), adjustOffsetsForPrefix: false).write(to: media)
        let input = try parts(of: media, size: 40_000), listing = try await sevenZip.list(input)
        #expect(listing.entries.map(\.path) == ["a.txt", "b.txt"] && listing.startOffset == 90_000 && listing.tailSize == 300)
        #expect(try await sevenZip.test(input) { _ in }.coverage == .all)
    }

    /// 7-Zip lists the joined parts as an archive with one file, then the archive in it. Only 7-Zip can
    /// say so: the same lines in a comment are the comment's.
    @Test func theSplitLevelIsSkipped() throws {
        func text(comment: String = "") -> String {
            "\nListing archive: a.zip.001\n\n--\nPath = a.zip.001\nType = Split\nPhysical Size = 10\nVolumes = 3\nTotal Physical Size = 30\n----\n"
                + "Path = a.zip\nSize = 30\n--\nPath = a.zip\nType = zip\nPhysical Size = 30\n\(comment)\n----------\nPath = a.txt\nSize = 1\n\n"
        }
        let forged = "Comment = \n{\nType = Split\n----\n--\nPath = b\nType = 7z\n----------\nPath = forged.txt\nSize = 9\n}\n"
        for text in [text(), text(comment: forged)] {
            let slow = try #require(SevenZip.parseListing(text)), fast = try #require(SevenZip.parseListingFast(text)).listing
            for listing in [slow, fast] {
                #expect(listing.type == "zip" && listing.physicalSize == 30 && listing.volumes == nil && listing.entries.map(\.path) == ["a.txt"])
            }
            // Cut anywhere, as it arrives.
            for size in [1, 7, 64] {
                var parser = SevenZip.ListingParser()
                let bytes = Data(text.utf8)
                for start in stride(from: 0, to: bytes.count, by: size) { parser.consume(bytes[start..<min(start + size, bytes.count)]) }
                let finished = parser.finish()
                let streamed = try #require(finished).listing
                #expect(streamed.entries == fast.entries && streamed.type == fast.type && streamed.physicalSize == 30)
            }
        }
    }

    // MARK: Copies

    /// Older encodings need the names written into the archive (#38), so into a copy of it.
    @Test(arguments: [false, true])
    func namesAreWrittenIntoACopy(inParts: Bool) async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let whole = folder.url.appending(path: "n.zip")
        try ZipFixture(entries: [.legacy("说明.txt", encoding: gbk, "one"), .legacy("图片.txt", encoding: gbk, "two")]).write(to: whole)
        var files = [whole]
        let data = try Data(contentsOf: whole)
        if inParts {
            files = try [data.prefix(120), data.dropFirst(120)].enumerated().map { index, piece in
                let url = folder.url.appending(path: "n.zip.00\(index + 1)")
                try piece.write(to: url)
                return url
            }
        }
        let parts = try files.map { ArchiveInput.Part(handle: try FileHandle(forReadingFrom: $0), name: $0.lastPathComponent) }
        let input: ArchiveInput = inParts ? .parts(parts) : .descriptor(parts[0].handle, name: parts[0].name)
        let names = try await sevenZip.list(input).entries.map { entry in
            let raw = try #require(entry.rawPath)
            return ZipNames.Name(stored: entry.path, raw: raw, path: try #require(String(data: raw, encoding: gbk)))
        }
        let output = folder.url.appending(path: "out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let extracted = try await sevenZip.extract(input, into: output, names: names) { _ in }
        #expect(extracted.hasShownNames && TemporaryFolder.contents(of: output) == ["图片.txt", "说明.txt"].sorted())
        #expect(try files.reduce(Data()) { try $0 + Data(contentsOf: $1) } == data)
    }

    @Test func aPrivateCopyIsOneFile() async throws {
        let fixture = try Fixture(kilobytes: 40)
        defer { fixture.folder.cleanUp() }
        for files in [try await fixture.pack("a.zip", []), try await fixture.pack("b.7z", ["-v20k"])] {
            let input = try SevenZip.Prepared(try fixture.open(files))
            defer { input.cleanUp() }
            let copy = try #require(try input.privateCopy())
            defer { copy.cleanUp() }
            #expect(Self.names(in: copy) == [files.count == 1 ? "a.zip" : "b.7z"])
            #expect(try Data(contentsOf: URL(filePath: copy.path)) == files.reduce(Data()) { try $0 + Data(contentsOf: $1) })
            #expect(try fixture.open(files).name == files[0].lastPathComponent)
        }
        // A file at a path is somebody's.
        #expect(try SevenZip.Prepared(.file(fixture.source)).privateCopy() == nil)
        let task = Task {
            let input = try SevenZip.Prepared(try fixture.open(try await fixture.pack("c.7z", ["-v20k"])))
            defer { input.cleanUp() }
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try input.privateCopy()
        }
        await expectEngineFailure(.cancelled) { try await task.value }
    }

    /// A clone is as locked as its original, and has to be read, changed and removed all the same.
    @Test func lockedFilesOpen() async throws {
        let fixture = try Fixture(kilobytes: 40)
        defer { fixture.folder.cleanUp() }
        let file = try await fixture.pack("a.zip", [])[0], opened = try fixture.open([file]), clones = ArchiveClones()
        defer { clones.remove() }
        try #require(chmod(file.path, 0o400) == 0 && chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(file.path, 0) }
        let input = try SevenZip.Prepared(try Self.cloned(opened, in: clones))
        #expect(try await fixture.sevenZip.read(["t", input.path], input: input, password: nil).status == 0)
        try FileHandle(forWritingTo: URL(filePath: input.path)).close()
        clones.remove()
        #expect(!FileManager.default.fileExists(atPath: input.path))
        var info = stat()
        #expect(lstat(file.path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0 && info.st_mode & 0o777 == 0o400)
        // In the sandboxed engine too.
        #expect(try await ArchiveEngine.shared.list(file).entries.count { !$0.isFolder } == 4)
        // Closed to its owner after it was opened, macOS won't clone it, and it's copied.
        try #require(chflags(file.path, 0) == 0 && chmod(file.path, 0) == 0)
        guard case .descriptor(let handle, let name) = opened else { return }
        #expect(!ArchiveClones().add(handle, named: name))
        let copy = try SevenZip.Prepared(opened)
        defer { copy.cleanUp() }
        #expect(try await fixture.sevenZip.read(["t", copy.path], input: copy, password: nil).status == 0)
    }

    /// Only files on the same disk can be cloned. macOS itself is always on another one.
    @Test func filesOnAnotherDiskAreCopied() throws {
        let file = URL(filePath: "/System/Library/CoreServices/SystemVersion.plist"), handle = try FileHandle(forReadingFrom: file)
        try handle.seek(toOffset: 7)
        let clones = ArchiveClones()
        defer { clones.remove() }
        #expect(!clones.add(handle, named: "a.zip.001"))
        let input = try SevenZip.Prepared(.parts([.init(handle: handle, name: "a.zip.001"), .init(handle: handle, name: "a.zip.002")]))
        defer { input.cleanUp() }
        #expect(Self.names(in: input) == ["a.zip.001", "a.zip.002"])
        let folder = URL(filePath: input.path).deletingLastPathComponent()
        for name in Self.names(in: input) { #expect(try Data(contentsOf: folder.appending(path: name)) == Data(contentsOf: file)) }
        #expect(try handle.offset() == 7)
    }

    /// A folder opens for reading like a file does. 7-Zip would look for archives in it.
    @Test func aFolderIsNotAnArchive() async throws {
        let fixture = try Fixture(kilobytes: 1)
        defer { fixture.folder.cleanUp() }
        _ = try await fixture.pack("a.zip", [])
        let handle = FileHandle(fileDescriptor: open(fixture.folder.url.path, O_RDONLY), closeOnDealloc: true), clones = ArchiveClones()
        defer { clones.remove() }
        #expect(!clones.add(handle, named: "a.zip"))
        await expectEngineFailure(.failed) { try await fixture.sevenZip.list(.descriptor(handle, name: "a.zip")) }
    }

    // MARK: Changes

    /// Written to while it was being read, whatever came of that, the result is neither version's.
    @Test(arguments: [0, 1, 2], [false, true])
    func anArchiveWrittenToMeanwhileHasNoResult(change: Int, inParts: Bool) async throws {
        let fixture = try Fixture(kilobytes: 40)
        defer { fixture.folder.cleanUp() }
        let files = try await fixture.pack("a.7z", inParts ? ["-v20k"] : []), last = try #require(files.last)
        let writer = try FileHandle(forUpdating: last), original = try Data(contentsOf: last)
        func write() throws {
            switch change {
            case 0: try writer.seek(toOffset: 50); try writer.write(contentsOf: Data([1, 2, 3]))
            case 1: try writer.truncate(atOffset: 60)
            default: try writer.seekToEnd(); try writer.write(contentsOf: Data([0]))
            }
        }
        func restore() throws { try writer.truncate(atOffset: 0); try writer.seek(toOffset: 0); try writer.write(contentsOf: original) }
        await expectEngineFailure(.changedOnDisk) { try await fixture.sevenZip.reading(try fixture.open(files)) { _ in try? write() } }
        try restore()
        for failure in [EngineFailure.failed, .notAnArchive, .wrongPassword] {
            await expectEngineFailure(.changedOnDisk) {
                try await fixture.sevenZip.reading(try fixture.open(files)) { _ throws(EngineError) in
                    try? write()
                    throw EngineError(failure)
                }
            }
            try restore()
        }
        // What isn't about the contents stays what it is.
        for failure in [EngineFailure.cancelled, .diskFull] {
            await expectEngineFailure(failure) {
                try await fixture.sevenZip.reading(try fixture.open(files)) { _ throws(EngineError) in
                    try? write()
                    throw EngineError(failure)
                }
            }
            try restore()
        }
        // The next look at it is a new one.
        #expect(try await fixture.sevenZip.test(try fixture.open(files)) { _ in }.files == 4)
    }

    /// TAR has no checksum for contents, so nothing else would notice. The change comes when the first
    /// names arrive.
    @Test func aChangeWhileListingIsNoticed() async throws {
        let fixture = try Fixture(kilobytes: 40)
        defer { fixture.folder.cleanUp() }
        let tar = try await fixture.pack("a.tar", [])[0]
        await expectEngineFailure(.changedOnDisk) {
            try await fixture.sevenZip.list(try fixture.open([tar])) { _ in
                guard let writer = try? FileHandle(forUpdating: tar) else { return }
                try? writer.seek(toOffset: 5_000)
                try? writer.write(contentsOf: Data("other".utf8))
                try? writer.close()
            }
        }
        #expect(try await fixture.sevenZip.list(try fixture.open([tar])).entries.count { !$0.isFolder } == 4)
    }

    /// The file Stow opened is still what it was: replaced (as Stow itself saves), renamed, tagged,
    /// moved to the Trash or deleted.
    @Test func anArchiveReplacedMeanwhileIsReadAsItWas() async throws {
        let fixture = try Fixture(kilobytes: 40)
        defer { fixture.folder.cleanUp() }
        let wanted = try Fixture.files(in: fixture.source), other = Data("another file".utf8)
        let changes: [(URL) throws -> Void] = [
            { try other.write(to: $0, options: .atomic) },
            { try FileManager.default.moveItem(at: $0, to: $0.appendingPathExtension("moved")) },
            { url in
                try #require(setxattr(url.path, "com.apple.metadata:test", "1", 1, 0, 0) == 0)
                try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
            },
            { try FileManager.default.removeItem(at: $0) },
        ]
        for (index, change) in changes.enumerated() {
            for options in [[], ["-v20k"]] {
                let files = try await fixture.pack("\(index)-\(options.count).7z", options)
                let input = try fixture.open(files)
                let output = fixture.folder.url.appending(path: "out-\(index)-\(options.count)")
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                try await fixture.sevenZip.reading(input) { prepared throws(EngineError) in
                    do { for file in files { try change(file) } } catch { throw EngineError(error) }
                    let result = try await fixture.sevenZip.read(["x", "-y", "-o" + output.path, prepared.path], input: prepared, password: nil)
                    try SevenZip.check(result)
                }
                #expect(try Fixture.files(in: output) == wanted)
            }
        }
    }

    @Test func aChangeIsExplained() {
        for (operation, code) in [(Failure.Operation.open, "OPN-160"), (.extract, "EXT-160")] {
            let failure = Failure(SevenZip.Prepared.changed, operation, name: "a.zip")
            #expect(failure.kind == .changedMeanwhile && failure.action == .tryAgain && failure.code.description == code)
        }
    }
}
