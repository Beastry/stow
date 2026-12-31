import Foundation

/// Where items go when they're moved to another folder of the same archive, a new one or one that's open
/// (#564). It works with paths alone: nothing on disk is looked at, and nothing moves until the archive does it.
nonisolated struct MovePlan: Sendable {
    typealias Move = EditOperation.Arrangement.Move

    /// An item whose name is taken where it goes, by something there or by one that goes there too.
    struct Clash: Sendable {
        let from: String
        /// What's there under that name; none when only the moved ones share it.
        let existing: Set<String>
        /// What it's called when both stay.
        let keptName: String
        var name: String { PathParts.name(of: from) }
    }

    /// The folder they go into; empty for the top of the archive.
    let folder: String
    /// What moves, in the order it was given: only the outermost of what was chosen, and nothing that's there already.
    let items: [String]
    let clashes: [Clash]
    /// An item that would have to go into itself. Then nothing moves.
    let intoItself: String?

    var isPossible: Bool { intoItself == nil && !items.isEmpty }

    /// Not when that would take away what's being moved: "Docs" is in the "Docs" it would replace.
    var canReplace: Bool {
        let existing = Set(clashes.flatMap(\.existing))
        return !existing.isEmpty && !items.contains { PathParts.contains($0, inAnyOf: existing) }
    }

    /// `siblings`: what's in the folder now, by `PathParts.diskKey` of its name.
    init(_ chosen: [String], into folder: String, among siblings: [String: Set<String>], isPlainFolder: (String) -> Bool) {
        self.folder = folder
        let outermost = Self.outermost(chosen)
        intoItself = outermost.first { PathParts.contains(folder, in: $0) }
        items = outermost.filter { PathParts.folder(of: $0) != folder }
        let keys = items.map { PathParts.diskKey(PathParts.name(of: $0)) }
        let coming = Set(keys)
        var taken = Set(siblings.keys)
        var clashes: [Clash] = []
        for (item, key) in zip(items, keys) where !taken.insert(key).inserted {
            let name = PathParts.name(of: item), isFolder = isPlainFolder(item)
            var attempt = 2, kept = PathParts.numbered(name, attempt, isFolder: isFolder)
            while taken.contains(PathParts.diskKey(kept)) || coming.contains(PathParts.diskKey(kept)) {
                attempt += 1
                kept = PathParts.numbered(name, attempt, isFolder: isFolder)
            }
            taken.insert(PathParts.diskKey(kept))
            clashes.append(Clash(from: item, existing: siblings[key] ?? [], keptName: kept))
        }
        self.clashes = clashes
    }

    /// `replacing`: what's there makes way. Moved items that share a name with each other are all kept either way.
    func moves(replacing: Bool) -> (moves: [Move], replaced: [String]) {
        let names = Dictionary(clashes.map { ($0.from, $0) }, uniquingKeysWith: { first, _ in first })
        var replaced = Set<String>()
        let moves = items.map { item in
            var name = PathParts.name(of: item)
            if let clash = names[item] {
                if replacing, !clash.existing.isEmpty, replaced.isDisjoint(with: clash.existing) {
                    replaced.formUnion(clash.existing)
                } else {
                    name = clash.keptName
                }
            }
            return Move(from: item, to: Self.path(of: name, in: folder))
        }
        return (moves, replaced.sorted())
    }

    /// Whether moving `chosen` into `folder` would do anything: asked for every step of a drag, so without the names there.
    static func wouldMove(_ chosen: Set<String>, from folders: Set<String>, into folder: String) -> Bool {
        !chosen.isEmpty && folders != [folder] && !PathParts.contains(folder, inAnyOf: chosen)
    }

    static func outermost(_ paths: [String]) -> [String] {
        let chosen = Set(paths)
        var seen = Set<String>()
        return paths.filter { !PathParts.isInside($0, anyOf: chosen) && seen.insert($0).inserted }
    }

    /// The deepest folder that holds all of them: where a new folder for them belongs.
    static func commonFolder(of paths: [String]) -> String {
        guard var common = paths.first.map(PathParts.folder(of:)) else { return "" }
        for path in paths.dropFirst() {
            while !common.isEmpty, !PathParts.contains(PathParts.folder(of: path), in: common) { common = PathParts.folder(of: common) }
        }
        return common
    }

    /// "New Folder", numbered when that's taken.
    static func newFolderName(among siblings: Set<String>) -> String {
        let name = String(localized: "New Folder")
        return (1...).lazy.map { PathParts.numbered(name, $0, isFolder: true) }.first { !siblings.contains(PathParts.diskKey($0)) }!
    }

    static func path(of name: String, in folder: String) -> String { folder.isEmpty ? name : folder + "/" + name }

    /// Why a name can't be used, in either kind of archive.
    static func problem(with name: String) -> String? {
        guard !name.isEmpty, !PathParts.hasSlash(name), name != ".", name != "..", !name.utf8.contains(where: { $0 == 0 || $0 == 10 }) else {
            return String(localized: "Enter a name without a slash.")
        }
        guard name.utf16.count <= PathParts.longestName else {
            return String(localized: "That name is too long to unpack on a Mac. Choose a shorter one.")
        }
        return nil
    }

    var intoItselfMessage: String? {
        intoItself.map { String(localized: "“\(PathParts.name(of: $0))” can’t go into itself.") }
    }

    /// "Move “Notes.txt”", as Undo and the Move To window name it.
    static func title(for items: [String]) -> String {
        items.count == 1 ? String(localized: "Move “\(PathParts.name(of: items[0]))”") : String(localized: "Move \(items.count) Items")
    }
}

