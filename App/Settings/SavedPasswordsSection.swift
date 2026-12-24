import SwiftUI

/// Settings › Passwords › Saved passwords (#324): the archive's name over its folder, in a list that
/// selects like any other on the Mac, with one confirmation for however many are removed. The list
/// itself is `SavedPasswords`, so it follows what other windows save and remove.
struct SavedPasswordsSection: View {
    /// New passwords are being saved: the section shows even while it's empty.
    let remembers: Bool
    @State private var saved = SavedPasswords.shared
    @State private var selection: Set<ArchivePasswordEntry.ID> = []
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
                    list(entries)
                    if let problem = problem(in: entries) {
                        Label {
                            Text(verbatim: problem)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                        }
                    }
                    HStack {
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
            .onAppear(perform: openForReview)
            .alert(title(of: removal), isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                   presenting: removal) { removal in
                Button("Cancel", role: .cancel) {}
                Button(removal.isAll ? "Remove All" : "Remove", role: .destructive) { remove(removal) }
            } message: { removal in
                if removal.entries.count == 1 {
                    Text("The archive itself stays as it is, but you’ll have to type its password to open it. If it’s open now, it keeps the password until you close it.")
                } else {
                    Text("The archives themselves stay as they are, but you’ll have to type their passwords to open them. Archives already open keep theirs until you close them.")
                }
            }
        }
    }

    /// Rows as tall as their two lines, seven at most before the list scrolls by itself: however many
    /// passwords there are, Remove stays beside them and the arrow keys keep the selected row in view.
    private func list(_ entries: [ArchivePasswordEntry]) -> some View {
        List(selection: $selection) {
            ForEach(entries) { entry in
                SavedPasswordRow(entry: entry)
                    .listRowInsets(EdgeInsets(top: 0, leading: SavedPasswordRow.inset, bottom: 0, trailing: SavedPasswordRow.inset))
                    // The form draws the line under the list.
                    .listRowSeparator(entry == entries.last ? .hidden : .automatic, edges: .bottom)
                    .accessibilityAction(named: Text("Remove")) { askToRemove([entry.id]) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDisabled(entries.count <= Self.wholeRows)
        .environment(\.defaultMinListRowHeight, SavedPasswordRow.height)
        // Past that, half a row at the bottom says there's more.
        .frame(height: (entries.count <= Self.wholeRows ? CGFloat(entries.count) : CGFloat(Self.wholeRows) - 0.5) * SavedPasswordRow.height)
        // Without a selected row nothing showed that Tab had reached the list.
        .focusRing(in: .rect(cornerRadius: Radius.chip), outset: 0, isShown: selection.isEmpty)
        .accessibilityLabel(Text("Saved passwords"))
        // A click on a selected row means all of them, on any other row that one alone.
        .contextMenu(forSelectionType: ArchivePasswordEntry.ID.self) { ids in
            if !ids.isEmpty {
                Button(ids.count == 1 ? String(localized: "Remove Saved Password") : String(localized: "Remove \(ids.count) Saved Passwords"),
                       role: .destructive) { askToRemove(ids) }
            }
        }
        // The Delete key, and Edit › Delete.
        .onDeleteCommand(perform: selection.isEmpty ? nil : { askToRemove(selection) })
    }

    static let wholeRows = 7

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

    /// Design review: `-StowPasswordReview selected|confirm|failed` selects a few, asks about them, or
    /// says that two of them couldn't be removed.
    private func openForReview() {
        guard let review = UserDefaults.standard.string(forKey: "StowPasswordReview") else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            selection = Set(saved.entries.prefix(4).dropFirst().map(\.id))
            if review == "confirm" { askToRemove(selection) }
            if review == "failed" {
                stuck = Set(saved.entries.prefix(3).dropFirst().map(\.id))
                selection = stuck
            }
        }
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
        SavedItemRow(name: entry.displayName, file: entry.identity.path, symbol: "lock.doc") { EmptyView() }
            .frame(height: Self.height)
            .accessibilityElement(children: .combine)
            .help(entry.identity.path)
    }
}
