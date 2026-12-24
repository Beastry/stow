import Foundation

/// What this process was launched with (`-StowExtractFolder <path>`), for the few switches that decide where
/// files go. `UserDefaults.standard` also answers with a value that was saved once, and one left behind by a
/// test or review run would quietly send someone's files there from then on.
nonisolated enum LaunchArguments {
    static func string(_ key: String) -> String? {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? String
    }

    static func bool(_ key: String) -> Bool {
        let value = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key]
        return (value as? NSString)?.boolValue ?? (value as? Bool) ?? false
    }

    static func folder(_ key: String) -> URL? {
        string(key).map { URL(filePath: $0, directoryHint: .isDirectory) }
    }
}

nonisolated extension UserDefaults {
    /// For what Stow notes by itself while it's used, like the folder last chosen for a mix. Tests that use
    /// the app note things too, and their host shares `.standard` with an installed Stow, so they get a store
    /// of their own, empty at the start of each run. (`UserDefaults` is safe to use from any thread.)
    nonisolated(unsafe) static let noted: UserDefaults = {
        let name = "app.stow.StowTests"
        let isTestHost = NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        guard isTestHost, let store = UserDefaults(suiteName: name) else { return .standard }
        store.removePersistentDomain(forName: name)
        return store
    }()
}
