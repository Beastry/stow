import Foundation
import Synchronization
import Testing
@testable import Stow

/// A folder to pack: text, a script, a link, a Finder file, a name Windows rejects, and a tag.
private struct SourceTree {
    let folder: TemporaryFolder
    var project: URL { folder.url.appending(path: "Project", directoryHint: .isDirectory) }

    init() throws {
        folder = try TemporaryFolder()
        let fileManager = FileManager.default
        let project = folder.url.appending(path: "Project", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: project.appending(path: "Docs"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: project.appending(path: "Empty"), withIntermediateDirectories: true)
        try Data(String(repeating: "Read me. ", count: 400).utf8).write(to: project.appending(path: "README.md"))
        try Data("a".utf8).write(to: project.appending(path: "Docs/a.txt"))
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: project.appending(path: "run.sh"))
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: project.appending(path: "run.sh").path)
        try Data("final".utf8).write(to: project.appending(path: "Q3: Final?.txt"))
        try Data([0, 0, 0, 1]).write(to: project.appending(path: ".DS_Store"))
        try fileManager.createSymbolicLink(atPath: project.appending(path: "link").path, withDestinationPath: "README.md")
        let tag = Array("bplist00-tag".utf8)
        setxattr(project.appending(path: "README.md").path, "com.apple.metadata:_kMDItemUserTags", tag, tag.count, 0, 0)
    }

    func cleanUp() { folder.cleanUp() }
}

@MainActor
private func pack(_ tree: SourceTree, audience: Audience, format: PackFormat, password: String? = nil,
                  volumeSize: Int64? = nil, verify: Bool = false, overrides: [String: String] = [:],
                  conflict: ArchiveCreation.Conflict = .keepBoth,
                  diskImageFilesystem: DiskImageFilesystem = .hfsPlus,
                  diskImageApplicationsLink: Bool = false,
                  diskImageFinderChrome: Bool = false,
                  comment: String = "",
                  configure: (inout PackOptions) -> Void = { _ in },
                  into destination: URL) async throws -> (ArchiveCreation.Result, PackReport) {
    let request = PackRequest.collect([tree.project])
    var options = PackOptions()
    options.setAudience(audience)
    options.setFormat(format)
    options.usesPassword = password != nil
    options.split = volumeSize.map { SplitSize(rawValue: $0) } ?? .none
    options.verify = verify
    options.diskImageFilesystem = diskImageFilesystem
    options.diskImageApplicationsLink = diskImageApplicationsLink
    options.diskImageFinderChrome = diskImageFinderChrome
    configure(&options)
    let report = Compatibility.report(for: request.files, options: options, password: password ?? "", overrides: overrides)
    let metadata = options.effectiveKeepsMacMetadata
    var create = CreateRequest(operationID: UUID().uuidString, archiveName: "Project", format: options.format,
                               level: options.level, password: options.usesPassword ? password : nil,
                               volumeSize: options.split.isNone ? nil : options.split.rawValue,
                               keepsMacMetadata: metadata, verify: options.verify,
                               threads: options.effectiveThreads(global: nil),
                               diskImageFilesystem: options.format == .dmg ? options.diskImageFilesystem : .hfsPlus,
                               diskImageApplicationsLink: options.format == .dmg && options.diskImageApplicationsLink,
                               diskImageFinderChrome: options.format == .dmg && options.diskImageFinderChrome)
    create.encryptFilenames = options.format == .sevenZip && options.encryptFilenames
    create.partCount = options.format.supportsPartCount ? options.partCount : nil
    create.archiveComment = options.storedZipComment(comment)
    let result = try await ArchiveCreation.run(report.items, totalBytes: report.totalBytes, attributes: metadata,
                                               request: create, named: "Project", in: destination,
                                               conflict: conflict) { _ in }
    return (result, report)
}


