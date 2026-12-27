import Foundation
import StowEngineHost
import Synchronization

/// Stow's side of the connection to `StowEngine.xpc`. Every archive is parsed over there, in its
/// own sandbox; this side only sends URLs and reads back plain values.
final class ArchiveEngine {
    static let shared = ArchiveEngine()

    private var connection: NSXPCConnection?
    private var isVerified = false
    private let progress = ProgressRouter()
    /// Requests under way, so letting the connection go never cuts one off.
    private var calls = 0
    /// Which connection is current: one let go when idle reports its end after a new one is made.
    private var generation = 0

    /// `recovering` also opens a ZIP whose list of files is damaged, read-only and with only the files
    /// that were proven (`ArchiveListing.recovery`). Only opening an archive to browse it asks for that;
    /// everything that acts on a whole archive keeps failing on a damaged one. `name` is the one the
    /// archive will have, for a file that goes by another until it's done: 7-Zip looks at the extension.
    func list(_ archive: URL, as name: String? = nil, password: String? = nil, recovering: Bool = false,
              onChunk: @escaping @Sendable ([ListedEntry]) -> Void = { _ in }) async throws(EngineError) -> ArchiveListing {
        if Task.isCancelled { throw EngineError(.cancelled) }
        calls += 1
        defer { calls -= 1 }
        let id = UUID().uuidString
        let source = try await Self.open(archive)
        defer { try? source.file.handle.close() }
        // One part of a split archive is never the whole of it, however intact its files are.
        let isPart = SplitArchive.baseName(archive.lastPathComponent) != nil
        let recovering = recovering && !isPart && source.parts == nil
        let request = try await Self.encode(ListRequest(operationID: id, password: password, recovering: recovering, parts: source.parts, isPart: isPart))
        let sent = Mutex<[[ListedEntry]]>([])
        progress.registerList(id) { entries in
            sent.withLock { $0.append(entries) }
            onChunk(entries)
        }
        defer { progress.removeList(id) }
        let connection = XPCConnection(try await verifiedConnection())
        do {
            let clones = try await send(source, as: name, operation: id, on: connection)
            defer { clones.remove() }
            let reply = try await withTaskCancellationHandler {
                try await Self.call(on: connection) { proxy, once in
                    proxy.listArchive(source.file.handle, named: name ?? source.name, request: request) { data, error in
                        Self.resume(once, data, error)
                    }
                    // The request must precede cancel even when already cancelled at entry.
                    if Task.isCancelled { proxy.cancel(operation: id) }
                }
            } onCancel: { connection.proxy?.cancel(operation: id) }
            var listing = try await Self.decode(ArchiveListing.self, from: reply)
            if Task.isCancelled { throw EngineError(.cancelled) }
            if let count = listing.sentAhead {
                // Messages on one connection arrive in order, so the entries are here before the reply is.
                listing.entries = await sent.withLock { $0 }.joinedOnce()
                listing.sentAhead = nil
                guard listing.entries.count == count else { throw EngineError(.connectionLost) }
            }
            return listing
        } catch { throw Self.explained(error, for: archive, source) }
    }

    /// An extraction waiting inside the engine: `receive` it, then `discard` it.
    struct Output: Sendable {
        let operationID: String
        let report: ExtractReport
        /// It's in the folder that was asked for, and nothing waits.
        var isInPlace = false
    }

