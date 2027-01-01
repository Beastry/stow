import AppKit
import SwiftUI

/// A native field so the initial selection excludes the extension, just like Finder. Staged
/// entries carry a quiet tag ("New" in the accent, "Renamed", "Replaced"); the grid shows it on
/// the size line instead (`showsState: false`), so it doesn't take the name's room.
struct EditingName: View {
    @Bindable var model: BrowserModel
    let entry: ArchiveEntry
    var showsState = true

    var body: some View {
        HStack(spacing: Space.xs) {
            if model.renamingPath == entry.path {
                // Its last text comes when the field goes, which another name may have caused.
                RenameField(text: Binding { model.renameText } set: { if model.renamingPath == entry.path { model.renameText = $0 } }, commit: { model.commitRename() }, cancel: { model.renamingPath = nil })
                    .frame(height: 22)
            } else {
                Text(entry.name).truncationMode(.middle)
            }
            if showsState, let state = model.editSession.state(for: entry.path) {
                EditingTag(state: state)
            }
        }
        .help(model.editSession.refusal(for: [entry.path]) ?? entry.name)
    }
}

/// "New" in the accent (something you added); "Renamed" and "Replaced" stay secondary.
struct EditingTag: View {
    let state: String

    var body: some View {
        Text(state)
            .font(.caption)
            .fixedSize()
            .foregroundStyle(Self.style(for: state))
    }

    static func style(for state: String) -> AnyShapeStyle {
        state == String(localized: "New") ? AnyShapeStyle(.accentText) : AnyShapeStyle(.secondary)
    }
}

struct RenameField: NSViewRepresentable {
    @Binding var text: String
    let commit: () -> Void
    let cancel: () -> Void
    /// The keyboard went elsewhere, for those who don't watch the clicks around the field.
    var left: () -> Void = {}

    /// The click being handled landed in a name's field: it places the cursor there, and isn't a
    /// click on the files.
    static var isUnderPointer: Bool {
        guard let event = NSApp.currentEvent, let window = event.window ?? NSApp.window(withWindowNumber: event.windowNumber) else { return false }
        return field(at: event.locationInWindow, in: window) != nil
    }

    static func field(at point: NSPoint, in window: NSWindow) -> NSTextField? {
        // The frame view has no superview, so window coordinates are its hit-test coordinates.
        var view = (window.contentView?.superview ?? window.contentView)?.hitTest(point)
        while let current = view, !(current is RenameTextField) { view = current.superview }
        return view as? RenameTextField
    }

    /// An input method (Pinyin, Kana…) is composing a word in a file's name: Esc is its key then. The views
    /// around the field get the key first.
    static var isComposing: Bool { Composition.editors.contains { $0.delegate is RenameTextField } }

    /// Takes the word as it stands into the name.
    static func finishComposing() { Composition.finish { $0.delegate is RenameTextField } }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = RenameTextField(string: text)
        field.delegate = context.coordinator
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .default
        field.setAccessibilityLabel(String(localized: "Rename"))
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) { context.coordinator.parent = self }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: RenameField
        private var taken: String
        init(_ parent: RenameField) { self.parent = parent; taken = parent.text }
        func controlTextDidChange(_ notification: Notification) { take(notification) }
        /// A word that was still being composed isn't a change until here.
        func controlTextDidEndEditing(_ notification: Notification) {
            take(notification)
            // Not while the view that takes the field away is being updated.
            DispatchQueue.main.async { [parent] in parent.left() }
        }
        private func take(_ notification: Notification) {
            guard let text = (notification.object as? NSTextField)?.stringValue, text != taken else { return }
            taken = text
            parent.text = text
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Tab finishes the name as Return does: moving on left the field open without the keyboard.
            if [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)),
                #selector(NSResponder.insertBacktab(_:))].contains(selector) { parent.commit(); return true }
            if selector == #selector(NSResponder.cancelOperation(_:)) { parent.cancel(); return true }
            return false
        }
    }
}

/// Table cells can be created before they join a window. Request focus after attachment,
/// rather than losing the only request while SwiftUI is still building a detached cell.
final class RenameTextField: NSTextField {
    private var tookInitialFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !tookInitialFocus else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !tookInitialFocus, let window,
                  window.makeFirstResponder(self), let editor = currentEditor() else { return }
            tookInitialFocus = true
            let stem = (stringValue as NSString).deletingPathExtension
            editor.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
        }
    }
}

