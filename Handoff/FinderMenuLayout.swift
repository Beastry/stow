import Foundation

/// What a Finder selection is, as far as Stow's menu goes (#451). Worked out from names alone:
/// the menu is built inside Finder's process, which never looks into a file for Stow.
nonisolated enum FinderSelection: String, CaseIterable, Identifiable, Sendable {
    /// Files and folders, or archives mixed with them.
    case files
    /// One archive. Selected parts of one split archive count as one, when the first is among them.
    case archive
    case archives

    var id: Self { self }

    /// Nil for no selection.
    init?(paths: [String]) {
        guard !paths.isEmpty else { return nil }
        guard let archives = Self.archives(in: paths) else {
            self = .files
            return
        }
        self = archives.count == 1 ? .archive : .archives
    }

    /// The selection with one path per archive, or nil when something in it isn't an archive. A
    /// split archive is read through its first part, so other parts on their own are plain files.
    static func archives(in paths: [String]) -> [String]? {
        var hasParts = false
        for path in paths {
            let name = (path as NSString).lastPathComponent
            if SplitArchive.baseName(name) != nil {
                hasParts = true
            } else if ArchiveTypes.type(forFileName: name) == nil {
                return nil
            }
        }
        guard hasParts else { return paths }
        let archives = SplitArchive.onePerArchive(paths.map { URL(filePath: $0) }).map(\.path)
        return archives.allSatisfy { ArchiveTypes.type(forFileName: $0) != nil } ? archives : nil
    }
}

nonisolated extension HandoffAction {
    /// The selections it can be offered for. Stow checks a request against this too.
    func applies(to selection: FinderSelection) -> Bool {
        switch self {
        case .compress, .compressWithPreset, .quickCompress, .addToTray: true
        case .extractHere, .extractTo, .verify: selection != .files
        case .open: selection == .archive
        }
    }

    /// It's about one of several things, which `FinderMenuCommand.ref` names.
    var takesRef: Bool { self == .compressWithPreset }
}

/// What one item in Stow's menu does: an action, and which preset for the one that has several.
nonisolated struct FinderMenuCommand: Hashable, Sendable {
    let action: HandoffAction
    let ref: String?

    /// Nil unless there's a `ref` exactly when the action needs one, of a length Stow would write.
    init?(_ action: HandoffAction, ref: String? = nil) {
        guard action.takesRef == (ref != nil), ref.map({ (1...Self.maximumRefBytes).contains($0.utf8.count) }) ?? true else { return nil }
        self.action = action
        self.ref = ref
    }

    static let maximumRefBytes = 128
}

/// A packing preset (#448) as far as a menu goes: what to call it, and what to ask Stow for. No
/// settings and no folder.
nonisolated struct FinderMenuPreset: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// Refuses what Stow never writes: the extension shows the name as it is.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        guard FinderMenuCommand(.compressWithPreset, ref: id) != nil, !name.isEmpty, name.utf8.count <= 480,
              !name.unicodeScalars.contains(where: {
                  [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
              }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a preset's name"))
        }
    }
}

