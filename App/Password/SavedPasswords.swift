import Foundation

/// The saved archive passwords as every open window shows them (#324): the list in Settings, the Pack
/// window's menu and a password question all read this one, so a password saved, replaced or removed
/// in one of them is right in the others at once. It holds names and places, never a password.
@Observable
final class SavedPasswords {
    static let shared = SavedPasswords()

    private(set) var entries: [ArchivePasswordEntry] = []
    /// False while the Keychain can't be read. The list then stays as it last was.
    private(set) var isReadable = true
    /// Goes up with every change, also one the list doesn't show: a new password for the same archive.
    private(set) var revision = 0
    /// Nothing reads the Keychain's list before a window has shown it.
    @ObservationIgnored private var isLoaded = false

    /// Reads the list for a window that shows it, or acts on it. This is also when a password removed
    /// in Keychain Access is noticed.
    func load() {
        isLoaded = true
        do {
            let current = try ArchivePasswordVault.entries()
            if current != entries { entries = current }
            if !isReadable { isReadable = true }
        } catch {
            if isReadable { isReadable = false }
        }
    }

    /// `ArchivePasswordVault` saved or removed something.
    func changed() {
        if isLoaded { load() }
        revision += 1
    }

    /// Whether `entry` was removed. Not being able to look isn't proof that it was.
    func hasLost(_ entry: ArchivePasswordEntry) -> Bool {
        isLoaded && isReadable && !entries.contains { $0.id == entry.id }
    }
}
