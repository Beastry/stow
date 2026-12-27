import Foundation
import Synchronization
import Testing
@testable import Stow

/// #327: a ZIP's archive comment is read from the file, decoded as text and shown as plain text.
struct ArchiveCommentTests {
    /// An end-of-central-directory record for an empty archive, with `comment` after it.
    nonisolated static func record(comment: [UInt8], declared: Int? = nil, directorySize: UInt32 = 0, directoryOffset: UInt32 = 0) -> Data {
        var bytes: [UInt8] = [0x50, 0x4B, 0x05, 0x06, 0, 0, 0, 0, 0, 0, 0, 0]
        for value in [directorySize, directoryOffset] { bytes += (0..<4).map { UInt8(value >> (8 * UInt32($0)) & 0xFF) } }
        let length = declared ?? comment.count
        bytes += [UInt8(length & 0xFF), UInt8(length >> 8)]
        return Data(bytes + comment)
    }

    @Test func readsTheBytesAfterTheRecord() {
        #expect(ZipComment.comment(inEndOf: Self.record(comment: Array("hello".utf8))) == Data("hello".utf8))
        #expect(ZipComment.comment(inEndOf: Data([1, 2, 3]) + Self.record(comment: [0xC4, 0xE3])) == Data([0xC4, 0xE3]))
    }

    @Test func noCommentIsNil() {
        #expect(ZipComment.comment(inEndOf: Self.record(comment: [])) == nil)
        #expect(ZipComment.comment(inEndOf: Data()) == nil)
        #expect(ZipComment.comment(inEndOf: Data(repeating: 0, count: 64)) == nil)
    }

    /// A length that doesn't reach the file's end, or runs past it, isn't this archive's record.
    @Test func malformedLengthsAreRefused() {
        #expect(ZipComment.comment(inEndOf: Self.record(comment: Array("hello".utf8), declared: 3)) == nil)
        #expect(ZipComment.comment(inEndOf: Self.record(comment: Array("hello".utf8), declared: 500)) == nil)
        #expect(ZipComment.comment(inEndOf: Self.record(comment: Array("hello".utf8)).dropLast(1)) == nil)
    }

    /// A central directory that would lie past the record makes it something else's bytes.
    @Test func directoryMustComeBeforeTheRecord() {
        #expect(ZipComment.comment(inEndOf: Self.record(comment: [65], directorySize: 40, directoryOffset: 10)) == nil)
        let prefix = Data(repeating: 0, count: 50)
        #expect(ZipComment.comment(inEndOf: prefix + Self.record(comment: [65], directorySize: 40, directoryOffset: 10)) == Data([65]))
        #expect(ZipComment.comment(inEndOf: Self.record(comment: [65], directorySize: 40, directoryOffset: 10), windowOffset: 1_000) == Data([65]))
        // ZIP64 placeholders say nothing about where the directory is.
        #expect(ZipComment.comment(inEndOf: Self.record(comment: [65], directorySize: 0xFFFF_FFFF, directoryOffset: 0xFFFF_FFFF)) == Data([65]))
    }

    /// A comment that contains a record of its own: the whole comment is found when the real
    /// record's length reaches the end, whichever the search meets first.
    @Test func commentContainingARecord() throws {
        let inner = Self.record(comment: Array("inner".utf8))
        let outer = Self.record(comment: Array("outer ".utf8) + [UInt8](inner))
        let found = try #require(ZipComment.comment(inEndOf: outer))
        #expect(found == Data("inner".utf8) || found == Data("outer ".utf8) + inner)
    }

