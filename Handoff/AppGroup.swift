import Foundation
import Security

/// The App Group Stow shares with its Finder extension (the Finder hand-off and Finder-menu
/// settings, #32). The Tray helper from Stow 0.1.17–0.1.19 also used it for its handoff mailbox
/// (#393), which Stow still reads while one may be running after an update (#440).
///
/// Team-ID-prefixed (`<Team ID>.<bundle prefix>`), not `group.…`: Stow ships with Developer ID and
/// no provisioning profile, and macOS only honours `group.` identifiers that a profile authorizes.
/// A Team-ID-prefixed group is authorized by the code signature itself.
nonisolated enum AppGroup {
    static let teamID = "YNQ2233752"
    /// Stow and StowFinderSync list it in their entitlements, as StowTrayAgent did.
    static let identifier = "\(teamID).app.stow.Stow"

    /// The group container, for builds signed by Stow's team; `nil` means callers fall back to the
    /// pasteboard. macOS hands back a path even to builds it won't let in (ad-hoc, CI, tests), so
    /// this goes by the signature, which is also what macOS checks before it opens the group.
    ///
    /// Not `isWritableFile(atPath:)`: in a signed, sandboxed Stow, `access(W_OK)` on the container
    /// fails with `EPERM` while creating and removing files in it works, so that check kept every
    /// release on the pasteboard (#431).
    static var containerURL: URL? {
        guard isSignedByTeam,
              let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier),
              (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) != nil
        else { return nil }
        return url
    }

    /// Whether this process is signed with Stow's Team ID (Developer ID, or a team development
    /// certificate). Ad-hoc builds have no Team ID.
    static let isSignedByTeam = currentTeamIdentifier() == teamID

    static func currentTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let dictionary = information as? [String: Any]
        else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
