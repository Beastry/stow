import Foundation
import Testing
@testable import Stow

/// An archive file that is gone or empty isn't damaged, and says so before anything else is asked.
@Suite("Archive files that are gone or empty")
@MainActor
struct ArchiveFileTests {
    private nonisolated static let names = ["a.zip", "a.tar.gz", "a.lz4", "a.zip.001", "a.tar.xz.002", "a.part1.rar", "a.part2.rar", "a.rar", "a.z01"]

    private func folder(with names: [String], _ bytes: Data = Data([1, 2, 3])) throws -> TemporaryFolder {
        let folder = try TemporaryFolder()
        for name in names { try bytes.write(to: folder.url.appending(path: name)) }
        return folder
    }

    @Test(arguments: names)
    func aFileThatIsGoneIsCalledGone(name: String) async throws {
        let folder = try folder(with: [])
        defer { folder.cleanUp() }
        for url in [folder.url.appending(path: name), folder.url.appending(path: "Gone").appending(path: name)] {
            await expectEngineFailure(.fileGone) { _ = try await ArchiveEngine.shared.list(url) }
            await expectEngineFailure(.fileGone) { _ = try await ArchiveEngine.shared.extract(url, paths: []) { _ in } }
            await expectEngineFailure(.fileGone) { _ = try await ArchiveCheck.run(url) }
        }
    }

    @Test(arguments: names)
    func anEmptyFileIsCalledEmpty(name: String) async throws {
        let folder = try folder(with: [name], Data())
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: name)
        await expectEngineFailure(.fileEmpty) { _ = try await ArchiveEngine.shared.list(url) }
        await expectEngineFailure(.fileEmpty) { _ = try await ArchiveEngine.shared.extract(url, paths: []) { _ in } }
        await expectEngineFailure(.fileEmpty) { _ = try await ArchiveCheck.run(url) }
    }

    /// Its other parts are still there: that's a missing part, and which one is known.
    @Test(arguments: [("a.zip.001", ["a.zip.002"]), ("a.tar.gz.003", ["a.tar.gz.001", "a.tar.gz.002"]), ("a.rar", ["a.r00"]),
                      ("a.zip", ["a.z01"])])
    func aPartGoneFromAmongOthersIsNamed(gone: String, others: [String]) async throws {
        let folder = try folder(with: others)
        defer { folder.cleanUp() }
        let error = await expectEngineFailure(.missingVolume) { _ = try await ArchiveEngine.shared.list(folder.url.appending(path: gone)) }
        #expect(error?.message.contains("“\(gone)”") == true)
    }

    @Test func theFailuresSayWhatToDo() {
        for operation in [Failure.Operation.open, .extract, .verify] {
            let gone = Failure(EngineError(.fileGone), operation, name: "a.zip"), empty = Failure(EngineError(.fileEmpty), operation, name: "a.zip")
            #expect(gone.kind == .fileGone && gone.action == .tryAgain && gone.code.reason == .fileGone)
            #expect(empty.kind == .fileEmpty && empty.action == .showInFinder && empty.code.reason == .fileEmpty)
            #expect(gone.title.contains("a.zip") && empty.title.contains("a.zip") && gone.title != empty.title)
        }
    }
}
