import Foundation

/// Watches one archive file for writes, renames and deletes from outside Stow.
/// Callbacks always land on the main actor.
@MainActor
final class ArchiveWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var descriptor: Int32 = -1
    var onChange: (() -> Void)?

    func watch(_ url: URL) {
        stop()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        descriptor = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete, .link, .revoke],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.onChange?() }
        }
        source.setCancelHandler {
            close(fd)
        }
        self.source = source
        source.resume()
    }

    /// The watched file as it is now, wherever it was moved on its volume. The descriptor also tells
    /// when Stow may not read the folder it's in. Nil once it's gone.
    var current: (url: URL, info: stat)? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN)), info = stat()
        guard source != nil, fcntl(descriptor, F_GETPATH, &path) == 0,
              fstat(descriptor, &info) == 0, info.st_nlink > 0 else { return nil }
        let text = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return (URL(filePath: text, directoryHint: .notDirectory), info)
    }

    func stop() {
        source?.cancel()
        source = nil
        descriptor = -1
    }

    deinit {
        // Cancel releases the descriptor via setCancelHandler; do not close twice.
        source?.cancel()
    }
}
