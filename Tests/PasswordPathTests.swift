import AppKit
import SwiftUI
import Testing
@testable import Stow

nonisolated private let secret = "swordfish"

extension VaultTests {
    /// Every place that asks for a password, while another window saves or removes that password (#324).
    /// The archives are real, the questions are shown in a real sheet, and nobody answers them.
    @Suite("Every password question follows", .serialized,
           .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
    @MainActor
    struct PasswordPathTests {
        nonisolated enum Path: String, CaseIterable {
            case open, unlock, preview, extract, extractZIP, save, batch, batchZIP, verify, verifySeveral

            var purpose: PasswordPrompt.Question.Purpose {
                switch self {
                case .open: .open
                case .unlock, .preview: .unlock
                case .extract, .save: .extract
                case .batch: .batchExtract
                // A ZIP's items can each have a password of their own, so it's asked for by item.
                case .extractZIP, .batchZIP: .zipEntry
                case .verify: .verify
                case .verifySeveral: .batchVerify
                }
            }
            var fileName: String { self == .extractZIP || self == .batchZIP ? "locked.zip" : "locked.7z" }
            var options: [String] {
                switch self {
                case .open: ["-mhe=on"]
                case .extractZIP, .batchZIP: ["-mem=AES256"]
                default: []
                }
            }
        }

        @Test(arguments: Path.allCases)
        func aPasswordSavedElsewhereAnswersIt(_ path: Path) async throws {
            let scene = try Scene(path)
            defer { scene.close() }
            let isIn = try await scene.start(path)
            let question = try await scene.question()
            #expect(question.purpose == path.purpose && !question.isRetry)
            #expect(!isIn())
            ArchivePasswordVault.remember(secret, for: scene.archive)
            try await scene.wait { isIn() && scene.prompt.question == nil && scene.window.window.attachedSheet == nil }
        }

        /// Not where Stow asks each time, not with a password that was removed again, and not under
        /// someone's typing.
        @Test(arguments: Path.allCases)
        func otherwiseItKeepsAsking(_ path: Path) async throws {
            let scene = try Scene(path)
            defer { scene.close() }
            let isIn = try await scene.start(path)
            let question = try await scene.question()

            scene.unlocksAutomatically = false
            ArchivePasswordVault.remember(secret, for: scene.archive)
            try await scene.window.settle()
            #expect(scene.prompt.question == question)
            ArchivePasswordVault.wipe()
            scene.unlocksAutomatically = true

            ArchivePasswordVault.remember(secret, for: scene.archive)
            ArchivePasswordVault.remove(try ArchivePasswordVault.entries())
            try await scene.window.settle()
            #expect(scene.prompt.question == question)

            try scene.window.type("half", in: scene.window.window.attachedSheet)
            try await scene.window.settle()
            ArchivePasswordVault.remember(secret, for: scene.archive)
            try await scene.window.settle()
            #expect(scene.prompt.question == question && !isIn())
            scene.prompt.answer(nil, to: question.id)
            try await scene.wait { scene.prompt.question == nil && scene.window.window.attachedSheet == nil }
        }

        /// Saving edits makes the archive another file. Its saved password still opens it, whether it was
        /// there before or was saved while the question was up, and there's one entry, with its name.
        @Test(arguments: [true, false])
        func savingEditsKeepsTheSavedPasswordWithTheArchive(isSavedBefore: Bool) async throws {
            let scene = try Scene(.save)
            defer { scene.close() }
            let before = try #require(ArchivePasswordIdentity.make(url: scene.archive))
            func save() throws {
                ArchivePasswordVault.remember(secret, for: scene.archive)
                try ArchivePasswordVault.update(try #require(ArchivePasswordVault.entries().first), name: "Northwind")
            }
            if isSavedBefore { try save() }
            let isIn = try await scene.start(.save)
            if !isSavedBefore {
                _ = try await scene.question()
                try save()
            }
            try await scene.wait { isIn() }
            #expect(ArchivePasswordIdentity.make(url: scene.archive) != before)
            #expect(ArchivePasswordVault.recalled(for: scene.archive) == secret)
            #expect(try ArchivePasswordVault.entries().map(\.displayName) == ["Northwind"])
        }

        /// The entry was saved when Stow remembered passwords. That it doesn't any more isn't a reason to lose it.
        @Test func aSavedPasswordStaysWithTheArchiveEvenIfNoneIsRememberedNow() async throws {
            let scene = try Scene(.save)
            defer { scene.close() }
            ArchivePasswordVault.remember(secret, for: scene.archive)
            scene.settings.set(false, for: SettingsKeys.rememberPasswords)
            let isIn = try await scene.start(.save)
            try await scene.wait { isIn() }
            #expect(ArchivePasswordVault.recalled(for: scene.archive) == secret)
            #expect(try ArchivePasswordVault.entries().count == 1)
        }

        @Test func aPasswordTypedToSaveEditsIsSavedWithTheChangedArchive() async throws {
            let scene = try Scene(.save)
            defer { scene.close() }
            let isIn = try await scene.start(.save)
            let question = try await scene.question()
            scene.prompt.answer(secret, to: question.id)
            try await scene.wait { isIn() }
            #expect(ArchivePasswordVault.recalled(for: scene.archive) == secret)
            #expect(try ArchivePasswordVault.entries().count == 1)
        }

        /// It would have gone along with the saved archive, beside the one that opens it.
        @Test func aSavedPasswordThatSavingRefusesIsNotKeptForTheArchive() async throws {
            let scene = try Scene(.save)
            defer { scene.close() }
            ArchivePasswordVault.remember("stale", for: scene.archive)
            let isIn = try await scene.start(.save)
            let question = try await scene.question()
            #expect(question.isRetry && question.refused == ["stale"])
            scene.prompt.answer(secret, to: question.id)
            try await scene.wait { isIn() }
            let entries = try ArchivePasswordVault.entries()
            #expect(entries.compactMap(ArchivePasswordVault.passwordForPacking) == [secret])
            #expect(ArchivePasswordVault.recalled(for: scene.archive) == secret)
        }

        /// A typo stayed with the window, and every later Save failed with it without asking. Here the save
        /// fails because the archive changed meanwhile, which needs no alert.
        @Test func aPasswordThatDidNotSaveAnythingIsAskedForAgain() async throws {
            let scene = try Scene(.save)
            defer { scene.close() }
            let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(scene.archive), url: scene.archive),
                                     installerCanvas: .ready(nil))
            model.passwords = PasswordHook(prompt: scene.prompt)
            model.editSession.delete(["Docs/plan.txt"])
            let save = Task { await model.saveEdits() }
            let question = try await scene.question()
            let file = try FileHandle(forWritingTo: scene.archive)
            try file.seekToEnd()
            try file.write(contentsOf: Data("changed".utf8))
            try file.close()
            scene.prompt.answer("not it", to: question.id)
            #expect(await save.value == false)
            #expect(model.level.password == nil)
            #expect(try ArchivePasswordVault.entries().isEmpty)
        }
    }
}

