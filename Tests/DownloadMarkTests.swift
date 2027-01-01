import CoreServices
import Foundation
import Synchronization
import Testing
@testable import Stow

/// What comes out of a download has the download's mark by the time anyone can see it, so that Gatekeeper checks an
/// app that's opened right away.
///
/// Tests can only write in Stow's container, where macOS has rules of its own: a rename leaves a mark alone, and gives
/// the sandbox's own to an item without one. In a folder someone chose, it takes the mark off. So the marks of what's
/// inside folders are looked at here, and of what stands by itself only when it got one. What people end up with is
/// for `scripts/check-release-build.py`, with a finished Stow.
@Suite("The mark of a download", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor struct DownloadMarkTests {
    /// The download a file's mark is about. macOS marks much of what Stow itself writes in its container as well,
    /// and such a mark is about no download.
    private static func download(of file: URL) -> String? {
        var value = [UInt8](repeating: 0, count: 1_024)
        let length = getxattr(file.path, Quarantine.attribute, &value, value.count, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return nil }
        let fields = String(decoding: value.prefix(length), as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
        return fields.count > 3 && !fields[3].isEmpty ? String(fields[3]) : nil
    }

    /// What in `folder` has the mark of `download`.
    private static func marked(_ download: String, in folder: URL) -> [String] {
        TemporaryFolder.contents(of: folder).filter { Self.download(of: folder.appending(path: $0)) == download }
    }

    /// What was given a mark, in that order.
    private nonisolated final class Record: Sendable {
        private let items = Mutex<[String]>([])
        func add(_ item: URL) { items.withLock { $0.append(item.path) } }
        /// Under their names in `folder`, without what was still in a staging folder there.
        func inside(_ folder: URL) -> [String] {
            items.withLock { $0 }.compactMap { PathParts.path(of: $0, inside: folder.path) }.filter { !$0.hasPrefix(".stow-staging-") }
        }
        var count: Int { items.withLock { $0.count } }
    }

    private struct Bench {
        let folder: TemporaryFolder
        let archive: Archive
        let download: String
        /// Where it's extracted to.
        let here: URL
        let record = Record()

        init(_ entries: [ZipFixture.Entry] = DownloadMarkTests.entries) async throws {
            folder = try TemporaryFolder()
            here = folder.url.appending(path: "Here", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: here, withIntermediateDirectories: false)
            var file = folder.url.appending(path: "Trip.zip")
            try ZipFixture(entries: entries).write(to: file)
            var values = URLResourceValues()
            values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                                           "LSQuarantineEventIdentifier": UUID().uuidString]
            try file.setResourceValues(values)
            download = try #require(DownloadMarkTests.download(of: file))
            archive = Archive(listing: try await ArchiveEngine.shared.list(file), url: file)
        }

        func write(_ paths: String...) throws {
            for path in paths {
                let file = here.appending(path: path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("mine".utf8).write(to: file)
            }
        }

        /// Everything, or `names` side by side. The engine writes the files, so they have no mark of any kind until
        /// Stow does something with them.
        func extract(_ names: [String]? = nil, resolve: @escaping Placement.Resolver = Placement.keepBoth) async throws {
            let selection = try names?.map { try #require(archive.entry(at: $0)) }
            try await recording {
                _ = try await Extraction.run(archive, selection: selection, to: here, options: .init(resolve: resolve)) { _ in }
            }
        }

        func recording<T>(_ work: () async throws -> T) async throws -> T {
            try await Extraction.$isTestingInContainer.withValue(true) {
                try await Quarantine.$didMark.withValue({ [record] in record.add($0) }) { try await work() }
            }
        }

        var marked: [String] { DownloadMarkTests.marked(download, in: here) }
    }

    fileprivate static let entries: [ZipFixture.Entry] = [
        .file("a.txt", "one"), .file("Docs/b.txt", "two"), .file("Docs/Deep/c.txt", "three"), .file("Docs/Tool.app/Contents/Info.plist", "<plist/>"),
        .file("Kit.app/Contents/Info.plist", "<plist/>"), .file("z.txt", "last")
    ]

    @Test func aFolderHasItsMarksBeforeItArrives() async throws {
        let bench = try await Bench()
        defer { bench.folder.cleanUp() }
        try bench.write("Trip/mine.txt")
        // Files and bundles, not folders and not what's inside a bundle.
        let expected = ["Docs/Deep/c.txt", "Docs/Tool.app", "Docs/b.txt", "Kit.app", "a.txt", "z.txt"]
        var staged: [[String]] = []
        try await bench.extract { conflict in
            staged.append(Self.marked(bench.download, in: conflict.incoming))
            return .keepBoth
        }
        #expect(staged == [expected])
        #expect(bench.marked == expected.map { "Trip 2/" + $0 })
        // Each of them once: a mark takes a tenth of a millisecond.
        #expect(bench.record.count == expected.count)
    }

    /// Not once everything is there: with thousands of files side by side, that's a second later.
    @Test func whatStandsByItselfIsMarkedBeforeTheNextOneArrives() async throws {
        let bench = try await Bench()
        defer { bench.folder.cleanUp() }
        try bench.write("z.txt")
        var there: [[String]] = []
        try await bench.extract(["a.txt", "Kit.app", "Docs", "z.txt"]) { _ in
            there = [bench.record.inside(bench.here), bench.marked]
            return .keepBoth
        }
        let inside = ["Docs/Deep/c.txt", "Docs/Tool.app", "Docs/b.txt"]
        #expect(there == [["a.txt", "Kit.app"], inside])
        #expect(bench.record.inside(bench.here) == ["a.txt", "Kit.app", "z 2.txt"])
        #expect(bench.marked == inside)
        #expect(bench.record.count == 6)
    }

    @Test func whatWasInAMergedFolderStaysUnmarked() async throws {
        let bench = try await Bench()
        defer { bench.folder.cleanUp() }
        try bench.write("Trip/mine.txt", "Trip/Docs/theirs.txt", "Trip/a.txt")
        var there: [String] = []
        try await bench.extract { conflict in
            guard !conflict.canMerge else { return .merge }
            there = bench.record.inside(bench.here)
            return .keepBoth
        }
        // Renamed one by one here, so each gets its mark again; "Deep" comes with its own.
        #expect(there == ["Trip/Docs/Tool.app", "Trip/Docs/b.txt", "Trip/Kit.app"])
        #expect(bench.record.inside(bench.here) == there + ["Trip/a 2.txt", "Trip/z.txt"])
        #expect(bench.marked == ["Trip/Docs/Deep/c.txt", "Trip/Docs/Tool.app", "Trip/Docs/b.txt", "Trip/Kit.app", "Trip/a 2.txt", "Trip/z.txt"])
    }

    @Test func stoppingWhileFilesAreMarkedLeavesNothing() async throws {
        let bench = try await Bench(), marked = Record()
        defer { bench.folder.cleanUp() }
        await expectEngineFailure(.cancelled) {
            try await Task {
                try await Extraction.$isTestingInContainer.withValue(true) {
                    try await Quarantine.$didMark.withValue({ file in
                        marked.add(file)
                        withUnsafeCurrentTask { $0?.cancel() }
                    }) { _ = try await Extraction.run(bench.archive, selection: nil, to: bench.here) { _ in } }
                }
            }.value
        }
        #expect(marked.count == 1)
        #expect(TemporaryFolder.contents(of: bench.here).isEmpty)
    }

    /// Undoing leaves alone what has changed since it was published, and a mark is a change.
    @Test func stoppingLaterTakesBackWhatIsMarked() async throws {
        let bench = try await Bench()
        defer { bench.folder.cleanUp() }
        try bench.write("z.txt")
        await expectEngineFailure(.cancelled) {
            try await bench.extract(["a.txt", "Kit.app", "Docs", "z.txt"]) { _ throws(EngineError) in
                #expect(bench.record.count == 5)
                throw EngineError(.cancelled)
            }
        }
        #expect(TemporaryFolder.contents(of: bench.here) == ["z.txt"])
    }

    @Test func withoutAMarkOnTheArchiveThereIsNone() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let inner = folder.url.appending(path: "Inner.zip")
        try ZipFixture(entries: Self.entries).write(to: inner)
        let bench = try await Bench([.init(name: "Inner.zip", data: try Data(contentsOf: inner), mode: 0o100644)])
        defer { bench.folder.cleanUp() }
        // Only what the engine wrote has no mark of any kind here, so the archive comes out of another one.
        try await bench.recording {
            let staged = try await Extraction.stage(bench.archive, selection: nil, near: bench.folder.url, writesOnce: true) { _ in }
            let file = staged.root.appending(path: "Inner.zip")
            try #require(!Quarantine.isQuarantined(file))
            let archive = Archive(listing: try await ArchiveEngine.shared.list(file), url: file)
            for selection in [nil, [try #require(archive.entry(at: "a.txt")), try #require(archive.entry(at: "Kit.app"))]] {
                _ = try await Extraction.run(archive, selection: selection, to: bench.here) { _ in }
            }
            await staged.discard()
        }
        #expect(bench.record.count == 0)
        let inside = ["Docs/Deep/c.txt", "Docs/Tool.app", "Docs/b.txt", "Kit.app", "a.txt", "z.txt"].map { bench.here.appending(path: "Inner/" + $0) }
        #expect(inside.allSatisfy(Extraction.exists))
        #expect(inside.filter(Quarantine.isQuarantined).isEmpty)
        #expect(TemporaryFolder.contents(of: bench.here).filter { Self.download(of: bench.here.appending(path: $0)) != nil }.isEmpty)
    }

    enum Way: CaseIterable { case renamed, nameTakenFirst, copied }

    /// Some disks can't rename without replacing something. There an item's name is taken first, or it's copied, and a
    /// copy brings along the mark that was put on the item in staging.
    @Test(arguments: Way.allCases)
    func everyWayToPublishBringsTheMark(_ way: Way) async throws {
        let bench = try await Bench()
        defer { bench.folder.cleanUp() }
        try await bench.recording {
            // macOS puts its own mark on a copy made here, and no other in its place. The files Stow writes have the same.
            let staged = try await Extraction.stage(bench.archive, selection: nil, near: bench.here, writesOnce: way != .copied) { _ in }
            let items = ["a.txt", "Docs", "Kit.app"].map { (staged.root.appending(path: $0), $0) }
            let mark = await Quarantine.mark(of: bench.archive.source?.url)
            try await mark?.put(inside: items.map(\.0))
            let result = try await Placement.place(items, in: bench.here, publicationOptions: .init(
                forceCopy: way == .copied, forceReservation: way == .nameTakenFirst, mark: mark))
            #expect(result.usedCopyFallback == (way == .copied))
            #expect(bench.record.inside(way == .copied ? staged.root : bench.here).suffix(2) == ["a.txt", "Kit.app"])
            await staged.discard()
        }
        #expect(bench.record.count == 5)
        #expect(bench.marked == (way == .copied ? [] : ["Docs/Deep/c.txt", "Docs/Tool.app", "Docs/b.txt"]))
        #expect(["a.txt", "Docs/b.txt", "Kit.app"].allSatisfy { Quarantine.isQuarantined(bench.here.appending(path: $0)) })
    }

    /// What's dragged to Finder.
    @Test(arguments: ["a.txt", "Docs", "Kit.app"])
    func aPromisedItemBringsTheMark(_ name: String) async throws {
        let bench = try await Bench()
        defer { bench.folder.cleanUp() }
        try await bench.recording {
            let staged = try await Extraction.stage(bench.archive, selection: nil, near: bench.here, writesOnce: true) { _ in }
            try await Extraction.publishPromise(staged.root.appending(path: name), to: bench.here.appending(path: name),
                                                mark: await Quarantine.mark(of: bench.archive.source?.url))
            await staged.discard()
        }
        #expect(bench.record.inside(bench.here) == (name == "Docs" ? [] : [name]))
        #expect(bench.marked == (name == "Docs" ? ["Docs/Deep/c.txt", "Docs/Tool.app", "Docs/b.txt"] : []))
    }

    /// The same where Stow may only write the item itself: it's prepared elsewhere, and gets the mark once it's there.
    @Test(arguments: ["a.txt", "Docs", "Kit.app"])
    func anItemPromisedToAFolderOutOfReachGetsTheMark(_ name: String) async throws {
        let bench = try await Bench()
        defer { bench.folder.cleanUp() }
        let elsewhere = bench.folder.url.appending(path: "Elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try await bench.recording {
            let staged = try await Extraction.stage(bench.archive, selection: nil, near: elsewhere) { _ in }
            try await Extraction.publishPromise(staged.root.appending(path: name), to: bench.here.appending(path: name),
                                                mark: await Quarantine.mark(of: bench.archive.source?.url))
            await staged.discard()
        }
        #expect(bench.record.inside(bench.here).sorted() == (name == "Docs" ? ["Docs/Deep/c.txt", "Docs/Tool.app", "Docs/b.txt"] : [name]))
    }
}
