import AppKit
import Testing
@testable import Stow

@MainActor
@Suite("Recent archives")
struct RecentArchivesTests {
    /// A scratch folder of empty "archives" and a private defaults domain.
    private final class Scratch {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RecentArchivesTests-\(UUID().uuidString)")
        let suite = "RecentArchivesTests.\(UUID().uuidString)"
        let defaults: UserDefaults

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defaults = try #require(UserDefaults(suiteName: suite))
        }

        func file(_ name: String) throws -> URL {
            let url = folder.appending(path: name)
            try Data("PK".utf8).write(to: url)
            return url
        }

        deinit {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
    }

    @Test(arguments: ["demo", "test-environment", "test-class"])
    func applicationTestAndDemoHistoryNeverTouchesPersistentEntries(_ mode: String) throws {
        let scratch = try Scratch()
        let ordinary = RecentArchives(defaults: scratch.defaults)
        ordinary.add(try scratch.file("user.zip"))
        let before = scratch.defaults.data(forKey: RecentArchives.key)
        if mode == "demo" { scratch.defaults.set("open", forKey: "StowScene") }
        let history = RecentArchives.forApplication(defaults: scratch.defaults,
            environment: mode == "test-environment" ? ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"] : [:],
            testCaseClassPresent: mode == "test-class")
        #expect(history.entries.isEmpty)
        // Enough test opens to have evicted a real entry if the standard persistence path leaked.
        for index in 0...RecentArchives.limit { history.add(try scratch.file("test-\(index).zip")) }
        history.clear()
        #expect(scratch.defaults.data(forKey: RecentArchives.key) == before)
        #expect(RecentArchives(defaults: scratch.defaults).entries.map(\.name) == ["user.zip"])
    }

    @Test func ordinaryApplicationHistoryStillPersists() throws {
        let scratch = try Scratch()
        let history = RecentArchives.forApplication(defaults: scratch.defaults, environment: [:], testCaseClassPresent: false)
        history.add(try scratch.file("ordinary.zip"))
        let restored = RecentArchives.forApplication(defaults: scratch.defaults, environment: [:], testCaseClassPresent: false)
        #expect(restored.entries.map(\.name) == ["ordinary.zip"])
    }

    /// Opened from its Quick Look preview, Stow may only read an archive, and macOS makes no bookmark for more.
    /// The one from an earlier open is worth more, as long as it still leads there. A file that's gone stands in
    /// for the refusal.
    @Test func anEarlierBookmarkOutlivesOneThatCannotBeMade() throws {
        let scratch = try Scratch(), url = try scratch.file("known.zip")
        var leads = url
        let history = RecentArchives(defaults: scratch.defaults, resolving: { _, _ in (leads, false) })
        history.add(url)
        let first = try #require(history.entries.first?.bookmark)
        try FileManager.default.removeItem(at: url)
        history.add(url)
        #expect(history.entries.map(\.bookmark) == [first])
        leads = url.deletingLastPathComponent().appending(path: "other.zip")
        history.add(url)
        #expect(history.entries.map(\.bookmark) == [nil])
    }

    @Test func appStateInTheTestHostDoesNotWriteTheUserHistory() throws {
        let before = UserDefaults.standard.data(forKey: RecentArchives.key)
        let app = AppState()
        #expect(app.recents.entries.isEmpty)
        app.recents.add(URL(filePath: "/tmp/Stow-test-history-\(UUID().uuidString).zip"))
        #expect(app.recents.entries.count == 1)
        app.recents.clear()
        #expect(UserDefaults.standard.data(forKey: RecentArchives.key) == before)
    }