    @Test func longestCommentIsReadWhole() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stow-comment-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let comment = [UInt8](repeating: 0x61, count: ZipComment.maximumLength)
        let file = folder.appending(path: "x.zip")
        try (Data(repeating: 7, count: 300) + Self.record(comment: comment, directorySize: 100, directoryOffset: 200) + Data("tail".utf8)).write(to: file)
        #expect(ZipComment.read(atPath: file.path, tailSize: 4) == Data(comment))
        #expect(ZipComment.read(atPath: file.path) == nil)
        #expect(ZipComment.read(atPath: file.path, tailSize: 1 << 40) == nil)
        #expect(ZipComment.read(atPath: folder.appending(path: "missing.zip").path) == nil)
    }

    @Test func decodesUTF8ThenTheChosenOrLikeliestEncoding() throws {
        #expect(ArchiveComment.text(from: Data("Bonjour, 你好".utf8)) == "Bonjour, 你好")
        let gbk = try #require("压缩包的说明文件".data(using: NameEncoding.named("gbk")!.encoding))
        #expect(ArchiveComment.text(from: gbk) == "压缩包的说明文件")
        let sjis = try #require("写真の説明".data(using: NameEncoding.named("sjis")!.encoding))
        #expect(ArchiveComment.text(from: sjis, encoding: NameEncoding.named("sjis")) == "写真の説明")
        // Bytes no encoding reads cleanly still come back as some text, never a crash.
        #expect(ArchiveComment.text(from: Data([0xFF, 0xFE, 0x41, 0x80, 0x81])) != nil)
    }

    @Test func emptyAndBlankCommentsShowNothing() {
        #expect(ArchiveComment.text(from: Data()) == nil)
        #expect(ArchiveComment.text(from: Data(" \r\n\t\n".utf8)) == nil)
        #expect(ArchiveComment.text(from: Data([0, 0x41, 0x42])) == nil)
    }

    @Test func textIsPlain() {
        #expect(ArchiveComment.text(from: Data("one\r\ntwo\rthree\n\n\nfour  \n\n".utf8)) == "one\ntwo\nthree\n\n\nfour")
        // Terminal codes, a right-to-left override and a zero byte: none survives, the words do.
        #expect(ArchiveComment.text(from: Data("\u{1B}[31mred\u{07} \u{202E}txt.exe".utf8)) == "[31mred txt.exe")
        #expect(ArchiveComment.text(from: Data("kept\u{0}dropped".utf8)) == "kept")
        #expect(ArchiveComment.text(from: Data("\tindented [link](https://example.com) **bold**".utf8))
                == "\tindented [link](https://example.com) **bold**")
    }

    @Test func listingCarriesTheCommentOverTheWire() throws {
        let listing = ArchiveListing(type: "zip", entries: [], comment: Data([0xC4, 0xE3, 0x0A]))
        let decoded = try JSONDecoder.engine.decode(ArchiveListing.self, from: JSONEncoder.engine.encode(listing))
        #expect(decoded.comment == Data([0xC4, 0xE3, 0x0A]))
        // One without a comment says nothing of it.
        let plain = Data(#"{"version":5,"type":"zip","entries":""}"#.utf8)
        #expect(try JSONDecoder.engine.decode(ArchiveListing.self, from: plain).comment == nil)
    }

    /// A ZIP-shaped file: `prefix` bytes, then an end-of-central-directory record. The directory
    /// figures sit inside that prefix, so the record is one this reader accepts.
    private func scratchZip(comment: [UInt8] = [], directorySize: UInt32 = 10, directoryOffset: UInt32 = 20, prefix: Int = 30) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stow-comment-write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "x.zip")
        let bytes = Data(repeating: 1, count: prefix) + Self.record(comment: comment, directorySize: directorySize, directoryOffset: directoryOffset)
        try bytes.write(to: file)
        return file
    }

    private func removeScratch(_ file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    /// #395: what the pack sheet stores is what Archive Info shows, including ASCII and Chinese.
    @Test func storesAsciiAndChineseOnAZip() throws {
        let typed = "Hello, 你好\r\nSecond line"
        let shown = "Hello, 你好\nSecond line"
        let file = try scratchZip()
        defer { removeScratch(file) }
        let bytes = try #require(ZipComment.encoded(ArchiveComment.plain(typed)))
        try ZipComment.attach(bytes, toFileAt: file.path)
        let read = try #require(ZipComment.read(atPath: file.path))
        #expect(read == Data(shown.utf8))
        #expect(ArchiveComment.text(from: read) == shown)
    }

    /// A blank field writes nothing: no empty comment record, and the bytes stay as they were.
    @Test func omitsABlankComment() throws {
        let file = try scratchZip()
        defer { removeScratch(file) }
        let before = try Data(contentsOf: file)
        #expect(ZipComment.encoded(ArchiveComment.plain("")) == nil)
        #expect(ZipComment.encoded(ArchiveComment.plain(" \n\t")) == nil)
        try ZipComment.attach(Data(), toFileAt: file.path)
        #expect(try Data(contentsOf: file) == before)
        #expect(ZipComment.read(atPath: file.path) == nil)
    }

    /// A 7-Zip `-v` volume is a byte split. The last part holds the end record, and the directory
    /// offset counts from the start of the whole archive, so it lies past this part. The comment
    /// is stored there and reads back once the earlier bytes are in front of it again.
    @Test func storesACommentOnAVolumeTail() throws {
        let tail = try scratchZip(directorySize: 8, directoryOffset: 1_000, prefix: 8)
        defer { removeScratch(tail) }
        let bytes = Data("Last volume 末卷".utf8)
        try ZipComment.attach(bytes, toFileAt: tail.path)
        // This part alone is not a complete ZIP, so reading it does not report a comment.
        #expect(ZipComment.read(atPath: tail.path) == nil)
        let whole = Data(repeating: 2, count: 1_000) + (try Data(contentsOf: tail))
        #expect(ZipComment.comment(inEndOf: whole) == bytes)
        #expect(ArchiveComment.text(from: bytes) == "Last volume 末卷")
    }

    /// ZIP64 leaves 0xFFFFFFFF in the classic record and keeps the comment on that same record.
    @Test func storesACommentOnAZip64EndRecord() throws {
        let file = try scratchZip(directorySize: 0xFFFF_FFFF, directoryOffset: 0xFFFF_FFFF, prefix: 80)
        defer { removeScratch(file) }
        let bytes = try #require(ZipComment.encoded("ZIP64 注释"))
        try ZipComment.attach(bytes, toFileAt: file.path)
        #expect(ZipComment.read(atPath: file.path) == bytes)
        #expect(ArchiveComment.text(from: bytes) == "ZIP64 注释")
    }

    /// Replacing a comment drops the old bytes instead of leaving them after the new ones.
    @Test func replacingACommentDropsTheOldBytes() throws {
        let file = try scratchZip(comment: Array("old comment".utf8))
        defer { removeScratch(file) }
        let bytes = Data("new 新".utf8)
        try ZipComment.attach(bytes, toFileAt: file.path)
        #expect(ZipComment.read(atPath: file.path) == bytes)
        #expect(try Data(contentsOf: file).range(of: Data("old".utf8)) == nil)
    }

    /// The ZIP limit is 65,535 bytes. A character that would cross it is left off, whole.
    @Test func cutsACommentOnACharacterBoundary() throws {
        let fitted = String(repeating: "你", count: 21_845) // 3 × 21,845 = 65,535
        let text = fitted + "🙂尾"
        let bytes = try #require(ZipComment.encoded(text))
        #expect(bytes.count == ZipComment.maximumLength)
        #expect(String(data: bytes, encoding: .utf8) == fitted)
        let almost = String(repeating: "你", count: 21_844) + "🙂"
        let shorter = try #require(ZipComment.encoded(almost))
        #expect(shorter.count == 21_844 * 3)
        #expect(String(data: shorter, encoding: .utf8) == String(repeating: "你", count: 21_844))
        let file = try scratchZip()
        defer { removeScratch(file) }
        try ZipComment.attach(bytes, toFileAt: file.path)
        #expect(ArchiveComment.text(from: try #require(ZipComment.read(atPath: file.path))) == fitted)
        #expect(throws: ZipComment.WriteError.tooLong) {
            try ZipComment.attach(Data(repeating: 0x61, count: ZipComment.maximumLength + 1), toFileAt: file.path)
        }
    }

    /// A file with no end record is refused, and nothing in it changes.
    @Test func leavesANonZipUntouched() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stow-comment-write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "notes.txt")
        let before = Data(repeating: 9, count: 40)
        try before.write(to: file)
        #expect(throws: ZipComment.WriteError.notAZip) {
            try ZipComment.attach(Data("Hi".utf8), toFileAt: file.path)
        }
        #expect(try Data(contentsOf: file) == before)
        let misplaced = try scratchZip(directorySize: 40, directoryOffset: 40, prefix: 30)
        defer { removeScratch(misplaced) }
        let original = try Data(contentsOf: misplaced)
        #expect(throws: ZipComment.WriteError.notAZip) {
            try ZipComment.attach(Data("Hi".utf8), toFileAt: misplaced.path)
        }
        #expect(try Data(contentsOf: misplaced) == original)
    }

    /// 7z, tar, disk images and the rest must not carry a ZIP comment. A blank ZIP field omits it.
    @Test func onlyZipFormatKeepsAComment() {
        let text = "Hello, 你好"
        var options = PackOptions()
        #expect(options.storedZipComment(text) == Data(text.utf8))
        for format in PackFormat.allCases where format != .zip {
            options.setFormat(format)
            #expect(options.storedZipComment(text) == nil)
        }
        options.setFormat(.zip)
        #expect(options.storedZipComment(" \n\t") == nil)
        #expect(options.storedZipComment("") == nil)
    }

    /// An older create request has no comment field. A new one keeps the bytes.
    @Test func createRequestCarriesTheCommentWhenSet() throws {
        let bare = CreateRequest(operationID: "x", archiveName: "P", format: .zip)
        let decoded = try JSONDecoder.engine.decode(CreateRequest.self, from: JSONEncoder.engine.encode(bare))
        #expect(decoded.archiveComment == nil)
        var request = bare
        request.archiveComment = Data("Hello, 你好".utf8)
        let round = try JSONDecoder.engine.decode(CreateRequest.self, from: JSONEncoder.engine.encode(request))
        #expect(round.archiveComment == Data("Hello, 你好".utf8))
        #expect(round.format == .zip)
        let old = Data("""
        {"version":5,"operationID":"x","archiveName":"P","format":"zip","level":5,"keepsMacMetadata":false,"encryptFilenames":true,"verify":false,"diskImageFilesystem":"hfsPlus","diskImageApplicationsLink":false,"diskImageFinderChrome":false}
        """.utf8)
        #expect(try JSONDecoder.engine.decode(CreateRequest.self, from: old).archiveComment == nil)
    }
}

