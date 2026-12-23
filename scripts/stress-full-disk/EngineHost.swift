import Foundation

/// The engine's service over a real XPC connection, in this process.
public final class EngineHost: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    public static let shared = EngineHost()
    private let anonymous = NSXPCListener.anonymous()
    public var endpoint: NSXPCListenerEndpoint { anonymous.endpoint }

    public func start() {
        EngineService.prepareStaging()
        anonymous.delegate = self
        anonymous.resume()
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: EngineXPCProtocol.self)
        connection.remoteObjectInterface = NSXPCInterface(with: EngineClientXPCProtocol.self)
        let service = EngineService(connection: connection)
        connection.exportedObject = service
        connection.invalidationHandler = { service.invalidate() }
        connection.resume()
        return true
    }
}
