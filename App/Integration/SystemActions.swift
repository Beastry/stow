import AppKit
import OSLog

/// Runs what Finder, the Services menu and other apps ask of Stow: extract here or somewhere,
/// open, compress, check, or add to the Tray. Results are revealed in Finder; problems are explained
/// in an alert.
@Observable
final class SystemActions {
    weak var app: AppState?
    var packer: any ArchivePacking = Packers.current
    // What asks, cleans up and shows the result; tests put their own in.
    @ObservationIgnored var access = FolderAccess.shared
    @ObservationIgnored var conflicts: () -> ConflictPolicy = { ConflictPolicy() }
    @ObservationIgnored var aftercare: (Preferences.AfterwardsArchive, [ArchiveAftercare.Source], String) async -> Void = {
        _ = await ArchiveAftercare.apply($0, key: Preferences.Key.afterExtractAll, sources: $1, action: $2)
    }
    @ObservationIgnored var reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    @ObservationIgnored var explainer: (Failure, ProblemRecord.Place) async -> Failure.Action? = { await Prompts.explain($0, in: $1) }
    @ObservationIgnored var chooseFolder: (String) async -> URL? = { await PackDestination.choose(for: $0, startingAt: nil) }
    @ObservationIgnored var packQuestions = DirectPack.Questions()
    /// Opens the folder a preset saves in.
    @ObservationIgnored var bookmarks = FolderAccess.Bookmarks.live
    /// What runs with no window of Stow's, on the Dock icon and in the panel (#419).
    let jobs: BackgroundJobs
    private(set) var pendingRequests = 0

    init(jobs: BackgroundJobs = .shared) {
        self.jobs = jobs
    }

    private func launch(_ operation: @escaping () async -> Void) {
        pendingRequests += 1
        Task {
            defer { pendingRequests -= 1 }
            await operation()
        }
    }

    private static let log = Logger(subsystem: "app.stow.Stow", category: "system")

    // MARK: - Entry points