/// Which of Stow's actions Finder's menu shows for each kind of selection, in which order, and
/// whether they sit in a submenu (#451). Stow saves what people chose and publishes what can be used
/// to the Finder extension (`FinderMenuSettings`), as
/// `{"version":1,"submenu":false,"files":[{"action":"compress","isOn":true}],"archive":[…],"archives":[…]}`.
///
/// **Two versions of Stow read this.** Finder keeps an extension running after Stow is updated, and
/// people go back to an older Stow. So an item nobody here knows is kept, in its place, but never
/// shown; an action that's missing is added at the end, turned off; and a selection that's missing
/// has its usual actions.
///
/// **Later additions need no new version** as long as an older Stow can skip them. A packing preset
/// has an action of its own, with the preset in `ref`: an identifier Stow looks up, never a path, a
/// bookmark or a password. A favorite folder can come the same way. `version` goes up only when an
/// older Stow would misread the rest; it then shows its usual menu.
nonisolated struct FinderMenuLayout: Equatable, Sendable {
    struct Item: Codable, Hashable, Sendable {
        /// A `HandoffAction`, or one from a newer Stow.
        var action: String
        var isOn: Bool
        /// Which preset `compressWithPreset` is about, or what a later action is.
        var ref: String?

        init(_ command: FinderMenuCommand, isOn: Bool) {
            action = command.action.rawValue
            ref = command.ref
            self.isOn = isOn
        }

        fileprivate init(_ action: HandoffAction, isOn: Bool) {
            self.action = action.rawValue
            self.isOn = isOn
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            action = try container.decode(String.self, forKey: .action)
            isOn = try container.decode(Bool.self, forKey: .isOn)
            ref = try container.decodeIfPresent(String.self, forKey: .ref)
            guard !action.isEmpty, action.utf8.count <= 64, ref?.utf8.count ?? 0 <= FinderMenuCommand.maximumRefBytes else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Too long"))
            }
        }

        /// What it does, when this Stow knows the action and it fits the selection.
        fileprivate func command(for selection: FinderSelection) -> FinderMenuCommand? {
            guard let action = HandoffAction(rawValue: action), action.applies(to: selection) else { return nil }
            return FinderMenuCommand(action, ref: ref)
        }

        fileprivate var isPreset: Bool { action == HandoffAction.compressWithPreset.rawValue }

        private var identity: [String?] { [action, ref] }

        /// The items without repeats, and with every action and preset the selection can have.
        fileprivate static func completed(_ items: [Item], for selection: FinderSelection, presets: [FinderMenuPreset] = []) -> [Item] {
            var seen: Set<[String?]> = []
            let items = items.filter { seen.insert($0.identity).inserted }
            return items + (FinderMenuLayout.offered.filter { $0.applies(to: selection) }.map { Item($0, isOn: false) }
                + presets.compactMap { FinderMenuCommand(.compressWithPreset, ref: $0.id).map { Item($0, isOn: false) } })
                .filter { !seen.contains($0.identity) }
        }
    }

    static let version = 1
    static let maximumItems = 128

    /// Every action, in the order the ones nobody turned on are listed. Presets follow them.
    private static let offered: [HandoffAction] = [.extractHere, .extractTo, .open, .verify, .compress, .quickCompress, .addToTray]

    /// Stow's menu until someone changes it.
    static func standardActions(for selection: FinderSelection) -> [HandoffAction] {
        switch selection {
        case .files: [.compress]
        case .archive: [.extractHere, .extractTo, .open, .compress]
        case .archives: [.extractHere, .extractTo, .compress]
        }
    }

    static let standard = FinderMenuLayout()

    /// One "Stow" item that opens to the actions, rather than each of them in Finder's own menu.
    var usesSubmenu = false
    private var lists: [FinderSelection: [Item]]
    /// The presets there are (`offering`). They're saved elsewhere; an item for another one isn't shown.
    private(set) var presets: [FinderMenuPreset] = []

    private init(lists: [FinderSelection: [Item]] = [:]) {
        self.lists = Dictionary(uniqueKeysWithValues: FinderSelection.allCases.map { selection in
            // Listed where it would be in the full menu, not after the ones that are on.
            let standard = Self.standardActions(for: selection)
            return (selection, lists[selection].map { Item.completed($0, for: selection) }
                ?? Self.offered.filter { $0.applies(to: selection) }.map { Item($0, isOn: standard.contains($0)) })
        })
    }

    // MARK: - Presets

    /// This layout with these presets to choose from. One it hasn't met comes last, turned off, so a
    /// new preset changes nobody's menu. One that isn't among them was deleted and is dropped, unless
    /// `isComplete` is false because the saved presets can't be read; then it's kept but not shown.
    func offering(_ presets: [FinderMenuPreset], isComplete: Bool = true) -> FinderMenuLayout {
        let ids = Set(presets.map(\.id))
        var layout = self
        layout.presets = presets
        for (selection, items) in lists {
            let kept = items.filter { !$0.isPreset || !isComplete || $0.ref.map(ids.contains) ?? false }
            layout.lists[selection] = Item.completed(kept, for: selection, presets: presets)
        }
        return layout
    }

    func preset(for command: FinderMenuCommand) -> FinderMenuPreset? {
        command.action == .compressWithPreset ? presets.first { $0.id == command.ref } : nil
    }

    /// What this Stow can show for `item`: nothing for an action or a preset it doesn't know.
    private func command(_ item: Item, for selection: FinderSelection) -> FinderMenuCommand? {
        guard let command = item.command(for: selection), !command.action.takesRef || preset(for: command) != nil else { return nil }
        return command
    }

    // MARK: - The menu

    /// What the menu shows, in order.
    func commands(for selection: FinderSelection) -> [FinderMenuCommand] {
        let chosen = lists[selection, default: []].filter(\.isOn)
        let commands = chosen.compactMap { command($0, for: selection) }
        guard commands.isEmpty, !chosen.isEmpty else { return commands }
        // Everything chosen came with a newer Stow: the usual actions rather than no menu.
        return Self.standardActions(for: selection).compactMap { FinderMenuCommand($0) }
    }

    /// What the extension gets: only what this Stow can carry out now, and the names of the presets in it.
    func published(offering isUsable: (HandoffAction) -> Bool) -> FinderMenuLayout {
        let commands = Dictionary(uniqueKeysWithValues: FinderSelection.allCases.map { selection in
            (selection, self.commands(for: selection).filter { isUsable($0.action) })
        })
        var layout = FinderMenuLayout(lists: commands.mapValues { $0.map { Item($0, isOn: true) } })
        layout.usesSubmenu = usesSubmenu
        let used = Set(commands.values.joined())
        return layout.offering(presets.filter { preset in used.contains { $0.ref == preset.id } })
    }

    // MARK: - Editing

    struct Row: Identifiable, Equatable, Sendable {
        var command: FinderMenuCommand
        var isOn: Bool
        var id: FinderMenuCommand { command }
    }

    /// What people can turn on and put in order, in the menu's order.
    func rows(for selection: FinderSelection) -> [Row] {
        lists[selection, default: []].compactMap { item in
            command(item, for: selection).map { Row(command: $0, isOn: item.isOn) }
        }
    }

    mutating func set(_ command: FinderMenuCommand, isOn: Bool, for selection: FinderSelection) {
        guard let index = lists[selection]?.firstIndex(where: { self.command($0, for: selection) == command }) else { return }
        lists[selection]?[index].isOn = isOn
    }

    /// Moves rows, with offsets as `onMove` gives them. What this Stow doesn't show stays where it is.
    mutating func move(_ source: IndexSet, to destination: Int, for selection: FinderSelection) {
        guard var items = lists[selection] else { return }
        let shown = items.indices.filter { command(items[$0], for: selection) != nil }
        guard (0...shown.count).contains(destination), source.allSatisfy(shown.indices.contains) else { return }
        let moving = source.map { items[shown[$0]] }
        var order = shown.indices.filter { !source.contains($0) }.map { items[shown[$0]] }
        order.insert(contentsOf: moving, at: destination - source.count { $0 < destination })
        for (slot, item) in zip(shown, order) { items[slot] = item }
        lists[selection] = items
    }

    /// One row up (`-1`) or down (`1`).
    mutating func move(_ command: FinderMenuCommand, by step: Int, for selection: FinderSelection) {
        guard let index = rows(for: selection).firstIndex(where: { $0.command == command }) else { return }
        move([index], to: step < 0 ? index + step : index + step + 1, for: selection)
    }

    func canMove(_ command: FinderMenuCommand, by step: Int, for selection: FinderSelection) -> Bool {
        let rows = rows(for: selection)
        guard let index = rows.firstIndex(where: { $0.command == command }) else { return false }
        return rows.indices.contains(index + step)
    }
}

