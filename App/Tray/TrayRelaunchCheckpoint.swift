import Darwin
import Foundation
import OSLog

/// Keeps the Tray's rows across a quit that Stow makes to relaunch itself: a language restart
/// (`AppRestart`) or Install and Relaunch for an update (#437, #440). Stow writes them to a file
/// in its container as it quits, and the Stow that starts next takes them back and deletes it.
/// An ordinary Quit still empties the Tray.
nonisolated enum TrayRelaunchCheckpoint {
    /// How long a written checkpoint is good for. A relaunch takes seconds; one that never
    /// happened mustn't bring the rows back at some later, ordinary launch.
    static let lifetime: TimeInterval = 10 * 60
    static let currentVersion = 1

    struct Saved: Codable, Equatable, Sendable {
        var version: Int
        var saved: Date
        var snapshot: TrayHandoffSnapshot
    }

    private static let log = Logger(subsystem: "app.stow.Stow", category: "tray")

    /// In Stow's container. The rows' bookmarks give access to their files, so only Stow may read it.
    static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "Tray Relaunch.json", directoryHint: .notDirectory)
    }

    static func save(_ snapshot: TrayHandoffSnapshot, to url: URL = defaultURL, now: Date = .now) throws {
        let data = try JSONEncoder().encode(Saved(version: currentVersion, saved: now, snapshot: snapshot))
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = url.deletingLastPathComponent()
            .appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)", directoryHint: .notDirectory)
        guard manager.createFile(atPath: partial.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: partial.path])
        }
        guard rename(partial.path, url.path) == 0 else {
            let code = errno
            try? manager.removeItem(at: partial)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// Reads and deletes the checkpoint: nil when there's none, or it's too old, unreadable or from
    /// an unknown version.
    static func take(from url: URL = defaultURL, now: Date = .now) -> TrayHandoffSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data),
              saved.version == currentVersion else {
            log.error("Ignored an unreadable Tray relaunch checkpoint")
            return nil
        }
        // A clock set back a little still counts; a checkpoint from the future doesn't.
        let age = now.timeIntervalSince(saved.saved)
        guard age > -60, age < lifetime else {
            log.info("Ignored a Tray relaunch checkpoint from \(Int(age), privacy: .public) s ago")
            return nil
        }
        return saved.snapshot
    }
}

extension TrayController {
    /// From `applicationWillTerminate` when Stow quits to relaunch itself, after its quit checks.
    func saveForRelaunch(to url: URL = TrayRelaunchCheckpoint.defaultURL) {
        guard isEnabled else { return }
        let snapshot = exportSnapshot()
        guard !snapshot.rows.isEmpty else { return }
        do {
            try TrayRelaunchCheckpoint.save(snapshot, to: url)
        } catch {
            Logger(subsystem: "app.stow.Stow", category: "tray")
                .error("Could not keep the Tray for the relaunch: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// At launch: brings back the rows a relaunch kept, beside any already here.
    func restoreAfterRelaunch(from url: URL = TrayRelaunchCheckpoint.defaultURL, now: Date = .now) {
        guard let snapshot = TrayRelaunchCheckpoint.take(from: url, now: now) else { return }
        restore(snapshot, replaceExisting: false)
    }
}
