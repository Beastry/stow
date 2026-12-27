import CryptoKit
import Foundation
import Synchronization
import Testing
import zlib
@testable import Stow

/// The same work many times over, and work that is unusually large (#38). Deterministic: a seed always
/// gives the same files, passwords, edits and moments to cancel. CI runs a few rounds; for more,
/// set `STOW_STRESS_ROUNDS` and `STOW_STRESS_SEED`; for larger files, `STOW_STRESS_BYTES` (all passed
/// as `TEST_RUNNER_…`).
@Suite("Archive stress", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
struct ArchiveStressTests {
    private static func rounds(_ usual: Int) -> Int {
        ProcessInfo.processInfo.environment["STOW_STRESS_ROUNDS"].flatMap(Int.init).map { max(1, $0) } ?? usual
    }
    private static var seed: UInt64 { ProcessInfo.processInfo.environment["STOW_STRESS_SEED"].flatMap(UInt64.init) ?? 38 }

    private struct Noise: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (state ^ (state >> 29)) &* 0xBF58_476D_1CE4_E5B9 >> 8
        }
    }

    private func folder(_ url: URL) throws -> URL {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func items(in root: URL) -> [TreeStream.Item] {
        TemporaryFolder.contents(of: root).map { .init(source: root.appending(path: $0), path: $0) }
    }

    /// Path → SHA-256 of each file.
    private func hashes(in root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in TemporaryFolder.contents(of: root) {
            let url = root.appending(path: path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            result[path] = SHA256.hash(data: try Data(contentsOf: url, options: .alwaysMapped)).map { String(format: "%02x", $0) }.joined()
        }
        return result
    }

    private func pack(_ tree: URL, _ request: CreateRequest, into folder: URL) async throws -> [URL] {
        try await ArchiveCreation.run(items(in: tree), totalBytes: 1, attributes: false, request: request, named: request.archiveName, in: folder) { _ in }.placed
    }

    private func extract(_ archive: URL, password: String?, selecting path: String? = nil, into folder: URL) async throws -> URL {
        var opened = Archive(listing: try await ArchiveEngine.shared.list(archive, password: password), url: archive)
        opened.source?.password = password
        var options = Extraction.Options()
        options.allFolder = .always
        options.skipSystemFiles = false
        let selection = try path.map { [try #require(opened.entry(at: $0))] }
        let result = try await Extraction.run(opened, selection: selection, to: folder, options: options) { _ in }
        #expect(result.isComplete)
        return try #require(result.placed.first)
    }

    // MARK: - Many times

    /// Locked, split archives, made, checked and extracted over and over. Every third time one of the
    /// steps is first cancelled partway: it must say so, leave nothing, and not disturb the next.
    @Test(.timeLimit(.minutes(30)))
    func lockedSplitArchivesSurviveRepetitionAndCancelling() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        var noise = Noise(state: Self.seed)

        func cancelling(_ most: UInt64, leaving folder: URL?, _ work: @escaping @MainActor () async throws -> Void) async throws {
            let task = Task { try await work() }
            try await Task.sleep(for: .microseconds(Int(noise.next() % most)))
            task.cancel()
            if case .failure(let error) = await task.result {
                #expect(EngineError(error).failure == .cancelled)
                if let folder { #expect(TemporaryFolder.contents(of: folder) == []) }
            }
            if let folder { _ = try self.folder(folder) }
        }

        for round in 0..<Self.rounds(6) {
            let tree = try folder(temporary.url.appending(path: "tree"))
            for name in ["说明 \(round).txt", "sub/日本語/メモ.md", "👩‍👩‍👧 family.bin", "-dash", "a/b/empty"] {
                let file = tree.appending(path: name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let count = name.hasSuffix("empty") ? 0 : 20_000 + Int(noise.next() % 60_000)
                try Data((0..<count).map { _ in UInt8(truncatingIfNeeded: noise.next()) }).write(to: file)
            }
            let expected = try hashes(in: tree)
            let isZIP = round % 2 == 0
            let password = isZIP ? "a b\"c'$x \(round)" : "密码 🔑 \(round)"
            func request() -> CreateRequest {
                var request = CreateRequest(operationID: UUID().uuidString, archiveName: "归档 \(round)", format: isZIP ? .zip : .sevenZip,
                                            level: .fastest, password: password, verify: true, threads: 2)
                request.encryptFilenames = round % 4 == 1
                if round % 3 == 2 { request.partCount = 5 } else { request.volumeSize = 30_000 }
                return request
            }
            let packed = try folder(temporary.url.appending(path: "packed")), out = try folder(temporary.url.appending(path: "out"))
            if round % 3 == 0 { try await cancelling(150_000, leaving: packed) { _ = try await pack(tree, request(), into: packed) } }
            let parts = try await pack(tree, request(), into: packed)
            #expect(parts.count > 1)
            if round % 3 == 1 { try await cancelling(50_000, leaving: nil) { try await ArchiveEngine.shared.verify(parts[0], password: password) } }
            try await ArchiveEngine.shared.verify(parts[0], password: password)
            if round % 3 == 2 { try await cancelling(80_000, leaving: out) { _ = try await extract(parts[0], password: password, into: out) } }
            let back = try await extract(parts[0], password: password, into: out)
            try #require(try hashes(in: back) == expected, "round \(round)")
        }
    }

    /// Whatever people do in one sitting, saving gives the files a plain model of it gives. Archives
    /// with and without entries for their folders; names 7-Zip would take for something else.
    @Test(.timeLimit(.minutes(30)))
    func savedEditsMatchAPlainModel() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        var noise = Noise(state: Self.seed)
        let names = ["a", "b", "@list", "folder", "folder2", " lead", "trail ", "\"q\"", "名字", "-dash", "star*", ".hid", "[1]"]
        func any<T>(_ list: [T]) -> T { list[Int(noise.next() % UInt64(list.count))] }
        func inside(_ path: String, _ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }

        for round in 0..<Self.rounds(18) {
            let format: PackFormat = [.zip, .sevenZip, .tar][round % 3]
            let tree = try folder(temporary.url.appending(path: "tree")), stage = try folder(temporary.url.appending(path: "stage"))
            var files: [String: String] = ["kept": "kept"]
            for index in 0..<8 {
                let path = (0...(noise.next() % 3)).map { _ in any(names) }.joined(separator: "/")
                if !files.keys.contains(where: { inside($0, path) || inside(path, $0) }) { files[path] = "\(index) \(path)" }
            }
            for (path, text) in files {
                let url = tree.appending(path: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url)
            }
            let packed = try folder(temporary.url.appending(path: "packed"))
            let request = CreateRequest(operationID: UUID().uuidString, archiveName: "a", format: format, level: .fastest, verify: true, threads: 1)
            let chosen = items(in: tree).filter { round % 2 == 0 || files[$0.path] != nil }
            let archive = try #require(try await ArchiveCreation.run(chosen, totalBytes: 1, attributes: false, request: request, named: "a", in: packed) { _ in }.placed.first)
            let listing = try await ArchiveEngine.shared.list(archive)

            var operations: [EditOperation] = [], sent: [TreeStream.Item] = [], sources: [ListedEntry] = []
            for index in 0..<6 {
                let paths = files.keys.filter { $0 != "kept" }.sorted()
                let folders = Set(paths.flatMap { path in path.indices.filter { path[$0] == "/" }.map { String(path[..<$0]) } }).sorted()
                guard !paths.isEmpty else { break }
                let operation: EditOperation
                var after = files
                switch noise.next() % 8 {
                case 0..<2:
                    let path = any(paths + folders)
                    operation = .delete(paths: [path])
                    after = files.filter { !inside($0.key, path) }
                case 2..<5:
                    // Out of its folder too: the folder may be deleted next.
                    let from = any(paths + folders), to = [any(folders + ["", ""]), any(names)].filter { !$0.isEmpty }.joined(separator: "/")
                    operation = .rename(from: from, to: to)
                    after = [:]
                    for (path, text) in files { after[inside(path, from) ? to + path.dropFirst(from.count) : path] = text }
                case 5:
                    let url = stage.appending(path: "new\(index)"), path = any(paths)
                    try Data("replaced \(index)".utf8).write(to: url)
                    operation = .replace(path: path, item: "new\(index)")
                    after[path] = "replaced \(index)"
                default:
                    let url = stage.appending(path: "add\(index)"), to = any(folders + ["", "made/up"])
                    try FileManager.default.createDirectory(at: url.appending(path: "in"), withIntermediateDirectories: true)
                    try Data("added \(index)".utf8).write(to: url.appending(path: "in/\"q\" "))
                    operation = .add(destinationFolder: to, items: ["add\(index)"])
                    after[(to.isEmpty ? "" : to + "/") + "add\(index)/in/\"q\" "] = "added \(index)"
                }
                sent = items(in: stage)
                sources = sent.map { ListedEntry(path: $0.path, isFolder: $0.source.hasDirectoryPath || (try? $0.source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, size: 1) }
                // The planner says what is allowed, the model what it does.
                guard (try? EditPlan.steps(for: operations + [operation], listing: listing, format: .zip, sources: sources)) != nil else { continue }
                operations.append(operation)
                files = after
            }
            guard !operations.isEmpty else { continue }
            let saved = try await ArchiveSaver.save(archive: archive, operations: operations, items: sent)
            let planned = EditPlan.apply(operations, to: listing, sources: sources)
            #expect(saved.entries.map(\.path).sorted() == planned.entries.map(\.path).sorted(), "round \(round): \(operations)")
            let back = try await extract(archive, password: nil, into: try folder(temporary.url.appending(path: "out")))
            let found = Dictionary(uniqueKeysWithValues: TemporaryFolder.contents(of: back).compactMap { path in
                (try? String(contentsOf: back.appending(path: path), encoding: .utf8)).map { (path, $0) }
            })
            try #require(found == files, "round \(round), \(format): \(operations)")
        }
    }

    // MARK: - Large

    /// A folder without an entry of its own used to be deleted and renamed file by file, and thousands
    /// of added files didn't fit on 7-Zip's command line.
    @Test func editsOfThousandsOfFiles() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let archive = temporary.url.appending(path: "many.zip")
        try ZipFixture(entries: (0..<3_000).map { .file("old/\($0 % 7)/\($0).txt", "\($0)") } + (0..<3_000).map { .file("moving/\($0).txt", "\($0)") })
            .write(to: archive)
        let added = temporary.url.appending(path: "added")
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: true)
        let long = String(repeating: "n", count: 230)
        for index in 0..<5_000 { try Data().write(to: added.appending(path: "\(long) \(index)")) }

        let operations: [EditOperation] = [.delete(paths: ["old"]), .rename(from: "moving", to: "moved"), .add(destinationFolder: "", items: ["added"])]
        let steps = try EditPlan.steps(for: operations, listing: try await ArchiveEngine.shared.list(archive), format: .zip,
                                       sources: [ListedEntry(path: "added", isFolder: true, size: 0), ListedEntry(path: "added/x", isFolder: false, size: 0)])
        #expect(steps.map(\.names) == [["old"], ["moving", "moved"], ["added"], []])
        let saved = try await ArchiveSaver.save(archive: archive, operations: operations,
                                                items: [.init(source: added, path: "added")] + items(in: added).map { .init(source: $0.source, path: "added/" + $0.path) })
        #expect(Dictionary(grouping: saved.entries.filter { !$0.isFolder }) { $0.path.prefix { $0 != "/" } }.mapValues(\.count) == ["moved": 3_000, "added": 5_000])
    }

    /// Sizes and places past 4 GiB have fields of their own in a ZIP. CI fills them in for small files;
    /// `STOW_STRESS_BYTES=4594967296` needs them, and twice that much space on the disk.
    @Test(.timeLimit(.minutes(15)))
    func filesPastFourGigabytes() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let size = ProcessInfo.processInfo.environment["STOW_STRESS_BYTES"].flatMap(UInt64.init) ?? 5_000_000
        let tree = try folder(temporary.url.appending(path: "tree")), packed = try folder(temporary.url.appending(path: "packed"))
        let large = tree.appending(path: "large.bin")
        try Data("start".utf8).write(to: large)
        try #require(truncate(large.path, off_t(size)) == 0) // the hole takes no space
        try Data("small".utf8).write(to: tree.appending(path: "small.txt"))
        let expected = try hashes(in: tree)
        let request = CreateRequest(operationID: UUID().uuidString, archiveName: "large", format: .zip, level: .fastest, verify: true, threads: 4)
        let archive = try #require(try await pack(tree, request, into: packed).first)
        try await ArchiveEngine.shared.verify(archive)
        let one = try await extract(archive, password: nil, selecting: "small.txt", into: try folder(temporary.url.appending(path: "one")))
        #expect(try String(contentsOf: one, encoding: .utf8) == "small")
        let all = try await extract(archive, password: nil, into: try folder(temporary.url.appending(path: "all")))
        #expect(try hashes(in: all) == expected)
        for used in [tree, packed, temporary.url.appending(path: "all")] { try FileManager.default.removeItem(at: used) }

        // Uncompressed, so what follows the large file begins past 4 GiB as well.
        let stored = temporary.url.appending(path: "stored.zip")
        try writeStored(hole: size, then: ["after.txt": "after", "folder/last.txt": "last"], to: stored)
        let listing = try await ArchiveEngine.shared.list(stored)
        #expect(listing.entries.first { $0.path == "hole.bin" }?.size == Int64(size))
        for (path, text) in ["after.txt": "after", "folder/last.txt": "last"] {
            let file = try await extract(stored, password: nil, selecting: path, into: try folder(temporary.url.appending(path: "one")))
            #expect(try String(contentsOf: file, encoding: .utf8) == text)
        }
        try await ArchiveEngine.shared.verify(stored)
    }

    /// A ZIP that uses the 64-bit fields for every entry: "hole.bin", all zeros, and then `files`.
    private func writeStored(hole size: UInt64, then files: KeyValuePairs<String, String>, to url: URL) throws {
        func bytes(_ values: any FixedWidthInteger...) -> Data {
            values.reduce(into: Data()) { data, value in
                func append(_ value: some FixedWidthInteger) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
                append(value)
            }
        }
        let zeros = Data(count: 1 << 20)
        var checksum: uLong = 0, left = size
        while left > 0 {
            let count = min(left, UInt64(zeros.count))
            checksum = zeros.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: Bytef.self).baseAddress, uInt(count)) }
            left -= count
        }
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let none = UInt32.max
        var directory = Data()
        func add(_ name: String, _ data: Data?, size: UInt64, checksum: UInt32) throws {
            let offset = try file.offset(), name = Data(name.utf8)
            let common = bytes(UInt16(45), UInt16(0x0800), UInt16(0), UInt16(0), UInt16(0x5D54), checksum, none, none, UInt16(name.count))
            try file.write(contentsOf: bytes(UInt32(0x0403_4B50)) + common + bytes(UInt16(20)) + name + bytes(UInt16(1), UInt16(16), size, size))
            if let data { try file.write(contentsOf: data) } else { try file.seek(toOffset: try file.offset() + size) }
            directory += bytes(UInt32(0x0201_4B50), UInt16(3 << 8 | 45)) + common
                + bytes(UInt16(28), UInt16(0), UInt16(0), UInt16(0), UInt32(0o100644 << 16), none) + name
                + bytes(UInt16(1), UInt16(24), size, size, offset)
        }
        try add("hole.bin", nil, size: size, checksum: UInt32(checksum))
        for (name, text) in files {
            let data = Data(text.utf8)
            try add(name, data, size: UInt64(data.count), checksum: UInt32(data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)) }))
        }
        let start = try file.offset(), count = UInt64(files.count + 1)
        try file.write(contentsOf: directory)
        try file.write(contentsOf: bytes(UInt32(0x0606_4B50), UInt64(44), UInt16(3 << 8 | 45), UInt16(45), UInt32(0), UInt32(0), count, count, UInt64(directory.count), start)
            + bytes(UInt32(0x0706_4B50), UInt32(0), start + UInt64(directory.count), UInt32(1))
            + bytes(UInt32(0x0605_4B50), UInt16(0), UInt16(0), UInt16.max, UInt16.max, none, none, UInt16(0)))
    }

    /// What is read from a file in pieces is let go of piece by piece. It used to pile up: packing a
    /// 5 GB file took 5 GB of memory.
    @Test func largeFilesDoNotPileUpInMemory() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let size = 384 << 20
        let file = temporary.url.appending(path: "large")
        try Data([1]).write(to: file)
        try #require(truncate(file.path, off_t(size)) == 0) // takes no space on the disk
        func growth(_ work: () async throws -> Void) async throws -> Int {
            let before = Self.memory(), most = Mutex(before), isDone = Mutex(false)
            let sampling = Task.detached {
                while !isDone.withLock({ $0 }) {
                    most.withLock { $0 = max($0, Self.memory()) }
                    try? await Task.sleep(for: .milliseconds(3))
                }
            }
            try await work()
            isDone.withLock { $0 = true }
            await sampling.value
            return most.withLock { $0 } - before
        }
        let null = try FileHandle(forWritingTo: URL(filePath: "/dev/null"))
        let packing = try await growth { try TreeStream.write([.init(source: file, path: "large")], to: null.fileDescriptor, attributes: false) }
        #expect(packing < size / 2)
        let part = temporary.url.appending(path: "a.7z.001")
        try FileManager.default.moveItem(at: file, to: part)
        let last = temporary.url.appending(path: "a.7z.002")
        try Data([1]).write(to: last)
        let copying = try await growth {
            // Parts are joined, which reads them. One file would only be cloned.
            let handles = try [part, last].map { try FileHandle(forReadingFrom: $0) }
            let input = try SevenZip.Prepared(.parts([.init(handle: handles[0], name: "a.7z.001"), .init(handle: handles[1], name: "a.7z.002")]))
            defer { input.cleanUp() }
            try input.privateCopy()?.cleanUp()
        }
        #expect(copying < size / 2)
        try FileManager.default.moveItem(at: part, to: file)
        let compressing = try await growth { try Zstd.compressNow(file, into: temporary.url.appending(path: "a.zst"), level: 1, volumeSize: nil) }
        #expect(compressing < size / 2)
    }

    nonisolated private static func memory() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Int(info.phys_footprint)
    }

    // MARK: - Awkward

    /// Cancelled before the engine heard of the request, the cancellation got there first and was
    /// forgotten, and the work went on to its end.
    @Test func cancellingEarlyStopsTheEngine() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let zip = temporary.url.appending(path: "a.zip"), file = temporary.url.appending(path: "a.txt")
        try ZipFixture(entries: [.file("a.txt", "a"), .file("b.txt", "b")]).write(to: zip)
        try Data("a".utf8).write(to: file)
        func cancelled(_ work: @escaping @MainActor () async throws -> Void) async {
            await expectEngineFailure(.cancelled) {
                try await Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await work()
                }.value
            }
        }
        await cancelled { ArchiveEngine.shared.discard(try await ArchiveEngine.shared.extract(zip, paths: []) { _ in }) }
        await cancelled {
            let request = CreateRequest(operationID: UUID().uuidString, archiveName: "b", format: .zip, level: .fastest, verify: true)
            _ = try await ArchiveEngine.shared.create([.init(source: file, path: "a.txt")], attributes: false, request: request, onSent: { _ in }, onProgress: { _ in })
        }
        await cancelled {
            let request = EditRequest(operationID: UUID().uuidString, format: .zip, operations: [.delete(paths: ["a.txt"])])
            _ = try await ArchiveEngine.shared.edit(zip, items: [], request: request, onSent: { _ in }, onProgress: { _ in })
        }
    }

    /// What an operation needs goes ahead of its request: the other parts of a split archive, the folder
    /// to extract into. A cancellation in between has the engine drop them, and it then took itself for
    /// one that had been restarted: Stow said that it had stopped unexpectedly.
    @Test func cancellingBetweenThePartsAndTheRequestIsACancellation() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let zip = temporary.url.appending(path: "a.zip"), out = try folder(temporary.url.appending(path: "out"))
        try ZipFixture(entries: [.file("a.txt", "a"), .file("b.txt", "b")]).write(to: zip)
        await expectEngineFailure(.cancelled) {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await ArchiveEngine.shared.extract(zip, paths: [], into: out) { _ in }
            }.value
        }
        #expect(TemporaryFolder.contents(of: out) == [])

        let tree = try folder(temporary.url.appending(path: "tree")), packed = try folder(temporary.url.appending(path: "packed"))
        var noise = Noise(state: Self.seed)
        try Data((0..<60_000).map { _ in UInt8(truncatingIfNeeded: noise.next()) }).write(to: tree.appending(path: "a.bin"))
        var request = CreateRequest(operationID: UUID().uuidString, archiveName: "a", format: .sevenZip, level: .fastest, verify: false)
        request.volumeSize = 10_000
        let first = try #require(try await pack(tree, request, into: packed).first)
        let works: [@MainActor () async throws -> Void] = [
            { _ = try await ArchiveEngine.shared.list(first) },
            { try await ArchiveEngine.shared.verify(first) },
            { ArchiveEngine.shared.discard(try await ArchiveEngine.shared.extract(first, paths: [], into: out) { _ in }) },
        ]
        for work in works {
            // Moments spread over the whole of it, wherever on this Mac the gap falls.
            try await work()
            let start = ContinuousClock.now
            try await work()
            let whole = ContinuousClock.now - start
            let steps = Self.rounds(60)
            for step in 0..<steps {
                _ = try folder(out)
                let task = Task { try await work() }
                try await Task.sleep(for: whole * step / steps, tolerance: .zero)
                task.cancel()
                if case .failure(let error) = await task.result { #expect(EngineError(error).failure == .cancelled, "\(step) of \(steps)") }
            }
        }
    }

    /// Selected files reach 7-Zip as lines of a list, which it trims and unquotes.
    @Test func filesWithNamesAListWouldChangeCanBeSelected() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let zip = temporary.url.appending(path: "odd.zip")
        let names = [" before", "after ", "\"quoted\"", "\"half", "folder/Icon\r", "tab\t", "@list", "star*", "plain"]
        try ZipFixture(entries: names.map { .file($0, "in \($0)") } + [.file("starry", "not this one")]).write(to: zip)
        let engine = try #require(SevenZip.bundled())
        for chosen in names.map({ [$0] }) + [names] {
            let out = try folder(temporary.url.appending(path: "out"))
            _ = try await engine.extract(zip, into: out, paths: chosen) { _ in }
            let found = try TemporaryFolder.contents(of: out).filter { $0 != "folder" }.map { try String(contentsOf: out.appending(path: $0), encoding: .utf8) }
            #expect(found.sorted() == chosen.map { "in \($0)" }.sorted())
        }
        let left = try folder(temporary.url.appending(path: "out"))
        _ = try await engine.extract(.file(zip), into: left, leavingOut: names.dropLast()) { _ in }
        #expect(TemporaryFolder.contents(of: left).filter { $0 != "folder" } == ["plain", "starry"])
    }

    /// 7-Zip can't lock a ZIP with these; Stow says so before it starts, and the archive stays as it was.
    @Test func passwordsAZIPCannotHaveAreExplained() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let file = temporary.url.appending(path: "a.txt")
        try Data("a".utf8).write(to: file)
        let item = TreeStream.Item(source: file, path: "a.txt")
        let archive = temporary.url.appending(path: "a.zip")
        try ZipFixture(entries: [.file("b.txt", "b")]).write(to: archive)
        let before = try Data(contentsOf: archive)
        for password in ["密码", "café", String(repeating: "x", count: 100)] {
            let request = CreateRequest(operationID: UUID().uuidString, archiveName: "b", format: .zip, level: .fastest, password: password, verify: true)
            let packing = await expectEngineFailure(.failed) {
                try await ArchiveCreation.run([item], totalBytes: 1, attributes: false, request: request, named: "b", in: temporary.url) { _ in }
            }
            #expect(packing?.message == SevenZip.zipPasswordRule)
            let editing = await expectEngineFailure(.failed) {
                try await ArchiveSaver.save(archive: archive, operations: [.add(destinationFolder: "", items: ["a.txt"])], items: [item], password: password)
            }
            #expect(editing?.message.contains("99") == true)
        }
        #expect(try Data(contentsOf: archive) == before)
        #expect(!FileManager.default.fileExists(atPath: temporary.url.appending(path: "b.zip").path))
    }
}
