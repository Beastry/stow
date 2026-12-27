import Foundation
import Testing
@testable import Stow

/// "Is this in that folder" has one answer, `PathParts.contains`. Asked with `hasPrefix(folder + "/")`, a
/// name that begins with an accent or a joiner was in no folder at all: to Swift the slash and the mark
/// are one character.
@Suite("Paths inside folders", .serialized)
@MainActor
struct PathsInsideFoldersTests {
    nonisolated static let names = ["plain", "\u{301}accent", "\u{200D}joiner"]

    private func folder(_ path: String, in parent: URL) throws -> URL {
        let url = parent.appending(path: path, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test(arguments: names) func aFolderIsNotCollectedIntoItself(_ name: String) throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let project = try folder("Project", in: temporary.url)
        let inner = try folder(name, in: project)
        try Data("x".utf8).write(to: project.appending(path: "a.txt"))
        #expect(throws: TrayCollection.RecursiveDestination.self) {
            try TrayCollection.copy([project], named: "All", into: inner)
        }
        #expect(TemporaryFolder.contents(of: project) == ["a.txt", name].sorted())
        // Beside it is fine.
        let beside = try folder("Project 2/" + name, in: temporary.url)
        #expect(TemporaryFolder.contents(of: try TrayCollection.copy([project], named: "All", into: beside)).contains("Project/a.txt"))
    }

    @Test(arguments: names) func theTraysOwnGroupsAreRecognised(_ name: String) throws {
        let root = TrayTemporaryGroups.root()
        #expect(TrayTemporaryGroups.isOwned(root) && TrayTemporaryGroups.isOwned(root.appending(path: name)))
        #expect(!TrayTemporaryGroups.isOwned(URL(filePath: root.path + " 2/" + name)))
        #expect(TrayExport.isOwnedResult(root.appending(path: name)) && !TrayExport.isOwnedResult(root))
    }

    /// Saved into the Tray's own folder, a result would go with it.
    @Test(arguments: names) func aResultIsNotSavedAmongTheTraysOwn(_ name: String) throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let owned = try folder("Owned", in: temporary.url)
        let result = owned.appending(path: "Result.txt"), inner = try folder(name, in: owned)
        try Data("x".utf8).write(to: result)
        #expect(throws: TrayCollection.RecursiveDestination.self) { try TrayExport.copy(result, into: inner, ownedRoot: owned) }
        #expect(TemporaryFolder.contents(of: inner).isEmpty)
        let named = owned.appending(path: name + ".txt")
        try Data("y".utf8).write(to: named)
        let target = try folder("Target", in: temporary.url)
        #expect(try Data(contentsOf: TrayExport.copy(named, into: target, ownedRoot: owned)) == Data("y".utf8))
    }

    /// Taking a group off the Tray deletes it, and a Pack sheet may still need something in it.
    @Test(arguments: names) func aGroupStaysWhileSomethingInItIsBeingPacked(_ name: String) throws {
        let app = AppState() // first: starting Stow clears the groups an earlier one left
        let group = try folder("Waiting-\(UUID().uuidString)", in: TrayTemporaryGroups.root())
        defer { try? FileManager.default.removeItem(at: group) }
        let file = group.appending(path: name)
        try Data("x".utf8).write(to: file)
        let item = TrayItem(name: "Group", size: 0, url: group, isFolder: true, isTemporaryGroup: true)
        app.tray.items = [item]
        var request = PackRequest(files: [PackFile(path: name, size: 1, isFolder: false, source: file)])
        request.origins = [file]
        app.askToPack(request)
        app.tray.remove(item)
        #expect(FileManager.default.fileExists(atPath: file.path) && app.tray.items == [item])
    }

    @Test(arguments: names) func temporaryArchivesAreRecognised(_ name: String) {
        #expect(!ArchivePasswordIdentity.isVaultable(FileManager.default.temporaryDirectory.appending(path: name + ".zip")))
        #expect(OtherAppFiles.isReceived(OtherAppFiles.receivedFolder.appending(path: name + ".zip")))
        #expect(!OtherAppFiles.isReceived(OtherAppFiles.receivedFolder))
    }

    @Test(arguments: names) func aDiskImageGetsTheIconOfItsApp(_ name: String) throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let resources = try folder(name + ".app/Contents/Resources", in: temporary.url)
        try Data("icon".utf8).write(to: resources.appending(path: "App.icns"))
        try DiskImageChrome.apply(to: temporary.url)
        #expect(try Data(contentsOf: temporary.url.appending(path: ".VolumeIcon.icns")) == Data("icon".utf8))
    }

    /// A file's Finder details, which an archive holds beside it, go back on the file.
    @Test(arguments: names) func finderDetailsBelongToTheirFile(_ name: String) throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let staged = try folder("Staged", in: temporary.url), details = try folder("Staged/__MACOSX", in: temporary.url)
        let file = staged.appending(path: name), value = Data("From the Mac".utf8)
        try Data("x".utf8).write(to: file)
        try #require(value.withUnsafeBytes { setxattr(file.path, AppleDoubleTests.commentName, $0.baseAddress, value.count, 0, 0) } == 0)
        try #require(copyfile(file.path, details.appending(path: "._" + name).path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0)
        #expect(AppleDouble.collect(in: staged)[name]?[AppleDoubleTests.commentName] == value)
        #expect(TemporaryFolder.contents(of: details).isEmpty)
    }

    /// Only "__MACOSX" itself holds other files' details.
    @Test func aFolderNamedMuchLikeTheMacsKeepsItsDetails() throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let path = "__MACOSX notes/a.txt", value = Data("From the Mac".utf8)
        let staged = try folder("Staged", in: temporary.url), file = try folder("Staged/__MACOSX notes", in: temporary.url).appending(path: "a.txt")
        let details = try folder("Staged/__MACOSX/__MACOSX notes", in: temporary.url)
        try Data("x".utf8).write(to: file)
        try #require(value.withUnsafeBytes { setxattr(file.path, AppleDoubleTests.commentName, $0.baseAddress, value.count, 0, 0) } == 0)
        try #require(copyfile(file.path, details.appending(path: "._a.txt").path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0)
        #expect(AppleDouble.collect(in: staged)[path]?[AppleDoubleTests.commentName] == value)
    }
}
