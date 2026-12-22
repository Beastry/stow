import AppKit
import Foundation
import Testing
@testable import Stow

/// A problem report never names whose files a failure was about, whatever the error says (#455).
@Suite("Problem reports")
@MainActor
struct ProblemReportTests {
    /// Words that only the user's own names, folders and secrets hold here.
    private static let secrets = ["Zürich", "Zu\u{308}rich", "手术记录", "Müller", "divorce", "hunter2", "alexandra", "Клиент", "🏥",
                                  "bookmark-token", "Taxes", "Secret"]

    private static let folder = "/Users/alexandra/Клиент/手术记录"

    private static var errors: [any Error] {
        let path = folder + "/divorce Zu\u{308}rich 🏥.pdf"
        var damaged = EngineError(.failed, "ERROR: CRC Failed : \(path)")
        damaged.damage = DamagedFiles([path, "Müller/Taxes.xlsx"], count: 2)
        return [
            damaged,
            EngineError(.failed, "ERROR: Cannot open output file : errno=63 : File name too long : \(path)"),
            EngineError(.failed, "Dangerous link path was ignored : Secret : ../../\(path)"),
            EngineError(.wrongPassword, "Wrong password : hunter2 : \(path)"),
            EngineError(.missingVolume, "Müller.7z.002 is missing next to \(path)"),
            EngineError(.connectionLost, path),
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [
                NSFilePathErrorKey: path, NSURLErrorKey: URL(filePath: path), NSLocalizedDescriptionKey: "You can’t save “Müller”.",
                "NSURLBookmarkData": Data("bookmark-token".utf8),
                NSUnderlyingErrorKey: NSError(domain: "Secret \(path)", code: 7, userInfo: [NSLocalizedDescriptionKey: "hunter2"]),
            ]),
            Installer.RunningApp(name: "Secret Müller"),
        ]
    }

    @Test(arguments: ["Müller Zürich 手术记录.7z", "divorce.zip.001", "Taxes.part02.rar", "Secret 🏥.tar.gz", "Клиент", "hunter2.Secret"])
    func nothingFromTheErrorOrItsNamesIsKept(name: String) throws {
        let log = ProblemLog(url: nil)
        let destination = URL(filePath: Self.folder, directoryHint: .isDirectory)
        for error in Self.errors {
            for operation in [Failure.Operation.open, .extract, .install, .pack, .copy, .verify] {
                let failure = Failure(error, operation, name: name, destination: destination, needs: 1 << 40)
                let record = log.record(failure, in: .browser, progress: 0.5, depth: 2, stopRequested: false)
                let kept = String(decoding: try JSONEncoder.engine.encode(record), as: UTF8.self) + ProblemReport.text(for: record)
                for secret in Self.secrets {
                    #expect(!kept.localizedCaseInsensitiveContains(secret), "\(secret) from \(error)")
                }
                #expect(!kept.contains("/Users"))
                #expect(kept.contains(failure.code.description))
            }
        }
        // Failures that aren't made from an error's words, and one about another app's file.
        for failure in [Failure.packing(EngineError(.failed, name), name: name, destination: nil, sources: [destination.appending(path: name)]),
                        OtherAppFiles.unreadable(destination.appending(path: name)),
                        Failure("“\(name)” is too deep", advice: Self.folder, error: Self.errors[6])] {
            let text = ProblemReport.text(for: log.record(failure, in: .other, stopRequested: false))
            #expect(!Self.secrets.contains { text.localizedCaseInsensitiveContains($0) } && !text.contains("/Users"))
        }
    }

    /// A name can look like an engine message; only the listed words come through, never the rest.
    @Test func namesThatLookLikeMessagesGiveNothingAway() {
        let facts = ProblemFacts(EngineError(.failed, "x"), message: "CRC Failed : errno=5550142 Data Error for Müller errno=0.txt")
        #expect(facts.messages == [.dataError, .crcFailed])
        #expect(facts.systemError == nil)
        #expect(ProblemFacts(EngineError(.failed, "x"), message: "ERROR: Cannot open output file : errno=28 : No space left on device : /a").systemError == 28)
        #expect(ProblemCause(domain: "/Users/alexandra", code: 3).description == "other 3")
    }

    @Test func formatsComeFromStowsOwnList() {
        func format(_ name: String) -> String? { ProblemFormat(fileName: name)?.description }
        #expect(format("Fotos Zürich.ZIP") == "zip")
        #expect(format("a.b.tar.gz") == "tar.gz")
        #expect(format("v1.2.gz") == "gz")
        #expect(format("Backup.7z.001") == "7z, split into parts")
        #expect(format("Backup.part3.rar") == "rar, split into parts")
        #expect(format("Harbor.app") == nil)
        #expect(format("zip") == nil)
        #expect(format("Notes") == nil)
        #expect(format("") == nil)
    }

    @Test func theReportTellsTheStageAndTheCauses() {
        var damaged = EngineError(.failed, "ERROR: Data Error : Docs/Q3.pdf")
        damaged.damage = DamagedFiles(["Docs/Q3.pdf"], count: 3)
        let then = ErrorReport.Environment(appVersion: "0.1.22 (875)", systemVersion: "27.0.0", architecture: "Apple silicon", engineVersion: "26.06")
        var now = then
        let record = ProblemLog(url: nil).record(
            Failure(damaged, .extract, name: "Backup.7z.001"), in: .batch, progress: 0.429, depth: 1, stopRequested: true,
            now: Date(timeIntervalSince1970: 1_800_000_000), environment: then)
        #expect(ProblemReport.text(for: record, environment: now) == """
        Stow problem report

        Error: EXT-120 (extracting: damaged data)
        Where: extracting several archives
        Format: 7z, split into parts
        Progress: 42%
        Inside: 1 other archive
        Stop requested: yes
        Engine messages: Data Error
        Error codes: app.stow.engine 8
        Damaged files: 3
        Time: 2027-01-15 08:00:00 UTC

        Stow: 0.1.22 (875)
        7-Zip: 26.06
        macOS: 27.0.0
        Mac: Apple silicon
        """)
        // Reported after an update: both versions.
        now.appVersion = "0.1.23 (880)"
        #expect(ProblemReport.text(for: record, environment: now).contains("Stow: 0.1.22 (875)\nStow now: 0.1.23 (880)\n"))
        #expect(ProblemReport.text(for: nil, environment: then) == """
        Stow problem report

        Stow: 0.1.22 (875)
        7-Zip: 26.06
        macOS: 27.0.0
        Mac: Apple silicon
        """)
    }

    /// Asks the 7-Zip in the app, so a new pin can't leave reports with the old version.
    @Test func theEngineVersionIsTheBundledOne() throws {
        let tool = Bundle.main.bundleURL.appending(path: "Contents/XPCServices/StowEngine.xpc/Contents/MacOS/7zz")
        let binary = try Data(contentsOf: tool, options: .mappedIfSafe)
        #expect(binary.range(of: Data("7-Zip (z) \(ErrorReport.engineVersion)-stow".utf8)) != nil)
    }

    /// The page opens empty: the report goes along only when it's pasted.
    @Test func theIssuePageHoldsNothingOfTheReport() throws {
        let parts = try #require(URLComponents(url: ProblemReport.newIssue, resolvingAgainstBaseURL: false))
        #expect(parts.host == "github.com" && parts.path == "/Beastry/stow/issues/new")
        #expect(parts.queryItems?.map(\.name) == ["body"])
        let body = try #require(parts.queryItems?.first?.value)
        #expect(!body.contains(ErrorReport.Environment.current.appVersion) && !body.contains("Error:"))
    }

    // MARK: Keeping

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)/Problems.json")
    }

    private func failure(_ failure: EngineFailure = .connectionLost, name: String = "a.zip") -> Failure {
        Failure(EngineError(failure), .extract, name: name)
    }

    @Test func recordsSurviveARelaunchAndTheOldestGoFirst() throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let log = ProblemLog(url: url, now: start)
        #expect(log.records.isEmpty && !FileManager.default.fileExists(atPath: url.path))
        for index in 0..<(ProblemLog.limit + 10) {
            log.record(failure(), in: .batch, progress: Double(index) / 100, stopRequested: false, now: start + Double(index))
        }
        #expect(log.records.count == ProblemLog.limit)
        #expect(log.records.first?.percent == 59 && log.records.last?.percent == 10)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(try #require(attributes[.size] as? Int) < 32 * 1024)

        let later = ProblemLog(url: url, now: start + 60)
        #expect(later.records == log.records)
        // Two weeks on, only what's newer stays, on disk too.
        later.prune(now: start + ProblemLog.lifetime + 30)
        #expect(later.records.count == 30)
        #expect(ProblemLog(url: url, now: start + 60).records.count == 30)
        // A clock set back a year: those would never grow old.
        #expect(ProblemLog(url: url, now: start - 365 * 24 * 60 * 60).records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func clearLeavesNothingOnDisk() {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = ProblemLog(url: url)
        log.record(failure(), in: .pack, stopRequested: false)
        #expect(FileManager.default.fileExists(atPath: url.path))
        log.clear()
        #expect(log.records.isEmpty && !FileManager.default.fileExists(atPath: url.path))
        #expect(ProblemLog(url: url).records.isEmpty)
    }

    @Test func unreadableFilesAreIgnoredAndUnknownRecordsLeftOut() throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = ProblemLog(url: url)
        log.record(failure(), in: .tray, stopRequested: false)
        log.record(failure(.wrongPassword), in: .finder, stopRequested: false)
        // One written by a newer Stow, with a code this one doesn't have.
        let text = try String(contentsOf: url, encoding: .utf8)
        try text.replacing("EXT-111", with: "EXT-998").write(to: url, atomically: true, encoding: .utf8)
        #expect(ProblemLog(url: url).records.map(\.code.description) == ["EXT-152"])
        for data in [Data("{".utf8), Data(repeating: 0x20, count: ProblemLog.maximumBytes + 1), Data(#"{"version":2,"records":[]}"#.utf8)] {
            try data.write(to: url)
            let log = ProblemLog(url: url)
            #expect(log.records.isEmpty)
            log.record(failure(), in: .tray, stopRequested: false)
            #expect(ProblemLog(url: url).records.count == 1)
        }
    }

    @Test func tasksFailingTogetherAreAllKept() async {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = ProblemLog(url: url)
        await withTaskGroup { group in
            for index in 0..<40 {
                group.addTask {
                    let failure = await Failure(EngineError(.failed, "ERROR: Data Error : \(index).txt"), .extract, name: "\(index).zip")
                    await log.record(failure, in: .batch, progress: Double(index) / 100, stopRequested: false)
                }
            }
        }
        #expect(Set(log.records.compactMap(\.percent)) == Set(0..<40))
        #expect(ProblemLog(url: url).records.count == 40)
    }

    // MARK: From a failure

    @Test func aFailureOpensItsOwnRecordHoweverManyCameAfter() throws {
        let log = ProblemLog(url: nil), reporter = ProblemReporter(log: log)
        var presented = 0
        reporter.present = { presented += 1 }
        let failure = failure(.diskFull, name: "Mine.7z")
        log.record(failure, in: .batch, progress: 0.3, stopRequested: false)
        log.record(self.failure(.diskFull, name: "Other.zip"), in: .batch, progress: 0.9, stopRequested: false)
        reporter.open(for: failure)
        #expect(reporter.selected?.percent == 30 && reporter.selected?.facts.format?.name == "7z")
        // A step that names what's in the archive records the archive's format instead.
        let app = Failure(EngineError(.connectionLost), .install, name: "Harbor.app")
        log.record(app, in: .browser, format: ProblemFormat(fileName: "Harbor.dmg"), progress: 0.1, stopRequested: false)
        reporter.open(for: app)
        #expect(reporter.selected?.facts.format?.name == "dmg" && log.records.count == 3)
        // One nobody recorded still gets its report.
        reporter.open(for: Failure("Folder access wasn’t saved"))
        #expect(reporter.selected?.code.description == "GEN-180" && log.records.count == 4)
        // From Help: the newest. With nothing to choose: the versions.
        reporter.open()
        #expect(reporter.selection == log.records.first?.id)
        log.clear()
        #expect(reporter.selected == nil)
        reporter.open()
        #expect(reporter.selection == nil && presented == 5)
    }

    /// A check that fails is recorded while the next one goes on, and its row still tells it.
    @Test func aFailedCheckIsKeptWhileTheNextRuns() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let queue = VerifyQueue()
        queue.check = { url, _, progress in
            guard url.pathExtension == "cb7" else {
                for await _ in gate.stream { break }
                throw EngineError(.cancelled)
            }
            progress(0.4)
            try await Task.sleep(for: .milliseconds(50))
            throw EngineError(.failed, "ERROR: Unexpected end of data : hunter2.txt")
        }
        queue.enqueue(["Müller.cb7", "Second.zip"].map { VerifyQueue.Request(url: URL(filePath: "/nonexistent/stow/" + $0)) })
        // Other suites' queues record in the same log: this one is the comic book's.
        func mine() -> ProblemRecord? { ProblemLog.shared.records.first { $0.place == .verify && $0.facts.format?.name == "cb7" } }
        let deadline = ContinuousClock.now + .seconds(5)
        while mine() == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let record = try #require(mine())
        #expect(record.code.description == "VER-120" && record.percent == 40 && !record.stopRequested)
        #expect(record.facts.messages == [.unexpectedEndOfData])
        #expect(queue.isActive)
        gate.continuation.finish()
    }
}
