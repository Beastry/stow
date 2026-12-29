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

    /// True once Sparkle is about to quit Stow and relaunch it into an installed update, so Stow
    /// keeps the Tray for the new Stow as it quits (`TrayRelaunchCheckpoint`, #437).
    @ObservationIgnored private(set) var isRelaunchingIntoUpdate = false

    let installGate = UpdateInstallGate()
    let checkRequest = UpdateCheckRequest()
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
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
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        checkRequest.canCheck = { controller.updater.canCheckForUpdates }
        checkRequest.check = { controller.checkForUpdates(nil) }
        // Not at once: Sparkle says it while it's still ending the check before.
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates) { [weak self] _, _ in
            Task { @MainActor in self?.checkRequest.update() }
        }
        unavailable = nil
        reload()
    }

    /// App menu › Check for Updates…
    func checkForUpdates() {
        guard isAvailable else { return }
        checkRequest.ask()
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