@Suite("ZIP comment through 7-Zip", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
struct ArchiveCommentEngineTests {
    private func zip(comment: Data?, tail: Data = Data()) throws -> (folder: URL, archive: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stow-comment-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: folder.appending(path: "real.txt"))
        let archive = folder.appending(path: "x.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder
        zip.arguments = ["-q", "-X", "x.zip", "real.txt"]
        try zip.run()
        zip.waitUntilExit()
        var bytes = try Data(contentsOf: archive)
        if let comment {
            bytes.replaceSubrange((bytes.count - 2)..., with: [UInt8(comment.count & 0xFF), UInt8(comment.count >> 8)])
            bytes.append(comment)
        }
        try (bytes + tail).write(to: archive)
        return (folder, archive)
    }

    @Test func commentReachesTheArchiveUnchangedOnDisk() async throws {
        let comment = Data("Shipped by the studio.\r\nSecond line: 你好\n".utf8)
        let (folder, archive) = try zip(comment: comment)
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: archive)
        let listing = try await SevenZip.bundled()!.list(.file(archive))
        #expect(listing.comment == comment)
        #expect(Archive(listing: listing, url: archive).comment == "Shipped by the studio.\nSecond line: 你好")
        #expect(try Data(contentsOf: archive) == before)
    }

    @Test func legacyEncodedCommentFollowsTheNamesEncoding() async throws {
        let big5 = try #require(NameEncoding.named("big5"))
        let comment = try #require("壓縮檔說明".data(using: big5.encoding))
        let (folder, archive) = try zip(comment: comment)
        defer { try? FileManager.default.removeItem(at: folder) }
        let listing = try await SevenZip.bundled()!.list(.file(archive))
        #expect(listing.comment == comment)
        #expect(Archive(listing: listing, url: archive, nameEncoding: big5).comment == "壓縮檔說明")
    }

    @Test func noCommentAndOtherFormatsHaveNone() async throws {
        let (folder, archive) = try zip(comment: nil)
        defer { try? FileManager.default.removeItem(at: folder) }
        let listing = try await SevenZip.bundled()!.list(.file(archive))
        #expect(listing.comment == nil)
        #expect(Archive(listing: listing, url: archive).comment == nil)
    }

    /// #396: saving a comment only rewrites that field. 7-Zip still lists the file, then a clear removes it.
    @Test func savedCommentStaysListableAndClearRemovesIt() async throws {
        let comment = Data("old".utf8)
        let (folder, archive) = try zip(comment: comment)
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: archive)
        try ZipCommentSave.replace(comment: Data("Shipped\n你好".utf8), at: archive)
        let listing = try await SevenZip.bundled()!.list(.file(archive))
        #expect(listing.comment == Data("Shipped\n你好".utf8))
        #expect(listing.entries.contains { $0.path == "real.txt" && $0.size == 3 && !$0.isEncrypted })
        let changed = try Data(contentsOf: archive)
        let preserved = before.count - 2 - comment.count
        #expect(changed.prefix(preserved) == before.prefix(preserved))
        try ZipCommentSave.replace(comment: Data(), at: archive)
        let cleared = try await SevenZip.bundled()!.list(.file(archive))
        #expect(cleared.comment == nil)
        #expect(cleared.entries.contains { $0.path == "real.txt" && $0.size == 3 })
        #expect(try Data(contentsOf: archive).prefix(preserved) == before.prefix(preserved))
    }
}

