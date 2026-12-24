import Foundation
import Testing
@testable import Stow

/// RAR and ZIP sets whose parts can't be joined end to end (#502). The sets in Tests/Fixtures/Split
/// are made by scripts/make-split-fixtures.py.
private nonisolated final class SplitFixtureLocator {}

/// One of the sets, copied to a folder of its own.
nonisolated struct SplitFixture: CustomTestStringConvertible, Sendable {
    let stem: String
    let kind: LinkedPart.Kind
    /// In the order the data has.
    let names: [String]
    let main: String
    var password: String?
    var testDescription: String { stem }

    static let harbor = SplitFixture(stem: "Harbor", kind: .numberedRAR, names: (1...4).map { "Harbor.part\($0).rar" }, main: "Harbor.part1.rar")
    static let locked = SplitFixture(stem: "Locked", kind: .numberedRAR, names: (1...4).map { "Locked.part\($0).rar" }, main: "Locked.part1.rar",
                                     password: "Aspen42")
    static let meadow = SplitFixture(stem: "Meadow", kind: .numberedRAR, names: (1...4).map { "Meadow.part0\($0).rar" }, main: "Meadow.part01.rar")
    static let orchard = SplitFixture(stem: "Orchard", kind: .rar, names: ["Orchard.rar", "Orchard.r00", "Orchard.r01", "Orchard.r02"], main: "Orchard.rar")
    static let trip = SplitFixture(stem: "Trip", kind: .zip, names: ["Trip.z01", "Trip.z02", "Trip.zip"], main: "Trip.zip")
    static let vault = SplitFixture(stem: "Vault", kind: .zip, names: ["Vault.z01", "Vault.z02", "Vault.zip"], main: "Vault.zip", password: "Aspen42")
    static let all = [harbor, locked, meadow, orchard, trip, vault]

    func copy(to folder: URL) throws {
        let fixtures = try #require(Bundle(for: SplitFixtureLocator.self).url(forResource: "Fixtures", withExtension: nil))
        for name in names {
            try FileManager.default.copyItem(at: fixtures.appending(path: "Split/" + name), to: folder.appending(path: name))
        }
    }

    /// "notes.txt" in every one of them.
    static let notes = Data((1..<60).map { "Line \($0) of the notes.\n" }.joined().utf8)
}

@Suite("Names of linked parts")
struct LinkedPartTests {
    @Test(arguments: [
        ("Trip.zip", LinkedPart.Kind.zip, 0), ("Trip.z01", .zip, 1), ("TRIP.Z12", .zip, 12), ("Trip.z100", .zip, 100),
        ("Movie.rar", .rar, 0), ("Movie.r00", .rar, 1), ("Movie.r99", .rar, 100), ("Movie.s00", .rar, 101),
        ("Movie.part1.rar", .numberedRAR, 1), ("Movie.Part010.RAR", .numberedRAR, 10), ("a.b.part2.rar", .numberedRAR, 2),
        // Whole archives that only sound like it.
        ("Movie.part.rar", .rar, 0), ("part1.rar", .rar, 0), ("Movie.part0.rar", .rar, 0), ("Movie.partly.rar", .rar, 0),
    ])
    func areRead(name: String, kind: LinkedPart.Kind, number: Int) throws {
        let part = try #require(LinkedPart(name))
        #expect(part.kind == kind && part.number == number)
        #expect(part.name(part.number).lowercased() == name.lowercased())
    }

    @Test(arguments: ["Trip.z1", "Trip.z0", "Trip.z00", "a.7z", "a.zip.001", "a.r1", "a.r000", "notes.txt", ".zip", "z01", "a.zst", "a.t00", "report.v01"])
    func othersArent(name: String) {
        #expect(LinkedPart(name) == nil)
    }

