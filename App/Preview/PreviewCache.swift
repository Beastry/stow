import AppKit
import CryptoKit

/// Files pulled out of the open archive for previews, thumbnails, Open and nested archives.
///
/// One folder per window in Stow's temporary directory. Each file is keyed by the archive's
/// identity (where it is, its size and date), the entry's path and date, so a changed archive never
/// shows a stale preview. The folder stays under `budget` (least recently used goes first; files in
/// use are pinned), is removed when the window's browser goes away or Stow quits, and anything a
/// crashed run left behind is swept on the next launch. Files are read-only: edits made in another
/// app can't silently vanish with the cache.
final class PreviewCache {
    static let defaultBudget: Int64 = 512 << 20

    let root: URL
    let budget: Int64
    private struct Item {
        let url: URL
        let size: Int64
        var lastUse: Date
    }
    private var items: [String: Item] = [:]
    private var pins: [String: Int] = [:]
    /// An extraction under way, for whoever else asks for the same file meanwhile.
    private struct Extraction {
        let task: Task<Result<URL?, EngineError>, Never>
        let password: String?
        /// Read together with other files, so a failure may be about one of those.
        let isShared: Bool
    }
    private var inFlight: [String: Extraction] = [:]
    private var identities: [Archive.ID: String] = [:]
    private var quitObserver: (any NSObjectProtocol)?
    private let engine: ArchiveEngine

    nonisolated private static let parent = FileManager.default.temporaryDirectory.appending(path: "Previews", directoryHint: .isDirectory)
    /// Pages and copies made only to be looked at: status pages, a folder's stand-in, text under a name Quick Look knows.
    nonisolated static let placeholders = FileManager.default.temporaryDirectory
        .appending(path: "Previews/Placeholders", directoryHint: .isDirectory)
    private static var swept = false
    private static let live = NSHashTable<PreviewCache>.weakObjects()

