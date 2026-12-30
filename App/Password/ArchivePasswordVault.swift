import CryptoKit
import Foundation
import Security

/// Where an archive password is keyed in the vault: path + size + modification date (#76).
///
/// Same shape as the preview cache's archive identity — enough to tell “this file” from a
/// replaced one without reading the whole archive. Ephemeral paths (preview cache, received-file
/// drops) are not vaultable; those passwords stay session-only.
nonisolated struct ArchivePasswordIdentity: Hashable, Sendable {
    /// Keychain account / store key — hex SHA-256 of the identity string, never the password.
    let account: String
    /// Absolute path used for display and for rebuilding the identity later.
    let path: String
    let size: Int64
    let modified: TimeInterval

    /// `nil` when the URL isn't a stable file people would reopen (missing, or under Stow's
    /// temporary preview / received-file folders).
    static func make(url: URL) -> ArchivePasswordIdentity? {
        guard isVaultable(url) else { return nil }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        // Prefer FileManager attributes over URL resourceValues: the latter can return a
        // cached size/mtime after an in-place rewrite, so a replaced archive would keep
        // the old Keychain entry.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        if let type = attrs[.type] as? FileAttributeType, type != .typeRegular { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return of(path: path, size: size, modified: modified)
    }

    private static func of(path: String, size: Int64, modified: TimeInterval) -> ArchivePasswordIdentity {
        let digest = SHA256.hash(data: Data("\(path)|\(size)|\(modified)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return ArchivePasswordIdentity(account: digest, path: path, size: size, modified: modified)
    }

    /// This file after somebody moved or renamed it, which changes neither its size nor its date. Nil
    /// where nobody reopens it: in the Trash, or a temporary folder that another app saves through.
    func moved(to url: URL) -> ArchivePasswordIdentity? {
        guard Self.isVaultable(url), !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) else { return nil }
        return Self.of(path: url.standardizedFileURL.resolvingSymlinksInPath().path, size: size, modified: modified)
    }

    /// Preview-cache extracts and Mail/chat received drops live under `temporaryDirectory`;
    /// those paths vanish, so they stay session-only.
    static func isVaultable(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        return PathParts.path(of: path, inside: temporary) == nil
    }
}

/// One saved entry as Settings lists it — never includes the password itself.
nonisolated struct ArchivePasswordEntry: Identifiable, Hashable, Sendable {
    /// What windows and packing presets hold on to. The identity is the archive's file as it was, so
    /// it changes when the archive does; this doesn't (#324).
    var id: String { reference ?? identity.account }
    let identity: ArchivePasswordIdentity
    /// The name somebody gave it, or else the archive's. In the Keychain it's the item's own name, so
    /// Keychain Access lists it the same way, and an entry without one needed no migration.
    let displayName: String
    /// Only set once the account it was saved under can't tell it apart any more.
    var reference: String?

    var archiveName: String { identity.path.isEmpty ? displayName : (identity.path as NSString).lastPathComponent }
    /// Nil while it goes by the archive's.
    var name: String? { displayName == archiveName ? nil : displayName }

    /// Somebody named it or typed its password in Settings, or it has followed its archive through a
    /// change. Opening an archive never drops one of these, nor types over it.
    var isKept: Bool { reference != nil || name != nil }

    /// Whether `text` is an `id` and nothing else, for the one place outside the Keychain that keeps it.
    static func isReference(_ text: String) -> Bool {
        UUID(uuidString: text) != nil || (text.count == 64 && text.allSatisfy { "0123456789abcdef".contains($0) })
    }
}

/// What to change about a saved entry, in one step: all of it or, if that fails, nothing.
nonisolated struct ArchivePasswordChange: Sendable {
    var password: String?
    var displayName: String?
    var reference: String?
    var identity: ArchivePasswordIdentity?
}

/// Backing store for the vault. The Keychain implementation is the product default; tests inject
/// an in-memory store so CI never needs real Keychain secrets.
nonisolated protocol ArchivePasswordStoring: Sendable {
    func password(for identity: ArchivePasswordIdentity) -> String?
    /// The same, for someone who chose this very password: a "no" to macOS's question isn't a failure to read it.
    func answer(for identity: ArchivePasswordIdentity) -> ArchivePasswordAnswer
    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String, reference: String?) throws
    /// Throws `ArchivePasswordMissing` if there's no such entry.
    func change(_ identity: ArchivePasswordIdentity, _ change: ArchivePasswordChange) throws
    func forget(_ identity: ArchivePasswordIdentity) throws
    func wipe() throws
    /// Throws when the list can't be read, which isn't the same as nothing being saved.
    func entries() throws -> [ArchivePasswordEntry]
}

