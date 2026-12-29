import AppKit
import SwiftUI
import Testing
@testable import Stow

@Suite("Thumbnail request lifetime")
@MainActor
struct ThumbnailLoadTests {
    @Test func aStalledGeneratorStopsAtTheDeadline() async {
        var cancelled = 0
        let load = ThumbnailLoad(generate: { _ in }, cancel: { cancelled += 1 })
        let start = ContinuousClock.now
        let image = await load.image(timeout: .milliseconds(30))
        #expect(image == nil)
        #expect(cancelled == 1)
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func cancellationFinishesWithoutWaitingForTheGenerator() async {
        var callback: (@Sendable (NSImage?) -> Void)?
        var cancelled = 0
        let load = ThumbnailLoad(generate: { callback = $0 }, cancel: { cancelled += 1 })
        let task = Task { await load.image(timeout: .seconds(30)) }
        while callback == nil { await Task.yield() }
        task.cancel()
        #expect(await task.value == nil)
        #expect(cancelled == 1)
        // A provider can finish after cancellation; the continuation must not resume twice.
        callback?(NSImage(size: NSSize(width: 1, height: 1)))
        await Task.yield()
        #expect(cancelled == 1)
    }

    @Test func aCompletedRequestKeepsItsImage() async {
        let expected = NSImage(size: NSSize(width: 1, height: 1))
        var cancelled = 0
        let load = ThumbnailLoad(generate: { $0(expected) }, cancel: { cancelled += 1 })
        #expect(await load.image() === expected)
        #expect(cancelled == 0)
    }

    @Test func cancellationBeforeStartingDoesNotLaunchTheGenerator() async {
        var generated = false
        let load = ThumbnailLoad(generate: { _ in generated = true }, cancel: {})
        let task = Task { await load.image() }
        task.cancel()
        #expect(await task.value == nil)
        #expect(!generated)
    }
}

@Suite("Quick Look preview")
struct QuickLookPreviewTests {
    private func archive(_ paths: [(String, Int64)], checkup: [CheckupFinding] = []) -> Archive {
        let files = paths.map {
            ArchiveEntry(path: $0.0, isFolder: false, size: $0.1, packedSize: $0.1 / 2, modified: .now)
        }
        return Archive(name: "t.zip", format: .zip, files: files, checkup: checkup)
    }

    @Test func rowsAreDepthFirstFoldersFirst() {
        let model = ArchivePreviewModel(archive: archive([
            ("b.txt", 1), ("Docs/z.txt", 2), ("Docs/Sub/a.txt", 3), ("a.txt", 4),
        ]))
        #expect(model.visible(expanded: []).rows.map(\.id) == ["Docs", "a.txt", "b.txt"])
        let visible = model.visible(expanded: ["Docs", "Docs/Sub"])
        #expect(visible.rows.map(\.id) == ["Docs", "Docs/Sub", "Docs/Sub/a.txt", "Docs/z.txt", "a.txt", "b.txt"])
        #expect(visible.rows.map(\.depth) == [0, 1, 2, 1, 0, 0])
        #expect(model.fileCount == 4)
        #expect(model.folderCount == 2)
        #expect(visible.hiddenRowCount == 0)
    }

    @Test func hugeArchivesAreCapped() {
        let model = ArchivePreviewModel(archive: archive((0..<50).map { ("f\($0).txt", 1) }), rowLimit: 10)
        #expect(model.visible(expanded: []).rows.count == 10)
        #expect(model.visible(expanded: []).hiddenRowCount == 40)
    }