    static var directoryBytes: Int64 {
        guard let walker = FileManager.default.enumerator(at: parent, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        return walker.reduce(Int64(0)) { total, item in
            guard let url = item as? URL,
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    /// Settings › Advanced › Clean Up: all but what's in use in an open window.
    static func cleanUp() {
        let caches = live.allObjects
        caches.forEach { $0.removeAll() }
        removeContents(of: parent, keeping: Set(caches.map(\.root.lastPathComponent)))
    }

    init(engine: ArchiveEngine = .shared, budget: Int64 = PreviewCache.defaultBudget) {
        self.engine = engine
        self.budget = budget
        if !Self.swept {
            Self.swept = true
            try? FileManager.default.removeItem(at: Self.parent)
        }
        root = Self.parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Self.live.add(self)
        let root = root
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in
            try? FileManager.default.removeItem(at: root)
        }
    }

    isolated deinit {
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        Self.removeTree(root)
    }

    /// Deletes everything but the pinned files. An archive opened from inside another is one of them:
    /// without its file it couldn't be read any more, nor its changes saved.
    func removeAll() {
        inFlight.values.forEach { $0.task.cancel() }
        inFlight = [:]
        items = items.filter { pins[$0.value.url.path] != nil }
        Self.removeContents(of: root, keeping: Set(items.values.map { $0.url.deletingLastPathComponent().lastPathComponent }))
    }

    var usedBytes: Int64 { items.values.reduce(0) { $0 + $1.size } }

    // MARK: - Lookup

    /// Already extracted, without waiting.
    func cachedFile(for entry: ArchiveEntry, in archive: Archive) -> URL? {
        guard let key = key(for: entry, in: archive), var item = items[key] else { return nil }
        guard FileManager.default.fileExists(atPath: item.url.path) else {
            items[key] = nil
            return nil
        }
        item.lastUse = .now
        items[key] = item
        return item.url
    }

    /// Extracts one entry (once, however many ask at the same time).
    func file(for entry: ArchiveEntry, in archive: Archive, password: String? = nil,
              onProgress: (@Sendable (Double) -> Void)? = nil) async throws(EngineError) -> URL {
        let files = try await files(for: [entry], in: archive, password: password, onProgress: onProgress)
        guard let url = files[entry.path] else { throw EngineError(.failed, String(localized: "“\(entry.name)” couldn’t be read from the archive.")) }
        return url
    }

    /// Extracts several entries with one trip through the engine — solid 7z blocks are decoded once
    /// for all of them. Returns what arrived, by entry path; throws what went wrong when nothing did.
    func files(for entries: [ArchiveEntry], in archive: Archive, password: String? = nil,
               onProgress: (@Sendable (Double) -> Void)? = nil) async throws(EngineError) -> [String: URL] {
        var found: [String: URL] = [:]
        var joined: [(entry: ArchiveEntry, extraction: Extraction)] = []
        var missing: [(entry: ArchiveEntry, key: String)] = []
        for entry in entries where !entry.isNavigable {
            guard let key = key(for: entry, in: archive) else { continue }
            if let url = cachedFile(for: entry, in: archive) {
                found[entry.path] = url
            } else if let extraction = inFlight[key] {
                joined.append((entry, extraction))
            } else if !missing.contains(where: { $0.key == key }) {
                missing.append((entry, key))
            }
        }

        if !missing.isEmpty {
            let batch = Task { () -> Result<[String: URL], EngineError> in
                var placed: [String: URL] = [:], failure: EngineError?
                for round in Self.apart(missing) {
                    do throws(EngineError) {
                        placed.merge(try await extract(round, keeping: Set(missing.map(\.key)), from: archive, password: password,
                                                       onProgress: onProgress)) { _, new in new }
                    } catch {
                        // One damaged file doesn't keep its namesake from showing; the rest would only
                        // fail again, or ask again.
                        failure = error
                        if error.failure != .failed { break }
                    }
                }
                if placed.isEmpty, let failure { return .failure(failure) }
                return .success(placed)
            }
            var started: [Task<Result<URL?, EngineError>, Never>] = []
            for (entry, key) in missing {
                let task = Task { () -> Result<URL?, EngineError> in
                    defer { self.inFlight[key] = nil }
                    return await batch.value.map { $0[entry.path] }
                }
                inFlight[key] = Extraction(task: task, password: password, isShared: missing.count > 1)
                started.append(task)
            }
            let result = await batch.value
            // These hold the cache and take the files off `inFlight`: done before anyone hears back.
            for task in started { _ = await task.value }
            found.merge(try result.get()) { _, new in new }
        }

        // Someone else's extraction answers for this one only if it read this file alone, with the
        // same password. Otherwise its failure may not be this file's, and it is read again.
        var failure: EngineError?
        var again: [ArchiveEntry] = []
        for (entry, extraction) in joined {
            switch await extraction.task.value {
            case .success(let url): if let url { found[entry.path] = url }
            case .failure(let error) where !extraction.isShared && extraction.password == password: failure = error
            case .failure: again.append(entry)
            }
        }
        if !again.isEmpty, !Task.isCancelled {
            found.merge(try await files(for: again, in: archive, password: password, onProgress: onProgress)) { _, new in new }
        }
        if found.isEmpty, let failure { throw failure }
        return found
    }

    /// Keeps a file through eviction while something shows or browses it.
    func pin(_ url: URL) { pins[url.path, default: 0] += 1 }

    func unpin(_ url: URL) {
        pins[url.path, default: 0] -= 1
        if pins[url.path, default: 0] <= 0 { pins[url.path] = nil }
    }

    // MARK: - Extraction

    /// Files whose names are one to a Mac's disk, such as "a" and "A", land on each other there, and one was
    /// shown as the other. They're read one after another; everything else goes together.
    private static func apart(_ wanted: [(entry: ArchiveEntry, key: String)]) -> [[(entry: ArchiveEntry, key: String)]] {
        var rounds: [[(entry: ArchiveEntry, key: String)]] = [], seen: [String: Int] = [:]
        for item in wanted {
            let name = PathParts.diskKey(item.entry.path)
            let round = seen[name, default: 0]
            seen[name] = round + 1
            if round == rounds.count { rounds.append([]) }
            rounds[round].append(item)
        }
        return rounds
    }

    private func extract(_ wanted: [(entry: ArchiveEntry, key: String)], keeping fresh: Set<String>,
                         from archive: Archive, password: String?,
                         onProgress: (@Sendable (Double) -> Void)?) async throws(EngineError) -> [String: URL] {
        guard let source = archive.source else { throw EngineError(.failed, String(localized: "This archive isn’t on disk.")) }
        // The first stored name is enough to show a file; a package needs everything inside it.
        var paths = wanted.filter { !$0.entry.isFolder }.flatMap { (source.storedPaths[$0.entry.path] ?? []).prefix(1) }
        let packages = wanted.map(\.entry).filter(\.isFolder)
        if !packages.isEmpty { paths += await Self.storedPaths(for: packages, in: archive) }
        guard !paths.isEmpty else { return [:] }
        let output = try await engine.extract(source.url, paths: paths, password: password, recovery: source.recovery,
                                              names: source.names, hasRepeats: source.hasRepeats) { onProgress?($0) }
        defer { engine.discard(output) }

        let incoming = root.appending(path: ".incoming-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { Self.removeTree(incoming) }
        do {
            try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        } catch {
            throw EngineError(.failed, error.localizedDescription)
        }
        try await engine.receive(output, into: incoming)
        if output.report.hasShownNames != true { LegacyNames.repair(source.renamed, in: incoming) }

        var placed: [String: URL] = [:]
        for (entry, key) in wanted {
            let from = incoming.appending(path: entry.path)
            let folder = root.appending(path: Self.digest(key), directoryHint: .isDirectory)
            let to = folder.appending(path: entry.name)
            Self.removeTree(folder)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: from, to: to)
            } catch {
                continue
            }
            Self.makeReadOnly(to)
            items[key] = Item(url: to, size: max(entry.size, 1), lastUse: .now)
            placed[entry.path] = to
        }
        evict(keeping: fresh)
        return placed
    }

    /// Off the main thread: goes through every name in the archive.
    @concurrent
    private static func storedPaths(for packages: [ArchiveEntry], in archive: Archive) async -> [String] {
        archive.storedPaths(for: packages)
    }

    private func evict(keeping fresh: Set<String>) {
        var total = usedBytes
        guard total > budget else { return }
        for (key, item) in items.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            guard total > budget else { break }
            guard !fresh.contains(key), pins[item.url.path] == nil else { continue }
            Self.removeTree(item.url.deletingLastPathComponent())
            items[key] = nil
            total -= item.size
        }
    }

