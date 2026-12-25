import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Stow

/// Text files whose names don't say so (".gitignore", "LICENSE", "Cargo.lock"), and Details going from one
/// file to the next.
@Suite("Previews of text without an extension")
@MainActor
struct TextWithoutExtensionTests {
    @Test(arguments: [".gitignore", ".gitattributes", ".editorconfig", ".env", ".env.local", ".zshrc", "LICENSE", "README", "Makefile",
                      "Dockerfile", "CODEOWNERS"])
    func aNameAloneSaysText(name: String) {
        #expect(EntryKind.infer(fromName: name) == .text)
        #expect(entry(name).isPreviewable)
        #expect(PreviewService.wantsThumbnail(entry(name)))
    }

    /// A name that happens to be an extension isn't that kind of file.
    @Test(arguments: ["zip", "app", "key", "pdf", ".png", "archive", "data", "go"])
    func anExtensionAsANameSaysNothing(name: String) {
        #expect(EntryKind.infer(fromName: name) == .other)
    }

    @Test func aSmallUnknownFileIsReadABigOneIsNot() {
        #expect(entry("Cargo.lock").isPreviewable)
        #expect(!entry("Cargo.lock", size: ArchiveEntry.sniffLimit + 1).isPreviewable)
        #expect(!entry("empty", size: 0).isPreviewable)
        #expect(!ArchiveEntry(path: "folder", isFolder: true, size: 10, packedSize: 10, modified: .now).isPreviewable)
        #expect(!entry("Setup.pkg").isPreviewable)
    }

