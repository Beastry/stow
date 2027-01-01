import Darwin
import Foundation
import Testing
@testable import Stow

/// A drop into a folder Stow has no access to. That what arrives can be opened is for
/// `scripts/check-release-build.py` (`dragging`), with a finished Stow.
@Suite("What's dropped where Stow has no access")
struct DropPublicationTests {
    /// The two ways a file gets there: moved, and written anew as on a USB stick.
    private nonisolated static let ways = [true, false]

    private func tree(in folder: URL) throws -> URL {
        let manager = FileManager.default, tree = folder.appending(path: "Staged/Kit")
        try manager.createDirectory(at: tree.appending(path: "Deep/er"), withIntermediateDirectories: true)
        try manager.createDirectory(at: tree.appending(path: "Nothing in here"), withIntermediateDirectories: false)
        try Data("#!/bin/sh\n".utf8).write(to: tree.appending(path: "run.sh"))
        try Data(repeating: 7, count: 2_500_000).write(to: tree.appending(path: "Deep/er/big.bin"))
        try Data().write(to: tree.appending(path: "Deep/empty"))
        try Data("x".utf8).write(to: tree.appending(path: "Über uns.txt"))
        // Someone's own file, which most of macOS leaves out.
        try Data("mine".utf8).write(to: tree.appending(path: "Deep/._link"))
        try manager.createSymbolicLink(atPath: tree.appending(path: "Deep/link").path, withDestinationPath: "../run.sh")
        for (path, name) in [("run.sh", "app.stow.note"), ("Deep", "app.stow.folder")] {
            #expect(setxattr(tree.appending(path: path).path, name, "a detail", 8, 0, 0) == 0)
        }
        for (path, mode) in [("run.sh", 0o755), ("Deep/er/big.bin", 0o444), ("Deep/empty", 0o000), ("Deep/er", 0o555)] as [(String, mode_t)] {
            #expect(chmod(tree.appending(path: path).path, mode) == 0)
        }
        for path in ["run.sh", "Deep/er/big.bin", "Deep/empty", "Deep/link", "Deep/er", "Deep", "Nothing in here", ""] {
            let old = timespec(tv_sec: 1_700_000_000, tv_nsec: 0)
            #expect(utimensat(AT_FDCWD, tree.appending(path: path).path, [old, old], AT_SYMLINK_NOFOLLOW) == 0)
        }
        return tree
    }

    /// One of the folders can't be changed, and so not emptied either.
    private func clear(_ folder: TemporaryFolder) {
        for path in folder.contents() where path.hasSuffix("/er") { chmod(folder.url.appending(path: path).path, 0o755) }
        folder.cleanUp()
    }

    /// Everything about each item that an archive can have.
    private func details(of root: URL) -> [String: String] {
        var found: [String: String] = [:]
        for path in TemporaryFolder.contents(of: root) + [""] {
            let item = root.appending(path: path).path
            var info = stat()
            guard lstat(item, &info) == 0 else { continue }
            let attributes = MacMetadata.attributes(at: item).filter { $0.name.hasPrefix("app.stow.") }
                .map { "\($0.name)=\(String(decoding: $0.value, as: UTF8.self))" }.sorted()
            let link = (try? FileManager.default.destinationOfSymbolicLink(atPath: item)) ?? ""
            let size = info.st_mode & S_IFMT == S_IFDIR ? 0 : info.st_size
            // "Über uns.txt" has no date of its own here.
            let date = path.hasPrefix("Ü") || path.hasPrefix("U\u{308}") ? 0 : info.st_mtimespec.tv_sec
            found[path.precomposedStringWithCanonicalMapping] = "\(String(info.st_mode, radix: 8)) \(size) \(date) \(link) \(attributes)"
        }
        return found
    }

    @Test(arguments: ways)
    func everythingArrivesAsItWas(moved: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { clear(folder) }
        let source = try tree(in: folder.url), target = folder.url.appending(path: "Kit")
        let wanted = details(of: source)
        #expect(wanted.count == 10)
        try await DropPublication.publish(source, to: target, options: .init(moves: moved))
        #expect(details(of: target) == wanted)
        #expect(try Data(contentsOf: target.appending(path: "Deep/er/big.bin")) == Data(repeating: 7, count: 2_500_000))
        // Nothing is written twice where it can be moved.
        #expect(FileManager.default.fileExists(atPath: source.appending(path: "run.sh").path) == !moved)
    }

    @Test(arguments: ways)
    func aFileByItselfArrivesAsItWas(moved: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { clear(folder) }
        let source = try tree(in: folder.url).appending(path: "run.sh"), target = folder.url.appending(path: "run 2.sh")
        let wanted = details(of: source)
        try await DropPublication.publish(source, to: target, options: .init(moves: moved))
        #expect(details(of: target) == wanted)
    }

    @Test(arguments: ways, ["Kit", "Kit/run.sh"])
    func nothingIsReplaced(moved: Bool, name: String) async throws {
        let folder = try TemporaryFolder()
        defer { clear(folder) }
        let source = try tree(in: folder.url), target = folder.url.appending(path: "Here")
        try Data("mine".utf8).write(to: target)
        await #expect(throws: ExclusivePublication.Failure.self) {
            try await DropPublication.publish(name == "Kit" ? source : source.appending(path: "run.sh"), to: target, options: .init(moves: moved))
        }
        #expect(try String(contentsOf: target, encoding: .utf8) == "mine")
    }

    /// Stopped after each of its items in turn, the last ones in a folder that can't be changed any more.
    @Test(arguments: ways)
    func nothingStaysOfADropThatWasStopped(moved: Bool) async throws {
        for count in 1...10 {
            let folder = try TemporaryFolder()
            defer { clear(folder) }
            let source = try tree(in: folder.url), target = folder.url.appending(path: "Kit"), placed = Counter()
            let options = DropPublication.Options(moves: moved) { _ in if placed.next() == count { throw CancellationError() } }
            await #expect(throws: CancellationError.self) { try await DropPublication.publish(source, to: target, options: options) }
            #expect(!FileManager.default.fileExists(atPath: target.path), "after \(count)")
        }
    }

    /// The folder is in front of everyone while it fills up.
    @Test(arguments: ways)
    func whatSomeoneElsePutThereStays(moved: Bool) async throws {
        let folder = try TemporaryFolder()
        defer { clear(folder) }
        let source = try tree(in: folder.url), target = folder.url.appending(path: "Kit"), placed = Counter()
        let mine = target.appending(path: "mine.txt")
        let options = DropPublication.Options(moves: moved) { _ in
            guard placed.next() == 3 else { return }
            try Data("mine".utf8).write(to: mine)
            throw CancellationError()
        }
        do {
            try await DropPublication.publish(source, to: target, options: options)
            Issue.record("It wasn't stopped")
        } catch ExclusivePublication.Failure.rollbackIncomplete(let paths) { #expect(paths == [target]) }
        #expect(TemporaryFolder.contents(of: target) == ["mine.txt"])
        #expect(try String(contentsOf: mine, encoding: .utf8) == "mine")
    }

    private nonisolated final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }
}
