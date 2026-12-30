import Foundation

/// Files whose names a Mac's disk takes for one, on their way through such a disk. Linux tells
/// "xt_MARK.h" from "xt_mark.h", but the engine packs from a folder that can't hold both, so one of them
/// goes by another name until 7-Zip has written the archive (`CreateRequest.renames`).
nonisolated enum StagedNames {
    @concurrent static func apart(_ items: [TreeStream.Item]) async -> (items: [TreeStream.Item], renames: [String]) {
        var staged: [String: String] = [:], owners: [String: String] = [:]
        var renamed: [(from: String, to: String, depth: Int)] = []
        func place(_ path: String) -> String {
            if let known = staged[path] { return known }
            let folder = PathParts.folder(of: path), name = PathParts.name(of: path)
            let prefix = folder.isEmpty ? "" : place(folder) + "/"
            var candidate = prefix + name, key = PathParts.diskKey(candidate), attempt = 0
            while let owner = owners[key], owner != path {
                attempt += 1
                // 7-Zip sorts and compresses by the extension.
                let ending = (name as NSString).pathExtension
                candidate = prefix + ".stow-\(attempt)" + (ending.isEmpty || ending.utf16.count > 20 ? "" : "." + ending)
                key = PathParts.diskKey(candidate)
            }
            owners[key] = path
            staged[path] = candidate
            if attempt > 0 { renamed.append((candidate, path, PathParts.names(in: path).count)) }
            return candidate
        }
        let placed = items.map { TreeStream.Item(source: $0.source, path: place($0.path), expected: $0.expected) }
        guard !renamed.isEmpty else { return (items, []) }
        // A folder's pair covers what's in it, and the first that covers an item counts.
        return (placed, renamed.sorted { $0.depth > $1.depth }.flatMap { [$0.from, $0.to] })
    }
}