/// One locked archive outside the temporary folder, an empty store of saved passwords, and a window
/// that shows the questions.
@MainActor
private final class Scene {
    let folder: VaultableFolder
    let archive: URL
    let window: HostedWindow
    let app = AppState()
    var prompt: PasswordPrompt { app.passwords }
    var unlocksAutomatically = true {
        didSet { settings.set(unlocksAutomatically, for: SettingsKeys.automaticallyUnlockArchives) }
    }

    private let previousStore = ArchivePasswordVault.store
    let settings: TestSettings
    private let out: URL

    init(_ path: VaultTests.PasswordPathTests.Path) throws {
        folder = try VaultableFolder()
        archive = folder.url.appending(path: path.fileName)
        window = HostedWindow(Color.clear.passwordSheet(app.passwords), size: CGSize(width: 640, height: 480))
        out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        settings = TestSettings([SettingsKeys.rememberPasswords: true, SettingsKeys.automaticallyUnlockArchives: true,
                                 "StowExtractFolder": out.path])
        ArchivePasswordVault.store = MemoryArchivePasswordStore()

        let docs = folder.url.appending(path: "Docs")
        for url in [docs, out] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        try Data("top secret".utf8).write(to: docs.appending(path: "secret.txt"))
        try Data("also secret".utf8).write(to: docs.appending(path: "plan.txt"))
        let process = Process()
        process.executableURL = try #require(SevenZip.bundled()).executable
        process.arguments = ["a", "-bso0", "-bsp0", "-p\(secret)"] + path.options + [archive.path, "Docs"]
        process.currentDirectoryURL = folder.url
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    func close() {
        if let question = prompt.question { prompt.answer(nil, to: question.id) }
        app.browser?.cancelActivity()
        window.close()
        ArchivePasswordVault.store = previousStore
        settings.close()
        folder.cleanUp()
    }

    /// Does what `path` does in the app. The result says whether it got in.
    func start(_ path: VaultTests.PasswordPathTests.Path) async throws -> () -> Bool {
        if path == .open {
            app.open(archive)
            return { [app] in app.browser?.archive.files.count == 2 }
        }
        let hook = PasswordHook(prompt: prompt)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(archive), url: archive), installerCanvas: .ready(nil))
        model.passwords = hook
        let entry = try #require(model.archive.entry(at: "Docs/secret.txt"))
        let extracted = out
        func isExtracted() -> Bool {
            FileManager.default.enumerator(atPath: extracted.path)?.contains { ($0 as? String)?.hasSuffix("secret.txt") == true } == true
        }
        switch path {
        case .open: fatalError("handled above")
        case .unlock:
            model.unlockArchive()
            return { model.level.password == secret }
        case .preview:
            let read = Task { try await String(contentsOf: model.previewFile(for: entry, in: model.archive), encoding: .utf8) }
            var words: String?
            Task { words = try? await read.value }
            return { words == "top secret" }
        case .extract, .extractZIP:
            model.select([entry.id])
            model.run(.extract)
            return { isExtracted() && model.activity?.phase == .done }
        case .save:
            model.editSession.delete(["Docs/plan.txt"])
            var isSaved = false
            Task { isSaved = await model.saveEdits() }
            return { isSaved && model.archive.files.map(\.path) == ["Docs/secret.txt"] }
        case .batch, .batchZIP:
            let queue = BatchQueue()
            queue.passwords = hook
            queue.aftercare = { _, _ in }
            queue.enqueue([archive], into: out)
            return { isExtracted() && queue.summary.completed == 1 }
        case .verify, .verifySeveral:
            let queue = VerifyQueue()
            queue.passwords = hook
            queue.enqueue([path == .verify ? try #require(model.checkOfSavedArchive()) : .init(url: archive)])
            return { if case .passed = queue.jobs.first?.phase { model.archive.name == "locked.7z" } else { false } }
        }
    }

    /// The question once its sheet is up.
    func question() async throws -> PasswordPrompt.Question {
        try await wait { prompt.question != nil && window.window.attachedSheet != nil }
        return try #require(prompt.question)
    }

    func wait(sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }
}

extension VaultTests {
    /// What becomes of a saved password around a question, without an archive to read.
    @Suite("Saved passwords while an archive is being read", .serialized)
    @MainActor
    struct PasswordTimingTests {
        /// The two loops that ask: one archive's, and a batch's.
        nonisolated enum Loop: String, CaseIterable { case archive, batch }