@Suite("Packing", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct PackingTests {
    /// Nothing on screen says what Quick Compress leaves out, so left alone it leaves nothing out:
    /// for Windows, an app's framework would lose the links it needs to open.
    @Test func quickCompressKeepsLinksAndNamesUntilAnotherPurposeIsChosen() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let framework = temp.url.appending(path: "Sample.framework", directoryHint: .isDirectory)
        let version = framework.appending(path: "Versions/A", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
        try Data("code".utf8).write(to: version.appending(path: "Sample"))
        try Data("note".utf8).write(to: version.appending(path: "What?.txt"))
        try FileManager.default.createSymbolicLink(atPath: framework.appending(path: "Versions/Current").path, withDestinationPath: "A")
        try FileManager.default.createSymbolicLink(atPath: framework.appending(path: "Sample").path, withDestinationPath: "Versions/Current/Sample")
        let name = "QuickCompressPurpose.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }

        func names(_ archive: String) async throws -> Set<String> {
            let output = temp.url.appending(path: archive)
            try await EnginePacker().pack([framework], options: QuickCompress.options(in: store), to: output) { _ in }
            return Set(try await ArchiveEngine.shared.list(output).entries.map(\.path))
        }
        let links: Set = ["Sample.framework/Versions/Current", "Sample.framework/Sample"]
        let untouched = try await names("default.zip")
        #expect(untouched.isSuperset(of: links.union(["Sample.framework/Versions/A/What?.txt"])))

        store.set(Audience.windows.rawValue, forKey: SettingsKeys.packAudience)
        let forWindows = try await names("windows.zip")
        #expect(forWindows.isDisjoint(with: links))
        #expect(!forWindows.contains("Sample.framework/Versions/A/What?.txt"))
    }

    @Test func quickCompressUsesCompoundFormatWithoutDuplicatingItsSuffix() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let input = temp.url.appending(path: "note.txt")
        let bytes = Data("quick packing defaults".utf8)
        try bytes.write(to: input)
        let name = "PackingDefaults.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        store.set(Audience.linux.rawValue, forKey: "PackAudience")
        PackPreferences.setFormat(.tarXz, for: .linux, in: store)
        PackPreferences.setLevel(.fast, for: .linux, in: store)
        let options = QuickCompress.options(in: store)
        let output = QuickCompress.destination(for: [input], format: options.format) {
            FileManager.default.fileExists(atPath: $0.path)
        }
        try await EnginePacker().pack([input], options: options, to: output) { _ in }
        #expect(output.lastPathComponent == "note.tar.xz")
        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(!FileManager.default.fileExists(atPath: temp.url.appending(path: "note.tar.tar.xz").path))
        let listing = try await ArchiveEngine.shared.list(output)
        let archive = Archive(listing: listing, url: output)
        let destination = temp.url.appending(path: "Extracted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let result = try await Extraction.run(archive, selection: nil, to: destination) { _ in }
        let extracted = try #require(result.placed.first)
        #expect(try Data(contentsOf: extracted) == bytes)
        let next = QuickCompress.destination(for: [input], format: options.format) {
            FileManager.default.fileExists(atPath: $0.path)
        }
        #expect(next.lastPathComponent == "note 2.tar.xz")
        try await EnginePacker().pack([input], options: options, to: next) { _ in }
        #expect(FileManager.default.fileExists(atPath: next.path))
        #expect(FileManager.default.fileExists(atPath: output.path))
    }

    /// #23: a folder packed as a DMG for Macs opens as a disk with the folder's contents at the top,
    /// links and permissions intact. Made by hdiutil in the sandboxed test host, as in the app.
    @Test func makesADiskImageFromAFolder() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .mac, format: .dmg, verify: true, into: out)
        #expect(result.placed.map(\.lastPathComponent) == ["Project.dmg"])
        #expect(result.report.verified)
        #expect(report.notes.contains { $0.title == "Opens like a disk on any Mac" })

        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        let archive = Archive(listing: listing, url: result.placed[0])
        #expect(archive.format == .dmg)
        let top = Set(archive.children(of: archive.volumeRoot).map(\.name))
        #expect(top.isSuperset(of: ["README.md", "Docs", "run.sh", "link", "Empty"]), "\(listing.entries.map(\.path))")
        #expect(!top.contains("Project"))

        let extracted = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        let root = try #require(extracted.placed.first)
        let base = root
        let files = TemporaryFolder.contents(of: base)
        let readme = try #require(files.first { $0.hasSuffix("README.md") }, "\(files)")
        let folder = base.appending(path: (readme as NSString).deletingLastPathComponent)
        #expect(try String(contentsOf: folder.appending(path: "Docs/a.txt"), encoding: .utf8) == "a")
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appending(path: "run.sh").path)[.posixPermissions] as? Int
        #expect(mode == 0o755)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder.appending(path: "link").path) == "README.md")
    }

    /// #77: Applications shortcut becomes a drop target; content still extracts.
    @Test func diskImageWithApplicationsShortcut() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .mac, format: .dmg, verify: true,
                                              diskImageApplicationsLink: true, into: out)
        #expect(report.notes.contains { $0.title == "Includes an Applications shortcut" })
        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        let archive = Archive(listing: listing, url: result.placed[0])
        #expect(archive.dropTargets.contains { $0.folder == "/Applications" },
                "dropTargets=\(archive.dropTargets) entries=\(listing.entries.map(\.path))")
        #expect(archive.installerExtras.contains { $0.hasSuffix("Applications") })
        let top = Set(archive.children(of: archive.volumeRoot).map(\.name))
        #expect(top.isSuperset(of: ["README.md", "Docs", "run.sh"]))
        #expect(!top.contains("Applications")) // hidden as installer layout
    }

    @Test func diskImageFinderChromeIsHiddenInstallerMetadata() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let resources = tree.project.appending(path: "Foo.app/Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data([0x69, 0x63, 0x6e, 0x73, 0, 0, 0, 8]).write(to: resources.appending(path: "Foo.icns"))
        let out = tree.folder.url.appending(path: "Out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let (result, report) = try await pack(tree, audience: .mac, format: .dmg,
                                              diskImageApplicationsLink: true, diskImageFinderChrome: true, into: out)
        #expect(report.notes.contains { $0.title == "Finder window layout" })
        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        let archive = Archive(listing: listing, url: result.placed[0])
        #expect(archive.installerExtras.contains { $0.hasSuffix(".DS_Store") })
        #expect(archive.installerExtras.contains { $0.hasSuffix(".VolumeIcon.icns") })
        #expect(archive.dropTargets.contains { $0.folder == "/Applications" })
        let names = Set(archive.children(of: archive.volumeRoot).map(\.name))
        #expect(names.contains("Foo.app"))
        #expect(!names.contains(".DS_Store") && !names.contains(".VolumeIcon.icns"))
    }

    /// #84: the whole image is encrypted, in the sandboxed test host as in the app. Finder's own tool
    /// opens it with the password and refuses another one.
    @Test(arguments: [(CompressionLevel.balanced, DiskImageFilesystem.hfsPlus), (.store, .apfs)])
    func diskImageWithAPasswordRoundTrips(level: CompressionLevel, filesystem: DiskImageFilesystem) async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let password = "pässwort 密码 '\"$1"

        let (result, report) = try await pack(tree, audience: .mac, format: .dmg, password: password, verify: true,
                                              diskImageFilesystem: filesystem, configure: { $0.level = level }, into: out)
        #expect(result.report.verified)
        #expect(report.notes.contains { $0.title == "Contents and file names are encrypted" })
        #expect(TemporaryFolder.contents(of: out) == ["Project.dmg"])
        #expect(!Self.hasUnencryptedLeftovers)

        let image = result.placed[0]
        #expect(DiskImageCheck.isEncrypted(image))
        let bytes = try Data(contentsOf: image)
        for clue in ["Read me.", "README", "run.sh", "Project"] { #expect(bytes.range(of: Data(clue.utf8)) == nil) }
        // Reads and decrypts all of it against its checksums. Seeing the files takes mounting, which the
        // sandbox doesn't allow, and hdiutil doesn't convert an encrypted image to a plain one.
        #expect(try Self.hdiutil(["verify", "-quiet", "-stdinpass", image.path], password: password) == 0)
        #expect(try Self.hdiutil(["verify", "-quiet", "-stdinpass", image.path], password: "another") != 0)
    }

    /// Files that aren't encrypted yet stay in Stow's container, and go when packing stops halfway.
    @Test func stoppingAnEncryptedDiskImageLeavesNothing() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let items = [TreeStream.Item(source: tree.project.appending(path: "README.md"), path: "README.md")]
        var request = CreateRequest(operationID: "x", archiveName: "Project", format: .dmg)
        request.password = "secret"
        let staged = Mutex(false)
        let work = Task { [request] in
            try await DiskImageCreation.run(items, request: request, named: "Project", in: out, conflict: .keepBoth) { progress in
                guard progress == 0.3 else { return }
                staged.withLock { $0 = Self.hasUnencryptedLeftovers }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: EngineError.self) { try await work.value }
        #expect(staged.withLock { $0 })
        #expect(!Self.hasUnencryptedLeftovers)
        #expect(TemporaryFolder.contents(of: out).isEmpty)
    }

    private nonisolated static var hasUnencryptedLeftovers: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: DiskImageCreation.privateParent.path))?.isEmpty == false
    }

    private static func hdiutil(_ arguments: [String], password: String) throws -> Int32 {
        let process = Process(), input = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(password.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// #77: APFS option still produces a browsable DMG (APFS when allowed, else HFS+ fallback).
    @Test func diskImageAPFSOptionRoundTrips() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .mac, format: .dmg, verify: true,
                                              diskImageFilesystem: .apfs, diskImageApplicationsLink: true, into: out)
        #expect(result.report.verified)
        #expect(report.notes.contains { $0.title == "APFS when the system allows" })
        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        let archive = Archive(listing: listing, url: result.placed[0])
        #expect(archive.format == .dmg)
        #expect(archive.dropTargets.contains { $0.folder == "/Applications" })
        let top = Set(archive.children(of: archive.volumeRoot).map(\.name))
        #expect(top.contains("README.md"))
    }

    /// DMG has its own test below: a disk's layout differs (one folder's contents at the top).
    @Test(arguments: PackFormat.allCases.filter { $0 != .dmg })
    func roundTripsThroughEveryFormat(format: PackFormat) async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, _) = try await pack(tree, audience: .linux, format: format, verify: true, into: out)

        #expect(result.placed.map(\.lastPathComponent) == ["Project." + format.fileExtension])
        #expect(result.report.verified)
        // Compressed TARs list as the TAR inside, like every other archive.
        let archiveURL = result.placed[0]
        let listing = try await ArchiveEngine.shared.list(archiveURL)
        let paths = Set(listing.entries.map(\.path))
        #expect(paths.isSuperset(of: ["Project", "Project/README.md", "Project/Docs/a.txt", "Project/Empty",
                                      "Project/run.sh", "Project/link", "Project/Q3: Final?.txt"]))
        #expect(!paths.contains("Project/.DS_Store"))
        #expect(listing.entries.first { $0.path == "Project/link" }?.isSymlink == true)

        let archive = Archive(listing: listing, url: archiveURL)
        let extracted = try await Extraction.run(archive, selection: nil, to: out) { _ in }
        let root = try #require(extracted.placed.first)
        #expect(try String(contentsOf: root.appending(path: "Docs/a.txt"), encoding: .utf8) == "a")
        let mode = try FileManager.default.attributesOfItem(atPath: root.appending(path: "run.sh").path)[.posixPermissions] as? Int
        #expect(mode == 0o755)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appending(path: "link").path) == "README.md")
    }

    @Test(arguments: [PackFormat.zip, .sevenZip])
    func encryptedArchivesNeedTheRightPassword(format: PackFormat) async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let (result, _) = try await pack(tree, audience: .windows, format: format, password: "correct horse", into: out)
        let archive = result.placed[0]
        let sevenZip = try #require(SevenZip.bundled())

        if format == .sevenZip {
            // File names are encrypted too: nothing to list without the password.
            await expectEngineFailure(.passwordRequired) { try await sevenZip.list(archive) }
        } else {
            let listing = try await sevenZip.list(archive)
            #expect(listing.entries.first { $0.path == "Project/README.md" }?.isEncrypted == true)
        }
        let wrong = out.appending(path: "wrong", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: wrong, withIntermediateDirectories: false)
        await expectEngineFailure(.wrongPassword) {
            _ = try await sevenZip.extract(archive, into: wrong, password: "battery staple") { _ in }
        }
        let right = out.appending(path: "right", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        _ = try await sevenZip.extract(archive, into: right, password: "correct horse") { _ in }
        #expect(try String(contentsOf: right.appending(path: "Project/Docs/a.txt"), encoding: .utf8) == "a")
    }

    @Test func splitsIntoVolumes() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        var noise = [UInt8](repeating: 0, count: 300_000)
        for index in noise.indices { noise[index] = UInt8.random(in: 0...255) }
        try Data(noise).write(to: tree.project.appending(path: "noise.bin"))
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, _) = try await pack(tree, audience: .windows, format: .sevenZip, volumeSize: 100_000,
                                         verify: true, into: out)

        #expect(result.placed.map(\.lastPathComponent) == ["Project.7z.001", "Project.7z.002", "Project.7z.003", "Project.7z.004"])
        #expect(result.report.verified)
        let sevenZip = try #require(SevenZip.bundled())
        let back = out.appending(path: "back", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
        _ = try await sevenZip.extract(result.placed[0], into: back) { _ in }
        #expect(try Data(contentsOf: back.appending(path: "Project/noise.bin")) == Data(noise))
    }

    /// #38: encryption, splitting and verification must work together through the app's XPC
    /// creation path, including reopening the published parts. scripts/stress-encrypted-split.sh
    /// repeats this check for the historical SIGTERM without slowing every CI run.
    @Test func encryptedSplitVerifiedArchiveRoundTrips() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        var random = SplitMix64(seed: 38)
        let bytes = Data((0..<350_000).map { _ in UInt8.random(in: 0...255, using: &random) })
        let source = tree.project.appending(path: "payload.bin")
        try bytes.write(to: source)
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let password = "packing-regression-fixture"
        let (result, _) = try await pack(tree, audience: .windows, format: .sevenZip,
                                         password: password, volumeSize: 100_000, verify: true,
                                         into: out)
        #expect(result.report.verified)
        try #require(result.placed.count > 2)
        let first = try #require(result.placed.first)
        #expect(first.lastPathComponent == "Project.7z.001")
        for part in result.placed.dropLast() {
            #expect(try part.resourceValues(forKeys: [.fileSizeKey]).fileSize == 100_000)
        }
        await expectEngineFailure(.passwordRequired) { _ = try await ArchiveEngine.shared.list(first) }
        await expectEngineFailure(.wrongPassword) {
            try await ArchiveEngine.shared.verify(first, password: "wrong")
        }
        let listing = try await ArchiveEngine.shared.list(first, password: password)
        #expect(listing.entries.contains { $0.path == "Project/payload.bin" && $0.isEncrypted })
        let extracted = try await ArchiveEngine.shared.extract(first, paths: [], password: password) { _ in }
        defer { ArchiveEngine.shared.discard(extracted) }
        let received = tree.folder.url.appending(path: "received", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: false)
        try await ArchiveEngine.shared.receive(extracted, into: received)
        #expect(try Data(contentsOf: received.appending(path: "Project/payload.bin")) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: out.path))
                == Set(result.placed.map(\.lastPathComponent)))
    }

    @Test func windowsGetsSafeNamesAndNoMacFiles() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .windows, format: .zip,
                                              overrides: ["Project/Docs": "Documents"], into: out)

        #expect(report.renames.map(\.to).sorted() == ["Documents", "Q3- Final-.txt"])
        #expect(report.excluded.map(\.path) == ["Project/.DS_Store"])
        #expect(report.leftOutLinks.map(\.path) == ["Project/link"])
        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        let paths = Set(listing.entries.map(\.path))
        #expect(paths.contains("Project/Q3- Final-.txt"))
        #expect(paths.contains("Project/Documents/a.txt"))
        #expect(!paths.contains { $0.contains(".DS_Store") || $0.contains("__MACOSX") || $0.hasSuffix("link") })
    }

    @Test func macKeepsTagsAsAppleDouble() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .mac, format: .zip, into: out)

        #expect(report.renames.isEmpty && report.excluded.isEmpty && report.leftOutLinks.isEmpty)
        let sevenZip = try #require(SevenZip.bundled())
        let back = out.appending(path: "back", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
        _ = try await sevenZip.extract(result.placed[0], into: back) { _ in }
        let double = try Data(contentsOf: back.appending(path: "__MACOSX/Project/._README.md"))
        #expect(double.prefix(4) == Data([0x00, 0x05, 0x16, 0x07]))
        #expect(double.range(of: Data("_kMDItemUserTags".utf8)) != nil)
        #expect(double.range(of: Data("com.apple.provenance".utf8)) == nil)
        #expect(FileManager.default.fileExists(atPath: back.appending(path: "Project/.DS_Store").path))
    }

    /// The engine works in a sandbox, where macOS marks every file it writes as quarantined. That
    /// mark is about its own copies: packed, it gave each file of a ZIP for Macs a pointless twin
    /// in `__MACOSX`. A mark the original had still goes along.
    @Test func onlyTheOriginalsOwnQuarantineIsKept() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let quarantine = "com.apple.quarantine"
        func names(_ url: URL) -> Set<String> { Set(MacMetadata.attributes(at: url.path).map(\.name)) }
        func write(_ name: String, in folder: String) throws -> URL {
            let folder = temp.url.appending(path: folder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: name)
            try Data(name.utf8).write(to: file)
            let mark = Array("0083;00000000;Sample;".utf8)
            if !names(file).contains(quarantine) { setxattr(file.path, quarantine, mark, mark.count, 0, 0) }
            try #require(names(file).contains(quarantine))
            return file
        }
        func twin(of name: String, in folder: String) -> Data? {
            try? Data(contentsOf: temp.url.appending(path: "\(folder)/__MACOSX/._\(name)"))
        }

        // As the engine finds its copies: marked by the system, whatever the original was.
        _ = try write("plain.txt", in: "Staged")
        let tagged = try write("tagged.txt", in: "Staged")
        let tag = Array("bplist00-tag".utf8)
        setxattr(tagged.path, "com.apple.metadata:_kMDItemUserTags", tag, tag.count, 0, 0)
        try MacMetadata.sequester(in: temp.url.appending(path: "Staged"))
        #expect(twin(of: "plain.txt", in: "Staged") == nil)
        let kept = try #require(twin(of: "tagged.txt", in: "Staged"))
        #expect(kept.range(of: Data("_kMDItemUserTags".utf8)) != nil)
        #expect(kept.range(of: Data(quarantine.utf8)) == nil)

        // A downloaded original, handed over the way the app hands files to the engine.
        let download = try write("download.txt", in: "Originals")
        let received = temp.url.appending(path: "Received", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: false)
        let stream = temp.url.appending(path: "stream")
        try #require(FileManager.default.createFile(atPath: stream.path, contents: nil))
        let output = try FileHandle(forWritingTo: stream)
        try TreeStream.write([.init(source: download, path: "download.txt")], to: output.fileDescriptor, attributes: true)
        try output.close()
        let input = try FileHandle(forReadingFrom: stream)
        try TreeStream.read(from: input.fileDescriptor, into: received, flags: [.ignoreOperationNotPermitted])
        try input.close()
        try MacMetadata.sequester(in: received)
        let marked = try #require(twin(of: "download.txt", in: "Received"))
        #expect(marked.range(of: Data(quarantine.utf8)) != nil)
        #expect(marked.range(of: Data("app.stow".utf8)) == nil)
    }

    @Test func windowsCanIncludeMacHelperFiles() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .windows, format: .zip,
                                              configure: { $0.setIncludesMacHelperFiles(true) }, into: out)

        #expect(!report.excluded.contains { $0.path == "Project/.DS_Store" })
        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        #expect(listing.entries.contains { $0.path == "Project/.DS_Store" })
        #expect(!listing.entries.contains { $0.path.hasPrefix("__MACOSX/") })
    }

    @Test func windowsCanKeepTagsAsAppleDouble() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .windows, format: .zip,
                                              configure: { $0.setKeepsMacMetadata(true) }, into: out)

        #expect(report.excluded.map(\.path) == ["Project/.DS_Store"])
        let sevenZip = try #require(SevenZip.bundled())
        let listing = try await sevenZip.list(result.placed[0])
        #expect(listing.entries.contains { $0.path == "__MACOSX/Project/._README.md" })
        let back = out.appending(path: "back", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
        _ = try await sevenZip.extract(result.placed[0], into: back) { _ in }
        let double = try Data(contentsOf: back.appending(path: "__MACOSX/Project/._README.md"))
        #expect(double.prefix(4) == Data([0x00, 0x05, 0x16, 0x07]))
        #expect(double.range(of: Data("_kMDItemUserTags".utf8)) != nil)
        #expect(double.range(of: Data("bplist00-tag".utf8)) != nil)
        #expect(double.range(of: Data("com.apple.provenance".utf8)) == nil)
    }

    @Test func macCanOmitAppleDoubleMetadata() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, _) = try await pack(tree, audience: .mac, format: .zip,
                                         configure: { $0.setKeepsMacMetadata(false) }, into: out)

        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        #expect(!listing.entries.contains { $0.path == "__MACOSX" || $0.path.hasPrefix("__MACOSX/") })
        #expect(listing.entries.contains { $0.path == "Project/README.md" })
        #expect(listing.entries.contains { $0.path == "Project/.DS_Store" })
    }

    @Test func macCanOmitMacHelperFiles() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, report) = try await pack(tree, audience: .mac, format: .zip,
                                              configure: { $0.setIncludesMacHelperFiles(false) }, into: out)

        #expect(report.excluded.map(\.path) == ["Project/.DS_Store"])
        let listing = try await ArchiveEngine.shared.list(result.placed[0])
        #expect(!listing.entries.contains { $0.path.hasSuffix(".DS_Store") })
        #expect(listing.entries.contains { $0.path == "__MACOSX/Project/._README.md" })
    }

    @Test func sevenZipCanExposeNamesWhileEncryptingContents() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

        let (result, _) = try await pack(tree, audience: .windows, format: .sevenZip, password: "correct horse",
                                         configure: { $0.encryptFilenames = false }, into: out)

        let archive = result.placed[0]
        let sevenZip = try #require(SevenZip.bundled())
        let listing = try await sevenZip.list(archive)
        let readme = try #require(listing.entries.first { $0.path == "Project/README.md" })
        #expect(readme.isEncrypted)
        let locked = out.appending(path: "locked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        await expectEngineFailure(.passwordRequired) {
            _ = try await sevenZip.extract(archive, into: locked) { _ in }
        }
        let back = out.appending(path: "back", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
        _ = try await sevenZip.extract(archive, into: back, password: "correct horse") { _ in }
        #expect(try Data(contentsOf: back.appending(path: "Project/README.md"))
            == Data(contentsOf: tree.project.appending(path: "README.md")))
    }

    @Test func zipUsesCustomSplitSize() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let payload = Data(repeating: 0x5a, count: 3_100_000)
        try payload.write(to: tree.project.appending(path: "payload.bin"))
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let split = try #require(SplitSize.custom(1_500_000))

        let (result, _) = try await pack(tree, audience: .windows, format: .zip, verify: true,
                                         configure: {
                                             $0.split = split
                                             $0.level = .store
                                         }, into: out)

        #expect(result.placed.map(\.lastPathComponent) == ["Project.zip.001", "Project.zip.002", "Project.zip.003"])
        #expect(result.report.verified)
        for volume in result.placed.dropLast() {
            #expect(try volume.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(split.rawValue))
        }
        let last = try #require(result.placed.last)
        let lastSize = try #require(last.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(lastSize > 0 && lastSize <= Int(split.rawValue))
        let sevenZip = try #require(SevenZip.bundled())
        let back = out.appending(path: "back", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
        _ = try await sevenZip.extract(result.placed[0], into: back) { _ in }
        #expect(try Data(contentsOf: back.appending(path: "Project/payload.bin")) == payload)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingLeavesNothingBehind() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        var bytes = [UInt8](repeating: 0, count: 64 << 20)
        for index in stride(from: 0, to: bytes.count, by: 8) { bytes[index] = UInt8.random(in: 0...255) }
        try Data(bytes).write(to: tree.project.appending(path: "noise.bin"))
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let report = Compatibility.report(for: PackRequest.collect([tree.project]).files, options: PackOptions())
        let request = CreateRequest(operationID: UUID().uuidString, archiveName: "Project", format: .sevenZip, level: .smallest)

        let started = Mutex(false)
        let task = Task {
            try await ArchiveCreation.run(report.items, totalBytes: report.totalBytes, attributes: false,
                                          request: request, named: "Project", in: out) { fraction in
                if fraction > 0.25 { started.withLock { $0 = true } } // past handing over, compressing
            }
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while !started.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(started.withLock { $0 }, "compression never started")
        task.cancel()

        await expectEngineFailure(.cancelled) { try await task.value }
        #expect(TemporaryFolder.contents(of: out).isEmpty)
    }

    /// #322: counted parts are published together, numbered alike when the name is taken.
    @Test func countedPartsArePublishedAsOneSet() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        var generator = SystemRandomNumberGenerator()
        try Data((0..<60_000).map { _ in UInt8.random(in: 0...255, using: &generator) })
            .write(to: tree.project.appending(path: "noise.bin"))
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let (first, _) = try await pack(tree, audience: .windows, format: .zip, password: "secret",
                                        configure: { $0.setPartCount(3) }, into: out)
        #expect(first.placed.map(\.lastPathComponent) == ["Project.zip.001", "Project.zip.002", "Project.zip.003"])
        let (second, _) = try await pack(tree, audience: .general, format: .sevenZip,
                                         configure: { $0.setPartCount(5) }, into: out)
        #expect(second.placed.map(\.lastPathComponent) == (1...5).map { "Project.7z.00\($0)" })
        let (third, _) = try await pack(tree, audience: .windows, format: .zip,
                                        configure: { $0.setPartCount(3) }, into: out)
        #expect(third.placed.map(\.lastPathComponent) == ["Project 2.zip.001", "Project 2.zip.002", "Project 2.zip.003"])
        let listing = try await ArchiveEngine.shared.list(first.placed[0], password: "secret")
        #expect(listing.entries.contains { $0.path.hasSuffix("noise.bin") })
        #expect(TemporaryFolder.contents(of: out).count == 11)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingACountedSplitLeavesNothingBehind() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        var bytes = [UInt8](repeating: 0, count: 64 << 20)
        for index in stride(from: 0, to: bytes.count, by: 8) { bytes[index] = UInt8.random(in: 0...255) }
        try Data(bytes).write(to: tree.project.appending(path: "noise.bin"))
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let report = Compatibility.report(for: PackRequest.collect([tree.project]).files, options: PackOptions())
        var request = CreateRequest(operationID: UUID().uuidString, archiveName: "Project", format: .sevenZip, level: .smallest)
        request.partCount = 4
        let started = Mutex(false)
        let task = Task {
            try await ArchiveCreation.run(report.items, totalBytes: report.totalBytes, attributes: false,
                                          request: request, named: "Project", in: out) { fraction in
                if fraction > 0.25 { started.withLock { $0 = true } }
            }
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while !started.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(started.withLock { $0 }, "compression never started")
        task.cancel()
        await expectEngineFailure(.cancelled) { try await task.value }
        #expect(TemporaryFolder.contents(of: out).isEmpty)
    }

    @Test func existingNamesAreKeptOrReplaced() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        try Data("old".utf8).write(to: out.appending(path: "Project.tar.gz"))

        #expect(ArchiveCreation.existing(named: "Project", format: .tarGz, in: out).count == 1)
        let (both, _) = try await pack(tree, audience: .linux, format: .tarGz, into: out)
        #expect(both.placed.map(\.lastPathComponent) == ["Project 2.tar.gz"])

        let (replaced, _) = try await pack(tree, audience: .linux, format: .tarGz, conflict: .replace, into: out)
        #expect(replaced.placed.map(\.lastPathComponent) == ["Project.tar.gz"])
        #expect(try Data(contentsOf: replaced.placed[0]) != Data("old".utf8))
        #expect(TemporaryFolder.contents(of: out) == ["Project 2.tar.gz", "Project.tar.gz"])
    }

    /// "PROJECT.zip" and "Project.zip" are one file on most disks. Nobody was asked, and Replace kept both.
    @Test func aNameTheDiskTakesForTheSameIsTaken() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        func write(_ names: String...) throws { for name in names { try Data("old".utf8).write(to: out.appending(path: name)) } }
        func existing(_ name: String) -> [String] { ArchiveCreation.existing(named: name, format: .tarGz, in: out).map(\.lastPathComponent) }
        try write("Straße.tar.gz", "Straße.tar.gz.001", "Straße.tar", "Straße 2.tar.gz", "PROJECT.tar.gz")
        #expect(existing("STRASSE") == ["Straße.tar.gz", "Straße.tar.gz.001"] && existing("Strase").isEmpty)
        #expect(existing("Project") == ["PROJECT.tar.gz"])

        let before = TemporaryFolder.contents(of: out).filter { $0 != "PROJECT.tar.gz" }
        let (both, _) = try await pack(tree, audience: .linux, format: .tarGz, into: out)
        #expect(both.placed.map(\.lastPathComponent) == ["Project 2.tar.gz"])
        let (replaced, _) = try await pack(tree, audience: .linux, format: .tarGz, conflict: .replace, into: out)
        #expect(replaced.placed.map(\.lastPathComponent) == ["Project.tar.gz"])
        #expect(TemporaryFolder.contents(of: out) == (before + ["Project 2.tar.gz", "Project.tar.gz"]).sorted())
    }

    /// #395: packing a ZIP stores the comment, and Archive Info reads the same text back.
    @Test func zipCommentRoundTripsThroughPacking() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let text = "Pack note: 打包说明\nSecond line"
        let (result, _) = try await pack(tree, audience: .windows, format: .zip, verify: true, comment: text, into: out)
        let archive = try #require(result.placed.first)
        let listing = try await ArchiveEngine.shared.list(archive)
        #expect(listing.comment == Data(text.utf8))
        #expect(Archive(listing: listing, url: archive).comment == text)
    }

    /// A blank comment field leaves the archive as one with no comment.
    @Test func blankZipCommentIsOmitted() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let (result, _) = try await pack(tree, audience: .windows, format: .zip, comment: " \n\t", into: out)
        let archive = try #require(result.placed.first)
        let listing = try await ArchiveEngine.shared.list(archive)
        #expect(listing.comment == nil)
        #expect(ZipComment.read(atPath: archive.path) == nil)
        #expect(Archive(listing: listing, url: archive).comment == nil)
    }

    /// 7Z has no ZIP comment field. The text is ignored and the archive still opens.
    @Test func sevenZipPackIgnoresAComment() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let (result, _) = try await pack(tree, audience: .windows, format: .sevenZip, comment: "not a zip comment 注释", into: out)
        let archive = try #require(result.placed.first)
        let listing = try await ArchiveEngine.shared.list(archive)
        #expect(listing.comment == nil)
        #expect(listing.entries.contains { $0.path.hasSuffix("README.md") })
    }

    /// The comment is written before the archive is cut into parts, so opening the first part shows it.
    @Test func zipCommentSurvivesAnEqualSplit() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        try Data(repeating: 7, count: 48_000).write(to: tree.project.appending(path: "blob.bin"))
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let text = "Split note 分段说明"
        let (result, _) = try await pack(tree, audience: .windows, format: .zip, verify: true, comment: text, configure: {
            $0.level = .store
            $0.setPartCount(3)
        }, into: out)
        #expect(result.placed.count == 3)
        let first = try #require(result.placed.first { $0.pathExtension == "001" })
        let listing = try await ArchiveEngine.shared.list(first)
        #expect(Archive(listing: listing, url: first).comment == text)
    }

    /// A volume split keeps the comment on the last part. Stow reads it back from the first part.
    @Test func zipCommentLandsOnTheLastVolume() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        try Data(repeating: 7, count: 48_000).write(to: tree.project.appending(path: "blob.bin"))
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let text = "Last volume 末卷"
        let (result, _) = try await pack(tree, audience: .windows, format: .zip, volumeSize: 20_000, verify: true,
                                         comment: text, configure: { $0.level = .store }, into: out)
        #expect(result.placed.count > 1)
        let first = try #require(result.placed.first { $0.pathExtension == "001" })
        let listing = try await ArchiveEngine.shared.list(first)
        #expect(Archive(listing: listing, url: first).comment == text)
    }

    /// A password-protected ZIP still stores the comment in the clear, where Archive Info reads it.
    @Test func encryptedZipKeepsTheComment() async throws {
        let tree = try SourceTree()
        defer { tree.cleanUp() }
        let out = tree.folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let text = "Open me 请开"
        let (result, _) = try await pack(tree, audience: .windows, format: .zip, password: "correct horse",
                                         comment: text, into: out)
        let archive = try #require(result.placed.first)
        let listing = try await ArchiveEngine.shared.list(archive, password: "correct horse")
        #expect(Archive(listing: listing, url: archive).comment == text)
        #expect(ZipComment.read(atPath: archive.path) == Data(text.utf8))
    }
}

