import Foundation
import Synchronization

/// StowEngine.xpc — launched on demand by Stow, sandboxed, with no access to people's files of its
/// own. It reads an archive only because Stow hands it that URL, and writes only to its container.
final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard IdleExit.shared.connected() else { return false }
        connection.exportedInterface = EngineContract.interface
        // Before the service asks for its progress proxy, or the proxy has no interface to speak.
        connection.remoteObjectInterface = NSXPCInterface(with: EngineClientXPCProtocol.self)
        let service = EngineService(connection: connection)
        connection.exportedObject = service
        connection.invalidationHandler = {
            service.invalidate()
            IdleExit.shared.disconnected()
        }
        connection.resume()
        return true
    }
}

/// launchd leaves an idle XPC service running until the system wants its memory, so a resident
/// Stow would keep an engine it last used hours ago (#441). Stow lets go of its connection once
/// it is idle; a few seconds after the last connection goes, the engine exits, and the next
/// operation launches it again.
final class IdleExit: Sendable {
    static let shared = IdleExit()
    static let delay = DispatchTimeInterval.seconds(5)

    private struct State {
        var connections = 0
        var generation = 0
        var exiting = false
    }
    private let state = Mutex(State())

    /// False once the engine has decided to exit: that connection fails, and Stow's next call
    /// reaches a new engine.
    func connected() -> Bool {
        state.withLock { state in
            guard !state.exiting else { return false }
            state.connections += 1
            state.generation += 1
            return true
        }
    }

    func disconnected() {
        let generation = state.withLock { state in
            state.connections -= 1
            state.generation += 1
            return state.connections == 0 ? state.generation : nil
        }
        guard let generation else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.delay) {
            let idle = self.state.withLock { state in
                guard state.connections == 0, state.generation == generation else { return false }
                state.exiting = true
                return true
            }
            if idle { exit(0) }
        }
    }
}

// Before the first request: every part of a split archive comes with it.
_ = SevenZip.Prepared.moreOpenFiles
EngineService.prepareStaging()
let delegate = ServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
