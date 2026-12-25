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
        reloadChoices()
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

    /// Finder's menu as people arranged it (#451), with the presets and folders there are now. Nil when
    /// what's saved can't be read: Finder shows the standard menu then, and what's saved stays until
    /// someone restores the defaults.
    var finderMenu: FinderMenuLayout? { savedMenu?.offering(choices) }

    /// Nobody arranged it, or it's back to how it was. Presets and folders are listed, but none is turned on.
    var isStandardFinderMenu: Bool { finderMenu == FinderMenuLayout.standard.offering(choices) }

    private var savedMenu: FinderMenuLayout?
    /// The presets people can add to the menu (#448) and their favorite folders, as last seen by `reloadChoices`.
    private(set) var packPresets = PackPresets()
    private(set) var favoriteFolders = FavoriteFolders()
    private var choices = FinderMenuChoices()
    /// What those were read from.
    @ObservationIgnored private var stored = (presets: "", folders: "")

    /// Reads the presets and folders again if they were changed, wherever that was.
    private func reloadChoices() {
        let presets = defaults.string(forKey: PackPresets.key) ?? "", folders = defaults.string(forKey: FavoriteFolders.key) ?? ""
        guard stored != (presets, folders) else { return }
        stored = (presets, folders)
        packPresets = PackPresets(encoded: presets)
        favoriteFolders = FavoriteFolders(encoded: folders)
        choices = FinderMenuChoices(presets: packPresets.summaries, folders: favoriteFolders.summaries,
                                    unreadable: Set((packPresets.isReadable ? [] : [.compressWithPreset])
                                        + (favoriteFolders.isReadable ? [] : [.extractToFolder])))
    }

    /// A folder people just chose. They want it in Finder's menu, so it's turned on for archives there.
    func addFavoriteFolder(_ place: PackPreset.Destination) throws(FavoriteFolders.Problem) {
        let folder = try FavoriteFolders.edit(in: defaults) { folders throws(FavoriteFolders.Problem) in try folders.add(place) }
        reloadChoices()
        if var menu = finderMenu, let command = FinderMenuCommand(.extractToFolder, ref: folder.id) {
            for selection in FinderSelection.allCases where !menu.commands(for: selection).contains(command) {
                menu.add(command, under: .extractTo, for: selection)
            }
            setFinderMenu(menu)
        }
        publishFinderSettings()
    }

    func removeFavoriteFolder(_ id: FavoriteFolder.ID) {
        _ = try? FavoriteFolders.edit(in: defaults) { $0.remove(id) }
        publishFinderSettings()
    }

    /// Only for a list that can't be read: it's gone after this.
    func startNewFavoriteFolders() {
        defaults.removeObject(forKey: FavoriteFolders.key)
        publishFinderSettings()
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
    private var repair: Repair?
    private(set) var isRepairing = false
    var repairSteps: [RepairStep] { repair?.steps(isOn: finderExtensionEnabled) ?? [] }

    struct RepairStep: Identifiable, Equatable {
        enum Outcome: Equatable { case done, failed, todo }
        let outcome: Outcome
        let text: String
        var id: String { text }
    }

    /// What Repair did, and with it what's left for people to do.
    struct Repair {
        let isRegistered: Bool
        /// It was off, so the window with its switch opened.
        let openedSwitch: Bool

        /// `isOn` as it is now: people turn the extension on after these steps are listed.
        func steps(isOn: Bool) -> [RepairStep] {
            var steps = [isRegistered
                ? RepairStep(outcome: .done, text: String(localized: "Registered Stow and its extensions with macOS again."))
                : RepairStep(outcome: .todo, text: String(localized: "Quit Stow and open it again from Applications — macOS registers its extensions when it starts."))]
            if isOn {
                steps.append(RepairStep(outcome: .done, text: String(localized: "The Finder extension is on.")))
            } else if openedSwitch {
                steps.append(RepairStep(outcome: .todo, text: String(localized: "Turn on Stow in the settings window that just opened.")))
            }
            steps.append(RepairStep(outcome: .todo, text: String(localized: "Finder picks up changes when it restarts. To restart it now, hold Option, Control-click Finder in the Dock and choose Relaunch.")))
            return steps
        }
    }

    /// What the extension gets: what people chose, less what Stow can't do right now.
    var finderSettings: FinderMenuSettings {
        let hasTray = SettingsKeys.flag(SettingsKeys.trayEnabled, in: defaults)
        return FinderMenuSettings(showsOnExternalDrives: showsOnExternalDrives,
                                  menu: (finderMenu ?? FinderMenuLayout.standard.offering(choices)).published { $0 != .addToTray || hasTray })
    }

    /// The extension reads these at menu time (see FinderMenuSettings).
    func publishFinderSettings() {
        reloadChoices()
        let settings = finderSettings
        settings.publish()
        published = settings
    }

    /// Publishes now, and again whenever the Tray is turned on or off or something in the menu changes.
    func keepFinderSettingsPublished() {
        publishFinderSettings()
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadChoices()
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
        let isRegistered = LSRegisterURL(Bundle.main.bundleURL as CFURL, true) == noErr
        refresh()
        if !finderExtensionEnabled { FIFinderSyncController.showExtensionManagementInterface() }
        repair = Repair(isRegistered: isRegistered, openedSwitch: !finderExtensionEnabled)
        publishFinderSettings()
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