/// The bars that sit over the path bar while an archive has staged edits. A plain solid bar,
/// like the legacy-names banner: it's part of the window, not a floating control.
enum EditingBar {
    static let height: CGFloat = 44
}

/// "3 unsaved changes" with Revert and Save, the one prominent button. While saving, the bar
/// shows the shared activity label instead, and nothing else can be pressed. The full window keeps
/// Save in its title bar (`ArchiveEditingControls`), so its bar leaves Save out: one Save, where
/// it was before anything changed. Glance has no title bar and keeps it here.
struct UnsavedChangesBar: View {
    let model: BrowserModel
    var showsSave = true

    var body: some View {
        let edits = model.editSession
        HStack(spacing: Space.s) {
            if edits.isSaving {
                // The shared label sizes to its words; a narrow window gets the short ones.
                ViewThatFits(in: .horizontal) {
                    ActivityLabel(phase: .running(edits.progress), title: String(localized: "Saving “\(edits.name)”"))
                    ActivityLabel(phase: .running(edits.progress), title: String(localized: "Saving…"))
                }
                Spacer(minLength: 0)
            } else {
                // Longest first; the icon goes before the words are cut.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.s) {
                        icon
                        Text(edits.summary).fontWeight(.medium)
                        Text("Nothing changes on disk until you save.").foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    HStack(spacing: Space.s) {
                        icon
                        Text(edits.summary).fontWeight(.medium)
                    }
                    .fixedSize()
                    Text(edits.summary).fontWeight(.medium).fixedSize()
                    Text(edits.summary).fixedSize()
                    Text(edits.summary).truncationMode(.tail)
                }
                .help(edits.summary + " " + String(localized: "Nothing changes on disk until you save."))
                Spacer(minLength: 0)
                Group {
                    Button("Revert") { model.revertEdits() }
                        .help("Drop every unsaved change")
                    if showsSave {
                        Button("Save") { Task { await model.saveEdits() } }
                            .buttonStyle(.borderedProminent)
                            .help("Write the changes into “\(edits.name)”")
                    }
                }
                .fixedSize()
            }
        }
        .font(.callout)
        .lineLimit(1)
        .padding(.horizontal, Space.m)
        .frame(height: EditingBar.height)
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibleBar()
        .overlay(alignment: .top) { Divider() }
    }

    private var icon: some View {
        Image(systemName: "pencil.circle.fill")
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

/// The title bar's editing (#216): Delete for the selection, Save for the archive, there from the
/// start so editing is found before the first edit rather than after. Nothing to do reads as
/// disabled, never as missing. Save takes the accent and its name while there's something to
/// save, like the bar's Save did. Both are system symbols, so they share one weight and size:
/// trash for Delete, an arrow into a box for Save, as the save confirmation shows (#242). Delete
/// stays quiet, since it only stages a change. Read-only archives keep Delete pressable so it can
/// say why (as Edit › Delete does), with Extract and Repack.
struct ArchiveEditingControls: View {
    let model: BrowserModel

    var body: some View {
        let edits = model.editSession
        let selection = Array(model.selection)
        Button {
            edits.delete(selection)
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(!edits.canDelete(selectionIsEmpty: selection.isEmpty, archiveOwnsFocus: true))
        .help(deleteHelp(selection))
        .accessibilityLabel(String(localized: "Delete"))

        // Says its name while there's something to save (`ToolbarNamedAction`). The arrow goes
        // into the box; Extract All's (`arrow.up.bin`) comes out of it. A custom disk couldn't match
        // the system symbols beside it (#242).
        ToolbarNamedAction("Save", systemImage: "square.and.arrow.down", isNamed: edits.canSave) {
            Task { await model.saveEdits() }
        }
        .help(saveHelp)
        .accessibilityLabel(String(localized: "Save Changes"))
    }

    private func deleteHelp(_ selection: [String]) -> String {
        let edits = model.editSession
        if edits.format == nil { return edits.readOnlyReason }
        if let refusal = edits.refusal(for: selection) { return refusal }
        if selection.isEmpty { return String(localized: "Select files to delete them from the archive") }
        return String(localized: "Delete the selection from the archive. Nothing changes on disk until you save.")
    }

    private var saveHelp: String {
        let edits = model.editSession
        if edits.format == nil { return edits.readOnlyReason }
        if edits.isSaving { return String(localized: "Saving…") }
        if edits.isGone { return EngineError(.fileGone).message }
        if edits.showsExternalChange, edits.isEdited { return String(localized: "Save a copy to keep your changes.") }
        if edits.canSave { return String(localized: "Save changes to “\(edits.name)” (⌘S)") }
        return String(localized: "No changes to save")
    }
}

/// Nothing is where the archive was. What's been read stays on show; anything else in it waits for the
/// file. There's no button: the bar goes by itself once the archive, or its disk, is back.
struct ArchiveGoneBar: View {
    let name: String
    let isEdited: Bool

    private var advice: String {
        isEdited ? String(localized: "Put it back or connect its disk to save your changes.")
            : String(localized: "Put it back or connect its disk to go on.")
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: CheckupFinding.Severity.caution.symbol)
                .foregroundStyle(CheckupFinding.Severity.caution.color)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s) {
                    Text("“\(name)” is no longer there").fontWeight(.medium)
                    Text(advice).foregroundStyle(.secondary)
                }
                .fixedSize()
                Text("“\(name)” is no longer there").fontWeight(.medium).fixedSize()
                // A long name gives way before the news does.
                Text("Moved or deleted").fontWeight(.medium).truncationMode(.tail)
            }
            .help(String(localized: "“\(name)” is no longer there") + "\n" + advice)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .lineLimit(1)
        .padding(.horizontal, Space.m)
        .frame(height: EditingBar.height)
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibleBar()
        .overlay(alignment: .top) { Divider() }
    }
}