    /// Extracts (and audits) inside the engine. Cancelling the task stops 7-Zip. `recovery` is the
    /// listing's, for a damaged ZIP that was opened with one. `names` are `ArchiveSource.names`; whether
    /// the files got them is in the report (`LegacyNames.repair`). Into `folder`, which is empty, if the engine
    /// can get there (`Output.isInPlace`).
    func extract(_ archive: URL, paths: [String], password: String? = nil, recovery: ZipRecovery? = nil,
                 names: [ZipNames.Name] = [], hasRepeats: Bool = false,
                 excludeMacHelperFiles: Bool = true,
                 preservedHelperPaths: [String] = [], restoreMacMetadata: Bool = false, into folder: URL? = nil, onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Output {
        calls += 1
        defer { calls -= 1 }
        let id = UUID().uuidString
        let source = try await Self.open(archive)
        defer { try? source.file.handle.close() }
        var extraction = ExtractRequest(operationID: id, paths: paths, password: password,
                                        excludeMacHelperFiles: excludeMacHelperFiles,
                                        preservedHelperPaths: preservedHelperPaths,
                                        restoreMacMetadata: restoreMacMetadata,
                                        leavingOut: recovery?.leftOut, names: names.isEmpty ? nil : names,
                                        hasRepeats: hasRepeats ? true : nil,
                                        parts: source.parts)
        progress.register(id, onProgress)
        defer { progress.remove(id) }

        let connection = XPCConnection(try await verifiedConnection())
        let reply: Data
        do {
            let clones = try await send(source, operation: id, on: connection)
            defer { clones.remove() }
            if let folder, let bookmark = await Self.bookmark(for: folder) {
                do {
                    try await send(id, on: connection) { $0.addDestination(bookmark, operation: id, reply: $1) }
                    extraction.isInPlace = true
                } catch let error where EngineError(error).failure != .connectionLost {} // It's streamed then.
            }
            let request = try await Self.encode(extraction)
            reply = try await withTaskCancellationHandler {
                try await Self.call(on: connection) { proxy, once in
                    proxy.extract(source.file.handle, named: source.name, request: request) { data, error in
                        Self.resume(once, data, error)
                    }
                    // The request must precede cancel even when already cancelled at entry.
                    if Task.isCancelled { proxy.cancel(operation: id) }
                }
            } onCancel: {
                connection.proxy?.cancel(operation: id)
            }
        } catch { throw Self.explained(error, for: archive, source) }
        return Output(operationID: id, report: try await Self.decode(ExtractReport.self, from: reply), isInPlace: extraction.isInPlace == true)
    }

    /// A finished archive waiting inside the engine: `receive` it, then `discard` it.
    struct Creation: Sendable {
        let operationID: String
        let report: CreateReport
    }

    /// Streams `items` to the engine and has it pack them. `onSent` reports bytes of file data handed
    /// over; `onProgress` the engine's compression progress. Cancelling the task stops both.
    func create(_ items: [TreeStream.Item], attributes: Bool, request: CreateRequest,
                onSent: @escaping @Sendable (Int64) -> Void,
                onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Creation {
        calls += 1
        defer { calls -= 1 }
        let id = request.operationID
        let payload = try await Self.encode(request)
        progress.register(id, onProgress)
        defer { progress.remove(id) }
        let connection = XPCConnection(try await verifiedConnection())

        let pipe = Pipe()
        // If the engine goes away mid-stream, writes fail with EPIPE instead of killing Stow.
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let reading = SendableHandle(pipe.fileHandleForReading)
        let writing = SendableHandle(pipe.fileHandleForWriting)
        let sending = Task { try await Self.write(items, to: writing, attributes: attributes, onSent: onSent) }

        let reply: Result<Data, EngineError>
        do {
            reply = .success(try await withTaskCancellationHandler {
                try await Self.call(on: connection) { proxy, once in
                    proxy.create(from: reading.handle, request: payload) { data, error in
                        Self.resume(once, data, error)
                    }
                    // The request must precede cancel even when already cancelled at entry.
                    if Task.isCancelled { proxy.cancel(operation: id) }
                }
            } onCancel: {
                sending.cancel()
                connection.proxy?.cancel(operation: id)
            })
        } catch {
            reply = .failure(EngineError(error))
        }
        // With no reader left, a writer still blocked in the pipe wakes up with EPIPE.
        try? reading.handle.close()
        let sent = await sending.result

        switch reply {
        case .success(let data):
            if case .failure(let error) = sent {
                discard(operation: id)
                throw EngineError(error)
            }
            return Creation(operationID: id, report: try await Self.decode(CreateReport.self, from: data))
        case .failure(let error):
            // A file Stow couldn't read explains more than the engine's view of a cut-off stream. A full
            // disk is what cut it off.
            if error.failure != .cancelled, error.failure != .workingDiskFull, case .failure(let sendError) = sent,
               EngineError(sendError).failure != .cancelled {
                throw EngineError(sendError)
            }
            throw error
        }
    }

    func edit(_ archive: URL, items: [TreeStream.Item], request: EditRequest,
                onSent: @escaping @Sendable (Int64) -> Void,
                onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> EditReport {
        calls += 1
        defer { calls -= 1 }
        let source = try await Self.open(archive)
        defer { try? source.file.handle.close() }
        guard source.parts == nil else { throw EngineError(.failed, String(localized: "This archive format cannot be edited.")) }
        let id = request.operationID
        let payload = try await Self.encode(request)
        progress.register(id, onProgress)
        defer { progress.remove(id) }
        let connection = XPCConnection(try await verifiedConnection())

        let pipe = Pipe()
        // If the engine goes away mid-stream, writes fail with EPIPE instead of killing Stow.
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let reading = SendableHandle(pipe.fileHandleForReading)
        let writing = SendableHandle(pipe.fileHandleForWriting)
        let sending = Task { try await Self.write(items, to: writing, attributes: false, onSent: onSent) }

        let reply: Result<Data, EngineError>
        do {
            reply = .success(try await withTaskCancellationHandler {
                try await Self.call(on: connection) { proxy, once in
                    proxy.edit(source.file.handle, named: source.name, tree: reading.handle, request: payload) { data, error in
                        Self.resume(once, data, error)
                    }
                    // The request must precede cancel even when already cancelled at entry.
                    if Task.isCancelled { proxy.cancel(operation: id) }
                }
            } onCancel: {
                sending.cancel()
                connection.proxy?.cancel(operation: id)
            })
        } catch {
            reply = .failure(EngineError(error))
        }
        // With no reader left, a writer still blocked in the pipe wakes up with EPIPE.
        try? reading.handle.close()
        let sent = await sending.result

        switch reply {
        case .success(let data):
            let report = try await Self.decode(EditReport.self, from: data)
            if Task.isCancelled {
                discard(operation: id)
                throw EngineError(.cancelled)
            }
            if case .failure(let error) = sent {
                discard(operation: id)
                throw EngineError(error)
            }
            return report
        case .failure(let error):
            // A file Stow couldn't read explains more than the engine's view of a cut-off stream. A full
            // disk is what cut it off.
            if error.failure != .cancelled, error.failure != .workingDiskFull, case .failure(let sendError) = sent,
               EngineError(sendError).failure != .cancelled {
                throw EngineError(sendError)
            }
            throw error
        }
    }

    func sendFile(operation id: String, to handle: FileHandle,
                  onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws(EngineError) {
        calls += 1
        defer { calls -= 1 }
        progress.register(id, onProgress)
        defer { progress.remove(id) }
        let connection = XPCConnection(try await verifiedConnection())
        let destination = SendableHandle(handle)
        do {
            let _: Bool = try await withTaskCancellationHandler {
                try await Self.call(on: connection) { (proxy, once: ResumeOnce<Bool>) in
                    proxy.sendFile(operation: id, to: destination.handle) { error in
                        if let error { once.resume(throwing: EngineError(error)) }
                        else { once.resume(returning: true) }
                    }
                    // The request must precede cancel even when already cancelled at entry.
                    if Task.isCancelled { proxy.cancel(operation: id) }
                }
            } onCancel: { connection.proxy?.cancel(operation: id) }
            if Task.isCancelled { throw EngineError(.cancelled) }
        } catch { throw EngineError(error) }
    }

    func cancel(operation id: String) {
        connection.map(XPCConnection.init)?.proxy?.cancel(operation: id)
    }

    /// Blocking writes into the pipe, off the main actor. Closes it at the end, so the engine sees EOF.
    @concurrent
    private nonisolated static func write(_ items: [TreeStream.Item], to pipe: SendableHandle, attributes: Bool,
                                          onSent: @Sendable (Int64) -> Void) async throws {
        defer { try? pipe.handle.close() }
        try TreeStream.write(items, to: pipe.handle.fileDescriptor, attributes: attributes, onBytes: onSent)
    }

    /// Reads every entry against the archive's checksums without extracting anything, and says what
    /// there was to compare with. Cancelling the task stops 7-Zip.
    @discardableResult
    func verify(_ archive: URL, password: String? = nil,
                onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws(EngineError) -> IntegrityReport {
        if Task.isCancelled { throw EngineError(.cancelled) }
        calls += 1
        defer { calls -= 1 }
        let id = UUID().uuidString
        let source = try await Self.open(archive)
        defer { try? source.file.handle.close() }
        let request = try await Self.encode(ExtractRequest(operationID: id, password: password, testOnly: true, parts: source.parts))
        progress.register(id, onProgress)
        defer { progress.remove(id) }
        let connection = XPCConnection(try await verifiedConnection())
        do {
            let clones = try await send(source, operation: id, on: connection)
            defer { clones.remove() }
            let reply = try await withTaskCancellationHandler {
                try await Self.call(on: connection) { proxy, once in
                    proxy.extract(source.file.handle, named: source.name, request: request) { data, error in
                        Self.resume(once, data, error)
                    }
                    // The request must precede cancel even when already cancelled at entry.
                    if Task.isCancelled { proxy.cancel(operation: id) }
                }
            } onCancel: { connection.proxy?.cancel(operation: id) }
            if Task.isCancelled { throw EngineError(.cancelled) }
            guard let report = try await Self.decode(ExtractReport.self, from: reply).integrity else { throw EngineError(.failed) }
            return report
        } catch { throw Self.explained(error, for: archive, source) }
    }

    /// Streams the extracted files into `folder` (which must exist).
    func receive(_ output: Output, into folder: URL) async throws(EngineError) {
        try await receive(operation: output.operationID, into: folder)
    }

    /// Streams an operation's output (extracted files, or a new archive) into `folder`.
    func receive(operation id: String, into folder: URL) async throws(EngineError) {
        calls += 1
        defer { calls -= 1 }
        let pipe = Pipe()
        let reading = SendableHandle(pipe.fileHandleForReading)
        let received = Task { try await Self.read(reading, into: folder) }
        let writing = SendableHandle(pipe.fileHandleForWriting)
        let connection = XPCConnection(try await verifiedConnection())
        do {
            let _: Bool = try await Self.call(on: connection) { (proxy, once: ResumeOnce<Bool>) in
                proxy.send(operation: id, to: writing.handle) { error in
                    if let error { once.resume(throwing: EngineError(error)) } else { once.resume(returning: true) }
                }
            }
        } catch {
            try? writing.handle.close()
            received.cancel()
            // The engine only sees that nobody reads any more; the full disk is on this side.
            if case .failure(let failure) = await received.result, EngineError(failure).failure == .diskFull {
                throw EngineError(failure)
            }
            throw EngineError(error)
        }
        // The engine closed its copy; closing ours lets the reader see the end.
        try? writing.handle.close()
        do {
            try await received.value
        } catch {
            throw EngineError(error)
        }
    }

    /// Blocking reads from the pipe, off the main actor.
    @concurrent
    private nonisolated static func read(_ pipe: SendableHandle, into folder: URL) async throws {
        defer { try? pipe.handle.close() }
        try TreeStream.read(from: pipe.handle.fileDescriptor, into: folder)
    }

    func discard(_ output: Output) {
        discard(operation: output.operationID)
    }

    func discard(operation id: String) {
        connection.map(XPCConnection.init)?.proxy?.discard(operation: id)
    }

    /// The files an archive is made of: every part of a split one, in order, readable. Asks for the
    /// folder when the parts can't be read without it.
    /// `ask` gets access to the folder they're in.
    static func parts(of archive: URL, ask: AskForParts? = askForParts) async throws(EngineError) -> [URL] {
        // First of all: no folder has to be asked for to find that out.
        try await ArchiveFile.check(archive)
        if let set = try await linkedSet(of: archive, ask: ask) { return set.urls }
        guard SplitArchive.baseName(archive.lastPathComponent) != nil else { return [archive] }
        let folder = archive.deletingLastPathComponent()
        do {
            _ = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch {
            guard let ask else { throw otherPartsOutOfReach }
            guard await ask(folder) else { throw EngineError(.cancelled) }
        }
        do {
            let parts = try SplitArchive.parts(for: archive)
            if let ask, parts.contains(where: { !FileManager.default.isReadableFile(atPath: $0.path) }) {
                guard await ask(folder) else { throw EngineError(.cancelled) }
            }
            return parts
        } catch { throw EngineError(error) }
    }

    typealias AskForParts = (URL) async -> Bool

    /// Quick Look is given the one file and has nobody to ask for the folder.
    #if STOW_NO_ZSTD
    static let askForParts: AskForParts? = nil
    #else
    static let askForParts: AskForParts? = { await FolderAccess.shared.readableParts(in: $0) }
    #endif

    private static var otherPartsOutOfReach: EngineError {
        EngineError(.missingVolume, String(localized: "Stow can’t read the archive’s other parts from here."))
    }

    /// The set of parts that can't be joined which `archive` is one of (#502), with the folder asked
    /// for like the above. Nil for any other archive.
    private static func linkedSet(of archive: URL, ask: AskForParts? = askForParts) async throws(EngineError) -> LinkedSet? {
        do {
            do {
                return try await LinkedSet.find(archive)
            } catch LinkedSet.Problem.noAccess {
                guard let ask else { throw LinkedSet.Problem.noAccess }
                guard await ask(archive.deletingLastPathComponent()) else { throw EngineError(.cancelled) }
                return try await LinkedSet.find(archive)
            }
        } catch LinkedSet.Problem.noAccess {
            throw otherPartsOutOfReach
        } catch { throw EngineError(error) }
    }

    /// An archive as the engine gets it.
    private struct Source {
        let file: SendableHandle
        /// What 7-Zip goes by: the name on disk, except where 7-Zip looks for the other parts by another.
        let name: String
        /// Parts that go ahead of `file` (`send`): every other one of a split archive, numbered or not.
        var others: [LinkedSet.Member] = []

        /// Numbered parts whose sizes say that the last one is there: what's wrong is damage then.
        var hasEveryPart = false

        var parts: Int? { others.isEmpty ? nil : others.count }
    }

    private static func open(_ archive: URL) async throws(EngineError) -> Source {
        try await ArchiveFile.check(archive)
        if let set = try await linkedSet(of: archive) {
            return Source(file: SendableHandle(try await openPart(set.main.url)), name: set.main.name, others: set.others)
        }
        if let whole = SplitArchive.baseName(archive.lastPathComponent) {
            // Numbered parts go as they are: 7-Zip reads them as one file. A single one is the whole archive.
            let parts = try await parts(of: archive)
            guard let first = parts.first else { throw EngineError(.missingVolume) }
            return Source(file: SendableHandle(try await openPart(first)), name: parts.count == 1 ? whole : first.lastPathComponent,
                          others: parts.dropFirst().map { .init(url: $0, name: $0.lastPathComponent) },
                          hasEveryPart: SplitArchive.hasEveryPart(parts.map { SevenZip.Prepared.size(atPath: $0.path) }))
        }
        do { return Source(file: SendableHandle(try FileHandle(forReadingFrom: archive)), name: archive.lastPathComponent) }
        catch CocoaError.fileWriteNoPermission, CocoaError.fileReadNoPermission {
            // macOS words it as a file that can't be saved, and Stow then blamed the folder it was extracting to.
            throw .unreadable(archive.lastPathComponent)
        } catch { throw EngineError(.failed, error.localizedDescription) }
    }

    /// Why reading `archive` failed. After a cancellation it's that, whatever the engine says: one that
    /// overtakes the request has the engine drop what was sent ahead, and it misses that then.
    private static func explained(_ error: any Error, for archive: URL, _ source: Source) -> EngineError {
        if Task.isCancelled { return EngineError(.cancelled) }
        return SplitArchive.recover(EngineError(error), name: archive.lastPathComponent, hasEveryPart: source.hasEveryPart)
    }

    /// Sends the engine what the operation that follows reads besides `source.file`: the other parts, one
    /// after another, and clones of everything (`remove` them when it's done). `name` is what the file will
    /// be sent as. Whatever stops it, the engine is told to drop what it has.
    private func send(_ source: Source, as name: String? = nil, operation id: String,
                      on connection: XPCConnection) async throws(EngineError) -> ArchiveClones {
        let clones = ArchiveClones()
        do {
            // On a disk that can't clone, or another one, the engine copies them all.
            var isCloned = await Self.clone(source.file, named: name ?? source.name, to: clones)
            for part in source.others {
                try Task.checkCancellation()
                let file = SendableHandle(try await Self.openPart(part.url))
                defer { try? file.handle.close() }
                if isCloned { isCloned = await Self.clone(file, named: part.name, to: clones) }
                try await send(id, on: connection) { proxy, reply in
                    proxy.addPart(file.handle, named: part.name, operation: id, reply: reply)
                }
            }
            if isCloned, let folder = await Self.bookmark(for: clones) {
                do { try await send(id, on: connection) { $0.addClones(in: folder, operation: id, reply: $1) } }
                catch let error where EngineError(error).failure != .connectionLost {} // It copies them instead.
            }
            if !source.others.isEmpty { try Task.checkCancellation() }
            return clones
        } catch {
            connection.proxy?.discard(operation: id)
            throw error is CancellationError ? EngineError(.cancelled) : EngineError(error)
        }
    }

    /// One message ahead of operation `id`.
    private func send(_ id: String, on connection: XPCConnection,
                      _ message: @escaping @Sendable (EngineXPCProtocol, @escaping @Sendable (NSError?) -> Void) -> Void) async throws {
        let _: Bool = try await withTaskCancellationHandler {
            try await Self.call(on: connection) { (proxy, once: ResumeOnce<Bool>) in
                message(proxy) { error in
                    if let error { once.resume(throwing: EngineError(error)) } else { once.resume(returning: true) }
                }
                // The request must precede cancel even when already cancelled at entry.
                if Task.isCancelled { proxy.cancel(operation: id) }
            }
        } onCancel: { connection.proxy?.cancel(operation: id) }
    }

    @concurrent
    private nonisolated static func clone(_ file: SendableHandle, named name: String, to clones: ArchiveClones) async -> Bool {
        clones.add(file.handle, named: name)
    }

    @concurrent
    private nonisolated static func bookmark(for clones: ArchiveClones) async -> Data? { clones.bookmark }

    @concurrent
    private nonisolated static func bookmark(for folder: URL) async -> Data? { try? SharedFolder.bookmark(for: folder) }

    /// Off the main actor: a part that's still in the cloud comes down first.
    @concurrent
    private nonisolated static func openPart(_ part: URL) async throws(EngineError) -> FileHandle {
        try SplitArchive.openPart(part)
    }

    private nonisolated static func resume(_ once: ResumeOnce<Data>, _ data: Data?, _ error: NSError?) {
        if let data {
            once.resume(returning: data)
        } else {
            once.resume(throwing: error.map(EngineError.init) ?? EngineError(.failed))
        }
    }

    // MARK: - Connection

    /// Lets `StowEngine.xpc` go while Stow is idle (#441): with no connection left, the engine exits
    /// (`IdleExit`), and the next request starts it again. Results waiting in the engine belong to
    /// work that keeps Stow busy, so an idle Stow has none; a request under way keeps the connection.
    func releaseIdleConnection() {
        guard calls == 0 else { return }
        dropConnection()
    }

    private func dropConnection() {
        guard let connection else { return }
        self.connection = nil
        isVerified = false
        generation += 1
        connection.invalidate()
    }

    private func verifiedConnection() async throws(EngineError) -> NSXPCConnection {
        let first = connect()
        do {
            try await handshake(on: first)
            return first
        } catch where error.failure == .engineMissing {
            // An engine exiting idle turns a new connection away; launchd starts another for the next.
            // A request turned away at the same moment may have made that one already: it stays.
            if connection === first { dropConnection() }
            let next = connect()
            try await handshake(on: next)
            return next
        }
    }

    private func handshake(on connection: NSXPCConnection) async throws(EngineError) {
        guard !isVerified || connection !== self.connection else { return }
        let version: Int
        do {
            version = try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce(continuation)
                let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                    once.resume(throwing: EngineError(.engineMissing, error.localizedDescription))
                } as? EngineXPCProtocol
                proxy?.handshake(clientVersion: EngineContract.version) { once.resume(returning: $0) }
            }
        } catch {
            throw EngineError(error)
        }
        guard version == EngineContract.version else { throw EngineError(.incompatibleVersion) }
        if connection === self.connection { isVerified = true }
    }

    private func connect() -> NSXPCConnection {
        if let connection { return connection }
        generation += 1
        let current = generation
        let connection = NSXPCConnection(serviceName: EngineHost.serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: EngineXPCProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: EngineClientXPCProtocol.self)
        connection.exportedObject = progress
        // Interrupted: the engine crashed or was killed; launchd relaunches it on the next message.
        connection.interruptionHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.isVerified = false
            }
        }
        connection.invalidationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.connection = nil
                self.isVerified = false
            }
        }
        connection.resume()
        self.connection = connection
        return connection
    }

