import Foundation
import Synchronization

/// Creates and verifies archives in private staging before publishing them:
///
/// 1. Stow streams the files to the engine, already renamed and filtered for the audience.
/// 2. The engine compresses (and optionally tests) them inside its own container.
/// 3. It streams the archive back into a staging folder from `.itemReplacementDirectory` on the
///    destination's volume. Publication prefers an exclusive rename; unsupported volumes use
///    an exclusive, cancellable copy, whose partial output is visible while it is written.
enum ArchiveCreation {
    /// What to do when the archive's name is already taken.
    enum Conflict: Sendable {
        /// "Project 2.zip".
        case keepBoth
        /// The old archive (and any of its volumes) goes to the Trash.
        case replace
    }

    struct Result: Sendable {
        var placed: [URL]
        var report: CreateReport
    }

    /// `name` is the archive's name without extension. `totalBytes` is the file data in `items`, for
    /// progress.
    static func run(_ items: [TreeStream.Item], totalBytes: Int64, attributes: Bool, request: CreateRequest,
                    named name: String, in destination: URL, conflict: Conflict = .keepBoth, portableNames: Bool = false,
                    onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> Result {
        if request.format == .dmg {
            return try await DiskImageCreation.run(items, request: request, named: name, in: destination,
                                                   conflict: conflict, portableNames: portableNames, onProgress: onProgress)
        }
        let destinationIdentity = try ExclusivePublication.DirectoryIdentity(destination)
        let engine = ArchiveEngine.shared
        let meter = Meter(total: totalBytes, onProgress: onProgress)
        let (staged, renames) = await StagedNames.apart(items)
        var engineRequest = request
        engineRequest.renames = renames
        let creation = try await engine.create(staged, attributes: attributes, request: engineRequest,
                                               onSent: meter.sent, onProgress: meter.compressed)
        defer { engine.discard(operation: creation.operationID) }
        if Task.isCancelled { throw EngineError(.cancelled) }

        try destinationIdentity.verify(destination)
        let staging: URL
        do {
            staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                  appropriateFor: destination, create: true)
        } catch {
            throw EngineError(error)
        }
        defer { try? FileManager.default.removeItem(at: staging) }
        try await engine.receive(operation: creation.operationID, into: staging)
        if Task.isCancelled { throw EngineError(.cancelled) }

        // The engine names files after `archiveName`; keep only what follows it (".zip", ".7z.001").
        let produced = SevenZip.safeName(request.archiveName)
        let parts = creation.report.files.map { file in
            (staging.appending(path: file), String(file.dropFirst(produced.count)))
        }
        guard !parts.isEmpty, parts.allSatisfy({ FileManager.default.fileExists(atPath: $0.0.path) }) else {
            throw EngineError(.failed, String(localized: "The new archive didn’t arrive."))
        }
        let normalized = request.volumeSize != nil && (request.format == .zip || request.format == .sevenZip)
            && parts.count == 1 && parts[0].1 == "." + request.format.fileExtension
        let placed = try await place(parts, named: name, format: request.format, in: destination,
                                     conflict: conflict, ordinarySizeSplit: normalized, portableNames: portableNames,
                                     publicationOptions: .init(destinationIdentity: destinationIdentity))
        onProgress(1)
        var report = creation.report
        report.files = placed.map(\.lastPathComponent)
        return Result(placed: placed, report: report)
    }

    /// Names in `destination` that packing `name` would collide with: the archive, or any of its volumes.
    static func existing(named name: String, format: PackFormat, in destination: URL) -> [URL] {
        let base = name + "." + format.fileExtension, key = PathParts.diskKey(base)
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []
        return contents.filter { found in
            if found == base || isVolume(found, of: base) { return true }
            // "project.zip" is in the way of "Project.zip" as well, where the disk takes one for the other.
            let other = PathParts.diskKey(found)
            guard other == key || isVolume(other, of: key) else { return false }
            return isOneFile(destination.appending(path: found), destination.appending(path: base + other.dropFirst(key.count)))
        }.sorted().map { destination.appending(path: $0) }
    }

