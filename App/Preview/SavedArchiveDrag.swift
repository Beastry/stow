import AppKit
import SwiftUI

/// Drags the archive file itself out of Archive Info and Glance's header, as a title bar's proxy
/// icon would (#452). The Browser removes the system title (`ArchiveTitleMenu` takes its place),
/// and the proxy icon goes with it, so the window's represented file gives nothing to drag.
///
/// The pasteboard carries the saved file's own URL, copy only: the receiver reads the original,
/// so the name, metadata and quarantine come along and name collisions are the receiver's to
/// settle. Nothing is written, moved or deleted here. The drag keeps the file it started from,
/// whatever the window shows, closes or saves afterwards.
final class SavedArchiveDrag: NSObject, NSDraggingSource {
    /// What a window has to drag right now.
    struct Offer: Equatable {
        let url: URL
        /// Edits are pending: the saved file is what goes, and the drag says so.
        let leavesOutEdits: Bool

        var name: String { url.lastPathComponent }

        var help: String {
            leavesOutEdits
                ? String(localized: "Drag a copy of the last saved archive to Finder or another app. Your unsaved changes aren’t in it.")
                : String(localized: "Drag a copy of this archive to Finder or another app")
        }
    }

    /// Why a press that would have dragged doesn't.
    enum Refusal: Error, Equatable {
        case missing, changed, split

        func message(_ name: String) -> String {
            switch self {
            case .missing: String(localized: "“\(name)” isn’t where it was when Stow opened it, so it can’t be dragged from here.")
            case .changed: String(localized: "“\(name)” changed on disk after Stow opened it. Open it again to drag it.")
            case .split: String(localized: "“\(name)” is one part of a split archive. Drag all its parts together from Finder.")
            }
        }
    }

    /// The drag in flight. It holds itself: its window may close before the drop.
    private(set) static var current: SavedArchiveDrag?

    let offer: Offer
    private let isScoped: Bool

    init(_ offer: Offer) {
        self.offer = offer
        isScoped = offer.url.startAccessingSecurityScopedResource()
    }

    isolated deinit {
        if isScoped { offer.url.stopAccessingSecurityScopedResource() }
    }

    /// Checked as the drag starts, against the file as it was opened or last saved: a file that's
    /// gone, or that something else has replaced, isn't the archive on show.
    static func check(_ url: URL, identity: FileIdentity?) throws(Refusal) {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .missing }
        if let identity, (try? FileIdentity(of: url)) != identity { throw .changed }
        if hasSiblingParts(url) { throw .split }
    }

    /// A set whose main file has an ordinary name: "photos.zip" with "photos.z01", or "photos.rar"
    /// with "photos.r00", beside it.
    private static func hasSiblingParts(_ url: URL) -> Bool {
        let first: String
        switch url.pathExtension.lowercased() {
        case "zip": first = "z01"
        case "rar": first = "r00"
        default: return false
        }
        let stem = url.deletingPathExtension()
        return [first, first.uppercased()].contains { FileManager.default.fileExists(atPath: stem.appendingPathExtension($0).path) }
    }

    /// "name.7z.001", "name.z01", "name.r00", "name.part2.rar": one file of several.
    static func isSplitPart(_ name: String) -> Bool {
        name.lowercased().range(of: #"\.(\d{3,}|z\d+|r\d+)$|(^|\.)part\d+\."#, options: .regularExpression) != nil
    }

    // MARK: Session

    var pasteboardWriter: any NSPasteboardWriting { offer.url as NSURL }

    /// Starts from `view`, with the file's icon where the press was.
    func begin(from view: NSView, event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: pasteboardWriter)
        dress(item, at: view.convert(event.locationInWindow, from: nil), appearance: view.effectiveAppearance)
        started()
        let session = view.beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func started() {
        Self.current = self
        DragActivity.began(self)
    }

    func finished() {
        DragActivity.ended(self)
        if Self.current === self { Self.current = nil }
    }

    /// Finder's icon and the file's name, as a proxy icon lifts them. With edits pending a second
    /// line says what's left out, so it's in view for the whole drag.
    private func dress(_ item: NSDraggingItem, at point: NSPoint, appearance: NSAppearance) {
        let side: CGFloat = 32
        let icon = NSWorkspace.shared.icon(forFile: offer.url.path)
        let label = DragLabel.image(offer.name, maxWidth: 280,
                                    detail: offer.leavesOutEdits ? String(localized: "Without your unsaved changes") : nil,
                                    appearance: appearance)
        let height = max(side, label.size.height)
        let frame = NSRect(x: point.x - side / 2, y: point.y - height / 2,
                           width: side + Space.s + label.size.width, height: height)
        item.draggingFrame = frame
        item.imageComponentsProvider = {
            let iconComponent = NSDraggingImageComponent(key: .icon)
            iconComponent.contents = icon
            iconComponent.frame = NSRect(x: 0, y: (height - side) / 2, width: side, height: side)
            let labelComponent = NSDraggingImageComponent(key: .label)
            labelComponent.contents = label
            labelComponent.frame = NSRect(x: side + Space.s, y: (height - label.size.height) / 2,
                                          width: label.size.width, height: label.size.height)
            return [iconComponent, labelComponent]
        }
    }

    // Copy only, inside Stow and out: ⌘ can't turn it into a move, and the Trash refuses it.
    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    nonisolated func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                                     operation: NSDragOperation) {
        // AppKit ends the session on the main thread.
        MainActor.assumeIsolated { finished() }
    }
}

