import Foundation
import Synchronization

/// Makes a DMG the way Finder's "New Image from Folder" does (issue #23 / #77), with the system's tools:
///
/// 1. The items are cloned into a staging folder on the destination's volume, laid out as they'll
///    appear on the disk. With one folder chosen, its contents sit at the top, the way Finder does it.
/// 2. Optional drag-to-install layout (#77) adds an `Applications → /Applications` symlink so Next
///    Steps can offer "drag here" installs the same way it does for developer DMGs.
/// 3. Optional Finder chrome (#85) writes `.DS_Store` icon positions, a solid-color window
///    background, and a best-effort `.VolumeIcon.icns` into staging before imaging — no attach.
///    Picture backgrounds stay out: their Carbon Alias needs a mounted volume (sandbox).
/// 4. Default: `hdiutil makehybrid -hfs` writes an HFS+ image without mounting, then `convert`
///    compresses by level. `create -srcfolder` mounts a scratch image, which the App Sandbox
///    doesn't allow — so unencrypted packing stays on the hybrid path.
/// 5. Optional APFS (#77): tries `hdiutil create -fs APFS -srcfolder`. When that fails (typical in
///    the App Sandbox), falls back to the HFS+ hybrid path so packing still succeeds.
/// 6. With a password (#84), `convert` also encrypts the whole image with AES-256. `create -encryption`
///    and `diskutil image create --encrypt` mount a scratch image, which the App Sandbox doesn't allow;
///    `convert` doesn't mount anything. hdiutil reads the password from a pipe, never from its
///    arguments. What isn't encrypted yet stays in a private folder in Stow's container, so the
///    destination, perhaps a USB stick or a server, only ever gets the encrypted image.
/// 7. `hdiutil verify` checks it when asked.
/// 8. It moves into place with the same no-clobber rename as every archive.
enum DiskImageCreation {
    static let hdiutil = URL(filePath: "/usr/bin/hdiutil")

    /// hdiutil's image format (and options) for a compression level.
    static func imageFormat(for level: CompressionLevel) -> [String] {
        switch level {
        case .store: ["-format", "UDRO"]
        case .fastest, .fast: ["-format", "UDZO", "-imagekey", "zlib-level=1"]
        case .balanced: ["-format", "UDZO"]
        case .maximum: ["-format", "ULFO"]
        case .smallest: ["-format", "ULMO"]
        }
    }

    /// The disk's name: the archive's, without the characters HFS+ can't show (":").
    static func volumeName(for archiveName: String) -> String {
        let cleaned = archiveName.replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Disk Image" : String(cleaned.prefix(200))
    }

    /// Where each item goes on the disk. With one folder chosen, its contents sit at the top;
    /// otherwise the items keep their own names. An app is one thing, not a folder of things: its insides
    /// at the top would be a disk with nothing on it to open.
    nonisolated static func layout(_ items: [TreeStream.Item]) -> [(item: TreeStream.Item, path: String)] {
        let roots = Set(items.map { PathParts.first(of: $0.path).map(String.init) ?? $0.path })
        guard roots.count == 1, let root = roots.first, !ArchiveEntry.isPackageName(root), items.contains(where: { $0.path != root && PathParts.contains($0.path, in: root) }) else {
            return items.map { ($0, $0.path) }
        }
        return items.compactMap { item in PathParts.path(of: item.path, inside: root).map { (item, $0) } }
    }

    /// True when staging already has something named Applications (file, folder, or link), in any case.
    nonisolated static func applicationsNameTaken(in stagedPaths: [String]) -> Bool {
        stagedPaths.contains { PathParts.diskKey($0) == PathParts.diskKey("Applications") }
    }

    /// The first name an HFS+ disk can't hold. It stores an accented or Korean letter as its parts, so a
    /// name that fits on any other disk of a Mac can be too long for it. Copying the file fails too, and
    /// neither macOS nor hdiutil says that the name is why.
    nonisolated static func nameTooLong(in stagedPaths: [String]) -> String? {
        for path in stagedPaths {
            for name in PathParts.names(in: path) where name.decomposedStringWithCanonicalMapping.utf16.count > PathParts.longestName {
                return String(name)
            }
        }
        return nil
    }

