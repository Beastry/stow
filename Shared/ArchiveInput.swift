import Darwin
import Foundation

/// What 7-Zip reads: a path (tests, tools, the engine's own files), or files Stow opened and sent over XPC.
nonisolated enum ArchiveInput: Sendable {
    case file(URL)
    case descriptor(FileHandle, name: String)
    /// Every file of a set that 7-Zip puts together itself, the one it opens first: numbered parts
    /// (`SplitArchive`), or parts with headers of their own (`LinkedSet`). With one part, a whole archive.
    /// `clones`: where Stow has put clones of them. `onCopy` hears why they're copied, when they are.
    case parts([Part], clones: SharedFolder? = nil, onCopy: (@Sendable (String) -> Void)? = nil)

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
        case .parts(let parts, _, _): ((parts.first?.name ?? "") as NSString).lastPathComponent
        }
    }
}

/// A folder that Stow lets the engine into, or one file (`openInStow`). The access came with the bookmark,
/// covers nothing beside it, and ends with this object. 7-Zip has it as well when it's started meanwhile.
nonisolated final class SharedFolder: Sendable {
    let url: URL

    init(bookmark: Data) throws {
        var isStale = false
        // Otherwise it starts here already, and a second time below, and one of them never ends.
        url = try URL(resolvingBookmarkData: bookmark, options: .withoutImplicitStartAccessing, relativeTo: nil,
                      bookmarkDataIsStale: &isStale)
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
    }

    deinit { url.stopAccessingSecurityScopedResource() }

    /// What macOS said when it couldn't make or open one, by number: its words name the folder.
    static func problem(_ error: any Error) -> String { "\((error as NSError).domain) \((error as NSError).code)" }

    /// Whether there's nothing in the folder. False when that can't be seen.
    var isEmpty: Bool { (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty == true }

    /// What the engine needs to get into `folder`.
    static func bookmark(for folder: URL) throws -> Data {
        try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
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

    /// What 7-Zip opens: the file at a path, Stow's clones of the open files (`ArchiveClones`), or copies.
    ///
    /// The engine only ever reads from the descriptors it's sent. It has no access to the files: opening
    /// them again (`/dev/fd/N`) or cloning them from here, the sandbox refuses. For one in Downloads, on the
    /// Desktop or on an external disk, macOS first asks the person whether Stow may read that folder, and
    /// the engine hangs until they answer (0.1.24).
    struct Prepared: Sendable {
        let path: String
        /// The opened files that `folder` has clones of.
        let parts: [ArchiveInput.Part]
        private let folder: URL?
        /// Kept for as long as 7-Zip reads from it.
        private let clones: SharedFolder?
        /// `parts` as they were at the start.
        private let stamps: [Stamp]
        private let onCopy: (@Sendable (String) -> Void)?

        static var changed: EngineError {
            EngineError(.changedOnDisk, String(localized: "The archive changed while Stow was reading it. Try again."))
        }

        init(_ input: ArchiveInput) throws(EngineError) {
            if Task.isCancelled { throw EngineError(.cancelled) }
            switch input {
            case .file(let url): self.init(path: url.path, parts: [], folder: nil)
            case .descriptor(let handle, let name): try self.init(parts: [.init(handle: handle, name: name)])
            case .parts(let parts, let clones, let onCopy): try self.init(parts: parts, clones: clones, onCopy: onCopy)
            }
        }

        private init(path: String, parts: [ArchiveInput.Part], folder: URL?, clones: SharedFolder? = nil,
                     onCopy: (@Sendable (String) -> Void)? = nil) {
            self.path = path
            self.parts = parts
            self.folder = folder
            self.clones = clones
            self.onCopy = onCopy
            stamps = parts.map { Stamp($0.handle.fileDescriptor) }
        }

        private init(parts: [ArchiveInput.Part], clones: SharedFolder? = nil, onCopy: (@Sendable (String) -> Void)? = nil) throws(EngineError) {
            guard let first = parts.first else { throw EngineError(.failed) }
            let joined = parts.count > 1 ? SplitArchive.joinedName(first.name) : nil
            if joined == nil, let clones, parts.allSatisfy({ Self.isClone(Self.place(of: $0.name, in: clones.url), of: $0) }) {
                self.init(path: Self.place(of: first.name, in: clones.url).path, parts: parts, folder: nil, clones: clones, onCopy: onCopy)
                return
            }
            onCopy?(joined != nil ? "parts to join" : clones == nil ? "no clones" : "not clones of these files")
            let folder = try Self.makeFolder()
            self.init(path: Self.place(of: joined ?? first.name, in: folder).path, parts: parts, folder: folder, onCopy: onCopy)
            do throws(EngineError) {
                if joined != nil {
                    try Self.copy(parts, to: URL(filePath: path))
                    return
                }
                for part in parts { try Self.copy([part], to: Self.place(of: part.name, in: folder)) }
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
            let bytes = head(262)
            guard bytes.count >= 4 else { return nil }
            let streams: [[UInt8]] = [[0x1F, 0x8B], Array("BZh".utf8), [0xFD, 0x37, 0x7A, 0x58], [0x28, 0xB5, 0x2F, 0xFD], [0x1F, 0x9D]]
            if streams.contains(where: { bytes.starts(with: $0) }) { return .stream }
            let archives = ["PK\u{3}\u{4}", "PK\u{5}\u{6}", "7z\u{BC}\u{AF}", "Rar!"].map { $0.unicodeScalars.map { UInt8($0.value) } }
            return archives.contains { bytes.starts(with: $0) } || bytes.dropFirst(257).elementsEqual("ustar".utf8) ? .archive : nil
        }

        /// The old `compress` format, the only one that can be cut off without a sign.
        var isZ: Bool { head(2) == [0x1F, 0x9D] }

        /// The first bytes, or as many as there are.
        func head(_ count: Int) -> [UInt8] {
            let descriptor = parts.first?.handle.fileDescriptor ?? open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return [] }
            defer { if parts.isEmpty { close(descriptor) } }
            var bytes = [UInt8](repeating: 0, count: count)
            let read = pread(descriptor, &bytes, count, 0)
            return Array(bytes.prefix(max(read, 0)))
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
            onCopy?("names to write")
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

        /// Whether the last bytes are zeros: padding, which no compressed file ends in. Each has a checksum there or a mark.
        var endsInZeros: Bool { bytes(max(size - 16, 0)..<size)?.allSatisfy { $0 == 0 } == true }

        /// What the last `length` bytes begin with, after any padding. Nil if they're nothing else: zeros, or the 1Ah
        /// that old modem programs filled the last block with.
        func contents(ofLast length: Int64) -> [UInt8]? {
            var start = max(size - length, 0)
            while start < size {
                guard let chunk = bytes(start..<min(start + 1 << 20, size)) else { return nil }
                if let first = chunk.firstIndex(where: { $0 != 0 && $0 != 0x1A }) {
                    start += Int64(first)
                    return bytes(start..<min(start + 16, size)).map(Array.init)
                }
                start += Int64(chunk.count)
            }
            return nil
        }

        /// `ZipComment.read`, also when the end of the archive is spread over numbered parts.
        func zipComment(tailSize: Int64) -> Data? {
            guard isNumbered else { return ZipComment.read(atPath: path, tailSize: tailSize) }
            let end = size - max(tailSize, 0)
            let start = max(end - Int64(ZipComment.recordLength + ZipComment.maximumLength), 0)
            guard end > start, let window = bytes(start..<end) else { return nil }
            return ZipComment.comment(inEndOf: window, windowOffset: start)
        }

        /// A stretch of the archive: of numbered parts, laid end to end.
        private func bytes(_ range: Range<Int64>) -> Data? {
            guard !parts.isEmpty else {
                guard let file = FileHandle(forReadingAtPath: path) else { return nil }
                defer { try? file.close() }
                guard (try? file.seek(toOffset: UInt64(range.lowerBound))) != nil else { return nil }
                let read = range.isEmpty ? Data() : (try? file.read(upToCount: range.count)) ?? Data()
                return read.count == range.count ? read : nil
            }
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

            /// `stat` leaves nothing when it fails, and that's no file.
            init(_ descriptor: Int32) {
                var info = stat()
                self.init(fstat(descriptor, &info) == 0 ? info : stat())
            }

            init(_ info: stat) {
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

        static func place(of name: String, in folder: URL) -> URL {
            let name = (name as NSString).lastPathComponent
            return folder.appending(path: name.isEmpty || name == "." || name == ".." ? "archive" : name)
        }

        /// Whether the file at `url` is what `part` still holds: it's made before the engine gets either.
        private static func isClone(_ url: URL, of part: ArchiveInput.Part) -> Bool {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return false }
            let stamp = Stamp(info)
            return stamp.isFile && stamp == Stamp(part.handle.fileDescriptor)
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
