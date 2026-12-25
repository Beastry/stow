import AppKit
import Foundation
import Synchronization
import Testing
@testable import Stow

private func entry(_ path: String, size: Int64 = 1, folder: Bool = false) -> ArchiveEntry {
    ArchiveEntry(path: path, isFolder: folder, size: size, packedSize: size, modified: Date(timeIntervalSince1970: 1_800_000_000))
}

private func archive(_ paths: [String], helpers: [String] = []) -> Archive {
    Archive(name: "t.zip", format: .zip, files: paths.map { entry($0, folder: $0.hasSuffix(".app")) },
            helpers: helpers.map { ArchiveEntry(path: $0, isFolder: false, size: 1, packedSize: 1, modified: .now, isHelper: true) })
}

@Suite("Archive index")
struct ArchiveIndexTests {
    @Test func childrenAreFoldersFirstInFinderOrder() {
        let archive = archive(["File 10.txt", "File 2.txt", "b/x.txt", "A/y.txt", "file 1.txt", "Écran.png"])
        #expect(archive.children(of: "").map(\.name) == ["A", "b", "Écran.png", "file 1.txt", "File 2.txt", "File 10.txt"])
        #expect(archive.entry(at: "b")?.isFolder == true)
        #expect(archive.entry(at: "b/x.txt")?.size == 1)
        #expect(archive.files.count == 6)
    }

    @Test func helperItemsAreHiddenUnlessAskedFor() {
        let archive = archive(["Docs/a.txt"], helpers: ["Docs/.DS_Store", "__MACOSX/Docs/._a.txt"])
        #expect(archive.children(of: "Docs").map(\.name) == ["a.txt"])
        #expect(archive.children(of: "Docs", includingHelpers: true).map(\.name) == [".DS_Store", "a.txt"])
        #expect(archive.children(of: "", includingHelpers: true).map(\.name) == ["__MACOSX", "Docs"])
        #expect(archive.entry(at: "__MACOSX/Docs")?.isHelper == true)
        #expect(archive.folderTree().map(\.name) == ["Docs"])
        #expect(archive.folderTree(includingHelpers: true).map(\.name) == ["__MACOSX", "Docs"])
        #expect(archive.files.count == 1 && archive.hasHelpers)
    }

    @Test func packagesAreFilesThatCanBeOpened() throws {
        let archive = archive(["Harbor.app", "Harbor.app/Contents/Info.plist", "Docs/a.txt"])
        let app = try #require(archive.entry(at: "Harbor.app"))
        #expect(app.isPackage && !app.isNavigable && app.kind == .app)
        #expect(archive.folderTree().map(\.name) == ["Docs"])
        // Packages sort among files, after real folders.
        #expect(archive.children(of: "").map(\.name) == ["Docs", "Harbor.app"])
    }

    @Test func searchMatchesNamesAndPathsNameMatchesFirst() {
        let archive = archive(["Handoff/notes.txt", "Docs/Handoff Notes.pdf", "Docs/Budget.csv", "Résumé.pdf"])
        #expect(archive.search("handoff").map(\.path) == ["Docs/Handoff Notes.pdf", "Handoff", "Handoff/notes.txt"])
        #expect(archive.search("docs/ budget").map(\.path) == ["Docs/Budget.csv"])
        #expect(archive.search("RESUME").map(\.path) == ["Résumé.pdf"])
        #expect(archive.search("   ").isEmpty)
    }

    @Test func searchIndexBuildsInChunksAndSearchesWhatsReady() async {
        let entries = (0..<10_000).map { entry("Folder \($0 / 100)/Item \($0).txt") }
        let index = SearchIndex(total: entries.count)
        let reports = Reports()
        await index.build(entries, chunk: 2_500) { count in reports.add(count) }
        #expect(reports.values == [2_500, 5_000, 7_500, 10_000])
        #expect(index.isComplete)
        let results = await index.search("folder 42/ item 4250", includingHelpers: false)
        #expect(results.map(\.path) == ["Folder 42/Item 4250.txt"])
    }

    @Test func namesCompareLikeFinder() {
        #expect(NameOrder.order(of: ["img10", "img2"]) == [1, 0])
        #expect(NameOrder.order(of: ["B", "a"]) == [1, 0])
        #expect(NameOrder.order(of: ["f", "Écran"]) == [1, 0])
        #expect(NameOrder.order(of: ["x", "x"]) == [0, 1])
    }
}

@Suite("Legacy names")
struct LegacyNameTests {
    let gbk = NameEncoding.named("gbk")!
    let sjis = NameEncoding.named("sjis")!

    @Test func guessesTheEncodingThatReadsLikeNames() throws {
        let chinese = try #require("项目资料/会议记录.txt".data(using: gbk.encoding))
        let japanese = try #require("日本語のファイル.txt".data(using: sjis.encoding))
        #expect(NameEncoding.bestGuess(for: [chinese])?.id == "gbk")
        #expect(NameEncoding.bestGuess(for: [japanese])?.id == "sjis")
        // Automatic reads each name on its own, so archives mixing encodings still read.
        #expect(NameEncoding.decode(chinese, as: nil) == "项目资料/会议记录.txt")
        #expect(NameEncoding.decode(japanese, as: nil) == "日本語のファイル.txt")
        #expect(NameEncoding.decode(Data("plain é".utf8), as: nil) == "plain é")
    }

    /// Names as Windows, DOS and old Macs store them without the UTF-8 flag. Western names used to
    /// read as Cyrillic or Hangul ("Rщsumщ" for "Résumé") (#329). Greek and Hebrew lowercase still
    /// read as Cyrillic on their own; the encoding picker covers them.
    @Test(arguments: [
        ("cp437", "Café.txt"), ("cp437", "Résumé µm ½.txt"), ("cp437", "Übersicht Größe.doc"),
        ("cp437", "Señor García/año.txt"), ("cp437", "Ångström 2°C ±5.txt"), ("cp437", "ÉTÉ 2024/CAFÉ.TXT"),
        ("cp850", "Façade été.txt"), ("cp1252", "Crème brûlée €5.txt"), ("cp1252", "Ærø Ølstue.txt"),
        ("macroman", "Café résumé.txt"), ("cp1250", "Žluťoučký kůň.txt"), ("cp1250", "Łódź raport.txt"),
        ("cp1253", "Αναφορά.txt"), ("cp866", "Отчёт за год.txt"), ("cp866", "Отчет_v2.docx"),
        ("cp1251", "Презентация.pptx"), ("cp1251", "Звіт про роботу.docx"), ("cp1251", "Фото/IMG_001.jpg"),
        ("gbk", "2024年报告v2.docx"), ("gbk", "新建文件夹/照片.jpg"), ("big5", "專案資料/會議記錄.txt"),
        ("sjis", "表示/能力.txt"), ("cp949", "보고서 2024.hwp"), ("cp949", "PDF파일.pdf"),
        ("cp1256", "تقرير.txt"), ("cp874", "รายงาน.txt"),
    ])
    func readsEachLegacyNameInItsOwnScript(encoding: String, name: String) throws {
        let legacy = try #require(NameEncoding.named(encoding))
        let bytes = try #require(name.data(using: legacy.encoding))
        #expect(NameEncoding.decode(bytes, as: nil) == name)
    }

