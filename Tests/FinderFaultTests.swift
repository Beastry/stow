import Foundation
import Synchronization
import Testing
@testable import Stow

/// What Finder hands Stow, and what Stow says when it can't do it. Each of these once ended without a word.
@Suite("Finder request faults", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct FinderFaultTests {
    private final class MemoryMailbox: HandoffMailbox, Sendable {
        let box = Mutex<[HandoffToken: Data]>([:])
        func post(_ data: Data, for token: HandoffToken) throws { box.withLock { $0[token] = data } }
        func take(_ token: HandoffToken) -> Data? { box.withLock { $0.removeValue(forKey: token) } }
    }

    /// "Photos.zip" can be a folder. Finder offered to extract it, and Stow then couldn't read it.
    @Test func aFolderNamedLikeAnArchiveIsPacked() throws {
        let folder = FinderMenu.path(of: URL(filePath: "/x/Photos.zip", directoryHint: .isDirectory))
        let file = FinderMenu.path(of: URL(filePath: "/x/Photos.zip", directoryHint: .notDirectory))
        #expect(file == "/x/Photos.zip")
        #expect(FinderMenu(for: [file], settings: .init())?.items.first?.command.action == .extractHere)
        #expect(FinderMenu(for: [folder], settings: .init())?.items.map(\.command.action) == [.compress])
        #expect(FinderMenu(for: [file, folder], settings: .init())?.items.map(\.command.action) == [.compress])

        let handoff = Handoff(mailbox: MemoryMailbox())
        let request = try handoff.receive(try handoff.send(HandoffRequest(action: .compress, paths: [folder])))
        #expect(request.urls.map(\.lastPathComponent) == ["Photos.zip"] && request.urls.map(\.path) == ["/x/Photos.zip"])
        #expect(throws: HandoffError.invalidRequest) {
            try handoff.receive(try handoff.send(HandoffRequest(action: .extractHere, paths: [folder])))
        }
    }

    /// Services › Send to Stow opened it as an archive.
    @Test func aFolderNamedLikeAnArchiveGoesToTheTray() async throws {
        let name = "FinderFaultTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        store.set(true, forKey: SettingsKeys.trayEnabled)
        store.set(false, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        let place = try TemporaryFolder()
        defer { place.cleanUp() }
        let folder = place.url.appending(path: "Photos.zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let app = AppState(traySettings: store), actions = SystemActions()
        actions.app = app
        defer { app.tray.hide() }
        actions.send([folder])
        #expect(app.tray.items.map(\.name) == ["Photos.zip"])
        #expect(!app.isOpening)
    }

    /// Everything in a folder of 12,000 photos: the menu was there, and choosing it did nothing.
    @Test func everythingInALargeFolderIsTaken() throws {
        let photos = (0..<12_000).map { "/Users/someone/Pictures/Holiday/IMG_\($0).jpg" }
        let handoff = Handoff(mailbox: MemoryMailbox())
        #expect(FinderMenu(for: photos, settings: .init()) != nil)
        #expect(try handoff.receive(try handoff.send(HandoffRequest(action: .compress, paths: photos))).paths == photos)
        let tooMany = Array(repeating: "/x/a.jpg", count: Handoff.maximumPaths + 1)
        #expect(FinderMenu(for: tooMany, settings: .init()) == nil)
    }

    /// "Turn on Stow in the settings window that just opened" stayed beside "Finder menu is on".
    @Test func whatIsLeftAfterARepairFollowsTheSwitch() {
        let opened = IntegrationSettings.Repair(isRegistered: true, openedSwitch: true)
        #expect(opened.steps(isOn: false).map(\.outcome) == [.done, .todo, .todo])
        #expect(opened.steps(isOn: true).map(\.outcome) == [.done, .done, .todo])
        // Turned off later: no window opened that it could be turned on in.
        let on = IntegrationSettings.Repair(isRegistered: true, openedSwitch: false)
        #expect(on.steps(isOn: true).count == 3 && on.steps(isOn: false).count == 2)
    }

    /// Its folder is allowed, but the archive's own permissions say no. Stow asked for the folder again,
    /// and then stopped without saying anything. Elsewhere it said "Stow can't save to" the folder.
    @Test func anArchiveThatMayNotBeReadIsExplained() async throws {
        let place = try TemporaryFolder()
        let archive = place.url.appending(path: "Locked.zip")
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: archive)
        chmod(archive.path, 0)
        defer {
            chmod(archive.path, 0o600)
            place.cleanUp()
        }
        let name = "FinderFaultTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let folder = archive.deletingLastPathComponent()
        var asked = 0, failures: [Failure] = []
        let bookmarks = FolderAccess.Bookmarks(resolve: { _ in throw CocoaError(.fileNoSuchFile) }, create: { Data($0.path.utf8) },
                                               start: { _ in true }, stop: { _ in })
        let actions = SystemActions(jobs: BackgroundJobs(delay: .seconds(60)))
        actions.access = FolderAccess(defaults: store, bookmarks: bookmarks, choose: { _, _ in
            asked += 1
            return folder
        })
        actions.explainer = { failure, _ in failures.append(failure); return nil }
        for _ in 1...2 {
            actions.perform(.extractHere, on: [archive])
            let deadline = ContinuousClock.now + .seconds(20)
            while actions.pendingRequests > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(failures.map(\.kind) == [.noReadAccess, .noReadAccess])
        #expect(failures.first?.title.contains("Locked.zip") == true && failures.first?.action == .showInFinder, "\(failures)")
        #expect(asked == 1, "the folder is allowed by then")
        let content = try await ArchivePreviewLoader.load(archive) { try await ArchiveEngine.shared.list($0) }
        guard case .fallback(let fallback) = content else { Issue.record("listed"); return }
        #expect(fallback.message == EngineError.unreadable("Locked.zip").message)
    }

    /// Quick Look is given the one file. For "a.zip.001" it said that the folder may not be viewed.
    @Test func quickLookSaysThatTheOtherPartsAreOutOfReach() async throws {
        let place = try TemporaryFolder()
        let folder = place.url.appending(path: "Parts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fixtures = try InstallEngineTests.fixture("Split")
        for part in 1...3 {
            try FileManager.default.copyItem(at: fixtures.appending(path: "Relay.zip.00\(part)"), to: folder.appending(path: "Relay.zip.00\(part)"))
        }
        chmod(folder.path, 0o300)
        defer {
            chmod(folder.path, 0o700)
            place.cleanUp()
        }
        let error = await #expect(throws: EngineError.self) {
            _ = try await ArchiveEngine.parts(of: folder.appending(path: "Relay.zip.001"), ask: nil)
        }
        #expect(error?.failure == .missingVolume)
        #expect(error?.message.contains("other parts") == true, "\(String(describing: error))")
    }
}
