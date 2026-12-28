import Foundation
import Synchronization
import Testing
@testable import Stow

/// Every file dropped on the Tray is one row of its own, and Collect brings each along under its own name.
@Suite("Tray files")
@MainActor
struct TrayFileTests {
    private func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }

    private func subfolder(_ name: String, in folder: URL) throws -> URL {
        let url = folder.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func collectedFilesWithOneNameKeepTheirExtension() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let one = try subfolder("one", in: folder.url), two = try subfolder("two", in: folder.url)
        let dotted = try (subfolder("one/v1.2", in: folder.url), subfolder("two/v1.2", in: folder.url))
        try write("1", to: one.appending(path: "same.txt"))
        try write("2", to: two.appending(path: "same.txt"))
        let made = try TrayCollection.copy([one.appending(path: "same.txt"), two.appending(path: "same.txt"), dotted.0, dotted.1],
                                           named: "All", into: folder.url)
        #expect(TemporaryFolder.contents(of: made) == ["same 2.txt", "same.txt", "v1.2", "v1.2 2"])
        #expect(try Data(contentsOf: made.appending(path: "same 2.txt")) == Data("2".utf8))
    }

    /// Two names for one file on disk are two files to people, and to an archive.
    @Test func hardLinksAreTwoRows() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let a = folder.url.appending(path: "a.txt"), b = folder.url.appending(path: "b.txt"), c = folder.url.appending(path: "c.txt")
        try write("same", to: a)
        #expect(link(a.path, b.path) == 0 && link(a.path, c.path) == 0)
        let tray = TrayController(monitorsSystemEvents: false)
        var packed: [URL] = []
        tray.startPack = { urls, _ in packed = urls }
        tray.add([a, b])
        #expect(tray.items.map(\.name) == ["a.txt", "b.txt"])
        tray.add([c])
        #expect(tray.items.map(\.name) == ["a.txt", "b.txt", "c.txt"])
        for path in [b, c, a] {
            // macOS answers with the name it looked up last.
            var info = stat()
            _ = lstat(path.path, &info)
            await tray.refreshAvailability()
            #expect(tray.items.map(\.name) == ["a.txt", "b.txt", "c.txt"])
        }
        tray.pack()
        #expect(packed.map(\.lastPathComponent) == ["a.txt", "b.txt", "c.txt"])
    }

    /// The disk still finds a file under its old name when the new one is the same to it.
    @Test(arguments: ["STRASSE.txt", "Strasse.txt"])
    func aRenamedHardLinkIsNoOtherFile(name: String) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let old = folder.url.appending(path: "Straße.txt"), other = folder.url.appending(path: "other.txt"), new = folder.url.appending(path: name)
        try write("same", to: old)
        #expect(link(old.path, other.path) == 0)
        let before = TrayItem(url: old), beside = TrayItem(url: other)
        try FileManager.default.moveItem(at: old, to: new)
        #expect(TrayRules.isSameFile(before, TrayItem(url: new)))
        #expect(!TrayRules.isSameFile(before, beside))
    }

    @Test func aDeletedFileWhoseNameAnotherRowTookIsMissing() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let a = folder.url.appending(path: "a.txt"), b = folder.url.appending(path: "b.txt")
        try write("a", to: a)
        try write("bb", to: b)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([a, b])
        try FileManager.default.removeItem(at: a)
        try FileManager.default.moveItem(at: b, to: a)
        await tray.refreshAvailability()
        #expect(tray.items.map(\.availability) == [.missing, .available])
        #expect(tray.targetURLs.map(\.lastPathComponent) == ["a.txt"])
        // Again: the answer stays the same.
        await tray.refreshAvailability()
        #expect(tray.items.map(\.availability) == [.missing, .available])
    }

    @Test func undoDoesNotDoubleARenamedFile() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let a = folder.url.appending(path: "a.txt"), renamed = folder.url.appending(path: "renamed.txt")
        try write("a", to: a)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([a])
        tray.remove(tray.items[0])
        try FileManager.default.moveItem(at: a, to: renamed)
        tray.add([renamed])
        tray.undoManager.undo()
        await tray.refreshAvailability()
        #expect(tray.items.map(\.name) == ["renamed.txt"])
    }

    /// A folder on a disk that isn't connected right now is still allowed when the disk is back.
    @Test func accessToAFolderOnAnEjectedDiskIsKept() throws {
        let name = "Stow.Access.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let disk = URL(filePath: "/Volumes/Backup/Archives"), local = URL(filePath: "/Users/example/Downloads")
        var connected = true
        var operations = FolderAccess.Bookmarks(resolve: { data in
            let path = String(decoding: data, as: UTF8.self)
            if !connected, path.hasPrefix("/Volumes") { throw CocoaError(.fileNoSuchFile) }
            return (URL(filePath: path), false)
        }, create: { Data($0.path.utf8) }, start: { _ in true }, stop: { _ in })
        operations.offline = { data in
            let path = String(decoding: data, as: UTF8.self)
            return !connected && path.hasPrefix("/Volumes") ? URL(filePath: path) : nil
        }
        try FolderAccess(defaults: defaults, bookmarks: operations).rememberSourceFolder(disk)
        connected = false
        let without = FolderAccess(defaults: defaults, bookmarks: operations)
        #expect(without.grants.isEmpty)
        #expect(without.displayedGrants == [disk], "still listed, so it can be forgotten")
        // Allowing another folder meanwhile writes the list again.
        try without.rememberSourceFolder(local)
        #expect(without.grants == [local])
        without.reconnect()
        #expect(without.grants == [local])
        connected = true
        without.reconnect()
        #expect(without.covers(disk), "back without a relaunch")
        #expect(Set(FolderAccess(defaults: defaults, bookmarks: operations).grants) == [local, disk])

        // Forgotten while its disk is away: it doesn't come back with the disk.
        connected = false
        let forgetful = FolderAccess(defaults: defaults, bookmarks: operations)
        forgetful.revoke(disk)
        connected = true
        #expect(FolderAccess(defaults: defaults, bookmarks: operations).grants == [local])
    }

    // MARK: Checking the rows

    /// How often a view of the Tray's rows would draw again.
    @MainActor
    private final class Redraws {
        private(set) var count = 0

        func watch(_ tray: TrayController) {
            withObservationTracking { _ = tray.items } onChange: {
                MainActor.assumeIsolated {
                    self.count += 1
                    self.watch(tray)
                }
            }
        }
    }

    /// Every action checks its rows first, while people wait. Forty files renamed at once were forty
    /// redraws of the Tray, and every row was searched for three times: 2 s for 1,600 rows.
    @Test func aCheckUpdatesTheRowsOnce() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let urls = (0..<40).map { folder.url.appending(path: "\($0).txt") }
        for url in urls { try write("x", to: url) }
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add(urls)
        let ids = tray.items.map(\.id)
        for (index, url) in urls.enumerated() where index != 7 {
            try FileManager.default.moveItem(at: url, to: folder.url.appending(path: "New \(index).txt"))
        }
        try FileManager.default.removeItem(at: urls[7])
        let drawn = Redraws()
        drawn.watch(tray)
        let checked = tray.revalidate(tray.items)
        #expect(drawn.count == 1)
        #expect(checked == tray.items && tray.items.map(\.id) == ids)
        #expect(tray.items.map(\.name) == (0..<40).map { $0 == 7 ? "7.txt" : "New \($0).txt" })
        #expect(tray.items.filter { !$0.isAvailable }.map(\.id) == [ids[7]])
        // Nothing to say, nothing to draw.
        tray.revalidate(tray.items)
        #expect(drawn.count == 1)
    }

    /// Each file was compared with every row, and its volume was asked for its name every time: 0.9 s for
    /// 1,600 files. Measured against making their rows one by one, so a slow machine doesn't matter.
    @Test func addingManyFilesTakesNoLongerThanLookingAtEach() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let urls = (0..<1_600).map { folder.url.appending(path: "\($0).txt") }
        for url in urls { try write("x", to: url) }
        let clock = ContinuousClock()
        var added = Duration.seconds(60), alone = Duration.seconds(60)
        for _ in 0..<3 {
            let tray = TrayController(monitorsSystemEvents: false)
            // New ones each time, as a drop brings them: a URL keeps what it was asked before.
            let dropped = urls.map { URL(filePath: $0.path) }, other = urls.map { URL(filePath: $0.path) }
            added = min(added, clock.measure { tray.add(dropped) })
            alone = min(alone, clock.measure { for url in other { _ = TrayItem(url: url) } })
            #expect(tray.items.map(\.name) == urls.map(\.lastPathComponent))
        }
        #expect(added < alone * 2)
    }

    /// What's read the quick way says the same as what's read alone.
    @Test func filesAddedTogetherAreReadAsWellAsOneAlone() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let names = ["Plain.txt", "Empty", "Folder", "Tool.app", "Link", "Broken link", "Gone.txt"]
        let urls = names.map { folder.url.appending(path: $0) }
        try write("twelve bytes", to: urls[0])
        try write("", to: urls[1])
        for url in urls[2...3] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        try FileManager.default.createSymbolicLink(at: urls[4], withDestinationURL: urls[0])
        try FileManager.default.createSymbolicLink(at: urls[5], withDestinationURL: folder.url.appending(path: "Nowhere"))
        var volumes = TrayFileIdentity.Volumes()
        for url in urls {
            let alone = TrayItem(url: url), together = TrayItem(url: url, volumes: &volumes)
            #expect(together.name == alone.name && together.size == alone.size && together.isFolder == alone.isFolder)
            #expect(together.identity == alone.identity)
        }
        #expect(volumes.count == 1)
    }

    /// Files that come together, some twice, some there already under another name.
    @Test func aFileGetsOneRowHoweverItIsDropped() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let old = folder.url.appending(path: "Old.txt"), renamed = folder.url.appending(path: "Renamed.txt")
        let fresh = folder.url.appending(path: "Fresh.txt"), link = folder.url.appending(path: "Fresh link.txt")
        let alias = folder.url.appending(path: "Folder", directoryHint: .isDirectory)
        try write("old", to: old)
        try write("fresh", to: fresh)
        try FileManager.default.linkItem(at: fresh, to: link)
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([old])
        let id = try #require(tray.items.first?.id)
        try FileManager.default.moveItem(at: old, to: renamed)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder.url)
        // "Folder/Fresh.txt" is Fresh.txt itself; a hard link is a file of its own.
        tray.add([renamed, fresh, link, fresh, alias.appending(path: "Fresh.txt"), alias.appending(path: "Renamed.txt")])
        #expect(tray.items.map(\.name) == ["Renamed.txt", "Fresh.txt", "Fresh link.txt"])
        #expect(tray.items.first?.id == id && tray.items.allSatisfy(\.isAvailable))
        #expect(tray.arrived.contains(id) && tray.arrived.count <= 3)
    }

    // MARK: Collect

    /// A disk that can't clone files takes as long as they are big: Stow goes on meanwhile, the rows
    /// stay as they are, and Cancel keeps the question.
    @Test func collectingLeavesStowUsable() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let a = folder.url.appending(path: "a.txt"), b = folder.url.appending(path: "b.txt")
        try write("a", to: a)
        try write("b", to: b)
        let app = AppState(), tray = app.tray
        tray.clear()
        tray.add([a, b])
        tray.beginCollecting(remembered: nil)
        tray.chooseCollectDestination(folder.url)
        tray.collectingName = "Both"
        let started = Flag()
        let copying = Task {
            await tray.collectIntoFolder { urls, name, parent in
                started.set()
                while true { try await Task.sleep(for: .milliseconds(5)) }
            }
        }
        for _ in 0..<2_000 where !started.isSet { try await Task.sleep(for: .milliseconds(5)) }
        #expect(tray.isCollecting && tray.isCopying && app.isBusy)
        tray.clear()
        tray.remove(tray.items[0])
        #expect(tray.items.count == 2, "rows being copied stay")
        for _ in 0..<2_000 where !tray.showsCollecting { try await Task.sleep(for: .milliseconds(5)) }
        #expect(tray.showsCollecting, "a copy that takes a moment says so")
        tray.cancelCollecting()
        await copying.value
        #expect(!tray.isCopying && !tray.showsCollecting && tray.failure == nil)
        #expect(tray.collectingName == "Both" && tray.items.map(\.name) == ["a.txt", "b.txt"])
        #expect(folder.contents() == ["a.txt", "b.txt"])

        await tray.collectIntoFolder()
        #expect(tray.items.map(\.name) == ["Both"] && tray.collected != nil)
        #expect(folder.contents() == ["Both", "Both/a.txt", "Both/b.txt", "a.txt", "b.txt"])
        tray.clear()
    }

    @Test func collectingManyFilesLeavesTheMainActorFree() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let many = try subfolder("many", in: folder.url)
        for index in 0..<3_000 { try write("x", to: many.appending(path: "\(index).txt")) }
        let tray = TrayController(monitorsSystemEvents: false)
        tray.add([many])
        tray.beginCollecting(remembered: nil)
        tray.chooseCollectDestination(folder.url)
        tray.collectingName = "All"
        var turns = 0
        let ticking = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(1))
                turns += 1
            }
        }
        await tray.collectIntoFolder()
        ticking.cancel()
        #expect(tray.items.map(\.name) == ["All"])
        #expect(turns > 10, "the main actor got \(turns) turns")
    }

    private nonisolated final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock { $0 } }
        func set() { value.withLock { $0 = true } }
    }
}

