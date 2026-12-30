import AppKit
import Synchronization

/// Drives Stow's real windows through very large archives and says how long each step took, how long
/// the window didn't answer, and how much memory it had. `scripts/measure-speed.sh` starts a copy with
///
///     -StowSpeedRun <folder> -StowSpeedRunSteps open,browse,search -StowExtractFolder <folder>/Out/Extracted
///
/// `<folder>` holds the archive as `Archive.<extension>`, and `Loose/` for packing. `-StowSpeedRunPassword`
/// answers the archive's question, once and at once: people's time to type isn't Stow's. For every step it
/// prints `speed-run <step> done=<ms> stall=<ms> peak=<MB> now=<MB>`: until the main thread had
/// nothing left to do, the longest it kept an event waiting, and Stow's memory at its highest and at
/// the end. Nothing here runs without the argument.
@MainActor
enum SpeedRun {
    static func start(app: AppState) {
        let defaults = UserDefaults.standard
        guard let path = defaults.string(forKey: "StowSpeedRun") else { return }
        let steps = (defaults.string(forKey: "StowSpeedRunSteps") ?? "open")
            .split(separator: ",").compactMap { SpeedRunSession.Step(rawValue: String($0)) }
        let session = SpeedRunSession(app: app, folder: URL(filePath: path, directoryHint: .isDirectory), steps: steps)
        Task { await session.run() }
    }
}

