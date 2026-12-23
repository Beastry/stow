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
/// kept from before, or a failure. The first of them, over the unsaved-changes bar; the next takes its
/// place once it's decided. Its button is a plain one: Save stays the prominent choice.
struct ExternalEditsBar: View {
    let model: BrowserModel

    var body: some View {
        if let copy = model.externalEdits.unresolved.first {
            HStack(spacing: Space.s) {
                Image(systemName: symbol(copy)).foregroundStyle(tint(copy)).accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.s) {
                        Text(title(copy)).fontWeight(.medium)
                        Text(advice(copy)).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    Text(title(copy)).fontWeight(.medium).fixedSize()
                    // Whatever goes is part of the name: at the end of one sentence, inside the other.
                    Text(title(copy)).fontWeight(.medium).truncationMode(isFailure(copy) ? .middle : .tail)
                }
                .help(title(copy) + " " + advice(copy))
                Spacer(minLength: 0)
                Group {
                    ExternalEditMenu(export: { await model.exportExternalEdit(copy) }, discard: { await model.discardExternalEdit(copy) })
                    Button(action(copy)) { model.externalEdits.resume(copy) }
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

    private func isFailure(_ copy: WorkingCopy) -> Bool { if case .failed = copy.trouble { true } else { false } }

    private func symbol(_ copy: WorkingCopy) -> String {
        isFailure(copy) ? CheckupFinding.Severity.caution.symbol : "square.and.pencil"
    }

    private func tint(_ copy: WorkingCopy) -> AnyShapeStyle {
        isFailure(copy) ? AnyShapeStyle(CheckupFinding.Severity.caution.color) : AnyShapeStyle(.secondary)
    }

    private func title(_ copy: WorkingCopy) -> String {
        if case .failed(let failure) = copy.trouble { return failure.title }
        return String(localized: "Another app changed “\(copy.name)”.")
    }

    private func advice(_ copy: WorkingCopy) -> String {
        if case .failed(let failure) = copy.trouble { return failure.advice }
        return String(localized: "The changes aren’t in the archive yet.")
    }

    /// Whatever needs a choice says so with its ellipsis; the rest goes straight in, where Undo reaches it.
    private func action(_ copy: WorkingCopy) -> String {
        if isFailure(copy) { return Failure.Action.tryAgain.title }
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
    func exportExternalEdit(_ copy: WorkingCopy) async {
        if await ExternalEditFile.export(copy, on: editingWindow) { externalEdits.giveUp(copy) }
    }

    func discardExternalEdit(_ copy: WorkingCopy) async {
        if await ExternalEditFile.confirmDiscarding(copy, on: editingWindow) { externalEdits.giveUp(copy) }
    }
}

/// What can be done with an edit that doesn't go into its archive.
enum ExternalEditFile {
    /// Asks where, and writes the newest content there. False when nothing was written.
    static func export(_ copy: WorkingCopy, on window: NSWindow?) async -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = copy.name
        panel.canCreateDirectories = true
        let response = if let window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        guard response == .OK, let destination = panel.url else { return false }
        do {
            try await write(copy.latest, to: destination)
            return true
        } catch {
            var failure = Failure(error, .copy, name: copy.name, destination: destination.deletingLastPathComponent())
            // The edit is still in its bar or list, where Export… is.
            failure.action = nil
            _ = await Prompts.explain(failure, in: .editing)
            return false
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

    static func confirmDiscarding(_ copy: WorkingCopy, on window: NSWindow?) async -> Bool {
        await Prompts.present(.discardExternalEdit(copy.name), on: window).choice == 0
    }
}

extension Prompt {
    /// Cancel is the default: this can't be undone.
    static func discardExternalEdit(_ name: String) -> Prompt {
        Prompt(symbol: "trash", title: String(localized: "Discard the changes to “\(name)”?"),
               message: String(localized: "The archive keeps the version it has. You can’t undo this."),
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
            Text("These files were changed in another app, but the changes aren’t in their archives. Stow keeps them until you decide.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(offers) { copy in
                        if copy.id != offers.first?.id { Divider().padding(.leading, Space.m) }
                        RecoveredEditRow(copy: copy, library: library)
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

    let copy: WorkingCopy
    let library: WorkingCopies
    @Environment(AppState.self) private var app
    /// Looked up once per row, since it asks the disk; nil until then.
    @State private var archive: URL??

    var body: some View {
        HStack(spacing: Space.m) {
            Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (copy.name as NSString).pathExtension) ?? .data))
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(copy.name).fontWeight(.medium).truncationMode(.middle)
                Text(verbatim: "\(copy.record.archiveURL.lastPathComponent) · \(saved)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
            }
            .lineLimit(1)
            .help(copy.record.entryPath)
            Spacer(minLength: Space.s)
            Group {
                ExternalEditMenu(export: export, discard: {
                    if await ExternalEditFile.confirmDiscarding(copy, on: NSApp.keyWindow) { library.finish(copy) }
                })
                if case .some(.none) = archive {
                    Button("Export…") { Task { await export() } }
                        .help("Stow can’t find “\(copy.record.archiveURL.lastPathComponent)” any more. Export the file to keep it.")
                } else {
                    Button("Open Archive") { if let archive = archive ?? nil { app.openWithRecoveredEdits(archive) } }
                        .disabled(archive == nil)
                        .help("Open the archive, where you can add these changes")
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, Space.m)
        .frame(height: Self.height)
        .task(id: copy.id) { archive = .some(WorkingCopies.resolve(copy.record)) }
    }

    private func export() async {
        if await ExternalEditFile.export(copy, on: NSApp.keyWindow) { library.finish(copy) }
    }

    private var saved: String {
        let date = (try? copy.latest.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? copy.record.started
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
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
