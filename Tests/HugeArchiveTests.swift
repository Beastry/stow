import Foundation
import Synchronization
import Testing
@testable import Stow

/// What keeps archives with 100,000 files and more quick. These go by the work done and by results that
/// must stay the same, not by the clock; `scripts/measure-speed.sh` takes the times.
struct HugeArchiveTests {
    // MARK: - Entries on their way from the engine

    private static let everyKind: [ListedEntry] = [
        ListedEntry(path: "Docs", isFolder: true, size: 0),
        ListedEntry(path: "", isFolder: false, size: 0),
        ListedEntry(path: "../../e\u{301}/\u{FFFD}名\r\n", isFolder: false, size: .max, packedSize: .min, isEncrypted: true),
        ListedEntry(path: "link", isFolder: false, isSymlink: true, linkTarget: "", size: 1, modified: .distantPast),
        ListedEntry(path: "old", isFolder: false, isSymlink: true, linkTarget: "Docs/a", size: 1, packedSize: 0,
                    modified: Date(timeIntervalSinceReferenceDate: 0.123_456_789), isEncrypted: true,
                    rawPath: Data([0, 0xFF, 0x5C]), hasBackslashes: true, isSizeUnknown: true),
        ListedEntry(path: "said", isFolder: false, size: 1, rawPath: Data(), hasBackslashes: false, isSizeUnknown: false),
    ]

