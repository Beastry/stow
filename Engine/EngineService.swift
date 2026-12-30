import CoreServices
import Foundation
import Synchronization

/// Serves one connection from Stow. Every byte of archive data is parsed here (by `7zz`, a child
/// process that inherits this sandbox), never in the app. Archives arrive as open descriptors. This process
/// can write to its own container, where extractions land until they're streamed to Stow, and to a
/// folder that Stow lets it into for one operation. Nothing is kept for a request that hasn't come yet.
final class EngineService: NSObject, EngineXPCProtocol, Sendable {
    private let client: ClientProxy
    private let running = Mutex<[String: Task<Void, Never>]>([:])
    private let outputs = Mutex<[String: URL]>([:])

    init(connection: NSXPCConnection) {
        client = ClientProxy(connection.remoteObjectProxy as? EngineClientXPCProtocol)
    }

    private static let staging = Result { try StagingFolder(named: "StowEngineStaging") }

    /// Initialize once. Errors propagate through operation replies. An engine that was killed can leave
    /// 100,000 files to clear away first: whoever needs the folder waits for that, a listing doesn't.
    static func prepareStaging() { DispatchQueue.global(qos: .userInitiated).async { _ = staging } }

    /// Removes every output this connection still holds (the app went away).
    func invalidate() {
        let urls = outputs.withLock { outputs in
            defer { outputs.removeAll() }
            return Array(outputs.values)
        }
        running.withLock { $0.values.forEach { $0.cancel() } }
        urls.forEach { Self.remove($0) }
    }

    func handshake(clientVersion: Int, reply: @escaping @Sendable (Int) -> Void) {
        reply(EngineContract.version)
    }

    /// The files a request came with, and what is found out about using them.
    private final class Received: Sendable {
        let parts: [ArchiveInput.Part]
        private let clones: SharedFolder?
        private let taken = Mutex(EngineRoute())

        init(_ files: [SendableHandle], _ sent: SentFiles) throws(EngineError) {
            guard !files.isEmpty, files.count == sent.names.count else { throw EngineError(.failed) }
            // Past the number of files a process may have open, they arrive closed, and nothing else says so.
            guard files.allSatisfy({ $0.handle.fileDescriptor >= 0 }) else { throw EngineError(errno: EMFILE) }
            parts = zip(files, sent.names).map { .init(handle: $0.handle, name: $1) }
            do { clones = try sent.clones.map(SharedFolder.init) } catch {
                clones = nil
                taken.withLock { $0.reasons.append("clones: " + SharedFolder.problem(error)) }
            }
        }

        /// What 7-Zip is given. Clones that are no use are no failure: the files can be copied.
        var input: ArchiveInput {
            .parts(parts, clones: clones) { reason in
                self.taken.withLock { route in
                    route.readsClones = false
                    if !route.reasons.contains(reason) { route.reasons.append(reason) }
                }
            }
        }

        /// The folder an extraction is to go into. Nil when it has to be streamed.
        func destination(_ bookmark: Data?) -> SharedFolder? {
            guard let bookmark else { return nil }
            var folder: SharedFolder?, problem: String?
            do { folder = try SharedFolder(bookmark: bookmark) } catch { problem = SharedFolder.problem(error) }
            if let found = folder, !found.isEmpty { (folder, problem) = (nil, "not an empty folder") }
            taken.withLock { route in
                route.isInPlace = folder != nil
                if let problem { route.reasons.append("destination: " + problem) }
            }
            return folder
        }

        var route: EngineRoute { taken.withLock { $0 } }
    }

