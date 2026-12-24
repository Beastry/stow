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

nonisolated enum Quarantine {
    static func propagate(from source: URL, to items: [URL]) {}
}

/// The app notes these folders in its container, which a command line tool hasn't got.
nonisolated struct WorkFolders: Sendable {
    static let shared = WorkFolders()
    func note(_ folder: URL) {}
    func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }
}
