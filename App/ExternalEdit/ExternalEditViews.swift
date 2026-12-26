import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// "Edit in Another App ▸": the apps that can edit this kind of file, the usual one first, laid out as
/// Finder's Open With. Read-only archives keep it, dimmed, with the reason.
struct EditInAppMenu: View {
    let model: BrowserModel
    let entry: ArchiveEntry

    var body: some View {
        Menu("Edit in Another App", systemImage: "square.and.pencil") {
            let apps = EditorApps.apps(for: entry.name)
            ForEach(apps) { app in
                Button {
                    model.editExternally(entry, in: app.url)
                } label: {
                    Label {
                        Text(verbatim: app == apps.first && EditorApps.isUsual(app, for: entry.name)
                            ? String(localized: "\(app.name) (default)") : app.name)
                    } icon: {
                        Image(nsImage: Self.icon(of: app))
                    }
                }
                if app == apps.first, apps.count > 1 { Divider() }
            }
            if !apps.isEmpty { Divider() }
            Button("Other…") { model.chooseEditor(for: entry) }
        }
        .disabled(!model.canEditExternally(entry))
        .help(model.externalEditHelp)
    }

    private static func icon(of app: EditorApps.App) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: app.url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}

extension BrowserModel {
    var externalEditHelp: String {
        if editSession.format == nil { return editSession.readOnlyReason }
        guard ExternalEdits.accepts(editSession.format) else {
            return String(localized: "Files can be edited in another app from ZIP and 7Z archives.")
        }
        return String(localized: "What you save in the other app shows up here as an unsaved change.")
    }

    /// Other…: any app, as Finder's Open With offers it.
    func chooseEditor(for entry: ArchiveEntry) {
        Task {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.application]
            panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
            panel.message = String(localized: "Choose an app to edit “\(entry.name)”.")
            let response = if let window = editingWindow { await panel.beginSheetModal(for: window) } else { panel.runModal() }
            if response == .OK, let app = panel.url { editExternally(entry, in: app) }
        }
    }
}

/// An edit made in another app that isn't in the archive's changes: a question that was put off, one
/// kept from before, a failure, or a file saved under another name. The first of them, over the unsaved-changes bar; the next takes its
/// place once it's decided. Its button is a plain one: Save stays the prominent choice.
struct ExternalEditsBar: View {
    let model: BrowserModel

    var body: some View {
        if let edit = model.externalEdits.offers.first {
            let copy = edit.copy
            HStack(spacing: Space.s) {
                Image(systemName: symbol(edit)).foregroundStyle(tint(edit)).accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.s) {
                        Text(title(edit)).fontWeight(.medium)
                        Text(advice(edit)).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    Text(title(edit)).fontWeight(.medium).fixedSize()
                    // Whatever goes is part of the name: at the end of one sentence, inside the other.
                    Text(title(edit)).fontWeight(.medium).truncationMode(failure(edit) == nil ? .tail : .middle)
                }
                .help(title(edit) + " " + advice(edit))
                Spacer(minLength: 0)
                Group {
                    ExternalEditMenu(export: { await model.exportExternalEdit(edit) }, discard: { await model.discardExternalEdit(edit) })
                    if edit.beside != nil {
                        Button("Export…") { Task { await model.exportExternalEdit(edit) } }
                    } else {
                        Button(action(copy)) { model.externalEdits.resume(copy) }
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

    private func failure(_ edit: UndecidedEdit) -> Failure? {
        guard edit.beside == nil, case .failed(let failure) = edit.copy.trouble else { return nil }
        return failure
    }

    private func symbol(_ edit: UndecidedEdit) -> String {
        failure(edit) == nil ? "square.and.pencil" : CheckupFinding.Severity.caution.symbol
    }

    private func tint(_ edit: UndecidedEdit) -> AnyShapeStyle {
        failure(edit) == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(CheckupFinding.Severity.caution.color)
    }

    private func title(_ edit: UndecidedEdit) -> String {
        if let failure = failure(edit) { return failure.title }
        return edit.beside == nil ? String(localized: "Another app changed “\(edit.name)”.")
            : String(localized: "Another app saved “\(edit.name)”.")
    }

    private func advice(_ edit: UndecidedEdit) -> String {
        if let failure = failure(edit) { return failure.advice }
        return edit.beside == nil ? String(localized: "The changes aren’t in the archive yet.")
            : String(localized: "It isn’t in the archive. Export it to keep it.")
    }

    /// Whatever needs a choice says so with its ellipsis; the rest goes straight in, where Undo reaches it.
    private func action(_ copy: WorkingCopy) -> String {
        if case .failed = copy.trouble { return Failure.Action.tryAgain.title }
        return model.externalEdits.conflict(of: copy) == nil ? String(localized: "Add Changes") : String(localized: "Review…")
    }
}

/// ⋯ beside an edit's one button: what else can become of it.
private struct ExternalEditMenu: View {
    let export: () async -> Void
    let discard: () async -> Void

    var body: some View {
        Menu {
            Button("Export…") { Task { await export() } }
            Button("Discard") { Task { await discard() } }
        } label: {
            // As tall as the words on the button beside it.
            Text(verbatim: " ").overlay { Image(systemName: "ellipsis") }.frame(width: 14)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .accessibilityLabel("More")
        .help("Export or discard the edited file")
    }
}

extension BrowserModel {
    func exportExternalEdit(_ edit: UndecidedEdit) async {
        if let exported = await ExternalEditFile.export(edit, on: editingWindow) { exported.copy.giveUp(exported) }
    }

    func discardExternalEdit(_ edit: UndecidedEdit) async {
        if await ExternalEditFile.confirmDiscarding(edit, on: editingWindow) { edit.copy.giveUp(edit) }
    }
}

/// What can be done with an edit that doesn't go into its archive.
enum ExternalEditFile {
    /// Asks where, and writes the newest content there. Returns what was written; nil when nothing was.
    static func export(_ edit: UndecidedEdit, on window: NSWindow?) async -> UndecidedEdit? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = edit.name
        panel.canCreateDirectories = true
        let response = if let window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        guard response == .OK, let destination = panel.url else { return nil }
        // It may have been saved again while the panel was open.
        let edit = edit.current
        do {
            try await write(edit.url, to: destination)
            return edit
        } catch {
            var failure = Failure(error, .copy, name: edit.name, destination: destination.deletingLastPathComponent())
            // The edit is still in its bar or list, where Export… is.
            failure.action = nil
            _ = await Prompts.explain(failure, in: .editing)
            return nil
        }
    }

    /// Whole or not at all: a file that's there keeps its content until the new one is complete.
    @concurrent
    static func write(_ source: URL, to destination: URL) async throws {
        let manager = FileManager.default
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: folder) }
        let copy = folder.appending(path: destination.lastPathComponent, directoryHint: .notDirectory)
        try manager.copyItem(at: source, to: copy)
        _ = try manager.replaceItemAt(destination, withItemAt: copy)
    }

    static func confirmDiscarding(_ edit: UndecidedEdit, on window: NSWindow?) async -> Bool {
        await Prompts.present(.discardExternalEdit(edit.name, isBeside: edit.beside != nil), on: window).choice == 0
    }
}

extension Prompt {
    /// Cancel is the default: this can't be undone.
    static func discardExternalEdit(_ name: String, isBeside: Bool = false) -> Prompt {
        Prompt(symbol: "trash",
               title: isBeside ? String(localized: "Discard “\(name)”?") : String(localized: "Discard the changes to “\(name)”?"),
               message: isBeside ? String(localized: "It isn’t in the archive. You can’t undo this.")
                   : String(localized: "The archive keeps the version it has. You can’t undo this."),
               choices: [Choice(title: String(localized: "Discard")),
                         Choice(title: String(localized: "Cancel"), role: .primary)])
    }
}

/// Recovered Edits: what was saved in other apps after an archive had closed, or before Stow quit or
/// crashed. It closes by itself once everything is decided.
struct RecoveredEditsView: View {
    static let window = "recovered-edits"

    @State private var library = WorkingCopies.shared
    @Environment(AppState.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let offers = library.offers
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: Space.l) {
            Text("These files were saved in another app, but the changes aren’t in their archives. Stow keeps them until you decide.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(offers) { edit in
                        if edit.id != offers.first?.id { Divider().padding(.leading, Space.m) }
                        RecoveredEditRow(edit: edit, library: library)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(CGFloat(max(offers.count, 1)), 5.5) * RecoveredEditRow.height)
            .background(.primary.opacity(0.04), in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(ContrastStyle.resolve(contrast).borderOpacity)).allowsHitTesting(false)
            }
        }
        .padding(Space.xl)
        .frame(width: 520)
        .fixedSize(horizontal: true, vertical: true)
        .onChange(of: offers.isEmpty) { _, isEmpty in if isEmpty { dismissWindow(id: Self.window) } }
    }
}

