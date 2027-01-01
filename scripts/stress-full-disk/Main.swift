import CryptoKit
import Darwin
import EngineKit
import Foundation
import Synchronization

/// Runs Stow's own code with every amount of free space, from none to enough (#38). Each attempt must
/// either give the right files or say that this disk is full, and leave nothing behind either way.
///
///     check working|destination|only <mounted disk> <folder on another disk> <step in KB>
@main
enum Main {
    struct Problem: Error { var text: String }
    static var disk = URL(filePath: "/"), home = URL(filePath: "/"), isWorking = true, isOnly = false
    static var ballast: URL { disk.appending(path: "ballast") }

    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        EngineHost.shared.start()
        let arguments = CommandLine.arguments
        isWorking = arguments[1] == "working"
        isOnly = arguments[1] == "only"
        (disk, home) = (URL(filePath: arguments[2]), URL(filePath: arguments[3]))
        do {
            let problems = try await sweep(step: Int64(arguments[4])!)
            exit(problems == 0 ? 0 : 1)
        } catch {
            print("The check itself failed:", (error as? Problem)?.text ?? EngineError(error).message)
            exit(2)
        }
    }

    static func sweep(step: Int64) async throws -> Int {
        let tree = try folder("tree"), extra = try folder("extra"), place = isWorking ? home.appending(path: "place") : disk.appending(path: "place")
        if isOnly {
            let shared = try folder("shared")
            guard Extraction.letsEngineIn(disk), (try? SharedFolder(bookmark: SharedFolder.bookmark(for: shared))) != nil else {
                throw Problem(text: "the engine doesn't get to extract into the destination")
            }
        }
        try fill(tree, bytes: 230_000)
        try fill(extra, bytes: 50_000)
        // A copy never takes links.
        let plain = try folder("plain")
        try fill(plain, bytes: 50_000)
        try FileManager.default.removeItem(at: plain.appending(path: "shortcut"))
        let wanted = try hashes(tree), all = items(in: tree)
        func request(_ format: PackFormat, password: String? = nil, _ change: (inout CreateRequest) -> Void = { _ in }) -> CreateRequest {
            var request = CreateRequest(operationID: UUID().uuidString, archiveName: "a", format: format, level: .fastest,
                                        password: password, verify: true, threads: 1)
            change(&request)
            return request
        }
        func pack(_ request: CreateRequest, in folder: URL) async throws -> URL {
            try await ArchiveCreation.run(all, totalBytes: 1, attributes: false, request: request, named: "a", in: folder) { _ in }.placed[0]
        }
        func extract(_ archive: URL, password: String?, to folder: URL) async throws {
            var opened = Archive(listing: try await ArchiveEngine.shared.list(archive, password: password), url: archive)
            opened.source?.password = password
            var options = Extraction.Options()
            options.allFolder = .always
            options.skipSystemFiles = false
            let result = try await Extraction.run(opened, selection: nil, to: folder, options: options) { _ in }
            guard result.isComplete else { throw Problem(text: "incomplete, and no error") }
            guard try hashes(result.placed[0]) == wanted else { throw Problem(text: "other files than were packed") }
        }
        let zip = try await pack(request(.zip), in: folder("zip"))
        let parts = try await pack(request(.sevenZip) { $0.volumeSize = 300_000 }, in: folder("parts"))
        let locked = try await pack(request(.sevenZip, password: "pw"), in: folder("locked"))
        let tarball = try await pack(request(.tarGz), in: folder("tarball"))
        let linked = try linkedSet(of: tree, in: folder("linked"))

        func packing(_ make: @escaping () -> CreateRequest) -> () async throws -> Void {
            {
                let made = try await pack(make(), in: place)
                // Looked at once there's room again.
                try? FileManager.default.removeItem(at: ballast)
                try await extract(made, password: nil, to: folder("back"))
            }
        }
        func editing(_ archive: URL, password: String?, _ operations: [EditOperation], _ sent: [TreeStream.Item]) -> () async throws -> Void {
            {
                let copy = place.appending(path: archive.lastPathComponent)
                do {
                    try await ArchiveSaver.save(archive: copy, operations: operations, items: sent, password: password)
                } catch {
                    guard try hashes(place) == hashes(archive.deletingLastPathComponent()) else {
                        throw Problem(text: "the archive changed, or something is next to it, after: \(EngineError(error).message)")
                    }
                    throw error
                }
                try? FileManager.default.removeItem(at: ballast)
                try await ArchiveEngine.shared.verify(copy, password: password)
            }
        }
        let sent = [TreeStream.Item(source: extra, path: "extra")] + items(in: extra).map { .init(source: $0.source, path: "extra/" + $0.path) }
        let operations: [(name: String, edited: URL?, run: () async throws -> Void)] = [
            ("pack ZIP", nil, packing { request(.zip) }),
            ("pack 7Z in parts of a size", nil, packing { request(.sevenZip) { $0.volumeSize = 400_000 } }),
            ("pack ZIP in 5 parts", nil, packing { request(.zip) { $0.partCount = 5 } }),
            ("pack TAR.GZ", nil, packing { request(.tarGz) }),
            ("pack TAR.ZST", nil, packing { request(.tarZst) }),
            ("extract ZIP", nil, { try await extract(zip, password: nil, to: place) }),
            ("extract 7Z in parts", nil, { try await extract(parts, password: nil, to: place) }),
            ("extract .z01 set", nil, { try await extract(linked, password: nil, to: place) }),
            ("extract locked 7Z", nil, { try await extract(locked, password: "pw", to: place) }),
            ("extract TAR.GZ", nil, { try await extract(tarball, password: nil, to: place) }),
            ("list 7Z in parts", nil, { _ = try await ArchiveEngine.shared.list(parts) }),
            ("list .z01 set", nil, { _ = try await ArchiveEngine.shared.list(linked) }),
            ("verify .z01 set", nil, { try await ArchiveEngine.shared.verify(linked) }),
            ("verify ZIP", nil, { try await ArchiveEngine.shared.verify(zip) }),
            // Where Stow gets no folder of its own on that disk, it copies there from another one.
            ("copy a folder from the other disk", nil, {
                let copied = place.appending(path: "copied")
                do {
                    let receipt = try ExclusivePublication.publishSynchronously(source: plain, to: copied)
                    guard receipt.usedCopyFallback else { throw Problem(text: "it wasn't copied") }
                    receipt.commit()
                } catch let failure as ExclusivePublication.Failure { throw PublicationRecovery.engineError(failure) }
                try? FileManager.default.removeItem(at: ballast)
                guard try hashes(copied) == hashes(plain) else { throw Problem(text: "other files than were copied") }
            }),
            // So does a drop into a folder Stow has no access to. Nothing can be moved there, so it's written anew.
            ("copy what was dropped", nil, {
                let dropped = place.appending(path: "dropped")
                do { try await DropPublication.publish(tree, to: dropped) } catch { throw PublicationRecovery.engineError(error) }
                try? FileManager.default.removeItem(at: ballast)
                guard try hashes(dropped) == wanted else { throw Problem(text: "other files than were dropped") }
            }),
            ("add to ZIP", zip, editing(zip, password: nil, [.add(destinationFolder: "", items: ["extra"])], sent)),
            ("change a ZIP's comment", zip, {
                let copy = place.appending(path: zip.lastPathComponent)
                do {
                    try ZipCommentSave.replace(comment: Data("comment".utf8), at: copy)
                } catch {
                    guard try hashes(place) == hashes(zip.deletingLastPathComponent()) else { throw Problem(text: "the archive changed, or something is next to it") }
                    throw error as? ZipCommentSave.Failure == .diskFull ? EngineError(.diskFull) : EngineError(.failed, "\(error)")
                }
                try? FileManager.default.removeItem(at: ballast)
                try await ArchiveEngine.shared.verify(copy)
            }),
            ("rename in locked 7Z", locked, editing(locked, password: "pw", [.rename(from: "0.bin", to: "renamed.bin")], [])),
        ]

        var problems = try await cancellations(of: [zip, parts, linked, tarball])
        for (name, edited, run) in operations {
            // Some need only one of the two disks, and TAR.ZST needs the encoder.
            if !isOnly, isWorking ? name.hasPrefix("change") : name.hasPrefix("list") || name.hasPrefix("verify") { continue }
            if isWorking || isOnly, name.hasPrefix("copy") { continue }
            if name.contains("ZST"), !Zstd.isAvailable { continue }
            var kilobytes: Int64 = 0, worked = 0, full = 0, shown = 0
            func report(_ problem: String) {
                problems += 1
                shown += 1
                if shown <= 3 { print("  \(name) with \(kilobytes) KB free: \(problem)") }
            }
            while worked < 2, kilobytes < 20_000 {
                try? FileManager.default.removeItem(at: place)
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                if let edited { try FileManager.default.copyItem(at: edited, to: place.appending(path: edited.lastPathComponent)) }
                leave(kilobytes * 1024)
                do {
                    try await run()
                    worked += 1
                } catch {
                    worked = 0
                    full += 1
                    var wrong = (error as? Problem)?.text
                    let failure = EngineError(error)
                    let expected: [EngineFailure] = isOnly ? [.diskFull, .workingDiskFull] : [isWorking ? .workingDiskFull : .diskFull]
                    if wrong == nil, !expected.contains(failure.failure) { wrong = "\(failure.failure): \(failure.message)" }
                    if wrong == nil, edited == nil, !contents(place).isEmpty { wrong = "left \(contents(place).prefix(3))" }
                    if let wrong { report(wrong) }
                }
                try? FileManager.default.removeItem(at: ballast)
                if let left = await leftovers() { report(left) }
                kilobytes += step
            }
            if worked < 2 { problems += 1 }
            print("\(name): failed \(full) times, then \(worked < 2 ? "never worked" : "worked")")
        }
        return problems
    }

    /// Cancels at every point there is until the request is with the engine. The app's tests do that too, but don't
    /// see the engine's folders.
    static func cancellations(of archives: [URL]) async throws -> Int {
        let engine = ArchiveEngine.shared, out = home.appending(path: "cancelled")
        var problems = 0, points = 0
        for archive in archives {
            let opened = Archive(listing: try await engine.list(archive), url: archive)
            let works: [(name: String, run: @Sendable () async throws -> Void)] = [
                ("list", { _ = try await engine.list(archive) }),
                ("verify", { try await engine.verify(archive) }),
                ("extract", { _ = try await Extraction.run(opened, selection: nil, to: out) { _ in } }),
            ]
            for (name, run) in works {
                var point = 0, isDone = false
                while !isDone {
                    point += 1
                    _ = try folder("cancelled")
                    let steps = Mutex(0), wanted = point
                    var found: String?
                    do {
                        try await Task {
                            try await ArchiveEngine.$onStep.withValue({ _ in
                                let step = steps.withLock { $0 += 1; return $0 }
                                if step == wanted { withUnsafeCurrentTask { $0?.cancel() } }
                            }) { try await run() }
                        }.value
                        // It had fewer points than that.
                        isDone = steps.withLock { $0 } < wanted
                        if !isDone { found = "finished" }
                    } catch {
                        if EngineError(error).failure != .cancelled { found = "\(EngineError(error).failure)" }
                    }
                    if found == nil, !isDone, !contents(out).isEmpty { found = "left \(contents(out).prefix(3))" }
                    if found == nil { found = await leftovers() }
                    if let found { print("  \(name) \(archive.lastPathComponent), cancelled at point \(point): \(found)"); problems += 1 }
                    if !isDone { points += 1 }
                }
            }
        }
        print("cancelled at \(points) points: \(problems == 0 ? "nothing left" : "\(problems) problems")")
        return problems
    }

    /// 7-Zip still running, or private files still there, once an operation has ended.
    static func leftovers() async -> String? {
        var result: String?
        for _ in 0..<200 {
            var children = [pid_t](repeating: 0, count: 64)
            let count = proc_listchildpids(getpid(), &children, Int32(children.count * MemoryLayout<pid_t>.size))
            let files = contents(FileManager.default.temporaryDirectory).filter { path in
                !["StowEngineStaging", "ArchiveClones"].contains { path.hasPrefix($0) } || path.split(separator: "/").count > 2
            }
            result = count > 0 ? "7zz is still running" : files.isEmpty ? nil : "left \(files.prefix(3)) in the temporary folder"
            if result == nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return result
    }

    static let block = [UInt8](repeating: 7, count: 1 << 20)

    /// Fills the disk until `bytes` are free.
    static func leave(_ bytes: Int64) {
        let file = open(ballast.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        defer { close(file) }
        _ = fcntl(file, F_NOCACHE, 1)
        // APFS refuses a large write when a small one still fits.
        var piece: Int64 = 1 << 20
        while piece >= 4096 {
            var info = statfs()
            statfs(disk.path, &info)
            let spare = Int64(info.f_bavail) * Int64(info.f_bsize) - bytes
            guard spare >= 4096 else { break }
            if write(file, block, Int(min(spare, piece))) <= 0 { piece /= 2 }
            if spare < 2 << 20 { fsync(file) }
        }
        fsync(file)
    }

    static func folder(_ name: String) throws -> URL {
        let url = home.appending(path: name)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Files that don't compress, some of them in folders.
    /// Stow doesn't make these: macOS's own zip does.
    static func linkedSet(of tree: URL, in folder: URL) throws -> URL {
        let archive = folder.appending(path: "a.zip"), zip = Process()
        zip.executableURL = URL(filePath: "/usr/bin/zip")
        zip.currentDirectoryURL = tree
        zip.arguments = ["-q", "-X", "-y", "-r", "-s", "64k", archive.path, "."]
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0, contents(folder).contains("a.z02") else { throw Problem(text: "zip made no set") }
        return archive
    }

    /// Some disks list "Größe" in another spelling than it was written in, and links need more than a file does.
    static func fill(_ folder: URL, bytes: Int) throws {
        var random = SystemRandomNumberGenerator()
        for index in 0..<10 {
            let url = folder.appending(path: index < 6 ? "\(index).bin" : "Größe 文件夹 \(index % 2)/\(index).bin")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = Data(count: bytes)
            data.withUnsafeMutableBytes { for place in $0.bindMemory(to: UInt64.self).indices { $0.bindMemory(to: UInt64.self)[place] = random.next() } }
            try data.write(to: url)
        }
        try FileManager.default.createSymbolicLink(atPath: folder.appending(path: "shortcut").path, withDestinationPath: "0.bin")
    }

    static func contents(_ folder: URL) -> [String] {
        (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted()
    }

    static func items(in folder: URL) -> [TreeStream.Item] {
        contents(folder).map { TreeStream.Item(source: folder.appending(path: $0), path: $0) }
    }

    static func hashes(_ folder: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in contents(folder) {
            let url = folder.appending(path: path)
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
                result[path] = "link to \(target)"
                continue
            }
            let isFolder = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            result[path] = isFolder ? "folder" : SHA256.hash(data: try Data(contentsOf: url)).description
        }
        return result
    }
}
