import Foundation

/// System metadata that means nothing once extracted: Finder's `.DS_Store` and AppleDouble `._`
/// files, `__MACOSX`, volume bookkeeping, and Windows' `Thumbs.db` / `desktop.ini`. Ordinary
/// dotfiles (`.gitignore`, `.env`, `.editorconfig`) are content and always kept. So is an item that
/// is only named like an AppleDouble file, which a name can't tell (`AppleDouble.isLookalike`).
nonisolated enum MacHelperFiles {
    private static let names: Set<String> = [
        ".DS_Store", ".localized", "Icon\r", ".Spotlight-V100", ".fseventsd", ".Trashes",
        ".TemporaryItems", ".DocumentRevisions-V100", ".apdisk",
    ]
    /// Windows writes these with any capitalisation.
    private static let windowsNames: Set<String> = ["thumbs.db", "ehthumbs.db", "desktop.ini"]

    static func matches(_ path: String) -> Bool {
        guard mayMatch(path) else { return false }
        let components = PathParts.names(in: path)
        guard let name = components.last else { return false }
        if components.contains("__MACOSX") { return true }
        if names.contains(String(name)) || windowsNames.contains(name.lowercased()) { return true }
        return name.utf8.starts(with: "._".utf8)
    }

    /// Whether what's in the item decides: its name starts with "._", and it isn't in a `__MACOSX` folder,
    /// which goes with everything in it.
    static func dependsOnContents(_ path: String) -> Bool {
        let components = PathParts.names(in: path)
        return components.last?.utf8.starts(with: "._".utf8) == true && !components.contains("__MACOSX")
    }

    /// False for most paths, from a look at their bytes: a listing asks about each of its files, and
    /// taking them all apart took longer than anything else about them. Goes by how the names above
    /// begin, and by any part that begins with "__".
    private static func mayMatch(_ path: String) -> Bool {
        var place = 0, first: UInt8 = 0
        for byte in path.utf8 {
            if byte == PathParts.slash {
                place = 0
                continue
            }
            if place == 0 { first = byte } else if place == 1, byte == UInt8(ascii: "_"), first == byte { return true }
            place += 1
        }
        switch Unicode.Scalar(first) {
        case ".", "I", "T", "t", "E", "e", "D", "d": return true
        default: return false
        }
    }

    /// Folders the system keeps on a disk for itself.
    static func isVolumeBookkeeping(_ name: String) -> Bool {
        [".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100"].contains(name)
    }

    /// Whether the path itself or a containing folder is a helper.
    static func isInsideHelper(_ path: String) -> Bool {
        PathParts.names(in: path).contains { matches(String($0)) }
    }

    /// Deletes helper files except explicit helper selections and their required ancestors, and items
    /// that are only named like one.
    /// `hasAppleDoubles`: the archive has `._` files. `AppleDouble.collect` finds those that belong to a file by
    /// its name. The others have to be asked for, since `FileManager` doesn't list them.
    static func remove(in root: URL, preserving paths: [String] = [], hasAppleDoubles: Bool = false) {
        let preserved = paths.map { PathContainment.containedPath(for: $0) }
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        func isPreserved(_ relative: String) -> Bool {
            preserved.contains { PathParts.contains(relative, in: $0) || PathParts.contains($0, in: relative) }
        }
        func appleDoubles(in folder: URL, at relative: String) -> [URL] {
            guard hasAppleDoubles else { return [] }
            return AppleDouble.files(in: folder).filter {
                !AppleDouble.isExtractedLookalike($0) && !isPreserved((relative.isEmpty ? "" : relative + "/") + $0.lastPathComponent)
            }
        }
        var matches = appleDoubles(in: root, at: "")
        for case let url as URL in walker {
            let relative = url.pathComponents.suffix(walker.level).joined(separator: "/")
            if Self.matches(relative), !isPreserved(relative), !(dependsOnContents(relative) && AppleDouble.isLookalike(url)) {
                matches.append(url)
            } else if url.hasDirectoryPath {
                matches += appleDoubles(in: url, at: relative)
            }
        }
        // Parents first is fine: removing a folder first makes its children's removal a harmless no-op.
        for url in matches { try? FileManager.default.removeItem(at: url) }
    }
}