    /// What extracting all of `zip` leaves: path → contents.
    private func extracted(_ zip: URL, selecting path: String? = nil, in folder: URL) async throws -> [String: String] {
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let selection = try path.map { [try #require(archive.entry(at: $0))] }
        let destination = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var options = Extraction.Options()
        options.allFolder = .always
        let result = try await Extraction.run(archive, selection: selection, to: destination, options: options) { _ in }
        #expect(result.isComplete)
        let root = selection == nil ? result.placed[0] : destination
        return Dictionary(uniqueKeysWithValues: TemporaryFolder.contents(of: root).compactMap { path in
            (try? String(contentsOf: root.appending(path: path), encoding: .utf8)).map { (path, $0) }
        })
    }

    /// #38: read as UTF-8, some bytes of these names are characters macOS refuses, which failed the
    /// whole extraction, and others make two names the same but for capitals.
    @Test func gbkNamesThatUTF8ReadingBreaksComeOutRight() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "reports.zip")
        let files = ["财务报表2026.txt": "1", "业务报告/一月.txt": "2", "末.txt": "3", "抹.txt": "4", "一班/名单.txt": "5", "夜班/名单.txt": "6", "plain.txt": "7"]
        try ZipFixture(entries: files.sorted { $0.key < $1.key }.map { .legacy($0.key, encoding: gbk.encoding, $0.value) }).write(to: zip)
        #expect(try await extracted(zip, in: folder.url) == files)
        #expect(try await extracted(zip, selecting: "业务报告", in: folder.url) == ["业务报告/一月.txt": "2"])
        #expect(try await extracted(zip, selecting: "抹.txt", in: folder.url) == ["抹.txt": "4"])
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let cache = PreviewCache()
        let preview = try await cache.file(for: try #require(archive.entry(at: "财务报表2026.txt")), in: archive)
        #expect(preview.lastPathComponent == "财务报表2026.txt")
        #expect(try String(contentsOf: preview, encoding: .utf8) == "1")
    }

    /// #38: too short to tell alone, these read as Thai, as Cyrillic and as a Latin letter.
    @Test func shortNamesAreReadLikeTheArchivesOthers() throws {
        func bytes(_ name: String, _ encoding: NameEncoding) throws -> Data { try #require(name.data(using: encoding.encoding)) }
        func usual(_ names: [String], _ encoding: NameEncoding) throws -> NameEncoding? { NameEncoding.bestGuess(for: try names.map { try bytes($0, encoding) }) }
        let chinese = try usual(["会议记录.txt", "夜班.txt", "末.txt"], gbk), japanese = try usual(["日本語のファイル.txt", "ﾊﾝｶｸ.txt"], sjis)
        #expect(chinese?.id == "gbk" && japanese?.id == "sjis")
        for name in ["夜班.txt", "末.txt", "会议记录.txt"] { #expect(NameEncoding.decode(try bytes(name, gbk), as: nil, usual: chinese) == name) }
        #expect(NameEncoding.decode(try bytes("ﾊﾝｶｸ.txt", sjis), as: nil, usual: japanese) == "ﾊﾝｶｸ.txt")
        // Names from elsewhere are still told apart, UTF-8 or not.
        #expect(NameEncoding.decode(try bytes("日本語のファイル.txt", sjis), as: nil, usual: chinese) == "日本語のファイル.txt")
        #expect(NameEncoding.decode(try bytes("项目资料.txt", gbk), as: nil, usual: japanese) == "项目资料.txt")
        for name in ["说明.txt", "Café.txt", "Фото.jpg"] { #expect(NameEncoding.decode(Data(name.utf8), as: nil, usual: chinese) == name) }
        // One name that can't be GBK doesn't decide for the rest.
        #expect(NameEncoding.bestGuess(for: [try bytes("会议记录.txt", gbk), try bytes("项目资料.txt", gbk), Data([0xFF, 0x2E])])?.id == "gbk")
    }

    /// #38: what the encoding sheet shows for "Automatic" is what the archive shows and extracts.
    @Test func previewedNamesAreTheArchivesNames() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "reports.zip")
        let names = ["会议记录.txt", "夜班.txt", "项目资料.txt"]
        try ZipFixture(entries: names.map { .legacy($0, encoding: gbk.encoding, "") }).write(to: zip)
        let listing = try await ArchiveEngine.shared.list(zip)
        for chosen in [nil, gbk, NameEncoding.named("cp874")] {
            let archive = Archive(listing: listing, url: zip, nameEncoding: chosen)
            let source = try #require(archive.source)
            #expect(source.usualEncoding == gbk)
            #expect(Set(source.legacyNames.map { source.reading(of: $0, as: chosen) }) == Set(archive.files.map(\.path)))
            #expect(Set(source.legacyNames.map { source.reading(of: $0, as: nil) }) == Set(names))
        }
    }

    /// #38: ZIP asks for "/", but some Windows tools write "\\". A Mac's "\\" is part of the name.
    @Test func backslashesFromWindowsAreFolders() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "windows.zip")
        try ZipFixture(entries: [
            .windows("Report\\2026\\plan.txt", "plan"), .windows("Report\\empty\\", ""), .windows("Bericht\\Übersicht.txt", "utf8"),
            .windows("ソ\\表.txt", encoding: sjis.encoding, "sjis"), .windows("日本語\\メモ.txt", encoding: sjis.encoding, "memo"),
            .windows("..\\..\\outside.txt", "outside"), .file("mac\\name.txt", "mac"),
        ]).write(to: zip)
        let listing = try await ArchiveEngine.shared.list(zip)
        #expect(EditableFormat(listing: listing, fileName: "windows.zip") == nil)
        let archive = Archive(listing: listing, url: zip)
        #expect(archive.entry(at: "Report/empty")?.isFolder == true)
        #expect(archive.checkup.contains { $0.severity == .handled })
        let files = ["Report/2026/plan.txt": "plan", "Bericht/Übersicht.txt": "utf8", "ソ/表.txt": "sjis", "日本語/メモ.txt": "memo",
                     "outside.txt": "outside", "mac\\name.txt": "mac"]
        #expect(try await extracted(zip, in: folder.url) == files)
        #expect(try await extracted(zip, selecting: "Report", in: folder.url) == ["Report/2026/plan.txt": "plan"])
        #expect(try await extracted(zip, selecting: "ソ/表.txt", in: folder.url) == ["表.txt": "sjis"])
    }

