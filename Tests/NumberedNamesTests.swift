import Foundation
import Testing
@testable import Stow

/// What an item is called when its name is taken. Everything that adds, packs, extracts, collects or saves
/// one goes by the same rule, `PathParts.numbered`.
@Suite("Numbered names")
@MainActor
struct NumberedNamesTests {
    nonisolated enum Kind: Sendable { case file, folder, link }

    nonisolated struct Item: Sendable, CustomTestStringConvertible {
        let name: String, kind: Kind, second: String
        var testDescription: String { "\(kind) \(name)" }
    }

    /// The second of two with one name.
    nonisolated static let items: [Item] = [
        .init(name: "Report.pdf", kind: .file, second: "Report 2.pdf"),
        .init(name: "logs.tar.gz", kind: .file, second: "logs.tar 2.gz"),
        .init(name: "README", kind: .file, second: "README 2"),
        .init(name: ".hidden", kind: .file, second: ".hidden 2"),
        .init(name: ".env.local", kind: .file, second: ".env 2.local"),
        .init(name: "Photos", kind: .folder, second: "Photos 2"),
        .init(name: "v1.2", kind: .folder, second: "v1.2 2"),
        .init(name: ".config.d", kind: .folder, second: ".config.d 2"),
        // A folder to the disk, a file to people.
        .init(name: "Tool.app", kind: .folder, second: "Tool 2.app"),
        // The link is the item, not the folder it leads to.
        .init(name: "Current.d", kind: .link, second: "Current 2.d"),
    ]

    private func make(_ item: Item, in folder: URL) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: item.name)
        switch item.kind {
        case .file: try Data(folder.lastPathComponent.utf8).write(to: url)
        case .folder:
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
            try Data(folder.lastPathComponent.utf8).write(to: url.appending(path: "inside.txt"))
        case .link: try manager.createSymbolicLink(at: url, withDestinationURL: URL(filePath: "/usr/lib"))
        }
        return url
    }

    /// Two of them in folders of their own, without the hint in the URL that a panel's choice has.
    private func pair(_ item: Item, in folder: URL) throws -> [URL] {
        try ["one", "two"].map { try make(item, in: folder.appending(path: $0)) }
    }

    private func names(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }

    @Test(arguments: items) func packing(_ item: Item) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let pair = try pair(item, in: folder.url)
        #expect(PackRequest.collect(pair).roots == [item.name, item.second])

        func roots(_ draft: ArchiveDraft) -> Set<String> { Set(draft.files.compactMap { PathParts.first(of: $0.path).map(String.init) }) }
        let together = ArchiveDraft()
        defer { together.close() }
        await together.add(pair)
        #expect(roots(together) == [item.name, item.second])
        let apart = ArchiveDraft()
        defer { apart.close() }
        for url in pair { await apart.add([url]) }
        #expect(roots(apart) == [item.name, item.second])
    }

    /// A name typed in the Pack window that another item in the folder has.
    @Test(arguments: items) func renamingInThePackWindow(_ item: Item) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let project = folder.url.appending(path: "Project")
        _ = try make(item, in: project)
        _ = try make(.init(name: "zz-other", kind: item.kind, second: ""), in: project)
        // A package is one by its name, so the renamed folder is numbered as the folder it is.
        let expected = item.name == "Tool.app" ? "Tool.app 2" : item.second
        var options = PackOptions()
        options.audience = .mac // The others' archives go without links.
        let report = Compatibility.report(for: PackRequest.collect([project]).files, options: options,
                                          overrides: ["Project/zz-other": item.name])
        #expect(report.items.map(\.path).contains("Project/" + expected))
    }

    @Test(arguments: items) func addingToAnArchive(_ item: Item) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let url = try make(item, in: folder.url.appending(path: "one"))
        let base = ArchiveListing(type: "zip", entries: [ListedEntry(path: item.name, isFolder: false, size: 1)])
        let session = EditSession(base: base, url: nil, name: "Test.zip")
        #expect(session.importConflicts([url], into: "").keptNames == [item.second])
        #expect(session.add([url], into: ""))
        #expect(session.pending.entries.map(\.path).contains(item.second))
    }

    /// A file saved beside the one it was opened from: only files are.
    @Test(arguments: items.filter { $0.kind == .file }) func savingBesideAnEntry(_ item: Item) {
        let base = ArchiveListing(type: "zip", entries: [ListedEntry(path: item.name, isFolder: false, size: 1)])
        #expect(EditSession(base: base, url: nil, name: "Test.zip").nameBeside(item.name, in: "") == item.second)
    }

    @Test(arguments: items) func collectingAndSavingFromTheTray(_ item: Item) throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let made = try TrayCollection.copy(try pair(item, in: folder.url), named: "All", into: folder.url)
        #expect(try names(in: made) == [item.name, item.second])

        guard item.kind != .link else { return } // Never one of the Tray's own results.
        let owned = folder.url.appending(path: "Owned"), target = folder.url.appending(path: "Target")
        let result = try make(item, in: owned)
        _ = try make(item, in: target)
        #expect(try TrayExport.copy(result, into: target, ownedRoot: owned).lastPathComponent == item.second)
    }

    @Test(arguments: items) func extracting(_ item: Item) async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let staged = try make(item, in: folder.url.appending(path: "staged"))
        let target = folder.url.appending(path: "Target")
        _ = try make(item, in: target)
        let result = try await Placement.place([(staged, item.name)], in: target)
        #expect(result.placed.map(\.lastPathComponent) == [item.second])
        #expect(try names(in: target) == [item.name, item.second])
    }

    /// "Collect them in a new folder" always makes a folder.
    @Test func aBatchsFolder() throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let made = try ["Results", "Results", "v1.2", "v1.2"].map { try ResultFolder.create(in: folder.url, named: $0).lastPathComponent }
        #expect(made == ["Results", "Results 2", "v1.2", "v1.2 2"])
    }
}
