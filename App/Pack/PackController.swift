import AppKit
import SwiftUI

/// Runs one pack at a time and tells the activity capsule how it's going.
@Observable
final class PackController {
    struct Activity: Equatable {
        typealias Phase = ActivityPhase
        /// "Project.zip"
        let name: String
        var phase: Phase
        /// What packing put on disk, for Show in Finder.
        var placed: [URL] = []
        var verified = false
        /// Sample runs have nothing to stop or show.
        var isSample = false

        var doneTitle: String {
            let file = placed.first?.lastPathComponent ?? name
            let parts = placed.count > 1 ? String(localized: " in \(placed.count) parts") : ""
            return String(localized: "Packed “\(file)”\(parts)")
        }
    }

    struct Job: Sendable {
        var items: [TreeStream.Item]
        var totalBytes: Int64
        var attributes: Bool
        var request: CreateRequest
        /// The archive's name without extension.
        var name: String
        var destination: URL
        /// Keeps `destination` writable when it's a preset's folder (#448).
        var access: PackDestinationAccess?
        var conflict: ArchiveCreation.Conflict = .keepBoth
        var cleanupDirectory: URL?
        var cleanupOnlyOnSuccess = false
        var temporarySource: URL? { cleanupOnlyOnSuccess ? nil : cleanupDirectory }

        /// Choose Another Folder after a failure. Replacing was the answer to a file in the first one.
        mutating func move(to folder: URL) {
            destination = folder
            access = nil
            conflict = .keepBoth
        }

        /// Try Again after a file changed (#565): people have read that it takes the files as they are now.
        mutating func takeCurrentFiles() {
            for index in items.indices { items[index].expected?.content = nil }
        }
    }

    /// Fired on the main actor after an owned cleanup directory is removed (Tray #179).
    var onDirectoryCleaned: ((URL) -> Void)?

    private(set) var activity: Activity?
    private var task: Task<Void, Never>?
    /// The last real pack, for a failure's Try Again / Choose Another Folder.
    private var lastJob: Job?

    let separate = SeparatePackQueue()
    /// Folders of Stow's own that are being packed, or would be by Try Again. They're removed here after that.
    var temporarySources: [URL] { [lastJob?.temporarySource, separate.temporarySource].compactMap(\.self) }
    var hasActivity: Bool { activity != nil || !separate.rows.isEmpty }

    var isRunning: Bool {
        if separate.isRunning { return true }
        if case .running = activity?.phase { return true }
        return false
    }

    /// Drafts handle failure in their editable workspace and must rebuild a job on the next Save.
    /// Replaying a cached draft job would bypass its current files, source checks and save lifecycle.
    func start(_ job: Job, allowsRetry: Bool = true, completion: ((Result<[URL], Error>) -> Void)? = nil) {
        separate.dismiss()
        task?.cancel()
        if lastJob?.cleanupDirectory != job.cleanupDirectory { forgetLastJob() }
        lastJob = allowsRetry ? job : nil
        let fileName = job.name + "." + job.request.format.fileExtension
        activity = Activity(name: fileName, phase: .running(0))
        task = Task { [weak self] in
            defer { withExtendedLifetime(job.access) {} }
            do {
                let result = try await ArchiveCreation.run(
                    job.items, totalBytes: job.totalBytes, attributes: job.attributes, request: job.request,
                    named: job.name, in: job.destination, conflict: job.conflict
                ) { fraction in
                    Task { @MainActor in self?.advance(to: fraction) }
                }
                // Successful publication: always eligible for cleanup when a directory was attached.
                let cleaned = job.cleanupDirectory
                if let directory = cleaned {
                    try? FileManager.default.removeItem(at: directory)
                }
                guard let self else { return }
                // Only a failure is tried again; its items can be a whole folder tree (#441).
                lastJob = nil
                activity?.placed = result.placed
                activity?.verified = result.report.verified
                withAnimation(Motion.current(Motion.status)) { activity?.phase = .done }
                if let cleaned { onDirectoryCleaned?(cleaned) }
                completion?(.success(result.placed))
            } catch {
                let failure = Failure.packing(error, name: fileName, destination: job.destination, needs: job.totalBytes,
                                              sources: job.items.map(\.source))
                let cancelled = EngineError(error).failure == .cancelled
                // Tray temporary groups keep material on cancel/failure (#179); extract-and-repack still
                // cleans, but not while Try Again is offered: it needs those files (`forgetLastJob`).
                if cancelled || !allowsRetry { Self.removeTemporarySource(of: job) }
                withAnimation(Motion.current(cancelled ? Motion.exit : Motion.status)) {
                    if cancelled || !allowsRetry {
                        self?.activity = nil
                    } else {
                        ProblemLog.shared.record(failure, in: .pack, progress: self?.activity?.phase.progress)
                        self?.activity?.phase = .failed(failure)
                    }
                }
                completion?(.failure(error))
                return
            }
            await self?.fadeOut(after: .seconds(6))
        }
    }

