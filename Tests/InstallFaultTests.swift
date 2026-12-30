import AppKit
import Testing
@testable import Stow

/// Installing when something is in the way (#570): whatever happens, the app that was there stays as it was.
@Suite("Install faults", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct InstallFaultTests {
    /// An Applications folder with version 1 in it, and version 2 in a ZIP or a disk image.
    @MainActor
    struct Place {
        let temp: TemporaryFolder
        let applications: URL, app: URL, source: URL
        let archive: Archive, entry: ArchiveEntry
        private let before: [String: Data], packed: Data

        init(extra: [ZipFixture.Entry] = [], damaged: Bool = false) async throws {
            temp = try TemporaryFolder()
            applications = temp.url.appending(path: "Applications", directoryHint: .isDirectory)
            app = applications.appending(path: "Tool.app", directoryHint: .isDirectory)
            source = temp.url.appending(path: "Tool.zip")
            let macOS = app.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            try Data(Self.info("1.0").utf8).write(to: app.appending(path: "Contents/Info.plist"))
            try Data("one".utf8).write(to: macOS.appending(path: "Tool"))
            try ZipFixture(entries: [.file("Tool.app/Contents/Info.plist", Self.info("2.0")),
                                     .init(name: "Tool.app/Contents/MacOS/Tool", data: Data("two, which is longer".utf8), mode: 0o100755)] + extra).write(to: source)
            if damaged {
                var bytes = try Data(contentsOf: source)
                let at = try #require(bytes.firstRange(of: Data("two, which".utf8)))
                bytes[at.lowerBound] ^= 0xFF
                try bytes.write(to: source)
            }
            packed = try Data(contentsOf: source)
            archive = Archive(listing: try await ArchiveEngine.shared.list(source), url: source)
            entry = try #require(archive.entry(at: "Tool.app"))
            before = try Self.contents(of: app)
        }

        static func info(_ version: String) -> String {
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>app.stow.tests.tool</string>\
            <key>CFBundleExecutable</key><string>Tool</string><key>CFBundlePackageType</key><string>APPL</string>\
            <key>CFBundleShortVersionString</key><string>\(version)</string></dict></plist>
            """
        }

        private static func contents(of folder: URL) throws -> [String: Data] {
            var found: [String: Data] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
                found[path] = FileManager.default.contents(atPath: folder.appending(path: path).path) ?? Data()
            }
            return found
        }

        func install(ask: @escaping Installer.Ask = { _ in .proceed }, isRunning: @escaping @MainActor (URL) -> Bool = { _ in false }) async throws -> Installer.AppOutcome {
            try await Installer.installApp(entry, from: archive, into: applications, removeQuarantine: false, ask: ask,
                                           isRunning: isRunning, onProgress: { _ in })
        }

        func failure(_ error: any Error) -> Failure { Failure(error, .install, name: "Tool", destination: applications) }

        /// Version 1 is there, byte for byte, alone, and the archive is as it was.
        func expectNothingChanged(_ location: SourceLocation = #_sourceLocation) throws {
            #expect(try Self.contents(of: app) == before, sourceLocation: location)
            #expect(try FileManager.default.contentsOfDirectory(atPath: applications.path) == ["Tool.app"], sourceLocation: location)
            #expect(try Data(contentsOf: source) == packed, sourceLocation: location)
        }
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Never happened: \(what)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func noAnswerTouchesTheOldAppButReplace() async throws {
        let place = try await Place()
        defer { place.temp.cleanUp() }
        for refusesSignature in [true, false] {
            await expectEngineFailure(.cancelled) {
                _ = try await place.install(ask: { question in
                    if case .signature = question, !refusesSignature { .proceed } else { .cancel }
                })
            }
            try place.expectNothingChanged()
        }
        let both = try await place.install(ask: { if case .replaceApp = $0 { .alternate } else { .proceed } })
        #expect(both.app.lastPathComponent == "Tool 2.app" && Installer.version(of: both.app) == "2.0" && !both.replaced)
        try FileManager.default.removeItem(at: both.app)
        try place.expectNothingChanged()
    }

    /// Stop, clicked while the question is open and answered with Replace all the same.
    @Test func stoppingAtTheLastMomentKeepsTheOldApp() async throws {
        let place = try await Place()
        defer { place.temp.cleanUp() }
        let task = Task { @MainActor in
            try await place.install(ask: { question in
                if case .replaceApp = question { withUnsafeCurrentTask { $0?.cancel() } }
                return .proceed
            })
        }
        await expectEngineFailure(.cancelled) { _ = try await task.value }
        try place.expectNothingChanged()
    }

    /// It's said before anything is extracted or asked.
    @Test func anOpenAppIsKept() async throws {
        let place = try await Place()
        defer { place.temp.cleanUp() }
        var asked = 0
        let error = await #expect(throws: Installer.RunningApp.self) {
            _ = try await place.install(ask: { _ in asked += 1; return .proceed }, isRunning: { _ in true })
        }
        #expect(asked == 0 && error?.isStow == false)
        try place.expectNothingChanged()
        let failure = place.failure(try #require(error))
        #expect(failure.kind == .appRunning && failure.action == .tryAgain && failure.code.description == "INS-181")
    }

    /// "Quit it, then install again" is no advice for the app one is reading it in.
    @Test func stowIsNotToldToQuitItself() {
        #expect(Installer.isStow(Bundle.main.bundleURL) && Installer.isRunning(Bundle.main.bundleURL))
        #expect(!Installer.isStow(URL(filePath: "/Applications/Not Stow.app")))
        let failure = Failure(Installer.RunningApp(name: "Stow", isStow: true), .install, name: "Stow")
        #expect(failure.advice.contains(String(localized: "Stow can’t replace itself while it’s open.")))
        #expect(!failure.advice.contains("install again") && failure.action == nil && failure.code.description == "INS-181")
    }

    /// Locked here; one that a package or another person installed can't be moved either.
    @Test func anOldAppThatCannotBeMovedIsNamed() async throws {
        let place = try await Place()
        defer { place.temp.cleanUp() }
        try #require(chflags(place.app.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(place.app.path, 0) }
        let error = await #expect(throws: EngineError.self) { _ = try await place.install() }
        try place.expectNothingChanged()
        let failure = place.failure(try #require(error))
        #expect(failure.kind == .oldStays && failure.title.contains("Tool.app") && failure.action == .tryAgain)
        #expect(failure.code.description == "INS-140" && !failure.advice.contains("damaged"))
        // Files being extracted, too.
        let extracting = Failure(try #require(error), .extract, name: "Tool.zip", destination: place.applications)
        #expect(extracting.kind == .oldStays && extracting.code.description == "EXT-140")
    }

    @Test func aFolderWithoutPermissionIsNamed() async throws {
        let place = try await Place()
        defer { place.temp.cleanUp() }
        chmod(place.applications.path, 0o555)
        defer { chmod(place.applications.path, 0o755) }
        let error = await #expect(throws: EngineError.self) { _ = try await place.install() }
        try place.expectNothingChanged()
        let failure = place.failure(try #require(error))
        #expect(failure.kind == .noWriteAccess && failure.action == .chooseFolder && failure.title.contains("Applications"))
    }

    @Test func aDamagedAppReplacesNothing() async throws {
        let place = try await Place(damaged: true)
        defer { place.temp.cleanUp() }
        let error = await #expect(throws: EngineError.self) { _ = try await place.install() }
        try place.expectNothingChanged()
        #expect(place.failure(try #require(error)).kind == .damaged)
    }

    /// Stow leaves out a link that points out of the archive. The app without it took a working one's place, and
    /// only the result said that something was missing.
    @Test func anIncompleteAppIsAskedAbout() async throws {
        let place = try await Place(extra: [.symlink("Tool.app/Contents/Frameworks", to: "../../../outside")])
        defer { place.temp.cleanUp() }
        var lacks: [Bool] = []
        await expectEngineFailure(.cancelled) {
            _ = try await place.install(ask: { question in
                guard case .replaceApp(_, _, _, let lacksItems) = question else { return .proceed }
                lacks.append(lacksItems)
                return .cancel
            })
        }
        #expect(lacks == [true])
        try place.expectNothingChanged()
        let anyway = try await place.install()
        #expect(anyway.replaced && !anyway.isComplete && Installer.version(of: place.app) == "2.0")

        let whole = try await Place()
        defer { whole.temp.cleanUp() }
        _ = try await whole.install(ask: { question in
            if case .replaceApp(_, _, _, let lacksItems) = question { lacks.append(lacksItems) }
            return .proceed
        })
        #expect(lacks == [true, false])
    }

    /// One that gets there while the first question is open is asked about like any other.
    @Test func anAppThatAppearsMeanwhileIsKept() async throws {
        let place = try await Place()
        defer { place.temp.cleanUp() }
        let away = place.temp.url.appending(path: "Away.app")
        try FileManager.default.moveItem(at: place.app, to: away)
        await expectEngineFailure(.cancelled) {
            _ = try await place.install(ask: { question in
                guard case .signature = question else { return .cancel }
                try? FileManager.default.moveItem(at: away, to: place.app)
                return .proceed
            })
        }
        try place.expectNothingChanged()
    }

    /// Fonts and apps with a full disk: fonts have one folder, so there's no other to offer.
    @Test func onlyWhatCanGoElsewhereOffersAnotherFolder() {
        let full = EngineError(.diskFull), folder = FileManager.default.temporaryDirectory
        #expect(Failure(full, NextStep.moveToApplications.failureOperation, name: "Tool", destination: folder).action == .chooseFolder)
        #expect(Failure(full, NextStep.openInstaller.failureOperation, name: "Tool.pkg", destination: folder).action == .chooseFolder)
        let fonts = Failure(full, NextStep.installFonts(count: 1).failureOperation, name: "A.ttf", destination: folder)
        #expect(fonts.action == .tryAgain && fonts.code.description == "INS-130" && !fonts.advice.contains("another"))
    }

    /// "Choose Another Folder" used the same folder again, without a question.
    @Test func chooseAnotherFolderAsksForOne() async throws {
        let place = try await Place()
        defer { place.temp.cleanUp() }
        let usual = place.temp.url.appending(path: "Usual"), other = place.temp.url.appending(path: "Other")
        for folder in [usual, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let model = BrowserModel(archive: place.archive)
        var asked: [String] = [], answer: URL?
        model.chooseFolder = { asked.append($0); return answer }
        func contents(_ folder: URL) -> [String] { TemporaryFolder.contents(of: folder).filter { !$0.contains("/") } }
        func done(_ what: String, _ condition: @escaping () -> Bool) async throws {
            try await until(what) { model.activity?.phase == .done && condition() }
        }

        model.run(.copyTo(folder: usual.path), on: [place.entry])
        try await done("it's in the usual folder") { contents(usual) == ["Tool.app"] }
        #expect(asked.isEmpty)

        model.follow(.chooseFolder)
        try await until("it asks") { asked == ["Tool.app"] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.activity == nil && contents(usual) == ["Tool.app"] && contents(other).isEmpty, "Nothing chosen, nothing done")

        // Nothing there that Stow would ask about.
        try FileManager.default.removeItem(at: usual.appending(path: "Tool.app"))
        answer = other
        model.run(.copyTo(folder: usual.path), on: [place.entry])
        model.follow(.chooseFolder)
        try await done("it's in the other folder") { contents(other) == ["Tool.app"] }
        #expect(asked.count == 2)

        // For that time only.
        #expect(contents(usual).isEmpty)
        model.follow(.tryAgain)
        try await done("it's in the usual folder again") { contents(usual) == ["Tool.app"] }
        #expect(asked.count == 2 && contents(other) == ["Tool.app"])
        model.dismissActivity()
    }
}
