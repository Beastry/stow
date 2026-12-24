import AppKit
import Testing
@testable import Stow

/// One step at a time in a window (#161): what else is done there never stops the one that's running,
/// and Stop, Try Again and moving between the window and Glance keep hold of the right one.
@Suite("Running actions", .serialized)
@MainActor
struct RunningActionTests {
    /// What someone may do in the window while an extraction runs.
    enum Meanwhile: CaseIterable { case openArchiveInside, openFile, dragOut, rowAction, extractAll, pack }

    @Test(arguments: Meanwhile.allCases)
    func nothingElseStopsARunningExtraction(_ other: Meanwhile) async throws {
        let run = try await Run()
        defer { run.close() }
        let model = run.model
        try await run.start()
        let inner = try #require(model.archive.entry(at: "inner.zip")), note = try #require(model.archive.entry(at: "broken.txt"))
        let first = try #require(model.archive.entry(at: "files/0.txt"))
        var dragged: Task<Void, any Error>?
        switch other {
        case .openArchiveInside: model.open(inner)
        case .openFile: model.open(note)
        case .dragOut:
            let target = run.folder.url.appending(path: "dragged.txt")
            dragged = Task { try await model.extractForDrop(first, to: target) }
        case .rowAction: model.run(.extract, on: [first])
        case .extractAll: model.extractAll()
        case .pack: model.run(.pack, on: [first])
        }
        try await run.finish()
        #expect(run.extracted == Run.count)
        #expect(model.levels.count == 1)
        if let dragged {
            try await dragged.value
            #expect(FileManager.default.fileExists(atPath: run.folder.url.appending(path: "dragged.txt").path))
        }
    }

    /// Stopping takes the engine a moment. Started again at once, the new run lost its progress to the
    /// old one's end.
    @Test func startingAgainRightAfterStopKeepsItsProgress() async throws {
        let run = try await Run()
        defer { run.close() }
        try await run.start()
        run.model.cancelActivity()
        #expect(run.model.activity == nil)
        try await run.start()
        try await run.finish()
        #expect(run.extracted == Run.count)
    }