        /// Runs `read` through `loop` over a store of its own, and hands the test the archive.
        private func with(_ body: (URL, PasswordPrompt) async throws -> Void) async throws {
            let folder = try VaultableFolder()
            let settings = TestSettings([SettingsKeys.rememberPasswords: true, SettingsKeys.automaticallyUnlockArchives: true])
            let previous = ArchivePasswordVault.store
            ArchivePasswordVault.store = MemoryArchivePasswordStore()
            defer {
                ArchivePasswordVault.store = previous
                settings.close()
                folder.cleanUp()
            }
            let archive = folder.url.appending(path: "locked.7z")
            try Data("bytes".utf8).write(to: archive)
            try await body(archive, PasswordPrompt())
        }

        private func run(_ loop: Loop, _ url: URL, _ hook: PasswordHook, known: String? = nil,
                         _ read: @escaping (String?) throws -> Void) -> Task<Void, any Error> {
            Task {
                switch loop {
                case .archive: _ = try await hook.retrying("locked.7z", known: known, vaultURL: url) { try read($0) }
                case .batch: try await BatchPasswordSession().retrying(url, known: known, passwords: hook) { try read($0) }
                }
            }
        }

        private var saved: [String] {
            ((try? ArchivePasswordVault.entries()) ?? []).compactMap(ArchivePasswordVault.passwordForPacking)
        }