@Suite("Pack plan")
struct PackPlanTests {
    private let request = CreateRequest(operationID: "x", archiveName: "P", format: .zip)
    private let input = URL(filePath: "/in")
    private let work = URL(filePath: "/work")

    @Test func zipWithPasswordUsesAESAndUTF8Names() {
        var request = request
        request.password = "pw"
        request.level = .smallest
        request.volumeSize = 100_000_000
        request.threads = 2
        let steps = SevenZip.createSteps(for: request, archive: URL(filePath: "/out/P.zip"), input: input, work: work)
        #expect(steps.count == 1)
        let arguments = steps[0].arguments
        for flag in ["-tzip", "-mx9", "-snl", "-mcu=on", "-mem=AES256", "-p", "-v100000000b", "-mmt=2"] {
            #expect(arguments.contains(flag), "\(flag)")
        }
        #expect(arguments.suffix(3) == ["--", "/out/P.zip", "*"])
        #expect(steps[0].usesPassword && steps[0].directory == input)
    }

    @Test func sevenZipEncryptsNames() {
        var request = request
        request.format = .sevenZip
        request.password = "pw"
        let arguments = SevenZip.createSteps(for: request, archive: URL(filePath: "/out/P.7z"), input: input, work: work)[0].arguments
        #expect(arguments.contains("-mhe=on") && arguments.contains("-t7z") && !arguments.contains("-mem=AES256"))
    }

