import Foundation

/// Check for Updates… while Stow checks or downloads by itself. Sparkle shows nothing then and takes no
/// check by hand, so the request is kept and made once Sparkle takes it: the update that's ready by
/// then, or the word that there is none.
@Observable
final class UpdateCheckRequest {
    /// Whether Sparkle takes a check by hand now.
    @ObservationIgnored var canCheck: () -> Bool = { false }
    @ObservationIgnored var check: () -> Void = {}
    /// Someone asked, and Sparkle is still busy with a check of its own.
    private(set) var isWaiting = false
    /// The running check is one by hand. It has a window, and asking again would only show its answer twice.
    @ObservationIgnored private var isShown = false

    func ask() {
        guard canCheck() else {
            isWaiting = !isShown
            return
        }
        isWaiting = false
        check()
        isShown = !canCheck()
    }

    /// `canCheck` may have changed.
    func update() {
        guard canCheck() else { return }
        isShown = false
        if isWaiting { ask() }
    }
}
