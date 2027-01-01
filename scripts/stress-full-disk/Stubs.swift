import Foundation

// What the app's sources need and this check doesn't.

/// DMG packing goes through hdiutil, not the engine.
enum DiskImageCreation {
    static func run(_ items: [TreeStream.Item], request: CreateRequest, named name: String, in destination: URL,
                    conflict: ArchiveCreation.Conflict, portableNames: Bool = false,
                    onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> ArchiveCreation.Result {
        throw EngineError(.failed, "DMG isn't part of this check")
    }
}

/// Nothing is sandboxed here.
final class FolderAccess {
    static let shared = FolderAccess()
    func readableParts(in folder: URL) async -> Bool { true }
}

struct PasswordHook {
    enum Purpose { case open, zipEntry }
    struct Question {
        let archiveName: String
        let purpose: Purpose
        let isRetry: Bool
        var vaultURL: URL?
        var refused: Set<String> = []
    }
    struct Answer {
        let password: String
        let isSaved: Bool
    }
    var isWired = false
    var isAsking = false
    func answer(_ question: Question) async -> Answer? { nil }
}

extension EngineError {
    var needsPassword: Bool { failure == .passwordRequired || failure == .wrongPassword }
}

/// The words for a result that isn't complete.
struct ErrorCode {
    enum Operation { case extract }
    enum Reason { case unknown }
    init(_ operation: Operation, _ reason: Reason) {}
}

struct Failure {
    enum Kind { case mayLackFiles }
    enum Action { case tryAgain, showInFinder }
    init(_ title: String, advice: String, action: Action, code: ErrorCode) {}
    init(kind: Kind, title: String, advice: String, action: Action, code: ErrorCode) {}
}

/// Archives made here weren't downloaded.
nonisolated enum Quarantine {
    struct Mark: Sendable {
        func put(on item: URL) {}
        func set(on item: URL) {}
        func put(inside items: [URL]) async throws(EngineError) {}
        func put(throughout items: [URL]) async {}
    }
    static func mark(of archive: URL?) async -> Mark? { nil }
}

/// The app notes these folders in its container, which a command line tool hasn't got.
nonisolated struct WorkFolders: Sendable {
    static let shared = WorkFolders()
    enum SaveFile: String { case archive = ".stow-saving-", comment = ".stow-comment-" }
    func makeFile(_ kind: SaveFile, beside archive: URL) throws(POSIXError) -> URL {
        let file = archive.deletingLastPathComponent().appending(path: ".\(archive.lastPathComponent)\(kind.rawValue)\(UUID().uuidString)")
        let made = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard made >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(made)
        return file
    }
    func note(_ folder: URL) {}
    func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }
    func discard(_ folder: URL) async { remove(folder) }
}