    @Test func entriesCrossUnchanged() throws {
        #expect(PackedEntries.entries(in: PackedEntries.data(for: Self.everyKind)) == Self.everyKind)
        #expect(PackedEntries.entries(in: Data()) == [])
        // Both are written out by hand, so a new field that nobody added there shows here: it has no value yet.
        let listing = ArchiveListing(type: "7z", physicalSize: 7, entries: Self.everyKind, sentAhead: 6, startOffset: 1, tailSize: 2,
                                     volumes: 3, comment: Data([1]), recovery: ArchiveRecovery(verified: 4, damaged: ["a"]), end: .damaged,
                                     route: EngineRoute(readsClones: false, isInPlace: true, reasons: ["no clones"]))
        for one: Any in [listing, Self.everyKind[4]] {
            for field in Mirror(reflecting: one).children { #expect("\(field.value)" != "nil", "\(field.label ?? "")") }
        }
        let back = try JSONDecoder.engine.decode(ArchiveListing.self, from: JSONEncoder.engine.encode(listing))
        #expect(String(reflecting: back) == String(reflecting: listing))
        #expect(back.entries == listing.entries)
    }

    /// The engine reads hostile archives, so what it sends is checked before it's believed.
    @Test func malformedEntriesAreRefused() {
        for entry in Self.everyKind {
            let data = PackedEntries.data(for: [entry])
            for end in 1..<data.count { #expect(PackedEntries.entries(in: data.prefix(end)) == nil, "\(entry.path) cut at \(end)") }
        }
        let good = PackedEntries.data(for: Self.everyKind)
        #expect(PackedEntries.entries(in: good + [0]) == nil)
        #expect(PackedEntries.entries(in: Data([0xFF, 0xFF]) + good.dropFirst(2)) == nil, "a mark nobody knows")
        #expect(PackedEntries.entries(in: Data([0, 0, 0xFF, 0xFF, 0xFF, 0xFF]) + good) == nil, "a name longer than all there is")
    }

    @Test func talliesTellRunsApart() {
        let all = Self.everyKind
        var pieces = EntryTally()
        for entry in all { pieces.add([entry]) }
        #expect(pieces == EntryTally(all))
        #expect(EntryTally(all.dropLast()) != EntryTally(all))
        #expect(EntryTally(all.reversed()) != EntryTally(all))
        var changed = all
        changed[1].size = 1
        #expect(EntryTally(changed) != EntryTally(all))
    }

    /// What was handed over while 7-Zip listed isn't sent, packed and read a second time, and yet the
    /// listing has all of it.
    @Test(.enabled(if: SevenZip.bundled() != nil), arguments: ["tar", "zip", "7z", "tar.gz"])
    func streamedEntriesAreTheListing(kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = folder.url.appending(path: "Many." + kind)
        try await Self.pack((0..<5_000).map { "Folder \($0 / 100)/会议 \($0).txt" }, as: kind, to: archive, in: folder.url)

        let sent = Mutex<[ListedEntry]>([])
        let listing = try await ArchiveEngine.shared.list(archive) { entries in sent.withLock { $0 += entries } }
        #expect(listing.entries.count >= 5_000)
        #expect(sent.withLock { $0 } == listing.entries)
        #expect(listing.sentAhead == nil)
        let whole = try await #require(SevenZip.bundled()).list(.file(archive), streamed: false)
        #expect(listing.entries == whole.entries)
        #expect(listing.type == whole.type && listing.physicalSize == whole.physicalSize)
    }

    /// What only shows once 7-Zip is done corrects the entries that went ahead: names in an older encoding, and
    /// a TAR without its end, which is read a second time.
    @MainActor @Test(.enabled(if: SevenZip.bundled() != nil), arguments: ["tar", "tar.gz"])
    func theReplyCorrectsWhatWentAhead(kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "Many." + kind), gbk = try #require(NameEncoding.named("gbk")).encoding
        let many = (0..<5_000).map { LinkArchive.Entry.file("Folder \($0 / 100)/\($0).txt", "") }
        let named = "\u{8BBE}\u{8BA1}/\u{9879}\u{76EE}.txt"
        let sent = Mutex(0)
        func list(_ entries: [LinkArchive.Entry], hasEnd: Bool = true) async throws -> ArchiveListing {
            try LinkArchive(entries, encoding: gbk, hasEnd: hasEnd).write(to: url)
            sent.withLock { $0 = 0 }
            let listing = try await ArchiveEngine.shared.list(url) { entries in sent.withLock { $0 += entries.count } }
            #expect(sent.withLock { $0 } >= many.count)
            return listing
        }

        let listing = try await list(many + [.file(named, "new")])
        #expect(listing.entries.count == many.count + 1)
        #expect(listing.entries.last?.rawPath == named.data(using: gbk) && listing.entries.dropLast().allSatisfy { $0.rawPath == nil })
        #expect(Archive(listing: listing, url: url).entry(at: named)?.size == 3)

        let repeated = Archive(listing: try await list(many + [.file("Folder 0/7.txt", "newest")]), url: url)
        #expect(repeated.source?.hasRepeats == true && repeated.files.count == many.count)
        #expect(repeated.entry(at: "Folder 0/7.txt")?.size == 6)

        if kind == "tar" {
            // The damage 7-Zip names comes before the entries, so a file can be called that.
            let endless = try await list(many + [.file("Headers Error", "")], hasEnd: false)
            #expect(endless.end == .unmarked && endless.entries.count == many.count + 1)
        }
    }

    private static func pack(_ names: [String], as kind: String, to archive: URL, in folder: URL) async throws {
        let tar = folder.appending(path: "Source.tar")
        try StreamingListingBenchmark.tar(names).write(to: kind == "tar" ? archive : tar)
        if kind == "tar" { return }
        let sevenZip = try #require(SevenZip.bundled())
        func run(_ arguments: [String]) async throws {
            #expect(try await sevenZip.run(arguments, password: nil).status == 0)
        }
        if kind == "tar.gz" { return try await run(["a", "-tgzip", "-mx1", archive.path, tar.path]) }
        let files = folder.appending(path: "Files", directoryHint: .isDirectory)
        try await run(["x", "-o" + files.path, tar.path])
        try await run(["a", "-mx1", archive.path, files.path + "/."])
    }

    /// The text of the entries is let go once it's read: for 500,000 of them it's 150 MB.
    @Test func textOfTheEntriesIsNotKept() {
        let bytes = Data(StreamingListingTests.output.utf8)
        let stream = SevenZip.ListingStream()
        var kept = 0
        for start in stride(from: 0, to: bytes.count, by: 64) {
            let piece = bytes[start..<min(start + 64, bytes.count)]
            if stream.consume(piece) { kept += piece.count }
        }
        #expect(stream.isCut)
        #expect(kept < bytes.count / 4)
        #expect(stream.finish()?.listing.entries.count == 45)

        // What this parser doesn't read is kept whole, for the one that does.
        let other = SevenZip.ListingStream()
        let gzip = Data("--\nPath = a.gz\nType = gzip\n\n----------\nPath = a\nSize = 3\n\n".utf8)
        #expect(gzip.allSatisfy { other.consume(Data([$0])) })
        #expect(!other.isCut && other.finish() == nil)
    }

    // MARK: - Dates

    @Test func datesAreTheCalendars() {
        let calendar = Calendar(identifier: .gregorian)
        var reader = DateReader()
        func read(_ text: String) -> Date? {
            var text = text
            return text.withUTF8 { reader.date($0) }
        }
        // Every day of a year has the clocks changed on it somewhere; and leap days, and days that aren't there.
        let days = (1...12).flatMap { month in (1...31).map { (2026, month, $0) } } + [(1969, 12, 31), (1980, 1, 1), (2000, 2, 29), (2107, 12, 31)]
        for (year, month, day) in days {
            for (hour, minute, second) in [(0, 0, 0), (1, 59, 59), (2, 30, 0), (3, 0, 1), (23, 59, 59)] {
                let text = String(format: "%04d-%02d-%02d %02d:%02d:%02d", year, month, day, hour, minute, second)
                let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
                #expect(read(text) == date, "\(text)")
            }
        }
        #expect(read("2026-10-20 00:13:47.25")?.timeIntervalSince(read("2026-10-20 00:13:47")!) == 0.25)
        #expect(["", "2026-10-20", "2026-10-20 00:13", "2026/10/20 00:13:47", "2026-1a-20 00:13:47"].allSatisfy { read($0) == nil })
    }

    // MARK: - Names and folders

    /// Every selected folder used to be a walk through the whole archive: 1,300 of them kept the window
    /// from answering for 45 seconds.
    @Test func manyFoldersTakeOneLookAtTheNames() {
        let paths = (0..<60_000).map { "Folder \($0 / 20)/Part \($0 % 3)/Item \($0).txt" } 
            + ["Folder 7/._own", "Folder 7/.DS_Store", ".Trashes/a/.DS_Store", "__MACOSX/Folder 7/._own"]
        let archive = Archive(listing: ArchiveListing(type: "zip", entries: paths.map { ListedEntry(path: $0, isFolder: false, size: 1) }),
                              url: URL(filePath: "/tmp/names.zip"))
        let folders = archive.children(of: "").filter(\.isFolder)
        #expect(folders.count == 3_000)
        var names: [String] = []
        let time = ContinuousClock().measure { names = archive.storedPaths(for: folders) }
        #expect(names == paths.dropLast(3).sorted(), "what may only be named like a helper comes along, and the engine looks into it")
        // It takes a tenth of a second. One look for each folder took minutes.
        #expect(time < .seconds(15))
        let helper = archive.children(of: "", includingHelpers: true).filter { $0.path == ".Trashes" }
        #expect(archive.storedPaths(for: helper) == [".Trashes/a/.DS_Store"], "a helper picked on purpose brings what's in it")
    }

    @Test func namesOnOnePathStayTogether() {
        let entries = ["../a.txt", "a.txt", "/a.txt", "b/./c.txt", "b/d.txt"].map { ListedEntry(path: $0, isFolder: false, size: 1) }
        let archive = Archive(listing: ArchiveListing(type: "zip", entries: entries), url: URL(filePath: "/tmp/names.zip"))
        #expect(archive.source?.storedPaths["a.txt"] == ["../a.txt", "a.txt", "/a.txt"])
        #expect(archive.source?.storedPaths["b"] == nil && archive.source?.hasRepeats == false)
        #expect(archive.source?.storedPaths.shown == ["../a.txt": "a.txt", "/a.txt": "a.txt", "b/./c.txt": "b/c.txt"])
        #expect(archive.storedPaths(for: [archive.entry(at: "a.txt")!, archive.entry(at: "b")!])
                == ["../a.txt", "/a.txt", "a.txt", "b/./c.txt", "b/d.txt"])
    }