/// The file changed under Stow while edits were staged. Saving a copy keeps the edits and leaves
/// the changed original alone, so it's the prominent choice; Reload drops the edits. Without edits the
/// archive is read again by itself, and the bar shows only when that can't be done: the new file can't be
/// read, or it would take away what was undone and can still come back.
struct ExternalChangeBar: View {
    let model: BrowserModel

    private var isEdited: Bool { model.editSession.isEdited }

    private var advice: String {
        if isEdited { return String(localized: "Save a copy to keep your changes.") }
        guard let reason = model.editSession.unreadable else { return String(localized: "Reload it to see what’s in it now.") }
        return reason.needsPassword ? String(localized: "It’s locked now. Reload it to enter its password.")
            : String(localized: "Stow can’t read it now. You see what was in it before.")
    }

    private var help: String {
        let reason = isEdited ? nil : model.editSession.unreadable.flatMap { $0.needsPassword ? nil : $0.message }
        return ([String(localized: "“\(model.editSession.name)” changed on disk.") + " " + advice] + [reason].compactMap(\.self)).joined(separator: "\n")
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: CheckupFinding.Severity.caution.symbol)
                .foregroundStyle(CheckupFinding.Severity.caution.color)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s) {
                    Text("“\(model.editSession.name)” changed on disk.").fontWeight(.medium)
                    Text(advice).foregroundStyle(.secondary)
                }
                .fixedSize()
                Text("“\(model.editSession.name)” changed on disk.").fontWeight(.medium).fixedSize()
                Text("Changed on disk").fontWeight(.medium).fixedSize()
                Text("Changed on disk").fixedSize()
                Text("Changed on disk").truncationMode(.tail)
            }
            .help(help)
            Spacer(minLength: 0)
            Group {
                Button("Reload") { Task { await model.reloadArchive() } }
                    .help(isEdited ? String(localized: "Show the archive as it is on disk now — your unsaved changes are dropped")
                        : String(localized: "Show the archive as it is on disk now"))
                if isEdited {
                    Button("Save a Copy…") { Task { await model.saveCopyOfArchive() } }
                        .buttonStyle(.borderedProminent)
                        .help("Save the archive with your changes as a new file")
                }
            }
            .fixedSize()
        }
        .font(.callout)
        .lineLimit(1)
        .disabled(model.editSession.isSaving)
        .padding(.horizontal, Space.m)
        .frame(height: EditingBar.height)
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibleBar()
        .overlay(alignment: .top) { Divider() }
    }
}

/// What editing stops to tell: an edit Stow can't make, or that this archive can't be changed.
/// Shown with the shared prompt card, like every other question.
enum EditingNotice: Identifiable {
    case refused(String)
    case readOnly(reason: String)

    var id: String {
        switch self {
        case .refused(let message): "refused-" + message
        case .readOnly(let reason): "readOnly-" + reason
        }
    }

