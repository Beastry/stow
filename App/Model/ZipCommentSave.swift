import Darwin
import Foundation

/// Writes a ZIP archive comment by splicing the end-of-central-directory field (#396).
/// The rest of the file — local headers, file data, the central directory, a self-extracting
/// stub, ZIP64 records and any trailing bytes — is copied unchanged. The result is written to a
/// temporary file and swapped into place, so a failure or a crash mid-save leaves the original
/// archive usable. Encrypted and split archives are refused before anything is written.
nonisolated enum ZipCommentSave {
    enum Failure: Error, Equatable {
        case notAZip
        case encrypted
        case unsafe
        case tooLong
        /// The archive's disk has no room for the copy that replaces it.
        case diskFull
        case io

        init(_ error: any Error) {
            self = error as? Failure ?? (EngineError(error).failure == .diskFull ? .diskFull : .io)
        }
    }

    /// Test hook. `failBeforeReplace` finishes the temporary file, then throws, without swapping.
    /// `meanwhile` is what someone else does to the archive while the copy is made.
    enum Fault: Sendable {
        case none
        case failBeforeReplace
        case meanwhile(@Sendable () -> Void)
    }

    private static let recordLength = 22
    private static let centralFixed = 46
    private static let eocd64Fixed = 56
    private static let locatorLength = 20

    /// Replaces the archive comment with `comment`. Empty data removes it. `tailSize` is the
    /// number of bytes after the archive that are not part of it (`ArchiveListing.tailSize`).
    /// Where `url` is a link, the file it leads to gets the comment and the link stays.
    static func replace(comment: Data, at url: URL, tailSize: Int64 = 0, fault: Fault = .none) throws(Failure) {
        let url = ArchiveSaver.file(at: url)
        guard comment.count <= ZipComment.maximumLength else { throw .tooLong }
        if Thread.isMainThread {
            let box = FailureBox()
            DispatchQueue.global(qos: .userInitiated).sync {
                box.failure = replaceResult(comment: comment, at: url, tailSize: tailSize, fault: fault)
            }
            if let failure = box.failure { throw failure }
            return
        }
        if let failure = replaceResult(comment: comment, at: url, tailSize: tailSize, fault: fault) {
            throw failure
        }
    }

    private nonisolated final class FailureBox: @unchecked Sendable {
        var failure: Failure?
    }

    private static func replaceResult(comment: Data, at url: URL, tailSize: Int64, fault: Fault) -> Failure? {
        do {
            try coordinatedReplace(comment: comment, at: url, tailSize: tailSize, fault: fault)
            return nil
        } catch {
            return Failure(error)
        }
    }

    private static func coordinatedReplace(comment: Data, at url: URL, tailSize: Int64, fault: Fault) throws(Failure) {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { throw Failure.unsafe }
            guard values.isRegularFile == true else { throw Failure.io }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw .io
        }

        let box = FailureBox()
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinated in
            box.failure = replaceResultUncoordinated(comment: comment, at: coordinated, tailSize: tailSize, fault: fault)
        }
        if let failure = box.failure { throw failure }
        if let coordinationError { throw Failure(coordinationError) }
    }

    /// `nil` when the file was left as requested, including a comment that already matched.
    private static func replaceResultUncoordinated(comment: Data, at url: URL, tailSize: Int64, fault: Fault) -> Failure? {
        do {
            try write(comment: comment, at: url, tailSize: tailSize, fault: fault)
            return nil
        } catch {
            return Failure(error)
        }
    }

    private static func write(comment: Data, at url: URL, tailSize: Int64, fault: Fault) throws(Failure) {
        let identity: FileIdentity
        do { identity = try FileIdentity(of: url) } catch { throw .io }
        let source: FileHandle
        do { source = try FileHandle(forReadingFrom: url) } catch { throw .io }
        defer { try? source.close() }
        let fileSize: Int64
        do {
            let end = try source.seekToEnd()
            guard end <= UInt64(Int64.max) else { throw Failure.unsafe }
            fileSize = Int64(end)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw .io
        }
        let tail = max(tailSize, 0)
        guard fileSize >= tail else { throw .notAZip }
        let archiveEnd = fileSize - tail
        guard archiveEnd >= Int64(recordLength) else { throw .notAZip }

        let windowLength = min(archiveEnd, Int64(recordLength + ZipComment.maximumLength))
        let windowStart = archiveEnd - windowLength
        let window = try read(source, count: Int(windowLength), at: UInt64(windowStart))
        guard let record = endRecord(in: window, windowOffset: windowStart) else { throw .notAZip }
        let directory = try directory(for: record, source: source)
        try ensureMutable(directory, source: source)

        let commentStart = record.fileOffset + Int64(recordLength)
        guard commentStart + Int64(record.commentLength) == archiveEnd else { throw .unsafe }
        if record.commentLength == comment.count {
            let existing = try read(source, count: comment.count, at: UInt64(commentStart))
            if existing == comment { return }
        }

        let staging = try makeStaging(for: url)
        defer { staging.cleanup() }
        // Beside the archive it's there already, empty.
        let fd = open(staging.file.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure(EngineError(errno: errno)) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        let lengthField = record.fileOffset + 20
        try copy(source, to: output, from: 0, count: lengthField)
        do {
            try output.write(contentsOf: Data([UInt8(comment.count & 0xFF), UInt8((comment.count >> 8) & 0xFF)]))
            if !comment.isEmpty { try output.write(contentsOf: comment) }
        } catch { throw Failure(error) }
        try copy(source, to: output, from: archiveEnd, count: fileSize - archiveEnd)
        do {
            try output.synchronize()
            try output.close()
        } catch { throw Failure(error) }
        let expected = lengthField + 2 + Int64(comment.count) + (fileSize - archiveEnd)
        let written = (try? staging.file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        guard written == expected else { throw .io }
        switch fault {
        case .none: break
        case .failBeforeReplace: throw .io
        case .meanwhile(let change): change()
        }
        // Someone else wrote the archive while the copy was made. Keep their file. Most apps put a new file in
        // its place, which the open one can't tell.
        guard (try? FileIdentity(of: url)) == identity else { throw .io }
        try? source.close()
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: staging.file, backupItemName: nil, options: [])
        } catch { throw Failure(error) }
    }

    private struct Record {
        var fileOffset: Int64
        var commentLength: Int
        var diskNumber: UInt32
        var cdDisk: UInt32
        var diskEntries: UInt32
        var totalEntries: UInt32
        var cdSize: UInt32
        var cdOffset: UInt32
    }

    private struct Directory {
        var offset: UInt64
        var size: UInt64
        var eocdOffset: Int64
    }

    /// The same record `ZipComment` reads: the last end-of-central-directory record whose comment
    /// runs to the end of `window` and whose central directory lies before it.
    private static func endRecord(in window: Data, windowOffset: Int64) -> Record? {
        guard window.count >= recordLength else { return nil }
        var index = window.count - recordLength
        while index >= 0 {
            defer { index -= 1 }
            guard window[index] == 0x50, window[index + 1] == 0x4B, window[index + 2] == 0x05, window[index + 3] == 0x06 else { continue }
            let length = Int(u16(window, index + 20))
            guard index + recordLength + length == window.count else { continue }
            let cdSize = u32(window, index + 12), cdOffset = u32(window, index + 16)
            if cdSize != 0xFFFF_FFFF, cdOffset != 0xFFFF_FFFF,
               UInt64(cdSize) + UInt64(cdOffset) > UInt64(windowOffset) + UInt64(index) { continue }
            return Record(fileOffset: windowOffset + Int64(index), commentLength: length,
                          diskNumber: u16(window, index + 4), cdDisk: u16(window, index + 6),
                          diskEntries: u16(window, index + 8), totalEntries: u16(window, index + 10),
                          cdSize: cdSize, cdOffset: cdOffset)
        }
        return nil
    }

    private static func directory(for record: Record, source: FileHandle) throws(Failure) -> Directory {
        let needsZip64 = record.cdSize == 0xFFFF_FFFF || record.cdOffset == 0xFFFF_FFFF
            || record.diskNumber == 0xFFFF || record.cdDisk == 0xFFFF
            || record.diskEntries == 0xFFFF || record.totalEntries == 0xFFFF
        if !needsZip64 {
            guard record.diskNumber == 0, record.cdDisk == 0, record.diskEntries == record.totalEntries else { throw .unsafe }
            return Directory(offset: UInt64(record.cdOffset), size: UInt64(record.cdSize), eocdOffset: record.fileOffset)
        }
        guard record.fileOffset >= Int64(locatorLength) else { throw .unsafe }
        let locator = try read(source, count: locatorLength, at: UInt64(record.fileOffset) - UInt64(locatorLength))
        guard locator.starts(with: [0x50, 0x4B, 0x06, 0x07]) else { throw .unsafe }
        let locatorDisk = u32(locator, 4), eocd64Offset = u64(locator, 8), disks = u32(locator, 16)
        guard locatorDisk == 0, disks == 1 else { throw .unsafe }
        let header = try read(source, count: eocd64Fixed, at: eocd64Offset)
        guard header.starts(with: [0x50, 0x4B, 0x06, 0x06]) else { throw .unsafe }
        let disk = u32(header, 16), cdDisk = u32(header, 20)
        let diskEntries = u64(header, 24), totalEntries = u64(header, 32)
        let cdSize = u64(header, 40), cdOffset = u64(header, 48)
        guard disk == 0, cdDisk == 0, diskEntries == totalEntries else { throw .unsafe }
        return Directory(offset: cdOffset, size: cdSize, eocdOffset: record.fileOffset)
    }

    /// Refuses encryption and a central directory that does not parse. Nothing is written.
    /// Records are read one at a time so a large directory is not held in memory.
    private static func ensureMutable(_ directory: Directory, source: FileHandle) throws(Failure) {
        guard directory.size <= UInt64.max &- directory.offset else { throw .unsafe }
        guard directory.offset &+ directory.size <= UInt64(directory.eocdOffset) else { throw .unsafe }
        guard directory.size > 0 else { return }
        do { try source.seek(toOffset: directory.offset) } catch { throw .io }
        var remaining = directory.size
        while remaining > 0 {
            let header = try readSequence(source, count: centralFixed, remaining: &remaining)
            guard header[0] == 0x50, header[1] == 0x4B, header[2] == 0x01, header[3] == 0x02 else { throw .unsafe }
            let flag = u16(header, 8)
            if flag & 0x0001 != 0 || flag & 0x0040 != 0 || flag & 0x2000 != 0 { throw .encrypted }
            let nameLength = Int(u16(header, 28))
            let extraLength = Int(u16(header, 30))
            let commentLength = Int(u16(header, 32))
            let diskStart = u16(header, 34)
            let variable = nameLength + extraLength + commentLength
            guard UInt64(variable) <= remaining else { throw .unsafe }
            let rest = try readSequence(source, count: variable, remaining: &remaining)
            if diskStart == 0xFFFF {
                let extraStart = nameLength
                let extra = rest.subdata(in: extraStart..<(extraStart + extraLength))
                guard zip64DiskStart(extra, header: header) == 0 else { throw .unsafe }
            } else if diskStart != 0 {
                throw .unsafe
            }
        }
    }

    /// Disk number from a ZIP64 extra field, or nil when the field doesn't carry one.
    private static func zip64DiskStart(_ extra: Data, header: Data) -> UInt32? {
        var cursor = 0
        while cursor + 4 <= extra.count {
            let id = UInt16(extra[cursor]) | (UInt16(extra[cursor + 1]) << 8)
            let size = Int(UInt16(extra[cursor + 2]) | (UInt16(extra[cursor + 3]) << 8))
            let data = cursor + 4
            guard data + size <= extra.count else { return nil }
            if id == 0x0001 {
                var position = data
                if u32(header, 24) == 0xFFFF_FFFF { position += 8 }
                if u32(header, 20) == 0xFFFF_FFFF { position += 8 }
                if u32(header, 42) == 0xFFFF_FFFF { position += 8 }
                guard position + 4 <= data + size else { return nil }
                return u32(extra, position)
            }
            cursor = data + size
        }
        return nil
    }

    /// Reads the next `count` bytes of the central directory and counts them against `remaining`.
    private static func readSequence(_ source: FileHandle, count: Int, remaining: inout UInt64) throws(Failure) -> Data {
        guard count >= 0, UInt64(count) <= remaining else { throw .unsafe }
        var data = Data()
        data.reserveCapacity(count)
        var left = count
        while left > 0 {
            let chunk: Data
            do {
                guard let read = try source.read(upToCount: left), !read.isEmpty else { throw Failure.io }
                chunk = read
            } catch let failure as Failure {
                throw failure
            } catch {
                throw .io
            }
            data.append(chunk)
            left -= chunk.count
        }
        remaining -= UInt64(count)
        return data
    }

    private static func read(_ handle: FileHandle, count: Int, at offset: UInt64) throws(Failure) -> Data {
        guard count > 0 else { return Data() }
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else { throw Failure.io }
            return data
        } catch let failure as Failure {
            throw failure
        } catch {
            throw .io
        }
    }

    private static func copy(_ source: FileHandle, to output: FileHandle, from offset: Int64, count: Int64) throws(Failure) {
        guard count >= 0 else { throw .unsafe }
        guard count > 0 else { return }
        do {
            try source.seek(toOffset: UInt64(offset))
            var remaining = count
            while remaining > 0 {
                let chunk = Int(min(remaining, 1_048_576))
                guard let data = try source.nextChunk(chunk), data.count == chunk else { throw Failure.io }
                try output.write(contentsOf: data)
                remaining -= Int64(chunk)
            }
        } catch {
            throw Failure(error)
        }
    }

    private static func makeStaging(for url: URL) throws(Failure) -> (file: URL, cleanup: @Sendable () -> Void) {
        let manager = FileManager.default
        if let directory = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true) {
            var original = stat(), staged = stat()
            if stat(url.path, &original) == 0, stat(directory.path, &staged) == 0, original.st_dev == staged.st_dev {
                let temporary = directory.appending(path: url.lastPathComponent + ".stow-comment")
                return (temporary, { try? FileManager.default.removeItem(at: directory) })
            }
            try? manager.removeItem(at: directory)
        }
        do {
            let temporary = try WorkFolders.shared.makeFile(.comment, beside: url)
            return (temporary, { WorkFolders.shared.remove(temporary) })
        } catch { throw Failure(EngineError(errno: error.code.rawValue)) }
    }

    private static func u16(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
    }

    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[offset + $1]) << (8 * $1)) }
    }

    private static func u64(_ data: Data, _ offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | (UInt64(data[offset + $1]) << (8 * $1)) }
    }
}