    @Test func partsOfOneSetAreOneArchive() {
        func one(_ names: String...) -> [String] {
            SplitArchive.onePerArchive(names.map { URL(filePath: "/tmp/" + $0) }).map { String($0.path.dropFirst("/tmp/".count)) }
        }
        #expect(one("Trip.z01", "Trip.z02", "Trip.zip") == ["Trip.zip"])
        #expect(one("a.txt", "Movie.part2.rar", "Movie.part1.rar", "b.zip") == ["a.txt", "Movie.part1.rar", "b.zip"])
        #expect(one("Movie.r01", "Movie.rar", "Movie.r00") == ["Movie.rar"])
        #expect(one("Trip.z03", "Trip.z02") == ["Trip.z02"])
        // Alone, in another folder or of another kind they aren't one set.
        #expect(one("Trip.zip", "b/Trip.z01", "Trip.rar") == ["Trip.zip", "b/Trip.z01", "Trip.rar"])
        #expect(one("a.zip", "a.zip", "a.rar") == ["a.zip", "a.zip", "a.rar"])
        #expect(one("a.zip.001", "a.zip.002", "a.zip") == ["a.zip.001", "a.zip"])
    }

    @Test func finderCountsASetAsOneArchive() {
        #expect(FinderSelection(paths: ["/u/Trip.z01", "/u/Trip.z02", "/u/Trip.zip"]) == .archive)
        #expect(FinderSelection(paths: ["/u/Trip.z01"]) == .archive)
        #expect(FinderSelection(paths: ["/u/M.part2.rar", "/u/M.part1.rar"]) == .archive)
        #expect(FinderSelection(paths: ["/u/M.rar", "/u/M.r00", "/u/b.zip"]) == .archives)
        // Plenty of files are called this. Only their set makes them parts.
        #expect(FinderSelection(paths: ["/u/game.z64"]) == .files)
        #expect(FinderSelection(paths: ["/u/M.r05", "/u/M.r06"]) == .files)
        #expect(FinderMenu.paths(for: .extractHere, selected: ["/u/Trip.z01", "/u/Trip.zip"]) == ["/u/Trip.zip"])
        // Stow looks into these before it takes them for one archive.
        #expect(FinderMenu.paths(for: .extractHere, selected: ["/u/M.part2.rar", "/u/M.part1.rar"]) == ["/u/M.part1.rar", "/u/M.part2.rar"])
    }

    @Test func aReportSaysTheKindAndNotTheName() {
        for name in ["Trip.z02", "Trip.z01"] { #expect(ProblemFormat(fileName: name)?.description == "zip, split into parts") }
        for name in ["Movie.r00", "Movie.part3.rar"] { #expect(ProblemFormat(fileName: name)?.description == "rar, split into parts") }
        #expect(ProblemFormat(fileName: "Movie.rar")?.description == "rar")
    }
}

@Suite("Which files are a set")
struct LinkedSetDiscoveryTests {
    private func names(_ set: LinkedSet?) -> [String]? { set?.urls.map(\.lastPathComponent) }

    @Test(arguments: SplitFixture.all)
    func anyPartFindsTheWholeSet(fixture: SplitFixture) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        for name in fixture.names {
            let url = folder.url.appending(path: name)
            let set = try #require(try LinkedSet.containing(url))
            #expect(names(set) == fixture.names)
            #expect(set.main.name == fixture.main)
            #expect(LinkedSet.main(of: url).lastPathComponent == fixture.main)
        }
    }

    @Test func missingPartsAreNamed() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for fixture in SplitFixture.all { try fixture.copy(to: folder.url) }
        for gone in ["Trip.z01", "Trip.z02", "Vault.zip", "Harbor.part1.rar", "Orchard.rar"] {
            try FileManager.default.removeItem(at: folder.url.appending(path: gone))
        }
        func message(_ name: String) -> String? {
            expectEngineFailure(.missingVolume) { try LinkedSet.containing(folder.url.appending(path: name)) }?.message
        }
        #expect(message("Trip.zip")?.contains("Trip.z01, Trip.z02") == true)
        #expect(message("Vault.z02")?.contains("“Vault.zip” is missing") == true)
        #expect(message("Harbor.part3.rar")?.contains("“Harbor.part1.rar” is missing") == true)
        #expect(message("Orchard.r01")?.contains("“Orchard.rar” is missing") == true)
        // Without its main file, opening a part keeps the part, so that error is what people see.
        #expect(LinkedSet.main(of: folder.url.appending(path: "Vault.z02")).lastPathComponent == "Vault.z02")
    }

