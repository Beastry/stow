import Foundation

/// A failure in plain words: what happened, what to do about it, and the one thing Stow can do
/// next. Every error alert, failed capsule and failed batch row says it the same way.
struct Failure: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case notAnArchive, missingParts, damaged, needsPassword, diskFull, noWriteAccess, folderGone, noReadAccess, engine, appRunning,
             sourceMissing, sourceUnreadable, unsupportedMethod, changedMeanwhile, fileGone, fileEmpty,
             /// Everything Stow could see was extracted, but the archive may have held more.
             mayLackFiles,
             /// What's to be replaced is locked or someone else's (#570).
             oldStays, other
    }

    /// The one next step a failure offers, besides dismissing it.
    enum Action: Equatable, Sendable {
        /// Run the same step again.
        case tryAgain
        /// Run it again somewhere else (the step asks where).
        case chooseFolder
        /// Reveal the file in Finder.
        case showInFinder
        /// Open the archive in Stow's window, where its password can be entered.
        case openInStow
        /// Hand the file to macOS (disk images Stow can't read; Finder mounts them).
        case openInFinder

        var title: String {
            switch self {
            case .tryAgain: String(localized: "Try Again")
            case .chooseFolder: String(localized: "Choose Another Folder")
            case .showInFinder: String(localized: "Show in Finder")
            case .openInStow: String(localized: "Open in Stow")
            case .openInFinder: String(localized: "Open in Finder")
            }
        }

        var symbol: String {
            switch self {
            case .tryAgain: "arrow.clockwise"
            case .chooseFolder: "folder.badge.plus"
            case .showInFinder: "folder"
            case .openInStow: "lock.open"
            case .openInFinder: "macwindow"
            }
        }
    }

    /// What Stow was doing; it picks the words for the catch-all case.
    enum Operation: Sendable {
        case open, extract, install, pack, copy, verify
        /// Fonts work in one folder only, so there's no other to choose.
        case installFonts

        func couldNot(_ name: String) -> String {
            switch self {
            case .open: String(localized: "Couldn’t open “\(name)”")
            case .extract: String(localized: "Couldn’t extract “\(name)”")
            case .install, .installFonts: String(localized: "Couldn’t install “\(name)”")
            case .pack: String(localized: "Couldn’t pack “\(name)”")
            case .copy: String(localized: "Couldn’t copy from “\(name)”")
            case .verify: String(localized: "Couldn’t check “\(name)”")
            }
        }
    }

    var kind: Kind
    /// What happened, as a short sentence: "“Field Recordings.7z” is damaged".
    var title: String
    /// What to do about it: one or two sentences.
    var advice: String
    var action: Action?
    /// Stable code for bug reports: "EXT-120".
    var code: ErrorCode
    /// The error's own words and codes, for the copied details (not shown on screen).
    var diagnostic = ""
    /// The error without its words, for a problem report (#455).
    var facts = ProblemFacts()
    /// The files a check found damaged.
    var damagedFiles: DamagedFiles?

    /// What "Copy Details" puts on the clipboard.
    var report: String { ErrorReport.text(for: self) }

    /// A few words for a row that already shows the file's name.
    var brief: String {
        switch kind {
        case .notAnArchive: String(localized: "Not an archive Stow can read")
        case .missingParts: String(localized: "Missing archive parts — keep all parts together")
        case .damaged: damagedFiles.map(Self.brief) ?? String(localized: "Damaged — download it again")
        case .needsPassword: String(localized: "Needs its password")
        case .diskFull: String(localized: "Not enough space")
        case .noReadAccess: String(localized: "Can’t read the archive")
        case .noWriteAccess: String(localized: "Can’t save to this folder")
        case .oldStays: String(localized: "Can’t replace the one that’s there")
        case .folderGone: String(localized: "The folder is gone")
        case .engine: title
        case .appRunning: String(localized: "Quit the app, then install again")
        case .sourceMissing: String(localized: "A file in it was moved or deleted")
        case .sourceUnreadable: String(localized: "Stow may not read a file in it")
        case .unsupportedMethod: String(localized: "Packed in a way Stow can’t read")
        case .changedMeanwhile: String(localized: "Changed while Stow was reading it")
        case .fileGone: String(localized: "Moved or deleted")
        case .fileEmpty: String(localized: "Empty file")
        case .mayLackFiles: String(localized: "Extracted, but files may be missing")
        case .other: String(localized: "Didn’t finish — try again")
        }
    }

    /// A message that has no more to say (Stow's own limits, like nesting depth).
    /// `error` is what stopped it, when something did; only its codes go in a problem report.
    init(_ title: String, advice: String = "", action: Action? = nil, code: ErrorCode = ErrorCode(.general, .limit),
         error: (any Error)? = nil) {
        self.init(kind: .other, title: title, advice: advice, action: action, code: code)
        if let error { facts = ProblemFacts(error) }
    }

    init(kind: Kind, title: String, advice: String, action: Action? = nil, code: ErrorCode? = nil) {
        self.kind = kind
        self.title = title
        self.advice = advice
        self.action = action
        self.code = code ?? ErrorCode(.general, Self.reason(for: kind))
    }

    /// The code's reason for a kind, when nothing more precise is known.
    static func reason(for kind: Kind) -> ErrorCode.Reason {
        switch kind {
        case .notAnArchive: .notAnArchive
        case .missingParts: .missingVolume
        case .damaged: .damagedData
        case .needsPassword: .passwordRequired
        case .diskFull: .diskFull
        case .noReadAccess, .sourceUnreadable: .noReadAccess
        case .noWriteAccess, .oldStays: .noWriteAccess
        case .folderGone: .folderGone
        case .engine: .engineStopped
        case .appRunning: .appRunning
        case .sourceMissing: .sourceMissing
        case .unsupportedMethod: .unsupportedMethod
        case .changedMeanwhile: .changedOnDisk
        case .fileGone: .fileGone
        case .fileEmpty: .fileEmpty
        case .mayLackFiles, .other: .unknown
        }
    }

    /// A failure to read `url`. Disk images Stow can't read (encrypted, unusual formats) say so, and that
    /// Finder can open them. When the folder it was extracted to is gone and took `url` along, that's what counts:
    /// another folder doesn't help.
    static func reading(_ url: URL, _ error: any Error, _ operation: Operation, destination: URL? = nil) -> Failure {
        let failure = Failure(error, operation, name: url.lastPathComponent, destination: destination)
        if failure.kind == .folderGone, ArchiveFile.isGone(url), !EngineError(error).namesLeftovers {
            var both = Failure(EngineError(.fileGone), operation, name: url.lastPathComponent)
            both.diagnostic = failure.diagnostic
            both.facts = failure.facts
            return both
        }
        guard failure.kind == .notAnArchive, DiskImageCheck.isDiskImage(url) else { return failure }
        var explained = Failure(kind: .notAnArchive, title: String(localized: "Stow can’t look inside “\(url.lastPathComponent)”"),
                                advice: DiskImageCheck.explain(EngineError(error), for: url).message,
                                action: .openInFinder, code: failure.code)
        explained.diagnostic = failure.diagnostic
        explained.facts = failure.facts
        return explained
    }

    /// A pack's failure. When something it was packing went away after it was chosen (#393), it
    /// says what's gone and offers no Try Again: packing the same list again can't succeed.
    static func packing(_ error: any Error, name: String, destination: URL?, needs bytes: Int64 = 0,
                        sources: [URL]) -> Failure {
        let engine = EngineError(error)
        guard engine.failure != .cancelled, let gone = missingSource(among: sources) else {
            return Failure(error, .pack, name: name, destination: destination, needs: bytes)
        }
        var failure = Failure(kind: .sourceMissing, title: String(localized: "“\(gone)” is no longer there"),
                              advice: String(localized: "It was moved or deleted after you chose it, so nothing was written. Pack again without it, or put it back first."),
                              code: ErrorCode(.pack, .sourceMissing))
        failure.diagnostic = ErrorReport.diagnostic(for: error, message: engine.message)
        failure.facts = ProblemFacts(error, message: engine.message, fileName: name)
        return failure
    }

    /// The outermost of `sources` that's gone, by name: a deleted folder rather than the first
    /// file in it, an ejected disk rather than a file on it. Only "no such file" counts; a file
    /// Stow merely may not read is still there.
    static func missingSource(among sources: [URL]) -> String? {
        func isGone(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) != 0 && errno == ENOENT
        }
        for source in sources where isGone(source.path) {
            var gone = source.standardizedFileURL
            while gone.pathComponents.count > 2, isGone(gone.deletingLastPathComponent().path) {
                gone = gone.deletingLastPathComponent()
            }
            return gone.lastPathComponent
        }
        return nil
    }

    /// Explains `error` from `operation` on the archive (or file) `name`. `destination` is where
    /// Stow was writing, if anywhere: a full, read-only or missing folder is recognised there even when the
    /// engine's words don't say so. `needs` is roughly how much it meant to write.
    init(_ error: any Error, _ operation: Operation, name: String, destination: URL? = nil, needs bytes: Int64 = 0) {
        if let running = error as? Installer.RunningApp {
            self.init(kind: .appRunning, title: operation.couldNot(name),
                      advice: running.isStow
                          ? String(localized: "Stow can’t replace itself while it’s open.") + " "
                              + String(localized: "Choose Stow › Check for Updates… to update it, or quit Stow and copy the new one in Finder.")
                          : running.localizedDescription + " " + String(localized: "The installed app wasn’t changed."),
                      action: running.isStow ? nil : .tryAgain, code: ErrorCode(operation.area, .appRunning))
            diagnostic = ErrorReport.diagnostic(for: error, message: running.localizedDescription)
            facts = ProblemFacts(error)
            return
        }
        let engine = EngineError(error)
        if engine.unreadableItem == name, operation != .pack {
            // The archive itself, whatever folder it was being extracted to.
            self.init(kind: .noReadAccess, title: String(localized: "Stow isn’t allowed to read “\(name)”"),
                      advice: String(localized: "Stow still can’t read this file. Check its permissions in Finder, or save a copy to Downloads and open that copy."),
                      action: .showInFinder, code: ErrorCode(operation.area, .noReadAccess))
            diagnostic = ErrorReport.diagnostic(for: error, message: engine.message)
            facts = ProblemFacts(error, message: engine.message, fileName: name)
            return
        }
        if let item = engine.unreadableItem {
            // Before looking for a cause: the folder being written to has nothing to do with it.
            self.init(kind: .sourceUnreadable, title: String(localized: "Stow can’t read “\(item)”"),
                      advice: String(localized: "You don’t have permission to read it, so nothing was written. Change its permissions in Finder, or pack again without it."),
                      action: .tryAgain, code: ErrorCode(operation.area, .noReadAccess))
            diagnostic = ErrorReport.diagnostic(for: error, message: engine.message)
            facts = ProblemFacts(error, message: engine.message, fileName: name)
            return
        }
        if let item = engine.immovableItem, destination.map(FolderAccess.canWrite) != false {
            // The folder takes new files, and nothing is wrong with the archive: it's this one item.
            self.init(kind: .oldStays, title: String(localized: "Couldn’t replace “\(item)”"),
                      advice: String(localized: "The one that’s already there can’t be moved to the Trash. It may be locked or belong to someone else, or its disk has no Trash. Remove it in Finder, then try again. Nothing was changed."),
                      action: .tryAgain, code: ErrorCode(operation.area, .noWriteAccess))
            diagnostic = ErrorReport.diagnostic(for: error, message: engine.message)
            facts = ProblemFacts(error, message: engine.message, fileName: name)
            return
        }
        let cause = Self.cause(of: error, message: engine.message, destination: destination)
        self.init(explaining: engine, cause: cause, operation, name: name, destination: destination, needs: bytes)
        code = ErrorCode(operation.area, Self.reason(failure: engine.failure, cause: cause, message: engine.message))
        diagnostic = ErrorReport.diagnostic(for: error, message: engine.message)
        facts = ProblemFacts(error, message: engine.message, damage: engine.damage, fileName: name)
        if let damage = engine.damage {
            damagedFiles = damage
            if damage.count > 1 {
                diagnostic += "\nDamaged files (\(damage.count)): " + damage.names.joined(separator: ", ")
                    + (damage.count > damage.names.count ? ", …" : "")
            }
        }
    }

    /// The code's reason: the cause read from the error when there is one, otherwise the engine's.
    static func reason(failure: EngineFailure, cause: Cause?, message: String) -> ErrorCode.Reason {
        switch (failure, cause) {
        case (.missingVolume, _), (.notAnArchive, _), (.passwordRequired, _), (.wrongPassword, _), (.engineMissing, _),
             (.incompatibleVersion, _), (.connectionLost, _), (.cancelled, _), (.changedOnDisk, _),
             (.severalPasswords, _), (.fileGone, _), (.fileEmpty, _), (.inputChanged, _):
            return ErrorCode.reason(for: failure)
        case (_, .damaged(let file)):
            return file == nil && !message.contains("Data Error") && !message.contains("CRC Failed") ? .damagedStructure : .damagedData
        case (_, .noReadAccess): return .noReadAccess
        case (_, .diskFull), (_, .workingDiskFull): return .diskFull
        case (_, .noWriteAccess): return .noWriteAccess
        case (_, .folderGone): return .folderGone
        case (_, .unsupportedMethod): return .unsupportedMethod
        default: return .unknown
        }
    }

    private init(explaining engine: EngineError, cause: Cause?, _ operation: Operation, name: String,
                 destination: URL?, needs bytes: Int64) {
        switch (engine.failure, cause) {
        case (.fileGone, _):
            self.init(kind: .fileGone, title: String(localized: "“\(name)” is no longer there"),
                      advice: String(localized: "It was moved, renamed or deleted, or its disk isn’t connected. Put it back or connect the disk, then try again."),
                      action: .tryAgain)
        case (.fileEmpty, _):
            self.init(kind: .fileEmpty, title: String(localized: "“\(name)” is empty"),
                      advice: String(localized: "There’s nothing in the file, so it probably didn’t finish downloading or copying.") + " "
                          + String(localized: "Download it again, or ask the sender for a fresh copy."),
                      action: .showInFinder)
        case (.missingVolume, _):
            self.init(kind: .missingParts,
                      title: String(localized: "“\(name)” needs all its archive parts"),
                      advice: engine.message, action: .showInFinder)
        case (.notAnArchive, _):
            self.init(kind: .notAnArchive,
                      title: String(localized: "“\(name)” isn’t an archive Stow can read"),
                      advice: String(localized: "It may be another kind of file, or it didn’t finish downloading. Download it again, or open it with the app it came from."),
                      action: .showInFinder)
        case (.severalPasswords, _):
            self.init(kind: .needsPassword,
                      title: String(localized: "“\(name)” uses more than one password"),
                      advice: String(localized: "Stow can check it only when one password opens every file. Extracting it asks for each password and checks the files on the way."),
                      action: .showInFinder)
        case (.passwordRequired, _) where operation == .verify, (.wrongPassword, _) where operation == .verify:
            self.init(kind: .needsPassword,
                      title: String(localized: "“\(name)” needs its password"),
                      advice: String(localized: "It wasn’t checked. Try again and enter its password."),
                      action: .tryAgain)
        case (.changedOnDisk, _) where operation == .verify:
            self.init(kind: .changedMeanwhile,
                      title: String(localized: "“\(name)” changed during the check"),
                      advice: String(localized: "Another app saved or replaced it, so there’s no result for either version. Try again once it’s finished."),
                      action: .tryAgain)
        case (.inputChanged, _):
            self.init(kind: .changedMeanwhile, title: operation.couldNot(name), advice: engine.message, action: .tryAgain)
        case (.changedOnDisk, _) where operation == .open || operation == .extract:
            self.init(kind: .changedMeanwhile, title: operation.couldNot(name),
                      advice: String(localized: "Another app saved or replaced it while Stow was reading it. Try again once it’s finished."),
                      action: .tryAgain)
        case (.passwordRequired, _), (.wrongPassword, _):
            self.init(kind: .needsPassword,
                      title: String(localized: "“\(name)” needs its password"),
                      advice: String(localized: "Open it in Stow to enter the password, then extract it from there."),
                      action: .openInStow)
        case (.engineMissing, _), (.incompatibleVersion, _):
            self.init(kind: .engine, title: engine.message,
                      advice: String(localized: "Download Stow again and replace the copy in Applications. Your archives aren’t affected."))
        case (.connectionLost, _):
            self.init(kind: .engine, title: String(localized: "Stow’s archive engine stopped unexpectedly"),
                      advice: String(localized: "Nothing was left half-written. Try again; if it keeps happening, restart your Mac."),
                      action: .tryAgain)
        case (_, .unsupportedMethod):
            self.init(kind: .unsupportedMethod,
                      title: String(localized: "“\(name)” is packed in a way Stow can’t read"),
                      advice: String(localized: "It uses a compression method Stow doesn’t support. That doesn’t mean it’s damaged: the app that made it can probably open it."),
                      action: .showInFinder)
        case (_, .damaged) where engine.damage != nil:
            let files = engine.damage.map(Self.listed) ?? ""
            let next = SplitArchive.baseName(name) == nil
                ? String(localized: "Download it again, or ask the sender for a fresh copy.")
                : String(localized: "One of its parts may be damaged or come from another copy. Download all the parts again, or ask the sender for them.")
            self.init(kind: .damaged, title: String(localized: "“\(name)” is damaged"), advice: files + " " + next,
                      action: .showInFinder)
        case (_, .damaged(let file)):
            let part = file.map { String(localized: "Part of it (“\($0)”) doesn’t match what was packed.") }
                ?? String(localized: "Part of it doesn’t match what was packed.")
            self.init(kind: .damaged, title: String(localized: "“\(name)” is damaged"),
                      advice: part + " " + String(localized: "Download it again, or ask the sender for a fresh copy."),
                      action: operation == .open || operation == .verify ? .showInFinder : nil)
        case (_, .diskFull(let volume)) where operation == .installFonts:
            self.init(kind: .diskFull, title: Self.full(volume),
                      advice: Self.needed(bytes, at: destination) + String(localized: "Free up some space, then try again. Nothing was left half-written."),
                      action: .tryAgain)
        case (_, .diskFull(let volume)):
            self.init(kind: .diskFull, title: Self.full(volume),
                      advice: Self.needed(bytes, at: destination) + String(localized: "Free up some space, or choose a folder on another disk. Nothing was left half-written."),
                      action: .chooseFolder)
        case (_, .workingDiskFull(let volume)) where operation == .verify:
            self.init(kind: .diskFull, title: Self.full(volume),
                      advice: String(localized: "Stow needs some space there while it checks an archive. Free up some space, then try again."),
                      action: .tryAgain)
        case (_, .workingDiskFull(let volume)):
            // No "choose another folder": wherever the files go, the engine needs this disk first.
            self.init(kind: .diskFull, title: Self.full(volume),
                      advice: Self.needed(bytes, at: FileManager.default.temporaryDirectory)
                          + String(localized: "Stow works there first, whichever folder you choose. Free up some space, then try again. Nothing was left half-written."),
                      action: .tryAgain)
        case (_, .noReadAccess) where operation == .pack:
            self.init(kind: .noReadAccess, title: operation.couldNot(name),
                      advice: String(localized: "Stow couldn’t read the files. Check their permissions in Finder, then try again. Your files weren’t changed."),
                      action: .tryAgain)
        case (_, .noReadAccess):
            self.init(kind: .noReadAccess, title: operation.couldNot(name),
                      advice: String(localized: "Stow couldn’t read the archive. Try opening it again. Your files weren’t changed."),
                      action: .tryAgain)
        case (_, .noWriteAccess(let folder)):
            self.init(kind: .noWriteAccess,
                      title: folder.map { String(localized: "Stow can’t save to “\($0)”") }
                          ?? String(localized: "Stow can’t save there"),
                      advice: operation == .installFonts
                          ? String(localized: "The folder is read-only or belongs to someone else. Check its permissions in Finder, then try again.")
                          : String(localized: "The folder is read-only or belongs to someone else. Choose another folder, such as Downloads."),
                      action: operation == .installFonts ? .tryAgain : .chooseFolder)
        case (_, .folderGone(let folder)):
            // Installing has one place to go, and asks for it again.
            let next = [.install, .installFonts].contains(operation)
                ? String(localized: "It was moved, renamed or deleted, or its disk isn’t connected. Put it back or connect the disk, then try again.")
                : String(localized: "It was moved, renamed or deleted, or its disk isn’t connected. Choose another folder.")
            self.init(kind: .folderGone, title: String(localized: "“\(folder)” is no longer there"),
                      advice: next + (engine.namesLeftovers ? " " + engine.message : ""),
                      action: [.install, .installFonts].contains(operation) ? .tryAgain : .chooseFolder)
        default:
            let detail = engine.message.trimmingCharacters(in: .whitespacesAndNewlines)
            let sentence = detail.isEmpty || detail.hasSuffix(".") ? detail : detail + "."
            // Packing never touches the originals, and there's no archive yet that could be damaged.
            let next = operation == .pack
                ? String(localized: "Try again. Your files weren’t changed.")
                : String(localized: "Try again; if it fails the same way, the archive may be damaged.")
            self.init(kind: .other, title: operation.couldNot(name),
                      advice: (sentence.isEmpty ? "" : sentence + " ") + next,
                      action: .tryAgain)
        }
    }

    /// "“b.bin” is damaged", "3 files are damaged": for a row that already names the archive.
    private static func brief(_ damage: DamagedFiles) -> String {
        damage.count == 1 ? String(localized: "“\((damage.names[0] as NSString).lastPathComponent)” is damaged")
            : String(localized: "\(damage.count) files are damaged")
    }

    /// The damaged files, the first few by name.
    private static func listed(_ damage: DamagedFiles) -> String {
        let shown = damage.names.prefix(3).map { "“\($0)”" }
        guard damage.count > 1 else { return String(localized: "\(shown[0]) doesn’t match what was packed.") }
        let rest = damage.count - shown.count
        let names = rest > 0 ? shown + [String(localized: "\(rest) more files")] : shown
        return String(localized: "\(names.formatted(.list(type: .and))) don’t match what was packed.")
    }

    private static func full(_ volume: String?) -> String {
        volume.map { String(localized: "There isn’t enough space on “\($0)”") } ?? String(localized: "There isn’t enough space")
    }

    /// "It needs about 189 MB; 12 MB is free. ", when both are known and it doesn't fit.
    private static func needed(_ bytes: Int64, at folder: URL?) -> String {
        guard bytes > 0, let free = folder.flatMap(availableCapacity), free < bytes else { return "" }
        return String(localized: "It needs about \(bytes.bytes); \(free.bytes) is free.") + " "
    }

    // MARK: - Diagnosis

    enum Cause: Equatable {
        case damaged(file: String?)
        case diskFull(volume: String?)
        /// The disk the engine works on, whatever the destination (#426).
        case workingDiskFull(volume: String?)
        case noWriteAccess(folder: String?)
        /// The destination, a folder it's in, or the disk it's on.
        case folderGone(String)
        case noReadAccess
        /// 7-Zip has no decoder for a method the archive uses.
        case unsupportedMethod
    }

    /// Reads the cause from the error's code when it still has one, from 7-Zip's own (English,
    /// unlocalised) words in the message, and finally from the destination itself.
    static func cause(of error: any Error, message: String, destination: URL?) -> Cause? {
        let volume = destination.flatMap(volumeName)
        let gone = destination.flatMap { missingSource(among: [$0]) }
        // The sandbox can word a folder that's gone as one Stow may not write to.
        let noWriteAccess = gone.map(Cause.folderGone)
            ?? .noWriteAccess(folder: destination.map { FileManager.default.displayName(atPath: $0.path) })
        let lower = message.lowercased()
        switch EngineError(error).failure {
        case .workingDiskFull: return .workingDiskFull(volume: volumeName(FileManager.default.temporaryDirectory))
        case .diskFull: return .diskFull(volume: volume)
        default: break
        }
        // Cocoa write/read codes must win before the destination heuristic: tests and alerts
        // often pass a write-permission NSError with no destination URL.
        let cocoa = error as NSError
        if cocoa.domain == NSCocoaErrorDomain {
            switch cocoa.code {
            case NSFileWriteOutOfSpaceError:
                return .diskFull(volume: volume)
            case NSFileReadNoPermissionError:
                return .noReadAccess
            case NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError:
                return noWriteAccess
            default: break
            }
        }
        if let code = posixCode(error) {
            if code == ENOSPC || code == EDQUOT { return .diskFull(volume: volume) }
            if code == EACCES || code == EPERM || code == EROFS {
                return destination == nil || lower.contains(" : opening :") ? .noReadAccess : noWriteAccess
            }
        }
        if message.contains("Unsupported Method : ") { return .unsupportedMethod }
        if let damage = damagedFile(in: message) { return .damaged(file: damage.isEmpty ? nil : damage) }
        // 7-Zip's "errno=13 : Permission denied". The whole number: 12 is no memory, not 1.
        let number = lower.firstMatch(of: /errno=([0-9]+)/).flatMap { Int32($0.1) }
        if number == ENOSPC || ["no space left", "not enough space", "disk is full", "out of space"].contains(where: lower.contains) {
            return .diskFull(volume: volume)
        }
        if number.map([EPERM, EACCES, EROFS].contains) == true
            || ["permission denied", "operation not permitted", "read-only file system", "don’t have permission"].contains(where: lower.contains) {
            return destination == nil || lower.contains(" : opening :") ? .noReadAccess : noWriteAccess
        }
        guard let destination else { return nil }
        // Whatever step noticed first, and however it put that.
        if let gone { return .folderGone(gone) }
        if let free = availableCapacity(destination), free < 1 << 20 { return .diskFull(volume: volume) }
        if FileManager.default.fileExists(atPath: destination.path), !FolderAccess.canWrite(destination) {
            return noWriteAccess
        }
        return nil
    }

    /// 7-Zip's damage reports: "Data Error : Docs/a.txt", "CRC Failed : …", "Unexpected end of
    /// data : …", "Unexpected end of archive", "Headers Error". Returns the damaged file's name (""
    /// when 7-Zip didn't name one).
    static func damagedFile(in message: String) -> String? {
        let naming = ["Data Error", "CRC Failed", "Unexpected end of data"] // " : " and the file follow
        let markers = naming + ["Unexpected end of archive", "Headers Error", "Unconfirmed start of archive"]
        guard let marker = markers.first(where: message.contains) else { return nil }
        guard naming.contains(marker),
              let separator = message.range(of: " : ", options: .backwards) else { return "" }
        return message[separator.upperBound...].trimmingCharacters(in: .whitespaces)
    }

    private static func posixCode(_ error: any Error) -> Int32? {
        var current: NSError? = error as NSError
        while let error = current {
            if error.domain == NSPOSIXErrorDomain { return Int32(error.code) }
            if error.domain == NSCocoaErrorDomain {
                switch error.code {
                case NSFileWriteOutOfSpaceError: return ENOSPC
                case NSFileReadNoPermissionError, NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError: return EACCES
                default: break
                }
            }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    static func availableCapacity(_ url: URL) -> Int64? {
        let existing = sequence(first: url) { $0.path == "/" ? nil : $0.deletingLastPathComponent() }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        guard let values = try? existing?.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                     .volumeAvailableCapacityKey]) else { return nil }
        return reportedCapacity(important: values.volumeAvailableCapacityForImportantUsage,
                                regular: values.volumeAvailableCapacity.map(Int64.init))
    }

    // Some volumes report zero for the important-usage key even when ordinary free space is
    // available. Prefer the ordinary value in that case, rather than inventing a full disk.
    static func reportedCapacity(important: Int64?, regular: Int64?) -> Int64? {
        if let important, important > 0 { return important }
        return regular ?? important
    }

    static func volumeName(_ url: URL) -> String? {
        try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName
    }
}
