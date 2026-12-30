import Foundation

/// Extracts and audits in private staging before publishing the result:
///
/// 1. The engine extracts and audits in a private staging folder on the destination's volume that Stow lets it
///    into, or inside its own sandbox container, from where it streams the result to that folder.
/// 2. Stow takes the folder back and audits again.
/// 3. `Placement` settles conflicts and publishes with an exclusive rename, or a cancellable
///    exclusive copy on unsupported volumes. Partial copy output is visible until commit or rollback.
///
/// The engine's output and the staging folder are removed on success, failure and cancel alike.
enum Extraction {
    struct Options {
        var allFolder = Preferences.ExtractAllFolder.automatic
        /// `__MACOSX`, `._*`, `.DS_Store`, `Thumbs.db`… are left out (see `MacHelperFiles`).
        var skipSystemFiles = true
        var resolve: Placement.Resolver = Placement.keepBoth

        /// From the person's settings; conflicts resolved by `resolve`.
        static func current(resolve: @escaping Placement.Resolver) -> Options {
            let values = Preferences.current
            return Options(allFolder: values.extractAllFolder, skipSystemFiles: values.skipSystemFiles, resolve: resolve)
        }
    }

    struct Result: Sendable {
        var placed: [URL]
        var report: ExtractReport
        var placement = Placement.Result()
        var restoredMetadata = AppleDouble.Restored()
        var passwordCompleted: [String] = []
        var passwordSkipped: [String] = []
        /// Asked for, and not there: nothing else in here says why.
        var unplacedEntries: [String] = []

        /// Skipped conflicts or safety-filtered payloads are incomplete extraction. In particular,
        /// a successful engine return is not permission to dispose of the only original (#313). A
        /// damaged ZIP may have held files that left no trace, so it never counts as complete (#453).
        var isComplete: Bool { report.isRecovered != true && hasEverythingAsked }

        /// The result's words when it isn't complete.
        var incompleteTitle: String {
            guard hasEverythingAsked else { return String(localized: "Some items were not extracted.") }
            return report.lacksEnd == true ? String(localized: "Extracted, but files may be missing")
                : String(localized: "Extracted from a damaged archive")
        }

        /// What a list of results and Finder's actions say when it isn't complete.
        var shortfall: Failure? {
            guard !isComplete else { return nil }
            let code = ErrorCode(.extract, .unknown)
            guard hasEverythingAsked else {
                return Failure(incompleteTitle, advice: Extraction.partialAdvice(self), action: .tryAgain, code: code)
            }
            // The files are there, and trying again gives the same ones.
            guard report.lacksEnd == true else {
                return Failure(kind: .mayLackFiles, title: incompleteTitle, advice: Extraction.partialAdvice(self),
                               action: .showInFinder, code: code)
            }
            return Failure(kind: .mayLackFiles, title: String(localized: "This TAR has no end mark"),
                           advice: String(localized: "All the files in it were extracted. Some tools leave the mark out, but if the archive was cut off, there were more files after these. The original archive was kept."),
                           action: .showInFinder, code: code)
        }

        /// Nothing that was to come out was left behind, as far as Stow could see.
        var hasEverythingAsked: Bool {
            passwordSkipped.isEmpty && unplacedEntries.isEmpty && placement.skipped == 0 && report.removedItems.isEmpty
                && report.removedLinks.isEmpty && report.unwritableItems.isEmpty
        }

        /// Checkup lines for what the audit removed and what Mac details came back.
        var findings: [CheckupFinding] {
            var findings = Checkup.findings(for: report) + Checkup.findings(for: restoredMetadata)
            if !passwordSkipped.isEmpty {
                findings.append(.init(severity: .caution, title: String(localized: "Skipped encrypted items"),
                                      detail: passwordSkipped.joined(separator: "\n")))
            }
            if !unplacedEntries.isEmpty {
                findings.append(.init(severity: .caution, title: String(localized: "Items left out of the extraction"),
                                      detail: unplacedEntries.joined(separator: "\n")))
            }
            if !isComplete, !passwordCompleted.isEmpty {
                findings.append(.init(severity: .info, title: String(localized: "Extracted items"),
                                      detail: passwordCompleted.joined(separator: "\n")))
            }
            return findings
        }
    }

