import AppKit
import SwiftUI

/// The questions extraction, installs and packing ask, as `PromptCard` sheets on the front window
/// — the same look as the password sheet and failures. Safe choices are the default button;
/// nothing destructive happens on Return alone.
enum Prompts {
    static func ask(_ question: Installer.Question) async -> Installer.Answer {
        let prompt: Prompt
        let cancel = Prompt.Choice(title: String(localized: "Cancel"), role: .cancel)
        switch question {
        case .signature(let app, let verdict):
            let finding = verdict.finding
            prompt = Prompt(symbol: verdict == .broken ? "xmark.shield.fill" : "exclamationmark.shield.fill",
                            tint: verdict == .broken ? .red : .yellow,
                            title: verdict.headline(app: Installer.displayName(app)),
                            message: finding.detail + String(localized: " Install it anyway?"),
                            choices: [.init(title: String(localized: "Install Anyway")),
                                      .init(title: String(localized: "Cancel"), role: .primary)])
            // Cancel is the safe default here; Escape answers it too.
            let answer = await present(prompt)
            return answer.choice == 0 ? .proceed : .cancel
        case .replaceApp(let app, let installed, let incoming, let lacksItems):
            let name = Installer.displayName(app)
            var details: [(String, String)] = []
            if let installed { details.append((String(localized: "Installed"), String(localized: "Version \(installed)"))) }
            if let incoming { details.append((String(localized: "In the archive"), String(localized: "Version \(incoming)"))) }
            let message = switch (installed, incoming) {
            case let (old?, new?) where old == new:
                String(localized: "Both are version \(old). The installed one moves to the Trash.")
            case let (old?, new?):
                String(localized: "Version \(old) moves to the Trash and version \(new) takes its place.")
            default:
                String(localized: "The installed one moves to the Trash, so you can put it back.")
            }
            if lacksItems {
                return switch await present(incompleteApp(name, details: details)).choice {
                case 0: .proceed
                case 1: .alternate
                default: .cancel
                }
            }
            prompt = Prompt(symbol: "square.and.arrow.down.on.square.fill", title: String(localized: "Replace the installed “\(name)”?"),
                            message: message, details: details,
                            choices: [cancel, .init(title: String(localized: "Keep Both")),
                                      .init(title: String(localized: "Replace"), role: .primary)])
        case .replaceFonts(let names):
            prompt = Prompt(symbol: "character",
                            title: names.count == 1 ? String(localized: "“\(names[0])” is already installed.")
                                : String(localized: "\(names.count) of these fonts are already installed."),
                            message: String(localized: "Replacing moves the installed copies to the Trash. Skip installs only the new ones."),
                            choices: [cancel, .init(title: String(localized: "Skip")),
                                      .init(title: String(localized: "Replace"), role: .primary)])
        }
        return switch await present(prompt).choice {
        case 2: .proceed
        case 1: .alternate
        default: .cancel
        }
    }

    /// An app that didn't come out whole would take a working one's place (#570). That one stays unless people say otherwise.
    static func incompleteApp(_ name: String, details: [(String, String)]) -> Prompt {
        Prompt(symbol: "exclamationmark.triangle.fill", tint: .yellow, title: String(localized: "The new “\(name)” is incomplete."),
               message: String(localized: "Some items in it weren’t extracted, so it may not open. If you replace the installed one, that moves to the Trash."),
               details: details,
               choices: [.init(title: String(localized: "Replace Anyway")), .init(title: String(localized: "Keep Both")),
                         .init(title: String(localized: "Cancel"), role: .primary)])
    }

