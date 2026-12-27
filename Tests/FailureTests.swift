import Foundation
import Testing
@testable import Stow

@Suite("Failures in plain words")
@MainActor
struct FailureTests {
    @Test func missingPartsKeepTheirCauseInCompactRows() {
        let failure = Failure(EngineError(.missingVolume, "Missing Backup.7z.002"), .extract, name: "Backup.7z.001")
        #expect(failure.kind == .missingParts)
        #expect(failure.brief == "Missing archive parts — keep all parts together")
        #expect(failure.action == .showInFinder)
        #expect(failure.code == ErrorCode(.extract, .missingVolume))
        #expect(failure.report.contains("Backup.7z.002"))
        let damaged = Failure(EngineError(.failed, "CRC Failed : a.txt"), .extract, name: "Backup.zip")
        #expect(damaged.kind == .damaged)
        #expect(damaged.brief == "Damaged — download it again")
    }

    @Test func runningAppRefusalWinsOverArchiveDamageHeuristics() {
        // A bundle name can contain words the engine uses for damaged data.
        let failure = Failure(Installer.RunningApp(name: "Data Error"), .install, name: "Data Error")
        #expect(failure.kind == .appRunning && failure.action == .tryAgain)
        #expect(failure.code == ErrorCode(.install, .appRunning))
        #expect(failure.advice.contains("Quit it, then install again."))
        #expect(failure.advice.contains("The installed app wasn’t changed."))
        #expect(!failure.advice.contains("archive may be damaged"))
        #expect(failure.report.contains("INS-181"))
    }

    @Test func notAnArchiveOffersFinder() {
        let failure = Failure(EngineError(.notAnArchive), .open, name: "Invoice.pdf")
        #expect(failure.kind == .notAnArchive && failure.action == .showInFinder)
        #expect(failure.title.contains("Invoice.pdf"))
    }

    @Test(arguments: ["CRC Failed : Docs/Q3.pdf", "Data Error : Docs/Q3.pdf"])
    func damagedDataNamesTheFile(_ message: String) {
        let failure = Failure(EngineError(.failed, message), .extract, name: "Backup.zip")
        #expect(failure.kind == .damaged && failure.action == nil)
        #expect(failure.advice.contains("Docs/Q3.pdf"))
    }

    @Test func damagedHeadersAreDamageToo() {
        let failure = Failure(EngineError(.failed, "7-Zip couldn’t finish: Unexpected end of archive"), .open, name: "Backup.zip")
        #expect(failure.kind == .damaged && failure.action == .showInFinder)
        #expect(Failure.damagedFile(in: "Headers Error") == "")
        #expect(Failure.damagedFile(in: "ERROR: Unexpected end of data : logs.tar") == "logs.tar")
        #expect(Failure.damagedFile(in: "Something else") == nil)
    }

    @Test func passwordsSendPeopleToTheBrowser() {
        for error in [EngineError(.passwordRequired), EngineError(.wrongPassword)] {
            let failure = Failure(error, .extract, name: "Locked.7z")
            #expect(failure.kind == .needsPassword && failure.action == .openInStow)
        }
    }