// MARK: - Saving

nonisolated extension FinderMenuLayout: Codable {
    private enum CodingKeys: String, CodingKey { case version, submenu, files, archive, archives }

    private static func key(for selection: FinderSelection) -> CodingKeys {
        switch selection {
        case .files: .files
        case .archive: .archive
        case .archives: .archives
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == Self.version else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Another version")
        }
        var lists: [FinderSelection: [Item]] = [:]
        for selection in FinderSelection.allCases {
            guard let list = try? container.decode(ReadableItems<Item>.self, forKey: Self.key(for: selection)) else { continue }
            lists[selection] = Array(list.items.prefix(Self.maximumItems))
        }
        self.init(lists: lists)
        usesSubmenu = (try? container.decode(Bool.self, forKey: .submenu)) ?? false
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.version, forKey: .version)
        try container.encode(usesSubmenu, forKey: .submenu)
        for (selection, items) in lists { try container.encode(items, forKey: Self.key(for: selection)) }
    }

    /// `UserDefaults` value; empty for the standard menu, so later standards reach people who never
    /// changed it.
    var encoded: String {
        guard self != .standard else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Nil when what's saved is damaged or from a newer Stow.
    init?(encoded: String) {
        guard !encoded.isEmpty else {
            self = .standard
            return
        }
        guard let layout = BoundedJSON.decode(Self.self, from: Data(encoded.utf8)) else { return nil }
        self = layout
    }
}

/// A list where an item that can't be read, or isn't one, is left out and the others stay.
nonisolated struct ReadableItems<Item: Decodable>: Decodable {
    let items: [Item]

    private struct Entry: Decodable {
        let item: Item?
        init(from decoder: any Decoder) throws { item = try? Item(from: decoder) }
    }

    init(from decoder: any Decoder) throws {
        items = try decoder.singleValueContainer().decode([Entry].self).compactMap(\.item)
    }
}

/// JSON from outside this process: the settings the extension reads, and the requests Stow takes.
/// Refused before it's parsed when it's larger, or nested deeper, than anything Stow writes.
nonisolated enum BoundedJSON {
    static let maximumDepth = 8

    static func decode<T: Decodable>(_ type: T.Type, from data: Data, maximumBytes: Int = FinderMenuSettings.maximumBytes,
                                     decoder: JSONDecoder = JSONDecoder()) -> T? {
        guard data.count <= maximumBytes, isShallow(data) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    /// At most `maximumBytes` of a file, or nil when there's more.
    static func read(_ url: URL, maximumBytes: Int) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: maximumBytes + 1) ?? Data(), data.count <= maximumBytes else { return nil }
        return data
    }

    private static func isShallow(_ data: Data) -> Bool {
        var depth = 0, inString = false, isEscaped = false
        for byte in data {
            if inString {
                if isEscaped { isEscaped = false }
                else if byte == UInt8(ascii: "\\") { isEscaped = true }
                else if byte == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
                if depth > maximumDepth { return false }
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            default: break
            }
        }
        return true
    }
}
