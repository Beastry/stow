import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Stow

/// Settings pages with what older versions, other Macs, System Settings or a long list leave in them.
@Suite("Settings pages")
@MainActor
struct SettingsFaultTests {
    /// The page beside the sidebar in the smallest Settings window.
    private static let page = CGSize(width: SettingsLayout.width - SettingsLayout.sidebarWidth, height: SettingsLayout.minHeight)

    /// SwiftUI draws the menus itself, so what they show is only in the picture.
    private func picture(of window: NSWindow) throws -> Data {
        let view = try #require(window.contentView), image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return try #require(image.tiffRepresentation)
    }

    /// Settings came over from a Mac with more cores, where 64 was the number chosen.
    @Test func aThreadLimitAboveThisMacsCoresShowsAsAllOfThem() async throws {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        func packing(_ threads: Int) async throws -> Data {
            let settings = TestSettings(["PackCPUCores": threads])
            defer { settings.close() }
            let window = HostedWindow(PackingSettingsView().environment(AppState()), size: CGSize(width: Self.page.width, height: 1200))
            defer { window.close() }
            try await window.settle()
            #expect(PackPreferences.threads == min(threads, cores))
            return try picture(of: window.window)
        }
        let most = try await packing(cores)
        #expect(try await packing(1) != most)
        #expect(try await packing(64) == most)
    }

    /// The page's footer names System Settings as the other place to choose, so what's chosen there shows.
    @Test func aLanguageChosenInSystemSettingsShowsInThePicker() async throws {
        let name = "SettingsFaultTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        func section() async throws -> HostedWindow {
            let window = HostedWindow(Form { AppLanguageSection(store: store, domain: name) }.formStyle(.grouped), size: Self.page)
            try await window.settle()
            return window
        }
        let window = try await section()
        defer { window.close() }
        let before = try picture(of: window.window)
        let chosen = AppLanguage.running == .english ? ["zh-Hans-US", "en-US"] : ["en-US", "zh-Hans-US"]
        store.set(chosen, forKey: AppLanguage.key)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await window.settle()
        let opened = try await section()
        defer { opened.close() }
        let after = try picture(of: window.window)
        #expect(after != before)
        #expect(try after == picture(of: opened.window))
        // Shown, not chosen again: System Settings' own list stays.
        #expect(store.persistentDomain(forName: name)?[AppLanguage.key] as? [String] == chosen)
    }

    /// Sparkle's own window for an update can turn on installing them automatically.
    @Test func whatTheUpdateWindowChangedShows() async throws {
        let updater = AppUpdater.shared
        let settings = TestSettings([SettingsKeys.updatesAutomaticallyCheck: true, SettingsKeys.updatesAutomaticallyDownload: false])
        defer { settings.close(); updater.reload() }
        updater.reload()
        settings.set(true, for: SettingsKeys.updatesAutomaticallyDownload)
        let window = HostedWindow(Form { UpdateSettingsSection(updater: updater) }.formStyle(.grouped), size: Self.page)
        defer { window.close() }
        try await window.settle()
        #expect(updater.automaticallyDownloads)
        settings.set(false, for: SettingsKeys.updatesAutomaticallyDownload)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window.window)
        try await window.settle()
        #expect(!updater.automaticallyDownloads)
    }

    // MARK: File Types

    private final class Registry: DefaultAppRegistry {
        static let stow = URL(filePath: "/Applications/Stow.app")
        func defaultApp(for type: UTType) -> URL? { Self.stow }
        func setDefaultApp(_ app: URL, for type: UTType) async throws {}
        func app(withBundleIdentifier identifier: String) -> URL? { nil }
        func bundleIdentifier(of app: URL) -> String? { "app.stow.Stow" }
    }

    /// Every type is switched back to an app that's been deleted. With a line for each, the list had no
    /// height left and the buttons were below the window.
    @Test func aLongReportLeavesTheListAndTheButtonsInTheWindow() async throws {
        let name = "SettingsFaultTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        store.set(Dictionary(uniqueKeysWithValues: ArchiveTypes.all.enumerated().map { ($1.id, $0 < 5 ? "com.aone.keka" : "cx.c3.theunarchiver") }),
                  forKey: "PreviousDefaultApps")
        let model = Associations(registry: Registry(), stow: Registry.stow, stowIdentifier: "app.stow.Stow", defaults: store)
        model.selection = Set(ArchiveTypes.all.map(\.id))
        let window = HostedWindow(AssociationsView(model: model, showsTitle: false), size: Self.page)
        defer { window.close() }
        try await window.settle()
        await model.restorePrevious()
        try await window.settle()
        let report = try #require(model.report)
        #expect(report.failed.count == ArchiveTypes.all.count)
        func list(in view: NSView?) -> NSScrollView? {
            view as? NSScrollView ?? view?.subviews.lazy.compactMap { list(in: $0) }.first
        }
        let list = try #require(list(in: window.window.contentView))
        #expect(list.frame.height > Self.page.height / 3)
        #expect(report.failures.count == 2)
        #expect(report.failures.allSatisfy { $0.reason.contains("isn’t installed") })
    }

    // MARK: Clean Up

    /// An archive opened from inside another is read from the preview cache for as long as it's on show.
    @Test func cleaningUpKeepsAnArchiveThatsOpenInsideAnother() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let inner = folder.url.appending(path: "inner.zip"), outer = folder.url.appending(path: "Harbor.zip")
        try ZipFixture(entries: [.file("deep.txt", "deep")]).write(to: inner)
        try ZipFixture(entries: [.init(name: "inner.zip", data: try Data(contentsOf: inner), mode: 0o100644), .file("c.txt", "c")]).write(to: outer)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(outer), url: outer))
        defer { model.isClosed = true }
        let cache = model.previews.cache
        let other = try await model.previews.file(for: try #require(model.archive.entry(at: "c.txt")), in: model.archive)
        model.openInside(try #require(model.archive.entry(at: "inner.zip")))
        let deadline = ContinuousClock.now + .seconds(15)
        while model.levels.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.levels.count == 2)

        cache.removeAll()
        #expect(!FileManager.default.fileExists(atPath: other.path))
        #expect(FileManager.default.fileExists(atPath: model.archive.source?.url.path ?? ""))
        let deep = try await model.previews.file(for: try #require(model.archive.entry(at: "deep.txt")), in: model.archive)
        #expect(try String(contentsOf: deep, encoding: .utf8) == "deep")
    }
}