/// Hidden folders Stow works in beside people's files go with the work, or when Stow is next opened.
@Suite("Work folders")
struct WorkFolderTests {
    private func make(_ names: [String], in folder: URL) throws -> [URL] {
        try names.map {
            let url = folder.appending(path: $0, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try Data("copy".utf8).write(to: url.appending(path: "file"))
            return url
        }
    }

    @Test func whatACrashLeftIsRemovedAndNothingElse() async throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let made = try make([".stow-staging-A", ".stow-collect-B", ".stow-installer-C", ".stow-staging-D", "Mine"], in: folder.url)
        let crashed = WorkFolders(notes: notes.url, process: 99_999_999)
        for url in made { crashed.note(url) }
        // Published by renaming, a moment before the crash: the bookmark follows it there.
        try FileManager.default.moveItem(at: made[1], to: folder.url.appending(path: "Collected"))
        crashed.remove(made[3])
        #expect(notes.contents().count == 4)

        await WorkFolders(notes: notes.url, isRunning: { _ in true }).sweep(keepingPackages: false).value
        #expect(folder.contents().contains(".stow-staging-A/file"), "that Stow is still at work")

        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(folder.contents() == ["Collected", "Collected/file", "Mine", "Mine/file"])
        #expect(notes.contents().isEmpty)
    }

