import AppKit
import QuickLookUI
import Testing
@testable import Stow

/// What the Quick Look panel is handed for each selected entry. Quick Look draws a zero-byte image
/// or text file as a blank page, so no item may ever point at an empty stand-in.
@Suite("Quick Look panel items")
struct QuickLookPanelTests {
    @Test func cachedItemsStayPinnedUntilThePanelCloses() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "pinned.zip")
        try ZipFixture(entries: ["a", "b", "c", "d"].map { .file("\($0).txt", String(repeating: $0, count: 1_000)) })
            .write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let cache = PreviewCache(budget: 2_000)
        let a = try #require(archive.entry(at: "a.txt"))
        let url = try await cache.file(for: a, in: archive)
        let model = BrowserModel(archive: archive, previews: PreviewService(cache: cache))
        model.select([a.id])
        model.quickLook.reload(startLoading: false)
        defer { model.quickLook.close() }
        for path in ["b.txt", "c.txt"] {
            _ = try await cache.file(for: #require(archive.entry(at: path)), in: archive)
        }
        #expect(FileManager.default.fileExists(atPath: url.path))
        model.quickLook.close()
        _ = try await cache.file(for: #require(archive.entry(at: "d.txt")), in: archive)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<800 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
        #expect(condition())
    }

    private func contents(_ url: URL?) -> String {
        url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    @Test func sampleEntriesShowTheirBundledFiles() throws {
        let model = BrowserModel(archive: SampleArchive.make())
        let readme = try #require(model.archive.entry(at: "README.md"))
        model.select([readme.id])
        model.quickLook.reload()
        let item = try #require(model.quickLook.entries.first)
        #expect(item.url == SampleContent.previewFile(for: readme))
        #expect(item.url.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        #expect(!item.isPending)
    }

    @Test func sampleEntryWithoutAFileGetsAStatusPage() throws {
        let model = BrowserModel(archive: SampleArchive.make())
        let sting = try #require(model.archive.entry(at: "Audio/Brand Sting.wav"))
        model.select([sting.id])
        model.quickLook.reload()
        let item = try #require(model.quickLook.entries.first)
        #expect(item.url?.pathExtension == "html")
        #expect(!item.isPending)
        let page = contents(item.url)
        #expect(page.contains("Brand Sting.wav"))
        #expect(page.contains(String(localized: "This sample file has no content to preview.")))
    }

    /// Space on Try the Sample used to only animate an "Opened" status: no panel at all.
    @Test func quickLookOnTheSampleOpensThePanel() throws {
        let model = BrowserModel(archive: SampleArchive.make())
        let photo = try #require(model.archive.entry(at: "Photos/Lighthouse.jpg"))
        model.select([photo.id])
        model.run(.quickLook)
        defer { model.quickLook.close() }
        #expect(model.activity == nil)
        #expect(model.quickLook.entries.map(\.entry.path) == ["Photos/Lighthouse.jpg"])
        #expect(model.quickLook.entries.first?.url == SampleContent.previewFile(for: photo))
    }

    @Test func realEntryShowsAStatusPageThenTheExtractedFile() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "notes.zip")
        try ZipFixture(entries: [.file("Notes/today.txt", "hello from the archive")]).write(to: zip)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip))
        let entry = try #require(model.archive.entry(at: "Notes/today.txt"))
        model.select([entry.id])
        model.quickLook.reload()
        let item = try #require(model.quickLook.entries.first)
        if item.isPending {
            #expect(contents(item.url).contains("today.txt"))
        }
        try await waitUntil { !item.isPending }
        #expect(item.url?.lastPathComponent == "today.txt")
        #expect(contents(item.url) == "hello from the archive")
    }

    @Test func warmupChoosesOneSupportedFileAndSkipsEncryptedArchives() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Recordings.zip")
        try ZipFixture(entries: [.file("a.mp3", "audio"), .file("b.txt", "text")]).write(to: zip)
        var archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let model = BrowserModel(archive: archive)
        #expect(QuickLookController.warmupCandidate(in: model) == nil)
        model.select(["a.mp3"])
        #expect(QuickLookController.warmupCandidate(in: model)?.path == "a.mp3")
        model.select(["b.txt"])
        #expect(QuickLookController.warmupCandidate(in: model)?.path == "b.txt")
        model.select(["a.mp3", "b.txt"])
        #expect(QuickLookController.warmupCandidate(in: model) == nil)
        archive.isEncrypted = true
        let encrypted = BrowserModel(archive: archive)
        encrypted.select(["a.mp3"])
        #expect(QuickLookController.warmupCandidate(in: encrypted) == nil)
    }

    @Test func singleAudioPreviewPreparesTheMediaBeforeOpeningThePanel() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Recording.mp3.zip")
        try ZipFixture(entries: [.file("Recording.mp3", "audio fixture")]).write(to: zip)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip))
        model.select(["Recording.mp3"])
        model.quickLook.show()
        defer { model.quickLook.close() }
        let item = try #require(model.quickLook.entries.first)
        #expect(item.url == nil && item.isPending)
        #expect(model.quickLook.preparation.request?.name == "Recording.mp3")
        try await waitUntil { !item.isPending }
        #expect(item.url?.pathExtension == "mp3")
        #expect(contents(item.url) == "audio fixture")
        #expect(!model.quickLook.isActive, "A detached archive must release its panel request")
    }

    @Test func failedExtractionSaysWhyInsteadOfStayingBlank() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "gone.zip")
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: zip)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip))
        try FileManager.default.removeItem(at: zip)
        let entry = try #require(model.archive.entry(at: "a.txt"))
        model.select([entry.id])
        model.quickLook.reload()
        let item = try #require(model.quickLook.entries.first)
        try await waitUntil { !item.isPending }
        #expect(item.url?.pathExtension == "html")
        let page = contents(item.url)
        #expect(page.contains("a.txt"))
        #expect(!page.contains(String(localized: "Extracting…")))
    }

    @Test func statusPageEscapesNames() {
        let page = QuickLookController.statusHTML(name: "<b>Q&A</b>.txt", detail: "Text · 1 KB", status: "Locked", iconPNG: Data([1, 2]))
        #expect(page.contains("&lt;b&gt;Q&amp;A&lt;/b&gt;.txt"))
        #expect(!page.contains("<b>Q&A</b>"))
        #expect(page.contains("data:image/png;base64,AQI="))
        #expect(page.contains("Locked"))
    }

    /// The panel floats above its window, so an open one covered the question that window asked next
    /// ("isn't signed. Install it anyway?", or what to do with a file that's already there).
    @Test func anOpenPanelStepsBackForASheetOnItsWindow() async throws {
        let model = BrowserModel(archive: SampleArchive.make())
        let photo = try #require(model.archive.entry(at: "Photos/Lighthouse.jpg"))
        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let window = makeWindow(), other = makeWindow(), question = makeWindow(), otherQuestion = makeWindow()
        model.select([photo.id])
        model.quickLook.attach(to: window)
        model.quickLook.reload(startLoading: false)
        // What the panel does once it has found its controller through the key window.
        let panel = try #require(QLPreviewPanel.shared())
        model.quickLook.beginPreviewPanelControl(panel)
        panel.orderFront(nil)
        defer {
            model.quickLook.close()
            for each in [window, other] {
                if let sheet = each.attachedSheet { each.endSheet(sheet) }
                each.orderOut(nil)
            }
        }
        #expect(model.quickLook.isVisible)

        other.orderFront(nil)
        other.beginSheet(otherQuestion, completionHandler: nil)
        try await waitUntil { otherQuestion.isVisible }
        #expect(model.quickLook.isVisible, "Another window's question leaves it alone")

        window.orderFront(nil)
        window.beginSheet(question, completionHandler: nil)
        try await waitUntil { question.isVisible }
        // The panel fades out.
        try await waitUntil { !model.quickLook.isActive }
    }
}