    /// `selection` nil extracts everything (see `Options.allFolder` for where it lands). Selected
    /// items land side by side.
    static func run(_ archive: Archive, selection: [ArchiveEntry]?, to destination: URL, options: Options = Options(),
                    onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Result {
        let staged = try await stage(archive, selection: selection, near: destination, writesOnce: true,
                                     skipSystemFiles: options.skipSystemFiles, onProgress: onProgress)
        defer { await staged.discard() }
        return try await publish(staged, archive: archive, to: destination, options: options)
    }

    private static func publish(_ staged: Staged, archive: Archive, to destination: URL,
                                options: Options) async throws(EngineError) -> Result {
        let items = await staged.items(allFolder: options.allFolder, folderName: folderName(for: archive))
        if items.isEmpty, let first = staged.report.unwritableItems.first {
            throw EngineError(.failed, String(localized: "macOS can’t create “\(first)”: its name or path is too long, or a file in the archive has the same name as one of its folders."))
        }
        guard !items.isEmpty else { throw EngineError(.failed, String(localized: "Nothing was extracted.")) }
        var restored = staged.restoredMetadata
        if items.contains(where: { $0.0 == staged.root }) {
            let top = AppleDouble.apply(["": staged.topFolderMetadata], in: staged.root)
            restored.files += top.files
            restored.attributes += top.attributes
        }
        // Before anyone can see the files, or open an app that Gatekeeper wouldn't check.
        let marking = ExtractionSteps.mark()
        let mark = await Quarantine.mark(of: archive.source?.url)
        try await mark?.put(inside: items.map(\.0))
        marking.end()
        let placing = ExtractionSteps.place()
        let placement = try await Placement.place(items, in: destination, resolve: options.resolve,
                                                  publicationOptions: .init(mark: mark))
        placing.end()
        return Result(placed: placement.placed, report: staged.report, placement: placement,
                      restoredMetadata: restored, unplacedEntries: staged.unexplained)
    }

    static func partialAdvice(_ result: Result) -> String {
        let retained = String(localized: "The original archive was kept. Review the extracted files before trying again.")
        guard !result.passwordSkipped.isEmpty || !result.unplacedEntries.isEmpty else { return retained }
        return ([retained] + result.findings.filter { $0.severity == .caution || $0.severity == .info }
            .map { $0.title + "\n" + $0.detail }).joined(separator: "\n\n")
    }

    /// Use the fast, transactional path first. An encrypted ZIP can fall back to independent
    /// entries on a password error. Publication still happens once, after every choice is resolved.
    static func run(_ archive: Archive, selection: [ArchiveEntry]?, to destination: URL, options: Options,
                    passwords: PasswordHook, candidates: [String] = [],
                    onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Result {
        guard archive.format == .zip, archive.isEncrypted, passwords.isWired else {
            return try await run(archive, selection: selection, to: destination, options: options, onProgress: onProgress)
        }
        do {
            return try await run(archive, selection: selection, to: destination, options: options, onProgress: onProgress)
        } catch let error where error.needsPassword {
            return try await extractZIPEntries(archive, selection: selection, to: destination, options: options,
                                               passwords: passwords, candidates: candidates, onProgress: onProgress)
        }
    }

    private static func extractZIPEntries(_ archive: Archive, selection: [ArchiveEntry]?, to destination: URL,
                                          options: Options, passwords: PasswordHook, candidates: [String],
                                          onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Result {
        let selected = selection.flatMap { $0.isEmpty ? nil : $0.outermost }
        let kept = archive.index.helpers.filter { helper in
            !options.skipSystemFiles || (selection ?? []).contains { $0.path == helper.path }
        }
        // Somebody's own, or a Mac's? That shows once they're out.
        let unsure = Set(archive.index.helpers.map(\.path).filter(MacHelperFiles.dependsOnContents)).subtracting(kept.map(\.path))
        let entries = archive.entries + kept + archive.index.helpers.filter { unsure.contains($0.path) }
        let parents = Set(entries.map(\.parent))
        let chosen = selected.map { Set($0.map(\.path)) }, folders = Set((selected ?? []).filter(\.isFolder).map(\.path))
        let targets = entries.sorted { $0.path < $1.path }.filter { entry in
            (!entry.isFolder || !parents.contains(entry.path))
                && (chosen.map { $0.contains(entry.path) || PathParts.contains(entry.path, inAnyOf: folders) } ?? true)
        }
        let stageFolder = try makeStaging(for: destination)
        defer { await WorkFolders.shared.discard(stageFolder) }
        let root = stageFolder.appending(path: "Contents", directoryHint: .isDirectory)
        var accepted: [String] = []
        var skipped: [String] = []
        var helpers: [String] = []
        var beside: [String] = []
        var report = ExtractReport()
        var restored = AppleDouble.Restored()
        var folderAttributes: [URL: [FileAttributeKey: Any]] = [:]
        var remembered = candidates
        if let known = archive.source?.password, !remembered.contains(known) { remembered.insert(known, at: 0) }
        do {
            let manager = FileManager.default
            try manager.createDirectory(at: root, withIntermediateDirectories: false)
            for (index, entry) in targets.enumerated() {
                if Task.isCancelled { throw EngineError(.cancelled) }
                var available = [nil] as [String?]
                available += remembered.map(Optional.some)
                var refused: Set<String> = []
                var hasTyped = false
                while true {
                    let password: String?
                    if available.isEmpty {
                        // Nobody is asked about what may be a Mac's, but the result names it.
                        if unsure.contains(entry.path) { skipped.append(entry.path); break }
                        while passwords.isAsking { try await Task.sleep(for: .milliseconds(40)) }
                        if Task.isCancelled { throw EngineError(.cancelled) }
                        let answer = await passwords.answer(.init(archiveName: entry.path, purpose: .zipEntry, isRetry: hasTyped,
                                                                  vaultURL: archive.source?.url, refused: refused))
                        if Task.isCancelled { throw EngineError(.cancelled) }
                        guard let answer else { skipped.append(entry.path); break }
                        password = answer.password
                        if !answer.isSaved { hasTyped = true }
                    } else {
                        password = available.removeFirst()
                    }
                    var attempt = archive
                    attempt.source?.password = password
                    do {
                        let part = try await stage(attempt, selection: [entry], near: stageFolder,
                                                   skipSystemFiles: options.skipSystemFiles) { _ in }
                        defer { await part.discard() }
                        report.removedLinks += part.report.removedLinks
                        report.removedItems += part.report.removedItems
                        restored.files += part.restoredMetadata.files
                        restored.attributes += part.restoredMetadata.attributes
                        // A second item with this name isn't among `targets`, so the result names it.
                        beside += part.landed.beside.compactMap { PathParts.path(of: $0.path, inside: part.root.path) }
                        let source = part.url(for: entry)
                        if unsure.contains(entry.path), exists(source), !AppleDouble.isLookalike(source) {
                            helpers.append(entry.path)
                        } else if exists(source) {
                            let target = root.appending(path: entry.path)
                            var parent = root
                            for component in PathParts.names(in: entry.path).dropLast() {
                                parent.append(path: String(component))
                                if exists(parent) {
                                    let values = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                                    guard values.isDirectory == true, values.isSymbolicLink != true else {
                                        throw EngineError(.failed, String(localized: "The ZIP contains conflicting paths."))
                                    }
                                } else {
                                    try manager.createDirectory(at: parent, withIntermediateDirectories: false)
                                    let original = part.root.appending(path: PathParts.path(of: parent.path, inside: root.path) ?? "")
                                    if let sourceAttributes = try? manager.attributesOfItem(atPath: original.path) {
                                        folderAttributes[parent] = sourceAttributes.filter {
                                            $0.key == .modificationDate || $0.key == .creationDate
                                        }
                                    }
                                }
                            }
                            try manager.moveItem(at: source, to: target)
                            accepted.append(entry.path)
                        }
                        if let password {
                            remembered.removeAll { $0 == password }
                            remembered.insert(password, at: 0)
                        }
                        break
                    } catch let error as EngineError where error.needsPassword {
                        // Not forgotten if it's the saved one: it may well open the ZIP's other items.
                        if let password { refused.insert(password) }
                        continue
                    }
                }
                onProgress(Double(index + 1) / Double(targets.count))
            }
            if Task.isCancelled { throw EngineError(.cancelled) }
            let audited = try await audit(root)
            report.removedLinks += audited.removedLinks
            report.removedItems += audited.removedItems
            let surviving = accepted.filter { exists(root.appending(path: $0)) }
            let staged = Staged(folder: stageFolder, root: root, selection: selected,
                                report: report, restoredMetadata: restored, landed: await Landed(selected, in: root))
            var result = Result(placed: [], report: report)
            if !surviving.isEmpty {
                for (folder, attributes) in folderAttributes where exists(folder) {
                    try? manager.setAttributes(attributes, ofItemAtPath: folder.path)
                }
                result = try await publish(staged, archive: archive, to: destination, options: options)
            }
            let skippedSources = Set(result.placement.skippedSources.map(\.path))
            result.passwordCompleted = surviving.filter { entry in
                !PathParts.contains(root.appending(path: entry).path, inAnyOf: skippedSources)
            }
            result.passwordSkipped = skipped
            let accountedFor = Set(result.passwordCompleted + skipped + helpers)
            result.unplacedEntries = targets.map(\.path).filter { !accountedFor.contains($0) } + beside
            return result
        } catch {
            if Task.isCancelled { throw EngineError(.cancelled) }
            throw EngineError(error)
        }
    }

    @concurrent
    static func publishPromise(_ source: URL, to target: URL, mark: Quarantine.Mark? = nil) async throws(EngineError) {
        try await mark?.put(inside: [source])
        do {
            let receipt = try await ExclusivePublication.publish(source: source, to: target, options: .init(mark: mark))
            receipt.commit()
        } catch ExclusivePublication.Failure.system(let operation, _, EPERM)
            where operation == "exclusive rename" || operation == "open destination" {
            // Finder can grant the promised URL without authorizing directory-relative operations.
            // The exact-path copy refuses existing names. A failed copy may leave a partial item.
            do {
                try Task.checkCancellation()
                mark?.put(on: source)
                try FileManager.default.copyItem(at: source, to: target)
                // Nothing has made sure that this copy kept the marks.
                await mark?.put(throughout: [target])
            } catch {
                if (error as? CocoaError)?.code != .fileWriteFileExists, exists(target) {
                    throw PublicationRecovery.retained([target])
                }
                throw PublicationRecovery.engineError(error)
            }
        } catch {
            throw PublicationRecovery.engineError(error)
        }
    }

    /// Extracted and audited, waiting next to `destination` (same volume) to be moved into place.
    struct Staged {
        /// The staging folder; `root` holds the archive's contents.
        let folder: URL
        let root: URL
        let selection: [ArchiveEntry]?
        let report: ExtractReport
        var restoredMetadata = AppleDouble.Restored()
        /// The details of the archive's own top folder, for the folder Stow makes for its contents.
        var topFolderMetadata: [String: Data] = [:]
        /// What became of `selection`.
        var landed: Landed

        /// The chosen items that aren't here, and that the report doesn't tell of. The archive may have changed
        /// since it was listed.
        var unexplained: [String] {
            let told = report.removedLinks.map(\.path) + report.removedItems + report.unwritableItems
            return landed.missing.map(\.path).filter { path in
                !told.contains { PathParts.contains(path, in: $0) || PathParts.contains($0, in: path) }
            }
        }

        /// What to say of it where nothing but this puts it in place. `one`: only the chosen item itself is taken.
        func result(one: Bool = false) -> Result {
            Result(placed: [], report: report, restoredMetadata: restoredMetadata,
                   unplacedEntries: unexplained + (one ? landed.beside.map(\.lastPathComponent) : []))
        }

        /// The selected entries as they landed, or the archive's top-level items.
        @concurrent
        func items(allFolder: Preferences.ExtractAllFolder, folderName: String) async -> [(URL, String)] {
            if selection != nil { return landed.items + landed.beside.map { ($0, $0.lastPathComponent) } }
            let top = Extraction.contents(of: root)
            guard !top.isEmpty else { return [] }
            if top.count == 1 {
                let only = top[0]
                let alreadyNamed = only.lastPathComponent == folderName && Placement.isPlainFolder(only)
                if allFolder == .automatic || alreadyNamed { return [(only, only.lastPathComponent)] }
            }
            return [(root, folderName)]
        }

        /// Everything the archive has at its top level.
        @concurrent
        func contents() async -> [URL] { Extraction.contents(of: root) }

        func url(for entry: ArchiveEntry) -> URL { root.appending(path: entry.path) }

        func discard() async { await WorkFolders.shared.discard(folder) }
    }

    /// Extracts into a staging folder on `destination`'s volume and audits it there. `writesOnce` lets the engine
    /// extract right into it where that works (`letsEngineIn`); otherwise what it extracted is written a second
    /// time, by Stow. Not for what's to be installed: between the check of an app's signature and its
    /// installation, nobody but Stow has had the files.
    static func stage(_ archive: Archive, selection: [ArchiveEntry]?, near destination: URL, writesOnce: Bool = false,
                      skipSystemFiles: Bool = true,
                      onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Staged {
        guard let source = archive.source else { throw EngineError(.failed, String(localized: "This archive isn’t on disk.")) }
        let wanted = await Wanted(selection, in: archive)
        let engine = ArchiveEngine.shared
        var staging: URL?, incoming: URL?, detour: String?
        do {
            if writesOnce {
                let folder = try makeStaging(for: destination)
                staging = folder
                detour = whyEngineStaysOut(of: folder)
                if detour == nil { incoming = try makeFolder("Incoming", in: folder) }
            }
            let output = try await engine.extract(
                source.url, paths: wanted.paths, password: source.password, recovery: source.recovery, names: source.names,
                hasRepeats: source.hasRepeats,
                excludeMacHelperFiles: skipSystemFiles,
                preservedHelperPaths: wanted.helpers, restoreMacMetadata: !archive.appleDoublePaths.isEmpty,
                into: incoming, detour: detour, onProgress: onProgress)
            defer { engine.discard(output) }
            if Task.isCancelled { throw EngineError(.cancelled) }

            let folder = try staging ?? makeStaging(for: destination), root: URL
            staging = folder
            if output.isInPlace, let incoming {
                root = try takeBack(incoming, as: "Contents")
            } else {
                root = try makeFolder("Contents", in: folder)
                try await engine.receive(output, into: root)
            }
            if Task.isCancelled { throw EngineError(.cancelled) }
            let (report, restored, top) = try await finish(output.report, in: root, of: archive, chosen: wanted.selection ?? [])
            return Staged(folder: folder, root: root, selection: wanted.selection, report: report, restoredMetadata: restored,
                          topFolderMetadata: top, landed: await Landed(wanted.selection, in: root))
        } catch {
            if let staging {
                // An engine that's gone can have left a 7-Zip behind that still writes.
                if let incoming { _ = try? takeBack(incoming, as: "Abandoned") }
                await WorkFolders.shared.discard(staging)
            }
            let error = EngineError(error)
            throw staging != nil && destination == FileManager.default.temporaryDirectory ? error.onWorkingDisk : error
        }
    }

    /// Whether the engine may extract into `folder` itself.
    nonisolated static func letsEngineIn(_ folder: URL) -> Bool { whyEngineStaysOut(of: folder) == nil }

    /// Nil when the engine may extract into `folder` itself. Only on the disk its container is on, where what it
    /// writes is the same as in there: others have rules of their own for names, details and links, and are
    /// written to only once anyway. Not in Stow's container, where macOS marks what Stow writes as made by a
    /// sandboxed app (`makeStaging`), and other apps are to open files with that mark. Nor far down, where the
    /// archive's own paths could get too long for 7-Zip.
    nonisolated static func whyEngineStaysOut(of folder: URL) -> String? {
        var there = stat(), here = stat()
        guard stat(folder.path, &there) == 0, stat(FileManager.default.temporaryDirectory.path, &here) == 0,
              there.st_dev == here.st_dev else { return "destination on another disk" }
        guard folder.path.utf8.count < 250 else { return "long path to the destination" }
        return !isTestingInContainer && PathParts.contains(folder.path, in: NSHomeDirectory()) ? "destination in Stow's container" : nil
    }

    /// Tests can only write in Stow's container.
    @TaskLocal nonisolated static var isTestingInContainer = false

    private nonisolated static func makeFolder(_ name: String, in folder: URL) throws(EngineError) -> URL {
        let made = folder.appending(path: name, directoryHint: .isDirectory)
        guard mkdir(made.path, 0o777) == 0 else { throw EngineError(errno: errno) }
        return made
    }

    /// The engine's access is to a place: with another name, the folder is out of its reach.
    private nonisolated static func takeBack(_ folder: URL, as name: String) throws(EngineError) -> URL {
        let taken = folder.deletingLastPathComponent().appending(path: name, directoryHint: .isDirectory)
        guard renamex_np(folder.path, taken.path, UInt32(RENAME_EXCL)) == 0 else { throw EngineError(errno: errno) }
        return taken
    }

    /// What the engine is asked for. Goes through every name in the archive, so it's worked out off the
    /// main thread.
    private struct Wanted {
        /// Without what a selected folder brings along; nil for everything.
        let selection: [ArchiveEntry]?
        let paths: [String]
        /// Helper files chosen on purpose, even when a selected ordinary parent covers them.
        let helpers: [String]

        @concurrent
        init(_ chosen: [ArchiveEntry]?, in archive: Archive) async {
            helpers = archive.storedPaths(for: (chosen ?? []).filter { MacHelperFiles.isInsideHelper($0.path) })
            selection = chosen.flatMap { $0.isEmpty ? nil : $0.outermost }
            var paths = selection.map(archive.storedPaths(for:)) ?? []
            if !paths.isEmpty { paths = Array(Set(paths + helpers)).sorted() }
            // A Mac's AppleDouble files come along so their details can be put back (always: they're
            // the files' own details, not clutter). The engine reads them; the files themselves can't
            // cross over, since sandboxed directory listings hide `._` names.
            if !archive.appleDoublePaths.isEmpty, !paths.isEmpty { paths += appleDoubles(for: paths, in: archive.appleDoublePaths) }
            self.paths = paths
        }
    }

    /// Makes what arrived in `root` what the person sees in the browser, and audits it. Also gives what was put
    /// back on the files, and the details of the archive's own top folder.
    @concurrent
    private static func finish(_ received: ExtractReport, in root: URL, of archive: Archive,
                               chosen: [ArchiveEntry]) async throws(EngineError) -> (ExtractReport, AppleDouble.Restored, [String: Data]) {
        let checking = ExtractionSteps.check()
        defer { checking.end() }
        // Names 7-Zip decoded with the wrong code page get the names shown in the browser.
        if received.hasShownNames != true { LegacyNames.repair(archive.source?.renamed ?? [:], in: root) }
        // A disk image's window dressing (background art, volume icon, the Applications alias)
        // only means something in Finder's window for that image.
        // Someone who chose one of them on purpose gets it.
        for extra in archive.installerExtras where !chosen.contains(where: { PathParts.contains($0.path, in: extra) }) {
            try? FileManager.default.removeItem(at: root.appending(path: extra))
        }
        var metadata = received.macMetadata
        let top = metadata.removeValue(forKey: "") ?? [:]
        let restored = AppleDouble.apply(metadata, in: root)
        var report = received
        report.macMetadata = [:]
        let second = try await audit(root)
        report.removedLinks += second.removedLinks.filter { !report.removedLinks.contains($0) }
        report.removedItems += second.removedItems.filter { !report.removedItems.contains($0) }
        return (report, restored, top)
    }

    /// Inside the destination itself: publication stays on that volume, and — because the person chose
    /// that folder — what Stow writes there isn't marked "created by a sandboxed app, may not run"
    /// (see `com.apple.security.files.user-selected.executable` in App/Stow.entitlements). Staged
    /// in Stow's container instead, extracted apps and packages would refuse to open.
    /// Falls back to the system's replacement folder on volumes where that isn't possible.
    private static func makeStaging(for destination: URL) throws(EngineError) -> URL {
        let inside = destination.appending(path: ".stow-staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        if (try? FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)) != nil {
            WorkFolders.shared.note(inside)
            return inside
        }
        do {
            return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: destination, create: true)
        } catch {
            throw EngineError(error)
        }
    }

    /// Stow doesn't take the engine's word for it.
    @concurrent
    private static func audit(_ root: URL) async throws(EngineError) -> PathContainment.Audit {
        do {
            return try PathContainment.audit(staging: root)
        } catch {
            throw EngineError(.failed, error.localizedDescription)
        }
    }

    /// "Harbor Handoff.zip" → "Harbor Handoff"; "logs.tar.gz" → "logs"; a set's "Trip.part1.rar" and
    /// "Trip.zip.001" → "Trip".
    static func folderName(for archive: Archive) -> String {
        let name = SplitArchive.baseName(archive.name) ?? archive.name
        if archive.source?.volumes != nil, let part = LinkedPart(name) { return part.stem }
        let stem = SevenZip.tarSuffix(of: name).map { String(name.dropLast($0.count)) } ?? (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }

    /// The AppleDouble companions (`__MACOSX/dir/._name`, `dir/._name`) of the given stored paths.
    /// A selected folder also brings the `__MACOSX` companions of everything inside it: those live
    /// outside the folder, so extracting the folder alone would leave its files' details behind
    /// (inline `dir/._name` companions come with the folder anyway).
    nonisolated static func appleDoubles(for paths: [String], in available: Set<String>) -> [String] {
        func trimmed(_ path: String) -> String { path.hasSuffix("/") ? String(path.dropLast()) : path }
        let folders = Set(paths.map { "__MACOSX/" + trimmed($0) })
        var companions: [String: [String]] = [:]
        for path in available where PathParts.first(of: path) == "__MACOSX" {
            for folder in PathParts.folders(of: path) where folders.contains(folder) { companions[folder, default: []].append(path) }
        }
        var seen = Set<String>()
        return paths.flatMap { path -> [String] in
            let trimmed = trimmed(path)
            let name = (trimmed as NSString).lastPathComponent
            let parent = (trimmed as NSString).deletingLastPathComponent
            let inline = parent.isEmpty ? "._\(name)" : "\(parent)/._\(name)"
            let nested = (companions["__MACOSX/" + trimmed] ?? []).sorted()
            return ([inline, "__MACOSX/" + inline].filter(available.contains) + nested).filter { seen.insert($0).inserted }
        }
    }

    /// What became of the chosen items.
    struct Landed: Sendable {
        /// What there is of them, and the name each is to have.
        var items: [(URL, String)] = []
        /// A Mac's disk takes "A.txt" and "a.txt" for one name, and a ZIP can have one name twice. Then 7-Zip has put
        /// the second beside the first as "a_1.txt", which is what it's called when everything is extracted too.
        var beside: [URL] = []
        var missing: [ArchiveEntry] = []

        @concurrent
        init(_ chosen: [ArchiveEntry]?, in root: URL) async {
            var files: [String: Set<UInt64>] = [:], folders: [URL] = []
            for entry in chosen ?? [] {
                let url = root.appending(path: entry.path), folder = url.deletingLastPathComponent()
                var info = stat()
                guard lstat(url.path, &info) == 0 else { missing.append(entry); continue }
                // Two names for one file are one item, unless a TAR has the file under both.
                if files[PathParts.diskKey(entry.path), default: []].insert(info.st_ino).inserted { items.append((url, entry.name)) }
                if folders.last != folder { folders.append(folder) }
            }
            for folder in Set(folders) {
                for item in Extraction.contents(of: folder) {
                    let name = item.lastPathComponent
                    guard let original = Self.first(of: name) else { continue }
                    let place = PathParts.path(of: folder.path, inside: root.path).map { $0 + "/" } ?? ""
                    var info = stat()
                    guard files[PathParts.diskKey(place + original)] != nil, lstat(item.path, &info) == 0 else { continue }
                    // Not one that was chosen itself, nor found before: "D" and "d" can be one folder.
                    if files[PathParts.diskKey(place + name), default: []].insert(info.st_ino).inserted { beside.append(item) }
                }
            }
        }

        /// "a.txt" for "a_1.txt", as 7-Zip numbers names; nil for a name without such a number.
        private nonisolated static func first(of name: String) -> String? {
            let bytes = name.utf8
            var end = bytes.lastIndex(of: UInt8(ascii: ".")) ?? bytes.endIndex
            if end == bytes.startIndex { end = bytes.endIndex } // ".hidden_1"
            let digits = bytes[..<end].reversed().prefix { (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }.count
            guard digits > 0, let mark = bytes.index(end, offsetBy: -digits - 1, limitedBy: bytes.startIndex),
                  bytes[mark] == UInt8(ascii: "_") else { return nil }
            return String(name[..<mark]) + name[end...]
        }
    }

    /// What's right inside a staged folder, with the files `FileManager` never lists (`AppleDouble.files`).
    nonisolated static func contents(of folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []) + AppleDouble.ownFiles(in: folder)
    }

    /// Without following links: a staged link pointing at a sibling still counts.
    nonisolated static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
}
