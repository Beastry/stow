import Foundation

/// Compressed tarballs (`.tar.gz`, `.tgz`, `.tar.xz`, `.tar.bz2`, `.tar.zst`, …) browse as the tar
/// inside, not as one compressed stream. 7-Zip can't open a tar through a gzip or xz stream (it
/// isn't seekable), so two `7zz` run as a pipeline: one decompresses to standard output, the other
/// reads the tar from standard input. Nothing is written to disk on the way. For LZ4 and LZIP, which
/// 7-Zip can't read, Stow's own readers (`LZ4`, `Lzip`) take the first one's place.
nonisolated extension SevenZip {
    /// Decided by name, the same way for listing and extracting, so what's shown is what extracts.
    /// Numbered parts go by the name of the archive they were cut from.
    static func isTarball(name: String) -> Bool { tarSuffix(of: SplitArchive.baseName(name) ?? name) != nil }

    /// The same for a file that can be read. Browsers unpack a download on the way and keep its name, so
    /// "a.tar.gz" can be the TAR itself. Read as a stream it listed fine and then gave nothing.
    static func isTarball(_ input: Prepared, named name: String) -> Bool { isTarball(name: name) && input.start != .archive }

    /// ".tar.zst" for "logs.tar.zst"; nil for a name that isn't a compressed TAR's.
    static func tarSuffix(of name: String) -> String? {
        let lower = name.lowercased()
        return ArchiveTypes.compressedTarEndings.first { lower.hasSuffix($0) }
    }

    /// 7-Zip reads a TAR's names as UTF-8. Every byte that isn't becomes U+EF80 to U+EFFF, in the listing, on
    /// disk and in what it's asked for, so an older encoding's bytes are all there. Once one name has some, none
    /// that isn't ASCII is sure to be UTF-8, as in a ZIP without the flag for it.
    static func addStoredNames(to entries: inout [ListedEntry]) {
        let escape = { (path: String) in path.utf8.contains(0xEE) && path.unicodeScalars.contains { (0xEF80...0xEFFF).contains($0.value) } }
        let stored = { (path: String) in
            Data(path.unicodeScalars.flatMap { (0xEF80...0xEFFF).contains($0.value) ? [UInt8($0.value - 0xEF00)] : Array(String($0).utf8) })
        }
        guard entries.contains(where: { escape($0.path) && String(data: stored($0.path), encoding: .utf8) == nil }) else { return }
        for index in entries.indices where entries[index].path.utf8.contains(where: { $0 >= 0x80 }) {
            entries[index].rawPath = stored(entries[index].path)
        }
    }

    /// `-aou` numbers a file whose name is taken. In a TAR with a newer version added at its end (`tar -r`), that's the
    /// newer one, while Stow lists it under the name. Then a later file has to replace the earlier one, as with `tar`.
    /// Not if it could take another file along: names that only a disk takes for the same, a folder, and links.
    static func replacesRepeats(in output: String) -> Bool {
        guard let (archive, items) = parseSections(output, item: { fields in
            fields["Path"].map { (path: PathContainment.containedPath(for: $0), isFolder: fields["Folder"] == "+",
                                  isLink: fields["Symbolic Link"]?.isEmpty == false, hardLink: fields["Hard Link"].flatMap { $0.isEmpty ? nil : $0 }) }
        }), archive["Type"] == "tar" else { return false }
        var files: [String: String] = [:], repeated = Set<String>()
        for item in items where !item.isFolder {
            let key = PathParts.diskKey(item.path)
            if let other = files.updateValue(item.path, forKey: key) {
                guard other.utf8.elementsEqual(item.path.utf8) else { return false }
                repeated.insert(key)
            }
        }
        return !repeated.isEmpty && !items.contains { item in
            let key = PathParts.diskKey(item.path)
            return item.isFolder ? files[key] != nil : (item.isLink || item.hardLink != nil) && repeated.contains(key)
                || item.hardLink.map { repeated.contains(PathParts.diskKey(PathContainment.containedPath(for: $0))) } == true
        }
    }

    /// The tar's entries, and how it ended; nil when the stream doesn't hold a tar after all. `mayLackParts`: numbered
    /// parts that could be missing their last one, which throws `missingVolume`. 7-Zip can list a tar that's cut off.
    /// They're handed over as they come, and are provisional until the stream has ended well.
    func tarballEntries(_ input: Prepared, mayLackParts: Bool = false,
                        onEntries: (@Sendable ([ListedEntry]) -> Void)? = nil) async throws(EngineError) -> ([ListedEntry]?, ArchiveEnd?) {
        if mayLackParts {
            do throws(EngineError) {
                let (result, entries, end) = try await listTarball(input, needsWholeStream: true, onEntries: onEntries)
                // Z doesn't always notice its own end missing, but the tar in it ends early then.
                if result.status != 0, end == nil || input.isZ, (result.output + "\n" + result.errors).split(whereSeparator: \.isNewline).contains("Unexpected end of archive") {
                    throw EngineError(.missingVolume)
                }
                return entries?.isEmpty == true && end == .damaged ? (nil, nil) : (entries, end)
            } catch {
                guard error.failure == .failed else { throw error }
                let name = (input.path as NSString).lastPathComponent
                if SplitArchive.canBeCutOff(error.message, name: name) { throw EngineError(.missingVolume) }
                // Damaged, and all there: like a whole archive.
            }
        }
        let (_, listed, end) = try await listTarball(input, onEntries: onEntries)
        guard let entries = listed, !entries.isEmpty || end != .damaged else { return (nil, nil) }
        // Nothing at all is what's left of a stream broken before its first file, too, not only an empty tar.
        if entries.isEmpty { _ = try await pipeline(input, consumer: Self.listingTarball, checksStream: true) }
        return (entries, end)
    }

    /// Whether a stream with a TAR's name holds something else, as a text would be: its very first header makes no sense.
    func isNoTar(_ input: Prepared, end: ArchiveEnd?) async throws(EngineError) -> Bool {
        guard end == .damaged else { return false }
        return try await listTarball(input, onEntries: nil).entries?.isEmpty == true
    }

    /// How a TAR read from a stream ended, when that and entries it couldn't make are all that 7-Zip has to say.
    static func streamEnd(_ result: RunResult) -> ArchiveEnd? {
        guard result.status == 2, stoppingError(in: result.errors) == nil, let end = Self.end(in: result.errors) else { return nil }
        let accepted = words(for: end)
        let others = result.errors.split(whereSeparator: \.isNewline).filter {
            $0.hasPrefix("ERROR:") && !accepted.contains(String($0)) && !refusals.contains(where: $0.contains) && !isUnwritable($0)
        }
        return others.isEmpty ? end : nil
    }

    private static let listingTarball = ["l", "-slt", "-sccUTF-8", "-si", "-ttar"]

    /// `entries` is nil when 7-Zip couldn't list a tar; `result` has all it said then.
    private func listTarball(_ input: Prepared, needsWholeStream: Bool = false,
                             onEntries: (@Sendable ([ListedEntry]) -> Void)?) async throws(EngineError)
        -> (result: RunResult, entries: [ListedEntry]?, end: ArchiveEnd?) {
        // TAR blocks are not compressed entry sizes.
        let stream = ListingStream(hasPackedSizes: false, onEntries: onEntries)
        var result = try await pipeline(input, consumer: Self.listingTarball, listing: stream, needsWholeStream: needsWholeStream)
        // A damaged stream ends the tar as well.
        let end = { (result: RunResult) in Self.streamEnd(result).map { result.isStreamDamaged ? .damaged : $0 } }
        if result.status == 0 || end(result) != nil, let listing = stream.finish()?.listing {
            stream.deliverRest()
            return (result, listing.entries, end(result))
        }
        // As in `list`: something was wrong, or the text wasn't what it seemed to be, so it's read once more, all of it.
        if stream.isCut { result = try await pipeline(input, consumer: Self.listingTarball, needsWholeStream: needsWholeStream) }
        guard result.status == 0 || end(result) != nil else { return (result, nil, nil) }
        return (result, Self.parseListing(result.output)?.entries.map { entry in
            var entry = entry
            entry.packedSize = nil
            return entry
        }, end(result))
    }

    /// Extracts from the tar inside, like `extract` (paths empty means everything). Nil: it isn't one, and nothing was extracted.
    func extractTarball(_ input: Prepared, into directory: URL, paths: [String], hasRepeats: Bool = false,
                        progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Extracted? {
        let listing = Self.listingTarball
        let replaces = hasRepeats ? Self.replacesRepeats(in: try await pipeline(input, consumer: listing).output) : false
        var arguments = ["x", "-y", replaces ? "-aoa" : "-aou", "-bso0", "-sccUTF-8", "-si", "-ttar", "-o" + directory.path]
        var listFile: URL?
        if !paths.isEmpty {
            let file = FileManager.default.temporaryDirectory.appending(path: "stow-\(UUID().uuidString).txt")
            do {
                try paths.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            } catch {
                throw EngineError(error)
            }
            listFile = file
            arguments += ["-spd", "-scsUTF-8", "@" + file.path]
        }
        defer { if let listFile { try? FileManager.default.removeItem(at: listFile) } }

        let restoration = ContainedLinkRestoration(in: directory)
        let result = try await pipeline(input, consumer: arguments, checksStream: true, progress: progress)
        let refused = Self.refusedLinks(in: result.errors)
        let unwritable = Self.unwritableOutputs(in: result.errors, under: directory), end = Self.streamEnd(result)
        if try await isNoTar(input, end: end) { return nil }
        try Self.check(result, leaving: refused, unwritable, end: end)
        Self.removeEmptyFolders(leading: unwritable, in: directory)
        guard !refused.isEmpty, let restoration else { return Extracted(refusedLinks: refused, unwritable: unwritable, end: end) }
        // Once more through the stream, for what the TAR itself says about those links.
        var listed = ListedLinks()
        do {
            let listing = try await pipeline(input, consumer: listing)
            if listing.status == 0 || Self.streamEnd(listing) != nil { listed = Self.listed(refused, in: listing.output) }
        } catch {
            if error.failure == .cancelled { throw error }
        }
        return Extracted(refusedLinks: restoration.finish(refused, listed), unwritable: unwritable, end: end)
    }

    /// Reads the whole stream against its checksum and the tar inside to its end, writing nothing.
    func testTarball(_ input: Prepared,
                     progress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> RunResult {
        try await pipeline(input, consumer: ["t", "-bso0", "-sccUTF-8", "-si", "-ttar"], checksStream: true, progress: progress)
    }

    /// `7zz x -so <archive> | 7zz <consumer>`. Returns the consumer's result; a producer that
    /// failed first (a damaged stream) is reported instead. `progress` is the decompressor's — the
    /// only progress there is, since the tar's size is unknown.
    ///
    /// `checksStream`: damage fails the run even when the tar still reads (#423). The checksum is
    /// the stream's, at its end, so only the decompressor can tell that a file's contents are wrong.
    /// Listing does without: a damaged tarball still shows what can be read. `needsWholeStream` doesn't
    /// even let the consumer's own trouble hide that the stream is damaged.
    private func pipeline(_ input: Prepared, consumer: [String], listing: ListingStream? = nil,
                          checksStream: Bool = false, needsWholeStream: Bool = false,
                          progress onProgress: (@Sendable (Double) -> Void)? = nil) async throws(EngineError) -> RunResult {
        if input.isLZ4 {
            return try await lz4Pipeline(path: input.path, consumer: consumer, listing: listing, checksStream: checksStream,
                                         needsWholeStream: needsWholeStream, progress: onProgress)
        }
        let parser = ProgressParser()
        let onProducerProgress = onProgress.map { onProgress in
            { @Sendable (chunk: Data) in
                if let fraction = parser.consume(chunk) { onProgress(fraction) }
            }
        }
        var stream: [Int32] = [-1, -1], output: [Int32] = [-1, -1], errors: [Int32] = [-1, -1], progress: [Int32] = [-1, -1]
        guard pipe(&stream) == 0, pipe(&output) == 0, pipe(&errors) == 0, pipe(&progress) == 0 else {
            throw EngineError(.failed, String(cString: strerror(errno)))
        }
        let devNull = open("/dev/null", O_RDWR)
        // Without `-bd`, which would silence `-bsp2` as well (#419).
        let producer = spawn(["x", "-so", "-bsp2", input.path], stdin: devNull, stdout: stream[1], stderr: progress[1])
        let reader = spawn(consumer, stdin: stream[0], stdout: output[1], stderr: errors[1])
        for fd in [stream[1], output[1], errors[1], progress[1], devNull] where fd >= 0 { close(fd) }
        let streamHandle = FileHandle(fileDescriptor: stream[0], closeOnDealloc: true)
        let outputHandle = FileHandle(fileDescriptor: output[0], closeOnDealloc: true)
        let errorsHandle = FileHandle(fileDescriptor: errors[0], closeOnDealloc: true)
        let progressHandle = FileHandle(fileDescriptor: progress[0], closeOnDealloc: true)
        guard let producer, let reader else {
            [producer, reader].compactMap(\.self).forEach { kill($0, SIGTERM) }
            throw EngineError(.engineMissing)
        }

        let decompressing = ChildProcess(producer), reading = ChildProcess(reader)
        async let out = Self.readAll(outputHandle, listing: listing)
        async let err = Self.readAll(errorsHandle)
        async let producerErrors = Self.readAll(progressHandle, onChunk: onProducerProgress)
        let statuses = await withTaskCancellationHandler {
            async let first = decompressing.exitStatus()
            let second = await reading.exitStatus()
            // The reader stops at the tar's end marker, and more can follow it. Cut off there, the
            // decompressor never gets to the checksum. With this end closed it can't wait for a
            // reader that's gone.
            if needsWholeStream || (checksStream && second == 0) { await Self.readToEnd(streamHandle) }
            try? streamHandle.close()
            return await (first, second)
        } onCancel: {
            listing?.cancel()
            decompressing.terminate()
            reading.terminate()
        }
        let (consumerOutput, consumerErrors, decompressorErrors) = await (out, err, producerErrors)
        if Task.isCancelled { throw EngineError(.cancelled) }
        let decompressor = RunResult(status: statuses.0, output: "",
                                     errors: Self.withoutProgress(String(decoding: decompressorErrors, as: UTF8.self)))
        if needsWholeStream, !Self.isIntact(decompressor) { try Self.check(decompressor) }
        let consumed = RunResult(status: statuses.1, output: String(decoding: consumerOutput, as: UTF8.self),
                                 errors: String(decoding: consumerErrors, as: UTF8.self), isStreamDamaged: !Self.isIntact(decompressor))
        try Self.checkStream(decompressor, consumer: consumed, checksStream: checksStream)
        return consumed
    }

    /// `pipeline` with Stow's LZ4 reader as the producer.
    private func lz4Pipeline(path: String, consumer: [String], listing: ListingStream?, checksStream: Bool,
                             needsWholeStream: Bool, progress: (@Sendable (Double) -> Void)?) async throws(EngineError) -> RunResult {
        var stream: [Int32] = [-1, -1], output: [Int32] = [-1, -1], errors: [Int32] = [-1, -1]
        guard pipe(&stream) == 0, pipe(&output) == 0, pipe(&errors) == 0 else {
            throw EngineError(.failed, String(cString: strerror(errno)))
        }
        let reader = spawn(consumer, stdin: stream[0], stdout: output[1], stderr: errors[1])
        for fd in [output[1], errors[1]] { close(fd) }
        let writing = stream[1]
        // Once the tar's reader is gone, writing fails with EPIPE instead of ending the engine.
        _ = fcntl(writing, F_SETNOSIGPIPE, 1)
        let streamHandle = FileHandle(fileDescriptor: stream[0], closeOnDealloc: true)
        let outputHandle = FileHandle(fileDescriptor: output[0], closeOnDealloc: true)
        let errorsHandle = FileHandle(fileDescriptor: errors[0], closeOnDealloc: true)
        guard let reader else {
            close(writing)
            throw EngineError(.engineMissing)
        }

        let reading = ChildProcess(reader)
        async let out = Self.readAll(outputHandle, listing: listing)
        async let err = Self.readAll(errorsHandle)
        let (unpacked, status) = await withTaskCancellationHandler {
            async let first = Self.unpackLZ4(path, to: writing, progress: progress ?? { _ in })
            let second = await reading.exitStatus()
            // As in `pipeline`: on to the stream's checksum, or nobody left to write to.
            if needsWholeStream || (checksStream && second == 0) { await Self.readToEnd(streamHandle) }
            try? streamHandle.close()
            return await (first, second)
        } onCancel: {
            listing?.cancel()
            reading.terminate()
        }
        let (consumerOutput, consumerErrors) = await (out, err)
        if Task.isCancelled { throw EngineError(.cancelled) }
        var consumed = RunResult(status: status, output: String(decoding: consumerOutput, as: UTF8.self),
                                 errors: String(decoding: consumerErrors, as: UTF8.self))
        switch unpacked {
        case .success(let summary):
            consumed.lz4 = summary
        case .failure(let failure):
            // The same rules as `pipeline` and `checkStream`.
            let ranOut = consumed.status != 0 && Self.stoppingError(in: consumed.errors) != nil
            if failure != .stopped, needsWholeStream || (!ranOut && (checksStream || (consumed.status != 0 && Self.streamEnd(consumed) == nil))) {
                throw failure.engineError(for: Self.innerName(of: path))
            }
            consumed.isStreamDamaged = true
        }
        return consumed
    }

    /// Unpacks into a pipe, and closes it.
    private static func unpackLZ4(_ path: String, to pipe: Int32,
                                  progress: @escaping @Sendable (Double) -> Void) async -> Result<LZ4.Summary, LZ4.Failure> {
        defer { close(pipe) }
        do throws(LZ4.Failure) {
            return .success(try await unpack(path, progress: progress) { bytes throws(LZ4.Failure) in
                try LZ4.write(bytes, to: pipe)
            })
        } catch {
            return .failure(error)
        }
    }

    /// A broken stream usually ends the tar early: say what was wrong with the stream. But when the
    /// consumer was stopped (a full disk), that cut the stream off, and the reason is the consumer's.
    static func checkStream(_ decompressor: RunResult, consumer: RunResult, checksStream: Bool) throws(EngineError) {
        if consumer.status != 0, stoppingError(in: consumer.errors) != nil { return }
        if checksStream || (consumer.status != 0 && streamEnd(consumer) == nil), !isIntact(decompressor) { try check(decompressor) }
    }

    /// Whether the stream itself was fine, going by how its decompressor ended. Data after its end
    /// (padding, a signature) is an error to 7-Zip, but everything before it was checked. 1 is
    /// 7-Zip's exit code for a warning.
    static func isIntact(_ decompressor: RunResult) -> Bool {
        guard decompressor.status != 0, decompressor.status != 1 else { return true }
        let errors = decompressor.errors.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("ERROR") }
        return decompressor.status == 2 && !errors.isEmpty && stoppingError(in: decompressor.errors) == nil
            && errors.allSatisfy { $0.hasPrefix("ERROR: There are some data after the end of the payload data") }
    }

    /// The decompressor's errors share a stream with its progress, which is written and then erased
    /// with backspaces: "  0%", four of them, four spaces, four more, and "ERROR: Data Error : a.tar"
    /// on the same line. What's left after a line's last backspace is what a terminal would show.
    static func withoutProgress(_ errors: String) -> String {
        errors.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0[($0.lastIndex(of: "\u{8}").map($0.index(after:)) ?? $0.startIndex)...] }
            .joined(separator: "\n")
    }

    func spawn(_ arguments: [String], stdin: Int32, stdout: Int32, stderr: Int32) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        var attributes = Self.childAttributes()
        defer { posix_spawnattr_destroy(&attributes) }
        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { (argv + environment).forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, executable.path, &actions, &attributes, argv, environment) == 0 ? pid : nil
    }

    /// Blocking reads off the cooperative pool. `listing` as in `run`.
    private static func readAll(_ handle: FileHandle, listing: ListingStream? = nil, onChunk: (@Sendable (Data) -> Void)? = nil) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var collected = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    if listing?.consume(chunk) != false { collected.append(chunk) }
                    onChunk?(chunk)
                }
                continuation.resume(returning: collected)
            }
        }
    }

    /// Takes and drops what's left in a pipe, off the cooperative pool.
    private static func readToEnd(_ handle: FileHandle) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                while !handle.availableData.isEmpty {}
                continuation.resume()
            }
        }
    }
}