        /// Settings says a removed password is gone. The window that still knows it goes on using it,
        /// but must not save it again.
        @Test(arguments: Loop.allCases)
        func aRemovedPasswordStaysRemovedUntilItIsTypedAgain(_ loop: Loop) async throws {
            try await with { url, prompt in
                let hook = PasswordHook(prompt: prompt)
                func read(_ password: String?) throws {
                    guard password == "one" else { throw EngineError(.passwordRequired) }
                }
                ArchivePasswordVault.remember("one", for: url)
                try await run(loop, url, hook, known: "one", read).value
                #expect(saved == ["one"])
                ArchivePasswordVault.wipe()
                try await run(loop, url, hook, known: "one", read).value
                #expect(saved.isEmpty)

                let asking = run(loop, url, hook, read)
                let question = try await nextQuestion(from: prompt)
                prompt.answer("one", to: question.id)
                try await asking.value
                #expect(saved == ["one"])
            }
        }

        @Test(arguments: Loop.allCases)
        func removingItWhileItIsUsedIsFinalToo(_ loop: Loop) async throws {
            try await with { url, prompt in
                ArchivePasswordVault.remember("one", for: url)
                try await run(loop, url, PasswordHook(prompt: prompt)) { password in
                    guard password == "one" else { throw EngineError(.passwordRequired) }
                    ArchivePasswordVault.remove((try? ArchivePasswordVault.entries()) ?? [])
                }.value
                #expect(saved.isEmpty && prompt.question == nil)
            }
        }

        /// Another window saves it while this one is still finding out that it needs one: nobody is
        /// asked, and no window comes forward for it.
        @Test(arguments: Loop.allCases)
        func aPasswordSavedMeanwhileIsUsedWithoutAsking(_ loop: Loop) async throws {
            try await with { url, prompt in
                var tried: [String?] = []
                var asked = 0
                let hook = PasswordHook(prompt: prompt, whenAsked: { asked += 1 })
                try await run(loop, url, hook) { password in
                    tried.append(password)
                    if password == nil { ArchivePasswordVault.remember("one", for: url) }
                    guard password == "one" else { throw EngineError(.passwordRequired) }
                }.value
                #expect(tried == [nil, "one"] && asked == 0)
            }
        }

        /// A batch can be a while with an archive before it needs the password.
        @Test func aBatchDoesNotUseOneThatWasRemovedMeanwhile() async throws {
            try await with { url, prompt in
                ArchivePasswordVault.remember("one", for: url)
                var tried: [String?] = []
                let batch = run(.batch, url, PasswordHook(prompt: prompt)) { password in
                    tried.append(password)
                    if password == nil { ArchivePasswordVault.wipe() }
                    guard password == "typed" else { throw EngineError(.passwordRequired) }
                }
                let question = try await nextQuestion(from: prompt)
                #expect(tried == [nil] && !question.isRetry)
                prompt.answer("typed", to: question.id)
                try await batch.value
                #expect(saved == ["typed"])
            }
        }

