import AppKit
import Testing
@testable import Stow

@Suite("Finder menu callback threading")
@MainActor
struct FinderMenuPresentationTests {
    private nonisolated struct MenuBox: @unchecked Sendable { let menu: NSMenu }

    private nonisolated static func selector(_ action: HandoffAction) -> Selector { NSSelectorFromString(action.rawValue + ":") }

    @Test func synchronousMainThreadRequestDoesNotDispatchBackToItself() throws {
        let content = try #require(FinderMenu(for: ["/u/a.pdf"], settings: FinderMenuSettings()))
        let menu = FinderMenuPresentation.makeMenu(content, selector: Self.selector)
        #expect(menu.items.map(\.title) == ["Compress with Stow…"])
    }

    @Test func finderXPCQueueCanSynchronouslyRequestNativeMenu() async {
        let box = await Task.detached { Self.menuFromCallback() }.value
        #expect(box.menu.items.map(\.title) == ["Extract Here", "Extract To…", "Open in Stow", "Compress with Stow…"])
        #expect(box.menu.items.map(\.action) == [.extractHere, .extractTo, .open, .compress].map(Self.selector))
    }

    @Test func aSubmenuHoldsTheActionsUnlessThereIsOnlyOne() throws {
        var layout = FinderMenuLayout.standard
        layout.usesSubmenu = true
        let settings = FinderMenuSettings(menu: layout)
        let archive = try #require(FinderMenu(for: ["/u/a.zip"], settings: settings))
        let menu = FinderMenuPresentation.makeMenu(archive, selector: Self.selector)
        #expect(menu.items.map(\.title) == ["Stow"])
        #expect(menu.items.first?.submenu?.items.map(\.title) == ["Extract Here", "Extract To…", "Open in Stow", "Compress with Stow…"])
        #expect(menu.items.first?.submenu?.items.first?.action == Self.selector(.extractHere))

        let files = try #require(FinderMenu(for: ["/u/a.pdf"], settings: settings))
        #expect(FinderMenuPresentation.makeMenu(files, selector: Self.selector).items.map(\.action) == [Self.selector(.compress)])
    }

    /// Every action has a name, a symbol macOS has, and fits some selection.
    @Test(arguments: HandoffAction.allCases) func everyActionCanBeShown(_ action: HandoffAction) {
        #expect(NSImage(systemSymbolName: FinderMenu.symbol(for: action), accessibilityDescription: nil) != nil)
        for selection in FinderSelection.allCases where action.applies(to: selection) {
            #expect(!FinderMenu.title(for: action, selection: selection).isEmpty)
            #expect(FinderMenuLayout.standard.rows(for: selection).contains { $0.action == action })
        }
        #expect(FinderSelection.allCases.contains(where: action.applies))
    }
    private nonisolated static func menuFromCallback() -> MenuBox {
        #expect(!Thread.isMainThread)
        let content = FinderMenu(for: ["/u/a.zip"], settings: FinderMenuSettings())!
        return MenuBox(menu: FinderMenuPresentation.makeMenu(content, selector: selector))
    }
}
