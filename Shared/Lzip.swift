import Foundation
import zlib

/// Reads LZIP files. 7-Zip knows the LZMA data in them but not what's around it, so each member goes to
/// `7zz` as an LZMA file, through pipes, and Stow compares the size and the checksum the member ends with.
/// Runs in the engine, in the place of `LZ4.read`.
///
/// Everything in the file is untrusted. Nothing in it is used to reserve memory here, and 7-Zip gets a
/// dictionary size only within the format's own limits.
///
/// Format: https://www.nongnu.org/lzip/manual/lzip_manual.html#File-format
nonisolated enum Lzip {
    /// 7-Zip's `Type` for it, if it had one.
    static let type = "lzip"

    private static let headerLength = 6, trailerLength = 20, shortestMember: Int64 = 36
    /// How far from the end of the file the last member may end.
    private static let mostPadding: Int64 = 64 << 10

    /// One compressed piece. `lzip` writes one, `plzip` and `tarlz` many.
    private struct Member {
        var start: Int64
        var end: Int64
        var dictionary: UInt32
        /// Nil when the file breaks off before it.
        var trailer: (checksum: UInt32, size: Int64)?
    }

    static func isStream(atPath path: String) -> Bool { File(path)?.dictionary(at: 0) != nil }

    /// How long the contents are: every member says so at its end. Nil when the file is cut off.
    static func declaredSize(atPath path: String) throws(LZ4.Failure) -> Int64? {
        guard let file = File(path) else { throw .system(errno) }
        let sizes = file.members().list.map(\.trailer?.size)
        return sizes.contains(nil) ? nil : sizes.reduce(0) { $0.addingClamped($1 ?? 0) }
    }

    /// Reads the file at `path` to its end. Cancelling the task stops it.
    static func read(_ path: String, progress: @escaping @Sendable (Double) -> Void,
                     sink: @escaping @Sendable (UnsafeRawBufferPointer) throws(LZ4.Failure) -> Void) async throws(LZ4.Failure) -> LZ4.Summary {
        guard let file = File(path) else { throw .system(errno) }
        guard let sevenZip = SevenZip.bundled() else { throw .system(ENOENT) }
        let (members, hasDataAfterEnd) = file.members()
        guard let last = members.last else { throw .damaged(.header) }
        var summary = LZ4.Summary(type: type, hasDataAfterEnd: hasDataAfterEnd)
        for member in members {
            summary.size += try await unpack(member, of: file, with: sevenZip, progress: progress, sink: sink)
        }
        // What still came out of the last member was handed over.
        if last.trailer == nil { throw .damaged(.cutOff) }
        progress(1)
        return summary
    }

    private static func unpack(_ member: Member, of file: File, with sevenZip: SevenZip, progress: @escaping @Sendable (Double) -> Void,
                               sink: @escaping @Sendable (UnsafeRawBufferPointer) throws(LZ4.Failure) -> Void) async throws(LZ4.Failure) -> Int64 {
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1]
        guard pipe(&input) == 0, pipe(&output) == 0 else { throw .system(errno) }
        let null = open("/dev/null", O_RDWR)
        let pid = sevenZip.spawn(["x", "-so", "-bd", "-bso0", "-si", "-tlzma"], stdin: input[0], stdout: output[1], stderr: null)
        for descriptor in [input[0], output[1], null] where descriptor >= 0 { close(descriptor) }
        let feeding = input[1], reading = output[0]
        guard let pid else {
            close(feeding)
            close(reading)
            throw .system(ENOENT)
        }
        // Once 7-Zip is gone, writing fails with EPIPE instead of ending the engine.
        _ = fcntl(feeding, F_SETNOSIGPIPE, 1)
        let child = ChildProcess(pid)
        let start = member.start + Int64(headerLength), end = member.end - Int64(member.trailer == nil ? 0 : trailerLength)
        let header = [0x5D] + member.dictionary.littleEndianBytes + [UInt8](repeating: 0xFF, count: 8) // up to its end mark
        let (unpacked, status) = await withTaskCancellationHandler {
            async let fed: Void = offPool {
                defer { close(feeding) }
                guard write(header, to: feeding) else { return }
                var at = start
                while at < end, let bytes = file.bytes(Int(min(end - at, 256 << 10)), at: at), write(bytes, to: feeding) {
                    at += Int64(bytes.count)
                    progress(Double(at) / Double(file.size))
                }
            }
            let unpacked = await offPool { () -> Result<(size: Int64, checksum: UInt32), LZ4.Failure> in
                defer { close(reading) }
                var size: Int64 = 0, checksum = crc32(0, nil, 0)
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 << 10, alignment: 16)
                defer { buffer.deallocate() }
                while true {
                    let count = Darwin.read(reading, buffer.baseAddress, buffer.count)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return count == 0 ? .success((size, UInt32(truncatingIfNeeded: checksum))) : .failure(.system(errno)) }
                    let bytes = UnsafeRawBufferPointer(rebasing: buffer[..<count])
                    size += Int64(count)
                    checksum = crc32(checksum, bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(count))
                    do throws(LZ4.Failure) { try sink(bytes) } catch {
                        child.terminate()
                        return .failure(error)
                    }
                }
            }
            await fed
            return (unpacked, await child.exitStatus())
        } onCancel: {
            child.terminate()
        }
        if Task.isCancelled { throw .cancelled }
        let (size, checksum) = try unpacked.get()
        guard let trailer = member.trailer else { return size }
        guard status == 0, size == trailer.size else { throw .damaged(.data) }
        guard checksum == trailer.checksum else { throw .damaged(.checksum) }
        return size
    }

    /// False when 7-Zip has gone.
    private static func write(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        bytes.withUnsafeBytes { bytes in
            do throws(LZ4.Failure) {
                try LZ4.write(bytes, to: descriptor)
                return true
            } catch { return false }
        }
    }

    /// Blocking reads and writes off the cooperative pool.
    private static func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    private final class File: Sendable {
        private let descriptor: Int32
        let size: Int64

        init?(_ path: String) {
            descriptor = open(path, O_RDONLY | O_CLOEXEC)
            size = SevenZip.Prepared.size(atPath: path)
            if descriptor < 0 { return nil }
        }

        deinit { if descriptor >= 0 { close(descriptor) } }

        func bytes(_ count: Int, at offset: Int64) -> [UInt8]? {
            guard offset >= 0, count > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: count)
            return pread(descriptor, &bytes, count, offset) == count ? bytes : nil
        }

        /// "LZIP", version 1 and the dictionary's size: a power of two less some sixteenths of it.
        func dictionary(at offset: Int64) -> UInt32? {
            guard let bytes = bytes(headerLength, at: offset), bytes.starts(with: "LZIP\u{1}".utf8) else { return nil }
            let power = bytes[5] & 0x1F
            guard (12...29).contains(power) else { return nil }
            let size = UInt32(1) << power
            return max(size - size / 16 * UInt32(bytes[5] >> 5), 4_096)
        }

        /// From the end, where each member says how long it is, to the start. If that doesn't lead there, the file
        /// is taken for one member that's cut off. Empty when it isn't an LZIP file.
        func members() -> (list: [Member], hasDataAfterEnd: Bool) {
            let whole = dictionary(at: 0).map { [Member(start: 0, end: size, dictionary: $0)] } ?? []
            guard let last = stride(from: size, through: max(size - mostPadding, shortestMember), by: -1).first(where: { member(endingAt: $0) != nil }) else { return (whole, false) }
            var list: [Member] = [], end = last
            while end > 0 {
                guard let member = member(endingAt: end) else { return (whole, false) }
                list.append(member)
                end = member.start
            }
            list.reverse()
            if let dictionary = dictionary(at: last) { return (list + [Member(start: last, end: size, dictionary: dictionary)], false) }
            return (list, !(bytes(Int(size - last), at: last) ?? []).allSatisfy { $0 == 0 })
        }

        private func member(endingAt end: Int64) -> Member? {
            guard end >= shortestMember, let trailer = bytes(trailerLength, at: end - Int64(trailerLength)) else { return nil }
            func number(_ range: Range<Int>) -> UInt64 { trailer[range].reversed().reduce(0) { $0 << 8 | UInt64($1) } }
            guard let length = Int64(exactly: number(12 ..< 20)), let size = Int64(exactly: number(4 ..< 12)), (shortestMember...end).contains(length),
                  let dictionary = dictionary(at: end - length) else { return nil }
            return Member(start: end - length, end: end, dictionary: dictionary, trailer: (UInt32(number(0 ..< 4)), size))
        }
    }
}

nonisolated private extension UInt32 {
    var littleEndianBytes: [UInt8] { (0 ..< 4).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) } }
}

nonisolated private extension Int64 {
    func addingClamped(_ other: Int64) -> Int64 {
        let sum = addingReportingOverflow(other)
        return sum.overflow ? .max : sum.partialValue
    }
}