extension BrowserModel {
    /// The saved archive this window can hand over: a file on disk that is the whole archive.
    /// Samples have no file. An archive opened inside another has no saved file of its own, and
    /// the badge names that inner archive, so it offers nothing rather than the outer one. While
    /// a Save is replacing the file, neither version is certain.
    var savedArchiveOffer: SavedArchiveDrag.Offer? {
        guard !isClosed, levels.count == 1, let root = levels.first, let url = root.archive.source?.url,
              url.isFileURL, !root.edits.isSaving, root.archive.source?.volumes == nil,
              !SavedArchiveDrag.isSplitPart(url.lastPathComponent) else { return nil }
        return SavedArchiveDrag.Offer(url: url, leavesOutEdits: root.edits.isEdited)
    }

    /// The drag for the offer as it stands now, or nil after saying why there isn't one.
    func savedArchiveDrag() -> SavedArchiveDrag? {
        guard let offer = savedArchiveOffer, let root = levels.first else { return nil }
        let drag = SavedArchiveDrag(offer)
        do {
            try SavedArchiveDrag.check(offer.url, identity: root.edits.identity)
            return drag
        } catch {
            root.edits.message = error.message(offer.name)
            return nil
        }
    }
}

/// The archive's format badge, which drags the saved archive where there is one to drag.
struct ArchiveBadge: View {
    let model: BrowserModel
    var height: CGFloat = 40

    var body: some View {
        let offer = model.savedArchiveOffer
        FormatBadge(format: model.archive.format, height: height)
            .overlay { if let offer { SavedArchiveHandle(model: model, help: offer.help) } }
            // With nothing to drag, a press belongs to what's behind (Glance's header moves the window).
            .allowsHitTesting(offer != nil)
            .pointerStyle(offer == nil ? nil : .grabIdle)
    }
}

/// AppKit's side of the badge: a press that moves becomes the drag.
private struct SavedArchiveHandle: NSViewRepresentable {
    let model: BrowserModel
    let help: String

    func makeNSView(context: Context) -> SavedArchiveHandleView { SavedArchiveHandleView() }

    func updateNSView(_ view: SavedArchiveHandleView, context: Context) {
        view.model = model
        view.toolTip = help
    }
}

final class SavedArchiveHandleView: NSView {
    weak var model: BrowserModel?
    private var press: NSEvent?
    /// Tests and design review stand in for the drag session, which needs a real mouse.
    var beginDrag: (SavedArchiveDrag, NSView, NSEvent) -> Void = { $0.begin(from: $1, event: $2) }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { false }

    override func mouseDown(with event: NSEvent) { press = event }

    override func mouseDragged(with event: NSEvent) {
        guard let press, hypot(event.locationInWindow.x - press.locationInWindow.x,
                               event.locationInWindow.y - press.locationInWindow.y) > 4 else { return }
        // One gesture, one drag or one refusal.
        self.press = nil
        if let drag = model?.savedArchiveDrag() { beginDrag(drag, self, press) }
    }

    override func mouseUp(with event: NSEvent) { press = nil }
}
