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

    /// A link stored *through* a link lands where that one leads. With 7-Zip's `-snld10`, "a/c/d" was made in "a"
    /// and led to the folder beside the destination, and the next entry was made, or replaced something, in there.
    @Test(arguments: LinkArchive.attacks, ["tar", "tar.gz", "zip"])
    func nothingIsMadeThroughALink(attack: LinkArchive, kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = folder.url.appending(path: "links." + kind), out = folder.url.appending(path: "box/dest", directoryHint: .isDirectory)
        for name in ["dest", "v/dir"] { try FileManager.default.createDirectory(at: folder.url.appending(path: "box/" + name), withIntermediateDirectories: true) }
        try write("full", "secret", in: folder.url.appending(path: "box/v"))
        try write("empty", "", in: folder.url.appending(path: "box/v"))
        try attack.write(to: archive)

        // A TAR like this fails as a whole: "a/c" can't be a link and the folder of the next one. Without
        // the engine's sandbox, which would hide what's made outside.
        let sevenZip = try #require(SevenZip.bundled())
        let extracted = try? await sevenZip.extract(archive, into: out) { _ in }
        #expect(extracted?.refusedLinks.isEmpty != true)
        #expect(try PathContainment.audit(staging: out).removedLinks.isEmpty)
        #expect(LinkArchive.items(in: folder.url.appending(path: "box/v")) == ["dir": "folder", "empty": "file 1 ", "full": "file 1 secret"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "box").path).sorted() == ["dest", "v"])
    }

    /// 7-Zip refuses it, Stow has nothing to restore it with, and an empty file in its place would look like the real one.
    @Test(arguments: ["tar", "tar.gz"])
    func aHardLinkToALinkIsLeftOut(kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = folder.url.appending(path: "links." + kind), out = folder.url.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        try LinkArchive([.file("real.txt", "real"), .symbolic("sym", "real.txt"), .hard("hard", "sym"), .hard("twin", "real.txt")]).write(to: archive)
        let extracted = try await #require(SevenZip.bundled()).extract(archive, into: out) { _ in }
        #expect(extracted.refusedLinks == [RemovedLink(path: "hard", target: "sym")])
        #expect(LinkArchive.items(in: out) == ["real.txt": "file 2 real", "sym": "link real.txt", "twin": "file 2 real"])
    }

    /// As package managers leave them: thousands of links with "..", each to a link further on.
    @Test(arguments: ["tar", "tar.gz"])
    func thousandsOfLinksComeOut(kind: String) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let archive = folder.url.appending(path: "links." + kind), out = folder.url.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let entries = (0 ..< 1_500).flatMap { [LinkArchive.Entry.symbolic("bin/a\($0)", "../lib/b\($0)"), .symbolic("lib/b\($0)", "../lib/c")] }
        try LinkArchive(entries + [.file("lib/c", "tool")]).write(to: archive)
        let extracted = try await #require(SevenZip.bundled()).extract(archive, into: out) { _ in }
        #expect(extracted.refusedLinks.isEmpty)
        let items = LinkArchive.items(in: out)
        #expect(items.count == 3_003 && items["bin/a1499"] == "link ../lib/b1499" && items["lib/b0"] == "link ../lib/c")
        #expect(try PathContainment.audit(staging: out).removedLinks.isEmpty)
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
        try ZipFixture(entries: [.file("Resources/data", "payload"),
                                 .symlink("Bin/link", to: "../Resources/data"),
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
                                 .symlink("Folder/" + names.1, to: "../target"),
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
