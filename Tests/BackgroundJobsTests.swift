import AppKit
import SwiftUI
import Testing
@testable import Stow

/// #419: progress for what runs behind Finder with no window of Stow's.
@MainActor
struct BackgroundJobsTests {
    /// Work that goes on until it's let go or cancelled.
    private final class Gate {
        private(set) var isOpen = false
        private(set) var wasCancelled = false
        private(set) var hasStarted = false
        func open() { isOpen = true }
        func wait() async throws {
            hasStarted = true
            while !isOpen {
                do { try await Task.sleep(for: .milliseconds(2)) } catch {
                    wasCancelled = true
                    throw error
                }
            }
        }
    }

    /// Generous, for a busy machine; returns as soon as `condition` holds.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    // MARK: How far

    @Test func nothingMeasuredMeansNoNumber() {
        var job = BackgroundJob(id: UUID(), kind: .extract, name: "a.7z")
        #expect(job.fraction == nil)
        job.measured = 0
        #expect(job.fraction == nil)
        job.measured = 0.4
        #expect(job.fraction == 0.4)
        // 7-Zip is done; the files are still on their way to the folder.
        job.measured = 1
        #expect(job.fraction == nil)
        #expect(job.progress == 1)
        job.measured = 0.4
        job.isStopping = true
        #expect(job.fraction == nil)
    }

    @Test func severalArchivesFillOneTrack() {
        var job = BackgroundJob(id: UUID(), kind: .extract, name: "a.7z", position: 1, count: 4)
        #expect(job.fraction == nil)
        job.measured = 0.5
        #expect(job.fraction == 0.125)
        // Handing over the first and starting the second don't empty it again.
        job.measured = 1
        #expect(job.fraction == 0.25)
        job.position = 2
        job.measured = nil
        #expect(job.fraction == 0.25)
        job.position = 4
        job.measured = 1
        #expect(job.fraction == nil)
    }

    @Test func dockBadgeCoversWhatIsRunning() {
        #expect(BackgroundProgressPresenter.badge(for: []) == nil)
        let waiting = BackgroundJob(id: UUID(), kind: .extract, name: "a.7z")
        #expect(BackgroundProgressPresenter.badge(for: [waiting]) == nil)
        let half = BackgroundJob(id: UUID(), kind: .extract, name: "b.7z", measured: 0.5, isWorking: true)
        let started = BackgroundJob(id: UUID(), kind: .compress, name: "c.zip", isWorking: true)
        #expect(BackgroundProgressPresenter.badge(for: [waiting, half]) == "50%")
        #expect(BackgroundProgressPresenter.badge(for: [half, started]) == "25%")
    }

    // MARK: When

    @Test func aQuickJobNeverShows() async throws {
        let jobs = BackgroundJobs(delay: .seconds(60))
        var seen = false
        jobs.changed = { [unowned jobs] in seen = seen || !jobs.shown.isEmpty }
        let id = jobs.begin(.extract, name: "a.zip")
        let value = try await jobs.run(id, name: "a.zip") { report in
            report(0.5)
            return 7
        }
        #expect(value == 7)
        jobs.end(id)
        #expect(jobs.jobs.isEmpty)
        #expect(!seen)
        #expect(BackgroundJobs.delay <= .seconds(1))
    }

    @Test func aSlowJobShowsAndGoesWithItsEnd() async throws {
        let jobs = BackgroundJobs(delay: .milliseconds(20)), gate = Gate()
        let id = jobs.begin(.extract, name: "a.7z", count: 2)
        async let first: Void = jobs.run(id, name: "a.7z") { _ in try await gate.wait() }
        #expect(await eventually { jobs.shown.map(\.name) == ["a.7z"] })
        gate.open()
        try await first
        // Between two archives the row stays, and then names the second.
        #expect(jobs.shown.map(\.id) == [id])
        let second = Gate()
        async let next: Void = jobs.run(id, name: "b.7z", position: 2) { _ in try await second.wait() }
        #expect(await eventually { jobs.shown.map(\.name) == ["b.7z"] })
        #expect(jobs.shown.map(\.position) == [2])
        second.open()
        try await next
        jobs.end(id)
        #expect(jobs.jobs.isEmpty)
    }

