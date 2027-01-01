import Foundation
import Testing
import zlib
@testable import Stow

/// Opening a RAR that was cut off, as by a download that stopped, or that has a damaged header. Stow refused it, though
/// every file up to there was whole. What a damaged ZIP needs besides is in `ZipRecoveryTests`.
@Suite(.serialized) struct DamagedRARTests {
    /// Stored files, from the published format. No RAR tool made them.
    enum Version: String, CaseIterable {
        case rar4, rar5

        enum Link: Int { case hard = 4, copy = 5 }

        /// What comes before the first file, each file's header and contents, and the end.
        func parts(_ files: [(name: String, data: Data?)], links: [String: (Link, to: String)] = [:], isVolume: Bool = false,
                   isLocked: Bool = false, isSolid: Bool = false) -> (start: Data, files: [(header: Data, data: Data)], end: Data) {
            switch self {
            case .rar4:
                func block(_ kind: Int, _ flags: Int, _ fields: Data = Data()) -> Data {
                    let body = bytes(kind, 1) + bytes(flags, 2) + bytes(7 + fields.count, 2) + fields
                    return bytes(checksum(body) & 0xFFFF, 2) + body
                }
                return (Data("Rar!\u{1A}\u{7}\0".utf8) + block(0x73, (isVolume ? 0x101 : 0) | (isSolid ? 8 : 0), Data(count: 6)), files.enumerated().map { index, file in
                    let (name, data) = file
                    let size = bytes(data?.count ?? 0, 4), fields = size + size + Data([3]) + bytes(checksum(data ?? Data()), 4) + bytes(0x5B65_0DC0, 4)
                    return (block(0x74, 0x8000 | (data == nil ? 0xE0 : 0) | (isLocked ? 4 : 0) | (isSolid && index > 0 ? 0x10 : 0), fields + Data([20, 0x30]) + bytes(name.utf8.count, 2)
                        + bytes(data == nil ? 0o40755 : 0o100644, 4) + Data(name.utf8)), data ?? Data())
                }, block(0x7B, 0x4000))
            case .rar5:
                func number(_ value: Int) -> Data { value < 0x80 ? Data([UInt8(value)]) : Data([UInt8(value & 0x7F | 0x80)]) + number(value >> 7) }
                func block(_ kind: Int, _ fields: Data, extra: Data = Data(), size: Int? = nil) -> Data {
                    var body = number(kind) + number((extra.isEmpty ? 0 : 1) | (size == nil ? 0 : 2))
                    if !extra.isEmpty { body += number(extra.count) }
                    if let size { body += number(size) }
                    body = number(body.count + fields.count + extra.count) + body + fields + extra
                    return bytes(checksum(body), 4) + body
                }
                func record(_ content: Data) -> Data { number(content.count) + content }
                return (Data("Rar!\u{1A}\u{7}\u{1}\0".utf8) + block(1, number((isVolume ? 1 : 0) | (isSolid ? 4 : 0))), files.enumerated().map { index, file in
                    let (name, data) = file, link = links[name], content = link == nil ? data ?? Data() : Data()
                    var extra = Data()
                    if let link { extra += record(number(5) + number(link.0.rawValue) + number(0) + record(Data(link.to.utf8))) }
                    if isLocked { extra += record(number(1) + number(0) + number(0) + Data([15]) + Data(count: 32)) }
                    let fields = number(data == nil ? 1 : 6) + number(data?.count ?? 0) + number(data == nil ? 0o40755 : 0o100644)
                        + (data.map { bytes(0x6770_0000, 4) + bytes(checksum($0), 4) } ?? Data()) + number(isSolid && index > 0 ? 0x40 : 0) + number(1) + record(Data(name.utf8))
                    return (block(2, fields, extra: extra, size: content.count), content)
                }, block(5, number(0)))
            }
        }

