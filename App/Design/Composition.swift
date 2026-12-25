import AppKit

/// An input method (Pinyin, Kana…) composes a word in the field before it's typed. Return and Esc are its
/// keys until it's done. The field shows the word meanwhile, but what SwiftUI has for the field doesn't.
enum Composition {
    /// Takes the word as it stands. For whatever reads the fields after a click, which doesn't end the word:
    /// an archive was locked with less than the password on screen.
    /// Not before something that puts another text in the field: the word would stay on screen instead of it.
    static func finish(where matches: (NSTextView) -> Bool = { _ in true }) {
        for editor in editors where matches(editor) {
            editor.unmarkText()
            editor.inputContext?.discardMarkedText()
        }
    }

    /// Whatever a word is being composed in now.
    static var editors: [NSTextView] {
        NSApp.windows.compactMap { $0.firstResponder as? NSTextView }.filter { $0.hasMarkedText() }
    }
}
