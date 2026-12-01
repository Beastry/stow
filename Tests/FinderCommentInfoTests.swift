import Foundation
import Testing
@testable import Stow

/// #399: a Finder comment on the archive file is shown beside the ZIP comment, and never as it.
struct FinderCommentInfoTests {
    private func plist(_ text: String, format: PropertyListSerialization.PropertyListFormat = .binary) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: text, format: format, options: 0)
    }

    private func setComment(_ text: String, on url: URL) throws {
        let value = try plist(text)
        let status = value.withUnsafeBytes { setxattr(url.path, FinderComment.attributeName, $0.baseAddress, value.count, 0, 0) }
        try #require(status == 0, "setxattr \(FinderComment.attributeName)")
    }

    private func attribute(of url: URL) -> Data? {
        let length = getxattr(url.path, FinderComment.attributeName, nil, 0, 0, 0)
        guard length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        return getxattr(url.path, FinderComment.attributeName, &buffer, length, 0, 0) == length ? Data(buffer) : nil
    }

    /// A file whose end-of-central-directory comment is `zip`, with a different Finder comment on
    /// the file when `finder` is set. The listing comment is what the ZIP reader would hand over.
    private func open(zip: String, finder: String?, type: String = "zip") throws -> (folder: TemporaryFolder, archive: Archive, file: URL, zipBytes: Data) {
        let folder = try TemporaryFolder()
        do {
            let file = folder.url.appending(path: type == "zip" ? "notes.zip" : "notes.7z")
            let zipBytes = Data(zip.utf8)
            if type == "zip" {
                try ArchiveCommentTests.record(comment: [UInt8](zipBytes)).write(to: file)
            } else {
                try Data("seven-zip-bytes".utf8).write(to: file)
            }
            if let finder { try setComment(finder, on: file) }
            let before = try Data(contentsOf: file)
            let attributeBefore = attribute(of: file)
            let listing = ArchiveListing(type: type, entries: [], comment: type == "zip" ? zipBytes : nil)
            let archive = Archive(listing: listing, url: file)
            // Opening reads the Finder comment and does not write the file or the attribute.
            let after = try Data(contentsOf: file)
            try #require(after == before)
            try #require(self.attribute(of: file) == attributeBefore)
            return (folder, archive, file, zipBytes)
        } catch {
            folder.cleanUp()
            throw error
        }
    }

    @Test func finderCommentAndZipCommentStayDistinct() throws {
        let zip = "ZIP comment line\r\nSecond ZIP line"
        let finder = "Finder comment — 访达\nSecond Finder line"
        let made = try open(zip: zip, finder: finder)
        defer { made.folder.cleanUp() }

        #expect(ZipComment.read(atPath: made.file.path) == made.zipBytes)
        #expect(FinderComment.text(at: made.file) == finder)
        #expect(made.archive.comment == "ZIP comment line\nSecond ZIP line")
        #expect(made.archive.finderComment == finder)
        #expect(made.archive.comment != made.archive.finderComment)
        #expect(made.archive.comment?.contains("Finder") != true)
        #expect(made.archive.finderComment?.contains("ZIP") != true)
    }

    @Test func noFinderCommentLeavesTheZipCommentUnchanged() throws {
        let made = try open(zip: "Packed for Windows", finder: nil)
        defer { made.folder.cleanUp() }
        #expect(made.archive.comment == "Packed for Windows")
        #expect(made.archive.finderComment == nil)
        #expect(FinderComment.text(at: made.file) == nil)
        #expect(FinderComment.text(at: URL(filePath: "/nonexistent/stow-no-such-archive.zip")) == nil)
    }

    @Test func finderCommentOnANonZipArchiveDoesNotInventAZipComment() throws {
        let finder = "On the 7Z file"
        let made = try open(zip: "unused", finder: finder, type: "7z")
        defer { made.folder.cleanUp() }
        #expect(made.archive.comment == nil)
        #expect(made.archive.finderComment == finder)
    }

    @Test func payloadsThatAreNotFinderCommentsShowNothing() throws {
        #expect(FinderComment.text(from: nil) == nil)
        #expect(FinderComment.text(from: Data()) == nil)
        #expect(FinderComment.text(from: Data("ZIP comment, not a property list".utf8)) == nil)
        #expect(FinderComment.text(from: try plist(" \n\t")) == nil)
        #expect(FinderComment.text(from: try plist("")) == nil)
        let tags = try PropertyListSerialization.data(fromPropertyList: ["Orange\n7"], format: .binary, options: 0)
        #expect(FinderComment.text(from: tags) == nil)
        #expect(FinderComment.text(from: Data(repeating: 0x61, count: FinderComment.maximumBytes + 1)) == nil)
    }

    /// A property-list string is the Finder comment. The same words as raw archive bytes are a ZIP
    /// comment, and those bytes are not a Finder comment: a zero byte ends a ZIP comment only.
    @Test func finderCommentIsNotDecodedAsZipCommentBytes() throws {
        let words = "From Finder — 来自访达"
        #expect(FinderComment.text(from: try plist(words)) == words)
        #expect(FinderComment.text(from: try plist(words, format: .xml)) == words)
        let zip = Data("kept\u{0}rest — 来自访达".utf8)
        #expect(ArchiveComment.text(from: zip) == "kept")
        #expect(FinderComment.text(from: zip) == nil)
    }
}