        private func bytes(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        private func checksum(_ data: Data) -> Int { Int(data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)) }) }
    }

    enum Damage: String, CaseIterable {
        /// `senselessHeader`: also one whose checksum 7-Zip never got to, and took for the end of a RAR4 (`rar-damaged-header.patch`).
        case cutInFile, cutInHeader, cutBetweenFiles, withoutEnd, header, senselessHeader, headerAndFile, cutInFileAndFile

        /// The names that are left out, or nil if the archive opens as if nothing were wrong.
        func leftOut(_ version: Version) -> [String]? {
            switch self {
            case .cutInFile: ["c.txt"]
            case .cutInHeader, .header, .senselessHeader: []
            // A RAR4 may end like that.
            case .cutBetweenFiles, .withoutEnd: version == .rar4 ? nil : []
            case .headerAndFile: ["Docs/a.txt"]
            case .cutInFileAndFile: ["Docs/a.txt", "c.txt"]
            }
        }

        /// The last file whose header can be read.
        var last: String { self == .withoutEnd ? "d.txt" : self == .cutInFile || self == .cutInFileAndFile ? "c.txt" : "b.txt" }

        func data(_ version: Version) -> Data {
            var (start, files, end) = version.parts(DamagedRARTests.files)
            func upTo(_ count: Int) -> Data { files[..<count].reduce(start) { $0 + $1.header + $1.data } }
            if self == .headerAndFile || self == .cutInFileAndFile { files[1].data[10] ^= 0xFF }
            switch self {
            case .cutInFile, .cutInFileAndFile: return upTo(3) + files[3].header + files[3].data.prefix(300)
            case .cutInHeader: return upTo(3) + files[3].header.prefix(9)
            case .cutBetweenFiles: return upTo(3)
            case .withoutEnd: return upTo(5)
            case .senselessHeader:
                // The name is longer than the header.
                let length = version == .rar4 ? 26 : files[3].header.count - 6
                files[3].header[length] = 0x7F
                return upTo(5) + end
            case .header, .headerAndFile:
                files[3].header[files[3].header.count - 2] ^= 0xFF
                return upTo(5) + end
            }
        }
    }

    static let files: [(name: String, data: Data?)] = [("Docs", nil)]
        + ["Docs/a.txt", "b.txt", "c.txt", "d.txt"].map { ($0, Data(String(repeating: "\($0) line\n", count: 60).utf8)) }

    @Test(arguments: Version.allCases, Damage.allCases)
    func whatIsWholeOpens(version: Version, damage: Damage) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.rar"), bytes = damage.data(version)
        try bytes.write(to: url)
        let listing = try await ArchiveEngine.shared.list(url, recovering: true)
        let all = Self.files.compactMap { file in file.data.map { (file.name, $0) } }
        let found = all[...(try #require(all.firstIndex { $0.0 == damage.last }))]
        guard let leftOut = damage.leftOut(version) else {
            #expect(listing.recovery == nil && listing.entries.filter { !$0.isFolder }.map(\.path) == found.map(\.0))
            return
        }
        // Only opening it to look inside does this.
        await expectEngineFailure(.failed) { try await ArchiveEngine.shared.list(url) }
        await expectEngineFailure(.failed) { try await ArchiveCheck.run(url) }

        let whole = Dictionary(uniqueKeysWithValues: found.filter { !leftOut.contains($0.0) })
        let recovery = try #require(listing.recovery)
        #expect(recovery.damaged == leftOut && recovery.undecided.isEmpty && recovery.verified == whole.count && !recovery.lostAttributes)
        #expect(Set(listing.entries.filter { !$0.isFolder }.map(\.path)) == Set(whole.keys))
        #expect(listing.tailSize == nil && listing.end == nil)

        let archive = Archive(listing: listing, url: url)
        let titles = archive.checkup.filter { $0.severity == .caution }.map(\.title)
        #expect(titles.first == String(localized: "Damaged RAR: files may be missing") && titles.count == (leftOut.isEmpty ? 1 : 2))
        #expect(!archive.checkup.contains { $0.severity == .fine })
        let session = EditSession(base: listing, url: url)
        #expect(session.format == nil && session.readOnlyReason == String(localized: "“\("a.rar")” is a RAR archive, which Stow can open but not change."))

        #expect(try await extract(archive, nil, in: folder) == whole)
        #expect(try await extract(archive, ["b.txt"], in: folder) == ["b.txt": whole["b.txt"]!])
        #expect(try Data(contentsOf: url) == bytes)
    }

    /// Nothing says that it's the archive that is at fault, or nothing in it can be proven.
    @Test(arguments: Version.allCases) func everythingElseFailsAsBefore(version: Version) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        func cut(_ parts: (start: Data, files: [(header: Data, data: Data)], end: Data), inFile index: Int) -> Data {
            parts.files[..<index].reduce(parts.start) { $0 + $1.header + $1.data } + parts.files[index].header + parts.files[index].data.prefix(100)
        }
        let plain = version.parts(Self.files)
        let whole = plain.files.reduce(plain.start) { $0 + $1.header + $1.data } + plain.end
        let cases: [(name: String, data: Data, failure: EngineFailure)] = [
            ("first-file.rar", cut(plain, inFile: 1), .failed),
            ("only-a-start.rar", plain.start + plain.files[0].header + plain.files[1].header.prefix(9), .failed),
            ("volume.rar", cut(version.parts(Self.files, isVolume: true), inFile: 3), .failed),
            ("locked.rar", cut(version.parts(Self.files, isLocked: true), inFile: 3), .failed),
            // Unlike a ZIP's, 7-Zip doesn't look for the start of a RAR 4 or 5 further in a file that isn't a program.
            ("prefix.rar", Data("#!/bin/sh\n".utf8) + cut(plain, inFile: 3), .notAnArchive),
            // One part of two. Stow makes no such parts, but others do.
            ("numbered.rar.001", whole.prefix(whole.count * 3 / 4), .failed),
        ]
        for (name, data, failure) in cases {
            let url = folder.url.appending(path: name)
            try data.write(to: url)
            let strict = await error { try await ArchiveEngine.shared.list(url) }
            #expect(await error { try await ArchiveEngine.shared.list(url, recovering: true) } == strict, "\(name)")
            #expect(strict?.failure == failure, "\(name): \(String(describing: strict))")
        }
    }

    /// A RAR5 can hold a file once and name it twice. The second name is worth nothing without the file.
    @Test func linksToADamagedFileAreLeftOutWithIt() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.rar")
        let text = { (name: String) in Data(String(repeating: "\(name) line\n", count: 60).utf8) }
        let parts = Version.rar5.parts([("a.txt", text("a")), ("a2.txt", text("a")), ("b.txt", text("b")), ("b2.txt", text("b")), ("b3.txt", text("b"))],
                                       links: ["a2.txt": (.hard, "a.txt"), "b2.txt": (.hard, "b.txt"), "b3.txt": (.copy, "b.txt")])
        var files = parts.files
        files[0].data[10] ^= 0xFF
        try files.reduce(parts.start) { $0 + $1.header + $1.data }.write(to: url)
        let listing = try await ArchiveEngine.shared.list(url, recovering: true)
        #expect(listing.entries.map(\.path) == ["b.txt", "b2.txt", "b3.txt"])
        #expect(Set(listing.recovery?.leftOut ?? []) == ["a.txt", "a2.txt"])
        #expect(try await extract(Archive(listing: listing, url: url), nil, in: folder) == ["b.txt": text("b"), "b2.txt": text("b"), "b3.txt": text("b")])
    }

    /// To get at a file in a solid RAR, 7-Zip reads those before it, and says what's wrong with them too.
    @Test(arguments: Version.allCases) func whatIsWholeComesOutOfASolidOne(version: Version) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "a.rar"), parts = version.parts(Array(Self.files.dropFirst()), isSolid: true)
        var files = parts.files
        files[0].data[10] ^= 0xFF
        try (files.dropLast().reduce(parts.start) { $0 + $1.header + $1.data } + files[3].header.prefix(9)).write(to: url)
        let output = try await SevenZip.bundled()!.run(["x", "-so", url.path, "b.txt"], password: nil).errors
        #expect(output.contains("Docs/a.txt"), "Then this test tests nothing: \(output)")
        let listing = try await ArchiveEngine.shared.list(url, recovering: true), archive = Archive(listing: listing, url: url)
        #expect(listing.recovery?.damaged == ["Docs/a.txt"])
        #expect(Set(try await extract(archive, nil, in: folder).keys) == ["b.txt", "c.txt"])
        #expect(Set(try await extract(archive, ["c.txt"], in: folder).keys) == ["c.txt"])
    }

    private func error(_ body: () async throws -> ArchiveListing) async -> EngineError? {
        do { _ = try await body() } catch { return error as? EngineError }
        return nil
    }

    /// The files an extraction made, by path. It never counts as complete.
    private func extract(_ archive: Archive, _ paths: [String]?, in folder: TemporaryFolder) async throws -> [String: Data] {
        let out = folder.url.appending(path: "Out-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        var options = Extraction.Options()
        options.allFolder = .always
        let selection = try paths?.map { try #require(archive.entry(at: $0)) }
        let result = try await Extraction.run(archive, selection: selection, to: out, options: options) { _ in }
        #expect(!result.isComplete && result.report.isRecovered == true)
        #expect(result.shortfall?.brief == String(localized: "Extracted, but files may be missing"))
        let root = selection == nil ? try #require(result.placed.first) : out
        var files: [String: Data] = [:]
        for path in TemporaryFolder.contents(of: root) {
            files[path] = try? Data(contentsOf: root.appending(path: path))
        }
        return files
    }
}
