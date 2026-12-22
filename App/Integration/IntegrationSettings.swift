import AppKit
import FinderSync
import ServiceManagement

/// Stow's place in macOS: login item, Dock icon, Finder menu. Hosted by Settings › Integration
/// (IntegrationView); everything reports the state macOS actually ends up in.
@Observable
final class IntegrationSettings {
    static let shared = IntegrationSettings()

    private let defaults: UserDefaults
    private var isReloadingPreferences = false
    @ObservationIgnored private var published: FinderMenuSettings?
    @ObservationIgnored private var defaultsObserver: (any NSObjectProtocol)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsOnExternalDrives = defaults.bool(forKey: Keys.externalDrives)
        savedMenu = Self.savedMenu(in: defaults)
        storedPresets = defaults.string(forKey: PackPresets.key) ?? ""
        packPresets = PackPresets(encoded: storedPresets)
        refresh()
    }

    func reloadPreferences() {
        isReloadingPreferences = true
        defer { isReloadingPreferences = false }
        savedMenu = Self.savedMenu(in: defaults)
        // Last: this publishes both.
        showsOnExternalDrives = defaults.bool(forKey: Keys.externalDrives)
    }

    private enum Keys {
        static let externalDrives = "FinderMenuOnExternalDrives"
    }

    // MARK: - Finder

    var showsOnExternalDrives: Bool {
        didSet {
            if !isReloadingPreferences { defaults.set(showsOnExternalDrives, forKey: Keys.externalDrives) }
            publishFinderSettings()
        }
    }

    /// Finder's menu as people arranged it (#451), with the packing presets there are now. Nil when
    /// what's saved can't be read: Finder shows the standard menu then, and what's saved stays until
    /// someone restores the defaults.
    var finderMenu: FinderMenuLayout? { savedMenu.map(offeringPresets) }

    /// Nobody arranged it, or it's back to how it was. Presets are listed, but none is turned on.
    var isStandardFinderMenu: Bool { finderMenu == offeringPresets(.standard) }

    private var savedMenu: FinderMenuLayout?
    /// The presets people can add to the menu (#448), as last seen by `reloadPresets`.
    private(set) var packPresets: PackPresets
    @ObservationIgnored private var storedPresets: String

    private func offeringPresets(_ menu: FinderMenuLayout) -> FinderMenuLayout {
        menu.offering(packPresets.summaries, isComplete: packPresets.isReadable)
    }

    /// Reads the presets again if they were changed, wherever that was.
    private func reloadPresets() {
        let stored = defaults.string(forKey: PackPresets.key) ?? ""
        guard stored != storedPresets else { return }
        storedPresets = stored
        packPresets = PackPresets(encoded: stored)
    }

    /// An edit in Settings. Loading what's saved never comes through here, so it never writes.
    func setFinderMenu(_ menu: FinderMenuLayout) {
        savedMenu = menu
        // Nothing for the standard menu, so later standards reach people who never changed it.
        let saved = isStandardFinderMenu ? "" : menu.encoded
        if saved.isEmpty {
            defaults.removeObject(forKey: SettingsKeys.finderMenu)
        } else {
            defaults.set(saved, forKey: SettingsKeys.finderMenu)
        }
        publishFinderSettings()
    }

    private static func savedMenu(in defaults: UserDefaults) -> FinderMenuLayout? {
        FinderMenuLayout(encoded: defaults.string(forKey: SettingsKeys.finderMenu) ?? "")
    }

    private(set) var finderExtensionEnabled = false
    private(set) var repairSteps: [RepairStep] = []
    private(set) var isRepairing = false

    struct RepairStep: Identifiable, Equatable {
        enum Outcome: Equatable { case done, failed, todo }
        let id = UUID()
        let outcome: Outcome
        let text: String
    }

    /// What the extension gets: what people chose, less what Stow can't do right now.
    var finderSettings: FinderMenuSettings {
        let hasTray = SettingsKeys.flag(SettingsKeys.trayEnabled, in: defaults)
        return FinderMenuSettings(showsOnExternalDrives: showsOnExternalDrives,
                                  menu: (finderMenu ?? offeringPresets(.standard)).published { $0 != .addToTray || hasTray })
    }

    /// The extension reads these at menu time (see FinderMenuSettings).
    func publishFinderSettings() {
        reloadPresets()
        let settings = finderSettings
        settings.publish()
        published = settings
    }

    /// Publishes now, and again whenever the Tray is turned on or off or a preset in the menu changes.
    func keepFinderSettingsPublished() {
        publishFinderSettings()
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadPresets()
                if self.finderSettings != self.published { self.publishFinderSettings() }
            }
        }
    }

    /// Registers Stow and its extensions with macOS again, opens the switch for the Finder
    /// extension when it's off, and says what's left for people to do. (`pluginkit` and
    /// restarting Finder aren't reachable from the sandbox, so those become instructions.)
    func repairFinderExtension() async {
        isRepairing = true
        defer { isRepairing = false }
        var steps: [RepairStep] = []

        if LSRegisterURL(Bundle.main.bundleURL as CFURL, true) == noErr {
            steps.append(RepairStep(outcome: .done, text: String(localized: "Registered Stow and its extensions with macOS again.")))
        } else {
            steps.append(RepairStep(outcome: .todo, text: String(localized: "Quit Stow and open it again from Applications — macOS registers its extensions when it starts.")))
        }

        refresh()
        if finderExtensionEnabled {
            steps.append(RepairStep(outcome: .done, text: String(localized: "The Finder extension is on.")))
        } else {
            FIFinderSyncController.showExtensionManagementInterface()
            steps.append(RepairStep(outcome: .todo, text: String(localized: "Turn on Stow in the settings window that just opened.")))
        }
        steps.append(RepairStep(outcome: .todo, text: String(localized: "Finder picks up changes when it restarts. To restart it now, hold Option, Control-click Finder in the Dock and choose Relaunch.")))
        publishFinderSettings()
        repairSteps = steps
    }

    func showExtensionSettings() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    // MARK: - Login item

    private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    private(set) var loginItemError: String?

    var launchesAtLogin: Bool { loginItemStatus == .enabled || loginItemStatus == .requiresApproval }

    func setLaunchesAtLogin(_ on: Bool) {
        loginItemError = nil
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginItemError = error.localizedDescription
        }
        refresh()
    }

    var loginItemSummary: String {
        if let loginItemError { return loginItemError }
        return switch loginItemStatus {
        case .enabled: String(localized: "Stow opens quietly at login when Tray is enabled.")
        case .requiresApproval: String(localized: "macOS needs your OK in Login Items settings.")
        case .notFound: String(localized: "macOS can’t find this copy of Stow. Move it to Applications and try again.")
        default: String(localized: "Stow opens when you use it.")
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func refresh() {
        finderExtensionEnabled = FIFinderSyncController.isExtensionEnabled
        loginItemStatus = SMAppService.mainApp.status
    }
}
