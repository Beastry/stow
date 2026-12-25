import Foundation
import zlib

/// Reads LZIP files. 7-Zip knows the LZMA data in them but not what's around it, so each member goes to
/// `7zz` as an LZMA file, through pipes, and Stow compares the size and the checksum the member ends with.
/// Small members go to it together, as a ZIP's entries.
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

        /// The LZMA data, up to its end mark.
        var data: Range<Int64> {
            let start = start + Int64(headerLength)
            return start ..< max(start, end - Int64(trailer == nil ? 0 : trailerLength))
        }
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
        for group in groups(of: members) {
            summary.size += try await unpack(group, of: file, with: sevenZip, progress: progress, sink: sink)
        }
        // What still came out of the last member was handed over.
        if last.trailer == nil { throw .damaged(.cutOff) }
        progress(1)
        return summary
    }

    /// Starting 7-Zip takes far longer than unpacking a small member, and `tarlz --no-solid` writes one for
    /// every file in a TAR: 4,000 of them took 17 seconds. A ZIP holds 65,535 entries.
    private static func groups(of members: [Member]) -> [ArraySlice<Member>] {
        var groups: [ArraySlice<Member>] = [], start = 0
        while start < members.count {
            var end = start, room: Int64 = 16 << 20
            while end < members.count, end - start < 60_000, let trailer = members[end].trailer, trailer.size < UInt32.max,
                  members[end].data.count <= min(1 << 20, room) {
                room -= Int64(members[end].data.count)
                end += 1
            }
            end = max(end, start + 1)
            groups.append(members[start ..< end])
            start = end
        }
        return groups
    }

    /// The members' data as a ZIP's entries, for 7-Zip to read in one go. It only takes a ZIP from a file.
    private static func zip(of members: ArraySlice<Member>, in file: File) throws(LZ4.Failure) -> URL {
        var entries = Data(), directory = Data()
        for (number, member) in members.enumerated() {
            guard let trailer = member.trailer, let data = file.bytes(member.data.count, at: member.data.lowerBound) else { throw .system(EIO) }
            let name = Data(String(number).utf8)
            // Version 6.3, which has LZMA; bit 1 says that the data has an end mark. The date is the first a ZIP can have.
            var fields = Data()
            for value in [63, 2, 14, 0, 0x21] as [UInt64] { fields += littleEndian(value, 2) }
            for value in [UInt64(trailer.checksum), UInt64(data.count + 9), UInt64(trailer.size)] { fields += littleEndian(value, 4) }
            fields += littleEndian(UInt64(name.count), 2) + [0, 0]
            directory += [0x50, 0x4B, 1, 2, 63, 0]
            directory += fields
            directory += Data(count: 10)
            directory += littleEndian(UInt64(entries.count), 4)
            directory += name
            entries += [0x50, 0x4B, 3, 4]
            entries += fields
            entries += name
            entries += [9, 20, 5, 0, 0x5D]
            entries += littleEndian(UInt64(member.dictionary), 4)
            entries += data
        }
        var end = Data([0x50, 0x4B, 5, 6, 0, 0, 0, 0])
        for (value, length) in [(members.count, 2), (members.count, 2), (directory.count, 4), (entries.count, 4), (0, 2)] {
            end += littleEndian(UInt64(value), length)
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "stow-\(UUID().uuidString).zip")
        do { try (entries + directory + end).write(to: url) } catch {
            try? FileManager.default.removeItem(at: url)
            throw .system(EngineError(error).failure == .diskFull ? ENOSPC : EIO)
        }
        return url
    }

    private static func littleEndian(_ value: UInt64, _ length: Int) -> [UInt8] {
        (0 ..< length).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    /// Compares what comes out of 7-Zip with what each member says about itself.
    private struct Check {
        var members: ArraySlice<Member>
        /// Of all members, and of the one that's coming out.
        var total: Int64 = 0, size: Int64 = 0
        var checksum: UInt32 = 0

        /// False when a member that another follows isn't right.
        mutating func add(_ bytes: UnsafeRawBufferPointer) -> Bool {
            var rest = bytes[...]
            while members.count > 1, let trailer = members.first?.trailer, trailer.size - size <= rest.count {
                take(&rest, Int(trailer.size - size))
                guard checksum == trailer.checksum else { return false }
                members.removeFirst()
                (size, checksum) = (0, 0)
            }
            take(&rest, rest.count)
            return true
        }

        private mutating func take(_ rest: inout Slice<UnsafeRawBufferPointer>, _ count: Int) {
            guard count > 0 else { return }
            let bytes = UnsafeRawBufferPointer(rebasing: rest.prefix(count))
            checksum = UInt32(truncatingIfNeeded: crc32(UInt(checksum), bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(count)))
            size += Int64(count)
            total += Int64(count)
            rest = rest.dropFirst(count)
        }
    }

    /// One member goes through a pipe, however long it is; several are in a ZIP.
    private static func unpack(_ members: ArraySlice<Member>, of file: File, with sevenZip: SevenZip, progress: @escaping @Sendable (Double) -> Void,
                               sink: @escaping @Sendable (UnsafeRawBufferPointer) throws(LZ4.Failure) -> Void) async throws(LZ4.Failure) -> Int64 {
        guard let member = members.first else { return 0 }
        let zip = members.count > 1 ? try zip(of: members, in: file) : nil
        defer { if let zip { try? FileManager.default.removeItem(at: zip) } }
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1]
        guard pipe(&input) == 0, pipe(&output) == 0 else { throw .system(errno) }
        let null = open("/dev/null", O_RDWR)
        let pid = sevenZip.spawn(["x", "-so", "-bd", "-bso0"] + (zip.map { ["-tzip", $0.path] } ?? ["-si", "-tlzma"]),
                                 stdin: input[0], stdout: output[1], stderr: null)
        for descriptor in [input[0], output[1], null] where descriptor >= 0 { close(descriptor) }
        let feeding = input[1], reading = output[0]
        guard let pid else {
            close(feeding)
            close(reading)
            throw .system(ENOENT)
        }
        // Once 7-Zip is gone, writing fails with EPIPE instead of ending the engine.
        _ = fcntl(feeding, F_SETNOSIGPIPE, 1)
        let child = ChildProcess(pid), isPiped = zip == nil
        let header = [0x5D] + littleEndian(UInt64(member.dictionary), 4) + [UInt8](repeating: 0xFF, count: 8) // up to its end mark
        let (unpacked, status) = await withTaskCancellationHandler {
            async let fed: Void = offPool {
                defer { close(feeding) }
                guard isPiped, write(header, to: feeding) else { return }
                var at = member.data.lowerBound
                while at < member.data.upperBound, let bytes = file.bytes(Int(min(member.data.upperBound - at, 256 << 10)), at: at), write(bytes, to: feeding) {
                    at += Int64(bytes.count)
                    progress(Double(at) / Double(file.size))
                }
            }
            let unpacked = await offPool { () -> Result<Check, LZ4.Failure> in
                defer { close(reading) }
                var check = Check(members: members)
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 << 10, alignment: 16)
                defer { buffer.deallocate() }
                while true {
                    let count = Darwin.read(reading, buffer.baseAddress, buffer.count)
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { return .failure(.system(errno)) }
                    let bytes = UnsafeRawBufferPointer(rebasing: buffer[..<count])
                    do throws(LZ4.Failure) {
                        if count > 0 { try sink(bytes) }
                        // At the end once more: empty members may be left.
                        guard check.add(bytes) else { throw .damaged(.checksum) }
                    } catch {
                        child.terminate()
                        return .failure(error)
                    }
                    if count == 0 { return .success(check) }
                    if !isPiped, let next = check.members.first { progress(Double(next.start) / Double(file.size)) }
                }
            }
            await fed
            return (unpacked, await child.exitStatus())
        } onCancel: {
            child.terminate()
        }
        if Task.isCancelled { throw .cancelled }
        let check = try unpacked.get()
        guard let last = members.last?.trailer else { return check.total }
        guard check.members.count == 1, check.size == last.size else { throw .damaged(.data) }
        guard check.checksum == last.checksum else { throw .damaged(.checksum) }
        guard status == 0 else { throw .damaged(.data) }
        return check.total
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

nonisolated private extension Int64 {
    func addingClamped(_ other: Int64) -> Int64 {
        let sum = addingReportingOverflow(other)
        return sum.overflow ? .max : sum.partialValue
    }
}
