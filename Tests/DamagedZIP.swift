import Foundation
import Testing
@testable import Stow

/// The archives in Tests/Fixtures/DamagedZIP (see its README) and the ways ZipRecoveryTests damages them,
/// each with what is left to recover (#453).
nonisolated struct DamagedZIP {
    enum Writer: String, CaseIterable, Sendable {
        case infozip, descriptors = "infozip-descriptors", zip64 = "infozip-zip64", ditto, stream = "python-stream"

        /// Sizes and checksums come after each file, in a data descriptor. The last file's can't be
        /// confirmed without the directory: nothing that must follow it does.
        var writesDescriptors: Bool { self == .descriptors || self == .ditto || self == .stream }
    }

    /// The bytes every archive was made from.
    static let contents: [String: Data] = {
        var state = 453
        let noise = (0 ..< 900).map { _ in
            state = (state * 1_103_515_245 + 12_345) & 0x7FFF_FFFF
            return UInt8(truncatingIfNeeded: state >> 16)
        }
        func text(_ line: String, _ count: Int) -> Data { Data(String(repeating: line, count: count).utf8) }
        return ["Docs/plan.txt": text("Harbour plan line\n", 60), "Docs/raw.bin": Data(noise), "Docs/empty.txt": Data(),
                "Café.txt": text("Unicode name\n", 20), "last.txt": text("The last entry in the archive\n", 50)]
    }()

    let data: Data
    /// Where each entry's own header and data start, in the archive's order.
    private(set) var entries: [(name: String, header: Int, data: Int)] = []
    /// Where the directory's records start.
    private(set) var records: [Int] = []
    /// Where the directory ends: the ZIP64 end record if there is one.
    let directoryEnd: Int
    /// Where the end record starts.
    let end: Int

    var directory: Int { records[0] }

    init(_ writer: Writer) throws {
        let fixtures = try #require(Bundle(for: DamagedZIPLocator.self).url(forResource: "Fixtures", withExtension: nil))
        try self.init(Data(contentsOf: fixtures.appending(path: "DamagedZIP/\(writer.rawValue).zip")))
    }

    /// Finds the records by their signatures: none of the contents these tests use contain one.
    init(_ data: Data) throws {
        self.data = data
        let bytes = [UInt8](data)
        func number(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func all(_ signature: [UInt8]) -> [Int] {
            bytes.indices.dropLast(3).filter { bytes[$0 ..< $0 + 4].elementsEqual([0x50, 0x4B] + signature) }
        }
        end = try #require(all([5, 6]).last)
        directoryEnd = all([6, 6]).first ?? end
        records = all([1, 2])
        for header in all([3, 4]) {
            let name = header + 30 ..< header + 30 + number(header + 26)
            entries.append((String(decoding: bytes[name], as: UTF8.self), header, name.upperBound + number(header + 28)))
        }
        try #require(!records.isEmpty && entries.count == records.count)
    }

    func entry(_ name: String) throws -> (name: String, header: Int, data: Int) {
        try #require(entries.first { $0.name == name })
    }

    /// The archive with the byte at `offset` changed.
    func flipping(_ offset: Int, by mask: UInt8 = 0xFF) -> Data {
        var bytes = [UInt8](data)
        bytes[offset] ^= mask
        return Data(bytes)
    }

    private func zeroing(_ range: Range<Int>) -> Data {
        var bytes = [UInt8](data)
        bytes.replaceSubrange(range, with: repeatElement(0, count: range.count))
        return Data(bytes)
    }

    enum Damage: String, CaseIterable, Sendable {
        case missingEnd, cutEnd, wrongCount, wrongDirectoryOffset
        case missingDirectory, cutDirectory, zeroedDirectory, zeroedDirectoryAndEnd
        case recordSignature, recordNameLength, recordChecksum, recordSize, recordOffset
        case contents, contentsAndMissingDirectory, cutInLastFile, cutInLastHeader
        case header, headerAndMissingDirectory, nameAndMissingDirectory
    }

    enum Outcome: Equatable {
        /// 7-Zip lists it without an error, as Stow always did; reading a damaged file still fails.
        case opens
        /// A failure, asked to recover or not.
        case refused
        /// Recovered without these files; `missing` ones left no trace.
        case recovered(damaged: [String] = [], undecided: [String] = [], missing: Set<String> = [])
    }

    func damaged(_ damage: Damage) throws -> Data {
        switch damage {
        case .missingEnd: return data.prefix(directoryEnd)
        case .cutEnd: return data.prefix(end + 10)
        case .wrongCount: return flipping(end + 10, by: 0x02)
        case .wrongDirectoryOffset: return flipping(end + 16, by: 0x10)
        case .missingDirectory: return data.prefix(directory)
        case .cutDirectory: return data.prefix(directory + (directoryEnd - directory) / 2)
        case .zeroedDirectory: return zeroing(directory ..< directoryEnd)
        case .zeroedDirectoryAndEnd: return zeroing(directory ..< data.count)
        case .recordSignature: return flipping(records[1])
        case .recordNameLength: return flipping(records[1] + 28, by: 0x04)
        case .recordChecksum: return flipping(records[0] + 16)
        case .recordSize: return flipping(records[0] + 20, by: 0x10)
        case .recordOffset: return flipping(records[1] + 42, by: 0x10)
        case .contents: return flipping(try entry("Docs/plan.txt").data + 12)
        case .contentsAndMissingDirectory: return flipping(try entry("Docs/plan.txt").data + 12).prefix(directory)
        case .cutInLastFile: return data.prefix(try entry("last.txt").data + 20)
        case .cutInLastHeader: return data.prefix(try entry("last.txt").header + 20)
        case .header: return flipping(entries[1].header)
        case .headerAndMissingDirectory: return flipping(entries[1].header).prefix(directory)
        case .nameAndMissingDirectory: return flipping(try entry("Docs/raw.bin").header + 30, by: 0x01).prefix(directory)
        }
    }

    static func outcome(of damage: Damage, for writer: Writer) -> Outcome {
        let unconfirmed = writer.writesDescriptors ? ["last.txt"] : []
        switch damage {
        case .missingEnd, .cutEnd, .wrongCount, .cutDirectory, .recordSignature, .recordNameLength:
            return .recovered()
        case .wrongDirectoryOffset:
            // 7-Zip lists every file twice, or finds the directory anyway.
            return writer == .zip64 || writer == .ditto ? .recovered() : .refused
        case .recordChecksum, .recordSize:
            // With descriptors the file's own header has nothing to compare the directory with.
            return writer == .descriptors || writer == .stream ? .opens : .recovered()
        case .recordOffset, .contents, .header:
            return .opens
        case .missingDirectory, .zeroedDirectory, .zeroedDirectoryAndEnd, .nameAndMissingDirectory:
            return .recovered(undecided: unconfirmed)
        case .contentsAndMissingDirectory:
            return .recovered(damaged: ["Docs/plan.txt"], undecided: unconfirmed)
        case .cutInLastFile:
            return .recovered(damaged: ["last.txt"])
        case .cutInLastHeader:
            return .recovered(missing: ["last.txt"])
        case .headerAndMissingDirectory:
            // The scan ends at the second entry. The first is then the last one, or a folder.
            return writer.writesDescriptors ? .refused
                : .recovered(missing: Set(contents.keys).subtracting(["Docs/plan.txt"]))
        }
    }
}

private final class DamagedZIPLocator {}