    @Test func addsNewestFirst() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for (offset, name) in ["a.zip", "b.7z", "c.tar.xz"].enumerated() {
            recents.add(try scratch.file(name), at: start.addingTimeInterval(Double(offset) * 60))
        }
        #expect(recents.visible.map(\.name) == ["c.tar.xz", "b.7z", "a.zip"])
        #expect(recents.visible.first?.openedAt == start.addingTimeInterval(120))
        #expect(recents.visible.first?.folder.lastPathComponent == scratch.folder.lastPathComponent)
    }

    @Test func reopeningMovesToTopWithoutDuplicates() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        let a = try scratch.file("a.zip")
        recents.add(a)
        recents.add(try scratch.file("b.zip"))
        // The same file spelled differently (/var vs /private/var, a `..` detour) is still one entry.
        let detour = scratch.folder.appending(path: "x/../a.zip")
        recents.add(detour)
        recents.add(URL(filePath: a.path.replacingOccurrences(of: "/private/var/", with: "/var/")))
        #expect(recents.visible.map(\.name) == ["a.zip", "b.zip"])
    }

    @Test func keepsTheLimit() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        for index in 0..<(RecentArchives.limit + 3) {
            recents.add(try scratch.file("archive \(index).zip"))
        }
        #expect(recents.entries.count == RecentArchives.limit)
        #expect(recents.visible.first?.name == "archive \(RecentArchives.limit + 2).zip")
        #expect(!recents.visible.contains { $0.name == "archive 0.zip" })
    }

    @Test func persistsAcrossLaunches() throws {
        let scratch = try Scratch()
        let first = RecentArchives(defaults: scratch.defaults)
        first.add(try scratch.file("a.zip"))
        first.add(try scratch.file("b.zip"))
        let second = RecentArchives(defaults: scratch.defaults)
        #expect(second.visible.map(\.name) == ["b.zip", "a.zip"])
        #expect(second.visible.allSatisfy { $0.bookmark != nil })
    }

    @Test func hidesMissingFiles() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        let gone = try scratch.file("gone.zip")
        recents.add(gone)
        recents.add(try scratch.file("kept.zip"))
        try FileManager.default.removeItem(at: gone)
        recents.refresh()
        #expect(recents.visible.map(\.name) == ["kept.zip"])
        // Hidden, not forgotten: a file on a drive that comes back shows up again.
        #expect(recents.entries.count == 2)
        let entry = try #require(recents.entries.first { $0.name == "gone.zip" })
        #expect(recents.url(for: entry) == nil)
        // And a new launch doesn't show it either.
        #expect(RecentArchives(defaults: scratch.defaults).visible.map(\.name) == ["kept.zip"])
    }

    @Test func followsMovedFiles() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        let original = try scratch.file("before.zip")
        recents.add(original)
        let moved = scratch.folder.appending(path: "after.zip")
        try FileManager.default.moveItem(at: original, to: moved)
        recents.refresh()
        #expect(recents.visible.map(\.name) == ["after.zip"])
        let entry = try #require(recents.visible.first)
        #expect(recents.url(for: entry).map(RecentArchives.key(for:)) == RecentArchives.key(for: moved))
    }

    @Test func clearEmptiesTheList() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        recents.add(try scratch.file("a.zip"))
        recents.add(try scratch.file("b.zip"))
        recents.clear()
        #expect(recents.visible.isEmpty)
        #expect(scratch.defaults.object(forKey: RecentArchives.key) == nil)
        #expect(RecentArchives(defaults: scratch.defaults).visible.isEmpty)
    }

    @Test func removesOne() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        recents.add(try scratch.file("a.zip"))
        recents.add(try scratch.file("b.zip"))
        recents.remove(try #require(recents.visible.first))
        #expect(RecentArchives(defaults: scratch.defaults).visible.map(\.name) == ["a.zip"])
    }

    @Test func previewIsNeitherSavedNorChecked() throws {
        let scratch = try Scratch()
        let recents = RecentArchives(defaults: scratch.defaults)
        recents.preview([("/Volumes/Nowhere/Old Backup.rar", .now)])
        recents.refresh()
        #expect(recents.visible.map(\.name) == ["Old Backup.rar"])
        #expect(scratch.defaults.object(forKey: RecentArchives.key) == nil)
    }

    @Test func menuTitlesSayTheFolderOnlyForTwins() {
        func entry(_ path: String) -> RecentArchives.Entry { .init(path: path, openedAt: .now) }
        let entries = [entry("/a/Downloads/Brand Kit.zip"), entry("/a/Desktop/Brand Kit.zip"), entry("/a/Desktop/Fonts.zip")]
        #expect(entries.map { OpenRecentMenu.title(for: $0, among: entries) }
                == ["Brand Kit.zip — Downloads", "Brand Kit.zip — Desktop", "Fonts.zip"])
    }

    @Test func twinsInFoldersWithOneNameSayAllOfWhereTheyAre() {
        func entry(_ path: String) -> RecentArchives.Entry { .init(path: path, openedAt: .now) }
        let entries = [entry("/a/Harbor/Release/Site.zip"), entry("/a/Orchard/Release/Site.zip"), entry("/a/Desktop/Site.zip")]
        #expect(entries.map { OpenRecentMenu.title(for: $0, among: entries) }
                == ["Site.zip — /a/Harbor/Release", "Site.zip — /a/Orchard/Release", "Site.zip — Desktop"])
    }

    /// An archive on a disk image that was ejected: macOS would mount the image again only to list it.
    @Test func onlyOpeningConnectsADiskAgain() throws {
        let scratch = try Scratch()
        let file = try scratch.file("a.zip")
        RecentArchives(defaults: scratch.defaults).add(file)
        var asked: [URL.BookmarkResolutionOptions] = []
        let recents = RecentArchives(defaults: scratch.defaults) { _, options in
            asked.append(options)
            return (file, false)
        }
        recents.refresh()
        #expect(asked.count == 2 && asked.allSatisfy { $0.contains(.withoutMounting) })
        asked = []
        let entry = try #require(recents.visible.first)
        #expect(recents.url(for: entry) == file)
        #expect(asked.count == 1 && asked.allSatisfy { !$0.contains(.withoutMounting) })
    }

    /// Every archive that was opened asked where a kept edit's archive is, and brought its disk image back.
    @Test func onlyOpeningConnectsTheDiskOfAKeptEdit() {
        let place = URL(filePath: "/Volumes/Harbor/a.zip")
        let record = WorkingCopyRecord(archivePath: place.path, archiveBookmark: Data("a".utf8), entryPath: "a.txt",
                                       documentName: "a.txt", permissions: 0o644, settled: "")
        var asked: [URL.BookmarkResolutionOptions] = []
        func resolve(mounting: Bool) -> URL? {
            asked = []
            return WorkingCopies.resolve(record, mounting: mounting) { _, options in
                asked.append(options)
                guard !options.contains(.withoutMounting) else { throw CocoaError(.fileNoSuchFile) }
                return (place, false)
            }
        }
        #expect(resolve(mounting: false) == nil)
        #expect(asked.count == 2 && asked.allSatisfy { $0.contains(.withoutMounting) })
        #expect(resolve(mounting: true) == place && asked.count == 1)
    }

    /// Open Recent kept the old name of an archive renamed in Finder or in Stow while its window was all there was.
    @Test func openRecentHasTheNewNameOfAnOpenArchive() async throws {
        let scratch = try Scratch()
        let app = AppState()
        app.presentsArchiveWindows = false
        app.glance.presentsWindow = false
        app.presentationDefaults = scratch.defaults
        let folder = try scratch.file("a.zip").deletingLastPathComponent()
        let archive = folder.appending(path: "Harbor.zip")
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: archive)
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(condition())
        }
        app.open(archive)
        try await wait { app.browser?.isListing == false && app.recents.visible.map(\.name) == ["Harbor.zip"] }
        let model = try #require(app.browser)
        defer { model.isClosed = true }
        #expect(await model.editSession.renameArchive(to: "Orchard.zip"))
        try await wait { app.recents.visible.map(\.name) == ["Orchard.zip"] }
        // In Finder, while Stow was in the background.
        let delegate = AppDelegate()
        delegate.app = app
        try FileManager.default.moveItem(at: folder.appending(path: "Orchard.zip"), to: folder.appending(path: "Meadow.zip"))
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        #expect(app.recents.visible.map(\.name) == ["Meadow.zip"])
    }

    /// It's still on the list when it was deleted after the list was made.
    @Test func openingOneThatHasGoneSaysSo() async throws {
        let scratch = try Scratch()
        let app = AppState()
        app.presentsArchiveWindows = false
        app.glance.presentsWindow = false
        app.presentationDefaults = scratch.defaults
        let gone = try scratch.file("gone.zip")
        app.recents.add(gone)
        try FileManager.default.removeItem(at: gone)
        app.openRecent(try #require(app.recents.visible.first))
        let deadline = ContinuousClock.now + .seconds(10)
        let session = try #require(app.additionalSessions.first)
        while session.isOpening, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.openFailure?.failure.kind == .fileGone)
        #expect(session.openFailure?.failure.title.contains("gone.zip") == true)
    }

    @Test func aFolderDroppedOnTheWelcomeIsPackedWhateverItsName() throws {
        let scratch = try Scratch()
        let folder = scratch.folder.appending(path: "Photos.zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(!WelcomeView.isArchive(folder))
        let archive = try scratch.file("a.zip"), text = try scratch.file("a.txt")
        #expect(WelcomeView.isArchive(archive) && !WelcomeView.isArchive(text))
    }

    @Test func displaysFolderAndDate() {
        let home = FolderAccess.home.path
        let entry = RecentArchives.Entry(path: "\(home)/Downloads/a.zip", openedAt: .now.addingTimeInterval(-5))
        #expect(entry.folderDisplay == "~/Downloads")
        #expect(RecentArchives.Entry(path: "/Volumes/Disk/a.zip", openedAt: .now).folderDisplay == "/Volumes/Disk")
        #expect(entry.openedDisplay() == Date.now.formatted(.relative(presentation: .named, unitsStyle: .wide)))
    }
}

