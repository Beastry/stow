import Foundation

/// Which files are parts of one split archive, by name alone: nothing here looks at the disk. Apart
/// from the rest of `SplitArchive` because the Finder extension needs it and never opens a file.
nonisolated enum SplitArchive {
    static func baseName(_ name: String) -> String? {
        let suffix = (name as NSString).pathExtension
        guard suffix.count >= 3, suffix.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              Int(suffix) != nil else { return nil }
        let base = (name as NSString).deletingPathExtension
        guard ["zip", "7z"].contains((base as NSString).pathExtension.lowercased()) else { return nil }
        return base
    }

    /// `name.zip.001` or `name.7z.001`: the part a split archive opens through.
    static func isFirstPart(_ url: URL) -> Bool {
        baseName(url.lastPathComponent) != nil && Int(url.pathExtension) == 1
    }

    /// Files chosen together, with the parts of one split archive as one: its lowest part among
    /// them, which stands where the first of them stood. Reading that part finds the others beside
    /// it; on their own they can't be read, and would be reported as missing parts (#465).
    static func onePerArchive(_ urls: [URL]) -> [URL] {
        func archive(_ url: URL) -> String? {
            baseName(url.lastPathComponent).map { url.deletingLastPathComponent().standardizedFileURL.path + "/" + $0 }
        }
        var lowest: [String: URL] = [:]
        for url in urls {
            guard let key = archive(url), let part = Int(url.pathExtension) else { continue }
            if let other = lowest[key].flatMap({ Int($0.pathExtension) }), other <= part { continue }
            lowest[key] = url
        }
        return urls.compactMap { url in
            guard let key = archive(url) else { return url }
            return lowest.removeValue(forKey: key)
        }
    }
}
