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
    var ask: (_ name: String, _ purpose: Purpose, _ isRetry: Bool) async -> String? = { _, _, _ in nil }
    var isWired = false
    var isAsking = false
}

extension EngineError {
    var needsPassword: Bool { failure == .passwordRequired || failure == .wrongPassword }
}

nonisolated enum Quarantine {
    static func propagate(from source: URL, to items: [URL]) {}
}