    @Test func sevenZipCanLeaveNamesVisible() {
        var request = request
        request.format = .sevenZip
        request.password = "pw"
        request.encryptFilenames = false
        let arguments = SevenZip.createSteps(for: request, archive: URL(filePath: "/out/P.7z"), input: input, work: work)[0].arguments
        #expect(arguments.contains("-mhe=off") && arguments.contains("-p") && !arguments.contains("-mhe=on"))
    }

    @Test func compressedTarIsTwoSteps() {
        var request = request
        request.format = .tarBz2
        request.volumeSize = 1000
        let steps = SevenZip.createSteps(for: request, archive: URL(filePath: "/out/P.tar.bz2"), input: input, work: work)
        #expect(steps.map { $0.arguments[1] } == ["-ttar", "-tbzip2"])
        #expect(steps[0].intermediate == URL(filePath: "/work/P.tar"))
        #expect(!steps[0].arguments.contains("-v1000b") && steps[1].arguments.contains("-v1000b"))
        #expect(steps[1].arguments.last == "/work/P.tar")
    }

    @Test func namesThatWouldClashAreNumbered() {
        let files = [PackFile(path: "A", size: 0, isFolder: true),
                     PackFile(path: "A/x:y.txt", size: 1), PackFile(path: "A/x-y.txt", size: 1),
                     PackFile(path: "A/Readme", size: 1), PackFile(path: "A/README", size: 1)]
        let report = Compatibility.report(for: files, options: PackOptions())
        #expect(Set(report.included.map(\.path)) == ["A", "A/x-y.txt", "A/x-y 2.txt", "A/README", "A/Readme 2"])
        var linux = PackOptions()
        linux.setAudience(.linux)
        // Linux tells README from Readme.
        #expect(Set(Compatibility.report(for: files, options: linux).included.map(\.path))
            == ["A", "A/x:y.txt", "A/x-y.txt", "A/README", "A/Readme"])
    }

    @Test func editedNamesAreMadeSafeToo() {
        let files = [PackFile(path: "a:b.txt", size: 1)]
        let report = Compatibility.report(for: files, options: PackOptions(), overrides: ["a:b.txt": "my*name.txt"])
        #expect(report.included.map(\.path) == ["my-name.txt"])
        #expect(report.renames.first?.suggested == "a-b.txt")
    }

    @Test func linuxComposesNamesAndKeepsLinks() {
        var options = PackOptions()
        options.setAudience(.linux)
        let files = [PackFile(path: "Cafe\u{301}.txt", size: 1), PackFile(path: "link", size: 0, isLink: true)]
        let report = Compatibility.report(for: files, options: options)
        #expect(report.included.map(\.path).contains("Café.txt"))
        #expect(report.included.map(\.path).contains("link"))
        #expect(report.renames.isEmpty) // composing alone isn't a rename people would notice
    }

    @Test func zipPasswordsOutsideASCIIAreFlagged() {
        var options = PackOptions()
        options.usesPassword = true
        let titles = { (password: String) in
            Compatibility.report(for: [], options: options, password: password).notes.map(\.title)
        }
        #expect(titles("密码").contains("Use plain letters and numbers for a ZIP password"))
        #expect(!titles("plain-ascii").contains("Use plain letters and numbers for a ZIP password"))
        // 7-Zip refuses these passwords, so the window doesn't offer to pack with one (#38).
        #expect(["plain-ascii", "a b\"c'$~", String(repeating: "x", count: 99)].allSatisfy(options.canUse))
        #expect(!["密码", "café", "tab\t", String(repeating: "x", count: 100)].contains(where: options.canUse))
        options.setFormat(.sevenZip)
        #expect(options.canUse("密码"))
        #expect(!Compatibility.report(for: [], options: options, password: "密码").notes.map(\.title)
            .contains("Use plain letters and numbers for a ZIP password"))
    }

    @Test func requestNamesFollowWhatWasChosen() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let a = folder.url.appending(path: "a", directoryHint: .isDirectory)
        let b = folder.url.appending(path: "b", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        try Data("1".utf8).write(to: a.appending(path: "Report.pdf"))
        try Data("2".utf8).write(to: b.appending(path: "Report.pdf"))

        let one = PackRequest.collect([a.appending(path: "Report.pdf")])
        #expect(one.suggestedName == "Report")
        let two = PackRequest.collect([a.appending(path: "Report.pdf"), b.appending(path: "Report.pdf")])
        #expect(two.roots == ["Report.pdf", "Report 2.pdf"])
        #expect(two.suggestedName == "Archive")
        let folderRequest = PackRequest.collect([a])
        #expect(folderRequest.suggestedName == "a")
        #expect(folderRequest.files.map(\.path) == ["a", "a/Report.pdf"])

        // Save Here starts where the items are, when they share a folder; for a mix it starts at the
        // folder last chosen for one, or asks.
        let chosen = URL(filePath: "/tmp/Chosen", directoryHint: .isDirectory)
        #expect(PackRequest.collect([a.appending(path: "Report.pdf")], remembered: chosen).directory?.standardizedFileURL
                == a.standardizedFileURL)
        let mixed = [a.appending(path: "Report.pdf"), b.appending(path: "Report.pdf")]
        #expect(PackRequest.collect(mixed, remembered: nil).directory == nil)
        #expect(PackRequest.collect(mixed, remembered: chosen).directory == chosen)
        #expect(PackRequest.collect(mixed, remembered: nil).origins == mixed)
    }

    /// The Save as summary lists the stem `ArchiveCreation.place` will publish (`portableNames`),
    /// including names reserved by earlier items in the same batch. Asking does not write.
    @Test @MainActor
    func separateSaveAsNamesMatchPortablePublication() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let destination = folder.url.appending(path: "Incoming", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let kept = Data("already here".utf8)
        let existing = destination.appending(path: "Report.zip")
        try kept.write(to: existing)
        try Data("pdf".utf8).write(to: destination.appending(path: "Report.pdf"))
        try Data("txt".utf8).write(to: destination.appending(path: "Report.txt"))
        let payload = try file(folder.url, "payload.bin", Data("packed".utf8))

        let request = PackRequest.collect([
            destination.appending(path: "Report.pdf"),
            destination.appending(path: "Report.txt"),
        ], remembered: nil)
        #expect(request.directory?.standardizedFileURL == destination.standardizedFileURL)
        #expect(request.separateNames(audience: .windows) == ["Report", "Report"])
        #expect(request.separateNames(audience: .windows, format: .zip) == ["Report 2", "Report 3"])
        // A different extension is a different file. 7Z does not collide with Report.zip.
        #expect(request.separateNames(audience: .windows, format: .sevenZip) == ["Report", "Report 2"])
        #expect(try Data(contentsOf: existing) == kept)

        let first = try await ArchiveCreation.place([(payload, ".zip")], named: "Report", format: .zip,
                                                    in: destination, conflict: .keepBoth, portableNames: true,
                                                    publicationOptions: .init(forceCopy: true))
        let second = try await ArchiveCreation.place([(payload, ".zip")], named: "Report", format: .zip,
                                                     in: destination, conflict: .keepBoth, portableNames: true,
                                                     publicationOptions: .init(forceCopy: true))
        #expect(first.map(\.lastPathComponent) == ["Report 2.zip"])
        #expect(second.map(\.lastPathComponent) == ["Report 3.zip"])
        #expect(try Data(contentsOf: existing) == kept)

        let notes = folder.url.appending(path: "Notes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data("n".utf8).write(to: notes.appending(path: "n.txt"))
        let notesFile = folder.url.appending(path: "notes.txt")
        try Data("t".utf8).write(to: notesFile)
        let batchFolder = folder.url.appending(path: "Batch", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: batchFolder, withIntermediateDirectories: true)
        var batch = PackRequest.collect([notes, notesFile], remembered: nil)
        batch.directory = batchFolder
        let shown = batch.separateNames(audience: .mac, format: .zip)
        #expect(shown == ["Notes", "notes 2"])
        var published: [String] = []
        for ideal in batch.separateNames(audience: .mac) {
            let placed = try await ArchiveCreation.place([(payload, ".zip")], named: ideal, format: .zip,
                                                         in: batchFolder, conflict: .keepBoth, portableNames: true,
                                                         publicationOptions: .init(forceCopy: true))
            published.append(try #require(placed.first).lastPathComponent)
        }
        #expect(published == shown.map { $0 + ".zip" })

        // A case-equivalent archive already in the folder numbers the file the same way.
        let crowded = folder.url.appending(path: "Crowded", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: crowded, withIntermediateDirectories: true)
        let notesZip = Data("notes archive".utf8)
        try notesZip.write(to: crowded.appending(path: "Notes.zip"))
        var lower = PackRequest.collect([notesFile], remembered: nil)
        lower.directory = crowded
        #expect(lower.separateNames(audience: .mac, format: .zip) == ["notes 2"])
        let lowerPlaced = try await ArchiveCreation.place([(payload, ".zip")], named: "notes", format: .zip,
                                                          in: crowded, conflict: .keepBoth, portableNames: true,
                                                          publicationOptions: .init(forceCopy: true))
        #expect(lowerPlaced.map(\.lastPathComponent) == ["notes 2.zip"])
        #expect(try Data(contentsOf: crowded.appending(path: "Notes.zip")) == notesZip)
    }

    /// Volume names and a normalization-insensitive case collision use the same stem as publication.
    @Test @MainActor
    func separateSaveAsNamesMatchVolumeCollisions() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let destination = folder.url.appending(path: "Volumes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let volume = Data("volume".utf8)
        try volume.write(to: destination.appending(path: "Report.zip.001"))
        let report = folder.url.appending(path: "Report.pdf")
        try Data("pdf".utf8).write(to: report)
        let payload = try file(folder.url, "payload.bin", Data("packed".utf8))
        var request = PackRequest.collect([report], remembered: nil)
        request.directory = destination
        #expect(request.separateNames(audience: .windows, format: .zip) == ["Report 2"])
        let placed = try await ArchiveCreation.place([(payload, ".zip.001"), (payload, ".zip.002")],
                                                     named: "Report", format: .zip, in: destination,
                                                     conflict: .keepBoth, portableNames: true,
                                                     publicationOptions: .init(forceCopy: true))
        #expect(placed.map(\.lastPathComponent) == ["Report 2.zip.001", "Report 2.zip.002"])
        #expect(try Data(contentsOf: destination.appending(path: "Report.zip.001")) == volume)

        let cafeFolder = folder.url.appending(path: "Cafe", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cafeFolder, withIntermediateDirectories: true)
        let existingCafe = Data("existing".utf8)
        try existingCafe.write(to: cafeFolder.appending(path: "CAFE\u{301}.7Z.002"))
        let source = folder.url.appending(path: "Café.tar.GZ")
        try Data("cafe".utf8).write(to: source)
        var cafe = PackRequest.collect([source], remembered: nil)
        cafe.directory = cafeFolder
        let ideal = try #require(cafe.separateNames(audience: .windows).first)
        let stem = try #require(cafe.separateNames(audience: .windows, format: .sevenZip).first)
        #expect(ideal == "Café")
        #expect(stem == "Café 2")
        let cafePlaced = try await ArchiveCreation.place([(payload, ".7z.001")], named: ideal, format: .sevenZip,
                                                         in: cafeFolder, conflict: .keepBoth, portableNames: true,
                                                         publicationOptions: .init(forceCopy: true))
        #expect(cafePlaced.map(\.lastPathComponent) == ["\(stem).7z.001"])
        #expect(try Data(contentsOf: cafeFolder.appending(path: "CAFE\u{301}.7Z.002")) == existingCafe)
    }

    /// Mixed folders have no suggested destination yet, so the summary keeps the ideal stems.
    @Test
    func separateSaveAsKeepsIdealNamesWithoutADestination() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let first = folder.url.appending(path: "a", directoryHint: .isDirectory)
        let second = folder.url.appending(path: "b", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: first.appending(path: "Report.pdf"))
        try Data("2".utf8).write(to: second.appending(path: "Report.pdf"))
        let mixed = PackRequest.collect([
            first.appending(path: "Report.pdf"),
            second.appending(path: "Report.pdf"),
        ], remembered: nil)
        #expect(mixed.directory == nil)
        #expect(mixed.separateNames(audience: .windows, format: .zip) == ["Report", "Report"])
    }

    private func file(_ root: URL, _ name: String, _ bytes: Data) throws -> URL {
        let url = root.appending(path: name)
        try bytes.write(to: url)
        return url
    }
}