    @Test func collapsingRestoresOtherRootsAtTheBudgetBoundary() {
        // #390: reserve the later root while A/B/C is expanded, and truncate inside A.
        let archive = archive([("A/B/C/one", 1), ("A/B/C/two", 1), ("z.txt", 1)])
        let expanded: Set<String> = ["A", "A/B", "A/B/C"]
        let model = ArchivePreviewModel(archive: archive, rowLimit: 2)
        let open = model.visible(expanded: expanded)
        #expect(open.rows.map(\.id) == ["A", "z.txt"])
        #expect(open.rows.map(\.depth) == [0, 0])
        #expect(open.hiddenRowCount == 4)
        let closed = model.visible(expanded: ["A/B", "A/B/C"])
        #expect(closed.rows.map(\.id) == ["A", "z.txt"])
        #expect(closed.hiddenRowCount == 0)

        let wider = ArchivePreviewModel(archive: archive, rowLimit: 4)
        let truncated = wider.visible(expanded: expanded)
        #expect(truncated.rows.map(\.id) == ["A", "A/B", "A/B/C", "z.txt"])
        #expect(truncated.rows.map(\.depth) == [0, 1, 2, 0])
        #expect(truncated.hiddenRowCount == 2)
        #expect(wider.visible(expanded: []).rows.map(\.id) == ["A", "z.txt"])
    }

    @Test func deepExpansionKeepsLaterRootSiblingsVisible() {
        let expanded: Set<String> = ["Deep", "Deep/level1", "Deep/level1/level2", "Deep/level1/level2/level3"]
        let model = ArchivePreviewModel(archive: deepArchive(), rowLimit: 9)
        let open = model.visible(expanded: expanded)
        #expect(open.rows.map(\.id) == [
            "Deep", "Deep/level1", "Deep/level1/level2", "Deep/level1/level2/level3",
            "Deep/level1/level2/level3/file-00.txt",
            "Empty", "Wide", "Readme.txt", "zz-root-last.txt",
        ])
        #expect(open.rows.first { $0.id == "Empty" }?.hasChildren == false)
        #expect(open.rows.first { $0.id == "Wide" }?.hasChildren == true)
        #expect(open.hiddenRowCount == 11)
        #expect(model.fileCount == 18)

        let collapsed = model.visible(expanded: [])
        #expect(collapsed.rows.map(\.id) == ["Deep", "Empty", "Wide", "Readme.txt", "zz-root-last.txt"])
        #expect(collapsed.hiddenRowCount == 0)
        #expect(model.fileCount == 18)

