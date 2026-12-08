import Foundation
import Testing
@testable import Stow

/// Archives that list fine but used to extract badly, from the #329 compatibility probe: modes
/// that lock the extracted file, destinations that can be written but not read, names 7-Zip lists
/// differently from how it writes them, and entries this Mac can't create.
@Suite("Extraction compatibility", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct ExtractionCompatibilityTests {
    private func extract(_ entries: [ZipFixture.Entry], selecting paths: [String]? = nil, destinationMode: Int16? = nil,
                         in folder: TemporaryFolder) async throws -> (Extraction.Result, URL) {
        let zip = folder.url.appending(path: "Probe.zip")
        try ZipFixture(entries: entries).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let destination = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        if let destinationMode {
            try FileManager.default.setAttributes([.posixPermissions: destinationMode], ofItemAtPath: destination.path)
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path) }
        let selection = try paths.map { try $0.map { try #require(archive.entry(at: $0)) } }
        let result = try await Extraction.run(archive, selection: selection, to: destination) { _ in }
        return (result, destination)
    }

    private func mode(of url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    @Test func filesStoredWithoutPermissionsOrWithSetIDBitsExtractUsable() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (result, out) = try await extract([
            ZipFixture.Entry(name: "locked.txt", data: Data("locked".utf8), mode: 0o100000),
            ZipFixture.Entry(name: "suid", data: Data("suid".utf8), mode: 0o104755),
            ZipFixture.Entry(name: "sgid", data: Data("sgid".utf8), mode: 0o102750),
        ], in: folder)

        #expect(result.isComplete)
        let probe = out.appending(path: "Probe")
        #expect(try String(contentsOf: probe.appending(path: "locked.txt"), encoding: .utf8) == "locked")
        #expect(try mode(of: probe.appending(path: "locked.txt")) == 0o644)
        #expect(try mode(of: probe.appending(path: "suid")) == 0o755)
        #expect(try mode(of: probe.appending(path: "sgid")) == 0o750)
    }

    @Test func extractsIntoAFolderThatCanBeWrittenButNotRead() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let (result, out) = try await extract([.file("a.txt", "a"), .file("Docs/b.txt", "b")],
                                              destinationMode: 0o300, in: folder)
        #expect(result.isComplete)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out.path)
        #expect(TemporaryFolder.contents(of: out) == ["Probe", "Probe/Docs", "Probe/Docs/b.txt", "Probe/a.txt"])

        // A single item lands on its own, by name, where nothing can be listed first.
        let single = try TemporaryFolder()
        defer { single.cleanUp() }
        let (alone, lone) = try await extract([.file("a.txt", "a")], destinationMode: 0o300, in: single)
        #expect(alone.isComplete)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lone.path)
        #expect(TemporaryFolder.contents(of: lone) == ["a.txt"])
    }

    @Test func aLineBreakInANameExtractsUnderTheNameTheBrowserShows() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "Probe.zip")
        try ZipFixture(entries: [.file("new\nline.txt", "newline"), .file("tab\there.txt", "tab")]).write(to: zip)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        #expect(Set(archive.files.map(\.path)) == ["new_line.txt", "tab\there.txt"])

        let (result, out) = try await extract([.file("new\nline.txt", "newline"), .file("tab\there.txt", "tab")], in: folder)
        #expect(result.isComplete)
        #expect(TemporaryFolder.contents(of: out) == ["Probe", "Probe/new_line.txt", "Probe/tab\there.txt"])
    }

    @Test func entriesThisMacCantCreateAreLeftOutAndTheRestExtracts() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let deep = (0..<20).map { "folder-\($0)-" + String(repeating: "x", count: 50) }.joined(separator: "/") + "/deep.txt"
        let (result, out) = try await extract([
            .file("thing", "file"), .file("thing/inside.txt", "inside"), .file(deep, "deep"), .file("ok.txt", "ok"),
        ], in: folder)

        #expect(!result.isComplete)
        #expect(Set(result.report.unwritableItems) == ["thing/inside.txt", deep])
        // The folders made on the way to the long path are gone with it.
        #expect(TemporaryFolder.contents(of: out) == ["Probe", "Probe/ok.txt", "Probe/thing"])
        let probe = out.appending(path: "Probe")
        #expect(try String(contentsOf: probe.appending(path: "ok.txt"), encoding: .utf8) == "ok")
        #expect(try String(contentsOf: probe.appending(path: "thing"), encoding: .utf8) == "file")
        let finding = try #require(result.findings.first { $0.title == "2 items macOS can’t create" })
        #expect(finding.severity == .caution)
        #expect(!finding.detail.contains("StowEngineStaging"))

        // Chosen on its own, the long path says why instead of reporting an empty extraction.
        let alone = try TemporaryFolder()
        defer { alone.cleanUp() }
        await #expect {
            _ = try await extract([.file(deep, "deep"), .file("ok.txt", "ok")], selecting: [deep], in: alone)
        } throws: { error in
            (error as? EngineError)?.message.hasPrefix("macOS can’t create") == true
        }
    }

    @Test func readsSevenZipsCantCreateErrorsAsArchivePaths() {
        let root = URL(filePath: "/tmp/StowEngineStaging/A/Extract-B", directoryHint: .isDirectory)
        let errors = """
            ERROR: Cannot open output file : errno=63 : File name too long : /tmp/StowEngineStaging/A/Extract-B/a/long.txt
            ERROR: Cannot open output file : errno=20 : Not a directory : /tmp/StowEngineStaging/A/Extract-B/thing/in : side.txt
            ERROR: Cannot open output file : errno=28 : No space left on device : /tmp/StowEngineStaging/A/Extract-B/full.bin
            ERROR: Cannot open output file : errno=63 : File name too long : /elsewhere/x.txt
            """
        #expect(SevenZip.unwritableOutputs(in: errors, under: root) == ["a/long.txt", "thing/in : side.txt"])

        // A full disk is still a failure; refused names alone are not.
        let full = SevenZip.RunResult(status: 2, output: "", errors: errors)
        #expect(throws: EngineError.self) {
            try SevenZip.check(full, leaving: [], SevenZip.unwritableOutputs(in: errors, under: root))
        }
        let onlyNames = SevenZip.RunResult(status: 2, output: "", errors: String(errors.split(separator: "\n")[0]))
        #expect(throws: Never.self) {
            try SevenZip.check(onlyNames, leaving: [], SevenZip.unwritableOutputs(in: onlyNames.errors, under: root))
        }
    }
}
