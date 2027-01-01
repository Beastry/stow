import AppKit
import CoreText

/// The install Next Steps: an app into Applications (or a disk image's "drag here" folder), fonts
/// into the person's font library, and installer packages handed to Installer.
///
/// Everything goes through `Extraction.stage` first, so the engine has extracted and both sides have
/// audited before anything is judged or moved; nothing appears half-copied.
enum Installer {
    /// What the person is asked before going on. `.alternate` is the second button (Skip, Keep Both).
    enum Question {
        case signature(app: String, verdict: CodeSignature.Verdict)
        /// `lacksItems`: not everything in the new one came out of the archive (#570).
        case replaceApp(app: String, installed: String?, incoming: String?, lacksItems: Bool = false)
        case replaceFonts([String])
    }

    enum Answer { case proceed, alternate, cancel }

    /// A known installation refusal, kept separate from archive-engine errors.
    struct RunningApp: LocalizedError, Sendable {
        let name: String
        /// The Stow that's asked to do it: nobody can quit that and go on in it.
        var isStow = false
        var errorDescription: String? {
            isStow ? String(localized: "Stow can’t replace itself while it’s open.")
                : String(localized: "“\(name)” is open. Quit it, then install again.")
        }
    }

    typealias Ask = (Question) async -> Answer

    struct AppOutcome {
        let app: URL
        let verdict: CodeSignature.Verdict
        let replaced: Bool
        /// Nil when removal wasn't asked for.
        let quarantineRemoved: Bool?
        /// How the app came out of the archive.
        let result: Extraction.Result
        let runInPlacePrepared: Bool

        /// Source cleanup requires all requested payload to survive auditing and placement.
        var isComplete: Bool { result.isComplete }

        /// What the capsule says; `folder` is the name of the one it's in now.
        func title(in folder: String) -> String {
            guard isComplete else { return result.incompleteTitle }
            return replaced ? String(localized: "Updated in \(folder)") : String(localized: "Installed in \(folder)")
        }
    }

    struct FontOutcome {
        var installed: [URL] = []
        var replaced = 0
        var skipped: [String] = []
        /// Not fonts macOS can use (e.g. web fonts).
        var unusable: [String] = []
        var isComplete = false
    }

    // MARK: - Apps

    static func installApp(_ entry: ArchiveEntry, from archive: Archive, into folder: URL, removeQuarantine: Bool,
                           ask: Ask, isRunning: @MainActor (URL) -> Bool = { Installer.isRunning($0) },
                           onProgress: @escaping @Sendable (Double) -> Void) async throws -> AppOutcome {
        // Files may be missing from it, and its links and permissions with them.
        guard archive.source?.recovery == nil else {
            throw EngineError(.failed, String(localized: "The archive is damaged, so “\(entry.name)” may be incomplete. Download it again before installing it."))
        }
        let target = folder.appending(path: entry.name)
        func refuseWhileRunning() throws {
            if isRunning(target) { throw RunningApp(name: displayName(entry.name), isStow: isStow(target)) }
        }
        // Before a large app is extracted for nothing.
        if Extraction.exists(target) { try refuseWhileRunning() }
        let staged = try await Extraction.stage(archive, selection: [entry], near: folder, onProgress: onProgress)
        defer { await staged.discard() }
        let bundle = staged.url(for: entry)
        guard Extraction.exists(bundle) else { throw EngineError(.failed, String(localized: "“\(entry.name)” wasn’t extracted.")) }

        let verdict = await assess(bundle)
        if verdict.needsConfirmation {
            guard await ask(.signature(app: entry.name, verdict: verdict)) == .proceed else { throw EngineError(.cancelled) }
        }

        let replacing = Extraction.exists(target)
        if replacing {
            try refuseWhileRunning()
            let answer = await ask(.replaceApp(app: entry.name, installed: version(of: target), incoming: version(of: bundle),
                                               lacksItems: !staged.result().isComplete))
            if answer == .cancel { throw EngineError(.cancelled) }
            if answer == .alternate {
                // Keep Both: the new copy gets a number, the installed one stays as it is.
                let placement = try await Placement.place([(bundle, entry.name)], in: folder)
                return finishApp(placement.placed[0], verdict: verdict, replaced: false,
                                 source: archive.source?.url, removeQuarantine: removeQuarantine,
                                 result: Extraction.Result(placed: placement.placed, report: staged.report, placement: placement))
            }
            // The question can stay open long enough for the app to be opened.
            try refuseWhileRunning()
        }
        // One that got there since wasn't asked about.
        let placement = try await Placement.place([(bundle, entry.name)], in: folder) { _ in replacing ? .replace : .keepBoth }
        guard let app = placement.placed.first else { throw EngineError(.failed, String(localized: "Nothing was installed.")) }
        return finishApp(app, verdict: verdict, replaced: replacing,
                         source: archive.source?.url, removeQuarantine: removeQuarantine,
                         result: Extraction.Result(placed: placement.placed, report: staged.report, placement: placement))
    }

