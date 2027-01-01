import SwiftUI
import UniformTypeIdentifiers

@Observable
final class AppState {
    struct OpenFailure: Identifiable {
        let id = UUID()
        let failure: Failure
        var url: URL?
    }

    let tray: TrayController
    let system = SystemActions()
    let passwords = PasswordPrompt()
    let glance = GlanceController()
    /// Tests and demo scenes keep their own history, leaving the user's stored list untouched.
    let recents: RecentArchives
    let sessionID = UUID()
    /// Every archive has a session of its own, with its window. The first one, which owns the others, is the
    /// welcome's: it keeps what belongs to all of them. Only design scenes put an archive in it.
    weak var workspaceOwner: AppState?
    var additionalSessions: [AppState] = []
    var focusedSessionID: UUID?
    var lastArchiveSessionID: UUID?
    @ObservationIgnored var archiveWindowController: ArchiveWindowController?
    @ObservationIgnored weak var archiveWindow: NSWindow?
    @ObservationIgnored weak var welcomeWindow: NSWindow?
    @ObservationIgnored private var focusObservers: [NSObjectProtocol] = []
    var openingURL: URL?
    var presentsArchiveWindows = true
    var browser: BrowserModel? {
        didSet {
            browser?.isInGlance = glance.isShown
            guard oldValue !== browser else { return }
            // It won't be read to its end any more, so nothing waits for that (`DragOutController`).
            if oldValue?.isListing == true { oldValue?.cancelTransfers() }
            oldValue?.externalEdits.close()
            browser?.externalEdits.reopen()
        }
    }
    /// A native window close leaves Stow running without presenting a replacement window.
    private(set) var mainWindowDismissed = false
    var archiveDraft: ArchiveDraft?
    var showCreationWindow: () -> Void = {}
    var closeCreationWindow: () -> Void = {}
    /// What the open Pack sheet packs. Asked for with `askToPack`: another request in its place would
    /// close the sheet, with everything set up in it.
    var packRequest: PackRequest? {
        didSet {
            // However it ended: its sheet closed, another one in its place, its window gone.
            if let oldValue, !packRequests.contains(where: { $0.id == oldValue.id }) { removeTemporarySource(of: oldValue) }
            if packRequest == nil { openNextPackRequest() }
        }
    }
    /// Asked for while the sheet was open. Each comes up when the one before it has closed.
    private var waitingPackRequests: [PackRequest] = []
    @ObservationIgnored private var openingNextPackRequest: Task<Void, Never>?
    /// The Pack sheet's window, which is still closing for a moment after `packRequest` is nil.
    @ObservationIgnored weak var packSheetWindow: NSWindow?
    /// The open one and those behind it.
    var packRequests: [PackRequest] { (packRequest.map { [$0] } ?? []) + waitingPackRequests }
    private(set) var pendingCommands = 0
    private struct FinishingArchive {
        var model: BrowserModel
        var scopedURL: URL?
        var grant: SourceReadAccess.Grant?

        /// Nothing still runs on it. A failed accepted operation remains reachable on reopening,
        /// including its retry state.
        var isReleasable: Bool {
            if model.isTransferring { return false }
            switch model.activity?.phase {
            case .running, .failed: return false
            default: return true
            }
        }
    }
    private var finishingBrowsers: [FinishingArchive] = []
    /// Whose step asked last.
    @ObservationIgnored private weak var askingBrowser: BrowserModel?
    var hasLifetimeWork: Bool {
        additionalSessions.contains(where: \.hasLifetimeWork) || isBusy || !packRequests.isEmpty
            || tray.hasRelatedInteraction || archiveDraft?.packRequest != nil
            || archiveDraft?.isChoosingSources == true
            || finishingBrowsers.contains { if case .failed = $0.model.activity?.phase { true } else { false } }
    }
    private(set) var isOpening = false
    private(set) var openingName: String?
    /// What the opening card says is being read.
    private(set) var openingPhase: OpeningPhase = .reading
    private var openingStarted: ContinuousClock.Instant?
    /// Loading and open failures belong to Browser too, without a Welcome interlude.
    var usesBrowserWindow: Bool { browser != nil || isOpening || (openingName != nil && openFailure != nil) }
    /// In its window or Glance, or on its way there. Glance keeps its archive when it closes; that one doesn't count.
    var isOnScreen: Bool { glance.isShown || usesBrowserWindow && !mainWindowDismissed }
    /// The welcome isn't up beside an archive (DESIGN.md). It goes when one opens, or once it neither asks
    /// nor shows anything more.
    var welcomeIsInTheWay: Bool {
        workspaceOwner == nil && archiveSessions.contains(where: \.isOnScreen)
            && packRequests.isEmpty && passwords.question == nil && work.isIdle
    }
    var presentationDefaults = UserDefaults.standard

    func rememberArchiveWindow(_ window: SettingsKeys.ArchiveWindow) {
        // Snapshot fixtures and unit tests must not overwrite the user's last-used window.
        guard UserDefaults.standard.string(forKey: "StowScene") == nil,
              NSClassFromString("XCTestCase") == nil || presentationDefaults !== UserDefaults.standard else { return }
        presentationDefaults.set(window.rawValue, forKey: SettingsKeys.lastArchiveWindow)
    }
    private var openingTask: Task<Void, Never>?
    /// Lets go of the archive once its Browser window has closed (`mainWindowDidClose`).
    @ObservationIgnored private(set) var closingArchive: Task<Void, Never>?
    @ObservationIgnored private(set) var closingEmptyWindow: Task<Void, Never>?
    private var openingID = UUID()
    var openFailure: OpenFailure?
    /// A cloud placeholder being downloaded before it opens.
    var cloudDownload: CloudDownload?

    /// The open archive's security scope (Open panel URLs need it claimed; dropped URLs don't).
    private var scopedURL: URL?
    private var sourceGrant: SourceReadAccess.Grant?
    /// Successful opens warn once per source folder while Stow runs, whichever window they're in: the first
    /// session's counts.
    @ObservationIgnored private var warnedSourceFolders: Set<String> = []
    var sourceReadAccess = SourceReadAccess()

    /// Brings back the main window (it may have been closed while Stow kept running).
    var showMainWindow: () -> Void = {}
    /// The welcome, also beside archives. It goes by itself once it has nothing to show (`welcomeIsInTheWay`).
    @ObservationIgnored var showWelcome: () -> Void = {}
    /// Brings up the welcome after the last archive, without taking Stow to the front.
    @ObservationIgnored var bringBackWelcome: () -> Void = {}
    /// What runs in this window beside its archive.
    var work = SessionWork()
    var packing: PackController { work.packing }
    var batch: BatchQueue { work.batch }
    var verify: VerifyQueue { work.verify }

