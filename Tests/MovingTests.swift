import AppKit
import SwiftUI
import Testing
@testable import Stow

/// Grouping and moving items in a new archive and in one that's open (#564).
@Suite("Where moved items go")
struct MovePlanTests {
    private func plan(_ items: [String], into folder: String, among names: [String: Set<String>] = [:]) -> MovePlan {
        MovePlan(items, into: folder, among: names) { !$0.contains(".") }
    }

    @Test func onlyTheOutermostItemsMoveAndNothingThatIsThereAlready() {
        let plan = plan(["Docs", "Docs/a.txt", "Docs/Deep/b.txt", "Docs", "c.txt", "Target/there.txt"], into: "Target")
        #expect(plan.items == ["Docs", "c.txt"] && plan.isPossible && plan.clashes.isEmpty)
        #expect(plan.moves(replacing: false).moves == [.init(from: "Docs", to: "Target/Docs"), .init(from: "c.txt", to: "Target/c.txt")])
        #expect(!self.plan(["Target/a.txt"], into: "Target").isPossible)
        #expect(self.plan(["Target/Deep/a.txt"], into: "").moves(replacing: false).moves == [.init(from: "Target/Deep/a.txt", to: "a.txt")])
    }

    @Test func nothingGoesIntoItselfOrItsOwnContents() {
        #expect(plan(["Docs"], into: "Docs").intoItself == "Docs")
        #expect(plan(["a.txt", "Docs"], into: "Docs/Deep").intoItself == "Docs")
        #expect(!plan(["Docs"], into: "Docs/Deep").isPossible)
        // Only a name that starts the same.
        #expect(plan(["Docs"], into: "Docs 2").isPossible)
        // Told while a drag is over a folder.
        #expect(!MovePlan.wouldMove(["Docs"], from: [""], into: "Docs/Deep"))
        #expect(!MovePlan.wouldMove(["Docs"], from: [""], into: ""))
        #expect(MovePlan.wouldMove(["Docs", "Other/a"], from: ["", "Other"], into: ""))
        #expect(!MovePlan.wouldMove([], from: [], into: "Docs"))
    }

    @Test func aTakenNameIsNumberedOrReplacedAsAMacsDiskSeesIt() throws {
        let plan = plan(["A.txt", "Docs"], into: "Target", among: ["a.txt": ["Target/a.txt"], "a 2.txt": ["Target/a 2.txt"], "docs": ["Target/docs"]])
        #expect(plan.clashes.map(\.keptName) == ["A 3.txt", "Docs 2"])
        #expect(plan.canReplace)
        #expect(plan.moves(replacing: false).moves.map(\.to) == ["Target/A 3.txt", "Target/Docs 2"])
        #expect(plan.moves(replacing: false).replaced.isEmpty)
        let replacing = plan.moves(replacing: true)
        #expect(replacing.moves.map(\.to) == ["Target/A.txt", "Target/Docs"] && replacing.replaced == ["Target/a.txt", "Target/docs"])
    }

    @Test func movedItemsNeverReplaceEachOther() {
        let plan = plan(["One/same.txt", "Two/same.txt", "Three/SAME.txt"], into: "")
        #expect(!plan.canReplace && plan.clashes.count == 2)
        #expect(plan.moves(replacing: true).moves.map(\.to) == ["same.txt", "same 2.txt", "SAME 3.txt"])
        // One of them replaces what's there, and the other is kept beside it.
        let taken = self.plan(["One/same.txt", "Two/same.txt"], into: "", among: ["same.txt": ["same.txt"]])
        #expect(taken.moves(replacing: true).moves.map(\.to) == ["same.txt", "same 3.txt"] && taken.moves(replacing: true).replaced == ["same.txt"])
        // A number that comes along isn't given to another.
        let numbered = self.plan(["One/same.txt", "Two/same.txt", "Two/same 2.txt"], into: "")
        #expect(Set(numbered.moves(replacing: false).moves.map(\.to)) == ["same.txt", "same 3.txt", "same 2.txt"])
    }

    @Test func replacingIsNotOfferedWhenItWouldTakeAwayWhatMoves() {
        let plan = plan(["Docs/Docs"], into: "", among: ["docs": ["Docs"]])
        #expect(plan.isPossible && !plan.canReplace)
        #expect(plan.moves(replacing: false).moves == [.init(from: "Docs/Docs", to: "Docs 2")])
        let prompt = Prompt.moveConflict(plan, in: "Test.zip", replacesFolder: true, undoNote: "")
        #expect(prompt.choices.count == 2 && prompt.replaces(.init(choice: 1, suppress: false)) == false && prompt.replaces(.init(choice: 0, suppress: false)) == nil)
    }

    @Test func aFolderForItemsGoesWhereTheyAre() {
        #expect(MovePlan.commonFolder(of: ["a", "b"]) == "")
        #expect(MovePlan.commonFolder(of: ["Docs/a", "Docs/Deep/b"]) == "Docs")
        #expect(MovePlan.commonFolder(of: ["Docs/Deep/a", "Docs/Deeper/b"]) == "Docs")
        #expect(MovePlan.commonFolder(of: ["Docs/a", "Documents/b"]) == "")
        #expect(MovePlan.commonFolder(of: []) == "")
        let name = MovePlan.newFolderName(among: [])
        #expect(MovePlan.newFolderName(among: [PathParts.diskKey(name)]) == PathParts.numbered(name, 2, isFolder: true))
    }

    @Test func manyMovesAreFollowedAsOne() {
        let ways = PathMoves([.init(from: "Docs", to: "New/Docs"), .init(from: "a.txt", to: "New/a.txt")])
        #expect(ways("Docs") == "New/Docs" && ways("Docs/Deep/b") == "New/Docs/Deep/b" && ways("a.txt") == "New/a.txt")
        #expect(ways.target(of: "Docs 2/b") == nil && ways("b") == "b" && ways("") == "")
        let many = PathMoves((0..<20_000).map { .init(from: "Folder/\($0)", to: "New/Folder/\($0)") })
        let time = ContinuousClock().measure { for index in 0..<20_000 { precondition(many("Folder/\(index)/x") == "New/Folder/\(index)/x") } }
        #expect(time < .seconds(2))
    }

