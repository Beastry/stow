import Foundation
import Testing
@testable import Stow

/// Disk images: what goes in comes out, and what fails says why. Each of these once went wrong.
@Suite("Disk image faults", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct DiskImageFaultTests {
    /// A folder to pack from, and one to pack into.
    private struct Place {
        let folder: TemporaryFolder
        var source: URL { folder.url.appending(path: "Source", directoryHint: .isDirectory) }
        var out: URL { folder.url.appending(path: "Out", directoryHint: .isDirectory) }

        init() throws {
            folder = try TemporaryFolder()
            for url in [source, out] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        }

        @discardableResult
        func write(_ text: String, to path: String) throws -> URL {
            let url = source.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }

        func cleanUp() { DiskImageCreation.remove(folder.url) }
    }

    /// Packs as the Pack window does, and opens the result.
    private func pack(_ sources: [URL], in place: Place, configure: (inout PackOptions) -> Void = { _ in }) async throws -> Archive {
        let request = try await PackRequest.gather(sources, exclusions: PackExclusions())
        var options = PackOptions()
        options.setAudience(.mac)
        options.setFormat(.dmg)
        configure(&options)
        let job = PackPlan(request: request, options: options, password: "", overrides: [:], name: "Packed", destination: place.out).job()
        let image = try #require(try await ArchiveCreation.run(job.items, totalBytes: job.totalBytes, attributes: job.attributes,
                                                               request: job.request, named: job.name, in: place.out) { _ in }.placed.first)
        return Archive(listing: try await ArchiveEngine.shared.list(image), url: image)
    }

    private func top(_ archive: Archive) -> Set<String> { Set(archive.children(of: archive.volumeRoot).map(\.name)) }

    // MARK: Opening

    /// HFS+ keeps a file with several names once, in a folder Stow hides. Every name came out empty,
    /// and 7-Zip called it a success.
    @Test func hardLinkedFilesHaveTheirContents() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let url = try InstallEngineTests.fixture("HardLinks-HFS.dmg")
        let archive = Archive(listing: try await ArchiveEngine.shared.list(url), url: url)
        let text = "The same file, three times.\n"
        let names = ["One.txt", "Two.txt", "Folder/Three.txt"]
        for name in names {
            #expect(archive.entry(at: archive.volumeRoot + "/" + name)?.size == Int64(text.utf8.count), "\(name)")
        }
        let extracted = try await Extraction.run(archive, selection: nil, to: place.out) { _ in }
        #expect(extracted.isComplete)
        let root = try #require(extracted.placed.first)
        for name in names {
            let file = root.appending(path: name)
            #expect(try String(contentsOf: file, encoding: .utf8) == text, "\(name)")
            #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o640, "\(name)")
        }
        // "AC/DC.txt" in the Finder, as from an APFS image; it was "AC_DC.txt".
        #expect(try String(contentsOf: root.appending(path: "AC:DC.txt"), encoding: .utf8) == "plain\n")
    }

    // MARK: Making

    /// Its contents were at the top: a disk with "Contents" on it, and no app.
    @Test(arguments: [false, true])
    func anAppChosenAloneIsOnTheDisk(applicationsLink: Bool) async throws {
        let place = try Place()
        defer { place.cleanUp() }
        try place.write("plist", to: "Tool.app/Contents/Info.plist")
        try place.write("code", to: "Tool.app/Contents/MacOS/Tool")
        let archive = try await pack([place.source.appending(path: "Tool.app")], in: place) {
            $0.diskImageApplicationsLink = applicationsLink
        }
        #expect(top(archive) == ["Tool.app"])
        #expect(archive.dropTargets.contains { $0.folder == "/Applications" } == applicationsLink)
        #expect(archive.entry(at: archive.volumeRoot + "/Tool.app/Contents/MacOS/Tool") != nil)
    }

    /// To a Mac's disk "applications" is the same name, so the shortcut couldn't be made, nor the image.
    @Test func aFolderNamedApplicationsInAnotherCaseIsKept() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        try place.write("a", to: "applications/list.txt")
        try place.write("b", to: "b.txt")
        let archive = try await pack([place.source], in: place) { $0.diskImageApplicationsLink = true }
        #expect(top(archive) == ["applications", "b.txt"])
    }

    /// Names that a Mac's disk takes for one: the folders' contents were mixed without a word.
    @Test func foldersThatDifferOnlyInCaseAreNotMixed() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let first = try place.write("1", to: "A/Docs/one.txt"), second = try place.write("2", to: "B/docs/two.txt")
        let items = [("Docs", first.deletingLastPathComponent()), ("Docs/one.txt", first),
                     ("docs", second.deletingLastPathComponent()), ("docs/two.txt", second)]
            .map { TreeStream.Item(source: $0.1, path: $0.0) }
        let error = await #expect(throws: EngineError.self) {
            try await DiskImageCreation.stage(items, in: place.out.appending(path: "Volume"))
        }
        #expect(error?.message.contains("“Docs” and “docs”") == true, "\(String(describing: error))")
    }

    /// 130 accented letters fit on the Mac's own disk; HFS+ stores them as 260. The whole image failed
    /// with "exited with 1".
    @Test func aNameTooLongForTheImageIsNamed() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let name = String(repeating: "\u{e9}", count: 130)
        try place.write("b", to: "Docs/b.txt")
        // A URL's path is decomposed, and then macOS doesn't take it: as another app would make it.
        let descriptor = open(place.source.path + "/Docs/" + name, O_CREAT | O_WRONLY, 0o600)
        try #require(descriptor >= 0)
        close(descriptor)
        let error = await #expect(throws: EngineError.self) { _ = try await pack([place.source], in: place) }
        #expect(error?.message.contains(name) == true, "\(String(describing: error))")
        #expect(TemporaryFolder.contents(of: place.out).isEmpty)
        #expect(DiskImageCreation.nameTooLong(in: ["Docs", "Docs/" + String(repeating: "\u{e9}", count: 127)]) == nil)
    }

    /// `-quiet` kept hdiutil's reason back, so a full disk was "hdiutil convert exited with 1".
    @Test func aFailureSaysWhatHdiutilSaid() {
        let warning = "hdiutil: WARNING: 'hdiutil convert -format ...' is deprecated. Please use 'diskutil' instead.\n"
        func failure(_ verb: String, _ errors: String, full: Bool = false) -> EngineError {
            DiskImageCreation.failure(of: verb, status: 1, errors: errors, diskIsFull: full)
        }
        #expect(failure("convert", warning + "hdiutil: convert failed - No space left on device\n").failure == .diskFull)
        #expect(failure("convert", warning + "hdiutil: convert failed - Input/output error\n").message
            .hasSuffix("(hdiutil: convert failed - Input/output error)"))
        #expect(failure("verify", warning).message.hasSuffix("(hdiutil verify exited with 1)"))
        // `makehybrid` says this about anything, and Stow would tell people to change the folder's permissions.
        let vague = "\nhdiutil: makehybrid failed - Operation not permitted\n"
        #expect(failure("makehybrid", vague, full: true).failure == .diskFull)
        let unknown = failure("makehybrid", vague)
        #expect(unknown.failure == .failed)
        #expect(Failure(unknown, .pack, name: "A", destination: FileManager.default.temporaryDirectory).kind == .other)
    }

    /// The copies of locked files are locked too. They stayed behind, with a password in plain sight.
    @Test(arguments: ["locked", "undeletable"])
    func copiesOfLockedFilesGoAway(kind: String) async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let file = try place.write("secret", to: "Docs/plan.txt")
        if kind == "locked" {
            try #require(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        } else {
            let chmod = try Process.run(URL(filePath: "/bin/chmod"), arguments: ["+a", "everyone deny delete", file.path])
            chmod.waitUntilExit()
            try #require(chmod.terminationStatus == 0)
        }
        let staged = place.out.appending(path: "Volume", directoryHint: .isDirectory)
        try await DiskImageCreation.stage([TreeStream.Item(source: file, path: "Docs/plan.txt")], in: staged)
        #expect(TemporaryFolder.contents(of: staged) == ["plan.txt"])
        DiskImageCreation.remove(staged)
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        // The person's own file stays as it was.
        var info = stat()
        #expect(lstat(file.path, &info) == 0 && (info.st_flags & UInt32(UF_IMMUTABLE) != 0) == (kind == "locked"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "secret")
    }

    @Test func onlyAMacsDisksKeepPermissions() {
        #expect(DiskImageCreation.keepsDetails(FileManager.default.temporaryDirectory))
        #expect(!DiskImageCreation.keepsDetails(URL(filePath: "/dev")))
        #expect(!DiskImageCreation.keepsDetails(URL(filePath: "/nowhere")))
    }

    // MARK: Volumes 7-Zip can't open

    /// They listed as "0.MBR" and "1.Windows_NTFS", or "4.hfs" and "5.hfs", and extracted like that.
    @Test(arguments: ["Volume-ExFAT.dmg", "Volumes-Two.dmg"])
    func partitionsAreNoContents(name: String) async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let image = place.out.appending(path: name)
        try FileManager.default.copyItem(at: try InstallEngineTests.fixture(name), to: image)
        let error = await #expect(throws: EngineError.self) { _ = try await ArchiveEngine.shared.list(image) }
        #expect(error?.failure == .notAnArchive)

        let content = try await ArchivePreviewLoader.load(image) { try await ArchiveEngine.shared.list($0) }
        guard case .fallback(let fallback) = content else { Issue.record("listed"); return }
        #expect(fallback.message.contains("Finder"), "\(fallback.message)")

        // Extract Here from Finder.
        var failures: [Failure] = []
        let actions = SystemActions(jobs: BackgroundJobs(delay: .seconds(60)))
        actions.explainer = { failure, _ in failures.append(failure); return nil }
        let before = TemporaryFolder.contents(of: place.out)
        actions.perform(.extractHere, on: [image])
        let deadline = ContinuousClock.now + .seconds(20)
        while actions.pendingRequests > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(TemporaryFolder.contents(of: place.out) == before)
        #expect(failures.map(\.action) == [.openInFinder])
        #expect(failures.first?.advice.contains("disk image") == true, "\(failures)")
    }

    /// Extracting an image with a password only said that it's no archive, unlike opening it.
    @Test(arguments: [Failure.Operation.extract, .verify])
    func anImageWithAPasswordIsExplainedEverywhere(operation: Failure.Operation) throws {
        let place = try Place()
        defer { place.cleanUp() }
        let image = place.out.appending(path: "Private.dmg")
        try (Data("encrcdsa".utf8) + Data(count: 64)).write(to: image)
        let failure = Failure.reading(image, EngineError(.notAnArchive), operation)
        #expect(failure.advice.contains("encrypted") && failure.action == .openInFinder)
        let other = Failure.reading(place.out.appending(path: "Notes.zip"), EngineError(.notAnArchive), operation)
        #expect(other.action != .openInFinder)
    }

    /// With Stow as the app for disk images, "Open in Finder" only opened Stow again.
    @Test func openInFinderIsNotStow() throws {
        let mounter = try #require(DiskImageCheck.mounter)
        #expect(Bundle(url: mounter)?.bundleIdentifier == "com.apple.DiskImageMounter")
    }

    // MARK: In Quick Look

    /// It said "This file isn't an archive Stow can open", as if the image were broken.
    @Test func quickLookExplainsAnImageWithAPassword() async throws {
        let place = try Place()
        defer { place.cleanUp() }
        let file = try place.write("a", to: "a.txt")
        var request = CreateRequest(operationID: "x", archiveName: "Private", format: .dmg)
        request.password = "secret"
        let image = try #require(try await DiskImageCreation.run([TreeStream.Item(source: file, path: "a.txt")], request: request,
                                                                 named: "Private", in: place.out, conflict: .keepBoth) { _ in }.placed.first)
        let content = try await ArchivePreviewLoader.load(image) { try await ArchiveEngine.shared.list($0) }
        guard case .fallback(let fallback) = content else { Issue.record("listed"); return }
        #expect(fallback.isEncrypted)
        #expect(fallback.message.contains("encrypted") && fallback.message.contains("Finder"), "\(fallback.message)")
    }
}