@MainActor
@Suite("Separate packing queue")
struct SeparatePackingTests {
    @Test func independentOutputsKeepFolderPathsAndAvoidEquivalentNames() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let folder = temp.url.appending(path: "Photos.v1", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let photo = folder.appending(path: "photo.txt")
        let source = temp.url.appending(path: "Café.tar.GZ")
        let existing = temp.url.appending(path: "CAFE\u{301}.7Z.002")
        let bytes = Data(repeating: 0xA3, count: 4096)
        try bytes.write(to: photo)
        try bytes.write(to: source)
        try Data("existing".utf8).write(to: existing)
        let queue = SeparatePackQueue()
        let inputs = PackRequest.collect([folder, source])
        var options = PackOptions()
        options.setFormat(.sevenZip)
        let password = "separate-fixture-password"
        let planned = inputs.separateReports(options: options, password: password, overrides: [:])
        #expect(planned.map { $0.0 } == ["Photos.v1", "Café"])
        let jobs = planned.map { name, report in
            var job = job(name, items: report.items, in: temp.url)
            job.request.format = .sevenZip
            job.request.level = .store
            job.request.threads = 1
            job.request.verify = true
            job.request.password = password
            job.request.encryptFilenames = true
            job.request.partCount = 2
            return job
        }
        queue.start(jobs, cleanupDirectory: nil, cleanupOnlyOnSuccess: false, cleaned: { _ in }, completion: { _ in })
        try await wait(for: queue)
        for row in queue.rows {
            #expect(row.phase == .completed)
            #expect(row.verified)
            #expect(row.placed.count == 2)
        }
        let first = try #require(queue.rows[0].placed.first)
        let second = try #require(queue.rows[1].placed.first)
        #expect(first.lastPathComponent == "Photos.v1.7z.001")
        #expect(second.lastPathComponent == "Café 2.7z.001")
        #expect(queue.rows.map(\.name) == ["Photos.v1.7z.001", "Café 2.7z.001"])
        await expectEngineFailure(.passwordRequired) { _ = try await ArchiveEngine.shared.list(first) }
        let operation = try await ArchiveEngine.shared.extract(first, paths: [], password: password) { _ in }
        defer { ArchiveEngine.shared.discard(operation) }
        let extracted = temp.url.appending(path: "extracted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        try await ArchiveEngine.shared.receive(operation, into: extracted)
        #expect(try Data(contentsOf: extracted.appending(path: "Photos.v1/photo.txt")) == bytes)
        #expect(try Data(contentsOf: existing) == Data("existing".utf8))
        #expect(try Data(contentsOf: source) == bytes)
    }

    /// The results panel names what was written, not what was planned: an existing "Report.zip"
    /// makes the row read "Report 2.zip", the file Show in Finder selects.
    @Test func finishedRowNamesTheArchiveActuallyWritten() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let existing = temp.url.appending(path: "Report.zip")
        let source = temp.url.appending(path: "Report.pdf")
        try Data("existing".utf8).write(to: existing)
        try Data("report".utf8).write(to: source)
        let queue = SeparatePackQueue()
        queue.start([job("Report", items: [.init(source: source, path: "Report.pdf")], in: temp.url)],
                    cleanupDirectory: nil, cleanupOnlyOnSuccess: false, cleaned: { _ in }, completion: { _ in })
        #expect(queue.rows.map(\.name) == ["Report.zip"])
        try await wait(for: queue)
        let row = try #require(queue.rows.first)
        #expect(row.phase == .completed)
        #expect(row.placed.map(\.lastPathComponent) == ["Report 2.zip"])
        #expect(row.name == "Report 2.zip")
        #expect(try Data(contentsOf: existing) == Data("existing".utf8))
    }

