import AppKit
import Testing
@testable import Stow

/// #413: macOS activates Stow for every Finder open. After one that only extracts, Stow's windows
/// go back under what covered them.
struct OpenActivationTests {
    typealias Window = OpenActivation.Window
    typealias Place = OpenActivation.Place

    private func windows(_ numbers: Int...) -> [Window] { numbers.map { Window(number: $0) } }

    @Test func aRaisedWindowGoesBackUnderTheOneThatCoveredIt() {
        // Finder 1, other apps 2 and 3, Stow 10 and 11. macOS raises only the key window, but which
        // one that was doesn't matter.
        let places = OpenActivation.places(for: [10, 11], before: windows(1, 2, 10, 3, 11), present: [1, 2, 3, 10, 11])
        #expect(places == [Place(window: 10, below: 2), Place(window: 11, below: 3)])
    }

    @Test func neighbouringWindowsKeepTheirOrder() {
        // 11 refers to 10, which is already back by then.
        let places = OpenActivation.places(for: [10, 11], before: windows(1, 10, 11), present: [1, 10, 11])
        #expect(places == [Place(window: 10, below: 1), Place(window: 11, below: 10)])
    }

    @Test func windowsInFrontOrOpenedSinceStay() {
        #expect(OpenActivation.places(for: [10], before: windows(10, 1), present: [1, 10]).isEmpty, "It was in front")
        #expect(OpenActivation.places(for: [10, 12], before: windows(1), present: [1, 10, 12]).isEmpty, "Opened since")
    }

    /// A pinned Glance floats: normal windows never covered it, and it never covered them by order.
    @Test func levelsAreSeparate() {
        let floating = Window(number: 20, level: 3), otherFloating = Window(number: 5, level: 3)
        #expect(OpenActivation.places(for: [10, 20], before: [otherFloating, floating] + windows(1, 10), present: [1, 5, 10, 20])
            == [Place(window: 20, below: 5), Place(window: 10, below: 1)])
        #expect(OpenActivation.places(for: [10], before: [otherFloating] + windows(10, 1), present: [1, 5, 10]).isEmpty)
    }

    /// A sheet moves with its window, and a window that closed meanwhile can't be a reference.
    @Test func sheetsAndClosedWindowsAreNotReferences() {
        #expect(OpenActivation.places(for: [10], attached: [99], before: windows(1, 99, 10), present: [1, 10, 99])
            == [Place(window: 10, below: 1)])
        #expect(OpenActivation.places(for: [10], before: windows(1, 2, 10), present: [1, 10])
            == [Place(window: 10, below: 1)])
    }

    @Test func onlyTheActivationMadeForTheOpenCounts() {
        let now = ContinuousClock.now
        #expect(OpenActivation.isRecent(now - .milliseconds(50), now: now))
        #expect(!OpenActivation.isRecent(now - .seconds(3), now: now))
        #expect(!OpenActivation.isRecent(nil, now: now))
    }

    /// #421: the open that starts Stow arrives before AppKit first says Stow is about to be active.
    @Test func anOpenThatStartsStowCountsWithNoDesktopNoted() {
        let activation = OpenActivation()
        activation.install(center: NotificationCenter())
        #expect(activation.isActiveForOpen())
        #expect(activation.isActiveForOpen(now: .now + .seconds(10)), "However long launching takes")
    }

    @Test func onceStowHasStartedOnlyARecentActivationCounts() {
        let center = NotificationCenter(), activation = OpenActivation()
        activation.install(center: center)
        center.post(name: NSApplication.willBecomeActiveNotification, object: nil)
        #expect(activation.isActiveForOpen(), "Just came forward")
        #expect(!activation.isActiveForOpen(now: .now + .seconds(3)), "In use since")
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(!activation.isActiveForOpen(), "Another app is in front")
    }

    @Test func finderGetsItsPlaceBackOnlyWhenNothingOpens() {
        let zip = URL(fileURLWithPath: "/tmp/a/Photos.zip"), dmg = URL(fileURLWithPath: "/tmp/a/Installer.dmg")
        let handoff = URL(string: "stow://handoff/token")!
        let finder = QuickExtraction.Origin(sender: QuickExtraction.finder)
        func onlyExtracts(_ urls: [URL], enabled: Bool = true, isOpen: Bool = false) -> Bool {
            QuickExtraction.onlyExtracts(urls, route: QuickExtraction.route(urls.filter(\.isFileURL), enabled: enabled,
                                                                            origin: finder) { _ in isOpen })
        }
        #expect(onlyExtracts([zip]))
        #expect(!onlyExtracts([zip], enabled: false), "Browsed")
        #expect(!onlyExtracts([zip], isOpen: true), "Its window comes forward")
        #expect(!onlyExtracts([zip, dmg]), "The disk image opens")
        #expect(!onlyExtracts([zip, handoff]))
        #expect(!onlyExtracts([]))
    }
}
