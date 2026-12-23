import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Stow

/// Files edited in other apps (#449). No editor runs here: the tests write to the working copy the ways
/// editors do.
@MainActor
@Suite("Editing in another app", .serialized)
struct ExternalEditTests {
    /// Fails like a full disk while `isFull`.
    private nonisolated final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var full = false
        var isFull: Bool {
            get { lock.withLock { full } }
            set { lock.withLock { full = newValue } }
        }
        func copy(_ source: URL, _ destination: URL) throws {
            if isFull { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    /// One archive, the store its working copies live in, and what a person would answer.
    private final class Bench {
        let folder: URL
        let archive: URL
        let disk = Disk()
        let library: WorkingCopies
        var editorRuns = true
        var opened: [URL] = []
        var asked: [String] = []
        var answers: [Int] = []

        init(_ entries: [ZipFixture.Entry] = [.file("notes.txt", "one"), .file("Docs/plan.txt", "plan"), .file("other.txt", "other")],
             limit: Int64 = WorkingCopyStore.defaultLimit) throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "Stow-External-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            archive = folder.appending(path: "Archive.zip")
            try ZipFixture(entries: entries).write(to: archive)
            let disk = disk
            let store = WorkingCopyStore(root: folder.appending(path: "Copies", directoryHint: .isDirectory), limit: limit) { try disk.copy($0, $1) }
            library = WorkingCopies(store: store, quiet: .milliseconds(40), openDocument: { _, _ in nil }, isRunning: { _ in false })
            wire(library)
        }

        func wire(_ library: WorkingCopies) {
            library.openDocument = { [unowned self] url, _ in
                opened.append(url)
                return .init(name: "Editor", bundleIdentifier: "example.editor", processIdentifier: 1)
            }
            library.isRunning = { [unowned self] _ in editorRuns }
        }

        /// The library as the next launch finds it: only what's on disk.
        func relaunched() -> WorkingCopies {
            let next = WorkingCopies(store: library.store, quiet: .milliseconds(40), openDocument: { _, _ in nil }, isRunning: { _ in false })
            wire(next)
            return next
        }

        func open(_ url: URL? = nil, password: String? = nil, in other: WorkingCopies? = nil) async throws -> BrowserModel {
            let url = url ?? archive
            let listing = try await ArchiveEngine.shared.list(url, password: password)
            var opened = Archive(listing: listing, url: url)
            opened.source?.password = password
            let model = BrowserModel(archive: opened, workingCopies: other ?? library)
            model.externalEdits.hasWindow = { true }
            model.externalEdits.ask = { [unowned self] prompt in
                asked.append(prompt.title)
                return answers.isEmpty ? nil : answers.removeFirst()
            }
            model.externalEdits.adopt()
            return model
        }

        func edit(_ path: String, in model: BrowserModel) async throws -> WorkingCopy {
            let before = opened.count
            model.editExternally(try #require(model.archive.entry(at: path)))
            try await ExternalEditTests.until { self.opened.count > before }
            return try #require(model.externalEdits.copies.first { $0.documentURL == opened.last })
        }

        func bytes(_ path: String, in url: URL? = nil, password: String? = nil) async throws -> String {
            let url = url ?? archive
            let listing = try await ArchiveEngine.shared.list(url, password: password)
            var archive = Archive(listing: listing, url: url)
            archive.source?.password = password
            let entry = try #require(archive.entry(at: path))
            let staged = try await Extraction.stage(archive, selection: [entry], near: folder, skipSystemFiles: false) { _ in }
            defer { staged.discard() }
            return try String(contentsOf: staged.url(for: entry), encoding: .utf8)
        }

        /// What Stow would show and pack for the entry now; nil when it's the archive's own.
        func staged(_ path: String, in model: BrowserModel) -> String? {
            model.editSession.source(for: path).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }

        func cleanUp() { try? FileManager.default.removeItem(at: folder) }
    }

    private static func until(_ limit: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Timeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private struct Timeout: Error {}

    private static func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }

    /// Writes a new file beside the old one and swaps it in, as most editors do.
    private static func writeAtomically(_ text: String, to url: URL) throws {
        let partial = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).sb")
        try Data(text.utf8).write(to: partial)
        guard rename(partial.path, url.path) == 0 else { throw POSIXError(.EIO) }
    }

    private static func undo(_ model: BrowserModel) { model.editingUndoManager.undo() }
    private static func redo(_ model: BrowserModel) { model.editingUndoManager.redo() }

    // MARK: - Saving

    @Test func aSaveBecomesOneChangeAndTheArchiveWaitsForSave() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let before = try Data(contentsOf: bench.archive)
        let model = try await bench.open()
        model.folder = "Docs"
        model.selection = ["Docs/plan.txt"]
        let copy = try await bench.edit("notes.txt", in: model)
        #expect(try String(contentsOf: copy.documentURL, encoding: .utf8) == "one")
        #expect(FileManager.default.isWritableFile(atPath: copy.documentURL.path))
        #expect(!model.editSession.isEdited)

        try Self.write("two", to: copy.documentURL)
        try await Self.until { model.editSession.isEdited }
        #expect(model.editSession.operations.count == 1)
        #expect(bench.staged("notes.txt", in: model) == "two")
        #expect(model.editingUndoManager.undoActionName.contains("notes.txt"))
        #expect(model.folder == "Docs" && model.selection == ["Docs/plan.txt"])
        #expect(try Data(contentsOf: bench.archive) == before)

        Self.undo(model)
        #expect(!model.editSession.isEdited)
        Self.redo(model)
        #expect(bench.staged("notes.txt", in: model) == "two")
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "two")
        #expect(try await bench.bytes("other.txt") == "other")
        #expect(bench.asked.isEmpty)
    }

    @Test func atomicSavesAndSavesAfterSaveAreNoticed() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        try Self.writeAtomically("two", to: copy.documentURL)
        try await Self.until { bench.staged("notes.txt", in: model) == "two" }
        #expect(await model.editSession.save(password: nil))
        try Self.writeAtomically("three", to: copy.documentURL)
        try await Self.until { bench.staged("notes.txt", in: model) == "three" }
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "three")
        #expect(bench.asked.isEmpty)
    }

    /// Repeated saves are one change in the count, and Undo goes back through each of them.
    @Test func repeatedSavesCountOnceAndUndoOneByOne() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        for text in ["two", "three", "four"] {
            try Self.write(text, to: copy.documentURL)
            try await Self.until { bench.staged("notes.txt", in: model) == text }
            #expect(model.editSession.operations.count == 1)
        }
        Self.undo(model)
        #expect(bench.staged("notes.txt", in: model) == "three")
        Self.undo(model)
        #expect(bench.staged("notes.txt", in: model) == "two")
        Self.redo(model)
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "three")
    }

    @Test func rapidSavesSettleOnTheLastOne() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        for number in 1...30 {
            try Self.writeAtomically("draft \(number)", to: copy.documentURL)
            try await Task.sleep(for: .milliseconds(3))
        }
        try await Self.until { bench.staged("notes.txt", in: model) == "draft 30" }
        #expect(copy.steps.count < 10)
        #expect(model.editSession.operations.count == 1)
    }

    @Test func theSameBytesAreNeverStagedTwice() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        try Self.writeAtomically("one", to: copy.documentURL)
        await model.externalEdits.catchUp()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!model.editSession.isEdited)
        try Self.write("two", to: copy.documentURL)
        try await Self.until { copy.steps.count == 1 }
        try Self.writeAtomically("two", to: copy.documentURL)
        await model.externalEdits.catchUp()
        try await Task.sleep(for: .milliseconds(200))
        #expect(copy.steps.count == 1)
    }

    /// Past the limit a save takes the last one's place, so an afternoon of saving can't fill the disk.
    @Test func savesPastTheLimitTakeTheLastOnesPlace() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        let last = ExternalEdits.maximumSteps + 2
        for number in 1...last {
            try Self.write("draft \(number)", to: copy.documentURL)
            try await Self.until { bench.staged("notes.txt", in: model) == "draft \(number)" }
        }
        #expect(copy.steps.count == ExternalEdits.maximumSteps)
        #expect(copy.steps.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(model.archive.entry(at: "notes.txt")?.size == Int64("draft \(last)".utf8.count))
        Self.undo(model)
        #expect(bench.staged("notes.txt", in: model) == "draft \(ExternalEdits.maximumSteps - 1)")
        Self.redo(model)
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "draft \(last)")
    }

    @Test func aMovedOrDeletedDocumentLosesNothing() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        // Renamed in the editor: still the same file.
        let renamed = copy.documentURL.deletingLastPathComponent().appending(path: "renamed.txt")
        try FileManager.default.moveItem(at: copy.documentURL, to: renamed)
        try Self.write("two", to: renamed)
        try await Self.until { bench.staged("notes.txt", in: model) == "two" }
        try FileManager.default.removeItem(at: renamed)
        try await Self.until { copy.isMissing }
        #expect(bench.staged("notes.txt", in: model) == "two")
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "two")
        // Editing it again starts from what's in the archive now.
        let again = try await bench.edit("notes.txt", in: model)
        #expect(again !== copy)
        #expect(try String(contentsOf: again.documentURL, encoding: .utf8) == "two")
    }

    @Test func editingAgainComesBackToTheSameDocument() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        try Self.write("two", to: copy.documentURL)
        try await Self.until { copy.steps.count == 1 }
        #expect(try await bench.edit("notes.txt", in: model) === copy)
        #expect(model.externalEdits.copies.count == 1)
        // Undone in Stow, the document is ahead of the entry: a new one starts from the entry.
        Self.undo(model)
        let fresh = try await bench.edit("notes.txt", in: model)
        #expect(fresh !== copy)
        #expect(try String(contentsOf: fresh.documentURL, encoding: .utf8) == "one")
    }

    @Test func permissionsStayTheEntrysOwn() async throws {
        let script = ZipFixture.Entry(name: "run.sh", data: Data("echo one".utf8), mode: 0o100755)
        let locked = ZipFixture.Entry(name: "locked.txt", data: Data("one".utf8), mode: 0o100444)
        let bench = try Bench([script, locked])
        defer { bench.cleanUp() }
        let model = try await bench.open()
        for (path, mode) in [("run.sh", 0o755), ("locked.txt", 0o444)] {
            let copy = try await bench.edit(path, in: model)
            #expect(FileManager.default.isWritableFile(atPath: copy.documentURL.path))
            try Self.writeAtomically("two", to: copy.documentURL)
            try await Self.until { copy.steps.count == 1 }
            let attributes = try FileManager.default.attributesOfItem(atPath: copy.steps[0].path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == mode)
        }
    }

    // MARK: - Where copies live

    @Test func copiesArePrivateAndCarryTheQuarantineMark() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        var archive = bench.archive
        try archive.setResourceValues(values)
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        for folder in [bench.library.store.root, bench.library.store.folder(copy.id), copy.documentURL.deletingLastPathComponent()] {
            let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        }
        #expect(try bench.library.store.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(Quarantine.isQuarantined(copy.documentURL))
        #expect(WorkingCopyStore.defaultRoot.path.contains("Application Support"))
        #expect(!WorkingCopyStore.defaultRoot.path.contains("Previews"))
    }

    @Test func aFileOverTheLimitIsRefusedAndLeavesNothing() async throws {
        let bench = try Bench([.file("big.txt", String(repeating: "x", count: 4_000)), .file("small.txt", "one")], limit: 1_000)
        defer { bench.cleanUp() }
        let model = try await bench.open()
        model.editExternally(try #require(model.archive.entry(at: "big.txt")))
        try await Self.until { if case .failed = model.activity?.phase { true } else { false } }
        #expect(bench.opened.isEmpty && model.externalEdits.copies.isEmpty)
        #expect(bench.library.store.leftovers().isEmpty)
        _ = try await bench.edit("small.txt", in: model)
    }

    @Test func onlyEditableEntriesOfferIt() async throws {
        let bench = try Bench([.file("notes.txt", "one"), .folder("Docs"), .symlink("link", to: "notes.txt"), .file("inner.zip", "PK")])
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let offered = model.archive.files.filter(model.canEditExternally).map(\.path)
        #expect(offered == ["notes.txt"])
        // Without a file on disk there's nothing to put a change into.
        let sample = BrowserModel(archive: SampleArchive.make())
        #expect(!sample.archive.files.contains(where: sample.canEditExternally))
    }

    // MARK: - Conflicts

    /// The answers as the prompt lays them out.
    private enum Answer { static let cancel = 0, replace = 1, keepBoth = 2, addBack = 1 }

    @Test func aChangeInStowIsNeverReplacedSilently() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        let mine = bench.folder.appending(path: "mine.txt")
        try Self.write("mine", to: mine)
        model.editSession.replace("notes.txt", with: mine)
        #expect(bench.staged("notes.txt", in: model) == "mine")

        bench.answers = [Answer.cancel]
        try Self.write("theirs", to: copy.documentURL)
        try await Self.until { copy.isUnresolved }
        #expect(bench.asked.count == 1)
        #expect(bench.staged("notes.txt", in: model) == "mine")
        #expect(try String(contentsOf: copy.latest, encoding: .utf8) == "theirs")
        // A newer save doesn't ask again by itself; the bar has it.
        try Self.write("theirs 2", to: copy.documentURL)
        try await Self.until { (try? String(contentsOf: copy.latest, encoding: .utf8)) == "theirs 2" }
        await model.externalEdits.catchUp()
        #expect(bench.asked.count == 1)

        bench.answers = [Answer.keepBoth]
        model.externalEdits.resume(copy)
        try await Self.until { !copy.isUnresolved && copy.waiting == nil }
        #expect(bench.staged("notes.txt", in: model) == "mine")
        let added = copy.path
        #expect(added != "notes.txt" && bench.staged(added, in: model) == "theirs 2")
        // From now on the editor's file belongs to the new entry.
        try Self.write("theirs 3", to: copy.documentURL)
        try await Self.until { bench.staged(added, in: model) == "theirs 3" }
        #expect(bench.staged("notes.txt", in: model) == "mine")
        #expect(bench.asked.count == 2)
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "mine")
        #expect(try await bench.bytes(added) == "theirs 3")
    }

    @Test func replacingIsUndoableAndAnOldEditorAsksAgain() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        // Two editor windows on one entry: the second starts after the first one's save was undone.
        let old = try await bench.edit("notes.txt", in: model)
        try Self.write("old", to: old.documentURL)
        try await Self.until { old.steps.count == 1 }
        Self.undo(model)
        let new = try await bench.edit("notes.txt", in: model)
        #expect(old !== new)
        try Self.write("new", to: new.documentURL)
        try await Self.until { bench.staged("notes.txt", in: model) == "new" }

        bench.answers = [Answer.replace]
        try Self.write("old 2", to: old.documentURL)
        try await Self.until { bench.staged("notes.txt", in: model) == "old 2" }
        #expect(bench.asked.count == 1)
        Self.undo(model)
        #expect(bench.staged("notes.txt", in: model) == "new")
        Self.redo(model)
        // Now the newer editor is the one behind.
        try Self.write("new 2", to: new.documentURL)
        try await Self.until { new.isUnresolved }
        #expect(bench.asked.count == 2)
        #expect(bench.staged("notes.txt", in: model) == "old 2")
    }

    @Test func aRenamedEntryAsksAndADeletedOneCanComeBack() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("Docs/plan.txt", in: model)
        model.editSession.rename("Docs/plan.txt", to: "final.txt")
        #expect(copy.path == "Docs/final.txt")
        #expect(model.externalEdits.conflict(of: copy) == .renamed(from: "plan.txt"))
        bench.answers = [Answer.replace]
        try Self.write("plan 2", to: copy.documentURL)
        try await Self.until { bench.staged("Docs/final.txt", in: model) == "plan 2" }
        // Agreed once: the next save goes straight in.
        try Self.write("plan 3", to: copy.documentURL)
        try await Self.until { bench.staged("Docs/final.txt", in: model) == "plan 3" }
        #expect(bench.asked.count == 1)

        model.editSession.delete(["Docs/final.txt"])
        #expect(model.externalEdits.conflict(of: copy) == .deleted)
        bench.answers = [Answer.addBack]
        try Self.write("plan 4", to: copy.documentURL)
        try await Self.until { copy.steps.count == 1 && copy.waiting == nil && bench.asked.count == 2 }
        // Under the name it had last, also when its folder went with it.
        #expect(ArchiveEntry.name(of: copy.path) == "final.txt")
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes(copy.path) == "plan 4")
    }

    @Test func aChangedArchiveOnDiskAsksFirst() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        try ZipFixture(entries: [.file("notes.txt", "from another Mac"), .file("new.txt", "new")]).write(to: bench.archive)
        #expect(await model.editSession.reload(password: nil))
        #expect(model.externalEdits.conflict(of: copy) == .archiveChanged)
        let onDisk = try Data(contentsOf: bench.archive)
        bench.answers = [Answer.cancel]
        try Self.write("two", to: copy.documentURL)
        try await Self.until { copy.isUnresolved }
        #expect(!model.editSession.isEdited)
        #expect(try Data(contentsOf: bench.archive) == onDisk)
        bench.answers = [Answer.keepBoth]
        model.externalEdits.resume(copy)
        try await Self.until { model.editSession.isEdited }
        #expect(await model.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "from another Mac")
        #expect(try await bench.bytes(copy.path) == "two")
    }

    // MARK: - Failures

    @Test func aFullDiskKeepsTheEditAndTriesAgain() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        bench.disk.isFull = true
        try Self.write("two", to: copy.documentURL)
        try await Self.until { copy.isUnresolved }
        guard case .failed(let failure) = copy.trouble else { Issue.record("not a failure"); return }
        #expect(failure.action == .tryAgain && failure.title.contains("notes.txt"))
        #expect(!model.editSession.isEdited)
        #expect(try String(contentsOf: copy.latest, encoding: .utf8) == "two")
        #expect(model.externalEdits.needsReview)

        bench.disk.isFull = false
        let exported = bench.folder.appending(path: "exported.txt")
        try await ExternalEditFile.write(copy.latest, to: exported)
        #expect(try String(contentsOf: exported, encoding: .utf8) == "two")
        model.externalEdits.resume(copy)
        try await Self.until { bench.staged("notes.txt", in: model) == "two" }
        #expect(copy.trouble == nil && !model.externalEdits.needsReview)
    }

    @Test func aPasswordNoLongerKnownIsAskedFor() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let input = bench.folder.appending(path: "Files"), work = bench.folder.appending(path: "Work")
        for url in [input, work] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        try Self.write("secret one", to: input.appending(path: "secret.txt"))
        let request = CreateRequest(operationID: UUID().uuidString, archiveName: "Locked", format: .sevenZip, password: "right", verify: false)
        _ = try await #require(SevenZip.bundled()).create(request, from: input, into: bench.folder, work: work) { _ in }
        let locked = bench.folder.appending(path: "Locked.7z")
        let model = try await bench.open(locked, password: "right")
        // Forgotten since it was opened.
        model.levels[0].password = nil
        model.levels[0].archive.source?.password = nil
        model.levels[0].savedArchive.source?.password = nil
        var questions = 0
        model.passwords = PasswordHook { _, _ in
            questions += 1
            return questions == 1 ? "wrong" : "right"
        }
        let copy = try await bench.edit("secret.txt", in: model)
        #expect(questions == 2)
        #expect(try String(contentsOf: copy.documentURL, encoding: .utf8) == "secret one")
        let records = try String(contentsOf: bench.library.store.folder(copy.id).appending(path: "Record.json"), encoding: .utf8)
        #expect(!records.contains("right"))
        try Self.write("secret two", to: copy.documentURL)
        try await Self.until { copy.steps.count == 1 }
        #expect(await model.editSession.save(password: "right"))
        #expect(try await bench.bytes("secret.txt", in: locked, password: "right") == "secret two")

        // Not answering starts nothing and leaves nothing behind.
        model.levels[0].password = nil
        model.levels[0].archive.source?.password = nil
        model.levels[0].savedArchive.source?.password = nil
        bench.editorRuns = false
        model.externalEdits.close()
        model.externalEdits.reopen()
        model.passwords = PasswordHook { _, _ in nil }
        let before = Set(bench.library.store.leftovers().map(\.id))
        let opened = bench.opened.count
        model.editExternally(try #require(model.archive.entry(at: "secret.txt")))
        try await Task.sleep(for: .milliseconds(600))
        #expect(bench.opened.count == opened)
        #expect(Set(bench.library.store.leftovers().map(\.id)) == before)
    }

    // MARK: - Two windows, closing, quitting

    @Test func twoArchivesKeepTheirFilesApart() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let second = bench.folder.appending(path: "Second.zip")
        try ZipFixture(entries: [.file("notes.txt", "second")]).write(to: second)
        let first = try await bench.open(), other = try await bench.open(second)
        let a = try await bench.edit("notes.txt", in: first), b = try await bench.edit("notes.txt", in: other)
        #expect(a.documentURL != b.documentURL)
        try Self.write("for second", to: b.documentURL)
        try await Self.until { other.editSession.isEdited }
        #expect(!first.editSession.isEdited)
        try Self.write("for first", to: a.documentURL)
        try await Self.until { first.editSession.isEdited }
        #expect(bench.staged("notes.txt", in: other) == "for second")
        #expect(bench.staged("notes.txt", in: first) == "for first")
    }

    @Test func closingAsksOnlyAboutWhatIsntDecided() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        #expect(!model.asksBeforeClosing)
        #expect(await model.externalEdits.reviewBeforeClosing())
        // Put off, then closed: Cancel keeps the window, Keep and Discard let it go.
        model.editSession.delete(["notes.txt"])
        bench.answers = [Answer.cancel]
        try Self.write("two", to: copy.documentURL)
        try await Self.until { copy.isUnresolved }
        #expect(model.asksBeforeClosing)
        bench.answers = [Prompt.KeepChoice.cancel]
        #expect(!(await model.externalEdits.reviewBeforeClosing()))
        bench.answers = [Prompt.KeepChoice.keep]
        #expect(await model.externalEdits.reviewBeforeClosing())
        #expect(copy.isUnresolved)
        bench.answers = [Prompt.KeepChoice.discard]
        #expect(await model.externalEdits.reviewBeforeClosing())
        #expect(!copy.needsAttention)
        // Discarded: nothing comes back at the next launch, though the document still has it.
        bench.editorRuns = false
        model.externalEdits.close()
        #expect(bench.library.store.leftovers().isEmpty)
    }

    /// A save made the moment before Save or closing isn't missed.
    @Test func theLastSaveIsReadBeforeClosing() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        try Self.write("two", to: copy.documentURL)
        #expect(model.asksBeforeClosing)
        #expect(await model.externalEdits.reviewBeforeClosing())
        #expect(bench.asked.isEmpty)
        #expect(bench.staged("notes.txt", in: model) == "two")
        #expect(model.asksBeforeClosing)
    }

    @Test func aSaveAfterTheArchiveClosedIsOfferedWhenItOpens() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        var model: BrowserModel? = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: try #require(model))
        model?.externalEdits.close()
        model = nil
        #expect(bench.library.offers.isEmpty && bench.library.kept.count == 1)
        try Self.write("two", to: copy.documentURL)
        try await Self.until { bench.library.offers.count == 1 }
        let again = try await bench.open()
        #expect(bench.library.kept.isEmpty)
        #expect(again.externalEdits.unresolved.count == 1)
        // Nothing goes in by itself; the same archive needs no question once it's asked for.
        #expect(!again.editSession.isEdited)
        #expect(again.externalEdits.conflict(of: copy) == nil)
        again.externalEdits.resume(copy)
        try await Self.until { bench.staged("notes.txt", in: again) == "two" }
        #expect(bench.asked.isEmpty)
    }

    @Test func anUnchangedDocumentGoesWithItsEditor() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        model.externalEdits.close()
        #expect(bench.library.kept.count == 1)
        await bench.library.sweep()
        #expect(bench.library.kept.count == 1)
        bench.editorRuns = false
        await bench.library.sweep()
        #expect(bench.library.kept.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: bench.library.store.folder(copy.id).path))
    }

    /// Stow quit without a chance to ask, with one change staged and one never read.
    @Test func aCrashLosesNothing() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let staged = try await bench.edit("notes.txt", in: model)
        try Self.write("staged", to: staged.documentURL)
        try await Self.until { staged.steps.count == 1 }
        let unread = try await bench.edit("other.txt", in: model)
        let untouched = try await bench.edit("Docs/plan.txt", in: model)
        for copy in [staged, unread, untouched] { copy.stopWatching() }
        try Self.write("unread", to: unread.documentURL)

        bench.editorRuns = false
        let next = bench.relaunched()
        await next.restore()
        #expect(Set(next.offers.map(\.id)) == [staged.id, unread.id])
        #expect(!FileManager.default.fileExists(atPath: bench.library.store.folder(untouched.id).path))
        let again = try await bench.open(in: next)
        #expect(again.externalEdits.unresolved.count == 2)
        for copy in again.externalEdits.copies { again.externalEdits.resume(copy) }
        try await Self.until { again.externalEdits.unresolved.isEmpty && again.editSession.operations.count == 2 }
        #expect(await again.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "staged")
        #expect(try await bench.bytes("other.txt") == "unread")
        #expect(try await bench.bytes("Docs/plan.txt") == "plan")
        // Settled now: another launch has nothing to offer.
        let later = bench.relaunched()
        await later.restore()
        #expect(later.offers.isEmpty)
    }

    @Test func whatWasDecidedDoesntComeBack() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let saved = try await bench.edit("notes.txt", in: model)
        try Self.write("saved", to: saved.documentURL)
        try await Self.until { saved.steps.count == 1 }
        #expect(await model.editSession.save(password: nil))
        let dropped = try await bench.edit("other.txt", in: model)
        try Self.write("dropped", to: dropped.documentURL)
        try await Self.until { dropped.steps.count == 1 }
        // Don't Save.
        model.editSession.discardChanges()
        for copy in [saved, dropped] { copy.stopWatching() }
        bench.editorRuns = false
        let next = bench.relaunched()
        await next.restore()
        #expect(next.kept.isEmpty)
        #expect(bench.library.store.leftovers().isEmpty)
    }

    /// Begun from a replacement that was never saved: the archive on disk only holds something older.
    @Test func anEditOfAnUnsavedChangeComesBackWithoutAQuestion() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let mine = bench.folder.appending(path: "mine.txt")
        try Self.write("mine", to: mine)
        model.editSession.replace("notes.txt", with: mine)
        let copy = try await bench.edit("notes.txt", in: model)
        #expect(try String(contentsOf: copy.documentURL, encoding: .utf8) == "mine")
        copy.stopWatching()
        try Self.write("mine 2", to: copy.documentURL)
        let next = bench.relaunched()
        await next.restore()
        let again = try await bench.open(in: next)
        let recovered = try #require(again.externalEdits.unresolved.first)
        #expect(again.externalEdits.conflict(of: recovered) == nil)
        // The entry itself still opens with what it holds.
        let fresh = try await bench.edit("notes.txt", in: again)
        #expect(try String(contentsOf: fresh.documentURL, encoding: .utf8) == "one")
        again.externalEdits.resume(recovered)
        try await Self.until { bench.staged("notes.txt", in: again) == "mine 2" }
    }

    /// An archive that changed since isn't the one the edit came from.
    @Test func aRecoveredEditAsksWhenTheArchiveIsAnother() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        copy.stopWatching()
        try Self.write("mine", to: copy.documentURL)
        try ZipFixture(entries: [.file("notes.txt", "newer")]).write(to: bench.archive)
        let next = bench.relaunched()
        await next.restore()
        let again = try await bench.open(in: next)
        let recovered = try #require(again.externalEdits.unresolved.first)
        #expect(again.externalEdits.conflict(of: recovered) == .archiveChanged)
        bench.answers = [Answer.keepBoth]
        again.externalEdits.resume(recovered)
        try await Self.until { again.editSession.isEdited }
        #expect(await again.editSession.save(password: nil))
        #expect(try await bench.bytes("notes.txt") == "newer")
        #expect(try await bench.bytes(recovered.path) == "mine")
    }

    /// A closed Glance keeps its archive: nothing is staged where nobody sees it.
    @Test func nothingIsStagedWithoutAWindow() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        model.externalEdits.hasWindow = { false }
        try Self.write("two", to: copy.documentURL)
        try await Self.until { copy.isUnresolved }
        #expect(!model.editSession.isEdited && bench.asked.isEmpty)
        model.externalEdits.close()
        #expect(bench.library.offers.count == 1)
        model.externalEdits.hasWindow = { true }
        model.externalEdits.reopen()
        #expect(model.externalEdits.unresolved.count == 1 && bench.library.kept.isEmpty)
        model.externalEdits.resume(copy)
        try await Self.until { bench.staged("notes.txt", in: model) == "two" }
    }

    @Test func closingTheWindowWaitsForAnAnswer() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let delegate = EditingWindowDelegate()
        delegate.attach(window, model: model)
        #expect(delegate.windowShouldClose(window))
        let copy = try await bench.edit("notes.txt", in: model)
        #expect(delegate.windowShouldClose(window))
        model.editSession.delete(["notes.txt"])
        model.editSession.revert()
        bench.disk.isFull = true
        try Self.write("two", to: copy.documentURL)
        bench.answers = [Prompt.KeepChoice.cancel]
        #expect(!delegate.windowShouldClose(window))
        try await Self.until { !bench.asked.isEmpty }
        #expect(copy.isUnresolved && !model.externalEdits.isClosed)
    }

    /// Letting go of an archive hands its files over; taking it back takes them back.
    @Test func theArchivesSessionOwnsItsFiles() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let model = try await bench.open()
        let copy = try await bench.edit("notes.txt", in: model)
        let app = AppState()
        app.browser = model
        #expect(!model.externalEdits.isClosed)
        app.browser = nil
        #expect(model.externalEdits.isClosed && bench.library.kept.map(\.id) == [copy.id])
        app.browser = model
        #expect(model.externalEdits.copies.map(\.id) == [copy.id] && bench.library.kept.isEmpty)
        app.browser = nil
    }

    // MARK: - Editors

    /// A script's usual app runs it, and a web page's shows it: neither edits.
    @Test func onlyAppsThatEditAreOffered() {
        let terminal: [[String: Any]] = [["CFBundleTypeRole": "Shell", "LSItemContentTypes": ["com.apple.terminal.shell-script", "public.unix-executable"]]]
        let browser: [[String: Any]] = [["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.html"]]]
        let editor: [[String: Any]] = [["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["com.adobe.pdf"]],
                                       ["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.plain-text"]]]
        let old: [[String: Any]] = [["CFBundleTypeRole": "Editor", "CFBundleTypeExtensions": ["CSV"]]]
        #expect(!EditorApps.edits(terminal, .shellScript, ext: "sh"))
        #expect(!EditorApps.edits(browser, .html, ext: "html"))
        #expect(EditorApps.edits(editor, .shellScript, ext: "sh"))
        #expect(!EditorApps.edits(editor, .pdf, ext: "pdf"))
        #expect(EditorApps.edits(old, .commaSeparatedText, ext: "csv"))
    }

    /// Cancel answers Escape; the answer that loses nothing answers Return.
    @Test func theSafeAnswerIsTheDefault() {
        let file = URL(filePath: "/tmp/notes.txt")
        for conflict in [ExternalEdits.Conflict.changed, .renamed(from: "a.txt"), .deleted, .archiveChanged] {
            let prompt = Prompt.externalConflict(conflict, name: "notes.txt", keptAs: "notes 2.txt", archive: "A.zip", existing: nil, incoming: file)
            #expect(prompt.choices.first?.role == .cancel)
            #expect(prompt.choices.last?.role == .primary)
            #expect(prompt.choices.count == (conflict == .deleted ? 2 : 3))
        }
        let closing = Prompt.keepExternalEdits(["notes.txt"], archive: "A.zip")
        #expect(closing.choices[Prompt.KeepChoice.cancel].role == .cancel)
        #expect(closing.choices[Prompt.KeepChoice.keep].role == .primary)
    }
}