/// #396: Archive Info writes a ZIP comment only on Save, by an atomic replace of that one field.
struct ArchiveCommentSaveTests {
    private let entries: [(String, Data)] = [("a.txt", Data("abc".utf8)), ("b.txt", Data("zz".utf8))]

    private func file(_ bytes: Data) throws -> (folder: URL, archive: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stow-comment-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = folder.appending(path: "notes.zip")
        try bytes.write(to: archive)
        return (folder, archive)
    }

    /// #38: a full disk is a reason of its own, and named. `scripts/stress-full-disk.sh` fills real ones.
    @Test func aFullDiskIsNamed() throws {
        for error in [POSIXError(.ENOSPC), POSIXError(.EDQUOT), CocoaError(.fileWriteOutOfSpace), EngineError(errno: ENOSPC)] as [any Error] {
            #expect(ZipCommentSave.Failure(error) == .diskFull)
        }
        #expect(ZipCommentSave.Failure(POSIXError(.EACCES)) == .io)
        #expect(ZipCommentSave.Failure(ZipCommentSave.Failure.unsafe) == .unsafe)
        let home = FileManager.default.temporaryDirectory
        let message = BrowserModel.commentSaveMessage(.diskFull, for: home)
        #expect(message.contains("“\(try #require(Failure.volumeName(home)))”"))
        #expect(message != BrowserModel.commentSaveMessage(.io, for: home))
    }

