import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A new archive's items on their way to another folder of it (#564). They go nowhere else: the originals
/// are in Finder already, so the drag carries a type only this draft takes.
enum DraftDrag {
    nonisolated static let typeIdentifier = "app.stow.draft-selection"
    nonisolated static let type = UTType(exportedAs: typeIdentifier, conformingTo: .data)

    private static weak var draft: ArchiveDraft?
    private static var paths: Set<String> = []
    /// What the drag's own data says, so that a later one never moves these.
    private(set) static var token = ""

    /// A selected item brings the rest of the selection, any other goes alone, as in Finder.
    static func begin(_ path: String, in draft: ArchiveDraft) -> String {
        if !draft.selection.contains(path) { draft.selection = [path] }
        return begin(Set(MovePlan.outermost(Array(draft.selection))), of: draft)
    }

    @discardableResult
    static func begin(_ paths: Set<String>, of draft: ArchiveDraft, token: String = UUID().uuidString) -> String {
        self.draft = draft
        self.paths = paths
        self.token = token
        DragActivity.touch()
        return token
    }

    static func ended() {
        draft = nil
        paths = []
        token = ""
    }

    static func wouldMove(in draft: ArchiveDraft, to folder: String) -> Bool {
        self.draft === draft && draft.wouldMove(paths, into: folder)
    }

    @discardableResult
    static func drop(_ token: String?, on draft: ArchiveDraft, into folder: String) -> Bool {
        guard token == self.token, wouldMove(in: draft, to: folder) else { return false }
        let paths = paths
        ended()
        draft.moveItems(paths, into: folder)
        return true
    }

    static func provider(for path: String, in draft: ArchiveDraft) -> NSItemProvider {
        let token = begin(path, in: draft), provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .ownProcess) { done in
            done(Data(token.utf8), nil)
            return nil
        }
        return provider
    }
}

// MARK: - Names

/// An item's name, or the field it's being changed in.
struct DraftName: View {
    let draft: ArchiveDraft
    let node: DraftNode

    var body: some View {
        if draft.renamingPath == node.id {
            DraftNameField(draft: draft, path: node.id)
        } else {
            Text(verbatim: node.name)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

struct DraftNameField: View {
    let draft: ArchiveDraft
    let path: String

    var body: some View {
        RenameField(text: Binding { draft.renameText } set: { if draft.renamingPath == path { draft.renameText = $0 } },
                    commit: { draft.commitRename() }, cancel: { draft.cancelRename() },
                    left: { if draft.renamingPath == path { draft.finishRename() } })
            .frame(height: 22)
    }
}

// MARK: - Icons and columns

extension View {
    /// Drags the item, with the rest of the selection when it's selected.
    func draftDrag(_ draft: ArchiveDraft, node: DraftNode) -> some View {
        onDrag {
            guard draft.canArrange, draft.renamingPath == nil else { return NSItemProvider() }
            return DraftDrag.provider(for: node.id, in: draft)
        } preview: {
            DraftDragPreview(file: node.file, name: node.name, count: draft.selection.contains(node.id) ? draft.selection.count : 1)
        }
        .draftDragsStayInside()
    }

    /// Finder made a file called "data" of an item let go there: what a drag carries counts as a file's contents,
    /// and has to for SwiftUI to hand it to a folder here.
    func draftDragsStayInside() -> some View {
        dragConfiguration(DragConfiguration(operationsWithinApp: .init(allowCopy: true, allowMove: true),
                                            operationsOutsideApp: .init(allowCopy: false)))
    }

    /// Takes the draft's own items, and files from elsewhere, into `folder`.
    @ViewBuilder func draftDrop(_ draft: ArchiveDraft, folder: String, isEnabled: Bool = true,
                                edge: some Shape = RoundedRectangle(cornerRadius: 8)) -> some View {
        if isEnabled { modifier(DraftDrop(draft: draft, folder: folder, edge: edge)) } else { self }
    }
}

/// What's under the pointer: the item's icon and name, and how many go with it.
private struct DraftDragPreview: View {
    let file: PackFile
    let name: String
    let count: Int

    var body: some View {
        HStack(spacing: Space.s) {
            DraftIcon(file: file).frame(width: 18, height: 18)
            Text(verbatim: name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
            if count > 1 {
                Text(count, format: .number)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.selectionText)
                    .padding(.horizontal, 6)
                    .background(.selectionFill, in: .capsule)
            }
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xs)
    }
}

private struct DraftDrop<Edge: Shape>: ViewModifier {
    let draft: ArchiveDraft
    let folder: String
    let edge: Edge
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL, DraftDrag.type], delegate: DraftDropDelegate(draft: draft, folder: folder, isTargeted: $isTargeted))
            .overlay {
                if isTargeted { edge.stroke(.tint, lineWidth: 2).allowsHitTesting(false) }
            }
    }
}