/// Asks the main thread for a sign of life every few milliseconds, from a thread of its own.
nonisolated private final class MainThreadWatch: Sendable {
    struct Reading {
        /// The longest a sign took: what a click or a key would have waited.
        var stall = Duration.zero
        var peak: UInt64 = 0
        /// When it last had more to do than a frame's work.
        var lastBusy = ContinuousClock.now
    }

    private let reading = Mutex(Reading())

    init() {
        let thread = Thread { [weak self] in
            let answered = DispatchSemaphore(value: 0)
            while let self {
                let asked = ContinuousClock.now
                DispatchQueue.main.async { answered.signal() }
                while answered.wait(timeout: .now() + .milliseconds(20)) == .timedOut { self.note(.now - asked) }
                self.note(.now - asked)
                usleep(3_000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func note(_ wait: Duration) {
        let footprint = MemoryRun.physicalFootprint()
        reading.withLock {
            $0.stall = max($0.stall, wait)
            $0.peak = max($0.peak, footprint)
            if wait > .milliseconds(16) { $0.lastBusy = .now }
        }
    }

    func begin() { reading.withLock { $0 = Reading() } }
    var current: Reading { reading.withLock { $0 } }
}

@MainActor
struct SpeedRunSession {
    enum Step: String {
        case open, browse, sort, search, selection, extract, stop, extractFolder, verify, edit, pack, rounds
    }

    let app: AppState
    let folder: URL
    let steps: [Step]
    private let watch = MainThreadWatch()

    func run() async {
        guard let archive = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .filter({ $0.lastPathComponent.hasPrefix("Archive.") }).min(by: { $0.path < $1.path }) else { return finish("no archive") }
        await settle(.seconds(3))
        if let started = LaunchTiming.processStart() {
            report("launch", "window=\(Int(Date.now.timeIntervalSince(started) * 1000) - 3_000)")
        }
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return finish("the display is asleep") }
        for step in steps {
            switch step {
            case .pack: await pack()
            case .rounds: await rounds(archive)
            default:
                if session.browser == nil {
                    guard await open(archive) else { return finish("it didn't open") }
                }
                guard let model = session.browser else { return finish("no browser") }
                if let password = LaunchArguments.string("StowSpeedRunPassword") {
                    model.passwords = PasswordHook { _, isRetry in isRetry ? nil : password }
                }
                switch step {
                case .browse: await browse(model)
                case .sort: await sort(model)
                case .search: await search(model)
                case .selection: await selection(model)
                case .extract: await extract("extract-all") { model.extractAll() } until: { model.activity?.phase == .done }
                case .stop: await stop(model)
                case .extractFolder: await extractFolder(model)
                case .verify: await verify(model)
                case .edit: await edit(model)
                default: break
                }
            }
        }
        finish(nil)
    }

    /// The open archive's, and the welcome's without one.
    private var session: AppState { app.mostRecentArchiveSession }

    // MARK: - Steps

    private func open(_ archive: URL, _ label: String = "open") async -> Bool {
        let started = ContinuousClock.now
        watch.begin()
        app.openInBrowser(archive)
        guard await until({ session.browser?.visibleEntries.isEmpty == false || session.openFailure != nil }, timeout: .seconds(300)) else { return false }
        await settle(.zero)
        let first = ContinuousClock.now - started
        guard await until({ session.browser?.isListing == false && !session.isOpening }, timeout: .seconds(300)) else { return false }
        let full = ContinuousClock.now - started
        await quiet(started, label, "first=\(first.ms) full=\(full.ms) files=\(session.browser?.archive.files.count ?? 0)")
        return true
    }

    /// Every view on the folder with the most in it, sorting there, and going in and out.
    private func browse(_ model: BrowserModel) async {
        let big = biggestFolder(of: model), parent = ArchiveEntry.parent(of: big)
        model.viewMode = .grid
        await settle(.milliseconds(500))
        await measure("grid-folder") { model.navigate(to: big) }
        await measure("grid-to-list") { model.viewMode = .list }
        await measure("list-to-columns") { model.viewMode = .columns }
        await measure("columns-to-grid") { model.viewMode = .grid }
        model.viewMode = .list
        await quiet(.now, nil)
        for column in [ListSort.Column.size, .kind, .modified, .name] {
            await measure("sort-\(column.rawValue)") { model.sortList(by: ListSort(column)) }
        }
        await measure("list-back") { model.goBack() }
        await measure("list-folder") { model.navigate(to: big) }
        await measure("list-up") { model.goUp() }
        model.navigate(to: parent)
        await quiet(.now, nil)
        if let entry = model.archive.entry(at: big) {
            await measure("open-in-place") { model.setOpenInPlace(true, [entry]) }
            await measure("close-in-place") { model.setOpenInPlace(false, [entry]) }
        }
        await measure("list-scroll") {}
        model.viewMode = .columns
        await quiet(.now, nil)
        if let entry = model.archive.entry(at: big) { await measure("columns-folder") { model.columnSelect(entry) } }
        model.viewMode = .grid
        model.navigate(to: "")
        await quiet(.now, nil)
    }

    /// With something selected, which stays in sight however far it moves.
    private func sort(_ model: BrowserModel) async {
        model.viewMode = .list
        model.navigate(to: biggestFolder(of: model))
        await quiet(.now, nil)
        for (label, count) in [("none", 0), ("one", 1), ("all", Int.max)] {
            model.select(Set(model.visibleEntries.suffix(count).map(\.id)))
            await quiet(.now, nil)
            for round in 1...3 {
                await measure("sort-size-\(label)-selected-\(round)") { model.sortList(by: ListSort(.size)) }
                await measure("sort-name-\(label)-selected-\(round)") { model.sortList(by: .standard) }
            }
        }
        // Far down a long list, where macOS has every row above to think about.
        model.sortList(by: .standard)
        await quiet(.now, nil)
        for id in model.visibleEntries.suffix(3).map(\.id) {
            model.scrollTarget = model.visibleEntries.last?.id
            await quiet(.now, nil)
            await measure("far-down-select") { model.select([id]) }
        }
        await measure("far-down-arrow-key") { model.move(.up) }
        if let id = model.visibleEntries.last?.id {
            model.select([id])
            await quiet(.now, nil)
            await measure("far-down-rename") { model.editSession.rename(id, to: "IMG_x.jpg") }
            await measure("far-down-undo") { model.editingUndoManager.undo() }
        }
        model.select([])
        model.viewMode = .grid
        model.navigate(to: "")
        await quiet(.now, nil)
    }

    private func selection(_ model: BrowserModel) async {
        let big = biggestFolder(of: model)
        for mode in [BrowserModel.ViewMode.grid, .list, .columns] {
            model.viewMode = mode
            model.navigate(to: big)
            await quiet(.now, nil)
            if mode == .columns, let first = model.visibleEntries.first {
                model.columnSelect(first)
                await quiet(.now, nil)
            }
            await measure("select-all-\(mode.rawValue)") { model.selectAll() }
            await measure("arrow-key-\(mode.rawValue)") { model.move(.down) }
            await measure("select-none-\(mode.rawValue)") { model.select([]) }
        }
        model.viewMode = .grid
        model.navigate(to: "")
        await quiet(.now, nil)
    }

    /// Typing at a quick pace, a letter at a time, and clearing it again, in icons and in the list.
    private func search(_ model: BrowserModel) async {
        for mode in [BrowserModel.ViewMode.grid, .list] {
            model.viewMode = mode
            await quiet(.now, nil)
            for word in ["img_0", "parser", "js"] {
                watch.begin()
                var started = ContinuousClock.now
                for end in word.indices {
                    started = .now
                    model.query = String(word[...end])
                    await settle(.milliseconds(90))
                }
                _ = await until({ model.level.search.isComplete && model.indexingProgress == nil && !model.visibleEntries.isEmpty }, timeout: .seconds(120))
                await quiet(started, "search-\(mode.rawValue)-\(word)", "found=\(model.visibleEntries.count)")
            }
            await measure("search-clear-\(mode.rawValue)") { model.query = "" }
        }
        model.viewMode = .grid
        await quiet(.now, nil)
    }

    private func extract(_ label: String, _ start: () -> Void, until done: @escaping () -> Bool) async {
        // On the clock of `ExtractionSteps`, so that its steps can be told apart from the last extraction's.
        session.browser?.dismissActivity() // Or the last one's "done" would count for this one.
        let started = ContinuousClock.now, clock = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        watch.begin()
        start()
        let isDone = await until(done, timeout: .seconds(900)), finished = (ContinuousClock.now - started).ms
        let (files, bytes) = outputSize
        await quiet(started, label, "\(isDone ? "finished" : "stuck")=\(finished) files=\(files) bytes=\(bytes) clock=\(clock)")
        clearOutput()
    }

    private func stop(_ model: BrowserModel) async {
        // While the engine unpacks, and late, when the files are on their way to the folder.
        for (label, delay, share) in [("1s", 1.0, 0.0), ("6s", 6, 0), ("late", 0, 0.8)] {
            _ = await until({ !model.isRunningStep }, timeout: .seconds(30))
            model.dismissActivity()
            watch.begin()
            model.extractAll()
            await settle(.seconds(delay))
            _ = await until({ !model.isRunningStep || (model.activity?.phase.progress ?? 0) >= share }, timeout: .seconds(300))
            // Done already: a few big files take only seconds.
            guard model.isRunningStep else { clearOutput(); continue }
            let progress = model.activity?.phase.progress ?? -1
            let started = ContinuousClock.now
            model.cancelActivity()
            _ = await until({ !model.isRunningStep }, timeout: .seconds(120))
            let gone = (ContinuousClock.now - started).ms
            // Nothing is left behind once the staging folder has gone.
            _ = await until({ outputIsEmpty }, timeout: .seconds(120))
            await quiet(started, "stop-\(label)", "at=\(Int(progress * 100))% capsule=\(gone) cleaned=\((ContinuousClock.now - started).ms)")
        }
        clearOutput()
    }

    private func extractFolder(_ model: BrowserModel) async {
        let big = biggestFolder(of: model)
        model.viewMode = .list
        model.navigate(to: ArchiveEntry.parent(of: big), selecting: [big])
        await quiet(.now, nil)
        await extract("extract-folder") { model.run(.extract) } until: { model.activity?.phase == .done }
        model.dismissActivity()
        // Many folders at once, each with its own files.
        let folders = model.archive.children(of: "Project/packages").prefix(1_500).map(\.path)
        guard !folders.isEmpty else { return }
        model.navigate(to: "Project/packages", selecting: Set(folders))
        await quiet(.now, nil)
        await extract("extract-\(folders.count)-folders") { model.run(.extract) } until: { model.activity?.phase == .done }
        model.dismissActivity()
        model.navigate(to: "")
    }

    private func verify(_ model: BrowserModel) async {
        let started = ContinuousClock.now
        watch.begin()
        session.verifyOpenArchive()
        _ = await until({ session.verify.jobs.first?.isFinished == true }, timeout: .seconds(600))
        await quiet(started, "verify", "finished=\((ContinuousClock.now - started).ms)")
        session.verify.clearFinished()
    }

    private func edit(_ model: BrowserModel) async {
        guard model.editSession.format != nil, let file = model.archive.files.first(where: { $0.name == "Notes.txt" }) else { return }
        model.viewMode = .list
        model.navigate(to: file.parent, selecting: [file.path])
        await quiet(.now, nil)
        await measure("edit-rename") { model.editSession.rename(file.path, to: "Renamed.txt") }
        await measure("edit-undo") { model.editingUndoManager.undo() }
        await measure("edit-delete") { model.editSession.delete([file.path]) }
        let started = ContinuousClock.now
        watch.begin()
        let saved = await model.saveEdits()
        await quiet(started, "edit-save", "saved=\(saved) finished=\((ContinuousClock.now - started).ms)")
        model.navigate(to: "")
    }

    private func pack() async {
        let source = folder.appending(path: "Loose", directoryHint: .isDirectory)
        watch.begin()
        var started = ContinuousClock.now
        app.pack([source])
        guard await until({ session.packRequest != nil }, timeout: .seconds(120)) else { return report("pack-sheet", "failed") }
        await quiet(started, "pack-sheet", "opened=\((ContinuousClock.now - started).ms)")
        session.packRequest = nil
        await quiet(.now, nil)
        guard let request = try? await PackRequest.gather([source], exclusions: .load()) else { return }
        // What the window does when someone picks another audience.
        for audience in [Audience.windows, .mac, .linux] {
            var options = PackOptions()
            options.setAudience(audience)
            await measure("pack-report-\(audience.rawValue)") { _ = request.report(options: options) }
        }
        for format in [PackFormat.zip, .sevenZip, .tarGz] {
            var options = PackOptions()
            options.setAudience(.mac)
            options.format = format
            let report = Compatibility.report(for: request.files, options: options, password: "")
            let create = CreateRequest(operationID: UUID().uuidString, archiveName: "Packed", format: format, level: .fastest,
                                       password: nil, volumeSize: nil, keepsMacMetadata: options.effectiveKeepsMacMetadata, verify: false,
                                       threads: options.effectiveThreads(global: PackPreferences.threads))
            watch.begin()
            started = .now
            session.packing.start(.init(items: report.items, totalBytes: report.totalBytes, attributes: options.effectiveKeepsMacMetadata,
                                    request: create, name: "Packed", destination: folder.appending(path: "Out", directoryHint: .isDirectory)))
            _ = await until({ session.packing.activity?.phase == .done }, timeout: .seconds(900))
            await quiet(started, "pack-\(format.rawValue)", "finished=\((ContinuousClock.now - started).ms)")
            session.packing.dismiss()
            await settle(.seconds(1))
        }
        for file in (try? FileManager.default.contentsOfDirectory(at: folder.appending(path: "Out"), includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent.hasPrefix("Packed") { try? FileManager.default.removeItem(at: file) }
    }

    /// Memory after closing, and after ten more rounds.
    private func rounds(_ archive: URL) async {
        for round in 0...10 {
            if session.browser == nil {
                watch.begin()
                guard await open(archive, "round-\(round)-open") else { return }
            }
            let started = ContinuousClock.now
            watch.begin()
            for window in NSApp.windows where window.isVisible && window.identifier?.rawValue.hasPrefix("archive-") == true { window.performClose(nil) }
            _ = await until({ session.browser == nil }, timeout: .seconds(20))
            await quiet(started, "round-\(round)-closing")
            await settle(.seconds(6))
            report("round-\(round)-closed", "now=\(megabytes(MemoryRun.physicalFootprint()))")
        }
    }

    // MARK: -

    private func biggestFolder(of model: BrowserModel) -> String {
        Dictionary(grouping: model.archive.files, by: \.parent).max { $0.value.count < $1.value.count }?.key ?? ""
    }

    private var output: URL { folder.appending(path: "Out/Extracted", directoryHint: .isDirectory) }
    private var outputIsEmpty: Bool { ((try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? []).isEmpty }

    private var outputSize: (files: Int, bytes: Int) {
        var files = 0, bytes = 0
        for case let item as URL in FileManager.default.enumerator(at: output, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) ?? .init() {
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else { continue }
            files += 1
            bytes += values.fileSize ?? 0
        }
        return (files, bytes)
    }

    private func clearOutput() {
        for item in (try? FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: item)
        }
    }

    private func measure(_ label: String, _ action: () -> Void) async {
        watch.begin()
        let started = ContinuousClock.now
        action()
        await quiet(started, label)
    }

    /// Waits until the main thread has had nothing much to do for a while, and reports the step.
    private func quiet(_ started: ContinuousClock.Instant, _ label: String?, _ more: String = "") async {
        await settle(.milliseconds(400))
        _ = await until({ ContinuousClock.now - watch.current.lastBusy > .milliseconds(400) }, timeout: .seconds(60))
        guard let label else { return }
        let reading = watch.current
        report(label, "\(more) done=\(max(0, (reading.lastBusy - started).ms)) stall=\(reading.stall.ms) peak=\(megabytes(reading.peak)) now=\(megabytes(MemoryRun.physicalFootprint()))")
    }

    private func megabytes(_ bytes: UInt64) -> Int { Int(bytes / 1_048_576) }

    private func report(_ label: String, _ values: String) {
        print("speed-run \(label) \(values.trimmingCharacters(in: .whitespaces))")
        fflush(stdout)
    }

    private func finish(_ failure: String?) {
        report(failure == nil ? "finished" : "failed", failure ?? "")
        // As after a crash: nothing is asked about files that are only copies.
        exit(failure == nil ? 0 : 1)
    }

    private func settle(_ duration: Duration) async { try? await Task.sleep(for: duration) }

    private func until(_ condition: () -> Bool, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

private extension Duration {
    var ms: Int { Int(self / .milliseconds(1)) }
}
