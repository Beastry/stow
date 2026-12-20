import AppKit
import Darwin
import Foundation
import Testing
@testable import Stow

/// The Tray kept across a quit that Stow makes to relaunch itself: a language restart or
/// Install and Relaunch (#437, #440).
@MainActor
@Suite("Tray relaunch checkpoint", .serialized)
struct TrayRelaunchCheckpointTests {
    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "TrayRelaunch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private func defaultsSuite() throws -> (UserDefaults, String) {
        let name = "TrayRelaunchCheckpointTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        return (store, name)
    }

    /// An enabled Tray without a menu-bar icon, so tests add nothing to the menu bar.
    private func enabledTray(in store: UserDefaults) -> TrayController {
        store.set(true, forKey: SettingsKeys.trayEnabled)
        store.set(false, forKey: SettingsKeys.trayMenuBarIcon)
        store.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        store.set(false, forKey: SettingsKeys.trayPinned)
        let tray = TrayController(settings: store, monitorsSystemEvents: false)
        tray.applySettings()
        return tray
    }

    private func sampleSnapshot(_ name: String = "Notes.txt") -> TrayHandoffSnapshot {
        let id = UUID()
        return TrayHandoffSnapshot(
            rows: [TrayHandoffRow(id: id, name: name, size: 5, isFolder: false, path: "/tmp/\(name)",
                                  identity: nil, availability: .missing, transferBookmark: nil,
                                  hostBookmark: Data("bookmark".utf8), selected: true)],
            anchorID: id,
            placement: CGRect(x: -900, y: 100, width: 320, height: 400),
            isPinned: true
        )
    }

    @Test func checkpointIsPrivateTakenOnceAndOnlySoonAfterItWasWritten() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Application Support", directoryHint: .isDirectory)
        let url = folder.appending(path: "Tray Relaunch.json")
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let snapshot = sampleSnapshot()

        // Written into a folder that doesn't exist yet, readable only by Stow, nothing left beside it.
        try TrayRelaunchCheckpoint.save(snapshot, to: url, now: now)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Tray Relaunch.json"])

        // Taken once.
        #expect(TrayRelaunchCheckpoint.take(from: url, now: now.addingTimeInterval(5)) == snapshot)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(TrayRelaunchCheckpoint.take(from: url, now: now.addingTimeInterval(6)) == nil)

        // A later save replaces an earlier one.
        try TrayRelaunchCheckpoint.save(sampleSnapshot("Old.txt"), to: url, now: now)
        try TrayRelaunchCheckpoint.save(snapshot, to: url, now: now)
        #expect(TrayRelaunchCheckpoint.take(from: url, now: now) == snapshot)

        // A clock set back a little still counts.
        try TrayRelaunchCheckpoint.save(snapshot, to: url, now: now)
        #expect(TrayRelaunchCheckpoint.take(from: url, now: now.addingTimeInterval(-30)) == snapshot)

        // Too old, or from the future: ignored, and deleted all the same.
        for later in [TrayRelaunchCheckpoint.lifetime, TrayRelaunchCheckpoint.lifetime * 100, -120] {
            try TrayRelaunchCheckpoint.save(snapshot, to: url, now: now)
            #expect(TrayRelaunchCheckpoint.take(from: url, now: now.addingTimeInterval(later)) == nil)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }

        // Unreadable, or from a version this Stow doesn't know.
        try write("not json", to: url)
        #expect(TrayRelaunchCheckpoint.take(from: url, now: now) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let future = TrayRelaunchCheckpoint.Saved(version: TrayRelaunchCheckpoint.currentVersion + 1, saved: now, snapshot: snapshot)
        try JSONEncoder().encode(future).write(to: url)
        #expect(TrayRelaunchCheckpoint.take(from: url, now: now) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func relaunchKeepsRowsOrderSelectionAnchorPlacementPinAndBookmarks() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store1, suite1) = try defaultsSuite()
        let (store2, suite2) = try defaultsSuite()
        defer {
            store1.removePersistentDomain(forName: suite1)
            store2.removePersistentDomain(forName: suite2)
        }
        let checkpoint = root.appending(path: "Tray Relaunch.json")
        let file1 = root.appending(path: "First.txt")
        let file2 = root.appending(path: "Second.txt")
        try write("one", to: file1)
        try write("two", to: file2)

        let offlineIdentity = TrayFileIdentity(
            inode: 55_555,
            volumeUUID: UUID().uuidString,
            mountPoint: "/Volumes/External-\(UUID().uuidString)",
            fileSystem: [8, 9],
            volumeName: "External"
        )
        let opaqueHostBookmark = Data("opaque-host-bookmark-for-external-drive".utf8)
        let offlineID = UUID()
        let placement = CGRect(x: -1120, y: 140, width: 320, height: 420)

        let before = enabledTray(in: store1)
        before.add([file1, file2])
        before.restore(TrayHandoffSnapshot(rows: [TrayHandoffRow(
            id: offlineID, name: "Movie.mkv", size: 9_000_000, isFolder: false,
            path: offlineIdentity.mountPoint + "/Movie.mkv", identity: offlineIdentity,
            availability: .offline("External"), transferBookmark: nil,
            hostBookmark: opaqueHostBookmark, selected: false
        )]), replaceExisting: false)
        let ids = before.items.map(\.id)
        #expect(ids.count == 3 && ids[2] == offlineID)
        before.click(before.items[0], command: false, shift: false)
        before.click(before.items[2], command: true, shift: false)
        before.placedFrame = placement
        before.isPinned = true

        before.saveForRelaunch(to: checkpoint)
        #expect(FileManager.default.fileExists(atPath: checkpoint.path))

        let after = enabledTray(in: store2)
        after.restoreAfterRelaunch(from: checkpoint)
        #expect(!FileManager.default.fileExists(atPath: checkpoint.path))
        #expect(after.items.map(\.id) == ids)
        #expect(after.items.map(\.name) == ["First.txt", "Second.txt", "Movie.mkv"])
        #expect(after.selection == [ids[0], offlineID])
        #expect(after.anchor == offlineID)
        #expect(after.placedFrame == placement)
        #expect(after.isPinned)
        #expect(after.items.map(\.availability) == [.available, .available, .offline("External")])
        #expect(after.targetURLs.map(\.lastPathComponent) == ["First.txt"])
        #expect(try String(contentsOf: try #require(after.items[1].url), encoding: .utf8) == "two")

        // The offline row's bookmark comes through untouched, to reach the file once its disk is back.
        #expect(after.exportSnapshot().rows[2].hostBookmark == opaqueHostBookmark)
    }

    /// The same promise the Tray makes within a session (#393): a file that's gone, in the Trash,
    /// out of reach or on a disk that isn't connected keeps its row, and the rows beside it work.
    @Test func unusableRowsComeBackMarkedAndNeverHoldBackTheRest() async throws {
        let root = try tempFolder()
        let locked = root.appending(path: "Locked.txt")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let (store1, suite1) = try defaultsSuite()
        let (store2, suite2) = try defaultsSuite()
        defer {
            store1.removePersistentDomain(forName: suite1)
            store2.removePersistentDomain(forName: suite2)
        }
        let checkpoint = root.appending(path: "Tray Relaunch.json")
        let trash = root.appending(path: ".Trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)

        let keep = root.appending(path: "Keep.txt")
        let gone = root.appending(path: "Gone.txt")
        let trashed = root.appending(path: "Draft.txt")
        for file in [keep, gone, trashed, locked] { try write(file.lastPathComponent, to: file) }

        let before = enabledTray(in: store1)
        before.add([keep, gone, trashed, locked])
        let ids = before.items.map(\.id)
        let identities = before.items.map(\.identity)
        #expect(ids.count == 4 && identities.allSatisfy { $0 != nil })

        try FileManager.default.removeItem(at: gone)
        try FileManager.default.moveItem(at: trashed, to: trash.appending(path: "Draft.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let enforcedNoAccess = access(locked.path, R_OK) != 0

        before.saveForRelaunch(to: checkpoint)
        let after = enabledTray(in: store2)
        after.restoreAfterRelaunch(from: checkpoint)
        await after.refreshAvailability()

        #expect(after.items.map(\.id) == ids)
        #expect(after.items.map(\.identity) == identities)
        #expect(after.items[0].availability == .available)
        #expect(after.items[1].availability == .missing)
        #expect(after.items[1].name == "Gone.txt")
        #expect(after.items[2].availability == .inTrash)
        if enforcedNoAccess {
            #expect(after.items[3].availability == .noAccess)
        }
        #expect(after.targetURLs.map(\.lastPathComponent) == ["Keep.txt"])
        #expect(try String(contentsOf: after.targetURLs[0], encoding: .utf8) == "Keep.txt")
    }

    /// Only an enabled Tray with rows for files is kept. Temporary groups (#179) aren't: the next
    /// launch deletes them.
    @Test func keepsOnlyAnEnabledTraysRowsForFiles() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, suite) = try defaultsSuite()
        defer { store.removePersistentDomain(forName: suite) }
        let checkpoint = root.appending(path: "Tray Relaunch.json")
        let file = root.appending(path: "Kept.txt")
        let group = root.appending(path: "Group", directoryHint: .isDirectory)
        try write("kept", to: file)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: false)

        let tray = enabledTray(in: store)
        tray.saveForRelaunch(to: checkpoint)
        #expect(!FileManager.default.fileExists(atPath: checkpoint.path), "An empty Tray writes nothing")

        tray.items = [TrayItem(url: group, isTemporaryGroup: true), TrayItem(name: "Sample.pdf", size: 100, url: nil)]
        tray.saveForRelaunch(to: checkpoint)
        #expect(!FileManager.default.fileExists(atPath: checkpoint.path), "Nothing a relaunch can bring back")

        tray.add([file])
        tray.setEnabled(false)
        tray.saveForRelaunch(to: checkpoint)
        #expect(!FileManager.default.fileExists(atPath: checkpoint.path), "A Tray that's off isn't kept")

        tray.setEnabled(true)
        tray.saveForRelaunch(to: checkpoint)
        let kept = try #require(TrayRelaunchCheckpoint.take(from: checkpoint))
        #expect(kept.rows.map(\.name) == ["Kept.txt"])
    }

    /// Rows already on the Tray when the checkpoint is read stay, and the kept ones join them.
    @Test func restoringAfterARelaunchAddsToRowsAlreadyThere() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store1, suite1) = try defaultsSuite()
        let (store2, suite2) = try defaultsSuite()
        defer {
            store1.removePersistentDomain(forName: suite1)
            store2.removePersistentDomain(forName: suite2)
        }
        let checkpoint = root.appending(path: "Tray Relaunch.json")
        let kept = root.appending(path: "Kept.txt")
        let fresh = root.appending(path: "Fresh.txt")
        try write("kept", to: kept)
        try write("fresh", to: fresh)

        let before = enabledTray(in: store1)
        before.add([kept, fresh])
        before.saveForRelaunch(to: checkpoint)

        let after = enabledTray(in: store2)
        after.add([fresh])
        after.restoreAfterRelaunch(from: checkpoint)
        #expect(after.items.map(\.name) == ["Fresh.txt", "Kept.txt"])

        // Without a checkpoint, nothing changes.
        after.restoreAfterRelaunch(from: checkpoint)
        #expect(after.items.map(\.name) == ["Fresh.txt", "Kept.txt"])
    }
}
