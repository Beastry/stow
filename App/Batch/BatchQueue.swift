import SwiftUI

/// Several archives extracted one after another into one folder, each into its own (Extract All)
/// place. Conflict answers with "do the same" hold for the whole batch, and keeping or trashing the
/// archives is asked once at the end.
@Observable
final class BatchQueue {
    struct Job: Identifiable, Equatable {
        enum Phase: Equatable {
            case waiting, running(Double), done, failed(Failure), cancelled

            var progress: Double? { if case .running(let fraction) = self { fraction } else { nil } }
        }

        let id = UUID()
        let url: URL
        var destination: URL
        /// The batch's own new folder (#326), shared by its jobs. A retry gets the folder from it,
        /// and it is removed again if nothing ends up in it.
        var resultFolder: ResultFolder.Claim?
        var phase: Phase = .waiting
        var placed: [URL] = []

        var name: String { url.lastPathComponent }
        var isFinished: Bool {
            switch phase {
            case .waiting, .running: false
            case .done, .failed, .cancelled: true
            }
        }
    }

    private(set) var jobs: [Job] = []
    private var worker: Task<Void, Never>?
    private var running: [Job.ID: Task<Extraction.Result, any Error>] = [:]
    /// Open-panel URLs need their scope claimed for reading — and for the Trash afterwards.
    private var scoped: [URL] = []
    /// Batch folders (#326) with jobs enqueued or retried since the last cleanup. Only these are
    /// looked at, so a drain never cleans up after an earlier, settled batch.
    private var unsettled: [ResultFolder.Claim] = []

    /// Opens an archive in Stow's window (set by `AppState`), where its password can be entered.
    var onOpen: ((URL) -> Void)?
    var passwords = PasswordHook.none
    /// A drain's answers to names already taken; tests put their own in.
    var conflicts: () -> ConflictPolicy = { ConflictPolicy() }
    /// Production aftercare remains preference-driven. Tests inject a recorder instead of Trash.
    var aftercare: ([ArchiveAftercare.Source], String) async -> Void = { sources, action in
        _ = await ArchiveAftercare.apply(Preferences.current.afterExtractAll, key: Preferences.Key.afterExtractAll,
                                         sources: sources, action: action)
    }

    var isActive: Bool { jobs.contains { !$0.isFinished } }
    var finishedCount: Int { jobs.filter(\.isFinished).count }

    /// Terminal outcomes are distinct: stopping a job never counts as successful extraction.
    struct Summary {
        var completed = 0
        var stopped = 0
        var failed = 0
        var pending = 0
        var progress = 0.0

        init(_ jobs: [Job]) {
            for job in jobs {
                switch job.phase {
                case .done: completed += 1; progress += 1
                case .cancelled: stopped += 1; progress += 1
                case .failed: failed += 1; progress += 1
                case .waiting: pending += 1
                case .running(let fraction): pending += 1; progress += fraction
                }
            }
            progress /= Double(max(jobs.count, 1))
        }

        var title: String {
            let finished = completed + stopped + failed
            if pending > 0 { return String(localized: "\(finished) of \(finished + pending) archives finished") }
            if stopped == 0, failed == 0 {
                return completed == 1 ? String(localized: "1 archive done") : String(localized: "\(completed) archives done")
            }
            return String(localized: "Completed: \(completed) · Stopped: \(stopped) · Failed: \(failed)")
        }

        var glyph: ActivityGlyph.State {
            if pending > 0 { return .running(progress) }
            if failed > 0 { return .failed }
            if stopped > 0 { return .stopped }
            return .done
        }
    }

    var summary: Summary { Summary(jobs) }