    func listArchive(_ files: [FileHandle], request: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let files = files.map(SendableHandle.init)
        let decoded: ListRequest
        do { decoded = try Self.decode(ListRequest.self, from: request) }
        catch {
            files.forEach { try? $0.handle.close() }
            reply(nil, EngineError(error).nsError)
            return
        }
        let id = decoded.operationID
        let client = client
        running.withLock { running in
            running[id] = Task {
                defer {
                    files.forEach { try? $0.handle.close() }
                    _ = self.running.withLock { $0.removeValue(forKey: id) }
                }
                do {
                    let received = try Received(files, decoded.files)
                    let sent = Mutex(EntryTally())
                    var listing = try await Self.sevenZip().list(received.input, password: decoded.password,
                                                                 recovering: decoded.recovering == true,
                                                                 isPart: decoded.isPart == true) { entries in
                        sent.withLock { $0.add(entries) }
                        client.listChunk(id, entries)
                    }
                    try Task.checkCancellation()
                    if sent.withLock({ $0 == EntryTally(listing.entries) }) {
                        listing.sentAhead = listing.entries.count
                        listing.entries = []
                    }
                    listing.route = received.route
                    reply(try JSONEncoder.engine.encode(listing), nil)
                } catch {
                    reply(nil, Self.failure(error).onWorkingDisk.nsError)
                }
            }
        }
    }

    func extract(_ files: [FileHandle], request payload: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let files = files.map(SendableHandle.init)
        let request: ExtractRequest
        do {
            request = try Self.decode(ExtractRequest.self, from: payload)
        } catch {
            files.forEach { try? $0.handle.close() }
            reply(nil, EngineError(error).nsError)
            return
        }
        let id = request.operationID
        let client = client
        running.withLock { running in
            running[id] = Task {
                defer {
                    files.forEach { try? $0.handle.close() }
                    _ = self.running.withLock { $0.removeValue(forKey: id) }
                }
                var destination: SharedFolder?
                do {
                    let received = try Received(files, request.files)
                    if request.testOnly {
                        let type = received.parts[0].name.lowercased().hasSuffix(".dmg") ? "dmg" : nil
                        let integrity = try await Self.sevenZip().test(received.input, type: type,
                                                                       password: request.password) {
                            client.progress(id, $0)
                        }
                        try Task.checkCancellation()
                        reply(try JSONEncoder.engine.encode(ExtractReport(integrity: integrity, route: received.route)), nil)
                        return
                    }
                    destination = received.destination(request.destination)
                    let output: URL
                    if let destination { output = destination.url } else {
                        output = try Self.staging.get().directory
                            .appending(path: "Extract-" + UUID().uuidString, directoryHint: .isDirectory)
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                        outputs.withLock { $0[id] = output }
                    }
                    let unpacking = ExtractionSteps.unpack()
                    let extracted = try await Self.sevenZip().extract(
                        received.input, into: output, paths: request.paths,
                        leavingOut: request.leavingOut, names: request.names ?? [], hasRepeats: request.hasRepeats == true,
                        password: request.password
                    ) { fraction in
                        client.progress(id, fraction)
                    }
                    unpacking.end()
                    try Task.checkCancellation()
                    let checking = ExtractionSteps.engineCheck()
                    PathContainment.renameLineBreaks(in: output)
                    var helpers = request.preservedHelperPaths ?? []
                    if extracted.hasShownNames, !helpers.isEmpty {
                        let shown = Dictionary((request.names ?? []).map { ($0.stored, $0.listed) }) { first, _ in first }
                        helpers = helpers.map { shown[$0] ?? $0 }
                    }
                    let metadata = request.restoreMacMetadata ? AppleDouble.collect(in: output, preserving: helpers) : [:]
                    if request.excludeMacHelperFiles { MacHelperFiles.remove(in: output, preserving: helpers, hasAppleDoubles: request.restoreMacMetadata) }
                    let audit = try PathContainment.audit(staging: output, separatesHardLinks: destination != nil)
                    let report = ExtractReport(removedLinks: extracted.refusedLinks + audit.removedLinks,
                                               removedItems: audit.removedItems, unwritableItems: extracted.unwritable,
                                               macMetadata: metadata, isRecovered: request.leavingOut != nil || extracted.lacksEnd,
                                               lacksEnd: extracted.lacksEnd ? true : nil,
                                               hasShownNames: extracted.hasShownNames, route: received.route)
                    checking.end()
                    try Task.checkCancellation()
                    reply(try JSONEncoder.engine.encode(report), nil)
                } catch {
                    self.discard(operation: id)
                    let error = Self.failure(error)
                    reply(nil, (destination != nil ? error : error.onWorkingDisk).nsError)
                }
                withExtendedLifetime(destination) {}
            }
        }
    }

