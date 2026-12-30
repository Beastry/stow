import AppKit
import FinderSync
import OSLog

/// Stow's items in Finder's context menu. The extension never opens the files: it posts the
/// selection under a one-time token into the App Group mailbox (pasteboard fallback for ad-hoc
/// builds) and opens `stow://handoff/<token>` (see Handoff.swift).
/// Finder can request a menu on its XPC queue; native menu construction explicitly hops to main.
nonisolated final class FinderSync: FIFinderSync {
    private static let log = Logger(subsystem: "app.stow.Stow.FinderSync", category: "menu")
    private let defaults = UserDefaults.standard

    override init() {
        super.init()
        // Everything; which volumes get the menu is decided per selection (FinderMenu).
        FIFinderSyncController.default().directoryURLs = [URL(filePath: "/")]
    }

    /// The app's latest settings (App Group file, else pasteboard), or the last ones this
    /// extension saw after a restart until Stow runs again.
    private var settings: FinderMenuSettings {
        if let published = FinderMenuSettings.published() {
            if let data = try? JSONEncoder().encode(published) { defaults.set(data, forKey: "FinderMenuSettings") }
            return published
        }
        return defaults.data(forKey: "FinderMenuSettings")
            .flatMap(FinderMenuSettings.init(data:)) ?? FinderMenuSettings()
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems,
              let selection = FIFinderSyncController.default().selectedItemURLs(),
              let menu = FinderMenu(for: selection.map(FinderMenu.path(of:)), settings: settings) else { return nil }
        return FinderMenuPresentation.makeMenu(menu, selector: Self.selector(for:))
    }

    private static func selector(for command: FinderMenuCommand) -> Selector {
        if let name = command.selectorName { return NSSelectorFromString(name) }
        return switch command.action {
        case .extractHere: #selector(extractHere(_:))
        case .extractTo, .extractToFolder: #selector(extractTo(_:))
        case .open: #selector(openInStow(_:))
        case .compress, .compressWithPreset: #selector(compress(_:))
        case .quickCompress: #selector(quickCompress(_:))
        case .verify: #selector(verify(_:))
        case .addToTray: #selector(addToTray(_:))
        }
    }

    @objc func extractHere(_ sender: AnyObject?) { send(.extractHere) }
    @objc func extractTo(_ sender: AnyObject?) { send(.extractTo) }
    @objc func openInStow(_ sender: AnyObject?) { send(.open) }
    @objc func compress(_ sender: AnyObject?) { send(.compress) }
    @objc func quickCompress(_ sender: AnyObject?) { send(.quickCompress) }
    @objc func verify(_ sender: AnyObject?) { send(.verify) }
    @objc func addToTray(_ sender: AnyObject?) { send(.addToTray) }

    /// An item for one of several presets or folders, whose selector says which (`FinderMenuCommand.selectorName`).
    override class func resolveInstanceMethod(_ selector: Selector!) -> Bool {
        FinderMenuCommand.addMethod(for: selector, to: self) { receiver, command in
            (receiver as? FinderSync)?.send(command.action, ref: command.ref)
        } || super.resolveInstanceMethod(selector)
    }

    private func send(_ action: HandoffAction, ref: String? = nil) {
        guard let selection = FIFinderSyncController.default().selectedItemURLs(), !selection.isEmpty else { return }
        do {
            let paths = FinderMenu.paths(for: action, selected: selection.map(FinderMenu.path(of:)))
            let url = try Handoff().send(HandoffRequest(action: action, ref: ref, paths: paths))
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = action.bringsStowForward && !asksNothing(action, ref: ref)
            NSWorkspace.shared.open([url], withApplicationAt: Self.containingApp, configuration: configuration) { _, error in
                if let error { Self.log.error("Couldn’t reach Stow: \(error.localizedDescription, privacy: .public)") }
            }
        } catch {
            Self.log.error("Couldn’t post the request: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A preset that packs at once leaves Finder in front, as Quick Compress does (#567). Stow comes forward if it has to ask.
    private func asksNothing(_ action: HandoffAction, ref: String?) -> Bool {
        FinderMenuCommand(action, ref: ref).flatMap { settings.menu.choice(for: $0) }?.asksNothing == true
    }

    /// Stow.app, three levels above Contents/PlugIns/StowFinderSync.appex.
    private static var containingApp: URL {
        Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
