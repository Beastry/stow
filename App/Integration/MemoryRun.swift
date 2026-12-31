import AppKit
import Darwin

/// One fixed session through Stow's real windows, so the resident app's memory can be measured the
/// same way on every release (#441). `scripts/measure-memory.sh` starts a copy of Stow with
///
///     -StowMemoryRun <folder> -tray.enabled '<true/>' -StowExtractFolder <folder>/Out/Extracted
///
/// `<folder>` holds `Browse.zip`, `Tray/` and `Pack/`; what Stow extracts and packs goes to `Out/`.
/// At each checkpoint Stow prints `memory-run <label> <bytes>` (its own physical footprint) and
/// waits until the script has written that label to `<folder>/ack` (60 s at most), so `footprint`
/// and `vmmap` look at the same moment. `-StowMemoryRunSteps tray,browser,…` runs only those steps
/// (`MemoryRunSession.Step`), to look into one of them. Nothing here runs without the argument.
@MainActor
enum MemoryRun {
    static func start(app: AppState) {
        let defaults = UserDefaults.standard
        guard let path = defaults.string(forKey: "StowMemoryRun") else { return }
        let steps = defaults.string(forKey: "StowMemoryRunSteps").map {
            Set($0.split(separator: ",").compactMap { MemoryRunSession.Step(rawValue: $0.trimmingCharacters(in: .whitespaces)) })
        }
        let session = MemoryRunSession(app: app, folder: URL(filePath: path, directoryHint: .isDirectory),
                                       steps: steps ?? Set(MemoryRunSession.Step.allCases))
        Task { await session.run() }
    }

    /// The figure `footprint` reports as the process's footprint.
    nonisolated static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

@MainActor
struct MemoryRunSession {
    enum Step: String, CaseIterable {
        case tray, browser, glance, extract, newArchive = "new-archive", pack, settings, onboarding
    }

    let app: AppState
    let folder: URL
    let steps: Set<Step>
    /// After a close: the idle trim waits 2 s for the last window to finish closing.
    private let idle = Duration.seconds(6)