    /// The list of files is only changed when all of it is understood.
    @Test func namesAreWrittenIntoPlainZIPsOnly() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "a.zip")
        let name = ZipNames.Name(stored: "?", raw: try #require("说明.txt".data(using: gbk.encoding)), path: "说明.txt")
        let other = ZipNames.Name(stored: "x", raw: Data([0xFF]), path: "x")
        var fixture = ZipFixture(entries: [.file("a.txt", "a"), .legacy("说明.txt", encoding: gbk.encoding, "b")])
        func write(_ names: [ZipNames.Name]) throws -> (Bool, isUnchanged: Bool) {
            try fixture.write(to: zip)
            let before = try Data(contentsOf: zip)
            return (try ZipNames.write(names, toArchiveAt: zip.path), try Data(contentsOf: zip) == before)
        }
        #expect(try write([name]) == (true, false))
        #expect(try Data(contentsOf: zip).range(of: Data("说明.txt".utf8)) != nil)
        #expect(try write([name, other]) == (false, true))
        fixture.prefix = Data(repeating: 1, count: 100)
        #expect(try write([name]) == (true, false))
        fixture.suffix = Data("more".utf8)
        #expect(try write([name]) == (false, true))
        try Data("PK".utf8).write(to: zip)
        #expect(try !ZipNames.write([name], toArchiveAt: zip.path))
    }

    @Test func readsAnArchiveWithoutTheUTF8FlagAndExtractsUnderTheShownNames() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "legacy.zip")
        try ZipFixture(entries: [
            .legacy("项目资料/会议记录.txt", encoding: gbk.encoding, "minutes"),
            .legacy("说明.txt", encoding: gbk.encoding, "readme"),
            .file("English.txt", "hi"),
        ]).write(to: zip)

        let listing = try await ArchiveEngine.shared.list(zip)
        #expect(listing.entries.filter { $0.rawPath != nil }.count == 2)
        let archive = Archive(listing: listing, url: zip)
        #expect(Set(archive.files.map(\.path)) == ["项目资料/会议记录.txt", "说明.txt", "English.txt"])
        #expect(archive.source?.legacyNames.count == 2)

        let destination = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = try await Extraction.run(archive, selection: nil, to: destination) { _ in }
        #expect(TemporaryFolder.contents(of: destination.appending(path: "legacy"))
                == ["English.txt", "说明.txt", "项目资料", "项目资料/会议记录.txt"])
        let minutes = try String(contentsOf: destination.appending(path: "legacy/项目资料/会议记录.txt"), encoding: .utf8)
        #expect(minutes == "minutes")

        // Data after the archive keeps its list of files from being changed: the files are renamed instead.
        try ZipFixture(entries: [.legacy("项目资料/会议记录.txt", encoding: gbk.encoding, "minutes")], suffix: Data("more".utf8)).write(to: zip)
        #expect(try await extracted(zip, in: folder.url) == ["项目资料/会议记录.txt": "minutes"])

        // Read another way: names change, extraction still finds the files.
        let big5 = Archive(listing: listing, url: zip, nameEncoding: NameEncoding.named("cp437"))
        #expect(big5.files.count == 3)
        #expect(!big5.files.map(\.path).contains("说明.txt"))
    }
}

@Suite("Preview cache", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct PreviewCacheTests {
    @Test func extractsOnceReadOnlyAndCleansUp() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "p.zip")
        try ZipFixture(entries: [.file("Docs/a.txt", "alpha"), .file("Docs/b.txt", "bravo"), .file("c.txt", "charlie")])
            .write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        var cache: PreviewCache? = PreviewCache()
        let root = cache!.root

        let a = try await cache!.file(for: archive.entry(at: "Docs/a.txt")!, in: archive)
        #expect(try String(contentsOf: a, encoding: .utf8) == "alpha")
        #expect(a.lastPathComponent == "a.txt")
        #expect(!FileManager.default.isWritableFile(atPath: a.path))
        #expect(cache!.cachedFile(for: archive.entry(at: "Docs/a.txt")!, in: archive) == a)

        let batch = try await cache!.files(for: [archive.entry(at: "Docs/b.txt")!, archive.entry(at: "c.txt")!], in: archive)
        #expect(Set(batch.keys) == ["Docs/b.txt", "c.txt"])
        #expect(try String(contentsOf: batch["c.txt"]!, encoding: .utf8) == "charlie")

        cache = nil
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func staysWithinItsBudget() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "p.zip")
        let text = String(repeating: "x", count: 1_000)
        try ZipFixture(entries: (0..<5).map { .file("f\($0).txt", text) }).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let cache = PreviewCache(budget: 2_500)

        var urls: [URL] = []
        for index in 0..<5 {
            urls.append(try await cache.file(for: archive.entry(at: "f\(index).txt")!, in: archive))
        }
        #expect(cache.usedBytes <= 2_500)
        #expect(!FileManager.default.fileExists(atPath: urls[0].path))
        #expect(FileManager.default.fileExists(atPath: urls[4].path))
    }

    @Test func aChangedArchiveIsNotServedFromTheCache() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "p.zip")
        try ZipFixture(entries: [.file("a.txt", "first")]).write(to: zip)
        let cache = PreviewCache()
        let first = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let key = cache.key(for: first.entry(at: "a.txt")!, in: first)

        try ZipFixture(entries: [.file("a.txt", "second, longer")]).write(to: zip)
        let second = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        #expect(cache.key(for: second.entry(at: "a.txt")!, in: second) != key)
        let url = try await cache.file(for: second.entry(at: "a.txt")!, in: second)
        #expect(try String(contentsOf: url, encoding: .utf8) == "second, longer")
    }

    /// Opening a file while its preview is being read joins that extraction, and has to hear that
    /// the file is locked as well, or it can't ask for the password.
    @Test func everyoneWaitingForALockedFileHearsWhy() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = try await lockedArchive(["secret.txt": "alpha"], in: folder.url)
        let entry = try #require(archive.entry(at: "secret.txt"))
        let cache = PreviewCache()
        let preview = Task { await Self.outcome { () async throws(EngineError) in try await cache.file(for: entry, in: archive) } }
        let opening = Task { await Self.outcome { () async throws(EngineError) in try await cache.file(for: entry, in: archive) } }
        for outcome in [await preview.value, await opening.value] {
            guard case .failure(let error) = outcome else { Issue.record("The file is locked"); continue }
            #expect(error.failure == .passwordRequired || error.failure == .wrongPassword)
        }
    }

    /// What it joined may have failed for want of the password this request has.
    @Test func aPasswordIsTriedAfterJoiningARequestWithoutOne() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = try await lockedArchive(["secret.txt": "alpha"], in: folder.url)
        let entry = try #require(archive.entry(at: "secret.txt"))
        let cache = PreviewCache()
        let preview = Task { await Self.outcome { () async throws(EngineError) in try await cache.file(for: entry, in: archive) } }
        let opening = Task {
            await Self.outcome { () async throws(EngineError) in try await cache.file(for: entry, in: archive, password: "swordfish") }
        }
        guard case .failure = await preview.value else { Issue.record("The file is locked"); return }
        #expect(try String(contentsOf: await opening.value.get(), encoding: .utf8) == "alpha")
    }

    /// Thumbnails read several files at once: one that can't be read says nothing about the others.
    @Test func aReadableFileIsNotRefusedForItsNeighbour() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "p.zip")
        try ZipFixture(entries: [.file("good.txt", "alpha"), .file("bad.txt", "bravo-damaged")]).write(to: zip)
        var bytes = try Data(contentsOf: zip)
        let payload = try #require(bytes.range(of: Data("bravo-damaged".utf8)))
        bytes[payload.lowerBound] ^= 0xFF
        try bytes.write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let good = try #require(archive.entry(at: "good.txt")), bad = try #require(archive.entry(at: "bad.txt"))
        let cache = PreviewCache()
        let thumbnails = Task { try? await cache.files(for: [good, bad], in: archive) }
        let opening = Task { await Self.outcome { () async throws(EngineError) in try await cache.file(for: good, in: archive) } }
        #expect(await thumbnails.value == nil)
        #expect(try String(contentsOf: await opening.value.get(), encoding: .utf8) == "alpha")
    }

    private static func outcome(_ read: () async throws(EngineError) -> URL) async -> Result<URL, EngineError> {
        do throws(EngineError) { return .success(try await read()) } catch { return .failure(error) }
    }

    private func lockedArchive(_ files: [String: String], in folder: URL) async throws -> Archive {
        let input = folder.appending(path: "Files"), output = folder.appending(path: "Output"), work = folder.appending(path: "Work")
        for url in [input, output, work] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        for (name, text) in files { try Data(text.utf8).write(to: input.appending(path: name)) }
        let engine = try #require(SevenZip.bundled())
        let request = CreateRequest(operationID: UUID().uuidString, archiveName: "Locked", format: .zip, password: "swordfish", verify: false)
        _ = try await engine.create(request, from: input, into: output, work: work) { _ in }
        let zip = output.appending(path: "Locked.zip")
        return Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
    }
}

