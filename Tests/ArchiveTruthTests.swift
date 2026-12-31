import Foundation
import Testing
@testable import Stow

/// What Stow says about an archive has to be true. These archives are made here, so everything about them is
/// known: what's in them, the password, and which byte was changed or where they were cut off. Stow opens, checks and
/// extracts each one, and every answer is compared with that.
///
/// Up to 0.1.27 one wrong password in 256 was called damage: 7-Zip words the same thing differently once in a
/// while, so it takes many archives. CI makes a few. For more: `STOW_TRUTH_ARCHIVES`, and `STOW_TRUTH_SEED` for
/// where to start, at random without it (both passed as `TEST_RUNNER_…`). A failure names its seed. 7-Zip salts what
/// it locks, so a seed doesn't give the same bytes again: the archive is in the log, as Base64 behind "TRUTH-ARCHIVE".
@Suite("What Stow says about archives", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
struct ArchiveTruthTests {
    private static func setting(_ name: String) -> String? { ProcessInfo.processInfo.environment["STOW_TRUTH_\(name)"] }

    @Test(.timeLimit(.minutes(60)))
    func everythingStowSaysIsTrue() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let count = Self.setting("ARCHIVES").flatMap(Int.init) ?? 60
        let first = Self.setting("SEED").flatMap(UInt64.init) ?? .random(in: 1...1_000_000_000)
        let started = ContinuousClock.now
        var untrue: [Statement.Kind: [String]] = [:], made = Tally()
        // Six at a time, each worker taking the next one.
        var next = 0
        func work() async {
            while next < count {
                let seed = first &+ UInt64(next), folder = temporary.url.appending(path: "\(next)", directoryHint: .isDirectory)
                next += 1
                do {
                    let specimen = try await Specimen(seed: seed, in: folder)
                    made.add(specimen)
                    let statements = try await Questioning(specimen: specimen, folder: folder).run()
                    if !statements.isEmpty, let bytes = try? Data(contentsOf: specimen.url) {
                        // In pieces: what comes from Xcode has its long lines broken up.
                        let text = Array(bytes.base64EncodedString()), size = 800
                        for start in stride(from: 0, to: text.count, by: size) {
                            print("TRUTH-ARCHIVE \(seed) \(specimen.url.lastPathComponent) \(start / size) \(String(text[start..<min(start + size, text.count)]))")
                        }
                    }
                    for statement in statements { untrue[statement.kind, default: []].append("\(specimen): \(statement.text)") }
                } catch {
                    untrue[.notAsked, default: []].append("seed \(seed): \(error)")
                }
                try? FileManager.default.removeItem(at: folder)
            }
        }
        let workers = (0..<6).map { _ in Task { await work() } }
        for worker in workers { await worker.value }
        print("TRUTH \(count) archives from seed \(first) in \(Int((ContinuousClock.now - started) / .seconds(1))) s: \(made)")
        for (kind, texts) in untrue.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            for text in texts { print("TRUTH \(kind.rawValue): \(text)") }
            Issue.record("\(kind.rawValue), \(texts.count) times, for instance \(texts[0])")
        }
        #expect(made.archives == count)
    }

    private struct Tally: CustomStringConvertible {
        var archives = 0, locked = 0, changed = 0, cut = 0
        mutating func add(_ specimen: Specimen) {
            archives += 1
            if specimen.password != nil { locked += 1 }
            switch specimen.harm {
            case .none: break
            case .changed: changed += 1
            case .cut: cut += 1
            }
        }
        var description: String { "\(locked) locked, \(changed) damaged, \(cut) cut off" }
    }
}

// MARK: - What's wrong with an answer

private struct Statement {
    enum Kind: String {
        case notAsked = "The archive couldn't be made or asked about"
        case wholeCalledBad = "Nothing is wrong, and Stow says there is"
        case badCalledWhole = "Something is wrong, and Stow says nothing is"
        case wrongFiles = "Stow gives files that aren't the ones in the archive"
        case wrongPasswordCalledDamage = "The password is wrong, and Stow says something else"
        case rightPasswordCalledWrong = "The archive is damaged, and Stow says the password is wrong"
        case passwordForNothing = "Nothing is locked, and Stow asks for a password"
        case wrongNames = "Stow names files as damaged that aren't, or not the ones that are"
        case leftovers = "Stow says it failed, and leaves files behind"
    }
    let kind: Kind
    let text: String
}

// MARK: - An archive everything is known about

private struct Specimen: CustomStringConvertible {
    enum Harm {
        case none
        /// One byte within the files' data. In a ZIP it's known whose, and whether it's in what a locked file starts
        /// with, which is what tells a wrong password.
        case changed(at: Int, file: String?, isPasswordCheck: Bool)
        case cut(at: Int)
    }

    let seed: UInt64
    let name: String
    let files: [String: Data]
    let password: String?
    let locksNames: Bool
    let url: URL
    private(set) var harm = Harm.none

