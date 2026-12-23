import AppKit
import SwiftUI
import Testing
@testable import Stow

/// The styles every window shares: how a selection looks, and the size of a job's card.
@Suite("Shared styles")
@MainActor
struct SharedStyleTests {
    private func resolved(_ style: some ShapeStyle, active: Bool, _ appearance: NSAppearance.Name) throws -> AccentText.RGB {
        var environment = EnvironmentValues()
        environment.appearsActive = active
        environment.colorScheme = appearance == .darkAqua ? .dark : .light
        let color = try #require(style.resolve(in: environment) as? Color).resolve(in: environment)
        return AccentText.RGB(red: Double(color.red), green: Double(color.green), blue: Double(color.blue))
    }

    /// Finder's own rule: the accent in the window in front, grey in the others.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func aSelectionGoesGreyInAnInactiveWindow(_ appearance: NSAppearance.Name) throws {
        let active = try resolved(SelectionFill(), active: true, appearance)
        let inactive = try resolved(SelectionFill(), active: false, appearance)
        #expect(active.red - active.blue > 0.2)
        #expect(abs(inactive.red - inactive.blue) < 0.03)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua], [true, false])
    func aSelectionsWordsReadOnIt(_ appearance: NSAppearance.Name, active: Bool) throws {
        let contrast = AccentText.contrast(try resolved(SelectionText(), active: active, appearance),
                                           try resolved(SelectionFill(), active: active, appearance))
        #expect(contrast >= 4)
    }

    /// Details and the Tray's list are solid; their secondary words read as well as the files' do.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func secondaryWordsKeepTheWindowsGrey(_ appearance: NSAppearance.Name) throws {
        var expected: CGFloat = 0
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            expected = NSColor.secondaryLabelColor.usingColorSpace(.sRGB)?.alphaComponent ?? 0
        }
        var environment = EnvironmentValues()
        environment.colorScheme = appearance == .darkAqua ? .dark : .light
        let words = SecondaryText().resolve(in: environment).resolve(in: environment)
        #expect(abs(CGFloat(words.opacity) - expected) < 0.01)
        #expect(words.opacity > 0.45)
    }

    /// Sized to fit, as the welcome shows it, the card is as tall as its wrapped words: its last row
    /// used to run out of the bottom.
    @Test func aFailureCardIsAsTallAsItsWords() {
        let failure = Failure(EngineError(.diskFull, "No space left on device"), .extract, name: "Harbor Rebrand Handoff.zip")
        let label = ActivityLabel(phase: .failed(failure), title: failure.title, dismiss: {})
        let fitted = NSHostingView(rootView: label.fixedSize()).fittingSize
        let wrapped = NSHostingView(rootView: label.frame(width: fitted.width).fixedSize(horizontal: false, vertical: true)).fittingSize
        #expect(abs(fitted.height - wrapped.height) < 1)
        #expect(fitted.width < ActivityLabel.failureWidth + 80)
    }
}