    /// Stop put the capsule away and let the drag go on.
    @Test func stopEndsAFileDraggedOut() async throws {
        let run = try await Run()
        defer { run.close() }
        let model = run.model, target = run.folder.url.appending(path: "dragged", directoryHint: .isDirectory)
        let files = try #require(model.archive.entry(at: "files"))
        let drag = Task { try await model.extractForDrop(files, to: target) }
        try await Run.until("the drag is running") { run.running }
        model.cancelActivity()
        await #expect(throws: EngineError.self) { try await drag.value }
        #expect(model.activity == nil)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    /// Without the password Pack… never began, but it kept saying it was packing.
    @Test func packWithoutThePasswordIsPutAway() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try await Self.lockedArchive(in: folder.url)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        model.passwords = PasswordHook { _, _ in nil }
        model.run(.pack, on: [try #require(model.archive.files.first { !$0.isFolder })])
        #expect(model.activity?.step == .pack)
        try await Run.until("it's put away") { model.activity == nil }
    }

    private static func lockedArchive(in folder: URL) async throws -> URL {
        let input = folder.appending(path: "Files"), output = folder.appending(path: "Output"), work = folder.appending(path: "Work")
        for url in [input, output, work] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        try Data("note".utf8).write(to: input.appending(path: "note.txt"))
        let request = CreateRequest(operationID: UUID().uuidString, archiveName: "Locked", format: .zip, password: "swordfish", verify: false)
        _ = try await #require(SevenZip.bundled()).create(request, from: input, into: output, work: work) { _ in }
        return output.appending(path: "Locked.zip")
    }

    /// Try Again after an archive inside this one didn't open repeated an earlier extraction.
    @Test func tryAgainRepeatsWhatFailed() async throws {
        let run = try await Run()
        defer { run.close() }
        let model = run.model
        try await run.start()
        try await run.finish()
        try run.clearOutput()
        model.openInside(try #require(model.archive.entry(at: "fake.zip")))
        try await Run.until("opening failed") { model.activity?.step == .openInside && run.failed }
        model.follow(.tryAgain)
        try await Run.until("it was tried again") { model.activity?.step == .openInside }
        try await Run.until("it failed again") { run.failed }
        #expect(run.extracted == 0)
    }

    /// A preview is no step to repeat, whether it's opened while the extraction runs or once it has failed.
    @Test(arguments: [false, true])
    func aPreviewLeavesTryAgainAlone(onceFailed: Bool) async throws {
        let run = try await Run()
        defer { run.close() }
        let model = run.model, note = try #require(model.archive.entry(at: "broken.txt"))
        try await run.start()
        if !onceFailed { model.run(.quickLook, on: [note]) }
        try run.blockOutput()
        try await Run.until("the extraction failed") { model.activity?.step == .extract && run.failed }
        if onceFailed { model.run(.quickLook, on: [note]) }
        try run.openOutput()
        model.follow(.tryAgain)
        try await Run.until("it's extracting again") { run.running && run.isExtraction }
        try await run.finish()
        #expect(run.extracted == Run.count)
    }

    /// Opening a small file to edit shows nothing of its own, so a failed extraction stays on show.
    @Test func editingAFileLeavesTryAgainAlone() async throws {
        let run = try await Run()
        defer { run.close() }
        var opened = 0
        let store = WorkingCopyStore(root: run.folder.url.appending(path: "Copies", directoryHint: .isDirectory))
        let library = WorkingCopies(store: store, openDocument: { _, _ in
            opened += 1
            return .init(name: "Editor", bundleIdentifier: "example.editor", processIdentifier: 1)
        }, isRunning: { _ in true })
        let model = BrowserModel(archive: run.model.archive, workingCopies: library)
        defer { model.isClosed = true }
        model.externalEdits.hasWindow = { true }
        try run.blockOutput()
        model.run(.extract, on: [try #require(model.archive.entry(at: "files/0.txt"))])
        try await Run.until("the extraction failed") { model.activity?.phase.isFailed == true }
        model.editExternally(try #require(model.archive.entry(at: "files/1.txt")))
        try await Run.until("the file was opened") { opened == 1 }
        #expect(model.activity?.step == .extract && model.activity?.phase.isFailed == true)
        try run.openOutput()
        model.follow(.tryAgain)
        try await Run.until("it was extracted") { model.activity?.phase == .done }
        #expect(run.extracted == 1)
        #expect(opened == 1)
    }

    /// Finder's drop is over by then, so the same file is extracted to a folder chosen for it.
    @Test func tryAgainAfterAFailedDragExtractsThatFile() async throws {
        let run = try await Run()
        defer { run.close() }
        let model = run.model
        try await run.extractOne("files/1.txt")
        let blocked = run.folder.url.appending(path: "blocked")
        try Data().write(to: blocked)
        let dragged = try #require(model.archive.entry(at: "files/0.txt"))
        await #expect(throws: EngineError.self) { try await model.extractForDrop(dragged, to: blocked.appending(path: "0.txt")) }
        #expect(run.failed)
        model.follow(.tryAgain)
        try await Run.until("a file was extracted") { model.activity?.phase == .done }
        #expect(run.names == ["0.txt"])
    }

    /// Dropping files from another archive that couldn't be read: Try Again adds them, not an
    /// extraction from before.
    @Test func tryAgainAfterAFailedTransferAddsTheFiles() async throws {
        let run = try await Run()
        defer { run.close() }
        let source = run.model, url = run.folder.url.appending(path: "Target.zip")
        try ZipFixture(entries: [.file("own.txt", "own")]).write(to: url)
        let target = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        defer { target.isClosed = true }
        target.run(.extract, on: target.archive.files)
        try await Run.until("the first extraction is done") { target.activity?.phase == .done }
        try run.clearOutput()
        let broken = try #require(source.archive.entry(at: "broken.txt"))
        target.receiveTransfer(ArchiveTransfer(source: source, entries: [broken]), into: "", level: target.level)
        try await Run.until("the transfer failed") { target.activity?.phase.isFailed == true && !target.isTransferring }
        target.follow(.tryAgain)
        #expect(target.isTransferring)
        try await Run.until("it failed again") { target.activity?.phase.isFailed == true && !target.isTransferring }
        #expect(run.extracted == 0)
    }

    /// Unlocking that failed for another reason than the password asks for it again.
    @Test func tryAgainAfterAFailedUnlockAsksAgain() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try await Self.lockedArchive(in: folder.url), away = folder.url.appending(path: "Away.zip")
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        defer { model.isClosed = true }
        var asked = 0
        model.passwords = PasswordHook { _, _ in asked += 1; return "swordfish" }
        try FileManager.default.moveItem(at: url, to: away)
        model.unlockArchive()
        try await Run.until("unlocking failed") { model.activity?.phase.isFailed == true }
        #expect(asked == 1)
        try FileManager.default.moveItem(at: away, to: url)
        model.follow(.tryAgain)
        try await Run.until("it's unlocked") { model.level.password == "swordfish" }
        #expect(asked == 2)
    }

    /// The window and Glance show the same step; going from one to the other leaves it running.
    @Test func switchingToGlanceAndBackKeepsItRunning() async throws {
        let run = try await Run()
        defer { run.close() }
        let app = run.app, model = run.model
        try await run.start()
        app.glance.collapse(near: .zero, animated: false)
        #expect(app.glance.isShown && app.browser === model)
        #expect(run.running)
        app.glance.expand(byKeyboard: false)
        #expect(!app.glance.isShown && app.browser === model)
        try await run.finish()
        #expect(run.extracted == Run.count)
    }
}

/// An open archive that takes a few seconds to extract, into a folder of its own.
@MainActor
private final class Run {
    static let count = 6000
    let app: AppState
    let model: BrowserModel
    let folder: TemporaryFolder
    let output: URL
    private let root = AppState()
    private let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)

    init() async throws {
        folder = try TemporaryFolder()
        output = folder.url.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let inner = folder.url.appending(path: "inner.zip"), url = folder.url.appending(path: "Many.zip")
        try ZipFixture(entries: [.file("inside.txt", "in")]).write(to: inner)
        try ZipFixture(entries: [.init(name: "inner.zip", data: try Data(contentsOf: inner), mode: 0o100644),
                                 .file("fake.zip", "not a zip"), .file("broken.txt", "note")]
            + (0..<Self.count).map { .file("files/\($0).txt", "file \($0)") }).write(to: url)
        // What broken.txt holds isn't what its checksum says, so no app is ever started with it.
        var bytes = try Data(contentsOf: url)
        let contents = try #require(bytes.range(of: Data("broken.txtnote".utf8)))
        bytes[contents.upperBound - 1] = UInt8(ascii: "x")
        try bytes.write(to: url)
        app = AppState(workspaceOwner: root)
        root.additionalSessions.append(app)
        app.glance.presentsWindow = false
        app.glance.closeMainWindow = {}
        app.openDemo(Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        model = try #require(app.browser)
        var values = arguments
        values["StowExtractFolder"] = output.path
        UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
    }

    /// What has arrived; until then files are in a hidden folder in here. One on its way out of that
    /// may be missed or counted early, so wait for the step to end before counting.
    var names: [String] {
        (FileManager.default.enumerator(atPath: output.path)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".txt") && !$0.hasPrefix(".stow-staging-") }.map { ($0 as NSString).lastPathComponent }
    }
    var extracted: Int { names.count }
    var running: Bool { if case .running = model.activity?.phase { true } else { false } }
    var failed: Bool { model.activity?.phase.isFailed == true }

    /// A file where the folder was: whatever is extracted there fails.
    func blockOutput() throws {
        try FileManager.default.removeItem(at: output)
        try Data().write(to: output)
    }
    func openOutput() throws {
        try FileManager.default.removeItem(at: output)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }
    func clearOutput() throws { try openOutput() }

    /// Something extracted before, for Try Again to mix up.
    func extractOne(_ path: String) async throws {
        model.run(.extract, on: [try #require(model.archive.entry(at: path))])
        try await Self.until("\(path) is extracted") { self.model.activity?.phase == .done }
        try clearOutput()
    }

    /// The numbered files and the good inner archive: two items, told from the others' one by that.
    func start() async throws {
        model.run(.extract, on: [try #require(model.archive.entry(at: "files")), try #require(model.archive.entry(at: "inner.zip"))])
        try await Self.until("the extraction is running") { self.running && self.isExtraction }
    }
    var isExtraction: Bool { model.activity?.step == .extract && model.activity?.itemCount == 2 }

    /// The step on show stays until it's done.
    func finish(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await Self.until("the extraction is done or gone", sourceLocation: sourceLocation) { !(self.running && self.isExtraction) }
        #expect(isExtraction && model.activity?.phase == .done, sourceLocation: sourceLocation)
    }

    /// Asks once a round, so what was true a moment ago isn't asked again and found false.
    static func until(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Never happened: \(what)", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func close() {
        model.cancelActivity()
        model.isClosed = true
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        folder.cleanUp()
    }
}

private extension BrowserModel.Activity.Phase {
    var isFailed: Bool { if case .failed = self { true } else { false } }
}
