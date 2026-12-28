import AppKit
import Testing
@testable import Stow

@Suite("Archive presentation choice")
@MainActor
struct ArchiveWindowModeTests {
    @Test func defaultRemembersLastWindowAndExplicitModesWin() throws {
        let name = "WindowMode.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        #expect(SettingsKeys.archiveWindowMode(in: store) == .lastUsed)
        #expect(SettingsKeys.archiveWindow(in: store) == .browser)
        store.set("glance", forKey: SettingsKeys.lastArchiveWindow)
        #expect(SettingsKeys.archiveWindow(in: store) == .glance)
        store.set("browser", forKey: SettingsKeys.archiveWindowMode)
        #expect(SettingsKeys.archiveWindow(in: store) == .browser)
        store.set("glance", forKey: SettingsKeys.archiveWindowMode)
        store.set("browser", forKey: SettingsKeys.lastArchiveWindow)
        #expect(SettingsKeys.archiveWindow(in: store) == .glance)
        store.removeObject(forKey: SettingsKeys.archiveWindowMode)
        store.set(true, forKey: SettingsKeys.openInGlance)
        #expect(SettingsKeys.archiveWindowMode(in: store) == .glance)
        store.set(false, forKey: SettingsKeys.openInGlance)
        #expect(SettingsKeys.archiveWindowMode(in: store) == .browser)
        store.set("lastUsed", forKey: SettingsKeys.archiveWindowMode)
        #expect(SettingsKeys.archiveWindowMode(in: store) == .lastUsed)
    }

    @Test func choosingGlanceThenClosingAndReopeningKeepsGlance() throws {
        let name = "WindowMode.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let app = AppState()
        app.presentationDefaults = store
        app.glance.presentsWindow = false
        app.glance.closeMainWindow = {}
        app.showMainWindow = {}
        app.openArchive(named: "First.zip")
        app.glance.collapse(near: .zero, animated: false)
        #expect(SettingsKeys.archiveWindow(in: store) == .glance)
        app.glance.close()
        app.receive([URL(filePath: "/tmp/missing-\(UUID().uuidString).zip")])
        let second = try #require(app.additionalSessions.first)
        #expect(second.glance.isShown && second.isOpening)
        #expect(app.browser?.archive.name == "First.zip", "Opening a second archive preserves the first")
        second.cancelOpening()
        second.glance.expand()
        #expect(SettingsKeys.archiveWindow(in: store) == .browser)
        let restored = try #require(UserDefaults(suiteName: name))
        #expect(SettingsKeys.archiveWindow(in: restored) == .browser)
    }

    @Test func externalOpenEstablishesBrowserOwnershipBeforePresentation() async throws {
        let name = "WindowMode.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let app = AppState()
        app.presentationDefaults = store
        app.presentsArchiveWindows = false
        app.receive([URL(filePath: "/tmp/missing-\(UUID().uuidString).zip")])
        let session = try #require(app.additionalSessions.first)
        #expect(session.isOpening && session.isOnScreen && session.browser == nil)
        #expect(app.welcomeIsInTheWay)
        app.mainWindowDidClose(.welcome)
        #expect(session.isOpening, "The welcome doesn't take it along")
        session.mainWindowDidClose(.browser)
        await session.closingArchive?.value
        #expect(!session.isOpening && session.mainWindowDismissed)
    }

    /// A folder handed to Stow (`open -a Stow <folder>`, a launcher) opened an archive window that
    /// said the folder "doesn't exist". It goes to Pack, as a folder dropped on the welcome does.
    @Test func foldersHandedToStowArePackedNotOpened() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let folder = temp.url.appending(path: "Project.zip", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: folder.appending(path: "notes.txt"))
        let alias = temp.url.appending(path: "Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        for handed in [folder, alias] {
            let name = "WindowMode.\(UUID().uuidString)"
            let store = try #require(UserDefaults(suiteName: name))
            defer { store.removePersistentDomain(forName: name) }
            let app = AppState()
            app.presentationDefaults = store
            app.presentsArchiveWindows = false
            app.glance.presentsWindow = false
            app.showMainWindow = {}
            app.receive([handed])
            #expect(!app.isOpening && app.additionalSessions.isEmpty, "Nothing opens as an archive")
            for _ in 0..<200 where app.packRequest == nil { try await Task.sleep(for: .milliseconds(10)) }
            let request = try #require(app.packRequest)
            // A link is packed as the link it is.
            #expect(request.files.contains { handed == alias ? $0.isLink : $0.path.hasSuffix("notes.txt") })
            #expect(app.browser == nil && !app.isOpening)
        }
    }
}