    /// Nil means stop (and undo).
    static func resolve(_ conflict: Placement.Conflict) async -> (Placement.Resolution, forAll: Bool)? {
        let folder = FileManager.default.displayName(atPath: conflict.existing.deletingLastPathComponent().path)
        let stop = Prompt.Choice(title: String(localized: "Stop"), role: .cancel)
        let prompt: Prompt
        let choices: [Placement.Resolution?]
        if conflict.canMerge {
            prompt = Prompt(symbol: "folder.fill",
                            title: String(localized: "A folder named “\(conflict.name)” is already in “\(folder)”."),
                            message: String(localized: "Merge puts the extracted contents into it; files already there stay unless you choose to replace them. Keep Both adds this one as “\(PathParts.numbered(conflict.name, 2, isFolder: true))”."),
                            choices: [stop, .init(title: String(localized: "Keep Both")),
                                      .init(title: String(localized: "Merge"), role: .primary)],
                            suppression: String(localized: "Do the same for other folders"))
            choices = [nil, .keepBoth, .merge]
        } else {
            prompt = Prompt(symbol: "doc.on.doc.fill",
                            title: String(localized: "“\(conflict.name)” is already in “\(folder)”."),
                            message: String(localized: "Keep Both adds this one as “\(PathParts.numbered(conflict.name, 2, isFolder: Placement.isPlainFolder(conflict.incoming)))”. Replacing moves the existing one to the Trash."),
                            details: [(String(localized: "Existing"), describe(conflict.existing)),
                                      (String(localized: "Extracted"), describe(conflict.incoming))],
                            choices: [stop, .init(title: String(localized: "Skip")), .init(title: String(localized: "Replace")),
                                      .init(title: String(localized: "Keep Both"), role: .primary)],
                            suppression: String(localized: "Do the same for other files"))
            choices = [nil, .skip, .replace, .keepBoth]
        }
        let answer = await present(prompt)
        guard let resolution = choices[answer.choice] else { return nil }
        return (resolution, answer.suppress)
    }

    /// Whether to move the archive(s) to the Trash, and whether to stop asking.
    static func trashArchives(_ names: [String], after action: String) async -> (trash: Bool, remember: Bool) {
        let prompt = Prompt(symbol: "trash",
                            title: names.count == 1 ? String(localized: "Move “\(names[0])” to the Trash?") : String(localized: "Move \(names.count) archives to the Trash?"),
                            message: String(localized: "\(action) You can put \(names.count == 1 ? String(localized: "it") : String(localized: "them")) back from the Trash."),
                            choices: [.init(title: String(localized: "Move to Trash")),
                                      .init(title: String(localized: "Keep"), role: .primary)],
                            suppression: String(localized: "Don’t ask again"))
        let answer = await present(prompt)
        return (answer.choice == 0, answer.suppress)
    }

    static func describe(_ url: URL) -> String {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]) else {
            return String(localized: "no details")
        }
        let kind = values.isDirectory == true ? String(localized: "folder") : Int64(values.fileSize ?? 0).bytes
        let date = values.contentModificationDate?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "unknown date")
        return String(localized: "\(kind), \(date)")
    }
}

/// Applies the conflict settings, asks when they say "ask", and remembers "do the same" for the
/// rest of one extraction (or batch). Replace is for what was there before: two archives of one
/// batch that hold the same name both keep theirs.
final class ConflictPolicy {
    private var folder: Preferences.FolderConflict
    private var file: Preferences.FileConflict
    private var placed = Placement.Placed()
    private let ask: (Placement.Conflict) async -> (Placement.Resolution, forAll: Bool)?

    init(_ values: Preferences.Values = Preferences.current,
         ask: @escaping (Placement.Conflict) async -> (Placement.Resolution, forAll: Bool)? = Prompts.resolve) {
        folder = values.folderConflict
        file = values.fileConflict
        self.ask = ask
    }

    var resolver: Placement.Resolver {
        { conflict throws(EngineError) in try await self.resolve(conflict) }
    }

    /// What an earlier archive of the batch has put in place.
    func didPlace(_ added: [URL]) {
        for url in added { placed.insert(url) }
    }

    func resolve(_ conflict: Placement.Conflict) async throws(EngineError) -> Placement.Resolution {
        if conflict.canMerge {
            switch folder {
            case .merge: return .merge
            case .keepBoth: return .keepBoth
            case .ask: break
            }
        } else {
            switch file {
            case .replace: return conflict.isOwnResult || placed.covers(conflict.existing) ? .keepBoth : .replace
            case .keepBoth: return .keepBoth
            case .skip: return .skip
            case .ask: break
            }
        }
        guard let (answer, forAll) = await ask(conflict) else { throw EngineError(.cancelled) }
        if forAll {
            if conflict.canMerge {
                folder = answer == .merge ? .merge : .keepBoth
            } else {
                file = switch answer {
                case .replace: .replace
                case .skip: .skip
                default: .keepBoth
                }
            }
        }
        return answer
    }
}

/// Keep, trash or ask about the archive once its contents are out.
enum ArchiveAftercare {
    /// Captured before the operation. Cleanup is limited to exact, unchanged regular files;
    /// a neighboring archive or a later replacement cannot become part of the cleanup set.
    struct Source {
        let archive: URL
        let volumes: Int?
        let files: [File]

        struct File: Equatable {
            let url: URL
            let device: UInt64
            let inode: UInt64
            let size: UInt64
            let modified: Date