    @Test func foldersAddUpWhateverTheOrder() {
        func file(_ path: String, _ size: Int64, packed: Int64? = 1, day: Double) -> ListedEntry {
            ListedEntry(path: path, isFolder: false, size: size, packedSize: packed, modified: Date(timeIntervalSince1970: day * 86_400))
        }
        // Files of one folder apart from each other, a folder stored as a file, an empty one, a file twice.
        let entries = [file("a/b/1", 1, day: 1), file("c/2", 2, day: 9), file("a/3", 4, day: 5), file("a/b", 0, day: 2), file("a/b/4", 8, packed: nil, day: 3),
                       ListedEntry(path: "a", isFolder: true, size: 0), ListedEntry(path: "empty/", isFolder: true, size: 0),
                       file("c/2", 16, day: 8), file("a/.DS_Store", 32, day: 9), file("__MACOSX/x/._y", 64, day: 4)]
        for entries in [entries, entries.reversed().sorted { !$0.path.hasPrefix("c") && $1.path.hasPrefix("c") }] {
            let archive = Archive(listing: ArchiveListing(type: "zip", entries: entries), url: URL(filePath: "/tmp/folders.zip"))
            #expect(archive.children(of: "").map(\.path) == ["a", "c", "empty"])
            #expect(archive.children(of: "a").map(\.path) == ["a/b", "a/3"])
            #expect(archive.children(of: "a", includingHelpers: true).map(\.path) == ["a/b", "a/.DS_Store", "a/3"])
            #expect(archive.children(of: "a/b").map(\.path) == ["a/b/1", "a/b/4"])
            #expect(archive.files.map(\.path).sorted() == ["a/3", "a/b/1", "a/b/4", "c/2"])
            let a = archive.entry(at: "a"), b = archive.entry(at: "a/b")
            #expect(a?.size == 13 && a?.packedSize == nil && a?.modified == Date(timeIntervalSince1970: 5 * 86_400))
            #expect(b?.isFolder == true && b?.size == 9)
            #expect(archive.entry(at: "empty")?.isFolder == true && archive.index.hasChildren("empty", includingHelpers: true) == false)
            #expect(archive.entry(at: "__MACOSX/x")?.size == 64 && archive.entry(at: "__MACOSX/x")?.isHelper == true)
            #expect(archive.totalSize == archive.files.reduce(0) { $0 + $1.size })
        }
    }