    private static func finishApp(_ app: URL, verdict: CodeSignature.Verdict, replaced: Bool,
                                  source: URL?, removeQuarantine: Bool, result: Extraction.Result) -> AppOutcome {
        // After the move: renaming into place drops a flag set in staging.
        if !removeQuarantine, let source { Quarantine.inherit(from: source, to: app) }
        let removed = removeQuarantine ? Quarantine.remove(under: app) : nil
        // A deliberate install must run from its destination, including when quarantine removal
        // was requested but refused. Keeping quarantine still lets Gatekeeper assess first launch.
        return AppOutcome(app: app, verdict: verdict, replaced: replaced, quarantineRemoved: removed,
                          result: result, runInPlacePrepared: Quarantine.prepareInstalledApp(app))
    }

    @concurrent
    private static func assess(_ bundle: URL) async -> CodeSignature.Verdict {
        CodeSignature.assess(bundle)
    }

    static func isRunning(_ app: URL) -> Bool {
        let path = app.standardizedFileURL.resolvingSymlinksInPath().path
        return NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path == path
        }
    }

    /// Whether `app` is the Stow that's running.
    static func isStow(_ app: URL) -> Bool {
        func path(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        return path(app) == path(Bundle.main.bundleURL)
    }

    static func version(of app: URL) -> String? {
        let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
        return info?["CFBundleShortVersionString"] as? String
    }

    static func displayName(_ bundleName: String) -> String {
        bundleName.hasSuffix(".app") ? String(bundleName.dropLast(4)) : bundleName
    }

    // MARK: - Fonts

    static func installFonts(_ entries: [ArchiveEntry], from archive: Archive, into folder: URL,
                             ask: Ask, onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> FontOutcome {
        let staged = try await Extraction.stage(archive, selection: entries, near: folder, onProgress: onProgress)
        defer { await staged.discard() }
        var outcome = FontOutcome()
        outcome.unusable = staged.landed.missing.map(\.name)
        var fonts: [(URL, String)] = []
        for (url, name) in await staged.items(allFolder: .automatic, folderName: "") {
            if isUsableFont(url) { fonts.append((url, name)) } else { outcome.unusable.append(name) }
        }
        guard !fonts.isEmpty else {
            throw EngineError(.failed, outcome.unusable.count == 1
                ? String(localized: "“\(outcome.unusable[0])” isn’t a font macOS can install.")
                : String(localized: "None of these are fonts macOS can install."))
        }

        fonts = await withoutCopies(fonts)
        let taken = fonts.map(\.1).filter { Extraction.exists(folder.appending(path: $0)) }
        var resolution = Placement.Resolution.replace
        if !taken.isEmpty {
            switch await ask(.replaceFonts(taken.reduce(into: []) { if !$0.contains($1) { $0.append($1) } })) {
            case .proceed: resolution = .replace
            case .alternate: resolution = .skip
            case .cancel: throw EngineError(.cancelled)
            }
        }
        // Two folders of an archive can hold different fonts under one file name: both go in.
        let placement = try await Placement.place(fonts, in: folder) { $0.isOwnResult ? .keepBoth : resolution }
        outcome.installed = placement.placed
        outcome.replaced = placement.replaced
        outcome.skipped = resolution == .skip ? taken : []
        outcome.isComplete = !outcome.installed.isEmpty && outcome.unusable.isEmpty
            && Extraction.Result(placed: placement.placed, report: staged.report, placement: placement).isComplete
        return outcome
    }

    /// The same font in two folders of the archive is installed once.
    @concurrent
    private static func withoutCopies(_ fonts: [(URL, String)]) async -> [(URL, String)] {
        var kept: [(URL, String)] = []
        for (url, name) in fonts where !kept.contains(where: {
            $0.1 == name && FileManager.default.contentsEqual(atPath: $0.0.path, andPath: url.path)
        }) { kept.append((url, name)) }
        return kept
    }

    /// OpenType, TrueType and collections Core Text can read; web fonts (WOFF2) are not installable.
    static func isUsableFont(_ url: URL) -> Bool {
        guard ["otf", "ttf", "ttc", "otc", "dfont"].contains(url.pathExtension.lowercased()) else { return false }
        return ((CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]) ?? []).count > 0
    }

    // MARK: - Packages

    /// Extracts the package into a hidden folder beside the archive (Installer refuses packages a
    /// sandboxed app wrote into its own container) and opens it in Installer, which shows its
    /// signature and asks for an administrator password itself. The copy is removed when Installer quits.
    static func openInstaller(_ entry: ArchiveEntry, from archive: Archive, near location: URL,
                              onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> URL {
        let folder = try PackageHandoff.makeFolder(in: location)
        do {
            let result = try await Extraction.run(archive, selection: [entry], to: folder, onProgress: onProgress)
            guard let package = result.placed.first else { throw EngineError(.failed, String(localized: "“\(entry.name)” wasn’t extracted.")) }
            try await PackageHandoff.open(package)
            return package
        } catch {
            PackageHandoff.discard(folder)
            throw EngineError(error)
        }
    }
}

/// Removing `com.apple.quarantine` skips Gatekeeper's first-open check. Off unless asked for.
nonisolated enum Quarantine {
    static let attribute = "com.apple.quarantine"

    static func isQuarantined(_ url: URL) -> Bool {
        getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// Like Archive Utility: an app from a downloaded archive stays "downloaded", so Gatekeeper
    /// checks it the first time it opens. Goes through Launch Services' quarantine properties —
    /// the sandbox refuses a raw `setxattr` of the flag. Returns whether the app is quarantined.
    @discardableResult
    static func inherit(from archive: URL, to root: URL) -> Bool {
        if let mark = Mark(of: archive) { mark.put(on: root) }
        return isQuarantined(root)
    }

    /// A downloaded archive's own mark, ready to put on what comes out of it.
    struct Mark: Sendable {
        /// Never changed again, so several threads can read it.
        nonisolated(unsafe) private let values: URLResourceValues
        private let didMark = Quarantine.didMark

        /// Nil for an archive that has none.
        init?(of archive: URL) {
            guard let properties = try? archive.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties,
                  !properties.isEmpty else { return nil }
            var values = URLResourceValues()
            values.quarantineProperties = properties
            self.values = values
        }

        /// A file or a bundle. Never a folder, and never in place of another mark.
        func put(on item: URL) {
            if !Placement.isPlainFolder(item) { set(on: item) }
        }

        /// Whatever it is, such as a bundle that has nothing in it yet. Still never in place of another mark.
        func set(on item: URL) {
            defer { didMark?(item) }
            guard !isQuarantined(item) else { return }
            var item = item
            try? item.setResourceValues(values)
        }

        /// What's inside the folders among `items`, while they're in staging and nobody sees them. In a folder someone
        /// chose, a rename takes the mark off what is renamed, but not off what's inside it. So a file or a bundle
        /// that's published by itself gets its mark then (`ExclusivePublication.Options.mark`). Throws when stopped.
        @concurrent
        func put(inside items: [URL]) async throws(EngineError) {
            do {
                try forEachItem(in: items.filter(Placement.isPlainFolder)) { item in
                    try Task.checkCancellation()
                    set(on: item)
                }
                try Task.checkCancellation()
            } catch { throw EngineError(.cancelled) }
        }

        /// Everything that came out, wherever it is.
        @concurrent
        func put(throughout items: [URL]) async { forEachItem(in: items, set) }
    }

    /// Test seam: one more item has a mark, for every `Mark` that's made meanwhile.
    @TaskLocal static var didMark: (@Sendable (URL) -> Void)?

    @concurrent
    static func mark(of archive: URL?) async -> Mark? {
        guard let archive, isQuarantined(archive) else { return nil }
        return Mark(of: archive)
    }

    /// Records deliberate installation without removing quarantine or approving the app for
    /// Gatekeeper. Apple's COPYFILE_RUN_IN_PLACE preserves quarantine and disables translocation.
    /// With no data, xattr or stat copy flags, fcopyfile only updates quarantine on this directory;
    /// it leaves the bundle's contents and other metadata alone. Ordinary extraction never uses it.
    static func prepareInstalledApp(_ app: URL) -> Bool {
        let descriptor = open(app.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fgetxattr(descriptor, attribute, nil, 0, 0, 0) >= 0 else { return errno == ENOATTR }
        guard let state = copyfile_state_alloc() else { return false }
        defer { copyfile_state_free(state) }
        // copyfile normally ignores quarantine-write errors. Refuse a false success instead.
        let callback: copyfile_callback_t = { _, stage, _, _, _, _ in
            stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB),
                                 unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0,
              fcopyfile(descriptor, descriptor, state, copyfile_flags_t(COPYFILE_RUN_IN_PLACE)) == 0 else { return false }
        var quarantine: UnsafeMutableRawPointer?
        return copyfile_state_get(state, UInt32(COPYFILE_STATE_QUARANTINE), &quarantine) == 0 && quarantine != nil
    }

    /// Archive Utility's rule for downloads: everything that came out of a quarantined archive is
    /// quarantined too — files and bundles, not the folders around them. For what only Stow can get at
    /// yet; what's put where people see it is marked on the way there (`Mark`). Off the main thread.
    static func propagate(from archive: URL, to added: [URL]) async {
        await mark(of: archive)?.put(throughout: added)
    }

    /// The files and bundles that get a mark.
    static func forEachItem(in added: [URL], _ visit: (URL) throws -> Void) rethrows {
        let keys: Set<URLResourceKey> = [.isPackageKey, .isRegularFileKey, .isDirectoryKey]
        for item in added {
            guard Placement.isPlainFolder(item) else {
                try visit(item)
                continue
            }
            guard let walker = FileManager.default.enumerator(at: item, includingPropertiesForKeys: Array(keys)) else { continue }
            // It lists no file whose name starts with "._".
            try AppleDouble.ownFiles(in: item).forEach(visit)
            // Each turn leaves a URL behind that only goes with the pool: 100,000 of them took 100 MB.
            while try autoreleasepool(invoking: {
                guard let url = walker.nextObject() as? URL else { return false }
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isPackage == true {
                    try visit(url)
                    walker.skipDescendants()
                } else if values?.isRegularFile == true {
                    try visit(url)
                } else if values?.isDirectory == true {
                    try AppleDouble.ownFiles(in: url).forEach(visit)
                }
                return true
            }) {}
        }
    }

    /// Removes the flag from `root` and everything inside it. False if macOS refused for any item —
    /// a sandboxed app may not be allowed to; the app then simply gets Gatekeeper's normal check.
    static func remove(under root: URL) -> Bool {
        var paths = [root.path]
        if let walker = FileManager.default.enumerator(atPath: root.path) {
            paths += walker.compactMap { $0 as? String }.map { root.path + "/" + $0 }
        }
        var removedAll = true
        for path in paths where getxattr(path, attribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0 {
            if removexattr(path, attribute, XATTR_NOFOLLOW) != 0 { removedAll = false }
        }
        return removedAll
    }
}

/// Packages waiting in Installer, each in a hidden folder beside its archive.
enum PackageHandoff {
    /// Each copy with the (security-scoped) folder it sits in, held open until the copy is removed.
    @Observable
    final class Copies {
        fileprivate var waiting: [(folder: URL, scope: URL, scoped: Bool)] = []
    }
    private static let copies = Copies()
    /// Stow doesn't quit by itself while Installer may still read one.
    static var isWaiting: Bool { !copies.waiting.isEmpty }
    static var isInstallerOpen: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.installer").isEmpty
    }
    private static var observer: NSObjectProtocol?

    static func makeFolder(in location: URL) throws(EngineError) -> URL {
        let folder = location.appending(path: ".stow-installer-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            throw EngineError(.failed, String(localized: "Couldn’t prepare the installer: \(error.localizedDescription)"))
        }
        WorkFolders.shared.note(folder)
        copies.waiting.append((folder, location, location.startAccessingSecurityScopedResource()))
        return folder
    }

    static func open(_ package: URL) async throws(EngineError) {
        guard let installer = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.installer") else {
            throw EngineError(.failed, String(localized: "Installer isn’t available on this Mac."))
        }
        watchInstaller()
        do {
            _ = try await NSWorkspace.shared.open([package], withApplicationAt: installer,
                                                  configuration: NSWorkspace.OpenConfiguration())
        } catch {
            throw EngineError(.failed, String(localized: "Installer couldn’t open “\(package.lastPathComponent)”: \(error.localizedDescription)"))
        }
    }

    /// Removes the copies once Installer quits.
    static func removeAll() {
        for copy in copies.waiting { discard(copy.folder) }
    }

    /// Removes one copy, which Installer never got or is done with.
    static func discard(_ folder: URL) {
        guard let index = copies.waiting.firstIndex(where: { $0.folder == folder }) else { return }
        let copy = copies.waiting.remove(at: index)
        WorkFolders.shared.remove(copy.folder)
        if copy.scoped { copy.scope.stopAccessingSecurityScopedResource() }
    }

    /// Someone may still be reading the package's introduction in Installer, which opens it again to
    /// install: then the copies go when Stow is next opened.
    static func stowQuits(isInstallerOpen: Bool = isInstallerOpen) {
        if !isInstallerOpen { removeAll() }
    }

    private static func watchInstaller() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == "com.apple.installer" else { return }
            MainActor.assumeIsolated { removeAll() }
        }
    }
}

/// Items extracted only to be opened in their default app. Kept until Stow next launches, since
/// the app that opened them may still be using them.
enum TemporaryOpen {
    private static let parent = FileManager.default.temporaryDirectory.appending(path: "Opened", directoryHint: .isDirectory)

    static func makeFolder() -> URL {
        let folder = parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: parent)
    }
}
