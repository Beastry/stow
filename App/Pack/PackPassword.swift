import Foundation

/// The password a new archive gets, and how it came to be: typed twice, seen once, suggested, or
/// picked from the saved ones. A picked password stays tied to its saved entry (#324) until someone
/// types over it, so a password that has since been removed is never used without a word.
struct PackPassword: Equatable {
    /// What to say under the field about the saved password that was picked.
    enum Note: Equatable {
        case unreadable
        /// People turned down macOS's question about the Keychain.
        case declined
        case removed(archive: String)
        /// The one a preset uses is gone. The preset doesn't know its name.
        case removedFromPreset
    }

    private(set) var value = ""
    var confirmation = ""
    private(set) var isRevealed = false
    /// A password reviewed on screen or explicitly chosen from Keychain.
    private var seen: String?
    private(set) var picked: ArchivePasswordEntry?
    private(set) var note: Note?

    /// The field. Typing makes the password the person's own, whatever it was before.
    var text: String {
        get { value }
        set {
            // Text fields also write back what they already hold.
            guard newValue != value else { return }
            value = newValue
            if isRevealed { seen = newValue }
            picked = nil
            note = nil
        }
    }

    /// Typed twice or seen once: either way the person knows what they'll have to type to open it.
    var isChecked: Bool { isRevealed || seen == value || confirmation == value }

    /// Whether an archive made with these options can be locked with it.
    func isUsable(for options: PackOptions) -> Bool { !value.isEmpty && isChecked && options.canUse(value) }

    var needsConfirmation: Bool { !isRevealed && seen != value }

    mutating func reveal(_ reveals: Bool) {
        isRevealed = reveals
        if reveals { seen = value.isEmpty ? nil : value }
    }

    /// A password nobody has seen is one nobody can type; show what was made.
    mutating func suggest(_ suggestion: String) {
        text = suggestion
        confirmation = ""
        reveal(true)
    }

    /// Reads the entry's password from the Keychain: only for the one someone chose.
    mutating func pick(_ entry: ArchivePasswordEntry, from saved: SavedPasswords) {
        let answer = ArchivePasswordVault.answerForPacking(from: entry)
        guard case .password(let password) = answer else {
            saved.load()
            if saved.hasLost(entry) { drop(entry) } else { note = answer == .declined ? .declined : .unreadable }
            return
        }
        isRevealed = false
        use(password, of: entry)
    }

    /// A preset was picked, or put away (#324): the saved password it uses is picked with it, and the
    /// last preset's goes with that one. What somebody typed or picked stays when the new one has none.
    mutating func follow(preset reference: String?, after previous: String?, from saved: SavedPasswords) {
        guard let reference else {
            if note == .removedFromPreset || (previous != nil && picked?.id == previous) { clear() }
            return
        }
        clear()
        saved.load()
        if let entry = saved[reference] {
            pick(entry, from: saved)
        } else {
            note = saved.isReadable ? .removedFromPreset : .unreadable
        }
    }

    /// Catches up with the saved passwords: a picked one that was replaced or renamed is used as it's
    /// saved now, and one that was removed is cleared, with a note that says so. False if it was removed.
    mutating func follow(_ saved: SavedPasswords) -> Bool {
        guard var picked else { return true }
        if saved.hasLost(picked) {
            drop(picked)
            return false
        }
        if let current = saved[picked.id], current != picked {
            picked = current
            self.picked = current
        }
        if let current = ArchivePasswordVault.passwordForPacking(from: picked), current != value { use(current, of: picked) }
        return true
    }

    /// Design review: the note, without a saved password to remove.
    mutating func showRemovedForDemo(_ archive: String) { note = .removed(archive: archive) }

    /// The last look before packing, which also notices a password removed outside Stow. Never true for
    /// an empty field: the pick may have been cleared while a folder was being chosen, and packing
    /// then would leave the archive open to anyone. It may also have been replaced by a password a ZIP
    /// can't take.
    mutating func isReady(for options: PackOptions, checking saved: SavedPasswords) -> Bool {
        if picked != nil {
            saved.load()
            _ = follow(saved)
        }
        return isUsable(for: options)
    }

    private mutating func use(_ password: String, of entry: ArchivePasswordEntry) {
        value = password
        seen = password
        confirmation = ""
        picked = entry
        note = nil
    }

    private mutating func drop(_ entry: ArchivePasswordEntry) {
        clear()
        note = .removed(archive: entry.displayName)
    }

    private mutating func clear() {
        value = ""
        seen = nil
        confirmation = ""
        picked = nil
        note = nil
    }
}
