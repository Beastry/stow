import Foundation

/// Settings for one test, over the app's own. They never reach the disk: the test host has the same
/// settings as an installed Stow, and a run that's stopped halfway would leave a test's values there.
/// They come before those of every `UserDefaults`, also one that a test makes for itself.
@MainActor
final class TestSettings {
    private let before = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)

    init(_ values: [String: Any]) {
        UserDefaults.standard.setVolatileDomain(before.merging(values) { $1 }, forName: UserDefaults.argumentDomain)
    }

    func set(_ value: Any, for key: String) {
        var values = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        values[key] = value
        UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
    }

    func close() {
        UserDefaults.standard.setVolatileDomain(before, forName: UserDefaults.argumentDomain)
    }
}
