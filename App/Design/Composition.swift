import AppKit

/// An input method (Pinyin, Kana…) composes a word in the field before it's typed. Return and Esc are its
/// keys until it's done. The field shows the word meanwhile, but what SwiftUI has for the field doesn't.
enum Composition {
    /// Takes the word as it stands. For whatever reads the fields after a click, which doesn't end the word:
    /// an archive was locked with less than the password on screen.
    /// Not before something that puts another text in the field: the word would stay on screen instead of it.
    static func finish() {
        for window in NSApp.windows {
            guard let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() else { continue }
            editor.unmarkText()
            editor.inputContext?.discardMarkedText()
        }
    }
}
