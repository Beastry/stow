import Foundation

/// The names an archive stores, by the path Stow shows them at. Several hostile names can land on one
/// path (`../a.txt` and `a.txt`), but nearly every path has one name, so only the others get a list:
/// an array for each of 500,000 files takes 40 MB.
nonisolated struct StoredNames: Equatable, Sendable, ExpressibleByDictionaryLiteral {
    private var first: [String: String] = [:]
    private var others: [String: [String]] = [:]
    /// Stored name → shown path, for names that aren't shown as they're stored.
    private(set) var shown: [String: String] = [:]

    init(minimumCapacity: Int = 0) { first.reserveCapacity(minimumCapacity) }

    init(dictionaryLiteral elements: (String, [String])...) {
        for (path, names) in elements { for name in names { add(name, at: path) } }
    }

    mutating func add(_ name: String, at path: String) {
        if first[path] == nil { first[path] = name } else { others[path, default: []].append(name) }
        if name != path { shown[name] = path }
    }

    /// The names stored for exactly this path, in the archive's order; nil for a path it doesn't store,
    /// as most folders in a ZIP aren't.
    subscript(path: String) -> [String]? {
        first[path].map { [$0] + (others[path] ?? []) }
    }

    /// The names of these entries, sorted; a folder stands for everything under it. Helper files under
    /// one only count when the folder is a helper itself, or when they may only be named like one: the
    /// engine looks into those. Looks at every path once, however many folders there are.
    func names(for selection: [ArchiveEntry]) -> [String] {
        var names = Set<String>(), folders = Set<String>(), helperFolders = Set<String>()
        for entry in selection {
            names.formUnion(self[entry.path] ?? [])
            guard entry.isFolder else { continue }
            if MacHelperFiles.isInsideHelper(entry.path) { helperFolders.insert(entry.path) } else { folders.insert(entry.path) }
        }
        if !folders.isEmpty || !helperFolders.isEmpty {
            for (path, name) in first {
                guard PathParts.isInside(path, anyOf: helperFolders)
                        || (PathParts.isInside(path, anyOf: folders) && (!MacHelperFiles.matches(path) || MacHelperFiles.dependsOnContents(path)))
                else { continue }
                names.insert(name)
                if let more = others[path] { names.formUnion(more) }
            }
        }
        return names.sorted()
    }
}
