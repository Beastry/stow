import Darwin
import Foundation

/// The files of a RAR or ZIP set whose parts can't be joined end to end (#502). Names say where to
/// look; the files say whether they belong together. Archives that merely look like parts, such as
/// a complete "Course.part1.rar" beside a complete "Course.part2.rar", are left alone.
nonisolated struct LinkedSet: Sendable {
    struct Member: Sendable, Equatable {
        let url: URL
        /// What 7-Zip looks for, whichever way the file on disk writes it.
        let name: String
    }

    /// The file 7-Zip is given.
    let main: Member
    /// The rest, in order.
    let others: [Member]

    /// Every part, in the order the data has.
    var urls: [URL] {
        LinkedPart(main.name)?.kind == .zip ? others.map(\.url) + [main.url] : [main.url] + others.map(\.url)
    }

    enum Problem: Error {
        /// macOS doesn't let Stow read a part, or even see whether there is one.
        case noAccess
    }

    /// The set `archive` is one part of, or nil when it's an archive of its own. Throws `Problem`,
    /// or `.missingVolume` with the names of the parts that aren't there.
    static func containing(_ archive: URL) throws -> LinkedSet? {
        guard let part = LinkedPart(archive.lastPathComponent) else { return nil }
        let folder = archive.deletingLastPathComponent()
        var volume = Volume(archive, as: part)
        if volume == .whole { return nil }

        func find(_ names: [String]) throws -> URL? {
            for name in names {
                let url = folder.appending(path: name)
                switch Reach(url) {
                case .readable: return url
                case .denied: throw Problem.noAccess
                case .missing: continue
                }
            }
            return nil
        }
        if volume == .unknown {
            // Nothing in this file says it's a part. Without another one beside it, it isn't.
            let near = part.isMain ? [part.name(part.mainNumber + 1)] : part.mainNames + [part.number - 1, part.number + 1].filter { $0 > 0 }.map(part.name)
            guard near.contains(where: { Reach(folder.appending(path: $0)) != .missing }) else { return nil }
        }

        var main = archive
        if !part.isMain {
            guard let found = try find(part.mainNames) else { throw EngineError.missingParts([part.name(part.mainNumber)]) }
            main = found
            volume = LinkedPart(main.lastPathComponent).map { Volume(main, as: $0) } ?? .unknown
            // "name.z01" from somewhere else, beside a whole "name.zip".
            if part.kind == .zip, volume == .whole { return nil }
        }
        guard let first = LinkedPart(main.lastPathComponent) else { return nil }
        var others: [Member] = []
        if part.kind == .zip, case .part(let count?) = volume {
            // The last part of a ZIP says how many there are.
            var missing: [String] = []
            for number in 1..<max(count, 1) {
                if let url = try find([first.name(number)]) { others.append(Member(url: url, name: first.name(number))) }
                else { missing.append(first.name(number)) }
            }
            guard missing.isEmpty else { throw EngineError.missingParts(missing) }
        } else {
            // A RAR's last part says it's the last. 7-Zip names the next one when there should be more.
            var number = first.mainNumber + 1
            while let url = try find([first.name(number)]) {
                others.append(Member(url: url, name: first.name(number)))
                number += 1
            }
        }
        return LinkedSet(main: Member(url: main, name: first.name(first.mainNumber)), others: others)
    }

    /// `containing`, away from the main actor.
    @concurrent
    static func find(_ archive: URL) async throws -> LinkedSet? { try containing(archive) }

    /// The file to open for a set, given any part: `Name.zip` for `Name.z02`, `Name.zip.001` for
    /// `Name.zip.002`. The part itself when that file isn't there, so opening it can say so.
    static func main(of url: URL) -> URL {
        var names = SplitArchive.firstNames(for: url.lastPathComponent)
        if names.isEmpty {
            guard let part = LinkedPart(url.lastPathComponent), !part.isMain, !isWhole(url) else { return url }
            names = part.mainNames
        } else if Int(url.pathExtension) == 1 { return url }
        let folder = url.deletingLastPathComponent()
        return names.map { folder.appending(path: $0) }.first { Reach($0) != .missing } ?? url
    }

    /// A RAR named like a part that says it's complete. False when it can't be read, or only by
    /// waiting for a download.
    static func isWhole(_ url: URL) -> Bool {
        guard let part = LinkedPart(url.lastPathComponent), part.kind == .numberedRAR else { return false }
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        return Volume(url, as: part) == .whole
    }

    /// Whether a file is there, and whether Stow may read it.
    private enum Reach {
        case readable, denied, missing

        init(_ url: URL) {
            if access(url.path, R_OK) == 0 { self = .readable } else { self = errno == ENOENT || errno == ENOTDIR ? .missing : .denied }
        }
    }

    /// What a file says about being one part of several.
    enum Volume: Equatable {
        case whole
        /// `count` is every part of the set, where the format says.
        case part(count: Int?)
        case unknown

        init(_ url: URL, as part: LinkedPart) {
            guard let file = try? FileHandle(forReadingFrom: url) else { self = .unknown; return }
            defer { try? file.close() }
            switch part.kind {
            case .zip where part.number == 0: self = Self.zipEnd(file)
            case .zip: self = Self.start(file, 4) == Data("PK\u{7}\u{8}".utf8) ? .part(count: nil) : .unknown
            case .rar, .numberedRAR: self = Self.rar(Self.start(file, 64))
            }
        }

        private static func start(_ file: FileHandle, _ count: Int) -> Data {
            (try? file.read(upToCount: count)) ?? Data()
        }

        /// The record that ends a ZIP numbers the part it's in, from 0.
        private static func zipEnd(_ file: FileHandle) -> Volume {
            guard let length = try? file.seekToEnd(), length >= 22 else { return .unknown }
            let tail = min(length, 22 + 0xFFFF)
            guard (try? file.seek(toOffset: length - tail)) != nil,
                  let bytes = (try? file.read(upToCount: Int(tail))).map(Array.init), bytes.count == Int(tail),
                  let end = (0...(bytes.count - 22)).last(where: { bytes.little($0, 4) == 0x0605_4B50 }) else { return .unknown }
            var disks = bytes.little(end + 4, 2) + 1
            // ZIP64 keeps the number of parts in the locator before that record.
            if disks == 0x1_0000, end >= 20, bytes.little(end - 20, 4) == 0x0706_4B50 { disks = bytes.little(end - 4, 4) }
            return disks <= 1 ? .whole : disks < 0xFFFF ? .part(count: disks) : .unknown
        }

        /// The archive header that opens every RAR says whether it's a volume. RAR5 can encrypt that
        /// header; then nothing here does.
        private static func rar(_ data: Data) -> Volume {
            let bytes = Array(data)
            if bytes.starts(with: Array("Rar!\u{1A}\u{7}\u{0}".utf8)) {
                guard bytes.count >= 12, bytes[9] == 0x73 else { return .unknown }
                return bytes.little(10, 2) & 1 == 1 ? .part(count: nil) : .whole
            }
            guard bytes.starts(with: Array("Rar!\u{1A}\u{7}\u{1}\u{0}".utf8)) else { return .unknown }
            var index = 12 // the signature, then the header's checksum
            func next() -> Int? {
                var value = 0, shift = 0
                while index < bytes.count, shift < 56 {
                    let byte = Int(bytes[index])
                    index += 1
                    value |= (byte & 0x7F) << shift
                    if byte & 0x80 == 0 { return value }
                    shift += 7
                }
                return nil
            }
            guard next() != nil, next() == 1, let flags = next() else { return .unknown }
            if flags & 1 != 0, next() == nil { return .unknown }
            if flags & 2 != 0, next() == nil { return .unknown }
            guard let archive = next() else { return .unknown }
            return archive & 1 == 1 ? .part(count: nil) : .whole
        }
    }
}

nonisolated extension SplitArchive {
    /// The archives to open for files chosen together: `onePerArchive`, with a look at the files.
    /// An archive in parts is opened through its main file even when only another part was chosen.
    static func archives(from urls: [URL]) -> [URL] {
        onePerArchive(urls, isWhole: LinkedSet.isWhole).map(LinkedSet.main(of:))
    }
}

nonisolated extension EngineError {
    /// Which parts of a set aren't there.
    static func missingParts(_ names: [String]) -> EngineError {
        let shown = names.prefix(4).joined(separator: ", ") + (names.count > 4 ? ", …" : "")
        return EngineError(.missingVolume, names.count == 1
            ? String(localized: "“\(shown)” is missing. Put all the archive’s parts in one folder, then open it again.")
            : String(localized: "These parts are missing: \(shown). Put all the archive’s parts in one folder, then open it again."))
    }
}

private nonisolated extension [UInt8] {
    func little(_ index: Int, _ count: Int) -> Int {
        (0..<count).reduce(0) { $0 | Int(self[index + $1]) << (8 * $1) }
    }
}