    @Test func failureAndCancellationKeepSourcesUntilRetryFinishes() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let owned = temp.url.appending(path: "owned", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: owned, withIntermediateDirectories: false)
        let present = owned.appending(path: "present.txt")
        let missing = owned.appending(path: "missing.txt")
        try Data("present".utf8).write(to: present)
        let queue = SeparatePackQueue()
        queue.start([job("missing", items: [.init(source: missing, path: "missing.txt")], in: temp.url),
                     job("present", items: [.init(source: present, path: "present.txt")], in: temp.url),
                     job("cancelled", items: [.init(source: present, path: "present.txt")], in: temp.url)],
                    cleanupDirectory: owned, cleanupOnlyOnSuccess: true, cleaned: { _ in }, completion: { _ in })
        queue.cancel(queue.rows[2].id)
        try await wait(for: queue)
        if case .failed = queue.rows[0].phase {} else { Issue.record("Missing input should fail independently: \(queue.rows[0].phase)") }
        #expect(queue.rows[1].phase == .completed)
        #expect(queue.rows[2].phase == .cancelled)
        #expect(queue.protects(owned))
        #expect(FileManager.default.fileExists(atPath: present.path))
        try Data("available again".utf8).write(to: missing)
        queue.retry(queue.rows[0].id)
        queue.retry(queue.rows[2].id)
        queue.cancelAll()
        try await wait(for: queue)
        #expect(queue.rows[1].phase == .completed)
        #expect(FileManager.default.fileExists(atPath: present.path))
        queue.retry(queue.rows[0].id)
        queue.retry(queue.rows[2].id)
        try await wait(for: queue)
        #expect(queue.rows.allSatisfy { $0.phase == .completed })
        #expect(!FileManager.default.fileExists(atPath: owned.path))
        #expect(queue.rows.flatMap(\.placed).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    private func job(_ name: String, items: [TreeStream.Item], in destination: URL) -> PackController.Job {
        .init(items: items, totalBytes: 1, attributes: false,
              request: CreateRequest(operationID: UUID().uuidString, archiveName: name, format: .zip),
              name: name, destination: destination)
    }

    private func wait(for queue: SeparatePackQueue) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while queue.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!queue.isRunning)
    }
}