    var prompt: Prompt {
        switch self {
        case .refused(let message):
            Prompt(symbol: CheckupFinding.Severity.caution.symbol, tint: CheckupFinding.Severity.caution.color,
                   title: message, message: "",
                   choices: [Prompt.Choice(title: String(localized: "OK"), role: .primary)])
        case .readOnly(let reason):
            Prompt(symbol: "lock.fill", tint: .secondary, title: reason,
                   message: String(localized: "Extract and Repack makes a new ZIP or 7Z with the same files, which you can change. This archive stays as it is."),
                   choices: [Prompt.Choice(title: String(localized: "OK"), role: .cancel),
                             Prompt.Choice(title: String(localized: "Extract and Repack…"), role: .primary)])
        }
    }

    /// The next step the answer asks for: only Extract and Repack has one.
    func wantsRepack(_ answer: Prompt.Answer) -> Bool {
        if case .readOnly = self { answer.choice == 1 } else { false }
    }
}

extension Prompt {
    /// File › Rename Archive…: the name field, Cancel (Escape) and Rename (Return).
    static func renameArchive(_ name: String) -> Prompt {
        Prompt(symbol: "pencil", title: String(localized: "Rename Archive"),
               message: String(localized: "Choose a new name for “\(name)”. The browsing position is kept."),
               choices: [Choice(title: String(localized: "Cancel"), role: .cancel),
                         Choice(title: String(localized: "Rename"), role: .primary)],
               field: Field(text: name, label: String(localized: "Name")))
    }

    /// Closing or quitting with staged edits: Don’t Save (⌘D), Cancel (Escape), Save (Return).
    static func saveChanges(_ name: String) -> Prompt {
        Prompt(symbol: "square.and.arrow.down", title: String(localized: "Save changes to “\(name)”?"),
               message: String(localized: "Your changes will be lost if you don’t save them."),
               choices: [Choice(title: String(localized: "Don’t Save"), shortcut: KeyboardShortcut("d", modifiers: .command)),
                         Choice(title: String(localized: "Cancel"), role: .cancel),
                         Choice(title: String(localized: "Save"), role: .primary)])
    }

    /// Indexes into `saveChanges`' choices.
    enum SaveChoice { static let discard = 0, cancel = 1, save = 2 }
}

extension EditSession {
    /// The notice to show now, if any; setting nil clears it.
    var notice: EditingNotice? {
        get {
            if showsReadOnly { return .readOnly(reason: readOnlyReason) }
            return message.map(EditingNotice.refused)
        }
        set {
            guard newValue == nil else { return }
            showsReadOnly = false
            message = nil
        }
    }
}

private struct ArchiveDrop<Edge: Shape>: ViewModifier {
    let model: BrowserModel
    let folder: String
    let edge: Edge
    /// The files surface: also lit while the list's table takes a drop into the folder on show.
    let isSurface: Bool
    @State private var targeted = false
    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL, ArchiveTransfer.contentType],
                    delegate: ArchiveDropDelegate(model: model, folder: folder, targeted: $targeted))
            .overlay {
                if targeted || (isSurface && model.listDropTargetsFolder) {
                    edge.stroke(.tint, lineWidth: 2).allowsHitTesting(false)
                }
            }
    }
}

private struct ArchiveDropDelegate: DropDelegate {
    let model: BrowserModel
    let folder: String
    @Binding var targeted: Bool

    /// No highlight for a drop that would do nothing (this archive's own items where they are already).
    func validateDrop(info: DropInfo) -> Bool {
        DragActivity.touch()
        return model.acceptsDrop(into: folder)
    }
    func dropEntered(info: DropInfo) { targeted = true }
    func dropExited(info: DropInfo) {
        DragActivity.touch()
        targeted = false
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        DragActivity.touch()
        return DropProposal(operation: model.isDraggingOwnItems ? .move : .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        DragActivity.touch()
        targeted = false
        guard model.editSession.requireEditable() else { return true }
        let destination = model.level
        if let transfer = ArchiveTransfer.takeNativeDrop() {
            model.receiveTransfer(transfer, into: folder, level: destination)
            return true
        }
        let providers = info.itemProviders(for: [.fileURL, ArchiveTransfer.contentType])
        // A private representation outside the current native gesture is stale or
        // foreign. Never revive a capability asynchronously from a previous drag.
        guard !providers.contains(where: { $0.hasItemConformingToTypeIdentifier(ArchiveTransfer.typeIdentifier) }) else { return false }
        // Preserve provider order and register the whole gesture as one undo action.
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadDataRepresentation(forTypeIdentifier: "public.file-url") { data, _ in
                        continuation.resume(returning: data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
                    }
                }
                guard let url, url.isFileURL else {
                    if !model.isClosed, model.level === destination {
                        destination.edits.message = String(localized: "Some dropped files couldn’t be read. Drag the files again.")
                    }
                    return
                }
                urls.append(url)
            }
            guard !model.isClosed, model.level === destination else { return }
            await model.importFiles(urls, into: folder, level: destination)
        }
        return true
    }
}