@Suite("Browser navigation")
@MainActor
struct NavigationTests {
    @Test func backForwardAndUpSelectWhereYouCameFrom() {
        let model = BrowserModel(archive: archive(["A/B/c.txt", "A/d.txt", "e.txt"]))
        model.navigate(to: "A")
        model.navigate(to: "A/B")
        #expect(model.canGoBack && !model.canGoForward)
        model.goBack()
        #expect(model.folder == "A" && model.selection == ["A/B"])
        model.goBack()
        #expect(model.folder == "" && model.selection == ["A"] && !model.canGoBack)
        model.goForward()
        model.goForward()
        #expect(model.folder == "A/B")
        model.goUp()
        #expect(model.folder == "A" && model.selection == ["A/B"])
        #expect(model.pathSegments.map(\.title) == ["t.zip", "A"])
    }

    @Test func revealAndHistoryRestoreMultipleMatchesAndReadingPosition() async throws {
        let paths = (0..<6_000).map { "Matches/match-\($0).txt" }
        let model = BrowserModel(archive: archive(paths))
        model.query = "match"
        try await waitUntil { model.visibleEntries.count == paths.count + 1 }

        // The view shows the first result and takes the request for it. Until then, nobody can have scrolled.
        #expect(model.historyScrollTarget == model.visibleEntries.first?.id)
        model.historyScrollTarget = nil
        let selected: Set<ArchiveEntry.ID> = [paths[2400], paths[4800]]
        model.select(selected)
        model.recordSearchScrollAnchor(paths[4300])
        model.navigate(to: "Matches", selecting: [paths[4800]])
        #expect(!model.isSearching && model.selection == [paths[4800]])

        model.goBack()
        try await waitUntil { model.selection == selected }
        #expect(model.query == "match" && model.folder.isEmpty)
        #expect(model.visibleEntries.count == paths.count + 1)
        #expect(model.historyScrollTarget == paths[4300])

        model.goForward()
        #expect(model.folder == "Matches" && model.selection == [paths[4800]])
        #expect(!model.isSearching && model.historyScrollTarget == nil)
    }

    @Test func sameFolderRevealIsAHistoryVisitAndRestoresOnlyCurrentHits() async throws {
        let model = BrowserModel(archive: archive(["hit-a.txt", "hit-b.txt", "hit-c.txt"]))
        model.query = "hit"
        try await waitUntil { model.visibleEntries.count == 3 }

        model.select(["hit-a.txt", "hit-b.txt", "hit-c.txt"])
        model.recordSearchScrollAnchor("hit-b.txt")
        model.navigate(to: "", selecting: ["hit-a.txt"])
        #expect(model.canGoBack)
        model.editSession.rename("hit-c.txt", to: "hit-renamed.txt")
        model.editSession.delete(["hit-b.txt"])

        model.goBack()
        try await waitUntil { model.selection == ["hit-a.txt", "hit-renamed.txt"] }
        #expect(model.visibleEntries.map(\.id) == ["hit-a.txt", "hit-renamed.txt"])
        #expect(model.historyScrollTarget == nil)

        model.goForward()
        #expect(model.selection == ["hit-a.txt"])
        #expect(!model.isSearching)
    }

    @Test func rapidForwardDiscardsSearchRestoration() async throws {
        let model = BrowserModel(archive: archive(["Folder/hit.txt", "other.txt"]))
        let otherWindow = BrowserModel(archive: archive(["hit-in-other-window.txt"]))
        otherWindow.query = "hit"
        model.query = "hit"
        try await waitUntil { model.visibleEntries.map(\.id) == ["Folder/hit.txt"] }

        model.select(["Folder/hit.txt"])
        model.navigate(to: "Folder", selecting: ["Folder/hit.txt"])
        model.goBack()
        model.goForward()
        try await waitUntil { otherWindow.visibleEntries.map(\.id) == ["hit-in-other-window.txt"] }
        #expect(model.folder == "Folder" && !model.isSearching)
        #expect(model.selection == ["Folder/hit.txt"])
        #expect(model.visibleEntries.map(\.id) == ["Folder/hit.txt"])
        #expect(otherWindow.selection.isEmpty && !otherWindow.canGoBack)
    }

    @Test func gridArrowsMoveByRowsAndShiftExtends() {
        let model = BrowserModel(archive: archive((0..<10).map { "f\($0).txt" }))
        model.gridColumns = 4
        model.move(.right)
        #expect(model.selection == ["f0.txt"])
        model.move(.down)
        #expect(model.selection == ["f4.txt"])
        model.move(.right, extending: true)
        model.move(.down, extending: true)
        #expect(model.selection == Set((4...9).map { "f\($0).txt" }))
        model.move(.down)
        #expect(model.selection == ["f9.txt"]) // clamps at the end
    }

    @Test func clicksFollowFinderModifiers() {
        let model = BrowserModel(archive: archive((0..<6).map { "f\($0).txt" }))
        let entries = model.visibleEntries
        model.click(entries[1], modifiers: [])
        model.click(entries[4], modifiers: .shift)
        #expect(model.selection == Set(entries[1...4].map(\.id)))
        model.click(entries[2], modifiers: .command)
        #expect(!model.selection.contains(entries[2].id) && model.selection.count == 3)
        model.marquee([entries[0].id], base: model.selection, toggling: true)
        #expect(model.selection.contains(entries[0].id) && model.selection.count == 4)
    }

    @Test func columnViewMovesIntoAndOutOfFolders() {
        let model = BrowserModel(archive: archive(["A/B/c.txt", "A/d.txt", "e.txt"]))
        model.viewMode = .columns
        model.columnSelect(model.archive.entry(at: "A")!)
        #expect(model.folder == "A" && model.selection == ["A"])
        model.move(.right)
        #expect(model.selection == ["A/B"] && model.folder == "A/B")
        model.move(.down)
        #expect(model.selection == ["A/d.txt"] && model.folder == "A")
        model.move(.left)
        #expect(model.selection == ["A"] && model.folder == "A")
    }

    @Test func typingSelectsByName() {
        let model = BrowserModel(archive: archive(["apple.txt", "banana.txt", "blueberry.txt"]))
        model.typeSelect("b")
        model.typeSelect("l")
        #expect(model.selection == ["blueberry.txt"])
    }