    private nonisolated static func call<T: Sendable>(on connection: XPCConnection,
                                                     _ send: (EngineXPCProtocol, ResumeOnce<T>) -> Void)
        async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            let proxy = connection.base.remoteObjectProxyWithErrorHandler { _ in
                once.resume(throwing: EngineError(.connectionLost))
            }
            guard let proxy = proxy as? EngineXPCProtocol else {
                once.resume(throwing: EngineError(.engineMissing))
                return
            }
            send(proxy, once)
        }
    }

    // Off the main actor: the names of a very large archive take seconds.
    @concurrent
    private nonisolated static func encode(_ value: some Encodable & Sendable) async throws(EngineError) -> Data {
        do { return try JSONEncoder.engine.encode(value) } catch { throw EngineError(.failed, error.localizedDescription) }
    }

    @concurrent
    private nonisolated static func decode<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws(EngineError) -> T {
        do { return try JSONDecoder.engine.decode(type, from: data) } catch { throw EngineError(.incompatibleVersion) }
    }
}

/// NSXPCConnection is thread-safe but not annotated Sendable.
private nonisolated struct XPCConnection: @unchecked Sendable {
    let base: NSXPCConnection
    init(_ base: NSXPCConnection) { self.base = base }

    var proxy: EngineXPCProtocol? { base.remoteObjectProxy as? EngineXPCProtocol }
}

