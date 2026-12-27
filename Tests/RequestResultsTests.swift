import Foundation
import Testing
@testable import Stow

/// What one batch, Finder request or install has just put in place is never taken for something that
/// was there before, and everything it did is shown.
@Suite("Results of one request", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor
struct RequestResultsTests {
    private static let replacing: Preferences.Values = {
        var values = Preferences.defaults
        values.fileConflict = .replace
        values.folderConflict = .merge
        return values
    }()

    private func quiet() -> ConflictPolicy {
        ConflictPolicy(Self.replacing) { conflict in
            Issue.record("asked about \(conflict.name)")
            return nil
        }
    }

    private func zip(_ name: String, _ entries: [ZipFixture.Entry], in folder: URL) throws -> URL {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ZipFixture(entries: entries).write(to: url)
        return url
    }

    private func subfolder(_ name: String, in folder: URL) throws -> URL {
        let url = folder.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func actions(_ access: FolderAccess? = nil) throws -> (SystemActions, Recorder) {
        let actions = SystemActions(jobs: BackgroundJobs(delay: .seconds(60))), recorder = Recorder()
        if let access { actions.access = access }
        actions.conflicts = { self.quiet() }
        actions.reveal = { recorder.revealed.append($0) }
        actions.aftercare = { _, sources, action in recorder.cleaned.append((sources.map(\.archive), action)) }
        actions.explainer = { failure, _ in recorder.failures.append(failure); return nil }
        return (actions, recorder)
    }

    private final class Recorder {
        var revealed: [[URL]] = []
        var cleaned: [(archives: [URL], action: String)] = []
        var failures: [Failure] = []
        var asked: [URL] = []
    }

    // MARK: Replace

    @Test func aBatchReplacesWhatWasThereButNotItsOwnResults() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let out = try subfolder("out", in: folder.url)
        try Data("old".utf8).write(to: out.appending(path: "report.txt"))
        let archives = try ["A", "B", "C"].map { try zip("\($0).zip", [.file("report.txt", $0)], in: folder.url) }
        let queue = BatchQueue()
        queue.conflicts = { self.quiet() }
        var cleaned: [URL]?
        queue.aftercare = { sources, _ in cleaned = sources.map(\.archive) }
        queue.enqueue(archives, into: out)
        #expect(await eventually { cleaned != nil })
        #expect(TemporaryFolder.contents(of: out) == ["report 2.txt", "report 3.txt", "report.txt"])
        #expect(text(out.appending(path: "report.txt")) == "A")
        #expect(text(out.appending(path: "report 2.txt")) == "B")
        #expect(text(out.appending(path: "report 3.txt")) == "C")
        #expect(cleaned == archives)
        #expect(queue.jobs.map { $0.placed.map(\.lastPathComponent) } == [["report.txt"], ["report 2.txt"], ["report 3.txt"]])
    }

    @Test func aFinderRequestKeepsEveryArchivesFilesInAMergedFolder() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let a = try zip("A.zip", [.file("Docs/report.txt", "A"), .file("Docs/a.txt", "a")], in: folder.url)
        let b = try zip("B.zip", [.file("Docs/report.txt", "B"), .file("Docs/b.txt", "b")], in: folder.url)
        let (actions, recorder) = try actions()
        actions.perform(.extractHere, on: [a, b])
        #expect(await eventually { !recorder.revealed.isEmpty })
        let docs = folder.url.appending(path: "Docs")
        #expect(TemporaryFolder.contents(of: docs) == ["a.txt", "b.txt", "report 2.txt", "report.txt"])
        #expect(text(docs.appending(path: "report.txt")) == "A")
        #expect(text(docs.appending(path: "report 2.txt")) == "B")
        #expect(recorder.cleaned.map(\.archives) == [[a, b]])
    }

    @Test func selectedFilesWithOneNameAreAllKept() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let out = try subfolder("out", in: folder.url)
        try Data("old".utf8).write(to: out.appending(path: "readme.txt"))
        let url = try zip("A.zip", [.file("one/readme.txt", "1"), .file("two/readme.txt", "2")], in: folder.url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        let selection = try ["one/readme.txt", "two/readme.txt"].map { try #require(archive.entry(at: $0)) }
        let result = try await Extraction.run(archive, selection: selection, to: out,
                                              options: .init(resolve: quiet().resolver)) { _ in }
        #expect(TemporaryFolder.contents(of: out) == ["readme 2.txt", "readme.txt"])
        #expect(text(out.appending(path: "readme.txt")) == "1" && text(out.appending(path: "readme 2.txt")) == "2")
        #expect(result.placed.map(\.lastPathComponent) == ["readme.txt", "readme 2.txt"])
    }

    @Test func aSplitZIPExtractsIntoAFolderWithoutItsExtension() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let whole = try zip("whole", [.file("a.txt", "a"), .file("b.txt", "b")], in: folder.url)
        let bytes = try Data(contentsOf: whole)
        try FileManager.default.removeItem(at: whole)
        let half = bytes.count / 2
        let first = folder.url.appending(path: "Trip.zip.001")
        try bytes.prefix(half).write(to: first)
        try bytes.dropFirst(half).write(to: folder.url.appending(path: "Trip.zip.002"))
        let out = try subfolder("out", in: folder.url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(first), url: first)
        let result = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        #expect(result.placed.map(\.lastPathComponent) == ["Trip"])
    }

    // MARK: Fonts

    @Test func fontsWithOneNameAreAllInstalledAndTheSameFontOnce() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let supplemental = URL(filePath: "/System/Library/Fonts/Supplemental", directoryHint: .isDirectory)
        let source = try subfolder("source", in: folder.url)
        for (name, font) in [("static", "Arial.ttf"), ("web", "Georgia.ttf"), ("copy", "Arial.ttf")] {
            try FileManager.default.copyItem(at: supplemental.appending(path: font),
                                             to: try subfolder(name, in: source).appending(path: "Family.ttf"))
        }
        let archiveURL = folder.url.appending(path: "Fonts.zip")
        let process = try Process.run(SevenZip.bundled()!.executable, arguments: ["a", "-tzip", "-bso0", "-bsp0", archiveURL.path, source.path + "/."])
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(archiveURL), url: archiveURL)
        let entries = archive.entries.filter { $0.name == "Family.ttf" }.sorted { $0.path < $1.path }
        try #require(entries.count == 3)
        let fonts = try subfolder("Fonts", in: folder.url)
        let outcome = try await Installer.installFonts(entries, from: archive, into: fonts, ask: { question in
            Issue.record("asked \(question)")
            return .cancel
        }, onProgress: { _ in })
        #expect(TemporaryFolder.contents(of: fonts) == ["Family 2.ttf", "Family.ttf"])
        #expect(Set(outcome.installed.map(\.lastPathComponent)) == ["Family.ttf", "Family 2.ttf"])
        #expect(outcome.installed.count == 2 && outcome.isComplete)
        let kept = Set(try outcome.installed.map { try Data(contentsOf: $0) })
        #expect(kept == Set(try ["Arial.ttf", "Georgia.ttf"].map { try Data(contentsOf: supplemental.appending(path: $0)) }))
    }

    // MARK: Finder

    /// Folders the sandbox (here: the permission bits) refuses, and a person who says no.
    @Test func decliningOneFolderStillShowsWhatIsOut() async throws {
        let folder = try TemporaryFolder()
        let locked = try subfolder("locked", in: folder.url)
        defer {
            chmod(locked.path, 0o700)
            folder.cleanUp()
        }
        let a = try zip("A.zip", [.file("a.txt", "a")], in: folder.url)
        let b = try zip("locked/B.zip", [.file("b.txt", "b")], in: folder.url)
        let c = try zip("C.zip", [.file("c.txt", "c")], in: folder.url)
        chmod(locked.path, 0o500)
        let store = "Stow.Access.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: store))
        defer { defaults.removePersistentDomain(forName: store) }
        var asked = 0
        let (actions, recorder) = try actions(FolderAccess(defaults: defaults, choose: { _, _ in asked += 1; return nil }))
        actions.perform(.extractHere, on: [a, b, c])
        #expect(await eventually { actions.pendingRequests == 0 })
        #expect(asked == 1)
        #expect(recorder.revealed.map { $0.map(\.lastPathComponent) } == [["a.txt"]])
        #expect(recorder.cleaned.map(\.archives) == [[a]])
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "c.txt").path), "Cancel ends the request")
    }

    @Test func anArchiveThatIsGoneIsReportedInsteadOfAskedFor() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let gone = folder.url.appending(path: "gone.zip")
        let store = "Stow.Access.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: store))
        defer { defaults.removePersistentDomain(forName: store) }
        let (actions, recorder) = try actions(FolderAccess(defaults: defaults, choose: { url, _ in
            Issue.record("asked for \(url.lastPathComponent)")
            return nil
        }))
        for action in [HandoffAction.extractHere, .quickCompress] {
            recorder.failures = []
            actions.perform(action, on: [gone])
            #expect(await eventually { actions.pendingRequests == 0 })
            #expect(recorder.failures.count == 1, "\(action) ended without a word")
        }
        #expect(recorder.revealed.isEmpty)
    }

    @Test func severalArchivesAreSpokenOfAsSeveral() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archives = try ["A", "B"].map { try zip("\($0).zip", [.file("\($0).txt", $0)], in: folder.url) }
        let (actions, recorder) = try actions()
        actions.perform(.extractHere, on: archives)
        #expect(await eventually { actions.pendingRequests == 0 })
        #expect(recorder.cleaned.map(\.action) == [String(localized: "All \(2) were extracted.")])
    }

    @Test func quickCompressKeepsAFoldersWholeName() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let item = try subfolder("Report v1.2", in: folder.url)
        try Data("x".utf8).write(to: item.appending(path: "x.txt"))
        let (actions, recorder) = try actions()
        // Finder's hand-off carries paths, so the URL may not say it is a folder.
        actions.perform(.quickCompress, on: [URL(filePath: item.path, directoryHint: .notDirectory)])
        #expect(await eventually { actions.pendingRequests == 0 })
        let name = try #require(recorder.revealed.first?.first?.lastPathComponent)
        #expect((name as NSString).deletingPathExtension == "Report v1.2")
    }

    /// Two requests for the same item choose the same free name before either has written it.
    @Test func quickCompressShowsTheArchiveItMade() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: file)
        let (actions, recorder) = try actions()
        actions.perform(.quickCompress, on: [file])
        actions.perform(.quickCompress, on: [file])
        #expect(await eventually { actions.pendingRequests == 0 })
        let shown = recorder.revealed.flatMap { $0 }.map(\.lastPathComponent)
        #expect(shown.count == 2 && Set(shown).count == 2, "\(shown)")
        #expect(Set(shown).union(["notes.txt"]) == Set(folder.contents()))
    }

    /// Two requests that need the same folder ask for it once.
    @Test func oneQuestionPerFolder() async throws {
        let folder = try TemporaryFolder()
        let locked = try subfolder("locked", in: folder.url)
        defer {
            chmod(locked.path, 0o700)
            folder.cleanUp()
        }
        chmod(locked.path, 0o500)
        let store = "Stow.Access.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: store))
        defer { defaults.removePersistentDomain(forName: store) }
        var asked = 0
        let access = FolderAccess(defaults: defaults, choose: { url, _ in
            asked += 1
            try? await Task.sleep(for: .milliseconds(100))
            chmod(url.path, 0o700)
            return url
        })
        async let first = access.writableFolder(locked, for: .compress)
        async let second = access.writableFolder(locked, for: .compress)
        let both = await [first, second]
        #expect(both == [locked, locked])
        #expect(asked == 1)
    }

    /// Pack from Finder, a drop or the Tray, when all of it went away meanwhile.
    @Test func packingWhatIsGoneSaysSo() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let app = AppState()
        var failures: [Failure] = []
        app.system.explainer = { failure, _ in failures.append(failure); return nil }
        app.pack([folder.url.appending(path: "gone.txt")])
        #expect(await eventually { app.pendingCommands == 0 })
        #expect(failures.map(\.kind) == [.sourceMissing])
        #expect(app.packRequest == nil)
    }

    /// Everything is still there but may not be read, so Try Again can help, and has to do something.
    @Test func packingWhatCannotBeReadTriesAgain() async throws {
        let folder = try TemporaryFolder()
        let locked = try subfolder("locked", in: folder.url)
        let file = locked.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: file)
        chmod(locked.path, 0)
        defer {
            chmod(locked.path, 0o700)
            folder.cleanUp()
        }
        let app = AppState()
        var failures: [Failure] = []
        app.system.explainer = { failure, _ in
            failures.append(failure)
            return failures.count == 1 ? failure.action : nil
        }
        app.pack([file])
        #expect(await eventually { app.pendingCommands == 0 })
        #expect(failures.map(\.kind) == [.noReadAccess, .noReadAccess])
        #expect(failures.first?.action == .tryAgain)
        #expect(app.packRequest == nil)
        // There's no archive yet that could be opened again.
        #expect(failures.first?.advice != Failure(CocoaError(.fileReadNoPermission), .open, name: "notes.zip").advice)
    }

    /// Nobody can allow writing on a read-only disk, so the alert's other folder is the only way out.
    /// The archive made there is the one that was asked for, whatever Settings says by then.
    @Test func quickCompressWritesInTheFolderChosenInTheAlert() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let settings = TestSettings([SettingsKeys.packAudience: Audience.mac.rawValue,
                                     "PackFormat.\(Audience.mac.rawValue)": PackFormat.sevenZip.rawValue])
        defer { settings.close() }
        let store = "Stow.Access.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: store))
        defer { defaults.removePersistentDomain(forName: store) }
        let (actions, recorder) = try actions(FolderAccess(defaults: defaults, choose: { url, _ in
            Issue.record("asked to allow \(url.path)")
            return nil
        }))
        actions.explainer = { failure, _ in
            recorder.failures.append(failure)
            settings.set(PackFormat.zip.rawValue, for: "PackFormat.\(Audience.mac.rawValue)")
            return recorder.failures.count == 1 ? failure.action : nil
        }
        var offered: [String] = []
        actions.chooseFolder = { name in
            offered.append(name)
            return folder.url
        }
        actions.perform(.quickCompress, on: [URL(filePath: "/System/Library/CoreServices/SystemVersion.plist")])
        #expect(await eventually { actions.pendingRequests == 0 })
        #expect(recorder.failures.map(\.kind) == [.noWriteAccess])
        #expect(offered == ["SystemVersion.7z"])
        #expect(folder.contents() == ["SystemVersion.7z"])
        #expect(recorder.revealed.flatMap { $0 }.map(\.lastPathComponent) == ["SystemVersion.7z"])
    }

    /// The folder chosen in the alert can go away too: the next alert says so and asks once more.
    @Test func quickCompressSaysThatItsFolderIsGone() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (actions, recorder) = try actions()
        actions.explainer = { failure, _ in
            recorder.failures.append(failure)
            return recorder.failures.count <= 2 ? failure.action : nil
        }
        var folders = [folder.url, folder.url.appending(path: "Gone", directoryHint: .isDirectory)]
        actions.chooseFolder = { _ in folders.removeLast() }
        actions.perform(.quickCompress, on: [URL(filePath: "/System/Library/CoreServices/SystemVersion.plist")])
        #expect(await eventually { actions.pendingRequests == 0 })
        #expect(recorder.failures.map(\.kind) == [.noWriteAccess, .folderGone])
        #expect(recorder.failures.last?.title == "“Gone” is no longer there")
        #expect(folder.contents().count == 1 && recorder.revealed.count == 1)
    }

    /// A folder that goes away while files are put into it, with and without the archive in it.
    @Test(arguments: [true, false])
    func extractingSaysThatItsFolderIsGone(withArchive: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let out = try subfolder("Exports", in: folder.url)
        try Data("old".utf8).write(to: out.appending(path: "a.txt"))
        let archive = try zip("Trip.zip", [.file("a.txt", "a")], in: withArchive ? out : folder.url)
        let removing = ConflictPolicy(Preferences.defaults) { _ in
            try? FileManager.default.removeItem(at: out)
            return (.keepBoth, forAll: false)
        }
        if withArchive {
            let (actions, recorder) = try actions()
            actions.conflicts = { removing }
            actions.perform(.extractHere, on: [archive])
            #expect(await eventually { actions.pendingRequests == 0 })
            #expect(recorder.failures.map(\.kind) == [.fileGone] && recorder.revealed.isEmpty)
        } else {
            let queue = BatchQueue()
            queue.conflicts = { removing }
            queue.enqueue([archive], into: out)
            #expect(await eventually { queue.jobs.allSatisfy(\.isFinished) })
            guard case .failed(let failure)? = queue.jobs.first?.phase else { return #expect(Bool(false), "\(queue.jobs.map(\.phase))") }
            #expect(failure.kind == .folderGone && failure.action == .chooseFolder && failure.code.description == "EXT-141")
            #expect(folder.contents() == ["Trip.zip"])
        }
    }

    @Test func aFolderThatIsGoneIsNotMadeAgain() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let gone = folder.url.appending(path: "Exports", directoryHint: .isDirectory)
        let url = try zip("Trip.zip", [.file("a.txt", "a")], in: folder.url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        func failure(_ operation: Failure.Operation, _ work: () async throws -> Void) async -> Failure? {
            do { try await work(); return nil } catch { return Failure(error, operation, name: "Trip.zip", destination: gone) }
        }
        let extracted = await failure(.extract) { _ = try await Extraction.run(archive, selection: nil, to: gone) { _ in } }
        #expect(extracted?.kind == .folderGone, "\(String(describing: extracted))")
        for isThereAtFirst in [false, true] {
            if isThereAtFirst { _ = try subfolder("Exports", in: folder.url) }
            let request = CreateRequest(operationID: UUID().uuidString, archiveName: "New", format: .zip, level: .fastest)
            let packed = await failure(.pack) {
                _ = try await ArchiveCreation.run([.init(source: url, path: "Trip.zip")], totalBytes: 1, attributes: false,
                                                  request: request, named: "New", in: gone) { _ in try? FileManager.default.removeItem(at: gone) }
            }
            #expect(packed?.kind == .folderGone, "\(String(describing: packed))")
        }
        #expect(folder.contents() == ["Trip.zip"])
    }

    /// Closing the folder panel ends it: nothing is packed, and the alert doesn't come back.
    @Test func quickCompressStopsWhenNoFolderIsChosen() async throws {
        let (actions, recorder) = try actions()
        actions.explainer = { failure, _ in
            recorder.failures.append(failure)
            return recorder.failures.count == 1 ? failure.action : nil
        }
        var asked = 0
        actions.chooseFolder = { _ in
            asked += 1
            return nil
        }
        actions.perform(.quickCompress, on: [URL(filePath: "/System/Library/CoreServices/SystemVersion.plist")])
        #expect(await eventually { actions.pendingRequests == 0 })
        #expect(asked == 1 && recorder.failures.count == 1 && recorder.revealed.isEmpty)
    }

    @MainActor
    private final class FullOnce: ArchivePacking {
        private(set) var tries = 0

        func pack(_ items: [URL], options: PackOptions, to archive: URL,
                  onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> [URL] {
            tries += 1
            if tries == 1 { throw EngineError(.workingDiskFull) }
            return try await EnginePacker().pack(items, options: options, to: archive, onProgress: onProgress)
        }
    }

    @Test func quickCompressTriesAgain() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: file)
        let (actions, recorder) = try actions()
        let packer = FullOnce()
        actions.packer = packer
        actions.explainer = { failure, _ in
            recorder.failures.append(failure)
            return failure.action
        }
        actions.perform(.quickCompress, on: [file])
        #expect(await eventually { actions.pendingRequests == 0 })
        #expect(recorder.failures.map(\.action) == [.tryAgain])
        #expect(packer.tries == 2)
        #expect(recorder.revealed.flatMap { $0 }.count == 1 && folder.contents().count == 2)
    }

    /// Asking for permission can't make a mounted disk image writable.
    @Test func aReadOnlyDiskIsNotAskedFor() async throws {
        let system = URL(filePath: "/System/Library", directoryHint: .isDirectory)
        let store = "Stow.Access.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: store))
        defer { defaults.removePersistentDomain(forName: store) }
        let access = FolderAccess(defaults: defaults, choose: { url, _ in
            Issue.record("asked for \(url.path)")
            return nil
        })
        #expect(await access.writableFolder(system, for: .compress) == system)
        #expect(!FolderAccess.isReadOnly(FileManager.default.temporaryDirectory))
    }

    @Test(arguments: [Placement.Resolution.keepBoth])
    func aFoldersDotBelongsToItsName(_ resolution: Placement.Resolution) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try zip("Report v1.2.zip", [.file("a.txt", "a"), .file("b.txt", "b")], in: folder.url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        var names: [String] = []
        for _ in 0..<2 {
            let result = try await Extraction.run(archive, selection: nil, to: folder.url,
                                                  options: .init(resolve: { _ in resolution })) { _ in }
            names += result.placed.map(\.lastPathComponent)
        }
        #expect(names == ["Report v1.2", "Report v1.2 2"])
    }

    /// Opened while the question whether to replace it was on screen.
    @Test func anAppOpenedMeanwhileIsNotReplaced() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try zip("Tool.zip", [.file("Tool.app/Contents/Info.plist", "new")], in: folder.url)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        let applications = try subfolder("Applications", in: folder.url)
        let installed = try subfolder("Applications/Tool.app/Contents", in: folder.url).appending(path: "Info.plist")
        try Data("old".utf8).write(to: installed)
        var isOpen = false
        await #expect(throws: Installer.RunningApp.self) {
            _ = try await Installer.installApp(try #require(archive.entry(at: "Tool.app")), from: archive, into: applications,
                                               removeQuarantine: false, ask: { question in
                if case .replaceApp = question { isOpen = true }
                return .proceed
            }, isRunning: { _ in isOpen }, onProgress: { _ in })
        }
        #expect(isOpen && text(installed) == "old")
        #expect(TemporaryFolder.contents(of: applications) == ["Tool.app", "Tool.app/Contents", "Tool.app/Contents/Info.plist"])
    }
}