    @Test func fullDiskFromCodesAndWords() {
        let posix = Failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), .extract, name: "Big.zip")
        let cocoa = Failure(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError), .pack, name: "Big.zip")
        let words = Failure(EngineError(.failed, "7-Zip couldn’t finish: errno=28 : No space left on device"), .extract, name: "Big.zip")
        for failure in [posix, cocoa, words] {
            #expect(failure.kind == .diskFull && failure.action == .chooseFolder)
        }
    }

    @Test func capacityFallsBackWhenImportantUsageIsUnavailableOrZero() {
        #expect(Failure.reportedCapacity(important: 0, regular: 100) == 100)
        #expect(Failure.reportedCapacity(important: nil, regular: 100) == 100)
        #expect(Failure.reportedCapacity(important: 50, regular: 100) == 50)
        #expect(Failure.reportedCapacity(important: 0, regular: nil) == 0)
        #expect(Failure.reportedCapacity(important: nil, regular: nil) == nil)
    }

    @Test func noWriteAccessFromCodesAndTheFolder() throws {
        let cocoa = Failure(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError), .extract, name: "A.zip",
                            destination: URL(filePath: "/Users/Shared"))
        #expect(cocoa.kind == .noWriteAccess && cocoa.title.contains("Shared"))
        // A folder Stow can't write to explains a failure whose words don't.
        let locked = FileManager.default.temporaryDirectory.appending(path: "Locked \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: locked)
        }
        let folder = Failure(EngineError(.failed, "7-Zip couldn’t finish: E_FAIL"), .extract, name: "A.zip", destination: locked)
        #expect(folder.kind == .noWriteAccess && folder.action == .chooseFolder)
    }

    /// The archive isn't to blame, and trying again without another folder can't work.
    @Test(arguments: [EngineError(.failed, "Couldn’t move “a.txt” into place: No such file or directory."),
                      EngineError(CocoaError(.fileNoSuchFile)), ExclusivePublication.DirectoryIdentity.changed,
                      EngineError(.failed, "7-Zip couldn’t finish: errno=1 : Operation not permitted"),
                      EngineError(.failed, "7-Zip couldn’t finish: errno=2 : No such file or directory")])
    func aFolderThatIsGoneIsNamed(error: EngineError) throws {
        let folder = try TemporaryFolder(), gone = folder.url.appending(path: "Exports/2026", directoryHint: .isDirectory)
        defer { folder.cleanUp() }
        for (operation, code) in [(Failure.Operation.extract, "EXT-141"), (.pack, "PCK-141"), (.copy, "CPY-141")] {
            let failure = Failure(error, operation, name: "Trip.zip", destination: gone)
            // The outermost that's missing: that is what somebody moved.
            #expect(failure.kind == .folderGone && failure.title == "“Exports” is no longer there")
            #expect(failure.action == .chooseFolder && failure.code.description == code)
            #expect(failure.advice == "It was moved, renamed or deleted, or its disk isn’t connected. Choose another folder.")
            #expect(failure.report.contains(error.message))
        }
        let install = Failure(error, .install, name: "Harbor", destination: gone)
        #expect(install.action == .tryAgain && install.code.description == "INS-141" && !install.advice.contains("another folder"))
        #expect(Failure(error, .extract, name: "Trip.zip", destination: folder.url).kind != .folderGone)
    }

    @Test func aGoneFolderDoesNotHideAnythingElse() throws {
        let folder = try TemporaryFolder(), gone = folder.url.appending(path: "Exports", directoryHint: .isDirectory)
        defer { folder.cleanUp() }
        let others: [(EngineError, Failure.Kind)] = [
            (.init(.failed, "Data Error : a.txt"), .damaged), (.init(.workingDiskFull), .diskFull), (.init(.diskFull), .diskFull),
            (.init(.wrongPassword), .needsPassword), (.init(.connectionLost), .engine), (.init(.fileGone), .fileGone),
        ]
        for (error, kind) in others { #expect(Failure(error, .extract, name: "Trip.zip", destination: gone).kind == kind) }
        // Something may have been left elsewhere, such as a replaced file in the Trash.
        let left = PublicationRecovery.retained([URL(filePath: "/Trash/old.txt")])
        let failure = Failure.reading(folder.url.appending(path: "Exports/Trip.zip"), left, .extract, destination: gone)
        #expect(failure.kind == .folderGone && failure.advice.hasSuffix("/Trash/old.txt"))
    }

    /// Another folder doesn't help when the archive was in the one that's gone.
    @Test func anArchiveThatWentWithItsFolderIsWhatIsMissing() throws {
        let folder = try TemporaryFolder(), gone = folder.url.appending(path: "Exports", directoryHint: .isDirectory)
        defer { folder.cleanUp() }
        let error = EngineError(.failed, "Couldn’t move “a.txt” into place: No such file or directory.")
        let both = Failure.reading(gone.appending(path: "Trip.zip"), error, .extract, destination: gone)
        #expect(both.kind == .fileGone && both.action == .tryAgain && both.title.contains("Trip.zip") && both.report.contains(error.message))
        let archive = folder.url.appending(path: "Trip.zip")
        try Data("zip".utf8).write(to: archive)
        #expect(Failure.reading(archive, error, .extract, destination: gone).kind == .folderGone)
    }

    @Test func anythingElseSaysWhatStowWasDoingAndOffersTryAgain() {
        let failure = Failure(EngineError(.failed, "7-Zip couldn’t finish: E_FAIL"), .install, name: "Harbor")
        #expect(failure.kind == .other && failure.action == .tryAgain)
        #expect(failure.title == Failure.Operation.install.couldNot("Harbor"))
        #expect(failure.advice.hasPrefix("7-Zip couldn’t finish: E_FAIL."))
    }

    @Test func inputPermissionFailuresNeverOfferDestinationRecovery() {
        let errors: [any Error] = [
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
            EngineError(.failed, "inner.zip : opening : errno=1 : Operation not permitted"),
        ]
        for error in errors {
            let failure = Failure(error, .open, name: "inner.zip")
            #expect(failure.kind == .noReadAccess)
            #expect(failure.action == .tryAgain)
            #expect(failure.code == ErrorCode(.open, .noReadAccess))
        }
        let failure = Failure(EngineError(.failed, "inner.zip : opening : errno=1 : Operation not permitted"),
                              .extract, name: "inner.zip", destination: URL(filePath: "/tmp"))
        #expect(failure.kind == .noReadAccess && failure.action != .chooseFolder)
    }

    @Test func briefWordsForRows() {
        #expect(Failure(EngineError(.passwordRequired), .extract, name: "x").brief != "")
        let other = Failure(EngineError(.failed, "boom"), .extract, name: "x")
        #expect(!other.brief.contains("x.zip"))
    }
}