    func startSeparate(_ jobs: [Job], cleanupDirectory: URL?, cleanupOnlyOnSuccess: Bool,
                       completion: ((Result<[URL], Error>) -> Void)? = nil) {
        guard !isRunning else { return }
        dismiss()
        separate.start(jobs, cleanupDirectory: cleanupDirectory, cleanupOnlyOnSuccess: cleanupOnlyOnSuccess) {
            [weak self] cleaned in self?.onDirectoryCleaned?(cleaned)
        } completion: { result in
            completion?(result)
        }
    }

    /// A stand-in run for sample files, so the capsule's states can be designed and reviewed.
    func simulate(name: String) {
        task?.cancel()
        activity = Activity(name: name, phase: .running(0), isSample: true)
        task = Task { [weak self] in
            for tick in 1...24 {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                withAnimation(Motion.current(.linear(duration: 0.06))) { self?.activity?.phase = .running(Double(tick) / 24) }
            }
            withAnimation(Motion.current(Motion.status)) { self?.activity?.phase = .done }
            await self?.fadeOut(after: .seconds(3))
        }
    }

    func cancel() {
        task?.cancel()
    }

    /// A fixed state for design review.
    func preview(name: String, phase: Activity.Phase, verified: Bool = false) {
        task?.cancel()
        activity = Activity(name: name, phase: phase, verified: verified, isSample: true)
    }

    func dismiss() {
        task?.cancel()
        forgetLastJob()
        withAnimation(Motion.current(Motion.exit)) { activity = nil }
    }

    /// Try Again is no longer offered, so what it would have packed isn't needed either.
    private func forgetLastJob() {
        lastJob.map(Self.removeTemporarySource)
        lastJob = nil
    }

    private static func removeTemporarySource(of job: Job) {
        guard let directory = job.temporarySource else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    /// A failed pack's one next step: the same pack again, here or in a folder people choose.
    func follow(_ action: Failure.Action) {
        guard let job = lastJob else { return dismiss() }
        switch action {
        case .tryAgain:
            start(job)
        case .chooseFolder:
            Task {
                guard let folder = await PackDestination.choose(for: activity?.name ?? job.name, startingAt: nil) else { return }
                var moved = job
                moved.move(to: folder)
                start(moved)
            }
        case .showInFinder, .openInStow, .openInFinder:
            dismiss()
        }
    }

    func showInFinder() {
        guard let placed = activity?.placed, !placed.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(placed)
    }

    private func advance(to fraction: Double) {
        guard case .running(let current) = activity?.phase, fraction > current else { return }
        withAnimation(Motion.current(.linear(duration: 0.1))) { activity?.phase = .running(fraction) }
    }

    private func fadeOut(after delay: Duration) async {
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        withAnimation(Motion.current(Motion.exit)) { activity = nil }
    }
}

/// Packing choices Stow remembers between packs.
enum PackPreferences {
    private static var defaults: UserDefaults { .standard }

