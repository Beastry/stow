import AppKit
import Testing
import UniformTypeIdentifiers
@testable import Stow

/// What a resident Stow lets go once windows close or it goes idle (#441).
@Suite("Resident memory", .serialized)
@MainActor
struct ResidentMemoryTests {
    @Test func sceneWindowsAreRecognisedByTheirIdentifier() {
        func window(_ identifier: String) -> NSWindow {
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
            window.identifier = NSUserInterfaceItemIdentifier(identifier)
            return window
        }
        #expect(ClosedWindows.scene(of: window("welcome-AppWindow-1")) == "welcome")
        #expect(ClosedWindows.scene(of: window("welcome")) == "welcome")
        #expect(ClosedWindows.scene(of: window(ApplicationLifecycle.settingsWindow)) == ApplicationLifecycle.settingsWindow)
        // Windows with toolbar items let go of their models instead; AppKit-owned windows (Glance,
        // other archives' Browsers) of everything.
        #expect(ClosedWindows.scene(of: window("main-AppWindow-1")) == nil)
        #expect(ClosedWindows.scene(of: window("creation")) == nil)
        #expect(ClosedWindows.scene(of: window("glance")) == nil)
        #expect(ClosedWindows.scene(of: window("archive-\(UUID().uuidString)")) == nil)
        #expect(ClosedWindows.scene(of: window("welcomer")) == nil)
    }

    @Test func aClosedSceneWindowLetsGoAndGetsItsContentBackBeforeItOpens() async throws {
        let closed = ClosedWindows.shared
        closed.install()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("onboarding")
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        window.close()
        #expect(!closed.isReleased("onboarding"))
        try await Task.sleep(for: ClosedWindows.delay + .milliseconds(300))
        #expect(closed.isReleased("onboarding"))
        // Stow's own opens restore it by the id they open (`ApplicationLifecycle.presenting`).
        closed.restore(try #require(ClosedWindows.scene(named: "onboarding")))
        #expect(!closed.isReleased("onboarding"))
    }

    @Test func aWindowShownAgainBeforeTheDelayKeepsItsContent() async throws {
        let closed = ClosedWindows.shared
        closed.install()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("welcome")
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        window.close()
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: ClosedWindows.delay + .milliseconds(300))
        #expect(!closed.isReleased("welcome"))
    }

    @Test func clearingIconsKeepsTheOnesThatStandInForTheSystems() throws {
        let type = UTType(exportedAs: "app.stow.tests.resident-icon")
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        let stand = try #require(context?.makeImage())
        NativeIcon.fixed[type.identifier] = stand
        defer { NativeIcon.fixed[type.identifier] = nil }
        _ = NativeIcon.bitmap(for: .plainText)
        #expect(NativeIcon.bitmaps[UTType.plainText.identifier] != nil)
        NativeIcon.clearCache()
        // The cache itself, not the next bitmap: AppKit may hand out the same image again.
        #expect(NativeIcon.bitmaps.isEmpty)
        #expect(NativeIcon.bitmap(for: type) === stand)
    }

    @Test func theEngineComesBackAfterAnIdleRelease() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "idle.zip")
        try ZipFixture(entries: [.file("a.txt", "one")]).write(to: zip)
        #expect(try await ArchiveEngine.shared.list(zip).entries.map(\.path) == ["a.txt"])
        ArchiveEngine.shared.releaseIdleConnection()
        #expect(try await ArchiveEngine.shared.list(zip).entries.map(\.path) == ["a.txt"])
    }
}
