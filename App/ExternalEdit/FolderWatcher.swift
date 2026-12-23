import CoreServices
import Foundation

/// Reports any change inside a folder. FSEvents rather than a descriptor on the file: editors often
/// write a new file and swap it in, which leaves such a descriptor on the old one, and a descriptor on
/// the folder misses files written in place.
@MainActor
final class FolderWatcher {
    private final class Handler: Sendable {
        let call: @MainActor @Sendable () -> Void
        init(_ call: @escaping @MainActor @Sendable () -> Void) { self.call = call }
    }

    private var stream: FSEventStreamRef?

    init?(_ folder: URL, latency: TimeInterval = 0.1, onChange: @escaping @MainActor @Sendable () -> Void) {
        // The stream keeps the handler for as long as it lives, whatever becomes of this object.
        let handler = Handler(onChange)
        defer { withExtendedLifetime(handler) {} }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<Handler>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                if let info { Unmanaged<Handler>.fromOpaque(info).release() }
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { handler.call() }
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) else { return nil }
        // Main queue: the callback above relies on it.
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    isolated deinit { stop() }
}
