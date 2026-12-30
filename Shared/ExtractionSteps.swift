import os

/// Marks how long the steps of an extraction take, for Instruments and `scripts/measure-extraction.py` (#571).
/// Costs next to nothing while nobody looks. It says which step, and never anything of the archive.
nonisolated enum ExtractionSteps {
    /// In Stow and in the engine, so one name for both.
    private static let signposter = OSSignposter(subsystem: "app.stow.Stow", category: "extraction")

    /// Until `end` is called, or until nobody holds it any more: a step that throws ends there.
    final class Step: Sendable {
        private let name: StaticString
        private let state: OSAllocatedUnfairLock<OSSignpostIntervalState?>

        fileprivate init(_ name: StaticString) {
            self.name = name
            state = .init(initialState: signposter.beginInterval(name, id: signposter.makeSignpostID()))
        }

        func end() {
            guard let state = state.withLock({ state in defer { state = nil }; return state }) else { return }
            signposter.endInterval(name, state)
        }

        deinit { end() }
    }

    static func list() -> Step { Step("list") }
    /// 7-Zip, in the engine.
    static func unpack() -> Step { Step("unpack") }
    /// What the engine makes sure of before it hands anything over.
    static func engineCheck() -> Step { Step("engine-check") }
    /// Stow's own look at it, and putting a Mac's details back.
    static func check() -> Step { Step("check") }
    /// What came out of a download gets the download's mark, file by file, as far as it's in folders.
    static func mark() -> Step { Step("mark") }
    /// Into the folder people chose. A question about a name that's taken is part of it, and so is the mark of a file
    /// or an app that's placed by itself.
    static func place() -> Step { Step("place") }
}
