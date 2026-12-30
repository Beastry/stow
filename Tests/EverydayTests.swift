import AppKit
import Synchronization
import Testing
@testable import Stow

/// Whole everyday tasks, one after the other as people do them (#570), and every byte compared at the end.
/// `scripts/check-release-build.py` does the same with a finished Stow and Finder's way of opening.
@Suite("Everyday tasks", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
@MainActor
struct EverydayTests {
    private static let files: [String: String] = [
        "项目/会议记录.txt": "会议", "项目/图片/第一张.txt": "照片一", "项目/图片/深/更深/最后.txt": "底",
        "项目/Über uns.md": "# hi", "项目/Empty.txt": "", "Read Me.txt": "hello",
    ]

    private func folder(_ name: String, in temp: TemporaryFolder) throws -> URL {
        let url = temp.url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Every file below `folder`, as text, without Stow's own work folders.
    private func contents(of folder: URL) throws -> [String: String] {
        var found: [String: String] = [:]
        for path in TemporaryFolder.contents(of: folder) {
            var isFolder: ObjCBool = false
            let url = folder.appending(path: path)
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            found[path.precomposedStringWithCanonicalMapping] = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        }
        return found
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Never happened: \(what)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func job(_ sources: [URL], named name: String, format: PackFormat, password: String? = nil, level: CompressionLevel = .balanced,
                     in out: URL) -> PackController.Job {
        let report = Compatibility.report(for: PackRequest.collect(sources).files, options: PackOptions())
        return .init(items: report.items, totalBytes: report.totalBytes, attributes: false,
                     request: CreateRequest(operationID: UUID().uuidString, archiveName: name, format: format, level: level, password: password),
                     name: name, destination: out)
    }

    /// Pack, open, look around, preview, close, open again, extract some of it: with a password, the wrong one first.
    @Test(arguments: [PackFormat.zip, .sevenZip], [nil, "pass word 9"])
    func packLookCloseReopenAndExtractSome(format: PackFormat, password: String?) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let sources = try folder("Sources", in: temp), out = try folder("Out", in: temp)
        for (path, text) in Self.files {
            let url = sources.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let packing = PackController()
        var packed: [URL] = []
        packing.start(job([sources.appending(path: "项目"), sources.appending(path: "Read Me.txt")], named: "分享", format: format, password: password, in: out)) {
            packed = (try? $0.get()) ?? []
        }
        try await until("packing has ended") { !packing.isRunning }
        #expect(packing.activity?.phase == .done)
        let url = try #require(packed.first)
        let bytes = try Data(contentsOf: url)

        var asked = 0
        func open() async throws -> BrowserModel {
            let model = BrowserModel(archive: Archive(listing: try await ArchiveEngine.shared.list(url, password: password), url: url))
            model.passwords = PasswordHook { _, _ in
                asked += 1
                return asked % 2 == 1 ? "wrong" : password
            }
            return model
        }
        let first = try await open()
        first.open(try #require(first.archive.entry(at: "项目")))
        #expect(first.folder == "项目" && Set(first.archive.children(of: first.folder).map(\.name)) == ["会议记录.txt", "图片", "Über uns.md", "Empty.txt"])
        let preview = try await first.previewFile(for: try #require(first.archive.entry(at: "项目/会议记录.txt")), in: first.archive)
        #expect(try String(contentsOf: preview, encoding: .utf8) == "会议")
        #expect(asked == (password == nil ? 0 : 2), "The wrong password, then the right one")
        first.isClosed = true

        let second = try await open()
        defer { second.isClosed = true }
        let extracted = try folder("Extracted", in: temp)
        let before = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(before.merging(["StowExtractFolder": extracted.path]) { $1 }, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(before, forName: UserDefaults.argumentDomain) }
        second.run(.extract, on: [try #require(second.archive.entry(at: "项目/图片")), try #require(second.archive.entry(at: "Read Me.txt"))])
        try await until("it's extracted") { second.activity?.phase == .done }
        #expect(try contents(of: extracted) == ["图片/第一张.txt": "照片一", "图片/深/更深/最后.txt": "底", "Read Me.txt": "hello"])
        #expect(try contents(of: sources) == Self.files)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(TemporaryFolder.contents(of: out) == [url.lastPathComponent])
        second.dismissActivity()
    }

    /// Stop, and Pack again as soon as the button is back, while something else is being extracted.
    @Test func stopThenPackAgainBesideAnExtraction() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let sources = try folder("Sources", in: temp), out = try folder("Out", in: temp)
        var random = SystemRandomNumberGenerator()
        let noise = Data((0..<(24 << 17)).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } })
        try noise.write(to: sources.appending(path: "noise.bin"))
        let packing = PackController()
        var ended: [String] = []
        func start(_ name: String) {
            packing.start(job([sources.appending(path: "noise.bin")], named: name, format: .sevenZip, level: .smallest, in: out)) {
                ended.append(name + ((try? $0.get()) == nil ? " stopped" : " done"))
            }
        }
        start("First")
        try await until("the first one is under way") { if case .running(let part) = packing.activity?.phase { part > 0.2 } else { false } }
        packing.cancel()
        // Pack… is disabled for as long.
        try await until("the first one has ended") { !packing.isRunning }
        #expect(ended == ["First stopped"] && packing.activity == nil && TemporaryFolder.contents(of: out).isEmpty)
        start("Second")
        let other = temp.url.appending(path: "Other.zip"), extracted = try folder("Extracted", in: temp)
        try ZipFixture(entries: Self.files.map { .file($0.key, $0.value) }).write(to: other)
        let archive = Archive(listing: try await ArchiveEngine.shared.list(other), url: other)
        let result = try await Extraction.run(archive, selection: nil, to: extracted, options: .init(allFolder: .always)) { _ in }
        #expect(result.isComplete && packing.isRunning)
        #expect(try contents(of: extracted.appending(path: "Other")) == Self.files)
        try await until("the second one has ended") { ended.count == 2 }
        #expect(ended.last == "Second done" && packing.activity?.phase == .done)
        #expect(TemporaryFolder.contents(of: out) == ["Second.7z"])
        #expect(try Data(contentsOf: sources.appending(path: "noise.bin")) == noise)
        packing.dismiss()
    }
}
