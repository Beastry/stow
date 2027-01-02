import SwiftUI

/// What the Move To window is open for: items of an archive, a new one or one that's open, and its folders (#564).
struct MoveRequest: Identifiable {
    struct Folder: Identifiable, Hashable {
        /// Empty for the top of the archive.
        let path: String
        let name: String
        let depth: Int
        /// False where all of the items are already.
        let isPossible: Bool
        var id: String { path }
    }

    let id = UUID()
    let items: [String]
    let archiveName: String
    /// As a tree from the top down, without the folders that move and what's in them, and without what's in apps
    /// and other packages.
    let folders: [Folder]
    let move: (String) -> Void

    init(items: [String], archiveName: String, folders: some Sequence<String>, move: @escaping (String) -> Void) {
        self.items = items
        self.archiveName = archiveName
        self.move = move
        let moving = Set(items), places = Set(items.map(PathParts.folder(of:)))
        var inside: [String: [(path: String, name: String)]] = [:]
        for path in folders where !path.isEmpty && !moving.contains(path) {
            let name = PathParts.name(of: path)
            // A folder that's left out isn't reached below, nor is anything in it.
            if !ArchiveEntry.isPackageName(name) { inside[PathParts.folder(of: path), default: []].append((path, name)) }
        }
        var tree = [Folder(path: "", name: archiveName, depth: 0, isPossible: places != [""])]
        var waiting = [(path: "", depth: 0)]
        while let (folder, depth) = waiting.popLast() {
            if !folder.isEmpty {
                tree.append(Folder(path: folder, name: PathParts.name(of: folder), depth: depth, isPossible: places != [folder]))
            }
            let next = (inside[folder] ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
            waiting += next.map { ($0.path, depth + 1) }
        }
        self.folders = tree
    }

    /// The folders whose names have `query` in them, or all of them.
    func matches(_ query: String) -> [Folder] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? folders : folders.filter { $0.isPossible && $0.name.localizedStandardContains(query) }
    }
}

/// Edit › Move To…: every folder of the archive, to choose from by typing, with the arrow keys or with the pointer.
/// Dragging does the same for a folder that shows.
struct MoveSheet: View {
    let request: MoveRequest
    let choose: (String) -> Void
    let cancel: () -> Void
    @State private var query = ""
    @State private var selection: String?
    @FocusState private var isTyping: Bool

    init(request: MoveRequest, choose: @escaping (String) -> Void, cancel: @escaping () -> Void) {
        self.request = request
        self.choose = choose
        self.cancel = cancel
        _selection = State(initialValue: request.folders.first(where: \.isPossible)?.path)
    }

    var body: some View {
        let folders = request.matches(query)
        PromptCard(symbol: "folder", title: MovePlan.title(for: request.items),
                   message: String(localized: "Choose a folder in “\(request.archiveName)”.")) {
            VStack(spacing: Space.s) {
                TextField("Search folders", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($isTyping)
                list(folders)
            }
            .padding(.leading, 32 + Space.m)
        } buttons: {
            Button("Cancel", role: .cancel, action: cancel)
                .keyboardShortcut(.cancelAction)
            Button("Move") { if let selection { choose(selection) } }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
                .disabled(selection == nil)
        }
        .defaultFocus($isTyping, true)
        .onAppear { isTyping = true }
        .onChange(of: query) { selection = request.matches(query).first(where: \.isPossible)?.path }
        // The field keeps the keyboard, and the arrows go through the folders under it.
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            step(press.key == .downArrow ? 1 : -1, in: request.matches(query).filter(\.isPossible))
            return .handled
        }
    }

    private func list(_ folders: [MoveRequest.Folder]) -> some View {
        ScrollViewReader { rows in
            List(folders, selection: $selection) { folder in
                row(folder)
                    .id(folder.path)
                    .selectionDisabled(!folder.isPossible)
                    .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(.primary.opacity(0.04), in: .rect(cornerRadius: Radius.card))
            .clipShape(.rect(cornerRadius: Radius.card))
            .overlay { RoundedRectangle(cornerRadius: Radius.card).strokeBorder(.separator).allowsHitTesting(false) }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { paths in
                if let path = paths.first, folders.contains(where: { $0.path == path && $0.isPossible }) { choose(path) }
            }
            .onChange(of: selection) { _, path in if let path { rows.scrollTo(path) } }
            .overlay {
                if folders.isEmpty {
                    Text("No folder with that name").foregroundStyle(.secondary)
                }
            }
        }
        .frame(height: 220)
    }

    private func row(_ folder: MoveRequest.Folder) -> some View {
        let isTree = query.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: Space.s) {
            Image(systemName: folder.path.isEmpty ? "archivebox.fill" : "folder.fill")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(verbatim: folder.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(folder.isPossible ? .primary : .secondary)
            Spacer(minLength: 0)
            if !isTree {
                // Where it is, once the tree doesn't say so.
                Text(verbatim: PathParts.names(in: PathParts.folder(of: folder.path)).joined(separator: " › "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .padding(.leading, isTree ? CGFloat(min(folder.depth, 8)) * 14 : 0)
        .help(folder.isPossible ? folder.path : String(localized: "It’s in this folder now"))
    }

    private func step(_ step: Int, in folders: [MoveRequest.Folder]) {
        guard !folders.isEmpty else { return }
        let current = folders.firstIndex { $0.path == selection }
        selection = folders[current.map { max(0, min(folders.count - 1, $0 + step)) } ?? 0].path
    }
}

extension View {
    /// The move itself waits until the window is gone: it may have a question of its own.
    func moveSheet(_ request: Binding<MoveRequest?>, isActive: Bool = true) -> some View {
        modifier(MoveSheetPresenter(request: request, isActive: isActive))
    }
}

private struct MoveSheetPresenter: ViewModifier {
    @Binding var request: MoveRequest?
    let isActive: Bool
    @State private var chosen: (() -> Void)?

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { isActive ? request : nil }, set: { if isActive { request = $0 } }), onDismiss: {
            let move = chosen
            chosen = nil
            move?()
        }) { request in
            MoveSheet(request: request, choose: { folder in
                chosen = { request.move(folder) }
                self.request = nil
            }, cancel: { self.request = nil })
            .staysOnOverPasswordCard()
        }
    }
}
