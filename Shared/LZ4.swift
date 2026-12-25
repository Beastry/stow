import Compression
import Foundation

/// Reads LZ4 files (#454), which the bundled 7-Zip doesn't know. The frame around the data is read
/// here; macOS's own decoder (`COMPRESSION_LZ4_RAW`) unpacks the blocks in it. Runs in the engine.
///
/// Everything in the file is untrusted:
/// - Memory: one block and the 64 KB before it, whatever the file's size. The format's largest
///   block is 4 MB (8 MB in the legacy frame), and a bigger one is damage.
/// - Output: goes to `sink` block by block. A frame that says how long its contents are never gives
///   more or less than that. LZ4 can't expand more than 255 times, so a longer claim is damage too.
/// - Blocks: `measure` checks the structure and how far matches reach back, and the system decoder
///   must then give exactly that many bytes. On its own it takes a block that stops after a match
///   for a finished one, and says nothing when the output doesn't fit.
///
/// Format: https://github.com/lz4/lz4/blob/dev/doc/lz4_Frame_format.md
nonisolated enum LZ4 {
    /// What a listing calls the format, as 7-Zip's `Type` does for the others.
    static let type = "lz4"

    enum Failure: Error, Equatable {
        enum Damage: String {
            case header = "Headers Error"
            case data = "Data Error"
            case checksum = "CRC Failed"
            case cutOff = "Unexpected end of data"
        }

        case damaged(Damage)
        /// Needs a dictionary that isn't in the file, or is from a version with other rules.
        case unsupported
        case cancelled
        /// Whoever took the output doesn't want more (the TAR's reader stopped).
        case stopped
        case system(Int32)

        /// In 7-Zip's words, so a damaged LZ4 file reads like any other (`Failure`).
        func engineError(for name: String) -> EngineError {
            switch self {
            case .damaged(.header): EngineError(.failed, Damage.header.rawValue)
            case .damaged(let damage): EngineError(.failed, "\(damage.rawValue) : \(name)")
            case .unsupported: EngineError(.failed, "Unsupported Method : \(name)")
            case .cancelled: EngineError(.cancelled)
            case .stopped: EngineError(.failed)
            case .system(let code) where code == ENOSPC || code == EDQUOT: EngineError(.diskFull)
            case .system(let code): EngineError(.failed, String(cString: strerror(code)))
            }
        }
    }

    /// What a finished read found.
    struct Summary: Equatable, Sendable {
        /// `Lzip` finds the same things.
        var type = LZ4.type
        var size: Int64 = 0
        /// Every byte was covered by a checksum: the frame's own, or one for each block.
        var isChecked = true
        /// Something that isn't LZ4 follows the last frame. All frames before it were read.
        var hasDataAfterEnd = false
    }

    fileprivate static let frameMagic: UInt32 = 0x184D_2204
    fileprivate static let legacyMagic: UInt32 = 0x184C_2102
    fileprivate static let legacyBlock = 8 << 20
    /// How far back a match can reach.
    fileprivate static let window = 65_535

    fileprivate static func isSkippable(_ magic: UInt32) -> Bool { magic & 0xFFFF_FFF0 == 0x184D_2A50 }
    fileprivate static func isMagic(_ word: UInt32) -> Bool {
        word == frameMagic || word == legacyMagic || isSkippable(word)
    }

    /// Goes by the contents, as 7-Zip does; the name can say anything.
    static func isStream(atPath path: String) -> Bool {
        guard let input = try? Input(path) else { return false }
        // Zstandard has the same skippable frames, so what follows them decides.
        for _ in 0 ..< 1_000 {
            guard let word = try? input.word() else { return false }
            if word == frameMagic || word == legacyMagic { return true }
            guard isSkippable(word), let size = try? input.word(), (try? input.skip(Int64(size))) != nil else { return false }
        }
        return false
    }

    /// How long the contents are, as far as the file says so: `lz4` leaves it out by default. Reads
    /// headers only. Throws when Stow couldn't read the first frame anyway.
    static func declaredSize(atPath path: String) throws(Failure) -> Int64? {
        let input = try Input(path)
        var total: Int64?
        var blocks = 0
        do {
            while let magic = try input.word() {
                if isSkippable(magic) {
                    try input.skip(Int64(try input.requiredWord()))
                    continue
                }
                guard magic == frameMagic else { return magic == legacyMagic ? nil : total }
                let header = try Header(input)
                guard let size = header.contentSize else { return nil }
                // With another frame behind it, one frame's size would be wrong for the file.
                let sum = (total ?? 0).addingReportingOverflow(size)
                guard !sum.overflow else { return nil }
                let isFirst = total == nil
                total = sum.partialValue
                while case let word = try input.requiredWord(), word != 0 {
                    blocks += 1
                    guard blocks <= 10_000 else { return isFirst ? total : nil }
                    try input.skip(Int64(word & 0x7FFF_FFFF) + (header.checksBlocks ? 4 : 0))
                }
                if header.checksContents { try input.skip(4) }
            }
            return total
        } catch {
            // Damage further on is for reading the file to find; it still lists.
            if total == nil { throw error }
            return total
        }
    }

    /// Reads the file at `path` to its end, off the cooperative pool. Cancelling the task stops it
    /// between blocks.
    static func read(_ path: String, progress: @escaping @Sendable (Double) -> Void,
                     sink: @escaping @Sendable (UnsafeRawBufferPointer) throws(Failure) -> Void) async throws(Failure) -> Summary {
        let flag = CancelFlag()
        let result: Result<Summary, Failure> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do throws(Failure) {
                        continuation.resume(returning: .success(try readNow(path, cancelled: { flag.isSet },
                                                                            progress: progress, sink: sink)))
                    } catch {
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
        } onCancel: {
            flag.set()
        }
        return try result.get()
    }

    @discardableResult
    static func readNow(_ path: String, cancelled: () -> Bool = { false }, progress: (Double) -> Void = { _ in },
                        sink: (UnsafeRawBufferPointer) throws(Failure) -> Void) throws(Failure) -> Summary {
        let input = try Input(path)
        let decoder = Decoder(input)
        var summary = Summary()
        var frames = 0, percent = -1

        func step(_ bytes: UnsafeRawBufferPointer) throws(Failure) {
            if cancelled() { throw .cancelled }
            if !bytes.isEmpty { try sink(bytes) }
            summary.size += Int64(bytes.count)
            let done = Int(input.position * 100 / max(1, input.size))
            if done > percent {
                percent = done
                progress(Double(done) / 100)
            }
        }

        while !input.isAtEnd {
            if cancelled() { throw .cancelled }
            let magic: UInt32?
            do { magic = try input.word() } catch {
                guard frames > 0, error == .damaged(.cutOff) else { throw error }
                magic = nil // one to three bytes
            }
            switch magic {
            case frameMagic:
                if try !decoder.frame(step) { summary.isChecked = false }
                frames += 1
            case legacyMagic:
                try decoder.legacyFrame(step)
                summary.isChecked = false
                frames += 1
            case let word? where isSkippable(word):
                try input.skip(Int64(try input.requiredWord()))
            default:
                guard frames > 0 else { throw .damaged(.header) }
                summary.hasDataAfterEnd = true
                progress(1)
                return summary
            }
        }
        guard frames > 0 else { throw .damaged(.header) }
        progress(1)
        return summary
    }

    /// Walks a compressed block without unpacking it: how many bytes it makes, and how many of the
    /// `history` bytes before it its matches need. Nil when it's malformed or makes more than `limit`.
    static func measure(_ block: Span<UInt8>, history: Int, limit: Int) -> (size: Int, reach: Int)? {
        let end = block.count
        var at = 0, size = 0, reach = 0

        /// A length of 15 goes on in the bytes that follow, until one isn't 255.
        func extended(_ nibble: UInt8) -> Int? {
            var length = Int(nibble)
            guard length == 15 else { return length }
            while at < end {
                let byte = block[at]
                at += 1
                length += Int(byte)
                if length > limit { return nil }
                if byte != 255 { return length }
            }
            return nil
        }

        while at < end {
            let token = block[at]
            at += 1
            guard let literals = extended(token >> 4), literals <= end - at, literals <= limit - size else { return nil }
            at += literals
            size += literals
            if at == end { return (size, reach) } // the last sequence has no match
            guard end - at >= 2 else { return nil }
            let offset = Int(block[at]) | Int(block[at + 1]) << 8
            at += 2
            guard offset > 0, offset <= size + history else { return nil }
            reach = max(reach, offset - size)
            guard let length = extended(token & 15), length + 4 <= limit - size else { return nil }
            size += length + 4
        }
        return nil
    }
}

