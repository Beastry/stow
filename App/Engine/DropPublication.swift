import Darwin
import Foundation

/// Puts an item where it was dropped when that's the one place in the folder where Stow may write, which is all a
/// drag gives (`Extraction.publishPromise`). The item was prepared in a working folder of Stow's own then, where macOS
/// marks every file as made by a sandboxed app. It opens no app and runs no script with that mark, lets nobody take it
/// off, and brings it along in every copy it makes (`copyfile`, whatever it's told to copy). Measured in macOS 27.3,
/// two ways leave it behind:
///
/// - *A move*, on APFS and HFS+. It takes the mark off what is moved, but not off what's inside a folder. So a folder
///   is made anew, and its files are moved there one by one. Nothing is written twice.
/// - *Writing the file anew*, on every disk, with its details by hand. That's for all others. On exFAT and FAT a moved
///   file keeps the mark. Not every macOS refuses an exclusive move there (27.0.1 seems to do it on FAT), so it goes by the disk.
///
/// Tests can't show the mark going: everything in Stow's container has it. `scripts/check-release-build.py` does
/// (`dragging`).
nonisolated struct DropPublication {
    private typealias Failure = ExclusivePublication.Failure

    struct Options: Sendable {
        /// The download's own, for what has just arrived. It can't be put on before.
        var mark: Quarantine.Mark?
        /// Test seams: whether files may be moved, and what has just been put there.
        var moves = true
        var didPlace: (@Sendable (String) throws -> Void)?
    }

    private let options: Options
    private let canMove: Bool
    /// Only a name written as macOS lists it can be deleted there (`ExFATNames`).
    private let isExFAT: Bool
    /// What is there by now, with what it was like when Stow was done with it.
    private var placed: [(path: String, was: stat)] = []

    /// Never takes the place of something else. When it fails or is stopped, nothing of it stays.
    static func publish(_ source: URL, to target: URL, options: Options = .init()) async throws {
        let worker = Task.detached {
            let folder = target.deletingLastPathComponent().path
            var disk = statfs()
            let kind = statfs(folder, &disk) == 0 ? ExclusivePublication.type(of: disk) : ""
            var publication = DropPublication(options: options, canMove: options.moves && ["apfs", "hfs"].contains(kind),
                                              isExFAT: kind == "exfat")
            do { try publication.bring(source.path, to: folder, as: target.lastPathComponent, mark: options.mark) } catch {
                guard publication.takeBack() else { throw Failure.rollbackIncomplete([target]) }
                throw error
            }
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private mutating func bring(_ source: String, to folder: String, as name: String, mark: Quarantine.Mark?) throws {
        try Task.checkCancellation()
        let target = folder + "/" + (isExFAT ? name.decomposedStringWithCanonicalMapping : name)
        var info = stat()
        guard lstat(source, &info) == 0 else { throw Self.failure("read", source) }
        let kind = info.st_mode & S_IFMT
        switch kind {
        case S_IFDIR: try bringFolder(source, info, to: target, mark: mark)
        case S_IFREG, S_IFLNK:
            if canMove, renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 {
                try add(target)
                if kind == S_IFREG { mark?.put(on: URL(filePath: target)) }
            } else if canMove, errno == EEXIST {
                throw Failure.collision
            } else if kind == S_IFLNK {
                try writeLink(source, info, to: target)
            } else {
                try writeFile(source, info, to: target, mark: mark)
            }
        default: throw Failure.unsupportedSource(path: target)
        }
        try options.didPlace?(target)
    }

    private mutating func bringFolder(_ source: String, _ info: stat, to target: String, mark: Quarantine.Mark?) throws {
        guard mkdir(target, 0o700) == 0 else { throw Self.failure("create directory", target) }
        try add(target)
        // A bundle has one mark for all of it (`Quarantine.forEachItem`). Empty, it can still look like a folder.
        let isBundle = mark != nil && !Placement.isPlainFolder(URL(filePath: source, directoryHint: .isDirectory))
        if isBundle { mark?.set(on: URL(filePath: target, directoryHint: .isDirectory)) }
        // The archive can have a folder that its owner may not change, and what's in it is about to leave.
        if info.st_mode & S_IRWXU != S_IRWXU { chmod(source, info.st_mode & 0o7777 | S_IRWXU) }
        for name in try Self.names(in: source) { try bring(source + "/" + name, to: target, as: name, mark: isBundle ? nil : mark) }
        try giveDetails(of: source, info, to: target)
    }

    /// All of them before the first one leaves.
    private static func names(in folder: String) throws -> [String] {
        let opened = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw failure("read directory", folder) }
        defer { close(opened) }
        guard let names = ExclusivePublication.directoryNames(opened) else { throw failure("read directory", folder) }
        var details: Set<String> = []
        if ExclusivePublication.keepsDetailsInFiles(opened) {
            // There, macOS has a file's attributes in another one, "._name". Stow sets them on the new file.
            let folder = URL(filePath: folder, directoryHint: .isDirectory)
            details = Set(AppleDouble.files(in: folder).map(\.lastPathComponent))
                .subtracting(AppleDouble.ownFiles(in: folder).map(\.lastPathComponent))
        }
        // Someone's own files with such names come first, or macOS would have taken the name by then.
        return names.filter { $0.hasPrefix("._") && !details.contains($0) } + names.filter { !$0.hasPrefix("._") }
    }

    private mutating func writeLink(_ source: String, _ info: stat, to target: String) throws {
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: source)
        guard symlink(destination, target) == 0 else { throw Self.failure("create link", target) }
        try add(target)
        utimensat(AT_FDCWD, target, [info.st_atimespec, info.st_mtimespec], AT_SYMLINK_NOFOLLOW)
        lstat(target, &placed[placed.count - 1].was)
    }

    private mutating func writeFile(_ source: String, _ info: stat, to target: String, mark: Quarantine.Mark?) throws {
        if info.st_mode & S_IRUSR == 0 { chmod(source, info.st_mode & 0o7777 | S_IRUSR) }
        let input = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw Self.failure("read", source) }
        defer { close(input) }
        let output = open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Self.failure("create", target) }
        placed.append((target, stat()))
        mark?.put(on: URL(filePath: target))
        let written = Result { try Self.write(input, source, to: output, target) }
        // Also when that failed: on exFAT and FAT, a file has another number once something is in it.
        fstat(output, &placed[placed.count - 1].was)
        // A server can say only now that something didn't get there.
        let isClosed = close(output) == 0, code = errno
        try written.get()
        guard isClosed else { throw Self.failure("write", target, code) }
        try giveDetails(of: source, info, to: target)
        lstat(target, &placed[placed.count - 1].was)
    }

    private static func write(_ input: Int32, _ source: String, to output: Int32, _ target: String) throws {
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            try Task.checkCancellation()
            let count = read(input, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw failure("read", source) }
            guard count > 0 else { return }
            var done = 0
            while done < count {
                let written = buffer.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + done, count - done) }
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw failure("write", target) }
                done += written
            }
        }
    }

    /// What an extracted item can have: attributes, permissions and dates. As when Stow puts attributes back on a file
    /// (`AppleDouble.apply`), a disk that doesn't keep one goes without it. One that's full is another matter.
    private func giveDetails(of source: String, _ info: stat, to target: String) throws {
        for (name, value) in MacMetadata.attributes(at: source) where !AppleDouble.skipped.contains(name) {
            guard setxattr(target, name, value, value.count, 0, XATTR_NOFOLLOW) != 0 else { continue }
            if [ENOSPC, EDQUOT, EIO].contains(errno) { throw Self.failure("copy metadata", target) }
        }
        chmod(target, info.st_mode & 0o7777)
        utimensat(AT_FDCWD, target, [info.st_atimespec, info.st_mtimespec], AT_SYMLINK_NOFOLLOW)
    }

    private mutating func add(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Failure.rollbackIncomplete([URL(filePath: path)]) }
        placed.append((path, info))
    }

    /// False when something has to stay: what isn't Stow's, or has been changed since.
    private func takeBack() -> Bool {
        func isFolder(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }
        func isSame(_ item: (path: String, was: stat)) -> Bool {
            var now = stat()
            let was = item.was
            guard lstat(item.path, &now) == 0, now.st_dev == was.st_dev, now.st_ino == was.st_ino else { return false }
            return isFolder(was) && isFolder(now) || now.st_size == was.st_size
                && now.st_mtimespec.tv_sec == was.st_mtimespec.tv_sec && now.st_mtimespec.tv_nsec == was.st_mtimespec.tv_nsec
        }
        // A finished folder can be one that its owner may not change.
        for item in placed where isFolder(item.was) && isSame(item) { chmod(item.path, S_IRWXU) }
        var isGone = true
        for item in placed.reversed() {
            if !isSame(item) || (isFolder(item.was) ? rmdir(item.path) : unlink(item.path)) != 0 { isGone = false }
        }
        return isGone
    }

    private static func failure(_ operation: String, _ path: String, _ code: Int32 = errno) -> Failure {
        code == EEXIST ? .collision : .system(operation: operation, path: path, code: code)
    }
}
