import SwiftUI

struct LicensesView: View {
    private enum Document: String, CaseIterable, Identifiable {
        case stow = "Stow (GPL-3.0)", sevenZip = "7-Zip", notices = "Third-party notices"
        var id: Self { self }
        var title: String {
            switch self {
            case .stow: "Stow (GPL-3.0)"
            case .sevenZip: "7-Zip"
            case .notices: String(localized: "Third-party notices")
            }
        }
        var url: URL? {
            switch self {
            case .stow: Bundle.main.url(forResource: "LICENSE", withExtension: nil)
            case .notices: Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md")
            case .sevenZip:
                Bundle.main.bundleURL.appending(path: "Contents/XPCServices/StowEngine.xpc/Contents/Resources/7-Zip-License.txt")
            }
        }
        var text: String {
            guard let url, let contents = try? String(contentsOf: url, encoding: .utf8) else {
                return String(localized: "The license text is unavailable in this build. 7-Zip’s license is included with the embedded Stow Engine service in distributed builds.")
            }
            return contents
        }
    }
    @State private var document = Document.stow
    @State private var textHasKeyboard = false
    var body: some View {
        Form {
            Picker("License", selection: $document) {
                ForEach(Document.allCases) { item in Text(item.title).tag(item) }
            }
            LicenseText(text: document.text) { textHasKeyboard = $0 }
                // Tab stops here for the arrow and page keys, and nothing else said so.
                .overlay {
                    if textHasKeyboard {
                        RoundedRectangle(cornerRadius: Radius.chip)
                            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                            .allowsHitTesting(false)
                    }
                }
                // The rest of the page below the picker, so only the text scrolls.
                .containerRelativeFrame(.vertical) { height, _ in max(320, height - 100) }
        }
        .formStyle(.grouped)
    }
}

/// A license as plain selectable text that scrolls both ways. A `Text` in a `ScrollView` is drawn
/// whole: the GPL took 16 MB while the page showed, and kept it once Settings had closed on it (#441).
/// A text view draws only what's on screen.
struct LicenseText: NSViewRepresentable {
    let text: String
    /// Tab brought the keyboard here, or it went elsewhere. A click to select some words doesn't count.
    var onKeyboard: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> NSScrollView { Self.makeScrollView() }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? TextView)?.onKeyboard = onKeyboard
        Self.show(text, in: scroll)
    }

    final class TextView: NSTextView {
        var onKeyboard: ((Bool) -> Void)?

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            if NSApp.currentEvent?.type != .leftMouseDown { onKeyboard?(true) }
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            onKeyboard?(false)
            return true
        }
    }

    static func makeScrollView() -> NSScrollView {
        let scroll = TextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        // Asking for the layout manager moves the view to TextKit 1. On TextKit 2 it came out narrower
        // than the 7-Zip license's longest lines, and their ends couldn't be reached.
        _ = view.layoutManager
        view.isEditable = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: Space.s, height: Space.s)
        view.textContainer?.lineFragmentPadding = 0
        // Lines keep their length and scroll sideways.
        let unlimited = CGFloat.greatestFiniteMagnitude
        view.isHorizontallyResizable = true
        view.maxSize = NSSize(width: unlimited, height: unlimited)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.size = NSSize(width: unlimited, height: unlimited)
        return scroll
    }

    static func show(_ text: String, in scroll: NSScrollView) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 13 // As SwiftUI sets this font.
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]))
        // Lay out every line now, so the view is as wide as the longest one from the start.
        if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
        view.scroll(.zero)
    }
}