    @Test func gridMetricsFindTilesUnderTheMarquee() {
        let metrics = GridMetrics(width: 4 * 128 + 3 * GridMetrics.spacing + 2 * GridMetrics.inset)
        #expect(metrics.columns == 4)
        let second = metrics.frame(of: 5) // row 1, column 1
        #expect(metrics.indices(in: second.insetBy(dx: 10, dy: 10), count: 20) == [5])
        let span = metrics.frame(of: 0).union(metrics.frame(of: 5))
        #expect(metrics.indices(in: span, count: 20) == [0, 1, 4, 5])
    }

    /// Glance's tiles are shorter than the Browser's; a tile's frame has to end where the tile does,
    /// or a drag in the gap under a row takes the row above it too.
    @Test func compactGridMetricsKeepTheGapBetweenRowsFree() {
        let metrics = GridMetrics(width: 420, density: .compact)
        let first = metrics.frame(of: 0)
        #expect(first.height == metrics.tileHeight)
        let gap = CGRect(x: first.minX, y: first.maxY + 1, width: first.width, height: metrics.spacing - 2)
        #expect(metrics.indices(in: gap, count: 12).isEmpty)
    }
}

@Suite("Nested archives and drag-out", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct NestedTests {
    @Test func opensAnArchiveInsideAndComesBackOut() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let inner = folder.url.appending(path: "inner.zip")
        try ZipFixture(entries: [.file("Deep/secret.txt", "found it")]).write(to: inner)
        let outer = folder.url.appending(path: "outer.zip")
        try ZipFixture(entries: [ZipFixture.Entry(name: "Box/inner.zip", data: try Data(contentsOf: inner), mode: 0o100644),
                                 .file("top.txt", "t")]).write(to: outer)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(outer), url: outer))

        model.navigate(to: "Box")
        model.open(model.archive.entry(at: "Box/inner.zip")!)
        try await waitUntil { model.levels.count == 2 }
        #expect(model.archive.name == "inner.zip")
        #expect(model.pathSegments.map(\.title) == ["outer.zip", "Box", "inner.zip"])
        model.navigate(to: "Deep")
        let secret = try await model.previews.file(for: model.archive.entry(at: "Deep/secret.txt")!, in: model.archive)
        #expect(try String(contentsOf: secret, encoding: .utf8) == "found it")

        model.goUp()
        model.goUp()
        #expect(model.levels.count == 1 && model.folder == "Box" && model.selection == ["Box/inner.zip"])
        model.goBack()
        #expect(model.levels.count == 2 && model.folder == "" && model.archive.name == "inner.zip")
    }

    @Test func notAnArchiveInsideSaysSo() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let outer = folder.url.appending(path: "outer.zip")
        try ZipFixture(entries: [.file("fake.zip", "not a zip")]).write(to: outer)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(outer), url: outer))
        model.openInside(model.archive.entry(at: "fake.zip")!)
        try await waitUntil { if case .failed = model.activity?.phase { true } else { false } }
        #expect(model.levels.count == 1)
    }

    @Test func passwordHookIsAskedAndRetried() async throws {
        var asked: [(String, Bool)] = []
        let hook = PasswordHook { name, retry in
            asked.append((name, retry))
            return asked.count == 1 ? "wrong" : "right"
        }
        let (value, password) = try await hook.retrying("x.7z") { password -> String in
            switch password {
            case nil: throw EngineError(.passwordRequired)
            case "wrong": throw EngineError(.wrongPassword)
            default: return "opened"
            }
        }
        #expect(value == "opened" && password == "right")
        #expect(asked.map(\.1) == [false, true])
        await expectEngineFailure(.passwordRequired) {
            _ = try await PasswordHook.none.retrying("x.7z") { _ -> Int in throw EngineError(.passwordRequired) }
        }
    }

    @Test func aDroppedPromiseExtractsIntoTheDropFolder() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "d.zip")
        try ZipFixture(entries: [.file("Docs/report.txt", "dropped")]).write(to: zip)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip))
        let drop = folder.url.appending(path: "Desktop", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)

        let provider = NSFilePromiseProvider(fileType: "public.plain-text", delegate: model.dragOut)
        provider.userInfo = "Docs/report.txt"
        #expect(model.dragOut.filePromiseProvider(provider, fileNameForType: "public.plain-text") == "report.txt")
        let error: (any Error)? = await withCheckedContinuation { continuation in
            model.dragOut.filePromiseProvider(provider, writePromiseTo: drop.appending(path: "report.txt")) {
                continuation.resume(returning: $0)
            }
        }
        #expect(error == nil)
        #expect(try String(contentsOf: drop.appending(path: "report.txt"), encoding: .utf8) == "dropped")
    }
}

@Suite("Big archives")
struct PerformanceTests {
    /// 100,000 entries in 500 folders: the shape of a big real archive. Times are printed for
    /// PARITY.md; the limits only catch regressions by an order of magnitude.
    @Test func hundredThousandEntriesStayFast() async {
        let clock = ContinuousClock()
        let listing = ArchiveListing(type: "zip", physicalSize: 1, entries: (0..<100_000).map {
            ListedEntry(path: "Folder \($0 / 200)/Item \($0 % 200).txt", isFolder: false, size: 10, packedSize: 10)
        })
        var archive: Archive!
        let build = clock.measure { archive = Archive(listing: listing, url: URL(filePath: "/tmp/big.zip")) }
        let firstChildren = clock.measure { _ = archive.children(of: "") }
        let folderChildren = clock.measure { _ = archive.children(of: "Folder 250") }
        let again = clock.measure { _ = archive.children(of: "") }
        let tree = clock.measure { _ = archive.folderTree() }
        let index = SearchIndex(total: archive.entries.count)
        let indexing = await clock.measure { await index.build(archive.entries) { _ in } }
        var hits = 0
        let search = await clock.measure { hits = await index.search("item 199.txt", includingHelpers: false).count }
        print("100k entries — model \(build), root children \(firstChildren), a folder \(folderChildren), "
              + "cached \(again), folder tree \(tree), search index \(indexing), search \(search) (\(hits) hits)")
        #expect(archive.entries.count == 100_500)
        #expect(hits == 500)
        #expect(build < .seconds(5) && again < .milliseconds(50) && search < .seconds(1))
    }
}

private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while await !condition() {
        guard ContinuousClock.now < deadline else { throw EngineError(.failed, "timed out") }
        try await Task.sleep(for: .milliseconds(20))
    }
}

private nonisolated final class Reports: Sendable {
    private let storage = Mutex<[Int]>([])
    var values: [Int] { storage.withLock { $0 } }
    func add(_ value: Int) { storage.withLock { $0.append(value) } }
}

