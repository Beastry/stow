import Foundation

/// How browsing, batches and checks ask for a password: opening an encrypted archive inside another,
/// extracting or previewing encrypted contents. None of them builds its own prompt: whoever creates
/// them injects `ask` (the app wires it to its password sheet). Without one, the engine's "needs a
/// password" is reported. A question that names its archive can also be answered by the password
/// saved for it in `ArchivePasswordVault` (#76), by this window or meanwhile by another (#324).
struct PasswordHook {
    typealias Question = PasswordPrompt.Question
    typealias Purpose = Question.Purpose

    /// Puts the question to someone. Nil: cancelled. `answer(_:)` asks only when it has to.
    var ask: (Question) async -> String?
    let isWired: Bool
    private var pendingQuestion: () -> Bool = { false }
    var isAsking: Bool { pendingQuestion() }

    init(ask: @escaping (_ archiveName: String, _ isRetry: Bool) async -> String?) {
        self.ask = { await ask($0.archiveName, $0.isRetry) }
        isWired = true
    }

    /// Asks through the app's password sheet, worded for what the password is for.
    /// `whenAsked` brings up a window for it.
    init(prompt: PasswordPrompt, whenAsked: @escaping () -> Void = {}) {
        pendingQuestion = { prompt.question != nil }
        ask = { await prompt.ask($0, whenAsked: whenAsked) }
        isWired = true
    }

    /// For work that changes windows: `prompt` says which one asks now.
    init(prompt: @escaping () -> PasswordPrompt?, ask: @escaping (Question) async -> String?) {
        pendingQuestion = { prompt()?.question != nil }
        self.ask = ask
        isWired = true
    }

    private init() {
        ask = { _ in nil }
        isWired = false
    }

    static let none = PasswordHook()

    struct Answer {
        let password: String
        /// It's the one saved for this archive, not one somebody typed.
        let isSaved: Bool
    }

    /// The archive's saved password, if it was saved since the archive was first tried, and otherwise
    /// what the person says. Nil: cancelled.
    func answer(_ question: Question) async -> Answer? {
        if let saved = question.savedPassword { return Answer(password: saved, isSaved: true) }
        guard let password = await ask(question) else { return nil }
        // The sheet also answers with one that another window saves while it's up.
        return Answer(password: password, isSaved: password == question.savedPassword)
    }

    /// Runs `operation` with `known` first (or the password saved for `vaultURL`, where Stow unlocks
    /// automatically), then asks each time the engine wants another. Returns the value with the
    /// password that worked, nil if none was needed. Cancelling a question throws `.cancelled`.
    /// A password that worked is saved when the vault is on.
    func retrying<T>(_ archiveName: String, for purpose: Purpose = .open, known: String? = nil,
                     vaultURL: URL? = nil,
                     _ operation: (String?) async throws -> T) async throws(EngineError) -> (value: T, password: String?) {
        var password = known
        var refused: Set<String> = []
        var isSaved = false, isTyped = false
        if password == nil, let vaultURL, let recalled = ArchivePasswordVault.recalled(for: vaultURL) {
            password = recalled
            isSaved = true
        }
        while true {
            do {
                let value = try await operation(password)
                if Task.isCancelled { throw EngineError(.cancelled) }
                // One that came from the vault is there already, or was removed meanwhile.
                if let password, let vaultURL, !isSaved {
                    ArchivePasswordVault.remember(password, for: vaultURL, isTyped: isTyped)
                }
                return (value, password)
            } catch {
                let error = EngineError(error)
                guard error.needsPassword, isWired else { throw error }
                if let password {
                    refused.insert(password)
                    if isSaved, let vaultURL { ArchivePasswordVault.forget(password, for: vaultURL) }
                }
                let question = Question(archiveName: archiveName, purpose: purpose, isRetry: password != nil,
                                        vaultURL: vaultURL, refused: refused)
                guard let answer = await self.answer(question) else { throw EngineError(.cancelled) }
                password = answer.password
                isSaved = answer.isSaved
                isTyped = !answer.isSaved
            }
        }
    }
}