// MARK: - Frames

nonisolated private extension LZ4 {
    struct Header {
        var isLinked: Bool
        var checksBlocks: Bool
        var checksContents: Bool
        var contentSize: Int64?
        var blockLimit: Int

        /// Everything between the magic number and the first block.
        init(_ input: Input) throws(Failure) {
            // Flags and sizes, content size, dictionary ID, and the checksum of those.
            var bytes = [UInt8](repeating: 0, count: 2 + 8 + 4 + 1)
            try input.read(into: &bytes, at: 0, count: 2)
            let flags = bytes[0], sizes = bytes[1]
            let hasSize = flags & 0x08 != 0, hasDictionary = flags & 0x01 != 0
            let count = 2 + (hasSize ? 8 : 0) + (hasDictionary ? 4 : 0)
            try input.read(into: &bytes, at: 2, count: count - 2 + 1)
            let hash = bytes.withUnsafeBytes { XXH32.hash(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            guard bytes[count] == UInt8(truncatingIfNeeded: hash >> 8) else { throw .damaged(.header) }
            // The header is what its writer meant, so anything odd from here on isn't damage.
            guard flags >> 6 == 1, flags & 0x02 == 0, sizes & 0x8F == 0, sizes >> 4 >= 4, !hasDictionary else {
                throw .unsupported
            }
            isLinked = flags & 0x20 == 0
            checksBlocks = flags & 0x10 != 0
            checksContents = flags & 0x04 != 0
            blockLimit = 1 << (8 + 2 * Int(sizes >> 4)) // 4: 64 KB, 5: 256 KB, 6: 1 MB, 7: 4 MB
            if hasSize {
                let size = bytes[2 ..< 10].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard size / 255 <= UInt64(input.size) else { throw .damaged(.header) }
                contentSize = Int64(size)
            }
        }
    }

    /// One block at a time; its buffers are reused for every frame in the file.
    final class Decoder {
        /// Room before the packed block for `lead`: a token, a length, the window and an offset.
        private static let leadRoom = 1 + window / 255 + 1 + window + 2

        private let input: Input
        private var packed = Buffer()
        private var unpacked = Buffer()
        /// What linked blocks can refer back to: the last `past.count` bytes before `pastEnd`. It
        /// moves back to the buffer's start only when that is full, so tiny blocks stay cheap.
        private var past = Buffer()
        private var pastEnd = 0, pastCount = 0

        init(_ input: Input) { self.input = input }

        /// Reads one frame after its magic number. Returns whether checksums covered all of it.
        func frame(_ sink: (UnsafeRawBufferPointer) throws(Failure) -> Void) throws(Failure) -> Bool {
            let header = try Header(input)
            pastEnd = 0
            pastCount = 0
            var hash = XXH32()
            var total: Int64 = 0
            while case let word = try input.requiredWord(), word != 0 {
                let count = Int(word & 0x7FFF_FFFF), isStored = word >> 31 == 1
                guard count <= header.blockLimit else { throw .damaged(.data) }
                let block = try readBlock(count)
                if header.checksBlocks, try input.requiredWord() != XXH32.hash(block) { throw .damaged(.checksum) }
                let bytes = isStored ? block : try unpack(count, limit: header.blockLimit)
                total += Int64(bytes.count)
                if let size = header.contentSize, total > size { throw .damaged(.data) }
                if header.checksContents { hash.update(bytes) }
                if header.isLinked { remember(bytes) }
                try sink(bytes)
            }
            if header.checksContents, try input.requiredWord() != hash.digest() { throw .damaged(.checksum) }
            if let size = header.contentSize, total != size { throw .damaged(.data) }
            return header.checksContents || header.checksBlocks
        }

        /// The format before frames (`lz4 -l`, Linux kernels): 8 MB blocks up to the end of the file
        /// or the next frame. Only the last one may be shorter, which is all there is to check.
        func legacyFrame(_ sink: (UnsafeRawBufferPointer) throws(Failure) -> Void) throws(Failure) {
            pastEnd = 0
            pastCount = 0
            var isLast = false
            while !input.isAtEnd {
                if isLast, input.size - input.position < 4 { return }
                let word = try input.requiredWord()
                if word == 0 { return }
                let isBlock = word <= legacyBlock + legacyBlock / 255 + 16
                if isMagic(word) || (isLast && !isBlock) {
                    input.unread(word) // the next frame, or data after the end
                    return
                }
                guard isBlock, !isLast else { throw .damaged(.data) }
                _ = try readBlock(Int(word))
                let bytes = try unpack(Int(word), limit: legacyBlock)
                isLast = bytes.count < legacyBlock
                try sink(bytes)
            }
        }

        private func readBlock(_ count: Int) throws(Failure) -> UnsafeRawBufferPointer {
            let room = packed.room(Self.leadRoom + count)
            let block = UnsafeMutableRawBufferPointer(rebasing: room[Self.leadRoom ..< Self.leadRoom + count])
            try input.read(into: block)
            return UnsafeRawBufferPointer(block)
        }

        /// Unpacks the block `readBlock` just read.
        private func unpack(_ count: Int, limit: Int) throws(Failure) -> UnsafeRawBufferPointer {
            let source = packed.room(Self.leadRoom + count)
            let block = UnsafeRawBufferPointer(rebasing: source[Self.leadRoom ..< Self.leadRoom + count])
            guard let (size, reach) = measure(block.assumingMemoryBound(to: UInt8.self).span, history: pastCount, limit: limit)
            else { throw .damaged(.data) }
            let lead = reach > 0 ? writeLead(reach, before: Self.leadRoom, in: source) : (packed: 0, unpacked: 0)
            // One byte to spare: a decoder that would go on must show.
            let expected = lead.unpacked + size
            let output = unpacked.room(expected + 1)
            if size > 0 {
                let start = Self.leadRoom - lead.packed
                let written = compression_decode_buffer(output.baseAddress!.assumingMemoryBound(to: UInt8.self), expected + 1,
                                                        source.baseAddress!.assumingMemoryBound(to: UInt8.self) + start,
                                                        lead.packed + count, nil, COMPRESSION_LZ4_RAW)
                guard written == expected else { throw .damaged(.data) }
            }
            return UnsafeRawBufferPointer(rebasing: output[lead.unpacked ..< expected])
        }

        /// The system decoder starts every block afresh, but a linked block refers to the ones before
        /// it. So those bytes go in front, as a sequence of the same block: all of them as literals,
        /// then the match that every sequence but the last needs. That copies the literals' first
        /// four bytes, so the last four go there: "wxyz" + "…stuv" + its match "wxyz".
        private func writeLead(_ reach: Int, before end: Int, in buffer: UnsafeMutableRawBufferPointer) -> (packed: Int, unpacked: Int) {
            let count = max(reach, 4) // `remember` keeps zeros in front of a shorter past
            let bytes = past.room(pastEnd)[pastEnd - count ..< pastEnd]
            let packedCount = 1 + (count >= 15 ? (count - 15) / 255 + 1 : 0) + count + 2
            var at = end - packedCount
            buffer[at] = UInt8(min(count, 15)) << 4
            at += 1
            if count >= 15 {
                var rest = count - 15
                while rest >= 255 {
                    buffer[at] = 255
                    at += 1
                    rest -= 255
                }
                buffer[at] = UInt8(rest)
                at += 1
            }
            let head = UnsafeMutableRawBufferPointer(rebasing: buffer[at ..< at + 4])
            head.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes.suffix(4)))
            let body = UnsafeMutableRawBufferPointer(rebasing: buffer[at + 4 ..< at + count])
            body.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes.dropLast(4)))
            buffer[end - 2] = UInt8(count & 0xFF)
            buffer[end - 1] = UInt8(count >> 8)
            return (packedCount, count + 4)
        }

        private func remember(_ bytes: UnsafeRawBufferPointer) {
            let kept = UnsafeRawBufferPointer(rebasing: bytes.suffix(window))
            guard !kept.isEmpty else { return }
            let buffer = past.room(1 << 20)
            if pastEnd == 0 {
                UnsafeMutableRawBufferPointer(rebasing: buffer[..<4]).initializeMemory(as: UInt8.self, repeating: 0)
                pastEnd = 4
            }
            if kept.count > buffer.count - pastEnd {
                let count = max(4, min(pastCount, window))
                memmove(buffer.baseAddress!, buffer.baseAddress! + pastEnd - count, count)
                pastEnd = count
            }
            UnsafeMutableRawBufferPointer(rebasing: buffer[pastEnd ..< pastEnd + kept.count]).copyMemory(from: kept)
            pastEnd += kept.count
            pastCount = min(window, pastCount + kept.count)
        }
    }

    /// Memory that grows to what's asked for and isn't cleared in between.
    struct Buffer: ~Copyable {
        private var bytes = UnsafeMutableRawBufferPointer(start: nil, count: 0)

        mutating func room(_ count: Int) -> UnsafeMutableRawBufferPointer {
            if bytes.count < count {
                let larger = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 16)
                larger.copyMemory(from: UnsafeRawBufferPointer(bytes))
                bytes.deallocate()
                bytes = larger
            }
            return bytes
        }

        deinit { bytes.deallocate() }
    }

    /// The file, front to back.
    final class Input {
        let size: Int64
        private(set) var position: Int64 = 0
        private let file: UnsafeMutablePointer<FILE>
        private var returned: UInt32?

        init(_ path: String) throws(Failure) {
            guard let file = fopen(path, "re") else { throw .system(errno) }
            // A link to a descriptor (`SevenZip.Prepared`) opens where its last reader stopped.
            lseek(fileno(file), 0, SEEK_SET)
            self.file = file
            setvbuf(file, nil, _IOFBF, 1 << 18)
            var info = stat()
            size = fstat(fileno(file), &info) == 0 ? Int64(info.st_size) : 0
        }

        deinit { fclose(file) }

        var isAtEnd: Bool { returned == nil && position >= size }

        func read(into buffer: UnsafeMutableRawBufferPointer) throws(Failure) {
            guard !buffer.isEmpty else { return }
            let count = fread(buffer.baseAddress!, 1, buffer.count, file)
            position += Int64(count)
            guard count < buffer.count else { return }
            throw ferror(file) != 0 ? .system(errno) : .damaged(.cutOff)
        }

        func read(into bytes: inout [UInt8], at offset: Int, count: Int) throws(Failure) {
            let result = bytes.withUnsafeMutableBytes { buffer -> Result<Void, Failure> in
                do throws(Failure) {
                    return .success(try read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[offset ..< offset + count])))
                } catch { return .failure(error) }
            }
            try result.get()
        }

        /// The next four bytes; nil at the end of the file, and damage when only some are left.
        func word() throws(Failure) -> UInt32? {
            if let word = returned {
                returned = nil
                return word
            }
            guard !isAtEnd else { return nil }
            var bytes: [UInt8] = [0, 0, 0, 0]
            try read(into: &bytes, at: 0, count: 4)
            return bytes.reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }

        func requiredWord() throws(Failure) -> UInt32 {
            guard let word = try word() else { throw .damaged(.cutOff) }
            return word
        }

        func unread(_ word: UInt32) { returned = word }

        func skip(_ count: Int64) throws(Failure) {
            guard count <= size - position else { throw .damaged(.cutOff) }
            guard fseeko(file, count, SEEK_CUR) == 0 else { throw .system(errno) }
            position += count
        }
    }
}