/// File handles are safe to pass between threads; the Objective-C type isn't annotated.
private nonisolated struct SendableHandle: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

/// Receives the engine's progress callbacks (on an XPC queue) and forwards them per operation.
private nonisolated final class ProgressRouter: NSObject, EngineClientXPCProtocol, Sendable {
    private let lists = Mutex<[String: @Sendable ([ListedEntry]) -> Void]>([:])

    func registerList(_ id: String, _ handler: @escaping @Sendable ([ListedEntry]) -> Void) {
        lists.withLock { $0[id] = handler }
    }

    func removeList(_ id: String) { _ = lists.withLock { $0.removeValue(forKey: id) } }

    func operation(_ id: String, didListChunk data: Data) {
        guard let entries = PackedEntries.entries(in: data) else { return }
        lists.withLock { $0[id] }?(entries)
    }

    private let handlers = Mutex<[String: @Sendable (Double) -> Void]>([:])

    func register(_ id: String, _ handler: @escaping @Sendable (Double) -> Void) {
        handlers.withLock { $0[id] = handler }
    }

    func remove(_ id: String) {
        _ = handlers.withLock { $0.removeValue(forKey: id) }
    }

    func operation(_ id: String, didProgress fraction: Double) {
        handlers.withLock { $0[id] }?(fraction)
    }
}

/// XPC can report a connection error after (or instead of) a reply; resume exactly once.
private nonisolated final class ResumeOnce<T: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<T, any Error>?>

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.continuation = Mutex(continuation)
    }

    func resume(returning value: T) {
        continuation.withLock { $0.take() }?.resume(returning: value)
    }

    func resume(throwing error: any Error) {
        continuation.withLock { $0.take() }?.resume(throwing: error)
    }
}