    /// Settings › Packing › Pack for; nil while it says Last Used, as it does until someone
    /// chooses a purpose there.
    private static func chosenAudience(in store: UserDefaults) -> Audience? {
        store.string(forKey: SettingsKeys.packAudience).flatMap(Audience.init(rawValue:))
    }

    /// Who a new Pack window or draft starts with: the purpose chosen in Settings, or else the last
    /// one packed for. Before the first pack that's Macs, what the person has in front of them.
    static func audience(in store: UserDefaults = .standard) -> Audience {
        chosenAudience(in: store)
            ?? store.string(forKey: SettingsKeys.lastPackAudience).flatMap(Audience.init(rawValue:))
            ?? .mac
    }

    /// Finder's Quick Compress says nowhere who it packs for, so one archive made for Windows
    /// mustn't change it: only a purpose chosen in Settings does.
    static func quickAudience(in store: UserDefaults = .standard) -> Audience {
        chosenAudience(in: store) ?? .mac
    }

    /// The Pack window started packing for `audience`. Nothing else about the job is kept (#314).
    static func rememberAudience(_ audience: Audience, in store: UserDefaults = .standard) {
        store.set(audience.rawValue, forKey: SettingsKeys.lastPackAudience)
    }

    /// Existing installations had no saved format: keep their ZIP starting point. Recommendations
    /// remain suggestions, so every supported format is valid for every audience.
    static func format(for audience: Audience, in store: UserDefaults = .standard) -> PackFormat {
        store.string(forKey: "PackFormat.\(audience.rawValue)").flatMap(PackFormat.init(rawValue:)) ?? .zip
    }

    static func setFormat(_ format: PackFormat, for audience: Audience, in store: UserDefaults = .standard) {
        store.set(format.rawValue, forKey: "PackFormat.\(audience.rawValue)")
    }

    /// Existing per-audience levels retain their keys; adding formats needs no destructive migration.
    static func level(for audience: Audience, in store: UserDefaults = .standard) -> CompressionLevel {
        let key = "PackLevel.\(audience.rawValue)"
        guard let number = store.object(forKey: key) as? NSNumber else { return .balanced }
        return CompressionLevel(rawValue: number.intValue) ?? .balanced
    }

    static func setLevel(_ level: CompressionLevel, for audience: Audience, in store: UserDefaults = .standard) {
        store.set(level.rawValue, forKey: "PackLevel.\(audience.rawValue)")
    }

    /// A snapshot for a new Pack sheet, draft or Quick Compress operation. Of a job's edits only
    /// its purpose is remembered (`rememberAudience`); Settings is the explicit place to change defaults.
    /// `audience` nil: the one a Pack window starts with.
    static func options(initialFormat: PackFormat? = nil, for audience: Audience? = nil,
                        in store: UserDefaults = .standard) -> PackOptions {
        let audience = audience ?? self.audience(in: store)
        var options = PackOptions()
        applyDefaults(to: &options, for: audience, in: store)
        if let initialFormat {
            options.setCustomFormat(initialFormat)
            options.level = initialFormat.isCompressed ? level(for: audience, in: store) : .store
        }
        options.verify = store.bool(forKey: "PackVerify")
        options.split = options.format.supportsSplit ? SettingsKeys.splitSize(in: store) : .none
        options.exclusions = PackExclusions.load(from: store)
        return options
    }

    /// Guided purpose changes select that purpose's defaults; an explicit advanced format survives.
    static func applyDefaults(to options: inout PackOptions, for audience: Audience,
                              in store: UserDefaults = .standard) {
        let custom = options.hasCustomFormat
        options.setAudience(audience)
        if !custom { options.setFormat(format(for: audience, in: store)) }
        options.level = options.format.isCompressed ? level(for: audience, in: store) : .store
    }

    static var verify: Bool {
        get { defaults.bool(forKey: "PackVerify") }
        set { defaults.set(newValue, forKey: "PackVerify") }
    }

