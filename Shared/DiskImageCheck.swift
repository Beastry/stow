import Foundation

/// Disk images 7-Zip can't read get a plain explanation and a way out through Finder.
nonisolated enum DiskImageCheck {
    static func isDiskImage(_ url: URL) -> Bool {
        ["dmg", "iso", "sparseimage", "sparsebundle", "cdr"].contains(url.pathExtension.lowercased())
    }

    /// Encrypted UDIF images start with "encrcdsa" (v2) or end with "cdsaencr" (v1).
    static func isEncrypted(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        if (try? handle.read(upToCount: 8)) == Data("encrcdsa".utf8) { return true }
        guard let end = try? handle.seekToEnd(), end >= 8 else { return false }
        try? handle.seek(toOffset: end - 8)
        return (try? handle.read(upToCount: 8)) == Data("cdsaencr".utf8)
    }

    static func explain(_ error: EngineError, for url: URL) -> EngineError {
        guard isDiskImage(url), error.failure == .notAnArchive || error.failure == .failed else { return error }
        if isEncrypted(url) {
            return EngineError(.failed, String(localized: "This disk image is encrypted. Stow can’t look inside encrypted images yet — open it in Finder to enter its password."))
        }
        return EngineError(error.failure, String(localized: "Stow can’t read this disk image’s format. Finder may still be able to open it."))
    }
}