@MainActor
@Suite("ZIP entry passwords")
struct ZIPEntryPasswordTests {
    @Test func independentlyEncryptedEntriesCanBeSkippedAndReuseAcceptedPasswords() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archiveURL = temp.url.appending(path: "mixed.zip")
        for (name, password) in [("a.txt", "fixture-one"), ("b.txt", "fixture-two"), ("c.txt", "fixture-one")] {
            try Data(name.utf8).write(to: temp.url.appending(path: name))
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = temp.url
            // Fixed public test fixture values, supplied only to the archive-building tool.
            zip.arguments = ["-q", "-P", password, archiveURL.lastPathComponent, name]
            try zip.run()
            zip.waitUntilExit()
            try #require(zip.terminationStatus == 0)
        }
        let original = try Data(contentsOf: archiveURL)
        let listing = try await ArchiveEngine.shared.list(archiveURL)
        let archive = Archive(listing: listing, url: archiveURL)
        let out = temp.url.appending(path: "extracted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        var questions: [String] = []
        let passwords = PasswordHook { name, _ in
            questions.append(name)
            return name == "a.txt" ? "fixture-one" : nil
        }
        let result = try await Extraction.run(archive, selection: nil, to: out, options: .init(),
                                              passwords: passwords) { _ in }
        #expect(questions == ["a.txt", "b.txt"])
        #expect(result.passwordCompleted == ["a.txt", "c.txt"])
        #expect(result.passwordSkipped == ["b.txt"])
        #expect(!result.isComplete)
        let root = try #require(result.placed.first)
        #expect(try Data(contentsOf: root.appending(path: "a.txt")) == Data("a.txt".utf8))
        #expect(try Data(contentsOf: root.appending(path: "c.txt")) == Data("c.txt".utf8))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "b.txt").path))
        let skippedOut = temp.url.appending(path: "all skipped", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: skippedOut, withIntermediateDirectories: false)
        let allSkipped = try await Extraction.run(archive, selection: nil, to: skippedOut, options: .init(),
                                                  passwords: PasswordHook { _, _ in nil }) { _ in }
        #expect(allSkipped.placed.isEmpty)
        #expect(allSkipped.passwordCompleted.isEmpty)
        #expect(allSkipped.passwordSkipped == ["a.txt", "b.txt", "c.txt"])
        #expect(!allSkipped.isComplete)
        #expect(try FileManager.default.contentsOfDirectory(atPath: skippedOut.path).isEmpty)

        let conflictOut = temp.url.appending(path: "conflict", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: conflictOut, withIntermediateDirectories: false)
        let old = Data("existing content".utf8)
        try old.write(to: conflictOut.appending(path: "a.txt"))
        let selection = archive.files.filter { $0.path != "b.txt" }
        let conflict = try await Extraction.run(archive, selection: selection, to: conflictOut,
                                               options: .init(resolve: { _ in .skip }),
                                               passwords: PasswordHook { _, _ in "fixture-one" }) { _ in }
        #expect(conflict.passwordCompleted == ["c.txt"])
        #expect(conflict.unplacedEntries == ["a.txt"])
        #expect(!conflict.isComplete)
        #expect(try Data(contentsOf: conflictOut.appending(path: "a.txt")) == old)
        #expect(try Data(contentsOf: archiveURL) == original)
    }

