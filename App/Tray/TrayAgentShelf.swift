import Foundation

/// Holds the Tray's rows, identities, and sandbox access while `Stow.app` is absent (#393).
///
/// Pure Foundation so both `StowTrayAgent` and `StowTests` exercise the exact same drop,
/// deduplication, rename, deletion, and offline-volume recovery logic without AppKit UI state.
@MainActor
final class TrayAgentShelf {
    final class Entry {
        let id: UUID
        var name: String
        var size: Int64
        var isFolder: Bool
        var url: URL
        var identity: TrayFileIdentity?
        var availability: TrayAvailability
        var selected: Bool
        /// Monotonic revision when this entry was added or relinked via a drop onto the agent.
        var lastDropRevision: UInt64 = 0
        /// Security scope held by the agent while the entry is on the shelf.
        private(set) var scopedURL: URL?
        /// Tracks same-volume moves/renames without keeping an open file descriptor (so eject succeeds).
        private(set) var fileReference: CFURL?
        /// Agent-scoped `.withSecurityScope` bookmark made while a drop/transfer grant is live.
        var localBookmark: Data?
        /// Opaque `Stow.app`-scoped bookmark carried across idle cycles without touching it.
        var hostBookmark: Data?

        init(id: UUID = UUID(), name: String, size: Int64, isFolder: Bool, url: URL,
             identity: TrayFileIdentity?, availability: TrayAvailability, selected: Bool,
             scopedURL: URL? = nil, fileReference: CFURL? = nil,
             localBookmark: Data? = nil, hostBookmark: Data? = nil) {
            self.id = id
            self.name = name
            self.size = size
            self.isFolder = isFolder
            self.url = url
            self.identity = identity
            self.availability = availability
            self.selected = selected
            self.scopedURL = scopedURL
            self.fileReference = fileReference
            self.localBookmark = localBookmark
            self.hostBookmark = hostBookmark
        }

        func replaceScope(_ next: URL?) {
            if let current = scopedURL {
                if current == next {
                    next?.stopAccessingSecurityScopedResource()
                    return
                }
                current.stopAccessingSecurityScopedResource()
            }
            scopedURL = next
        }

        func refreshFileReference(for url: URL) {
            fileReference = CFURLCreateFileReferenceURL(nil, url as CFURL, nil)?.takeRetainedValue()
        }

        func refreshLocalBookmark(for url: URL) {
            if let data = try? url.bookmarkData(options: .withSecurityScope) {
                localBookmark = data
            }
        }

        deinit {
            scopedURL?.stopAccessingSecurityScopedResource()
        }
    }

    private(set) var entries: [Entry] = []
    var anchorID: UUID?
    var placement: CGRect?
    var isPinned = false
    var settings = TrayAgentSettings()
    /// Incremented on every drop accepted by the agent so mid-wake drops can be flushed accurately.
    private(set) var dropRevision: UInt64 = 0

    var isEmpty: Bool { entries.isEmpty }

    /// Replaces the shelf from a handoff snapshot. Resolves each row independently so one missing
    /// or offline row never prevents valid sibling rows from loading.
    func load(_ snapshot: TrayHandoffSnapshot,
              lookup: (TrayFileIdentity) -> TrayLocator.Lookup? = TrayLocator.lookUp) {
        // Release existing entries' security scopes before resolving fresh bookmarks so
        // `resolveTransferBookmark` doesn't skip scope acquisition while old entries hold access.
        entries.removeAll()
        entries = snapshot.rows.map { makeEntry(from: $0, lookup: lookup) }
        anchorID = snapshot.anchorID
        placement = snapshot.placement
        isPinned = snapshot.isPinned
        settings = snapshot.settings
    }