    @Test func aNumberedNameIsToldFromAChosenOne() {
        #expect(PathParts.isNumbered("Report 2.pdf", from: "Report.pdf", isFolder: false))
        #expect(PathParts.isNumbered("Site.v2 3", from: "Site.v2", isFolder: true))
        #expect(!PathParts.isNumbered("Report.pdf", from: "Report.pdf", isFolder: false))
        #expect(!PathParts.isNumbered("Summary 2.pdf", from: "Report.pdf", isFolder: false))
        #expect(!PathParts.isNumbered("Report 02.pdf", from: "Report.pdf", isFolder: false))
    }

    @Test func theWindowForMovingShowsTheFoldersAsATree() {
        let request = MoveRequest(items: ["Docs/a.txt", "Site"], archiveName: "Test.zip",
                                  folders: ["Site", "Site/Images", "Docs", "Docs/Deep", "Archive", "Tool.app", "Tool.app/Contents"]) { _ in }
        #expect(request.folders.map(\.path) == ["", "Archive", "Docs", "Docs/Deep"])
        #expect(request.folders.map(\.depth) == [0, 1, 1, 2] && request.folders.allSatisfy(\.isPossible))
        #expect(request.matches("dee").map(\.path) == ["Docs/Deep"] && request.matches(" ").count == 4)
        let here = MoveRequest(items: ["Docs/a.txt", "Docs/b.txt"], archiveName: "Test.zip", folders: ["Docs", "Docs/Deep"]) { _ in }
        #expect(here.folders.map(\.isPossible) == [true, false, true] && here.matches("docs").isEmpty)
    }
}

@MainActor
@Suite("Moving in a new archive", .serialized)
struct DraftMovingTests {
    /// Docs/a.txt, Docs/Deep/b.txt, Other/a.txt, one.txt and two.txt
    private func draft(in temp: TemporaryFolder) async throws -> ArchiveDraft {
        for path in ["Docs/a.txt", "Docs/Deep/b.txt", "Other/a.txt", "one.txt", "two.txt"] {
            let url = temp.url.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
        }
        let draft = ArchiveDraft()
        await draft.add(["Docs", "Other", "one.txt", "two.txt"].map { temp.url.appending(path: $0) })
        #expect(draft.files.count == 8 && draft.problem == nil)
        return draft
    }

    private func paths(_ draft: ArchiveDraft) -> Set<String> { Set(draft.files.map(\.path)) }
    /// A folder comes before what's in it, or the tree loses it.
    private func isWhole(_ draft: ArchiveDraft) -> Bool {
        draft.browsing.nodes.count == draft.files.count
            && draft.browsing.nodes.keys.allSatisfy { path in PathParts.folder(of: path).isEmpty || draft.browsing.children(of: PathParts.folder(of: path)).contains { $0.id == path } }
    }

    @Test func aFolderForTheSelectionIsOneStepWithItsName() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        defer { draft.close() }
        let before = paths(draft)
        draft.selection = ["one.txt", "two.txt"]
        draft.makeFolder(holding: draft.selection)
        #expect(draft.renamingPath == "New Folder" && draft.renameText == "New Folder" && draft.selection == ["New Folder"])
        #expect(draft.browsing.roots.map(\.id) == ["Docs", "Other", "New Folder"], "It takes the place of what's in it")
        draft.renameText = "Numbers"
        draft.commitRename()
        #expect(draft.renamingPath == nil && draft.selection == ["Numbers"] && isWhole(draft))
        #expect(paths(draft).isSuperset(of: ["Numbers", "Numbers/one.txt", "Numbers/two.txt"]) && !paths(draft).contains("one.txt"))
        #expect(draft.undoManager.undoActionName == "New Folder with Selection")
        draft.undoManager.undo()
        #expect(paths(draft) == before && draft.selection == ["one.txt", "two.txt"], "Undo takes back the name and the folder at once")
        draft.undoManager.redo()
        #expect(paths(draft).contains("Numbers/two.txt") && draft.selection == ["Numbers"])
        for path in ["one.txt", "two.txt"] { #expect(try String(contentsOf: temp.url.appending(path: path), encoding: .utf8) == path) }
    }

