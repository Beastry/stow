import Foundation
import Testing
@testable import Stow

@Suite("Contained archive links")
struct ContainedLinkRestorationTests {
    @Test(arguments: [("σ", "ς"), ("Straße", "STRASSE"), ("ﬀ", "FF"), ("é", "e\u{301}")])
    func rejectsFilesystemEquivalentNames(names: (String, String)) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let capability = try #require(ContainedLinkRestoration(in: folder.url))
        try write("target", "sealed", in: folder.url)
        try write(names.0, "", in: folder.url)
        let first = RemovedLink(path: names.0, target: "target")
        let second = RemovedLink(path: names.1, target: "target")
        #expect(PathParts.diskKey(names.0) == PathParts.diskKey(names.1))
        #expect(capability.finish([first, second], verified: [first, second]) == [first, second])
        #expect(try Data(contentsOf: folder.url.appending(path: names.0)).isEmpty)
    }

    /// Links to links, as in every framework and Linux library, failed the whole extraction when the first
    /// link came first. Links with ".." were left out of compressed TARs, and of those made with `tar -c .`.
    @Test(arguments: ["tar", "tar.gz", "zip"], ["", "./"])
    func ordinaryLinksComeOutAsTheyWere(kind: String, prefix: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let input = folder.url.appending(path: "in"), out = folder.url.appending(path: "out"), archive = folder.url.appending(path: "links." + kind)
        let links = ["F.framework/Versions/Current": "A", "F.framework/F": "Versions/Current/F", "lib/libz.so.1": "libz.so.1.2", "lib/libz.so": "libz.so.1",
                     "bin/tool": "../lib/libz.so.1.2", "data": "F.framework/Versions/A", "copy": "data/F"]
        for file in ["F.framework/Versions/A/F", "lib/libz.so.1.2"] { try write(file, file, in: input) }
        try FileManager.default.createDirectory(at: input.appending(path: "bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (path, target) in links { try FileManager.default.createSymbolicLink(atPath: input.appending(path: path).path, withDestinationPath: target) }
        // The order is what matters: a link before the one that goes through it.
        let paths = ["F.framework/Versions/A/F", "F.framework/Versions/Current", "F.framework/F", "lib/libz.so.1.2", "lib/libz.so.1", "lib/libz.so", "bin/tool", "data", "copy"]
        let options = kind == "zip" ? ["--format", "zip", "-cf"] : kind == "tar" ? ["-cf"] : ["-czf"]
        let tar = try Process.run(URL(filePath: "/usr/bin/tar"), arguments: ["--no-mac-metadata"] + options + [archive.path, "-C", input.path] + paths.map { prefix + $0 })
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)

        let extracted = try await #require(SevenZip.bundled()).extract(archive, into: out) { _ in }
        #expect(extracted.refusedLinks.isEmpty && extracted.unwritable.isEmpty)
        #expect(try PathContainment.audit(staging: out) == PathContainment.Audit())
        for (path, target) in links {
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: out.appending(path: path).path)) == target, "\(path)")
        }
        #expect(try String(contentsOf: out.appending(path: "copy"), encoding: .utf8) == "F.framework/Versions/A/F")
    }

    /// A link 7-Zip makes itself doesn't take the place of a file with its name, whichever came first.
    @Test(arguments: [("Bin/link", "Bin/link"), ("Bin/Straße", "Bin/STRASSE")], [false, true])
    func aLinkAndAFileOfOneNameAreBothKept(names: (String, String), isLinkFirst: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "a.zip"), out = folder.url.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let link = ZipFixture.Entry.symlink(names.0, to: "../Resources/data"), file = ZipFixture.Entry.file(names.1, "mine")
        try ZipFixture(entries: [.file("Resources/data", "payload")] + (isLinkFirst ? [link, file] : [file, link])).write(to: zip)
        #expect(try await #require(SevenZip.bundled()).extract(zip, into: out) { _ in }.refusedLinks.isEmpty)
        let made = try FileManager.default.contentsOfDirectory(at: out.appending(path: "Bin"), includingPropertiesForKeys: nil)
        #expect(try made.map { try String(contentsOf: $0, encoding: .utf8) }.sorted() == ["mine", "payload"])
        #expect(try String(contentsOf: out.appending(path: "Resources/data"), encoding: .utf8) == "payload")
    }

    /// And none of them leads out, alone or through another.
    @Test func linksThroughLinksStayInside() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "a.zip"), out = folder.url.appending(path: "out/in", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try ZipFixture(entries: [.file("d/e/f.txt", "x"), .symlink("up", to: "../secret"), .symlink("via", to: "up/more"), .symlink("root", to: "/etc"), .symlink("hosts", to: "root/hosts"),
                                 .symlink("d/top", to: "../d/e"), .symlink("out", to: "d/top/../../../secret"), .symlink("good", to: "d/top/f.txt")]).write(to: zip)
        _ = try await #require(SevenZip.bundled()).extract(zip, into: out) { _ in }
        _ = try PathContainment.audit(staging: out)
        let root = PathContainment.resolvedPath(out.path)
        for path in TemporaryFolder.contents(of: out) {
            #expect(PathContainment.isInside(PathContainment.resolvedPath(out.path + "/" + path), root: root), "\(path)")
        }
        #expect(try String(contentsOf: out.appending(path: "good"), encoding: .utf8) == "x")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "out").path) == ["in"])
    }

    @Test func verifiesAPFSTargetTerminatorsWithoutAcceptingAmbiguousBytes() {
        let link = RemovedLink(path: "MiniMax Design.app/Contents/MacOS/sq.version", target: "../Resources/sq.version")
        var entry = ListedEntry(path: link.path, isFolder: false, isSymlink: true,
                                linkTarget: link.target, size: Int64(link.target.utf8.count + 1))
        #expect(SevenZip.refusedLinkBytesMatch(link, entry: entry, bytes: link.target + "\0"))
        #expect(!SevenZip.refusedLinkBytesMatch(link, entry: entry, bytes: link.target + "\0\0"))
        #expect(!SevenZip.refusedLinkBytesMatch(link, entry: entry, bytes: link.target + "x"))
        entry.linkTarget = nil
        #expect(!SevenZip.refusedLinkBytesMatch(link, entry: entry, bytes: link.target + "\0"))
        entry.size -= 1
        #expect(SevenZip.refusedLinkBytesMatch(link, entry: entry, bytes: link.target))
    }

    @Test func restoresDependentLinksInEitherOrder() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let capability = try #require(ContainedLinkRestoration(in: folder.url))
        try write("Resources/payload", "sealed", in: folder.url)
        let first = RemovedLink(path: "Bin/first", target: "../Bin/second")
        let second = RemovedLink(path: "Bin/second", target: "../Resources/payload")
        for link in [first, second] { try write(link.path, "", in: folder.url) }

        #expect(capability.finish([first, second], verified: [first, second]).isEmpty)
        #expect(try String(contentsOf: folder.url.appending(path: first.path), encoding: .utf8) == "sealed")
        #expect(try PathContainment.audit(staging: folder.url).removedLinks.isEmpty)
    }

    @Test func rejectsEscapesAbsoluteTargetsCyclesAndMissingTargets() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let capability = try #require(ContainedLinkRestoration(in: folder.url))
        let links = [RemovedLink(path: "escape", target: "../outside"),
                     RemovedLink(path: "absolute", target: "/etc/passwd"),
                     RemovedLink(path: "one", target: "two"), RemovedLink(path: "two", target: "one"),
                     RemovedLink(path: "missing", target: "absent")]
        for link in links { try write(link.path, "", in: folder.url) }
        #expect(capability.finish(links, verified: Set(links)) == links)
        #expect(folder.contents().isEmpty)
    }

    @Test func neverTraversesDestinationOrTargetSymlinkAncestors() throws {
        let folder = try TemporaryFolder()
        let outside = try TemporaryFolder()
        defer { folder.cleanUp(); outside.cleanUp() }
        let capability = try #require(ContainedLinkRestoration(in: folder.url))
        try write("untouched", "", in: outside.url)
        try FileManager.default.createSymbolicLink(atPath: folder.url.appending(path: "jump").path,
                                                  withDestinationPath: outside.url.path)
        try write("Resources/payload", "sealed", in: folder.url)
        try write("link", "", in: folder.url)
        let destination = RemovedLink(path: "jump/untouched", target: "../Resources/payload")
        let target = RemovedLink(path: "link", target: "jump/../Resources/payload")
        #expect(capability.finish([destination, target], verified: [destination, target]) == [destination, target])
        #expect(try Data(contentsOf: outside.url.appending(path: "untouched")).isEmpty)
        #expect(try FileManager.default.attributesOfItem(atPath: outside.url.appending(path: "untouched").path)[.type]
                as? FileAttributeType == .typeRegular)
    }

    @Test func preservesForeignFilesUnverifiedPlaceholdersAndCollisions() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let capability = try #require(ContainedLinkRestoration(in: folder.url))
        try write("target", "payload", in: folder.url)
        try write("foreign", "keep", in: folder.url)
        try write("unverified", "", in: folder.url)
        try write("collision", "", in: folder.url)
        try write("hard", "", in: folder.url)
        try FileManager.default.linkItem(at: folder.url.appending(path: "hard"),
                                        to: folder.url.appending(path: "hard-copy"))
        let foreign = RemovedLink(path: "foreign", target: "target")
        let unverified = RemovedLink(path: "unverified", target: "target")
        let collision = RemovedLink(path: "collision", target: "target")
        let alias = RemovedLink(path: "COLLISION", target: "target")
        let hard = RemovedLink(path: "hard", target: "target")
        let links = [foreign, unverified, collision, alias, hard]
        #expect(capability.finish(links, verified: [foreign, collision, alias, hard]) == links)
        #expect(try String(contentsOf: folder.url.appending(path: "foreign"), encoding: .utf8) == "keep")
        #expect(FileManager.default.fileExists(atPath: folder.url.appending(path: "unverified").path))
        #expect(FileManager.default.fileExists(atPath: folder.url.appending(path: "collision").path))
        #expect(FileManager.default.fileExists(atPath: folder.url.appending(path: "hard").path))
    }

    @Test func preexistingOrReplacedRootsDoNotGrantRestoration() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        try write("existing", "", in: folder.url)
        #expect(ContainedLinkRestoration(in: folder.url) == nil)
        let root = folder.url.appending(path: "root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let capability = try #require(ContainedLinkRestoration(in: root))
        try FileManager.default.moveItem(at: root, to: folder.url.appending(path: "old-root"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try write("target", "payload", in: root)
        try write("link", "", in: root)
        let link = RemovedLink(path: "link", target: "target")
        #expect(capability.finish([link], verified: [link]) == [link])
        #expect(try Data(contentsOf: root.appending(path: "link")).isEmpty)
    }

    @Test func restoresRealArchiveParentLinksAndRetainsOutwardRejection() async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "links.zip")
        try ZipFixture(entries: [.file("App/Resources/public/data", "sealed"),
                                 .symlink("App/MacOS/public", to: "../Resources/public"),
                                 .symlink("App/MacOS/escape", to: "../../../../outside")]).write(to: zip)
        let out = folder.url.appending(path: "out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let rejected = try await sevenZip.extract(zip, into: out) { _ in }.refusedLinks
        #expect(rejected == [RemovedLink(path: "App/MacOS/escape", target: "../../../../outside")])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: out.appending(path: "App/MacOS/public").path)
                == "../Resources/public")
        #expect(try String(contentsOf: out.appending(path: "App/MacOS/public/data"), encoding: .utf8) == "sealed")
        #expect(try PathContainment.audit(staging: out).removedLinks.isEmpty)
    }

    @Test(arguments: ["-Folder", "@Folder"])
    func targetReadsTreatEntryNamesAsLiterals(folderName: String) async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "literal-paths.zip")
        try ZipFixture(entries: [.file("target", "sealed"),
                                 .symlink(folderName + "/link", to: "../target")]).write(to: zip)
        let out = folder.url.appending(path: "out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let rejected = try await sevenZip.extract(zip, into: out) { _ in }.refusedLinks
        #expect(rejected.isEmpty)
        let link = out.appending(path: folderName + "/link")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "../target")
        #expect(try String(contentsOf: link, encoding: .utf8) == "sealed")
        #expect(try PathContainment.audit(staging: out).removedLinks.isEmpty)
    }

    @Test func duplicateArchivePathsCannotAuthorizePlaceholderReplacement() async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "collision.zip")
        // Out of a folder and in again: a link 7-Zip refuses, so that it's Stow's to restore.
        try ZipFixture(entries: [.file("Resources/data", "payload"),
                                 .symlink("Bin/link", to: "../Resources/../Resources/data"),
                                 .file("Bin/link", "")]).write(to: zip)
        let out = folder.url.appending(path: "out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let rejected = try await sevenZip.extract(zip, into: out) { _ in }.refusedLinks
        #expect(rejected.contains { $0.path == "Bin/link" })
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: out.appending(path: "Bin/link").path)) == nil)
    }

    @Test(arguments: [("Straße", "STRASSE"), ("σ", "ς"), ("ﬀ", "FF")])
    func archiveAliasesCannotReplaceTheOriginalEmptyFile(names: (String, String)) async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "aliases.zip")
        try ZipFixture(entries: [.file("Folder/" + names.0, ""),
                                 .symlink("Folder/" + names.1, to: "../Folder/../target"),
                                 .file("target", "sealed")]).write(to: zip)
        let out = folder.url.appending(path: "out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let rejected = try await sevenZip.extract(zip, into: out) { _ in }.refusedLinks
        #expect(rejected.contains { $0.path == "Folder/" + names.1 })
        let original = out.appending(path: "Folder/" + names.0)
        #expect(try FileManager.default.attributesOfItem(atPath: original.path)[.type]
                as? FileAttributeType == .typeRegular)
        #expect(try Data(contentsOf: original).isEmpty)
    }

    @Test func exactEntryReadsHaveABoundedOutputBuffer() async throws {
        let sevenZip = try #require(SevenZip.bundled())
        let result = try await sevenZip.run(["i"], input: nil, password: nil, outputLimit: 16)
        #expect(result.output.utf8.count <= 17)
    }

    private func write(_ path: String, _ text: String, in root: URL) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}