    /// Someone moved or renamed the folder Stow was extracting into. What was in it so far went along, and stayed
    /// there for good, hidden: up to everything the archive holds.
    @Test func aFolderMovedAwayMeanwhileIsClearedWhereItWent() throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let exports = folder.url.appending(path: "Exports"), moved = folder.url.appending(path: "Moved")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        let made = try make([".stow-staging-A", ".stow-collect-B", "Mine"], in: exports), work = WorkFolders(notes: notes.url)
        for url in made.dropLast() { work.note(url) }
        // Published under its own name, it's no longer Stow's.
        try FileManager.default.moveItem(at: made[1], to: exports.appending(path: "Collected"))
        try FileManager.default.moveItem(at: exports, to: moved)
        // Another folder with the old name changes nothing.
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        for url in made.dropLast() { work.remove(url) }
        #expect(folder.contents() == ["Exports", "Moved", "Moved/Collected", "Moved/Collected/file", "Moved/Mine", "Moved/Mine/file"])
        #expect(notes.contents().isEmpty)
    }

    /// The disk went away in the middle: what's on it can only go when it's back.
    @Test func whatIsOnADiskThatWentAwayGoesOnceItIsBack() async throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let disk = folder.url.appending(path: "Disk")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        let made = try make([".stow-staging-A"], in: disk)[0], work = WorkFolders(notes: notes.url)
        work.note(made)
        try FileManager.default.removeItem(at: disk)
        work.remove(made)
        #expect(notes.contents().count == 1, "Stow still knows of it")
        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(notes.contents().count == 1, "at the next launch the disk is still away")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        _ = try make([".stow-staging-A", "Mine"], in: disk)
        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(folder.contents() == ["Disk", "Disk/Mine", "Disk/Mine/file"] && notes.contents().isEmpty)
    }

    /// On a disk without a folder for it, a save writes beside the archive.
    @Test(arguments: ["Photos.zip", String(repeating: "n", count: 195) + ".zip"])
    func aSaveCutShortLeavesOnlyTheArchive(name: String) async throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let archive = folder.url.appending(path: name)
        try Data("whole".utf8).write(to: archive)
        let crashed = WorkFolders(notes: notes.url, process: 99_999_999)
        let staging = try ArchiveSaver.makeStaging(for: archive, besideArchive: true, workFolders: crashed)
        let comment = try crashed.makeFile(.comment, beside: archive)
        for file in [staging.file, comment] {
            #expect(file.deletingLastPathComponent().path == folder.url.path)
            try Data("half".utf8).write(to: file)
        }
        // One that ended normally leaves neither file nor note.
        let done = try ArchiveSaver.makeStaging(for: archive, besideArchive: true, workFolders: crashed)
        done.cleanup()
        #expect(notes.contents().count == 2)
        // Names people could give, noted all the same.
        let own = [".mine.stow-saving-notes", "mine.stow-saving-\(UUID().uuidString)"]
        for file in own.map({ folder.url.appending(path: $0) }) {
            try Data("own".utf8).write(to: file)
            crashed.note(file)
        }

        await WorkFolders(notes: notes.url, isRunning: { _ in true }).sweep(keepingPackages: false).value
        #expect(folder.contents().count == 5, "that Stow is still saving")
        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(Set(folder.contents()) == Set([name] + own))
        #expect(try Data(contentsOf: archive) == Data("whole".utf8))
        #expect(notes.contents().isEmpty)
    }

    /// Cut off while the archive was being replaced, what was saved can be all there is.
    @Test func whatWasSavedStaysWhileTheArchiveIsGone() async throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let archive = folder.url.appending(path: "Photos.zip"), copy = folder.url.appending(path: "Copy.zip")
        try Data("old".utf8).write(to: archive)
        let crashed = WorkFolders(notes: notes.url, process: 99_999_999)
        let saved = try crashed.makeFile(.archive, beside: archive)
        _ = try crashed.makeFile(.archive, beside: copy)
        try FileManager.default.removeItem(at: archive)
        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(folder.contents() == [saved.lastPathComponent], "a new copy replaces nothing, so its leftover goes")
        try Data("back".utf8).write(to: archive)
        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(folder.contents() == ["Photos.zip"] && notes.contents().isEmpty)
    }

    /// Finder can launch Stow with a request, which starts while the sweep is still going.
    @Test func workStartedDuringTheSweepIsLeftAlone() async throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let made = try make([".stow-staging-A", ".stow-staging-B"], in: folder.url)
        WorkFolders(notes: notes.url, process: 99_999_999).note(made[0])
        let now = WorkFolders(notes: notes.url)
        let sweep = now.sweep(keepingPackages: false)
        now.note(made[1])
        await sweep.value
        #expect(folder.contents() == [".stow-staging-B", ".stow-staging-B/file"])
    }

    @Test func aPackageInstallerStillReadsWaits() async throws {
        let folder = try TemporaryFolder(), notes = try TemporaryFolder()
        defer {
            folder.cleanUp()
            notes.cleanUp()
        }
        let quit = WorkFolders(notes: notes.url, process: 99_999_999)
        for url in try make([".stow-installer-A", ".stow-staging-B"], in: folder.url) { quit.note(url) }
        await WorkFolders(notes: notes.url).sweep(keepingPackages: true).value
        #expect(folder.contents() == [".stow-installer-A", ".stow-installer-A/file"])
        await WorkFolders(notes: notes.url).sweep(keepingPackages: false).value
        #expect(folder.contents().isEmpty && notes.contents().isEmpty)
    }

    @Test @MainActor func quittingLeavesInstallerItsPackage() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        #expect(!PackageHandoff.isWaiting)
        let copy = try PackageHandoff.makeFolder(in: folder.url)
        #expect(PackageHandoff.isWaiting, "Stow doesn't quit by itself now")
        PackageHandoff.stowQuits(isInstallerOpen: true)
        #expect(FileManager.default.fileExists(atPath: copy.path))
        PackageHandoff.stowQuits(isInstallerOpen: false)
        #expect(!FileManager.default.fileExists(atPath: copy.path) && !PackageHandoff.isWaiting)
        // One that never reached Installer goes at once.
        PackageHandoff.discard(try PackageHandoff.makeFolder(in: folder.url))
        #expect(!PackageHandoff.isWaiting && folder.contents().isEmpty)
    }
}
