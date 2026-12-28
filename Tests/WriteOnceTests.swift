import Foundation
import Testing
@testable import Stow

/// The engine extracts right into Stow's staging folder where it can, so nothing is written twice. What comes
/// out has to be what comes through the stream.
@Suite("Extracting right into place", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor struct WriteOnceTests {
    /// Everything in a folder: kind, permissions, date, names it's shared with, details and contents.
    private static func items(in folder: URL, since start: Date) throws -> [String: String] {
        var items: [String: String] = [:]
        for path in TemporaryFolder.contents(of: folder) + ["."] {
            let place = folder.path + "/" + path
            var info = stat()
            try #require(lstat(place, &info) == 0)
            var what = "\(String(info.st_mode, radix: 8)) links \(info.st_mode & S_IFMT == S_IFDIR ? 0 : info.st_nlink) flags \(info.st_flags)"
            // Dates come from the archive, except a folder's that something was put into or taken out of.
            what += info.st_mtimespec.tv_sec < Int(start.timeIntervalSince1970) ? " \(info.st_mtimespec.tv_sec)" : " new"
            var names = [CChar](repeating: 0, count: 4_096)
            let length = max(listxattr(place, &names, names.count, XATTR_NOFOLLOW), 0)
            let attributes = names.prefix(length).split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }
            what += " \(attributes.filter { !["com.apple.quarantine", "com.apple.provenance"].contains($0) }.sorted())"
            switch info.st_mode & S_IFMT {
            case S_IFLNK: what += " to " + (try FileManager.default.destinationOfSymbolicLink(atPath: place))
            case S_IFREG: what += " \(try Data(contentsOf: URL(filePath: place)).hashValue)"
            default: break
            }
            items[path] = what
        }
        return items
    }

    /// macOS marks what Stow writes in its own container, also when it only adds details, and not what the engine
    /// writes there with its entitlement. So this says who wrote a file, and that it's no app that refuses to open.
    private static func isMarked(_ file: URL) -> Bool { getxattr(file.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 }

    private static func open(_ file: URL) async throws -> Archive {
        Archive(listing: try await ArchiveEngine.shared.list(file), url: file)
    }

    private static func run(_ tool: String, _ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    /// One of everything a Mac's files have.
    private static func tree(in folder: URL) throws -> URL {
        let tree = folder.appending(path: "Tree"), manager = FileManager.default
        try manager.createDirectory(at: tree.appending(path: "Closed/Deep"), withIntermediateDirectories: true)
        try manager.createDirectory(at: tree.appending(path: "Empty"), withIntermediateDirectories: false)
        for (name, mode) in [("run.sh", 0o755), ("read.txt", 0o444), ("mine.txt", 0o600), ("Closed/one.txt", 0o644), ("Closed/Deep/資料.txt", 0o640)] {
            let file = tree.appending(path: name)
            try Data("what's in \(name)".utf8).write(to: file)
            try #require(chmod(file.path, mode_t(mode)) == 0)
        }
        try #require(link(tree.path + "/run.sh", tree.path + "/same.sh") == 0 && link(tree.path + "/Closed/one.txt", tree.path + "/Closed/two.txt") == 0)
        try manager.createSymbolicLink(atPath: tree.path + "/to run", withDestinationPath: "run.sh")
        try manager.createSymbolicLink(atPath: tree.path + "/nowhere", withDestinationPath: "gone")
        try #require(setxattr(tree.path + "/mine.txt", "com.apple.metadata:kMDItemComment", "a note", 6, 0, 0) == 0)
        for name in ["run.sh", "mine.txt", "Closed/one.txt", "Closed/Deep", "Closed", "Empty"] {
            var times = [timeval(tv_sec: 1_500_000_000, tv_usec: 0), timeval(tv_sec: 1_500_000_000 + name.utf8.count, tv_usec: 0)]
            try #require(utimes(tree.path + "/" + name, &times) == 0)
        }
        try #require(chmod(tree.path + "/Closed", 0o555) == 0)
        return tree
    }

    enum Sample: String, CaseIterable { case tar, tgz, plainTar, ditto, sevenZip, links, jar, rar, parts, lz4, lzip, image }

    private static func archive(_ sample: Sample, in folder: URL) async throws -> URL {
        let fixtures = try SplitFixture.folder().deletingLastPathComponent()
        func pack(_ name: String, _ tool: String, _ arguments: [String]) throws -> URL {
            let tree = try tree(in: folder)
            defer { chmod(tree.path + "/Closed", 0o755) }
            try run(tool, arguments, in: folder)
            return folder.appending(path: name)
        }
        switch sample {
        case .tar: return try pack("a.tar", "/usr/bin/tar", ["-cf", "a.tar", "Tree"])
        case .tgz: return try pack("a.tar.gz", "/usr/bin/tar", ["-czf", "a.tar.gz", "Tree"])
        case .plainTar: return try pack("b.tar", "/usr/bin/tar", ["--no-mac-metadata", "-cf", "b.tar", "-C", "Tree", "."])
        case .ditto: return try pack("a.zip", "/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", "Tree", "a.zip"])
        case .sevenZip: return try pack("a.7z", try #require(SevenZip.bundled()).executable.path, ["a", "-bso0", "-snl", "a.7z", "Tree"])
        case .links:
            let file = folder.appending(path: "links.tar")
            try LinkArchive([.folder("a"), .file("own", "text"), .hard("a/shared", "own"), .hard("again", "own"), .symbolic("a/up", "../own"),
                             .symbolic("back", "a/../own"), .symbolic("out", "../../out")]).write(to: file)
            return file
        case .jar: return fixtures.appending(path: "JAR/Signed.jar")
        case .rar: return fixtures.appending(path: "Split/Harbor.part1.rar")
        case .parts: return fixtures.appending(path: "Split/Relay.zip.001")
        case .lz4: return fixtures.appending(path: "LZ4/sample.tar.lz4")
        case .lzip: return fixtures.appending(path: "LZIP/sample.tar.lz")
        case .image: return fixtures.deletingLastPathComponent().appending(path: "Fixtures/Fixture-HFS.dmg")
        }
    }

    @Test(arguments: Sample.allCases, [true, false])
    func bothWaysGiveTheSame(_ sample: Sample, skipSystemFiles: Bool) async throws {
        let folder = try TemporaryFolder()
        defer {
            for path in TemporaryFolder.contents(of: folder.url) where path.hasSuffix("Closed") { chmod(folder.url.path + "/" + path, 0o755) }
            folder.cleanUp()
        }
        let archive = try await Self.open(try await Self.archive(sample, in: folder.url))
        // The archive's files were made just now as well.
        let start = Date(timeIntervalSinceNow: -5)
        var results: [(items: [String: String], report: ExtractReport, marked: Int, files: Int)] = []
        for isDirect in [false, true] {
            let destination = folder.url.appending(path: "to \(isDirect)")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let staged = try await Extraction.$isTestingInContainer.withValue(isDirect) {
                try await Extraction.stage(archive, selection: nil, near: destination, writesOnce: true, skipSystemFiles: skipSystemFiles) { _ in }
            }
            #expect(TemporaryFolder.contents(of: staged.folder).allSatisfy { PathParts.first(of: $0) == "Contents" })
            var report = staged.report
            #expect(report.route?.isInPlace == isDirect)
            report.route = nil
            report.removedLinks.sort { $0.path < $1.path }
            let files = TemporaryFolder.contents(of: staged.root).map { staged.root.appending(path: $0) }
            let regular = try files.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            try #require(!regular.isEmpty)
            results.append((try Self.items(in: staged.root, since: start), report, regular.count(where: Self.isMarked), regular.count))
            await staged.discard()
            #expect(TemporaryFolder.contents(of: destination).isEmpty)
        }
        for path in Set(results[0].items.keys).union(results[1].items.keys) {
            #expect(results[0].items[path] == results[1].items[path], "\(path)")
        }
        #expect(String(reflecting: results[0].report) == String(reflecting: results[1].report))
        #expect(results[0].marked == results[0].files && results[1].marked < results[1].files)
    }

    /// Whole, with a folder made for the contents, and a selection.
    @Test func whatIsAskedForLandsAtTheDestination() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "Trip.zip"), destination = folder.url.appending(path: "Here")
        try ZipFixture(entries: [.file("a.txt", "one"), .file("Docs/b.txt", "two"), .file("Docs/c.txt", "three")]).write(to: file)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let archive = try await Self.open(file)
        try await Extraction.$isTestingInContainer.withValue(true) {
            _ = try await Extraction.run(archive, selection: nil, to: destination) { _ in }
            _ = try await Extraction.run(archive, selection: [try #require(archive.entry(at: "Docs/c.txt"))], to: destination) { _ in }
        }
        #expect(TemporaryFolder.contents(of: destination) == ["Trip", "Trip/Docs", "Trip/Docs/b.txt", "Trip/Docs/c.txt", "Trip/a.txt", "c.txt"])
        #expect(try Data(contentsOf: destination.appending(path: "c.txt")) == Data("three".utf8))
    }

    @Test func nothingIsLeftOfAnExtractionThatFailed() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let sevenZip = try #require(SevenZip.bundled()), destination = folder.url.appending(path: "Here")
        let source = folder.url.appending(path: "big.bin"), file = folder.url.appending(path: "locked.zip")
        try Data((0..<12_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 7) }).write(to: source)
        try #require(try await sevenZip.run(["a", "-mx1", "-pright", file.path, source.path], password: nil).status == 0)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        var archive = try await Self.open(file)
        archive.source?.password = "wrong"
        let locked = archive
        await expectEngineFailure(.wrongPassword) {
            try await Extraction.$isTestingInContainer.withValue(true) { _ = try await Extraction.run(locked, selection: nil, to: destination) { _ in } }
        }
        #expect(TemporaryFolder.contents(of: destination).isEmpty)

        archive.source?.password = "right"
        let open = archive, started = AsyncStream<Void>.makeStream()
        let task = Task {
            try await Extraction.$isTestingInContainer.withValue(true) {
                _ = try await Extraction.run(open, selection: nil, to: destination) { _ in started.continuation.yield(()) }
            }
        }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        await expectEngineFailure(.cancelled) { try await task.value }
        #expect(TemporaryFolder.contents(of: destination).isEmpty)
    }

    @Test func onlyWhereItsTheSame() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        // macOS would mark what Stow writes in its container, and what's opened from there needs that.
        #expect(!Extraction.letsEngineIn(folder.url))
        Extraction.$isTestingInContainer.withValue(true) {
            #expect(Extraction.letsEngineIn(folder.url))
            #expect(!Extraction.letsEngineIn(URL(filePath: "/dev"))) // Another disk.
            #expect(!Extraction.letsEngineIn(folder.url.appending(path: "gone")))
        }
        let deep = folder.url.appending(path: String(repeating: "d", count: 200) + "/" + String(repeating: "e", count: 100))
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        Extraction.$isTestingInContainer.withValue(true) { #expect(!Extraction.letsEngineIn(deep)) }
    }

    @Test func filesThatShareContentsAreSeparated() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let closed = folder.url.appending(path: "Closed"), names = ["a", "b", "c"].map { closed.appending(path: $0) }
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false)
        try Data("same".utf8).write(to: names[0])
        try #require(chmod(names[0].path, 0o555) == 0 && link(names[0].path, names[1].path) == 0 && link(names[0].path, names[2].path) == 0)
        var times = [timeval(tv_sec: 1_000, tv_usec: 0), timeval(tv_sec: 1_000, tv_usec: 0)]
        try #require(utimes(names[0].path, &times) == 0 && utimes(closed.path, &times) == 0 && chmod(closed.path, 0o555) == 0)
        defer { chmod(closed.path, 0o755) }
        _ = try PathContainment.audit(staging: folder.url)
        var info = stat()
        #expect(stat(names[0].path, &info) == 0 && info.st_nlink == 3)
        _ = try PathContainment.audit(staging: folder.url, separatesHardLinks: true)
        for name in names {
            #expect(stat(name.path, &info) == 0 && info.st_nlink == 1 && info.st_mode & 0o7777 == 0o555 && info.st_mtimespec.tv_sec == 1_000)
            #expect(try Data(contentsOf: name) == Data("same".utf8))
        }
        #expect(stat(closed.path, &info) == 0 && info.st_mode & 0o7777 == 0o555 && info.st_mtimespec.tv_sec == 1_000)
        #expect(TemporaryFolder.contents(of: closed) == ["a", "b", "c"])
    }
}
