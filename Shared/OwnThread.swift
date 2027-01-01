import Foundation

/// A thread of its own, for work that waits at a pipe for the other side: Stow for its engine, or the engine for Stow.
///
/// Neither pool is a place for that. Swift's has one thread for each core, for everything. macOS's shared one
/// (`DispatchQueue.global`) has 64, and the messages between Stow and its engine go through it. With 64 waiting there,
/// no message got through that asks for what they wait for, and nothing went on.
nonisolated enum OwnThread {
    static func run(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            start { continuation.resume(with: Result(catching: work)) }
        }
    }

    static func start(_ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}
