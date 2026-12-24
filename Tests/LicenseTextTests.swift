import AppKit
import Testing
@testable import Stow

/// Settings › Licenses (#441): every line of every shipped license can be scrolled into view.
@MainActor
struct LicenseTextTests {
    @Test(arguments: [
        "Contents/Resources/LICENSE",
        "Contents/Resources/THIRD_PARTY_NOTICES.md",
        "Contents/XPCServices/StowEngine.xpc/Contents/Resources/7-Zip-License.txt",
    ])
    func fitsItsLongestLine(path: String) throws {
        let text = try String(contentsOf: Bundle.main.bundleURL.appending(path: path), encoding: .utf8)
        let scroll = LicenseText.makeScrollView()
        // The view sizes itself when a window lays it out; this one is never shown.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        LicenseText.show(text, in: scroll)
        window.layoutIfNeeded()
        scroll.displayIfNeeded()

        let view = try #require(scroll.documentView as? NSTextView)
        let font = try #require(view.font)
        let longest = text.components(separatedBy: .newlines)
            .map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let needed = (longest + 2 * view.textContainerInset.width).rounded(.down)
        #expect(view.frame.width >= needed)
        #expect(scroll.contentView.bounds.origin == .zero)
    }

    /// Tab stops at the text, so it says so; a click to select a few words is no reason to.
    @Test func saysWhenTabBringsTheKeyboard() throws {
        let scroll = LicenseText.makeScrollView()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        let view = try #require(scroll.documentView as? LicenseText.TextView)
        var said: [Bool] = []
        view.onKeyboard = { said.append($0) }
        window.makeFirstResponder(view)
        window.makeFirstResponder(nil)
        #expect(said == [true, false])
    }
}
