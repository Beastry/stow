import AppKit

/// Finder synchronously asks for a menu on either its XPC queue or the main thread.
/// AppKit objects are created on main, then handed back to Finder's callback.
nonisolated enum FinderMenuPresentation {
    private struct MenuBox: @unchecked Sendable {
        let menu: NSMenu
    }

    /// Finder shows a copy of this menu, without any object an item carries, so what an item does has
    /// to be in its selector.
    static func makeMenu(_ content: FinderMenu, selector: (HandoffAction) -> Selector) -> NSMenu {
        let entries = content.actions.map { action in
            (title: FinderMenu.title(for: action, selection: content.selection),
             symbol: FinderMenu.symbol(for: action), selector: selector(action))
        }
        let isSubmenu = content.isSubmenu
        let build: @MainActor @Sendable () -> MenuBox = {
            let menu = NSMenu(title: "Stow")
            var list = menu
            if isSubmenu {
                let item = NSMenuItem(title: "Stow", action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
                list = NSMenu(title: "Stow")
                item.submenu = list
                menu.addItem(item)
            }
            for entry in entries {
                let item = NSMenuItem(title: entry.title, action: entry.selector, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
                list.addItem(item)
            }
            return MenuBox(menu: menu)
        }
        if Thread.isMainThread { return MainActor.assumeIsolated(build).menu }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(build) }.menu
    }
}
