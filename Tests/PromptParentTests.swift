import AppKit
import Testing
@testable import Stow

/// #415: which window a question is a sheet on. With none, it gets a centred window of its own.
@MainActor
struct PromptParentTests {
    private func window(level: NSWindow.Level = .normal, visible: Bool = true) -> NSWindow {
        configured(NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: false), level: level, visible: visible)
    }

    private func configured(_ window: NSWindow, level: NSWindow.Level, visible: Bool) -> NSWindow {
        window.isReleasedWhenClosed = false
        window.level = level
        if visible { window.orderFront(nil) }
        return window
    }

    @Test func theMenuBarIconNeverHoldsAQuestion() {
        let icon = window(level: .statusBar)
        defer { icon.orderOut(nil) }
        #expect(Prompts.sheetParent(current: [nil, nil], windows: [icon]) == nil)
        #expect(Prompts.sheetParent(current: [icon, icon], windows: [icon]) == nil)
    }

    /// `NSApp.windows` lists the icon's window too.
    @Test(arguments: [NSWindow.Level.normal, .floating])
    func anOpenWindowHoldsItBesideTheIcon(level: NSWindow.Level) {
        let icon = window(level: .statusBar), open = window(level: level)
        defer { icon.orderOut(nil); open.orderOut(nil) }
        #expect(Prompts.sheetParent(current: [nil, nil], windows: [icon, open]) === open)
        #expect(Prompts.sheetParent(current: [icon, open], windows: [icon]) === open)
    }

    @Test func theKeyWindowComesFirstUnlessItIsAPanel() {
        let key = window(), main = window(), other = window()
        let tray = configured(NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                      styleMask: [.titled], backing: .buffered, defer: false), level: .floating, visible: true)
        defer { [key, main, other, tray].forEach { $0.orderOut(nil) } }
        #expect(Prompts.sheetParent(current: [key, main], windows: [other, main, key]) === key)
        #expect(Prompts.sheetParent(current: [tray, main], windows: [other, main, tray]) === main)
        #expect(Prompts.sheetParent(current: [tray, nil], windows: [tray]) == nil)
    }

    @Test func hiddenAndOccupiedWindowsHoldNothing() {
        let hidden = window(visible: false), host = window(), sheet = window(visible: false)
        host.beginSheet(sheet)
        defer { host.endSheet(sheet); sheet.orderOut(nil); host.orderOut(nil) }
        #expect(Prompts.sheetParent(current: [nil, nil], windows: [hidden]) == nil)
        #expect(Prompts.sheetParent(current: [host, host], windows: [host, sheet]) == nil)
        #expect(Prompts.sheetParent(current: [nil, nil], windows: [sheet, host]) == nil)
        // A question asked from a sheet, such as the one that creates an archive, goes on that sheet.
        #expect(Prompts.sheetParent(current: [sheet, host], windows: [host, sheet]) === sheet)
    }
}