    @Test func anEmptyFolderIsMadeWhereYouAreAndCanBeFilled() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        defer { draft.close() }
        draft.browsing.go(to: "Docs")
        draft.makeFolder()
        #expect(draft.renamingPath == "Docs/New Folder")
        draft.cancelRename()
        #expect(draft.browsing.folder == "Docs" && draft.selection == ["Docs/New Folder"], "Esc keeps the name it has")
        draft.makeFolder()
        #expect(draft.renamingPath == "Docs/New Folder 2")
        draft.commitRename()
        let more = temp.url.appending(path: "more.txt")
        try Data("more".utf8).write(to: more)
        await draft.add([more], into: "Docs/New Folder")
        #expect(paths(draft).contains("Docs/New Folder/more.txt") && draft.arrival?.paths == ["Docs/New Folder/more.txt"])
        // Going there, moving it and undoing keep the place.
        draft.browsing.go(to: "Docs/New Folder")
        draft.moveItems(["Docs/New Folder"], into: "")
        #expect(draft.browsing.folder == "New Folder" && isWhole(draft), "Where you are goes along")
        draft.undoManager.undo()
        #expect(draft.browsing.folder == "Docs/New Folder" && paths(draft).contains("Docs/New Folder/more.txt"))
    }

    @Test func movesGoToAnyFolderAndBack() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        defer { draft.close() }
        let before = paths(draft)
        // A folder with something that's inside it: once.
        draft.selection = ["Docs", "one.txt"]
        draft.moveItems(["Docs", "Docs/a.txt", "one.txt"], into: "Other")
        #expect(paths(draft).isSuperset(of: ["Other/Docs/Deep/b.txt", "Other/Docs/a.txt", "Other/one.txt", "Other/a.txt"]) && isWhole(draft))
        #expect(draft.selection == ["Other"], "What's out of sight leaves its folder selected")
        draft.moveItems(["two.txt"], into: "Other/Docs/Deep")
        #expect(paths(draft).contains("Other/Docs/Deep/two.txt") && draft.selection == ["Other"], "Or the nearest in sight that holds it")
        draft.undoManager.undo()
        #expect(draft.undoManager.undoActionName == "Move 2 Items")
        draft.browsing.go(to: "Other/Docs/Deep")
        draft.selection = ["Other/Docs/Deep/b.txt"]
        draft.moveItems(["Other/Docs/Deep/b.txt"], into: "")
        #expect(paths(draft).contains("b.txt") && draft.undoManager.undoActionName == "Move “b.txt”")
        draft.undoManager.undo()
        #expect(draft.selection == ["Other/Docs/Deep/b.txt"])
        draft.undoManager.undo()
        #expect(paths(draft) == before && draft.browsing.folder == "Docs/Deep")
        draft.moveItems(["Docs"], into: "Docs/Deep")
        #expect(paths(draft) == before && draft.problem != nil)
        draft.moveItems(["Docs"], into: "Nowhere")
        draft.moveItems(["Docs"], into: "one.txt")
        draft.moveItems(["Docs"], into: "")
        #expect(paths(draft) == before && !draft.undoManager.undoActionName.contains("Move"))
    }

    @Test(arguments: [0, 1, 2])
    func takenNamesAreAskedAbout(choice: Int) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        defer { draft.close() }
        let before = paths(draft)
        var asked: Prompt?
        let task = draft.moveItems(["Docs/a.txt"], into: "Other") { prompt, _ in asked = prompt; return .init(choice: choice, suppress: false) }
        #expect(!draft.canArrange, "Nothing else moves meanwhile")
        await task?.value
        #expect(asked?.choices.map(\.title) == ["Cancel", "Replace", "Keep Both"] && asked?.title == "“a.txt” is already in “Other”.")
        #expect(draft.canArrange)
        let source = draft.browsing.nodes["Other/a.txt"]?.file.source?.deletingLastPathComponent().lastPathComponent
        switch choice {
        case 0: #expect(paths(draft) == before && source == "Other")
        case 1: #expect(!paths(draft).contains("Docs/a.txt") && source == "Docs" && draft.files.count == 7)
        default: #expect(paths(draft).contains("Other/a 2.txt") && source == "Other" && draft.files.count == 8)
        }
        if choice > 0 {
            draft.undoManager.undo()
            #expect(paths(draft) == before && draft.arrival?.paths != ["Other/a.txt"])
            #expect(draft.browsing.nodes["Other/a.txt"]?.file.source?.deletingLastPathComponent().lastPathComponent == "Other")
        }
        for path in ["Docs/a.txt", "Other/a.txt"] { #expect(try String(contentsOf: temp.url.appending(path: path), encoding: .utf8) == path) }
    }

    @Test func namesAreCheckedAndAFieldLeftEarlyCounts() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        defer { draft.close() }
        for name in ["", "a/b", "..", "TWO.txt", String(repeating: "x", count: 300)] {
            draft.beginRename("one.txt")
            draft.renameText = name
            draft.commitRename()
            #expect(draft.renamingPath == "one.txt" && draft.problem != nil, "\(name)")
            draft.cancelRename()
            #expect(draft.renamingPath == nil && draft.problem == nil && paths(draft).contains("one.txt"))
        }
        draft.beginRename("one.txt")
        draft.renameText = "ONE.txt"
        draft.selection = ["two.txt"]
        #expect(paths(draft).contains("ONE.txt") && draft.selection == ["two.txt"] && draft.renamingPath == nil, "A click elsewhere takes the name")
        draft.beginRename("Docs")
        draft.renameText = "Papers"
        #expect(!draft.takesFileKeys)
        await draft.prepareSave()?.value
        #expect(draft.packRequest?.files.contains { $0.path == "Papers/Deep/b.txt" } == true, "Pack takes the name being typed")
        draft.packRequest = nil
        #expect(draft.browsing.roots.map(\.id) == ["Papers", "Other", "ONE.txt", "two.txt"], "A new name keeps its place")
        draft.undoManager.undo()
        #expect(paths(draft).contains("Docs/Deep/b.txt"))
    }

    @Test func aSearchCanBeGroupedAndColumnsFollow() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        defer { draft.close() }
        draft.browsing.query = "a.txt"
        draft.selection = ["Docs/a.txt", "Other/a.txt"]
        draft.makeFolder(holding: draft.selection)
        #expect(!draft.browsing.isSearching && draft.selection == ["New Folder"] && draft.renamingPath == "New Folder")
        #expect(paths(draft).isSuperset(of: ["New Folder/a.txt", "New Folder/a 2.txt"]) && isWhole(draft))
        draft.commitRename()
        draft.browsing.viewMode = .columns
        draft.browsing.go(to: "Docs/Deep")
        draft.selection = ["Docs/Deep/b.txt"]
        draft.moveItems(["Docs/Deep/b.txt"], into: "Docs")
        #expect(draft.browsing.folder == "Docs" && draft.selection == ["Docs/b.txt"], "In columns the folder it went into becomes the last one")
        draft.undoManager.undo()
        #expect(draft.browsing.folder == "Docs/Deep" && draft.selection == ["Docs/Deep/b.txt"])
    }

    @Test func aDragMovesOnlyWhereItWouldDoSomething() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp), other = ArchiveDraft()
        defer { draft.close(); other.close(); DraftDrag.ended() }
        draft.selection = ["one.txt", "two.txt"]
        let token = DraftDrag.begin("one.txt", in: draft)
        #expect(!DraftDrag.wouldMove(in: draft, to: "") && DraftDrag.wouldMove(in: draft, to: "Docs/Deep"))
        #expect(!DraftDrag.wouldMove(in: other, to: "Docs"))
        #expect(!DraftDrag.drop("another drag", on: draft, into: "Docs") && !DraftDrag.drop(token, on: draft, into: ""))
        #expect(DraftDrag.drop(token, on: draft, into: "Docs/Deep"))
        #expect(paths(draft).isSuperset(of: ["Docs/Deep/one.txt", "Docs/Deep/two.txt"]))
        #expect(!DraftDrag.drop(token, on: draft, into: "Other"), "Once")
        // One that isn't selected goes alone.
        draft.selection = ["Docs"]
        let next = DraftDrag.begin("Other", in: draft)
        #expect(draft.selection == ["Other"] && !DraftDrag.wouldMove(in: draft, to: "Other"))
        #expect(DraftDrag.drop(next, on: draft, into: "Docs") && paths(draft).contains("Docs/Other/a.txt"))
    }

    @Test(.enabled(if: SevenZip.bundled() != nil), arguments: [PackFormat.zip, .sevenZip, .tarGz])
    func whatsPackedIsWhatWasArranged(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        defer { draft.close() }
        draft.makeFolder()
        draft.renameText = "Empty"
        draft.commitRename()
        draft.selection = ["one.txt", "Docs"]
        draft.makeFolder(holding: draft.selection)
        draft.renameText = "Group"
        draft.commitRename()
        draft.moveItems(["Group/Docs/Deep"], into: "Empty")
        draft.beginRename("two.txt")
        draft.renameText = "zwei.txt"
        draft.commitRename()
        // Cleared by macOS while the draft was open.
        for file in draft.files where file.isMade { try FileManager.default.removeItem(at: #require(file.source)) }
        await draft.prepareSave()?.value
        let request = try #require(draft.packRequest)
        #expect(Set(request.roots) == ["Empty", "Group", "Other", "zwei.txt"] && request.originalNames.isEmpty)
        #expect(request.origins.allSatisfy { $0.path.hasPrefix(temp.url.path) }, "Stow's own folders say nothing about where to save")
        #expect(Set(request.files.map(\.path)) == ["Empty", "Empty/Deep", "Empty/Deep/b.txt", "Group", "Group/one.txt", "Group/Docs", "Group/Docs/a.txt",
                                                   "Other", "Other/a.txt", "zwei.txt"])
        let output = temp.url.appending(path: "Out"), extracted = temp.url.appending(path: "Extracted")
        for folder in [output, extracted] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var options = PackOptions()
        options.format = format
        let report = Compatibility.report(for: request.files, options: options, password: "", overrides: [:])
        let create = CreateRequest(operationID: UUID().uuidString, archiveName: "Draft", format: format, level: .balanced,
                                   password: nil, volumeSize: nil, keepsMacMetadata: false, verify: true)
        let archive = try #require(await ArchiveCreation.run(report.items, totalBytes: report.totalBytes, attributes: false, request: create,
                                                             named: "Draft", in: output, onProgress: { _ in }).placed.first)
        _ = try await #require(SevenZip.bundled()).extract(archive, into: extracted) { _ in }
        func text(_ path: String) -> String? { try? String(contentsOf: extracted.appending(path: path), encoding: .utf8) }
        #expect(text("Empty/Deep/b.txt") == "Docs/Deep/b.txt" && text("Group/one.txt") == "one.txt" && text("Group/Docs/a.txt") == "Docs/a.txt"
                && text("zwei.txt") == "two.txt" && text("Other/a.txt") == "Other/a.txt")
        for path in ["Docs/a.txt", "Docs/Deep/b.txt", "Other/a.txt", "one.txt", "two.txt"] {
            #expect(try String(contentsOf: temp.url.appending(path: path), encoding: .utf8) == path, "The originals stay")
        }
    }
}