    init(traySettings: UserDefaults = .standard, workspaceOwner: AppState? = nil) {
        self.workspaceOwner = workspaceOwner
        tray = workspaceOwner?.tray ?? TrayController(settings: traySettings)
        recents = workspaceOwner?.recents ?? RecentArchives.forApplication()
        if workspaceOwner == nil { tray.app = self }
        system.app = self
        glance.app = self
        sourceReadAccess = SourceReadAccess.forWindow { [weak self] in
            guard let self else { return nil }
            return self.glance.isShown ? self.glance.window : self.archiveWindow
        }
        work.session = self
        guard workspaceOwner == nil else { return }
        TrayTemporaryGroups.purgeAbandoned(keeping: [])
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            focusObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    let session = self.session(owning: window)
                    if name == NSWindow.didBecomeKeyNotification {
                        self.focusedSessionID = session?.sessionID
                        if let session { self.lastArchiveSessionID = session.sessionID }
                    } else if let session, session.sessionID == self.focusedSessionID {
                        self.focusedSessionID = nil
                    }
                }
            })
        }
        // Copies opened in a default app last time. Child sessions must not erase live files.
        TemporaryOpen.removeAll()
        OtherAppFiles.removeReceived()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { _ in MainActor.assumeIsolated { PackageHandoff.stowQuits() } }
    }

    isolated deinit {
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        sourceGrant?.release()
        scopedURL?.stopAccessingSecurityScopedResource()
    }

    /// Extracting, packing, opening or a browser action is running. Updates wait for it (#35), and
    /// Settings holds off cleaning temporary files.
    var isBusy: Bool {
        if additionalSessions.contains(where: \.isBusy) { return true }
        if tray.isCopying { return true }
        if archiveDraft?.isImporting == true || archiveDraft?.isSaving == true { return true }
        if pendingCommands > 0 || system.pendingRequests > 0
            || finishingBrowsers.contains(where: { if $0.model.isTransferring { true } else if case .running = $0.model.activity?.phase { true } else { false } }) { return true }
        if work.isRunning || isOpening || browser?.isUnlocking == true || browser?.isTransferring == true || passwords.question != nil { return true }
        if case .running = browser?.activity?.phase { return true }
        return false
    }

    /// Lists a real archive through the engine and shows it in the browser.
    func open(_ url: URL) {
        mainWindowDismissed = false
        cancelOpening()
        openFailure = nil
        let id = UUID()
        openingID = id
        isOpening = true
        openingName = url.lastPathComponent
        openingURL = url
        openingPhase = .reading
        openingStarted = .now
        let scoped = url.startAccessingSecurityScopedResource()
        openingTask = Task {
            var recovered: SourceReadAccess.Grant?
            var transferred = false
            defer {
                if !transferred {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    recovered?.release()
                }
                if openingID == id { isOpening = false; openingTask = nil }
            }
            do {
                if let browser, !(await browser.confirmDiscardingEdits()) {
                    return
                }
                try Task.checkCancellation()
                try await waitForCloudDownload(url)
                recovered = try await sourceReadAccess.acquire(url)
                try Task.checkCancellation()
                guard openingID == id else { throw CancellationError() }
                try await DownloadCheck.waitUntilComplete(url)
                let listing: ArchiveListing
                let password: String?
                do {
                    // 7z archives with an encrypted file list need the password just to be listed.
                    (listing, password) = try await passwords.retrying(url.lastPathComponent, for: .open, vaultURL: url) { password in
                        try await self.listForBrowser(url, password: password, id: id)
                    }
                } catch {
                    throw DiskImageCheck.explain(EngineError(error), for: url)
                }
                var archive = await Self.makeArchive(listing, url: url)
                if Task.isCancelled || openingID != id { throw EngineError(.cancelled) }
                archive.source?.password = password
                archive = await DiskImageAliasLoader.prepare(archive, password: password)
                if Task.isCancelled || openingID != id { throw EngineError(.cancelled) }
                // A disk image opens as its author's window, icons and all, as ArcZip's does,
                // rather than as plain files that turn into it a moment later (#344).
                if InstallerCanvasLoader.wantsCanvas(archive), browser == nil { openingPhase = .preparingWindow }
                let canvas = await InstallerCanvasLoader.prepare(archive, password: password)
                if Task.isCancelled || openingID != id {
                    canvas.cancel()
                    throw EngineError(.cancelled)
                }
                releaseScope()
                scopedURL = scoped ? url : nil
                sourceGrant = recovered
                transferred = true
                // Files received from a drag (Mail, chat apps) live in a folder Stow empties at launch.
                if !OtherAppFiles.isReceived(url) { recents.add(url) }
                if browser?.isListing == true { browser?.applyListing(archive, complete: true, installerCanvas: canvas) }
                else {
                    browser?.quickLook.close()
                    // The opening card has been up: the window keeps it for its first frame and
                    // lets it go as the files settle in. A quick open just shows them.
                    let waited = browser == nil && openingStarted.map { .now - $0 >= ArchiveOpeningStatus.delay } == true
                    let model = makeBrowser(archive, installerCanvas: canvas)
                    model.arrivesAfterWait = waited
                    browser = model
                }
                browser?.verifyDiskImage()
                // Edits made in other apps that were kept for this archive (#449).
                browser?.externalEdits.adopt()
                if let recovered, let error = recovered.persistenceError, let browser,
                   workspace.warnedSourceFolders.insert(recovered.url.standardizedFileURL.path).inserted {
                    browser.sourceAccessNotice = Self.unsavedSourceAccess(error)
                }
            } catch {
                let denied = error as? SourceReadAccess.Denied
                let underlying = error
                let error = error is CancellationError ? EngineError(.cancelled) : EngineError(error)
                if openingID == id, browser?.isListing == true { browser = nil }
                if openingID == id, error.failure != .cancelled {
                    var failure = denied.map { OtherAppFiles.unreadable(url, code: $0.code) }
                        ?? Failure(underlying, .open, name: url.lastPathComponent)
                    // Disk images Stow can't read (encrypted, unusual formats) can still be opened by macOS.
                    if DiskImageCheck.isDiskImage(url), failure.kind == .notAnArchive || failure.kind == .other {
                        let original = failure
                        failure = Failure(kind: .notAnArchive, title: String(localized: "Stow can’t look inside “\(url.lastPathComponent)”"),
                                          advice: error.message, action: .openInFinder, code: original.code)
                        failure.diagnostic = original.diagnostic
                        failure.facts = original.facts
                    }
                    ProblemLog.shared.record(failure, in: .opening)
                    openFailure = OpenFailure(failure: failure, url: url)
                }
            }
        }
    }

    /// The archive opened, but its folder's grant couldn't be saved for next time.
    static func unsavedSourceAccess(_ error: Error) -> Failure {
        var notice = Failure(String(localized: "Folder access wasn’t saved"),
                             advice: String(localized: "The archive is open for now, but Stow couldn’t save access to this folder, so it may ask again next time."),
                             error: error)
        notice.diagnostic = String(describing: error)
        return notice
    }

    /// Design-review scenes: the opening state with nothing being read.
    func showOpeningForDemo(name: String? = nil) {
        cancelOpening()
        isOpening = true
        openingName = name
    }

    func cancelOpening() {
        openingTask?.cancel()
        openingTask = nil
        openingID = UUID()
        isOpening = false
        if browser?.isListing == true { browser = nil }
    }

    /// One ordered consumer keeps chunks and model construction out of independent callback tasks.
    private func listForBrowser(_ url: URL, password: String?, id: UUID) async throws -> ArchiveListing {
        let (chunks, continuation) = AsyncStream<[ListedEntry]>.makeStream()
        let listing = Task {
            defer { continuation.finish() }
            return try await ArchiveEngine.shared.list(url, password: password, recovering: true) {
                continuation.yield($0)
            }
        }
        defer { listing.cancel() }
        return try await withTaskCancellationHandler {
            var received: [[ListedEntry]] = [], count = 0
            var nextCount = 2_048
            for await chunk in chunks {
                if Task.isCancelled { throw EngineError(.cancelled) }
                received.append(chunk)
                count += chunk.count
                guard count >= nextCount else { continue }
                // Geometric snapshots bound total entries rebuilt to O(n), rather than O(n²).
                nextCount = count * 2
                let partial = ArchiveListing(type: url.pathExtension, entries: await received.joinedOnce())
                var archive = await Self.makeArchive(partial, url: url)
                if Task.isCancelled { throw EngineError(.cancelled) }
                guard openingID == id else { throw EngineError(.cancelled) }
                archive.source?.password = password
                if browser?.isListing == true { browser?.applyListing(archive, complete: false) }
                else {
                    browser = makeBrowser(archive, isListing: true)
                }
            }
            return try await listing.value
        } onCancel: { listing.cancel() }
    }

    /// An iCloud (or other cloud) placeholder comes down first, with its progress on screen and
    /// a Cancel button. Files already on this Mac go straight through, with nothing shown.
    private func waitForCloudDownload(_ url: URL) async throws(EngineError) {
        let download = CloudDownload(url: url)
        let percent = DownloadPercent()
        var probe = CloudPlaceholder.live
        probe.fraction = { percent.fraction(for: $0) }
        defer {
            if cloudDownload === download { cloudDownload = nil }
            percent.stop()
        }
        try await CloudPlaceholder.waitForDownload(url, probe: probe, isCancelled: { download.isCancelled }) { fraction in
            if cloudDownload !== download { cloudDownload = download }
            download.fraction = fraction
        }
    }

    /// Stops waiting for the download on screen (Cancel, Escape).
    func cancelCloudDownload() {
        cloudDownload?.cancel()
        cloudDownload = nil
    }

    /// A failed open's one next step.
    func follow(_ action: Failure.Action, opening url: URL) {
        switch action {
        case .showInFinder: NSWorkspace.shared.activateFileViewerSelecting([url])
        case .openInFinder: DiskImageCheck.openInFinder(url)
        case .tryAgain, .openInStow: open(url)
        case .chooseFolder: break
        }
    }

    /// Shows the Pack sentence for files and folders from anywhere (drops, the Tray, New Archive).
    /// `cleanupTemporaryGroups` are app-owned Tray folders removed only after a successful pack (#179).
    /// `preset`: the one to start with, picked in Finder's menu (#451).
    func pack(_ urls: [URL], preset: PackPreset.ID? = nil, cleanupTemporaryGroups: [URL] = [], fromFinder: Bool = false) {
        guard !urls.isEmpty else { return }
        let opensWindow = fromFinder && (OpenActivation.shared.isStarting || !ApplicationLifecycle.hasWorkWindow)
        let exclusions = PackExclusions.load()
        pendingCommands += 1
        Task {
            defer { pendingCommands -= 1 }
            // Ownership is explicit: only attach directories that are known temporary groups.
            let owned = cleanupTemporaryGroups.filter { TrayTemporaryGroups.isOwned($0) }
            guard var request = try? await PackRequest.gather(urls, exclusions: exclusions, groups: owned) else { return }
            // What can't be read stays on the list, so packing names it. When that's all of it, say so now.
            guard !request.files.isEmpty, urls.contains(where: FolderAccess.isThere) else {
                let error = CocoaError(Failure.missingSource(among: urls) == nil ? .fileReadNoPermission : .fileReadNoSuchFile)
                let failure = Failure.packing(error, name: String(localized: "the selection"), destination: nil, sources: urls)
                if await system.explainer(failure, .pack) == .tryAgain {
                    pack(urls, preset: preset, cleanupTemporaryGroups: cleanupTemporaryGroups, fromFinder: fromFinder)
                }
                return
            }
            request.preset = preset
            request.opensWindow = opensWindow
            request = await request.preparing(for: PackPreferences.options(initialFormat: request.initialFormat))
            if owned.count == 1, let folder = owned.first,
               urls.map({ $0.resolvingSymlinksInPath().standardizedFileURL }) == [folder.resolvingSymlinksInPath().standardizedFileURL] {
                request.cleanupDirectory = folder
                request.cleanupOnlyOnSuccess = true
                // Don't offer the caches TrayGroups folder as the archive destination.
                if let directory = request.directory, TrayTemporaryGroups.isOwned(directory) {
                    request.directory = GatherDestination.remembered()
                        ?? FolderAccess.home.appending(path: "Desktop", directoryHint: .isDirectory)
                }
            }
            let owner = workspaceOwner == nil ? mostRecentArchiveSession : self
            owner.presentArchive()
            owner.askToPack(request)
        }
    }

    /// Opens the Pack sheet for `request`, once the one that's open has closed.
    func askToPack(_ request: PackRequest) {
        if packRequests.isEmpty, !packSheetIsOnScreen, !windowIsGone {
            packRequest = request
        } else {
            waitingPackRequests.append(request)
            openNextPackRequest()
        }
    }

    private var packSheetIsOnScreen: Bool { packSheetWindow?.sheetParent?.isVisible == true }
    /// Closed, perhaps while what a request needs was still being extracted: no sheet comes up on it.
    private var windowIsGone: Bool { !glance.isShown && (mainWindowDismissed || workspaceOwner != nil && !usesBrowserWindow) }
    /// A step goes on in an archive whose window has closed, or failed there: opening Stow shows it.
    var keepsClosedArchive: Bool { finishingBrowsers.contains { !$0.isReleasable } }

    /// A step goes on when its window closes, and may find out only then that it needs a password. Its
    /// archive comes back to ask: nobody saw the question otherwise, and Stow, at work until it was
    /// answered, refused to quit.
    private func comeBackToAsk(_ model: BrowserModel?) {
        askingBrowser = model
        guard windowIsGone, !Task.isCancelled else { return }
        comeBack(model)
    }

    /// The window has closed. A question that came up just before had no sheet yet to keep it open.
    private func comeBackIfAsked() {
        guard passwords.question != nil else { return }
        Task {
            // Closing cancels what only the window needed, and that takes its question back.
            try? await Task.sleep(for: .milliseconds(100))
            guard passwords.question != nil, windowIsGone else { return }
            comeBack(askingBrowser)
        }
    }

    /// It comes back when its step fails, too. Nobody was told otherwise, and Stow took itself to be at work.
    /// Not while its session shows or asks something else: a click on the Dock icon brings it back then.
    private func comeBackWithFailure(_ model: BrowserModel?) {
        guard browser === model ? windowIsGone : browser == nil && !isOpening && packRequests.isEmpty && passwords.question == nil
        else { return }
        comeBack(model)
    }

    private func comeBack(_ model: BrowserModel?) {
        takeBack(model)
        presentArchive()
        // SwiftUI loses a request for the welcome while it's still closing it, and on a busy Mac that takes a
        // while. So Stow looks whether it came. An archive's window is Stow's own.
        guard workspaceOwner == nil else { return }
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(500))
                guard !mainWindowDismissed, !hasWelcome, passwords.question != nil else { return }
                presentArchive()
            }
        }
    }

    /// On screen, in the Dock or hidden with Stow.
    private var hasWelcome: Bool { welcomeWindow.map { $0.isVisible || $0.isMiniaturized } ?? false || NSApp.isHidden }

    private func takeBack(_ model: BrowserModel?) {
        // The last one is the one that's shown again.
        if let index = finishingBrowsers.firstIndex(where: { $0.model === model }) {
            finishingBrowsers.append(finishingBrowsers.remove(at: index))
        }
        prepareToShowMainWindow()
    }

    /// Opened again while a step still goes on that was running when it closed: the archive comes back with
    /// that step. Opened afresh, it was in two windows as soon as the step had something to ask.
    func takeBackClosedArchive(at url: URL) -> Bool {
        let key = RecentArchives.key(for: url)
        guard browser == nil, !isOpening, let work = finishingBrowsers.last(where: { work in
            !work.isReleasable && work.model.levels.first?.edits.url.map { RecentArchives.key(for: $0) == key } == true
        }) else { return false }
        takeBack(work.model)
        return true
    }

    /// SwiftUI never opens a sheet it's asked for while the last one is still on the window, which it
    /// can be for a turn or two after `packRequest` is nil. `onDismiss` may not come at all once the
    /// window is gone, so this looks at the windows.
    private func openNextPackRequest() {
        guard packRequest == nil, !waitingPackRequests.isEmpty, openingNextPackRequest == nil else { return }
        openingNextPackRequest = Task {
            repeat { try? await Task.sleep(for: .milliseconds(50)) } while packSheetIsOnScreen
            openingNextPackRequest = nil
            guard packRequest == nil, !waitingPackRequests.isEmpty else { return }
            if windowIsGone, case let owner = workspace.mostRecentArchiveSession, owner !== self {
                // They come up where a new request would.
                let requests = waitingPackRequests
                waitingPackRequests = []
                owner.presentArchive()
                requests.forEach(owner.askToPack)
            } else {
                if windowIsGone { presentArchive() }
                packRequest = waitingPackRequests.removeFirst()
            }
        }
    }

    /// The folder Stow extracted to for a request (Extract and Repack, or Pack… in an archive) goes with
    /// the request. The sheet can't see to it: SwiftUI keeps a closed one until the next sheet opens, and
    /// calls its `onDisappear` only then. A pack that has begun removes the folder itself.
    private func removeTemporarySource(of request: PackRequest) {
        guard let folder = request.temporarySource, !packing.temporarySources.contains(folder) else { return }
        Task.detached(priority: .utility) { WorkFolders.shared.remove(folder) }
    }

    /// Stow quits, so no Pack sheet comes back, nor does a failed pack's Try Again.
    func removeTemporarySources() {
        let folders = archiveSessions.flatMap { $0.packRequests.compactMap(\.temporarySource) + $0.packing.temporarySources }
        guard !folders.isEmpty else { return }
        let removed = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            folders.forEach(WorkFolders.shared.remove)
            removed.signal()
        }
        // A huge one doesn't hold up quitting or logging out: the next launch removes the rest.
        _ = removed.wait(timeout: .now() + 2)
    }

    func extractAndRepack(_ model: BrowserModel) {
        model.extractAndRepack { [weak self] in self?.askToPack($0) }
    }

    func beginNewArchive() {
        if let workspaceOwner { workspaceOwner.beginNewArchive(); return }
        guard passwords.question == nil else { return }
        if archiveDraft == nil { archiveDraft = ArchiveDraft() }
        showCreationWindow()
    }

    func discardArchiveDraft() {
        guard let draft = archiveDraft, !draft.isSaving else { return }
        draft.close()
        closeCreationWindow()
        if archiveDraft === draft { archiveDraft = nil }
    }

    /// Quick Pack: pick what to pack.
    func chooseFilesToPack() {
        pendingCommands += 1
        Task {
            defer { pendingCommands -= 1 }
            pack(await PackDestination.chooseSources())
        }
    }

    /// The command also works when Glance, Settings or a draft is the only window.
    func chooseArchives(then act: ((AppState, [URL]) -> Void)? = nil) {
        let parent = NSApp.keyWindow
        guard passwords.question == nil, parent?.attachedSheet == nil,
              parent?.sheetParent == nil, NSApp.modalWindow == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.archive, .diskImage, .data]
        panel.allowsMultipleSelection = true
        pendingCommands += 1
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            defer { self.pendingCommands -= 1 }
            guard response == .OK else { return }
            if let act { act(self, panel.urls) }
            else { SplitArchive.archives(from: panel.urls).forEach { self.openPreferred($0) } }
        }
        if let parent { panel.beginSheetModal(for: parent, completionHandler: finish) }
        else { panel.begin(completionHandler: finish) }
    }

    /// Every file in a Finder open request gets its own archive session.
    /// `origin` is how a document open reached Stow; with Settings › Extraction › Double-click
    /// extracts, archives opened from Finder are extracted instead (`QuickExtraction`).
    func receive(_ urls: [URL], origin: QuickExtraction.Origin? = nil) {
        for url in urls where Handoff.isHandoff(url) {
            system.receive(url)
        }
        // A folder isn't an archive to open: it's something to pack, as on the welcome.
        let folders = urls.filter { $0.isFileURL && Self.isFolder($0) }
        if !folders.isEmpty {
            NSApp.activate()
            pack(folders)
        }
        let route = QuickExtraction.route(SplitArchive.archives(from: urls.filter { $0.isFileURL && !folders.contains($0) }), enabled: Preferences.current.quickExtractOnOpen,
                                          origin: origin, isOpen: { [workspace] in workspace.shouldBrowseInsteadOfQuickExtracting($0) })
        // No window and no activation: the result is shown in Finder, where the open came from.
        // macOS has activated Stow for the open all the same, so Finder gets its place back first.
        if QuickExtraction.onlyExtracts(urls, route: route) { OpenActivation.shared.giveBack(to: QuickExtraction.finder) }
        if !route.extract.isEmpty { system.quickExtract(route.extract) }
        for archive in route.open {
            NSApp.activate()
            openPreferred(archive)
        }
    }

    /// A folder or package on disk, or a link to one.
    static func isFolder(_ url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// Establish the destination and loading state before showing a window.
    func openPreferred(_ url: URL) {
        // Every part of a set stands for the same archive: one window, one entry in Recent.
        let url = LinkedSet.main(of: url)
        let destination = workspace.sessionForOpening(url)
        if destination.isOpening || destination.browser != nil {
            destination.presentArchive()
        } else {
            // A fresh document event can carry a valid file grant after an earlier failure.
            destination.openInPreferredWindow(url)
        }
    }

    func openInPreferredWindow(_ url: URL) {
        if SettingsKeys.archiveWindow(in: presentationDefaults) == .glance {
            glance.open(url)
        } else {
            glance.close()
            open(url)
            showMainWindow()
        }
    }

    /// File › Open Recent and the welcome window's Recent list.
    func openRecent(_ entry: RecentArchives.Entry) {
        // One that has gone since the list was made: the window says so, rather than nothing happening.
        openPreferred(recents.url(for: entry) ?? entry.url)
    }

    /// Explicit browser download keeps the main app offline and never fabricates an archive.
    func downloadSample() { NSWorkspace.shared.open(SampleDownload.url) }

    /// In-memory sample for explicitly requested design-review scenes only.
    func openArchive(named name: String) {
        openDemo(SampleArchive.make(named: name))
    }

    /// Any in-memory listing, for design-review scenes (the install walkthrough's prototype build).
    func openDemo(_ archive: Archive) {
        mainWindowDismissed = false
        cancelOpening()
        releaseScope()
        browser = makeBrowser(archive)
    }

    private func makeBrowser(_ archive: Archive, isListing: Bool = false,
                             installerCanvas: InstallerCanvasStart = .load) -> BrowserModel {
        let model = BrowserModel(archive: archive, isListing: isListing, installerCanvas: installerCanvas)
        model.passwords = PasswordHook(prompt: passwords, whenAsked: { [weak self, weak model] in self?.comeBackToAsk(model) })
        model.onStepFailed = { [weak self, weak model] in
            guard let self, let model else { return }
            self.comeBackWithFailure(model)
        }
        // A retained background job may finish after a different archive has taken over.
        model.onArchiveGone = { [weak self, weak model] in
            guard let self, let model, self.browser === model, !self.isOpening else { return }
            self.closeArchive()
        }
        model.onCloseWindow = { [weak self, weak model] in
            guard let self, let model, self.browser === model, !self.isOpening else { return }
            self.closeWindow()
        }
        model.onArchiveMoved = { [weak self] in self?.recents.refresh() }
        // The Pack sentence is a sheet on the full window, so Glance hands over to it first.
        model.onPack = { [weak self] request in
            self?.glance.expand(byKeyboard: false)
            self?.askToPack(request)
        }
        return model
    }

    /// "Close the window after Extract All or an install": the archive closes with it.
    func closeWindow() {
        // Glance stays under a sheet, as the full window does (`performClose`). Its Pack sheet would have
        // waited, unseen, until Glance was back.
        guard !glance.isShown || !isUnderSheet else { return }
        let archiveWindow = browser?.editingWindow
        cancelOpening()
        glance.close()
        // Never pick an arbitrary visible window: Settings or a new draft may be in front.
        if let archiveWindow, archiveWindow !== glance.window { archiveWindow.performClose(nil) }
    }

    /// Extracts several archives, one after another, into a folder chosen once; optionally a new
    /// folder made there for this batch (#326).
    func extractArchives(_ urls: [URL]) {
        let urls = SplitArchive.archives(from: urls)
        pendingCommands += 1
        Task {
            defer { pendingCommands -= 1 }
            guard let choice = await ExtractDestination.chooseBatch(count: urls.count, near: urls.first),
                  let destination = await ResultFolder.destination(for: choice) else { return }
            sessionInCharge.batch.enqueue(urls, into: destination.folder, collectedIn: destination.claim)
        }
    }

    /// The command is off under a sheet (`canCloseArchive`), but Stow also closes an archive itself, once
    /// its file has gone to the Trash. The archive waits for whatever is asked in front of it: closing its
    /// window would take that away.
    func closeArchive() {
        let model = browser
        let opening = openingID
        let animation: NSWindow.AnimationBehavior = Motion.byKeyboard ? .none : .default
        Task {
            repeat {
                await untilNothingIsAsked()
                guard browser === model, openingID == opening else { return }
                guard await model?.confirmDiscardingEdits() ?? true else { return }
                guard browser === model, openingID == opening else { return }
            } while isUnderSheet
            let wasGlance = glance.isShown
            let isLast = isLastArchive
            glance.close()
            mainWindowDismissed = true
            // The welcome takes its place: a key press switches them without window animation (DESIGN.md › Motion).
            if isLast { archiveWindow?.animationBehavior = animation }
            // Before its archive goes, or it closes with a toolbar whose items are gone. `clearArchive`
            // takes the toolbar off a closed window first (#460).
            archiveWindow?.close()
            clearArchive()
            leaveWindow()
            if wasGlance { workspace.presentMostRecentArchive() } else if isLast { workspace.returnToWelcome(animation) }
        }
    }

    private var isLastArchive: Bool { !archiveSessions.contains { $0 !== self && $0.isOnScreen } }

    /// The window has gone. What it still ran, or had to ask, comes up elsewhere.
    private func leaveWindow() {
        giveWorkToWelcome()
        passOnPackRequest()
        comeBackIfAsked()
    }

    /// The last archive has made way for the welcome. Stow comes to the front only if it's there already:
    /// an archive also closes because its file has gone to the Trash.
    private func returnToWelcome(_ animation: NSWindow.AnimationBehavior) {
        mainWindowDismissed = false
        WindowSwitch.animation = animation
        welcomeWindow?.animationBehavior = animation
        bringBackWelcome()
    }

    /// Until no sheet is on the archive's window. The next Pack sheet comes up a moment after the last one
    /// has gone, so a request that waits for its turn counts as well, though not for good.
    private func untilNothingIsAsked() async {
        // Two seconds' worth of turns, not two seconds: on a busy Mac those can go by before the sheet has had one.
        var turns = 0
        while isUnderSheet || !windowsOnScreen.isEmpty && !packRequests.isEmpty && turns < 40 {
            turns = isUnderSheet ? 0 : turns + 1
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Cancel in a Pack sheet that brought Stow's only window with it: there's nothing in that window, and
    /// people were in Finder (#572). Anything that has come up there since keeps it.
    func goBackToFinder() {
        Task {
            // A window doesn't close under its sheet, which takes a moment to go. Turns, not seconds, as above;
            // `isUnderSheet` is about archives.
            var turns = 0
            while welcomeWindow?.attachedSheet != nil, turns < 40 {
                turns += 1
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard workspaceOwner == nil, isWelcomeIdle, let window = welcomeWindow, window.isVisible, window.attachedSheet == nil else { return }
            window.performClose(nil)
            if !ApplicationLifecycle.hasWorkWindow { OpenActivation.shared.makeFinderActive() }
        }
    }

    /// Nothing but what the welcome always shows.
    private var isWelcomeIdle: Bool {
        browser == nil && !isOpening && packRequests.isEmpty && passwords.question == nil && packing.activity == nil && work.isIdle
    }

    /// The window has gone, and nobody has seen the sheet for this request: another window shows it.
    private func passOnPackRequest() {
        guard let packRequest else { return }
        waitingPackRequests.insert(packRequest, at: 0)
        self.packRequest = nil
    }

    /// Closes an archive window that has nothing left to show, because its archive couldn't be opened
    /// or opening it was cancelled. The welcome comes back if it was the only one. Opening something else
    /// in the meantime keeps the window.
    func closeWindowWithoutArchive() {
        guard closingEmptyWindow == nil else { return }
        closingEmptyWindow = Task {
            defer { closingEmptyWindow = nil }
            // The failure card is still sliding away, and a window mustn't close under its sheet.
            let deadline = ContinuousClock.now + .seconds(2)
            repeat { try? await Task.sleep(for: .milliseconds(50)) }
            while archiveWindow?.attachedSheet != nil && .now < deadline
            guard !usesBrowserWindow, !glance.isShown, !mainWindowDismissed else { return }
            let isLast = isLastArchive
            mainWindowDismissed = true
            archiveWindow?.close()
            // A Pack sheet, say, asked for behind the failure card.
            leaveWindow()
            if isLast { workspace.returnToWelcome(.default) }
        }
    }

    /// Called only after AppKit has accepted the close (including the unsaved-edits decision).
    /// Transfers to Glance do not end the session.
    func mainWindowDidClose(_ host: AppRoot.Host) {
        // Closed after its archive went, perhaps before SwiftUI has noticed. `clearArchive` found the window
        // open and left its toolbar on. Not in here, where AppKit still uses it, but before the window's next
        // layout.
        if host == .browser, browser == nil {
            ApplicationLifecycle.outsideTasks { [weak self] in self?.takeToolbarOffClosedWindow() }
        }
        guard WindowSwitch.ownsOpening(host, hasArchive: usesBrowserWindow,
                                       glanceIsShown: glance.isShown) else { return }
        mainWindowDismissed = true
        guard host == .browser else {
            clearArchive()
            comeBackIfAsked()
            return
        }
        // This runs inside AppKit's close, which still uses the toolbar `clearArchive` takes away.
        let opening = openingID
        closingArchive = Task {
            // Opened or shown again in the meantime: it's no longer this close's to clear.
            guard mainWindowDismissed, !glance.isShown, openingID == opening else { return }
            clearArchive()
            leaveWindow()
        }
    }

    /// Glance keeps its archive when it closes. Files still open in other apps go on without it, until
    /// one of its windows is back (`EditingWindowDelegate`), unless its own changes still use them (#449).
    func glanceDidClose() {
        // Until it's back, or the full window takes over (`GlanceController.expand`).
        mainWindowDismissed = true
        guard let model = browser else {
            // Closed before its archive was there, or it couldn't be opened: nothing brings this session back,
            // unless the full window takes over in the same turn (Open in Stow on the failure card).
            if workspaceOwner != nil { Task { if hasLeft { leaveWindow() } } }
            return
        }
        guard !model.externalEdits.copies.isEmpty else { return }
        Task {
            // The full window may be taking over.
            try? await Task.sleep(for: .seconds(1))
            guard browser === model, !model.externalEdits.hasWindow(),
                  !model.levels.contains(where: { $0.edits.isEdited || $0.edits.isSaving }) else { return }
            model.externalEdits.close()
        }
    }

    func prepareToShowMainWindow() {
        mainWindowDismissed = false
        // Closing a window must not make an accepted operation unreachable on reopen.
        if browser == nil, !isOpening, let work = finishingBrowsers.popLast() {
            browser = work.model
            browser?.isClosed = false
            scopedURL = work.scopedURL
            sourceGrant = work.grant
        }
        // A window kept from before is shown again. While another app is in front it doesn't become key,
        // and Glance, which had the archive last, would go on taking its questions unseen.
        if !glance.isShown, let archiveWindow { browser?.editingWindow = archiveWindow }
    }

    /// The menu-bar item, Tray contents and any resumable archive session stay live.
    func releaseIdleResources() {
        tray.releaseHiddenPanel()
        for session in archiveSessions {
            session.glance.releaseHiddenWindow()
        }
        releaseCaches()
        // The engine process goes too; the next archive starts it again (#441).
        ArchiveEngine.shared.releaseIdleConnection()
    }

    /// What can be drawn or read again when it's next needed: safe with windows open, and done under
    /// memory pressure as well as when Stow goes idle (#441).
    func releaseCaches() {
        for session in archiveSessions {
            session.browser?.previews.releaseCachedImages()
        }
        NativeIcon.clearCache()
        DraftIcon.clearCache()
        DraftFacts.clearCache()
    }

    func releaseFinishedWork() {
        for session in additionalSessions { session.releaseFinishedWork() }
        if hasWorkToTakeBack { additionalSessions.first(where: \.keepsWorkUnseen)?.giveWorkToWelcome() }
        // Write these lists only when something leaves them. ApplicationLifecycle observes both and
        // calls this on every evaluation; even an empty removeAll counts as a change, so it would
        // evaluate again at once, forever, and rebuild the menu bar each time (File › Open Recent
        // couldn't stay open).
        if additionalSessions.contains(where: \.isFinishedSession) {
            additionalSessions.removeAll {
                guard $0.isFinishedSession else { return false }
                $0.glance.releaseHiddenWindow()
                // A failed pack's Try Again goes with it, and the files kept for that.
                $0.packing.dismiss()
                $0.packing.separate.dismiss()
                $0.archiveWindow?.contentViewController = nil
                $0.archiveWindowController = nil
                return true
            }
        }
        if finishingBrowsers.contains(where: \.isReleasable) {
            finishingBrowsers.removeAll {
                guard $0.isReleasable else { return false }
                $0.scopedURL?.stopAccessingSecurityScopedResource()
                $0.grant?.release()
                return true
            }
        }
    }

    /// A secondary archive session whose window is gone and that has nothing left to finish or to show.
    private var isFinishedSession: Bool { hasLeft && work.isIdle && !hasLifetimeWork }
    private var hasLeft: Bool { mainWindowDismissed && !usesBrowserWindow && !glance.isShown }

    /// Its window closed while the welcome had work of its own to show. It waits here for its turn.
    private var keepsWorkUnseen: Bool { hasLeft && !work.isIdle }
    /// The welcome has nothing more of its own to show, and a closed archive has.
    var hasWorkToTakeBack: Bool { work.isIdle && additionalSessions.contains(where: \.keepsWorkUnseen) }

    private func clearArchive() {
        releaseFinishedWork()
        takeToolbarOffClosedWindow()
        browser?.cancelTransfers()
        if let browser, browser.isTransferring || {
            if case .running = browser.activity?.phase { return true }
            return false
        }() {
            finishingBrowsers.append(FinishingArchive(model: browser, scopedURL: scopedURL, grant: sourceGrant))
            scopedURL = nil
            sourceGrant = nil
        }
        browser?.quickLook.close()
        browser?.cancelUnlocking()
        cancelCloudDownload()
        cancelOpening()
        releaseScope()
        browser = nil
        openingName = nil
        openingURL = nil
        openFailure = nil
    }

    /// A closed window is laid out a few more times. When the archive's toolbar items go in one of
    /// those passes, SwiftUI may still measure them, and aborts (macOS 27.3, #460). So the toolbar
    /// goes first. SwiftUI brings it back with the window's next archive.
    private func takeToolbarOffClosedWindow() {
        if let archiveWindow, !archiveWindow.isVisible { archiveWindow.toolbar = nil }
    }

    private func releaseScope() {
        sourceGrant?.release()
        sourceGrant = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }

    /// Mapping a listing with tens of thousands of entries shouldn't hold up the main thread.
    @concurrent
    private static func makeArchive(_ listing: ArchiveListing, url: URL) async -> Archive {
        Archive(listing: listing, url: url)
    }
}

@main
struct StowApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var app: AppState

    init() {
        let store = UserDefaults.standard
        let domain = store.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "app.stow.Stow") ?? [:]
        if NSClassFromString("XCTestCase") == nil, store.string(forKey: "StowScene") == nil {
            SettingsKeys.migrateTray(in: store, persistent: domain)
            SettingsKeys.migratePackAudience(in: store, persistent: domain)
        }
        _app = State(initialValue: AppState())
    }
    @AppStorage(SettingsKeys.appearance) private var appearance = "system"
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some Scene {
        let _ = configureRouting()
        // AppDelegate routes Finder files and handoffs. Exclude every scene from SwiftUI's
        // external-event fallback so it cannot order a previously closed window front first.
        Window("Stow", id: "welcome") {
            WelcomeWindow()
                .releasedWhenClosed("welcome")
                .background { WelcomeClosing() }
                .environment(app)
                .onAppear { delegate.app = app; SettingsAppearance.apply() }
                .onChange(of: appearance) { SettingsAppearance.apply() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .handlesExternalEvents(matching: [])
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // Finder opens, `stow://` hand-offs and Services all route through AppDelegate, which
        // decides whether a window is needed at all (Finder quick extraction needs none). Left at
        // SwiftUI's default, a document open first orders the welcome front, before AppDelegate
        // runs: a cold quick extraction left the welcome up and a warm open flashed it (#372).
        .handlesExternalEvents(matching: [])
        .commands {
            StowCommands(app: app)
            EditingUndoCommands()
            BrowseCommands(app: app)
            GlanceCommands(app: app)
        }
        Window("Welcome to Stow", id: "onboarding") {
            OnboardingView().releasedWhenClosed("onboarding").environment(app)
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])
        Window("Report a Problem", id: ProblemReportView.window) {
            ProblemReportView().releasedWhenClosed(ProblemReportView.window)
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()
        Window("Recovered Edits", id: RecoveredEditsView.window) {
            RecoveredEditsView().releasedWhenClosed(RecoveredEditsView.window).environment(app)
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()
        Window("Create Archive", id: "creation") {
            CreationWindow().environment(app)
        }
        // The Browser's window and title bar (#302): room for the files and Details side by side.
        .defaultSize(width: 980, height: 620)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: [])
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()
        Settings {
            SettingsView().releasedWhenClosed(ApplicationLifecycle.settingsWindow).environment(app)
        }
        .handlesExternalEvents(matching: [])
        .windowResizability(.contentSize)
    }

    private func configureRouting() {
        let open = openWindow
        app.showMainWindow = { [weak app] in
            guard let app else { return }
            // A design scene's.
            if app.usesBrowserWindow { return app.showArchiveWindow() }
            // The welcome comes up beside archives only to ask (`welcomeIsInTheWay`).
            if app.passwords.question == nil, case let archive = app.mostRecentArchiveSession, archive !== app {
                return archive.presentArchive()
            }
            app.showWelcome()
        }
        app.showWelcome = { [weak app] in
            app?.prepareToShowMainWindow()
            ApplicationLifecycle.shared.presentWindow("welcome") { open(id: "welcome") }
        }
        app.bringBackWelcome = {
            ApplicationLifecycle.shared.presenting("welcome")
            open(id: "welcome")
        }
        let dismiss = dismissWindow
        app.closeCreationWindow = { dismiss(id: "creation") }
        app.showCreationWindow = { [weak app] in
            ApplicationLifecycle.shared.presentWindow("creation") { open(id: "creation") }
            // Beside an archive the welcome goes by itself (`welcomeIsInTheWay`). Without one yet, SwiftUI would
            // make it to dismiss it, and a new welcome brings the archive forward, in front of the new one.
            if app?.archiveSessions.contains(where: \.isOnScreen) != true { dismiss(id: "welcome") }
        }
        SettingsRouter.shared.open = {
            ApplicationLifecycle.shared.presentWindow(ApplicationLifecycle.settingsWindow) { openSettings() }
        }
        OnboardingRouter.shared.open = {
            ApplicationLifecycle.shared.presentWindow("onboarding") { open(id: "onboarding") }
        }
        ProblemReporter.shared.present = {
            ApplicationLifecycle.shared.presentWindow(ProblemReportView.window) { open(id: ProblemReportView.window) }
        }
        WorkingCopies.shared.present = {
            ApplicationLifecycle.shared.presentWindow(RecoveredEditsView.window) { open(id: RecoveredEditsView.window) }
        }
        WorkingCopies.shared.isOpen = { [weak app] url in
            guard let session = app?.archiveSession(for: url) else { return false }
            return session.isOpening || session.browser?.externalEdits.isClosed == false
        }
        WorkingCopies.shared.reconnect = { [weak app] in
            for session in app?.archiveSessions ?? [] where !session.isOpening { session.browser?.externalEdits.adopt() }
        }
        delegate.app = app
    }
}

/// The new archive's window. The draft is read here, not in the scene: SwiftUI keeps what a scene's
/// content was built from for as long as the closed window lasts, and that kept a discarded draft (#441).
private struct CreationWindow: View {
    @Environment(AppState.self) private var app

    var body: some View {
        if let draft = app.archiveDraft { ArchiveDraftView(draft: draft) }
    }
}

/// What an archive's window shows (`ArchiveWindowController`): the archive, or that it's being opened.
struct RootView: View {
    /// Where the Browser's frame is kept (`NSWindow Frame Browser`).
    static let frameName = "Browser"
    @Environment(AppState.self) private var app
    @State private var windowID: ObjectIdentifier?

    var body: some View {
        Group {
            if let browser = app.browser {
                BrowserView(model: browser)
                    .overlay(alignment: .bottom) { PackActivityAccessory() }
            } else {
                BrowserOpeningView(name: app.openingName ?? "", isOpening: app.isOpening, phase: app.openingPhase) {
                    app.cancelCloudDownload(); app.cancelOpening()
                }
            }
        }
        .background {
            WindowReader { window in
                windowID = ObjectIdentifier(window)
                app.archiveWindow = window
            }
            // Here rather than around the Browser: SwiftUI keeps a subscription's content for as
            // long as the closed window lasts, and that kept the last archive (#441).
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
                guard let window = notification.object as? NSWindow, ObjectIdentifier(window) == windowID else { return }
                app.mainWindowDidClose(.browser)
            }
        }
        .modifier(AppRoot(host: .browser))
    }
}

/// The Browser before its archive arrives (opened from Finder, Recent or a drop on the welcome),
/// or behind the failure card when it can't be opened. It already has the Browser's title bar:
/// the same toolbar height and hidden bar, so the window's controls don't move, and the archive's
/// name where its title menu will be. The files, path and Details arrive together with the listing.
private struct BrowserOpeningView: View {
    let name: String
    let isOpening: Bool
    let phase: OpeningPhase
    let cancel: () -> Void

    private var kind: String {
        ArchiveFormat.infer(fromName: name).map { String(localized: "\($0.displayName) archive") } ?? ""
    }

    var body: some View {
        ZStack {
            if isOpening { ArchiveOpeningStatus(name: name, phase: phase, cancel: cancel) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Details' column is already there, its panel still empty, so the window keeps its shape as
        // the archive arrives and the card stands where the files will be.
        .inspector(isPresented: .constant(true)) {
            DetailsPlaceholder()
                .inspectorColumnWidth(min: 250, ideal: DetailsPane.idealWidth, max: 400)
        }
        .navigationTitle(name.isEmpty ? "Stow" : name)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if !name.isEmpty {
                    ArchiveTitleLabel(title: name, subtitle: kind, showsChevron: false)
                        .accessibilityElement(children: .combine)
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }
}

/// What the welcome and every archive's window carry: the sheets Stow presents for their session, what runs
/// beside the archive, and when the window goes because there's nothing left for it to show. An archive's
/// window presents nothing once its archive has gone.
struct AppRoot: ViewModifier {
    enum Host { case welcome, browser }
    let host: Host

    @Environment(AppState.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow

    private var isHost: Bool { !app.glance.isShown && (host == .browser) == app.usesBrowserWindow }

    func body(content: Content) -> some View {
        @Bindable var app = app
        content
            .sheet(item: isHost ? $app.packRequest : .constant(nil)) { PackSheet(request: $0).environment(app) }
            .passwordSheet(app.passwords, isActive: isHost)
            .sheet(item: isHost ? $app.openFailure : .constant(nil)) { open in
                FailureCard(failure: open.failure) { action in
                    app.openFailure = nil
                    if let action, let url = open.url { app.follow(action, opening: url) }
                }
            }
            .cloudDownloadSheet(app, isActive: isHost && !app.glance.isShown)
            .overlayPreferenceValue(BottomControlsHeight.self, alignment: .bottomTrailing) { controls in
                if isHost { BatchStack(queue: app.batch, verify: app.verify, clearance: controls) }
            }
            .onChange(of: app.usesBrowserWindow, initial: true) { _, hasArchive in
                if host == .browser, !hasArchive { app.closeWindowWithoutArchive() }
            }
            .onChange(of: host == .welcome && app.welcomeIsInTheWay, initial: true) { wasInTheWay, isInTheWay in
                guard isInTheWay else { return }
                // It has just been opened, from the Window menu: the archive comes forward instead.
                if wasInTheWay { app.mostRecentArchiveSession.presentArchive() }
                dismissWelcome()
            }
    }

    /// An archive has opened. A key press switches windows without animation (DESIGN.md › Motion). SwiftUI
    /// doesn't dismiss a window under a sheet, and one that has just been answered is still sliding away: the
    /// window goes after it, unless it's needed again by then.
    private func dismissWelcome() {
        let dismissWindow = dismissWindow, window = app.welcomeWindow
        WindowSwitch.animation = Motion.byKeyboard ? .none : .default
        window?.animationBehavior = WindowSwitch.animation
        dismissWindow(id: "welcome")
        guard let window, window.attachedSheet != nil else { return }
        Task {
            repeat { try? await Task.sleep(for: .milliseconds(50)) } while window.attachedSheet != nil
            if app.welcomeIsInTheWay { dismissWindow(id: "welcome") }
        }
    }
}

/// How the welcome comes and goes when an archive takes its place, or makes way for it.
@MainActor enum WindowSwitch {
    static var animation = NSWindow.AnimationBehavior.default

    /// Automatic handover closes the former host after a replacement load has already begun.
    /// Only the currently responsible presentation may interpret a close as cancellation.
    static func ownsOpening(_ host: AppRoot.Host, hasArchive: Bool, glanceIsShown: Bool) -> Bool {
        guard !glanceIsShown else { return false }
        switch host {
        case .welcome: return !hasArchive
        case .browser: return hasArchive
        }
    }
}

/// The pack capsule while packing: under the welcome, or over the Browser above its Next Steps.
struct PackActivityAccessory: View {
    @Environment(AppState.self) private var app
    @Environment(\.reducesMotion) private var reduceMotion
    /// The capsule or panel with the space under it, and the window's width.
    @State private var size = CGSize.zero
    @State private var windowWidth: CGFloat = 0

    /// What extraction and check results rest on (`BatchStack`), when the corner they rise in
    /// isn't clear of this: always over the welcome, only in a narrow window over the Browser.
    static func clearance(size: CGSize, windowWidth: CGFloat) -> CGFloat {
        let corner = windowWidth - Space.l - BatchStack.width - Space.s
        return (windowWidth + size.width) / 2 > corner ? size.height + Space.s : 0
    }

    var body: some View {
        // The separate-pack panel is as wide as the batch panel: over an archive it clears the
        // bottom row (Extract All's capsule is always there) instead of sliding under it.
        let nextSteps = app.browser.map { !$0.selection.isEmpty || $0.activity != nil || !app.packing.separate.rows.isEmpty } ?? false
        ZStack {
            if app.packing.hasActivity {
                PackActivityBar(packing: app.packing)
                    .transition(.rise(reduceMotion: reduceMotion))
            }
        }
        .padding(.bottom, !app.packing.hasActivity ? 0 : nextSteps ? 76 : Space.l)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
        .preference(key: BottomControlsHeight.self,
                    value: app.packing.hasActivity ? Self.clearance(size: size, windowWidth: windowWidth) : 0)
        .animation(Motion.presence(app.packing.hasActivity, reduceMotion: reduceMotion), value: !app.packing.hasActivity)
    }
}

struct StowCommands: Commands {
    let app: AppState

    var body: some Commands {
        // Says when another window comes to the front, for Close Archive; see `GlanceCommands`.
        let _ = EditingUndoCommandsModel.shared.snapshot
        let app = self.app.commandSession
        // Sparkle (#35). Read here, in the Commands body, so the item enables once the updater starts.
        CommandGroup(after: .appInfo) {
            let isWaiting = AppUpdater.shared.checkRequest.isWaiting
            Button(isWaiting ? "Checking for Updates…" : "Check for Updates…") { AppUpdater.shared.checkForUpdates() }
                .disabled(!AppUpdater.shared.isAvailable || isWaiting)
        }
        CommandGroup(replacing: .newItem) {
            Button("New Archive") { app.passwords.performCommand { app.beginNewArchive() } }
                .disabled(app.passwords.question != nil)
                .keyboardShortcut("n")
            Button("Open Archive…") { app.passwords.performCommand { app.chooseArchives() } }
                .disabled(app.passwords.question != nil)
                .keyboardShortcut("o")
            // Read here, in the Commands body: a nested view's reads don't refresh the menu.
            OpenRecentMenu(entries: app.recents.visible, open: { entry in app.passwords.performCommand { app.openRecent(entry) } },
                           clear: { app.passwords.performCommand { app.recents.clear() } })
                .disabled(app.passwords.question != nil)
            Button("Extract Archives…") { app.passwords.performCommand { app.chooseArchives { $0.extractArchives($1) } } }
                .disabled(app.passwords.question != nil)
                .keyboardShortcut("e", modifiers: [.command, .option])
            Button("Verify Archives…") { app.passwords.performCommand { app.chooseArchives { $0.verifyArchives($1) } } }
                .disabled(app.passwords.question != nil)
            Divider()
            Button("Close Archive") {
                // Checked again, as Close is: a sheet may have come up since the menu was drawn.
                guard let owner = app.workspace.focusedArchiveSession, owner.canCloseArchive else { return }
                owner.passwords.performCommand { owner.closeArchive() }
            }
                .disabled(app.passwords.question != nil)
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(app.workspace.focusedArchiveSession?.canCloseArchive != true)
        }
        CommandGroup(after: .help) {
            Button("Welcome to Stow") { OnboardingRouter.shared.open() }
            // This version's notes on the web (#330). No ellipsis: the browser opens at once.
            Button("Release Notes") { NSWorkspace.shared.open(ReleaseNotes.url()) }
            Button("Report a Problem…") { ProblemReporter.shared.open() }
            // The sample is a web download now, so it lives with the app's other web pages in Help,
            // not in File beside commands that open archives here. No ellipsis: nothing is asked
            // before the browser takes over.
            Divider()
            Button("Download Sample Archive") { app.downloadSample() }
                .disabled(app.passwords.question != nil)
            Button("Sample Credits and Licenses") { NSWorkspace.shared.open(SampleDownload.creditsURL) }
        }
        CommandGroup(after: .windowArrangement) {
            Button(app.tray.isEnabled ? (app.tray.isShown ? String(localized: "Hide Tray") : String(localized: "Show Tray")) : String(localized: "Tray Settings…")) {
                if app.tray.isEnabled { app.tray.toggle() } else { SettingsRouter.shared.show(.tray) }
            }
                .keyboardShortcut("t", modifiers: [.command, .option])
        }
    }
}