    @Test func openingDoesNotRewriteAndSaveReplacesThenClears() async throws {
        let original = ZipBytes.archive(entries: entries, comment: Data("old".utf8))
        let (folder, archive) = try file(original)
        defer { try? FileManager.default.removeItem(at: folder) }
        let listing = ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "a.txt", isFolder: false, size: 3),
            ListedEntry(path: "b.txt", isFolder: false, size: 2),
        ], comment: Data("old".utf8))
        let model = BrowserModel(archive: Archive(listing: listing, url: archive))
        let archiveID = model.archive.id
        #expect(model.archive.comment == "old")
        #expect(try Data(contentsOf: archive) == original)
        #expect(await model.saveArchiveComment("old") == nil)
        #expect(try Data(contentsOf: archive) == original)

        #expect(await model.saveArchiveComment("Hello 你好") == nil)
        #expect(model.archive.comment == "Hello 你好")
        #expect(model.archive.id == archiveID)
        #expect(model.level.savedArchive.comment == "Hello 你好")
        #expect(ZipComment.read(atPath: archive.path) == Data("Hello 你好".utf8))
        #expect(model.archive.source?.listing?.comment == Data("Hello 你好".utf8))
        let preserved = original.count - 2 - 3
        #expect(try Data(contentsOf: archive).prefix(preserved) == original.prefix(preserved))

        #expect(await model.saveArchiveComment("one\r\ntwo  ") == nil)
        #expect(model.archive.comment == "one\ntwo")
        #expect(ZipComment.read(atPath: archive.path) == Data("one\ntwo".utf8))

        #expect(await model.saveArchiveComment("   \n") == nil)
        #expect(model.archive.comment == nil)
        #expect(ZipComment.read(atPath: archive.path) == nil)
        #expect(try Data(contentsOf: archive) == ZipBytes.archive(entries: entries, comment: Data()))
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.editSession.changedOnDisk == false)
        model.readNames(as: nil)
        #expect(model.archive.comment == nil)
        #expect(model.level.savedArchive.comment == nil)
    }

    @Test func chineseCommentSurvivesAnotherReadingOfTheNames() async throws {
        let (folder, archive) = try file(ZipBytes.archive(entries: entries, comment: Data()))
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BrowserModel(archive: Archive(listing: ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "a.txt", isFolder: false, size: 3)
        ]), url: archive))
        #expect(await model.saveArchiveComment("压缩包注释") == nil)
        model.readNames(as: nil)
        #expect(model.archive.comment == "压缩包注释")
        #expect(model.level.savedArchive.comment == "压缩包注释")
        #expect(ZipComment.read(atPath: archive.path) == Data("压缩包注释".utf8))
    }

    @Test func encryptedPendingAndOtherFormatsLeaveTheFileAlone() async throws {
        let original = ZipBytes.archive(entries: entries, comment: Data("keep".utf8))
        let (folder, archive) = try file(original)
        defer { try? FileManager.default.removeItem(at: folder) }
        var encrypted = Archive(listing: ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "a.txt", isFolder: false, size: 3, isEncrypted: true)
        ], comment: Data("keep".utf8)), url: archive)
        #expect(encrypted.isEncrypted)
        let locked = BrowserModel(archive: encrypted)
        let refusal = await locked.saveArchiveComment("new")
        #expect(refusal == String(localized: "This archive is encrypted, so its comment can’t be changed."))
        #expect(try Data(contentsOf: archive) == original)

        let open = BrowserModel(archive: Archive(listing: ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "a.txt", isFolder: false, size: 3)
        ], comment: Data("keep".utf8)), url: archive))
        open.editSession.rename("a.txt", to: "c.txt")
        #expect(open.editSession.isEdited)
        let blocked = await open.saveArchiveComment("new")
        #expect(blocked == String(localized: "Save or discard the other changes to this archive before changing its comment."))
        #expect(try Data(contentsOf: archive) == original)

        let seven = BrowserModel(archive: Archive(listing: ArchiveListing(type: "7z", entries: []), url: archive))
        // A non-ZIP model must not be offered a writer even when the bytes happen to be a ZIP.
        #expect(await seven.saveArchiveComment("new") == String(localized: "This file isn’t a ZIP archive, so its comment wasn’t changed."))
        #expect(try Data(contentsOf: archive) == original)
    }

    @Test func writerRoundTripAndRefusalsDoNotDamageTheArchive() throws {
        let original = ZipBytes.archive(entries: entries, comment: Data("old".utf8))
        let (folder, archive) = try file(original)
        defer { try? FileManager.default.removeItem(at: folder) }
        let preserved = original.count - 2 - 3

        try ZipCommentSave.replace(comment: Data("Hello 你好".utf8), at: archive)
        #expect(ZipComment.read(atPath: archive.path) == Data("Hello 你好".utf8))
        let saved = try Data(contentsOf: archive)
        #expect(saved.prefix(preserved) == original.prefix(preserved))
        #expect(saved.range(of: Data("abc".utf8)) != nil && saved.range(of: Data("zz".utf8)) != nil)

        try ZipCommentSave.replace(comment: Data("Hello 你好".utf8), at: archive)
        let stable = try Data(contentsOf: archive)
        try ZipCommentSave.replace(comment: Data("Hello 你好".utf8), at: archive)
        #expect(try Data(contentsOf: archive) == stable)

        try ZipCommentSave.replace(comment: Data(), at: archive)
        #expect(ZipComment.read(atPath: archive.path) == nil)
        #expect(try Data(contentsOf: archive) == ZipBytes.archive(entries: entries, comment: Data()))

        let longest = Data(repeating: 0x61, count: ZipComment.maximumLength)
        try ZipCommentSave.replace(comment: longest, at: archive)
        #expect(ZipComment.read(atPath: archive.path) == longest)
        let full = try Data(contentsOf: archive)
        #expect(throws: ZipCommentSave.Failure.tooLong) {
            try ZipCommentSave.replace(comment: longest + Data([0x62]), at: archive)
        }
        #expect(try Data(contentsOf: archive) == full)

        let encrypted = ZipBytes.archive(entries: [("a.txt", Data("abc".utf8))], comment: Data("old".utf8), encrypted: true)
        try encrypted.write(to: archive)
        #expect(throws: ZipCommentSave.Failure.encrypted) {
            try ZipCommentSave.replace(comment: Data("new".utf8), at: archive)
        }
        #expect(try Data(contentsOf: archive) == encrypted)

        var strong = ZipBytes.archive(entries: entries, comment: Data("old".utf8))
        let cd = strong.range(of: Data([0x50, 0x4B, 0x01, 0x02]))!
        strong[cd.lowerBound + 8] = 0x40
        try strong.write(to: archive)
        #expect(throws: ZipCommentSave.Failure.encrypted) {
            try ZipCommentSave.replace(comment: Data("new".utf8), at: archive)
        }
        #expect(try Data(contentsOf: archive) == strong)

        let split = ZipBytes.archive(entries: entries, comment: Data("old".utf8), disk: 1)
        try split.write(to: archive)
        #expect(throws: ZipCommentSave.Failure.unsafe) {
            try ZipCommentSave.replace(comment: Data("new".utf8), at: archive)
        }
        #expect(try Data(contentsOf: archive) == split)

        let zip64 = ZipBytes.zip64(entries: entries, comment: Data("old".utf8))
        try zip64.write(to: archive)
        try ZipCommentSave.replace(comment: Data("注释".utf8), at: archive)
        #expect(ZipComment.read(atPath: archive.path) == Data("注释".utf8))
        let eocd = zip64.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)!
        #expect(try Data(contentsOf: archive).prefix(eocd.lowerBound + 20) == zip64.prefix(eocd.lowerBound + 20))
        let manyDisks = ZipBytes.zip64(entries: entries, comment: Data("old".utf8), disks: 2)
        try manyDisks.write(to: archive)
        #expect(throws: ZipCommentSave.Failure.unsafe) {
            try ZipCommentSave.replace(comment: Data("x".utf8), at: archive)
        }
        #expect(try Data(contentsOf: archive) == manyDisks)

        let tailed = original + Data("TAIL".utf8)
        try tailed.write(to: archive)
        try ZipCommentSave.replace(comment: Data("new".utf8), at: archive, tailSize: 4)
        let withTail = try Data(contentsOf: archive)
        #expect(withTail.suffix(4) == Data("TAIL".utf8))
        #expect(ZipComment.read(atPath: archive.path, tailSize: 4) == Data("new".utf8))
        #expect(withTail.prefix(preserved) == original.prefix(preserved))

        try original.write(to: archive)
        #expect(throws: ZipCommentSave.Failure.io) {
            try ZipCommentSave.replace(comment: Data("x".utf8), at: archive, fault: .failBeforeReplace)
        }
        #expect(try Data(contentsOf: archive) == original)
        let names = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent)
        #expect(names.allSatisfy { !$0.contains("stow-comment") })

        try Data("not a zip".utf8).write(to: archive)
        let garbage = try Data(contentsOf: archive)
        #expect(throws: ZipCommentSave.Failure.notAZip) {
            try ZipCommentSave.replace(comment: Data("x".utf8), at: archive)
        }
        #expect(try Data(contentsOf: archive) == garbage)

        let link = folder.appending(path: "link.zip")
        try original.write(to: archive)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
        try ZipCommentSave.replace(comment: Data("x".utf8), at: link)
        #expect(ZipComment.read(atPath: archive.path) == Data("x".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == archive.path)
        #expect(throws: ZipCommentSave.Failure.io) {
            try ZipCommentSave.replace(comment: Data("x".utf8), at: folder)
        }
        let missing = folder.appending(path: "missing.zip")
        #expect(throws: ZipCommentSave.Failure.io) {
            try ZipCommentSave.replace(comment: Data("x".utf8), at: missing)
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    /// Most apps save by putting a new file in the place of the old one. Stow still had the old one open, so it
    /// saw no change, and its copy replaced what they had just saved.
    @Test func anArchiveReplacedWhileTheCommentIsWrittenStays() throws {
        let (folder, archive) = try file(ZipBytes.archive(entries: entries, comment: Data()))
        defer { try? FileManager.default.removeItem(at: folder) }
        let newer = ZipBytes.archive(entries: [("c.txt", Data("from another app".utf8))], comment: Data())
        #expect(throws: ZipCommentSave.Failure.io) {
            try ZipCommentSave.replace(comment: Data("x".utf8), at: archive, fault: .meanwhile {
                try? newer.write(to: archive, options: .atomic)
            })
        }
        #expect(try Data(contentsOf: archive) == newer)
        #expect(TemporaryFolder.contents(of: folder) == ["notes.zip"])
    }

    @Test func samplesAndOtherFormatsDoNotOfferAnEditor() throws {
        let sample = SampleArchive.make()
        #expect(sample.format == .zip)
        #expect(sample.source == nil)
        #expect(!ArchiveInfoView.offersCommentEditor(sample))
        let seven = Archive(name: "notes.7z", format: .sevenZip, files: [])
        #expect(!ArchiveInfoView.offersCommentEditor(seven))
        let folder = FileManager.default.temporaryDirectory.appending(path: "stow-comment-offer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appending(path: "notes.zip")
        try Data().write(to: archive)
        let zip = Archive(listing: ArchiveListing(type: "zip", entries: []), url: archive)
        #expect(ArchiveInfoView.offersCommentEditor(zip))
        var locked = zip
        locked.isEncrypted = true
        #expect(!ArchiveInfoView.offersCommentEditor(locked))
    }
}