private struct RecoveredEditRow: View {
    static let height: CGFloat = 60

    let edit: UndecidedEdit
    let library: WorkingCopies
    @Environment(AppState.self) private var app
    /// Looked up once per row, since it asks the disk; nil until then.
    @State private var archive: URL??

    var body: some View {
        HStack(spacing: Space.m) {
            Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (edit.name as NSString).pathExtension) ?? .data))
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(edit.name).fontWeight(.medium).truncationMode(.middle)
                Text(verbatim: "\(archiveName) · \(saved)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
            }
            .lineLimit(1)
            .help(edit.copy.record.entryPath)
            Spacer(minLength: Space.s)
            Group {
                ExternalEditMenu(export: export, discard: {
                    if await ExternalEditFile.confirmDiscarding(edit, on: NSApp.keyWindow) { library.finish(edit) }
                })
                if edit.beside != nil {
                    // Its archive could do no more for it.
                    Button("Export…") { Task { await export() } }
                        .help("It isn’t in the archive. Export it to keep it.")
                } else if case .some(.none) = archive {
                    Button("Export…") { Task { await export() } }
                        .help("Stow can’t find “\(archiveName)” any more. Export the file to keep it.")
                } else {
                    Button("Open Archive") {
                        guard let url = WorkingCopies.resolve(edit.copy.record, mounting: true) else { archive = .some(nil); return }
                        app.openWithRecoveredEdits(url)
                    }
                        .disabled(archive == nil)
                        .help("Open the archive, where you can add these changes")
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, Space.m)
        .frame(height: Self.height)
        .task(id: edit.id) {
            let record = edit.copy.record
            archive = .some(WorkingCopies.resolve(record) ?? WorkingCopies.disconnected(record))
        }
    }

    private var archiveName: String { edit.copy.record.archiveURL.lastPathComponent }

    private func export() async {
        if let exported = await ExternalEditFile.export(edit, on: NSApp.keyWindow) { library.finish(exported) }
    }

    private var saved: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: edit.saved)
    }
}

extension AppState {
    /// The archive's window takes its edits over, and shows them in the bar under the files.
    func openWithRecoveredEdits(_ url: URL) {
        workspace.openPreferred(url)
        let session = workspace.archiveSession(for: url)
        // Still opening: it takes them over once it's read.
        guard session?.isOpening != true else { return }
        session?.browser?.externalEdits.reopen()
        session?.browser?.externalEdits.adopt()
    }
}
