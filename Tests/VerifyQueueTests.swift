import Foundation
import Synchronization
import Testing
@testable import Stow

@Suite("Checking several archives")
@MainActor
struct VerifyQueueTests {
    private let full = IntegrityReport(type: "zip", basis: .files, files: 2, checked: 2)

    /// A queue whose checks answer from `results` by file name, without the engine.
    private func queue(_ results: [String: Result<IntegrityReport, EngineError>]) -> VerifyQueue {
        let queue = VerifyQueue()
        queue.check = { url, _, _ in try results[url.lastPathComponent, default: .failure(EngineError(.notAnArchive))].get() }
        return queue
    }

    private func requests(_ names: String...) -> [VerifyQueue.Request] {
        names.map { VerifyQueue.Request(url: URL(filePath: "/nonexistent/stow/" + $0)) }
    }

    private func settle(_ queue: VerifyQueue) async throws {
        for _ in 0..<500 where queue.isActive { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!queue.isActive)
    }

    @Test func oneFailureNeverStopsTheRest() async throws {
        let queue = queue(["a.zip": .success(full), "b.zip": .failure(EngineError(.failed, "CRC Failed : x")),
                           "c.zip": .failure(EngineError(.failed, "7-Zip couldn’t finish: Unsupported Method : x")),
                           "d.txt": .failure(EngineError(.notAnArchive)), "e.zip.001": .failure(EngineError(.missingVolume)),
                           "f.zip": .success(full)])
        queue.enqueue(requests("a.zip", "b.zip", "c.zip", "d.txt", "e.zip.001", "f.zip"))
        #expect(queue.isActive)
        try await settle(queue)
        #expect(queue.jobs[0].phase == .passed(full) && queue.jobs[5].phase == .passed(full))
        let codes = queue.jobs.map { job -> String in
            switch job.phase {
            case .failed(let failure): "failed " + failure.code.description
            case .unsupported(let failure): "unsupported " + failure.code.description
            default: ""
            }
        }
        #expect(codes == ["", "failed VER-120", "unsupported VER-104", "unsupported VER-100", "failed VER-102", ""])
        let summary = queue.summary
        #expect(summary.passed == 2 && summary.failed == 2 && summary.unsupported == 2 && summary.stopped == 0)
        #expect(summary.finished == 6 && summary.progress == 1 && summary.isFullyCompared)
        queue.clearFinished()
        #expect(queue.jobs.isEmpty)
    }

    @Test func stoppingOneOrAllKeepsWhatIsDone() async throws {
        let queue = VerifyQueue()
        let started = AsyncStream<String>.makeStream()
        let report = full
        queue.check = { url, _, progress in
            progress(0.4)
            started.continuation.yield(url.lastPathComponent)
            if url.lastPathComponent != "quick.zip" { try await Task.sleep(for: .seconds(60)) }
            return report
        }
        var names = started.stream.makeAsyncIterator()
        queue.enqueue(requests("quick.zip", "slow.zip", "skipped.zip", "next.zip", "last.zip"))
        #expect(await names.next() == "quick.zip")
        #expect(await names.next() == "slow.zip")
        queue.cancel(queue.jobs[2].id) // waiting
        queue.cancel(queue.jobs[1].id) // running
        // The next one still gets its turn.
        #expect(await names.next() == "next.zip")
        #expect(queue.jobs.map(\.phase).prefix(3) == [.passed(full), .cancelled, .cancelled])
        queue.cancelAll()
        try await settle(queue)
        #expect(queue.summary.passed == 1 && queue.summary.stopped == 4)

        // Try Again reads only the one it's for.
        queue.check = { _, _, _ in report }
        queue.follow(.tryAgain, for: queue.jobs[1].id)
        try await settle(queue)
        #expect(queue.jobs[1].phase == .passed(full) && queue.jobs[4].phase == .cancelled)
    }

    @Test func theSameFileIsReadOnceAndItsOldResultReplaced() async throws {
        let queue = queue(["a.zip": .success(full), "b.zip": .success(full)])
        queue.enqueue(requests("a.zip", "a.zip", "b.zip"))
        #expect(queue.jobs.map(\.name) == ["a.zip", "b.zip"])
        try await settle(queue)
        let old = queue.jobs[0].id
        queue.enqueue(requests("a.zip"))
        #expect(queue.jobs.map(\.name) == ["b.zip", "a.zip"] && !queue.jobs.contains { $0.id == old })
        try await settle(queue)
    }