    /// The same file chosen twice is extracted once. `claim`: `destination` is a folder made for
    /// this batch (`ResultFolder`).
    func enqueue(_ urls: [URL], into destination: URL, collectedIn claim: ResultFolder.Claim? = nil) {
        var seen = Set<String>()
        let urls = urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
        for url in urls where url.startAccessingSecurityScopedResource() { scoped.append(url) }
        jobs += urls.map { Job(url: $0, destination: destination, resultFolder: claim) }
        if let claim { unsettle(claim) }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
            // A retry or another drop can arrive while the aftercare prompt is open.
            if self?.jobs.contains(where: { $0.phase == .waiting }) == true { self?.startWorker() }
        }
    }

    /// Design review only: shows rows without running anything.
    func preview(_ rows: [(String, Job.Phase)]) {
        let folder = URL(filePath: "/Users/Shared/Downloads", directoryHint: .isDirectory)
        jobs = rows.map { name, phase in
            var job = Job(url: folder.appending(path: name), destination: folder, phase: phase)
            if phase == .done { job.placed = [folder] }
            return job
        }
    }

    func cancel(_ id: Job.ID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[index].phase == .waiting {
            jobs[index].phase = .cancelled
        } else {
            running[id]?.cancel()
        }
    }

    /// Whether something else that waits comes first.
    func canExtractNext(_ id: Job.ID) -> Bool {
        guard let first = jobs.first(where: { $0.phase == .waiting }) else { return false }
        return first.id != id && jobs.contains { $0.id == id && $0.phase == .waiting }
    }

    /// Ahead of the others that wait (#568). What runs or is finished stays where it is, also when it started
    /// while the menu was open.
    func extractNext(_ id: Job.ID) {
        guard canExtractNext(id), let from = jobs.firstIndex(where: { $0.id == id }),
              let to = jobs.firstIndex(where: { $0.phase == .waiting }) else { return }
        jobs.insert(jobs.remove(at: from), at: to)
    }

    func cancelAll() {
        for job in jobs where !job.isFinished { cancel(job.id) }
    }

    func clearFinished() {
        jobs.removeAll(where: \.isFinished)
    }

    /// A failed archive's one next step.
    func follow(_ action: Failure.Action, for id: Job.ID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        switch action {
        case .tryAgain:
            retry(id)
        case .chooseFolder:
            Task {
                guard let folder = await ExtractDestination.choose(count: 1, near: job.url) else { return }
                update(id) {
                    $0.destination = folder
                    $0.resultFolder = nil
                }
                retry(id)
            }
        case .showInFinder:
            // What came out, when something did.
            NSWorkspace.shared.activateFileViewerSelecting(job.placed.isEmpty ? [job.url] : job.placed)
        case .openInFinder:
            DiskImageCheck.openInFinder(job.url)
        case .openInStow:
            jobs.removeAll { $0.id == id }
            onOpen?(job.url)
        }
    }

    private func retry(_ id: Job.ID) {
        // The first run gave its scope back when the batch finished.
        if let url = jobs.first(where: { $0.id == id })?.url, url.startAccessingSecurityScopedResource() { scoped.append(url) }
        update(id) { $0.phase = .waiting }
        if let claim = jobs.first(where: { $0.id == id })?.resultFolder { unsettle(claim) }
        startWorker()
    }

    func showInFinder(_ id: Job.ID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.placed.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(job.placed)
    }

    private func drain() async {
        let policy = conflicts()
        let session = BatchPasswordSession()
        var extracted: [ArchiveAftercare.Source] = []
        while let next = jobs.first(where: { $0.phase == .waiting }) {
            if let source = await run(next, policy, session) { extracted.append(source) }
        }
        session.clear()
        removeEmptyResultFolders()
        let count = extracted.count
        // A new enqueue during aftercare owns its own grants until its worker finishes.
        let completedScopes = scoped
        scoped.removeAll()
        await aftercare(extracted, count == 1 ? String(localized: "It was extracted.") : String(localized: "All \(count) were extracted."))
        for url in completedScopes { url.stopAccessingSecurityScopedResource() }
        // Results remain available until Clear, including stopped jobs and offscreen rows.
    }

    private func unsettle(_ claim: ResultFolder.Claim) {
        if !unsettled.contains(where: { $0 === claim }) { unsettled.append(claim) }
    }

    /// A batch's own folder goes when all its jobs are finished and nothing was placed in it.
    private func removeEmptyResultFolders() {
        let settled = unsettled.filter { claim in !jobs.contains { $0.resultFolder === claim && !$0.isFinished } }
        for claim in settled { claim.removeIfEmpty() }
        unsettled.removeAll { claim in settled.contains { $0 === claim } }
    }

    /// Only a complete extraction returns a source eligible for cleanup.
    private func run(_ job: Job, _ policy: ConflictPolicy, _ session: BatchPasswordSession) async -> ArchiveAftercare.Source? {
        update(job.id) { $0.phase = .running(0) }
        // A retry after the batch removed its empty folder, or after somebody replaced it: a new
        // numbered folder, never whatever is at the old path now.
        let destination: URL
        do {
            destination = try job.resultFolder?.current() ?? job.destination
        } catch {
            let failure = Failure(EngineError(error), .extract, name: job.name, destination: job.destination)
            ProblemLog.shared.record(failure, in: .batch)
            update(job.id) { $0.phase = .failed(failure) }
            return nil
        }
        if destination != job.destination { update(job.id) { $0.destination = destination } }
        var source: ArchiveAftercare.Source?
        let passwords = passwords
        let task = Task<Extraction.Result, any Error> { [weak self] in
            try await session.retrying(job.url, passwords: passwords) { password in
                let listing = try await ArchiveEngine.shared.list(job.url, password: password)
                var archive = Archive(listing: listing, url: job.url)
                archive.source?.password = password
                archive = await DiskImageAliasLoader.prepare(archive, password: password)
                if Task.isCancelled { throw EngineError(.cancelled) }
                // Listing acquires any required split-folder grant. Capture before extraction,
                // not afterward: replaced archives must never be mistaken for the extracted input.
                source = ArchiveAftercare.Source.capture(job.url, volumes: listing.volumes)
                return try await Extraction.run(archive, selection: nil, to: destination,
                                                options: .current(resolve: policy.resolver), passwords: passwords,
                                                candidates: session.successful) { fraction in
                    Task { @MainActor in self?.advance(job.id, to: fraction) }
                }
            }
        }
        running[job.id] = task
        defer { running[job.id] = nil }
        do {
            let result = try await task.value
            policy.didPlace(result.placement.added)
            let partial = result.shortfall
            if let partial { ProblemLog.shared.record(partial, in: .batch, format: ProblemFormat(fileName: job.name)) }
            update(job.id) {
                $0.placed = result.placed
                $0.phase = partial.map { .failed($0) } ?? .done
            }
            return result.isComplete ? source : nil
        } catch {
            let error = EngineError(error)
            let failure = Failure.reading(job.url, error, .extract, destination: destination)
            if error.failure != .cancelled {
                ProblemLog.shared.record(failure, in: .batch, progress: progress(of: job.id), stopRequested: task.isCancelled)
            }
            update(job.id) { $0.phase = error.failure == .cancelled ? .cancelled : .failed(failure) }
            return nil
        }
    }

    private func advance(_ id: Job.ID, to fraction: Double) {
        update(id) { job in
            if case .running(let current) = job.phase, fraction > current { job.phase = .running(fraction) }
        }
    }

    private func progress(of id: Job.ID) -> Double? { jobs.first { $0.id == id }?.phase.progress }

    private func update(_ id: Job.ID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
    }
}

