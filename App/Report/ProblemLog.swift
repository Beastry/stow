import Foundation
import OSLog

/// One failed task, as a problem report tells it (#455).
nonisolated struct ProblemRecord: Codable, Equatable, Identifiable, Sendable {
    /// Which part of Stow was working.
    enum Place: String, Codable, Sendable, CaseIterable {
        case opening, browser, editing, pack, separatePack, batch, verify, tray, finder, other

        /// For the report, in English.
        var description: String {
            switch self {
            case .opening: "opening a file"
            case .browser: "an archive’s window"
            case .editing: "saving changes to an archive"
            case .pack: "a new archive"
            case .separatePack: "one archive per item"
            case .batch: "extracting several archives"
            case .verify: "checking archives"
            case .tray: "the Tray"
            case .finder: "Finder, Services or Shortcuts"
            case .other: "elsewhere in Stow"
            }
        }
    }

    var id = UUID()
    var date: Date
    var code: ErrorCode
    var place: Place
    var facts: ProblemFacts
    /// How far the task had come, 0–100, when it measures that.
    var percent: Int?
    /// How many archives deep: 0 for one opened from a disk.
    var depth = 0
    /// The task had been told to stop before it failed.
    var stopRequested = false
    /// What was running then; an update may have come since.
    var environment: ErrorReport.Environment
}

/// The failures of the last days, so a report can still be made once a failure has left the screen
/// or while other tasks go on (#455). Kept on this Mac only, in Stow's container; nothing sends it.
///
/// A record is about 400 bytes. Fifty of them cover a bad day with a large batch, and two weeks the
/// time between a failure and somebody getting round to reporting it; the file stays near 20 KB.
@Observable
final class ProblemLog {
    static let limit = 50
    static let lifetime: TimeInterval = 14 * 24 * 60 * 60
    /// Far above what `limit` records take: a larger file isn't one Stow wrote.
    static let maximumBytes = 256 * 1024

    /// Tests and design-review scenes keep nothing on disk.
    static let shared = ProblemLog(
        url: NSClassFromString("XCTestCase") != nil || UserDefaults.standard.string(forKey: "StowScene") != nil ? nil : defaultURL)

    static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "Problems.json", directoryHint: .notDirectory)
    }

    /// Newest first.
    private(set) var records: [ProblemRecord]
    @ObservationIgnored private let url: URL?
    private nonisolated static let log = Logger(subsystem: "app.stow.Stow", category: "problems")

    init(url: URL?, now: Date = .now) {
        self.url = url
        records = url.map(Self.read) ?? []
        prune(now: now)
    }

    /// `format` replaces the one read from the failure's name, for a step that names something else
    /// ("Harbor.app" from a disk image).
    @discardableResult
    func record(_ failure: Failure, in place: ProblemRecord.Place, format: ProblemFormat? = nil, progress: Double? = nil,
                depth: Int = 0, stopRequested: Bool = Task.isCancelled, now: Date = .now,
                environment: ErrorReport.Environment = .current) -> ProblemRecord {
        var facts = failure.facts
        if let format { facts.format = format }
        let record = ProblemRecord(date: now, code: failure.code, place: place, facts: facts,
                                   // 0.29 × 100 is a hair under 29.
                                   percent: progress.map { Int(min(max($0, 0), 1) * 100 + 1e-6) },
                                   depth: depth, stopRequested: stopRequested, environment: environment)
        records.insert(record, at: 0)
        keep(records, now: now)
        save()
        return record
    }

    /// The newest record of `failure`; one is made for a failure nobody recorded.
    func record(of failure: Failure) -> ProblemRecord {
        let same = records.filter { $0.code == failure.code && $0.facts.hasSameError(as: failure.facts) }
        return same.first { $0.facts == failure.facts } ?? same.first ?? record(failure, in: .other, stopRequested: false)
    }

    /// Forgets what's too old, for a Stow that stays open for weeks.
    func prune(now: Date = .now) {
        let before = records.count
        keep(records, now: now)
        if records.count != before { save() }
    }

    func clear() {
        records = []
        save()
    }

    private func keep(_ all: [ProblemRecord], now: Date) {
        // A clock that was set back leaves records from the future; they'd never grow old.
        let kept = all.filter { (-3600...Self.lifetime).contains(now.timeIntervalSince($0.date)) }.prefix(Self.limit)
        if kept.count != records.count { records = Array(kept) }
    }

    // MARK: On disk

    private struct Saved: Codable {
        var version = 1
        var records: [Entry]
    }

    /// One record this Stow can't read (a newer one wrote it) doesn't lose the others.
    private struct Entry: Codable {
        var record: ProblemRecord?
        init(_ record: ProblemRecord) { self.record = record }
        init(from decoder: any Decoder) throws { record = try? ProblemRecord(from: decoder) }
        func encode(to encoder: any Encoder) throws { try record?.encode(to: encoder) }
    }

    private static func read(_ url: URL) -> [ProblemRecord] {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return [] }
        guard size <= maximumBytes, let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder.engine.decode(Saved.self, from: data), saved.version == 1 else {
            log.error("Ignored an unreadable problem log")
            return []
        }
        return saved.records.compactMap(\.record).sorted { $0.date > $1.date }
    }

    /// Small and rare, so it's written at once: a failure is often the last thing before a quit.
    private func save() {
        guard let url else { return }
        let manager = FileManager.default
        do {
            guard !records.isEmpty else {
                if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
                return
            }
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder.engine.encode(Saved(records: records.map(Entry.init))).write(to: url, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Self.log.error("Could not save the problem log: \(error.localizedDescription, privacy: .private)")
        }
    }
}

/// Opens the report window, from Help or from a failure. Receives RootView's scene action, as
/// `OnboardingRouter` does.
@Observable
final class ProblemReporter {
    static let shared = ProblemReporter()

    let log: ProblemLog
    /// The problem the window tells about; nil for one Stow has no record of.
    var selection: ProblemRecord.ID?
    @ObservationIgnored var present: () -> Void = {}

    init(log: ProblemLog = .shared) { self.log = log }

    var selected: ProblemRecord? { log.records.first { $0.id == selection } }

    func open() {
        log.prune()
        selection = log.records.first?.id
        present()
    }

    func open(for failure: Failure) {
        log.prune()
        selection = log.record(of: failure).id
        present()
    }
}