@Suite("Tarballs", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct TarballTests {
    private func extract(_ archive: Archive, _ paths: [String]? = nil, in folder: TemporaryFolder) async throws -> (result: Extraction.Result, files: [String: String]) {
        let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let result = try await Extraction.run(archive, selection: paths?.compactMap(archive.entry(at:)), to: out) { _ in }
        let files = LinkArchive.items(in: out).filter { $0.value.hasPrefix("file ") }
        return (result, Dictionary(uniqueKeysWithValues: files.map { (($0.key as NSString).lastPathComponent, String($0.value.dropFirst(7))) }))
    }

    /// `tar -r` adds the new version of a file at the end. The browser showed that one, and extracting gave the
    /// old one its name, with the new one beside it as "a_1.txt".
    @Test(arguments: ["tar", "tar.gz"])
    func theNewestOfOneNameIsExtracted(kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a." + kind)
        let versions: [LinkArchive.Entry] = [.folder("d"), .file("d/a.txt", "old"), .file("b.txt", "b"), .folder("d"), .file("d/a.txt", "newest")]
        try LinkArchive(versions).write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(archive.source?.hasRepeats == true && archive.entry(at: "d/a.txt")?.size == 6)
        #expect(try await extract(archive, in: folder).files == ["a.txt": "newest", "b.txt": "b"])
        #expect(try await extract(archive, ["d/a.txt"], in: folder).files == ["a.txt": "newest"])

        // Replacing would lose a file here, which only a disk takes for the same.
        try LinkArchive(versions + [.file("d/A.txt", "other")]).write(to: url)
        let twins = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        #expect(try await Set(extract(twins, in: folder).files.values) == ["old", "newest", "other", "b"])
    }

    /// Both the old file and a hard link to it, or a link in its place, need the numbered names 7-Zip gives.
    @Test func onlyPlainFilesReplaceEarlierOnes() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.tar"), sevenZip = try #require(SevenZip.bundled())
        let twice: [LinkArchive.Entry] = [.file("a", "old"), .file("a", "new")]
        for (entries, expected) in [(twice, true), (twice + [.symbolic("l", "a"), .hard("h", "b"), .file("b", "")], true), ([.file("a", "old")], false),
                                    (twice + [.hard("h", "a")], false), (twice + [.symbolic("a", "b")], false), (twice + [.folder("a")], false),
                                    (twice + [.file("A", "")], false)] as [([LinkArchive.Entry], Bool)] {
            try LinkArchive(entries).write(to: url)
            let output = try await sevenZip.run(["l", "-slt", "-sccUTF-8", url.path], input: nil, password: nil).output
            #expect(SevenZip.replacesRepeats(in: output) == expected, "\(LinkArchive(entries).testDescription)")
        }
    }

    /// Some tools leave out the empty blocks at the end. `tar` reads that; Stow refused the whole archive.
    @Test func aTarWithoutItsEndOpens() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.tar"), entries: [LinkArchive.Entry] = [.file("a.txt", "alpha"), .symbolic("up/link", "../a.txt"), .file("b.txt", "bravo")]
        try LinkArchive(entries, hasEnd: false).write(to: url)
        let listing = try await ArchiveEngine.shared.list(url), archive = Archive(listing: listing, url: url)
        #expect(listing.lacksEnd == true && archive.files.map(\.path).sorted() == ["a.txt", "b.txt", "up/link"])
        #expect(archive.checkup.contains { $0.title == String(localized: "This TAR has no end mark") })
        #expect(EditableFormat(listing: listing, fileName: "a.tar") == nil)
        let (result, files) = try await extract(archive, in: folder)
        #expect(files == ["a.txt": "alpha", "b.txt": "bravo"] && result.report.removedLinks.isEmpty)
        #expect(!result.isComplete, "It could have been cut off, so the original isn't to be thrown away.")
        // Its files are there, so the results show them and don't offer to try again.
        #expect(result.incompleteTitle == String(localized: "Extracted, but files may be missing"))
        let shortfall = try #require(result.shortfall)
        #expect(shortfall.brief == result.incompleteTitle && shortfall.action == .showInFinder)
        #expect(shortfall.title == String(localized: "This TAR has no end mark"))

        // Cut off within a file, it's still damage, also when a refused link is among the errors.
        let whole = try Data(contentsOf: url)
        try whole.dropLast(300).write(to: url)
        await #expect(throws: EngineError.self) { try await ArchiveEngine.shared.list(url) }
        let out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        await #expect(throws: EngineError.self) { try await #require(SevenZip.bundled()).extract(url, into: out) { _ in } }

        try LinkArchive(entries).write(to: url)
        #expect(try await ArchiveEngine.shared.list(url).lacksEnd == nil)
    }

    /// TARs made where names weren't in UTF-8. 7-Zip keeps the bytes it can't read, so they can be read after all.
    @Test(arguments: [("gbk", "设计说明/项目文件.txt"), ("sjis", "説明書/写真の一覧.txt")], ["tar", "tar.gz"])
    func namesInOlderEncodingsAreRead(name: (encoding: String, path: String), kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a." + kind), encoding = try #require(NameEncoding.named(name.encoding))
        try LinkArchive([.file(name.path, "text"), .file("plain.txt", "plain")], encoding: encoding.encoding).write(to: url)
        let listing = try await ArchiveEngine.shared.list(url)
        #expect(listing.entries.map(\.rawPath) == [name.path.data(using: encoding.encoding), nil])
        let archive = Archive(listing: listing, url: url)
        #expect(Set(archive.files.map(\.path)) == [name.path, "plain.txt"])
        #expect(archive.source?.legacyNames.count == 1 && archive.source?.names.isEmpty == true)
        let file = (name.path as NSString).lastPathComponent
        #expect(try await extract(archive, in: folder).files == [file: "text", "plain.txt": "plain"])
        #expect(try await extract(archive, [name.path], in: folder).files == [file: "text"])
        let cache = PreviewCache() // its files go when it does
        let preview = try await cache.file(for: #require(archive.entry(at: name.path)), in: archive)
        #expect(try String(contentsOf: preview, encoding: .utf8) == "text")

        // In UTF-8 there's nothing to read again.
        try LinkArchive([.file(name.path, "text")]).write(to: url)
        #expect(try await ArchiveEngine.shared.list(url).entries.map(\.rawPath) == [nil])
    }

    /// .tar.gz and .tar.xz browse as the tar inside and extract from it, selection included.
    @Test(arguments: [("logs.tar.gz", "-czf"), ("logs.tar.xz", "-cJf"), ("logs.tbz2", "-cjf")])
    func browsesAndExtractsTheTarInside(name: String, flag: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let source = folder.url.appending(path: "src")
        try FileManager.default.createDirectory(at: source.appending(path: "Docs"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: source.appending(path: "Docs/a.txt"))
        try Data("bravo".utf8).write(to: source.appending(path: "b.md"))
        let tarball = folder.url.appending(path: name)
        let tar = try Process.run(URL(filePath: "/usr/bin/tar"),
                                  arguments: ["--no-mac-metadata", flag, tarball.path, "-C", source.path, "Docs", "b.md"])
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)

        let archive = Archive(listing: try await ArchiveEngine.shared.list(tarball), url: tarball)
        #expect(Set(archive.files.map(\.path)) == ["Docs/a.txt", "b.md"])
        let physicalSize = try #require(tarball.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(archive.packedSize == Int64(physicalSize))
        #expect(archive.files.allSatisfy { $0.packedSize == nil })
        #expect(archive.entry(at: "Docs")?.packedSize == nil)

        let out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let picked = try await Extraction.run(archive, selection: [archive.entry(at: "Docs/a.txt")!], to: out) { _ in }
        #expect(picked.placed.map(\.lastPathComponent) == ["a.txt"])
        #expect(try String(contentsOf: out.appending(path: "a.txt"), encoding: .utf8) == "alpha")

        let cache = PreviewCache()
        let preview = try await cache.file(for: archive.entry(at: "b.md")!, in: archive)
        #expect(try String(contentsOf: preview, encoding: .utf8) == "bravo")
    }

    /// #419: a cancelled 7-Zip has to end, not work on and have its result thrown away. Its own
    /// benchmark stands in for a slow archive; it takes 20 seconds or more.
    @Test(.timeLimit(.minutes(2)))
    func cancellingEndsSevenZip() async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let clock = ContinuousClock()
        let work = Task.detached { try await sevenZip.run(["b"], input: nil, password: nil) }
        try await Task.sleep(for: .seconds(1))
        let ending = await clock.measure {
            work.cancel()
            await expectEngineFailure(.cancelled) { _ = try await work.value }
        }
        #expect(ending < .seconds(10))
    }

    /// The same for the two processes a compressed tarball runs on.
    @Test(.timeLimit(.minutes(2)))
    func sigtermReachesATarballsProcesses() async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let ending = try await Task.detached {
            let null = open("/dev/null", O_RDWR)
            defer { close(null) }
            let pid = try #require(sevenZip.spawn(["b"], stdin: null, stdout: null, stderr: null))
            try await Task.sleep(for: .seconds(1))
            return ContinuousClock().measure {
                kill(pid, SIGTERM)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            }
        }.value
        #expect(ending < .seconds(10))
    }

    /// #419: 7-Zip's numbers come on the stream its errors use, so they must arrive without leaking
    /// into what a damaged tarball's failure says.
    @Test(arguments: ["-czf", "-cJf"])
    func reportsProgressAndKeepsItOutOfErrors(flag: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let source = folder.url.appending(path: "src", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        var generator = SystemRandomNumberGenerator()
        let noise = Data((0..<250_000).flatMap { _ in withUnsafeBytes(of: generator.next(), Array.init) })
        try noise.write(to: source.appending(path: "noise.bin"))
        let tarball = folder.url.appending(path: flag == "-czf" ? "noise.tar.gz" : "noise.tar.xz")
        let tar = try Process.run(URL(filePath: "/usr/bin/tar"),
                                  arguments: ["--no-mac-metadata", flag, tarball.path, "-C", source.path, "noise.bin"])
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        func extract(_ archive: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws {
            let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            _ = try await #require(SevenZip.bundled()).extract(archive, into: out, progress: progress)
        }

        let seen = Mutex<[Double]>([])
        try await extract(tarball) { fraction in seen.withLock { $0.append(fraction) } }
        // A small archive may be done before a second number; there were none at all.
        let numbers = seen.withLock { $0 }
        #expect(!numbers.isEmpty)

        let cut = folder.url.appending(path: "cut-" + tarball.lastPathComponent)
        try Data(contentsOf: tarball).prefix(1_000_000).write(to: cut)
        do {
            try await extract(cut) { _ in }
            Issue.record("A cut-off tarball extracted")
        } catch let error as EngineError {
            #expect(!"\(error)".contains("%") && !"\(error)".contains("\u{8}"), "\(error)")
        }
    }

    @Test func errorsAreReadPastErasedProgress() {
        let erased = "  0M Scan\u{8}\u{8}\u{8}   \u{8}\u{8}\u{8}  0%\u{8}\u{8}\u{8}\u{8}    \u{8}\u{8}\u{8}\u{8}ERROR: Data Error : a.tar\n 12% - a.tar\u{8}\u{8}"
        #expect(SevenZip.withoutProgress(erased) == "ERROR: Data Error : a.tar\n")
        #expect(SevenZip.withoutProgress("ERROR: CRC Failed : a.tar\nmore") == "ERROR: CRC Failed : a.tar\nmore")
        #expect(SevenZip.withoutProgress("").isEmpty)
    }

    /// #423: a changed byte or a cut-off end often leaves the tar readable, so only the
    /// decompressor knows. The archive fails as damaged instead of extracting wrong contents.
    @Test(arguments: [("-czf", "tar.gz"), ("-cJf", "tar.xz"), ("-cjf", "tar.bz2")], [Damage.changedByte, .changedEnd, .cutEnd])
    func aDamagedTarballNeverExtracts(form: (flag: String, suffix: String), damage: Damage) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (source, noise) = try Self.noise(in: folder)
        let tarball = folder.url.appending(path: "noise." + form.suffix)
        try Self.run("/usr/bin/tar", ["--no-mac-metadata", form.flag, tarball.path, "-C", source.path, "noise.bin"])
        let whole = try await Self.extract(tarball, in: folder)
        #expect(try Data(contentsOf: whole.appending(path: "noise.bin")) == noise)

        let archive = Archive(listing: try await ArchiveEngine.shared.list(tarball), url: tarball)
        try damage.apply(to: tarball)
        let out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        do {
            _ = try await Extraction.run(archive, selection: nil, to: out) { _ in }
            Issue.record("A damaged tarball extracted")
        } catch let error as EngineError {
            #expect(Failure(error, .extract, name: tarball.lastPathComponent).kind == .damaged, "\(error)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    enum Damage: CaseIterable {
        case changedByte, changedEnd, cutEnd

        func apply(to file: URL) throws {
            var bytes = try Data(contentsOf: file)
            switch self {
            case .changedByte: bytes[bytes.count / 2] ^= 0xff
            case .changedEnd: bytes[bytes.count - 5] ^= 0xff
            case .cutEnd: bytes.removeLast(6)
            }
            try bytes.write(to: file)
        }
    }

    /// Broken before its first file, a stream gives 7-Zip an empty tar and no error. Stow showed an empty
    /// archive; it's the one file it is, as when no tar can be read from it.
    @Test(arguments: [("-cjf", "tar.bz2"), ("-czf", "tar.gz")])
    func aTarballBrokenAtItsStartIsNotEmpty(form: (flag: String, suffix: String)) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (source, _) = try Self.noise(in: folder)
        let tarball = folder.url.appending(path: "noise." + form.suffix)
        try Self.run("/usr/bin/tar", ["--no-mac-metadata", form.flag, tarball.path, "-C", source.path, "noise.bin"])
        var bytes = try Data(contentsOf: tarball)
        for index in 60..<90 { bytes[index] ^= 0xff }
        try bytes.write(to: tarball)
        #expect(try await !ArchiveEngine.shared.list(tarball).entries.isEmpty)

        // One that really is empty stays so.
        let empty = folder.url.appending(path: "empty.tar")
        try Data(count: 10_240).write(to: empty)
        try Self.run(form.suffix == "tar.gz" ? "/usr/bin/gzip" : "/usr/bin/bzip2", [empty.path])
        let listing = try await ArchiveEngine.shared.list(empty.appendingPathExtension((form.suffix as NSString).pathExtension))
        #expect(listing.entries.isEmpty)
    }

    /// To a Mac's disk "ß" is "ss", so one of these was shown as the other.
    @Test func previewsOfNamesADiskTakesForOneStayApart() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "names.zip"), files = ["Straße.txt": "1", "Strasse.txt": "22", "ΛΌΓΟΣ.txt": "333", "λόγος.txt": "4444"]
        try ZipFixture(entries: files.sorted { $0.key < $1.key }.map { .file($0.key, $0.value) }).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip), cache = PreviewCache()
        let shown = try await cache.files(for: archive.files, in: archive)
        for (name, text) in files {
            let url = try #require(shown[name])
            #expect(try String(contentsOf: url, encoding: .utf8) == text, "\(name)")
        }
    }

    /// A browser that unpacks a download on the way keeps its name. These listed fine, and extracting gave nothing.
    @Test(arguments: ["tar", "zip"]) func anArchiveNamedLikeATarballIsReadAsWhatItIs(kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (source, noise) = try Self.noise(in: folder)
        let made = folder.url.appending(path: "download.tar.gz")
        try Self.run("/usr/bin/tar", ["--no-mac-metadata", "--format", kind == "tar" ? "ustar" : "zip", "-cf", made.path, "-C", source.path, "noise.bin"])
        #expect(try await ArchiveEngine.shared.list(made).entries.map(\.path) == ["noise.bin"])
        #expect(try await ArchiveEngine.shared.verify(made).type == kind)
        let out = try await Self.extract(made, in: folder)
        #expect(try Data(contentsOf: out.appending(path: "noise.bin")) == noise)
    }

    /// The same for one compressed file: `gunzip` takes it, and Stow refused to extract it.
    @Test func dataAfterACompressedFileIsNotDamage() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (source, noise) = try Self.noise(in: folder)
        try Self.run("/usr/bin/gzip", [source.appending(path: "noise.bin").path])
        let gzip = source.appending(path: "noise.bin.gz"), whole = try Data(contentsOf: gzip)
        try (whole + Data(count: 1_000)).write(to: gzip)
        #expect(try await ArchiveEngine.shared.verify(gzip).checked == 1)
        let out = try await Self.extract(gzip, in: folder)
        #expect(try Data(contentsOf: out.appending(path: "noise.bin")) == noise)

        var damaged = whole + Data(count: 1_000)
        damaged[whole.count / 2] ^= 0xff
        try damaged.write(to: gzip)
        await expectEngineFailure(.failed) { try await ArchiveEngine.shared.verify(gzip) }
        await expectEngineFailure(.failed) { _ = try await Self.extract(gzip, in: folder) }
    }

    /// Padding or a signature after the compressed stream is an error to 7-Zip, but not damage.
    @Test func dataAfterATarballsStreamIsNotDamage() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (source, noise) = try Self.noise(in: folder)
        let tarball = folder.url.appending(path: "signed.tar.gz")
        try Self.run("/usr/bin/tar", ["--no-mac-metadata", "-czf", tarball.path, "-C", source.path, "noise.bin"])
        try (Data(contentsOf: tarball) + Data("-----SIGNATURE-----\n".utf8)).write(to: tarball)
        let whole = try await Self.extract(tarball, in: folder)
        #expect(try Data(contentsOf: whole.appending(path: "noise.bin")) == noise)

        try Damage.changedByte.apply(to: tarball)
        await expectEngineFailure(.failed) { _ = try await Self.extract(tarball, in: folder) }
    }

    /// The tar's reader stops at its end marker. More than a pipe holds behind it must neither fail
    /// a good tarball nor hide the damage in another.
    @Test func dataBehindTheTarsEndIsReadToo() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (source, noise) = try Self.noise(in: folder)
        let tar = folder.url.appending(path: "long.tar")
        try Self.run("/usr/bin/tar", ["--no-mac-metadata", "-cf", tar.path, "-C", source.path, "noise.bin"])
        try (Data(contentsOf: tar) + noise + noise).write(to: tar)
        try Self.run("/usr/bin/gzip", [tar.path])
        let tarball = folder.url.appending(path: "long.tar.gz")
        let whole = try await Self.extract(tarball, in: folder)
        #expect(try Data(contentsOf: whole.appending(path: "noise.bin")) == noise)

        var bytes = try Data(contentsOf: tarball)
        bytes[bytes.count / 6] ^= 0xff // in noise.bin, which comes first
        try bytes.write(to: tarball)
        await expectEngineFailure(.failed) { _ = try await Self.extract(tarball, in: folder) }
    }

    @Test func onlyDataAfterTheEndLeavesAStreamIntact() {
        func isIntact(_ status: Int32, _ errors: String) -> Bool {
            SevenZip.isIntact(SevenZip.RunResult(status: status, output: "", errors: errors))
        }
        let after = "ERROR: There are some data after the end of the payload data : a.tar"
        #expect(isIntact(0, "") && isIntact(1, "WARNING: a.tar.gz") && isIntact(2, after + "\n"))
        #expect(!isIntact(2, "ERROR: CRC Failed : a.tar"))
        #expect(!isIntact(2, after + "\nERROR: CRC Failed : a.tar"))
        #expect(!isIntact(2, "ERROR: CRC Failed : There are some data after the end of the payload data.tar"))
        #expect(!isIntact(2, ""), "It failed without saying why")
        #expect(!isIntact(-1, ""), "Something else ended it")
    }

    /// Two megabytes nothing can compress: a changed byte in the archive is one in the file.
    private static func noise(in folder: TemporaryFolder) throws -> (source: URL, noise: Data) {
        let source = folder.url.appending(path: "src", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        var generator = SystemRandomNumberGenerator()
        let noise = Data((0..<250_000).flatMap { _ in withUnsafeBytes(of: generator.next(), Array.init) })
        try noise.write(to: source.appending(path: "noise.bin"))
        return (source, noise)
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = try Process.run(URL(filePath: tool), arguments: arguments)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private static func extract(_ archive: URL, in folder: TemporaryFolder) async throws -> URL {
        let out = folder.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        _ = try await #require(SevenZip.bundled()).extract(archive, into: out) { _ in }
        return out
    }

    @Test func aPlainGzipStaysOneFile() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let text = folder.url.appending(path: "notes.txt")
        try Data(String(repeating: "note ", count: 100).utf8).write(to: text)
        let gzip = try Process.run(URL(filePath: "/usr/bin/gzip"), arguments: ["-k", text.path])
        gzip.waitUntilExit()
        let listing = try await ArchiveEngine.shared.list(folder.url.appending(path: "notes.txt.gz"))
        #expect(listing.type == "gzip" && listing.entries.count == 1)
    }
}

