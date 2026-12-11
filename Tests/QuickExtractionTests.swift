import Foundation
import Testing
@testable import Stow

/// #328: Settings › Extraction › Double-click in Finder extracts.
struct QuickExtractionTests {
    let zip = URL(fileURLWithPath: "/tmp/a/Photos.zip")
    let rar = URL(fileURLWithPath: "/tmp/a/Old.rar")
    let dmg = URL(fileURLWithPath: "/tmp/a/Installer.dmg")
    let iso = URL(fileURLWithPath: "/tmp/a/Disc.iso")
    let pkg = URL(fileURLWithPath: "/tmp/a/Setup.pkg")
    let exe = URL(fileURLWithPath: "/tmp/a/Tool.exe")
    let finder = QuickExtraction.Origin(sender: QuickExtraction.finder)

    @Test func offByDefaultAndReset() throws {
        #expect(!Preferences.defaults.quickExtractOnOpen)
        let name = "quick-extract-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        #expect(!Preferences.values(in: store).quickExtractOnOpen)
        store.set(true, forKey: Preferences.Key.quickExtractOnOpen)
        #expect(Preferences.values(in: store).quickExtractOnOpen)
        #expect(SettingsKeys.resettableEntries(for: .extraction).map(\.key).contains(Preferences.Key.quickExtractOnOpen))
        SettingsKeys.reset(in: store)
        #expect(!Preferences.values(in: store).quickExtractOnOpen)
    }

    @Test func finderOpensExtractWhenOn() {
        let route = QuickExtraction.route([zip, rar], enabled: true, origin: finder) { _ in false }
        #expect(route.extract == [zip, rar])
        #expect(route.open.isEmpty)
    }

    @Test func offOrUnknownOriginOpensAsBefore() {
        #expect(QuickExtraction.route([zip], enabled: false, origin: finder) { _ in false }.open == [zip])
        #expect(QuickExtraction.route([zip], enabled: true, origin: nil) { _ in false }.open == [zip])
        #expect(QuickExtraction.route([zip], enabled: true, origin: .init(sender: nil)) { _ in false }.open == [zip])
    }

    /// Quick Look's Open in Stow, the Dock, other apps and `open` all browse: the file may sit in
    /// another app's container. A process that only names itself by PID counts as unknown.
    @Test(arguments: ["app.stow.Stow.QuickLook", "com.apple.quicklook.QuickLookUIService", "com.apple.dock",
                      "com.apple.mail", "com.tencent.xinWeChat", "com.apple.Safari", "pid 4242", "com.apple.finder.extra"])
    func otherSendersBrowse(sender: String) {
        let route = QuickExtraction.route([zip], enabled: true, origin: .init(sender: sender)) { _ in false }
        #expect(route.extract.isEmpty && route.open == [zip])
    }

    @Test func shiftTogglesOnlyEligibleFinderDocuments() {
        let origin = QuickExtraction.Origin(sender: QuickExtraction.finder, shiftHeld: true)
        #expect(QuickExtraction.route([zip], enabled: true, origin: origin) { _ in false }.open == [zip])
        let route = QuickExtraction.route([zip, rar, dmg, pkg], enabled: false, origin: origin) { $0 == rar }
        #expect(route.extract == [zip])
        #expect(route.open == [rar, dmg, pkg])
        for sender in [nil, "com.apple.dock", "pid 123"] {
            let unknown = QuickExtraction.Origin(sender: sender, shiftHeld: true)
            #expect(QuickExtraction.route([zip], enabled: false, origin: unknown) { _ in false }.extract.isEmpty)
        }
    }

    /// #372: Finder's open arrives 0.6–1 s after its click, often after a quick Shift is up. A
    /// modifier let go after (or just before) the click, with nothing down and no key typed since,
    /// counts.
    @Test func shiftLetGoAfterTheClickCounts() {
        typealias Input = QuickExtraction.Input
        // Still down: counts, whatever came before.
        #expect(QuickExtraction.shiftHeld(Input(shift: true, modifier: true, sinceClick: 30, sinceModifierChange: 31, sinceKeyDown: 0.1)))
        // Measured quick Shift-click: let go 0.5 s after the click, open 1.8 s after it.
        #expect(QuickExtraction.shiftHeld(Input(sinceClick: 1.8, sinceModifierChange: 1.3, sinceKeyDown: 5.3)))
        // Let go together with the click, a few milliseconds before the button went down.
        #expect(QuickExtraction.shiftHeld(Input(sinceClick: 0.75, sinceModifierChange: 0.754, sinceKeyDown: 5.25)))
        #expect(!QuickExtraction.shiftHeld(Input(sinceClick: 0.75, sinceModifierChange: 0.75 + QuickExtraction.clickLead + 0.01, sinceKeyDown: 5.25)))
        // A plain click: the last modifier change came before it.
        #expect(!QuickExtraction.shiftHeld(Input(sinceClick: 0.7, sinceModifierChange: 3.2, sinceKeyDown: 9)))
        // Command-Down, then Command let go: a key was typed after the last click.
        #expect(!QuickExtraction.shiftHeld(Input(sinceClick: 40, sinceModifierChange: 0.2, sinceKeyDown: 0.4)))
        #expect(!QuickExtraction.shiftHeld(Input(sinceClick: 1, sinceModifierChange: 0.2, sinceKeyDown: 0.5)))
        // Another modifier is still down: the last change may have been pressing it.
        #expect(!QuickExtraction.shiftHeld(Input(modifier: true, sinceClick: 1, sinceModifierChange: 0.2, sinceKeyDown: 9)))
        // The click is too long ago to be this open's.
        #expect(!QuickExtraction.shiftHeld(Input(sinceClick: QuickExtraction.clickWindow + 1, sinceModifierChange: 1, sinceKeyDown: 60)))
        #expect(QuickExtraction.shiftHeld(Input(sinceClick: QuickExtraction.clickWindow, sinceModifierChange: 1, sinceKeyDown: 60)))
    }

    /// Disk images, installer packages and files Stow doesn't list as archives open; the rest of
    /// the same double-click still extracts, in order.
    @Test func exceptionsOpenAndTheRestExtract() {
        let route = QuickExtraction.route([dmg, zip, iso, pkg, exe, rar], enabled: true, origin: finder) { _ in false }
        #expect(route.extract == [zip, rar])
        #expect(route.open == [dmg, iso, pkg, exe])
        for url in ["a.wim", "a.vhd"].map({ URL(fileURLWithPath: "/tmp/\($0)") }) { #expect(!QuickExtraction.extracts(url)) }
        for url in ["a.7z", "a.tar.gz", "a.tgz", "a.cbz", "a.001", "a.xar", "a.jar"].map({ URL(fileURLWithPath: "/tmp/\($0)") }) {
            #expect(QuickExtraction.extracts(url))
        }
        #expect(!QuickExtraction.extracts(URL(string: "https://example.com/a.zip")!))
    }

    @Test func anOpenArchiveComesForwardInstead() {
        let route = QuickExtraction.route([zip, rar], enabled: true, origin: finder) { $0 == zip }
        #expect(route.extract == [rar])
        #expect(route.open == [zip])
    }

    @Test func neverAsksAfterwards() {
        #expect(QuickExtraction.afterwards(.keep) == .keep)
        #expect(QuickExtraction.afterwards(.ask) == .keep)
        #expect(QuickExtraction.afterwards(.trash) == .trash)
    }
}
