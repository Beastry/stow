import Foundation
import Testing
@testable import Stow

/// Names that begin with an accent or a joiner. To Swift the slash before one and the mark are a single
/// character, so code that looked for "/" by character didn't see where such a name began.
@Suite("Names that begin with a mark", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct PathPartsTests {
    private nonisolated static let mark = "\u{301}x"
    private var mark: String { Self.mark }

    // MARK: Taking paths apart

    @Test func pathsAreCutAtEverySlash() {
        #expect(PathParts.names(in: "/a//\u{301}b/\u{200D}c/") == ["a", "\u{301}b", "\u{200D}c"])
        #expect(PathParts.first(of: "a/\u{301}b") == "a" && PathParts.first(of: "/") == nil)
        #expect(PathParts.name(of: "a/\u{301}b") == "\u{301}b" && PathParts.name(of: "a") == "a")
        #expect(PathParts.isAbsolute("/\u{301}b") && !PathParts.isAbsolute("\u{301}/b") && !PathParts.isAbsolute(""))
        #expect(PathParts.hasSlash("a/\u{301}b") && !PathParts.hasSlash("ab"))
        #expect(PathParts.replacing("/", in: "a/\u{301}b", with: "-") == "a-\u{301}b")
    }

    @Test func whatIsInAFolderIsFoundByWholeNames() {
        #expect(PathParts.rest(of: "a/b/\u{301}c", after: "a/b") == "/\u{301}c")
        #expect(PathParts.rest(of: "a/b", after: "a/b") == "")
        #expect(PathParts.rest(of: "a/bc", after: "a/b") == nil && PathParts.rest(of: "a", after: "a/b") == nil)
        #expect(PathParts.rest(of: "b/b/c", after: "a/b") == nil && PathParts.rest(of: "a", after: "") == nil)
        #expect(PathParts.path(of: "a/\u{301}c", inside: "a") == "\u{301}c" && PathParts.path(of: "a", inside: "a") == nil)
        // "é" as one character and as two is one name on a Mac's disk.
        #expect(PathParts.rest(of: "e\u{301}/x", after: "\u{E9}") == "/x")
        // This one joins what comes after it instead.
        #expect(PathParts.rest(of: "a\u{600}/x", after: "a\u{600}") == "/x")
    }

    /// A disk's own folder ends in a slash, and some paths come with one.
    @Test func aSlashAtTheEndOfAFolderMakesNoDifference() {
        for root in ["/", "/a", "/a/"] {
            #expect(PathParts.contains("/a/" + mark, in: root) && PathParts.contains("/a", in: root), "\(root)")
            #expect(PathContainment.isInside("/a/" + mark, root: root) && PathContainment.isInside("/a", root: root), "\(root)")
        }
        #expect(!PathParts.contains("/ab", in: "/a/") && !PathParts.contains("/", in: "/a/") && PathParts.contains("/", in: "/"))
        #expect(PathParts.path(of: "/" + mark, inside: "/") == mark && PathParts.path(of: "/", inside: "/") == nil)
        #expect(PathParts.path(of: "a/", inside: "a") == nil && PathParts.path(of: "a", inside: "a/") == nil)
    }

    @Test func foldersOfAPathAreFoundInOneLook() {
        #expect(PathParts.folders(of: "a/\u{301}b/c") == ["a/\u{301}b", "a"] && PathParts.folders(of: "a").isEmpty)
        #expect(PathParts.folders(of: "/a/b") == ["/a"])
        #expect(PathParts.contains("a/" + mark, inAnyOf: ["a"]) && PathParts.contains("a", inAnyOf: ["b", "a"]))
        #expect(!PathParts.contains("ab/" + mark, inAnyOf: ["a"]) && !PathParts.contains("a", inAnyOf: ["a/b"]) && !PathParts.contains("a", inAnyOf: []))
        #expect(PathParts.isInside("a/b/" + mark, anyOf: ["a"]) && !PathParts.isInside("a", anyOf: ["a"]) && !PathParts.isInside("ab/c", anyOf: ["a"]))
    }

    @Test func helperFilesAreRecognised() {
        #expect(MacHelperFiles.isInsideHelper("__MACOSX/" + mark) && MacHelperFiles.matches("._" + mark))
        #expect(!MacHelperFiles.isInsideHelper("a/" + mark))
    }

    // MARK: Staying inside the folder

    @Test func waysOutAreRecognised() {
        #expect(PathContainment.escapes("../" + mark) && PathContainment.escapes("/" + mark))
        #expect(PathContainment.containedPath(for: "../" + mark) == mark)
        #expect(PathContainment.containedPath(for: "/" + mark) == mark)
        #expect(PathContainment.linkEscapes(linkPath: "a/link", target: "/" + mark))
        #expect(PathContainment.linkEscapes(linkPath: "a/link", target: "../\(mark)/../../y"))
        #expect(!PathContainment.linkEscapes(linkPath: "a/link", target: "../" + mark))
        #expect(PathContainment.isInside("/a/" + mark, root: "/a") && !PathContainment.isInside("/a", root: "/a/" + mark))
        #expect(PathContainment.resolvedPath("/nowhere/a/../" + mark) == "/nowhere/" + mark)
    }

    /// 7-Zip refuses links that lead outside; the audit is there for the ones it might miss.
    @Test func theAuditJudgesLinksByTheirWholeNames() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let root = folder.url.appending(path: "Out", directoryHint: .isDirectory), manager = FileManager.default
        try manager.createDirectory(at: root.appending(path: "Docs"), withIntermediateDirectories: true)
        for path in [mark, "Docs/" + mark] { try Data("x".utf8).write(to: root.appending(path: path)) }
        for (path, target) in [("Docs/absolute", "/\u{301}nowhere"), ("Docs/out", "../../\u{301}nowhere"), ("\u{301}out", "/etc/hosts"),
                               ("top", mark), ("Docs/up", "../" + mark), ("Docs/missing", "\u{301}missing")] {
            try manager.createSymbolicLink(atPath: root.path + "/" + path, withDestinationPath: target)
        }
        let audit = try PathContainment.audit(staging: root)
        #expect(Set(audit.removedLinks.map(\.path)) == ["Docs/absolute", "Docs/out", "\u{301}out"])
        #expect(TemporaryFolder.contents(of: root).count == 6)
    }

    /// Stow puts a link back that 7-Zip refused when it stays inside after all. "../\u{301}x" was taken
    /// for one step down, so this one seemed to end at the file of the same name inside.
    @Test func aLinkThatLeavesIsNotPutBack() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let link = RemovedLink(path: "a/b/link", target: "../\(mark)/../../../NAME")
        let zip = folder.url.appending(path: "link.zip"), out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try ZipFixture(entries: [.file("NAME", "inside"), .file("a/\(mark)/file", "x"),
                                 .symlink(link.path, to: link.target)]).write(to: zip)
        try Data("outside".utf8).write(to: folder.url.appending(path: "NAME"))
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let refused = try await SevenZip.bundled()!.extract(zip, into: out) { _ in }.refusedLinks
        #expect(refused == [link])
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: out.path + "/" + link.path)) == nil)
        #expect(try PathContainment.audit(staging: out).removedLinks.isEmpty, "nothing was left for it")
    }

    /// 7-Zip lists a line break as "_". "\r\n" is one character to Swift, and isn't "\n".
    @Test func windowsLineBreaksInNamesAreWrittenAsListed() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let zip = folder.url.appending(path: "breaks.zip"), out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        try ZipFixture(entries: [.file("a\r\nb/\u{301}c\nd.txt", "x"), .file("e\r\nf.txt", "y")]).write(to: zip)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let sevenZip = SevenZip.bundled()!
        let listed = try await sevenZip.list(zip).entries.map(\.path)
        _ = try await sevenZip.extract(zip, into: out) { _ in }
        PathContainment.renameLineBreaks(in: out)
        #expect(TemporaryFolder.contents(of: out).filter { $0.hasSuffix(".txt") } == listed.sorted())
    }

    /// What 7-Zip couldn't write is reported by its place in the archive, and leaves no folders behind.
    @Test func whatCouldNotBeWrittenIsFound() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let line = "ERROR: Cannot open output file : errno=63 : File name too long : \(folder.url.path)/"
        #expect(SevenZip.unwritableOutputs(in: line + mark + "/b.txt", under: folder.url) == [mark + "/b.txt"])
        try FileManager.default.createDirectory(at: folder.url.appending(path: "a").appending(path: mark), withIntermediateDirectories: true)
        SevenZip.removeEmptyFolders(leading: ["a/" + mark + "/b.txt"], in: folder.url)
        #expect(TemporaryFolder.contents(of: folder.url).isEmpty)
    }

    /// A ZIP that refuses its first password is extracted file by file: each may need another one.
    @Test func aChosenFolderInALockedZIPIsExtractedWithSuchAFile() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let input = folder.url.appending(path: "in"), made = folder.url.appending(path: "made")
        let work = folder.url.appending(path: "work"), out = folder.url.appending(path: "Out", directoryHint: .isDirectory)
        for url in [input, input.appending(path: "Docs"), input.appending(path: "Docsy"), made, work, out] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        for path in ["Docs/" + mark, "Docs/a", "Docsy/b"] { try Data(path.utf8).write(to: input.appending(path: path)) }
        let report = try await SevenZip.bundled()!.create(
            CreateRequest(operationID: UUID().uuidString, archiveName: "Locked", format: .zip, password: "swordfish"),
            from: input, into: made, work: work) { _ in }
        let zip = made.appending(path: try #require(report.files.first))
        let archive = Archive(listing: try await ArchiveEngine.shared.list(zip), url: zip)
        let docs = ArchiveEntry(path: "Docs", isFolder: true, size: 0, packedSize: nil, modified: .now)
        let result = try await Extraction.run(archive, selection: [docs], to: out, options: Extraction.Options(),
                                              passwords: PasswordHook { _, _ in "swordfish" }) { _ in }
        #expect(Set(result.passwordCompleted) == ["Docs/" + mark, "Docs/a"] && result.passwordSkipped.isEmpty)
        let names = Set(TemporaryFolder.contents(of: out).map(PathParts.name))
        #expect(names.isSuperset(of: [mark, "a"]) && !names.contains("b"))
    }

    @Test func macDetailsComeWithTheFolderTheyBelongTo() {
        let available: Set<String> = ["__MACOSX/Docs/._a", "__MACOSX/Docs/" + mark, "__MACOSX/Docsy/._b"]
        #expect(Extraction.appleDoubles(for: ["Docs/"], in: available) == ["__MACOSX/Docs/._a", "__MACOSX/Docs/" + mark])
    }

    // MARK: Disk images, apps and the Finder menu

    @Test func aDiskImagesOwnFilesAreHidden() {
        func item(_ path: String, folder: Bool = false) -> (path: String, isFolder: Bool, isSymlink: Bool, linkTarget: String?) { (path, folder, false, nil) }
        let layout = DiskImageLayout.layout(of: [item("Tool", folder: true), item("Tool/" + mark), item("Tool/.background/" + mark)])
        #expect(layout.volumeRoot == "Tool" && layout.extras == ["Tool/.background"])
        #expect(layout.hides("Tool/.background/" + mark) && layout.isPresentationFile("Tool/.background/" + mark))
        #expect(layout.pathInVolume("Tool/" + mark) == mark && !layout.hides("Tool/" + mark))
        // A volume whose only item begins with a mark.
        #expect(DiskImageLayout.layout(of: [item("Tool/" + mark)]).volumeRoot == "Tool")
        #expect(DiskImageLayout.isSafeDropFolder("/" + mark) && !DiskImageLayout.isSafeDropFolder("/a/../" + mark))
        #expect(InstallerLayout.archivePath("/" + mark, volumeRoot: "Tool") == "Tool/" + mark)
    }

    @Test func anIconWithASlashInItsNameIsRefused() throws {
        func plist(_ icon: String) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIconFile": icon], format: .xml, options: 0)
        }
        #expect(ArchivedAppIcon.iconPath(app: "A.app", plist: try plist("../" + mark)) == nil)
        #expect(ArchivedAppIcon.iconPath(app: "A.app", plist: try plist(mark)) == "A.app/Contents/Resources/" + mark + ".icns")
    }

    @Test func theFinderMenuTakesSuchPaths() {
        #expect(FinderMenu.isOnExternalVolume("/Volumes/" + mark + "/a.zip") && !FinderMenu.isOnExternalVolume("/VolumesX/a.zip"))
    }

    // MARK: Editing

    private func session(_ files: [String], in folder: URL) async throws -> EditSession {
        let zip = folder.appending(path: "Archive.zip")
        try ZipFixture(entries: files.map { .file($0, $0) }).write(to: zip)
        return EditSession(base: try await ArchiveEngine.shared.list(zip), url: zip)
    }

    private func saved(_ session: EditSession, in folder: URL) async throws -> [String] {
        let copy = folder.appending(path: UUID().uuidString + ".zip")
        #expect(await session.saveCopy(to: copy, password: nil), "\(session.message ?? "")")
        return try await ArchiveEngine.shared.list(copy).entries.filter { !$0.isFolder }.map(\.path).sorted()
    }

    @Test func whatIsInAFolderGoesWhereTheFolderGoes() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let session = try await session(["Docs/" + mark, "Old/" + mark, "keep.txt"], in: folder.url)
        session.rename("Docs", to: "Papers")
        session.delete(["Old"])
        #expect(session.state(for: "Papers/" + mark) == session.state(for: "Papers"))
        #expect(session.originalPath(for: "Papers/" + mark) == "Docs/" + mark)
        #expect(try await saved(session, in: folder.url) == ["Papers/" + mark, "keep.txt"].sorted())
    }

    @Test func anAddedFolderIsReadFromItsOwnFiles() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let added = folder.url.appending(path: "Added", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: added.appending(path: mark))
        let session = try await session(["Docs/" + mark, "keep.txt"], in: folder.url)
        #expect(session.add([added], into: ""))
        session.rename("Added", to: "Newer")
        #expect(session.source(for: "Newer/" + mark)?.path == added.appending(path: mark).path)
        #expect(session.importConflicts([added.appending(path: mark)], into: "Docs").names == [mark])
        #expect(try await saved(session, in: folder.url) == ["Docs/" + mark, "Newer/" + mark, "keep.txt"].sorted())
    }

    @Test func aNameWithASlashIsRefused() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let session = try await session(["a.txt"], in: folder.url)
        #expect(throws: EngineError.self) { try ArchiveSaver.renameArchive(at: session.url!, to: "b/" + mark) }
        #expect(ArchiveEntry.name(of: "b/" + mark) == mark, "what a copy to edit in another app is called")
        session.rename("a.txt", to: "b/" + mark)
        #expect(!session.isEdited && session.message != nil)
        for name in ["../" + mark, "/" + mark, "b\r\nc"] {
            #expect(throws: EngineError.self, "\(name.debugDescription)") {
                try EditPlan.steps(for: [.rename(from: "a.txt", to: name)], listing: session.base, format: .zip)
            }
        }
    }

    // MARK: Names a disk takes for one

    /// What this Mac's own disk says about them, so the rule is held against that.
    @Test(arguments: [("Straße", "STRASSE"), ("ẞ", "ß"), ("ς", "Σ"), ("ﬁ", "FI"), ("ŉ", "ʼN"), ("µ", "Μ"), ("ᾳ", "ΑΙ"), ("ᾷ", "Α\u{342}Ι"), ("ῇ", "Η\u{342}Ι"),
                      ("ῷ", "Ω\u{342}Ι"), ("é", "E\u{301}"), ("İ", "i"), ("ı", "I"), ("Ａ", "A"), ("ア", "ｱ"), ("a\u{200D}b", "ab"), ("ø", "o")])
    func theRuleForNamesIsTheDisks(names: (String, String)) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        // On a disk that tells capitals apart there's nothing to compare with.
        guard try folder.url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false else { return }
        try Data().write(to: folder.url.appending(path: names.0))
        let isOne = FileManager.default.fileExists(atPath: folder.url.appending(path: names.1).path)
        #expect((PathParts.diskKey(names.0) == PathParts.diskKey(names.1)) == isOne)
        var placed = Placement.Placed()
        placed.insert(folder.url.appending(path: names.0))
        #expect(placed.covers(folder.url.appending(path: names.1 + "/inside.txt")) == isOne)
    }

    // MARK: Packing

    @Test func aFolderIsPackedWithItsOwnNames() throws {
        let request = PackRequest(files: [.init(path: "v1.2/" + mark, size: 1), .init(path: "v1.2/a", size: 1)])
        #expect(request.roots == ["v1.2"] && request.suggestedName == "v1.2")
        let items = ["v1.2", "v1.2/" + mark, "v1.2/a"].map { TreeStream.Item(source: URL(filePath: "/" + $0), path: $0) }
        #expect(DiskImageCreation.layout(items).map(\.path) == [mark, "a"])
        #expect(Compatibility.component("a/" + mark, for: .linux) == "a-" + mark)
        #expect(Compatibility.archiveName("a:" + mark, for: .mac) == "a-" + mark)
    }

    @Test func aDraftTakesAFolderWithSuchAFile() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let project = folder.url.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: project.appending(path: mark))
        let draft = ArchiveDraft(rules: { PackExclusions() })
        defer { draft.close() }
        await draft.add([project])
        #expect(draft.problem == nil && draft.files.map(\.path) == ["Project", "Project/" + mark])
        let root = try #require(draft.files.first), inside = try #require(draft.files.last)
        #expect(DraftDetails.contents(of: root, in: draft.files).items == 1)
        #expect(DraftDetails.location(of: inside, archiveName: "A") == "A › Project")
        #expect(DraftNode.tree(from: draft.files).map(\.count) == [1])
        draft.selection = ["Project"]
        draft.removeSelection()
        #expect(draft.files.isEmpty)
    }
}
