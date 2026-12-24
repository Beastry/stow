import Foundation
import Testing
@testable import Stow

/// The switches that decide where files go count only for the launch they were given to.
@Suite("Launch arguments", .serialized)
@MainActor
struct LaunchArgumentTests {
    /// A value `UserDefaults.standard` finds outside the launch arguments, as it finds a saved one, without saving it.
    private func withOtherValues(_ values: [String: Any], _ body: () throws -> Void) rethrows {
        let before = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
        UserDefaults.standard.setVolatileDomain(before.merging(values) { $1 }, forName: UserDefaults.registrationDomain)
        defer { UserDefaults.standard.setVolatileDomain(before, forName: UserDefaults.registrationDomain) }
        try body()
    }

    @Test(arguments: ["StowExtractFolder", "StowInstallFolder"])
    func aFolderIsReadFromTheLaunchOnly(key: String) {
        withOtherValues([key: "/tmp/Left behind"]) {
            #expect(UserDefaults.standard.string(forKey: key) == "/tmp/Left behind")
            #expect(LaunchArguments.folder(key) == nil)
            let settings = TestSettings([key: "/tmp/Given"])
            defer { settings.close() }
            #expect(LaunchArguments.folder(key)?.path == "/tmp/Given")
        }
    }

    @Test func installingIgnoresAFolderLeftBehind() {
        withOtherValues(["StowInstallFolder": "/tmp/Left behind"]) { #expect(FolderAccess.override == nil) }
    }

    /// `-StowCollectInFolder YES` arrives as text, `'<true/>'` as a Boolean.
    @Test func switchesAreReadAsTextOrBoolean() {
        withOtherValues(["StowCollectInFolder": true]) { #expect(!LaunchArguments.bool("StowCollectInFolder")) }
        for (value, expected) in [("YES", true), ("NO", false), (true, true), (false, false)] as [(Any, Bool)] {
            let settings = TestSettings(["StowCollectInFolder": value])
            defer { settings.close() }
            #expect(LaunchArguments.bool("StowCollectInFolder") == expected)
        }
    }

    /// What Stow notes by itself during a test stays out of the settings it shares with an installed Stow.
    @Test func testsNoteThingsElsewhere() {
        #expect(UserDefaults.noted !== UserDefaults.standard)
    }
}
