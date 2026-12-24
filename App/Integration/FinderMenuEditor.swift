import SwiftUI

/// Settings › Finder & Permissions › Finder Menu (#451): the actions Finder shows for one kind of
/// selection, in the menu's order, with its symbols and names. Rows are dragged into order and
/// switched on and off in place.
struct FinderMenuEditor: View {
    let settings: IntegrationSettings
    @AppStorage(SettingsKeys.trayEnabled) private var trayIsOn = false
    /// `-StowFinderSelection archive` (any `FinderSelection` raw value) picks the list for design shots.
    @State private var selection: FinderSelection
    @State private var focused: FinderMenuCommand?

    init(settings: IntegrationSettings, selection: FinderSelection? = nil) {
        self.settings = settings
        _selection = State(initialValue: selection ?? UserDefaults.standard.string(forKey: "StowFinderSelection")
            .flatMap(FinderSelection.init(rawValue:)) ?? .archive)
    }

    var body: some View {
        Section {
            if let menu = settings.finderMenu {
                Picker("When you select", selection: $selection) {
                    ForEach(FinderSelection.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                list(menu)
                Toggle(isOn: Binding(get: { menu.usesSubmenu }, set: { isOn in change { $0.usesSubmenu = isOn } })) {
                    Text("Group in a Stow submenu")
                    Text("When only one action applies, it stays in the menu itself.")
                }
            } else {
                LabeledContent {
                    restoreDefaults
                } label: {
                    Text("Your menu can’t be read")
                    Text("It may be from a newer version of Stow. Finder shows the standard menu.")
                }
            }
        } header: {
            Text("Finder Menu").accessibilityAddTraits(.isHeader)
        } footer: {
            if settings.finderMenu != nil {
                VStack(alignment: .leading, spacing: Space.m) {
                    Text("Drag actions into the order you want, or select one and press ⌥↑ or ⌥↓. If Finder still shows an earlier menu after an update, hold Option, Control-click Finder in the Dock and choose Relaunch.")
                    restoreDefaults
                }
            }
        }
    }

    private var restoreDefaults: some View {
        Button("Restore Defaults") { settings.setFinderMenu(.standard) }
            .disabled(settings.isStandardFinderMenu)
    }

    /// A list of its own inside the form, which can't reorder its rows. As tall as its rows, so the
    /// page is what scrolls.
    private func list(_ menu: FinderMenuLayout) -> some View {
        let rows = menu.rows(for: selection)
        return List(selection: $focused) {
            ForEach(rows) { row in
                FinderMenuRow(title: FinderMenu.title(for: row.command.action, selection: selection, name: menu.choice(for: row.command)?.name),
                              detail: detail(row.command), symbol: FinderMenu.symbol(for: row.command.action),
                              isAvailable: row.command.action != .addToTray || trayIsOn,
                              isOn: Binding(get: { row.isOn }, set: { isOn in
                                  change { $0.set(row.command, isOn: isOn, for: selection) }
                              }))
                    .listRowInsets(EdgeInsets(top: 0, leading: FinderMenuRow.inset, bottom: 0, trailing: FinderMenuRow.inset))
                    // The form draws the line under the list.
                    .listRowSeparator(row == rows.last ? .hidden : .automatic, edges: .bottom)
                    .contextMenu { moves(row.command, in: menu) }
                    .accessibilityActions { moves(row.command, in: menu) }
            }
            .onMove { source, destination in change { $0.move(source, to: destination, for: selection) } }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDisabled(true)
        .environment(\.defaultMinListRowHeight, FinderMenuRow.height)
        .frame(height: CGFloat(rows.count) * FinderMenuRow.height)
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            guard press.modifiers.contains(.option), let focused else { return .ignored }
            change { $0.move(focused, by: press.key == .upArrow ? -1 : 1, for: selection) }
            return .handled
        }
        // Without a selected row nothing showed that Tab had reached the list.
        .focusRing(in: .rect(cornerRadius: Radius.chip), outset: 0, isShown: focused == nil)
        .onChange(of: selection) { focused = nil }
    }

    @ViewBuilder private func moves(_ command: FinderMenuCommand, in menu: FinderMenuLayout) -> some View {
        Button("Move Up") { change { $0.move(command, by: -1, for: selection) } }
            .keyboardShortcut(.upArrow, modifiers: .option)
            .disabled(!menu.canMove(command, by: -1, for: selection))
        Button("Move Down") { change { $0.move(command, by: 1, for: selection) } }
            .keyboardShortcut(.downArrow, modifiers: .option)
            .disabled(!menu.canMove(command, by: 1, for: selection))
    }

    private func change(_ edit: (inout FinderMenuLayout) -> Void) {
        guard var menu = settings.finderMenu else { return }
        edit(&menu)
        settings.setFinderMenu(menu)
    }

    private func detail(_ command: FinderMenuCommand) -> String {
        switch command.action {
        case .extractHere: String(localized: "Into the folder the archive is in")
        case .extractTo: String(localized: "Into a folder you choose")
        case .extractToFolder: command.ref.flatMap { settings.favoriteFolders[$0] }.map { SavedItemRow<EmptyView>.displayPath($0.place.url) } ?? ""
        case .open: String(localized: "Look inside without extracting")
        case .compress: String(localized: "Choose the name, format and password first")
        // What it packs, as in the list of presets under Packing.
        case .compressWithPreset: command.ref.flatMap { settings.packPresets[$0]?.settings.summary } ?? ""
        case .quickCompress: String(localized: "Beside the original, with your Packing settings")
        case .verify: String(localized: "Look for damage without extracting")
        case .addToTray where !trayIsOn: String(localized: "Needs the Tray, which is off")
        case .addToTray: String(localized: "Gather files to pack, extract or collect later")
        }
    }
}

/// Settings › Finder & Permissions › Favorite Folders (#451): each folder over where it is. What the
/// menu above does with them is arranged there, like everything else in it.
struct FavoriteFoldersSection: View {
    let settings: IntegrationSettings
    @State private var problem: String?

    var body: some View {
        let favorites = settings.favoriteFolders
        Section {
            if favorites.isReadable {
                ForEach(favorites.folders) { folder in
                    SavedItemRow(folder: folder.place.url) {
                        Button("Remove") {
                            problem = nil
                            settings.removeFavoriteFolder(folder.id)
                        }
                        .accessibilityHint(folder.place.name)
                    }
                }
                Button("Add Folder…", action: add)
                    .disabled(favorites.folders.count >= FavoriteFolders.maximumFolders)
            } else {
                LabeledContent {
                    Button("Start a New List") { settings.startNewFavoriteFolders() }
                } label: {
                    Text("These folders can’t be read")
                    Text("They may be from a newer version of Stow.")
                }
            }
        } header: {
            Text("Favorite Folders").accessibilityAddTraits(.isHeader)
        } footer: {
            if let problem {
                Text(verbatim: problem).foregroundStyle(.red)
            } else {
                Text("Add the folders you extract into often. When you select archives, Finder’s menu extracts straight into them. If one can’t be reached, Stow asks where to extract.")
            }
        }
    }

    private func add() {
        Task {
            guard let folder = await PackDestination.chooseFavorite() else { return }
            do {
                try settings.addFavoriteFolder(PackPreset.Destination(remembering: folder))
                problem = nil
            } catch {
                problem = PackPreset.Destination.notRemembered(folder)
            }
        }
    }
}

private struct FinderMenuRow: View {
    /// Two lines of text and the space around them.
    static let height: CGFloat = 46
    /// With the 8 points a plain list adds itself, lines the rows up with the form's own.
    static let inset: CGFloat = 2
    let title: String
    let detail: String
    let symbol: String
    let isAvailable: Bool
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: Space.m) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            .accessibilityHidden(true) // the switch says it
            Spacer(minLength: 0)
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(!isAvailable)
                .accessibilityHint(detail)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .frame(height: Self.height)
    }
}

private extension FinderSelection {
    static let comment: StaticString = "Settings › Finder Menu, after \"When you select\": which selection the list below is for."

    var title: String {
        switch self {
        case .files: String(localized: "finder.selection.files", defaultValue: "Files or Folders", comment: Self.comment)
        case .archive: String(localized: "finder.selection.archive", defaultValue: "One Archive", comment: Self.comment)
        case .archives: String(localized: "finder.selection.archives", defaultValue: "Several Archives", comment: Self.comment)
        }
    }
}
