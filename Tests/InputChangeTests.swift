import AppKit
import SwiftUI
import Testing
@testable import Stow

/// Files that change between being added to an archive and being written into it (#565).
@Suite("Files that change after they're added", .serialized)
@MainActor
struct InputChangeTests {
    /// Stands in for the person who's asked.
    final class Person {
        var prompts: [Prompt] = []
        var agrees = true
        /// Runs while the question is on screen.
        var meanwhile: () throws -> Void = {}

        func answer(_ prompt: Prompt, _: NSWindow?) async -> Prompt.Answer {
            prompts.append(prompt)
            do { try meanwhile() } catch { Issue.record(error) }
            let wanted = prompt.choices.firstIndex { $0.role == (agrees ? .primary : .cancel) }
            return .init(choice: wanted ?? 0, suppress: false)
        }
    }

    private struct Place {
        let folder: TemporaryFolder
        var out: URL { folder.url.appending(path: "Out", directoryHint: .isDirectory) }

        init(_ files: [String: String] = [:]) throws {
            folder = try TemporaryFolder()
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            for (path, text) in files { try write(text, to: path) }
        }

        subscript(_ path: String) -> URL { folder.url.appending(path: path) }

        /// In place, as an editor that keeps the file does, or as a new file under the same name.
        func write(_ text: String, to path: String, replacing: Bool = false) throws {
            try FileManager.default.createDirectory(at: self[path].deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: self[path], options: replacing ? .atomic : [])
        }

