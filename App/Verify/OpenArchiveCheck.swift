import Foundation

extension AppState {
    /// File › Verify Archive: the saved file behind this window. Edits that aren't saved stay as
    /// they are, neither saved nor discarded, and the result says they weren't part of it.
    func verifyOpenArchive() {
        guard let request = browser?.checkOfSavedArchive() else { return }
        verify.enqueue([request])
    }

    /// Several archives, one after another. One that's open in a window counts as that window's.
    func verifyArchives(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let session = sessionInCharge
        session.presentArchive()
        session.verify.enqueue(SplitArchive.archives(from: urls).map { checkOfOpenArchive($0) ?? VerifyQueue.Request(url: $0) })
    }

    /// What to check when a window has this file open, with its password and pending edits.
    func checkOfOpenArchive(_ url: URL) -> VerifyQueue.Request? {
        let path = url.standardizedFileURL.path
        return workspace.archiveSessions.compactMap(\.browser)
            .first { $0.savedArchiveURL?.standardizedFileURL.path == path }?
            .checkOfSavedArchive()
    }
}

extension BrowserModel {
    /// The archive file this window opened, whichever folder or inner archive it's showing.
    var savedArchiveURL: URL? { levels.first?.archive.source?.url }

    var canVerifySavedArchive: Bool {
        savedArchiveURL != nil && !isListing && levels.first?.edits.isSaving == false
    }

    func checkOfSavedArchive() -> VerifyQueue.Request? {
        guard canVerifySavedArchive, let root = levels.first, let url = savedArchiveURL else { return nil }
        let identity = root.edits.identity
        return VerifyQueue.Request(url: url, leavesOutEdits: root.edits.isEdited, password: root.password, isOpen: true) { [weak self, weak root] result, password in
            guard let self, !self.isClosed, let root, self.levels.first === root else { return }
            if let password { self.rememberPassword(password, in: root) }
            // Only what's still open: not a file that was saved, reloaded or replaced since.
            guard root.archive.source?.url == url, root.edits.identity == identity, !root.edits.changedOnDisk,
                  let finding = Checkup.integrityFinding(result) else { return }
            root.savedArchive.record(integrity: finding)
            if !root.edits.isEdited { root.archive.record(integrity: finding) }
        }
    }
}

extension Checkup {
    /// What a check adds to Archive Info; nil when it couldn't say anything about the archive's data.
    static func integrityFinding(_ result: VerifyQueue.Job.Phase) -> CheckupFinding? {
        switch result {
        case .passed(let report): integrityFinding(report)
        case .failed(let failure) where failure.kind == .damaged:
            CheckupFinding(severity: .caution, title: failure.title, detail: failure.advice, isIntegrity: true)
        default: nil
        }
    }
}
