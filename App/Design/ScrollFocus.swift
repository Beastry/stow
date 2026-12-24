import AppKit
import SwiftUI

/// Opt-in focus following for scrolling forms. Native SwiftUI controls on macOS can receive
/// keyboard focus without revealing themselves in a ScrollView (including on reverse traversal).
struct ScrollFocusRegion: ViewModifier {
    var margin: CGFloat
    @Namespace private var space
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .coordinateSpace(name: space)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
                .environment(\.scrollFocusContext, ScrollFocusContext(
                    space: space, height: height, margin: margin, proxy: proxy))
                .keepsTabOrderWhileScrolling()
        }
    }
}

private struct ScrollFocusContext {
    let space: Namespace.ID
    let height: CGFloat
    let margin: CGFloat
    let proxy: ScrollViewProxy
}

private struct ScrollFocusContextKey: EnvironmentKey {
    static let defaultValue: ScrollFocusContext? = nil
}

private extension EnvironmentValues {
    var scrollFocusContext: ScrollFocusContext? {
        get { self[ScrollFocusContextKey.self] }
        set { self[ScrollFocusContextKey.self] = newValue }
    }
}

extension View {
    /// Apply to a ScrollView. The margin keeps focused controls out of its fading edges.
    func followsKeyboardFocus(margin: CGFloat) -> some View {
        modifier(ScrollFocusRegion(margin: margin))
    }

    /// For a scrolling area with controls that stay put around it. Tab goes by where controls are on
    /// screen, so rows below the fold took turns with the buttons under the list, and Tab jumped
    /// back and forth between them. As one section, Tab goes through all of them before it goes on.
    /// `followsKeyboardFocus` includes it.
    func keepsTabOrderWhileScrolling() -> some View { focusSection() }

    /// For controls that do not already own a FocusState or use our custom focus ring.
    func revealsKeyboardFocus() -> some View { modifier(RevealKeyboardFocus()) }

    /// Reuse an existing focus binding; do not attach competing FocusState bindings to a field.
    func revealsKeyboardFocus(_ focused: Bool) -> some View {
        background(alignment: .top) { ScrollFocusTarget(focused: focused) }
    }
}

private struct RevealKeyboardFocus: ViewModifier {
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.focused($focused).revealsKeyboardFocus(focused)
    }
}

private struct ScrollFocusTarget: View {
    let focused: Bool
    @Environment(\.scrollFocusContext) private var context
    @State private var id = UUID()
    @State private var frame = CGRect.zero

    var body: some View {
        if let context {
            GeometryReader { geometry in
                // An expanded disclosure includes its children. Reveal its heading, not the
                // middle of the entire expanded form, when the disclosure itself has focus.
                Color.clear
                    .frame(height: min(geometry.size.height, 32))
                    .id(id)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(context.space)) }) { frame = $0 }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: focused) { _, focused in
                guard focused, context.height > 0, frame.height > 0,
                      frame.minY < context.margin || frame.maxY > context.height - context.margin else { return }
                // Keyboard navigation is immediate, even when the surrounding disclosure animates.
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { context.proxy.scrollTo(id, anchor: .center) }
            }
        }
    }
}

/// Keeps whatever has the keyboard in the window clear of the edges of the area it scrolls in. macOS
/// scrolls a form to a control well below its edge, but counts one just past the edge as on show:
/// Tab went to New Preset… in Settings › Packing while nobody could see it. For a window of system
/// forms, whose controls need nothing of their own for it; elsewhere, use `followsKeyboardFocus`.
struct FocusedControlRevealer: NSViewRepresentable {
    func makeNSView(context: Context) -> Watcher { Watcher() }
    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        static let margin: CGFloat = 20
        private var responder: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            responder = window?.observe(\.firstResponder) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.focusMoved() }
            }
        }

        private func focusMoved() {
            // What a click reaches is on show, and mustn't move under the pointer.
            switch NSApp.currentEvent?.type {
            case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp: return
            default: break
            }
            // After macOS's own scrolling.
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window, let control = Self.control(focusedIn: window) else { return }
                control.scrollToVisible(control.bounds.insetBy(dx: 0, dy: -Self.margin))
            }
        }

        /// The view to bring into its scrolling area: a field rather than its editor, and a list's own
        /// scroll view rather than its rows. Nil when that is taller than what can show at once.
        private static func control(focusedIn window: NSWindow) -> NSView? {
            guard var view = window.firstResponder as? NSView else { return nil }
            if let editor = view as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView { view = field }
            if let own = view.enclosingScrollView, own.documentView === view { view = own }
            guard let area = view.superview?.enclosingScrollView,
                  view.bounds.height + 2 * margin <= area.contentView.bounds.height else { return nil }
            return view
        }
    }
}