struct DraftDropDelegate: DropDelegate {
    let draft: ArchiveDraft
    let folder: String
    @Binding var isTargeted: Bool

    private func isOwn(_ info: DropInfo) -> Bool { info.hasItemsConforming(to: [DraftDrag.type]) }

    /// Nothing lights up where a drop would do nothing.
    func validateDrop(info: DropInfo) -> Bool {
        DragActivity.touch()
        return isOwn(info) ? DraftDrag.wouldMove(in: draft, to: folder) : draft.canAdd
    }

    func dropEntered(info: DropInfo) { isTargeted = true }

    func dropExited(info: DropInfo) {
        DragActivity.touch()
        isTargeted = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: isOwn(info) ? .move : .copy) }

    func performDrop(info: DropInfo) -> Bool {
        DragActivity.touch()
        isTargeted = false
        if let own = info.itemProviders(for: [DraftDrag.type]).first {
            Task {
                let data: Data? = await withCheckedContinuation { continuation in
                    own.loadDataRepresentation(forTypeIdentifier: DraftDrag.typeIdentifier) { data, _ in continuation.resume(returning: data) }
                }
                DraftDrag.drop(data.map { String(decoding: $0, as: UTF8.self) }, on: draft, into: folder)
            }
            return true
        }
        let providers = info.itemProviders(for: [.fileURL])
        guard draft.canAdd, !providers.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in providers {
                let data: Data? = await withCheckedContinuation { continuation in
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in continuation.resume(returning: data) }
                }
                if let url = data.flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }), url.isFileURL { urls.append(url) }
            }
            await draft.add(urls, into: folder)
        }
        return true
    }
}

// MARK: - List

/// Sits behind the list: gives its table the draft's drags and drops, and brings a row into view.
struct DraftTable: NSViewRepresentable {
    let draft: ArchiveDraft
    @Binding var isTargeted: Bool
    /// `DraftBrowsing.scrollTarget`, so that a new one updates this view.
    let target: String?

    func makeNSView(context: Context) -> Watcher { Watcher(draft: draft) }

    func updateNSView(_ watcher: Watcher, context: Context) {
        watcher.draft = draft
        watcher.light = { if isTargeted != $0 { isTargeted = $0 } }
        watcher.install()
        watcher.show(target)
    }

    final class Watcher: NSView {
        /// Weak, as everything a closed window can keep (#441).
        weak var draft: ArchiveDraft?
        var light: (Bool) -> Void = { _ in }
        private weak var table: NSTableView?
        private var showing: Task<Void, Never>?

        init(draft: ArchiveDraft) {
            self.draft = draft
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                if let table { TableDataSource.uninstall(from: table) }
                table = nil
            } else {
                // The table is laid out beside this view a moment later.
                DispatchQueue.main.async { [weak self] in self?.install() }
            }
        }

        override func layout() {
            super.layout()
            install()
        }

        func install() {
            guard window != nil, let draft, let nearby = nearbyTable() else { return }
            if let table, table !== nearby { TableDataSource.uninstall(from: table) }
            table = nearby
            DraftTableDrags.install(on: nearby, draft: draft) { [weak self] in self?.light($0) }
        }

        /// The row comes with the next layouts; one just made is in no hurry to be there.
        func show(_ path: String?) {
            guard let path else { return }
            showing?.cancel()
            showing = Task { [weak self] in
                for _ in 0..<40 {
                    guard !Task.isCancelled, let self, let draft else { return }
                    let rows = draft.browsing.visible
                    guard let row = rows.firstIndex(where: { $0.id == path }) else { break }
                    if let table, table.numberOfRows == rows.count {
                        table.scrollRowToVisible(row)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if self?.draft?.browsing.scrollTarget == path { self?.draft?.browsing.scrollTarget = nil }
            }
        }

        isolated deinit {
            showing?.cancel()
            if let table { TableDataSource.uninstall(from: table) }
        }
    }
}

/// The new archive's list drags its rows and takes drops as an open archive's does (`ArchiveTableDragSource`):
/// into the folder whose row it's on, or anywhere else into the one on show.
final class DraftTableDrags: TableDataSource {
    private weak var draft: ArchiveDraft?
    private var light: (Bool) -> Void = { _ in }
    private var watch: Task<Void, Never>?
    /// One per gesture: the rows carry it before the session says it has begun.
    private var token = UUID().uuidString
    static let type = NSPasteboard.PasteboardType(DraftDrag.typeIdentifier)

