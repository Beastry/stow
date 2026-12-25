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
    /// Runs `work` on the archive where it is. Another app can write to it meanwhile; then what was
    /// read, or was wrong with it, belongs to neither version. An archive that was replaced by another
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

    /// What 7-Zip opens: the file at a path, or a private folder with a link to each descriptor. The
    /// child gets the descriptors as well, so nothing is copied, however large the archive is (#508).
    /// macOS can refuse such a link when the file is in Stow's own container, where archives inside
    /// archives are unpacked (#112). Then copies take the links' place.
    struct Prepared: Sendable {
        let path: String
        /// The files `folder` has links to, under the numbers in the links.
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
            case .descriptor(let handle, let name): try self.init(linkingTo: [.init(handle: handle, name: name)])
            case .parts(let parts): try self.init(linkingTo: parts)
            }
        }

        private init(path: String, parts: [ArchiveInput.Part], folder: URL?) {
            self.path = path
            self.parts = parts
            self.folder = folder
            stamps = parts.map { Stamp($0.handle.fileDescriptor) }
        }

        private init(linkingTo opened: [ArchiveInput.Part]) throws(EngineError) {
            guard let first = opened.first else { throw EngineError(.failed) }
            let folder = try Self.makeFolder(), parts = Self.renumbered(opened)
            self.init(path: Self.place(of: first.name, in: folder).path, parts: parts, folder: folder)
            do throws(EngineError) {
                for part in parts where symlink("/dev/fd/\(part.handle.fileDescriptor)", Self.place(of: part.name, in: folder).path) != 0 {
                    throw EngineError(errno: errno)
                }
                // Stow reads some of it by its path as well. A folder or a pipe can't be linked to;
                // copying one says what's wrong.
                if !stamps.allSatisfy(\.isFile) || !Self.opens(path) { _ = try copyParts() }
            } catch {
                cleanUp()
                throw error
            }
        }

        /// Numbered parts, which are one file cut into pieces.
        var isNumbered: Bool { parts.count > 1 && SplitArchive.baseName(parts[0].name) != nil }

        /// Whether the sizes of numbered parts say that the last one is there.
        var hasEveryPart: Bool { isNumbered && SplitArchive.hasEveryPart(stamps.map(\.size)) }

        /// LZ4, or LZIP, which Stow reads itself as well. Not for numbered parts: the first one says nothing about the rest.
        var isLZ4: Bool { !isNumbered && (LZ4.isStream(atPath: path) || Lzip.isStream(atPath: path)) }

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

        /// Opening a link gives the place its descriptor has, wherever the last reader left that.
        func rewind() { for part in parts { lseek(part.handle.fileDescriptor, 0, SEEK_SET) } }

        /// Puts a file in the place of every link. False when there are none (any more).
        func copyParts() throws(EngineError) -> Bool {
            guard let folder else { return false }
            var copied = false
            for part in parts {
                let place = Self.place(of: part.name, in: folder)
                guard Self.isLink(place.path) else { continue }
                unlink(place.path)
                try Self.copy([part], to: place)
                copied = true
            }
            return copied
        }

        /// The whole archive in one file of its own, which may be changed. Nil for a `LinkedSet`, whose
        /// parts can't be joined, and for a file at a path.
        func privateCopy() throws(EngineError) -> Prepared? {
            guard let first = parts.first, parts.count == 1 || isNumbered else { return nil }
            if parts.count == 1, !Self.isLink(path) { return self }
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

        /// The same files under numbers other programs hardly have. All of them share /dev/fd: while one
        /// looks at its number 12, macOS can tell another that its own 12 isn't there, or describe the
        /// first one's file (seen on 27.3). Opening is safe, but 7-Zip looks before it opens.
        private static func renumbered(_ parts: [ArchiveInput.Part]) -> [ArchiveInput.Part] {
            _ = moreOpenFiles
            var limit = rlimit()
            guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return parts }
            let end = Int(min(limit.rlim_cur, rlim_t(OPEN_MAX))), start = end / 4
            let lowest = Int32(Int.random(in: start...max(start, end - parts.count - 64)))
            var result: [ArchiveInput.Part] = []
            for part in parts {
                let number = fcntl(part.handle.fileDescriptor, F_DUPFD_CLOEXEC, lowest)
                // No room for so many: they work under the numbers they have.
                guard number >= 0 else { return parts }
                result.append(.init(handle: FileHandle(fileDescriptor: number, closeOnDealloc: true), name: part.name))
            }
            return result
        }

        /// Room for the longest sets, whose parts all stay open while 7-Zip reads them, and for high numbers.
        static let moreOpenFiles: Void = {
            var limit = rlimit()
            guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
            limit.rlim_cur = max(limit.rlim_cur, min(limit.rlim_max, rlim_t(OPEN_MAX)))
            setrlimit(RLIMIT_NOFILE, &limit)
        }()

        /// Opened first: what `stat` says about a link can be about another program's file (`renumbered`).
        static func size(atPath path: String) -> Int64 {
            let descriptor = open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return 0 }
            defer { close(descriptor) }
            return Stamp(descriptor).size
        }

        private static func opens(_ path: String) -> Bool {
            let descriptor = open(path, O_RDONLY | O_CLOEXEC)
            if descriptor >= 0 { close(descriptor) }
            return descriptor >= 0
        }

        private static func isLink(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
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
