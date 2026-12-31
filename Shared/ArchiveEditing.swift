import Foundation

nonisolated enum EditableFormat: String, Codable, CaseIterable, Sendable {
    case zip, sevenZip, tar

    init?(listing: ArchiveListing, fileName: String) {
        // Saving a recovered ZIP would replace the original by the part of it that could be read.
        guard listing.recovery == nil else { return nil }
        // 7-Zip doesn't change one, and it may have held more.
        guard listing.lacksEnd != true else { return nil }
        // Only one of the parts would be rewritten.
        guard listing.volumes == nil else { return nil }
        // An edit would go by names with backslashes, where Stow shows folders.
        guard !listing.entries.contains(where: { $0.hasBackslashes == true }) else { return nil }
        // Updating an embedded ZIP may discard or rewrite unrelated surrounding bytes.
        guard listing.type.lowercased() != "zip" ||
                ((listing.startOffset ?? 0) == 0 && (listing.tailSize ?? 0) == 0) else { return nil }
        self.init(listingType: listing.type, fileName: fileName)
    }

    init?(listingType: String, fileName: String) {
        let name = fileName.lowercased()
        guard !name.contains(".tar."), name.range(of: #"\.(\d{3,}|z\d+|r\d+)$|(^|\.)part\d+\.|\.(tgz|tbz2?|txz|tlz4|gz|bz2|xz|lz|lzma|zst|lz4)$"#,
                         options: .regularExpression) == nil else { return nil }
        switch listingType.lowercased() {
        case "zip": self = .zip
        case "7z": self = .sevenZip
        case "tar": self = .tar
        default: return nil
        }
    }

    var fileExtension: String { self == .sevenZip ? "7z" : rawValue }
}

nonisolated enum EditOperation: Codable, Hashable, Sendable {
    struct ImportItem: Codable, Hashable, Sendable {
        var name: String
        var source: String
    }

    case importItems(destinationFolder: String, items: [ImportItem], replacing: [String])
    case add(destinationFolder: String, items: [String])
    case replace(path: String, item: String)
    case delete(paths: [String])
    case rename(from: String, to: String)
    case arrange(Arrangement)

    /// Entries that go to other places in the archive at once, for one step to undo (#564).
    struct Arrangement: Codable, Hashable, Sendable {
        struct Move: Codable, Hashable, Sendable {
            var from: String
            var to: String
        }

        struct Folder: Codable, Hashable, Sendable {
            var path: String
            /// The empty folder on disk it's added from.
            var source: String
        }

        /// A new one, there before anything moves: often into it.
        var folder: Folder?
        /// None of these is inside another.
        var moves: [Move] = []
        /// What makes way for them, with everything in it.
        var replacing: [String] = []
    }
}

