import Darwin
import Foundation

/// What 7-Zip reads: a path (tests, tools, the engine's own files), or files Stow opened and sent over XPC.
nonisolated enum ArchiveInput: Sendable {
    case file(URL)
    case descriptor(FileHandle, name: String)
    /// Every file of a set that 7-Zip puts together itself, the one it opens first: numbered parts
    /// (`SplitArchive`), or parts with headers of their own (`LinkedSet`).
    case parts([Part])

    struct Part: Sendable {
        let handle: FileHandle
        /// What 7-Zip looks for.
        let name: String
    }

    /// The archive's file name (the format hint 7-Zip goes by).
    var name: String {
        switch self {
        case .file(let url): url.lastPathComponent
        case .descriptor(_, let name): (name as NSString).lastPathComponent
        case .parts(let parts): ((parts.first?.name ?? "") as NSString).lastPathComponent
        }
    }
}

nonisolated extension SevenZip {
    /// Runs `work` on the archive. Another app can write to it meanwhile; then what was read, or was
    /// wrong with it, can belong to neither version. An archive that was replaced by another
    /// file, moved or deleted is still the one that was opened.
    func reading<Result>(_ archive: ArchiveInput,
                         _ work: (Prepared) async throws(EngineError) -> Result) async throws(EngineError) -> Result {
        let input = try Prepared(archive)
        defer { input.cleanUp() }
        let result: Result
        do throws(EngineError) {
            result = try await work(input)
        } catch {
            // What stopped it says more, unless it's about the contents.
            if [.cancelled, .diskFull, .engineMissing].contains(error.failure) || !input.hasChanged { throw error }
            throw Prepared.changed
        }
        if input.hasChanged { throw Prepared.changed }
        return result
    }

    /// What 7-Zip opens: the file at a path, or a private folder with a clone of each open file. A clone
    /// takes no time and no space, however large the archive is (#508). Files on another disk are copied.
    ///
    /// Never the opened files themselves, not even by way of their descriptors (`/dev/fd/N`): for one in
    /// Downloads, on the Desktop or on an external disk, macOS then asks the person whether Stow may read
    /// that folder, and the engine hangs until they answer (0.1.24).
    struct Prepared: Sendable {
        let path: String
        /// The opened files that `folder` has clones of.
        let parts: [ArchiveInput.Part]
        private let folder: URL?
        /// `parts` as they were at the start.
        private let stamps: [Stamp]

        static var changed: EngineError {
            EngineError(.changedOnDisk, String(localized: "The archive changed while Stow was reading it. Try again."))
        }

        init(_ input: ArchiveInput) throws(EngineError) {
            if Task.isCancelled { throw EngineError(.cancelled) }
            switch input {
            case .file(let url): self.init(path: url.path, parts: [], folder: nil)
            case .descriptor(let handle, let name): try self.init(cloning: [.init(handle: handle, name: name)])
            case .parts(let parts): try self.init(cloning: parts)
            }
        }

        private init(path: String, parts: [ArchiveInput.Part], folder: URL?) {
            self.path = path
            self.parts = parts
            self.folder = folder
            stamps = parts.map { Stamp($0.handle.fileDescriptor) }
        }

        private init(cloning parts: [ArchiveInput.Part]) throws(EngineError) {
            guard let first = parts.first else { throw EngineError(.failed) }
            let folder = try Self.makeFolder(), joined = parts.count > 1 ? SplitArchive.joinedName(first.name) : nil
            self.init(path: Self.place(of: joined ?? first.name, in: folder).path, parts: parts, folder: folder)
            do throws(EngineError) {
                if joined != nil {
                    try Self.copy(parts, to: URL(filePath: path))
                    return
                }
                for (part, stamp) in zip(parts, stamps) {
                    let place = Self.place(of: part.name, in: folder)
                    // A folder could be cloned as well. Copying one says what's wrong.
                    if !stamp.isFile || !Self.clone(part, to: place) { try Self.copy([part], to: place) }
                }
            } catch {
                cleanUp()
                throw error
            }
        }

        /// Numbered parts, which are one file cut into pieces.
        var isNumbered: Bool { parts.count > 1 && SplitArchive.baseName(parts[0].name) != nil }

        /// Whether the sizes of numbered parts say that the last one is there.
        var hasEveryPart: Bool { isNumbered && SplitArchive.hasEveryPart(stamps.map(\.size)) }

        /// LZ4, or LZIP, which Stow reads itself as well. Not for numbered parts that weren't joined: the first one says
        /// nothing about the rest.
        var isLZ4: Bool { (!isNumbered || SplitArchive.joinedName(parts[0].name) != nil) && (LZ4.isStream(atPath: path) || Lzip.isStream(atPath: path)) }

        /// What the first bytes say, whatever the name: one compressed file, or an archive with files of its own.
        enum Start { case stream, archive }

        var start: Start? {
            let descriptor = parts.first?.handle.fileDescriptor ?? open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            defer { if parts.isEmpty { close(descriptor) } }
            var bytes = [UInt8](repeating: 0, count: 262)
            guard pread(descriptor, &bytes, bytes.count, 0) >= 4 else { return nil }
            let streams: [[UInt8]] = [[0x1F, 0x8B], Array("BZh".utf8), [0xFD, 0x37, 0x7A, 0x58], [0x28, 0xB5, 0x2F, 0xFD], [0x1F, 0x9D]]
            if streams.contains(where: { bytes.starts(with: $0) }) { return .stream }
            let archives = ["PK\u{3}\u{4}", "PK\u{5}\u{6}", "7z\u{BC}\u{AF}", "Rar!"].map { $0.unicodeScalars.map { UInt8($0.value) } }
            return archives.contains { bytes.starts(with: $0) } || bytes[257...].elementsEqual("ustar".utf8) ? .archive : nil
        }

        /// How long the archive is. Of a `LinkedSet`, the file 7-Zip opens first.
        var size: Int64 {
            if isNumbered { return stamps.reduce(0) { $0 + $1.size } }
            return stamps.first?.size ?? Self.size(atPath: path)
        }

        /// Whether a file was written to since the start.
        var hasChanged: Bool { parts.map { Stamp($0.handle.fileDescriptor) } != stamps }

        /// The whole archive in one file of its own, which may be changed. Nil for a `LinkedSet`, whose
        /// parts can't be joined, and for a file at a path.
        func privateCopy() throws(EngineError) -> Prepared? {
            guard let first = parts.first, parts.count == 1 || isNumbered else { return nil }
            if parts.count == 1 { return self }
            let folder = try Self.makeFolder()
            let place = Self.place(of: isNumbered ? SplitArchive.baseName(first.name) ?? first.name : first.name, in: folder)
            let copy = Prepared(path: place.path, parts: [], folder: folder)
            do throws(EngineError) {
                try Self.copy(parts, to: place)
                if hasChanged { throw Self.changed }
            } catch {
                copy.cleanUp()
                throw error
            }
            return copy
        }

        /// `ZipComment.read`, also when the end of the archive is spread over numbered parts.
        func zipComment(tailSize: Int64) -> Data? {
            guard isNumbered else { return ZipComment.read(atPath: path, tailSize: tailSize) }
            let end = size - max(tailSize, 0)
            let start = max(end - Int64(ZipComment.recordLength + ZipComment.maximumLength), 0)
            guard end > start, let window = bytes(start..<end) else { return nil }
            return ZipComment.comment(inEndOf: window, windowOffset: start)
        }

        /// A stretch of the parts laid end to end.
        private func bytes(_ range: Range<Int64>) -> Data? {
            var result = Data(), start: Int64 = 0
            for (part, stamp) in zip(parts, stamps) {
                let piece = range.clamped(to: start..<start + stamp.size)
                var buffer = [UInt8](repeating: 0, count: piece.count)
                guard piece.isEmpty || pread(part.handle.fileDescriptor, &buffer, piece.count, piece.lowerBound - start) == piece.count else { return nil }
                result.append(contentsOf: buffer)
                start += stamp.size
            }
            return result.count == range.count ? result : nil
        }

        func cleanUp() {
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }

        /// What gives away that a file was written to. Not its status time: that also changes when the
        /// file is renamed, tagged or replaced, and what's in it stays the same then.
        private struct Stamp: Equatable, Sendable {
            var isFile = false
            var size: Int64 = 0
            var seconds = 0
            var nanoseconds = 0

            init(_ descriptor: Int32) {
                var info = stat()
                guard fstat(descriptor, &info) == 0 else { return }
                isFile = info.st_mode & S_IFMT == S_IFREG
                size = Int64(info.st_size)
                (seconds, nanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
            }
        }

        /// Room for the longest sets, whose parts all stay open while 7-Zip reads them.
        static let moreOpenFiles: Void = {
            var limit = rlimit()
            guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
            limit.rlim_cur = max(limit.rlim_cur, min(limit.rlim_max, rlim_t(OPEN_MAX)))
            setrlimit(RLIMIT_NOFILE, &limit)
        }()

        static func size(atPath path: String) -> Int64 {
            var info = stat()
            return stat(path, &info) == 0 ? Int64(info.st_size) : 0
        }

        private static func makeFolder() throws(EngineError) -> URL {
            let folder = FileManager.default.temporaryDirectory
                .appending(path: "stow-in-\(UUID().uuidString)", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw EngineError(error) }
            return folder
        }

        private static func place(of name: String, in folder: URL) -> URL {
            let name = (name as NSString).lastPathComponent
            return folder.appending(path: name.isEmpty || name == "." || name == ".." ? "archive" : name)
        }

        /// False when the disk can't, or the file is on another one.
        private static func clone(_ part: ArchiveInput.Part, to url: URL) -> Bool {
            guard fclonefileat(part.handle.fileDescriptor, AT_FDCWD, url.path, UInt32(CLONE_NOOWNERCOPY)) == 0 else { return false }
            // It's as locked as the original, and as closed to its owner. No other flag may go: some say
            // how the contents are stored.
            var info = stat()
            let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
            if lstat(url.path, &info) == 0, info.st_flags & locks != 0 { chflags(url.path, info.st_flags & ~locks) }
            chmod(url.path, 0o600)
            return true
        }

        /// Bounded memory, and nobody's place in a file moves.
        private static func copy(_ parts: [ArchiveInput.Part], to url: URL) throws(EngineError) {
            do {
                let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw EngineError(errno: errno) }
                let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? output.close() }
                var buffer = [UInt8](repeating: 0, count: 1_048_576)
                for part in parts {
                    var offset: off_t = 0
                    while true {
                        if Task.isCancelled { throw EngineError(.cancelled) }
                        let count = buffer.withUnsafeMutableBytes {
                            pread(part.handle.fileDescriptor, $0.baseAddress, $0.count, offset)
                        }
                        if count < 0 {
                            if errno == EINTR { continue }
                            throw EngineError(.failed, String(cString: strerror(errno)))
                        }
                        if count == 0 { break }
                        try output.write(contentsOf: Data(buffer.prefix(count)))
                        offset += off_t(count)
                    }
                }
                try output.close()
            } catch { throw EngineError(error) }
        }
    }
}