    /// What the running operation says stopped it. Once it's cancelled, that's what did, whatever broke off.
    private static func failure(_ error: any Error) -> EngineError {
        Task.isCancelled ? EngineError(.cancelled) : EngineError(error)
    }

    func create(from tree: FileHandle, request payload: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let request: CreateRequest
        do {
            request = try Self.decode(CreateRequest.self, from: payload)
        } catch {
            try? tree.close()
            reply(nil, EngineError(error).nsError)
            return
        }
        let tree = SendableHandle(tree)
        let id = request.operationID
        let client = client
        running.withLock { running in
            running[id] = Task {
                defer {
                    _ = self.running.withLock { $0.removeValue(forKey: id) }
                }
                do {
                    let base = try Self.staging.get().directory
                    let output = base.appending(path: "Pack-" + UUID().uuidString, directoryHint: .isDirectory)
                    let scratch = base.appending(path: "PackIn-" + UUID().uuidString, directoryHint: .isDirectory)
                    defer { Self.remove(scratch) }
                    let input = scratch.appending(path: "Files", directoryHint: .isDirectory)
                    let work = scratch.appending(path: "Work", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                    outputs.withLock { $0[id] = output }
                    for folder in [input, work] {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    }
                    try await Self.receive(tree, into: input)
                    try Task.checkCancellation()
                    let report = try await Self.sevenZip().create(request, from: input, into: output, work: work) {
                        client.progress(id, $0)
                    }
                    try Task.checkCancellation()
                    reply(try JSONEncoder.engine.encode(report), nil)
                } catch {
                    self.discard(operation: id)
                    let error = error is CancellationError || Task.isCancelled ? EngineError(.cancelled) : EngineError(error)
                    reply(nil, error.onWorkingDisk.nsError)
                }
            }
        }
    }

    func edit(_ archive: FileHandle, named name: String, tree: FileHandle?, request payload: Data,
              reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let request: EditRequest
        do { request = try Self.decode(EditRequest.self, from: payload) }
        catch {
            try? tree?.close()
            reply(nil, EngineError(error).nsError)
            return
        }
        let archive = SendableHandle(archive)
        let tree = tree.map(SendableHandle.init)
        let id = request.operationID
        let client = client
        running.withLock { running in
            running[id] = Task {
                do {
                    let output = try Self.staging.get().directory
                        .appending(path: "edit-" + UUID().uuidString, directoryHint: .isDirectory)
                    let manager = FileManager.default
                    try manager.createDirectory(at: output, withIntermediateDirectories: false)
                    outputs.withLock { $0[id] = output }
                    let input = output.appending(path: "input")
                    let staged = output.appending(path: "tree")
                    for folder in [input, staged] {
                        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                    }
                    let work = output.appending(path: "work." + request.format.fileExtension)
                    try await Self.copy(archive, to: work)
                    if let tree { try await Self.receive(tree, into: input) }
                    let sevenZip = try Self.sevenZip()
                    var encryptedHeaders = false
                    let listing: ArchiveListing
                    do { listing = try await sevenZip.list(work) }
                    catch let error where EngineError(error).failure == .passwordRequired {
                        guard request.password != nil else { throw error }
                        encryptedHeaders = true
                        listing = try await sevenZip.list(work, password: request.password)
                    }
                    guard EditableFormat(listing: listing, fileName: name) == request.format else {
                        throw EngineError(.failed, String(localized: "This archive format cannot be edited."))
                    }
                    if listing.entries.contains(where: \.isEncrypted), request.password == nil {
                        throw EngineError(.passwordRequired)
                    }
                    // Validate passwords before deletion: deleting every encrypted entry must not
                    // make an incorrect password appear to work at the final verification step.
                    if encryptedHeaders || listing.entries.contains(where: \.isEncrypted) {
                        try await sevenZip.test(.file(work), password: request.password) { _ in }
                    }
                    let sourceEntries = try Self.stagedEntries(in: input)
                    let steps = try EditPlan.steps(for: request.operations, listing: listing, format: request.format, sources: sourceEntries)
                    if request.format == .zip, request.encryptNewItems, let password = request.password,
                       !SevenZip.canLockZIP(with: password), steps.contains(where: { !$0.sources.isEmpty }) {
                        throw EngineError(.failed, String(localized: "Stow can’t add files with this archive’s password. In a ZIP it can use up to 99 letters, numbers and symbols, without accents or other scripts."))
                    }
                    let inputRoot = PathContainment.resolvedPath(input.path)
                    for source in steps.flatMap(\.sources) {
                        let from = input.appending(path: source.item)
                        let to = staged.appending(path: source.path)
                        if source.requiresRegularFile {
                            var info = stat()
                            guard lstat(from.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                                throw EngineError(.failed, String(localized: "Only an existing regular file can be replaced."))
                            }
                        }
                        let resolved = PathContainment.resolvedPath(from.path)
                        guard PathContainment.isInside(resolved, root: inputRoot) else {
                            throw EngineError(.failed, String(localized: "A staged item points outside the staging tree."))
                        }
                        try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let values = try from.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        if values.isDirectory == true, values.isSymbolicLink != true {
                            try manager.createDirectory(at: to, withIntermediateDirectories: true)
                        } else {
                            try manager.copyItem(at: from, to: to)
                        }
                    }
                    let audit = try PathContainment.audit(staging: staged)
                    guard audit.removedItems.isEmpty, audit.removedLinks.isEmpty else {
                        throw EngineError(.failed, String(localized: "A staged item points outside the staging tree."))
                    }
                    for source in steps.flatMap(\.sources) {
                        TreeStream.copyFolderDetails(from: input.appending(path: source.item).path,
                                                     to: staged.appending(path: source.path).path)
                    }
                    let count = steps.count
                    for (index, step) in steps.enumerated() {
                        try Task.checkCancellation()
                        if step.arguments.first == "t", !request.verify { continue }
                        var arguments = step.arguments
                        if arguments.first == "a", request.encryptNewItems, request.password != nil,
                           request.format != .tar {
                            arguments.insert(contentsOf: request.format == .zip ? ["-p", "-mem=AES256"] :
                                (encryptedHeaders ? ["-p", "-mhe=on"] : ["-p"]), at: 1)
                        }
                        let list = step.names.isEmpty ? nil : try SevenZip.NameList(step.names, inOrder: arguments.first == "rn")
                        defer { list?.remove() }
                        arguments += list?.arguments ?? []
                        let parser = ProgressParser()
                        // Adding to a 7z with encrypted headers reads the password twice: once to open the archive, once
                        // for the new items' `-p`. Answer both; an unread second line is harmless.
                        let answer = arguments.first == "a" && encryptedHeaders
                            ? request.password.map { $0 + "\n" + $0 } : request.password
                        let result = try await sevenZip.run(arguments, password: answer, in: staged) { chunk in
                            if let fraction = parser.consume(chunk) { client.progress(id, (Double(index) + fraction) / Double(count)) }
                        }
                        do { try SevenZip.check(result) }
                        catch {
                            if step.arguments.first == "t", EngineError(error).failure == .failed {
                                throw EngineError(.failed, String(localized: "The edited archive didn’t pass its check. The original was kept."))
                            }
                            throw error
                        }
                        client.progress(id, Double(index + 1) / Double(count))
                    }
                    try Task.checkCancellation()
                    let updated = try await sevenZip.list(work, password: request.password)
                    if let path = try EditPlan.unchangedItem(after: request.operations, of: listing, sources: sourceEntries, in: updated) {
                        throw EngineError(.failed, String(localized: "Couldn’t change “\(PathParts.name(of: path))”: the archive stores its name in a way 7-Zip can’t look up. The original was kept."))
                    }
                    let size = try work.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    let data = try JSONEncoder.engine.encode(EditReport(size: Int64(size), verified: request.verify, listing: updated))
                    _ = self.running.withLock { $0.removeValue(forKey: id) }
                    reply(data, nil)
                } catch {
                    try? tree?.handle.close()
                    self.discard(operation: id)
                    _ = self.running.withLock { $0.removeValue(forKey: id) }
                    reply(nil, (Task.isCancelled ? EngineError(.cancelled) : EngineError(error)).onWorkingDisk.nsError)
                }
            }
        }
    }

    /// What Stow staged, as relative entries (symlinks not followed), for EditPlan's checks.
    private nonisolated static func stagedEntries(in input: URL) throws -> [ListedEntry] {
        func entry(_ path: String) throws -> ListedEntry {
            var info = stat()
            guard lstat(input.appending(path: path).path, &info) == 0 else { throw EngineError(.failed) }
            let type = info.st_mode & S_IFMT
            return ListedEntry(path: path, isFolder: type == S_IFDIR, isSymlink: type == S_IFLNK,
                               size: type == S_IFREG ? Int64(info.st_size) : 0)
        }
        var entries = try FileManager.default.subpathsOfDirectory(atPath: input.path).map(entry)
        // Most of `FileManager` leaves out files named "._…", though this call lists them on macOS 27.3, also in the
        // sandbox. So they're asked for as well: `EditPlan` adds a path once, however often it's here. Stow only sends
        // those that are someone's own (#446).
        entries += try AppleDouble.files(in: input).map { try entry($0.lastPathComponent) }
        for folder in entries where folder.isFolder {
            entries += try AppleDouble.files(in: input.appending(path: folder.path)).map { try entry(folder.path + "/" + $0.lastPathComponent) }
        }
        return entries.sorted { $0.path < $1.path }
    }

    /// Copies into the engine's container; cancellation is checked between bounded reads.
    @concurrent
    private static func copy(_ source: SendableHandle, to url: URL) async throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw EngineError(errno: errno) }
        let destination = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? destination.close() }
        while let bytes = try source.handle.nextChunk(64 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            try destination.write(contentsOf: bytes)
        }
    }

    func sendFile(operation: String, to destination: FileHandle, reply: @escaping @Sendable (NSError?) -> Void) {
        let destination = SendableHandle(destination)
        guard let output = outputs.withLock({ $0[operation] }), output.lastPathComponent.hasPrefix("edit-") else {
            try? destination.handle.close()
            reply(EngineError(.failed).nsError)
            return
        }
        running.withLock { running in
            running[operation] = Task {
                do {
                    let work = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                        .first { ["work.zip", "work.7z", "work.tar"].contains($0.lastPathComponent) }
                    guard let work else { throw EngineError(.failed) }
                    let size = try work.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    try await Self.transfer(work, to: destination) { bytes in
                        self.client.progress(operation, min(1, Double(bytes) / Double(max(1, size))))
                    }
                    try Task.checkCancellation()
                    try destination.handle.close()
                    self.discard(operation: operation)
                    _ = self.running.withLock { $0.removeValue(forKey: operation) }
                    reply(nil)
                } catch {
                    try? destination.handle.close()
                    self.discard(operation: operation)
                    _ = self.running.withLock { $0.removeValue(forKey: operation) }
                    reply((Task.isCancelled ? EngineError(.cancelled) : EngineError(error)).nsError)
                }
            }
        }
    }

    @concurrent
    private static func transfer(_ work: URL, to destination: SendableHandle,
                                 progress: @escaping @Sendable (Int64) -> Void) async throws {
        let source = try FileHandle(forReadingFrom: work)
        defer { try? source.close() }
        var sent: Int64 = 0
        while let bytes = try source.nextChunk(64 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            try destination.handle.write(contentsOf: bytes)
            sent += Int64(bytes.count)
            progress(sent)
        }
        try destination.handle.synchronize()
    }

    /// Blocking reads from Stow's pipe until it closes its end; off the cooperative pool.
    private static func receive(_ tree: SendableHandle, into folder: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? tree.handle.close() }
                do {
                    try TreeStream.read(from: tree.handle.fileDescriptor, into: folder, flags: [.ignoreOperationNotPermitted])
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func send(operation: String, to stream: FileHandle, reply: @escaping @Sendable (NSError?) -> Void) {
        guard let output = outputs.withLock({ $0[operation] }) else {
            try? stream.close()
            reply(EngineError(.failed, String(localized: "That extraction is no longer available.")).nsError)
            return
        }
        let stream = SendableHandle(stream)
        // Blocking writes into a pipe: keep them off the cooperative pool.
        DispatchQueue.global(qos: .userInitiated).async {
            defer { try? stream.handle.close() }
            do {
                try TreeStream.write(output, to: stream.handle.fileDescriptor)
                reply(nil)
            } catch {
                reply(EngineError(error).nsError)
            }
        }
    }

    func discard(operation: String) {
        if let output = outputs.withLock({ $0.removeValue(forKey: operation) }) {
            Self.remove(output)
        }
    }

    /// An operation that's over can have output waiting, which nobody wants any more. One that hasn't come yet has
    /// nothing here, and loses nothing: Stow cancels it again once it's sent.
    func cancel(operation: String) {
        if let task = running.withLock({ $0[operation] }) { task.cancel() }
        else { discard(operation: operation) }
    }

    /// `LSOpenFromURLSpec` rather than `NSWorkspace`, which would bring all of AppKit into the engine.
    func openInStow(_ file: Data, reply: @escaping @Sendable (NSError?) -> Void) {
        guard let app = EngineContract.app(around: Bundle.main.bundleURL) else {
            return reply(CocoaError(.fileNoSuchFile) as NSError)
        }
        do {
            // Stow gets into the file because the engine does, so the access has to last until it's opened.
            let access = try SharedFolder(bookmark: file)
            let stow = app as CFURL, files = [access.url] as CFArray
            // The request only points at them.
            let status = withExtendedLifetime((access, stow, files)) {
                var request = LSLaunchURLSpec(appURL: .passUnretained(stow), itemURLs: .passUnretained(files),
                                              passThruParams: nil, launchFlags: .defaults, asyncRefCon: nil)
                return LSOpenFromURLSpec(&request, nil)
            }
            reply(status == noErr ? nil : NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
        } catch {
            reply(error as NSError)
        }
    }

    // MARK: -


    /// Packed folders can arrive read-only (mode 555); make them writable so they can be emptied.
    private static func remove(_ url: URL) {
        let fileManager = FileManager.default
        if let walker = fileManager.enumerator(atPath: url.path) {
            for case let path as String in walker {
                let full = url.appending(path: path).path
                var info = stat()
                if lstat(full, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { chmod(full, info.st_mode | 0o700) }
            }
        }
        try? fileManager.removeItem(at: url)
    }

    private static func sevenZip() throws(EngineError) -> SevenZip {
        guard let sevenZip = SevenZip.bundled() else { throw EngineError(.engineMissing) }
        return sevenZip
    }

    private struct Versioned: Decodable { var version: Int }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard let versioned = try? JSONDecoder.engine.decode(Versioned.self, from: data),
              versioned.version == EngineContract.version else {
            throw EngineError(.incompatibleVersion)
        }
        return try JSONDecoder.engine.decode(type, from: data)
    }
}

/// File handles are safe to pass between threads; the Objective-C type isn't annotated.
private struct SendableHandle: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

/// Remote proxies are thread-safe; the protocol type just isn't marked Sendable.
private final class ClientProxy: @unchecked Sendable {
    private let proxy: EngineClientXPCProtocol?

    init(_ proxy: EngineClientXPCProtocol?) { self.proxy = proxy }

    func listChunk(_ id: String, _ entries: [ListedEntry]) {
        proxy?.operation(id, didListChunk: PackedEntries.data(for: entries))
    }

    func progress(_ id: String, _ fraction: Double) {
        proxy?.operation(id, didProgress: fraction)
    }
}
