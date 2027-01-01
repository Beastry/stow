import Foundation
import OSLog
import StowEngineHost
import Synchronization
import Testing
@testable import Stow

/// An operation goes to the engine as one message with everything it needs, and the reply says which way it was done.
/// All of this is Stow's own engine in its sandbox: a way that's closed there is open to a test.
@Suite("One message for each operation", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor struct EngineMessageTests {
    enum Kind: String, CaseIterable { case whole, numbered, set, tarball }

    /// An archive of its own name, so what's left of it can be told from other tests' files, and what's in it.
    private struct Fixture {
        let folder: TemporaryFolder
        let name = "Message-" + UUID().uuidString
        let files: [URL]
        let wanted: [String: Data]

        init(_ kind: Kind) async throws {
            folder = try TemporaryFolder()
            let sevenZip = try #require(SevenZip.bundled()), url = folder.url, name = name
            if kind == .set {
                files = try (1...4).map { number in
                    let copy = url.appending(path: "\(name).part\(number).rar")
                    try FileManager.default.copyItem(at: SplitFixture.folder().appending(path: "Harbor.part\(number).rar"), to: copy)
                    return copy
                }
                let out = url.appending(path: "wanted")
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
                _ = try await sevenZip.extract(files[0], into: out) { _ in }
                wanted = try Self.contents(of: out)
                return
            }
            let source = url.appending(path: "source")
            try FileManager.default.createDirectory(at: source.appending(path: "Docs"), withIntermediateDirectories: true)
            var state: UInt32 = 11
            for (path, count) in [("one.bin", 60_000), ("Docs/two.bin", 30_000), ("Docs/资料.txt", 40)] {
                try Data((0..<count).map { _ in
                    state = state &* 1_664_525 &+ 1_013_904_223
                    return UInt8(truncatingIfNeeded: state >> 24)
                }).write(to: source.appending(path: path))
            }
            wanted = try Self.contents(of: source)
            var made = url.appending(path: name + (kind == .whole ? ".zip" : kind == .numbered ? ".7z" : ".tar"))
            let options = kind == .numbered ? ["-v20k"] : []
            try #require(try await sevenZip.run(["a", "-mx1"] + options + [made.path, source.path + "/."], password: nil).status == 0)
            if kind == .tarball {
                let tar = made
                made = url.appending(path: name + ".tar.gz")
                try #require(try await sevenZip.run(["a", made.path, tar.path], password: nil).status == 0)
                try FileManager.default.removeItem(at: tar)
            }
            files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(name) }.sorted { $0.path < $1.path }
            try #require(files.count == (kind == .numbered ? 5 : 1))
        }

        static func contents(of folder: URL) throws -> [String: Data] {
            var found: [String: Data] = [:]
            for path in TemporaryFolder.contents(of: folder) {
                let file = folder.appending(path: path)
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { found[path] = try Data(contentsOf: file) }
            }
            return found
        }

        func newFolder(_ name: String = UUID().uuidString) throws -> URL {
            let made = folder.url.appending(path: name)
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
            return made
        }
    }

    // MARK: The quick way

    @Test(arguments: Kind.allCases)
    func theQuickWayIsTaken(kind: Kind) async throws {
        let fixture = try await Fixture(kind), engine = ArchiveEngine.shared
        defer { fixture.folder.cleanUp() }
        let listing = try await engine.list(fixture.files[0])
        #expect(listing.route == EngineRoute(readsClones: true, isInPlace: false, reasons: []))
        #expect(listing.entries.count { !$0.isFolder } == fixture.wanted.count)

        let out = try fixture.newFolder(), output = try await engine.extract(fixture.files[0], paths: [], into: out) { _ in }
        #expect(output.report.route == EngineRoute(readsClones: true, isInPlace: true, reasons: []))
        #expect(output.isInPlace)
        #expect(try Fixture.contents(of: out) == fixture.wanted)
        // Nothing waits in the engine then.
        await #expect(throws: EngineError.self) { try await engine.receive(output, into: try fixture.newFolder()) }
    }

    // MARK: The slower ones

    /// macOS itself is always on another disk than Stow's container, and no file can be cloned from there to here.
    private nonisolated static let onAnotherDisk = ["OAShapeTypes.zip", "OAPatterns.zip", "DefaultTableStyles.zip"]
        .map { URL(filePath: "/System/Library/PrivateFrameworks/OfficeImport.framework/Versions/A/Resources/" + $0) }
        .first { FileManager.default.isReadableFile(atPath: $0.path) }

    @Test(.enabled(if: onAnotherDisk != nil, "this macOS has none of the archives"))
    func anArchiveOnAnotherDiskIsCopied() async throws {
        let archive = try #require(Self.onAnotherDisk), folder = try TemporaryFolder(), engine = ArchiveEngine.shared
        defer { folder.cleanUp() }
        let out = folder.url.appending(path: "out"), wanted = folder.url.appending(path: "wanted")
        for made in [out, wanted] { try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false) }
        _ = try await #require(SevenZip.bundled()).extract(archive, into: wanted) { _ in }

        let start = Date.now
        #expect(try await engine.list(archive).route == EngineRoute(readsClones: false, isInPlace: false, reasons: ["no clones"]))
        let output = try await engine.extract(archive, paths: [], into: out) { _ in }
        #expect(output.report.route == EngineRoute(readsClones: false, isInPlace: true, reasons: ["no clones"]))
        let found = try Fixture.contents(of: out)
        #expect(try !found.isEmpty && found == Fixture.contents(of: wanted))

        // One line each in macOS's log, which has the number of what went wrong and nothing that names the archive.
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let lines = try store.getEntries(at: store.position(date: start), matching: NSPredicate(format: "category == 'engine'"))
            .map(\.composedMessage).filter { $0.contains("clonefile \(EXDEV)") }
        #expect(lines.count >= 2)
        for line in lines { #expect(line == "Took a slower way: copied the archive to read it (clonefile \(EXDEV); no clones)") }
    }

    /// Whatever is the matter with the folders, the files that came along are enough.
    @Test(arguments: Kind.allCases)
    func foldersTheEngineCannotOpenAreNoFailure(kind: Kind) async throws {
        let fixture = try await Fixture(kind), engine = EngineClient()
        defer { fixture.folder.cleanUp() }
        let gone = try fixture.newFolder("gone"), bookmark = try SharedFolder.bookmark(for: gone)
        try FileManager.default.removeItem(at: gone)
        for useless in [Data("not a bookmark".utf8), Data(), bookmark] {
            let listing = try await engine.list(fixture.files, clones: useless), route = try #require(listing.route)
            #expect(listing.sentAhead ?? listing.entries.count >= fixture.wanted.count)
            #expect(!route.readsClones && route.reasons.contains { $0.hasPrefix("clones: NS") } && route.reasons.last == "no clones")

            let (id, report) = try await engine.extract(fixture.files, clones: useless, into: useless)
            let taken = try #require(report.route), out = try fixture.newFolder()
            #expect(!taken.readsClones && !taken.isInPlace && taken.reasons.contains { $0.hasPrefix("destination: NS") })
            #expect(!taken.reasons.contains { $0.contains("/") || $0.contains(fixture.name) || $0.contains("gone") })
            try await engine.receive(id, into: out)
            #expect(try Fixture.contents(of: out) == fixture.wanted)
            engine.discard(id)
            await #expect(throws: EngineError.self) { try await engine.receive(id, into: out) }
        }
        // Into a folder that has something in it, the files would mix with that.
        let full = try fixture.newFolder()
        try Data("mine".utf8).write(to: full.appending(path: "one.bin"))
        let (id, report) = try await engine.extract(fixture.files, clones: nil, into: try SharedFolder.bookmark(for: full))
        #expect(report.route == EngineRoute(readsClones: false, isInPlace: false, reasons: ["destination: not an empty folder", "no clones"]))
        #expect(try Fixture.contents(of: full) == ["one.bin": Data("mine".utf8)])
        engine.discard(id)
    }

    /// Stow goes by the reply: the files are fetched when they aren't where it asked for them.
    @Test func aDestinationStowCannotShareIsStreamedTo() async throws {
        let fixture = try await Fixture(.numbered), engine = ArchiveEngine.shared
        defer { fixture.folder.cleanUp() }
        let output = try await engine.extract(fixture.files[0], paths: [], into: fixture.folder.url.appending(path: "nowhere")) { _ in }
        #expect(!output.isInPlace && output.report.route?.readsClones == true)
        let out = try fixture.newFolder()
        try await engine.receive(output, into: out)
        engine.discard(output)
        #expect(try Fixture.contents(of: out) == fixture.wanted)
    }

    @Test func aDetourIsOneLineWithTheReasons() {
        let quick = EngineRoute(readsClones: true, isInPlace: true), copied = EngineRoute(readsClones: false, isInPlace: true, reasons: ["no clones"])
        #expect(ArchiveEngine.detour(quick, wantsInPlace: true, []) == nil)
        // Listing and checking write nothing, and what's opened from the archive is never extracted in place.
        #expect(ArchiveEngine.detour(EngineRoute(), wantsInPlace: false, []) == nil)
        #expect(ArchiveEngine.detour(copied, wantsInPlace: true, ["clonefile 45"]) == "Took a slower way: copied the archive to read it (clonefile 45; no clones)")
        #expect(ArchiveEngine.detour(EngineRoute(readsClones: false, reasons: ["parts to join"]), wantsInPlace: true, ["destination on another disk"])
            == "Took a slower way: copied the archive to read it, wrote the files twice (destination on another disk; parts to join)")
    }

    // MARK: Cancelling

    enum Work: String, CaseIterable { case list, verify, extract }

    /// At each point there is: before the first file is opened, between two parts, when the request is about to go,
    /// and right after it. When it goes ahead of the request, the engine used to drop what had been sent, take itself for
    /// one that had been restarted, and Stow said that it had stopped unexpectedly.
    @Test(arguments: Kind.allCases, Work.allCases)
    func cancellingIsACancellationAtEveryPoint(kind: Kind, work: Work) async throws {
        let fixture = try await Fixture(kind), engine = ArchiveEngine.shared, first = fixture.files[0]
        defer { fixture.folder.cleanUp() }
        let archive = Archive(listing: try await engine.list(first), url: first), out = try fixture.newFolder()
        func run() async throws {
            switch work {
            case .list: _ = try await engine.list(first)
            case .verify: try await engine.verify(first)
            case .extract:
                try await Extraction.$isTestingInContainer.withValue(true) {
                    _ = try await Extraction.run(archive, selection: nil, to: out) { _ in }
                }
            }
        }
        let seen = Mutex<[ArchiveEngine.Step]>([])
        try await ArchiveEngine.$onStep.withValue({ step in seen.withLock { $0.append(step) } }) { try await run() }
        let points = seen.withLock { $0 }.count
        #expect(points == fixture.files.count + 2)
        for made in try FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: made) }

        for point in 0..<points {
            let steps = Mutex<[ArchiveEngine.Step]>([])
            await expectEngineFailure(.cancelled) {
                try await Task {
                    try await ArchiveEngine.$onStep.withValue({ step in
                        let count = steps.withLock { $0.append(step); return $0.count }
                        if count == point + 1 { withUnsafeCurrentTask { $0?.cancel() } }
                    }) { try await run() }
                }.value
            }
            // Once cancelled, nothing more is opened, and no request goes that hadn't begun to.
            let taken = steps.withLock { $0 }
            #expect(taken.count == (point < fixture.files.count ? point + 1 : points), "\(taken)")
            #expect(TemporaryFolder.contents(of: out) == [], "at \(taken)")
            #expect(!Self.isAnythingLeft(of: fixture.name))
            if case .sending(let id)? = taken.first(where: { if case .sending = $0 { true } else { false } }) {
                await #expect(throws: EngineError.self) { try await engine.receive(operation: id, into: out) }
            }
        }
        // The next one has nothing to do with it.
        try await run()
    }

    /// Stop, just as a part turns out to be gone: whoever pressed it isn't told about the part.
    @Test(arguments: [Kind.numbered, .set], Work.allCases)
    func whatBreaksAfterStopIsNotToldAnyMore(kind: Kind, work: Work) async throws {
        let fixture = try await Fixture(kind), engine = ArchiveEngine.shared, first = fixture.files[0], second = fixture.files[1]
        defer { fixture.folder.cleanUp() }
        let archive = Archive(listing: try await engine.list(first), url: first), out = try fixture.newFolder()
        func run(stopping: Bool) async throws {
            try await ArchiveEngine.$onStep.withValue({ step in
                guard case .opening(part: 1) = step else { return }
                try? FileManager.default.removeItem(at: second)
                if stopping { withUnsafeCurrentTask { $0?.cancel() } }
            }) {
                switch work {
                case .list: _ = try await engine.list(first)
                case .verify: try await engine.verify(first)
                case .extract: _ = try await Extraction.run(archive, selection: nil, to: out) { _ in }
                }
            }
        }
        let kept = try Data(contentsOf: second)
        await expectEngineFailure(.cancelled) { try await Task { try await run(stopping: true) }.value }
        #expect(!FileManager.default.fileExists(atPath: second.path) && TemporaryFolder.contents(of: out) == [])
        // Without Stop, it's what there is to say.
        try kept.write(to: second)
        await expectEngineFailure(.missingVolume) { try await run(stopping: false) }
    }

    /// Asked directly, as Stow says "cancelled" after Stop whatever it hears. Unless the engine was done already.
    @Test(arguments: Kind.allCases)
    func theEngineItselfAnswersThatItWasCancelled(kind: Kind) async throws {
        let fixture = try await Fixture(kind), engine = EngineClient()
        defer { fixture.folder.cleanUp() }
        for _ in 0..<5 {
            let id = UUID().uuidString
            do {
                _ = try await engine.extract(fixture.files, clones: nil, into: nil, operation: id, isStopped: true)
            } catch { #expect(EngineError(error).failure == .cancelled, "\(error)") }
            engine.discard(id)
        }
    }

    /// Whether Stow's folders for clones have any of this archive.
    private static func isAnythingLeft(of name: String) -> Bool {
        TemporaryFolder.contents(of: FileManager.default.temporaryDirectory.appending(path: "ArchiveClones")).contains { $0.contains(name) }
    }

    /// One that gets to the engine before its request takes nothing away from it.
    @Test(arguments: Kind.allCases)
    func aCancellationThatComesFirstLosesNothing(kind: Kind) async throws {
        let fixture = try await Fixture(kind), engine = EngineClient(), clones = ArchiveClones(), id = UUID().uuidString
        defer { clones.remove(); fixture.folder.cleanUp() }
        for file in fixture.files { try #require(clones.add(try FileHandle(forReadingFrom: file), named: file.lastPathComponent)) }
        let out = try fixture.newFolder()
        engine.cancel(id)
        let (_, report) = try await engine.extract(fixture.files, clones: clones.bookmark, into: try SharedFolder.bookmark(for: out), operation: id)
        #expect(report.route == EngineRoute(readsClones: true, isInPlace: true, reasons: []))
        #expect(try Fixture.contents(of: out) == fixture.wanted)
    }

    /// A picture from each window's archive, say, right after many were opened together. The files come through pipes,
    /// and waiting for them took up every thread Swift has: with ten at once on a Mac with eight cores, nothing went on.
    /// Then it took up the 64 that macOS has for everything in an app, its messages too. That many wait together only now
    /// and then, so it's tried more than once.
    @Test func manyTransfersAtOnceAllEnd() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        // More than a pipe holds.
        var state: UInt32 = 5
        let content = Data((0..<900_000).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        })
        let source = folder.url.appending(path: "photo.bin"), url = folder.url.appending(path: "Photos.zip")
        try content.write(to: source)
        try #require(try await #require(SevenZip.bundled()).run(["a", "-mx1", url.path, source.path], password: nil).status == 0)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        let entry = try #require(archive.entry(at: "photo.bin"))
        // With no thread left, not even a time limit would end the test, nor any after it. So this has its own.
        let isOver = DispatchSemaphore(value: 0)
        Thread.detachNewThread { if isOver.wait(timeout: .now() + 90) == .timedOut { fatalError("The transfers wait for each other.") } }
        defer { isOver.signal() }
        for count in [ProcessInfo.processInfo.activeProcessorCount * 4, 160, 160, 160] {
            let caches = (0..<count).map { _ in PreviewCache() }
            let works = caches.map { cache in Task { try Data(contentsOf: try await cache.file(for: entry, in: archive)) == content } }
            for work in works { #expect(try await work.value) }
        }
    }

    /// Names and files that don't belong together can only come from a mistake in Stow, and nothing is read then.
    @Test func filesWithoutNamesAreRefused() async throws {
        let fixture = try await Fixture(.numbered), engine = EngineClient()
        defer { fixture.folder.cleanUp() }
        await expectEngineFailure(.failed) { try await engine.list(fixture.files, names: ["a.7z.001"], clones: nil) }
        await expectEngineFailure(.failed) { try await engine.list([], names: [], clones: nil) }
        #expect(try await engine.list(fixture.files, clones: nil).type == "7z")
    }
}

