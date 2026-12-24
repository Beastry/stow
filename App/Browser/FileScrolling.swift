import AppKit
import SwiftUI

/// Page Up, Page Down, Home and End in icons and columns, as in Finder and in the list's own table:
/// they move what's on show and leave the selection where it is.
final class FileScroller {
    enum Step { case pageUp, pageDown, top, bottom }

    /// A view inside each scrolling area, by the folder it shows ("" for icons).
    private var areas: [String: Weak] = [:]

    private struct Weak { weak var view: NSView? }

    fileprivate func register(_ view: NSView, for area: String) {
        areas = areas.filter { $0.value.view != nil }
        areas[area] = Weak(view: view)
    }

    func scroll(_ step: Step, in area: String = "") {
        guard let scroll = areas[area]?.view?.enclosingScrollView, let document = scroll.documentView else { return }
        let clip = scroll.contentView
        // The path and the floating buttons cover the insets, so a page is what shows between them.
        let insets = scroll.contentInsets
        let page = max(40, clip.bounds.height - insets.top - insets.bottom - 40)
        let top = -insets.top
        let bottom = max(top, document.frame.height + insets.bottom - clip.bounds.height)
        let y: CGFloat = switch step {
        case .pageUp: clip.bounds.minY - page
        case .pageDown: clip.bounds.minY + page
        case .top: top
        case .bottom: bottom
        }
        // Keyboard-driven: at once.
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(y, top), bottom)))
        scroll.reflectScrolledClipView(clip)
    }
}

extension View {
    /// Goes on the content of a vertical `ScrollView` that `scrollKeys` moves.
    func scrolls(with scroller: FileScroller, area: String = "") -> some View {
        background { ScrollArea(scroller: scroller, area: area).accessibilityHidden(true) }
    }

    /// `area` says which scrolling area has the keyboard when the key goes down.
    func scrollKeys(_ scroller: FileScroller, area: @escaping () -> String = { "" }) -> some View {
        onKeyPress(keys: [.pageUp, .pageDown, .home, .end], phases: [.down, .repeat]) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
            let step: FileScroller.Step = switch press.key {
            case .pageUp: .pageUp
            case .pageDown: .pageDown
            case .home: .top
            default: .bottom
            }
            scroller.scroll(step, in: area())
            return .handled
        }
    }
}

private struct ScrollArea: NSViewRepresentable {
    let scroller: FileScroller
    let area: String

    func makeNSView(context: Context) -> NSView { PassThrough() }
    func updateNSView(_ view: NSView, context: Context) { scroller.register(view, for: area) }

    private final class PassThrough: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
