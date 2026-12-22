import SwiftUI

/// Saved archives read against their own checksums, one after another (#447). Nothing is written:
/// no destination, no cleanup afterwards, and the archives stay as they are. Every archive ends in
/// its own result, and none of them stops the rest.
@Observable
final class VerifyQueue {
    /// What to check: a file, or the file of the archive a window has open.
    struct Request {
        var url: URL
        /// The window's archive has edits that aren't in the file yet.
        var leavesOutEdits = false
        /// The password that opened it.
        var password: String?
        /// Asked for the open archive, whose window keeps a password that works.
        var isOpen = false
        /// Told what the check found, for the window's Archive Info.
        var onResult: ((_ result: Job.Phase, _ password: String?) -> Void)?
    }

    struct Job: Identifiable, Equatable {
        enum Phase: Equatable {
            case waiting, running(Double)
            /// Read to the end without errors; the report says how much of it had a checksum.
            case passed(IntegrityReport)
            case failed(Failure)
            /// Stow can't read it well enough to tell: no archive, or a method it has no decoder for.
            case unsupported(Failure)
            case cancelled

            var progress: Double? { if case .running(let fraction) = self { fraction } else { nil } }
        }

        let id = UUID()
        let url: URL
        var leavesOutEdits = false
        var phase: Phase = .waiting

        var name: String { url.lastPathComponent }
        var isFinished: Bool {
            switch phase {
            case .waiting, .running: false
            case .passed, .failed, .unsupported, .cancelled: true
            }
        }
        /// The one next step its result offers.
        var action: Failure.Action? {
            switch phase {
            case .waiting, .running: nil
            case .passed: .showInFinder
            case .failed(let failure), .unsupported(let failure): failure.action
            case .cancelled: .tryAgain
            }
        }
    }

    private(set) var jobs: [Job] = []
    @ObservationIgnored private var requests: [Job.ID: Request] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var running: [Job.ID: Task<Checked, any Error>] = [:]
    /// Open-panel URLs need their scope claimed for reading.
    @ObservationIgnored private var scoped: [URL] = []

    @ObservationIgnored var passwords = PasswordHook.none
    /// Asks for access to a file Stow may not read (set by `AppState`).
    @ObservationIgnored var access: (URL) async throws -> SourceReadAccess.Grant? = { _ in nil }
    /// The request for an archive that's open in a window now (set by `AppState`). A check waits its
    /// turn and can be repeated, and the window may have been edited, saved or closed meanwhile.
    @ObservationIgnored var openRequest: ((URL) -> Request?)?

    typealias Check = (URL, _ password: String?, _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> IntegrityReport
    /// Tests hold a check open here; the app always runs the engine's.
    @ObservationIgnored var check: Check = { try await ArchiveCheck.run($0, password: $1, onProgress: $2) }

    private typealias Checked = (report: IntegrityReport, password: String?)

    var isActive: Bool { jobs.contains { !$0.isFinished } }

    struct Summary: Equatable {
        var passed = 0, failed = 0, unsupported = 0, stopped = 0, pending = 0
        /// Every pass compared everything with a checksum.
        var isFullyCompared = true
        var progress = 0.0

        init(_ jobs: [Job]) {
            for job in jobs {
                switch job.phase {
                case .waiting: pending += 1
                case .running(let fraction): pending += 1; progress += fraction
                case .passed(let report):
                    passed += 1
                    if report.coverage != .all { isFullyCompared = false }
                case .failed: failed += 1
                case .unsupported: unsupported += 1
                case .cancelled: stopped += 1
                }
            }
            progress = (progress + Double(jobs.count - pending)) / Double(max(jobs.count, 1))
        }

        var finished: Int { passed + failed + unsupported + stopped }
    }

    var summary: Summary { Summary(jobs) }

    /// An archive that is already waiting or being read isn't added twice; an earlier result for the
    /// same file gives way to the new one.
    func enqueue(_ new: [Request]) {
        for request in new {
            let path = request.url.standardizedFileURL.path
            guard !jobs.contains(where: { !$0.isFinished && $0.url.standardizedFileURL.path == path }) else { continue }
            forget { $0.isFinished && $0.url.standardizedFileURL.path == path }
            let job = Job(url: request.url, leavesOutEdits: request.leavesOutEdits)
            requests[job.id] = request
            claim(request.url)
            jobs.append(job)
        }
        startWorker()
    }

    func cancel(_ id: Job.ID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        if job.phase == .waiting { update(id) { $0.phase = .cancelled } } else { running[id]?.cancel() }
    }

    func cancelAll() {
        for job in jobs where !job.isFinished { cancel(job.id) }
    }

    func clearFinished() { forget(where: \.isFinished) }

    /// A result's one next step.
    func follow(_ action: Failure.Action, for id: Job.ID) {
        guard let job = jobs.first(where: { $0.id == id }), job.isFinished else { return }
        switch action {
        case .tryAgain:
            claim(job.url)
            update(id) { $0.phase = .waiting }
            startWorker()
        case .openInFinder: NSWorkspace.shared.open(job.url)
        case .showInFinder, .openInStow, .chooseFolder: NSWorkspace.shared.activateFileViewerSelecting([job.url])
        }
    }

    /// Design review only: shows rows without reading anything.
    func preview(_ rows: [(String, Job.Phase)], leavingOutEdits: Bool = false) {
        jobs = rows.map { Job(url: URL(filePath: "/Users/Shared/Downloads/" + $0), leavesOutEdits: leavingOutEdits, phase: $1) }
    }

    // MARK: - Work

    private func startWorker() {
        guard worker == nil, jobs.contains(where: { $0.phase == .waiting }) else { return }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
            self?.startWorker()
        }
    }