/// Stow's engine, asked directly: for what Stow itself never sends, or never in that order.
@MainActor final class EngineClient {
    private let connection = NSXPCConnection(serviceName: EngineHost.serviceName)

    /// The engine drops a connection that nobody listens to.
    private nonisolated final class Listener: NSObject, EngineClientXPCProtocol {
        func operation(_ id: String, didListChunk data: Data) {}
        func operation(_ id: String, didProgress fraction: Double) {}
    }

    init() {
        connection.remoteObjectInterface = EngineContract.interface
        connection.exportedInterface = NSXPCInterface(with: EngineClientXPCProtocol.self)
        connection.exportedObject = Listener()
        connection.resume()
    }

    isolated deinit { connection.invalidate() }

    func list(_ files: [URL], names: [String]? = nil, clones: Data?) async throws -> ArchiveListing {
        try await list(try files.map { try FileHandle(forReadingFrom: $0) }, names: names ?? files.map(\.lastPathComponent), clones: clones)
    }

    func list(_ files: [FileHandle], names: [String], clones: Data?) async throws -> ArchiveListing {
        let request = ListRequest(operationID: UUID().uuidString, files: SentFiles(names: names, clones: clones)), data = try JSONEncoder.engine.encode(request)
        return try JSONDecoder.engine.decode(ArchiveListing.self, from: await reply { $0.listArchive(files, request: data, reply: $1) })
    }

