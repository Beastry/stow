import AppKit
import SwiftUI
import Testing
@testable import Stow

private func listed(_ paths: [String], isEncrypted: Bool = false) -> Archive {
    Archive(listing: ArchiveListing(type: "zip", entries: paths.map {
        ListedEntry(path: $0, isFolder: $0.hasSuffix("/"), size: 10, packedSize: 10)
    }), url: URL(filePath: "/tmp/BrowsingFaults-\(UUID().uuidString).zip"))
}

@Suite("Browsing faults", .serialized)
@MainActor
struct BrowsingFaultTests {
    private func wait(_ seconds: Double = 5, _ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    // MARK: Search

    /// The first look can find nothing: names are still being read, or the archives inside. What it finds
    /// next still starts at the top. The files stayed where the folder was scrolled to if a slow Mac drew
    /// both at once, without "No Results" in between.
    @Test func resultsThatComeLaterStartAtTheirTop() async throws {
        let model = BrowserModel(archive: listed((0..<50).map { "a\($0).txt" } + ["inner 1.zip", "inner 2.zip"]))
        var read: CheckedContinuation<[ArchiveEntry], any Error>?
        func found(_ names: [String]) throws {
            let waiting = try #require(read)
            read = nil
            waiting.resume(returning: names.map { ArchiveEntry(path: $0, isFolder: false, size: 1, packedSize: 1, modified: .now) })
        }
        model.nestedLoader = { _, _ in try await withCheckedThrowingContinuation { read = $0 } }
        model.query = "hidden"
        try await wait { read != nil && model.visibleEntries.isEmpty }
        #expect(model.historyScrollTarget == nil)
        try found(["hidden 1.txt", "hidden 2.txt"])
        try await wait { read != nil && model.visibleEntries.count == 2 }
        #expect(model.historyScrollTarget != nil && model.historyScrollTarget == model.visibleEntries.first?.id)
        // The view has done it. More results don't pull it back up.
        model.historyScrollTarget = nil
        try found(["hidden 3.txt"])
        try await wait { model.visibleEntries.count == 3 }
        #expect(model.historyScrollTarget == nil)
    }

    // MARK: Columns

    @Test func columnsArrowsLeaveAnEmptyFolder() {
        let model = BrowserModel(archive: listed(["A/", "B/x.txt", "c.txt"]))
        model.viewMode = .columns
        model.columnSelect(model.archive.entry(at: "A")!)
        #expect(model.folder == "A" && model.visibleEntries.isEmpty)
        model.move(.down)
        #expect(model.selection == ["B"])
    }

    @Test func columnsShiftArrowsExtend() {
        let model = BrowserModel(archive: listed(["a.txt", "b.txt", "c.txt"]))
        model.viewMode = .columns
        model.move(.down)
        model.move(.down, extending: true)
        #expect(model.selection == ["a.txt", "b.txt"])
    }

    @Test func gridArrowsStopAtTheFirstAndLastRow() {
        let model = BrowserModel(archive: listed((0..<10).map { "f\($0).txt" }))
        model.viewMode = .grid
        model.gridColumns = 4
        model.select(["f2.txt"])
        model.move(.up)
        #expect(model.selection == ["f2.txt"])
        model.select(["f8.txt"])
        model.move(.down)
        #expect(model.selection == ["f8.txt"])
        model.select(["f7.txt"])
        model.move(.down)
        #expect(model.selection == ["f9.txt"])
    }

    // MARK: Quick Look's keys

    private func quickLookKey(_ code: UInt16, _ model: BrowserModel) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                                  isARepeat: false, keyCode: code))
        #expect(model.quickLook.previewPanel(nil, handle: event))
        model.quickLook.close()
    }

    @Test func quickLookArrowsFollowGlancesOwnView() throws {
        let model = BrowserModel(archive: listed((0..<12).map { "f\($0).txt" }))
        model.viewMode = .grid
        model.gridColumns = 4
        model.isInGlance = true
        model.glanceViewMode = .list
        model.select(["f0.txt"])
        try quickLookKey(125, model)
        #expect(model.selection == ["f1.txt"])
        model.viewMode = .list
        model.glanceViewMode = .icons
        model.select(["f0.txt"])
        try quickLookKey(125, model)
        #expect(model.selection == ["f4.txt"])
    }

    @Test func quickLookArrowsKeepASearchInColumns() async throws {
        let model = BrowserModel(archive: listed(["Docs/hit a.txt", "hit b.txt", "Other/hit c.txt", "no.txt"]))
        model.viewMode = .columns
        model.query = "hit"
        try await wait { model.visibleEntries.count == 3 }
        model.select([model.visibleEntries[0].id])
        try quickLookKey(125, model)
        #expect(model.query == "hit")
        #expect(model.selection == [model.visibleEntries.dropFirst().first?.id].compactMap { $0 }.reduce(into: []) { $0.insert($1) })
    }

    /// 600 files took 13 GB: a waiting page with a full-size icon was drawn for each, then every file
    /// was extracted.
    @Test func quickLookReadsABigSelectionAsItIsLookedAt() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Many.zip")
        try ZipFixture(entries: (0..<40).map { .file("f\($0).txt", "text \($0)") }).write(to: zip)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip))
        defer { model.isClosed = true }
        model.selectAll()
        model.quickLook.reload()
        #expect(model.quickLook.entries.map(\.entry.name) == model.visibleEntries.map(\.name))
        #expect(model.quickLook.entries.count { $0.url != nil } == QuickLookController.ahead)
        try await wait(20) { model.quickLook.entries.count { !$0.isPending } == QuickLookController.ahead }
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.quickLook.entries.count { !$0.isPending } == QuickLookController.ahead)
        // The panel comes to one further on: it has a page at once, then its file.
        let page = try #require(model.quickLook.item(at: 30))
        #expect(page.url?.pathExtension == "html")
        #expect(try Data(contentsOf: #require(page.url)).count < 200_000)
        try await wait(20) { model.quickLook.entries[30].isPending == false && page.url?.pathExtension == "txt" }
        #expect(try String(contentsOf: #require(model.quickLook.item(at: 30)?.url), encoding: .utf8) == "text 30")
        // One whose file has made room is read again.
        try FileManager.default.removeItem(at: #require(model.quickLook.entries[30].url))
        #expect(model.quickLook.item(at: 30)?.isPending == true)
        try await wait(20) { !model.quickLook.entries[30].isPending }
        model.quickLook.close()
    }

    // MARK: While the listing comes in

    @Test func clearingASearchWhileListingBringsTheFilesBack() {
        let first = listed(["a.txt", "b.txt"])
        let model = BrowserModel(archive: first, isListing: true)
        model.query = "a"
        model.applyListing(listed(["a.txt", "b.txt", "c.txt"]), complete: false)
        model.query = ""
        #expect(model.visibleEntries.map(\.path) == ["a.txt", "b.txt", "c.txt"])
    }

    @Test func aSearchWhileListingShowsNothingYet() {
        let model = BrowserModel(archive: listed(["a.txt", "b.txt"]), isListing: true)
        model.query = "a"
        #expect(model.visibleEntries.isEmpty)
    }

    @Test func backSurvivesTheEndOfTheListing() {
        let model = BrowserModel(archive: listed(["A/B/c.txt", "d.txt"]), isListing: true)
        model.navigate(to: "A")
        model.navigate(to: "A/B")
        model.goBack()
        model.applyListing(listed(["A/B/c.txt", "d.txt", "e.txt"]), complete: true)
        #expect(model.folder == "A" && model.canGoBack && model.canGoForward)
        model.goBack()
        #expect(model.folder == "" && model.selection == ["A"])
        model.goForward()
        model.goForward()
        #expect(model.folder == "A/B")
        #expect(model.archive.files.count == 3)
    }

    // MARK: Renaming

    @Test func goingElsewhereFinishesARename() throws {
        let model = BrowserModel(archive: listed(["A/a.txt", "A/b.txt", "c.txt"]))
        model.navigate(to: "A")
        model.beginRename(try #require(model.archive.entry(at: "A/a.txt")))
        try #require(model.renamingPath != nil)
        model.renameText = "z.txt"
        model.goUp()
        #expect(model.renamingPath == nil)
        #expect(model.archive.entry(at: "A/z.txt") != nil)
        #expect(model.folder == "" && model.selection == ["A"])
    }

    /// Closing the folder a renamed file is in dropped what was typed. What else is selected stays so.
    @Test(arguments: [["c.txt"], ["A/a.txt"], []])
    func closingItsFolderFinishesARename(selected: Set<String>) throws {
        let model = BrowserModel(archive: listed(["A/a.txt", "A/b.txt", "c.txt"]))
        model.viewMode = .list
        let folder = try #require(model.archive.entry(at: "A"))
        model.setOpenInPlace(true, [folder])
        model.select(selected)
        model.beginRename(try #require(model.archive.entry(at: "A/a.txt")))
        model.renameText = "z.txt"
        model.setOpenInPlace(false, [folder])
        #expect(model.renamingPath == nil && model.archive.entry(at: "A/z.txt") != nil)
        #expect(!model.isOpenInPlace(folder) && model.selection == (selected == ["c.txt"] ? ["c.txt"] : ["A"]))
    }

    @Test func searchingFinishesARename() async throws {
        let model = BrowserModel(archive: listed(["a.txt", "b.txt"]))
        model.beginRename(try #require(model.archive.entry(at: "a.txt")))
        try #require(model.renamingPath != nil)
        model.renameText = "z.txt"
        model.query = "b"
        try await wait { model.visibleEntries.map(\.path) == ["b.txt"] }
        #expect(model.renamingPath == nil)
        #expect(model.archive.entry(at: "z.txt") != nil)
    }

    // MARK: Names

    @Test func aNameBeginningWithACombiningMarkKeepsItsFolder() {
        for name in ["\u{301}accent.txt", "\u{200D}joiner.txt", "\u{FE0F}variation.txt"] {
            let archive = listed(["Folder/\(name)", "Folder/plain.txt"])
            #expect(archive.children(of: "").map(\.path) == ["Folder"], "\(name.unicodeScalars.map(\.value))")
            #expect(archive.children(of: "Folder").count == 2)
            #expect(archive.entry(at: "Folder/\(name)")?.name == name)
            #expect(SearchIndex.key(archive.entry(at: "Folder/\(name)") ?? archive.entries[0]).name.contains(".txt"))
        }
    }

    @Test func aPathIsInsideItsFolder() {
        #expect(ArchiveEntry.path(of: "a/b/c", inside: "a") == "b/c" && ArchiveEntry.path(of: "x", inside: "") == "x")
        #expect(ArchiveEntry.path(of: "a", inside: "a") == nil && ArchiveEntry.path(of: "ab/c", inside: "a") == nil
                && ArchiveEntry.path(of: "", inside: "") == nil)
        // One folder, its accent stored two ways.
        #expect(ArchiveEntry.path(of: "\u{E9}/e\u{301}/a", inside: "e\u{301}/\u{E9}") == "a")
    }

    @Test func aFileAndAFolderOfOneNameAreOneRow() {
        let archive = listed(["a", "a/b.txt", "c.txt"])
        #expect(archive.children(of: "").map(\.path) == ["a", "c.txt"])
        #expect(archive.entry(at: "a")?.isFolder == true)
        #expect(archive.files.map(\.path).sorted() == ["a/b.txt", "c.txt"])
        #expect(archive.checkup.contains { $0.title == String(localized: "A file has the same name as a folder") })
        // An empty file is how some tools store a folder.
        let marker = Archive(listing: ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "a", isFolder: false, size: 0), ListedEntry(path: "a/b.txt", isFolder: false, size: 1),
        ]), url: URL(filePath: "/tmp/marker.zip"))
        #expect(marker.children(of: "").map(\.path) == ["a"])
        #expect(!marker.checkup.contains { $0.title == String(localized: "A file has the same name as a folder") })
    }

    @Test func namesSortAsInFinder() {
        let names = ["_draft.txt", "(1).txt", "1 one.txt", "a.txt", "B.txt", "Ärger.txt", "z.txt", "~tmp.txt", "{x}.txt", "[y].txt",
                     "!important.txt", "#1.txt", "-dash.txt", ".hidden", "10.txt", "2.txt", "02.txt", "北京.txt", "上海.txt", "広島.txt",
                     "Привет.txt", "あ.txt", "ア.txt", "한글.txt", "ñu.txt", "naïve.txt", "file.txt", "file 2.txt", "file-2.txt", "file_2.txt",
                     "file (2).txt", "File10.txt", "file2.txt", "émile.txt", "€.txt", "🎉 party.txt", "＃full.txt", "ｆull.txt", "x.tar.gz", "x-1.tar.gz"]
        let finder = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        #expect(NameOrder.order(of: names).map { names[$0] } == finder)
        // A long list is ordered another way, to the same end.
        let many = names + (0..<120).map { "file \($0 * 7).txt" } + ["file 007.txt", "file 7000000000000000000000.txt", "FILE 14.txt",
                   "Straße 2.txt", "strasse 10.txt", "e\u{301}te\u{301}.txt", "été 2.txt", "Ære 2.txt", "aere 10.txt", "a\u{200D}b.txt", "１０ full.txt", "項目 2.txt", "項目 10.txt"]
        #expect(NameOrder.order(of: many).map { many[$0] } == many.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        #expect(NameOrder.order(ofPaths: ["b/a.txt", "a 2/x.txt", "a/File 10.txt", "a/File 2.txt", "a", "a-b/c.txt"])
            == [4, 3, 2, 1, 5, 0])
    }

    @Test func searchFindsNamesHoweverTheyAreStored() async {
        let names = ["한글 문서.txt".decomposedStringWithCanonicalMapping, "ガイド.txt".decomposedStringWithCanonicalMapping,
                     "Résumé.txt".decomposedStringWithCanonicalMapping, "Straße.txt", "İstanbul.txt", "ＦＵＬＬ.txt", "Ελλάδα.txt", "नमस्ते.txt", "ไทยแลนด์.txt", "👩‍🚀 crew.txt"]
        let archive = listed(names)
        let index = SearchIndex(total: archive.entries.count)
        await index.build(archive.entries) { _ in }
        for query in ["한글", "ガイド", "resume", "résumé", "strasse", "straße", "istanbul", "full", "ελλαδα", "नमस्ते", "नम", "ไทย", "👩‍🚀", "crew"] {
            let hits = await index.search(query, includingHelpers: false)
            #expect(hits.count == 1, "\(query)")
        }
    }

    // MARK: Previews

    @Test func linesFromWindowsAreLines() throws {
        let markdown = String(RichPreviewView.markdown("# Title\r\n\r\n- one\r\n- two\r\nend").characters)
        #expect(markdown == "Title\n\n•  one\n•  two\nend")
    }

    @Test func textPreviewsReadOldEncodingsAndCutUTF16() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let gbk = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let text = "会议记录\r\n项目资料：请在周五之前把文件发给我，谢谢。\r\n"
        let file = folder.url.appending(path: "gbk.txt")
        try #require((text as NSString).data(using: gbk)).write(to: file)
        #expect(PreviewService.textPrefix(file)?.contains("会议记录") == true)

        let wide = folder.url.appending(path: "utf16.txt")
        try #require(("a" + String(repeating: "😀", count: 5_000)).data(using: .utf16)).write(to: wide)
        #expect(PreviewService.textPrefix(wide)?.hasPrefix("a😀") == true)
    }

    @Test func twoNamesThatDifferInCaseShowTheirOwnContents() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Case.zip")
        try ZipFixture(entries: [.file("Docs/Readme.txt", "first"), .file("Docs/README.txt", "SECOND"), .file("Docs/other.txt", "other")]).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        #expect(archive.children(of: "Docs").count == 3)
        let entries = archive.children(of: "Docs")
        let cache = PreviewCache()
        let files = try await cache.files(for: entries, in: archive)
        for (path, text) in [("Docs/Readme.txt", "first"), ("Docs/README.txt", "SECOND"), ("Docs/other.txt", "other")] {
            let shown = files[path].flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            #expect(shown == text)
        }
        let alone = PreviewCache()
        for (path, text) in [("Docs/Readme.txt", "first"), ("Docs/README.txt", "SECOND")] {
            let url = try await alone.file(for: #require(archive.entry(at: path)), in: archive)
            #expect(try String(contentsOf: url, encoding: .utf8) == text)
        }
    }

    @Test(arguments: ["png", "jpg", "heic", "svg", "pdf", "docx", "ttf", "mp3", "wav", "mp4", "mov", "txt", "json", "csv", "plist", "rtf", "md"])
    func aBrokenFileSaysSo(ext: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        var bytes = Data((0..<4_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        bytes[0] = 0
        let file = folder.url.appending(path: "broken.\(ext)")
        try bytes.write(to: file)
        let start = ContinuousClock.now
        let preview = await PreviewService.read(file, kind: EntryKind.infer(fromName: file.lastPathComponent))
        let took = ContinuousClock.now - start
        // Only a hang would take this long; a busy machine took over 3 s.
        #expect(took < .seconds(20))
        switch preview {
        case .image, .font, .table: Issue.record("Nonsense shown as \(preview)")
        default: break
        }
    }

    /// bzip2 and some others don't say how big a file is, and Details called such a file empty.
    @Test func aFileOfUnknownSizePreviews() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "notes.txt.bz2")
        try #require(Data(base64Encoded: "QlpoOTFBWSZTWVJI0u4AAAbZgAAQQAAQAB9n2BAgADFNMjExMQoeoyNGTaiDj6hUikvhvEKGpNzIOz8XckU4UJBSSNLu")).write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        let entry = try #require(archive.files.first)
        let preview = await PreviewService().richPreview(for: entry, in: archive)
        guard case .text(let text, _) = preview else { Issue.record("no text"); return }
        #expect(text.hasPrefix("hello from bzip2"))
    }

    // MARK: Clicks while renaming

    @Test(arguments: [false, true]) func aClickElsewhereFinishesARename(inColumns: Bool) throws {
        let model = BrowserModel(archive: listed(["a.txt", "b.txt", "c.txt", "D/d.txt"]))
        model.viewMode = inColumns ? .columns : .grid
        func rename(_ path: String, to name: String) throws -> ArchiveEntry {
            let entry = try #require(model.archive.entry(at: path))
            model.select([path])
            model.beginRename(entry)
            model.renameText = name
            return entry
        }
        // In the name itself: that only moves the cursor.
        let a = try rename("a.txt", to: "a2.txt")
        #expect(!model.clickFile(a, inName: true, inColumns: inColumns) && model.renamingPath == "a.txt")
        // Beside the files, then beside the name, on the same file.
        #expect(model.clickEmptySpace(inColumn: inColumns ? "" : nil))
        #expect(model.renamingPath == nil && model.selection == ["a2.txt"])
        let again = try rename("a2.txt", to: "a3.txt")
        #expect(model.clickFile(again, inColumns: inColumns) && model.selection == ["a3.txt"])
        // Another file is selected; a name that's taken keeps its field.
        _ = try rename("a3.txt", to: "a4.txt")
        #expect(model.clickFile(try #require(model.archive.entry(at: "c.txt")), inColumns: inColumns))
        #expect(model.selection == ["c.txt"] && model.archive.entry(at: "a4.txt") != nil)
        _ = try rename("a4.txt", to: "b.txt")
        #expect(!model.clickEmptySpace() && model.renamingPath == "a4.txt" && model.selection == ["a4.txt"])
        model.editSession.message = nil
        model.renamingPath = nil
        // With no rename, empty space selects nothing.
        #expect(model.clickEmptySpace() && model.selection.isEmpty)
        // Going somewhere else finishes it too.
        _ = try rename("a4.txt", to: "a5.txt")
        model.navigate(to: "D")
        #expect(model.folder == "D" && model.renamingPath == nil && model.archive.entry(at: "a5.txt") != nil)
    }

    // MARK: Files' menus and results

    @Test func aMenuOnOneOfSeveralSelectedFilesWorksOnAll() {
        let model = BrowserModel(archive: listed(["A/a.txt", "b.txt", "c.txt", "d.txt"]))
        model.select(["b.txt", "c.txt"])
        let b = model.archive.entry(at: "b.txt")!, d = model.archive.entry(at: "d.txt")!
        #expect(model.menuEntries(for: b).map(\.path) == ["b.txt", "c.txt"])
        #expect(model.menuEntries(for: d).map(\.path) == ["d.txt"])
        model.select(["A", "A/a.txt"])
        #expect(model.menuEntries(for: model.archive.entry(at: "A/a.txt")!).map(\.path) == ["A"])
    }

    // MARK: An archive that changes under an open window

    /// Back, Forward and the selection after the archive was changed on disk and read again.
    @Test func backAndForwardAfterAReload() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Changing.zip")
        try ZipFixture(entries: [.file("A/B/one.txt", "1"), .file("A/two.txt", "2"), .file("three.txt", "3")]).write(to: zip)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip))
        defer { model.isClosed = true }
        model.navigate(to: "A")
        model.navigate(to: "A/B")
        model.goBack()
        try ZipFixture(entries: [.file("A/two.txt", "2"), .file("three.txt", "3"), .file("four.txt", "4")]).write(to: zip)
        #expect(await model.reloadArchive())
        #expect(model.folder == "A" && model.archive.files.count == 3)
        model.goForward()
        #expect(model.folder == "A")
        model.goBack()
        model.goBack()
        #expect(model.folder == "" && !model.canGoBack)
        #expect(model.visibleEntries.map(\.path) == ["A", "four.txt", "three.txt"])
    }

    @Test(arguments: ["delete", "rename"]) func anArchiveThatGoesAwayKeepsWhatWasRead(how: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Going.zip")
        try ZipFixture(entries: [.file("a.txt", "first"), .file("b.txt", "second")]).write(to: zip)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip))
        defer { model.isClosed = true }
        let a = try #require(model.archive.entry(at: "a.txt"))
        _ = try await model.previews.file(for: a, in: model.archive)
        let findings = model.archive.checkup.map(\.title)
        if how == "delete" { try FileManager.default.removeItem(at: zip) }
        else { try FileManager.default.moveItem(at: zip, to: folder.url.appending(path: "Gone.zip")) }
        try await wait { how == "delete" ? model.missingArchiveName != nil : model.archive.name == "Gone.zip" }
        #expect(model.archive.files.count == 2)
        #expect(Set(model.archive.checkup.map(\.title)).isSubset(of: findings))
        let now = try #require(model.archive.entry(at: "a.txt"))
        #expect(now.modified == a.modified)
        let b = try #require(model.archive.entry(at: "b.txt"))
        // Renamed, it's read under its new name.
        guard how == "delete" else {
            let file = try await model.previews.file(for: b, in: model.archive)
            #expect(try String(contentsOf: file, encoding: .utf8) == "second")
            return
        }
        do {
            _ = try await model.previews.file(for: b, in: model.archive)
            Issue.record("read a file from an archive that isn't there")
        } catch { #expect(error.failure == .fileGone) }
    }

    /// Two windows on one archive share nothing but the file.
    @Test func twoWindowsOnOneArchive() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Shared.zip")
        try ZipFixture(entries: [.file("A/a.txt", "one"), .file("b.txt", "two")]).write(to: zip)
        let listing = try await ArchiveEngine.shared.list(zip)
        let first = BrowserModel(archive: Archive(listing: listing, url: zip)), second = BrowserModel(archive: Archive(listing: listing, url: zip))
        defer { first.isClosed = true; second.isClosed = true }
        first.navigate(to: "A")
        first.query = "a"
        second.beginRename(try #require(second.archive.entry(at: "b.txt")))
        second.renameText = "z.txt"
        second.commitRename()
        #expect(second.archive.entry(at: "z.txt") != nil && first.archive.entry(at: "b.txt") != nil && !first.editSession.isEdited)
        async let one = first.previews.file(for: #require(first.archive.entry(at: "b.txt")), in: first.archive)
        async let two = second.previews.file(for: #require(second.archive.entry(at: "z.txt")), in: second.archive)
        let (a, b) = try await (one, two)
        #expect(a != b)
        #expect(try String(contentsOf: a, encoding: .utf8) == "two" && String(contentsOf: b, encoding: .utf8) == "two")
    }

    // MARK: Speed

    /// Details, Actions, the menus and Quick Look all ask what's selected. Each answer was looked up
    /// and sorted again, half a second every time with 100,000 files.
    @Test func whatIsSelectedIsWorkedOutOnce() {
        let model = BrowserModel(archive: listed((0..<50_000).map { "Item \($0) ü.txt" }))
        model.selectAll()
        let clock = ContinuousClock()
        let first = clock.measure { #expect(model.selectedEntries.count == 50_000) }
        let more = clock.measure { for _ in 0..<10 { _ = model.selectedEntries.count + model.actionEntries.count } }
        #expect(more < first)
        // And again once the selection changes, or the archive does.
        model.select(["Item 7 ü.txt"])
        #expect(model.selectedEntries.map(\.path) == ["Item 7 ü.txt"])
        model.beginRename(model.selectedEntries[0])
        model.renameText = "Seven.txt"
        #expect(model.finishRename())
        #expect(model.selectedEntries.map(\.path) == ["Seven.txt"] && model.actionEntries.map(\.path) == ["Seven.txt"])
        model.editSession.revert()
        #expect(model.selectedEntries.allSatisfy { model.archive.entry(at: $0.path) != nil })
    }
}