nonisolated enum ArchivePasswordAnswer: Equatable, Sendable {
    case password(String)
    /// People turned down macOS's question about the Keychain (#567).
    case declined
    case unavailable
}

nonisolated extension ArchivePasswordStoring {
    func answer(for identity: ArchivePasswordIdentity) -> ArchivePasswordAnswer {
        password(for: identity).map { .password($0) } ?? .unavailable
    }

    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String) throws {
        try save(password, for: identity, displayName: displayName, reference: nil)
    }
}

nonisolated struct ArchivePasswordMissing: Error {}

/// Opt-in Keychain-backed archive passwords (#76). Off by default — when off, behaviour matches
/// session-only memory on `ArchiveSource`. Passwords leave the process only into the user's
/// Keychain under this app's default access (main app only; not the XPC or Finder extension).
///
/// Everything that saves or removes a password goes through here, so `SavedPasswords`, and with it
/// every open window, hears of it.
nonisolated enum ArchivePasswordVault {
    /// The Keychain, except in unit tests and design scenes: those never see anyone's passwords.
    nonisolated(unsafe) static var store: any ArchivePasswordStoring = usesStandIn ? MemoryArchivePasswordStore() : KeychainArchivePasswordStore()

    private static var usesStandIn: Bool {
        NSClassFromString("XCTestCase") != nil || UserDefaults.standard.string(forKey: "StowScene") != nil
    }

    /// Automatic lookup respects its own setting and still applies archive identity checks.
    static func recalled(for url: URL, in settings: UserDefaults = .standard) -> String? {
        guard SettingsKeys.automaticallyUnlocks(in: settings), let identity = ArchivePasswordIdentity.make(url: url) else { return nil }
        return store.password(for: identity)
    }

    /// Only a deliberate Pack action reads the selected entry's secret from Keychain.
    static func passwordForPacking(from entry: ArchivePasswordEntry) -> String? {
        guard case .password(let password) = answerForPacking(from: entry) else { return nil }
        return password
    }

    static func answerForPacking(from entry: ArchivePasswordEntry) -> ArchivePasswordAnswer {
        let answer = store.answer(for: entry.identity)
        return answer == .password("") ? .unavailable : answer
    }

    /// Archives whose saved password somebody removed since Stow started, by path, as saving edits
    /// changes the rest of an identity.
    @MainActor private static var removed: Set<String> = []

    /// Saves after a password unlocked the archive, when the vault is on. No-op when off or when
    /// `url` isn't vaultable. Never logs the password. `isTyped` false is a password Stow still knew:
    /// a window that has the archive open keeps using a removed one, but only typing it saves it again,
    /// and it never replaces one saved since.
    @MainActor static func remember(_ password: String, for url: URL, isTyped: Bool = true, in settings: UserDefaults = .standard) {
        guard SettingsKeys.flag(SettingsKeys.rememberPasswords, in: settings), !password.isEmpty, let identity = ArchivePasswordIdentity.make(url: url) else { return }
        if isTyped { removed.remove(identity.path) } else if removed.contains(identity.path) { return }
        let saved = store.password(for: identity)
        if saved == password || (saved != nil && !isTyped) { return }
        // Told even if it failed: saving can start by removing an old one.
        defer { SavedPasswords.shared.changed() }
        let entries = (try? store.entries()) ?? []
        if saved != nil {
            guard let current = entries.first(where: { $0.identity.account == identity.account }), current.isKept else {
                try? store.change(identity, .init(password: password))
                return
            }
            guard (try? setAside(current)) != nil else { return }
        }
        // The archive has changed, by saving edits for one, and still has the password: its entry goes
        // along, with its name and the presets that use it. Without this, every change could leave another.
        let earlier = entries.filter {
            $0.identity.path == identity.path && $0.identity.account != identity.account && store.password(for: $0.identity) == password
        }
        if let followed = earlier.first(where: \.isKept) ?? earlier.first,
           (try? store.change(followed.identity, .init(reference: followed.id, identity: identity))) != nil {
            for other in earlier where other.id != followed.id && !other.isKept { try? store.forget(other.identity) }
            return
        }
        // Its account can still be what tells an entry that has moved on apart.
        let isTaken = entries.contains { $0.id == identity.account }
        try? store.save(password, for: identity, displayName: url.lastPathComponent, reference: isTaken ? UUID().uuidString : nil)
    }

    /// Saving edits makes the archive another file, and renaming or moving it puts it elsewhere. The saved
    /// password still opens it, so its entry goes along. That saves nothing new, so it also happens while
    /// Stow doesn't remember passwords.
    @MainActor static func follow(_ url: URL, from before: ArchivePasswordIdentity) {
        if let now = ArchivePasswordIdentity.make(url: url) { follow(now, from: before) }
    }

    @MainActor static func follow(_ now: ArchivePasswordIdentity, from before: ArchivePasswordIdentity) {
        guard now.account != before.account else { return }
        // One that somebody removed isn't saved again under the archive's new name.
        if now.path != before.path, removed.remove(before.path) != nil { removed.insert(now.path) }
        guard let entries = try? store.entries(), !entries.contains(where: { $0.identity.account == now.account }),
              let entry = entries.first(where: { $0.identity.account == before.account }) else { return }
        // Without a name of its own it goes by the archive's, also by its new one.
        let displayName = entry.name == nil ? (now.path as NSString).lastPathComponent : nil
        try? store.change(entry.identity, .init(displayName: displayName, reference: entry.id, identity: now))
        SavedPasswords.shared.changed()
    }

    /// Drops the saved password after the archive rejected it (file changed, or wrong entry), unless
    /// another window has saved a different one since. One that somebody named or typed in Settings stays
    /// for packing, and only stops being tried on this archive.
    @MainActor static func forget(_ rejected: String, for url: URL) {
        guard let identity = ArchivePasswordIdentity.make(url: url), store.password(for: identity) == rejected else { return }
        if let entry = (try? store.entries())?.first(where: { $0.identity.account == identity.account }), entry.isKept {
            try? setAside(entry)
        } else {
            try? store.forget(identity)
        }
        SavedPasswords.shared.changed()
    }

    /// Keeps `entry` under an account that isn't any archive's.
    private static func setAside(_ entry: ArchivePasswordEntry) throws {
        let nowhere = ArchivePasswordIdentity(account: UUID().uuidString, path: entry.identity.path, size: 0, modified: 0)
        try store.change(entry.identity, .init(reference: entry.id, identity: nowhere))
    }

    enum UpdateProblem: Error {
        /// Removed meanwhile, in another window or outside Stow.
        case missing
        /// The Keychain didn't take it. Nothing has changed.
        case failed
    }

    /// Settings › Passwords › Edit: gives `entry` a name, nil for the archive's own, and with `password`
    /// replaces the saved one. The archive isn't opened or changed.
    @MainActor static func update(_ entry: ArchivePasswordEntry, name: String?, password: String? = nil) throws(UpdateProblem) {
        guard let entries = try? store.entries() else { throw .failed }
        defer { SavedPasswords.shared.changed() }
        guard let current = entries.first(where: { $0.id == entry.id }) else { throw .missing }
        var change = ArchivePasswordChange(displayName: name ?? current.archiveName)
        if let password, !password.isEmpty {
            change.password = password
            change.reference = current.id
            // It's for the archive that's there now, which may have been replaced since the last one was saved.
            if !current.identity.path.isEmpty, let now = ArchivePasswordIdentity.make(url: URL(filePath: current.identity.path)),
               !entries.contains(where: { $0.identity.account == now.account }) {
                change.identity = now
            }
        }
        do {
            try store.change(current.identity, change)
        } catch is ArchivePasswordMissing {
            throw .missing
        } catch {
            throw .failed
        }
    }

    /// Removes these saved passwords and returns the ones that couldn't be removed. One that's
    /// already gone counts as removed; one that fails doesn't stop the others.
    @MainActor @discardableResult
    static func remove(_ entries: [ArchivePasswordEntry]) -> [ArchivePasswordEntry] {
        defer { SavedPasswords.shared.changed() }
        // They may have moved along with their archives since they were listed.
        let current = Dictionary(((try? store.entries()) ?? []).map { ($0.id, $0) }) { first, _ in first }
        var gone: Set<String> = []
        let left = entries.filter { entry in
            let entry = current[entry.id] ?? entry
            do {
                try store.forget(entry.identity)
                gone.insert(entry.identity.path)
                return false
            } catch {
                return true
            }
        }
        // An archive with another entry still has a saved password.
        removed.formUnion(gone.subtracting(((try? store.entries()) ?? []).map(\.identity.path)))
        return left
    }

    /// Removes every saved password and returns the ones that couldn't be removed.
    @MainActor @discardableResult
    static func wipe() -> [ArchivePasswordEntry] {
        let all = (try? entries()) ?? SavedPasswords.shared.entries
        try? store.wipe()
        // Whatever is still there gets a try of its own, so one stuck item doesn't keep the others.
        return remove(all)
    }

    static func entries() throws -> [ArchivePasswordEntry] {
        try store.entries().sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }
}

