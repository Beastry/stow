import Foundation

/// What runs in a window beside its archive, and how it went: packing, extracting several archives,
/// checking them. It isn't part of the archive, so it changes windows: an archive opened from the welcome
/// takes along what the welcome was showing, and once that archive's window has closed it's back on the
/// welcome.
final class SessionWork {
    let packing = PackController()
    let batch = BatchQueue()
    /// Archives being checked, and how it went (#447).
    let verify = VerifyQueue()
    /// Whose window shows it.
    weak var session: AppState?
    /// The question it's waiting for.
    private var asked: PasswordPrompt.Question.ID?
    private var asksAgain = false

    /// Nothing runs, and there's nothing to say.
    var isIdle: Bool { !packing.hasActivity && batch.jobs.isEmpty && verify.jobs.isEmpty }
    var isRunning: Bool { packing.isRunning || batch.isActive || verify.isActive }

    init() {
        packing.onDirectoryCleaned = { [weak self] in self?.session?.tray.removeCleanedTemporaryGroup(at: $0) }
        batch.passwords = PasswordHook(prompt: { [weak self] in self?.asker?.passwords }, ask: { [weak self] in await self?.ask($0) })
        batch.onOpen = { [weak self] in self?.session?.openPreferred($0) }
        verify.passwords = batch.passwords
        verify.access = { [weak self] in try await self?.session?.sourceReadAccess.acquire($0) }
        verify.openRequest = { [weak self] in self?.session?.checkOfOpenArchive($0) }
    }

    /// An archive's window that has closed can't ask; the welcome does.
    private var asker: AppState? { session.map { $0.usesBrowserWindow || $0.glance.isShown ? $0 : $0.workspace } }

    private func ask(_ question: PasswordPrompt.Question) async -> String? {
        while let asker, !Task.isCancelled {
            // A new question would take the place of the one that's there, and answer it with nothing.
            guard asker.passwords.question == nil else {
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            asked = question.id
            asksAgain = false
            let answer = await asker.passwords.ask(question) { if !asker.glance.isShown { asker.showMainWindow() } }
            guard answer == nil, asksAgain, !Task.isCancelled else {
                asked = nil
                return answer
            }
        }
        return nil
    }

    /// Its window closes, and `prompt` with it. A question that nobody has seen yet comes up where the work goes.
    fileprivate func moveQuestion(from prompt: PasswordPrompt) {
        guard let question = prompt.question, question.id == asked else { return }
        asksAgain = true
        prompt.answer(nil, to: question.id)
    }
}

extension AppState {
    /// An archive that opens from the welcome takes its place, and what the welcome shows comes with it.
    /// Not while the welcome asks something: it stays up for that, and so does the rest. A new archive's
    /// window shows its own progress.
    func takeWorkFromWelcome() {
        let root = workspace
        guard root !== self, !root.work.isIdle, root.packRequests.isEmpty, root.passwords.question == nil,
              root.archiveDraft?.isSaving != true else { return }
        exchangeWork(with: root)
    }

    /// Its window has closed. What still runs, and what hasn't been looked at, is on the welcome from now on.
    func giveWorkToWelcome() {
        let root = workspace, work = work
        guard root !== self, !work.isIdle else { return }
        // The welcome can still have some of its own. This then goes on here, without a window, until the
        // welcome is done with that (`releaseFinishedWork`).
        if root.work.isIdle { exchangeWork(with: root) }
        work.moveQuestion(from: passwords)
    }

    /// Stow doesn't quit while something runs, and shows it. What an archive ran that has closed is on the
    /// welcome, which comes up beside other archives then.
    func presentWhatRuns() {
        let root = workspace
        guard let busy = archiveSessions.last(where: { $0.isBusy }) else { return }
        if busy.usesBrowserWindow || busy.glance.isShown || busy.keepsClosedArchive { return busy.presentArchive() }
        // It still waits for its turn there. The results the welcome shows wait instead.
        if busy !== root, busy.work.isRunning, !root.work.isRunning { busy.exchangeWork(with: root) }
        if root.work.isIdle { root.presentArchive() } else { root.showWelcome() }
    }

    private func exchangeWork(with other: AppState) {
        (work, other.work) = (other.work, work)
        work.session = self
        other.work.session = other
    }
}
