import Foundation

/// The comment a ZIP carries for the whole archive (#327, #395): the bytes after its end-of-central-
/// directory record, at most 65,535 of them. Read from the file itself, never from 7-Zip's listing,
/// which decodes them as DOS text, stops at the first zero byte and prints them among its own
/// output. Reading changes nothing. Writing (#395) sets that same field on a ZIP Stow just created,
/// including one that ends with a ZIP64 record: the comment still lives on the classic record at
/// the end of the file.
nonisolated enum ZipComment {
    static let maximumLength = 0xFFFF
    private static let recordLength = 22

    enum WriteError: Error, Equatable {
        /// Nothing here is a ZIP end-of-central-directory record a comment can be attached to.
        case notAZip
        /// `maximumLength` bytes is the ZIP format's limit.
        case tooLong
    }

    /// UTF-8 to store for `text`, or nil when there is nothing to store. Cut on a character
    /// boundary so the result fits `maximumLength`. A zero byte would end the comment for readers.
    static func encoded(_ text: String) -> Data? {
        guard !text.isEmpty else { return nil }
        var data = Data()
        data.reserveCapacity(min(text.utf8.count, maximumLength))
        for scalar in text.unicodeScalars where scalar.value != 0 {
            let piece = Data(String(scalar).utf8)
            if data.count + piece.count > maximumLength { break }
            data.append(piece)
        }
        return data.isEmpty ? nil : data
    }

    /// Writes `comment` onto the end-of-central-directory record, replacing one that is already
    /// there. An empty `comment` leaves the file untouched. The record must already end the file.
    /// A 7-Zip volume is only the tail of the ZIP, so the directory offset may point into an
    /// earlier part; the comment is still written on the record that ends this file.
    static func attach(_ comment: Data, toFileAt path: String) throws {
        guard comment.count <= maximumLength else { throw WriteError.tooLong }
        guard !comment.isEmpty else { return }
        guard let handle = FileHandle(forUpdatingAtPath: path) else { throw WriteError.notAZip }
        defer { try? handle.close() }
        let size: UInt64
        do { size = try handle.seekToEnd() } catch { throw WriteError.notAZip }
        let end = Int64(size)
        guard end >= Int64(recordLength) else { throw WriteError.notAZip }
        let start = max(end - Int64(recordLength + maximumLength), 0)
        let record: CentralDirectoryEnd
        do {
            try handle.seek(toOffset: UInt64(start))
            guard let read = try handle.read(upToCount: Int(end - start)), read.count == Int(end - start),
                  let found = writableEnd(in: read, windowOffset: start) else { throw WriteError.notAZip }
            record = found
        } catch let error as WriteError {
            throw error
        } catch {
            throw WriteError.notAZip
        }
        let recordStart = UInt64(start) + UInt64(record.index)
        let commentStart = recordStart + UInt64(recordLength)
        do {
            try handle.truncate(atOffset: commentStart)
            let length = UInt16(comment.count)
            try handle.seek(toOffset: recordStart + 20)
            try handle.write(contentsOf: Data([UInt8(length & 0xFF), UInt8(length >> 8)]))
            try handle.seek(toOffset: commentStart)
            try handle.write(contentsOf: comment)
        } catch {
            throw WriteError.notAZip
        }
    }

    /// `tailSize` is what the listing reported as bytes after the archive's end: the record is
    /// looked for before them. Nil for a file that isn't a single ZIP ending where it should, or
    /// has no comment.
    static func read(atPath path: String, tailSize: Int64 = 0) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let end = Int64(size) - max(tailSize, 0)
        guard end >= Int64(recordLength) else { return nil }
        let start = max(end - Int64(recordLength + maximumLength), 0)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil,
              let window = try? handle.read(upToCount: Int(end - start)), window.count == Int(end - start) else { return nil }
        return comment(inEndOf: window, windowOffset: start)
    }

    /// `window` is the archive's last bytes, ending exactly where the archive ends. The record is
    /// the last one whose comment runs to that end and whose central directory lies before it.
    static func comment(inEndOf window: Data, windowOffset: Int64 = 0) -> Data? {
        guard let end = centralDirectoryEnd(in: window, windowOffset: windowOffset), end.commentLength > 0 else { return nil }
        return Data(window[(end.index + recordLength)...])
    }

    private struct CentralDirectoryEnd {
        var index: Int
        var commentLength: Int
    }

    /// The record to write. Reading stays strict: a single ZIP must keep its central directory
    /// before the record. A volume part fails that check, because the offset counts from the
    /// start of the whole archive and can lie past this file. Patching is still safe when the
    /// record's comment runs to the end of the file and the directory starts in an earlier part.
    private static func writableEnd(in window: Data, windowOffset: Int64) -> CentralDirectoryEnd? {
        if let found = centralDirectoryEnd(in: window, windowOffset: windowOffset) { return found }
        let bytes = [UInt8](window)
        guard bytes.count >= recordLength else { return nil }
        var index = bytes.count - recordLength
        while index >= 0 {
            defer { index -= 1 }
            guard bytes[index] == 0x50, bytes[index + 1] == 0x4B, bytes[index + 2] == 0x05, bytes[index + 3] == 0x06 else { continue }
            func field(_ offset: Int, _ length: Int) -> UInt64 {
                (0..<length).reduce(0) { $0 | UInt64(bytes[index + offset + $1]) << (8 * UInt64($1)) }
            }
            let length = Int(field(20, 2))
            guard index + recordLength + length == bytes.count else { continue }
            let directoryOffset = field(16, 4)
            guard directoryOffset != 0xFFFF_FFFF,
                  directoryOffset >= UInt64(windowOffset) + UInt64(bytes.count) else { continue }
            return CentralDirectoryEnd(index: index, commentLength: length)
        }
        return nil
    }

    /// The last end-of-central-directory record whose comment runs to the end of `window`.
    private static func centralDirectoryEnd(in window: Data, windowOffset: Int64) -> CentralDirectoryEnd? {
        let bytes = [UInt8](window)
        guard bytes.count >= recordLength else { return nil }
        var index = bytes.count - recordLength
        while index >= 0 {
            defer { index -= 1 }
            guard bytes[index] == 0x50, bytes[index + 1] == 0x4B, bytes[index + 2] == 0x05, bytes[index + 3] == 0x06 else { continue }
            func field(_ offset: Int, _ length: Int) -> UInt64 {
                (0..<length).reduce(0) { $0 | UInt64(bytes[index + offset + $1]) << (8 * UInt64($1)) }
            }
            let length = Int(field(20, 2))
            guard index + recordLength + length == bytes.count else { continue }
            // ZIP64 stores 0xFFFFFFFF here and the real figures in its own record.
            let directorySize = field(12, 4), directoryOffset = field(16, 4)
            if directorySize != 0xFFFF_FFFF, directoryOffset != 0xFFFF_FFFF,
               directorySize + directoryOffset > UInt64(windowOffset) + UInt64(index) { continue }
            return CentralDirectoryEnd(index: index, commentLength: length)
        }
        return nil
    }
}
