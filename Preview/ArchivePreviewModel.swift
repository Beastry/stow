import Foundation

/// What the Quick Look extension shows for an archive in Finder: a header, a one-line Checkup and
/// the file tree. Built from the same `Archive` the browser uses, so names, sizes and findings match.
nonisolated struct ArchivePreviewModel: Sendable {
    struct Row: Identifiable, Sendable {
        let id: String
        let name: String
        let depth: Int
        let isFolder: Bool
        let hasChildren: Bool
        /// "2.4 MB", or that the archive doesn't say.
        let size: String
    }

    var name: String
    var format: ArchiveFormat
    var fileCount: Int
    var folderCount: Int
    var totalSize: Int64
    /// The archive doesn't give every file's size.
    var isTotalSizePartial: Bool
    var packedSize: Int64?
    var isEncrypted: Bool
    var headline: CheckupFinding?
    var cautionCount: Int
    /// The folders open from the start: with a zipped folder or a disk image, the preview would
    /// otherwise be one line and nothing of what's inside.
    let opened: Set<String>
    private let children: [String: [ArchiveEntry]]
    private let limit: Int

    struct Visible {
        var rows: [Row] = []
        /// Expanded entries beyond the display budget. Collapsed descendants do not count.
        var hiddenRowCount = 0
    }

    static let rowLimit = 1_500

    init(archive: Archive, rowLimit: Int = Self.rowLimit) {
        name = archive.name
        format = archive.format
        let files = archive.files
        fileCount = files.count
        folderCount = archive.entries.count - files.count
        totalSize = archive.totalSize
        isTotalSizePartial = archive.isTotalSizePartial
        packedSize = archive.packedSize
        isEncrypted = archive.isEncrypted
        headline = Self.headline(of: archive.checkup)
        cautionCount = archive.checkup.count { $0.severity == .caution }

        var children: [String: [ArchiveEntry]] = [:]
        for entry in archive.entries { children[entry.parent, default: []].append(entry) }
        for key in children.keys {
            children[key]?.sort { lhs, rhs in
                if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        var opened: Set<String> = [], folder = ""
        while opened.count < 12, let entries = children[folder], entries.count == 1, entries[0].isNavigable,
              children[entries[0].path] != nil {
            folder = entries[0].path
            opened.insert(folder)
        }
        self.opened = opened
        self.children = children
        self.limit = max(0, rowLimit)
    }

    func visible(expanded: Set<String>) -> Visible {
        let root = children[""] ?? []
        var total = root.count
        var visibleFolders: Set<String> = [""]
        // Parents sort before their descendants. Count whole sibling arrays without walking
        // every file when a very wide folder exceeds Quick Look's budget.
        for path in expanded.sorted() {
            let parent = ArchiveEntry.parent(of: path)
            if visibleFolders.contains(parent), let entries = children[path] {
                visibleFolders.insert(path)
                total += entries.count
            }
        }
        var result = Visible()
        guard limit > 0, !root.isEmpty else {
            result.hiddenRowCount = total
            return result
        }
        result.rows.reserveCapacity(min(limit, total))
        // Each expanded folder spends the rows left after later siblings — including expanded
        // descendants of those siblings — have rows reserved. The folder that runs out truncates
        // in place, so a deep first subtree cannot push later siblings past the cap.
        let costs = expandedRowCosts(in: visibleFolders)
        var stack = [BudgetFrame(entries: root, depth: 0, budget: limit, costs: costs, visibleFolders: visibleFolders)]
        while var frame = stack.popLast() {
            if frame.isExhausted {
                if var parent = stack.popLast() {
                    parent.produced += frame.produced
                    stack.append(parent)
                }
                continue
            }
            let slot = frame.index
            while frame.laterCursor < frame.laterExpanded.count, frame.laterExpanded[frame.laterCursor].index <= slot {
                frame.laterExtra -= frame.laterExpanded[frame.laterCursor].extra
                frame.laterCursor += 1
            }
            let room = frame.budget - frame.produced
            let laterCost = (frame.entries.count - slot - 1) + frame.laterExtra
            let reserve = min(laterCost, room - 1)
            let allowance = room - reserve
            let entry = frame.entries[slot]
            let descendants = entry.isFolder ? children[entry.path] : nil
            result.rows.append(Row(id: entry.path, name: entry.name, depth: frame.depth,
                                   isFolder: entry.isFolder, hasChildren: descendants != nil, size: entry.sizeText))
            frame.produced += 1
            frame.index += 1
            let childBudget = allowance - 1
            stack.append(frame)
            if childBudget > 0, visibleFolders.contains(entry.path), let descendants, !descendants.isEmpty {
                stack.append(BudgetFrame(entries: descendants, depth: frame.depth + 1, budget: childBudget,
                                         costs: costs, visibleFolders: visibleFolders))
            }
        }
        result.hiddenRowCount = total - result.rows.count
        return result
    }

    /// Expanded rows under each open folder: its own row, one per direct child, plus the extra
    /// rows of expanded descendants. Deepest first, so a parent reuses the child's count.
    /// Direct children contribute through `Array.count` — a wide folder is not visited file by file.
    private func expandedRowCosts(in visibleFolders: Set<String>) -> [String: Int] {
        let ordered = visibleFolders.filter { !$0.isEmpty }.sorted { lhs, rhs in
            PathParts.names(in: lhs).count > PathParts.names(in: rhs).count
        }
        var extraUnder: [String: Int] = [:]
        var costs: [String: Int] = [:]
        costs.reserveCapacity(ordered.count)
        for path in ordered {
            let cost = 1 + (children[path]?.count ?? 0) + (extraUnder[path] ?? 0)
            costs[path] = cost
            extraUnder[ArchiveEntry.parent(of: path), default: 0] += cost - 1
        }
        return costs
    }

    /// One sibling list, and how many of its rows this frame may still append (itself and descendants).
    private struct BudgetFrame: Sendable {
        var entries: [ArchiveEntry]
        var index = 0
        var depth: Int
        var budget: Int
        var produced = 0
        /// Expanded siblings in `entries`, as (sibling index, rows beyond the folder's own row).
        var laterExpanded: [(index: Int, extra: Int)] = []
        var laterCursor = 0
        var laterExtra = 0

        var isExhausted: Bool { index >= entries.count || produced >= budget }

        init(entries: [ArchiveEntry], depth: Int, budget: Int, costs: [String: Int], visibleFolders: Set<String>) {
            self.entries = entries
            self.depth = depth
            self.budget = budget
            let parent = entries.first?.parent ?? ""
            var later: [(index: Int, extra: Int)] = []
            for path in visibleFolders where !path.isEmpty && ArchiveEntry.parent(of: path) == parent {
                guard let cost = costs[path], cost > 1 else { continue }
                guard let index = Self.folderIndex(of: path, in: entries) else { continue }
                later.append((index: index, extra: cost - 1))
            }
            later.sort { $0.index < $1.index }
            laterExpanded = later
            laterExtra = later.reduce(0) { $0 + $1.extra }
        }

        /// Sibling index of an expanded folder. Children are folders first, then
        /// `localizedStandardCompare`, the same order `ArchivePreviewModel.init` stores.
        private static func folderIndex(of path: String, in entries: [ArchiveEntry]) -> Int? {
            let name = PathParts.name(of: path)
            var low = 0
            var high = entries.count
            while low < high {
                let mid = (low + high) / 2
                if entries[mid].isFolder { low = mid + 1 } else { high = mid }
            }
            let folderEnd = low
            low = 0
            high = folderEnd
            while low < high {
                let mid = (low + high) / 2
                if entries[mid].name.localizedStandardCompare(name) == .orderedAscending {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            while low < folderEnd {
                let order = entries[low].name.localizedStandardCompare(name)
                if order == .orderedDescending { return nil }
                if entries[low].path == path { return low }
                low += 1
            }
            return nil
        }
    }

    /// The finding that matters most: a caution, then anything Stow handled, then the rest.
    static func headline(of findings: [CheckupFinding]) -> CheckupFinding? {
        let order: [CheckupFinding.Severity] = [.caution, .handled]
        for severity in order {
            if let finding = findings.first(where: { $0.severity == severity }) { return finding }
        }
        return nil
    }

    /// A larger/equal packed value is not a saving. Keep the raw value without a false "smaller" claim.
    static func packedSummary(packed: Int64, total: Int64) -> String {
        guard total > 0, packed < total else { return String(localized: "\(packed.bytes) packed") }
        let saving = Int(((1 - Double(packed) / Double(total)) * 100).rounded())
        guard saving > 0 else { return String(localized: "\(packed.bytes) packed") }
        return String(localized: "\(packed.bytes) packed · \(saving)% smaller")
    }

    var summary: String {
        var parts = [String(localized: "\(fileCount) files")]
        if folderCount > 0 { parts.append(String(localized: "\(folderCount) folders")) }
        if !isTotalSizePartial || totalSize > 0 { parts.append(totalSize.bytes(isPartial: isTotalSizePartial)) }
        return parts.joined(separator: " · ")
    }
}

/// What the preview shows instead when listing isn't possible or takes too long.
nonisolated struct ArchivePreviewFallback: Sendable {
    enum Reason: Sendable, Equatable {
        /// Names are encrypted too (7-Zip "encrypt file names"); nothing can be listed without the password.
        case encrypted
        /// A disk image with a password, which Stow can't open either; only macOS can.
        case encryptedDiskImage(String)
        /// Listing took longer than Quick Look should wait — usually a big .tar.xz that must be read end to end.
        case tooSlow
        case unreadable(String)
    }

    var name: String
    var format: ArchiveFormat
    var size: Int64
    var reason: Reason

    var title: String {
        switch reason {
        case .encrypted: String(localized: "Encrypted archive")
        case .encryptedDiskImage: String(localized: "Encrypted disk image")
        case .tooSlow: String(localized: "Too large to list here")
        case .unreadable: String(localized: "Can’t list this archive")
        }
    }

    var message: String {
        switch reason {
        case .encrypted: String(localized: "Even the file names are protected. Open it in Stow and enter the password to see what’s inside.")
        case .tooSlow: String(localized: "Reading the whole archive would take a while. Open it in Stow to browse while it loads.")
        case .unreadable(let message), .encryptedDiskImage(let message): message
        }
    }

    var symbol: String {
        switch reason {
        case .encrypted, .encryptedDiskImage: "lock.fill"
        case .tooSlow: "hourglass"
        case .unreadable: "questionmark.folder"
        }
    }

    var isEncrypted: Bool {
        switch reason {
        case .encrypted, .encryptedDiskImage: true
        case .tooSlow, .unreadable: false
        }
    }
}

nonisolated enum ArchivePreviewContent: Sendable {
    case listed(ArchivePreviewModel)
    case fallback(ArchivePreviewFallback)
}

/// Lists an archive through the engine, giving up after `timeout`. List only — Quick Look never extracts.
nonisolated enum ArchivePreviewLoader {
    static let timeout: Duration = .seconds(3)

    static func load(_ url: URL, timeout: Duration = Self.timeout,
                     list: @escaping @Sendable (URL) async throws -> ArchiveListing) async throws(CancellationError) -> ArchivePreviewContent {
        if Task.isCancelled { throw CancellationError() }
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let format = ArchiveFormat.infer(fromName: url.lastPathComponent) ?? .other
        func fallback(_ reason: ArchivePreviewFallback.Reason) -> ArchivePreviewContent {
            .fallback(ArchivePreviewFallback(name: url.lastPathComponent, format: format, size: size, reason: reason))
        }
        // A provider can reply after the extension switches archives. AsyncStream lets the
        // waiting consumer leave on cancellation even when that provider is still running.
        let (responses, reply) = AsyncStream<Result<ArchivePreviewModel, EngineError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let listing = Task {
            // Sorting hundreds of thousands of names takes as long as reading them: the limit is for both.
            do { reply.yield(.success(await model(of: try await list(url), at: url))) }
            catch { reply.yield(.failure(EngineError(error))) }
            reply.finish()
        }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            reply.finish()
        }
        defer {
            listing.cancel()
            deadline.cancel()
            reply.finish()
        }
        var iterator = responses.makeAsyncIterator()
        let result = await iterator.next()
        if Task.isCancelled { throw CancellationError() }
        switch result {
        case nil:
            return fallback(.tooSlow)
        case .failure(let error) where error.failure == .passwordRequired || error.failure == .wrongPassword:
            return fallback(.encrypted)
        case .failure(let error):
            let message = DiskImageCheck.explain(error, for: url).message
            let isLocked = DiskImageCheck.isDiskImage(url) && DiskImageCheck.isEncrypted(url)
            return fallback(isLocked ? .encryptedDiskImage(message) : .unreadable(message))
        case .success(let model):
            return .listed(model)
        }
    }

    @concurrent
    private static func model(of listing: ArchiveListing, at url: URL) async -> ArchivePreviewModel {
        ArchivePreviewModel(archive: Archive(listing: listing, url: url))
    }
}