    nonisolated private static func isOneFile(_ one: URL, _ other: URL) -> Bool {
        var first = stat(), second = stat()
        return lstat(one.path, &first) == 0 && lstat(other.path, &second) == 0
            && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// "Project.zip.001", "Project.zip.002", …
    nonisolated private static func isVolume(_ file: String, of base: String) -> Bool {
        guard file.hasPrefix(base + ".") else { return false }
        let suffix = file.dropFirst(base.count + 1)
        return suffix.count >= 3 && suffix.allSatisfy(\.isNumber)
    }

    /// `name` on the first try, then "Report 2", "Report 3", … The number is appended to the whole
    /// stem; the format extension is added by the caller. Shared by publication and the Pack sheet.
    nonisolated private static func attemptStem(_ name: String, _ attempt: Int) -> String {
        attempt == 1 ? name : "\(name) \(attempt)"
    }

    /// Whether publishing `stem` with `format` would take a name already in `names`, using the
    /// portable rules: a case- and normalization-insensitive match of the archive, or of any volume
    /// (`Report.zip.001`). `names` are file names, not paths.
    nonisolated static func portableNameCollides(stem: String, format: PackFormat, among names: some Sequence<String>) -> Bool {
        let base = PathParts.diskKey(stem + "." + format.fileExtension)
        for name in names {
            let key = PathParts.diskKey(name)
            if key == base || isVolume(key, of: base) { return true }
        }
        return false
    }

    /// True when `place` would skip `stem` under `portableNames`: a portable collision with `names`,
    /// or the archive file itself already at `destination` (the same backstop as the part paths).
    nonisolated static func portableStemTaken(_ stem: String, format: PackFormat, in destination: URL, among names: some Sequence<String>) -> Bool {
        if portableNameCollides(stem: stem, format: format, among: names) { return true }
        return exists(destination.appending(path: stem + "." + format.fileExtension))
    }

    /// The stem `place` publishes for `name` when names must stay portable.
    /// `reserved` are archive file names (with extensions) earlier items in the same batch will
    /// take; they are not on disk yet, but they occupy a name the same way a published file does.
    /// Returns `name` only if every numbered stem is taken. Publication throws in that case.
    nonisolated static func portableStem(named name: String, format: PackFormat, in destination: URL, reserved: [String] = []) -> String {
        let listed = (try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []
        let names = listed + reserved
        for attempt in 1..<10_000 {
            let stem = attemptStem(name, attempt)
            if !portableStemTaken(stem, format: format, in: destination, among: names) { return stem }
        }
        return name
    }

    /// Moves each part into place as `name` (+ its suffix), numbering all parts alike ("Project 2.zip")
    /// until none is taken. Publication never replaces an existing name; if one fails, earlier
    /// parts are rolled back conservatively and any retained output is reported.
    static func place(_ parts: [(URL, String)], named name: String, format: PackFormat, in destination: URL,
                      conflict: Conflict, ordinarySizeSplit: Bool = false, portableNames: Bool = false,
                      publicationOptions: ExclusivePublication.Options = .init()) async throws(EngineError) -> [URL] {
        var backups: [(original: URL, trash: URL)] = []
        let destinationIdentity = publicationOptions.destinationIdentity
        do {
            try destinationIdentity?.verify(destination)
            if conflict == .replace {
                let existingFiles = existing(named: name, format: format, in: destination)
                for old in existingFiles where !ordinarySizeSplit || PathParts.diskKey(old.lastPathComponent) == PathParts.diskKey(name + "." + format.fileExtension) {
                    try destinationIdentity?.verify(destination)
                    var trashed: NSURL?
                    do {
                        try FileManager.default.trashItem(at: old, resultingItemURL: &trashed)
                    } catch {
                        throw EngineError(.failed, String(localized: "Couldn’t move the old “\(old.lastPathComponent)” to the Trash."))
                    }
                    guard let trashed else { throw PublicationRecovery.retained([old]) }
                    backups.append((old, trashed as URL))
                }
            }
            for attempt in 1..<10_000 {
                if Task.isCancelled { throw EngineError(.cancelled) }
                try destinationIdentity?.verify(destination)
                let stem = attemptStem(name, attempt)
                let targets = parts.map { destination.appending(path: stem + $0.1) }
                if portableNames {
                    let contents = try FileManager.default.contentsOfDirectory(atPath: destination.path)
                    if portableStemTaken(stem, format: format, in: destination, among: contents) { continue }
                }
                if targets.contains(where: exists) { continue }
                if !portableNames, conflict == .keepBoth, !existing(named: stem, format: format, in: destination).isEmpty { continue }
                var published: [(ExclusivePublication.Receipt, URL)] = []
                do {
                    for ((source, _), target) in zip(parts, targets) {
                        let receipt = try await ExclusivePublication.publish(source: source, to: target, options: publicationOptions)
                        published.append((receipt, target))
                    }
                    if Task.isCancelled { throw EngineError(.cancelled) }
                    try destinationIdentity?.verify(destination)
                    published.forEach { $0.0.commit() }
                    return targets
                } catch {
                    var retained = PublicationRecovery.paths(in: error, otherwise: [])
                    for (receipt, target) in published.reversed() {
                        do { try await receipt.rollback() }
                        catch { retained += PublicationRecovery.paths(in: error, otherwise: [target]) }
                    }
                    if !retained.isEmpty { throw ExclusivePublication.Failure.rollbackIncomplete(retained) }
                    if case ExclusivePublication.Failure.collision = error { continue }
                    throw PublicationRecovery.engineError(error)
                }
            }
            throw EngineError(.failed, String(localized: "Couldn’t find a free name for “\(name)”."))
        } catch {
            var retained = PublicationRecovery.paths(in: error, otherwise: [])
            for backup in backups.reversed() {
                do {
                    try destinationIdentity?.verify(destination)
                    try await PublicationRecovery.restore(backup.trash, to: backup.original)
                } catch { retained += [backup.trash, backup.original] }
            }
            if !retained.isEmpty { throw PublicationRecovery.retained(retained) }
            throw PublicationRecovery.engineError(error)
        }
    }

    nonisolated private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    /// Handing the files over is the first fifth of the bar; compressing (and checking) the rest.
    private nonisolated final class Meter: Sendable {
        private let total: Int64
        private let onProgress: @Sendable (Double) -> Void
        private let state = Mutex((sent: Int64(0), shown: 0.0))

        init(total: Int64, onProgress: @escaping @Sendable (Double) -> Void) {
            self.total = max(total, 1)
            self.onProgress = onProgress
        }

        func sent(_ bytes: Int64) {
            report { state in
                state.sent += bytes
                return 0.2 * min(1, Double(state.sent) / Double(total))
            }
        }

        func compressed(_ fraction: Double) {
            report { _ in 0.2 + 0.78 * fraction }
        }

        /// Only forward visible steps, so tiny chunks don't flood the main actor.
        private func report(_ next: (inout (sent: Int64, shown: Double)) -> Double) {
            let value: Double? = state.withLock { state in
                let value = next(&state)
                guard value - state.shown >= 0.005 else { return nil }
                state.shown = value
                return value
            }
            if let value { onProgress(value) }
        }
    }
}