// MARK: - In-memory (tests and design scenes)

nonisolated final class MemoryArchivePasswordStore: ArchivePasswordStoring, @unchecked Sendable {
    private struct Item {
        var password: String
        var displayName: String
        var identity: ArchivePasswordIdentity
        var reference: String?
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]

    func password(for identity: ArchivePasswordIdentity) -> String? {
        lock.withLock { items[identity.account]?.password }
    }

    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String, reference: String?) throws {
        lock.withLock {
            items[identity.account] = Item(password: password, displayName: displayName, identity: identity, reference: reference)
        }
    }

    func change(_ identity: ArchivePasswordIdentity, _ change: ArchivePasswordChange) throws {
        try lock.withLock {
            guard var item = items[identity.account] else { throw ArchivePasswordMissing() }
            if let password = change.password { item.password = password }
            if let displayName = change.displayName { item.displayName = displayName }
            if let reference = change.reference { item.reference = reference }
            if let moved = change.identity { item.identity = moved }
            items[identity.account] = nil
            items[item.identity.account] = item
        }
    }

    func forget(_ identity: ArchivePasswordIdentity) throws {
        lock.withLock { items[identity.account] = nil }
    }

    func wipe() throws {
        lock.withLock { items.removeAll() }
    }

    func entries() -> [ArchivePasswordEntry] {
        lock.withLock {
            items.values.map { ArchivePasswordEntry(identity: $0.identity, displayName: $0.displayName, reference: $0.reference) }
        }
    }
}