    @Test func numbersOnlyGoUp() async throws {
        let jobs = BackgroundJobs(delay: .seconds(60)), gate = Gate()
        let id = jobs.begin(.extract, name: "a.7z", count: 2)
        var late: (@Sendable (Double) -> Void)?
        let work = Task {
            try await jobs.run(id, name: "a.7z") { report in
                late = report
                report(0.6)
                try await gate.wait()
            }
        }
        #expect(await eventually { jobs.jobs.first?.measured == 0.6 })
        // A second try, with the right password, starts over.
        late?(0.1)
        late?(0.7)
        #expect(await eventually { jobs.jobs.first?.measured == 0.7 })
        gate.open()
        try await work.value
        // The first archive's last word, arriving during the second.
        let second = Gate()
        let next = Task {
            try await jobs.run(id, name: "b.7z", position: 2) { report in
                late?(0.9)
                report(0.2)
                try await second.wait()
            }
        }
        #expect(await eventually { jobs.jobs.first?.measured == 0.2 })
        second.open()
        try await next.value
    }

    // MARK: Stop

    @Test func stopCancelsTheWorkAndTheRestOfTheRequest() async {
        let jobs = BackgroundJobs(delay: .milliseconds(1)), gate = Gate()
        let id = jobs.begin(.extract, name: "a.7z", count: 2)
        let other = jobs.begin(.compress, name: "b.zip")
        let work = Task { try await jobs.run(id, name: "a.7z") { _ in try await gate.wait() } }
        #expect(await eventually { gate.hasStarted && !jobs.shown.isEmpty })
        jobs.stop(id)
        // Shown until it has cleaned up.
        #expect(jobs.shown.map(\.isStopping) == [true])
        await #expect(throws: (any Error).self) { try await work.value }
        #expect(gate.wasCancelled)
        #expect(jobs.isStopping(id) && !jobs.isStopping(other))
        var started = false
        await #expect(throws: EngineError.self) {
            try await jobs.run(id, name: "b.7z", position: 2) { _ in started = true }
        }
        #expect(!started)
        jobs.end(id)
        #expect(jobs.jobs.map(\.id) == [other])
    }

    // MARK: Questions

    @Test func aQuestionPutsTheRowAwayUntilItsAnswered() async throws {
        let jobs = BackgroundJobs(delay: .milliseconds(20)), question = Gate(), gate = Gate()
        let id = jobs.begin(.extract, name: "a.7z"), other = jobs.begin(.extract, name: "b.7z")
        let asks = Gate()
        async let quiet: Void = jobs.run(other, name: "b.7z") { _ in try await gate.wait() }
        let work = Task {
            await jobs.serving(id) {
                try? await jobs.run(id, name: "a.7z") { _ in
                    try await asks.wait()
                    // What every question of Stow's does, however deep inside the work it's asked.
                    BackgroundJobs.current?.pause()
                    defer { BackgroundJobs.current?.resume() }
                    try await question.wait()
                }
            }
        }
        #expect(await eventually { jobs.shown.count == 2 })
        asks.open()
        #expect(await eventually { question.hasStarted })
        #expect(jobs.isAsking)
        #expect(jobs.shown.map(\.id) == [other])
        question.open()
        _ = await work.value
        #expect(!jobs.isAsking)
        gate.open()
        try await quiet
        #expect(BackgroundJobs.current == nil)
    }

    @Test func theRowComesBackIfWorkGoesOnAfterTheAnswer() async {
        let jobs = BackgroundJobs(delay: .milliseconds(20)), gate = Gate()
        let id = jobs.begin(.extract, name: "a.7z")
        let work = Task {
            await jobs.serving(id) {
                try? await jobs.run(id, name: "a.7z") { _ in
                    BackgroundJobs.current?.pause()
                    BackgroundJobs.current?.resume()
                    try await gate.wait()
                }
            }
        }
        #expect(await eventually { jobs.shown.map(\.id) == [id] })
        gate.open()
        _ = await work.value
        // A failure explained after the work: nothing runs, so nothing comes back.
        let serving = BackgroundJobs.Serving(jobs: jobs, id: id)
        serving.pause()
        serving.resume()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(jobs.shown.isEmpty)
    }

    // MARK: Through Finder's actions

    private struct StuckPacker: ArchivePacking {
        func pack(_ items: [URL], options: PackOptions, to archive: URL,
                  onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> [URL] {
            onProgress(0.3)
            do { try await Task.sleep(for: .seconds(60)) } catch { throw EngineError(.cancelled) }
            return []
        }
    }

    @Test func quickCompressShowsAndStops() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: file)
        let jobs = BackgroundJobs(delay: .milliseconds(20)), actions = SystemActions(jobs: jobs)
        actions.packer = StuckPacker()
        actions.perform(.quickCompress, on: [file])
        #expect(await eventually { jobs.shown.first?.fraction == 0.3 })
        let job = try #require(jobs.shown.first)
        #expect(job.kind == .compress)
        #expect(job.name.hasPrefix("notes"))
        #expect(actions.pendingRequests == 1)
        jobs.stop(job.id)
        #expect(await eventually { jobs.jobs.isEmpty && actions.pendingRequests == 0 })
        #expect(folder.contents() == ["notes.txt"])
    }

    // MARK: The panel

    /// Finder stays the active app (#413, #417): the panel can't take the keyboard, and a click on
    /// Stop neither activates Stow nor is spent on trying to.
    @Test func thePanelNeverTakesOver() throws {
        let panel = BackgroundProgressPanel(content: BackgroundProgressView(jobs: [], stop: { _ in }))
        #expect(!panel.canBecomeKey && !panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(!panel.hidesOnDeactivate && !panel.canHide)
        #expect(panel.level == .floating)
        // Every view a click can land on, down to the hosting view.
        let host = try #require(panel.contentView?.subviews.first)
        #expect(host.acceptsFirstMouse(for: nil))
        panel.setContentSize(CGSize(width: 376, height: 126))
        #expect(host.frame.size == CGSize(width: 376, height: 126))
        #expect(!ApplicationLifecycle.countsAsWorkWindow(panel))
        #expect(!BackgroundProgressPanel.isAlone(among: [panel]))
        #expect(Prompts.sheetParent(current: [panel, nil], windows: [panel]) == nil)
    }

    @Test func thePanelFollowsTheRows() async throws {
        let jobs = BackgroundJobs(delay: .milliseconds(10)), presenter = BackgroundProgressPresenter(jobs: jobs)
        jobs.changed = { presenter.update() }
        defer { presenter.panel?.orderOut(nil) }
        let wasActive = NSApp.isActive, gates = [Gate(), Gate()]
        let ids = ["a.7z", "b.7z"].map { jobs.begin(.extract, name: $0) }
        let first = Task { try await jobs.run(ids[0], name: "a.7z") { _ in try await gates[0].wait() } }
        #expect(await eventually { presenter.rows.map(\.name) == ["a.7z"] })
        let panel = try #require(presenter.panel)
        #expect(panel.isVisible && !panel.isKeyWindow && NSApp.isActive == wasActive)
        #expect(BackgroundProgressPanel.isAlone(among: [panel]))
        let height = panel.frame.height
        let second = Task { try await jobs.run(ids[1], name: "b.7z") { _ in try await gates[1].wait() } }
        #expect(await eventually { presenter.rows.count == 2 })
        #expect(panel.frame.height > height)
        // A question puts away its own row only, and at once.
        let asking = BackgroundJobs.Serving(jobs: jobs, id: ids[1])
        asking.pause()
        #expect(presenter.rows.map(\.name) == ["a.7z"] && panel.isVisible && panel.frame.height == height)
        asking.resume()
        #expect(await eventually { presenter.rows.count == 2 })
        // One goes: the window keeps its room until the row has faded, then closes up.
        gates[1].open()
        try await second.value
        jobs.end(ids[1])
        #expect(await eventually { panel.frame.height == height })
        #expect(presenter.rows.map(\.name) == ["a.7z"])
        // A question may hold the main thread, so the panel is gone before it's asked.
        let serving = BackgroundJobs.Serving(jobs: jobs, id: ids[0])
        serving.pause()
        #expect(presenter.rows.isEmpty && !panel.isVisible)
        serving.resume()
        #expect(await eventually { panel.isVisible && presenter.rows.count == 1 })
        #expect(await eventually { panel.frame.height == height })
        gates[0].open()
        try await first.value
        jobs.end(ids[0])
        // Going, the card must not stretch the window: that ended in a layout loop.
        var tallest = height
        #expect(await eventually { tallest = max(tallest, panel.frame.height); return !panel.isVisible })
        #expect(tallest == height)
        #expect(NSApp.dockTile.badgeLabel == nil)
    }

    /// The whole way from a click to the cancelled work, with Finder in front and the panel not key.
    @Test func oneClickOnStopStops() async throws {
        let jobs = BackgroundJobs(delay: .milliseconds(10)), presenter = BackgroundProgressPresenter(jobs: jobs), gate = Gate()
        jobs.changed = { presenter.update() }
        defer { presenter.panel?.orderOut(nil) }
        let id = jobs.begin(.extract, name: "a.7z")
        let work = Task { try await jobs.run(id, name: "a.7z") { _ in try await gate.wait() } }
        #expect(await eventually { presenter.rows.count == 1 })
        let panel = try #require(presenter.panel)
        try await Task.sleep(for: .milliseconds(400))
        // Stop's glyph, at the row's trailing end.
        let point = CGPoint(x: panel.frame.width - BackgroundProgressView.shadowMargin - (Space.m + 2) - 7, y: panel.frame.height / 2)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            panel.sendEvent(event)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await eventually { gate.wasCancelled })
        #expect(!panel.isKeyWindow)
        gate.open()
        _ = await work.result
        jobs.end(id)
    }

    @Test func moreThanFourShareALine() async {
        let jobs = BackgroundJobs(delay: .milliseconds(10)), presenter = BackgroundProgressPresenter(jobs: jobs)
        jobs.changed = { presenter.update() }
        let gate = Gate()
        let ids = (1...6).map { jobs.begin(.extract, name: "\($0).7z") }
        let work = ids.map { id in Task { try await jobs.run(id, name: "\(id).7z") { _ in try await gate.wait() } } }
        #expect(await eventually { presenter.rows.count == BackgroundProgressView.visibleRows && presenter.more == 2 })
        for id in ids[0...1] { jobs.end(id) }
        #expect(await eventually { presenter.rows.map(\.id) == Array(ids[2...]) && presenter.more == 0 })
        gate.open()
        for task in work { try? await task.value }
        for id in ids { jobs.end(id) }
        #expect(await eventually { presenter.panel?.isVisible == false })
    }

    @Test func thePanelStandsInTheBottomCorner() {
        let panel = BackgroundProgressPanel(content: EmptyView())
        let visible = CGRect(x: 100, y: 80, width: 1200, height: 700)
        panel.place(in: visible, size: CGSize(width: 376, height: 130))
        let glass = panel.frame.insetBy(dx: BackgroundProgressView.shadowMargin, dy: BackgroundProgressView.shadowMargin)
        #expect(visible.maxX - glass.maxX == Space.l)
        #expect(glass.minY - visible.minY == Space.l)
        // Taller: it grows up from the same corner.
        panel.place(in: visible, size: CGSize(width: 376, height: 190))
        #expect(panel.frame.minY == visible.minY - BackgroundProgressView.shadowMargin + Space.l)
        #expect(panel.frame.height == 190)
    }
}
