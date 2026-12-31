import AppKit
import SwiftUI
import Testing
@testable import Stow

/// Dragging the saved archive itself out of Archive Info and Glance's header (#452).
@MainActor
@Suite("Saved archive drag", .serialized)
struct SavedArchiveDragTests {
    // MARK: What there was

    /// The Browser's window represents its archive, but the title bar's proxy icon went with the
    /// system title, so there was nothing to drag there.
    @Test func theBrowsersTitleBarHasNoProxyIconToDrag() async throws {
        let file = try TemporaryArchive()
        let hosted = Hosted(BrowserView(model: file.model), model: file.model, size: NSSize(width: 1120, height: 700))
        defer { hosted.close() }
        try await hosted.settle()
        #expect(hosted.window.representedURL == file.url)
        let icon = hosted.window.standardWindowButton(.documentIconButton)
        #expect(icon == nil || icon?.isHiddenOrHasHiddenAncestor == true || icon?.window == nil)
        #expect(hosted.window.titleVisibility == .hidden)
    }

    // MARK: What can be dragged

    @Test func aSavedArchiveOffersItsOwnFile() throws {
        let file = try TemporaryArchive()
        let offer = try #require(file.model.savedArchiveOffer)
        #expect(offer.url == file.url)
        #expect(!offer.leavesOutEdits)
        let drag = try #require(file.model.savedArchiveDrag())
        #expect(try Self.urls(written: drag) == [file.url])
    }

    @Test func pendingEditsAreNamedAndNotSaved() throws {
        let file = try TemporaryArchive()
        let before = try Data(contentsOf: file.url)
        file.model.editSession.rename("alpha.txt", to: "renamed.txt")
        let offer = try #require(file.model.savedArchiveOffer)
        #expect(offer.leavesOutEdits)
        #expect(offer.help != SavedArchiveDrag.Offer(url: file.url, leavesOutEdits: false).help)
        let drag = try #require(file.model.savedArchiveDrag())
        #expect(try Self.urls(written: drag) == [file.url])
        #expect(try Data(contentsOf: file.url) == before)
        #expect(file.model.editSession.isEdited)
    }

    @Test func samplesAndNestedArchivesOfferNothing() throws {
        let sample = BrowserModel(archive: Archive(name: "Sample.zip", format: .zip, files: []))
        #expect(sample.savedArchiveOffer == nil)

        let file = try TemporaryArchive()
        let inner = try TemporaryArchive(name: "Inner.zip")
        let level = BrowserModel.Level(archive: inner.model.archive, entryPath: "Inner.zip")
        let outer = file.model.levels
        file.model.navigate(to: "", levels: outer + [level])
        #expect(file.model.savedArchiveOffer == nil)
        file.model.navigate(to: "", levels: outer)
        #expect(file.model.savedArchiveOffer?.url == file.url)
        file.model.isClosed = true
        #expect(file.model.savedArchiveOffer == nil)
    }

    @Test(arguments: [("a.zip.001", true), ("a.7z.0001", true), ("a.z01", true), ("a.r00", true), ("a.part1.rar", true),
                      ("a.zip", false), ("a.7z", false), ("a.tar.gz", false), ("part of it.zip", false), ("v2.0.zip", false)])
    func partsOfASplitArchiveAreLeftOut(name: String, isPart: Bool) {
        #expect(SavedArchiveDrag.isSplitPart(name) == isPart)
    }

    @Test func theMainFileOfASplitSetIsRefused() throws {
        let file = try TemporaryArchive(name: "Photos.zip")
        try Data("part".utf8).write(to: file.url.deletingPathExtension().appendingPathExtension("z01"))
        #expect(file.model.savedArchiveDrag() == nil)
        #expect(file.model.editSession.message == SavedArchiveDrag.Refusal.split.message("Photos.zip"))
    }

    @Test func aMissingOrReplacedFileIsRefusedAndSaysSo() throws {
        let gone = try TemporaryArchive()
        try FileManager.default.removeItem(at: gone.url)
        #expect(gone.model.savedArchiveDrag() == nil)
        #expect(gone.model.editSession.message == SavedArchiveDrag.Refusal.missing.message(gone.url.lastPathComponent))

        let replaced = try TemporaryArchive()
        try Data("something else".utf8).write(to: replaced.url, options: .atomic)
        #expect(replaced.model.savedArchiveDrag() == nil)
        #expect(replaced.model.editSession.message == SavedArchiveDrag.Refusal.changed.message(replaced.url.lastPathComponent))
        #expect(try Data(contentsOf: replaced.url) == Data("something else".utf8))
    }

    // MARK: While it's in flight

    @Test func theDragKeepsItsArchiveWhenTheWindowMovesOn() throws {
        let file = try TemporaryArchive()
        var drag = file.model.savedArchiveDrag()
        weak let held = drag
        drag?.started()
        drag = nil
        #expect(held != nil, "the drag holds itself")
        #expect(DragActivity.isRecent)

        // The window closes, and another archive is opened.
        file.model.isClosed = true
        let other = try TemporaryArchive(name: "Other.zip")
        #expect(other.model.savedArchiveOffer?.url == other.url)
        let current = try #require(SavedArchiveDrag.current)
        #expect(try Self.urls(written: current) == [file.url])
        #expect(FileManager.default.fileExists(atPath: file.url.path))
        current.finished()
        #expect(SavedArchiveDrag.current == nil)
    }

