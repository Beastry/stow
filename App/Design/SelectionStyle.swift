import AppKit
import SwiftUI

/// A selected item's fill, the one the system's lists use: a deeper accent that white words read on
/// while the window is active, and a neutral grey once another window is in front. Icons, columns,
/// the draft and an installer's canvas take it, so a selection looks the same in every view.
struct SelectionFill: ShapeStyle {
    nonisolated func resolve(in environment: EnvironmentValues) -> Color {
        Color(nsColor: environment.appearsActive ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor)
    }
}

/// Words and symbols on a `SelectionFill`: white on the accent, the window's own text colour on grey.
struct SelectionText: ShapeStyle {
    var opacity: Double = 1

    nonisolated func resolve(in environment: EnvironmentValues) -> Color {
        Color(nsColor: environment.appearsActive ? .alternateSelectedControlTextColor : .unemphasizedSelectedTextColor)
            .opacity(opacity)
    }
}

extension ShapeStyle where Self == SelectionFill {
    static var selectionFill: SelectionFill { SelectionFill() }
}

extension ShapeStyle where Self == SelectionText {
    static var selectionText: SelectionText { SelectionText() }
}