    /// Whether files copied to `folder`'s disk keep their permissions. On a USB stick (exFAT) or a server
    /// every one of them becomes a program, and so it would be in the image.
    nonisolated static func keepsDetails(_ folder: URL) -> Bool {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { return false }
        let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ["apfs", "hfs"].contains(type)
    }

    static func run(_ items: [TreeStream.Item], request: CreateRequest, named name: String, in destination: URL,
                    conflict: ArchiveCreation.Conflict, portableNames: Bool = false,
                    onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> ArchiveCreation.Result {
        if let name = nameTooLong(in: portableNames ? items.map(\.path) : layout(items).map(\.path)) {
            throw EngineError(.failed, String(localized: "“\(name)” is too long a name for a disk image. Rename it and try again."))
        }
        let staging: URL
        do {
            staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                  appropriateFor: destination, create: true)
        } catch {
            throw EngineError(error)
        }
        defer { remove(staging) }
        let password = request.password.flatMap { $0.isEmpty ? nil : $0 }
        let isApart = password != nil || !keepsDetails(staging)
        let work = isApart ? try privateFolder() : staging
        defer { if isApart { remove(work) } }
        let volume = work.appending(path: "Volume", directoryHint: .isDirectory)
        let raw = work.appending(path: "raw.dmg")
        let image = staging.appending(path: "image.dmg")
        let volumeName = volumeName(for: request.archiveName)
        let wantAPFS = request.diskImageFilesystem == .apfs

        onProgress(0.02)
        do {
            try await stage(items, in: volume, applicationsLink: request.diskImageApplicationsLink,
                            preserveRoot: portableNames)
        } catch {
            throw isApart ? error.onWorkingDisk : error
        }
        if Task.isCancelled { throw EngineError(.cancelled) }
        if request.diskImageFinderChrome { try DiskImageChrome.apply(to: volume) }
        onProgress(0.3)

        // APFS → hdiutil create -srcfolder, with hybrid fallback.
        // Unencrypted HFS+ stays on makehybrid (#23).
        // With a password, both are only the image that gets encrypted.
        let created = password == nil ? image : raw
        var usedCreate = false
        if wantAPFS {
            do {
                try await createAPFS(volume, named: volumeName, into: created, level: request.level)
                usedCreate = true
            } catch let error as EngineError {
                if error.failure == .cancelled { throw error }
                try? FileManager.default.removeItem(at: created)
                // Fall back to HFS+ hybrid so Pack still succeeds.
            }
        }
        if !usedCreate {
            do {
                try await run(hdiutil, ["makehybrid", "-hfs", "-hfs-volume-name", volumeName,
                               "-default-volume-name", volumeName, "-o", raw.path, volume.path], writingTo: work)
            } catch {
                throw isApart ? error.onWorkingDisk : error
            }
            onProgress(0.6)
        }
        if password != nil || !usedCreate {
            try await convert(raw, into: image, level: request.level, password: password)
        }
        onProgress(0.75)

        var verified = false
        if request.verify {
            onProgress(0.85)
            try await verify(image, password: password)
            verified = true
        }
        let size = (try? image.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let placed = try await ArchiveCreation.place([(image, ".dmg")], named: name, format: .dmg, in: destination,
                                               conflict: conflict, portableNames: portableNames)
        onProgress(1)
        return ArchiveCreation.Result(placed: placed,
                                      report: CreateReport(files: placed.map(\.lastPathComponent), size: size, verified: verified))
    }

    /// Deletes a staging folder. A read-only folder in it has to be writable to be emptied, and a copy of
    /// a locked file is locked too; so is one whose access list says it can't be deleted.
    nonisolated static func remove(_ folder: URL) {
        let manager = FileManager.default
        let noList = acl_init(0)
        defer { if let noList { acl_free(UnsafeMutableRawPointer(noList)) } }
        if let walker = manager.enumerator(atPath: folder.path) {
            for case let path as String in walker {
                let full = folder.appending(path: path).path
                var info = stat()
                guard lstat(full, &info) == 0 else { continue }
                if info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 { lchflags(full, 0) }
                if let noList, let list = acl_get_link_np(full, ACL_TYPE_EXTENDED) {
                    acl_free(UnsafeMutableRawPointer(list))
                    acl_set_link_np(full, ACL_TYPE_EXTENDED, noList)
                }
                if info.st_mode & S_IFMT == S_IFDIR { chmod(full, info.st_mode | 0o700) }
            }
        }
        try? manager.removeItem(at: folder)
    }

    /// Clones (APFS) or copies each item into `folder` at its place on the disk. Links stay links,
    /// folders keep their permissions, files their attributes. Optional Applications shortcut last.
    @concurrent
    nonisolated static func stage(_ items: [TreeStream.Item], in folder: URL,
                                  applicationsLink: Bool = false, preserveRoot: Bool = false) async throws(EngineError) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let placed = preserveRoot ? items.map { ($0, $0.path) } : layout(items)
            var taken: [String: String] = [:]
            for (item, path) in placed {
                if Task.isCancelled { throw EngineError(.cancelled) }
                // Two folders would become one, without a word.
                if let other = taken.updateValue(path, forKey: PathParts.diskKey(path)), other != path {
                    throw EngineError(.failed, String(localized: "“\(PathParts.name(of: other))” and “\(PathParts.name(of: path))” can’t go in together: to a Mac’s disk their names are the same."))
                }
                let target = folder.appending(path: path)
                let source = item.source.path
                var info = stat()
                guard lstat(source, &info) == 0 else {
                    throw EngineError(.failed, String(localized: "Couldn’t read “\(item.source.lastPathComponent)”: \(String(cString: strerror(errno)))."))
                }
                let kind = info.st_mode & S_IFMT
                // Sockets, devices and pipes hold nothing to pack, as in every other format.
                guard [S_IFREG, S_IFDIR, S_IFLNK].contains(kind) else { continue }
                guard kind == S_IFLNK || TreeStream.isReadable(source, folder: kind == S_IFDIR) else {
                    throw EngineError.unreadable(item.source.lastPathComponent)
                }
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if kind == S_IFLNK {
                    let destination = try manager.destinationOfSymbolicLink(atPath: source)
                    try manager.createSymbolicLink(atPath: target.path, withDestinationPath: destination)
                } else if kind == S_IFDIR {
                    try manager.createDirectory(at: target, withIntermediateDirectories: true)
                } else {
                    try manager.copyItem(at: item.source, to: target)
                }
            }
            for (item, path) in placed {
                TreeStream.copyFolderDetails(from: item.source.path, to: folder.appending(path: path).path)
            }
            if applicationsLink, !applicationsNameTaken(in: placed.map(\.path)) {
                let link = folder.appending(path: "Applications")
                try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "/Applications")
            }
        } catch {
            throw EngineError(error)
        }
    }

    /// Unencrypted APFS via `hdiutil create -srcfolder`. Attaches briefly; fails in the App Sandbox.
    private static func createAPFS(_ volume: URL, named volumeName: String, into image: URL,
                                   level: CompressionLevel) async throws(EngineError) {
        var arguments = ["create", "-ov", "-volname", volumeName,
                         "-srcfolder", volume.path, "-fs", "APFS"]
        arguments += imageFormat(for: level)
        arguments += [image.path]
        try await run(hdiutil, arguments, writingTo: image.deletingLastPathComponent())
    }

    private static func convert(_ raw: URL, into image: URL, level: CompressionLevel,
                                password: String?) async throws(EngineError) {
        try await run(hdiutil, convertArguments(raw, into: image, level: level, encrypts: password != nil), input: password,
                      writingTo: image.deletingLastPathComponent())
    }

    /// Every process on the Mac can read these, so they say only that there is a password.
    static func convertArguments(_ raw: URL, into image: URL, level: CompressionLevel, encrypts: Bool) -> [String] {
        ["convert"] + imageFormat(for: level) + (encrypts ? ["-encryption", "AES-256", "-stdinpass"] : [])
            + [raw.path, "-o", image.path]
    }

    private static func verify(_ image: URL, password: String?) async throws(EngineError) {
        try await run(hdiutil, ["verify"] + (password == nil ? [] : ["-stdinpass"]) + [image.path], input: password)
    }

    // MARK: - Files that aren't encrypted yet

    nonisolated static let privateParent = FileManager.default.temporaryDirectory
        .appending(path: "Disk Images", directoryHint: .isDirectory)

    private static func privateFolder() throws(EngineError) -> URL {
        let folder = privateParent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw EngineError(error).onWorkingDisk
        }
        return folder
    }

    /// At launch: a crash or a power cut while packing leaves the files it was about to encrypt.
    nonisolated static func removeLeftovers() { remove(privateParent) }

    /// Runs hdiutil, which reads `input` from its standard input. Cancelling the task stops it.
    /// `folder` is where it writes, to tell a full disk from any other failure.
    private static func run(_ executable: URL, _ arguments: [String], input: String? = nil,
                            writingTo folder: URL? = nil) async throws(EngineError) {
        let process = RunningTool(executable, arguments, input: input)
        let status: Int32
        do {
            status = try await withTaskCancellationHandler {
                try await process.run()
            } onCancel: {
                process.terminate()
            }
        } catch {
            throw EngineError(.failed, error.localizedDescription)
        }
        if Task.isCancelled { throw EngineError(.cancelled) }
        guard status == 0 else {
            throw failure(of: arguments.first ?? "", status: status, errors: process.errors,
                          diskIsFull: folder.map(TreeStream.isNearlyFull) ?? false)
        }
    }

    /// What went wrong, from what hdiutil printed: warnings, then "hdiutil: convert failed - No space left
    /// on device". Without `-quiet`: that keeps back the reason as well. `makehybrid` calls everything
    /// "Operation not permitted", also a full disk, and it would pass for a folder Stow can't write to.
    static func failure(of verb: String, status: Int32, errors: String, diskIsFull: Bool) -> EngineError {
        let lines = errors.split(whereSeparator: \.isNewline).filter { !$0.contains("WARNING") }
        let reason = lines.last.map { $0.trimmingPrefix("hdiutil: ").trimmingCharacters(in: .whitespaces) } ?? ""
        if diskIsFull || reason.localizedCaseInsensitiveContains("no space left") { return EngineError(.diskFull) }
        let says = reason.isEmpty || verb == "makehybrid" && reason.hasSuffix("Operation not permitted")
            ? "hdiutil \(verb) exited with \(status)" : "hdiutil: \(reason)"
        return EngineError(.failed, String(localized: "Couldn’t make the disk image") + " (" + says + ")")
    }
}

/// One run of a command-line tool, safe to stop from a cancellation handler.
private nonisolated final class RunningTool: @unchecked Sendable {
    private let process = Process()
    private let errorPipe = Pipe()
    private let collected = Mutex(Data())
    private let input: (pipe: Pipe, data: Data)?

    init(_ executable: URL, _ arguments: [String], input text: String?) {
        input = text.map { (Pipe(), Data($0.utf8)) }
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        process.standardInput = input?.pipe ?? FileHandle.nullDevice
        if let input {
            // The tool may stop before it has read it: an error then, not a signal that ends Stow.
            _ = fcntl(input.pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                self?.collected.withLock { $0.append(chunk) }
            }
        }
    }

    func run() async throws -> Int32 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
                if let input {
                    // A password always fits in the pipe, so this doesn't wait for the tool.
                    try? input.pipe.fileHandleForWriting.write(contentsOf: input.data)
                    try? input.pipe.fileHandleForWriting.close()
                }
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    var errors: String {
        String(decoding: collected.withLock { $0 }, as: UTF8.self)
    }
}