        /// The date of `path`, to put it back after a change.
        func date(_ path: String) throws -> Date {
            try #require(try FileManager.default.attributesOfItem(atPath: self[path].path)[.modificationDate] as? Date)
        }
        func setDate(_ date: Date, of path: String) throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: self[path].path)
        }

        func link(_ path: String, to target: String) throws {
            try? FileManager.default.removeItem(at: self[path])
            try FileManager.default.createSymbolicLink(at: self[path], withDestinationURL: self[target])
        }

        var written: [String] { TemporaryFolder.contents(of: out) }
        func cleanUp() { folder.cleanUp() }
    }

    private func draft(_ place: Place, _ paths: String...) async -> ArchiveDraft {
        let draft = ArchiveDraft(options: Self.options, rules: { PackExclusions() })
        await draft.add(paths.map { place[$0] })
        return draft
    }

    private static let options: PackOptions = {
        var options = PackOptions()
        options.audience = .mac
        options.format = .zip
        return options
    }()

    /// What the Pack window does with `request`, up to the archive on disk.
    private func pack(_ request: PackRequest, in place: Place) async throws(EngineError) -> URL {
        let job = PackPlan(request: request, options: Self.options, name: "Made", destination: place.out).job()
        return try await ArchiveCreation.run(job.items, totalBytes: job.totalBytes, attributes: job.attributes, request: job.request,
                                             named: job.name, in: job.destination, onProgress: { _ in }).placed[0]
    }

    private func text(of path: String, in archive: URL, _ place: Place) async throws -> String {
        let operation = try await ArchiveEngine.shared.extract(archive, paths: []) { _ in }
        defer { ArchiveEngine.shared.discard(operation) }
        let folder = place["Read " + UUID().uuidString]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await ArchiveEngine.shared.receive(operation, into: folder)
        return try String(contentsOf: folder.appending(path: path), encoding: .utf8)
    }

    // MARK: - What counts as a change

    @Test func whatCountsAsAnotherVersion() throws {
        let place = try Place(["a.txt": "12345", "b.txt": "12345", "Folder/x": "x", "Folder/.DS_Store": "1"])
        defer { place.cleanUp() }
        func changes(_ path: String, _ change: () throws -> Void) throws -> Bool {
            let before = try #require(InputRevision(at: place[path].path))
            try change()
            return !before.allows(try #require(InputRevision(at: place[path].path)), at: place[path].path)
        }
        #expect(try !changes("a.txt") {})
        #expect(try changes("a.txt") { try place.write("54321", to: "a.txt") }, "as long as before")
        let date = try place.date("a.txt")
        #expect(try changes("a.txt") {
            try place.write("99999", to: "a.txt", replacing: true)
            try place.setDate(date, of: "a.txt")
        }, "another file, as long and as old")
        #expect(try !changes("b.txt") {
            let tag = Array("tag".utf8)
            setxattr(place["b.txt"].path, "com.apple.metadata:_kMDItemUserTags", tag, tag.count, 0, 0)
            chmod(place["b.txt"].path, 0o600)
        }, "Finder writes to a file's details when it's merely opened")
        #expect(try !changes("Folder") { try place.write("y", to: "Folder/y") })
        #expect(try !changes("Folder/.DS_Store") { try place.write("22", to: "Folder/.DS_Store") })
        try place.link("link", to: "a.txt")
        #expect(try changes("link") { try place.link("link", to: "b.txt") })
        #expect(try changes("b.txt") { try place.link("b.txt", to: "a.txt") })
    }

    // MARK: - New archives

    @Test(.enabled(if: SevenZip.bundled() != nil))
    func aDraftAsksOnceAndPacksWhatWasAgreedTo() async throws {
        let place = try Place(["a.txt": "12345", "b.txt": "12345"])
        defer { place.cleanUp() }
        let draft = await draft(place, "a.txt", "b.txt"), person = Person()
        defer { draft.close() }
        draft.selection = ["b.txt"]
        try place.write("another text", to: "a.txt", replacing: true)

        // No: everything stays as it was.
        person.agrees = false
        draft.quitAfterSave = true
        await draft.prepareSave(present: person.answer)?.value
        #expect(draft.packRequest == nil && draft.problem == nil && draft.canSave && !draft.quitAfterSave)
        #expect(draft.files.map(\.size) == [5, 5] && draft.selection == ["b.txt"] && draft.undoManager.canUndo)
        let prompt = try #require(person.prompts.first)
        #expect(prompt.title.contains("a.txt") && !prompt.title.contains("b.txt"))
        #expect(prompt.details.count == 2 && prompt.details[0].value.contains("5") && prompt.details[1].value.contains("12"))

        // Yes: the window opens with the new size.
        person.agrees = true
        await draft.prepareSave(present: person.answer)?.value
        #expect(person.prompts.count == 2)
        let request = try #require(draft.packRequest)
        #expect(request.files.map(\.size) == [12, 5] && draft.files.map(\.size) == [12, 5] && draft.selection == ["b.txt"])
        let archive = try await pack(request, in: place)
        #expect(try await text(of: "a.txt", in: archive, place) == "another text")
        #expect(try await text(of: "b.txt", in: archive, place) == "12345")

        // Agreed to is agreed to, also once Undo has brought back the older list.
        draft.packRequest = nil
        draft.removeSelection()
        draft.undoManager.undo()
        #expect(draft.files.map(\.size) == [12, 5])
        await draft.prepareSave(present: person.answer)?.value
        #expect(person.prompts.count == 2 && draft.packRequest != nil)
    }

    @Test func whatIsGoneOrSomethingElseIsNamedAndNotFollowed() async throws {
        let place = try Place(["a.txt": "a", "b.txt": "b", "Folder/x.txt": "x", "Elsewhere/x.txt": "secret"])
        defer { place.cleanUp() }
        let person = Person()
        for (name, change) in [
            ("a.txt", { try FileManager.default.removeItem(at: place["a.txt"]) }),
            ("a.txt", { try place.link("a.txt", to: "Elsewhere/x.txt") }),
            ("Folder", { try place.link("Folder", to: "Elsewhere") }),
        ] as [(String, () throws -> Void)] {
            try? FileManager.default.removeItem(at: place["Folder"])
            try? FileManager.default.removeItem(at: place["a.txt"])
            try place.write("a", to: "a.txt")
            try place.write("x", to: "Folder/x.txt")
            let draft = await draft(place, "a.txt", "b.txt", "Folder")
            defer { draft.close() }
            #expect(draft.files.count == 4)
            try change()
            await draft.prepareSave(present: person.answer)?.value
            #expect(draft.packRequest == nil && draft.files.count == 4 && draft.canSave)
            #expect(draft.problem?.contains("“\(name)”") == true && draft.problem?.contains("x.txt") == false, "\(draft.problem ?? "")")
            // Without it, the rest can go.
            draft.selection = [name]
            draft.removeSelection()
            await draft.prepareSave(present: person.answer)?.value
            #expect(draft.packRequest != nil && draft.problem == nil)
        }
        #expect(person.prompts.isEmpty, "There's no version to agree to")
    }

    /// Between the answer and the reading, in every way an archive is made.
    @Test(.enabled(if: SevenZip.bundled() != nil), arguments: [PackFormat.zip, .tarGz, .dmg])
    func aChangeRightBeforeTheFileIsReadStopsThePack(format: PackFormat) async throws {
        let place = try Place(["Project/a.txt": "12345", "secret": "54321"])
        defer { place.cleanUp() }
        for change in ["edit", "link"] {
            try? FileManager.default.removeItem(at: place["Project/a.txt"])
            try place.write("12345", to: "Project/a.txt")
            let draft = await draft(place, "Project"), person = Person()
            defer { draft.close() }
            await draft.prepareSave(present: person.answer)?.value
            let request = try #require(draft.packRequest)
            let items = request.report(options: Self.options).items
            if change == "edit" { try place.write("67890", to: "Project/a.txt") } else { try place.link("Project/a.txt", to: "secret") }
            let error = await expectEngineFailure(.inputChanged) {
                _ = try await ArchiveCreation.run(
                    items, totalBytes: 5, attributes: false,
                    request: CreateRequest(operationID: UUID().uuidString, archiveName: "Made", format: format, level: .fastest,
                                           password: nil, volumeSize: nil, keepsMacMetadata: false, verify: false),
                    named: "Made", in: place.out, onProgress: { _ in })
            }
            #expect(error?.message.contains("a.txt") == true)
            #expect(place.written.isEmpty)
            draft.packRequest = nil
            draft.beganSaving()
            draft.finishedSaving(.failure(error ?? EngineError(.failed)))
            #expect(draft.problem?.contains("a.txt") == true && draft.files.count == 2 && draft.canSave)
        }
    }

    /// A log that's written to all the time still gets in, once someone said so.
    @Test func theLastAnswerTakesTheFileAsItIsThen() async throws {
        let place = try Place(["server.log": "1", "b.txt": "b"])
        defer { place.cleanUp() }
        let draft = await draft(place, "server.log", "b.txt"), person = Person()
        defer { draft.close() }
        await draft.prepareSave(present: person.answer)?.value
        let request = try #require(draft.packRequest)
        #expect(await draft.reviewed(request.files, present: person.answer) == request.files && person.prompts.isEmpty)

        try place.write("1\n2", to: "server.log")
        person.meanwhile = { try place.write("1\n2\n3", to: "server.log") }
        let files = try #require(await draft.reviewed(request.files, present: person.answer))
        #expect(person.prompts.count == 1)
        let expected = files.map { TreeStream.Item(source: $0.source!, path: $0.path, expected: $0.revision) }
        func allowed(_ path: String) throws -> Bool {
            var info = stat()
            #expect(lstat(place[path].path, &info) == 0)
            return try #require(expected.first { $0.path == path }).allows(info)
        }
        #expect(try allowed("server.log") && allowed("b.txt"))
        try place.write("c", to: "b.txt")
        #expect(try !allowed("b.txt"), "Nobody was asked about this one")
        try place.link("server.log", to: "b.txt")
        #expect(try !allowed("server.log"), "Not whatever a link leads to")

        person.agrees = false
        #expect(await draft.reviewed(request.files, present: person.answer) == nil)
    }

    @Test func aDraftCanBeClosedWhileItsFilesAreLookedAt() async throws {
        let place = try Place(["a.txt": "a"])
        defer { place.cleanUp() }
        let draft = await draft(place, "a.txt"), person = Person()
        let task = draft.prepareSave(present: person.answer)
        #expect(draft.isReviewing && !draft.canSave && draft.prepareSave(present: person.answer) == nil)
        draft.close()
        await task?.value
        #expect(!draft.isReviewing && draft.packRequest == nil && person.prompts.isEmpty)
    }

    /// The question is a sheet of the draft's window, and the Pack window the next one.
    @Test func thePackWindowFollowsTheQuestion() async throws {
        let place = try Place(["a.txt": "a"])
        defer { place.cleanUp() }
        let draft = await draft(place, "a.txt")
        defer { draft.close() }
        let window = TestWindow(ArchiveDraftView(draft: draft).environment(AppState()), size: CGSize(width: 980, height: 620))
        defer { window.close() }
        try await window.orderIn()
        let shown = try #require(window.root.window)
        try place.write("changed", to: "a.txt")
        draft.prepareSave { prompt, _ in await Prompts.present(prompt, on: shown) }
        try await window.wait("the question") { shown.attachedSheet != nil }
        #expect(draft.packRequest == nil && !draft.allowDiscardOrSave(), "Closing waits for the answer")
        let question = try #require(shown.attachedSheet)
        let enter = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: question.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        try await window.settle()
        #expect(question.performKeyEquivalent(with: enter))
        try await window.wait("the Pack window") { draft.packRequest != nil && shown.attachedSheet.map { $0 !== question } == true }
        draft.packRequest = nil
        try await window.wait("closed") { shown.attachedSheet == nil }
    }

    // MARK: - Archives that are there already

    private func archive(_ place: Place) async throws -> URL {
        try place.write("old", to: "old.txt")
        return try await ArchiveCreation.run(
            [.init(source: place["old.txt"], path: "old.txt")], totalBytes: 3, attributes: false,
            request: CreateRequest(operationID: UUID().uuidString, archiveName: "A", format: .zip, level: .balanced,
                                   password: nil, volumeSize: nil, keepsMacMetadata: false, verify: false),
            named: "A", in: place.out, onProgress: { _ in }).placed[0]
    }

    @Test(.enabled(if: SevenZip.bundled() != nil), arguments: [false, true])
    func savingAsksAboutAddedFilesThatChanged(asACopy: Bool) async throws {
        let place = try Place(["new.txt": "first", "Folder/x.txt": "x"])
        defer { place.cleanUp() }
        let url = try await archive(place), before = try Data(contentsOf: url), person = Person()
        let session = EditSession(base: try await ArchiveEngine.shared.list(url), url: url)
        session.undoManager = UndoManager()
        #expect(session.add([place["new.txt"], place["Folder"]], into: ""))
        try place.write("other", to: "new.txt")
        let copy = place["Copy.zip"]
        func save() async -> Bool {
            asACopy ? await session.saveCopy(to: copy, password: nil, present: person.answer)
                : await session.save(password: nil, present: person.answer)
        }

        person.agrees = false
        #expect(await !save())
        #expect(session.isEdited && !session.isSaving && session.message == nil && session.undoManager?.canUndo == true)
        #expect(try Data(contentsOf: url) == before && !FileManager.default.fileExists(atPath: copy.path))
        #expect(person.prompts.count == 1 && person.prompts[0].title.contains("new.txt"))

        // One that's gone, with everything in it: named once, and nothing to agree to.
        try FileManager.default.moveItem(at: place["Folder"], to: place["Moved"])
        #expect(await !save())
        #expect(session.message?.contains("“Folder”") == true && session.message?.contains("x.txt") == false && person.prompts.count == 1)
        #expect(try Data(contentsOf: url) == before && session.isEdited)
        try FileManager.default.moveItem(at: place["Moved"], to: place["Folder"])
        session.message = nil

        try place.write("a longer one", to: "new.txt", replacing: true)
        person.agrees = true
        #expect(await save(), "\(session.message ?? "")")
        let saved = asACopy ? copy : url
        #expect(try await text(of: "new.txt", in: saved, place) == "a longer one")
        #expect(try await text(of: "Folder/x.txt", in: saved, place) == "x")
        #expect(try await text(of: "old.txt", in: saved, place) == "old")
        if asACopy { #expect(try Data(contentsOf: url) == before) }
    }

    @Test(.enabled(if: SevenZip.bundled() != nil))
    func aChangeWhileSavingKeepsTheOriginal() async throws {
        let place = try Place(["new.txt": "first"])
        defer { place.cleanUp() }
        let url = try await archive(place), before = try Data(contentsOf: url)
        let item = TreeStream.Item(source: place["new.txt"], path: "item", expected: InputRevision(at: place["new.txt"].path))
        try place.write("other", to: "new.txt")
        await expectEngineFailure(.inputChanged) {
            _ = try await ArchiveSaver.save(archive: url, operations: [
                .importItems(destinationFolder: "", items: [.init(name: "new.txt", source: "item")], replacing: []),
            ], items: [item])
        }
        #expect(try Data(contentsOf: url) == before)
        #expect(place.written == ["A.zip"])
    }

    /// Dragging out of an edited archive makes a copy with the edits in it, and leaves the edits as they are.
    @Test(.enabled(if: SevenZip.bundled() != nil))
    func aCopyForADragAsksToo() async throws {
        let place = try Place(["new.txt": "first"])
        defer { place.cleanUp() }
        let url = try await archive(place), person = Person()
        let session = EditSession(base: try await ArchiveEngine.shared.list(url), url: url)
        #expect(session.add([place["new.txt"]], into: ""))
        try place.write("a longer one", to: "new.txt")
        var changes = 0
        session.onChange = { changes += 1 }
        let items = try await session.itemsForTransfer(present: person.answer)
        #expect(person.prompts.count == 1 && changes == 0 && session.isEdited)
        let copy = place["Copy.zip"]
        _ = try await session.copyForTransfer(to: copy, items: items, password: nil)
        #expect(try await text(of: "new.txt", in: copy, place) == "a longer one")
        person.agrees = false
        await expectEngineFailure(.cancelled) { _ = try await session.itemsForTransfer(present: person.answer) }
    }

    // MARK: - Try Again

    @Test(.enabled(if: SevenZip.bundled() != nil))
    func separateArchivesTakeTheChangedFileWhenTriedAgain() async throws {
        let place = try Place(["a.txt": "12345", "b.txt": "b"])
        defer { place.cleanUp() }
        let draft = await draft(place, "a.txt", "b.txt"), person = Person()
        defer { draft.close() }
        await draft.prepareSave(present: person.answer)?.value
        let request = try #require(draft.packRequest)
        try place.write("67890", to: "a.txt")
        let queue = SeparatePackQueue()
        queue.start(PackPlan(request: request, options: Self.options, name: "", destination: place.out).separateJobs(),
                    cleanupDirectory: nil, cleanupOnlyOnSuccess: false, cleaned: { _ in }, completion: { _ in })
        func finish() async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while queue.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(!queue.isRunning)
        }
        try await finish()
        guard case .failed(let failure) = queue.rows[0].phase else { Issue.record("\(queue.rows)"); return }
        #expect(failure.code.description == "PCK-161" && failure.action == .tryAgain && failure.advice.contains("a.txt"))
        #expect(queue.rows[1].phase == .completed && place.written == ["b.zip"])
        queue.retry(queue.rows[0].id)
        try await finish()
        #expect(queue.rows[0].phase == .completed)
        #expect(try await text(of: "a.txt", in: place.out.appending(path: "a.zip"), place) == "67890")
    }
}