    @Test func aPasswordIsReusedAndSkippingOneLeavesTheArchiveUnchecked() async throws {
        let queue = VerifyQueue()
        let report = full
        let tried = Mutex<[String]>([])
        queue.check = { url, password, _ in
            tried.withLock { $0.append("\(url.lastPathComponent) \(password ?? "-")") }
            let right = ["a.zip": "one", "b.zip": "one", "c.zip": "three", "d.zip": "four"][url.lastPathComponent]
            guard let password else { throw EngineError(.passwordRequired) }
            guard password == right else { throw EngineError(.wrongPassword) }
            return report
        }
        var asked: [String] = []
        queue.passwords = PasswordHook { name, isRetry in
            asked.append(name)
            return name == "a.zip" ? (isRetry ? "one" : "typo") : nil
        }
        var work = requests("a.zip", "b.zip", "c.zip", "d.zip")
        work[3].password = "four" // The window that has it open knows it.
        queue.enqueue(work)
        try await settle(queue)
        #expect(asked == ["a.zip", "a.zip", "c.zip"])
        #expect(queue.jobs[0].phase == .passed(full) && queue.jobs[1].phase == .passed(full) && queue.jobs[3].phase == .passed(full))
        guard case .failed(let failure) = queue.jobs[2].phase else { Issue.record("Skipping should leave c.zip unchecked"); return }
        #expect(failure.kind == .needsPassword && failure.code.description == "VER-111" && failure.action == .tryAgain)
        #expect(tried.withLock { $0 }.contains("b.zip one") && !tried.withLock { $0 }.contains("b.zip typo"))
    }

    @Test func quittingAndUpdatesWaitForACheck() async throws {
        let app = AppState()
        #expect(!app.isBusy)
        let release = AsyncStream<Void>.makeStream()
        let report = full
        app.verify.check = { _, _, _ in
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
            return report
        }
        app.verify.enqueue(requests("a.zip"))
        #expect(app.isBusy && app.hasLifetimeWork)
        release.continuation.finish()
        try await settle(app.verify)
        // Results on screen don't hold anything up.
        #expect(!app.isBusy && !app.verify.jobs.isEmpty)
    }

