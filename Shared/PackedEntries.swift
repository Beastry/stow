import Foundation

/// A listing's entries, as they cross between the engine and Stow. As JSON, the entries of an archive
/// with 100,000 files took each side about as long as 7-Zip takes to list it, so they travel as plain
/// bytes: for each entry a word that says what it has, then the values in the order of `Mark`.
///
/// Both sides come from the same build (`EngineContract.version`), so the format has no version of its
/// own. The engine reads hostile archives, so reading its data checks every length first.
nonisolated struct PackedEntries: Codable, Sendable {
    var entries: [ListedEntry]

    init(entries: [ListedEntry]) { self.entries = entries }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let entries = Self.entries(in: try container.decode(Data.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "The entries are cut off or malformed.")
        }
        self.entries = entries
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Self.data(for: entries))
    }

    private struct Mark: OptionSet {
        let rawValue: UInt16
        static let folder = Mark(rawValue: 1 << 0)
        static let symlink = Mark(rawValue: 1 << 1)
        static let encrypted = Mark(rawValue: 1 << 2)
        static let linkTarget = Mark(rawValue: 1 << 3)
        static let packedSize = Mark(rawValue: 1 << 4)
        static let modified = Mark(rawValue: 1 << 5)
        static let rawPath = Mark(rawValue: 1 << 6)
        // Not said, false and true are three different things for these two.
        static let saysBackslashes = Mark(rawValue: 1 << 7)
        static let backslashes = Mark(rawValue: 1 << 8)
        static let saysSizeUnknown = Mark(rawValue: 1 << 9)
        static let sizeUnknown = Mark(rawValue: 1 << 10)
        static let all = Mark(rawValue: (1 << 11) - 1)
    }

    static func data(for entries: some Collection<ListedEntry>) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(entries.count * 96)
        func add(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        func add(_ text: String) {
            var text = text
            text.withUTF8 {
                add(UInt32($0.count))
                bytes.append(contentsOf: $0)
            }
        }
        for entry in entries {
            var mark: Mark = []
            if entry.isFolder { mark.insert(.folder) }
            if entry.isSymlink { mark.insert(.symlink) }
            if entry.isEncrypted { mark.insert(.encrypted) }
            if entry.linkTarget != nil { mark.insert(.linkTarget) }
            if entry.packedSize != nil { mark.insert(.packedSize) }
            if entry.modified != nil { mark.insert(.modified) }
            if entry.rawPath != nil { mark.insert(.rawPath) }
            if let value = entry.hasBackslashes { mark.formUnion(value ? [.saysBackslashes, .backslashes] : .saysBackslashes) }
            if let value = entry.isSizeUnknown { mark.formUnion(value ? [.saysSizeUnknown, .sizeUnknown] : .saysSizeUnknown) }
            add(mark.rawValue)
            add(entry.path)
            add(entry.size)
            if let target = entry.linkTarget { add(target) }
            if let size = entry.packedSize { add(size) }
            if let date = entry.modified { add(date.timeIntervalSinceReferenceDate.bitPattern) }
            if let name = entry.rawPath {
                add(UInt32(name.count))
                bytes.append(contentsOf: name)
            }
        }
        return Data(bytes)
    }

    /// Nil for anything `data(for:)` didn't write.
    static func entries(in data: Data) -> [ListedEntry]? {
        data.withUnsafeBytes { bytes in
            var place = 0
            func next<Value: FixedWidthInteger>(_ type: Value.Type) -> Value? {
                guard bytes.count - place >= MemoryLayout<Value>.size else { return nil }
                defer { place += MemoryLayout<Value>.size }
                return Value(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: type))
            }
            func nextBytes() -> UnsafeRawBufferPointer? {
                guard let count = next(UInt32.self), bytes.count - place >= Int(count) else { return nil }
                defer { place += Int(count) }
                return UnsafeRawBufferPointer(rebasing: bytes[place ..< place + Int(count)])
            }
            var entries: [ListedEntry] = []
            entries.reserveCapacity(bytes.count / 96)
            while place < bytes.count {
                guard let mark = next(UInt16.self).map(Mark.init), Mark.all.isSuperset(of: mark),
                      let path = nextBytes(), let size = next(Int64.self) else { return nil }
                var entry = ListedEntry(path: String(decoding: path, as: UTF8.self), isFolder: mark.contains(.folder),
                                        isSymlink: mark.contains(.symlink), size: size, isEncrypted: mark.contains(.encrypted))
                if mark.contains(.linkTarget) {
                    guard let target = nextBytes() else { return nil }
                    entry.linkTarget = String(decoding: target, as: UTF8.self)
                }
                if mark.contains(.packedSize) {
                    guard let size = next(Int64.self) else { return nil }
                    entry.packedSize = size
                }
                if mark.contains(.modified) {
                    guard let pattern = next(UInt64.self) else { return nil }
                    entry.modified = Date(timeIntervalSinceReferenceDate: Double(bitPattern: pattern))
                }
                if mark.contains(.rawPath) {
                    guard let name = nextBytes() else { return nil }
                    entry.rawPath = Data(name)
                }
                if mark.contains(.saysBackslashes) { entry.hasBackslashes = mark.contains(.backslashes) }
                if mark.contains(.saysSizeUnknown) { entry.isSizeUnknown = mark.contains(.sizeUnknown) }
                entries.append(entry)
            }
            return entries
        }
    }
}

/// Tells whether two runs of entries are the same, in the same order, without keeping either.
nonisolated struct EntryTally: Equatable, Sendable {
    private var count = 0
    private var hasher = Hasher()

    init(_ entries: [ListedEntry] = []) { add(entries) }

    mutating func add(_ entries: [ListedEntry]) {
        count += entries.count
        for entry in entries { hasher.combine(entry) }
    }

    static func == (one: EntryTally, other: EntryTally) -> Bool {
        one.count == other.count && one.hasher.finalize() == other.hasher.finalize()
    }
}

nonisolated extension [[ListedEntry]] {
    /// One array, just as long as it has to be. One that grows with each chunk ends up to twice as long, and
    /// malloc holds on to every size it had on the way: hundreds of MB for 500,000 entries.
    @concurrent
    func joinedOnce() async -> [ListedEntry] {
        var all: [ListedEntry] = []
        all.reserveCapacity(reduce(0) { $0 + $1.count })
        for chunk in self { all += chunk }
        return all
    }
}