    static func install(on table: NSTableView, draft: ArchiveDraft, light: @escaping (Bool) -> Void) {
        let source = install(on: table, accepting: [.fileURL, type]) { DraftTableDrags(original: $0, table: $1) }
        source?.draft = draft
        source?.light = light
    }

    /// The items the rows show, while the table and the draft agree on them.
    private func node(atRow row: Int, in outline: NSOutlineView) -> DraftNode? {
        guard let rows = draft?.browsing.visible, outline.numberOfRows == rows.count, rows.indices.contains(row) else { return nil }
        return rows[row]
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let draft, draft.canArrange, draft.renamingPath == nil,
              let node = node(atRow: outlineView.row(forItem: item), in: outlineView) else { return nil }
        // Nowhere else, as `draftDragsStayInside`, which a table doesn't heed.
        outlineView.setDraggingSourceOperationMask([], forLocal: false)
        let writer = NSPasteboardItem()
        writer.setString(token, forType: Self.type)
        return writer
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        guard let draft else { return }
        let rows = draggedItems.compactMap { item -> (row: Int, node: DraftNode)? in
            let row = outlineView.row(forItem: item)
            return node(atRow: row, in: outlineView).map { (row, $0) }
        }
        if let first = rows.first, rows.count == 1, !draft.selection.contains(first.node.id) { draft.selection = [first.node.id] }
        DraftDrag.begin(Set(MovePlan.outermost(rows.map(\.node.id))), of: draft, token: token)
        session.draggingFormation = .list
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.enumerateDraggingItems(options: [.clearNonenumeratedImages], for: outlineView,
                                       classes: [NSPasteboardItem.self], searchOptions: [:]) { item, index, _ in
            guard rows.indices.contains(index) else { return }
            let cell = outlineView.frameOfCell(atColumn: 0, row: rows[index].row), node = rows[index].node
            DragImage.dress(item, icon: node.file.source.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .data),
                            name: node.name, maxWidth: max(80, cell.width - 34), rowHeight: cell.height,
                            at: NSPoint(x: cell.minX + 6, y: cell.minY), appearance: outlineView.effectiveAppearance)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        DragActivity.touch()
        let ended = token
        token = UUID().uuidString
        // A drop on a folder in the path reads the drag's data after this.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if DraftDrag.token == ended { DraftDrag.ended() } }
    }

    /// Whether the drag is this draft's own, and what it does in `folder`.
    private func operation(for info: any NSDraggingInfo, into folder: String) -> NSDragOperation {
        guard let draft else { return [] }
        if info.draggingPasteboard.types?.contains(Self.type) == true {
            return DraftDrag.wouldMove(in: draft, to: folder) ? .move : []
        }
        return draft.canAdd && info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        DragActivity.touch()
        guard let draft else { return [] }
        let row = outlineView.row(at: outlineView.convert(info.draggingLocation, from: nil))
        let target = node(atRow: row, in: outlineView).flatMap { $0.file.isFolder ? $0.id : nil }
        let operation = operation(for: info, into: target ?? draft.browsing.folder)
        // On a folder's row the system lights the row; anywhere else the whole files area says so.
        outlineView.draggingDestinationFeedbackStyle = target == nil ? .none : .regular
        outlineView.setDropItem(target == nil ? nil : outlineView.item(atRow: row), dropChildIndex: NSOutlineViewDropOnItemIndex)
        showEdge(target == nil && operation != [])
        return operation
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        DragActivity.touch()
        showEdge(false)
        guard let draft else { return false }
        let target = item.flatMap { node(atRow: outlineView.row(forItem: $0), in: outlineView) }.flatMap { $0.file.isFolder ? $0.id : nil }
        let folder = target ?? draft.browsing.folder
        guard operation(for: info, into: folder) != [] else { return false }
        if info.draggingPasteboard.types?.contains(Self.type) == true {
            return DraftDrag.drop(info.draggingPasteboard.string(forType: Self.type), on: draft, into: folder)
        }
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        Task { await draft.add(urls, into: folder) }
        return true
    }

    /// A table says nothing when a drag leaves it, so this looks while the edge is lit.
    private func showEdge(_ isOn: Bool) {
        watch?.cancel()
        watch = nil
        light(isOn)
        guard isOn else { return }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, !Task.isCancelled else { return }
                if !dragIsOverTable { return showEdge(false) }
            }
        }
    }
}
