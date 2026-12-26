import AppKit
import SwiftUI
import Testing
@testable import Stow

/// Glance's bottom row while a step shows: at its usual and its smallest width, everything in it
/// stays inside the window. A row that's too wide says so by asking for more than it's offered; the
/// window then cut off Close on one side and Extract All on the other for the whole extraction.
@MainActor
@Suite("Glance's bottom row")
struct GlanceBarTests {
    nonisolated private static let widths = [GlancePlacement.defaultSize.width, GlancePlacement.minimumSize.width]

    /// The width the row takes when it's offered `width`.
    private func rowWidth(_ activity: BrowserModel.Activity?, offered width: CGFloat) -> CGFloat {
        let model = BrowserModel(archive: SampleArchive.make())
        model.showActivityForDemo(activity)
        let row = GlanceBar(model: model, glance: GlanceController(), arrival: ArchiveArrival(afterWait: false))
        return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 300)).width
    }

    @Test(arguments: widths) func anExtractionsProgressFits(width: CGFloat) {
        for fraction in [0, 0.2, 1] {
            #expect(rowWidth(.init(step: .extract, itemCount: 20_000, phase: .running(fraction)), offered: width) <= width)
        }
    }

    @Test(arguments: widths) func aLongNameIsShortened(width: CGFloat) {
        let install = BrowserModel.Activity(step: .moveToApplications, itemCount: 1, phase: .running(0.4),
                                            name: "An App With a Rather Long Name for Its Own Good")
        #expect(rowWidth(install, offered: width) <= width)
    }

    @Test(arguments: widths) func aResultWithShowInFinderFits(width: CGFloat) {
        let done = BrowserModel.Activity(step: .extract, itemCount: 20_000, phase: .done,
                                         placed: [URL(filePath: "/Users/Shared/Downloads From Everyone/many")])
        #expect(rowWidth(done, offered: width) <= width)
    }

    @Test(arguments: widths) func aFailureFits(width: CGFloat) {
        let failed = BrowserModel.Activity(step: .extract, itemCount: 1,
                                           phase: .failed(Failure(EngineError(.diskFull, "No space left"), .extract, name: "many.zip")))
        #expect(rowWidth(failed, offered: width) <= width)
    }

    @Test(arguments: widths) func theRowAtRestFits(width: CGFloat) {
        #expect(rowWidth(nil, offered: width) <= width)
    }
}