        let oneMore = ArchivePreviewModel(archive: deepArchive(), rowLimit: 10)
        let more = oneMore.visible(expanded: expanded)
        #expect(more.rows.map(\.id).contains("Deep/level1/level2/level3/file-01.txt"))
        #expect(more.rows.map(\.id).last == "zz-root-last.txt")
        #expect(more.hiddenRowCount == 10)
    }

    @Test func expandedWideFolderStaysVisibleBesideDeep() {
        let expanded: Set<String> = ["Deep", "Deep/level1", "Deep/level1/level2", "Deep/level1/level2/level3", "Wide"]
        let model = ArchivePreviewModel(archive: deepArchive(), rowLimit: 14)
        let visible = model.visible(expanded: expanded)
        #expect(visible.rows.map(\.id) == [
            "Deep", "Deep/level1", "Deep/level1/level2", "Deep/level1/level2/level3",
            "Deep/level1/level2/level3/file-00.txt", "Deep/level1/level2/level3/file-01.txt",
            "Empty", "Wide",
            "Wide/folder-00", "Wide/folder-01", "Wide/folder-02", "Wide/folder-03",
            "Readme.txt", "zz-root-last.txt",
        ])
        #expect(visible.hiddenRowCount == 10)
        let closedDeep = model.visible(expanded: ["Wide"])
        #expect(closedDeep.rows.map(\.id).contains("Deep"))
        #expect(closedDeep.rows.map(\.id).contains("Wide/folder-03"))
        #expect(closedDeep.rows.map(\.id).last == "zz-root-last.txt")
        #expect(closedDeep.hiddenRowCount == 0)
    }

    @Test func truncationStaysInsideTheExpandedFolder() {
        let paths: [(String, Int64)] = (0..<10).map { ("Box/deep/file-\(String(format: "%02d", $0)).txt", 1) }
            + [("Box/later.txt", 1), ("root.txt", 1)]
        let model = ArchivePreviewModel(archive: archive(paths), rowLimit: 5)
        let open = model.visible(expanded: ["Box", "Box/deep"])
        #expect(open.rows.map(\.id) == ["Box", "Box/deep", "Box/deep/file-00.txt", "Box/later.txt", "root.txt"])
        #expect(open.hiddenRowCount == 9)
        let closed = model.visible(expanded: ["Box"])
        #expect(closed.rows.map(\.id) == ["Box", "Box/deep", "Box/later.txt", "root.txt"])
        #expect(closed.hiddenRowCount == 0)
    }

    @Test func laterExpandedFolderKeepsTheRowsAnEarlierFolderWouldHaveTaken() {
        let paths: [(String, Int64)] = (0..<6).map { ("A/a-\(String(format: "%02d", $0)).txt", 1) }
            + (0..<6).map { ("B/b-\(String(format: "%02d", $0)).txt", 1) }
        let archive = archive(paths)
        let open = ArchivePreviewModel(archive: archive, rowLimit: 5).visible(expanded: ["A", "B"])
        #expect(open.rows.map(\.id) == ["A", "B", "B/b-00.txt", "B/b-01.txt", "B/b-02.txt"])
        #expect(open.hiddenRowCount == 9)
        let closed = ArchivePreviewModel(archive: archive, rowLimit: 5).visible(expanded: ["B"])
        #expect(closed.rows.map(\.id) == ["A", "B", "B/b-00.txt", "B/b-01.txt", "B/b-02.txt"])
        #expect(closed.hiddenRowCount == 3)
    }

    @Test func deepArchiveAtTheProductionCapKeepsLaterRoots() {
        // #390's archive: 1,842 files and 46 folders. With the deep chain open, the 1,500-row cap
        // leaves 308 files inside level3 unlisted and keeps Empty, Wide, and the root files on screen.
        func file(_ path: String) -> ArchiveEntry {
            ArchiveEntry(path: path, isFolder: false, size: 1, packedSize: 0, modified: .now)
        }
        var entries = (0..<1_800).map { file("Deep/level1/level2/level3/file-\(String(format: "%04d", $0)).txt") }
        entries += (0..<40).map { file("Wide/s-\(String(format: "%02d", $0))/x.txt") }
        entries.append(file("Readme.txt"))
        entries.append(file("zz-root-last.txt"))
        entries.append(ArchiveEntry(path: "Empty", isFolder: true, size: 0, packedSize: 0, modified: .now))
        let model = ArchivePreviewModel(archive: Archive(name: "Deep.zip", format: .zip, files: entries))
        #expect(model.fileCount == 1_842)
        #expect(model.folderCount == 46)
        let visible = model.visible(expanded: [
            "Deep", "Deep/level1", "Deep/level1/level2", "Deep/level1/level2/level3",
        ])
        #expect(visible.rows.count == ArchivePreviewModel.rowLimit)
        #expect(visible.hiddenRowCount == 308)
        let roots = visible.rows.map(\.id).filter {
            $0 == "Deep" || $0 == "Empty" || $0 == "Wide" || $0 == "Readme.txt" || $0 == "zz-root-last.txt"
        }
        #expect(roots == ["Deep", "Empty", "Wide", "Readme.txt", "zz-root-last.txt"])
    }

    /// Deep chain, an empty folder, a wide folder, and two root files — the shape of the #390 report.
    private func deepArchive() -> Archive {
        func file(_ path: String) -> ArchiveEntry {
            ArchiveEntry(path: path, isFolder: false, size: 1, packedSize: 0, modified: .now)
        }
        let deep = (0..<12).map { file("Deep/level1/level2/level3/file-\(String(format: "%02d", $0)).txt") }
        let wide = (0..<4).map { file("Wide/folder-\(String(format: "%02d", $0))/note.txt") }
        let entries = deep + wide + [file("Readme.txt"), file("zz-root-last.txt"),
                                      ArchiveEntry(path: "Empty", isFolder: true, size: 0, packedSize: 0, modified: .now)]
        return Archive(name: "Deep.zip", format: .zip, files: entries)
    }

    @Test func headlinePrefersCautionThenHandled() {
        let fine = CheckupFinding(severity: .fine, title: "fine", detail: "")
        let handled = CheckupFinding(severity: .handled, title: "handled", detail: "")
        let caution = CheckupFinding(severity: .caution, title: "caution", detail: "")
        #expect(ArchivePreviewModel.headline(of: [fine, handled, caution])?.title == "caution")
        #expect(ArchivePreviewModel.headline(of: [fine, handled])?.title == "handled")
        #expect(ArchivePreviewModel.headline(of: []) == nil)
        #expect(ArchivePreviewModel.headline(of: [fine]) == nil)
    }

    @Test func packedSummaryDoesNotClaimSavingsWhenTheArchiveGrew() {
        #expect(ArchivePreviewModel.packedSummary(packed: 120, total: 100) == "120 bytes packed")
        #expect(ArchivePreviewModel.packedSummary(packed: 100, total: 100) == "100 bytes packed")
        #expect(ArchivePreviewModel.packedSummary(packed: 50, total: 100) == "50 bytes packed · 50% smaller")
    }

    @Test func slowListingFallsBackInTime() async throws {
        let start = ContinuousClock.now
        let content = try await ArchivePreviewLoader.load(URL(filePath: "/nonexistent/big.tar.xz"), timeout: .milliseconds(100)) { _ in
            try await Task.sleep(for: .seconds(30))
            throw EngineError(.failed)
        }
        #expect(ContinuousClock.now - start < .seconds(2))
        guard case .fallback(let fallback) = content else { Issue.record("expected a fallback"); return }
        #expect(fallback.reason == .tooSlow)
        #expect(fallback.format == .tarXz)
    }

    /// The list can come back in time and still be too long to sort before people give up on it.
    @Test func aHugeListingFallsBackInTimeToo() async throws {
        let entries = (0..<400_000).map { ListedEntry(path: "Folder \($0 % 500)/File \($0).txt", isFolder: false, size: 1) }
        let start = ContinuousClock.now
        let content = try await ArchivePreviewLoader.load(URL(filePath: "/nonexistent/many.zip"), timeout: .milliseconds(200)) { _ in
            ArchiveListing(type: "zip", entries: entries)
        }
        #expect(ContinuousClock.now - start < .seconds(1), "\(ContinuousClock.now - start)")
        guard case .fallback(let fallback) = content else { Issue.record("expected a fallback"); return }
        #expect(fallback.reason == .tooSlow)
    }

    @Test func switchingArchivesReleasesAStalledPreviewAtCancellation() async throws {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        // The old provider ignores cancellation until its external operation delivers a reply.
        let provider = Task {
            for await _ in release.stream { break }
            return ArchiveListing(type: "zip", entries: [.init(path: "old.txt", isFolder: false, size: 7)])
        }
        defer { release.continuation.finish() }
        let old = Task {
            try await ArchivePreviewLoader.load(URL(filePath: "/old.zip"), timeout: .seconds(4)) { _ in
                started.continuation.finish()
                return await provider.value
            }
        }
        for await _ in started.stream {}
        let start = ContinuousClock.now
        old.cancel()

        let next = try await ArchivePreviewLoader.load(URL(filePath: "/next.zip")) { _ in
            ArchiveListing(type: "zip", entries: [.init(path: "Empty", isFolder: true, size: 0)])
        }
        guard case .listed(let model) = next else { Issue.record("Expected the new archive"); return }
        let rows = model.visible(expanded: ["Empty"]).rows
        #expect(rows.map(\.id) == ["Empty"])
        #expect(rows.first?.isFolder == true && rows.first?.hasChildren == false)
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(ContinuousClock.now - start < .seconds(2))
        release.continuation.finish()
        _ = await provider.value
    }

    /// A folder zipped in Finder, or a disk image: the preview was the folder's one line.
    @Test func aLoneFolderIsOpen() {
        func opened(_ paths: [String]) -> [String] {
            let model = ArchivePreviewModel(archive: Archive(name: "x.zip", format: .zip, files: paths.map {
                ArchiveEntry(path: $0, isFolder: false, size: 1, packedSize: 1, modified: .distantPast)
            }))
            return model.visible(expanded: model.opened).rows.map(\.id)
        }
        #expect(opened(["Trip/a.jpg", "Trip/Day 1/b.jpg"]) == ["Trip", "Trip/Day 1", "Trip/a.jpg"])
        #expect(opened(["Trip/Photos/a.jpg", "Trip/Photos/b.jpg"]) == ["Trip", "Trip/Photos", "Trip/Photos/a.jpg", "Trip/Photos/b.jpg"])
        #expect(opened(["Trip/a.jpg", "notes.txt"]) == ["Trip", "notes.txt"])
        #expect(opened(["Stow.app/Contents/Info.plist"]) == ["Stow.app"], "an app is one thing")
        #expect(opened([(0..<40).map { "\($0)" }.joined(separator: "/")]).count == 13)
    }

    /// A header over nothing looks like a preview that failed.
    @Test func anEmptyArchiveSaysSo() throws {
        let model = ArchivePreviewModel(archive: Archive(name: "Empty.zip", format: .zip, files: []))
        let host = NSHostingView(rootView: ArchivePreview(content: .listed(model)))
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        var colors = Set<NSColor>()
        for y in stride(from: image.pixelsHigh / 4, to: image.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: image.pixelsWide, by: 2) { colors.insert(try #require(image.colorAt(x: x, y: y))) }
        }
        #expect(colors.count > 4, "nothing under the header")
    }

    @Test func encryptedNamesFallBack() async throws {
        let content = try await ArchivePreviewLoader.load(URL(filePath: "/x/secret.7z")) { _ in
            throw EngineError(.passwordRequired)
        }
        guard case .fallback(let fallback) = content else { Issue.record("expected a fallback"); return }
        #expect(fallback.reason == .encrypted)
    }

    /// macOS lets a preview open nothing, so the engine opens Stow, the one it's part of.
    @Test func theEngineFindsTheStowItIsIn() {
        let stow = URL(filePath: "/Applications/My Apps.app stuff/Stow.app", directoryHint: .isDirectory)
        let engine = stow.appending(path: EngineContract.bundlePath)
        #expect(EngineContract.app(around: engine)?.path == stow.path)
        #expect(EngineContract.app(around: URL(filePath: "/tmp/StowEngine.xpc")) == nil)
    }

    /// The button says so then. Up to 0.1.27 it did nothing at all, and nobody was told.
    @Test func anArchiveThatCannotBeOpenedIsAnAnswer() async throws {
        let gone = FileManager.default.temporaryDirectory.appending(path: "gone-\(UUID().uuidString).zip")
        await #expect(throws: EngineError.self) { try await ArchiveEngine.shared.openInStow(gone) }
    }

    @Test func realArchiveListsThroughTheEngine() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "t.zip")
        try ZipFixture(entries: [.file("Docs/a.txt", "hi"), .file("b.txt", "yo")]).write(to: zip)
        let content = try await ArchivePreviewLoader.load(zip) { try await ArchiveEngine.shared.list($0) }
        guard case .listed(let model) = content else { Issue.record("expected a listing, got \(content)"); return }
        #expect(model.visible(expanded: ["Docs"]).rows.map(\.id) == ["Docs", "Docs/a.txt", "b.txt"])
        #expect(model.headline == nil)
    }

    @Test(arguments: [("logs.tar.xz", "logs.tar"), ("a.tgz", "a.tar"), ("notes.txt.gz", "notes.txt"), ("x.bz2", "x")])
    func compressedStreamsGetTheirInnerName(archive: String, inner: String) {
        #expect(SevenZip.innerName(of: archive) == inner)
    }

    @Test func unnamedStreamIsListedUnderItsInnerName() throws {
        let output = """
        --
        Path = logs.tar.xz
        Type = xz
        Physical Size = 552

        ----------
        Size = 12288
        Packed Size = 552

        """
        let listing = try #require(SevenZip.parseListing(output))
        #expect(listing.entries.map(\.path) == ["logs.tar"])
        #expect(listing.entries.first?.size == 12288)
    }
}

