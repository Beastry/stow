import Foundation

/// System metadata that means nothing once extracted: Finder's `.DS_Store` and AppleDouble `._`
/// files, `__MACOSX`, volume bookkeeping, and Windows' `Thumbs.db` / `desktop.ini`. Ordinary
/// dotfiles (`.gitignore`, `.env`, `.editorconfig`) are content and always kept.
nonisolated enum MacHelperFiles {
    private static let names: Set<String> = [
        ".DS_Store", ".localized", "Icon\r", ".Spotlight-V100", ".fseventsd", ".Trashes",
        ".TemporaryItems", ".DocumentRevisions-V100", ".apdisk",
    ]
    /// Windows writes these with any capitalisation.
    private static let windowsNames: Set<String> = ["thumbs.db", "ehthumbs.db", "desktop.ini"]

    static func matches(_ path: String) -> Bool {
        let components = PathParts.names(in: path)
        guard let name = components.last else { return false }
        if components.contains("__MACOSX") { return true }
        if names.contains(String(name)) || windowsNames.contains(name.lowercased()) { return true }
        return name.utf8.starts(with: "._".utf8)
    }

    /// Folders the system keeps on a disk for itself.
    static func isVolumeBookkeeping(_ name: String) -> Bool {
        [".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100"].contains(name)
    }

    /// Whether the path itself or a containing folder is a helper.
    static func isInsideHelper(_ path: String) -> Bool {
        var prefix = ""
        return PathParts.names(in: path).contains { component in
            prefix += (prefix.isEmpty ? "" : "/") + component
            return matches(prefix)
        }
    }

    /// Deletes helper files except explicit helper selections and their required ancestors.
    static func remove(in root: URL, preserving paths: [String] = []) {
        let preserved = paths.map { PathContainment.containedPath(for: $0) }
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        let matches = walker.compactMap { item -> URL? in
            guard let url = item as? URL else { return nil }
            let relative = url.pathComponents.suffix(walker.level).joined(separator: "/")
            let isPreserved = preserved.contains { selected in
                PathParts.contains(relative, in: selected) || PathParts.contains(selected, in: relative)
            }
            return Self.matches(relative) && !isPreserved ? url : nil
        }
        // Parents first is fine: removing a folder first makes its children's removal a harmless no-op.
        for url in matches { try? FileManager.default.removeItem(at: url) }
    }
}
