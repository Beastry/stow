import AppKit
import SwiftUI

/// SwiftUI keeps a closed `Window` or `Settings` scene's window for the next time it opens: ordered
/// out, with everything that was in it. Settings kept every page it had shown, and Welcome its
/// Recent list (#441). A resident Stow stays in the menu bar for days, so once one of these windows
/// has closed, its content gives way to an empty placeholder of the same size, and comes back
/// before the window is shown again: Stow's own opens restore it through
/// `ApplicationLifecycle.presenting`, and a window that comes back another way (the Window menu,
/// Stow › Settings…) restores it as it becomes key or main. The window itself, its frame and its
/// place in the Window menu stay as SwiftUI keeps them.
///
/// Only windows without toolbar items of their own: SwiftUI keeps hosting those items in the
/// hidden window's toolbar, and laying them out has aborted in AttributeGraph around a Browser
/// close. That happens without a placeholder too, so its cause is open; until it's known, the
/// view that declared them stays. The Browser and the new-archive window let go of their models instead: the
/// Browser clears its archive as it closes and the draft ends, leaving the opening view and an
/// empty window, which SwiftUI updates the usual way.
@MainActor @Observable
final class ClosedWindows {
    static let shared = ClosedWindows()

    /// The scene windows that give their content back, by SwiftUI's window identifier (or its
    /// prefix, as in `main-AppWindow-1`).
    static let scenes = ["welcome", "onboarding", ApplicationLifecycle.settingsWindow]

    /// How long a closed window keeps its content, so the Welcome handing over to the Browser, or
    /// a quick reopen, doesn't rebuild it.
    static let delay = Duration.seconds(1)

    private(set) var released: Set<String> = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    func install() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                                object: nil, queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { self?.windowWillClose(window) }
        })
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let window, window.isVisible, let scene = Self.scene(of: window) else { return }
                    self?.restore(scene)
                }
            })
        }
    }

    static func scene(of window: NSWindow?) -> String? {
        window?.identifier.flatMap { scene(named: $0.rawValue) }
    }

    /// The scene a window identifier, or an id passed to `openWindow`, belongs to.
    static func scene(named identifier: String) -> String? {
        scenes.first { identifier == $0 || identifier.hasPrefix($0 + "-") }
    }

    func isReleased(_ scene: String) -> Bool { released.contains(scene) }

    /// Before the scene's window opens. Writes only on a change: views observe the set.
    func restore(_ scene: String) {
        if released.contains(scene) { released.remove(scene) }
    }

    private func windowWillClose(_ window: NSWindow?) {
        guard let window, let scene = Self.scene(of: window) else { return }
        Task { [weak self, weak window] in
            try? await Task.sleep(for: Self.delay)
            // Shown again meanwhile (or never really closed): it keeps what it shows.
            guard let self, let window, !window.isVisible, !window.isMiniaturized,
                  !released.contains(scene) else { return }
            released.insert(scene)
        }
    }
}

extension View {
    /// The scene's content while its window is open, and an empty placeholder of the same size once
    /// it has closed (`ClosedWindows`).
    func releasedWhenClosed(_ scene: String) -> some View {
        modifier(ReleasedWhenClosed(scene: scene))
    }
}

private struct ReleasedWhenClosed: ViewModifier {
    let scene: String
    /// The content's last size, so the closed window keeps its frame.
    @State private var size: CGSize?

    func body(content: Content) -> some View {
        if ClosedWindows.shared.isReleased(scene) {
            Color.clear
                .frame(width: size?.width, height: size?.height)
                .accessibilityHidden(true)
        } else {
            content.onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        }
    }
}