    func extract(_ files: [URL], clones: Data?, into destination: Data?,
                 operation id: String = UUID().uuidString, isStopped: Bool = false) async throws -> (operation: String, report: ExtractReport) {
        let handles = try files.map { try FileHandle(forReadingFrom: $0) }
        let request = ExtractRequest(operationID: id, files: SentFiles(names: files.map(\.lastPathComponent), clones: clones), destination: destination)
        let data = try JSONEncoder.engine.encode(request)
        return (id, try JSONDecoder.engine.decode(ExtractReport.self, from: await reply { engine, reply in
            engine.extract(handles, request: data, reply: reply)
            if isStopped { engine.cancel(operation: id) }
        }))
    }

    /// What waits for `send`.
    func receive(_ id: String, into folder: URL) async throws {
        let pipe = Pipe(), reading = pipe.fileHandleForReading.fileDescriptor
        let received = Task.detached { try TreeStream.read(from: reading, into: folder) }
        do {
            _ = try await reply { engine, reply in
                engine.send(operation: id, to: pipe.fileHandleForWriting) { error in reply(error == nil ? Data() : nil, error) }
            }
        } catch {
            try? pipe.fileHandleForWriting.close()
            _ = await received.result
            throw error
        }
        try pipe.fileHandleForWriting.close()
        try await received.value
        withExtendedLifetime(pipe) {}
    }

    func cancel(_ id: String) { (connection.remoteObjectProxy as? EngineXPCProtocol)?.cancel(operation: id) }
    func discard(_ id: String) { (connection.remoteObjectProxy as? EngineXPCProtocol)?.discard(operation: id) }

    private func reply(_ send: (EngineXPCProtocol, @escaping @Sendable (Data?, NSError?) -> Void) -> Void) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let waiting = Mutex<CheckedContinuation<Data, any Error>?>(continuation)
            let finish: @Sendable (Result<Data, any Error>) -> Void = { result in waiting.withLock { $0.take() }?.resume(with: result) }
            let engine = connection.remoteObjectProxyWithErrorHandler { @Sendable error in finish(.failure(error)) } as? EngineXPCProtocol
            guard let engine else { return finish(.failure(EngineError(.engineMissing))) }
            send(engine) { data, error in
                if let data { finish(.success(data)) } else { finish(.failure(error.map { EngineError($0) } ?? EngineError(.failed))) }
            }
        }
    }
}
