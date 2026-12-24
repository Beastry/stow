import Foundation
import Testing
@testable import Stow

/// Some formats don't say how big a file is. That isn't the same as an empty file.
@Suite("Sizes an archive doesn't give")
@MainActor
struct UnknownSizeTests {
    /// "hello there\n" in BZIP2.
    private static let bzip2 = Data(base64Encoded: "QlpoOTFBWSZTWbZkgeQAAALRgAAQQAACRJQAIAAxDAgaDammHCcIrni7kinChIWzJA8g")!

    private func entry(_ path: String, size: Int64 = 0, unknown: Bool = true) -> ArchiveEntry {
        ArchiveEntry(path: path, isFolder: false, size: size, packedSize: unknown ? nil : size, modified: .distantPast, isSizeUnknown: unknown)
    }

    @Test(arguments: ["Size = \nPacked Size = \n", "Packed Size = 17\n"])
    func aMissingSizeIsUnknown(lines: String) throws {
        let listing = try #require(SevenZip.parseListing("--\nPath = a.bz2\nType = bzip2\n\n----------\nPath = a\n" + lines + "\n"))
        #expect(listing.entries.map(\.isSizeUnknown) == [true])
        // Nothing to compare it with.
        #expect(listing.entries.map(\.size) == [0] && listing.entries.map(\.packedSize) == [nil])
    }

    @Test func bothParsersTellEmptyFromUnknown() throws {
        let text = "--\nPath = a.rar\nType = Rar5\n\n----------\nPath = empty\nFolder = -\nSize = 0\nPacked Size = 0\n\n"
            + "Path = streamed\nFolder = -\nSize = \nPacked Size = 9\n\nPath = folder\nFolder = +\nSize = \nPacked Size = \n\n"
        let slow = try #require(SevenZip.parseListing(text)).entries, fast = try #require(SevenZip.parseListingFast(text)).listing.entries
        #expect(slow == fast && slow.map(\.isSizeUnknown) == [nil, true, nil])
    }

    @Test func itIsShownAsUnknown() {
        #expect(entry("a").sizeFigure == String(localized: "Unknown") && entry("a").sizeText == String(localized: "Unknown size"))
        #expect(entry("a", unknown: false).sizeFigure == Int64(0).bytes)
        #expect(AccessibilityText.entry(entry("a.txt")).hasSuffix(String(localized: "Unknown size")))
        #expect(AccessibilityText.selectionSummary([entry("a.txt")]).hasSuffix(String(localized: "Unknown size")))
    }

    @Test func totalsSayTheyAreNotAll() throws {
        let archive = Archive(name: "a.rar", format: .rar, files: [entry("Docs/Deep/a"), entry("Docs/b", size: 5_000, unknown: false),
                                                                    entry("Other/c", size: 7, unknown: false)])
        let folders = Dictionary(uniqueKeysWithValues: archive.children(of: "").map { ($0.path, $0) })
        #expect(folders["Docs"]?.sizeFigure == Int64(5_000).bytes(isPartial: true) && folders["Docs"]?.sizeFigure != Int64(5_000).bytes)
        #expect(folders["Other"]?.sizeFigure == Int64(7).bytes)
        #expect(archive.isTotalSizePartial && archive.totalSize == 5_007)
        #expect(!Archive(name: "b.rar", format: .rar, files: [entry("c", size: 7, unknown: false)]).isTotalSizePartial)
    }

    @Test func anInnerArchiveCountsAsMuchAsTheOneAroundIt() {
        func nested(in size: Int64) -> NestedSearch {
            NestedSearch(archive: Archive(name: "a.zip.bz2", format: .other, files: [entry("a.zip")], containerPackedSize: size))
        }
        #expect(nested(in: NestedSearch.maxArchiveSize + 1).omissions.map(\.reason) == [.archiveSizeLimit])
        #expect(nested(in: 1_000).omissions.isEmpty)
    }

    @Test(.enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
    func aBzip2FileOpensWithoutASize() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "note.txt.bz2")
        try Self.bzip2.write(to: url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        let file = try #require(archive.files.first)
        #expect(archive.files.map(\.path) == ["note.txt"] && file.isSizeUnknown && archive.isTotalSizePartial)
        // The file's own size stands in for what's packed, and nothing is worked out from a size of 0.
        #expect(archive.packedSize == Int64(Self.bzip2.count) && ArchiveInfoView.packedFigures(archive).change == nil)
        let rows = ArchivePreviewModel(archive: archive).visible(expanded: []).rows
        #expect(rows.map(\.size) == [String(localized: "Unknown size")])
        let output = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        _ = try await Extraction.run(archive, selection: nil, to: output) { _ in }
        #expect(TemporaryFolder.contents(of: output).contains("note.txt"))
    }
}