    private func makeEntry(from row: TrayHandoffRow,
                           lookup: (TrayFileIdentity) -> TrayLocator.Lookup?) -> Entry {
        if let bookmark = row.transferBookmark,
           let resolved = TrayHandoffChannel.resolveTransferBookmark(bookmark, expectedIdentity: row.identity) {
            let url = resolved.url
            let values = try? URL(filePath: url.path).resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey])
            let isFolder = values?.isDirectory == true && values?.isPackage != true
            let size = isFolder ? 0 : Int64(values?.fileSize ?? Int(row.size))
            let availability: TrayAvailability = TrayLocator.isInTrash(url) ? .inTrash : .available
            let entry = Entry(
                id: row.id,
                name: url.lastPathComponent,
                size: size,
                isFolder: isFolder,
                url: url,
                identity: resolved.identity ?? row.identity,
                availability: availability,
                selected: row.selected,
                scopedURL: resolved.scopedURL,
                hostBookmark: row.hostBookmark
            )
            if availability.isAvailable {
                entry.refreshFileReference(for: url)
                entry.refreshLocalBookmark(for: url)
            }
            return entry
        }

        // No transfer bookmark, or resolution failed (e.g. file vanished or volume went offline).
        // Preserve the row with its identity and opaque host bookmark so Stow can display and recover it.
        var availability = row.availability
        var url = row.url
        var name = row.name
        if availability.isAvailable {
            let outcome = TrayLocator.locate(url, identity: row.identity, bookmark: nil, lookup: lookup)
            switch outcome {
            case .available(let found):
                found.scope?.stopAccessingSecurityScopedResource()
                // Without a transfer grant in a sandboxed agent, report as noAccess only if unreadable.
                availability = TrayLocator.isReadable(found.url.path) ? .available : .noAccess
                url = found.url
                name = found.url.lastPathComponent
            case .unavailable(let state, let place):
                availability = state
                if let place {
                    url = place
                    name = place.lastPathComponent
                }
            }
        }
        return Entry(
            id: row.id,
            name: name,
            size: row.size,
            isFolder: row.isFolder,
            url: url,
            identity: row.identity,
            availability: availability,
            selected: row.selected,
            hostBookmark: row.hostBookmark
        )
    }

    /// Accepts files dropped onto the agent's status icon, matching `TrayController.add(_:)`:
    /// deduplicates by standardized path and file identity, relinking an existing row when the
    /// same file is dropped again after a rename, move, or temporary unavailability.
    @discardableResult
    func acceptDrops(_ urls: [URL]) -> [Entry] {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return [] }
        dropRevision += 1
        let revision = dropRevision

        var touched: [Entry] = []
        var seenInDrop = Set<String>()
        for url in fileURLs {
            let standardPath = url.standardizedFileURL.path
            guard seenInDrop.insert(standardPath).inserted else { continue }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey])
            let isFolder = values?.isDirectory == true && values?.isPackage != true
            let size = isFolder ? 0 : Int64(values?.fileSize ?? 0)
            let identity = TrayFileIdentity(of: url)

            if let existing = entries.first(where: { entry in
                if let identity, let existingID = entry.identity, existingID.isSame(as: identity) {
                    return true
                }
                return entry.url.standardizedFileURL.path == standardPath
            }) {
                // Re-dropping a known file (even after rename or unavailability) refreshes its grant.
                existing.url = url
                existing.name = url.lastPathComponent
                existing.isFolder = isFolder
                if !isFolder { existing.size = size }
                if let identity { existing.identity = identity }
                existing.availability = TrayLocator.isInTrash(url) ? .inTrash : .available
                existing.refreshFileReference(for: url)
                existing.refreshLocalBookmark(for: url)
                existing.lastDropRevision = revision
                touched.append(existing)
                continue
            }

            let entry = Entry(
                name: url.lastPathComponent,
                size: size,
                isFolder: isFolder,
                url: url,
                identity: identity,
                availability: TrayLocator.isInTrash(url) ? .inTrash : .available,
                selected: false
            )
            entry.refreshFileReference(for: url)
            entry.refreshLocalBookmark(for: url)
            entry.lastDropRevision = revision
            entries.append(entry)
            touched.append(entry)
        }
        return touched
    }

    /// Exports one row without ever failing the batch (#393 release blocker fix).
    func exportRow(_ entry: Entry,
                   lookup: (TrayFileIdentity) -> TrayLocator.Lookup? = TrayLocator.lookUp) -> TrayHandoffRow {
        let outcome = TrayLocator.locate(entry.url, identity: entry.identity,
                                         bookmark: entry.localBookmark, lookup: lookup)
        switch outcome {
        case .available(let found):
            entry.url = found.url
            entry.name = found.url.lastPathComponent
            entry.isFolder = found.isFolder
            if !found.isFolder { entry.size = found.size }
            if let id = found.identity { entry.identity = id }
            if let scope = found.scope { entry.replaceScope(scope) }
            entry.availability = .available

            if let transferBookmark = TrayHandoffChannel.makeTransferBookmark(for: found.url) {
                return TrayHandoffRow(
                    id: entry.id,
                    name: entry.name,
                    size: entry.size,
                    isFolder: entry.isFolder,
                    path: entry.url.path,
                    identity: entry.identity,
                    availability: .available,
                    transferBookmark: transferBookmark,
                    hostBookmark: entry.hostBookmark,
                    selected: entry.selected
                )
            }
            // Vanished between locate() and bookmarkData(): preserve as missing rather than throwing.
            entry.availability = .missing
            return TrayHandoffRow(
                id: entry.id,
                name: entry.name,
                size: entry.size,
                isFolder: entry.isFolder,
                path: entry.url.path,
                identity: entry.identity,
                availability: .missing,
                transferBookmark: nil,
                hostBookmark: entry.hostBookmark,
                selected: entry.selected
            )

        case .unavailable(let state, let place):
            // Fallback: if a same-volume rename kept the CFURL file reference readable, recover it.
            if state == .noAccess, let identity = entry.identity, let ref = entry.fileReference,
               let resolved = CFURLCreateFilePathURL(nil, ref, nil)?.takeRetainedValue() as URL?,
               TrayFileIdentity(of: resolved)?.isSame(as: identity) == true,
               !TrayLocator.isInTrash(resolved),
               TrayLocator.isReadable(resolved.path),
               let transferBookmark = TrayHandoffChannel.makeTransferBookmark(for: resolved) {
                entry.url = resolved
                entry.name = resolved.lastPathComponent
                entry.availability = .available
                return TrayHandoffRow(
                    id: entry.id,
                    name: entry.name,
                    size: entry.size,
                    isFolder: entry.isFolder,
                    path: entry.url.path,
                    identity: entry.identity,
                    availability: .available,
                    transferBookmark: transferBookmark,
                    hostBookmark: entry.hostBookmark,
                    selected: entry.selected
                )
            }

            entry.availability = state
            if let place {
                entry.url = place
                entry.name = place.lastPathComponent
            }
            entry.replaceScope(nil)
            return TrayHandoffRow(
                id: entry.id,
                name: entry.name,
                size: entry.size,
                isFolder: entry.isFolder,
                path: entry.url.path,
                identity: entry.identity,
                availability: state,
                transferBookmark: nil,
                hostBookmark: entry.hostBookmark,
                selected: entry.selected
            )
        }
    }

    /// Exports the complete shelf for waking or adopting into `Stow.app`. Never throws.
    func exportSnapshot(lookup: (TrayFileIdentity) -> TrayLocator.Lookup? = TrayLocator.lookUp) -> TrayHandoffSnapshot {
        TrayHandoffSnapshot(
            rows: entries.map { exportRow($0, lookup: lookup) },
            anchorID: anchorID,
            placement: placement,
            isPinned: isPinned,
            settings: settings
        )
    }

    /// Exports only rows added or relinked after `revision` (drops arriving while `Stow.app` was launching).
    func exportDrops(after revision: UInt64,
                     lookup: (TrayFileIdentity) -> TrayLocator.Lookup? = TrayLocator.lookUp) -> [TrayHandoffRow] {
        entries.filter { $0.lastDropRevision > revision }.map { exportRow($0, lookup: lookup) }
    }
}