            static func capture(_ url: URL) -> File? {
                guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
                      values[.type] as? FileAttributeType == .typeRegular,
                      let device = values[.systemNumber] as? NSNumber,
                      let inode = values[.systemFileNumber] as? NSNumber,
                      let size = values[.size] as? NSNumber,
                      let modified = values[.modificationDate] as? Date else { return nil }
                return File(url: url, device: device.uint64Value, inode: inode.uint64Value,
                            size: size.uint64Value, modified: modified)
            }
        }

        /// `volumes` is `ArchiveListing.volumes`: how many parts 7-Zip read a linked set from.
        static func capture(_ archive: URL, volumes: Int? = nil) -> Source? {
            guard let urls = members(of: archive, volumes: volumes) else { return nil }
            let files = urls.compactMap(File.capture)
            guard files.count == urls.count, !files.isEmpty else { return nil }
            return Source(archive: archive, volumes: volumes, files: files)
        }

        var isUnchanged: Bool {
            guard Self.members(of: archive, volumes: volumes) == files.map(\.url) else { return false }
            return files.allSatisfy { File.capture($0.url) == $0 }
        }

        private static func members(of archive: URL, volumes: Int?) -> [URL]? {
            if SplitArchive.baseName(archive.lastPathComponent) != nil {
                return try? SplitArchive.parts(for: archive)
            }
            // What 7-Zip read, never a part that merely follows by name: a leftover of a longer set.
            let set: LinkedSet?
            do { set = try LinkedSet.containing(archive) } catch { return nil }
            if let set {
                if set.others.isEmpty { return [set.main.url] }
                guard let volumes, volumes <= set.urls.count else { return nil }
                return Array(set.urls.prefix(volumes))
            }
            // Named like a part, but nothing beside it or in it says of what: it stays.
            if let part = LinkedPart(archive.lastPathComponent), part.number > 0, !LinkedSet.isWhole(archive) { return nil }
            if archive.pathExtension.range(of: #"^[0-9]{3,}$"#, options: .regularExpression) != nil { return nil }
            return [archive]
        }
    }

    /// Returns original archive URLs only when their entire captured set reached the Trash.
    static func apply(_ setting: Preferences.AfterwardsArchive, key: String, sources: [Source],
                      action: String) async -> [URL] {
        guard !sources.isEmpty else { return [] }
        var trash = setting == .trash
        if setting == .ask {
            let answer = await Prompts.trashArchives(sources.map { $0.archive.lastPathComponent }, after: action)
            trash = answer.trash
            if answer.remember { Preferences.set(trash ? Preferences.AfterwardsArchive.trash : .keep, for: key) }
        }
        guard trash, !Task.isCancelled else { return [] }
        var removed: [URL] = []
        var seen = Set<URL>()
        for source in sources where seen.insert(source.archive).inserted {
            do {
                try moveToTrash(source)
                removed.append(source.archive)
            } catch {
                if error is CancellationError { break }
                _ = await Prompts.explain(Failure(
                    String(localized: "Couldn’t move the original archive to the Trash."),
                    advice: error.localizedDescription, code: ErrorCode(.extract, .unknown), error: error))
            }
        }
        return removed
    }

    /// Injectable destinations let tests exercise rollback without touching the user's Trash.
    static func moveToTrash(_ source: Source,
                            trash: @MainActor (URL) throws -> URL = trashFile,
                            restore: @MainActor (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) throws {
        guard source.isUnchanged else { throw CleanupError.changed }
        var moved: [(original: URL, trashed: URL)] = []
        do {
            for file in source.files {
                try Task.checkCancellation()
                guard Source.File.capture(file.url) == file else { throw CleanupError.changed }
                moved.append((file.url, try trash(file.url)))
            }
        } catch {
            var retained: [URL] = []
            for file in moved.reversed() {
                do { try restore(file.trashed, file.original) }
                catch { retained.append(file.trashed) }
            }
            if !retained.isEmpty { throw CleanupError.retainedInTrash(retained) }
            throw error
        }
    }

    private static func trashFile(_ url: URL) throws -> URL {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        guard let result else { throw CleanupError.changed }
        return result as URL
    }

    private enum CleanupError: LocalizedError {
        case changed
        case retainedInTrash([URL])
        var errorDescription: String? {
            switch self {
            case .changed:
                String(localized: "The original archive or its parts changed. They were kept to avoid removing different files.")
            case .retainedInTrash(let urls):
                String(localized: "Some parts could not be restored. Recover them from the Trash: \(urls.map(\.lastPathComponent).joined(separator: ", "))")
            }
        }
    }
}
