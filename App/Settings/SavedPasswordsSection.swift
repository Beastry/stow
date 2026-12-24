import SwiftUI

/// Settings › Passwords › Saved passwords (#324): each by its name over where its archive is, in a list
/// that selects like any other on the Mac, with one confirmation for however many are removed and Edit
/// for one. The list itself is `SavedPasswords`, so it follows what other windows save and remove.
struct SavedPasswordsSection: View {
    /// New passwords are being saved: the section shows even while it's empty.
    let remembers: Bool
    @State private var saved = SavedPasswords.shared
    @State private var selection: Set<ArchivePasswordEntry.ID> = []
    @State private var query = ""
    @State private var editing: ArchivePasswordEntry?
    @State private var removal: Removal?
    /// What the last removal couldn't remove.
    @State private var stuck: Set<ArchivePasswordEntry.ID> = []

    /// What the confirmation is about, as it was when it was asked for: only that is removed.
    private struct Removal {
        var entries: [ArchivePasswordEntry]
        var isAll = false
    }

    var body: some View {
        let entries = saved.entries
        if remembers || !entries.isEmpty {
            Section {
                if !entries.isEmpty {
                    // Only once the list scrolls: until then every one of them is in view.
                    if entries.count > Self.wholeRows || !query.isEmpty { searchField }
                    list(saved.matching(query), of: entries.count)
                    if let problem = problem(in: entries) {
                        Label {
                            Text(verbatim: problem)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                        }
                    }
                    HStack {
                        Button("Edit…") { edit(selection) }
                            .disabled(selection.count != 1)
                            .help(String(localized: "Change the selected password or its name"))
                        Button("Remove") { askToRemove(selection) }
                            .disabled(selection.isEmpty)
                            .help(String(localized: "Remove the selected passwords"))
                        Spacer()
                        Button("Remove All Saved Passwords", role: .destructive) { removal = Removal(entries: entries, isAll: true) }
                    }
                } else if saved.isReadable {
                    Text("No saved passwords yet")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Your saved passwords can’t be read right now. The Keychain may be locked.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Saved passwords")
            }
            .onChange(of: entries) { _, entries in
                let ids = Set(entries.map(\.id))
                selection.formIntersection(ids)
                stuck.formIntersection(ids)
            }
            // What's out of sight isn't selected: Remove would take it along.
            .onChange(of: query) { selection.formIntersection(saved.matching(query).map(\.id)) }
            .onAppear(perform: openForReview)
            .sheet(item: $editing) { SavedPasswordEditor($0) }
            .alert(title(of: removal), isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                   presenting: removal) { removal in
                Button("Cancel", role: .cancel) {}
                Button(removal.isAll ? "Remove All" : "Remove", role: .destructive) { remove(removal) }
            } message: { removal in
                Text(verbatim: consequences(of: removal))
            }
        }
    }

    /// A row of the form like the others, with the magnifying glass and Clear of the Browser's Search.
    private var searchField: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search", text: $query, prompt: Text("Search saved passwords"))
                .labelsHidden()
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .onKeyPress(.escape) {
                    // While an input method is composing, Esc is its own.
                    guard !query.isEmpty, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
                    query = ""
                    return .handled
                }
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Clear Search")
            }
        }
    }

    /// Rows as tall as their two lines, seven at most before the list scrolls by itself: however many
    /// passwords there are, Remove stays beside them and the arrow keys keep the selected row in view.
    /// It's as tall as all `count` of them make it, so nothing under it moves while someone searches.
    private func list(_ entries: [ArchivePasswordEntry], of count: Int) -> some View {
        List(selection: $selection) {
            ForEach(entries) { entry in
                SavedPasswordRow(entry: entry)
                    .listRowInsets(EdgeInsets(top: 0, leading: SavedPasswordRow.inset, bottom: 0, trailing: SavedPasswordRow.inset))
                    // The form draws the line under the list.
                    .listRowSeparator(entry == entries.last ? .hidden : .automatic, edges: .bottom)
                    .accessibilityAction(named: Text("Edit")) { edit([entry.id]) }
                    .accessibilityAction(named: Text("Remove")) { askToRemove([entry.id]) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDisabled(entries.count <= Self.wholeRows)
        .environment(\.defaultMinListRowHeight, SavedPasswordRow.height)
        // Past that, half a row at the bottom says there's more.
        .frame(height: (count <= Self.wholeRows ? CGFloat(count) : CGFloat(Self.wholeRows) - 0.5) * SavedPasswordRow.height)
        .overlay {
            if entries.isEmpty {
                Text("No saved passwords match “\(query)”")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .padding(.horizontal, Space.l)
            }
        }
        // Without a selected row nothing showed that Tab had reached the list.
        .focusRing(in: .rect(cornerRadius: Radius.chip), outset: 0, isShown: selection.isEmpty)
        .accessibilityLabel(Text("Saved passwords"))
        // A click on a selected row means all of them, on any other row that one alone.
        .contextMenu(forSelectionType: ArchivePasswordEntry.ID.self) { ids in
            if !ids.isEmpty {
                if ids.count == 1 {
                    Button("Edit Saved Password…") { edit(ids) }
                    Divider()
                }
                Button(ids.count == 1 ? String(localized: "Remove Saved Password") : String(localized: "Remove \(ids.count) Saved Passwords"),
                       role: .destructive) { askToRemove(ids) }
            }
        } primaryAction: { ids in
            // A double-click, or Return.
            edit(ids)
        }
        // The Delete key, and Edit › Delete.
        .onDeleteCommand(perform: selection.isEmpty ? nil : { askToRemove(selection) })
    }

    static let wholeRows = 7

    private func edit(_ ids: Set<ArchivePasswordEntry.ID>) {
        if ids.count == 1, let id = ids.first { editing = saved[id] }
    }

    private func askToRemove(_ ids: Set<ArchivePasswordEntry.ID>) {
        let entries = saved.entries.filter { ids.contains($0.id) }
        if !entries.isEmpty { removal = Removal(entries: entries) }
    }

    /// Several go at once; what couldn't be removed stays listed and selected, ready for another try.
    private func remove(_ removal: Removal) {
        let left = Set((removal.isAll ? ArchivePasswordVault.wipe() : ArchivePasswordVault.remove(removal.entries)).map(\.id))
        stuck = left
        if removal.isAll || !left.isEmpty { selection = left }
    }

    /// Design review: `-StowPasswordReview selected|confirm|failed|search|edit` selects a few, asks about
    /// them, says that two of them couldn't be removed, searches for `-StowPasswordSearch <text>`, or
    /// opens the first one with a name.
    private func openForReview() {
        guard let review = UserDefaults.standard.string(forKey: "StowPasswordReview") else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            selection = Set(saved.entries.prefix(4).dropFirst().map(\.id))
            if review == "confirm" { askToRemove(selection) }
            if review == "search" { query = UserDefaults.standard.string(forKey: "StowPasswordSearch") ?? "zip" }
            if review == "edit" {
                selection = Set(saved.entries.first { $0.name != nil }.map { [$0.id] } ?? [])
                edit(selection)
            }
            if review == "failed" {
                stuck = Set(saved.entries.prefix(3).dropFirst().map(\.id))
                selection = stuck
            }
        }
    }

    private func consequences(of removal: Removal) -> String {
        let text = removal.entries.count == 1
            ? String(localized: "The archive itself stays as it is, but you’ll have to type its password to open it. If it’s open now, it keeps the password until you close it.")
            : String(localized: "The archives themselves stay as they are, but you’ll have to type their passwords to open them. Archives already open keep theirs until you close them.")
        let ids = Set(removal.entries.map(\.id))
        guard PackPresets.load().presets.contains(where: { $0.passwordReference.map(ids.contains) == true }) else { return text }
        return text + "\n\n" + String(localized: "Packing presets that use a removed password will ask for one instead.")
    }

    private func title(of removal: Removal?) -> String {
        guard let removal, let first = removal.entries.first else { return "" }
        let count = removal.entries.count
        if count == 1 { return String(localized: "Remove the saved password for “\(first.displayName)”?") }
        return removal.isAll ? String(localized: "Remove all \(count) saved passwords?") : String(localized: "Remove \(count) saved passwords?")
    }

    private func problem(in entries: [ArchivePasswordEntry]) -> String? {
        let left = entries.filter { stuck.contains($0.id) }
        guard let first = left.first else { return nil }
        return left.count == 1
            ? String(localized: "Stow couldn’t remove the password for “\(first.displayName)” from your Keychain. It’s still saved.")
            : String(localized: "Stow couldn’t remove \(left.count) passwords from your Keychain. They’re still saved, and selected in the list.")
    }
}

private struct SavedPasswordRow: View {
    let entry: ArchivePasswordEntry
    static let height: CGFloat = 46
    /// With the 8 points a plain list adds itself, lines the rows up with the form's own.
    static let inset: CGFloat = 2

    var body: some View {
        // Under a name of its own, the second line says which archive it is; otherwise the first has.
        Group {
            if let name = entry.name, !entry.identity.path.isEmpty {
                SavedItemRow(name: name, folder: URL(filePath: entry.identity.path), symbol: "lock.doc") { EmptyView() }
            } else {
                SavedItemRow(name: entry.displayName, file: entry.identity.path, symbol: "lock.doc") { EmptyView() }
            }
        }
            .frame(height: Self.height)
            .accessibilityElement(children: .combine)
            .help(entry.identity.path)
    }
}
