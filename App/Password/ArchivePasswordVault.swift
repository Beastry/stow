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
        let digest = SHA256.hash(data: Data("\(path)|\(size)|\(modified)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return ArchivePasswordIdentity(account: digest, path: path, size: size, modified: modified)
    }

    /// Preview-cache extracts and Mail/chat received drops live under `temporaryDirectory`;
    /// those paths vanish, so they stay session-only.
    static func isVaultable(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        return !path.hasPrefix(temporary + "/")
    }
}

/// One saved entry as Settings lists it — never includes the password itself.
nonisolated struct ArchivePasswordEntry: Identifiable, Hashable, Sendable {
    var id: String { identity.account }
    let identity: ArchivePasswordIdentity
    let displayName: String
}

/// Backing store for the vault. The Keychain implementation is the product default; tests inject
/// an in-memory store so CI never needs real Keychain secrets.
nonisolated protocol ArchivePasswordStoring: Sendable {
    func password(for identity: ArchivePasswordIdentity) -> String?
    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String) throws
    func forget(_ identity: ArchivePasswordIdentity) throws
    func wipe() throws
    /// Throws when the list can't be read, which isn't the same as nothing being saved.
    func entries() throws -> [ArchivePasswordEntry]
}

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
        guard let password = store.password(for: entry.identity), !password.isEmpty else { return nil }
        return password
    }

    /// Archives whose saved password somebody removed since Stow started, by path, as saving edits
    /// changes the rest of an identity.
    @MainActor private static var removed: Set<String> = []

    /// Saves after a password unlocked the archive, when the vault is on. No-op when off or when
    /// `url` isn't vaultable. Never logs the password. `isTyped` false is a password Stow still knew:
    /// a window that has the archive open keeps using a removed one, but only typing it saves it again.
    @MainActor static func remember(_ password: String, for url: URL, isTyped: Bool = true, in settings: UserDefaults = .standard) {
        guard SettingsKeys.flag(SettingsKeys.rememberPasswords, in: settings), !password.isEmpty, let identity = ArchivePasswordIdentity.make(url: url) else { return }
        if isTyped { removed.remove(identity.path) } else if removed.contains(identity.path) { return }
        try? store.save(password, for: identity, displayName: url.lastPathComponent)
        // Told even if it failed: replacing starts by removing the old one.
        SavedPasswords.shared.changed()
    }

    /// Drops the saved password after the archive rejected it (file changed, or wrong entry), unless
    /// another window has saved a different one since.
    @MainActor static func forget(_ rejected: String, for url: URL) {
        guard let identity = ArchivePasswordIdentity.make(url: url), store.password(for: identity) == rejected else { return }
        try? store.forget(identity)
        SavedPasswords.shared.changed()
    }

    /// Removes these saved passwords and returns the ones that couldn't be removed. One that's
    /// already gone counts as removed; one that fails doesn't stop the others.
    @MainActor @discardableResult
    static func remove(_ entries: [ArchivePasswordEntry]) -> [ArchivePasswordEntry] {
        defer { SavedPasswords.shared.changed() }
        return entries.filter { entry in
            do {
                try store.forget(entry.identity)
                removed.insert(entry.identity.path)
                return false
            } catch {
                return true
            }
        }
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
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]

    func password(for identity: ArchivePasswordIdentity) -> String? {
        lock.withLock { items[identity.account]?.password }
    }

    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String) throws {
        lock.withLock {
            items[identity.account] = Item(password: password, displayName: displayName, identity: identity)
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
            items.values.map { ArchivePasswordEntry(identity: $0.identity, displayName: $0.displayName) }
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
        var query: [String: Any] = baseQuery(account: identity.account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String) throws {
        guard let data = password.data(using: .utf8) else { return }
        try forget(identity)
        var query: [String: Any] = baseQuery(account: identity.account)
        query[kSecValueData as String] = data
        query[kSecAttrLabel as String] = displayName
        query[kSecAttrComment as String] = identity.path
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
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
            return ArchivePasswordEntry(identity: identity, displayName: name.isEmpty ? account : name)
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