@MainActor
@Suite("Moving in an open archive", .serialized)
struct ArchiveMovingTests {
    private var base: ArchiveListing {
        ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "one.txt", isFolder: false, size: 1),
            ListedEntry(path: "__MACOSX/._one.txt", isFolder: false, size: 1),
            ListedEntry(path: "two.txt", isFolder: false, size: 1),
            ListedEntry(path: "Docs", isFolder: true, size: 0),
            ListedEntry(path: "Docs/a.txt", isFolder: false, size: 1),
            ListedEntry(path: "Docs/Deep/b.txt", isFolder: false, size: 1),
            ListedEntry(path: "Other/a.txt", isFolder: false, size: 1),
        ])
    }

    private func session(_ listing: ArchiveListing? = nil) -> (EditSession, UndoManager) {
        let session = EditSession(base: listing ?? base, url: nil, name: "Test.zip"), undo = UndoManager()
        undo.groupsByEvent = false
        session.undoManager = undo
        return (session, undo)
    }

    private func browser(_ listing: ArchiveListing? = nil) -> BrowserModel {
        BrowserModel(archive: Archive(listing: listing ?? base, url: URL(filePath: "/tmp/Moving-\(UUID().uuidString).zip")))
    }

    private func paths(_ session: EditSession) -> Set<String> { Set(session.pending.entries.map(\.path)) }
    private func paths(_ browser: BrowserModel) -> Set<String> { paths(browser.editSession) }

    @Test func aFolderForTheSelectionIsOneChangeWithItsName() throws {
        let (session, undo) = session(), before = session.pending.entries
        let made = try #require(session.makeFolder(in: "", holding: ["one.txt", "Docs", "Docs/a.txt"]))
        #expect(made == "New Folder" && session.operations.count == 1 && session.state(for: made) == "New")
        session.nameMadeFolder(made, to: "Group")
        #expect(session.operations.count == 1 && session.madeFolder == "Group")
        #expect(paths(session) == ["Group", "Group/one.txt", "__MACOSX/Group/._one.txt", "two.txt", "Group/Docs", "Group/Docs/a.txt",
                                   "Group/Docs/Deep/b.txt", "Other/a.txt"], "What macOS keeps beside a file goes along")
        #expect(session.state(for: "Group") == "New" && session.state(for: "Group/Docs/Deep/b.txt") == "Moved" && session.state(for: "two.txt") == nil)
        #expect(session.originalPath(for: "Group/Docs/a.txt") == "Docs/a.txt" && session.originalPath(for: "__MACOSX/Group/._one.txt") == "__MACOSX/._one.txt")
        #expect(EditSession.map(path: "Docs/Deep/b.txt", through: session.operations) == "Group/Docs/Deep/b.txt")
        undo.undo()
        #expect(session.pending.entries == before && !session.isEdited, "Undo takes back the name and the folder at once")
        undo.redo()
        #expect(paths(session).contains("Group/one.txt") && session.madeFolder == "Group")
        undo.undo()
        #expect(session.makeFolder(in: "", holding: ["__MACOSX/._one.txt", "one.txt"]) == "New Folder", "Selected with its file, it goes along once")
        #expect(paths(session).isSuperset(of: ["New Folder/one.txt", "__MACOSX/New Folder/._one.txt"]))
        undo.undo()
        _ = session.makeFolder(in: "", holding: ["one.txt", "Docs"])
        session.nameMadeFolder("New Folder", to: "Group")
        // Named again later, it's a step of its own.
        session.delete(["two.txt"])
        session.nameMadeFolder("Group", to: "Papers")
        #expect(session.operations.count == 3 && paths(session).contains("Papers/Docs/a.txt"))
        #expect(session.originalPath(for: "Papers/Docs/a.txt") == "Docs/a.txt" && session.source(for: "Papers") != nil)
    }

    @Test func movesAreRefusedWhereTheyCannotGo() throws {
        let (session, _) = session()
        #expect(session.movePlan(["Docs"], into: "Docs/Deep") == nil && session.message == "“Docs” can’t go into itself.")
        session.message = nil
        #expect(session.movePlan(["one.txt"], into: "") == nil && session.message == nil, "There already: nothing to do, and nothing to say")
        #expect(session.movePlan(["one.txt"], into: "two.txt") == nil && session.message != nil)
        session.message = nil
        #expect(session.movePlan(["one.txt"], into: "Gone") == nil && session.message != nil)
        #expect(!session.isEdited)
        // A folder with no entry of its own is one all the same.
        let plan = try #require(session.movePlan(["one.txt"], into: "Docs/Deep"))
        #expect(session.move(plan) && paths(session).isSuperset(of: ["Docs/Deep/one.txt", "__MACOSX/Docs/Deep/._one.txt"]))

        let unknown = ArchiveListing(type: "zip", entries: [
            ListedEntry(path: "caf\u{e9}/a.txt", isFolder: false, size: 1, rawPath: Data([0x63, 0x61, 0x66, 0x82, 0x2f, 0x61, 0x2e, 0x74, 0x78, 0x74])),
            ListedEntry(path: "b.txt", isFolder: false, size: 1), ListedEntry(path: "Docs", isFolder: true, size: 0)])
        let raw = self.session(unknown).0
        #expect(raw.movePlan(["caf\u{e9}"], into: "Docs") == nil && raw.message == EditSession.rawPathReason)
        raw.message = nil
        #expect(raw.movePlan(["b.txt"], into: "caf\u{e9}") == nil && raw.message == EditSession.rawPathReason, "It would be another folder")
        raw.message = nil
        #expect(raw.makeFolder(in: "", holding: ["caf\u{e9}/a.txt"]) == nil && raw.makeFolder(in: "caf\u{e9}") == nil && !raw.isEdited)
        #expect(raw.makeFolder(in: "", holding: ["b.txt"]) != nil)

        let readOnly = self.session(ArchiveListing(type: "Rar", entries: base.entries)).0
        #expect(readOnly.movePlan(["one.txt"], into: "Docs") == nil && readOnly.makeFolder(in: "") == nil && readOnly.showsReadOnly && !readOnly.isEdited)
    }

    @Test func takenNamesAreKeptOrReplaced() throws {
        for replacing in [false, true] {
            let (session, undo) = session(), before = session.pending.entries
            let plan = try #require(session.movePlan(["Docs/a.txt"], into: "Other"))
            #expect(plan.clashes.count == 1 && !session.replacesFolder(plan))
            #expect(session.move(plan, replacing: replacing) && session.operations.count == 1)
            #expect(paths(session).contains("Other/a 2.txt") == !replacing && !paths(session).contains("Docs/a.txt"))
            #expect(session.originalPath(for: replacing ? "Other/a.txt" : "Other/a 2.txt") == "Docs/a.txt")
            undo.undo()
            #expect(session.pending.entries == before)
        }
        let nested = ArchiveListing(type: "zip", entries: [ListedEntry(path: "Docs/Docs/a.txt", isFolder: false, size: 1), ListedEntry(path: "Docs/b.txt", isFolder: false, size: 1)])
        let (session, _) = session(nested), plan = try #require(session.movePlan(["Docs/Docs"], into: ""))
        #expect(!plan.canReplace && session.replacesFolder(plan) && !session.move(plan, replacing: true))
        #expect(session.move(plan) && paths(session) == ["Docs 2/a.txt", "Docs/b.txt"])
    }

    @Test func laterChangesFollowWhatMoved() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let added = temp.url.appending(path: "added.txt")
        try Data("added".utf8).write(to: added)
        let (session, undo) = session()
        session.rename("two.txt", to: "zwei.txt")
        #expect(session.add([added], into: "Docs"))
        #expect(session.move(try #require(session.movePlan(["Docs", "zwei.txt"], into: "Other"))))
        #expect(session.source(for: "Other/Docs/added.txt")?.lastPathComponent == "added.txt" && session.originalPath(for: "Other/zwei.txt") == "two.txt")
        #expect(session.source(for: "Other/a.txt") == nil && session.state(for: "Other/zwei.txt") == "Moved")
        session.replace("Other/zwei.txt", with: added)
        #expect(session.state(for: "Other/zwei.txt") == "Replaced")
        #expect(session.move(try #require(session.movePlan(["Other/Docs/added.txt"], into: ""))))
        #expect(session.source(for: "added.txt")?.lastPathComponent == "added.txt" && session.operations.count == 5)
        for _ in 0..<5 { undo.undo() }
        #expect(session.pending.entries == base.entries && !session.isEdited)
    }

    @Test func whatIsBackWhereItWasHasNotMoved() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let added = temp.url.appending(path: "added.txt")
        try Data("added".utf8).write(to: added)
        let (session, _) = session()
        #expect(session.add([added], into: ""))
        for path in ["two.txt", "added.txt"] {
            #expect(session.move(try #require(session.movePlan([path], into: "Docs"))) && session.state(for: "Docs/" + path) == "Moved")
            #expect(session.move(try #require(session.movePlan(["Docs/" + path], into: ""))))
        }
        #expect(session.state(for: "two.txt") == nil && session.state(for: "added.txt") == "New")
    }

    @Test func theWindowKeepsItsPlaceAndSelection() throws {
        let browser = browser()
        browser.selection = ["one.txt", "two.txt"]
        browser.makeFolder(holding: browser.selectedEntries)
        #expect(browser.renamingPath == "New Folder" && browser.renameText == "New Folder" && browser.selection == ["New Folder"])
        browser.renameText = "Numbers"
        browser.commitRename()
        #expect(browser.renamingPath == nil && browser.selection == ["Numbers"] && browser.editSession.operations.count == 1)
        browser.editingUndoManager.undo()
        #expect(browser.selection == ["one.txt", "two.txt"] && !browser.editSession.isEdited)
        browser.editingUndoManager.redo()
        #expect(browser.selection == ["Numbers"] && paths(browser).contains("Numbers/two.txt"))
        // Out of sight: the folder they went into.
        browser.selection = ["Numbers"]
        browser.moveItems(["Numbers"], into: "Docs")
        #expect(browser.selection == ["Docs"] && browser.folder == "")
        browser.makeFolder()
        browser.commitRename()
        browser.moveItems(["New Folder"], into: "Docs/Numbers")
        #expect(browser.selection == ["Docs"] && paths(browser).contains("Docs/Numbers/New Folder"), "Or the nearest in sight that holds it")
        browser.editingUndoManager.undo()
        browser.editingUndoManager.undo()
        browser.navigate(to: "Docs/Numbers")
        browser.editingUndoManager.undo()
        #expect(browser.folder == "Numbers", "Where you are goes along")
        browser.editingUndoManager.redo()
        #expect(browser.folder == "Docs/Numbers")
        browser.makeFolder()
        #expect(browser.renamingPath == "Docs/Numbers/New Folder")
        browser.renamingPath = nil
        #expect(paths(browser).contains("Docs/Numbers/New Folder"), "Esc keeps the name it has")
        browser.beginRename(try #require(browser.archive.entry(at: "Docs/Numbers/New Folder")))
        browser.renameText = "Later"
        browser.commitRename()
        #expect(paths(browser).contains("Docs/Numbers/Later") && browser.editSession.operations.count == 4, "By then it's a rename")
    }

    @Test func aSearchCanBeGroupedAndColumnsFollow() {
        let browser = browser()
        browser.query = "a.txt"
        browser.selection = ["Docs/a.txt", "Other/a.txt"]
        browser.makeFolder(holding: browser.selectedEntries)
        #expect(paths(browser).isSuperset(of: ["New Folder", "New Folder/a.txt", "New Folder/a 2.txt"]))
        #expect(!browser.isSearching && browser.folder == "" && browser.selection == ["New Folder"] && browser.renamingPath == "New Folder")
        browser.commitRename()
        browser.viewMode = .columns
        browser.navigate(to: "Docs/Deep")
        browser.selection = ["Docs/Deep/b.txt"]
        browser.moveItems(["Docs/Deep/b.txt"], into: "Docs")
        #expect(browser.folder == "Docs" && browser.selection == ["Docs/b.txt"])
        browser.editingUndoManager.undo()
        #expect(browser.folder == "Docs/Deep" && browser.selection == ["Docs/Deep/b.txt"])
    }

    @Test(arguments: [0, 1, 2])
    func takenNamesAreAskedAbout(choice: Int) async {
        let browser = browser()
        let before = paths(browser)
        var asked: Prompt?
        await browser.moveItems(["Docs/a.txt"], into: "Other") { prompt, _ in asked = prompt; return .init(choice: choice, suppress: false) }?.value
        #expect(asked?.title == "“a.txt” is already in “Other”." && asked?.choices.map(\.title) == ["Cancel", "Replace", "Keep Both"])
        #expect(browser.editSession.isEdited == (choice > 0) && !browser.resolvingImport)
        switch choice {
        case 0: #expect(paths(browser) == before)
        case 1: #expect(paths(browser) == before.subtracting(["Docs/a.txt"]))
        default: #expect(paths(browser) == before.subtracting(["Docs/a.txt"]).union(["Other/a 2.txt"]))
        }
        // One that changed while the question was up is left alone.
        let operations = browser.editSession.operations.count
        await browser.moveItems(["Docs/Deep/b.txt"], into: "Other")?.value
        await browser.moveItems(["Other/b.txt"], into: "Docs")?.value
        #expect(browser.editSession.operations.count == operations + 2)
    }

    @Test func itsOwnItemsMoveByDragAndAnotherArchivesAreCopied() throws {
        let source = browser(), other = browser(), readOnly = browser(ArchiveListing(type: "Rar", entries: base.entries))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally(); ArchiveTransfer.finish(nil) }
        func drag(_ paths: [String], from browser: BrowserModel) throws -> String {
            let entries = try paths.map { try #require(browser.archive.entry(at: $0)) }, token = UUID().uuidString
            ArchiveTransfer.register(token: token, source: browser, entries: entries)
            pasteboard.clearContents()
            #expect(pasteboard.writeObjects(entries.map { browser.dragOut.promise(for: $0, token: token) }))
            ArchiveTransfer.began(token: token, on: pasteboard)
            return token
        }
        var token = try drag(["one.txt", "Docs"], from: source)
        #expect(source.isDraggingOwnItems && !other.isDraggingOwnItems)
        #expect(source.acceptsDrop(from: pasteboard, into: "Other") && !source.acceptsDrop(from: pasteboard, into: "") && !source.acceptsDrop(into: "Docs/Deep"))
        #expect(other.acceptsDrop(from: pasteboard, into: "Docs/Deep"))
        #expect(source.acceptDrop(from: pasteboard, into: "Other"))
        #expect(paths(source).isSuperset(of: ["Other/one.txt", "Other/Docs/a.txt"]) && source.editSession.operations.count == 1)
        #expect(source.selection == ["Other"])
        #expect(!source.acceptDrop(from: pasteboard, into: "") && source.editSession.operations.count == 1, "Once")
        ArchiveTransfer.finish(token)
        token = try drag(["one.txt"], from: readOnly)
        #expect(!readOnly.acceptsDrop(from: pasteboard, into: "Docs"), "Nothing lights up in an archive that can only be read")
        #expect(other.acceptsDrop(from: pasteboard, into: "Docs"))
        ArchiveTransfer.finish(token)
    }

    @Test(.enabled(if: SevenZip.bundled() != nil), arguments: [PackFormat.zip, .sevenZip, .tar])
    func aSavedArchiveHoldsWhatWasArranged(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = temp.url.appending(path: "Source"), output = temp.url.appending(path: "Output"), work = temp.url.appending(path: "Work")
        let files = ["one.txt", "zwei \u{e9}\u{4e2d}.txt", "Docs/a.txt", "Docs/Deep/b.txt", "Other/a.txt"]
        for folder in [output, work, source.appending(path: "Docs/Deep"), source.appending(path: "Other"), source.appending(path: "Void")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for path in files { try Data(path.utf8).write(to: source.appending(path: path)) }
        let sevenZip = try #require(SevenZip.bundled())
        _ = try await sevenZip.create(CreateRequest(operationID: UUID().uuidString, archiveName: "sample", format: format, password: nil, verify: true),
                                      from: source, into: output, work: work) { _ in }
        let archive = output.appending(path: "sample." + format.fileExtension)
        let session = EditSession(base: try await ArchiveEngine.shared.list(archive), url: archive), undo = UndoManager()
        undo.groupsByEvent = false
        session.undoManager = undo
        let empty = try #require(session.makeFolder(in: "Docs"))
        session.nameMadeFolder(empty, to: "Empty")
        let group = try #require(session.makeFolder(in: "", holding: ["one.txt", "zwei \u{e9}\u{4e2d}.txt"]))
        session.nameMadeFolder(group, to: "Group")
        #expect(session.move(try #require(session.movePlan(["Docs/Deep", "Docs/a.txt", "Void"], into: "Group"))))
        #expect(session.move(try #require(session.movePlan(["Group/a.txt"], into: "Other")), replacing: true))
        #expect(session.move(try #require(session.movePlan(["Group/Deep/b.txt"], into: ""))))
        let planned = Set(session.pending.entries.map(\.path))
        #expect(await session.save(password: nil), "\(session.message ?? "")")
        let saved = try await ArchiveEngine.shared.list(archive)
        #expect(Set(saved.entries.map(\.path)).union(["Other", "Docs", "Group/Deep"]) == planned.union(["Other", "Docs", "Group/Deep"]))
        for folder in ["Docs/Empty", "Group", "Group/Void"] { #expect(saved.entries.contains { $0.path == folder && $0.isFolder }, "\(folder)") }
        let extracted = temp.url.appending(path: "Extracted")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        _ = try await sevenZip.extract(archive, into: extracted) { _ in }
        for (path, was) in ["Group/one.txt": "one.txt", "Group/zwei \u{e9}\u{4e2d}.txt": "zwei \u{e9}\u{4e2d}.txt", "Other/a.txt": "Docs/a.txt", "b.txt": "Docs/Deep/b.txt"] {
            #expect(try String(contentsOf: extracted.appending(path: path), encoding: .utf8) == was, "\(path)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: extracted.appending(path: "Docs/Empty").path).isEmpty)
        for gone in ["one.txt", "Docs/a.txt", "Docs/Deep/b.txt", "Void", "Group/a.txt"] {
            #expect(!FileManager.default.fileExists(atPath: extracted.appending(path: gone).path), "\(gone)")
        }
    }

    @Test(.enabled(if: SevenZip.bundled() != nil))
    func aSaveThatFailsLeavesTheArrangementAndTheArchive() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let source = temp.url.appending(path: "Source"), output = temp.url.appending(path: "Output"), work = temp.url.appending(path: "Work")
        for folder in [source, output, work] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("one".utf8).write(to: source.appending(path: "one.txt"))
        _ = try await #require(SevenZip.bundled()).create(CreateRequest(operationID: UUID().uuidString, archiveName: "sample", format: .zip, password: nil, verify: true),
                                                          from: source, into: output, work: work) { _ in }
        let archive = output.appending(path: "sample.zip"), session = EditSession(base: try await ArchiveEngine.shared.list(archive), url: archive)
        let undo = UndoManager()
        undo.groupsByEvent = false
        session.undoManager = undo
        #expect(session.makeFolder(in: "", holding: ["one.txt"]) != nil)
        // Someone else wrote the archive meanwhile.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: archive.path)
        let bytes = try Data(contentsOf: archive)
        #expect(await !session.save(password: nil))
        #expect(try Data(contentsOf: archive) == bytes && session.isEdited && paths(session).contains("New Folder/one.txt") && undo.canUndo)
        undo.undo()
        #expect(paths(session) == ["one.txt"])
    }
}

@MainActor
@Suite("Moving in the windows", .serialized)
struct MovingWindowTests {
    private func draft(in temp: TemporaryFolder) async throws -> ArchiveDraft {
        for path in ["Docs/a.txt", "one.txt", "two.txt"] {
            let url = temp.url.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
        }
        let draft = ArchiveDraft()
        await draft.add(["Docs", "one.txt", "two.txt"].map { temp.url.appending(path: $0) })
        return draft
    }

    @Test(arguments: [BrowserModel.ViewMode.list, .grid, .columns])
    func aNewFolderIsNamedInPlace(mode: BrowserModel.ViewMode) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        draft.browsing.viewMode = mode
        let window = TestWindow(ArchiveDraftView(draft: draft).environment(AppState()), size: CGSize(width: 1000, height: 640))
        defer { window.close(); draft.close() }
        try await window.settle()
        try await window.wait("the files have the keyboard") { window.isHeld && !window.isEditingText }
        draft.selection = ["one.txt", "two.txt"]
        draft.makeFolder(holding: draft.selection)
        try await window.wait("its name is being edited") { window.editor?.string == "New Folder" && window.editor?.selectedRange().length == 10 }
        for letter in "Set" { try await window.press(.character(letter)) }
        #expect(draft.renamingPath == "New Folder" && window.editor?.string == "Set", "The files don't take what's typed")
        // A name that's taken keeps its field.
        window.editor?.string = "Docs"
        window.editor?.didChangeText()
        try await window.press(.enter)
        #expect(draft.renamingPath == "New Folder" && draft.problem != nil)
        window.editor?.string = "Set"
        window.editor?.didChangeText()
        try await window.press(.enter)
        #expect(draft.renamingPath == nil && draft.browsing.nodes["Set/one.txt"] != nil && draft.selection == ["Set"])
        try await window.wait("the files have the keyboard again") { window.isHeld && !window.isEditingText }
        // Esc keeps the name it had, and doesn't clear the selection.
        draft.beginRename("Set")
        try await window.wait("its name is being edited") { window.editor?.string == "Set" }
        window.editor?.string = "Other"
        window.editor?.didChangeText()
        try await window.press(.escape)
        #expect(draft.renamingPath == nil && draft.browsing.nodes["Set"] != nil && draft.selection == ["Set"])
        // The keyboard going elsewhere takes the name.
        draft.beginRename("Set")
        try await window.wait("its name is being edited") { window.editor?.string == "Set" }
        window.editor?.string = "Left"
        window.editor?.didChangeText()
        window.makeFirstResponder(window.root)
        try await window.wait("the name is taken") { draft.renamingPath == nil && draft.browsing.nodes["Left/two.txt"] != nil }
    }

    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        var draggingLocation = NSPoint.zero
        init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    /// Behind the scroll view, neither a click nor a right-click there came to anything. Made-up clicks don't reach
    /// SwiftUI's gestures, so this asks for the menu, which is on the same surface.
    @Test(arguments: [BrowserModel.ViewMode.grid, .columns], [true, false])
    func emptySpaceHasItsMenu(mode: BrowserModel.ViewMode, isNew: Bool) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp), app = AppState()
        defer { draft.close() }
        draft.browsing.viewMode = mode
        let url = temp.url.appending(path: "Open.zip")
        try ZipFixture(entries: [.file("Docs/a.txt", "a"), .file("one.txt", "b")]).write(to: url)
        let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url), url: url))
        defer { model.isClosed = true }
        model.viewMode = mode
        let window = isNew ? TestWindow(ArchiveDraftView(draft: draft).environment(app), size: CGSize(width: 1120, height: 700))
            : TestWindow(BrowserView(model: model).environment(app), size: CGSize(width: 1120, height: 700))
        defer { window.close() }
        try await window.wait("the files have the keyboard") { window.isHeld && !window.isEditingText }
        let titles = window.menu(at: NSPoint(x: 120, y: 220))?.items.map(\.title) ?? []
        #expect(titles.contains("New Folder") && titles.contains("Add Files…") && !titles.contains("Rename"), "\(titles)")
    }

    @Test func theListsRowsMoveIntoAFolderAndFilesJoinTheOneTheyreDroppedOn() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let draft = try await draft(in: temp)
        draft.browsing.viewMode = .list
        let window = TestWindow(ArchiveDraftView(draft: draft).environment(AppState()), size: CGSize(width: 1000, height: 640))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { window.close(); draft.close(); DraftDrag.ended(); pasteboard.releaseGlobally() }
        try await window.wait("the list drags") { window.descendant(NSOutlineView.self)?.dataSource is DraftTableDrags }
        let table = try #require(window.descendant(NSOutlineView.self)), source = try #require(table.dataSource as? DraftTableDrags)
        try await window.wait("the rows are there") { table.numberOfRows == 3 }
        func row(_ path: String) throws -> Int { try #require(draft.browsing.visible.firstIndex { $0.id == path }) }
        func over(_ row: Int?, _ drag: Drag) -> Drag {
            let rect = row.map(table.rect(ofRow:)) ?? NSRect(x: 10, y: table.bounds.maxY + 200, width: 10, height: 10)
            drag.draggingLocation = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            return drag
        }
        let one = try row("one.txt"), rect = table.rect(ofRow: one), item = try #require(table.item(atRow: one))
        #expect(table.canDragRows(with: [one], at: NSPoint(x: rect.midX, y: rect.midY)))
        let writer = try #require(source.outlineView(table, pasteboardWriterForItem: item) as? NSPasteboardItem)
        #expect(table.draggingSession(NSDraggingSession(), sourceOperationMaskFor: .outsideApplication) == [], "Finder made a file called data of it")
        #expect(table.draggingSession(NSDraggingSession(), sourceOperationMaskFor: .withinApplication).contains(.move))
        pasteboard.clearContents()
        pasteboard.writeObjects([writer])
        DraftDrag.begin(["one.txt"], of: draft, token: try #require(writer.string(forType: DraftTableDrags.type)))
        let own = Drag(pasteboard)
        #expect(source.outlineView(table, validateDrop: over(try row("two.txt"), own), proposedItem: nil, proposedChildIndex: -1) == [], "It's there already")
        #expect(source.outlineView(table, validateDrop: over(try row("Docs"), own), proposedItem: nil, proposedChildIndex: -1) == .move)
        #expect(source.outlineView(table, acceptDrop: own, item: table.item(atRow: try row("Docs")), childIndex: -1))
        #expect(draft.browsing.nodes["Docs/one.txt"] != nil && draft.selection == ["Docs"])

        let more = temp.url.appending(path: "more.txt")
        try Data("more".utf8).write(to: more)
        pasteboard.clearContents()
        pasteboard.writeObjects([more as NSURL])
        try await window.wait("the rows are there") { table.numberOfRows == 2 }
        let files = Drag(pasteboard)
        #expect(source.outlineView(table, validateDrop: over(nil, files), proposedItem: nil, proposedChildIndex: -1) == .copy)
        #expect(source.outlineView(table, validateDrop: over(try row("Docs"), files), proposedItem: nil, proposedChildIndex: -1) == .copy)
        #expect(source.outlineView(table, acceptDrop: files, item: table.item(atRow: try row("Docs")), childIndex: -1))
        try await window.wait("they're added") { draft.browsing.nodes["Docs/more.txt"] != nil }
        #expect(draft.browsing.folder == "Docs", "They're seen arriving")
        draft.beginRename("Docs/a.txt")
        try await window.wait("its rows are there") { table.numberOfRows == 3 }
        let first = try #require(table.item(atRow: 0))
        #expect(source.outlineView(table, pasteboardWriterForItem: first) == nil, "A name that's edited isn't dragged")
    }

    @Test func aFolderIsChosenFromTheKeyboard() async throws {
        var chosen: [String] = [], cancelled = 0
        let request = MoveRequest(items: ["one.txt"], archiveName: "Test.zip", folders: ["Docs", "Docs/Deep", "Other"]) { _ in }
        let window = TestWindow(MoveSheet(request: request, choose: { chosen.append($0) }, cancel: { cancelled += 1 }), size: CGSize(width: 460, height: 420))
        defer { window.close() }
        try await window.orderIn()
        try await window.wait("the field has the keyboard") { window.isEditingText }
        try window.pressDefaultButton()
        #expect(chosen == ["Docs"], "The first folder it isn't in")
        try await window.press(.down)
        try window.pressDefaultButton()
        try await window.press(.down)
        try await window.press(.down)
        try window.pressDefaultButton()
        try await window.press(.up)
        try window.pressDefaultButton()
        #expect(chosen == ["Docs", "Docs/Deep", "Other", "Docs/Deep"])
        for letter in "oth" { try await window.press(.character(letter)) }
        try window.pressDefaultButton()
        #expect(chosen.last == "Other")
        try window.cancel()
        #expect(cancelled == 1)
    }
}