    /// Named like parts of one set, but each is a complete archive.
    @Test func wholeArchivesStayApart() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let fixtures = try #require(Bundle(for: SplitFixtureLocator.self).url(forResource: "Fixtures", withExtension: nil))
        var urls: [URL] = []
        for (seed, name) in [("seed-rar4.rar", "Course.part1.rar"), ("seed-rar5-stored.rar", "Course.part2.rar"), ("seed-rar4.rar", "Old.rar")] {
            let url = folder.url.appending(path: name)
            try FileManager.default.copyItem(at: fixtures.appending(path: "Fuzz/" + seed), to: url)
            urls.append(url)
        }
        try Data([1]).write(to: folder.url.appending(path: "Old.r00"))
        for url in urls {
            #expect(try LinkedSet.containing(url) == nil)
            #expect(LinkedSet.main(of: url) == url)
        }
        #expect(SplitArchive.archives(from: urls) == urls)
    }

    @Test func otherFilesArentTakenForParts() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for name in ["game.z64", "scan.r12", "plain.zip", "data.rar"] {
            let url = folder.url.appending(path: name)
            try Data("not an archive".utf8).write(to: url)
            #expect(try LinkedSet.containing(url) == nil)
        }
        // A whole ZIP beside a part of another one.
        let whole = folder.url.appending(path: "whole.zip")
        try ZipFixture(entries: [.file("a.txt", "a")]).write(to: whole)
        let stray = folder.url.appending(path: "whole.z01")
        try Data("PK\u{7}\u{8}".utf8).write(to: stray)
        #expect(try LinkedSet.containing(whole) == nil && LinkedSet.containing(stray) == nil)
    }

    /// The last part of a ZIP says how many there are, whichever part is opened.
    @Test(arguments: ["Trip.zip", "Trip.z01"])
    func aGapIsNamedFromAnyPart(opened: String) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try SplitFixture.trip.copy(to: folder.url)
        try FileManager.default.removeItem(at: folder.url.appending(path: "Trip.z02"))
        let error = expectEngineFailure(.missingVolume) { try LinkedSet.containing(folder.url.appending(path: opened)) }
        #expect(error?.message.contains("Trip.z02") == true)
    }

    /// Parts as the names on disk have them: upper case, and "part10" after "part9".
    @Test func namesOnDiskCanDiffer() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let first = Data("Rar!\u{1A}\u{7}\u{0}".utf8) + Data([0, 0, 0x73, 1, 1, 13, 0, 0, 0, 0, 0, 0, 0])
        for number in 1...11 { try first.write(to: folder.url.appending(path: "Long.PART\(number).RAR")) }
        let set = try #require(try LinkedSet.containing(folder.url.appending(path: "Long.PART10.RAR")))
        #expect(names(set) == (1...11).map { "Long.PART\($0).RAR" })
    }

    @Test func partsOutOfReachAreNotMissing() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try SplitFixture.trip.copy(to: folder.url)
        let part = folder.url.appending(path: "Trip.z02").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: part)
        #expect(throws: LinkedSet.Problem.noAccess) { try LinkedSet.containing(folder.url.appending(path: "Trip.zip")) }
    }

    @Test func sevenZipsMissingPartIsNamed() throws {
        let listing = SevenZip.RunResult(status: 2, output: "--\nPath = a.part1.rar\nERROR = Missing volume : a.part4.rar\n", errors: "")
        #expect(expectEngineFailure(.missingVolume) { try SevenZip.check(listing) }?.message.contains("“a.part4.rar” is missing") == true)
        // What's cut off then reads as a wrong password. The part is what people need to know about.
        let locked = SevenZip.RunResult(status: 2, output: "", errors: "Missing volume : a.r07\nERROR: Data Error in encrypted file. Wrong password? : b\n")
        #expect(expectEngineFailure(.missingVolume) { try SevenZip.check(locked) }?.message.contains("“a.r07” is missing") == true)
        // Not from a name inside the archive.
        let name = SevenZip.RunResult(status: 2, output: "", errors: "ERROR: Wrong password : Missing volume : a.txt\n")
        expectEngineFailure(.wrongPassword) { try SevenZip.check(name) }
    }
}