/// Where paths are after some of them, each with everything in it, went elsewhere at once.
nonisolated struct PathMoves: Sendable {
    private let targets: [String: String]

    /// No path here is inside another.
    init(_ moves: some Sequence<(from: String, to: String)>) {
        targets = Dictionary(moves.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
    }

    init(_ moves: [EditOperation.Arrangement.Move]) { self.init(moves.map { (from: $0.from, to: $0.to) }) }

    /// Nil when it stayed. As quick with many moves as with one.
    func target(of path: String) -> String? {
        if targets.isEmpty { return nil }
        if let target = targets[path] { return target }
        var folder = PathParts.folder(of: path)
        while !folder.isEmpty {
            if let target = targets[folder] { return target + (PathParts.rest(of: path, after: folder) ?? "") }
            folder = PathParts.folder(of: folder)
        }
        return nil
    }

    func callAsFunction(_ path: String) -> String { target(of: path) ?? path }
}

nonisolated struct EditRequest: Codable, Sendable {
    var version = EngineContract.version
    var operationID: String
    var format: EditableFormat
    var operations: [EditOperation]
    var password: String?
    var encryptNewItems = true
    var verify = true
}

nonisolated struct EditReport: Codable, Sendable {
    var version = EngineContract.version
    var size: Int64
    var verified: Bool
    var listing: ArchiveListing
}

/// Pure planning. Arguments use ../work.<extension>, relative to the engine's laid-out tree.
nonisolated enum EditPlan {
    struct Source: Equatable, Sendable {
        var item: String
        var path: String
        var requiresRegularFile = false
    }

    struct Step: Equatable, Sendable {
        var arguments: [String]
        /// The entries it is for, which follow the arguments in a list file: there can be more than
        /// fit on a command line.
        var names: [String] = []
        var sources: [Source] = []
    }

    private struct Node {
        var entry: ListedEntry
        var original: String?
        var item: String?
        var requiresRegularFile = false
        /// A folder the archive has no entry for, only files in it. It's gone when they are.
        var isImplied = false
        /// Its place in the listing; what's added goes to the end.
        var order = 0
    }

    /// The archive's entries by path, and what is in each folder.
    private struct Tree {
        private(set) var nodes: [String: Node] = [:]
        private var contents: [String: Set<String>] = [:]
        private var next = 0

        init(minimumCapacity: Int) { nodes.reserveCapacity(minimumCapacity) }

        var inOrder: [Node] { nodes.values.sorted { $0.order < $1.order } }

        /// Adds an entry, and the folders it is in where nothing stands for them.
        mutating func insert(_ node: Node, order: Int? = nil, isListed: Bool = false) {
            var node = node, path = node.entry.path
            node.order = order ?? next
            next += order == nil ? 1 : 0
            nodes[path] = node
            while true {
                let folder = EditPlan.folder(of: path)
                let isNew = contents[folder] == nil
                contents[folder, default: []].insert(path)
                guard isNew, !folder.isEmpty, nodes[folder] == nil else { return }
                nodes[folder] = Node(entry: ListedEntry(path: folder, isFolder: true, size: 0),
                                     original: isListed ? folder : nil, isImplied: true)
                path = folder
            }
        }

        /// The entry at `path` and everything in it.
        func all(at path: String) -> [Node] {
            guard let node = nodes[path] else { return [] }
            return [node] + (contents[path] ?? []).flatMap { all(at: $0) }
        }

        mutating func remove(_ path: String) {
            for node in all(at: path) {
                nodes[node.entry.path] = nil
                contents[node.entry.path] = nil
            }
            var path = path
            while true {
                let folder = EditPlan.folder(of: path)
                contents[folder]?.remove(path)
                guard contents[folder]?.isEmpty == true else { return }
                contents[folder] = nil
                guard nodes[folder]?.isImplied == true else { return }
                nodes[folder] = nil
                path = folder
            }
        }

        mutating func update(_ path: String, _ change: (inout Node) -> Void) {
            if nodes[path] != nil { change(&nodes[path]!) }
        }
    }

    private static func refuse(_ message: String) -> EngineError { EngineError(.failed, message) }
    private static func inside(_ path: String, _ root: String) -> Bool { PathParts.contains(path, in: root) }
    /// The folder `path` is in; empty at the top.
    private static func folder(of path: String) -> String { PathParts.folder(of: path) }
    /// The folders `path` is in, nearest first.
    private static func folders(of path: String) -> UnfoldFirstSequence<String> {
        sequence(first: folder(of: path)) { folder(of: $0) }
    }
    /// Where a ZIP from a Mac keeps an item's Finder details, and those of what's in it. They go
    /// wherever the item goes: left behind, its tags would be lost, and turn up again on the next item
    /// to get its old name. Always as many, in the same order.
    static func companions(of path: String) -> [String] {
        let root = MacMetadata.folderName
        guard !inside(path, root) else { return [] }
        let folder = folder(of: path)
        return [root + "/" + (folder.isEmpty ? "" : folder + "/") + "._" + PathParts.name(of: path), root + "/" + path]
    }
    private static func depth(_ path: String) -> Int { path.utf8.count { $0 == PathParts.slash } }

    private static func validate(_ path: String) throws(EngineError) {
        // Most are fine, and a listing has 100,000 of them.
        if PathContainment.isPlain(path), !path.utf8.contains(where: { $0 == 0 || $0 == UInt8(ascii: "\n") }) { return }
        // By byte: "\r\n" is one character. A "\r" alone is fine, a Mac's "Icon\r" has one; 7-Zip lists a
        // "\n" as "_", so a name with one couldn't be found again.
        guard !path.isEmpty, !path.utf8.contains(where: { $0 == 0 || $0 == UInt8(ascii: "\n") }),
              !PathContainment.escapes(path), PathContainment.containedPath(for: path) == path else {
            throw refuse(String(localized: "An edit path is outside the archive or is not a clean relative path."))
        }
    }

    /// A name an item gets here; those the archive has stay as they are.
    private static func validate(newName path: String) throws(EngineError) {
        try validate(path)
        guard PathParts.name(of: path).utf16.count <= PathParts.longestName else {
            throw refuse(String(localized: "That name is too long to unpack on a Mac. Choose a shorter one."))
        }
    }

    private static func tree(of listing: ArchiveListing) throws(EngineError) -> Tree {
        var tree = Tree(minimumCapacity: listing.entries.count)
        for entry in listing.entries {
            try validate(entry.path)
            guard tree.nodes[entry.path]?.isImplied != false else {
                throw refuse(String(localized: "The archive contains duplicate paths and cannot be edited safely."))
            }
            tree.insert(Node(entry: entry, original: entry.path), isListed: true)
        }
        return tree
    }

    private static func apply(_ ops: [EditOperation], to tree: inout Tree, sources: [ListedEntry]) throws(EngineError) {
        let staged = Dictionary(grouping: sources) { String(PathParts.first(of: $0.path) ?? "") }
        func parentIsSafe(_ path: String) -> Bool {
            !folders(of: path).lazy.prefix { !$0.isEmpty }.contains { folder in
                tree.nodes[folder].map { !$0.entry.isFolder || $0.entry.isSymlink } ?? false
            }
        }
        /// Those the archive has, and may rename or delete.
        func companions(of path: String) -> [String] {
            Self.companions(of: path).filter { path in
                tree.nodes[path] != nil && !tree.all(at: path).contains { $0.entry.rawPath != nil }
            }
        }
        func remove(_ paths: [String]) throws(EngineError) {
            guard Set(paths).count == paths.count else { throw refuse(String(localized: "An edit contains duplicate paths.")) }
            for path in paths {
                try validate(path)
                guard tree.nodes[path] != nil else { throw refuse(String(localized: "An edit refers to an entry that no longer exists.")) }
                guard !tree.all(at: path).contains(where: { $0.entry.rawPath != nil }) else {
                    throw refuse(String(localized: "This name uses an unknown text encoding, so Stow can’t rename or delete it safely."))
                }
                tree.remove(path)
            }
            for path in paths.flatMap(companions(of:)) { tree.remove(path) }
        }
        func append(_ item: EditOperation.ImportItem, to folder: String) throws(EngineError) {
            try validate(item.source)
            try validate(newName: item.name)
            guard !PathParts.hasSlash(item.source), !PathParts.hasSlash(item.name) else {
                throw refuse(String(localized: "Added items must have top-level staging names."))
            }
            let path = folder.isEmpty ? item.name : folder + "/" + item.name
            guard tree.nodes[path] == nil, parentIsSafe(path) else {
                throw refuse(String(localized: "An edit would overwrite an existing path or write inside a file."))
            }
            guard let sources = staged[item.source] else {
                tree.insert(Node(entry: ListedEntry(path: path, isFolder: false, size: 0), item: item.source))
                return
            }
            for source in sources {
                var entry = source
                entry.path = path + (PathParts.rest(of: source.path, after: item.source) ?? "")
                try validate(entry.path)
                tree.insert(Node(entry: entry, item: source.path))
            }
        }
        /// Takes an entry, and everything in it, to another path.
        func relocate(_ from: String, to: String) throws(EngineError) {
            try validate(from)
            try validate(newName: to)
            guard tree.nodes[from] != nil else { throw refuse(String(localized: "An edit refers to an entry that no longer exists.")) }
            guard !inside(to, from), tree.nodes[to] == nil, parentIsSafe(to) else {
                throw refuse(String(localized: "A rename target already exists or is inside its source."))
            }
            guard !tree.all(at: from).contains(where: { $0.entry.rawPath != nil }) else {
                throw refuse(String(localized: "This name uses an unknown text encoding, so Stow can’t rename or delete it safely."))
            }
            func move(_ from: String, to: String) {
                let moved = tree.all(at: from)
                tree.remove(from)
                for var node in moved {
                    node.entry.path = to + (PathParts.rest(of: node.entry.path, after: from) ?? "")
                    tree.insert(node, order: node.order)
                }
            }
            let details = companions(of: from)
            // Details nothing has any more, under the name this one gets.
            for path in companions(of: to) { tree.remove(path) }
            move(from, to: to)
            for (old, new) in zip(Self.companions(of: from), Self.companions(of: to)) where details.contains(old) {
                // The longest names leave no room for the "._" of the details.
                if PathParts.name(of: new).utf16.count > PathParts.longestName { tree.remove(old) } else { move(old, to: new) }
            }
        }
        /// An empty folder with an entry of its own, so that it's there with nothing in it.
        func make(_ folder: EditOperation.Arrangement.Folder) throws(EngineError) {
            try validate(newName: folder.path)
            try validate(folder.source)
            guard !PathParts.hasSlash(folder.source) else {
                throw refuse(String(localized: "Added items must have top-level staging names."))
            }
            var entry = staged[folder.source]?.first { $0.path == folder.source } ?? ListedEntry(path: "", isFolder: true, size: 0)
            guard tree.nodes[folder.path] == nil, parentIsSafe(folder.path), entry.isFolder, !entry.isSymlink else {
                throw refuse(String(localized: "An edit would overwrite an existing path or write inside a file."))
            }
            entry.path = folder.path
            tree.insert(Node(entry: entry, item: folder.source))
        }
        for op in ops {
            switch op {
            case let .add(folder, items):
                if !folder.isEmpty { try validate(folder) }
                for item in items { try append(.init(name: item, source: item), to: folder) }
            case let .importItems(folder, items, replacing):
                if !folder.isEmpty { try validate(folder) }
                try remove(replacing)
                for item in items { try append(item, to: folder) }
            case let .replace(path, item):
                try validate(path)
                try validate(item)
                guard let node = tree.nodes[path], !node.entry.isFolder, !node.entry.isSymlink else {
                    throw refuse(String(localized: "Only an existing regular file can be replaced."))
                }
                guard node.entry.rawPath == nil else {
                    throw refuse(String(localized: "This name uses an unknown text encoding, so Stow can’t rename or delete it safely."))
                }
                let source = staged[String(PathParts.first(of: item) ?? "")]?.first { $0.path == item }
                guard source?.isFolder != true, source?.isSymlink != true else {
                    throw refuse(String(localized: "Only an existing regular file can be replaced."))
                }
                tree.update(path) { node in
                    if var source {
                        source.path = path
                        node.entry = source
                    }
                    node.item = item
                    node.requiresRegularFile = true
                }
            case let .delete(paths):
                try remove(paths)
            case let .rename(from, to):
                try relocate(from, to: to)
            case let .arrange(arrangement):
                try remove(arrangement.replacing)
                if let folder = arrangement.folder { try make(folder) }
                for move in arrangement.moves { try relocate(move.from, to: move.to) }
            }
        }
    }

    static func steps(for operations: [EditOperation], listing: ArchiveListing,
                      format: EditableFormat, sources: [ListedEntry] = []) throws(EngineError) -> [Step] {
        let before = try tree(of: listing)
        var after = before
        try apply(operations, to: &after, sources: sources)
        let nodes = after.inOrder
        let archive = "../work." + format.fileExtension
        let common = ["-y"] + SevenZip.NameList.literally + ["-bso0", "-bsp1", "-sccUTF-8"]

        /// Where each entry that stays is now, and where it goes.
        var targets = nodes.compactMap { node in node.item == nil ? node.original.map { (from: $0, to: node.entry.path) } : nil }
        let staying = Set(targets.map(\.from))
        let sheltering = Set(staying.flatMap { folders(of: $0).prefix { !$0.isEmpty } })
        // Deleting a folder deletes what's in it. One that something is moved out of is renamed along
        // with it instead, and deleted from where it went.
        let trash = (1...).lazy.map { ".stow-edit-\($0)" }.first { before.nodes[$0] == nil && after.nodes[$0] == nil }!
        var deleted = Set<String>(), trashed = 0
        /// The nearest folder that stays or goes takes `path` along.
        func goesWithItsFolder(_ path: String) -> Bool {
            folders(of: path).lazy.prefix { !$0.isEmpty }.first { deleted.contains($0) || staying.contains($0) }.map(deleted.contains) ?? false
        }
        for path in before.nodes.keys.filter({ !staying.contains($0) }).sorted(by: { (depth($0), $0) < (depth($1), $1) })
        where !goesWithItsFolder(path) {
            if sheltering.contains(path) {
                if before.nodes[path]?.isImplied == true { continue }
                trashed += 1
                targets.append((from: path, to: "\(trash)/\(trashed)"))
            }
            deleted.insert(path)
        }

        // 7-Zip gives every entry its new name in one pass, from the first pair that covers it. So the
        // deepest come first, and names can be swapped. A folder's pair covers what's in it.
        var renamed: [String: String] = [:]
        for (from, to) in targets.sorted(by: { depth($0.from) < depth($1.from) }) {
            let folder = folders(of: from).lazy.prefix { !$0.isEmpty }.first { renamed[$0] != nil }
            let moved = folder.map { renamed[$0]! + (PathParts.rest(of: from, after: $0) ?? "") } ?? from
            if moved != to { renamed[from] = to }
        }

        var result: [Step] = []
        let plainlyDeleted = deleted.subtracting(sheltering).sorted()
        if !plainlyDeleted.isEmpty { result.append(Step(arguments: ["d"] + common + [archive], names: plainlyDeleted)) }
        if !renamed.isEmpty {
            let pairs = renamed.sorted { (depth($1.key), $0.key) < (depth($0.key), $1.key) }
            result.append(Step(arguments: ["rn"] + common + [archive], names: pairs.flatMap { [$0.key, $0.value] }))
        }
        if trashed > 0 { result.append(Step(arguments: ["d"] + common + [archive], names: [trash])) }

        let plannedSources = nodes.compactMap { node in node.item.map { Source(item: $0, path: node.entry.path, requiresRegularFile: node.requiresRegularFile) } }
        if !plannedSources.isEmpty {
            // What's in an added folder comes with it.
            let added = Set(plannedSources.map(\.path))
            result.append(Step(arguments: ["a", "-t" + format.fileExtension, "-snl", "-spf2"]
                               + (format == .tar ? [] : ["-mx5"])
                               + (format == .zip ? ["-mcu=on"] : []) + common + [archive],
                               names: added.filter { !PathParts.isInside($0, anyOf: added) }.sorted(), sources: plannedSources))
        }
        // Deleting and adding sort a ZIP by name again, renaming doesn't.
        let details = MacMetadata.folderName, last = MacMetadata.lastFolderName
        if format == .zip, result.contains(where: { $0.arguments.first != "rn" }),
           before.nodes[details] != nil, after.nodes[details] != nil, before.nodes[last] == nil, after.nodes[last] == nil,
           MacMetadata.mustSortLast(among: after.nodes.keys.lazy.filter { !PathParts.hasSlash($0) }) {
            func sorted(_ path: String) -> String { PathParts.rest(of: path, after: details).map { last + $0 } ?? path }
            for index in result.indices {
                result[index].names = result[index].names.map(sorted)
                for source in result[index].sources.indices {
                    result[index].sources[source].path = sorted(result[index].sources[source].path)
                }
            }
            result.insert(Step(arguments: ["rn"] + common + [archive], names: [details, last]), at: 0)
            result.append(Step(arguments: ["rn"] + common + [archive], names: [last, details]))
        }
        result.append(Step(arguments: ["t"] + common + ["--", archive]))
        return result
    }

    /// An item the operations were to change and `result`, the archive afterwards, shows unchanged. 7-Zip
    /// doesn't find an item it lists under another name than the archive stores, such as one with a line
    /// feed, and calls that a success.
    static func unchangedItem(after operations: [EditOperation], of listing: ArchiveListing, sources: [ListedEntry],
                              in result: ArchiveListing) throws(EngineError) -> String? {
        let before = try tree(of: listing)
        var after = before
        try apply(operations, to: &after, sources: sources)
        let counts = Dictionary(result.entries.map { ($0.path, 1) }, uniquingKeysWith: +)
        let left = before.nodes.values.lazy.filter { !$0.isImplied && after.nodes[$0.entry.path] == nil && counts[$0.entry.path] != nil }
        if let path = left.map(\.entry.path).min() { return path }
        for node in after.inOrder where !node.isImplied && !node.entry.isFolder {
            let path = node.entry.path
            if node.item != nil {
                if before.nodes[path] != nil, counts[path] != 1 { return path }
            } else if let original = node.original, original != path, counts[path] == nil {
                return original
            }
        }
        return nil
    }

    static func apply(_ ops: [EditOperation], to listing: ArchiveListing, sources: [ListedEntry] = []) -> ArchiveListing {
        (try? self.listing(after: ops, of: listing, sources: sources)) ?? listing
    }

    /// The archive as the edits leave it; throws what `steps` would. Checking an edit takes no more than this.
    static func listing(after ops: [EditOperation], of listing: ArchiveListing, sources: [ListedEntry] = []) throws(EngineError) -> ArchiveListing {
        var tree = try tree(of: listing)
        try apply(ops, to: &tree, sources: sources)
        var result = listing
        result.entries = tree.inOrder.filter { !$0.isImplied }.map(\.entry)
        result.physicalSize = nil
        return result
    }
}