    /// A check says what it compared, never that an archive is safe or genuine.
    @Test func wordsStayWithinWhatWasChecked() {
        let reports = [full, IntegrityReport(type: "gzip", basis: .stream, files: 1, checked: 1),
                       IntegrityReport(type: "Dmg", basis: .blocks, files: 4, checked: 4),
                       IntegrityReport(type: "7z", basis: .files, files: 5, checked: 3),
                       IntegrityReport(type: "tar", basis: .files, files: 5, checked: 0),
                       IntegrityReport(type: "HFS", basis: .files, files: 5, checked: 0),
                       IntegrityReport(type: "xz", basis: .stream, files: 1, checked: 0),
                       IntegrityReport(type: "zip", basis: .files)]
        let findings = reports.map(Checkup.integrityFinding)
        #expect(findings.map(\.severity) == [.fine, .fine, .fine, .info, .info, .info, .info, .info])
        #expect(findings.allSatisfy { $0.isIntegrity && !$0.needsAttention })
        #expect(Set(findings.map(\.detail)).count == findings.count)
        for finding in findings {
            let words = (finding.title + " " + finding.detail).lowercased()
            for claim in ["safe", "secure", "trust", "genuine", "authentic"] { #expect(!words.contains(claim), "\(words)") }
        }
        #expect(findings[0].detail.contains("isn’t a malware scan"))
    }
}

@Suite("Checking the open archive", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct VerifyOpenArchiveTests {
    private func open(_ url: URL, password: String? = nil) async throws -> BrowserModel {
        let listing = try await ArchiveEngine.shared.list(url, password: password)
        return BrowserModel(archive: Archive(listing: listing, url: url), installerCanvas: .ready(nil))
    }

    private func check(_ model: BrowserModel, passwords: PasswordHook = .none) async throws -> VerifyQueue {
        let queue = VerifyQueue()
        queue.passwords = passwords
        queue.enqueue([try #require(model.checkOfSavedArchive())])
        for _ in 0..<1_000 where queue.isActive { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!queue.isActive)
        return queue
    }

    private func integrity(_ archive: Archive) -> [CheckupFinding] { archive.checkup.filter(\.isIntegrity) }

    @Test func theResultGoesToArchiveInfoAndALaterOneReplacesIt() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(.zip)
        let model = try await open(url)
        defer { model.cancelTransfers() }
        #expect(integrity(model.archive).isEmpty)
        _ = try await check(model)
        _ = try await check(model)
        #expect(integrity(model.archive).map(\.severity) == [.fine])

        // Damaged under the open window: the result is the file's, not what the window shows.
        try fixture.damage(url)
        let queue = try await check(model)
        guard case .failed(let failure) = queue.jobs.first?.phase else { Issue.record("Damage passed"); return }
        #expect(failure.kind == .damaged)
        #expect(!integrity(model.archive).contains { $0.severity == .caution })

        let reopened = try await open(url)
        defer { reopened.cancelTransfers() }
        _ = try await check(reopened)
        #expect(integrity(reopened.archive).map(\.severity) == [.caution])
        #expect(integrity(reopened.level.savedArchive).count == 1)
    }

    @Test func unsavedEditsAreLeftAloneAndSaidToBe() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(.zip)
        let bytes = try Data(contentsOf: url)
        let model = try await open(url)
        defer { model.cancelTransfers() }
        model.editSession.delete(["b.bin"])
        try #require(model.editSession.isEdited)
        let queue = try await check(model)
        #expect(queue.jobs.first?.leavesOutEdits == true)
        // The saved file has both files; the edited one would have had one.
        guard case .passed(let report) = queue.jobs.first?.phase else { Issue.record("Not passed"); return }
        #expect(report.files == 2)
        #expect(model.editSession.isEdited && model.editSession.operations.count == 1)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(integrity(model.archive).isEmpty && integrity(model.level.savedArchive).count == 1)
    }

    /// Edited after the first check, then checked again from its row, then closed.
    @Test func checkingAgainAsksTheWindowAnew() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let model = try await open(try await fixture.archive(.zip))
        defer { model.cancelTransfers() }
        let queue = VerifyQueue()
        var isOpen = true
        queue.openRequest = { _ in isOpen ? model.checkOfSavedArchive() : nil }
        func settle() async throws {
            for _ in 0..<1_000 where queue.isActive { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!queue.isActive)
        }
        queue.enqueue([try #require(model.checkOfSavedArchive())])
        try await settle()
        let id = try #require(queue.jobs.first?.id)
        #expect(queue.jobs.first?.leavesOutEdits == false)
        model.editSession.delete(["b.bin"])
        queue.follow(.tryAgain, for: id)
        try await settle()
        #expect(queue.jobs.first?.leavesOutEdits == true)
        isOpen = false
        queue.follow(.tryAgain, for: id)
        try await settle()
        #expect(queue.jobs.first?.leavesOutEdits == false)
        guard case .passed = queue.jobs.first?.phase else { Issue.record("Not passed"); return }
    }

    @Test func aPasswordTypedForTheCheckStaysWithTheWindow() async throws {
        let fixture = try VerifyFixture()
        defer { fixture.cleanUp() }
        let url = try await fixture.archive(.zip, password: "swordfish")
        let model = try await open(url)
        defer { model.cancelTransfers() }
        var purposes: [PasswordHook.Purpose] = []
        var hook = PasswordHook { _, _ in nil }
        hook.ask = { _, purpose, _ in purposes.append(purpose); return "swordfish" }
        _ = try await check(model, passwords: hook)
        #expect(purposes == [.verify] && model.level.password == "swordfish")
        // Known now: no second question.
        _ = try await check(model, passwords: hook)
        #expect(purposes.count == 1)
    }

    @Test func samplesAndUnfinishedListingsHaveNothingToCheck() {
        let sample = BrowserModel(archive: SampleArchive.make())
        defer { sample.cancelTransfers() }
        #expect(!sample.canVerifySavedArchive && sample.checkOfSavedArchive() == nil)
    }
}