    @Test func detailsShowsTextInsideAnUnknownFile() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let text = folder.url.appending(path: "Cargo.lock"), binary = folder.url.appending(path: "blob")
        try Data("[[package]]\nname = \"stow\"\n".utf8).write(to: text)
        try Data([0x7F, 0x45, 0x4C, 0x46, 0, 0, 0, 1, 2, 3]).write(to: binary)
        guard case .text(let shown, _) = await PreviewService.read(text, kind: .other) else { Issue.record("no text"); return }
        #expect(shown.contains("stow"))
        guard case .unavailable = await PreviewService.read(binary, kind: .other) else { Issue.record("shown as something"); return }
    }

    // MARK: Quick Look

    @Test func quickLookIsToldWhatIsText() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for name in [".gitignore", "LICENSE", "Cargo.lock", "index.ts"] {
            let file = folder.url.appending(path: name)
            try Data("*.o\n*.ko\n".utf8).write(to: file)
            let shown = PreviewService.quickLookFile(for: file)
            #expect(shown.lastPathComponent == name + ".txt")
            #expect(UTType(filenameExtension: shown.pathExtension)?.conforms(to: .text) == true)
            #expect(try Data(contentsOf: shown) == Data(contentsOf: file))
        }
        // Nothing was put beside somebody's own files.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).count == 4)
    }

    @Test func quickLookKeepsWhatItKnowsAndWhatIsNotText() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for name in ["notes.txt", "main.swift", "README.md", "page.html", "data.json"] {
            let file = folder.url.appending(path: name)
            try Data("text".utf8).write(to: file)
            #expect(PreviewService.quickLookFile(for: file) == file)
        }
        let binary = folder.url.appending(path: "blob")
        try Data([0, 1, 2, 3]).write(to: binary)
        #expect(PreviewService.quickLookFile(for: binary) == binary)
        // A real video called ".ts" stays one.
        let video = folder.url.appending(path: "clip.ts")
        try Data([0x47, 0x40, 0, 0x10, 0, 0, 0xB0, 0x0D]).write(to: video)
        #expect(PreviewService.quickLookFile(for: video) == video)
    }

    @Test func spaceShowsAGitignore() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (model, cache) = try await browser(in: folder, [.file(".gitignore", "*.o\n"), .file("b.txt", "b")])
        let entry = try #require(model.archive.entry(at: ".gitignore"))
        let read = try await cache.file(for: entry, in: model.archive)
        model.select([entry.id])
        model.quickLook.reload(startLoading: false)
        defer { model.quickLook.close() }
        let item = try #require(model.quickLook.entries.first)
        #expect(!item.isPending)
        #expect(item.url?.lastPathComponent == ".gitignore.txt")
        #expect(item.previewItemTitle == ".gitignore")
        // Removed with the file it's a copy of.
        #expect(item.url?.path.hasPrefix(read.deletingLastPathComponent().path) == true)
    }

    // MARK: From one file to the next

    @Test func aFileLookedAtBeforeIsThereAtOnce() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (model, _) = try await browser(in: folder, [.file("a.txt", "first"), .file("b.txt", "second"), .file("empty.txt", "")])
        let previews = model.previews
        let a = try #require(model.archive.entry(at: "a.txt")), b = try #require(model.archive.entry(at: "b.txt"))
        #expect(previews.keptPreview(for: a, in: model.archive) == nil)
        _ = await previews.richPreview(for: a, in: model.archive)
        guard case .text("first", _) = previews.keptPreview(for: a, in: model.archive) else { Issue.record("not kept"); return }
        #expect(previews.keptPreview(for: b, in: model.archive) == nil)
        // What couldn't be shown is asked for again.
        let empty = try #require(model.archive.entry(at: "empty.txt"))
        _ = await previews.richPreview(for: empty, in: model.archive)
        #expect(previews.keptPreview(for: empty, in: model.archive) == nil)
        previews.releaseCachedImages()
        #expect(previews.keptPreview(for: a, in: model.archive) == nil)
    }

    /// Details used to show an icon and a spinner between two files, and each page for one frame in the
    /// height of the page before, so everything under it jumped twice at every click.
    @Test func detailsGoesStraightFromOneHeightToTheNext() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        func lines(_ count: Int) -> String { (1...count).map { "line \($0)" }.joined(separator: "\n") }
        let (model, _) = try await browser(in: folder, [.file("short.txt", lines(5)), .file("medium.txt", lines(11)), .file("long.txt", lines(90))])
        let shown = Shown(try #require(model.archive.entry(at: "short.txt")))
        let host = NSHostingView(rootView: Harness(shown: shown, model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        func settled() async throws -> CGFloat {
            var last: CGFloat = 0, still = 0
            for _ in 0..<800 where still < 12 {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
                still = shown.heights.last == last && last > 0 ? still + 1 : 0
                last = shown.heights.last ?? 0
            }
            return last
        }
        let short = try await settled()
        var heights = ["short.txt": short]
        for name in ["medium.txt", "long.txt", "short.txt", "medium.txt"] {
            let before = try #require(shown.heights.last)
            shown.heights = []
            shown.entry = try #require(model.archive.entry(at: name))
            let after = try await settled()
            #expect(after != before)
            #expect(shown.heights.allSatisfy { $0 == before || $0 == after }, "\(name): \(before) → \(shown.heights)")
            if let known = heights[name] { #expect(after == known) }
            heights[name] = after
        }
        #expect(heights["long.txt"] == RichPreviewView.fittedMaxHeight)
        #expect(short < heights["medium.txt"] ?? 0)
    }

    @Observable final class Shown {
        var entry: ArchiveEntry
        @ObservationIgnored var heights: [CGFloat] = []
        init(_ entry: ArchiveEntry) { self.entry = entry }
    }

    private struct Harness: View {
        let shown: Shown
        let model: BrowserModel

        var body: some View {
            VStack(spacing: 0) {
                RichPreviewView(entry: shown.entry, model: model, fitsContent: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shown.heights.append($0) }
                Spacer(minLength: 0)
            }
            .frame(width: 260, height: 600)
        }
    }

    private func entry(_ name: String, size: Int64 = 100) -> ArchiveEntry {
        ArchiveEntry(path: name, isFolder: false, size: size, packedSize: size, modified: .now)
    }

    private func browser(in folder: TemporaryFolder, _ entries: [ZipFixture.Entry]) async throws -> (BrowserModel, PreviewCache) {
        let zip = folder.url.appending(path: "previews.zip")
        try ZipFixture(entries: entries).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let cache = PreviewCache()
        return (BrowserModel(archive: archive, previews: PreviewService(cache: cache)), cache)
    }
}
