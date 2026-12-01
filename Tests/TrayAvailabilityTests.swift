import Foundation
import Testing
@testable import Stow

/// Tray rows follow their files by identity, say when one can't be used, and stop actions before
/// they meet a missing file (#393).
@Suite("Tray availability")
struct TrayAvailabilityTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "TrayAvailability-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private func found(_ outcome: TrayLocator.Outcome) -> TrayLocator.Found? {
        if case .available(let found) = outcome { found } else { nil }
    }

    // MARK: Locating

    @Test func aFileWhereItWasIsAvailable() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Report.txt")
        try write("original", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        let result = try #require(found(TrayLocator.locate(file, identity: identity)))
        #expect(result.url.lastPathComponent == "Report.txt")
        #expect(result.size == 8 && !result.isFolder)
        #expect(result.identity.map(identity.isSame) == true)
    }

    @Test func aRenamedFileKeepsItsRowUnderTheNewName() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Report.txt")
        try write("original", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        try FileManager.default.moveItem(at: file, to: root.appending(path: "Report final.txt"))
        let result = try #require(found(TrayLocator.locate(file, identity: identity)))
        #expect(result.url.lastPathComponent == "Report final.txt")
        #expect(result.size == 8)
    }

    /// The #393 baseline defect: a row kept its old name and size while Quick Look showed another
    /// file saved under that name.
    @Test func anotherFileUnderTheOldNameIsNotTakenForTheOriginal() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Doomed.txt")
        try write("26 bytes of the real file.", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        try FileManager.default.moveItem(at: file, to: root.appending(path: "Kept.txt"))
        try write("other\n", to: file)
        let result = try #require(found(TrayLocator.locate(file, identity: identity)))
        #expect(result.url.lastPathComponent == "Kept.txt", "the row follows the file it was given")
        #expect(result.size == 26)
    }

    /// Apps save by writing a new file and swapping it in; the row stays on the document.
    @Test func aFileSavedInPlaceStaysOnItsRow() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Notes.txt")
        try write("v1", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        try Data("version two".utf8).write(to: file, options: .atomic)
        let current = try #require(TrayFileIdentity(of: file))
        #expect(!current.isSame(as: identity), "an atomic save gives the name a new file")
        let result = try #require(found(TrayLocator.locate(file, identity: identity)))
        #expect(result.url.lastPathComponent == "Notes.txt" && result.size == 11)
        #expect(result.identity.map(current.isSame) == true, "the row now follows the saved file")
    }

    @Test func aDeletedFileIsMissing() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Gone.txt")
        try write("x", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        try FileManager.default.removeItem(at: file)
        #expect(TrayLocator.locate(file, identity: identity) == .unavailable(.missing, at: nil))
        #expect(TrayLocator.locate(file, identity: nil) == .unavailable(.missing, at: nil), "path-only rows too")
    }

    @Test func aFileMovedToTheTrashSaysSo() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appending(path: ".Trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        let file = root.appending(path: "Draft.txt")
        try write("x", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        try FileManager.default.moveItem(at: file, to: trash.appending(path: "Draft.txt"))
        guard case .unavailable(.inTrash, let place) = TrayLocator.locate(file, identity: identity) else {
            Issue.record("expected In the Trash")
            return
        }
        #expect(place?.deletingLastPathComponent().lastPathComponent == ".Trash")
    }

    @Test func aFileOnADiskThatIsNotConnectedNamesTheDisk() {
        let identity = TrayFileIdentity(inode: 42, volumeUUID: UUID().uuidString,
                                        mountPoint: "/Volumes/Stow Test \(UUID().uuidString)", fileSystem: [1, 2],
                                        volumeName: "Backup")
        let outcome = TrayLocator.locate(URL(filePath: identity.mountPoint + "/Report.pdf"), identity: identity)
        #expect(outcome == .unavailable(.offline("Backup"), at: nil))
        #expect(TrayAvailability.offline("Backup").brief == String(localized: "“Backup” isn’t connected"))
    }

    @Test func aFileStowMayNotReadSaysSo() throws {
        let root = try folder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appending(path: "Locked.txt").path)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appending(path: "Locked.txt")
        try write("secret", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        guard access(file.path, R_OK) != 0 else { return } // running as root: nothing to see
        guard case .unavailable(.noAccess, let place) = TrayLocator.locate(file, identity: identity) else {
            Issue.record("expected no access")
            return
        }
        #expect(place?.lastPathComponent == "Locked.txt", "Locate starts where the file is")
    }

    /// Volumes that can't look a file up by number (some network and FAT volumes) go by path.
    @Test func withoutALookupThePathDecides() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Shared.txt")
        try write("one", to: file)
        let identity = try #require(TrayFileIdentity(of: file))
        let unknown: (TrayFileIdentity) -> TrayLocator.Lookup? = { _ in .unknown }
        #expect(found(TrayLocator.locate(file, identity: identity, lookup: unknown))?.identity.map(identity.isSame) == true)
        try FileManager.default.removeItem(at: file)
        #expect(TrayLocator.locate(file, identity: identity, lookup: unknown) == .unavailable(.missing, at: nil))
    }

    // MARK: The Tray

    @Test @MainActor func checkingFollowsARenameAndMarksADeletion() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "a.txt"), b = root.appending(path: "b.txt")
        try write("aaa", to: a)
        try write("b", to: b)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([a, b])
        let ids = tray.items.map(\.id)
        try FileManager.default.moveItem(at: a, to: root.appending(path: "a renamed.txt"))
        try FileManager.default.removeItem(at: b)
        await tray.refreshAvailability()
        #expect(tray.items.map(\.id) == ids, "rows keep their places")
        #expect(tray.items[0].name == "a renamed.txt" && tray.items[0].isAvailable)
        #expect(tray.items[1].name == "b.txt" && tray.items[1].availability == .missing)
        #expect(tray.targetURLs.map(\.lastPathComponent) == ["a renamed.txt"], "only usable files are acted on")
    }

    @Test @MainActor func packStopsOnAMissingFileAndOffersTheOthers() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["Keep.txt", "Doomed.txt", "Also.txt"].map { root.appending(path: $0) }
        for file in files { try write(file.lastPathComponent, to: file) }
        let tray = TrayController(monitorsSystemEvents: false)
        var packed: [[URL]] = []
        tray.startPack = { urls, _ in packed.append(urls) }
        tray.add(files)
        try FileManager.default.removeItem(at: files[1])

        tray.pack()
        #expect(packed.isEmpty, "Pack doesn't open the sheet with a file that's gone")
        #expect(tray.notice?.action == .pack)
        #expect(tray.noticeRows.unavailable.map(\.name) == ["Doomed.txt"] && tray.noticeRows.usable == 2)
        #expect(TrayUnavailableNotice.title(for: tray.noticeRows.unavailable) == String(localized: "“Doomed.txt” isn’t available"))
        #expect(tray.items[1].availability == .missing, "the row says so too")

        tray.continueWithoutUnavailable()
        #expect(tray.notice == nil)
        #expect(packed == [[files[0], files[2]]])
        #expect(tray.items.count == 3, "the missing row stays until people remove it")
    }

    @Test @MainActor func removeTakesOnlyTheUnavailableRowsAndCanBeUndone() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let keep = root.appending(path: "Keep.txt"), gone = root.appending(path: "Gone.txt")
        try write("k", to: keep)
        try write("g", to: gone)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.startPack = { _, _ in Issue.record("nothing should be packed") }
        tray.add([keep, gone])
        try FileManager.default.removeItem(at: gone)
        tray.pack()
        tray.removeUnavailable()
        #expect(tray.notice == nil)
        #expect(tray.items.map(\.name) == ["Keep.txt"])
        tray.undoManager.undo()
        #expect(tray.items.map(\.name) == ["Keep.txt", "Gone.txt"])
    }

    @Test @MainActor func everythingMissingAsksWithoutAWayOn() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = root.appending(path: "Gone.txt")
        try write("g", to: gone)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.startPack = { _, _ in Issue.record("nothing should be packed") }
        tray.add([gone])
        try FileManager.default.removeItem(at: gone)
        tray.pack()
        #expect(tray.notice != nil && tray.noticeRows.usable == 0)
        tray.continueWithoutUnavailable()
        #expect(tray.notice != nil, "there is nothing to go on with")
        let row = try #require(tray.items.first)
        #expect(tray.locatable(row) == row, "one missing file can be located")
    }

    /// Opening a missing row used to only select it, silently.
    @Test @MainActor func openingAMissingRowSaysWhy() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = root.appending(path: "Gone.txt")
        try write("g", to: gone)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([gone])
        try FileManager.default.removeItem(at: gone)
        tray.open(tray.items[0])
        #expect(tray.notice?.action == nil)
        #expect(tray.noticeRows.unavailable.map(\.name) == ["Gone.txt"])
        tray.dismissNotice()
        #expect(tray.notice == nil)
    }

    @Test @MainActor func locatingKeepsTheRowsPlaceAndSelection() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "First.txt"), gone = root.appending(path: "Gone.txt")
        let elsewhere = root.appending(path: "Found Again.txt")
        try write("1", to: first)
        try write("g", to: gone)
        try write("found", to: elsewhere)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([gone, first])
        let id = tray.items[0].id
        tray.selection = [id]
        try FileManager.default.removeItem(at: gone)
        tray.open(tray.items[0])
        #expect(tray.notice != nil)
        tray.relink(id, to: elsewhere)
        #expect(tray.notice == nil, "nothing left to ask about")
        #expect(tray.items.map(\.id).first == id && tray.items[0].name == "Found Again.txt")
        #expect(tray.items[0].isAvailable && tray.items[0].size == 5)
        #expect(tray.selection == [id])
    }

    @Test @MainActor func locatingAFileAlreadyOnTheTrayKeepsThatRow() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "First.txt"), gone = root.appending(path: "Gone.txt")
        try write("1", to: first)
        try write("g", to: gone)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([first, gone])
        try FileManager.default.removeItem(at: gone)
        tray.relink(tray.items[1].id, to: first)
        #expect(tray.items.map(\.name) == ["First.txt"])
    }

    @Test @MainActor func droppingARenamedFileAgainUpdatesItsRow() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Draft.txt"), renamed = root.appending(path: "Final.txt")
        try write("text", to: file)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([file])
        let id = tray.items[0].id
        try FileManager.default.moveItem(at: file, to: renamed)
        tray.add([renamed])
        #expect(tray.items.count == 1, "the same file, not a second row")
        #expect(tray.items[0].id == id && tray.items[0].url == renamed && tray.items[0].name == "Final.txt")
        #expect(tray.arrived == [id], "pointed out as already on the Tray")
    }

    @Test @MainActor func quickActionsLeaveOutMissingFilesQuietly() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let keep = root.appending(path: "Keep.txt"), gone = root.appending(path: "Gone.txt")
        try write("k", to: keep)
        try write("g", to: gone)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([keep, gone])
        try FileManager.default.removeItem(at: gone)
        tray.revalidate(tray.items)
        #expect(tray.targetURLs == [keep])
        tray.selection = [tray.items[1].id]
        #expect(tray.targetURLs.isEmpty)
        #expect(tray.temporaryResultToSave == nil)
    }

    @Test @MainActor func aFolderGoneWhileBrowsedReturnsToTheTop() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        try write("p", to: photos.appending(path: "p.jpg"))
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([photos])
        tray.open(tray.items[0])
        #expect(tray.folderTitle == "Photos")
        try FileManager.default.removeItem(at: photos)
        await tray.refreshAvailability()
        #expect(tray.folderTitle == nil)
        #expect(tray.items[0].availability == .missing)
    }

    // MARK: Words

    @Test func noticeWordsFollowTheReason() {
        func rows(_ states: [TrayAvailability]) -> [TrayItem] {
            states.enumerated().map { TrayItem(name: "File \($0.offset).txt", size: 1, availability: $0.element) }
        }
        #expect(TrayUnavailableNotice.title(for: rows([.missing, .missing])) == String(localized: "\(2) items aren’t available"))
        #expect(TrayUnavailableNotice.detail(for: rows([.missing]))
                == String(localized: "It was deleted, or moved somewhere Stow can’t follow."))
        #expect(TrayUnavailableNotice.detail(for: rows([.offline("Backup"), .offline("Backup")]))
                == String(localized: "They’re on “\("Backup")”, which isn’t connected."))
        #expect(TrayUnavailableNotice.detail(for: rows([.offline("A"), .offline("B")]))
                == String(localized: "The disks they’re on aren’t connected."))
        #expect(TrayUnavailableNotice.detail(for: rows([.missing, .inTrash]))
                == String(localized: "Some were deleted or moved, and some can’t be reached right now."))
        #expect(TrayUnavailableNotice.continueTitle(.pack) == String(localized: "Pack the Rest…"))
    }

    // MARK: Pack meeting a missing file late

    @Test func aPackWhoseFileWentAwayOffersNoTryAgain() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = root.appending(path: "Keep.txt")
        try write("k", to: kept)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        let error = CocoaError(.fileReadNoSuchFile)
        let failure = Failure.packing(error, name: "Tray.zip", destination: root,
                                      sources: [kept, photos.appending(path: "2026/a.jpg"), photos.appending(path: "2026/b.jpg")])
        #expect(failure.kind == .sourceMissing)
        #expect(failure.title == String(localized: "“\("Photos")” is no longer there"), "the outermost thing that's gone")
        #expect(failure.action == nil, "packing the same list again can't succeed")
        #expect(failure.code.description == "PCK-103")

        let ordinary = Failure.packing(error, name: "Tray.zip", destination: root, sources: [kept])
        #expect(ordinary.kind != .sourceMissing && ordinary.action == .tryAgain)
        let cancelled = Failure.packing(EngineError(.cancelled), name: "Tray.zip", destination: root, sources: [photos])
        #expect(cancelled.kind != .sourceMissing)
    }
}
