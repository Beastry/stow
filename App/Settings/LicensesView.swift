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
    var body: some View {
        Form {
            Picker("License", selection: $document) {
                ForEach(Document.allCases) { item in Text(item.title).tag(item) }
            }
            LicenseText(text: document.text)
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

    func makeNSView(context: Context) -> NSScrollView { Self.makeScrollView() }

    func updateNSView(_ scroll: NSScrollView, context: Context) { Self.show(text, in: scroll) }

    static func makeScrollView() -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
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