    @Test func itemsOfTheLastFolder() {
        #expect(PathParts.isItem("a/b/c", of: "a/b"))
        for (path, folder) in [("a/b/c/d", "a/b"), ("a/bc/d", "a/b"), ("a/b", "a/b"), ("a/b/", "a/b"), ("a", ""), ("x/b/c", "a/b")] {
            #expect(!PathParts.isItem(path, of: folder), "\(path) in \(folder)")
        }
    }

    // MARK: - Packing

    @Test func windowsNamesAreJudgedAsBefore() {
        let kept = ["Console", "COM10", "COM1x.txt", "report.final.pdf", ".gitignore", "a", "nul-", "\u{7F}dead", "caf\u{E9}"]
        for name in kept { #expect(Compatibility.windowsSafeComponent(name) == name, "\(name)") }
        let changed = ["CON": "_CON", "con.txt": "_con.txt", ".aux": "_.aux", "LPT9.tar.gz": "_LPT9.tar.gz", "Name. .": "Name", "Name ": "Name",
                       "what?.txt": "what-.txt", "a\\b long": "a-b long", "tab\tbed": "tab-bed", "": "_", "...": "_"]
        for (name, safe) in changed { #expect(Compatibility.windowsSafeComponent(name) == safe, "\(name)") }
    }

    /// What was worked out before the Pack window opened is for those files and names only.
    @Test func preparedContentsAreUsedOnlyWhereTheyFit() async {
        var windows = PackOptions(), mac = PackOptions()
        windows.setAudience(.windows)
        mac.setAudience(.mac)
        let plain = PackRequest(files: ["a", "a/what?.txt", "a/.DS_Store"].map { PackFile(path: $0, size: 9, isFolder: $0 == "a") })
        var request = await plain.preparing(for: windows)
        #expect(request.prepared?.included.map(\.path) == ["a", "a/what-.txt"])
        // Other options with the same rules, and other rules.
        for var options in [windows, mac] {
            #expect(request.report(options: options) == plain.report(options: options))
            options.setCustomFormat(.sevenZip)
            #expect(request.report(options: options) == plain.report(options: options))
        }
        #expect(request.report(options: windows, overrides: ["a": "b"]).included.map(\.path) == ["b", "b/what-.txt"])
        request.files.append(PackFile(path: "a/more", size: 3))
        #expect(request.prepared == nil && request.report(options: windows).included.count == 3)
    }

    /// The Pack window keeps the last report. It must never be another one's.
    @MainActor @Test func lastReportIsMadeAnewOnceSomethingChanges() {
        let kept = LastPackReport()
        func check(_ request: PackRequest, _ options: PackOptions, password: String = "", overrides: [String: String] = [:]) {
            for _ in 0..<2 {
                #expect(kept.report(for: request, options: options, password: password, overrides: overrides)
                        == request.report(options: options, password: password, overrides: overrides))
            }
        }
        var request = PackRequest(files: ["a", "a/what?.txt", "a/.DS_Store"].map { PackFile(path: $0, size: 9, isFolder: $0 == "a") })
        var options = PackOptions()
        options.setAudience(.windows)
        check(request, options)
        check(request, options, overrides: ["a/what?.txt": "other.txt"])
        options.setAudience(.mac)
        check(request, options)
        options.setAudience(.windows)
        options.usesPassword = true
        check(request, options, password: "plain")
        check(request, options, password: "\u{5BC6}\u{7801}")
        request.files.append(PackFile(path: "a/more", size: 3))
        check(request, options)
        check(PackRequest(files: [PackFile(path: "b", size: 1)]), options)
    }

    // MARK: - Extracting

    /// The check of what an extraction wrote looks at each item once, whatever it is and wherever it is.
    @Test func theCheckOfExtractedFilesSeesEveryKind() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let root = folder.url.appending(path: "Out", directoryHint: .isDirectory), manager = FileManager.default
        let deep = "Gru\u{308}\u{DF}e/" + Array(repeating: "deep", count: 30).joined(separator: "/")
        try manager.createDirectory(at: root.appending(path: deep), withIntermediateDirectories: true)
        func mode(_ path: String) -> mode_t {
            var info = stat()
            return lstat(root.path + "/" + path, &info) == 0 ? info.st_mode & 0o7777 : 0
        }
        // As stored, and what's left of it.
        let modes: [(mode_t, mode_t)] = [(0, 0o644), (0o4000, 0o644), (0o6755, 0o755), (0o200, 0o600), (0o444, 0o444), (0o640, 0o640)]
        // `FileManager` lists no file whose name starts with "._", so those are here as well.
        let files = modes.enumerated().flatMap { index, mode in ["\(deep)/\(index)", "\(deep)/._\(index)", "._\(index)"].map { ($0, mode) } }
        for (path, (stored, _)) in files {
            try Data("x".utf8).write(to: root.appending(path: path))
            #expect(chmod(root.path + "/" + path, stored) == 0)
        }
        for pipe in ["pipe", deep + "/pipe", deep + "/._pipe"] { #expect(mkfifo(root.path + "/" + pipe, 0o644) == 0) }
        try manager.createSymbolicLink(atPath: root.path + "/._out", withDestinationPath: "../..")
        try manager.createSymbolicLink(atPath: "\(root.path)/\(deep)/out", withDestinationPath: "/usr/bin")
        // Leads to a folder inside, which isn't walked a second time.
        try manager.createSymbolicLink(atPath: root.path + "/in", withDestinationPath: deep)

        let audit = try PathContainment.audit(staging: root)
        #expect(Set(audit.removedItems) == ["pipe", deep + "/pipe", deep + "/._pipe"])
        #expect(Set(audit.removedLinks) == [RemovedLink(path: deep + "/out", target: "/usr/bin"), RemovedLink(path: "._out", target: "../..")])
        for (path, (_, kept)) in files { #expect(mode(path) == kept, "\(path)") }
        #expect(TemporaryFolder.contents(of: root).count == 1 + 30 + files.count + 1)
        #expect(try PathContainment.audit(staging: root) == PathContainment.Audit())
    }

    // MARK: - Editing

    @Test func checkingAnEditGivesItsResult() throws {
        let listing = ArchiveListing(type: "zip", entries: ["a/1", "a/2", "b"].map { ListedEntry(path: $0, isFolder: false, size: 1) })
        let edits: [EditOperation] = [.rename(from: "a/1", to: "a/3"), .delete(paths: ["b"])]
        #expect(try EditPlan.listing(after: edits, of: listing).entries.map(\.path) == ["a/3", "a/2"])
        for refused: [EditOperation] in [[.rename(from: "a/1", to: "a/2")], [.delete(paths: ["c"])], [.rename(from: "b", to: "../b")]] {
            #expect(throws: EngineError.self) { try EditPlan.listing(after: refused, of: listing) }
            #expect(throws: EngineError.self) { try EditPlan.steps(for: refused, listing: listing, format: .zip) }
        }
    }
}
