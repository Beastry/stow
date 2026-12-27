import Foundation
import Darwin

/// Stow writes byte-split archives (`name.zip.001`, `name.7z.001`, `name.tar.gz.001`). Only explicitly readable
/// siblings are opened, one by one; the engine never gets a directory capability.
/// How the parts are named is in SplitArchiveNames.swift.
nonisolated extension SplitArchive {
    /// A number of parts people may ask for (#322): three-digit part names end at .999.
    static let partCountRange = 2...999
    /// No part is smaller than this, as with a custom part size: a tiny archive gets fewer parts.
    static let minimumPartBytes: Int64 = 1_024

    /// How many parts `count` gives an archive of `total` bytes: fewer when parts would fall
    /// under `minimumPartBytes`, never fewer than one.
    static func partCount(total: Int64, requested count: Int) -> Int {
        let wanted = min(max(count, 1), partCountRange.upperBound)
        return Int(min(Int64(wanted), max(1, total / minimumPartBytes)))
    }

    /// The parts' sizes, in order: as equal as bytes allow, the first ones one byte larger when
    /// `total` doesn't divide evenly. They always add up to `total`.
    static func partSizes(total: Int64, requested count: Int) -> [Int64] {
        guard total > 0 else { return [] }
        let parts = Int64(partCount(total: total, requested: count))
        let base = total / parts, extra = total % parts
        return (0..<parts).map { base + ($0 < extra ? 1 : 0) }
    }

    /// Parts of `size` bytes and the rest; one when that's enough.
    static func partSizes(total: Int64, atMost size: Int64) -> [Int64] {
        guard total > 0, size > 0 else { return [] }
        return stride(from: 0, to: total, by: Int(size)).map { min(size, total - $0) }
    }

    /// Cuts `archive` into `count` parts (#322).
    static func split(_ archive: URL, into count: Int) async throws(EngineError) {
        try await split(archive) { partSizes(total: $0, requested: count) }
    }

    /// Cuts `archive` into parts of `size` bytes. One that fits stays a file of its own.
    static func split(_ archive: URL, atMost size: Int64) async throws(EngineError) {
        try await split(archive) { total in total <= size ? [] : partSizes(total: total, atMost: size) }
    }

    /// Cuts `archive` into "name.001", "name.002"… beside it and removes it. The same byte
    /// split 7-Zip's `-v` writes, so the parts open the same way. On failure or cancellation the
    /// parts written so far are removed and the archive is left as it was, as it is without sizes.
    @concurrent
    private static func split(_ archive: URL, sizes: @Sendable (Int64) -> [Int64]) async throws(EngineError) {
        let path = archive.path
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw EngineError(.failed, String(localized: "7-Zip didn’t write an archive."))
        }
        let sizes = sizes(Int64(info.st_size))
        guard !sizes.isEmpty else { return }
        var written: [URL] = []
        do {
            let input = try FileHandle(forReadingFrom: archive)
            defer { try? input.close() }
            for (index, size) in sizes.enumerated() {
                let part = URL(filePath: path + "." + String(format: "%03d", index + 1))
                let fd = Darwin.open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
                guard fd >= 0 else { throw EngineError(errno: errno) }
                written.append(part)
                let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? output.close() }
                var remaining = size
                while remaining > 0 {
                    try Task.checkCancellation()
                    let bytes = try input.nextChunk(Int(min(remaining, 1024 * 1024))) ?? Data()
                    guard !bytes.isEmpty else { throw EngineError(.failed, String(localized: "The archive ended early while it was being split.")) }
                    try output.write(contentsOf: bytes)
                    remaining -= Int64(bytes.count)
                }
            }
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: archive)
        } catch {
            for part in written { try? FileManager.default.removeItem(at: part) }
            if error is CancellationError { throw EngineError(.cancelled) }
            throw error as? EngineError ?? EngineError(error)
        }
    }

    /// Every part of the archive `part` is one of, in order, whichever of them that is. A gap is named;
    /// parts missing at the end aren't known here: the archive just ends early.
    static func parts(for part: URL) throws -> [URL] {
        guard let base = baseName(part.lastPathComponent) else { throw EngineError(.missingVolume) }
        let folder = part.deletingLastPathComponent()
        let siblings = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let parts = siblings.filter { baseName($0.lastPathComponent) == base }
            .map { (url: $0, number: Int($0.pathExtension) ?? 0) }.sorted { $0.number < $1.number }
        guard let last = parts.last, let width = parts.map(\.url.pathExtension.count).min() else { throw EngineError(.fileGone) }
        func name(_ number: Int) -> String { base + "." + String(format: "%0*d", width, number) }
        let found = Set(parts.map(\.number))
        // As many as the message has room for: a number can be anything, a date too.
        let missing = Array((1...max(last.number, 1)).lazy.filter { !found.contains($0) }.prefix(5))
        guard missing.isEmpty else { throw EngineError.missingParts(missing.map(name)) }
        for (index, part) in parts.enumerated() where part.number != index + 1 || part.url.lastPathComponent != name(index + 1) {
            throw EngineError(.missingVolume)
        }
        return parts.map(\.url)
    }

    /// The names the first part of a numbered archive can have, given any of them: "a.zip.1000" follows
    /// "a.zip.001" in one archive and "a.zip.0001" in another.
    static func firstNames(for name: String) -> [String] {
        guard let base = baseName(name) else { return [] }
        return stride(from: (name as NSString).pathExtension.count, through: 3, by: -1).map { base + "." + String(format: "%0*d", $0, 1) }
    }

    /// One part, to be read: a file with something in it, not a link to one somewhere else.
    static func openPart(_ part: URL) throws(EngineError) -> FileHandle {
        let descriptor = Darwin.open(part.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw errno == EMFILE ? EngineError(errno: EMFILE) : EngineError(.missingVolume) }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw EngineError(.missingVolume)
        }
        return input
    }

    /// Whether parts of these sizes, without a gap, are all there are: only the end of an archive is
    /// shorter than the rest. False when that can't be told: one part, or parts of one size. Those made
    /// by count differ by a byte.
    static func hasEveryPart(_ sizes: [Int64]) -> Bool {
        guard let last = sizes.last, let longest = sizes.max() else { return false }
        return longest - last > 1
    }

    /// Whether 7-Zip's complaint can be about an archive that only ends early. It says so for every format
    /// Stow splits, but GZIP and Z can also give a data error then. A checksum that's wrong was reached.
    static func canBeCutOff(_ message: String, name: String) -> Bool {
        let text = message.lowercased(), archive = (baseName(name) ?? name).lowercased()
        if ["unexpected end", "headers error", "cannot find volume", "missing volume", "7-zip couldn’t finish"].contains(where: text.contains) {
            return true
        }
        return text.contains("data error") && [".gz", ".tgz", ".z", ".taz"].contains(where: archive.hasSuffix)
    }

    /// `error` as it is for numbered parts: something 7-Zip can't read may only lack its last part.
    /// `hasEveryPart` is what their sizes say.
    static func recover(_ error: EngineError, name: String, hasEveryPart: Bool = false) -> EngineError {
        guard baseName(name) != nil else { return error }
        // A check that named the damaged files read every part in order: nothing is missing.
        if error.damage != nil { return error }
        if error.failure == .missingVolume { return EngineError(.missingVolume) }
        if hasEveryPart { return error }
        if error.failure == .notAnArchive { return EngineError(.missingVolume) }
        if error.failure == .failed {
            let text = error.message.lowercased()
            // A complete split archive may use an unavailable codec (#316). The generic
            // 7-Zip failure prefix is not evidence that a volume is missing in that case.
            // Nor is the Mac's own error, such as a disk that can't be read (#426).
            if text.contains("unsupported method") || text.contains("errno=") { return error }
            if canBeCutOff(text, name: name) { return EngineError(.missingVolume) }
        }
        return error
    }
}
