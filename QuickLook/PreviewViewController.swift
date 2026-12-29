import AppKit
import OSLog
import QuickLookUI
import SwiftUI

/// Stow's Quick Look extension: Space on an archive in Finder lists it (never extracts) and shows
/// the tree with a one-line Checkup. Quick Look extensions may not launch processes, so it uses
/// the sandboxed engine it shares with Stow (`EngineHost`) and sends it the file as a handle.
final class PreviewViewController: NSViewController, QLPreviewingController {
    nonisolated private static let log = Logger(subsystem: "app.stow.Stow.QuickLook", category: "preview")

    private var preparation: Task<ArchivePreviewContent, any Error>?
    private var generation = UUID()

    override func loadView() {
        view = NSView()
        preferredContentSize = CGSize(width: 640, height: 480)
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let start = ContinuousClock.now
        preparation?.cancel()
        view.subviews.forEach { $0.removeFromSuperview() }
        let token = UUID()
        generation = token
        let task = Task { try await ArchivePreviewLoader.load(url) { try await ArchiveEngine.shared.list($0) } }
        preparation = task
        defer { if generation == token { preparation = nil } }
        let content = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard generation == token else { throw CancellationError() }
        try Task.checkCancellation()
        switch content {
        case .listed(let model):
            Self.log.info("Listed \(url.lastPathComponent, privacy: .public): \(model.fileCount) files in \(ContinuousClock.now - start, privacy: .public)")
        case .fallback(let fallback):
            Self.log.info("Fallback for \(url.lastPathComponent, privacy: .public): \(fallback.title, privacy: .public) — \(fallback.message, privacy: .public)")
        }
        var preview = ArchivePreview(content: content)
        if !Self.isOpenedByStow(url) { preview.openInStow = { await Self.openInStow(url) } }
        let host = NSHostingView(rootView: preview)
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// Whether Stow is the app for this file already. The panel has its own button for that app, just above the
    /// preview, and two of them did the same. For most archives it says Uncompress or Mount instead.
    private static func isOpenedByStow(_ url: URL) -> Bool {
        guard let opener = NSWorkspace.shared.urlForApplication(toOpen: url) else { return false }
        let stow = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return opener.standardizedFileURL == stow.standardizedFileURL
            || Bundle(url: opener)?.bundleIdentifier.map { $0 == Bundle(url: stow)?.bundleIdentifier } ?? false
    }

    /// macOS lets a Quick Look preview open nothing, neither a file nor a link nor an app (`lsopen` in its
    /// sandbox), so the engine does it. It's an ordinary sandboxed service, and gets into the file with what
    /// this extension passes on.
    private static func openInStow(_ url: URL) async -> Bool {
        do {
            try await ArchiveEngine.shared.openInStow(url)
            return true
        } catch {
            log.error("Open in Stow failed: \(error.message, privacy: .public)")
            return false
        }
    }
}
