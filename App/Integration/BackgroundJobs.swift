import Foundation

/// One request that runs behind Finder with no window of Stow's (#419): Extract Here, a quick
/// extraction, Quick Compress. Several archives of one request share its row.
struct BackgroundJob: Identifiable, Equatable {
    enum Kind { case extract, compress }

    let id: UUID
    let kind: Kind
    /// The archive being read or made.
    var name: String
    /// Which archive of the request this is.
    var position = 1
    var count = 1
    /// How far this archive has got, from 7-Zip. Nil until it has said something.
    var measured: Double?
    /// Something is being extracted or packed, rather than asked or explained.
    var isWorking = false
    /// It has run long enough to be worth a row.
    var isShown = false
    var isStopping = false

    /// Of the whole request. Its archives count the same, whatever their size.
    var progress: Double {
        (Double(position - 1) + min(1, max(0, measured ?? 0))) / Double(count)
    }

    /// What the row fills its track to. Nil while there's nothing to measure: before 7-Zip's first
    /// number, and after its last, while the files are handed over and put in place.
    var fraction: Double? {
        !isStopping && progress > 0 && progress < 1 ? progress : nil
    }
}

/// The requests running behind Finder: how far they are, whether they've earned a row in the
/// panel, and what its Stop stops.
@Observable
final class BackgroundJobs {
    /// The ones people see: on the Dock icon and, after `delay`, in the panel.
    static let shared: BackgroundJobs = {
        let jobs = BackgroundJobs()
        let presenter = BackgroundProgressPresenter(jobs: jobs)
        jobs.changed = { presenter.update() }
        return jobs
    }()

    /// Long enough that an ordinary archive is done before a panel could flash, and short enough
    /// that nobody wonders whether the click did anything.
    static let delay = Duration.milliseconds(500)

    private(set) var jobs: [BackgroundJob] = []
    var shown: [BackgroundJob] { jobs.filter(\.isShown) }
    /// A question is open, so its job's row has to be gone before the question is up.
    var isAsking: Bool { !questions.isEmpty }

    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private var waits: [BackgroundJob.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var cancels: [BackgroundJob.ID: () -> Void] = [:]
    @ObservationIgnored private var questions: [BackgroundJob.ID: Int] = [:]

    init(delay: Duration = BackgroundJobs.delay) {
        self.delay = delay
    }

    // MARK: - A request

    func begin(_ kind: BackgroundJob.Kind, name: String, count: Int = 1) -> BackgroundJob.ID {
        let job = BackgroundJob(id: UUID(), kind: kind, name: name, count: max(1, count))
        jobs.append(job)
        return job.id
    }

    func end(_ id: BackgroundJob.ID) {
        waits.removeValue(forKey: id)?.cancel()
        questions[id] = nil
        guard jobs.contains(where: { $0.id == id }) else { return }
        jobs.removeAll { $0.id == id }
        changed()
    }

    /// Does one archive's work for the request. Stop cancels it, and refuses the request's next one.
    func run<T: Sendable>(_ id: BackgroundJob.ID, name: String, position: Int = 1,
                          _ work: @escaping (@escaping @Sendable (Double) -> Void) async throws -> T) async throws -> T {
        guard !isStopping(id) else { throw EngineError(.cancelled) }
        update(id) {
            $0.name = name
            $0.position = position
            $0.measured = nil
            $0.isWorking = true
        }
        let task = Task {
            try await work { fraction in
                Task { @MainActor in self.report(id, position: position, fraction) }
            }
        }
        cancels[id] = { task.cancel() }
        showSoon(id)
        defer {
            cancels[id] = nil
            update(id) { $0.isWorking = false }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Stops what's running and leaves the request's other archives alone. The row stays until the
    /// unfinished files are cleaned up.
    func stop(_ id: BackgroundJob.ID) {
        update(id) { $0.isStopping = true }
        cancels[id]?()
    }

    func name(of id: BackgroundJob.ID) -> String { jobs.first { $0.id == id }?.name ?? "" }

    func isStopping(_ id: BackgroundJob.ID) -> Bool {
        jobs.first { $0.id == id }?.isStopping ?? false
    }

    /// A late number from an earlier archive, or from a first try with the wrong password, never
    /// moves the track backwards.
    private func report(_ id: BackgroundJob.ID, position: Int, _ fraction: Double) {
        guard let job = jobs.first(where: { $0.id == id }), job.isWorking, job.position == position,
              fraction > job.measured ?? 0 else { return }
        update(id) { $0.measured = fraction }
    }

    private func showSoon(_ id: BackgroundJob.ID) {
        guard waits[id] == nil, questions[id] == nil, let job = jobs.first(where: { $0.id == id }), !job.isShown else { return }
        waits[id] = Task { [delay] in
            guard (try? await Task.sleep(for: delay)) != nil, !Task.isCancelled else { return }
            waits[id] = nil
            update(id) { $0.isShown = true }
        }
    }

    private func update(_ id: BackgroundJob.ID, _ change: (inout BackgroundJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
        changed()
    }

    // MARK: - Questions

    /// The request the current task works for, so a question asked deep inside it (folder access for
    /// a split archive's parts, a name conflict) puts that request's row away.
    @TaskLocal static var current: Serving?

    struct Serving {
        let jobs: BackgroundJobs
        let id: BackgroundJob.ID

        /// Nothing runs while a question waits, and the question is Stow's to show: the row goes at
        /// once, and comes back if there's still work `delay` after the answer.
        func pause() { jobs.pause(id) }
        func resume() { jobs.resume(id) }
    }

    func serving<T>(_ id: BackgroundJob.ID, _ work: () async -> T) async -> T {
        await Self.$current.withValue(Serving(jobs: self, id: id), operation: work)
    }

    private func pause(_ id: BackgroundJob.ID) {
        guard jobs.contains(where: { $0.id == id }) else { return }
        questions[id, default: 0] += 1
        waits.removeValue(forKey: id)?.cancel()
        update(id) { $0.isShown = false }
    }

    private func resume(_ id: BackgroundJob.ID) {
        guard let open = questions[id] else { return }
        questions[id] = open > 1 ? open - 1 : nil
        if jobs.first(where: { $0.id == id })?.isWorking == true { showSoon(id) }
    }
}
