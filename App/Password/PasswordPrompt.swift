import Foundation

/// Asks for an archive's password when the engine says it needs one, one question at a time.
///
/// What people type stays in memory: it travels to the engine inside a request and is kept on the
/// open archive's `ArchiveSource` so the next extraction doesn't ask again. With the optional
/// Keychain vault (#76) on, a password that unlocked a stable archive is also saved in the user's
/// Keychain and recalled on a later launch — never on argv, never logged. It goes away when the
/// archive is closed (memory) or when the vault entry is forgotten.
@Observable
final class PasswordPrompt {
    struct Question: Identifiable, Equatable {
        enum Purpose { case open, extract, unlock, batchExtract, zipEntry, verify, batchVerify }

        let id = UUID()
        let archiveName: String
        let purpose: Purpose
        /// The last password was rejected.
        let isRetry: Bool
        /// The archive a saved password would belong to, when there can be one.
        var vaultURL: URL?
        /// What has been tried and refused. A saved password among these can't be the answer.
        var refused: Set<String> = []

        /// The password saved for this archive, if Stow may use it without asking and hasn't yet.
        var savedPassword: String? {
            guard let vaultURL, let saved = ArchivePasswordVault.recalled(for: vaultURL), !refused.contains(saved) else { return nil }
            return saved
        }
    }

    private(set) var question: Question?
    private var continuation: CheckedContinuation<String?, Never>?

    /// Menu items can outlive the state used to build them. Recheck at dispatch, including for
    /// Glance's in-window prompt, which has no native attachedSheet to block archive commands.
    func performCommand(_ action: () -> Void) {
        guard question == nil else { return }
        action()
    }

    /// Shows `question` and waits for the answer; nil means cancelled. Cancelling the calling task
    /// dismisses the question. `whenAsked`: once it's there, to bring up a window for it.
    func ask(_ question: Question, whenAsked: () -> Void = {}) async -> String? {
        if let current = self.question { answer(nil, to: current.id) }
        let id = question.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.question = question
                whenAsked()
            }
        } onCancel: {
            Task { @MainActor in self.answer(nil, to: id) }
        }
    }

    /// Answers the question with `id` if it's still the one being asked; nil cancels it.
    func answer(_ password: String?, to id: Question.ID) {
        guard question?.id == id else { return }
        question = nil
        continuation.take()?.resume(returning: password)
    }

    /// Runs `operation`, asking through this prompt as often as it takes; see `PasswordHook.retrying`.
    func retrying<T>(_ archiveName: String, for purpose: Question.Purpose, known: String? = nil,
                     vaultURL: URL? = nil,
                     _ operation: (String?) async throws -> T) async throws(EngineError) -> (value: T, password: String?) {
        try await PasswordHook(prompt: self).retrying(archiveName, for: purpose, known: known, vaultURL: vaultURL, operation)
    }
}

extension EngineError {
    /// The engine stopped for a password: none was given, or the one given was wrong.
    var needsPassword: Bool { failure == .passwordRequired || failure == .wrongPassword }
}
