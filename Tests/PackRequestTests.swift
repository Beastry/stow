import AppKit
import Testing
@testable import Stow

/// Finder, the Tray and an archive's own window can all ask to pack something while a Pack sheet is
/// open. What's set up in it stays.
@Suite("Pack requests", .serialized)
@MainActor
struct PackRequestTests {
    private func until(_ comment: Comment? = nil, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), comment)
    }

    /// Esc, which is the sheet's Cancel.
    private func cancel(_ sheet: NSWindow) throws {
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        #expect(sheet.performKeyEquivalent(with: key))
    }

    private func files(_ names: [String], in folder: TemporaryFolder) throws -> [URL] {
        try names.map {
            let url = folder.url.appending(path: $0)
            try Data($0.utf8).write(to: url)
            return url
        }
    }

    private func request(_ url: URL) -> PackRequest {
        var request = PackRequest(files: [PackFile(path: url.lastPathComponent, size: 1, isFolder: false, source: url)])
        request.origins = [url]
        return request
    }

    @Test func anotherRequestWaitsUntilTheSheetHasClosed() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let items = try files(["a.txt", "b.txt", "c.txt"], in: folder)
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.openArchive(named: "Second.zip")
        let controller = ArchiveWindowController(session: session)
        session.archiveWindowController = controller
        let window = try #require(controller.window)
        window.animationBehavior = .none
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.close() }
        app.lastArchiveSessionID = session.sessionID

        app.pack([items[0]])
        try await until("the first sheet") { window.attachedSheet != nil }
        let first = try #require(window.attachedSheet)
        app.pack([items[1]])
        try await until { app.pendingCommands == 0 }
        app.pack([items[2]])
        try await until { app.pendingCommands == 0 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.attachedSheet === first, "it's the same sheet, with what was typed in it")
        #expect(session.packRequest?.origins == [items[0]])

        // Then one after the other, in the order they were asked for.
        var previous = first
        for item in items.dropFirst() {
            try cancel(previous)
            try await until("the sheet for \(item.lastPathComponent)") {
                session.packRequest?.origins == [item] && window.attachedSheet.map { $0 !== previous } == true
            }
            previous = try #require(window.attachedSheet)
        }
        #expect(session.hasLifetimeWork)
        try cancel(previous)
        try await until("nothing left") { window.attachedSheet == nil && session.packRequests.isEmpty }
        #expect(!session.hasLifetimeWork)
    }

    /// SwiftUI never opens a sheet it's asked for while the last one is still on the window. How long that
    /// lasts after Cancel is a matter of luck, so here it's a window that goes when it's told to.
    @Test func theNextRequestWaitsForTheWindowOfTheLastSheet() async throws {
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        for window in [parent, sheet] {
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
        }
        parent.orderFront(nil)
        defer { parent.close() }
        parent.beginSheet(sheet, completionHandler: nil)
        try await until { sheet.sheetParent === parent }
        let app = AppState(), urls = ["a.txt", "b.txt"].map { URL(filePath: "/tmp/\($0)") }
        app.presentsArchiveWindows = false
        app.askToPack(request(urls[0]))
        app.packSheetWindow = sheet
        app.askToPack(request(urls[1]))

        app.packRequest = nil
        try await Task.sleep(for: .milliseconds(400))
        #expect(app.packRequest == nil && app.packRequests.map(\.origins) == [[urls[1]]])
        parent.endSheet(sheet)
        try await until("the next request") { app.packRequest?.origins == [urls[1]] }
        #expect(sheet.sheetParent == nil)
    }

    /// An archive opened from Finder took over the welcome, and the sheet open on it.
    @Test func anArchiveOpenedMeanwhileGetsAWindowOfItsOwn() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let item = try files(["a.txt"], in: folder)[0]
        let app = AppState()
        app.presentsArchiveWindows = false
        app.showMainWindow = {}
        app.pack([item])
        try await until { app.packRequest != nil }
        let archive = folder.url.appending(path: "Other.zip")
        #expect(app.sessionForOpening(archive) !== app)
        #expect(!app.usesBrowserWindow && app.packRequest?.origins == [item])
        app.packRequest = nil
        #expect(app.sessionForOpening(archive) === app)
    }

    /// Its sheet goes with the window. The request behind it would have waited for good, out of sight.
    @Test func aWaitingRequestOutlivesItsWindow() async throws {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.openArchive(named: "First.zip")
        let session = app.sessionForOpening(URL(filePath: "/tmp/Second.zip"))
        session.openArchive(named: "Second.zip")
        let urls = ["a.txt", "b.txt", "c.txt"].map { URL(filePath: "/tmp/\($0)") }
        for url in urls { session.askToPack(request(url)) }
        session.closeArchive()
        try await until("the next request in the other window") { app.packRequest != nil }
        #expect(app.packRequests.map(\.origins) == [[urls[1]], [urls[2]]])
        #expect(session.packRequests.isEmpty)
        app.releaseFinishedWork()
        #expect(app.additionalSessions.isEmpty)
    }

    /// Taking a group off the Tray deletes its files, which a request that waits still needs.
    @Test func aWaitingRequestKeepsItsTrayGroup() throws {
        // First: starting Stow clears the groups an earlier one left.
        let app = AppState()
        let group = TrayTemporaryGroups.root().appending(path: "Waiting-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: group) }
        let item = TrayItem(name: "Group", size: 0, url: group, isFolder: true, isTemporaryGroup: true)
        app.tray.items = [item]
        app.askToPack(request(URL(filePath: "/tmp/other")))
        app.askToPack(request(group))
        app.tray.remove(item)
        #expect(FileManager.default.fileExists(atPath: group.path) && app.tray.items == [item])
        #expect(app.tray.temporaryResultToSave == nil)
    }
}