@Suite("Linked sets in the engine", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor
struct LinkedSetEngineTests {
    private let engine = ArchiveEngine.shared

    @Test(arguments: SplitFixture.all)
    func listsChecksAndExtractsFromAnyPart(fixture: SplitFixture) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        for (index, name) in fixture.names.enumerated() {
            let url = folder.url.appending(path: name)
            let listing = try await engine.list(url, password: fixture.password)
            #expect(listing.volumes == fixture.names.count)
            #expect(listing.entries.filter { !$0.isFolder }.map(\.path).sorted() == ["Docs/noise.bin", "notes.txt"])
            let sizes = try fixture.names.map { try #require(folder.url.appending(path: $0).resourceValues(forKeys: [.fileSizeKey]).fileSize) }
            #expect(listing.physicalSize == Int64(sizes.reduce(0, +)))
            // 7-Zip doesn't list the checksums of encrypted files in a RAR5, in one file or in parts.
            #expect(try await engine.verify(url, password: fixture.password).coverage == .all)
            guard index < 2 else { continue }
            let output = try await engine.extract(url, paths: index == 0 ? [] : ["notes.txt"], password: fixture.password) { _ in }
            defer { engine.discard(output) }
            let out = folder.url.appending(path: "out-\(index)")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            try await engine.receive(output, into: out)
            #expect(try Data(contentsOf: out.appending(path: "notes.txt")) == SplitFixture.notes)
            #expect(FileManager.default.fileExists(atPath: out.appending(path: "Docs/noise.bin").path) == (index == 0))
        }
    }

    @Test(arguments: [SplitFixture.locked, .vault])
    func passwordsAreAskedForAndChecked(fixture: SplitFixture) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        let url = folder.url.appending(path: fixture.main)
        #expect(try await engine.list(url).entries.contains(where: \.isEncrypted))
        await expectEngineFailure(.passwordRequired) { try await engine.verify(url) }
        await expectEngineFailure(.wrongPassword) { try await engine.verify(url, password: "wrong") }
        await expectEngineFailure(.wrongPassword) { _ = try await engine.extract(url, paths: [], password: "wrong") { _ in } }
    }

    /// Only 7-Zip knows that a RAR should go on.
    @Test(arguments: [(SplitFixture.harbor, "Harbor.part4.rar"), (.harbor, "Harbor.part2.rar"), (.meadow, "Meadow.part04.rar"),
                      (.orchard, "Orchard.r02"), (.locked, "Locked.part4.rar"), (.trip, "Trip.z01")])
    func aMissingPartIsNamed(fixture: SplitFixture, gone: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        try FileManager.default.removeItem(at: folder.url.appending(path: gone))
        let url = folder.url.appending(path: fixture.main)
        for error in [await expectEngineFailure(.missingVolume) { _ = try await engine.list(url, password: fixture.password) },
                      await expectEngineFailure(.missingVolume) { try await engine.verify(url, password: fixture.password) },
                      await expectEngineFailure(.missingVolume) { _ = try await engine.extract(url, paths: [], password: fixture.password) { _ in } }] {
            #expect(error?.message.contains(gone) == true)
            #expect(error.map { Failure($0, .open, name: fixture.main).kind } == .missingParts)
        }
    }

    @Test func cancellingStopsAndTheNextOneWorks() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try SplitFixture.harbor.copy(to: folder.url)
        let url = folder.url.appending(path: "Harbor.part1.rar")
        let listing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await engine.list(url)
        }
        await expectEngineFailure(.cancelled) { _ = try await listing.value }
        for delay in [0, 1, 3, 10] {
            let extracting = Task { try await engine.extract(url, paths: []) { _ in } }
            try await Task.sleep(for: .milliseconds(delay))
            extracting.cancel()
            // Either it was quicker, or it stopped. Never anything about parts or a lost engine.
            switch await extracting.result {
            case .success(let output): engine.discard(output)
            case .failure(let error): #expect(EngineError(error).failure == .cancelled)
            }
        }
        #expect(try await engine.list(url).volumes == 4)
    }

    /// A link could lead a part anywhere.
    @Test func partsThatAreLinksAreRefused() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try SplitFixture.trip.copy(to: folder.url)
        let part = folder.url.appending(path: "Trip.z02"), elsewhere = folder.url.appending(path: "elsewhere")
        try FileManager.default.moveItem(at: part, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: part, withDestinationURL: elsewhere)
        await expectEngineFailure(.missingVolume) { _ = try await engine.list(folder.url.appending(path: "Trip.zip")) }
    }

    @Test(arguments: SplitFixture.all)
    func theyAreOneReadOnlyArchive(fixture: SplitFixture) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        let url = folder.url.appending(path: fixture.main)
        let archive = Archive(listing: try await engine.list(url), url: url)
        // The marker a set of ZIP parts starts with isn't foreign data.
        #expect(!archive.checkup.contains { $0.title == "Extra data before the archive" })
        #expect(Extraction.folderName(for: archive) == fixture.stem)
        let model = BrowserModel(archive: archive)
        #expect(model.editSession.format == nil)
        #expect(model.editSession.readOnlyReason == "Split archives are read-only.")
        #expect(model.savedArchiveOffer == nil)
    }

    @Test func quickLookListsASet() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try SplitFixture.orchard.copy(to: folder.url)
        let content = try await ArchivePreviewLoader.load(folder.url.appending(path: "Orchard.rar")) { try await ArchiveEngine.shared.list($0) }
        guard case .listed(let model) = content else { Issue.record("\(content)"); return }
        #expect(model.fileCount == 2)
    }

    @Test func extractingMovesTheWholeSetToTheTrash() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for fixture in SplitFixture.all { try fixture.copy(to: folder.url) }
        // Left over from a longer set: the last part of this one says it's the last.
        try FileManager.default.copyItem(at: folder.url.appending(path: "Harbor.part2.rar"), to: folder.url.appending(path: "Harbor.part5.rar"))
        for fixture in SplitFixture.all {
            for name in [fixture.main, fixture.names[1]] {
                let url = folder.url.appending(path: name)
                let volumes = try await engine.list(url, password: fixture.password).volumes
                let source = try #require(ArchiveAftercare.Source.capture(url, volumes: volumes))
                #expect(source.files.map(\.url.lastPathComponent) == fixture.names && source.isUnchanged)
            }
            // Without 7-Zip's word for it, nothing is moved.
            #expect(ArchiveAftercare.Source.capture(folder.url.appending(path: fixture.main)) == nil)
        }
        let trash = folder.url.appending(path: "trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        let source = try #require(ArchiveAftercare.Source.capture(folder.url.appending(path: "Trip.zip"), volumes: 3))
        try ArchiveAftercare.moveToTrash(source, trash: { url in
            let target = trash.appending(path: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
        #expect(TemporaryFolder.contents(of: trash) == ["Trip.z01", "Trip.z02", "Trip.zip"])
    }

    /// 7-Zip reads the files where they are: a set can be larger than the free space.
    @Test func partsAreNotCopied() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try SplitFixture.trip.copy(to: folder.url)
        let input = try SevenZip.Prepared(try input(SplitFixture.trip, in: folder.url))
        defer { input.cleanUp() }
        let files = URL(filePath: input.path).deletingLastPathComponent()
        for name in SplitFixture.trip.names {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: files.appending(path: name).path).hasPrefix("/dev/fd/"))
        }
        #expect(try input.privateCopy() == nil) // Joined, they aren't an archive.
        let sevenZip = try #require(SevenZip.bundled())
        // More than once, from wherever the last one left off.
        for _ in 0..<2 { #expect(try await sevenZip.read(["t", input.path], input: input, password: nil).status == 0) }
    }

    /// Some versions of macOS kept 7-Zip from opening a descriptor of a private file (#112).
    @Test(arguments: [SplitFixture.trip, .harbor])
    func refusedPartsAreCopied(fixture: SplitFixture) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        let input = try SevenZip.Prepared(try input(fixture, in: folder.url))
        defer { input.cleanUp() }
        // Links that can't be opened, in place of the ones to the descriptors.
        let closed = folder.url.appending(path: "closed")
        try Data([1]).write(to: closed)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        let files = URL(filePath: input.path).deletingLastPathComponent()
        for name in fixture.names {
            try FileManager.default.removeItem(at: files.appending(path: name))
            try FileManager.default.createSymbolicLink(at: files.appending(path: name), withDestinationURL: closed)
        }
        let sevenZip = try #require(SevenZip.bundled())
        for command in [["l", "-slt"], ["t"]] {
            #expect(SevenZip.refusesInput(try await sevenZip.run(command + [input.path], input: nil, password: nil), at: input.path))
        }
        #expect(try await sevenZip.read(["t", input.path], input: input, password: nil).status == 0)
        for name in fixture.names {
            #expect(try Data(contentsOf: files.appending(path: name)) == Data(contentsOf: folder.url.appending(path: name)))
        }
        #expect(try !input.copyParts())
    }

    @Test func otherFailuresAreNotRefusals() {
        for errors in ["ERROR: Wrong password : a.txt\n", "Missing volume : a.z01\n", "ERROR: a.zip\nCannot open the file as archive\n",
                       "ERROR: errno=13 : Permission denied : /out/a.txt\n", "ERROR: a.rar : opening : errno=12 : Cannot allocate memory\n"] {
            #expect(!SevenZip.refusesInput(.init(status: 2, output: "", errors: errors), at: "/in/a.zip"))
        }
        // What looking at a link can come to when another program looks at the same number.
        #expect(SevenZip.refusesInput(.init(status: 2, output: "", errors: "\nERROR:\nCannot find archive file : errno=9 : Bad file descriptor : /in/a.zip\n"), at: "/in/a.zip"))
        #expect(!SevenZip.refusesInput(.init(status: 2, output: "", errors: "\nERROR:\nCannot find archive file : errno=2 : No such file or directory : /in/a.zip\n"), at: "/in/a.zip"))
        // As macOS 27.3 words it when 7-Zip may not even look at the file.
        for (path, isRefused) in [("/in/a.zip", true), ("/in/b.zip", false)] {
            let errors = "\nERROR: errno=1 : Operation not permitted\n\(path)\n\n\n\nSystem ERROR:\nerrno=1 : Operation not permitted\n"
            #expect(SevenZip.refusesInput(.init(status: 2, output: "", errors: errors), at: "/in/a.zip") == isRefused)
        }
    }

    private func input(_ fixture: SplitFixture, in folder: URL) throws -> ArchiveInput {
        .parts(try ([fixture.main] + fixture.names.filter { $0 != fixture.main }).map {
            .init(handle: try FileHandle(forReadingFrom: folder.appending(path: $0)), name: $0)
        })
    }
}

