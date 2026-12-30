import AppleArchive
import Foundation
import System

/// Carries an extracted folder from the engine to Stow through a pipe, as an uncompressed Apple
/// Archive: types, relative paths, link targets, contents, permissions and modification dates.
/// Ownership and extended attributes are left behind on purpose.
nonisolated enum TreeStream {
    private static let fields = "TYP,PAT,LNK,DAT,MOD,MTM"

    /// Writes the contents of `folder` to `descriptor`. Doesn't close it.
    static func write(_ folder: URL, to descriptor: Int32) throws(EngineError) {
        guard let keys = ArchiveHeader.FieldKeySet(fields),
              let bytes = ArchiveByteStream.fileStream(fd: FileDescriptor(rawValue: descriptor), automaticClose: false),
              let encoder = ArchiveStream.encodeStream(writingTo: bytes) else {
            throw EngineError(.failed, String(localized: "Couldn’t start handing the files over."))
        }
        do {
            try encoder.writeDirectoryContents(archiveFrom: FilePath(folder.path), keySet: keys)
            try encoder.close()
            try bytes.close()
        } catch {
            try? encoder.close()
            try? bytes.close()
            throw EngineError(.failed, String(localized: "Couldn’t hand the files over: \(error.localizedDescription)"))
        }
    }

    /// Recreates what `write` sent inside `folder`, which must exist. Apple Archive refuses entries
    /// that would land outside it; `PathContainment.audit` checks the result again afterwards.
    static func read(from descriptor: Int32, into folder: URL, flags: ArchiveFlags = []) throws(EngineError) {
        guard let bytes = ArchiveByteStream.fileStream(fd: FileDescriptor(rawValue: descriptor), automaticClose: false),
              let decoder = ArchiveStream.decodeStream(readingFrom: bytes),
              let extractor = ArchiveStream.extractStream(extractingTo: FilePath(folder.path), flags: flags) else {
            throw EngineError(.failed, String(localized: "Couldn’t start receiving the files."))
        }
        do {
            _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
            try extractor.close()
            try decoder.close()
            try bytes.close()
        } catch {
            // Apple Archive says only "ioError". Look now: the caller clears away what did fit.
            let isFull = isNearlyFull(folder)
            try? extractor.close()
            try? decoder.close()
            try? bytes.close()
            throw isFull ? EngineError(.diskFull)
                : EngineError(.failed, String(localized: "Couldn’t receive the files: \(error.localizedDescription)"))
        }
    }

    /// Whether `folder`'s disk has no room for another block of a file. Apple Archive writes
    /// megabytes at a time, so up to 2 MB were still free when a full disk stopped it.
    static func isNearlyFull(_ folder: URL) -> Bool {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { return false }
        return UInt64(info.f_bavail) * UInt64(info.f_bsize) < 8 << 20
    }

    // MARK: - Files to pack

    /// One file, folder or link to pack, and the path it gets in the archive.
    struct Item: Hashable, Sendable {
        var source: URL
        var path: String
        /// What people were shown, and all that may go in (#565). Nil: the file as it's found.
        var expected: InputRevision?

        func allows(_ info: stat) -> Bool {
            expected?.allows(InputRevision(info, name: source.lastPathComponent), at: source.path) ?? true
        }
    }

    /// Writes `items` to `descriptor`, entry by entry, under their archive paths — renamed and
    /// filtered on the way, without ever opening the folders around them (the sandbox only grants the
    /// items themselves). `attributes` adds extended attributes. Reports bytes of file data written.
    /// Doesn't close the descriptor. `isCancelled`: for a thread that isn't a task's.
    static func write(_ items: [Item], to descriptor: Int32, attributes: Bool, isCancelled: () -> Bool = { Task.isCancelled },
                      onBytes: (Int64) -> Void = { _ in }) throws(EngineError) {
        guard let bytes = ArchiveByteStream.fileStream(fd: FileDescriptor(rawValue: descriptor), automaticClose: false),
              let encoder = ArchiveStream.encodeStream(writingTo: bytes) else {
            throw EngineError(.failed, String(localized: "Couldn’t start handing the files over."))
        }
        do {
            var taken: [String: String] = [:]
            for item in items {
                if isCancelled() { throw EngineError(.cancelled) }
                // The engine's disk would keep only the later one.
                if let other = taken.updateValue(item.path, forKey: PathParts.diskKey(item.path)), other != item.path {
                    throw EngineError(.failed, String(localized: "“\(PathParts.name(of: other))” and “\(PathParts.name(of: item.path))” can’t go in together: to a Mac’s disk their names are the same."))
                }
                try write(item, to: encoder, attributes: attributes, isCancelled: isCancelled, onBytes: onBytes)
            }
            try encoder.close()
            try bytes.close()
        } catch {
            encoder.cancel()
            try? encoder.close()
            try? bytes.close()
            if let error = error as? EngineError { throw error }
            throw EngineError(.failed, String(localized: "Couldn’t hand the files over: \(error.localizedDescription)"))
        }
    }

    private static let chunkSize = 1 << 20

    /// Gives a folder made for `source` its permissions and date. Only once everything is in it: adding
    /// to it changes its date, and nothing can be added to a read-only one.
    static func copyFolderDetails(from source: String, to folder: String) {
        var info = stat()
        guard lstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        utimensat(AT_FDCWD, folder, [timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW)), info.st_mtimespec], 0)
        chmod(folder, info.st_mode & 0o7777)
    }

    /// False only when permissions stand in the way; an item that's gone fails with its own words.
    static func isReadable(_ path: String, folder: Bool) -> Bool {
        access(path, folder ? R_OK | X_OK : R_OK) == 0 || ![EACCES, EPERM].contains(errno)
    }

    private static func write(_ item: Item, to encoder: ArchiveStream, attributes: Bool, isCancelled: () -> Bool,
                              onBytes: (Int64) -> Void) throws {
        let path = item.source.path
        let name = item.source.lastPathComponent
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw EngineError(.failed, String(localized: "Couldn’t read “\(name)”: \(String(cString: strerror(errno)))."))
        }
        guard item.allows(info) else { throw EngineError.changedInput(name) }
        let header = ArchiveHeader()
        let kind = info.st_mode & S_IFMT
        switch kind {
        case S_IFDIR:
            // Nothing in it was listed, and the engine's own copy would pass for an empty folder.
            guard isReadable(path, folder: true) else { throw EngineError.unreadable(name) }
            header.append(.uint(key: .init("TYP"), value: UInt64(UInt8(ascii: "D"))))
        case S_IFLNK: header.append(.uint(key: .init("TYP"), value: UInt64(UInt8(ascii: "L"))))
        case S_IFREG: header.append(.uint(key: .init("TYP"), value: UInt64(UInt8(ascii: "F"))))
        default: return // sockets, devices, FIFOs: nothing to pack
        }
        header.append(.string(key: .init("PAT"), value: item.path))
        if kind == S_IFLNK {
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
            header.append(.string(key: .init("LNK"), value: target))
        }
        header.append(.uint(key: .init("MOD"), value: UInt64(info.st_mode & 0o7777)))
        header.append(.timespec(key: .init("MTM"), value: info.st_mtimespec))

        var file: FileHandle?
        var size: Int64 = 0
        if kind == S_IFREG {
            // Never through a link that took the file's place just now.
            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                let code = errno
                if code == ELOOP { throw EngineError.changedInput(name) }
                guard isReadable(path, folder: false) else { throw EngineError.unreadable(name) }
                throw EngineError(.failed, String(localized: "Couldn’t read “\(name)”: \(String(cString: strerror(code)))."))
            }
            file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var opened = stat()
            guard fstat(descriptor, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, item.allows(opened) else {
                throw EngineError.changedInput(name)
            }
            size = Int64(opened.st_size)
            header.append(.blob(key: .init("DAT"), size: UInt64(size)))
        }
        defer { try? file?.close() }

        var extended: [UInt8]?
        if attributes, kind != S_IFLNK {
            let found = MacMetadata.attributesToSend(at: path)
            if !found.isEmpty {
                let blob = ArchiveHeader.EntryXATBlob()
                for attribute in found { blob.append(.init(key: attribute.name, data: ContiguousArray(attribute.value))) }
                extended = blob.withAAEncodedData { Array($0) }
                header.append(.blob(key: .init("XAT"), size: UInt64(extended!.count)))
            }
        }

        try encoder.writeHeader(header)
        if let file {
            var remaining = size
            while remaining > 0 {
                if isCancelled() { throw EngineError(.cancelled) }
                let chunk = try file.nextChunk(Int(min(Int64(chunkSize), remaining))) ?? Data()
                guard !chunk.isEmpty else {
                    throw EngineError.changedInput(name)
                }
                try chunk.withUnsafeBytes { try encoder.writeBlob(key: .init("DAT"), from: $0) }
                remaining -= Int64(chunk.count)
                onBytes(Int64(chunk.count))
            }
            // Written to while it was read: part of it is from before, part from after.
            var after = stat()
            guard fstat(file.fileDescriptor, &after) == 0, item.allows(after) else { throw EngineError.changedInput(name) }
        }
        if let extended {
            try extended.withUnsafeBytes { try encoder.writeBlob(key: .init("XAT"), from: $0) }
        }
    }
}
