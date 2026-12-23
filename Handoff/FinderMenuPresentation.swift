import AppKit

/// Finder synchronously asks for a menu on either its XPC queue or the main thread.
/// AppKit objects are created on main, then handed back to Finder's callback.
nonisolated enum FinderMenuPresentation {
    private struct MenuBox: @unchecked Sendable {
        let menu: NSMenu
    }

    /// Finder shows a copy of this menu, without any object an item carries, so what an item does has
    /// to be in its selector (`FinderMenuCommand.selectorName` for a preset or a folder).
    static func makeMenu(_ content: FinderMenu, selector: (FinderMenuCommand) -> Selector) -> NSMenu {
        let entries = content.items.map { (title: $0.title, symbol: $0.symbol, selector: selector($0.command)) }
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

/// A command about one of several things, as a selector: `compressWithPreset_4131:` for the preset "A1".
///
/// Finder hands an item back as its title, state and selector name, and the extension makes a new item
/// from those. With the identifier in the name, nothing has to be remembered from when the menu was
/// made, also when macOS has started the extension again since. The methods are added when they're
/// first asked for.
nonisolated extension FinderMenuCommand {
    /// Nil for an action that has a method of its own.
    var selectorName: String? {
        ref.map { "\(action.rawValue)_" + $0.utf8.map { String(format: "%02x", $0) }.joined() + ":" }
    }

    /// Reads only what `selectorName` writes.
    init?(selectorName name: String) {
        guard name.hasSuffix(":"), let separator = name.firstIndex(of: "_"),
              let action = HandoffAction(rawValue: String(name[..<separator])) else { return nil }
        let digits = name[name.index(after: separator)...].dropLast().utf8.map { UInt8($0) }
        guard digits.count.isMultiple(of: 2), digits.count <= Self.maximumRefBytes * 2 else { return nil }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        guard let ref = String(validating: bytes, as: UTF8.self) else { return nil }
        self.init(action, ref: ref)
        guard selectorName == name else { return nil }
    }

    /// For `resolveInstanceMethod(_:)` of the class Finder's items are sent to.
    static func addMethod(for selector: Selector, to receiver: AnyClass, perform: @escaping (AnyObject, FinderMenuCommand) -> Void) -> Bool {
        guard let command = FinderMenuCommand(selectorName: NSStringFromSelector(selector)) else { return false }
        let method: @convention(block) (AnyObject, AnyObject?) -> Void = { receiver, _ in perform(receiver, command) }
        return class_addMethod(receiver, selector, imp_implementationWithBlock(method), "v@:@")
    }
}