/// A stored ZIP, small enough to assert byte-for-byte, including a ZIP64 end record.
private enum ZipBytes {
    static func archive(entries: [(String, Data)], comment: Data, encrypted: Bool = false, disk: UInt16 = 0) -> Data {
        var parts: [Data] = []
        var central = Data()
        for (name, data) in entries {
            let offset = UInt32(parts.reduce(0) { $0 + $1.count })
            parts.append(local(name: name, data: data, encrypted: encrypted))
            central.append(directory(name: name, data: data, offset: offset, encrypted: encrypted))
        }
        let cdOffset = UInt32(parts.reduce(0) { $0 + $1.count })
        parts.append(central)
        parts.append(eocd(entries: UInt16(entries.count), cdSize: UInt32(central.count), cdOffset: cdOffset, comment: comment, disk: disk))
        return parts.reduce(into: Data()) { $0.append($1) }
    }

    static func zip64(entries: [(String, Data)], comment: Data, disks: UInt32 = 1) -> Data {
        var parts: [Data] = []
        var central = Data()
        for (name, data) in entries {
            let offset = UInt32(parts.reduce(0) { $0 + $1.count })
            parts.append(local(name: name, data: data, encrypted: false))
            central.append(directory(name: name, data: data, offset: offset, encrypted: false))
        }
        let cdOffset = UInt64(parts.reduce(0) { $0 + $1.count })
        parts.append(central)
        let eocd64Offset = UInt64(parts.reduce(0) { $0 + $1.count })
        var record = Data()
        record.append(le32(0x06064b50))
        record.append(le64(44))
        record.append(le16(45))
        record.append(le16(45))
        record.append(le32(0))
        record.append(le32(0))
        record.append(le64(UInt64(entries.count)))
        record.append(le64(UInt64(entries.count)))
        record.append(le64(UInt64(central.count)))
        record.append(le64(cdOffset))
        var locator = Data()
        locator.append(le32(0x07064b50))
        locator.append(le32(0))
        locator.append(le64(eocd64Offset))
        locator.append(le32(disks))
        parts.append(record)
        parts.append(locator)
        parts.append(eocd(entries: 0xFFFF, cdSize: 0xFFFF_FFFF, cdOffset: 0xFFFF_FFFF, comment: comment, disk: 0xFFFF, entriesOnDisk: 0xFFFF))
        return parts.reduce(into: Data()) { $0.append($1) }
    }

