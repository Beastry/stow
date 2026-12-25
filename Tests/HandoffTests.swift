import Foundation
import Synchronization
import Testing
@testable import Stow

/// Holds requests in memory, one read each, like the pasteboard does.
private final class MemoryMailbox: HandoffMailbox, Sendable {
    let box = Mutex<[HandoffToken: Data]>([:])

    func post(_ data: Data, for token: HandoffToken) throws {
        box.withLock { $0[token] = data }
    }

    func take(_ token: HandoffToken) -> Data? {
        box.withLock { $0.removeValue(forKey: token) }
    }
}

@Suite("Finder hand-off tokens")
struct HandoffTests {
    @Test func roundTripCarriesNoPathsInTheURL() throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let url = try handoff.send(HandoffRequest(action: .extractHere, paths: ["/Users/a/Downloads/secret plan.zip"]))
        #expect(url.scheme == "stow" && url.host == "handoff")
        #expect(!url.absoluteString.contains("Downloads") && !url.absoluteString.contains("zip"))
        let request = try handoff.receive(url)
        #expect(request.action == .extractHere)
        #expect(request.paths == ["/Users/a/Downloads/secret plan.zip"])
    }

    /// #417: the extension activates Stow only for actions that show a window or a panel.
    @Test func actionsThatNeedNoWindowLeaveFinderInFront() {
        let staysBehind = HandoffAction.allCases.filter { !$0.bringsStowForward }
        #expect(staysBehind == [.extractHere, .extractToFolder, .quickCompress, .addToTray])
    }

    /// To Swift the slash and a mark after it are one character.
    @Test func aNameThatBeginsWithAMarkIsAPath() throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let request = try handoff.receive(try handoff.send(HandoffRequest(action: .open, paths: ["/\u{301}x.zip"])))
        #expect(request.paths == ["/\u{301}x.zip"])
        #expect(throws: HandoffError.invalidRequest) {
            try handoff.receive(try handoff.send(HandoffRequest(action: .open, paths: ["/a/../\u{301}x.zip"])))
        }
    }

    @Test func tokensWorkOnce() throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let url = try handoff.send(HandoffRequest(action: .open, paths: ["/a.zip"]))
        _ = try handoff.receive(url)
        #expect(throws: HandoffError.unknownToken) { try handoff.receive(url) }
    }

    @Test func staleRequestsAreRefused() throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let url = try handoff.send(HandoffRequest(action: .open, paths: ["/a.zip"], created: .now - 61))
        #expect(throws: HandoffError.expired) { try handoff.receive(url) }
        let future = try handoff.send(HandoffRequest(action: .open, paths: ["/a.zip"], created: .now + 600))
        #expect(throws: HandoffError.expired) { try handoff.receive(future) }
    }

    @Test func unknownTokensDoNothing() {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let url = Handoff.url(for: .random())
        #expect(throws: HandoffError.unknownToken) { try handoff.receive(url) }
    }

    @Test(arguments: [
        "stow://handoff/0123456789abcdef0123456789abcdef?path=/etc",
        "stow://handoff/0123456789abcdef0123456789abcdef#x",
        "stow://handoff/0123456789ABCDEF0123456789ABCDEF",
        "stow://handoff/0123456789abcdef",
        "stow://handoff/../0123456789abcdef0123456789abcdef",
        "stow://open/0123456789abcdef0123456789abcdef",
        "stow://user@handoff/0123456789abcdef0123456789abcdef",
        "stow://handoff:80/0123456789abcdef0123456789abcdef",
        "https://handoff/0123456789abcdef0123456789abcdef",
        "stow:///Users/a/Downloads/x.zip",
    ])
    func malformedURLsAreRejected(_ string: String) throws {
        let url = try #require(URL(string: string))
        #expect(Handoff.token(in: url) == nil)
    }

    @Test func wellFormedURLIsAccepted() throws {
        let url = try #require(URL(string: "stow://handoff/0123456789abcdef0123456789abcdef"))
        #expect(Handoff.token(in: url)?.value == "0123456789abcdef0123456789abcdef")
    }

    @Test func randomTokensAreDistinctAndValid() {
        let tokens = (0..<200).map { _ in HandoffToken.random() }
        #expect(Set(tokens).count == 200)
        #expect(tokens.allSatisfy { HandoffToken($0.value) != nil })
    }

    @Test(arguments: [[String](), ["relative/a.zip"], ["/a/../etc/passwd"], ["/a\0b"]])
    func implausiblePathsAreRefused(_ paths: [String]) throws {
        let mailbox = MemoryMailbox()
        let handoff = Handoff(mailbox: mailbox)
        let url = try handoff.send(HandoffRequest(action: .extractHere, paths: paths))
        #expect(throws: HandoffError.invalidRequest) { try handoff.receive(url) }
    }

    @Test func garbageInTheMailboxIsRefused() throws {
        let mailbox = MemoryMailbox()
        let token = HandoffToken.random()
        try mailbox.post(Data("{\"action\":\"format-disk\"}".utf8), for: token)
        #expect(throws: HandoffError.invalidRequest) { try Handoff(mailbox: mailbox).receive(Handoff.url(for: token)) }
    }

    /// Extensions stay loaded across updates, so Stow doesn't rely on one having checked this.
    @Test(arguments: [
        (HandoffAction.extractHere, ["/x/notes.pdf"]),
        (.extractTo, ["/x/a.zip", "/x/notes.pdf"]),
        (.extractToFolder, ["/x/notes.pdf"]),
        (.verify, ["/x/a.zip.002"]),
        (.open, ["/x/a.zip", "/x/b.zip"]),
    ])
    func actionsThatDoNotFitTheSelectionAreRefused(_ action: HandoffAction, _ paths: [String]) throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let url = try handoff.send(HandoffRequest(action: action, paths: paths))
        #expect(throws: HandoffError.invalidRequest) { try handoff.receive(url) }
    }

    @Test func actionsForAnySelectionAreTaken() throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        for action in [HandoffAction.compress, .quickCompress, .addToTray] {
            let url = try handoff.send(HandoffRequest(action: action, paths: ["/x/a.zip", "/x/notes.pdf"]))
            #expect(try handoff.receive(url).action == action)
        }
    }

    @Test func aPresetGoesWithItsIdentifier() throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let url = try handoff.send(HandoffRequest(action: .compressWithPreset, ref: "A1", paths: ["/x/a.zip", "/x/notes.pdf"]))
        #expect(!url.absoluteString.contains("A1"))
        let request = try handoff.receive(url)
        #expect(request.action == .compressWithPreset && request.ref == "A1")
    }

    @Test(arguments: [
        (HandoffAction.compressWithPreset, nil), (.compressWithPreset, ""), (.compress, "A1"), (.extractToFolder, nil), (.extractTo, "F1"),
        (.compressWithPreset, String(repeating: "x", count: FinderMenuCommand.maximumRefBytes + 1)),
    ] as [(HandoffAction, String?)])
    func anIdentifierThatDoesNotFitTheActionIsRefused(_ action: HandoffAction, _ ref: String?) throws {
        let handoff = Handoff(mailbox: MemoryMailbox())
        let url = try handoff.send(HandoffRequest(action: action, ref: ref, paths: ["/x/a.zip"]))
        #expect(throws: HandoffError.invalidRequest) { try handoff.receive(url) }
    }

    /// What Stow 0.1.22's extension posts, byte for byte: the update keeps taking it.
    @Test func requestsFromTheLastReleaseAreTaken() throws {
        let mailbox = MemoryMailbox()
        let token = HandoffToken.random()
        let created = Int(Date.now.timeIntervalSince1970)
        try mailbox.post(Data(#"{"action":"open","paths":["\/x\/a.zip"],"created":\#(created)}"#.utf8), for: token)
        #expect(try Handoff(mailbox: mailbox).receive(Handoff.url(for: token)).paths == ["/x/a.zip"])
    }

    @Test func deepOrOversizedRequestsAreRefused() throws {
        let mailbox = MemoryMailbox()
        let created = Int(Date.now.timeIntervalSince1970)
        func result(_ extra: String) throws -> HandoffAction {
            let token = HandoffToken.random()
            try mailbox.post(Data(#"{"action":"compress","paths":["/x/a"],"created":\#(created),"extra":\#(extra)}"#.utf8), for: token)
            return try Handoff(mailbox: mailbox).receive(Handoff.url(for: token)).action
        }
        #expect(try result("[]") == .compress)
        // Brackets in a file's name aren't nesting.
        #expect(try result(#""[[[[[[[[[[[[\"[[[[[""#) == .compress)
        #expect(throws: HandoffError.invalidRequest) { try result(String(repeating: "[", count: 40) + String(repeating: "]", count: 40)) }
        #expect(throws: HandoffError.invalidRequest) { try result("\"" + String(repeating: "x", count: Handoff.maximumBytes) + "\"") }
    }

    @Test func anOversizedRequestFileIsRemovedUnread() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stow-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let mailbox = FileMailbox(root: root)
        let token = HandoffToken.random()
        try mailbox.post(Data(count: Handoff.maximumBytes + 1), for: token)
        #expect(mailbox.take(token) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "handoff/\(token.value).json").path))
    }

    @Test func pasteboardMailboxIsSingleUse() throws {
        let handoff = Handoff(mailbox: PasteboardMailbox())
        let url = try handoff.send(HandoffRequest(action: .compress, paths: ["/x/a.txt", "/x/b.txt"]))
        #expect(try handoff.receive(url).paths == ["/x/a.txt", "/x/b.txt"])
        #expect(throws: HandoffError.unknownToken) { try handoff.receive(url) }
    }

    @Test func fileMailboxRoundTripsAndIsSingleUse() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stow-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = Handoff(mailbox: FileMailbox(root: root))
        let url = try handoff.send(HandoffRequest(action: .extractTo, paths: ["/Users/a/a.zip"]))
        #expect(!url.absoluteString.contains("zip"))
        #expect(try handoff.receive(url).paths == ["/Users/a/a.zip"])
        #expect(throws: HandoffError.unknownToken) { try handoff.receive(url) }
    }

    @Test func fileMailboxRefusesTokenCollision() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stow-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let mailbox = FileMailbox(root: root)
        let token = HandoffToken.random()
        try mailbox.post(Data("one".utf8), for: token)
        #expect(throws: HandoffError.invalidRequest) { try mailbox.post(Data("two".utf8), for: token) }
    }

    @Test func fileMailboxSweepsStaleRequests() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stow-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let mailbox = FileMailbox(root: root)
        let token = HandoffToken.random()
        try mailbox.post(Data("{}".utf8), for: token)
        let file = root.appending(path: "handoff/\(token.value).json")
        let stale = Date.now.addingTimeInterval(-(Handoff.lifetime * 2 + 5))
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: file.path)
        mailbox.sweep(now: .now)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func defaultMailboxUsesTheGroupOnlyForTeamSignedBuilds() {
        let mailbox = Handoff.defaultMailbox()
        if AppGroup.containerURL != nil {
            #expect(mailbox is GroupMailbox)
        } else {
            #expect(mailbox is PasteboardMailbox)
        }
    }

    /// #431: the signature picks the container, not a probe of it (`access(W_OK)` fails with
    /// `EPERM` in a signed, sandboxed Stow even though writing there works). The ad-hoc test host
    /// therefore stays on the pasteboard without touching the group container.
    @Test func appGroupFollowsTheTeamSignature() {
        #expect(AppGroup.isSignedByTeam == (AppGroup.currentTeamIdentifier() == AppGroup.teamID))
        if !AppGroup.isSignedByTeam {
            #expect(AppGroup.containerURL == nil)
            #expect(TrayHandoffChannel.appGroupContainerURL == nil)
            #expect(Handoff.defaultMailbox() is PasteboardMailbox)
        }
    }

    /// Developer ID builds have no provisioning profile, so the group must be Team-ID-prefixed.
    @Test func appGroupIsTeamIDPrefixed() {
        #expect(AppGroup.identifier == "YNQ2233752.app.stow.Stow")
        #expect(AppGroup.identifier.hasPrefix(AppGroup.teamID + "."))
        #expect(!AppGroup.identifier.hasPrefix("group."))
    }

    @Test func groupMailboxFindsPasteboardRequestsAndEmptiesBoth() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stow-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let fallback = MemoryMailbox()
        let group = GroupMailbox(file: FileMailbox(root: root), fallback: fallback)
        // The extension fell back to the pasteboard; the app still finds it, once.
        let sent = try Handoff(mailbox: fallback).send(HandoffRequest(action: .open, paths: ["/a.zip"]))
        let handoff = Handoff(mailbox: group)
        #expect(try handoff.receive(sent).paths == ["/a.zip"])
        #expect(throws: HandoffError.unknownToken) { try handoff.receive(sent) }
        // Posted through the group: lands in the file, not the fallback.
        let url = try handoff.send(HandoffRequest(action: .open, paths: ["/b.zip"]))
        let token = try #require(Handoff.token(in: url))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "handoff/\(token.value).json").path))
        #expect(try handoff.receive(url).paths == ["/b.zip"])
    }
}

@Suite("Quick Compress and folder grants")
struct QuickCompressTests {
    @Test func namesFollowFinder() {
        let none: (URL) -> Bool = { _ in false }
        #expect(QuickCompress.destination(for: [URL(filePath: "/u/Report.pdf")], exists: none).path == "/u/Report.zip")
        #expect(QuickCompress.destination(for: [URL(filePath: "/u/Photos", directoryHint: .isDirectory)], exists: none).path == "/u/Photos.zip")
        #expect(QuickCompress.destination(for: [URL(filePath: "/u/a.txt"), URL(filePath: "/u/b.txt")], exists: none).path == "/u/Archive.zip")
    }

    @Test func takenNamesAreNumbered() {
        let taken: Set<String> = ["/u/Archive.zip", "/u/Archive 2.zip"]
        let url = QuickCompress.destination(for: [URL(filePath: "/u/a"), URL(filePath: "/u/b")]) { taken.contains($0.path) }
        #expect(url.path == "/u/Archive 3.zip")
    }

}