    // MARK: - Keys

    func key(for entry: ArchiveEntry, in archive: Archive) -> String? {
        guard let identity = identity(of: archive) else { return nil }
        return "\(identity)\n\(entry.path)\n\(entry.modified.timeIntervalSince1970)\n\(entry.size)"
    }

    private func identity(of archive: Archive) -> String? {
        if let known = identities[archive.id] { return known }
        guard let source = archive.source else { return nil }
        let values = try? source.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let identity = [source.url.path, "\(values?.fileSize ?? 0)",
                        "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)",
                        source.nameEncoding?.id ?? "auto"].joined(separator: "|")
        identities[archive.id] = identity
        return identity
    }

    private static func digest(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Files

    /// Whether a file is one of Stow's own previews rather than somebody's file.
    nonisolated static func owns(_ url: URL) -> Bool { PathParts.path(of: url.path, inside: parent.path) != nil }

    private static func makeReadOnly(_ url: URL) {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        let all = [url] + walker.compactMap { $0 as? URL }
        for item in all where (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: item.path)
        }
    }

    private static func removeContents(of folder: URL, keeping kept: Set<String>) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !kept.contains(name) {
            removeTree(folder.appending(path: name))
        }
    }

    /// Read-only files are still removable: they live in folders Stow owns.
    private static func removeTree(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