@Suite("Registered file types")
struct RegisteredTypesTests {
    private func plist(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private var app: Bundle {
        // The test host is Stow.app.
        Bundle.main
    }

    @Test func documentTypesCoverTheCatalog() throws {
        let types = try #require(app.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]])
        let declared = Set(types.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] })
        #expect(declared == Set(ArchiveTypes.all.map(\.id)))
        let alternate = types.first { $0["LSHandlerRank"] as? String == "Alternate" }?["LSItemContentTypes"] as? [String]
        #expect(Set(alternate ?? []) == Set(ArchiveTypes.all.filter { !$0.suggested }.map(\.id)))
    }

    @Test func ownTypesAreImportedWithTheirExtensions() throws {
        let imported = try #require(app.infoDictionary?["UTImportedTypeDeclarations"] as? [[String: Any]])
        var byID: [String: [String]] = [:]
        for declaration in imported {
            let tags = declaration["UTTypeTagSpecification"] as? [String: Any]
            byID[declaration["UTTypeIdentifier"] as? String ?? ""] = tags?["public.filename-extension"] as? [String]
        }
        for type in ArchiveTypes.all where !type.isSystemDeclared {
            #expect(byID[type.id] == type.extensions, "\(type.id)")
        }
        #expect(Set(byID.keys) == Set(ArchiveTypes.all.filter { !$0.isSystemDeclared }.map(\.id)))
    }

    @Test func quickLookPreviewsEveryType() throws {
        let appex = try #require(app.builtInPlugInsURL?.appending(path: "StowQuickLook.appex/Contents/Info.plist"))
        let info = try plist(appex)
        let attributes = (info["NSExtension"] as? [String: Any])?["NSExtensionAttributes"] as? [String: Any]
        let supported = attributes?["QLSupportedContentTypes"] as? [String] ?? []
        #expect(Set(supported) == Set(ArchiveTypes.all.map(\.id)))
    }

    @Test func everyExtensionResolvesToItsType() {
        for type in ArchiveTypes.all {
            for ext in type.extensions {
                #expect(ArchiveTypes.type(forFileName: "x.\(ext)")?.id == type.id, "\(ext)")
            }
        }
        #expect(ArchiveTypes.type(forFileName: "logs.tar.xz")?.id == "org.tukaani.xz-archive")
    }
}

/// Quick Look has no asset catalog, so it writes the accent out. It must stay the app's AccentColor,
/// or its white button words fall below 4.5 : 1 in dark mode again.
@Suite("Quick Look accent")
struct QuickLookAccentTests {
    private func srgb(_ color: NSColor, in name: NSAppearance.Name) throws -> [Int] {
        let appearance = try #require(NSAppearance(named: name))
        var rgb: [Int] = []
        appearance.performAsCurrentDrawingAppearance {
            if let c = color.usingColorSpace(.sRGB) {
                rgb = [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
            }
        }
        return rgb
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func matchesTheAppAccent(_ name: NSAppearance.Name) throws {
        let app = try #require(NSColor(named: "AccentColor", bundle: .main))
        #expect(try srgb(ArchivePreview.amberColor(for: name), in: name) == srgb(app, in: name))
    }

    @Test func increaseContrastDeepensInBothLooks() {
        let deep = ArchivePreview.amberColor(for: .accessibilityHighContrastAqua)
        #expect(ArchivePreview.amberColor(for: .accessibilityHighContrastDarkAqua) == deep)
        #expect(deep.usingColorSpace(.sRGB)?.redComponent ?? 0 < ArchivePreview.amberColor(for: .darkAqua).redComponent)
    }
}