    /// A `stow://handoff/…` URL from the Finder extension.
    func receive(_ url: URL) {
        do {
            let request = try Handoff().receive(url)
            Self.log.info("Hand-off: \(request.action.rawValue, privacy: .public), \(request.paths.count) items")
            // Finder stays in front for an action that needs no window, so a question it has to ask
            // (a password, a conflict, folder access, a failure) brings Stow forward itself (#417). With a
            // preset it can be either, as it was when Finder made the menu.
            Prompts.$comesForward.withValue(!request.action.bringsStowForward || request.action == .compressWithPreset) {
                perform(request.action, ref: request.ref, on: request.urls)
            }
        } catch {
            // Unknown, used or stale tokens are dropped without a word: they're replays, or pages
            // poking at the URL scheme. Nothing behind them was ever trusted.
            Self.log.notice("Ignored hand-off \(url.absoluteString, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Opening uses AppState's source recovery; extraction and packing check their own scopes.
    /// `ref` is the identifier a request came with, for the action that needs one.
    func perform(_ action: HandoffAction, ref: String? = nil, on urls: [URL]) {
        guard !urls.isEmpty else { return }
        switch action {
        case .open:
            // Every selected part of one split archive may be here, in Finder's order.
            app?.openPreferred(SplitArchive.archives(from: urls)[0])
        case .extractHere:
            launch { await self.extract(await self.archives(in: urls), to: nil) }
        case .extractTo:
            launch {
                NSApp.activate()
                let archives = await self.archives(in: urls)
                guard !archives.isEmpty else { return }
                guard let choice = await ExtractDestination.chooseBatch(count: archives.count, near: archives.first, sheet: false),
                      let destination = await ResultFolder.destination(for: choice) else { return }
                await self.extract(archives, to: destination.folder)
                destination.claim?.removeIfEmpty()
            }
        case .extractToFolder:
            launch { await self.extract(await self.archives(in: urls), toFavorite: ref) }
        case .compress:
            app?.pack(urls, fromFinder: true)
        case .compressWithPreset:
            if let preset = ref.flatMap({ PackPresets.preset($0) }), preset.packsAtOnce {
                launch { await self.pack(urls, with: preset) }
            } else {
                // The Pack window opens with it, so its name, folder and password are seen before anything's written.
                launch { await self.review(urls, preset: ref) }
            }
        case .quickCompress:
            launch { await self.quickCompress(urls) }
        case .verify:
            // The results stay in the window's corner, as with File › Verify Archives….
            app?.verifyArchives(urls)
        case .addToTray:
            launch { await self.addToTray(urls) }
        }
    }

    /// Archives opened from Finder with Double-click extracts on (#328): Extract Here, except that
    /// nothing stops to ask about the original afterwards (`QuickExtraction.afterwards`).
    func quickExtract(_ archives: [URL]) {
        guard !archives.isEmpty else { return }
        let archives = SplitArchive.archives(from: archives)
        Self.log.info("Quick extraction of \(archives.count) archives opened from Finder")
        let afterwards = QuickExtraction.afterwards(Preferences.current.afterExtractAll)
        launch {
            await Prompts.$comesForward.withValue(true) {
                await self.extract(archives, to: nil, afterwards: afterwards)
            }
        }
    }

    /// The archives in a Finder selection. Only the files say whether ".part1.rar" and ".part2.rar" are
    /// one archive or two, so their folder is asked for first; extracting would ask for it anyway. None
    /// when that's declined.
    private func archives(in urls: [URL]) async -> [URL] {
        let parts = urls.filter { LinkedPart($0.lastPathComponent)?.kind == .numberedRAR }
        if parts.count > 1 {
            for part in parts {
                guard await access.readable(part, for: .extract(part.lastPathComponent)) else { return [] }
            }
        }
        return SplitArchive.archives(from: urls)
    }

    /// Services › Send to Stow: archives open in the browser, everything else goes to the Tray.
    func send(_ urls: [URL]) {
        let urls = SplitArchive.archives(from: urls)
        // A folder can be called "Photos.zip" too.
        func isArchive(_ url: URL) -> Bool { ArchiveTypes.type(forFileName: url.lastPathComponent) != nil && !Self.isDirectory(url) }
        let archives = urls.filter(isArchive), others = urls.filter { !isArchive($0) }
        for archive in archives { app?.openPreferred(archive) }
        if !others.isEmpty, let tray = app?.tray {
            if tray.isEnabled {
                tray.add(others)
                tray.show()
            } else {
                app?.pack(others)
            }
        }
    }

    // MARK: - Actions

    /// Extract To… without the panel (#451). A folder that can't be used is never replaced by another
    /// unasked: Stow says so and offers the panel.
    private func extract(_ archives: [URL], toFavorite id: FavoriteFolder.ID?) async {
        let title: String
        do throws(FavoriteFolders.Unavailable) {
            let access = try FavoriteFolders.open(id)
            // Open until the last archive is done, a failed one that's tried again included.
            defer { withExtendedLifetime(access) {} }
            return await extract(archives, to: access.folder)
        } catch {
            title = switch error {
            case .removed: String(localized: "That folder isn’t one of your favorites anymore")
            case .missing(let name): String(localized: "“\(name)” isn’t available")
            }
        }
        let answer = await Prompts.present(Prompt(
            symbol: "folder.badge.questionmark", title: title,
            message: String(localized: "Nothing was extracted. A folder may have been deleted, or be on a disk that isn’t connected. Your favorite folders are in Settings › Finder & Permissions."),
            choices: [.init(title: String(localized: "Cancel"), role: .cancel),
                      .init(title: String(localized: "Choose Folder…"), role: .primary)]))
        if answer.choice == 1 { perform(.extractTo, on: archives) }
    }

    /// `destination` nil: next to each archive. `afterwards` nil: Settings › Extraction's choice.
    private func extract(_ archives: [URL], to destination: URL?,
                         afterwards: Preferences.AfterwardsArchive? = nil) async {
        guard let first = archives.first else { return }
        let job = jobs.begin(.extract, name: first.lastPathComponent, count: archives.count)
        defer { jobs.end(job) }
        await jobs.serving(job) { await extract(archives, to: destination, afterwards: afterwards, as: job) }
    }

    private func extract(_ archives: [URL], to destination: URL?, afterwards: Preferences.AfterwardsArchive?,
                         as job: BackgroundJob.ID) async {
        var placed: [URL] = []
        var completed: [ArchiveAftercare.Source] = []
        // Share conflict answers across this request, as the batch queue does.
        let policy = conflicts()
        let options = Extraction.Options.current(resolve: policy.resolver)
        let session = BatchPasswordSession()
        defer { session.clear() }
        var passwords = app.map { owner in
            PasswordHook(prompt: owner.passwords, whenAsked: { [weak owner] in
                guard let owner, !owner.glance.isShown else { return }
                owner.showMainWindow()
            })
        } ?? .none
        passwords.ask = { [ask = passwords.ask, comesForward = Prompts.comesForward] question in
            BackgroundJobs.current?.pause()
            defer { BackgroundJobs.current?.resume() }
            if comesForward { await ApplicationLifecycle.shared.comeForward() }
            return await ask(question)
        }
        for (index, url) in archives.enumerated() {
            // Stop ends the request: what's already out stays, and the rest isn't started.
            if jobs.isStopping(job) { break }
            // A Finder document event grants the source independently of its destination.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var folder = destination ?? url.deletingLastPathComponent()
            // Declining ends the request too. An archive that's gone needs no access: reading it says so.
            if destination == nil, !FolderAccess.isGone(url) {
                guard let writable = await access.writableFolder(folder, for: .extract(url.lastPathComponent)) else { break }
                folder = writable
            }
            guard await access.readable(url, for: .extract(url.lastPathComponent)) else { break }
            do {
                var source: ArchiveAftercare.Source?
                let result = try await jobs.run(job, name: url.lastPathComponent, position: index + 1) { report in
                    try await session.retrying(url, passwords: passwords) { password in
                        let listing = try await ArchiveEngine.shared.list(url, password: password)
                        var archive = await Self.makeArchive(listing, url: url)
                        archive.source?.password = password
                        archive = await DiskImageAliasLoader.prepare(archive, password: password)
                        if Task.isCancelled { throw EngineError(.cancelled) }
                        source = ArchiveAftercare.Source.capture(url, volumes: listing.volumes)
                        return try await Extraction.run(archive, selection: nil, to: folder,
                                                        options: options, passwords: passwords,
                                                        candidates: session.successful, onProgress: report)
                    }
                }
                placed += result.placed
                policy.didPlace(result.placement.added)
                if result.isComplete, let source { completed.append(source) }
                if var shortfall = result.shortfall {
                    shortfall.action = nil // the files are selected in Finder when all of it is done
                    _ = await explainer(shortfall, .finder)
                }
            } catch {
                await explain(EngineError(error), archive: url, destination: folder, afterwards: afterwards)
            }
        }
        session.clear()
        // The row makes way for the result, selected in Finder.
        jobs.end(job)
        await aftercare(afterwards ?? Preferences.current.afterExtractAll, completed,
                        completed.count == 1 ? String(localized: "It was extracted.") : String(localized: "All \(completed.count) were extracted."))
        Self.log.info("Extracted \(archives.count) archives into \(placed.count) items")
        if !placed.isEmpty { reveal(placed) }
    }

    /// `chosen`: where to write when an earlier try failed, instead of beside the items.
    private func quickCompress(_ items: [URL], options: PackOptions = QuickCompress.options, to chosen: URL? = nil) async {
        // Destination and engine must use the same snapshot if Settings changes during authorization,
        // and so must another try.
        let folder = chosen ?? items[0].deletingLastPathComponent()
        // Never an archive that quietly lacks something people selected.
        if items.contains(where: FolderAccess.isGone) {
            _ = await explain(EngineError(CocoaError(.fileReadNoSuchFile)), packing: items, in: folder)
            return
        }
        // A folder that was asked for already isn't asked for again: when it fails, the alert says why.
        let allowed = if chosen == nil { await access.writableFolder(folder, for: .compress) } else { chosen }
        guard let writable = allowed else { return }
        guard await canRead(items, asking: { String(localized: "Stow needs to read “\($0)” to compress it.") }) else { return }
        // A folder's dot belongs to its name, and a path alone doesn't say what is a folder.
        let named = items.map {
            writable.appending(path: $0.lastPathComponent, directoryHint: Self.isDirectory($0) ? .isDirectory : .notDirectory)
        }
        let target = QuickCompress.destination(for: named, format: options.format) {
            FileManager.default.fileExists(atPath: $0.path)
        }
        let job = jobs.begin(.compress, name: target.lastPathComponent)
        defer { jobs.end(job) }
        do {
            let packer = packer
            let made = try await jobs.run(job, name: target.lastPathComponent) { report in
                try await packer.pack(items, options: options, to: target, onProgress: report)
            }
            jobs.end(job)
            reveal(made)
        } catch {
            jobs.end(job)
            switch await explain(EngineError(error), packing: items, in: writable) {
            case .tryAgain:
                await quickCompress(items, options: options, to: writable)
            case .chooseFolder:
                guard let other = await chooseFolder(target.lastPathComponent) else { return }
                await quickCompress(items, options: options, to: other)
            case .showInFinder, .openInStow, .openInFinder, nil:
                break
            }
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? URL(filePath: url.path).resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// The Tray comes out over Finder, which stays in front.
    private func addToTray(_ urls: [URL]) async {
        guard let tray = app?.tray else { return }
        guard tray.isEnabled else {
            // Finder only offers this while the Tray is on, so it was turned off a moment ago.
            let answer = await Prompts.present(Prompt(
                symbol: "tray", title: String(localized: "The Tray is off"),
                message: String(localized: "Turn it on in Settings to add files from Finder."),
                choices: [.init(title: String(localized: "Cancel"), role: .cancel),
                          .init(title: String(localized: "Tray Settings…"), role: .primary)]))
            if answer.choice == 1 { SettingsRouter.shared.show(.tray) }
            return
        }
        guard await canRead(urls, asking: { String(localized: "Stow needs to read “\($0)” to keep it on the Tray.") }) else { return }
        tray.add(urls)
        tray.show()
    }

    /// Finder hands over paths without access to them, and one selection can span several folders
    /// (search results, unfolded folders in a list). Asks for each folder once; false when one is refused.
    func canRead(_ urls: [URL], asking reason: (String) -> String) async -> Bool {
        for url in urls {
            // A link is taken as itself, wherever it leads.
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
            guard await access.readable(url, for: .explained(reason(url.lastPathComponent))) else { return false }
        }
        return true
    }

    // MARK: - Feedback

    func explain(_ error: EngineError, packing items: [URL], in folder: URL) async -> Failure.Action? {
        guard error.failure != .cancelled else { return nil }
        return await explainer(.packing(error, name: String(localized: "the selection"), destination: folder, sources: items), .finder)
    }

    private func explain(_ error: EngineError, archive: URL, destination: URL? = nil,
                         afterwards: Preferences.AfterwardsArchive? = nil) async {
        guard error.failure != .cancelled else { return }
        let failure = Failure.reading(archive, error, .extract, destination: destination ?? archive.deletingLastPathComponent())
        guard let action = await explainer(failure, .finder) else { return }
        switch action {
        case .openInStow:
            app?.openInBrowser(archive)
        case .showInFinder:
            NSWorkspace.shared.activateFileViewerSelecting([archive])
        case .openInFinder:
            DiskImageCheck.openInFinder(archive)
        case .chooseFolder:
            perform(.extractTo, on: [archive])
        case .tryAgain:
            await extract([archive], to: destination, afterwards: afterwards)
        }
    }

    @concurrent
    private static func makeArchive(_ listing: ArchiveListing, url: URL) async -> Archive {
        Archive(listing: listing, url: url)
    }
}