/// The empty folders behind the ones people make in an archive. Everything that's packed comes from a file or
/// folder on disk, with its date and permissions, and so do these.
nonisolated enum MadeFolder {
    private static let parent = FileManager.default.temporaryDirectory.appending(path: "New Folders", directoryHint: .isDirectory)

    static func make() throws -> URL {
        let url = parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// An archive can stay open for days, and macOS clears temporary folders.
    static func restore(_ urls: some Sequence<URL>) {
        for url in urls { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    static func remove(_ urls: some Sequence<URL>) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}

extension Prompt {
    /// Moved items whose names are taken where they go. Laid out as for added files (`importConflictPrompt`): Cancel,
    /// Replace unless it would take away what's moved, and Keep Both as the default.
    static func moveConflict(_ plan: MovePlan, in place: String, replacesFolder: Bool, undoNote: String) -> Prompt {
        let taken = plan.clashes.filter { !$0.existing.isEmpty }
        var seen = Set<String>()
        let names = taken.map(\.name).filter { seen.insert(PathParts.diskKey($0)).inserted }
        let title = switch names.count {
        case 0: String(localized: "Some items you’re moving have the same name.")
        case 1: String(localized: "“\(names[0])” is already in “\(place)”.")
        case 2: String(localized: "“\(names[0])” and “\(names[1])” are already in “\(place)”.")
        default: String(localized: "“\(names[0])” and \(names.count - 1) other items are already in “\(place)”.")
        }
        let kept = plan.clashes.map { "“\($0.keptName)”" }
        let shown = kept.prefix(2).joined(separator: String(localized: "list.separator", defaultValue: ", ",
                                                            comment: "Between names in a short list (Chinese uses 、)."))
        var details = [(label: String(localized: "Keep Both"),
                        value: kept.count > 2 ? String(localized: "Moves them as \(shown) and \(kept.count - 2) more")
                            : kept.count == 2 ? String(localized: "Moves them as \(shown)") : String(localized: "Moves it as \(shown)"))]
        if plan.canReplace {
            details.append((String(localized: "Replace"), replacesFolder
                ? String(localized: "Removes what’s there now, and everything inside a replaced folder")
                : String(localized: "Removes what’s there now")))
        }
        var choices: [Choice] = [.init(title: String(localized: "Cancel"), role: .cancel)]
        if plan.canReplace { choices.append(.init(title: String(localized: "Replace"))) }
        choices.append(.init(title: String(localized: "Keep Both"), role: .primary))
        return Prompt(symbol: replacesFolder ? "folder.fill" : "doc.on.doc.fill", title: title, message: undoNote,
                      details: details, choices: choices)
    }

    /// Whether the answer to `moveConflict` replaces; nil when it was cancelled.
    func replaces(_ answer: Answer) -> Bool? {
        switch choices[answer.choice].role {
        case .cancel: nil
        case .normal: true
        case .primary: false
        }
    }
}
