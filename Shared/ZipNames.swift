import Foundation

/// Puts the names Stow shows into a ZIP's list of files, so 7-Zip writes them (#38).
///
/// A ZIP without the UTF-8 flag doesn't say how its names are encoded. 7-Zip reads them as UTF-8, and
/// what comes out can be a name macOS refuses or one that clashes with another file's, so renaming
/// after the extraction comes too late. The format has a field for this, Info-ZIP's Unicode Path
/// (0x7075), which 7-Zip prefers over the name itself. Backslashes that stand for folders become "/".
///
/// Only for the engine's own copy of an archive: it changes the file.
nonisolated enum ZipNames {
    struct Name: Codable, Hashable, Sendable {
        /// 7-Zip's reading (`ListedEntry.path`), which is what an extraction is asked for.
        var stored: String
        /// The name's bytes in the archive, without the "/" that ends a folder's.
        var raw: Data
        /// The name to use. A folder's ends in "/".
        var path: String

        /// `path` as 7-Zip lists it.
        var listed: String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
    }

    private static let entryLength = 46, endLength = 22, end64Length = 56, locatorLength = 20
    private static let unicodePath: UInt16 = 0x7075

    /// True when every one of `names` was found and is now in the list. False leaves the file as it
    /// was: it isn't a plain, complete ZIP, or it holds something unexpected.
    static func write(_ names: [Name], toArchiveAt path: String) throws(EngineError) -> Bool {
        do {
            let file = try FileHandle(forUpdating: URL(filePath: path))
            defer { try? file.close() }
            guard let directory = try Directory(of: file),
                  let entries = try file.bytes(directory.size, at: directory.start),
                  let list = renamed(entries, count: directory.count, names) else { return false }
            try file.seek(toOffset: UInt64(directory.start))
            try file.write(contentsOf: list)
            try file.write(contentsOf: directory.ending(forListOf: list.count))
            try file.truncate(atOffset: file.offset())
            return true
        } catch {
            throw EngineError(error)
        }
    }

    /// The list of files with `names` in it; nil if it doesn't read as one, or not all of them are in it.
    private static func renamed(_ list: [UInt8], count: UInt64, _ names: [Name]) -> Data? {
        let paths = Dictionary(names.map { ($0.raw, $0.path) }) { first, _ in first }
        var missing = Set(paths.keys)
        var result = Data()
        result.reserveCapacity(list.count + names.reduce(0) { $0 + $1.path.utf8.count + 9 })
        var index = 0, found: UInt64 = 0
        while index < list.count {
            guard list.count - index >= entryLength, list.number(at: index, 4) == 0x0201_4B50 else { return nil }
            let nameStart = index + entryLength
            let extraStart = nameStart + Int(list.number(at: index + 28, 2))
            let commentStart = extraStart + Int(list.number(at: index + 30, 2))
            let next = commentStart + Int(list.number(at: index + 32, 2))
            guard next <= list.count else { return nil }
            defer { index = next; found += 1 }

            var name = Data(list[nameStart..<extraStart])
            let endsInSlash = name.last == UInt8(ascii: "/")
            let raw = endsInSlash ? name.dropLast() : name
            guard let path = paths[Data(raw)] else {
                result.append(contentsOf: list[index..<next])
                continue
            }
            missing.remove(Data(raw))
            var extra = Data(list[extraStart..<commentStart])
            if list.number(at: index + 8, 2) & 0x0800 != 0 || name.allSatisfy({ $0 < 0x80 }) {
                // The bytes are the name already, and a backslash is always just that.
                name = Data(name.map { $0 == UInt8(ascii: "\\") ? UInt8(ascii: "/") : $0 })
            } else {
                // 7-Zip tells folders by the end of the name itself.
                if !endsInSlash, path.hasSuffix("/"), name.last == UInt8(ascii: "\\") {
                    name[name.count - 1] = UInt8(ascii: "/")
                }
                guard let others = without(unicodePath, extra) else { return nil }
                var field = Data([1]) // the field's version
                field.append(littleEndian: UInt64(crc32(name)), 4)
                field.append(contentsOf: Array(path.utf8))
                extra = Data()
                extra.append(littleEndian: UInt64(unicodePath), 2)
                extra.append(littleEndian: UInt64(field.count), 2)
                extra += field + others
                guard extra.count <= 0xFFFF else { return nil }
            }
            result.append(contentsOf: list[index..<(index + 30)])
            result.append(littleEndian: UInt64(extra.count), 2)
            result.append(contentsOf: list[(index + 32)..<nameStart])
            result += name + extra
            result.append(contentsOf: list[commentStart..<next])
        }
        return found == count && missing.isEmpty ? result : nil
    }

    /// An entry's extra fields without those of one kind; nil when they don't add up.
    private static func without(_ kind: UInt16, _ extra: Data) -> Data? {
        let bytes = Array(extra)
        var kept = Data(), index = 0
        while index < bytes.count {
            guard bytes.count - index >= 4 else { return nil }
            let next = index + 4 + Int(bytes.number(at: index + 2, 2))
            guard next <= bytes.count else { return nil }
            if bytes.number(at: index, 2) != UInt64(kind) { kept.append(contentsOf: bytes[index..<next]) }
            index = next
        }
        return kept
    }

    /// Where the list of files is, and the records behind it that say so.
    private struct Directory {
        var start: Int64
        var size: Int64
        var count: UInt64
        /// The ZIP64 record and its locator, for archives that have them; then the classic record.
        private var record64: [UInt8]?
        private var end: [UInt8]

        /// Nil unless the ZIP is in one piece, ends with the file and has nothing between its parts.
        init?(of file: FileHandle) throws {
            let length = Int64(try file.seekToEnd())
            let tail = min(length, Int64(endLength + 0xFFFF))
            guard tail >= endLength, let window = try file.bytes(tail, at: length - tail),
                  let index = (0...(window.count - endLength)).last(where: {
                      window.number(at: $0, 4) == 0x0605_4B50 && $0 + endLength + Int(window.number(at: $0 + 20, 2)) == window.count
                  }) else { return nil }
            end = Array(window[index...])
            var stop = length - tail + Int64(index)
            count = end.number(at: 10, 2)
            var size = end.number(at: 12, 4), offset = end.number(at: 16, 4)
            guard [0, 0xFFFF].contains(end.number(at: 4, 2)), [0, 0xFFFF].contains(end.number(at: 6, 2)) else { return nil }
            let recordLength = Int64(end64Length + locatorLength)
            if stop >= recordLength, let record = try file.bytes(recordLength, at: stop - recordLength),
               record.number(at: end64Length, 4) == 0x0706_4B50 {
                guard record.number(at: 0, 4) == 0x0606_4B50, record.number(at: 4, 8) == UInt64(end64Length - 12),
                      record.number(at: 16, 8) == 0, record.number(at: 24, 8) == record.number(at: 32, 8) else { return nil }
                count = record.number(at: 32, 8)
                size = record.number(at: 40, 8)
                offset = record.number(at: 48, 8)
                record64 = record
                stop -= recordLength
            }
            // The list is read whole. 256 MB is some two million files.
            guard size <= 256 << 20, Int64(size) <= stop, offset <= UInt64(stop) - size else { return nil }
            self.size = Int64(size)
            start = stop - self.size
        }

        /// The records again, for a list that is now `size` bytes long.
        func ending(forListOf size: Int) -> Data {
            var end = end, result = Data()
            let grown = UInt64(size) &- UInt64(self.size)
            if var record64 {
                record64.set(UInt64(size), at: 40, 8)
                record64.set(record64.number(at: end64Length + 8, 8) &+ grown, at: end64Length + 8, 8)
                result.append(contentsOf: record64)
            }
            if end.number(at: 12, 4) != 0xFFFF_FFFF { end.set(UInt64(size), at: 12, 4) }
            result.append(contentsOf: end)
            return result
        }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { crc, _ in crc >> 1 ^ (crc & 1 == 0 ? 0 : 0xEDB8_8320) }
        }
    }
}

nonisolated private extension FileHandle {
    func bytes(_ count: Int64, at offset: Int64) throws -> [UInt8]? {
        try seek(toOffset: UInt64(offset))
        guard count > 0 else { return [] }
        guard let data = try read(upToCount: Int(count)), data.count == Int(count) else { return nil }
        return Array(data)
    }
}

nonisolated private extension [UInt8] {
    func number(at index: Int, _ length: Int) -> UInt64 {
        (0..<length).reduce(0) { $0 | UInt64(self[index + $1]) << (8 * UInt64($1)) }
    }

    mutating func set(_ value: UInt64, at index: Int, _ length: Int) {
        for offset in 0..<length { self[index + offset] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(offset))) }
    }
}

nonisolated private extension Data {
    mutating func append(littleEndian value: UInt64, _ length: Int) {
        for offset in 0..<length { append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(offset)))) }
    }
}