    @Test func aCancelledDragCanBeRepeated() throws {
        let file = try TemporaryArchive()
        let before = try Data(contentsOf: file.url)
        for _ in 0..<3 {
            let drag = try #require(file.model.savedArchiveDrag())
            drag.started()
            #expect(SavedArchiveDrag.current === drag)
            drag.finished()
            #expect(SavedArchiveDrag.current == nil)
        }
        #expect(try Data(contentsOf: file.url) == before)
    }

    /// The archive isn't added to itself; any other archive takes it like a file from Finder.
    @Test func itsOwnWindowTakesNoDrop() throws {
        let file = try TemporaryArchive(), other = try TemporaryArchive(name: "Other.zip")
        #expect(file.model.acceptsDrop(into: ""))
        let drag = try #require(file.model.savedArchiveDrag())
        drag.started()
        defer { drag.finished() }
        #expect(!file.model.acceptsDrop(into: ""))
        #expect(other.model.acceptsDrop(into: ""))
    }

    // MARK: The badge

    @Test func theBadgeDragsOnceForEachPress() async throws {
        let file = try TemporaryArchive()
        let hosted = Hosted(ArchiveBadge(model: file.model), model: file.model, size: NSSize(width: 80, height: 80))
        defer { hosted.close() }
        try await hosted.settle()
        let handle = try #require(hosted.descendant(SavedArchiveHandleView.self))
        var drags: [URL] = []
        handle.beginDrag = { drag, _, _ in drags.append(drag.offer.url) }
        handle.mouseDown(with: try hosted.event(.leftMouseDown, x: 40, y: 40))
        handle.mouseDragged(with: try hosted.event(.leftMouseDragged, x: 42, y: 41))
        #expect(drags.isEmpty, "a click that wobbles isn't a drag")
        handle.mouseDragged(with: try hosted.event(.leftMouseDragged, x: 52, y: 41))
        handle.mouseDragged(with: try hosted.event(.leftMouseDragged, x: 70, y: 41))
        #expect(drags == [file.url])
        handle.mouseUp(with: try hosted.event(.leftMouseUp, x: 70, y: 41))
        handle.mouseDragged(with: try hosted.event(.leftMouseDragged, x: 10, y: 41))
        #expect(drags.count == 1)
        #expect(!handle.mouseDownCanMoveWindow)
    }

    @Test func glanceAndArchiveInfoBothHaveIt() async throws {
        let file = try TemporaryArchive()
        let app = AppState()
        app.browser = file.model
        app.glance.presentsWindow = false
        app.glance.closeMainWindow = {}
        app.glance.collapse(near: .zero, animated: false)
        let glance = Hosted(GlanceView(model: file.model, glance: app.glance), model: file.model, app: app,
                            size: NSSize(width: 440, height: 560))
        defer { glance.close() }
        try await glance.settle()
        let handle = try #require(glance.descendant(SavedArchiveHandleView.self))
        // It's in front of the header, which moves the window.
        let centre = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        #expect(glance.window.contentView?.superview?.hitTest(centre) === handle)
        #expect(abs(handle.bounds.height - 32) < 0.5)

        let info = Hosted(ArchiveInfoView(model: file.model), model: file.model, size: NSSize(width: 280, height: 400))
        defer { info.close() }
        try await info.settle()
        #expect(info.descendant(SavedArchiveHandleView.self) != nil)
    }

    @Test func aBadgeWithNothingToDragLeavesThePressToTheHeader() async throws {
        let sample = BrowserModel(archive: Archive(name: "Sample.zip", format: .zip, files: []))
        let hosted = Hosted(ArchiveBadge(model: sample), model: sample, size: NSSize(width: 80, height: 80))
        defer { hosted.close() }
        try await hosted.settle()
        #expect(hosted.descendant(SavedArchiveHandleView.self) == nil)
    }

    // MARK: Helpers

    private static func urls(written drag: SavedArchiveDrag) throws -> [URL] {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("SavedArchiveDrag-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([drag.pasteboardWriter]))
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return (urls ?? []).map(\.standardizedFileURL)
    }

    /// A file on disk with a model over it. Its bytes are never read as an archive here.
    private final class TemporaryArchive {
        let folder: URL
        let url: URL
        let model: BrowserModel

        init(name: String = "Drag Me.zip") throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "SavedArchiveDrag-\(UUID().uuidString)").standardizedFileURL
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            url = folder.appending(path: name)
            try Data("archive bytes".utf8).write(to: url)
            model = BrowserModel(archive: Archive(listing: ArchiveListing(type: "zip", entries: [
                ListedEntry(path: "alpha.txt", isFolder: false, size: 14),
                ListedEntry(path: "Folder/inside.txt", isFolder: false, size: 16),
            ]), url: url))
        }

        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    private final class Hosted {
        let window: NSWindow
        private let host: NSViewController

        init(_ view: some View, model: BrowserModel, app: AppState? = nil, size: NSSize) {
            let app = app ?? AppState()
            app.browser = model
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
            // With the display off, a window animation never ends and keeps its thread: enough of them
            // leave none for the engine's replies, and a later test waits forever.
            window.animationBehavior = .none
            let host = NSHostingController(rootView: view.environment(app))
            host.sceneBridgingOptions = [.toolbars, .title]
            host.sizingOptions = [.minSize]
            self.host = host
            window.contentViewController = host
            window.setContentSize(size)
            host.view.layoutSubtreeIfNeeded()
        }

        func settle() async throws {
            for _ in 0..<3 {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        func descendant<View: NSView>(_ type: View.Type) -> View? {
            func find(in view: NSView) -> View? {
                if let match = view as? View { return match }
                return view.subviews.lazy.compactMap { find(in: $0) }.first
            }
            return find(in: host.view)
        }

        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        func close() {
            window.contentViewController = nil
            window.orderOut(nil)
        }
    }
}
