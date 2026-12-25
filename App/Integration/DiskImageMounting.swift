import AppKit

extension DiskImageCheck {
    /// The app Finder mounts disk images with, by name: once somebody opens disk images with Stow,
    /// "Open in Finder" would come straight back here.
    static var mounter: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.DiskImageMounter") }

    static func openInFinder(_ url: URL) {
        guard let mounter else {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: mounter, configuration: NSWorkspace.OpenConfiguration())
    }
}
