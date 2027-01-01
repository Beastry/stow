import Foundation
import os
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
        let step = ExtractionSteps.list()
        defer { step.end() }
        let id = UUID().uuidString
        let source = try await Self.source(of: archive)
        // One part of a split archive is never the whole of it, however intact its files are.
        let isPart = SplitArchive.baseName(archive.lastPathComponent) != nil
        let recovering = recovering && !isPart && source.files.count == 1
        let sent = SentEntries()
        progress.registerList(id) { entries in
            sent.add(entries)
            onChunk(entries)
        }
        defer { progress.removeList(id) }
        let clones = ArchiveClones()
        defer { clones.remove() }
        let reply = try await ask(id, about: source, as: name, clones) { files in
            ListRequest(operationID: id, files: files, password: password, recovering: recovering, isPart: isPart)
        } send: { $0.listArchive($1, request: $2, reply: $3) }
        var listing = try await Self.decode(ArchiveListing.self, from: reply)
        if Task.isCancelled { throw EngineError(.cancelled) }
        if let count = listing.sentAhead {
            listing.entries = try await sent.all(count).joinedOnce()
            listing.sentAhead = nil
        }
        Self.note(listing.route, [clones.problem])
        return listing
    }

    /// An extraction waiting inside the engine: `receive` it, then `discard` it.
    struct Output: Sendable {
        let operationID: String
        let report: ExtractReport
        /// It's in the folder that was asked for, and nothing waits.
        var isInPlace: Bool { report.route?.isInPlace == true }
    }

    /// Extracts (and audits) inside the engine. Cancelling the task stops 7-Zip. `recovery` is the
    /// listing's, for a damaged ZIP or RAR that was opened with one. `names` are `ArchiveSource.names`; whether
    /// the files got them is in the report (`LegacyNames.repair`). Into `folder`, which is empty, if the engine
    /// can get there (`Output.isInPlace`). `detour`: why there is no such folder, where there should be one.
    func extract(_ archive: URL, paths: [String], password: String? = nil, recovery: ArchiveRecovery? = nil,
                 names: [ZipNames.Name] = [], hasRepeats: Bool = false,
                 excludeMacHelperFiles: Bool = true,
                 preservedHelperPaths: [String] = [], restoreMacMetadata: Bool = false, into folder: URL? = nil,
                 detour: String? = nil, onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Output {
        calls += 1
        defer { calls -= 1 }
        let id = UUID().uuidString
        let source = try await Self.source(of: archive)
        progress.register(id, onProgress)
        defer { progress.remove(id) }
        var destination: Data?, detour = detour
        let wantsInPlace = folder != nil || detour != nil
        if let folder {
            do { destination = try await Self.bookmark(for: folder) } catch { detour = "bookmark of the destination: " + SharedFolder.problem(error) }
        }
        let clones = ArchiveClones()
        defer { clones.remove() }
        let reply = try await ask(id, about: source, clones) { files in
            ExtractRequest(operationID: id, files: files, paths: paths, password: password,
                           excludeMacHelperFiles: excludeMacHelperFiles,
                           preservedHelperPaths: preservedHelperPaths,
                           restoreMacMetadata: restoreMacMetadata,
                           leavingOut: recovery?.leftOut, names: names.isEmpty ? nil : names,
                           hasRepeats: hasRepeats ? true : nil, destination: destination)
        } send: { $0.extract($1, request: $2, reply: $3) }
        if Task.isCancelled {
            discard(operation: id)
            throw EngineError(.cancelled)
        }
        let report = try await Self.decode(ExtractReport.self, from: reply)
        Self.note(report.route, wantsInPlace: wantsInPlace, [clones.problem, detour])
        return Output(operationID: id, report: report)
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
        let source = try await Self.source(of: archive)
        guard source.files.count == 1 else { throw EngineError(.failed, String(localized: "This archive format cannot be edited.")) }
        let file = try await Self.open(source.files[0].url, isPart: source.isPart)
        defer { try? file.handle.close() }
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
                    proxy.edit(file.handle, named: source.files[0].name, tree: reading.handle, request: payload) { data, error in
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
    private nonisolated static func write(_ items: [TreeStream.Item], to pipe: SendableHandle, attributes: Bool,
                                          onSent: @escaping @Sendable (Int64) -> Void) async throws {
        let stopped = CancelFlag()
        try await withTaskCancellationHandler {
            try await onThreadOfItsOwn {
                defer { try? pipe.handle.close() }
                try TreeStream.write(items, to: pipe.handle.fileDescriptor, attributes: attributes,
                                     isCancelled: { stopped.isSet }, onBytes: onSent)
            }
        } onCancel: { stopped.set() }
    }

    /// For what waits at a pipe. Swift has one thread for each core, for everything. A reader is done only once Stow has
    /// closed its own end, after the engine's answer, and that takes one of them: with a reader on each (ten windows
    /// that got a picture out of their archives), none was left for it, and nothing in Stow went on.
    private nonisolated static func onThreadOfItsOwn(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
        }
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
        let source = try await Self.source(of: archive)
        progress.register(id, onProgress)
        defer { progress.remove(id) }
        let clones = ArchiveClones()
        defer { clones.remove() }
        let reply = try await ask(id, about: source, clones) { files in
            ExtractRequest(operationID: id, files: files, password: password, testOnly: true)
        } send: { $0.extract($1, request: $2, reply: $3) }
        if Task.isCancelled { throw EngineError(.cancelled) }
        let report = try await Self.decode(ExtractReport.self, from: reply)
        Self.note(report.route, [clones.problem])
        guard let integrity = report.integrity else { throw EngineError(.failed) }
        return integrity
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
    private nonisolated static func read(_ pipe: SendableHandle, into folder: URL) async throws {
        try await onThreadOfItsOwn {
            defer { try? pipe.handle.close() }
            try TreeStream.read(from: pipe.handle.fileDescriptor, into: folder)
        }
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

    /// The files an archive is made of.
    private struct Source {
        /// Every part of a split one, the one 7-Zip opens first at the front. The names are what 7-Zip goes by: those
        /// on disk, except where it looks for the other parts by another.
        let files: [LinkedSet.Member]
        /// Found as a part, also when it's the only one.
        var isPart = true
        /// Numbered parts whose sizes say that the last one is there: what's wrong is damage then.
        var hasEveryPart = false
        let name: String
    }

    private static func source(of archive: URL) async throws(EngineError) -> Source {
        try await ArchiveFile.check(archive)
        let name = archive.lastPathComponent
        if let set = try await linkedSet(of: archive) { return Source(files: [set.main] + set.others, name: name) }
        guard let whole = SplitArchive.baseName(name) else {
            return Source(files: [.init(url: archive, name: name)], isPart: false, name: name)
        }
        // Numbered parts go as they are: 7-Zip reads them as one file. A single one is the whole archive.
        let parts = try await parts(of: archive)
        guard !parts.isEmpty else { throw EngineError(.missingVolume) }
        return Source(files: parts.map { .init(url: $0, name: parts.count == 1 ? whole : $0.lastPathComponent) },
                      hasEveryPart: SplitArchive.hasEveryPart(parts.map { SevenZip.Prepared.size(atPath: $0.path) }), name: name)
    }

    /// Where a cancellation can come while an archive is sent. For tests, which cancel at each.
    enum Step: Sendable, Equatable {
        case opening(part: Int), sending(operation: String), sent(operation: String)
    }
    @TaskLocal nonisolated static var onStep: (@Sendable (Step) -> Void)?

    /// Opens every file of an archive, clones them, and sends them with the request: one message, so the engine
    /// either has all of it or has never heard of it. Gives the reply.
    private func ask(_ id: String, about source: Source, as name: String? = nil, _ clones: ArchiveClones,
                     request: (SentFiles) -> some Encodable & Sendable,
                     send: @escaping (EngineXPCProtocol, [FileHandle], Data, @escaping @Sendable (Data?, NSError?) -> Void) -> Void)
        async throws(EngineError) -> Data {
        do {
            let names = name.map { [$0] + source.files.dropFirst().map(\.name) } ?? source.files.map(\.name)
            let files = try await Self.open(source.files.map(\.url), isPart: source.isPart, cloning: names, to: clones)
            defer { files.forEach { try? $0.handle.close() } }
            let request = try await Self.encode(request(SentFiles(names: names, clones: await Self.bookmark(for: clones))))
            let connection = XPCConnection(try await verifiedConnection())
            return try await withTaskCancellationHandler {
                try await Self.call(on: connection) { proxy, once in
                    Self.onStep?(.sending(operation: id))
                    send(proxy, files.map(\.handle), request) { data, error in Self.resume(once, data, error) }
                    Self.onStep?(.sent(operation: id))
                    // The request must precede cancel even when already cancelled at entry.
                    if Task.isCancelled { proxy.cancel(operation: id) }
                    // The message has them now. A set can be hundreds of files, and an extraction can take an hour.
                    files.forEach { try? $0.handle.close() }
                }
            } onCancel: { connection.proxy?.cancel(operation: id) }
        } catch {
            // After Stop, nobody asks what else went wrong meanwhile: a part that's gone, a disk that was ejected. The
            // engine answers the same without this, and its tests ask it directly.
            if Task.isCancelled { throw EngineError(.cancelled) }
            throw SplitArchive.recover(EngineError(error), name: source.name, hasEveryPart: source.hasEveryPart)
        }
    }

    /// Off the main actor: a file that's still in the cloud comes down first.
    @concurrent
    private nonisolated static func open(_ files: [URL], isPart: Bool, cloning names: [String],
                                         to clones: ArchiveClones) async throws(EngineError) -> [SendableHandle] {
        if files.count > 1 { _ = SevenZip.Prepared.moreOpenFiles }
        var opened: [SendableHandle] = []
        for (index, (file, name)) in zip(files, names).enumerated() {
            if Task.isCancelled { throw EngineError(.cancelled) }
            onStep?(.opening(part: index))
            let handle = try await open(file, isPart: isPart)
            // On a disk that can't clone, or another one, the engine copies them all.
            if clones.problem == nil { _ = clones.add(handle.handle, named: name) }
            opened.append(handle)
        }
        if Task.isCancelled { throw EngineError(.cancelled) }
        return opened
    }

    @concurrent
    private nonisolated static func open(_ file: URL, isPart: Bool) async throws(EngineError) -> SendableHandle {
        if isPart { return SendableHandle(try SplitArchive.openPart(file)) }
        do { return SendableHandle(try FileHandle(forReadingFrom: file)) }
        catch CocoaError.fileWriteNoPermission, CocoaError.fileReadNoPermission {
            // macOS words it as a file that can't be saved, and Stow then blamed the folder it was extracting to.
            throw .unreadable(file.lastPathComponent)
        } catch { throw EngineError(.failed, error.localizedDescription) }
    }

    @concurrent
    private nonisolated static func bookmark(for clones: ArchiveClones) async -> Data? { clones.bookmark }

    @concurrent
    private nonisolated static func bookmark(for folder: URL) async throws -> Data { try SharedFolder.bookmark(for: folder) }

    private nonisolated static let log = Logger(subsystem: "app.stow.Stow", category: "engine")

    /// Leaves a line in macOS's log when the engine took a slower way than it might have: the files are right either
    /// way, so nothing else shows it. 0.1.23 copied every archive in full, and nobody noticed.
    private nonisolated static func note(_ route: EngineRoute?, wantsInPlace: Bool = false, _ problems: [String?]) {
        guard let line = route.flatMap({ detour($0, wantsInPlace: wantsInPlace, problems.compactMap(\.self)) }) else { return }
        log.notice("\(line, privacy: .public)")
    }

    /// Without names of files and paths.
    nonisolated static func detour(_ route: EngineRoute, wantsInPlace: Bool, _ problems: [String]) -> String? {
        var ways: [String] = []
        if !route.readsClones { ways.append("copied the archive to read it") }
        if wantsInPlace, !route.isInPlace { ways.append("wrote the files twice") }
        guard !ways.isEmpty else { return nil }
        return "Took a slower way: \(ways.joined(separator: ", ")) (\((problems + route.reasons).joined(separator: "; ")))"
    }

    private nonisolated static func resume(_ once: ResumeOnce<Data>, _ data: Data?, _ error: NSError?) {
        if let data {
            once.resume(returning: data)
        } else {
            once.resume(throwing: error.map(EngineError.init) ?? EngineError(.failed))
        }
    }

    /// Opens `file` in Stow.app, for the Quick Look preview (`EngineXPCProtocol.openInStow`).
    func openInStow(_ file: URL) async throws(EngineError) {
        calls += 1
        defer { calls -= 1 }
        let bookmark: Data
        // Quick Look let the preview read the file. The bookmark passes that on.
        do { bookmark = try SharedFolder.bookmark(for: file) } catch { throw EngineError(.failed, error.localizedDescription) }
        let connection = XPCConnection(try await verifiedConnection())
        do {
            let _: Void = try await Self.call(on: connection) { proxy, once in
                proxy.openInStow(bookmark) { error in
                    if let error { once.resume(throwing: error) } else { once.resume(returning: ()) }
                }
            }
        } catch {
            throw EngineError(error)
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
        connection.remoteObjectInterface = EngineContract.interface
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

/// A listing's entries, which come in messages of their own, ahead of the reply that says how many there are. The
/// reply can overtake the last of them: on a busy Mac it did for one archive in 1,000, and up to 0.1.27 Stow then said
/// that its engine had stopped.
nonisolated final class SentEntries: Sendable {
    private let arrived = Mutex((chunks: [[ListedEntry]](), count: 0))

    func add(_ entries: [ListedEntry]) {
        arrived.withLock {
            $0.chunks.append(entries)
            $0.count += entries.count
        }
    }

    /// All of them. They were sent before the reply was, so they're here in a moment. `patience` is how long nothing
    /// may come before they count as lost.
    func all(_ count: Int, patience: Duration = .seconds(20)) async throws(EngineError) -> [[ListedEntry]] {
        var seen = -1, last = ContinuousClock.now
        while true {
            let (chunks, now) = arrived.withLock { ($0.chunks, $0.count) }
            if now == count { return chunks }
            if now != seen { (seen, last) = (now, .now) }
            guard now < count, ContinuousClock.now - last < patience else { throw EngineError(.connectionLost) }
            do { try await Task.sleep(for: .milliseconds(2)) } catch { throw EngineError(.cancelled) }
        }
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
