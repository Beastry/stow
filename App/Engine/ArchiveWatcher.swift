import AppKit

/// Watches one archive file for writes, renames and deletes from outside Stow.
/// Callbacks always land on the main actor.
@MainActor
final class ArchiveWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var descriptor: Int32 = -1
    var onChange: (() -> Void)?
    /// The file may be gone or back without a word about the file itself: a disk was connected, ejected or
    /// renamed, or a folder above the file was moved, which shows once Stow comes to the front.
    var onPlaceChange: (() -> Void)?
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    func watch(_ url: URL) {
        stop()
        observePlaces()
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

    private func observePlaces() {
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(workspace, NSWorkspace.didMountNotification), (workspace, NSWorkspace.didUnmountNotification),
                               (workspace, NSWorkspace.didRenameVolumeNotification),
                               (.default, NSApplication.didBecomeActiveNotification)] {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onPlaceChange?() }
            }))
        }
    }

    func stop() {
        source?.cancel()
        source = nil
        descriptor = -1
        for observer in observers { observer.center.removeObserver(observer.token) }
        observers = []
    }

    // Cancel releases the descriptor via setCancelHandler; do not close twice.
    isolated deinit { stop() }
}
