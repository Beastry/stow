import AppKit
import Testing
@testable import Stow

@Suite("Finder menu callback threading")
@MainActor
struct FinderMenuPresentationTests {
    private nonisolated struct MenuBox: @unchecked Sendable { let menu: NSMenu }

    private nonisolated static func selector(_ action: HandoffAction) -> Selector { NSSelectorFromString(action.rawValue + ":") }
    private nonisolated static func selector(_ command: FinderMenuCommand) -> Selector {
        command.selectorName.map(NSSelectorFromString) ?? selector(command.action)
    }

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

    /// Finder gets an icon as picture data only, so its color has to be in the pixels (#489).
    @Test(arguments: [true, false], [true, false]) func iconsKeepTheColorOfTheMenusText(isDark: Bool, usesSubmenu: Bool) throws {
        var layout = FinderMenuLayout.standard
        layout.usesSubmenu = usesSubmenu
        let content = try #require(FinderMenu(for: ["/u/a.zip"], settings: FinderMenuSettings(menu: layout)))
        let menu = FinderMenuPresentation.makeMenu(content, isDark: isDark, selector: Self.selector)
        let items = menu.items + menu.items.compactMap(\.submenu).flatMap(\.items)
        #expect(items.count == (usesSubmenu ? 5 : 4))
        for item in items {
            let data = try #require(item.image?.tiffRepresentation)
            let pictures = NSBitmapImageRep.imageReps(with: data).compactMap { $0 as? NSBitmapImageRep }
            #expect(pictures.contains { $0.pixelsWide >= 2 * Int($0.size.width) }, "\(item.title) has no Retina picture")
            for picture in pictures {
                var solid: [CGFloat] = []
                for x in 0..<picture.pixelsWide {
                    for y in 0..<picture.pixelsHigh {
                        guard let color = picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.6 else { continue }
                        solid.append(color.brightnessComponent)
                    }
                }
                #expect(!solid.isEmpty, "\(item.title) is blank")
                #expect(solid.allSatisfy { isDark ? $0 > 0.95 : $0 < 0.05 }, "\(item.title) has the wrong color")
            }
        }
    }

    /// Every action has a name, a symbol macOS has, and fits some selection.
    @Test(arguments: HandoffAction.allCases) func everyActionCanBeShown(_ action: HandoffAction) {
        #expect(NSImage(systemSymbolName: FinderMenu.symbol(for: action), accessibilityDescription: nil) != nil)
        for selection in FinderSelection.allCases where action.applies(to: selection) {
            #expect(!FinderMenu.title(for: action, selection: selection, choice: FinderMenuChoice(id: "A1", name: "Client")).isEmpty)
            let one = [FinderMenuChoice(id: "A1", name: "Client")]
            #expect(FinderMenuLayout.standard.offering(FinderMenuChoices(presets: one, folders: one)).rows(for: selection)
                .contains { $0.command.action == action })
        }
        #expect(FinderSelection.allCases.contains(where: action.applies))
    }

    @Test func aPresetIsNamedAndItsSelectorSaysWhichOneItIs() throws {
        let presets = [FinderMenuChoice(id: "A1", name: "Client"), FinderMenuChoice(id: "客户 2", name: String(repeating: "x", count: 60))]
        var layout = FinderMenuLayout.standard.offering(FinderMenuChoices(presets: presets))
        let commands = try presets.map { try #require(FinderMenuCommand(.compressWithPreset, ref: $0.id)) }
        for command in commands { layout.set(command, isOn: true, for: .files) }
        let content = try #require(FinderMenu(for: ["/u/a.pdf"], settings: FinderMenuSettings(menu: layout)))
        let items = FinderMenuPresentation.makeMenu(content, selector: Self.selector).items
        #expect(items.map(\.title) == ["Compress with Stow…", "Compress with “Client”…",
                                       "Compress with “\(String(repeating: "x", count: 21))…\(String(repeating: "x", count: 10))”…"])
        #expect(items.last?.action == NSSelectorFromString("compressWithPreset_e5aea2e688b72032:"))
        #expect(items.dropFirst().map { $0.action.flatMap { FinderMenuCommand(selectorName: NSStringFromSelector($0)) } } == commands)
    }

    @Test(arguments: ["compress:", "compressWithPreset:", "compressWithPreset_:", "compressWithPreset_4:", "compressWithPreset_4g:",
                      "compressWithPreset_+1:", "compressWithPreset_4A:", "compressWithPreset_ff:", "compressWithPreset_41", "compress_41:",
                      "formatDisk_41:", "_41:", ":", "", "compressWithPreset_é1:", "extractToFolder:",
                      "compressWithPreset_" + String(repeating: "41", count: FinderMenuCommand.maximumRefBytes + 1) + ":"])
    func onlyItsOwnSelectorsAreRead(_ name: String) {
        #expect(FinderMenuCommand(selectorName: name) == nil)
    }

    /// Stands in for the extension's main class, which this test can't load: Finder's framework makes
    /// a selector from the name it gets back and sends it there.
    private final class Receiver: NSObject {
        nonisolated(unsafe) var received: [FinderMenuCommand] = []

        nonisolated override class func resolveInstanceMethod(_ selector: Selector!) -> Bool {
            FinderMenuCommand.addMethod(for: selector, to: self) { receiver, command in
                (receiver as? Receiver)?.received.append(command)
            } || super.resolveInstanceMethod(selector)
        }
    }

    @Test func aPresetsSelectorReachesTheReceiverWithoutTheMenu() throws {
        let commands = try [HandoffAction.compressWithPreset, .extractToFolder].flatMap { action in
            try ["A1", "B2"].map { try #require(FinderMenuCommand(action, ref: $0)) }
        }
        let receiver = Receiver()
        for command in commands + commands.prefix(1) {
            let selector = NSSelectorFromString(try #require(command.selectorName))
            #expect(receiver.responds(to: selector))
            receiver.perform(selector, with: NSMenuItem())
        }
        #expect(receiver.received == commands + commands.prefix(1))
        #expect(!receiver.responds(to: NSSelectorFromString("compressWithPreset_zz:")))
        #expect(!receiver.responds(to: NSSelectorFromString("somethingElse:")))
    }

    private nonisolated static func menuFromCallback() -> MenuBox {
        #expect(!Thread.isMainThread)
        let content = FinderMenu(for: ["/u/a.zip"], settings: FinderMenuSettings())!
        return MenuBox(menu: FinderMenuPresentation.makeMenu(content, selector: selector))
    }
}