/// Successful passwords belong to one drain of the queue, never to another batch or a static
/// cache. Validate listing AND extraction before reusing one: a ZIP's public names prove nothing.
final class BatchPasswordSession {
    private(set) var successful: [String] = []

    func clear() { successful.removeAll() }

    /// `known` is a password that already opened this archive.
    func retrying<T>(_ url: URL, known: String? = nil, purpose: PasswordHook.Purpose = .batchExtract, passwords: PasswordHook,
                     _ operation: (String?) async throws -> T) async throws(EngineError) -> T {
        var password: String?
        var refused: Set<String> = []
        var isSaved = false, isTyped = false, hasTyped = false
        while true {
            do {
                if Task.isCancelled { throw EngineError(.cancelled) }
                let result = try await operation(password)
                if Task.isCancelled { throw EngineError(.cancelled) }
                if let password {
                    successful.removeAll { $0 == password }
                    successful.insert(password, at: 0)
                    // One that came from the vault is there already, or was removed meanwhile.
                    if !isSaved { ArchivePasswordVault.remember(password, for: url, isTyped: isTyped) }
                }
                return result
            } catch {
                let error = EngineError(error)
                guard !Task.isCancelled else { throw EngineError(.cancelled) }
                guard error.needsPassword else { throw error }
                // Read now, not when the archive's turn came: another window can save or remove it meanwhile.
                var recalled = ArchivePasswordVault.recalled(for: url)
                if let password {
                    refused.insert(password)
                    if password == recalled { ArchivePasswordVault.forget(password, for: url) }
                }
                if let tried = recalled, refused.contains(tried) { recalled = nil }
                isSaved = false
                isTyped = false
                if let known, !refused.contains(known) {
                    password = known
                    continue
                }
                if let recalled {
                    password = recalled
                    isSaved = true
                    continue
                }
                if let reused = successful.first(where: { !refused.contains($0) }) {
                    password = reused
                    continue
                }
                guard passwords.isWired else { throw error }
                // A Browser request in this session owns its question until answered. Never
                // replace it, and cancellation while waiting must not dismiss somebody else's UI.
                while passwords.isAsking {
                    do { try await Task.sleep(for: .milliseconds(40)) }
                    catch { throw EngineError(.cancelled) }
                }
                if Task.isCancelled { throw EngineError(.cancelled) }
                let question = PasswordHook.Question(archiveName: url.lastPathComponent, purpose: purpose, isRetry: hasTyped,
                                                     vaultURL: url, refused: refused)
                guard let answer = await passwords.answer(question) else { throw EngineError(.cancelled) }
                password = answer.password
                isSaved = answer.isSaved
                isTyped = !answer.isSaved
                if isTyped { hasTyped = true }
            }
        }
    }
}