@Suite("Opening a linked set", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"), .serialized)
@MainActor
struct LinkedSetOpeningTests {
    private func app() throws -> AppState {
        let app = AppState()
        app.presentsArchiveWindows = false
        app.glance.presentsWindow = false
        app.presentationDefaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        return app
    }

    private func opened(_ app: AppState) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while app.isOpening, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!app.isOpening)
    }

    /// One window for the set, whichever part it was opened with, and nothing in it can be changed.
    @Test(arguments: [(SplitFixture.trip, ["Trip.z02"]), (.harbor, ["Harbor.part3.rar"]), (.orchard, ["Orchard.r01"]),
                      (.trip, SplitFixture.trip.names), (.harbor, SplitFixture.harbor.names)])
    func anyPartOpensTheMainFile(fixture: SplitFixture, chosen: [String]) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        let app = try app()
        app.receive(chosen.map { folder.url.appending(path: $0) })
        try await opened(app)
        let model = try #require(app.browser)
        #expect(app.openFailure == nil && app.archiveSessions.count == 1)
        #expect(model.archive.name == fixture.main && model.archive.source?.volumes == fixture.names.count)
        #expect(model.editSession.readOnlyReason != nil && model.savedArchiveOffer == nil)
        #expect(Extraction.folderName(for: model.archive) == fixture.stem)
        // Another part of it is the archive that's open.
        app.openPreferred(folder.url.appending(path: fixture.names[1]))
        #expect(app.browser === model && app.archiveSessions.count == 1)
        app.mainWindowDidClose(.browser)
    }

    @Test(arguments: [(SplitFixture.trip, "Trip.z02", "Trip.zip"), (.harbor, "Harbor.part3.rar", "Harbor.part2.rar"),
                      (.trip, "Trip.zip", "Trip.z01")])
    func aGapIsNamedWhereItFails(fixture: SplitFixture, gone: String, chosen: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try fixture.copy(to: folder.url)
        try FileManager.default.removeItem(at: folder.url.appending(path: gone))
        let app = try app()
        app.receive([folder.url.appending(path: chosen)])
        try await opened(app)
        let failure = try #require(app.openFailure?.failure)
        #expect(app.browser == nil && failure.kind == .missingParts && failure.code.description == "OPN-102")
        #expect([failure.title, failure.advice].contains { $0.contains(gone) })
    }
}
