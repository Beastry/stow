import Foundation

/// Opening a file that's still arriving gives a truncated archive and a confusing error. Browsers
/// name unfinished downloads with a suffix; anything else still growing is waited for briefly.
enum DownloadCheck {
    static let partialSuffixes = ["download", "crdownload", "part", "partial", "opdownload", "filepart"]

    static func isPartial(_ url: URL) -> Bool {
        partialSuffixes.contains(url.pathExtension.lowercased())
    }

    /// Throws for an unfinished browser download; waits (up to `limit`) while the size keeps changing.
    static func waitUntilComplete(_ url: URL, limit: Duration = .seconds(30)) async throws(EngineError) {
        if isPartial(url) {
            throw EngineError(.failed, String(localized: "“\(url.lastPathComponent)” is still downloading. Open it again once the download has finished."))
        }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        guard let modified = values?.contentModificationDate, modified.timeIntervalSinceNow > -3 else { return }
        let deadline = ContinuousClock.now + limit
        var size = url.fileSize
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(700))
            if Task.isCancelled { throw EngineError(.cancelled) }
            let now = url.fileSize
            if now == size { return }
            size = now
        }
        throw EngineError(.failed, String(localized: "“\(url.lastPathComponent)” is still being written. Open it again once it’s complete."))
    }
}
