import AppKit

/// Gives activation back after a Finder open that only extracts (#413).
///
/// macOS activates the app Finder opens a document with before that app hears about the open: Stow
/// comes to the front, its key window raised over whatever covered it, about 50 ms before
/// `application(_:open:)` can tell a quick extraction from an archive to browse. An app can't turn
/// that down. It can put things back: the notification that it's about to become active still sees
/// the old order of windows, so each of Stow's windows returns under the one that covered it, and
/// Finder becomes the active app again.
final class OpenActivation {
    static let shared = OpenActivation()

    /// A window on screen, any app's.
    nonisolated struct Window: Equatable, Sendable {
        var number: Int
        /// Only windows at the same level cover each other by order: a pinned Glance floats.
        var level = 0
    }

    nonisolated struct Place: Equatable, Sendable {
        var window: Int
        var below: Int
    }

    /// The desktop as Stow was about to come forward.
    private struct Before {
        var windows: [Window]
        var wasHidden: Bool
        var taken: ContinuousClock.Instant
    }

    private var before: Before?
    private var unhid: ContinuousClock.Instant?
    private var observers: [NSObjectProtocol] = []

    /// An open arrives this soon after the activation made for it. An older activation was someone
    /// choosing Stow, and its windows stay where they are.
    nonisolated static let recent: Duration = .seconds(2)

    func install() {
        guard observers.isEmpty else { return }
        func observe(_ name: Notification.Name, _ act: @escaping @MainActor (OpenActivation) -> Void) {
            // No queue: delivered in place, before AppKit raises anything.
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { if let self { act(self) } }
            })
        }
        // Hidden with ⌘H, Stow is unhidden first and then activated.
        observe(NSApplication.willUnhideNotification) { $0.unhid = .now }
        observe(NSApplication.willBecomeActiveNotification) {
            $0.before = Before(windows: Self.onScreen(), wasHidden: Self.isRecent($0.unhid), taken: .now)
            $0.unhid = nil
        }
        observe(NSApplication.didResignActiveNotification) { $0.before = nil }
    }

    /// Puts Stow's windows back where they were and makes `bundleIdentifier` active, when Stow only
    /// came forward for the open being handled.
    func giveBack(to bundleIdentifier: String) {
        guard NSApp.isActive, let before, Self.isRecent(before.taken) else { return }
        self.before = nil
        if before.wasHidden {
            NSApp.hide(nil)
        } else {
            // Archive windows, and Glance pinned above them; not the menu-bar icon's own window.
            let windows = NSApp.windows.filter { $0.isVisible && [.normal, .floating].contains($0.level) }
            // Sheets and child windows move with the window they belong to.
            let attached = windows.filter { $0.sheetParent != nil || $0.parent != nil }
            let own = Set(windows.map(\.windowNumber)).subtracting(attached.map(\.windowNumber))
            for place in Self.places(for: own, attached: Set(attached.map(\.windowNumber)),
                                     before: before.windows, present: Set(Self.onScreen().map(\.number))) {
                windows.first { $0.windowNumber == place.window }?.order(.below, relativeTo: place.below)
            }
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else { return }
        NSApp.yieldActivation(to: app)
        app.activate(from: .current)
    }

    /// Where each of Stow's windows goes back: under the window directly above it before, front to
    /// back, so one of Stow's own windows is in place before the next one refers to it. A window
    /// nothing covered, or one opened since, stays. The answer doesn't depend on the order now: the
    /// raise can still be on its way to the screen, and only an order given after it undoes it.
    /// `present`: the windows still there to refer to.
    nonisolated static func places(for own: Set<Int>, attached: Set<Int> = [],
                                   before: [Window], present: Set<Int>) -> [Place] {
        let order = before.filter { present.contains($0.number) && !attached.contains($0.number) }
        return order.indices.compactMap { index in
            let window = order[index]
            guard own.contains(window.number),
                  let above = order[..<index].last(where: { $0.level == window.level }) else { return nil }
            return Place(window: window.number, below: above.number)
        }
    }

    nonisolated static func isRecent(_ instant: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now) -> Bool {
        instant.map { now - $0 <= recent } ?? false
    }

    /// Every app's windows on screen, front to back. Numbers and levels need no permission.
    private static func onScreen() -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return (list as? [[String: Any]] ?? []).compactMap { info in
            guard let number = info[kCGWindowNumber as String] as? Int else { return nil }
            return Window(number: number, level: info[kCGWindowLayer as String] as? Int ?? 0)
        }
    }
}
