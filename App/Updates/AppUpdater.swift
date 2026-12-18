import AppKit
import OSLog
internal import Sparkle

/// Stow's one Sparkle updater (#35). Created only when `UpdatePolicy` allows it — a Developer ID
/// release build outside tests and demo scenes — so every other build stays offline.
/// Settings and the app menu read it; Sparkle keeps the choices in user defaults
/// (`SUEnableAutomaticChecks`, `SUAutomaticallyUpdate`), with Info.plist as the default.
@Observable
final class AppUpdater: NSObject {
    static let shared = AppUpdater()

    private(set) var unavailable: UpdatePolicy.Unavailable? = .notStarted
    private(set) var automaticallyChecks = UpdatePolicy.defaultFlag(SettingsKeys.updatesAutomaticallyCheck, fallback: true)
    private(set) var automaticallyDownloads = false

    var isAvailable: Bool { unavailable == nil }

    /// True while Sparkle has an active update session or a postponed relaunch waiting on Stow.
    var hasActiveUpdateWork: Bool {
        installGate.pending != nil || controller?.updater.sessionInProgress == true
    }

    /// True once Sparkle is about to quit Stow and relaunch it into an installed update, so Stow
    /// hands its Tray to the helper as it quits and the new Stow takes it back (#437).
    @ObservationIgnored private(set) var isRelaunchingIntoUpdate = false

    let installGate = UpdateInstallGate()
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    private static let log = Logger(subsystem: "app.stow.Stow", category: "updates")

    /// Called once launching finishes. `isBusy` reports running extraction, packing or opening.
    func start(isBusy: @escaping () -> Bool) {
        installGate.isBusy = isBusy
        guard controller == nil else { return }
        if let reason = UpdatePolicy.unavailable() {
            unavailable = reason
            Self.log.info("Updates are off in this build: \(String(describing: reason), privacy: .public)")
            reload()
            return
        }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        unavailable = nil
        reload()
    }

    /// App menu › Check for Updates…
    func checkForUpdates() {
        guard let controller, controller.updater.canCheckForUpdates else { return }
        controller.checkForUpdates(nil)
    }

    func setAutomaticallyChecks(_ value: Bool) {
        controller?.updater.automaticallyChecksForUpdates = value
        reload()
    }

    func setAutomaticallyDownloads(_ value: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = value
        reload()
    }

    /// Re-reads the settings (after Reset All Preferences, which clears Sparkle's keys too).
    func reload() {
        if let updater = controller?.updater {
            automaticallyChecks = updater.automaticallyChecksForUpdates
            automaticallyDownloads = updater.automaticallyDownloadsUpdates
        } else {
            let defaults = UserDefaults.standard
            automaticallyChecks = (defaults.object(forKey: SettingsKeys.updatesAutomaticallyCheck) as? Bool)
                ?? UpdatePolicy.defaultFlag(SettingsKeys.updatesAutomaticallyCheck, fallback: true)
            automaticallyDownloads = automaticallyChecks
                && ((defaults.object(forKey: SettingsKeys.updatesAutomaticallyDownload) as? Bool) ?? false)
        }
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        installGate.postpone(installHandler)
    }

    /// The idle handoff to the Tray helper waits while an update session is open, and a
    /// background check can overlap it. Sparkle has ended the session by now (#434).
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        ApplicationLifecycle.shared.idleHandoffBlockerCleared()
    }

    /// Install and Relaunch: Sparkle calls this before its installer asks Stow to quit, and not when
    /// an update installs as Stow quits on its own (#437).
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        isRelaunchingIntoUpdate = true
    }

    /// Without the update, Sparkle doesn't relaunch Stow, and a later Quit empties the Tray as usual.
    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        isRelaunchingIntoUpdate = false
    }
}

extension AppUpdater: SPUStandardUserDriverDelegate {
    /// Stow keeps running without windows (and can hide its Dock icon), so scheduled update
    /// alerts appear without stealing focus.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}