// MARK: - As an archive

nonisolated extension LZ4 {
    static func write(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws(Failure) {
        var rest = bytes[...]
        while !rest.isEmpty {
            let count = Darwin.write(descriptor, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw errno == EPIPE ? .stopped : .system(errno)
            }
            rest = rest.dropFirst(count)
        }
    }
}

nonisolated extension IntegrityReport {
    init(_ stream: LZ4.Summary) {
        self.init(type: stream.type, basis: .stream, files: 1, checked: stream.isChecked ? 1 : 0)
    }
}

/// An LZ4 or LZIP file is an archive of one file, named after it, like GZIP and Zstandard files.
nonisolated extension SevenZip {
    static func listLZ4(_ path: String) throws(EngineError) -> ArchiveListing {
        let name = innerName(of: path)
        let size: Int64?
        let isLzip = Lzip.isStream(atPath: path)
        do throws(LZ4.Failure) {
            size = try isLzip ? Lzip.declaredSize(atPath: path) : LZ4.declaredSize(atPath: path)
        } catch { throw error.engineError(for: name) }
        return ArchiveListing(type: isLzip ? Lzip.type : LZ4.type, physicalSize: Prepared.size(atPath: path),
                              entries: [ListedEntry(path: name, isFolder: false, size: size ?? 0, isSizeUnknown: size == nil ? true : nil)])
    }

    static func extractLZ4(_ path: String, into directory: URL, paths: [String],
                           progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) {
        let name = innerName(of: path)
        guard paths.isEmpty || paths.contains(name) else { return }
        let file = directory.path + "/" + name
        let output = open(file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard output >= 0 else { throw LZ4.Failure.system(errno).engineError(for: name) }
        do {
            defer { close(output) }
            try await readLZ4(path, progress: progress) { bytes throws(LZ4.Failure) in try LZ4.write(bytes, to: output) }
        } catch {
            unlink(file) // never part of a file under the whole one's name
            throw error
        }
    }

    /// Reads everything and keeps nothing.
    static func testLZ4(_ path: String, progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> LZ4.Summary {
        do {
            return try await readLZ4(path, progress: progress) { _ in }
        } catch {
            var error = error
            if error.failure == .failed, error.message.hasSuffix(" : " + innerName(of: path)),
               !error.message.hasPrefix("Unsupported Method") {
                error.damage = DamagedFiles([innerName(of: path)])
            }
            throw error
        }
    }

    /// Either format to its end, by the reader that knows it.
    static func unpack(_ path: String, progress: @escaping @Sendable (Double) -> Void,
                       sink: @escaping @Sendable (UnsafeRawBufferPointer) throws(LZ4.Failure) -> Void) async throws(LZ4.Failure) -> LZ4.Summary {
        try await Lzip.isStream(atPath: path) ? Lzip.read(path, progress: progress, sink: sink) : LZ4.read(path, progress: progress, sink: sink)
    }

    /// 7-Zip fails a lone stream with something else behind it, so this does too: it could be a
    /// second frame whose start is damaged. A tar says itself where it ends (`lz4Pipeline`).
    @discardableResult
    private static func readLZ4(_ path: String, progress: @escaping @Sendable (Double) -> Void,
                                sink: @escaping @Sendable (UnsafeRawBufferPointer) throws(LZ4.Failure) -> Void)
        async throws(EngineError) -> LZ4.Summary {
        let summary: LZ4.Summary
        do throws(LZ4.Failure) {
            summary = try await unpack(path, progress: progress, sink: sink)
        } catch { throw error.engineError(for: innerName(of: path)) }
        if summary.hasDataAfterEnd {
            throw EngineError(.failed, "There are some data after the end of the payload data : \(innerName(of: path))")
        }
        return summary
    }
}

// MARK: - Checksum

/// xxHash's 32-bit hash with seed 0, the only one LZ4 uses.
nonisolated struct XXH32 {
    private static let prime1: UInt32 = 0x9E37_79B1, prime2: UInt32 = 0x85EB_CA77, prime3: UInt32 = 0xC2B2_AE3D
    private static let prime4: UInt32 = 0x27D4_EB2F, prime5: UInt32 = 0x1656_67B1

    private var lanes = (prime1 &+ prime2, prime2, UInt32(0), 0 &- prime1)
    private var total: UInt64 = 0
    /// The input's last bytes, short of a full stripe of 16.
    private var tail = [UInt8]()

    static func hash(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        var hash = XXH32()
        hash.update(bytes)
        return hash.digest()
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        total += UInt64(bytes.count)
        var bytes = bytes[...]
        if !tail.isEmpty {
            let missing = bytes.prefix(16 - tail.count)
            tail.append(contentsOf: missing)
            bytes = bytes.dropFirst(missing.count)
            guard tail.count == 16 else { return }
            var lanes = lanes
            tail.withUnsafeBytes { Self.consume($0, &lanes) }
            self.lanes = lanes
            tail.removeAll(keepingCapacity: true)
        }
        let whole = bytes.count & ~15
        Self.consume(UnsafeRawBufferPointer(rebasing: bytes.prefix(whole)), &lanes)
        tail.append(contentsOf: bytes.dropFirst(whole))
    }

    func digest() -> UInt32 {
        var hash = total >= 16
            ? Self.rotate(lanes.0, 1) &+ Self.rotate(lanes.1, 7) &+ Self.rotate(lanes.2, 12) &+ Self.rotate(lanes.3, 18)
            : Self.prime5
        hash &+= UInt32(truncatingIfNeeded: total)
        tail.withUnsafeBytes { tail in
            var at = 0
            while tail.count - at >= 4 {
                hash = Self.rotate(hash &+ Self.word(tail, at) &* Self.prime3, 17) &* Self.prime4
                at += 4
            }
            while at < tail.count {
                hash = Self.rotate(hash &+ UInt32(tail[at]) &* Self.prime5, 11) &* Self.prime1
                at += 1
            }
        }
        hash = (hash ^ hash >> 15) &* Self.prime2
        hash = (hash ^ hash >> 13) &* Self.prime3
        return hash ^ hash >> 16
    }

    private static func consume(_ stripes: UnsafeRawBufferPointer, _ lanes: inout (UInt32, UInt32, UInt32, UInt32)) {
        var (a, b, c, d) = lanes
        for at in stride(from: 0, to: stripes.count, by: 16) {
            a = rotate(a &+ word(stripes, at) &* prime2, 13) &* prime1
            b = rotate(b &+ word(stripes, at + 4) &* prime2, 13) &* prime1
            c = rotate(c &+ word(stripes, at + 8) &* prime2, 13) &* prime1
            d = rotate(d &+ word(stripes, at + 12) &* prime2, 13) &* prime1
        }
        lanes = (a, b, c, d)
    }

    @inline(__always)
    private static func word(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 { value << count | value >> (32 - count) }
}