extension BrowserModel {
    /// The drag in progress comes from this archive: it moves its items, and copies nothing.
    var isDraggingOwnItems: Bool { ArchiveTransfer.activeSource === self }

    /// Whether the drag in progress would do anything in `folder`. This archive's own items move to another folder
    /// of it (#564); the folder they're in, and one that's among them, get no highlight and they slide back. So does
    /// the archive itself.
    func acceptsDrop(into folder: String) -> Bool {
        if let archive = SavedArchiveDrag.current?.offer.url, archive == levels.first?.archive.source?.url { return false }
        guard isDraggingOwnItems else { return true }
        return editSession.format != nil && !isListing && !editSession.isSaving && !resolvingImport
            && ArchiveTransfer.wouldMove(in: self, to: folder)
    }

    /// Whether an AppKit drag would do anything there (see `acceptsDrop(into:)`).
    func acceptsDrop(from pasteboard: NSPasteboard, into folder: String) -> Bool {
        guard acceptsDrop(into: folder) else { return false }
        if ArchiveTransfer.activeSource != nil { return true }
        // A private token outside the current native gesture is stale or foreign.
        guard pasteboard.availableType(from: [NSPasteboard.PasteboardType(ArchiveTransfer.typeIdentifier)]) == nil else { return false }
        return pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// An AppKit drop (the list and Glance tables): the same guards and single Undo step as
    /// `ArchiveDrop`.
    func acceptDrop(from pasteboard: NSPasteboard, into folder: String) -> Bool {
        guard editSession.requireEditable() else { return true }
        let destination = level
        if let transfer = ArchiveTransfer.takeNativeDrop() {
            receiveTransfer(transfer, into: folder, level: destination)
            return true
        }
        guard pasteboard.availableType(from: [NSPasteboard.PasteboardType(ArchiveTransfer.typeIdentifier)]) == nil,
              let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        guard !isClosed, !resolvingImport else { return false }
        if destination.edits.importHasConflicts(urls, into: folder) {
            Task { await importFiles(urls, into: folder, level: destination) }
            return true
        }
        return stageImport(urls, into: folder, level: destination, resolution: .keepBoth)
    }
}

extension View {
    /// Only the active archive presentation owns editing notices. A retained hidden full
    /// window must neither present nor clear a compact window's validation or save failure.
    func editingNotice(_ model: BrowserModel, isActive: Bool, repack: @escaping () -> Void) -> some View {
        sheet(item: Binding(
            get: { isActive ? model.editSession.notice : nil },
            set: { if isActive { model.editSession.notice = $0 } }
        )) { notice in
            PromptView(prompt: notice.prompt) { answer in
                model.editSession.notice = nil
                if notice.wantsRepack(answer) { repack() }
            }
            .staysOnOverPasswordCard()
        }
    }

    /// Drops into `folder`. Disabled, the view isn't a target of its own and the one around it takes the drop.
    @ViewBuilder func archiveDrop(model: BrowserModel, folder: String, isEnabled: Bool = true,
                                  edge: some Shape = RoundedRectangle(cornerRadius: 8)) -> some View {
        if isEnabled { modifier(ArchiveDrop(model: model, folder: folder, edge: edge, isSurface: false)) } else { self }
    }

    /// The whole files surface: drops into the folder on show, including through the list's table.
    func archiveSurfaceDrop(model: BrowserModel) -> some View {
        modifier(ArchiveDrop(model: model, folder: model.folder, edge: RoundedRectangle(cornerRadius: 8), isSurface: true))
    }
}

/// Retained by the view, forwarding SwiftUI's window delegate methods to its original delegate.
final class EditingWindowDelegate: NSObject, NSWindowDelegate {
    // Strong: NSWindow.delegate is weak, so once we take its place nothing else may keep SwiftUI's delegate alive.
    var original: (any NSWindowDelegate)?
    weak var model: BrowserModel?
    private weak var window: NSWindow?
    private var approving = false
    private var asking = false

