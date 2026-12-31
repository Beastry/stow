import Foundation
import Darwin

/// Publishes without replacing an existing name: with one exclusive rename, or where a disk has none, by taking
/// the name first (`move`). From another disk, and where neither works, the item is copied. That compatibility
/// copy is visible while it is written; it is not an atomic publication. Source staging must remain private
/// until commit.
nonisolated enum ExclusivePublication {
    enum Failure: Error, Sendable {
        case collision
        case system(operation: String, path: String, code: Int32)
        case unsupportedSource(path: String)
        case rollbackIncomplete([URL])
    }

    struct DirectoryIdentity: Sendable, Equatable {
        private let device: dev_t
        private let inode: ino_t

        static var changed: EngineError {
            EngineError(.failed, String(localized: "The destination folder moved or was replaced. Choose it again."))
        }

        init(_ url: URL) throws(EngineError) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw Self.changed
            }
            self.init(info)
        }

        private init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }

        func matches(_ fd: Int32) -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0 && self == Self(info)
        }

        func verify(_ url: URL) throws(EngineError) {
            guard (try? Self(url)) == self else { throw Self.changed }
        }
    }

    struct Options: Sendable {
        var destinationIdentity: DirectoryIdentity?
        var forceCopy = false
        /// Take the name first on a disk that has an exclusive rename.
        var forceReservation = false
        /// A download's mark for the item itself, if it's a file or a bundle: a rename takes off the one it has. What's
        /// inside a folder keeps its marks, and has to have them already.
        var mark: Quarantine.Mark?
        /// Test seam: Stow has taken the name, and nothing has been put there yet.
        var didReserve: (@Sendable (URL) throws -> Void)?
        /// Exercise the native companion protocol on a filesystem without AppleDouble storage.
        var forceMetadataCompanions = false
        var checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }
        /// Deterministic test seam; called on the worker, after each bounded write.
        var didCopyChunk: (@Sendable (Int) throws -> Void)?
        /// Filesystem-boundary test seam, before inspecting a newly created output's metadata.
        var didCreateOutput: (@Sendable (URL) throws -> Void)?
    }

    fileprivate struct Fingerprint: Sendable, Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino; mode = value.st_mode
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
        func owns(_ value: stat) -> Bool {
            device == value.st_dev && inode == value.st_ino && mode & S_IFMT == value.st_mode & S_IFMT
        }
        func matchesExceptChangeTime(_ value: stat) -> Bool {
            let current = Fingerprint(value)
            return device == current.device && inode == current.inode && mode == current.mode && size == current.size
                && modifiedSeconds == current.modifiedSeconds && modifiedNanoseconds == current.modifiedNanoseconds
        }
    }

    fileprivate final class Node: @unchecked Sendable {
        let name: String
        let url: URL
        var fd: Int32
        var fingerprint: Fingerprint
        var children: [Node] = []
        var companion: Node?
        init(name: String, url: URL, fd: Int32, status: stat) {
            self.name = name; self.url = url; self.fd = fd
            fingerprint = Fingerprint(status)
        }
        deinit { if fd >= 0 { close(fd) } }
    }

    /// Keep receipts until the whole placement transaction commits. Rollback is conservative:
    /// changed files and foreign children are retained and reported, never recursively removed.
    /// POSIX has no inode-conditional unlink: this protects observed replacements, but cannot
    /// eliminate a hostile replacement between the final identity check and unlinkat.
    final class Receipt: @unchecked Sendable {
        let usedCopyFallback: Bool
        private let source: URL
        private let target: URL
        private let parentIdentity: Fingerprint
        private let node: Node
        private let lock = NSLock()
        private var consumed = false
        fileprivate init(source: URL, target: URL, parentFD: Int32, node: Node, copied: Bool) throws {
            self.source = source; self.target = target
            var parentStatus = stat()
            guard fstat(parentFD, &parentStatus) == 0 else {
                close(parentFD); throw Failure.rollbackIncomplete([target])
            }
            parentIdentity = Fingerprint(parentStatus)
            close(parentFD)
            self.node = node; usedCopyFallback = copied
        }
        func commit() { lock.withLock { consumed = true } }
        func rollback() async throws {
            try await Task.detached { try self.rollbackSynchronously() }.value
        }
        func rollbackSynchronously() throws {
            try lock.withLock {
                guard !consumed else { return }
                let parentFD = ExclusivePublication.openDestination(target.deletingLastPathComponent().path)
                guard parentFD >= 0 else { throw Failure.rollbackIncomplete([target]) }
                defer { close(parentFD) }
                var parentStatus = stat()
                guard fstat(parentFD, &parentStatus) == 0, parentIdentity.owns(parentStatus) else {
                    throw Failure.rollbackIncomplete([target])
                }
                if !usedCopyFallback {
                    let sourceParent = open(source.deletingLastPathComponent().path, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
                    guard sourceParent >= 0 else { throw Failure.rollbackIncomplete([target]) }
                    defer { close(sourceParent) }
                    var current = stat()
                    guard fstatat(parentFD, node.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                          node.fingerprint == Fingerprint(current),
                          ExclusivePublication.matchesManifest(node, parent: parentFD),
                          (try? ExclusivePublication.move(node.name, in: parentFD, to: source.lastPathComponent, in: sourceParent)) == 0 else {
                        throw Failure.rollbackIncomplete([target])
                    }
                } else {
                    var retained: [URL] = []
                    Self.remove(node, parent: parentFD, retained: &retained)
                    guard retained.isEmpty else { throw Failure.rollbackIncomplete(retained) }
                }
                consumed = true
            }
        }
        fileprivate static func remove(_ node: Node, parent: Int32, retained: inout [URL]) {
            var current = stat()
            guard fstatat(parent, node.name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { retained.append(node.url) }; return
            }
            guard node.fingerprint.owns(current) else { retained.append(node.url); return }
            if let companion = node.companion {
                var companionStatus = stat()
                let result = fstatat(parent, companion.name, &companionStatus, AT_SYMLINK_NOFOLLOW)
                if (result == 0 && companion.fingerprint != Fingerprint(companionStatus)) || (result != 0 && errno != ENOENT) {
                    retained.append(companion.url); retained.append(node.url); return
                }
            }
            let directory = current.st_mode & S_IFMT == S_IFDIR
            if directory {
                let directoryFD = openat(parent, node.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard directoryFD >= 0 else { retained.append(node.url); return }
                defer { close(directoryFD) }
                var opened = stat()
                guard fstat(directoryFD, &opened) == 0, node.fingerprint.owns(opened) else {
                    retained.append(node.url); return
                }
                for child in node.children.reversed() { remove(child, parent: directoryFD, retained: &retained) }
            } else if node.fingerprint != Fingerprint(current) {
                retained.append(node.url); return
            }
            // Removing a file can implicitly remove its native metadata companion, too.
            if let companion = node.companion {
                var value = stat()
                let result = fstatat(parent, companion.name, &value, AT_SYMLINK_NOFOLLOW)
                guard (result == 0 && companion.fingerprint == Fingerprint(value)) || (result != 0 && errno == ENOENT) else {
                    retained.append(companion.url); retained.append(node.url); return
                }
            }
            // Check again after child cleanup. Never traverse an unknown directory or symlink.
            guard fstatat(parent, node.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  node.fingerprint.owns(current),
                  unlinkat(parent, node.name, directory ? AT_REMOVEDIR : 0) == 0 else {
                retained.append(node.url); return
            }
            if let companion = node.companion { remove(companion, parent: parent, retained: &retained) }
        }
    }

    /// The destination folder, for the `*at` calls that publish into it. A drop box (write and
    /// search but no read, like Public › Drop Box at 733) can't be opened for reading, yet
    /// everything publication does there needs only search and write: looking a name up, the
    /// exclusive rename, creating, inspecting and removing its own items (#329).
    static func openDestination(_ path: String) -> Int32 {
        let readable = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard readable < 0, errno == EACCES else { return readable }
        return open(path, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    static func publish(source: URL, to target: URL, options: Options = .init()) async throws -> Receipt {
        let worker = Task.detached { try publishSynchronously(source: source, to: target, options: options) }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    static func publishSynchronously(source: URL, to target: URL, options: Options = .init(), checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> Receipt {
        try options.checkCancellation(); try checkCancellation()
        let parent = openDestination(target.deletingLastPathComponent().path)
        guard parent >= 0 else {
            let code = errno
            try options.destinationIdentity?.verify(target.deletingLastPathComponent())
            throw system("open destination", target, code)
        }
        var transferred = false
        defer { if !transferred { close(parent) } }
        if let expected = options.destinationIdentity, !expected.matches(parent) {
            throw DirectoryIdentity.changed
        }
        let sourceParent = open(source.deletingLastPathComponent().path, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard sourceParent >= 0 else { throw system("open source parent", source) }
        defer { close(sourceParent) }
        // Only a name written as macOS lists it can be deleted there (`ExFATNames`).
        let name = isExFAT(parent) ? target.lastPathComponent.decomposedStringWithCanonicalMapping : target.lastPathComponent
        if !options.forceCopy {
            if isExFAT(sourceParent) { ExFATNames.respell(in: source) }
            var incoming = stat()
            guard fstatat(sourceParent, source.lastPathComponent, &incoming, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw system("stat source manifest", source)
            }
            let manifest: Node?
            if incoming.st_mode & S_IFMT == S_IFDIR {
                manifest = try captureManifest(name: source.lastPathComponent, parent: sourceParent, target: target,
                                               options: options, checkCancellation: checkCancellation)
            } else { manifest = nil }
            let code = try move(source.lastPathComponent, in: sourceParent, to: name, in: parent, reserving: options.forceReservation) {
                try options.didReserve?(target)
            }
            if code == 0 {
                // Before its details are read: undoing leaves alone what has changed since.
                options.mark?.put(on: target)
                var status = stat()
                guard fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw Failure.rollbackIncomplete([target])
                }
                guard (manifest?.fingerprint ?? Fingerprint(incoming)).matchesExceptChangeTime(status) else {
                    throw Failure.rollbackIncomplete([target])
                }
                let node = Node(name: name, url: target, fd: -1, status: status)
                node.children = manifest?.children ?? []
                transferred = true
                return try Receipt(source: source, target: target, parentFD: parent, node: node, copied: false)
            }
            if code == EEXIST || code == ENOTEMPTY { throw Failure.collision }
            guard code == ENOTSUP || code == EXDEV else { throw system("exclusive rename", target, code) }
        }
        guard supportsCompatibilityCopy(parent) else {
            throw system("unsupported compatibility metadata filesystem", target, ENOTSUP)
        }
        // A copy brings the mark along, and `verifyExtendedAttributes` makes sure of it.
        options.mark?.put(on: source)
        var root: Node?
        do {
            try copy(name: source.lastPathComponent, sourceParent: sourceParent, targetName: name,
                     destinationParent: parent, target: target, options: options, checkCancellation: checkCancellation) { root = $0 }
            try options.checkCancellation(); try checkCancellation()
        } catch {
            if let root {
                var retained: [URL] = []
                Receipt.remove(root, parent: parent, retained: &retained)
                if !retained.isEmpty { throw Failure.rollbackIncomplete(retained) }
            }
            throw error
        }
        transferred = true
        return try Receipt(source: source, target: target, parentFD: parent, node: root!, copied: true)
    }

    /// Gives an item another place, but never the place of something else. exFAT, FAT and many servers can't promise
    /// that with a rename. There Stow takes the name first, with an empty folder or file of its own, and the rename
    /// replaces only that: a folder that has something in it by then can't be replaced, and a file is looked at once
    /// more. Gives 0 or the reason, `EEXIST` when the name is taken.
    fileprivate static func move(_ name: String, in parent: Int32, to newName: String, in newParent: Int32, reserving: Bool = false,
                                 didReserve: () throws -> Void = {}) throws -> Int32 {
        if !reserving {
            if renameatx_np(parent, name, newParent, newName, UInt32(RENAME_EXCL)) == 0 { return 0 }
            guard errno == ENOTSUP else { return errno }
        }
        var item = stat(), folder = stat(), found = stat()
        guard fstatat(parent, name, &item, AT_SYMLINK_NOFOLLOW) == 0, fstat(newParent, &folder) == 0 else { return errno }
        guard item.st_dev == folder.st_dev else { return EXDEV }
        // The item's details come along in a file of this name, and would replace another one.
        if keepsDetailsInFiles(newParent), !newName.hasPrefix("._"),
           fstatat(newParent, "._" + newName, &found, AT_SYMLINK_NOFOLLOW) == 0 { return EEXIST }

        let isFolder = item.st_mode & S_IFMT == S_IFDIR
        if isFolder {
            guard mkdirat(newParent, newName, 0o700) == 0 else { return errno }
        } else {
            let made = openat(newParent, newName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard made >= 0 else { return errno }
            close(made)
        }
        var reserved = stat()
        let isKnown = fstatat(newParent, newName, &reserved, AT_SYMLINK_NOFOLLOW) == 0
        func isStillEmpty() -> Bool {
            var now = stat()
            return isKnown && fstatat(newParent, newName, &now, AT_SYMLINK_NOFOLLOW) == 0 && Fingerprint(reserved).owns(now)
                && (isFolder || now.st_size == 0)
        }
        /// Whether nothing of Stow's is left under the name.
        func giveBack() -> Bool { isStillEmpty() && unlinkat(newParent, newName, isFolder ? AT_REMOVEDIR : 0) == 0 }
        do { try didReserve() } catch {
            _ = giveBack()
            throw error
        }
        guard isStillEmpty() else { return EEXIST }
        if renameat(parent, name, newParent, newName) == 0 { return 0 }
        let code = errno
        // Someone else's by now, or a disk where a folder never takes the place of another.
        guard giveBack() else { return EEXIST }
        return code == EEXIST || code == ENOTEMPTY ? ENOTSUP : code
    }

    /// Snapshot while staging is still private. A top-level directory stamp alone cannot detect
    /// writes to existing descendants; those changes must never be moved into disposable staging.
    private static func captureManifest(name: String, parent: Int32, target: URL, options: Options,
                                        checkCancellation: () throws -> Void, depth: Int = 0) throws -> Node {
        try options.checkCancellation(); try checkCancellation()
        guard depth <= 128 else { throw Failure.unsupportedSource(path: target.path) }
        var initial = stat()
        guard fstatat(parent, name, &initial, AT_SYMLINK_NOFOLLOW) == 0 else { throw system("stat source manifest", target) }
        let node = Node(name: name, url: target, fd: -1, status: initial)
        if initial.st_mode & S_IFMT == S_IFDIR {
            let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw system("open source manifest", target) }
            defer { close(directory) }
            var opened = stat()
            guard fstat(directory, &opened) == 0, node.fingerprint == Fingerprint(opened),
                  let names = directoryNames(directory) else { throw Failure.unsupportedSource(path: target.path) }
            for child in names.sorted() {
                node.children.append(try captureManifest(name: child, parent: directory,
                    target: target.appendingPathComponent(child), options: options,
                    checkCancellation: checkCancellation, depth: depth + 1))
            }
            var finished = stat()
            guard fstat(directory, &finished) == 0, node.fingerprint == Fingerprint(finished) else {
                throw Failure.unsupportedSource(path: target.path)
            }
        }
        return node
    }

    /// Rollback ignores cancellation. Any unreadable, missing, added or changed descendant
    /// refuses the whole rename so later staging disposal cannot erase somebody else's change.
    private static func matchesManifest(_ node: Node, parent: Int32, depth: Int = 0) -> Bool {
        guard depth <= 128 else { return false }
        var initial = stat()
        guard fstatat(parent, node.name, &initial, AT_SYMLINK_NOFOLLOW) == 0,
              node.fingerprint == Fingerprint(initial) else { return false }
        guard initial.st_mode & S_IFMT == S_IFDIR else { return true }
        let directory = openat(parent, node.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var opened = stat()
        guard fstat(directory, &opened) == 0, node.fingerprint == Fingerprint(opened),
              let names = directoryNames(directory), Set(names) == Set(node.children.map(\.name)) else { return false }
        for child in node.children where !matchesManifest(child, parent: directory, depth: depth + 1) { return false }
        var finished = stat()
        return fstat(directory, &finished) == 0 && node.fingerprint == Fingerprint(finished)
    }

    private static func directoryNames(_ descriptor: Int32) -> [String]? {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { return nil }
        guard let directory = fdopendir(duplicate) else { close(duplicate); return nil }
        defer { closedir(directory) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? result : nil }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { result.append(name) }
        }
    }

    private static func copy(name: String, sourceParent: Int32, targetName: String, destinationParent: Int32,
                             target: URL, options: Options, checkCancellation: () throws -> Void, created: (Node) -> Void) throws {
        try options.checkCancellation(); try checkCancellation()
        var status = stat()
        guard fstatat(sourceParent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { throw system("stat source", target) }
        let kind = status.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { throw Failure.unsupportedSource(path: target.path) }
        let input = openat(sourceParent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (kind == S_IFDIR ? O_DIRECTORY : 0))
        guard input >= 0 else { throw system("open source", target) }
        defer { close(input) }
        var opened = stat()
        guard fstat(input, &opened) == 0, Fingerprint(status) == Fingerprint(opened) else {
            throw Failure.unsupportedSource(path: target.path)
        }
        var existing = stat()
        if fstatat(destinationParent, targetName, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw Failure.collision }
        if errno != ENOENT { throw system("inspect output name", target) }
        var companion: Node?
        if (keepsDetailsInFiles(destinationParent) || options.forceMetadataCompanions), !targetName.hasPrefix("._") {
            let companionName = "._" + targetName
            let companionURL = target.deletingLastPathComponent().appendingPathComponent(companionName)
            let companionFD = openat(destinationParent, companionName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard companionFD >= 0 else {
                if errno == EEXIST { throw Failure.collision }; throw system("reserve metadata companion", companionURL)
            }
            var companionStatus = stat()
            guard fstat(companionFD, &companionStatus) == 0 else {
                close(companionFD); throw Failure.rollbackIncomplete([companionURL])
            }
            close(companionFD)
            guard fstatat(destinationParent, companionName, &companionStatus, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Failure.rollbackIncomplete([companionURL])
            }
            let reservation = Node(name: companionName, url: companionURL, fd: -1, status: companionStatus)
            companion = reservation
            created(reservation)
        }
        let output: Int32
        if kind == S_IFDIR {
            guard mkdirat(destinationParent, targetName, 0o700) == 0 else {
                if errno == EEXIST { throw Failure.collision }; throw system("create directory", target)
            }
            output = openat(destinationParent, targetName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        } else {
            output = openat(destinationParent, targetName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard output >= 0 else {
            if kind == S_IFDIR { throw Failure.rollbackIncomplete([target]) }
            if errno == EEXIST { throw Failure.collision }; throw system("create output", target)
        }
        var initial = stat()
        guard fstat(output, &initial) == 0 else { close(output); throw Failure.rollbackIncomplete([target]) }
        let node = Node(name: targetName, url: target, fd: output, status: initial)
        node.companion = companion
        created(node)
        var metadataComplete = false
        var companionWasConsumed = false
        defer {
            if keepsDetailsInFiles(destinationParent) { _ = fsync(output) }
            var latest = stat()
            if fstat(output, &latest) == 0 { node.fingerprint = Fingerprint(latest) }
            close(output); node.fd = -1
            if metadataComplete, let companion {
                var final = stat()
                if fstatat(destinationParent, companion.name, &final, AT_SYMLINK_NOFOLLOW) == 0 {
                    companion.fingerprint = Fingerprint(final)
                }
            }
        }
        try options.didCreateOutput?(target)
        if let companion {
            guard fsync(output) == 0 else { throw Failure.rollbackIncomplete([target, companion.url]) }
            var value = stat()
            if fstatat(destinationParent, companion.name, &value, AT_SYMLINK_NOFOLLOW) == 0 {
                companion.fingerprint = Fingerprint(value)
            } else if errno == ENOENT {
                // FSKit may consume the empty reservation after creating the paired node.
                // Keep expecting absence until our metadata copy; a new companion is foreign.
                companionWasConsumed = true
            } else {
                throw Failure.rollbackIncomplete([target, companion.url])
            }
            var stableOutput = stat()
            guard fstat(output, &stableOutput) == 0 else { throw Failure.rollbackIncomplete([target]) }
            node.fingerprint = Fingerprint(stableOutput)
        }
        if kind == S_IFDIR {
            guard let directory = fdopendir(dup(input)) else { throw system("read directory", target) }
            defer { closedir(directory) }
            while true {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { throw system("read directory", target) }; break
                }
                let child = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if child == "." || child == ".." { continue }
                if try isSemanticCompanion(child, parent: input) { continue }
                try copy(name: child, sourceParent: input, targetName: child, destinationParent: output,
                         target: target.appendingPathComponent(child), options: options, checkCancellation: checkCancellation) { childNode in
                    if let reservation = childNode.companion, node.children.last === reservation {
                        node.children[node.children.count - 1] = childNode
                    } else { node.children.append(childNode) }
                }
            }
        } else {
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            while true {
                try options.checkCancellation(); try checkCancellation()
                let count = read(input, &buffer, buffer.count)
                if count < 0 { if errno == EINTR { continue }; throw system("read", target) }
                if count == 0 { break }
                var offset = 0
                while offset < count {
                    try options.checkCancellation(); try checkCancellation()
                    let written = buffer.withUnsafeBytes { write(output, $0.baseAddress!.advanced(by: offset), count - offset) }
                    if written < 0 { if errno == EINTR { continue }; throw system("write", target) }
                    guard written > 0 else { throw system("write", target, EIO) }
                    offset += written
                }
                try options.didCopyChunk?(count)
            }
        }
        // The open file is the one Stow made, whatever number it has by now: on exFAT and FAT a file gets another
        // one with its first bytes. On disks of 1 GB and less that shows here already. Seen in macOS 27.3.
        var written = stat(), linked = stat()
        guard fstat(output, &written) == 0,
              fstatat(destinationParent, targetName, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              Fingerprint(written).owns(linked) else { throw Failure.rollbackIncomplete([target]) }
        node.fingerprint = Fingerprint(written)
        if let companion {
            var value = stat()
            let result = fstatat(destinationParent, companion.name, &value, AT_SYMLINK_NOFOLLOW)
            let unchanged = companionWasConsumed
                ? result != 0 && errno == ENOENT
                : result == 0 && companion.fingerprint == Fingerprint(value)
            guard unchanged else {
                throw Failure.rollbackIncomplete([target, companion.url])
            }
        }
        // Includes modes, timestamps, ACLs, resource forks and extended attributes. Unsupported
        // metadata is a failure, rather than silently losing an audited staging tree's metadata.
        if name.hasPrefix("._"), keepsDetailsInFiles(sourceParent), flistxattr(input, nil, 0, 0) < 0, errno == EPERM {
            // FSKit denies xattr APIs on raw helper files themselves. Their metadata payload is
            // the copied data, including when a helper was explicitly selected as the root.
            guard fchmod(output, opened.st_mode & 0o7777) == 0 else { throw system("copy helper mode", target) }
            var times = [opened.st_atimespec, opened.st_mtimespec]
            guard futimens(output, &times) == 0 else { throw system("copy helper times", target) }
        } else {
            guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
                throw system("copy metadata", target)
            }
            try verifyExtendedAttributes(input: input, output: output, target: target)
        }
        metadataComplete = true
        var finished = stat()
        guard fstat(input, &finished) == 0, Fingerprint(opened) == Fingerprint(finished) else {
            throw Failure.unsupportedSource(path: target.path)
        }
    }

    /// The name macOS has for a disk's format: "apfs", "exfat", "msdos" for every FAT, "smbfs".
    static func type(of info: statfs) -> String {
        withUnsafePointer(to: info.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0).lowercased() }
        }
    }

    private static func type(_ fd: Int32) -> String? {
        var info = statfs()
        return fstatfs(fd, &info) == 0 ? type(of: info) : nil
    }

    private static func supportsCompatibilityCopy(_ fd: Int32) -> Bool {
        // APFS/HFS keep xattrs on the owned inode. exFAT and FAT need the explicit companion path
        // protocol above. Other filesystems retain the previous safe unsupported refusal.
        ["apfs", "hfs"].contains(type(fd)) || keepsDetailsInFiles(fd)
    }

    private static func isExFAT(_ fd: Int32) -> Bool { type(fd) == "exfat" }

    /// Whether macOS keeps extended attributes there in a "._" file beside the item's own.
    private static func keepsDetailsInFiles(_ fd: Int32) -> Bool { ["exfat", "msdos"].contains(type(fd)) }

    /// Only native exFAT and FAT metadata companions are interpreted; root helper selections never
    /// enter this path. Ordinary ._ payloads remain real files and retain exclusive collision rules.
    static func isSemanticCompanion(_ name: String, parent: Int32, requireExFAT: Bool = true) throws -> Bool {
        guard name.hasPrefix("._"), !requireExFAT || keepsDetailsInFiles(parent) else { return false }
        let paired = String(name.dropFirst(2))
        let input = openat(parent, paired, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { return false }
        defer { close(input) }
        let side = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard side >= 0 else { return false }
        defer { close(side) }
        var status = stat()
        guard fstat(side, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_size >= 26, status.st_size <= 64 * 1024 * 1024 else { return false }
        var data = Data(count: Int(status.st_size))
        let count = data.withUnsafeMutableBytes { read(side, $0.baseAddress, $0.count) }
        guard count == data.count, let attributes = strictCompanionAttributes(in: data), !attributes.isEmpty else { return false }
        let namesCount = flistxattr(input, nil, 0, 0)
        guard namesCount > 0, namesCount <= 1024 * 1024 else { return false }
        var names = [CChar](repeating: 0, count: namesCount)
        guard flistxattr(input, &names, namesCount, 0) == namesCount else { return false }
        var start = 0
        var matched: Set<String> = []
        for end in names.indices where names[end] == 0 {
            let key = String(decoding: names[start..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            start = end + 1
            guard let expected = attributes[key] else { return false }
            var actual = Data(count: max(1, expected.count))
            let size = actual.withUnsafeMutableBytes { fgetxattr(input, key, $0.baseAddress, expected.count, 0, 0) }
            if key == "com.apple.quarantine" {
                // Apple's packed form has a q/ wrapper and NUL padding; getxattr exposes the
                // unwrapped payload. Compare that payload without dropping other attributes.
                var packed = expected
                if packed.starts(with: [0x71, 0x2f]) { packed.removeFirst(2) }
                while packed.last == 0 { packed.removeLast() }
                guard size >= 0 else { return false }
                var live = Data(actual.prefix(size))
                while live.last == 0 { live.removeLast() }
                guard packed == live else { return false }
            } else {
                guard size == expected.count, actual.prefix(size) == expected else { return false }
            }
            matched.insert(key)
        }
        guard !matched.isEmpty else { return false }
        for (key, value) in attributes where !matched.contains(key) {
            guard key == "com.apple.ResourceFork", value == emptyNativeResourceFork else { return false }
        }
        return true
    }

    /// Apple's native empty resource fork is a fixed 286-byte sentinel, not live fork data.
    /// Recognize the entire sentinel; never treat an arbitrary unmatched fork as padding.
    private static let emptyNativeResourceFork: Data = {
        var bytes = [UInt8](repeating: 0, count: 286)
        bytes[2] = 1; bytes[6] = 1; bytes[15] = 30
        let message = Array("This resource fork intentionally left blank   ".utf8)
        bytes.replaceSubrange(16..<(16 + message.count), with: message)
        bytes[258] = 1; bytes[262] = 1; bytes[271] = 30
        bytes[281] = 28; bytes[283] = 30; bytes[284] = 255; bytes[285] = 255
        return Data(bytes)
    }()

    /// Stricter than the archive import decoder: unknown entries, partial attribute tables,
    /// duplicate names and nonzero unaccounted payload prevent semantic companion elision.
    static func strictCompanionAttributes(in data: Data) -> [String: Data]? {
        let bytes = [UInt8](data)
        guard bytes.count >= 26 else { return nil }
        func u16(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
        func u32(_ offset: Int) -> Int { bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) } }
        guard u32(0) == 0x00051607, u32(4) == 0x00020000 else { return nil }
        let filler = Array(bytes[8..<24])
        guard filler.allSatisfy({ $0 == 0 }) || filler == Array("Mac OS X        ".utf8) else { return nil }
        let count = u16(24)
        guard count > 0, count <= 2, 26 + count * 12 <= bytes.count else { return nil }
        var covered = [Bool](repeating: false, count: bytes.count)
        for index in 0..<(26 + count * 12) { covered[index] = true }
        var entryIDs: Set<Int> = []
        var payloadRanges: [Range<Int>] = []
        for index in 0..<count {
            let entry = 26 + index * 12
            let id = u32(entry), offset = u32(entry + 4), length = u32(entry + 8)
            let end = offset + length
            guard (id == 9 || id == 2), entryIDs.insert(id).inserted,
                  offset >= 26 + count * 12, end <= bytes.count,
                  !payloadRanges.contains(where: { $0.overlaps(offset..<end) }) else { return nil }
            payloadRanges.append(offset..<end)
            if id == 2 {
                for position in offset..<end { covered[position] = true }
                continue
            }
            guard length >= 32 else { return nil }
            for position in offset..<(offset + 32) { covered[position] = true }
            let start = offset + 34
            if end <= start || bytes[start..<end].allSatisfy({ $0 == 0 }) { continue }
            guard start + 36 <= end, u32(start) == 0x41545452,
                  u32(start + 4) == 0, u32(start + 8) == end,
                  bytes[(start + 20)..<(start + 34)].allSatisfy({ $0 == 0 }) else { return nil }
            let dataStart = u32(start + 12), dataLength = u32(start + 16)
            guard dataStart >= start + 36, dataStart + dataLength <= end else { return nil }
            for position in start..<(start + 36) { covered[position] = true }
            var cursor = start + 36
            var names: Set<String> = []
            var valueRanges: [Range<Int>] = []
            for _ in 0..<u16(start + 34) {
                guard cursor + 11 <= dataStart else { return nil }
                let valueOffset = u32(cursor), valueLength = u32(cursor + 4), nameLength = Int(bytes[cursor + 10])
                let nameEnd = cursor + 11 + nameLength
                guard u16(cursor + 8) == 0, nameLength > 1, nameEnd <= dataStart,
                      bytes[nameEnd - 1] == 0,
                      !bytes[(cursor + 11)..<(nameEnd - 1)].contains(0),
                      let name = String(bytes: bytes[(cursor + 11)..<(nameEnd - 1)], encoding: .utf8),
                      names.insert(name).inserted,
                      valueOffset >= dataStart, valueOffset + valueLength <= dataStart + dataLength,
                      !valueRanges.contains(where: { $0.overlaps(valueOffset..<(valueOffset + valueLength)) }) else { return nil }
                valueRanges.append(valueOffset..<(valueOffset + valueLength))
                for position in cursor..<nameEnd { covered[position] = true }
                for position in valueOffset..<(valueOffset + valueLength) { covered[position] = true }
                cursor = (nameEnd + 3) & ~3
            }
            guard cursor <= dataStart else { return nil }
        }
        guard bytes.indices.allSatisfy({ covered[$0] || bytes[$0] == 0 }) else { return nil }
        return AppleDouble.attributes(in: data)
    }

    /// copyfile can report success when a destination ignores an attribute. Verify every source
    /// attribute byte-for-byte before accepting publication, including resource forks.
    private static func verifyExtendedAttributes(input: Int32, output: Int32, target: URL) throws {
        let count = flistxattr(input, nil, 0, 0)
        guard count >= 0 else { throw system("list source metadata", target) }
        if count == 0 { return }
        guard count <= 1024 * 1024 else { throw system("metadata too large", target, E2BIG) }
        var names = [CChar](repeating: 0, count: count)
        guard flistxattr(input, &names, names.count, 0) == count else { throw system("list source metadata", target) }
        var start = 0
        for end in names.indices where names[end] == 0 {
            let name = names[start..<end].map { UInt8(bitPattern: $0) }
            let key = String(decoding: name, as: UTF8.self)
            start = end + 1
            let size = fgetxattr(input, key, nil, 0, 0, 0)
            guard size >= 0, size <= 64 * 1024 * 1024 else { throw system("read source metadata", target, E2BIG) }
            let mismatch = system("verify output metadata \(key)", target, EIO)
            let outputSize = fgetxattr(output, key, nil, 0, 0, 0)
            guard outputSize == size || (key == quarantineKey && (0...1024).contains(outputSize)) else { throw mismatch }
            var sourceValue = [UInt8](repeating: 0, count: max(1, size))
            var outputValue = [UInt8](repeating: 0, count: max(1, outputSize))
            guard fgetxattr(input, key, &sourceValue, size, 0, 0) == size,
                  fgetxattr(output, key, &outputValue, outputSize, 0, 0) == outputSize else { throw mismatch }
            let expected = sourceValue.prefix(size), copied = outputValue.prefix(outputSize)
            guard expected == copied || (key == quarantineKey && quarantineMatchesExceptTime(expected, copied)) else {
                throw mismatch
            }
        }
    }

    static let quarantineKey = "com.apple.quarantine"

    /// The sandbox stamps every file Stow creates in its own container with a quarantine of its own
    /// (`0086;<creation time>;Stow;`), and copyfile can't replace it. A source and copy made in
    /// different seconds then differ only in that time, and refusing them failed the copy with an
    /// I/O error. Everything else must still match: the flags, the agent and the download event.
    static func quarantineMatchesExceptTime(_ source: some Collection<UInt8>, _ output: some Collection<UInt8>) -> Bool {
        let separator = UInt8(ascii: ";")
        let expected = source.split(separator: separator, omittingEmptySubsequences: false)
        let copied = output.split(separator: separator, omittingEmptySubsequences: false)
        guard expected.count == copied.count, expected.count >= 3 else { return false }
        func isTime(_ field: some Collection<UInt8>) -> Bool {
            (1...16).contains(field.count) && field.allSatisfy { Character(UnicodeScalar($0)).isHexDigit }
        }
        guard isTime(expected[1]), isTime(copied[1]) else { return false }
        return expected.indices.allSatisfy { $0 == 1 || expected[$0].elementsEqual(copied[$0]) }
    }

    private static func system(_ operation: String, _ url: URL, _ code: Int32 = errno) -> Failure {
        .system(operation: operation, path: url.path, code: code)
    }
}
