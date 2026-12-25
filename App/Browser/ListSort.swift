import Foundation

/// The list's order: by one column, either way round. Folders come first whichever it is, and items
/// that tie are in Finder's name order. Icons and columns are always in name order.
nonisolated struct ListSort: SortComparator, Sendable {
    enum Column: String, CaseIterable, Identifiable, Sendable {
        case name, size, kind, modified
        var id: Self { self }

        var title: String {
            switch self {
            case .name: String(localized: "Name")
            case .size: String(localized: "Size")
            case .kind: String(localized: "Kind")
            case .modified: String(localized: "Modified")
            }
        }
    }

    let column: Column
    var order: SortOrder

    /// As a first click on the column does it: the biggest and the newest come first, as in Finder.
    init(_ column: Column, _ order: SortOrder? = nil) {
        self.column = column
        self.order = order ?? (column == .size || column == .modified ? .reverse : .forward)
    }

    /// How it's kept in the settings: "size", or "size.reverse".
    init?(stored: String) {
        let parts = stored.split(separator: ".")
        guard let column = parts.first.flatMap({ Column(rawValue: String($0)) }) else { return nil }
        self.init(column, parts.dropFirst().first == "reverse" ? .reverse : .forward)
    }

    var stored: String { order == .reverse ? column.rawValue + ".reverse" : column.rawValue }

    /// Name order is how a folder's items come, and a search's own order, best matches first, stays.
    static let standard = ListSort(.name)

    /// The table asks for a comparator to know its columns by; `sorted` does the work, since a list
    /// this long can't afford to ask for a kind or compare names at every step.
    func compare(_ lhs: ArchiveEntry, _ rhs: ArchiveEntry) -> ComparisonResult {
        let result: ComparisonResult = switch column {
        case .name: lhs.name.localizedStandardCompare(rhs.name)
        case .size: lhs.size == rhs.size ? .orderedSame : lhs.size < rhs.size ? .orderedAscending : .orderedDescending
        case .kind: lhs.kindDescription.localizedStandardCompare(rhs.kindDescription)
        case .modified: lhs.modified.compare(rhs.modified)
        }
        guard order == .reverse else { return result }
        return result == .orderedSame ? result : result == .orderedAscending ? .orderedDescending : .orderedAscending
    }

    /// `entries` come in Finder's name order. `kind` is what the list says an item is.
    func sorted(_ entries: [ArchiveEntry], kind: (ArchiveEntry) -> String) -> [ArchiveEntry] {
        let folders = entries.filter(\.isNavigable), files = entries.filter { !$0.isNavigable }
        return arranged(folders, kind: kind) + arranged(files, kind: kind)
    }

    private func arranged(_ entries: [ArchiveEntry], kind: (ArchiveEntry) -> String) -> [ArchiveEntry] {
        switch column {
        case .name:
            return order == .reverse ? entries.reversed() : entries
        case .size:
            return arranged(entries, by: entries.map(\.size))
        case .modified:
            return arranged(entries, by: entries.map(\.modified))
        case .kind:
            // A folder of 20,000 files has a handful of kinds.
            let kinds = entries.map(kind)
            let ranks = Dictionary(uniqueKeysWithValues: Set(kinds)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }.enumerated().map { ($1, $0) })
            return arranged(entries, by: kinds.map { ranks[$0] ?? 0 })
        }
    }

    /// Items with the same value stay in the order they came in, both ways round.
    private func arranged<Value: Comparable>(_ entries: [ArchiveEntry], by values: [Value]) -> [ArchiveEntry] {
        entries.indices.sorted { lhs, rhs in
            guard values[lhs] != values[rhs] else { return lhs < rhs }
            return order == .reverse ? values[lhs] > values[rhs] : values[lhs] < values[rhs]
        }.map { entries[$0] }
    }
}
