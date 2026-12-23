import Foundation
import Testing
@testable import Stow

/// A disk that fills up (#426): what 7-Zip says about it, whose word counts, and which disk it was.
@Suite("Full disk")
@MainActor
struct FullDiskTests {
    /// As the bundled 7-Zip printed it on a full disk image; APFS, HFS+ and FAT read the same.
    private static let stopped = "\n\nSystem ERROR:\nerrno=28 : No space left on device\n"
    private static let refused = "ERROR: Dangerous link path was ignored : danger : ../../../etc/passwd\n"

    private static func result(_ errors: String, status: Int32 = 2) -> SevenZip.RunResult {
        SevenZip.RunResult(status: status, output: "", errors: errors)
    }

    private static func failure(_ body: () throws -> Void) -> EngineError? {
        do { try body() } catch { return EngineError(error) }
        return nil
    }

    @Test func extractingAndPackingSayTheDiskIsFull() {
        let oneEntry = "ERROR: Cannot open output file : errno=28 : No space left on device : /tmp/Extract-B/full.bin\n"
        for errors in [Self.stopped, oneEntry, "ERROR: Data Error : a.txt\n" + Self.stopped] {
            #expect(Self.failure { try SevenZip.check(Self.result(errors)) }?.failure == .diskFull)
            #expect(Self.failure { try SevenZip.checkCreated(Self.result(errors)) }?.failure == .diskFull)
        }
        #expect(Self.failure { try SevenZip.check(Self.result("ERROR: Data Error : a.txt\n")) }?.failure == .failed)
    }

    /// 7-Zip exits 2 for a refused link and for a full disk. Only the first is a finished extraction.
    @Test func aRefusedLinkDoesNotHideAnExtractionCutShort() {
        func check(_ errors: String) -> EngineError? {
            let links = SevenZip.refusedLinks(in: errors)
            #expect(links.count == 1)
            return Self.failure { try SevenZip.check(Self.result(errors), leaving: links, []) }
        }
        #expect(check(Self.refused) == nil)
        #expect(check(Self.refused + Self.stopped)?.failure == .diskFull)
        #expect(check(Self.refused + "\n\nSystem ERROR:\nerrno=5 : Input/output error\n")?.failure == .failed)
        #expect(check(Self.refused + "\n\nInternal Error #104\n")?.failure == .failed)
    }

    @Test func otherSystemErrorsKeepTheirWords() throws {
        let memory = try #require(Self.failure { try SevenZip.check(Self.result("\n\nSystem ERROR:\nerrno=12 : Cannot allocate memory\n")) })
        #expect(memory.failure == .failed && memory.message.contains("errno=12 : Cannot allocate memory"))
        // 12 isn't 1 ("Operation not permitted"), which would blame the folder.
        #expect(Failure(memory, .extract, name: "A.zip", destination: FileManager.default.temporaryDirectory).kind == .other)
        let denied = EngineError(.failed, "7-Zip couldn’t finish: errno=13 : Permission denied")
        #expect(Failure(denied, .extract, name: "A.zip", destination: FileManager.default.temporaryDirectory).kind == .noWriteAccess)
    }

    /// The tar reader stops on the full disk; the decompressor then has nobody to write to.
    @Test func aTarballBlamesTheDiskNotThePipe() {
        let brokenPipe = Self.result("ERROR: errno=32 : Broken pipe\n"), killed = Self.result("", status: -13)
        for decompressor in [brokenPipe, killed] {
            #expect(Self.failure {
                try SevenZip.checkStream(decompressor, consumer: Self.result(Self.stopped), checksStream: true)
            } == nil)
        }
        // A damaged stream that ends the tar early is still the stream's fault (#423).
        let damaged = Self.result("ERROR: CRC Failed : a.tar\n")
        for consumer in [Self.result("ERROR: Unexpected end of archive\n"), Self.result("", status: 0)] {
            #expect(Self.failure { try SevenZip.checkStream(damaged, consumer: consumer, checksStream: true) }?.failure == .failed)
        }
    }

    /// By code, not by words: those are in the user's language, and they don't survive the XPC connection.
    @Test func aFullDiskIsKnownByItsCode() {
        let words = [NSLocalizedDescriptionKey: "磁盘已满"]
        let cocoa = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: words)
        let quota = NSError(domain: NSPOSIXErrorDomain, code: Int(EDQUOT), userInfo: words)
        let wrapped = NSError(domain: "app.stow.tests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "磁盘已满", NSUnderlyingErrorKey: quota])
        for error in [cocoa, quota, wrapped] {
            let engine = EngineError(error)
            #expect(engine.failure == .diskFull && engine.message == "磁盘已满")
            #expect(EngineError(engine.onWorkingDisk.nsError).failure == .workingDiskFull)
        }
        #expect(EngineError(CocoaError(.fileWriteNoPermission)).failure == .failed)
        // A file that couldn't even be created (#38): what it was for matters less than the full disk.
        for code in [ENOSPC, EDQUOT] { #expect(EngineError(errno: code, "Couldn’t create it.").failure == .diskFull) }
        #expect(EngineError(errno: EACCES, "Couldn’t create it.") == EngineError(.failed, "Couldn’t create it."))
        #expect(EngineError(errno: EACCES).message == String(cString: strerror(EACCES)))
        #expect(EngineError(.failed).onWorkingDisk.failure == .failed)
    }

    /// Another folder helps only when the destination's disk is the full one.
    @Test func theAdviceFitsTheDisk() {
        let folder = URL(filePath: "/Users/Shared")
        let destination = Failure(EngineError(.diskFull), .extract, name: "Big.zip", destination: folder)
        let working = Failure(EngineError(.workingDiskFull), .extract, name: "Big.zip", destination: folder, needs: .max)
        #expect(destination.kind == .diskFull && destination.action == .chooseFolder)
        #expect(working.kind == .diskFull && working.action == .tryAgain)
        #expect(destination.code.description == "EXT-130" && working.code.description == "EXT-130")
        #expect(working.advice != destination.advice)
        // No destination at all, such as opening an archive: it's still named.
        #expect(Failure(EngineError(.workingDiskFull), .open, name: "Big.zip").title == working.title)
    }

    @Test func aSplitArchiveIsNotMissingPartsThen() {
        let reading = EngineError(.failed, "7-Zip couldn’t finish: errno=5 : Input/output error")
        for error in [EngineError(.diskFull), EngineError(.workingDiskFull), reading] {
            #expect(SplitArchive.recover(error, name: "a.7z.001") == error)
        }
        #expect(SplitArchive.recover(EngineError(.failed, "7-Zip couldn’t finish: E_FAIL"), name: "a.7z.001").failure == .missingVolume)
    }
}