        /// Every window saves what works for it, also when that's saved already. That mustn't answer a
        /// question the same password was just refused for; a different one does.
        @Test(arguments: Loop.allCases)
        func aRefusedPasswordIsNotTriedAgain(_ loop: Loop) async throws {
            try await with { url, prompt in
                let window = HostedWindow(Color.clear.passwordSheet(prompt), size: CGSize(width: 640, height: 480))
                defer { window.close() }
                var tried: [String?] = []
                let asking = run(loop, url, PasswordHook(prompt: prompt), known: "one") { password in
                    tried.append(password)
                    guard password == "two" else { throw EngineError(.wrongPassword) }
                }
                let question = try await nextQuestion(from: prompt)
                try await window.wait { window.window.attachedSheet != nil }
                ArchivePasswordVault.remember("one", for: url)
                try await window.settle()
                #expect(prompt.question == question && saved == ["one"])
                ArchivePasswordVault.remember("two", for: url)
                try await asking.value
                #expect(tried.compactMap(\.self) == ["one", "two"] && saved == ["two"])
            }
        }

        /// The old one is refused just as another window saves the new one: the new one stays, and is used.
        @Test(arguments: Loop.allCases)
        func rejectingTheOldOneKeepsTheNewOne(_ loop: Loop) async throws {
            try await with { url, prompt in
                ArchivePasswordVault.remember("old", for: url)
                try await run(loop, url, PasswordHook(prompt: prompt)) { password in
                    if password == "old" { ArchivePasswordVault.remember("new", for: url) }
                    guard password == "new" else { throw EngineError(.wrongPassword) }
                }.value
                #expect(saved == ["new"] && prompt.question == nil)
            }
        }

        /// The items of a ZIP can have different passwords. The saved one answers for those it opens,
        /// asks properly for the others, and stays saved.
        @Test(.enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
        func aZIPWithTwoPasswordsAsksOnlyForTheOther() async throws {
            try await with { url, prompt in
                let folder = url.deletingLastPathComponent()
                let archive = folder.appending(path: "mixed.zip")
                for (name, password) in [("a.txt", "one"), ("b.txt", "two"), ("c.txt", "one")] {
                    try Data(name.utf8).write(to: folder.appending(path: name))
                    let zip = Process()
                    zip.executableURL = URL(filePath: "/usr/bin/zip")
                    zip.currentDirectoryURL = folder
                    zip.arguments = ["-q", "-P", password, archive.lastPathComponent, name]
                    try zip.run()
                    zip.waitUntilExit()
                    try #require(zip.terminationStatus == 0)
                }
                let out = folder.appending(path: "Out", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
                let window = HostedWindow(Color.clear.passwordSheet(prompt), size: CGSize(width: 640, height: 480))
                defer { window.close() }
                let contents = Archive(listing: try await ArchiveEngine.shared.list(archive), url: archive)
                let extracting = Task {
                    try await Extraction.run(contents, selection: nil, to: out, options: .init(),
                                             passwords: PasswordHook(prompt: prompt)) { _ in }
                }
                let first = try await nextQuestion(from: prompt)
                #expect(first.archiveName == "a.txt")
                try await window.wait { window.window.attachedSheet != nil }
                ArchivePasswordVault.remember("one", for: archive)
                let second = try await nextQuestion(from: prompt, after: first)
                #expect(second.archiveName == "b.txt" && !second.isRetry, "nobody has typed anything")
                ArchivePasswordVault.remember("one", for: archive)
                try await window.settle()
                #expect(prompt.question == second && saved == ["one"])
                prompt.answer(nil, to: second.id)
                let result = try await extracting.value
                #expect(result.passwordCompleted == ["a.txt", "c.txt"] && result.passwordSkipped == ["b.txt"])
            }
        }
    }
}

@MainActor
private func nextQuestion(from prompt: PasswordPrompt, after previous: PasswordPrompt.Question? = nil) async throws -> PasswordPrompt.Question {
    let deadline = ContinuousClock.now + .seconds(8)
    while prompt.question == nil || prompt.question == previous, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    return try #require(prompt.question)
}