    func run() async {
        let archive = folder.appending(path: "Browse.zip")
        let pack = folder.appending(path: "Pack", directoryHint: .isDirectory)
        let out = folder.appending(path: "Out", directoryHint: .isDirectory)
        let tray = ((try? FileManager.default.contentsOfDirectory(at: folder.appending(path: "Tray"),
                                                                   includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        // Launch: Welcome, as after a double-click on Stow.
        await settle(.seconds(4))
        await measure("launch")
        close("welcome")
        await settle(idle)
        await measure("launch-closed")

        if steps.contains(.tray) {
            // The Tray, with files in it.
            app.tray.add(tray)
            app.tray.show()
            await settle(.seconds(3))
            await measure("tray")
            app.tray.hide()
            await settle(idle)
            await measure("tray-closed")
        }

        if steps.contains(.browser) {
            // Browser: every folder in every view, selecting files so Details previews them. Each step
            // keeps its models in its own function, so this one holds nothing once the window closes.
            guard await browse(archive) else { return fail("Browse.zip didn't open in the Browser") }
            await measure("browser")
            close("archive")
            await settle(idle)
            await measure("browser-closed")
        }

        if steps.contains(.glance) {
            // Glance.
            let glance = app.sessionForOpening(archive).glance
            glance.open(archive)
            guard await opened() else { return fail("Browse.zip didn't open in Glance") }
            await settle(.seconds(3))
            await measure("glance")
            glance.window?.performClose(nil)
            await settle(idle)
            await measure("glance-closed")
        }

        if steps.contains(.extract) {
            // Extract All, into Out/Extracted (-StowExtractFolder).
            guard await extractAll(archive) else { return fail("Extract All didn't finish") }
            await settle(.seconds(2))
            await measure("extract")
            close("archive")
            await settle(idle)
            await measure("extract-closed")
        }

        if steps.contains(.newArchive) {
            // A new archive with Pack/ in it, then discarded.
            guard await newArchive(adding: pack) else { return fail("No new archive") }
            await settle(.seconds(3))
            await measure("new-archive")
            app.discardArchiveDraft()
            await settle(idle)
            await measure("new-archive-closed")
        }

        if steps.contains(.pack) {
            // Packing: the Pack sentence for Pack/, then the pack itself into Out/, as Pack does once a
            // folder is chosen.
            app.pack([pack])
            guard await until({ session.packRequest != nil }) else { return fail("The Pack sentence didn't open") }
            await settle(.seconds(2))
            await measure("pack-sheet")
            session.packRequest = nil
            await Self.startPacking(pack, into: out, with: session)
            guard await until({ session.packing.activity?.phase == .done }, timeout: .seconds(120)) else {
                return fail("Packing didn't finish")
            }
            await measure("packing")
            _ = await until({ session.packing.activity == nil }, timeout: .seconds(15))
            close("welcome")
            await settle(idle)
            await measure("packing-closed")
        }

        if steps.contains(.settings) {
            // Settings: every page.
            for pane in SettingsPane.allCases {
                SettingsRouter.shared.show(pane)
                await settle(.milliseconds(700))
            }
            await measure("settings")
            close(ApplicationLifecycle.settingsWindow)
            await settle(idle)
            await measure("settings-closed")
        }

        if steps.contains(.onboarding) {
            // Welcome to Stow.
            OnboardingRouter.shared.open()
            await settle(.seconds(3))
            await measure("onboarding")
            close("onboarding")
            await settle(idle)
            await measure("onboarding-closed")
        }

        await settle(.seconds(10))
        await measure("final")
        report("done")
        NSApp.terminate(nil)
    }

    /// The open archive's, and the welcome's without one.
    private var session: AppState { app.mostRecentArchiveSession }

    /// The archive is listed and on screen.
    private func opened() async -> Bool {
        let ready = await until({
            guard let browser = session.browser else { return false }
            return !session.isOpening && !browser.isListing
        }, timeout: .seconds(60))
        await settle(.seconds(1))
        return ready
    }

    private func browse(_ archive: URL) async -> Bool {
        app.openInBrowser(archive)
        guard await opened(), let model = session.browser else { return false }
        let folders = [""] + model.archive.files.filter(\.isNavigable).map(\.path).sorted()
        for mode in BrowserModel.ViewMode.allCases {
            model.viewMode = mode
            for folder in folders {
                model.navigate(to: folder)
                await settle(.milliseconds(400))
                for entry in model.visibleEntries.filter({ !$0.isFolder }).prefix(3) {
                    model.select([entry.id])
                    await settle(.milliseconds(250))
                }
            }
        }
        model.navigate(to: "")
        await settle(.seconds(2))
        return true
    }

    private func extractAll(_ archive: URL) async -> Bool {
        app.openInBrowser(archive)
        guard await opened(), let model = session.browser else { return false }
        model.extractAll()
        return await until({ model.activity?.phase == .done }, timeout: .seconds(120))
    }

    private func newArchive(adding source: URL) async -> Bool {
        app.beginNewArchive()
        guard await until({ app.archiveDraft != nil }), let draft = app.archiveDraft else { return false }
        await draft.add([source])
        return true
    }

    static func startPacking(_ source: URL, into destination: URL, with session: AppState) async {
        guard let request = try? await PackRequest.gather([source], exclusions: .load()) else { return }
        startPacking(request, into: destination, with: session)
    }

    static func startPacking(_ request: PackRequest, into destination: URL, with session: AppState) {
        var options = PackOptions()
        options.setAudience(PackPreferences.audience())
        options.level = PackPreferences.level(for: options.audience)
        let name = Compatibility.archiveName(request.suggestedName, for: options.audience)
        let report = Compatibility.report(for: request.files, options: options, password: "")
        let keepsMetadata = options.effectiveKeepsMacMetadata
        let create = CreateRequest(operationID: UUID().uuidString, archiveName: name, format: options.format,
                                   level: options.level, password: nil, volumeSize: nil,
                                   keepsMacMetadata: keepsMetadata, verify: false,
                                   threads: options.effectiveThreads(global: PackPreferences.threads))
        session.packing.start(.init(items: report.items, totalBytes: report.totalBytes, attributes: keepsMetadata,
                                request: create, name: name, destination: destination))
    }

    /// Closes it as its close button does.
    private func close(_ identifier: String) {
        for window in NSApp.windows where window.isVisible {
            let actual = window.identifier?.rawValue ?? ""
            if actual == identifier || actual.hasPrefix(identifier + "-") { window.performClose(nil) }
        }
    }

    private func measure(_ label: String) async {
        // With the display asleep, windows open but nothing is drawn: smaller figures, and crashes
        // that only drawing brings out stay hidden.
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return fail("the display is asleep at \(label)") }
        report("\(label) \(MemoryRun.physicalFootprint())")
        let ack = folder.appending(path: "ack")
        _ = await until({
            (try? String(contentsOf: ack, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == label
        }, timeout: .seconds(60), every: .milliseconds(100))
    }

    private func fail(_ reason: String) {
        report("failed \(reason)")
        NSApp.terminate(nil)
    }

    private func report(_ line: String) {
        print("memory-run \(line)")
        fflush(stdout)
    }

    private func settle(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    private func until(_ condition: () -> Bool, timeout: Duration = .seconds(10),
                       every interval: Duration = .milliseconds(50)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: interval)
        }
        return true
    }
}