    var isZIP: Bool { url.pathExtension == "zip" }
    var isTarball: Bool { !isZIP && url.pathExtension != "7z" }
    var description: String {
        let harm = switch harm {
        case .none: ""
        case .changed(let at, let file, let isCheck): ", byte \(at) changed" + (file.map { " in \($0)" } ?? "") + (isCheck ? ", where the password is checked" : "")
        case .cut(let at): ", cut off at \(at)"
        }
        return "seed \(seed), \(name)\(harm), \(files.count) files"
    }

    /// Names that 7-Zip's own words could be mistaken for, and some that people use.
    private static let names = ["Read Me.txt", "报告/季度 总结.txt", "Über uns.md", "a/b/c/deep.bin", "photo.jpg", "-dash", "@list", "#0", "#1", "sub/#2",
                                "Wrong password.txt", "Wrong password? : a.txt", "ERROR: Data Error : x", "Headers Error", "Unexpected end of archive",
                                "Missing volume : b.txt", "CRC Failed in encrypted file. Wrong password?", "Enter password", "Is not archive", "No space left on device"]

    init(seed: UInt64, in folder: URL) async throws {
        self.seed = seed
        var random = SplitMix64(seed: seed)
        let tree = folder.appending(path: "Files", directoryHint: .isDirectory)
        var files: [String: Data] = [:]
        for name in Self.names.shuffled(using: &random).prefix(Int.random(in: 1...6, using: &random)) {
            files[name] = Self.contents(&random)
        }
        // There has to be something in it that a password can lock and a changed byte can harm.
        if files.values.allSatisfy(\.isEmpty) { files["kept.txt"] = Data("kept \(seed)".utf8) }
        self.files = files
        for (name, data) in files {
            let url = tree.appending(path: name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        let locking = Int.random(in: 0..<4, using: &random)
        var arguments: [String], label: String
        let ending: String
        switch Int.random(in: 0..<10, using: &random) {
        case 0..<5:
            ending = "7z"
            let method = ["LZMA2", "LZMA", "PPMd", "BZip2", "Deflate", "Copy"].randomElement(using: &random)!, isSolid = Bool.random(using: &random)
            arguments = ["-t7z", "-m0=\(method)", isSolid ? "-ms=on" : "-ms=off"]
            label = "7z \(method)\(isSolid ? " solid" : "")"
            password = locking > 0 ? "right \(seed)" : nil
            locksNames = locking == 3
            if locksNames { arguments.append("-mhe=on"); label += ", names locked" } else if password != nil { label += ", locked" }
        case 5..<9:
            ending = "zip"
            let method = ["Deflate", "Copy", "LZMA", "BZip2", "PPMd"].randomElement(using: &random)!
            arguments = ["-tzip", "-mm=\(method)"]
            label = "zip \(method)"
            password = locking > 0 ? "right \(seed)" : nil
            locksNames = false
            if password != nil {
                let lock = ["AES256", "AES128", "ZipCrypto"].randomElement(using: &random)!
                arguments.append("-mem=\(lock)")
                label += ", \(lock)"
            }
        default:
            ending = ["tar.gz", "tar.xz", "tar.bz2"].randomElement(using: &random)!
            arguments = ["-ttar"]
            label = ending
            password = nil
            locksNames = false
        }
        name = label
        url = folder.appending(path: "Archive.\(ending)")
        let tar = folder.appending(path: "Archive.tar"), made = isTarballEnding(ending) ? tar : url
        if let password { arguments.append("-p\(password)") }
        // `--` and `-scsUTF-8 @list` aren't needed: 7-Zip is given the folder, and finds the names itself.
        try await Self.sevenZip(["a", "-mmt=1"] + arguments + [made.path, "."], in: tree)
        if made == tar {
            let type = ["tar.gz": "gzip", "tar.xz": "xz", "tar.bz2": "bzip2"][ending]!
            try await Self.sevenZip(["a", "-mmt=1", "-t\(type)", url.path, tar.path], in: folder)
        }

        // A third as they are, a third with one byte changed, a third cut off.
        var bytes = try Data(contentsOf: url)
        switch Int.random(in: 0..<3, using: &random) {
        case 1:
            if ending == "zip" {
                // Nothing is lost in an empty file, though a locked one has some bytes.
                let places = try Self.places(in: bytes).filter { files[$0.name]?.isEmpty == false }
                let place = places.randomElement(using: &random)!, at = Int.random(in: place.range, using: &random)
                let lock = password == nil ? 0 : name.contains("AES256") ? 18 : name.contains("AES128") ? 10 : 12
                harm = .changed(at: at, file: place.name, isPasswordCheck: at < place.range.lowerBound + lock)
                bytes[at] ^= UInt8.random(in: 1...255, using: &random)
            } else {
                // A 7z's data comes after its first 32 bytes. What describes the files is behind it.
                let end = ending == "7z" ? 32 + Self.packedSize(bytes) : bytes.count
                let at = Int.random(in: (ending == "7z" ? 32 : 0)..<end, using: &random)
                harm = .changed(at: at, file: nil, isPasswordCheck: false)
                bytes[at] ^= UInt8.random(in: 1...255, using: &random)
            }
            try bytes.write(to: url)
        case 2:
            let at = Int.random(in: 1..<bytes.count, using: &random)
            harm = .cut(at: at)
            try bytes.prefix(at).write(to: url)
        default: break
        }
    }

    private static func contents(_ random: inout SplitMix64) -> Data {
        switch Int.random(in: 0..<8, using: &random) {
        case 0: Data()
        case 1..<4: Data("line \(random.next())\n".utf8)
        case 4..<6: Data((0..<Int.random(in: 100...30_000, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) })
        default: Data((0..<Int.random(in: 50...3_000, using: &random)).map { "line \($0) \(random.next() % 9)\n" }.joined().utf8)
        }
    }

    static func sevenZip(_ arguments: [String], in folder: URL) async throws {
        let process = Process()
        process.executableURL = try #require(SevenZip.bundled()).executable
        process.arguments = arguments + ["-y"]
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        try #require(status == 0, "7zz \(arguments.joined(separator: " "))")
    }

    private static func number(_ data: Data, _ at: Int, _ size: Int) -> Int {
        data[at..<at + size].reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    /// Where the packed files end, with what describes them if that's packed too: "Next header offset" in 7zFormat.txt.
    private static func packedSize(_ data: Data) -> Int { number(data, 12, 8) }

    /// Where each file's packed data is in a small ZIP.
    static func places(in data: Data) throws -> [(name: String, range: Range<Int>)] {
        let end = try #require(data.lastRange(of: Data([0x50, 0x4B, 5, 6]))).lowerBound
        var at = number(data, end + 16, 4)
        return try (0..<number(data, end + 10, 2)).map { _ in
            try #require(number(data, at, 4) == 0x0201_4B50)
            let packed = number(data, at + 20, 4), length = number(data, at + 28, 2), header = number(data, at + 42, 4)
            let name = String(decoding: data[at + 46..<at + 46 + length], as: UTF8.self)
            let start = header + 30 + number(data, header + 26, 2) + number(data, header + 28, 2)
            at += 46 + length + number(data, at + 30, 2) + number(data, at + 32, 2)
            return (name, start..<start + packed)
        }
    }
}

private func isTarballEnding(_ ending: String) -> Bool { ending.hasPrefix("tar") }

// MARK: - Asking Stow

private struct Questioning {
    let specimen: Specimen
    let folder: URL

    private enum Answer {
        /// All of it, Stow says, and what came out.
        case complete([String: Data])
        case incomplete([String: Data])
        case failed(EngineError)
        var error: EngineError? { if case .failed(let error) = self { error } else { nil } }
    }

    func run() async throws -> [Statement] {
        var statements: [Statement] = []
        func say(_ kind: Statement.Kind, _ text: String) { statements.append(Statement(kind: kind, text: text)) }

        // Asked with the right password first.
        let check = await verify(specimen.password), all = await extract(specimen.password, &statements)
        if case .complete(let files) = all, files != specimen.files { say(.wrongFiles, "Extract All: \(difference(files))") }
        if check.error == nil, all.error != nil || check.report?.coverage == .all && same(all) == false {
            say(.badCalledWhole, "the check passed, and Extract All: \(text(all))")
        }
        if specimen.password == nil {
            for (what, error) in [("check", check.error), ("Extract All", all.error)] where [.wrongPassword, .passwordRequired, .severalPasswords].contains(error?.failure) {
                say(.passwordForNothing, "\(what): \(error!.failure)")
            }
        }

        switch specimen.harm {
        case .none:
            if let error = check.error { say(.wholeCalledBad, "check: \(error.failure) \(error.message)") }
            if let error = all.error { say(.wholeCalledBad, "Extract All: \(error.failure) \(error.message)") }
            if case .incomplete = all { say(.wholeCalledBad, "Extract All wasn't complete") }
        case .changed(_, let file, let isPasswordCheck):
            if !specimen.isTarball { try await compareNames(check.error, all, file, isPasswordCheck, &statements) }
        case .cut:
            if check.error == nil { say(.badCalledWhole, "the check passed") }
            if case .complete = all { say(.badCalledWhole, "Extract All was complete") }
            // It's cut off whatever the password is.
            for (what, error) in [("check", check.error), ("Extract All", all.error)] where specimen.password != nil && [.wrongPassword, .severalPasswords].contains(error?.failure) {
                say(.rightPasswordCalledWrong, "\(what): \(error!.failure)")
            }
            if specimen.isZIP { await recover(&statements) }
        }

        // What describes a 7z's files can be what's broken. Then it doesn't open with any password.
        guard specimen.password != nil, (try? await open(specimen.password)) != nil else { return statements }
        // Then without one, and with others. Some fit by chance where a lock only checks a byte or two.
        var others: [String?] = [nil]
        if case .cut = specimen.harm {} else { others += (0..<4).map { "wrong \(specimen.seed) \($0)" } }
        for other in others {
            let expected: Set<EngineFailure> = other == nil ? [.passwordRequired] : [.wrongPassword]
            if case .cut = specimen.harm { continue }
            let answers = [("check", await verify(other).error), ("Extract All", await extract(other, &statements).error)]
            for (what, error) in answers where error.map({ !expected.contains($0.failure) }) ?? true {
                say(.wrongPasswordCalledDamage, "\(what) with \(other.map { "“\($0)”" } ?? "no password"): " + (error.map { "\($0.failure) \($0.message)" } ?? "nothing wrong"))
            }
        }
        return statements
    }

    /// One byte changed: what the check names as damaged is what doesn't come out, file by file.
    private func compareNames(_ error: EngineError?, _ all: Answer, _ file: String?, _ isPasswordCheck: Bool, _ statements: inout [Statement]) async throws {
        var bad: Set<String> = [], proven = specimen.locksNames
        guard let archive = try? await open(specimen.password) else {
            // The changed byte was in what describes a 7z's files. That it was damaged is all there is to say, or
            // that the password may be wrong: a locked 7z can't tell.
            guard let error, error.failure == .failed || error.failure == .notAnArchive || specimen.locksNames && error.failure == .wrongPassword else {
                return statements.append(Statement(kind: .badCalledWhole, text: "it doesn't open, and the check says \(error.map { "\($0.failure)" } ?? "nothing")"))
            }
            return
        }
        for (name, contents) in specimen.files where !contents.isEmpty {
            let answer = await extract(specimen.password, only: name, from: archive, &statements)
            if case .complete(let files) = answer, files == [(name as NSString).lastPathComponent: contents] { proven = true } else {
                bad.insert(name)
                if case .complete = answer { statements.append(Statement(kind: .wrongFiles, text: "\(name) on its own")) }
            }
        }
        if let file, !bad.isSubset(of: [file]) { statements.append(Statement(kind: .wholeCalledBad, text: "only \(file) was harmed, and these don't come out: \(bad.sorted())")) }
        guard !bad.isEmpty else {
            // The changed byte didn't matter: the last bits of a compressed file, say.
            if let error { statements.append(Statement(kind: .wholeCalledBad, text: "every file comes out, and the check says \(error.failure) \(error.message)")) }
            return
        }
        guard let error else { return statements.append(Statement(kind: .badCalledWhole, text: "the check passed, and these don't come out: \(bad.sorted())")) }
        // Where the password is checked, a changed byte looks like a wrong one, or like a file with another password.
        if isPasswordCheck { return }
        // The same goes for a lock that has no check of its own, unless something else shows that the password is right.
        let isUnclear = specimen.password != nil && !proven && !specimen.name.contains("AES")
        for (what, error) in [("check", error), ("Extract All", all.error)] {
            if let error, [.wrongPassword, .severalPasswords, .passwordRequired].contains(error.failure), !isUnclear, specimen.password != nil {
                statements.append(Statement(kind: .rightPasswordCalledWrong, text: "\(what): \(error.failure), \(bad.count) of \(specimen.files.count) files don't come out"))
            }
        }
        // 7-Zip gives a block's number like a file's name, and some files here are called that. Without a lock there's no
        // telling which it is, and if it's a block, whether its files are all right.
        let named = Set(error.damage?.names ?? []), hasNumber = specimen.files.keys.contains(where: SevenZip.TestProblems.mayBeBlock)
        if error.failure == .failed, named != bad, !(specimen.password == nil && hasNumber), !(named.isEmpty && !error.message.contains(" : ")) {
            statements.append(Statement(kind: .wrongNames, text: "\(bad.sorted()) don't come out, and the check says \(error.damage?.names.sorted() ?? []) \(error.message)"))
        }
    }

    /// What Stow can still get out of a ZIP that was cut off. Files may be missing, never wrong, and it says so.
    private func recover(_ statements: inout [Statement]) async {
        guard let archive = try? await open(specimen.password, recovering: true) else { return }
        let answer = await extract(specimen.password, from: archive, &statements)
        switch answer {
        case .complete: statements.append(Statement(kind: .badCalledWhole, text: "opened what was left, and Extract All was complete"))
        case .incomplete(let files):
            let wrong = files.filter { specimen.files[$0.key] != $0.value }.keys.sorted()
            if !wrong.isEmpty { statements.append(Statement(kind: .wrongFiles, text: "opened what was left: \(wrong)")) }
        case .failed: break
        }
    }

    private func verify(_ password: String?) async -> (error: EngineError?, report: IntegrityReport?) {
        do { return (nil, try await ArchiveEngine.shared.verify(specimen.url, password: password)) } catch { return (error, nil) }
    }

    private func open(_ password: String?, recovering: Bool = false) async throws -> Archive {
        var archive = Archive(listing: try await ArchiveEngine.shared.list(specimen.url, password: password, recovering: recovering), url: specimen.url)
        archive.source?.password = password
        return archive
    }

    /// Everything, or one file on its own.
    private func extract(_ password: String?, only name: String? = nil, from archive: Archive? = nil, _ statements: inout [Statement]) async -> Answer {
        let out = folder.appending(path: "Out", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: out)
        defer { try? FileManager.default.removeItem(at: out) }
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            var options = Extraction.Options()
            options.allFolder = .always
            options.skipSystemFiles = false
            let archive = if let archive { archive } else { try await open(password) }
            let selection = try name.map { [try #require(archive.entry(at: $0))] }
            let result = try await Extraction.run(archive, selection: selection, to: out, options: options) { _ in }
            let root = name == nil ? try #require(result.placed.first) : out
            var files: [String: Data] = [:]
            for path in TemporaryFolder.contents(of: root) {
                let url = root.appending(path: path)
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { files[path] = try Data(contentsOf: url) }
            }
            return result.isComplete ? .complete(files) : .incomplete(files)
        } catch {
            let left = TemporaryFolder.contents(of: out)
            if !left.isEmpty { statements.append(Statement(kind: .leftovers, text: "\(left)")) }
            return .failed(EngineError(error))
        }
    }

    private func same(_ answer: Answer) -> Bool {
        if case .complete(let files) = answer { files == specimen.files } else { false }
    }

    private func text(_ answer: Answer) -> String {
        switch answer {
        case .complete(let files): files == specimen.files ? "every file" : difference(files)
        case .incomplete(let files): "not complete, \(difference(files))"
        case .failed(let error): "\(error.failure) \(error.message)"
        }
    }

    private func difference(_ files: [String: Data]) -> String {
        let names = Set(files.keys).union(specimen.files.keys).filter { files[$0] != specimen.files[$0] }
        return names.isEmpty ? "the same files" : "\(names.sorted()) aren't the same"
    }
}

// MARK: - What it found

/// One test for each fault that `ArchiveTruthTests` found, all of them in releases up to 0.1.27.
@Suite("Answers that weren't true", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
struct UntrueAnswerTests {
    /// `Files` with a noisy "a.bin", in which one byte is changed, and two short files behind it.
    private func damaged(_ name: String, _ arguments: [String], in folder: URL) async throws -> URL {
        let tree = folder.appending(path: "Files", directoryHint: .isDirectory), url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        var random = SplitMix64(seed: 7)
        try Data((0..<20_000).map { _ in UInt8.random(in: 0...255, using: &random) }).write(to: tree.appending(path: "a.bin"))
        try Data("second\n".utf8).write(to: tree.appending(path: "b.txt"))
        try Data("third\n".utf8).write(to: tree.appending(path: "c.txt"))
        try await Specimen.sevenZip(["a", "-mmt=1"] + arguments + [url.path, "a.bin", "b.txt", "c.txt"], in: tree)
        var bytes = try Data(contentsOf: url)
        bytes[9_000] ^= 0x55
        try bytes.write(to: url)
        return url
    }

    private func extract(_ url: URL, password: String? = nil, only name: String? = nil, to folder: URL) async throws -> Extraction.Result {
        var archive = Archive(listing: try await ArchiveEngine.shared.list(url, password: password), url: url)
        archive.source?.password = password
        let out = folder.appending(path: "Out \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return try await Extraction.run(archive, selection: try name.map { [try #require(archive.entry(at: $0))] }, to: out) { _ in }
    }

    /// The last of the names came after the reply. "Stow's archive engine stopped unexpectedly", said Stow.
    @Test func namesThatComeAfterTheReplyAreWaitedFor() async throws {
        let sent = SentEntries(), entries = ["a", "b", "c"].map { ListedEntry(path: $0, isFolder: false, size: 1) }
        sent.add([entries[0]])
        let late = Task {
            try await Task.sleep(for: .milliseconds(30))
            sent.add([entries[1]])
            try await Task.sleep(for: .milliseconds(30))
            sent.add([entries[2]])
        }
        let all = try await sent.all(3).joinedOnce()
        #expect(all.map(\.path) == ["a", "b", "c"])
        try await late.value
        // An engine that did stop sends no more.
        await expectEngineFailure(.connectionLost) { try await sent.all(4, patience: .milliseconds(30)) }
        let waiting = Task { try await sent.all(4) }
        waiting.cancel()
        await expectEngineFailure(.cancelled) { try await waiting.value }
    }

    /// Stow asked for the password again and again, and forgot the saved one.
    @Test(arguments: [("a.7z", ["-t7z", "-ms=off"]), ("solid.7z", ["-t7z", "-ms=on", "-mhe=on"]), ("aes.zip", ["-tzip", "-mem=AES256"]), ("old.zip", ["-tzip", "-mem=ZipCrypto"])])
    func aDamagedArchiveIsNotCalledAWrongPassword(name: String, arguments: [String]) async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let url = try await damaged(name, arguments + ["-pright"], in: temporary.url)
        for file in [nil, "a.bin"] {
            let error = await expectEngineFailure(.failed) { try await extract(url, password: "right", only: file, to: temporary.url) }
            #expect(error?.message.hasSuffix(" : a.bin") == true, "\(error?.message ?? "nothing")")
            if name != "solid.7z" {
                await expectEngineFailure(.wrongPassword) { try await extract(url, password: "wrong", only: file, to: temporary.url) }
            }
        }
    }

    /// 7-Zip calls a damaged block "#0", with BZip2 always. An empty file of that name, which no lock is on, was said to be damaged.
    @Test func anEmptyFileIsNotTakenForABlock() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let url = try await damaged("named.7z", ["-t7z", "-ms=off", "-m0=BZip2", "-pright"], in: temporary.url)
        let tree = temporary.url.appending(path: "Files")
        try Data().write(to: tree.appending(path: "#0"))
        try await Specimen.sevenZip(["a", "-pright", url.path, "#0"], in: tree)
        let error = await expectEngineFailure(.failed) { try await ArchiveEngine.shared.verify(url, password: "right") }
        #expect(error?.damage?.names == ["a.bin"], "\(error?.damage?.names ?? [])")
    }

    /// 7-Zip complains of the damaged file when it only reads past it. Stow gave out none of the others.
    @Test(arguments: [nil, "right"]) func wholeFilesComeOutOfADamagedSolidArchive(password: String?) async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let url = try await damaged("solid.7z", ["-t7z", "-ms=on"] + (password.map { ["-p" + $0] } ?? ["-m0=LZMA2"]), in: temporary.url)
        guard password == nil else {
            // One changed byte of what's encrypted spoils the block from there on.
            await expectEngineFailure(.failed) { try await extract(url, password: password, to: temporary.url) }
            return
        }
        for (name, text) in [("b.txt", "second\n"), ("c.txt", "third\n")] {
            let result = try await extract(url, only: name, to: temporary.url)
            #expect(result.isComplete)
            #expect(try String(contentsOf: try #require(result.placed.first), encoding: .utf8) == text)
        }
        await expectEngineFailure(.failed) { try await extract(url, only: "a.bin", to: temporary.url) }
        await expectEngineFailure(.failed) { try await extract(url, to: temporary.url) }
    }

    @Test(arguments: ["AES256", "ZipCrypto"]) func aZIPThatIsCutOffIsNotCalledAWrongPassword(lock: String) async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let url = try await damaged("cut.zip", ["-tzip", "-mem=\(lock)", "-pright"], in: temporary.url)
        try Data(contentsOf: url).prefix(9_500).write(to: url)
        await expectEngineFailure(.failed) { try await ArchiveEngine.shared.verify(url, password: "right") }
    }

    /// With the password "no292" its LZMA data starts with a method 7-Zip doesn't know. "It's packed in a way Stow can't read."
    @Test func aWrongPasswordIsNotCalledAnUnsupportedMethod() async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let url = temporary.url.appending(path: "b.zip")
        try #require(Data(base64Encoded: """
        UEsDBD8AAwAOAB0AnV12BaSIHQEAAEQEAAAFAAAAYi50eHQVJQ1vrxfl+stJ4nVFaKYp6mkYXsILM6BNLn0RYY14texmDXVOnCf/Yiz9a252ql\
        tpI+xZGqPdwy3Um4faZuzaRHBuUQC8zwD4y8gUtdWI3ob7635zyDBRMhAcw4XXvQ4yvOsPPtVr8Sh6FvUpDWglRGZuCEJk+/mllMs+9dSm96OP\
        z2nvFsrT8XCFDZixleMKCp1d2OOLbW73dweItq5L9n764hJazCSMhk2JV6GIMwiKrbZYe3wQ1PZ0Fw9LoR11uZDTAf+LWOSfSa0Fvt1s1kVVLk\
        f2auGDRe4blex1MiA1QMwrF+5sPqS3hbz297nmX4hPXF0TDSZ1FqzcJPmeKIKRe+OmWu0NXcErRI2VjFQP7gepUcmv604B0adQSwECPwM/AAMA\
        DgAdAJ1ddgWkiB0BAABEBAAABQAkAAAAAAAAACCApIEAAAAAYi50eHQKACAAAAAAAAEAGAC4Tjy8apfdAQAAAAAAAAAAAAAAAAAAAABQSwUGAA\
        AAAAEAAQBXAAAAQAEAAAAA
        """)).write(to: url)
        try await ArchiveEngine.shared.verify(url, password: "right")
        await expectEngineFailure(.wrongPassword) { try await ArchiveEngine.shared.verify(url, password: "no292") }
        await expectEngineFailure(.wrongPassword) { try await extract(url, password: "no292", to: temporary.url) }
        #expect(try await extract(url, password: "right", to: temporary.url).isComplete)
    }

    /// "a.txt" and "b.txt" as a ZIP. A byte is changed in "a.txt", where LZMA and PPMd say how they're packed.
    private func damagedStart(_ method: String, lock: String?, names: [String], in folder: URL) async throws -> URL {
        let tree = folder.appending(path: "Files", directoryHint: .isDirectory), url = folder.appending(path: "\(names.count).zip")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        for name in names { try Data((0..<400).map { "\(name) \($0)\n" }.joined().utf8).write(to: tree.appending(path: name)) }
        try await Specimen.sevenZip(["a", "-tzip", "-mm=\(method)"] + (lock.map { ["-mem=\($0)", "-pright"] } ?? []) + [url.path] + names, in: tree)
        var bytes = try Data(contentsOf: url)
        let start = try #require(try Specimen.places(in: bytes).first { $0.name == "a.txt" }).range.lowerBound
        bytes[start + ["AES256": 18, "AES128": 10, "ZipCrypto": 12][lock ?? "", default: 0] + (method == "LZMA" ? 2 : 1)] ^= 0x20
        try bytes.write(to: url)
        // This is what it's about.
        let said = try await #require(SevenZip.bundled()).run(["t", url.path], password: lock.map { _ in "right" }).errors
        try #require(said.contains("ERROR: Unsupported Method : a.txt\n"), "\(said)")
        return url
    }

    /// Stow said that they're packed in a way it can't read, and to look for another app.
    @Test(arguments: ["LZMA", "PPMd"], [nil, "AES256", "AES128", "ZipCrypto"])
    func aDamagedStartIsNotCalledAnUnsupportedMethod(method: String, lock: String?) async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let password = lock.map { _ in "right" }
        let url = try await damagedStart(method, lock: lock, names: ["a.txt", "b.txt"], in: temporary.url)
        let check = try #require(await expectEngineFailure(.failed) { try await ArchiveEngine.shared.verify(url, password: password) })
        #expect(check.damage?.names == ["a.txt"] && Failure(check, .verify, name: "2.zip").code.description == "VER-120", "\(check)")
        for file in [nil, "a.txt"] {
            let error = try #require(await expectEngineFailure(.failed) { try await extract(url, password: password, only: file, to: temporary.url) })
            #expect(error.message == "Data Error : a.txt" && Failure(error, .extract, name: "2.zip").code.description == "EXT-120", "\(error)")
        }
        #expect(try await extract(url, password: password, only: "b.txt", to: temporary.url).isComplete)

        // On its own nothing else shows that the password is right. Only AES refuses a wrong one.
        let alone = try await damagedStart(method, lock: lock, names: ["a.txt"], in: temporary.url)
        let expected = lock == "ZipCrypto" ? EngineFailure.wrongPassword : .failed
        let single = await expectEngineFailure(expected) { try await ArchiveEngine.shared.verify(alone, password: password) }
        #expect(single?.damage?.names == (lock == "ZipCrypto" ? nil : ["a.txt"]))
        await expectEngineFailure(expected) { try await extract(alone, password: password, to: temporary.url) }
        if lock?.hasPrefix("AES") == true {
            await expectEngineFailure(.wrongPassword) { try await ArchiveEngine.shared.verify(alone, password: "wrong") }
            await expectEngineFailure(.wrongPassword) { try await extract(alone, password: "wrong", to: temporary.url) }
        }
    }

    /// Method 77 is nobody's. The file is all right for all Stow knows, locked or not.
    @Test(arguments: [nil, "AES256", "ZipCrypto"]) func anUnknownMethodIsNotCalledDamage(lock: String?) async throws {
        let temporary = try TemporaryFolder()
        defer { temporary.cleanUp() }
        let tree = temporary.url.appending(path: "Files"), url = temporary.url.appending(path: "odd.zip"), password = lock.map { _ in "right" }
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt"] { try Data(repeating: 65, count: 900).write(to: tree.appending(path: name)) }
        try await Specimen.sevenZip(["a", "-tzip", "-mm=LZMA"] + (lock.map { ["-mem=\($0)", "-pright"] } ?? []) + [url.path, "a.txt", "b.txt"], in: tree)
        var bytes = try Data(contentsOf: url)
        // Of the first file, in front of it and in the list. With AES the method is in an extra field instead.
        for (signature, offset) in [([0x50, 0x4B, 3, 4], 8), ([0x50, 0x4B, 1, 2], 10)] as [([UInt8], Int)] {
            let header = try #require(bytes.range(of: Data(signature))).lowerBound
            let extra = lock == "AES256" ? try #require(bytes.range(of: Data([0x01, 0x99, 7, 0]), in: header..<bytes.count)).lowerBound + 9 : nil
            bytes[extra ?? header + offset] = 77
        }
        try bytes.write(to: url)
        let check = try #require(await expectEngineFailure(.failed) { try await ArchiveEngine.shared.verify(url, password: password) })
        #expect(check.damage == nil && Failure(check, .verify, name: "odd.zip").code.description == "VER-104", "\(check)")
        for file in [nil, "a.txt"] {
            let error = try #require(await expectEngineFailure(.failed) { try await extract(url, password: password, only: file, to: temporary.url) })
            #expect(Failure(error, .extract, name: "odd.zip").code.description == "EXT-104", "\(error)")
        }
        #expect(try await extract(url, password: password, only: "b.txt", to: temporary.url).isComplete)
    }

    /// As 7-Zip lists them. It has no way to read the others, or a file that's all right can look the same.
    @Test(arguments: [("LZMA", true), ("LZMA:eos", true), ("PPMd", true), ("AES-256 LZMA:eos", true), ("ZipCrypto PPMd", true), ("pkAES-256 LZMA", true),
                      ("77", false), ("AES-256 77", false), ("Deflate", false), ("zstd", false), ("AES-64 LZMA", false), ("Blowfish LZMA", false),
                      ("3DES-168 PPMd", false), ("pkAES-256-Cert LZMA", false), ("StrongCrypto:26370 LZMA", false), ("LZMA2:12", false), ("", false)])
    func onlyMethodsThatSayHowTheyArePackedCanLookUnsupported(method: String, can: Bool) {
        #expect(SevenZip.canLookUnsupported(method) == can)
    }

    @Test func unsupportedMethodsAreSortedByWhatIsListed() throws {
        func entry(_ path: String, _ method: String) throws -> SevenZip.ChecksumEntry {
            try #require(SevenZip.ChecksumEntry(["Path": path, "Size": "9", "Method": method, "Encrypted": method.contains(" ") ? "+" : "-"]))
        }
        let entries = try [entry("plain", "LZMA:eos"), entry("#1", "PPMd"), entry("locked", "AES-256 LZMA:eos"), entry("odd", "77"), entry("odd lock", "Blowfish LZMA"),
                           entry("twice", "LZMA"), entry("twice", "77")]
        let said = ["plain", "#1", "locked", "odd", "odd lock", "twice"].map { "ERROR: Unsupported Method : \($0)" }.joined(separator: "\n")
        var problems = SevenZip.TestProblems(said)
        problems.correct(by: entries, isZIP: true)
        #expect(problems.damaged == ["plain", "#1"] && problems.unclear == ["locked"] && problems.isCorrected)
        #expect(problems.unsupported == ["odd", "odd lock", "twice"] && problems.reason == "Data Error")
        // A 7z says how files are packed where a checksum covers it.
        problems = SevenZip.TestProblems(said)
        problems.correct(by: entries, isZIP: false)
        #expect(problems.damaged.isEmpty && problems.unclear.isEmpty && problems.unsupported.count == 6 && !problems.isCorrected)
    }

    /// What a file is called says nothing about the archive.
    @Test(arguments: [("ERROR: Data Error : Wrong password.txt", EngineFailure.failed), ("ERROR: Data Error : Headers Error", .failed),
                      ("ERROR: Unsupported Method : Data Error", .failed), ("ERROR: Data Error : \u{301}Wrong password", .failed), ("ERROR: Wrong password : Headers Error", .wrongPassword),
                      ("ERROR: /tmp/Wrong password.zip\n/tmp/Wrong password.zip\nOpen ERROR: Cannot open the file as [zip] archive", .notAnArchive),
                      ("ERROR: /tmp/a : b.7z : Cannot open encrypted archive. Wrong password?", .wrongPassword),
                      ("ERROR: /tmp/a.7z\nCannot open encrypted archive. Wrong password?", .wrongPassword),
                      ("ERRORS:\nUnexpected end of archive\nERROR: CRC Failed in encrypted file. Wrong password? : a", .failed)])
    func namesAreNotTakenForWords(errors: String, failure: EngineFailure) {
        let error = expectEngineFailure(failure) { try SevenZip.check(SevenZip.RunResult(status: 2, output: "", errors: errors)) }
        if errors.contains("Unsupported") { #expect(error?.message.contains("Unsupported Method") == true) }
    }

    @Test func namesInAListingAreNotTakenForWords() {
        let listing = "Listing archive: /tmp/Wrong password.zip\n\n--\nPath = /tmp/Wrong password.zip\nType = zip\nERRORS:\nUnexpected end of archive\nComment = \n{\nEnter password\n}\n\n----------\nPath = Wrong password?\nSize = 1\n"
        let result = SevenZip.RunResult(status: 2, output: listing, errors: "")
        #expect(SevenZip.ownWords(result) == "--\nType = zip\nERRORS:\nUnexpected end of archive")
        #expect(SevenZip.ownWords(.init(status: 2, output: " 12% 3 - Wrong password.txt\u{8}\u{8}  99% - Is not archive", errors: "")) == "")
        expectEngineFailure(.failed) { try SevenZip.check(result) }
        let accent = SevenZip.RunResult(status: 2, output: "", errors: "/\u{301}a/Wrong password.zip\nERROR: /\u{301}a/Is not archive.7z : Headers Error\nERROR: Data Error : \u{301}x")
        #expect(SevenZip.ownWords(accent) == "Headers Error\nData Error")
    }
}