@Suite("Fast listing")
struct FastListingTests {
    @Test func readsTheSameAsTheGeneralParser() throws {
        let fast = try #require(SevenZip.parseListingFast(ListingParserTests.output.replacingOccurrences(of: "Type = 7z", with: "Type = 7z")))
        let general = try #require(SevenZip.parseListing(ListingParserTests.output))
        #expect(fast.listing.entries == general.entries)
        #expect(fast.listing.type == general.type && fast.listing.physicalSize == general.physicalSize)
    }

    @Test func leavesOtherFormatsToTheGeneralParser() {
        let gzip = "--\nPath = a.gz\nType = gzip\n\n----------\nPath = a\nSize = 3\n\n"
        #expect(SevenZip.parseListingFast(gzip) == nil)
        #expect(SevenZip.parseListing(gzip)?.entries.count == 1)
    }

    @Test func flagsUnflaggedNonASCIIZipNames() throws {
        let zip = "--\nPath = a.zip\nType = zip\n\n----------\nPath = é.txt\nSize = 1\nCharacteristics = \n\n"
            + "Path = ü.txt\nSize = 1\nCharacteristics = UTF8\n\nPath = a.txt\nSize = 1\n\nPath = Icon\r\nSize = 0\n\n"
        let parsed = try #require(SevenZip.parseListingFast(zip))
        #expect(parsed.legacy == [0])
        #expect(parsed.listing.entries.map(\.path) == ["é.txt", "ü.txt", "a.txt", "Icon\r"])
    }
}