    private static func local(name: String, data: Data, encrypted: Bool) -> Data {
        let nameBytes = Data(name.utf8)
        var bytes = Data()
        bytes.append(le32(0x04034b50))
        bytes.append(le16(20))
        bytes.append(le16(encrypted ? 1 : 0))
        bytes.append(le16(0))
        bytes.append(le16(0))
        bytes.append(le16(0))
        bytes.append(le32(crc32(data)))
        bytes.append(le32(UInt32(data.count)))
        bytes.append(le32(UInt32(data.count)))
        bytes.append(le16(UInt16(nameBytes.count)))
        bytes.append(le16(0))
        bytes.append(nameBytes)
        bytes.append(data)
        return bytes
    }

    private static func directory(name: String, data: Data, offset: UInt32, encrypted: Bool) -> Data {
        let nameBytes = Data(name.utf8)
        var bytes = Data()
        bytes.append(le32(0x02014b50))
        bytes.append(le16(20))
        bytes.append(le16(20))
        bytes.append(le16(encrypted ? 1 : 0))
        bytes.append(le16(0))
        bytes.append(le16(0))
        bytes.append(le16(0))
        bytes.append(le32(crc32(data)))
        bytes.append(le32(UInt32(data.count)))
        bytes.append(le32(UInt32(data.count)))
        bytes.append(le16(UInt16(nameBytes.count)))
        bytes.append(le16(0))
        bytes.append(le16(0))
        bytes.append(le16(0))
        bytes.append(le16(0))
        bytes.append(le32(0))
        bytes.append(le32(offset))
        bytes.append(nameBytes)
        return bytes
    }

    private static func eocd(entries: UInt16, cdSize: UInt32, cdOffset: UInt32, comment: Data, disk: UInt16, entriesOnDisk: UInt16? = nil) -> Data {
        var bytes = Data()
        bytes.append(le32(0x06054b50))
        bytes.append(le16(disk))
        bytes.append(le16(disk == 0xFFFF ? 0xFFFF : 0))
        bytes.append(le16(entriesOnDisk ?? entries))
        bytes.append(le16(entries))
        bytes.append(le32(cdSize))
        bytes.append(le32(cdOffset))
        bytes.append(le16(UInt16(comment.count)))
        bytes.append(comment)
        return bytes
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return ~crc
    }

    private static func le16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
    private static func le32(_ value: UInt32) -> Data {
        Data((0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) })
    }
    private static func le64(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8((value >> (8 * $0)) & 0xFF) })
    }
}