    /// `PackCPUCores`: how many cores compression may use; 0 (the default) means all of them.
    static var threads: Int? {
        let cores = defaults.integer(forKey: "PackCPUCores")
        return cores > 0 ? min(cores, ProcessInfo.processInfo.activeProcessorCount) : nil
    }
}

/// Asks where to save, and what to do when the name is taken. The folder people pick is the only
/// place Stow may write the archive (and its staging folder) to.
enum PackDestination {
    /// `severalFolders`: the items come from more than one folder, so the panel says it's asking.
    static func choose(for fileName: String, startingAt directory: URL?, severalFolders: Bool = false, message: String? = nil) async -> URL? {
        await chooseFolder(prompt: String(localized: "Save Here"), message: message ?? (severalFolders
            ? String(localized: "These come from several folders. Choose where to save “\(fileName)”.")
            : String(localized: "Choose where to save “\(fileName)”.")), startingAt: directory)
    }

    /// After "Choose Another Folder" on a step that always writes in the same one (#570).
    static func chooseOther(for name: String) async -> URL? {
        await chooseFolder(prompt: String(localized: "Choose"), message: String(localized: "Choose another folder for “\(name)”."), startingAt: nil)
    }

    /// The folder a preset saves in (#448). Choosing it here is what lets Stow remember it.
    static func chooseForPreset(startingAt directory: URL?) async -> URL? {
        await chooseFolder(prompt: String(localized: "Choose"),
                           message: String(localized: "Choose where archives packed with this preset are saved. Stow won’t ask again while the folder is available."),
                           startingAt: directory)
    }

    /// A favorite folder for Finder's menu (#451). Choosing it here is what lets Stow remember it.
    static func chooseFavorite() async -> URL? {
        await chooseFolder(prompt: String(localized: "Add"),
                           message: String(localized: "Choose a folder to extract into from Finder’s menu."), startingAt: nil)
    }

    private static func chooseFolder(prompt: String, message: String, startingAt directory: URL?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = directory
        let response = if let window = NSApp.keyWindow {
            await panel.beginSheetModal(for: window)
        } else {
            panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }

    /// What to do about an archive that's already called `name` in `folder`; when there's none, `keepBoth`, which
    /// also numbers one that turns up meanwhile. Nil when people cancel.
    static func conflict(named name: String, format: PackFormat, in folder: URL) async -> ArchiveCreation.Conflict? {
        func isTaken(_ name: String) -> Bool { !ArchiveCreation.existing(named: name, format: format, in: folder).isEmpty }
        guard isTaken(name) else { return .keepBoth }
        var free = 2
        while isTaken("\(name) \(free)") { free += 1 }
        let suffix = "." + format.fileExtension
        return await resolveConflict(fileName: name + suffix, keepBothName: "\(name) \(free)" + suffix, in: folder)
    }

    /// Nil when people cancel.
    private static func resolveConflict(fileName: String, keepBothName: String, in folder: URL) async -> ArchiveCreation.Conflict? {
        let prompt = Prompt(symbol: "doc.on.doc.fill",
                            title: String(localized: "“\(fileName)” already exists in “\(FileManager.default.displayName(atPath: folder.path))”."),
                            message: String(localized: "Keep Both names the new one “\(keepBothName)”. Replace moves the old one to the Trash."),
                            choices: [.init(title: String(localized: "Cancel"), role: .cancel),
                                      .init(title: String(localized: "Replace")),
                                      .init(title: String(localized: "Keep Both"), role: .primary)])
        return switch await Prompts.present(prompt).choice {
        case 2: .keepBoth
        case 1: .replace
        default: nil
        }
    }

    /// Files and folders to pack, for New Archive (⌘N).
    static func chooseSources(forAdding: Bool = false) async -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = forAdding ? String(localized: "Add Files") : String(localized: "Choose")
        panel.message = forAdding ? String(localized: "Choose files and folders to add.") : String(localized: "Choose files and folders to pack.")
        let response = if let window = NSApp.keyWindow {
            await panel.beginSheetModal(for: window)
        } else {
            panel.runModal()
        }
        return response == .OK ? panel.urls : []
    }
}