// MARK: - Keychain

/// Generic passwords under `service`, keyed by the identity digest.
///
/// No custom Keychain access group: the sandboxed app's default Keychain is already
/// process-scoped, Finder Sync never sees these items, and a `keychain-access-groups`
/// entitlement breaks ad-hoc CI launches (RunningBoard error 5).
nonisolated struct KeychainArchivePasswordStore: ArchivePasswordStoring {
    var service = "app.stow.Stow.archive-password"

    func password(for identity: ArchivePasswordIdentity) -> String? {
        guard case .password(let password) = answer(for: identity) else { return nil }
        return password
    }

    func answer(for identity: ArchivePasswordIdentity) -> ArchivePasswordAnswer {
        var query: [String: Any] = baseQuery(account: identity.account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecUserCanceled || status == errSecAuthFailed { return .declined }
        guard status == errSecSuccess, let data = result as? Data, let password = String(data: data, encoding: .utf8) else { return .unavailable }
        return .password(password)
    }

    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String, reference: String?) throws {
        guard let data = password.data(using: .utf8) else { return }
        try forget(identity)
        var query: [String: Any] = baseQuery(account: identity.account)
        query[kSecValueData as String] = data
        query[kSecAttrLabel as String] = displayName
        query[kSecAttrComment as String] = identity.path
        if let reference { query[kSecAttrGeneric as String] = Data(reference.utf8) }
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status) }
    }

    /// In place, so an entry is never gone in between.
    func change(_ identity: ArchivePasswordIdentity, _ change: ArchivePasswordChange) throws {
        var attributes: [String: Any] = [:]
        if let password = change.password { attributes[kSecValueData as String] = Data(password.utf8) }
        if let displayName = change.displayName { attributes[kSecAttrLabel as String] = displayName }
        if let reference = change.reference { attributes[kSecAttrGeneric as String] = Data(reference.utf8) }
        if let moved = change.identity {
            attributes[kSecAttrAccount as String] = moved.account
            attributes[kSecAttrComment as String] = moved.path
        }
        let status = SecItemUpdate(baseQuery(account: identity.account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { throw ArchivePasswordMissing() }
        guard status == errSecSuccess else { throw KeychainError(status) }
    }

    func forget(_ identity: ArchivePasswordIdentity) throws {
        let status = SecItemDelete(baseQuery(account: identity.account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status) }
    }

    func wipe() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            // Without it macOS deletes one item and reports success.
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status) }
    }

    func entries() throws -> [ArchivePasswordEntry] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { throw KeychainError(status) }
        return rows.compactMap { row in
            guard let account = row[kSecAttrAccount as String] as? String else { return nil }
            let path = row[kSecAttrComment as String] as? String ?? ""
            let name = row[kSecAttrLabel as String] as? String
                ?? (path as NSString).lastPathComponent
            let identity = ArchivePasswordIdentity(account: account, path: path, size: 0, modified: 0)
            let reference = (row[kSecAttrGeneric as String] as? Data).flatMap { String(data: $0, encoding: .utf8) }
            return ArchivePasswordEntry(identity: identity, displayName: name.isEmpty ? account : name,
                                        reference: reference.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private struct KeychainError: Error {
        let status: OSStatus
        init(_ status: OSStatus) { self.status = status }
    }
}