    /// The items of such a ZIP come out one by one, and with "a.txt" came the second of that name, as "a_1.txt".
    @Test func aNameThatIsThereTwiceIsMissed() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let archiveURL = temp.url.appending(path: "mixed.zip")
        for (name, password) in [("a.txt", "fixture-one"), ("b.txt", "fixture-two"), ("c.txt", "fixture-one")] {
            try Data(name.utf8).write(to: temp.url.appending(path: name))
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = temp.url
            zip.arguments = ["-q", "-P", password, archiveURL.lastPathComponent, name]
            try zip.run()
            zip.waitUntilExit()
            try #require(zip.terminationStatus == 0)
        }
        // Only the headers have the name as it is; the contents are encrypted.
        var bytes = try Data(contentsOf: archiveURL)
        while let range = bytes.range(of: Data("c.txt".utf8)) { bytes.replaceSubrange(range, with: Data("a.txt".utf8)) }
        try bytes.write(to: archiveURL)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(archiveURL), url: archiveURL)
        let out = temp.url.appending(path: "extracted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let result = try await Extraction.run(archive, selection: nil, to: out, options: .init(), passwords: PasswordHook { name, _ in
            name == "a.txt" ? "fixture-one" : "fixture-two"
        }) { _ in }
        #expect(result.passwordCompleted == ["a.txt", "b.txt"] && result.passwordSkipped.isEmpty)
        #expect(!result.isComplete && result.unplacedEntries == ["a_1.txt"])
    }
}