@MainActor
@Suite("Dock menu", .serialized)
struct DockMenuTests {
    @Test func menuUsesExistingHistoryAndMarksTheCurrentWindow() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let existing = temp.url.appending(path: "existing.zip")
        try Data("fixture".utf8).write(to: existing)
        let app = AppState()
        app.recents.add(existing)
        app.recents.add(temp.url.appending(path: "missing.zip"))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("creation-instance")
        window.title = "Create Archive"
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let controller = DockMenuController()
        let menu = controller.makeMenu(app: app, windows: [window], current: window)
        #expect(menu.items.count == 3)
        #expect(menu.items.first?.title == "existing.zip")
        #expect(menu.items.first?.submenu == nil)
        #expect(menu.items.first?.representedObject as? String == app.recents.visible.first?.id)
        #expect(menu.items[1].isSeparatorItem)
        #expect(menu.items.last?.title == "Create Archive")
        #expect(menu.items.last?.state == .on)
        window.orderOut(nil)
        let hidden = controller.makeMenu(app: app, windows: [window], current: window)
        #expect(hidden.items.count == 1, "A closed window must not remain in the Dock menu")
        app.recents.clear()
        #expect(controller.makeMenu(app: app, windows: [window], current: nil).items.isEmpty,
                "No empty submenu or separator is shown without history or open windows")
    }
}