    private func drain() async {
        let session = BatchPasswordSession()
        while let next = jobs.first(where: { $0.phase == .waiting }) { await run(next, session) }
        session.clear()
        let finished = scoped
        scoped = []
        for url in finished { url.stopAccessingSecurityScopedResource() }
    }

    private func run(_ job: Job, _ session: BatchPasswordSession) async {
        guard let request = renewed(job) else { return update(job.id) { $0.phase = .cancelled } }
        update(job.id) {
            $0.leavesOutEdits = request.leavesOutEdits
            $0.phase = .running(0)
        }
        // Skipping the password question leaves the archive unchecked for want of a password.
        var refusal: EngineError?
        let passwords = passwords, access = access, check = check
        let task = Task<Checked, any Error> { [weak self] in
            let grant = try await access(job.url)
            defer { grant?.release() }
            try await CloudPlaceholder.waitForDownload(job.url) { _ in }
            try await DownloadCheck.waitUntilComplete(job.url)
            return try await session.retrying(job.url, known: request.password, purpose: request.isOpen ? .verify : .batchVerify,
                                              passwords: passwords) { password in
                do {
                    let report = try await check(job.url, password) { fraction in
                        Task { @MainActor in self?.advance(job.id, to: fraction) }
                    }
                    return (report, password)
                } catch {
                    let error = EngineError(error)
                    if error.needsPassword { refusal = error }
                    throw error
                }
            }
        }
        running[job.id] = task
        defer { running[job.id] = nil }
        do {
            let (report, password) = try await task.value
            finish(job.id, .passed(report), password)
        } catch {
            var error: any Error = error
            if EngineError(error).failure == .cancelled || error is CancellationError {
                guard !task.isCancelled, let refusal else { return update(job.id) { $0.phase = .cancelled } }
                error = refusal
            }
            let failure = Self.failure(error, for: job.url)
            ProblemLog.shared.record(failure, in: .verify, progress: progress(of: job.id), stopRequested: task.isCancelled)
            finish(job.id, [.notAnArchive, .unsupportedMethod].contains(failure.kind) ? .unsupported(failure) : .failed(failure))
        }
    }

    /// The job's request as things are when its turn comes.
    private func renewed(_ job: Job) -> Request? {
        guard var request = requests[job.id] else { return nil }
        if let openRequest {
            if let open = openRequest(job.url) { request = open } else { request.leavesOutEdits = false }
            requests[job.id] = request
        }
        return request
    }

    private func finish(_ id: Job.ID, _ result: Job.Phase, _ password: String? = nil) {
        update(id) { $0.phase = result }
        requests[id]?.onResult?(result, password)
    }

    /// Disk images Stow can't read (encrypted, unusual formats) say so in the words opening one uses.
    private static func failure(_ error: any Error, for url: URL) -> Failure {
        let failure = Failure(error, .verify, name: url.lastPathComponent)
        guard failure.kind == .notAnArchive, DiskImageCheck.isDiskImage(url) else { return failure }
        var explained = Failure(kind: .notAnArchive, title: String(localized: "Stow can’t look inside “\(url.lastPathComponent)”"),
                                advice: DiskImageCheck.explain(EngineError(error), for: url).message,
                                action: .openInFinder, code: failure.code)
        explained.diagnostic = failure.diagnostic
        explained.facts = failure.facts
        return explained
    }

    private func advance(_ id: Job.ID, to fraction: Double) {
        update(id) { job in
            if case .running(let current) = job.phase, fraction > current { job.phase = .running(fraction) }
        }
    }

    private func claim(_ url: URL) {
        if url.startAccessingSecurityScopedResource() { scoped.append(url) }
    }

    private func forget(where matches: (Job) -> Bool) {
        for job in jobs where matches(job) { requests[job.id] = nil }
        jobs.removeAll(where: matches)
    }

    private func progress(of id: Job.ID) -> Double? { jobs.first { $0.id == id }?.phase.progress }

    private func update(_ id: Job.ID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
    }
}

/// One check of one saved archive, through the engine's own test (`ArchiveEngine.verify`).
enum ArchiveCheck {
    /// The result has to describe one file. The archive (every part of a split one) is identified
    /// before and after; when that differs, whatever 7-Zip said belongs to neither version.
    static func run(_ url: URL, password: String? = nil, onProgress: @escaping @Sendable (Double) -> Void = { _ in },
                    using verify: VerifyQueue.Check = { try await ArchiveEngine.shared.verify($0, password: $1, onProgress: $2) })
        async throws(EngineError) -> IntegrityReport {
        let files = try await ArchiveEngine.parts(of: url)
        let before = await identities(files)
        let result: Result<IntegrityReport, EngineError>
        do { result = .success(try await verify(url, password, onProgress)) }
        catch { result = .failure(EngineError(error)) }
        if Task.isCancelled { throw EngineError(.cancelled) }
        if await identities(files) != before, !files.contains(where: isOutOfReach) { throw EngineError(.changedOnDisk) }
        return try result.get()
    }

    /// Reads the ends of every file, so away from the main actor.
    @concurrent
    private nonisolated static func identities(_ files: [URL]) async -> [FileIdentity?] {
        files.map { try? FileIdentity(of: $0) }
    }

    /// The window that had access to it closed meanwhile. That says nothing about the file.
    private static func isOutOfReach(_ url: URL) -> Bool {
        OtherAppFiles.readError(url).map { $0 == EACCES || $0 == EPERM } ?? false
    }
}