    isolated deinit {
        // The window's reference to its delegate is weak, so it already reads nil here, unless a
        // rebuilt view's proxy took over. SwiftUI keeps the window for the next archive: without
        // its own delegate back it never hears that the window opened, and nothing in it appears.
        if let window, window.delegate == nil { window.delegate = original }
    }

    /// `isShown`: the archive is in this window, not only its hidden view.
    func attach(_ window: NSWindow, model: BrowserModel, isShown: Bool = true) {
        if self.model !== model, self.model?.editingWindow === window {
            self.model?.editingWindow = nil
        }
        if let previous = self.window, previous !== window, previous.delegate === self {
            previous.delegate = original
        }
        self.window = window
        self.model = model
        // A hidden full/Glance view can rebuild after another archive opens. It must not
        // take editing ownership from the window the archive is in, which isn't key either while
        // another app is in front.
        if window.isKeyWindow || isShown && model.editingWindow?.isKeyWindow != true {
            model.editingWindow = window
        }
        if window.isVisible { model.externalEdits.reopen() }
        for level in model.levels { level.edits.undoManager = model.editingUndoManager }
        window.isDocumentEdited = model.levels.contains { $0.edits.isEdited }
        if window.delegate !== self {
            // A rebuilt SwiftUI host may leave an older proxy on the same NSWindow. Forward
            // directly to the native delegate, never to another editing proxy: replacing
            // delegates can synchronously ask responds(to:) and otherwise close a cycle.
            original = Self.nativeDelegate(window.delegate, excluding: self)
            window.delegate = self
        }
        EditingUndoCommandsModel.shared.refresh()
        ExtractAllCommand.shared.refresh()
    }
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { model?.editingUndoManager }

    func windowDidBecomeKey(_ notification: Notification) {
        // Full and Glance retain separate delegates and hosted views. Reopening either window
        // does not move WindowReader into it again, so reclaim editing ownership on activation,
        // and Quick Look with it: after Glance and back, Space opened nothing (#161).
        if let window = notification.object as? NSWindow, window === self.window,
           window.delegate === self, let model {
            attach(window, model: model)
            model.quickLook.attach(to: window)
        }
        guard let window = notification.object as? NSWindow, window.delegate === self else { return }
        original?.windowDidBecomeKey?(notification)
    }

    private static func nativeDelegate(_ delegate: (any NSWindowDelegate)?,
                                       excluding owner: EditingWindowDelegate) -> (any NSWindowDelegate)? {
        var candidate = delegate
        var visited: Set<ObjectIdentifier> = [ObjectIdentifier(owner)]
        while let proxy = candidate as? EditingWindowDelegate {
            guard visited.insert(ObjectIdentifier(proxy)).inserted else { return nil }
            candidate = proxy.original
        }
        return candidate
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        if super.responds(to: selector) { return true }
        return MainActor.assumeIsolated { original?.responds(to: selector) == true }
    }
    private nonisolated struct DelegateBox: @unchecked Sendable {
        let delegate: (any NSWindowDelegate)?
    }
    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        // Like the preview panel's ItemBox: Objective-C dispatch is on the main thread, but the
        // override itself is nonisolated and its return type does not carry actor information.
        MainActor.assumeIsolated { DelegateBox(delegate: original) }.delegate
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if approving || model?.asksBeforeClosing != true { return original?.windowShouldClose?(sender) ?? true }
        guard !asking else { return false }
        asking = true
        Task { [weak self] in
            guard let self else { return }
            defer { asking = false }
            if await model?.confirmDiscardingEdits() == true {
                approving = true
                sender.performClose(nil)
                approving = false
            }
        }
        return false
    }
}

/// Save suspends across XPC calls. Keep the system Edit menu from undoing the plan in flight.
final class EditingUndoManager: UndoManager {
    var isLocked: () -> Bool = { false }
    nonisolated override var canUndo: Bool {
        let allowed = MainActor.assumeIsolated { !isLocked() }
        return allowed && super.canUndo
    }
    nonisolated override var canRedo: Bool {
        let allowed = MainActor.assumeIsolated { !isLocked() }
        return allowed && super.canRedo
    }
    nonisolated override func undo() {
        guard MainActor.assumeIsolated({ !isLocked() }) else { return }
        super.undo()
    }
    nonisolated override func redo() {
        guard MainActor.assumeIsolated({ !isLocked() }) else { return }
        super.redo()
    }
}
