import AppKit
import ApplicationServices
import Testing
@testable import Stow

/// Stow's archive windows through random sequences of what people, Finder and Stow's own steps do to
/// them, in any order and with any time in between.
///
/// It drives the running app's own state: the archives' windows (`ArchiveWindowController`), Glance, the
/// welcome window and every sheet are the real ones, only see-through. After each sequence every `Rule` has to hold, then everything is closed
/// as a person would, and nothing may be left.
///
/// A seed always gives the same sequence. A failure prints it, a shorter one that still fails, and
/// whether it takes a certain moment. CI runs a few fixed seeds. For more (each as `TEST_RUNNER_…`):
/// `STOW_WINDOW_SEQUENCES` is how many, and `STOW_WINDOW_SEED` where they start, at random without it.
/// `STOW_WINDOW_REPLAY` runs one that was printed, or several with `|` between them, as often as
/// `STOW_WINDOW_SEQUENCES` says.
@MainActor
@Suite("Window sequences", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
struct WindowSequenceTests {
    private static func setting(_ name: String) -> String? { ProcessInfo.processInfo.environment["STOW_WINDOW_\(name)"] }

    @Test func randomSequencesLeaveNothingBehind() async throws {
        try await check("sequences", usual: [10, 584, 1466], Step.random) { try await $0.run($1) }
    }

    /// The first archive takes the welcome's place, and others open beside it. What happens to an archive
    /// mustn't depend on that. It did while the first one had a window of another kind.
    @Test func everyArchivesWindowEndsTheSame() async throws {
        try await check("comparisons", usual: [1], Step.randomForOne) { try await $0.compare($1) }
    }

    /// The last ones that were fixed, under every rule here. `WindowClosingTests` has a test for each fault
    /// that this found, and makes the moments they take itself.
    @Test func fixedFaultsStayAway() async throws {
        try await withDesk { desk in
            for text in ["open broken; esc broken", "pack; open a; escWelcome", "open a; open damaged; repack damaged +0; close damaged",
                         "open a; open sealed; repack sealed +asked; close sealed",
                         "open a; open sealed; repack sealed +0; close sealed +0; open sealed",
                         "open sealed; repack sealed +0; close sealed +0; open sealed",
                         "open a; glance a; open sealed; repack sealed; pack"] {
                let steps = try #require(Step.sequence(text))
                var outcome = Outcome()
                // On a busy Mac a sheet can be up before the step that has to come first.
                for _ in 0..<5 where outcome.performed != steps {
                    outcome = try await desk.run(steps)
                    #expect(outcome.faults.isEmpty, "\(outcome.report)")
                }
                let needsMoment = steps.contains { $0.pause != .settled }
                #expect(outcome.performed == steps || needsMoment, "\(text): every step has something to act on")
            }
        }
    }

    private func withDesk(_ body: (Desk) async throws -> Void) async throws {
        let desk = try await Desk()
        do {
            try await body(desk)
        } catch {
            await desk.close()
            throw error
        }
        await desk.close()
    }

    private func check(_ name: String, usual: [UInt64], _ make: (UInt64) -> [Step],
                       _ run: (Desk, [Step]) async throws -> Outcome) async throws {
        try await withDesk { desk in
            if let replay = Self.setting("REPLAY") {
                desk.isLogging = true
                for text in replay.split(separator: "|").map(String.init) {
                    let steps = try #require(Step.sequence(text), "not a sequence: \(text)")
                    for _ in 0..<(Self.setting("SEQUENCES").flatMap(Int.init) ?? 1) {
                        let result = try await run(desk, steps)
                        print("WINDOWS replay of \(Step.text(steps)): \(result.faults.isEmpty ? "no fault" : "FAULT")\n\(result.report)")
                        if let fault = result.faults.first { Issue.record("\(Step.text(steps)): \(fault)") }
                    }
                }
                return
            }
            let first = Self.setting("SEED").flatMap(UInt64.init) ?? .random(in: 1...1_000_000_000)
            let count = Self.setting("SEQUENCES").flatMap(UInt64.init)
            let seeds = count.map { Array(first..<(first + $0)) } ?? usual
            let clock = ContinuousClock.now
            var failed = 0
            for seed in seeds {
                let steps = make(seed)
                // First, so that a crash has its sequence in the log as well.
                print("WINDOWS \(name), seed \(seed): \(Step.text(steps))")
                let result = try await run(desk, steps)
                guard let fault = result.faults.first else { continue }
                failed += 1
                let short = try await desk.shortened(result, keeping: fault.rule, within: count == nil ? 25 : 70, run)
                let text = """
                WINDOWS seed \(seed): \(fault)
                  sequence: \(Step.text(steps))
                  shortened: \(Step.text(short.result.performed))
                  timing: \(short.timing)
                \(short.result.report)
                """
                print(text)
                Issue.record(Comment(rawValue: text))
            }
            print("WINDOWS \(seeds.count) \(name) from seed \(seeds[0]): \(failed) with a fault, \(ContinuousClock.now - clock)")
        }
    }
}

// MARK: - What happens

/// One thing that happens, and how long until the next.
private struct Step: Equatable, CustomStringConvertible {
    /// The archives. Two that can't be opened as they are, and two with something else to ask.
    enum Item: String, CaseIterable {
        case a, b, c
        /// Takes 0.6 seconds to open, long enough for the opening card.
        case slow
        /// No archive at all.
        case broken
        /// Asks for its password to open.
        case locked
        /// Opens, and asks for its password to extract: a step that waits.
        case sealed
        /// Opens, but extracting it fails.
        case damaged
    }

    enum Action: String, CaseIterable {
        /// Double-clicked in Finder.
        case open
        /// Cancel on the opening card, or Glance's Close.
        case cancel
        /// File › Close.
        case close
        /// File › Close Archive.
        case closeArchive
        /// A step is done, and Stow closes the window after it.
        case stepCloses
        case glance, browser
        /// Esc, in whatever asks something.
        case esc
        /// The other answer: the password, Don't Save.
        case answer
        /// Extract and Repack: a step that runs, and a Pack sheet with files of Stow's own.
        case repack
        case edit
        // Without an archive.
        /// Compress with Stow…, from Finder.
        case pack
        case closeWelcome, escWelcome
        /// Stow's icon in the Dock.
        case dock
        case quit
        /// Nothing on screen for a while.
        case idle

        var needsItem: Bool {
            switch self {
            case .pack, .closeWelcome, .escWelcome, .dock, .quit, .idle: false
            default: true
            }
        }
    }

    enum Pause: Equatable {
        /// The next one comes at once.
        case none
        case turn, milliseconds(Int), settled
        /// As soon as an open archive asks for its password, before the sheet is up. Only in written sequences.
        case asked

        var text: String {
            switch self {
            case .none: "+0"
            case .turn: "+turn"
            case .milliseconds(let count): "+\(count)"
            case .settled: "+settled"
            case .asked: "+asked"
            }
        }

        init?(text: String) {
            switch text {
            case "+0": self = .none
            case "+turn": self = .turn
            case "+settled": self = .settled
            case "+asked": self = .asked
            default:
                guard text.hasPrefix("+"), let count = Int(text.dropFirst()) else { return nil }
                self = .milliseconds(count)
            }
        }
    }

    var action: Action
    var item: Item?
    var pause: Pause = .settled

    var description: String { ([action.rawValue] + (item.map { [$0.rawValue] } ?? []) + [pause.text]).joined(separator: " ") }

    static func text(_ steps: [Step]) -> String { steps.map(\.description).joined(separator: "; ") }

    static func sequence(_ text: String) -> [Step]? {
        let steps = text.split(separator: ";").map { part -> Step? in
            var words = part.split(separator: " ").map(String.init)
            guard let last = words.last else { return nil }
            var pause = Pause.settled
            if last.hasPrefix("+") {
                guard let read = Pause(text: last) else { return nil }
                pause = read
                words.removeLast()
            }
            guard let action = words.first.flatMap(Action.init), words.count == (action.needsItem ? 2 : 1) else { return nil }
            let item = action.needsItem ? Item(rawValue: words[1]) : nil
            guard action.needsItem == (item != nil) else { return nil }
            return Step(action: action, item: item, pause: pause)
        }
        return steps.contains(where: { $0 == nil }) ? nil : steps.compactMap(\.self)
    }

    static func random(seed: UInt64) -> [Step] {
        var random = SplitMix64(seed: seed)
        // What's probably open, so that most steps have something to act on. The run finds out.
        var open: [Item] = []
        func pick<T>(_ choices: [(T, Int)]) -> T {
            var left = Int.random(in: 0..<choices.reduce(0) { $0 + $1.1 }, using: &random)
            for (choice, weight) in choices {
                left -= weight
                if left < 0 { return choice }
            }
            return choices[0].0
        }
        func pause() -> Pause {
            switch pick([(0, 25), (1, 8), (2, 37), (3, 30)]) {
            case 0: .none
            case 1: .turn
            case 2: .milliseconds([10, 30, 60, 120, 250, 450].randomElement(using: &random)!)
            default: .settled
            }
        }
        var steps: [Step] = []
        let length = Int.random(in: 4...12, using: &random)
        while steps.count < length {
            if let last = steps.last, last.action == .repack, last.pause != .settled, Int.random(in: 0..<2, using: &random) == 0 {
                // During the step, or just before its sheet is up.
                steps.append(Step(action: pick([(.closeArchive, 2), (.close, 2), (.glance, 1)]), item: last.item, pause: pause()))
                continue
            }
            let action: Action = open.isEmpty
                ? pick([(.open, 70), (.pack, 12), (.closeWelcome, 4), (.escWelcome, 6), (.dock, 4), (.idle, 4)])
                : pick([(.open, 24), (.cancel, 5), (.close, 12), (.closeArchive, 8), (.stepCloses, 6), (.glance, 9), (.browser, 5),
                        (.esc, 8), (.answer, 4), (.repack, 8), (.edit, 5), (.pack, 9), (.closeWelcome, 1), (.escWelcome, 2),
                        (.dock, 4), (.quit, 3), (.idle, 3)])
            var item: Item?
            if action == .open {
                // Another one three times out of four, and now and then one that's open already.
                item = open.count < 3 && (open.isEmpty || Int.random(in: 0..<4, using: &random) > 0)
                    ? pick([(.a, 20), (.b, 20), (.c, 12), (.slow, 14), (.broken, 9), (.locked, 9), (.sealed, 8), (.damaged, 8)])
                    : open.randomElement(using: &random)
            } else if action.needsItem {
                // The last one most of the time.
                item = Int.random(in: 0..<5, using: &random) < 3 ? open.last : open.randomElement(using: &random)
            }
            steps.append(Step(action: action, item: item, pause: pause()))
            if action == .open, let item {
                open.removeAll { $0 == item }
                open.append(item)
            } else if [.close, .closeArchive, .cancel].contains(action), Int.random(in: 0..<3, using: &random) > 0 {
                open.removeAll { $0 == item }
            }
        }
        return steps
    }
}

extension Step {
    /// What happens to `a`, with `b` open beside it.
    fileprivate static func randomForOne(seed: UInt64) -> [Step] {
        var random = SplitMix64(seed: seed)
        let actions: [Action] = [.open, .close, .close, .closeArchive, .stepCloses, .glance, .glance, .browser, .esc, .answer, .repack, .edit, .pack, .quit]
        return (0..<Int.random(in: 2...6, using: &random)).map { _ in
            let action = actions.randomElement(using: &random)!
            return Step(action: action, item: action.needsItem ? .a : nil,
                        pause: Int.random(in: 0..<4, using: &random) == 0 ? .milliseconds(60) : .settled)
        }
    }
}

// MARK: - What has to hold

/// Rules that hold once everything has settled, whatever happened before. From ARCHITECTURE.md,
/// Handoff/multiple-archive-windows.md and the comments in `AppState`.
private enum Rule: String {
    /// An archive that was opened, and that nobody closed, is on screen: its files, the opening card, its
    /// question or why it can't be opened.
    case openArchiveIsShown
    /// In the Browser or in Glance, not both, and the welcome goes when an archive comes.
    case shownOnce
    /// One that was closed doesn't stay or come back.
    case closedArchiveIsGone
    /// Every window of Stow's has something in it.
    case noEmptyWindow
    /// Every window belongs to an archive Stow still has.
    case noOrphanWindow
    /// Without a window, work or a question, an archive's session ends. Glance keeps its archive when it closes.
    case noLeftoverSession
    /// A question, a failure or a Pack sheet that waits for an answer is on screen.
    case questionsAreSeen
    /// A sheet that's up asks something.
    case noStaleSheet
    /// A Pack sheet that was asked for comes up, and stays until it's cancelled or its window goes.
    case packRequestsAreKept
    /// Stow takes itself to be at work only while something runs or waits for an answer. Otherwise it
    /// refuses to quit, holds updates back or never leaves the Dock.
    case busyOnlyWithWork
    /// Access to an archive's file lasts as long as the archive is open.
    case accessGoesWithTheArchive
    /// The window's title is its archive's, and the archive's toolbar is there.
    case titleBarIsTheArchives
    /// A window that closes loses its toolbar before its archive, or SwiftUI may end Stow (#460).
    case toolbarGoesBeforeTheArchive
    /// What an archive asks, and what closes its window, goes to the window it's in.
    case asksInItsWindow
    /// The opening card is gone once the archive is there.
    case openingCardGoes
    /// What Stow extracted for a Pack sheet goes with it.
    case extractedFilesGo
    /// Everything settles.
    case settles
    /// Afterwards an archive opens as at the start.
    case stillWorks
    /// An archive ends the same after the same, whether it was opened first or beside another.
    case sameInEveryWindow
}

private struct Fault: CustomStringConvertible {
    let rule: Rule
    let what: String
    var description: String { "\(rule.rawValue): \(what)" }
}

private struct Outcome {
    /// Without the steps that had nothing to act on.
    var performed: [Step] = []
    var faults: [Fault] = []
    var trace: [String] = []
    /// What a person saw as each step came that didn't wait for the one before.
    var moments: [String] = []
    var report: String { (faults.map { "  fault: \($0)" } + trace.map { "  | \($0)" }).joined(separator: "\n") }
}

// MARK: - The windows

/// Stow as a person has it in front of them, and what they expect to see.
@MainActor
private final class Desk {
    private typealias Item = Step.Item

    let app: AppState
    /// Every step as it happens, for a sequence that ends the app.
    var isLogging = false
    private let delegate: AppDelegate
    private let folder: TemporaryFolder
    private let settings: TestSettings
    private let suite = "WindowSequences.\(UUID().uuidString)"
    private let before: (defaults: UserDefaults, confirm: (AppState) async -> Bool, refuse: () -> Void, reply: (Bool) -> Void)
    private var urls: [Item: URL] = [:]
    /// Access to each archive's folder that hasn't been given back.
    private var access: [Item: Int] = [:]
    private var guarded: Set<UUID> = []
    /// When each window that's on screen came up. Nobody can use one in its first tenth of a second.
    private var shownSince: [ObjectIdentifier: ContinuousClock.Instant] = [:]
    /// Windows that closed with a toolbar and without its archive.
    private var keptToolbars = 0
    private var observers: [any NSObjectProtocol] = []
    private var answers: Timer?
    private var hadDialog = false
    /// Has the name the Browser's frame is kept under, which only one window can have. Where the test's
    /// window goes is none of an installed Stow's business.
    private let frameHolder = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
    private let frame = UserDefaults.standard.string(forKey: "NSWindow Frame \(RootView.frameName)")

    // What a person expects.
    /// Opened and not closed.
    private var wanted: Set<Item> = []
    /// Put aside by closing Glance: opening it again shows it as it was.
    private var aside: Set<Item> = []
    /// Either way is right: closed and asked for again at once, or closed while a quit asked about it.
    private var either: Set<Item> = []
    /// Its window closes unless the question about its changes is cancelled.
    private var closing: Set<Item> = []
    /// Closed with Close Archive during a step.
    private var waiting: Set<Item> = []
    /// Whose step was last seen running, and in which session.
    private var stepping: [Item: UUID] = [:]
    private var quitting = false
    /// Files Finder asked Stow to pack.
    private enum Asked { case waiting, shown, ended }
    private var packs: [URL: Asked] = [:]
    /// What Stow extracted for Pack sheets.
    private var extracted: Set<URL> = []

    init() async throws {
        delegate = try #require(Self.hostDelegate(), "the app's own delegate")
        app = try #require(delegate.app, "the running app's state")
        folder = try TemporaryFolder()
        settings = TestSettings([SettingsKeys.rememberPasswords: false, SettingsKeys.automaticallyUnlockArchives: false])
        before = (app.presentationDefaults, delegate.confirmEdits, delegate.sayStillRunning, delegate.replyToQuit)
        let store = try #require(UserDefaults(suiteName: suite))
        store.set("lastUsed", forKey: SettingsKeys.archiveWindowMode)
        app.presentationDefaults = store
        delegate.sayStillRunning = {}
        delegate.replyToQuit = { _ in }
        ClosedWindows.shared.install()
        frameHolder.isReleasedWhenClosed = false
        frameHolder.setFrameAutosaveName(RootView.frameName)
        try makeArchives()
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { self?.willClose(window) }
        })
        // Quitting asks about changes, and when a Pack sheet is on the archive's window, the question has none to
        // sit on. It's a dialog then, and nothing goes on until somebody answers: a test would wait for ever.
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.answerDialog() } }
        RunLoop.main.add(timer, forMode: .common)
        answers = timer
        try await startOver()
    }

    func close() async {
        try? await startOver()
        answers?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for session in app.archiveSessions { session.sourceReadAccess = SourceReadAccess.forWindow { [weak session] in session?.archiveWindow } }
        app.presentationDefaults = before.defaults
        (delegate.confirmEdits, delegate.sayStillRunning, delegate.replyToQuit) = (before.confirm, before.refuse, before.reply)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        settings.close()
        folder.cleanUp()
        frameHolder.setFrameAutosaveName("")
        #expect(UserDefaults.standard.string(forKey: "NSWindow Frame \(RootView.frameName)") == frame, "the Browser's place stays")
    }

    /// SwiftUI is the app's delegate and passes on what Stow's own answers.
    private static func hostDelegate() -> AppDelegate? {
        if let own = NSApp.delegate as? AppDelegate { return own }
        let selector = #selector(NSApplicationDelegate.applicationDockMenu(_:))
        return (NSApp.delegate as? NSObject)?.forwardingTarget(for: selector) as? AppDelegate
    }

    // MARK: Archives

    private func makeArchives() throws {
        for item in Item.allCases {
            // One folder each, which is what access is given to.
            let place = folder.url.appending(path: item.rawValue, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
            let url = place.appending(path: "\(item.rawValue).\(item == .locked ? "7z" : "zip")")
            let entries = [ZipFixture.Entry.file("one.txt", "one"), .file("two.txt", "two")]
            switch item {
            case .broken: try Data("plain words".utf8).write(to: url)
            case .locked: try sevenZip(["-t7z", "-mhe=on", "-pswordfish"], to: url)
            case .sealed: try sevenZip(["-tzip", "-mem=ZipCrypto", "-pswordfish"], to: url)
            case .damaged:
                try ZipFixture(entries: [.file("one.txt", String(repeating: "one", count: 100))]).write(to: url)
                var bytes = try Data(contentsOf: url)
                bytes[bytes.startIndex + 60] ^= 0xFF
                try bytes.write(to: url)
            // Enough files that extracting them takes a moment.
            case .c: try ZipFixture(entries: (0..<800).map { .file("Folder/\($0).txt", "\($0)") }).write(to: url)
            case .a, .b, .slow: try ZipFixture(entries: entries).write(to: url)
            }
            // Stow waits for a file that has just changed, in case it's still being written.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
            urls[item] = url
        }
    }

    private func sevenZip(_ options: [String], to url: URL) throws {
        let file = url.deletingLastPathComponent().appending(path: "one.txt")
        try Data("one".utf8).write(to: file)
        let process = Process()
        process.executableURL = try #require(SevenZip.bundled()).executable
        process.arguments = ["a", "-bso0", "-bsp0"] + options + [url.path, file.lastPathComponent]
        process.currentDirectoryURL = url.deletingLastPathComponent()
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    /// Asks for access to each archive's folder and counts it, as after a denied read. How long the
    /// answer takes is how long the archive takes to open.
    private func guardAccess() {
        for session in app.archiveSessions where guarded.insert(session.sessionID).inserted {
            var given = false
            session.sourceReadAccess = SourceReadAccess(
                probe: { _ in
                    defer { given = true }
                    return given ? nil : EACCES
                },
                choose: { [weak self] url in
                    let item = self?.item(at: url)
                    try await Task.sleep(for: .milliseconds(item == .slow ? 600 : item == .b ? 40 : 1))
                    return url.deletingLastPathComponent()
                },
                start: { [weak self] url in
                    if let item = Item(rawValue: url.lastPathComponent) { self?.access[item, default: 0] += 1 }
                    return true
                },
                stop: { [weak self] url in
                    if let item = Item(rawValue: url.lastPathComponent) { self?.access[item, default: 0] -= 1 }
                },
                remember: { _ in },
                restore: { given = false })
        }
    }

    // MARK: Looking

    private func item(at url: URL?) -> Item? {
        guard let url else { return nil }
        return urls.first { RecentArchives.key(for: $0.value) == RecentArchives.key(for: url) }?.key
    }

    /// The archive a session has, or is trying to open.
    private func item(of session: AppState) -> Item? {
        item(at: session.browser?.levels.first?.edits.url ?? (session.usesBrowserWindow ? session.openingURL : nil))
    }

    private func session(_ item: Item?) -> AppState? { item.flatMap { item in app.archiveSessions.first { self.item(of: $0) == item } } }

    private static func isOut(_ window: NSWindow?) -> Bool { window.map { $0.isVisible || $0.isMiniaturized } ?? false }

    private static func scene(_ name: String) -> [NSWindow] {
        NSApp.windows.filter { window in
            let id = window.identifier?.rawValue ?? ""
            return id == name || id.hasPrefix(name + "-")
        }
    }

    private var welcome: NSWindow? { Self.scene("welcome").first(where: Self.isOut) }

    /// The archive's full window, when it's on screen.
    private func browserWindow(_ session: AppState) -> NSWindow? {
        Self.isOut(session.archiveWindow) ? session.archiveWindow : nil
    }

    private func glanceWindow(_ session: AppState) -> NSWindow? { Self.isOut(session.glance.window) ? session.glance.window : nil }

    /// Where a session would ask something.
    private func window(_ session: AppState) -> NSWindow? {
        glanceWindow(session) ?? browserWindow(session) ?? (session === app ? welcome : nil)
    }

    private static func isPrompt(_ sheet: NSWindow) -> Bool { String(describing: type(of: sheet)).contains("PromptWindow") }

    private func isRunning(_ session: AppState) -> Bool {
        if case .running = session.browser?.activity?.phase { true } else { false }
    }

    private func hasFailed(_ session: AppState) -> Bool {
        if case .failed = session.browser?.activity?.phase { true } else { false }
    }

    /// Nobody has to see the windows, or can click them.
    private func hide() {
        for window in NSApp.windows {
            let id = window.identifier?.rawValue ?? ""
            guard ["welcome", "archive", "glance"].contains(where: { id == $0 || id.hasPrefix($0 + "-") }) || window.sheetParent != nil else { continue }
            if window.alphaValue != 0 { window.alphaValue = 0 }
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            if !Self.isOut(window) { shownSince[ObjectIdentifier(window)] = nil }
            else if shownSince[ObjectIdentifier(window)] == nil { shownSince[ObjectIdentifier(window)] = .now }
        }
    }

    private func state() -> String {
        var parts = app.archiveSessions.enumerated().map { index, session in
            var words = ["\(index):\(item(of: session)?.rawValue ?? "-")"]
            if browserWindow(session) != nil { words.append("window") }
            if glanceWindow(session) != nil { words.append("glance") }
            if session.glance.isShown, glanceWindow(session) == nil { words.append("glance?") }
            if session.browser != nil { words.append("open") }
            if session.isOpening { words.append("opening") }
            if session.openFailure != nil { words.append("failure") }
            if session.passwords.question != nil { words.append("password") }
            if session.packRequest != nil { words.append("pack") }
            if session.packRequests.count > 1 || session.packRequest == nil && !session.packRequests.isEmpty { words.append("waiting \(session.packRequests.count)") }
            if isRunning(session) { words.append("running") }
            if let sheet = window(session)?.attachedSheet { words.append(Self.isPrompt(sheet) ? "prompt" : "sheet") }
            if session.mainWindowDismissed { words.append("dismissed") }
            if session.isBusy { words.append("busy") } else if session.hasLifetimeWork { words.append("work") }
            return words.joined(separator: " ")
        }
        if welcome != nil { parts.append("welcome") }
        let held = access.filter { $0.value != 0 }.map { "\($0.key.rawValue)×\($0.value)" }.sorted()
        if !held.isEmpty { parts.append("access \(held.joined(separator: " "))") }
        return parts.joined(separator: " | ")
    }

    /// Notes what shows, and does what `ApplicationLifecycle` does whenever something changes. Tests
    /// don't have it running.
    private func look() {
        hide()
        app.releaseFinishedWork()
        for session in app.archiveSessions {
            for request in session.packRequests {
                if let folder = request.temporarySource { extracted.insert(folder) }
            }
            // A closed archive may come back to ask what its step needs, or to say that it failed.
            if isRunning(session) && session.passwords.question != nil || hasFailed(session), let item = item(of: session), !wanted.contains(item), window(session) != nil { either.insert(item) }
            guard let request = session.packRequest, let source = request.origins.first, packs[source] == .waiting,
                  let sheet = session.packSheetWindow, sheet.sheetParent != nil, sheet.sheetParent === window(session) else { continue }
            packs[source] = .shown
        }
    }

    private func pass(_ time: Duration) async throws {
        let end = ContinuousClock.now + time
        repeat {
            look()
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < end
    }

    /// Until nothing has changed for a while and nothing is on its way.
    @discardableResult
    private func settle(for quiet: Duration = .milliseconds(260), atMost limit: Duration = .seconds(6)) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        var last = "", since = ContinuousClock.now
        while ContinuousClock.now < deadline {
            look()
            let now = state()
            let isOnItsWay = app.archiveSessions.contains {
                ($0.isOpening || isRunning($0)) && $0.passwords.question == nil || $0.pendingCommands > 0 || $0.closingEmptyWindow != nil
            }
            if now != last || isOnItsWay { (last, since) = (now, .now) }
            else if ContinuousClock.now - since > quiet { return true }
            try await Task.sleep(for: .milliseconds(15))
        }
        return false
    }

    /// A closed window has to lose its toolbar before its archive (#529).
    private func willClose(_ window: NSWindow?) {
        guard let window, let session = app.archiveSessions.first(where: { $0.archiveWindow === window }),
              session.browser == nil, (window.toolbar?.items.count ?? 0) > 1 else { return }
        keptToolbars += 1
        // A crash would end every test after this one.
        Task { if !window.isVisible { window.toolbar = nil } }
    }

    // MARK: Acting

    private static func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return false }
        return window.performKeyEquivalent(with: event)
    }

    /// Whether there was anything to act on. A window has to be on screen to be used; Finder, the Dock
    /// and Stow's own steps come at any time.
    private func perform(_ step: Step) -> Bool {
        for session in app.archiveSessions where isRunning(session) {
            if let item = item(of: session) { stepping[item] = session.sessionID }
        }
        let session = session(step.item)
        let shown = session.flatMap { session in glanceWindow(session) ?? browserWindow(session) }
        if step.action.needsItem, ![.open, .stepCloses].contains(step.action), let shown,
           ContinuousClock.now - (shownSince[ObjectIdentifier(shown)] ?? .now) < .milliseconds(100) { return false }
        switch step.action {
        case .open:
            guard let item = step.item, let url = urls[item] else { return false }
            if closing.contains(item) { either.insert(item) } else { either.remove(item) }
            aside.remove(item)
            waiting.remove(item)
            wanted.insert(item)
            app.openPreferred(url)
        case .cancel:
            guard let item = step.item, let session, session.isOpening, let shown, shown.attachedSheet == nil, session.passwords.question == nil else { return false }
            if session.glance.isShown { session.glance.stopOpening() } else { session.cancelCloudDownload(); session.cancelOpening() }
            close(item, asking: false)
        case .close:
            guard let item = step.item, let session, let shown, WindowCloseCommand.canClose(shown) else { return false }
            // Its sheet is up a few milliseconds after Finder asks for it. Nobody closes the window in between.
            if session.packRequest != nil { return false }
            let hasArchive = session.browser != nil, asks = session.browser?.asksBeforeClosing == true && !session.glance.isShown
            let isGlance = session.glance.isShown
            WindowCloseCommand.shared.perform(in: shown, app: session)
            close(item, asking: asks)
            if isGlance, hasArchive { aside.insert(item) }
        case .closeArchive:
            guard let item = step.item, let session, shown != nil, session.canCloseArchive, session.packRequest == nil,
                  session.passwords.question == nil else { return false }
            let asks = session.browser?.asksBeforeClosing == true
            session.passwords.performCommand { session.closeArchive() }
            // Its step's Pack sheet may come first. Then the archive waits for that.
            if isRunning(session) { waiting.insert(item) }
            // Glance makes way for the archive used last.
            if session.glance.isShown { bringForward() }
            close(item, asking: asks)
        case .stepCloses:
            guard let item = step.item, let session, let browser = session.browser, !browser.isListing, !isRunning(session),
                  // Drawn at least once. No step is done sooner.
                  browser.editingWindow != nil else { return false }
            let isAside = shown == nil, isGlance = session.glance.isShown
            let asks = browser.asksBeforeClosing && !isGlance
            browser.onCloseWindow?()
            guard !isAside else { break }
            if session.packRequest != nil || browser.editSession.notice != nil || shown?.attachedSheet != nil {
                // The window stays under a sheet.
                either.insert(item)
            } else {
                close(item, asking: asks)
                if isGlance { aside.insert(item) }
            }
        case .glance:
            guard let session, session.browser != nil, browserWindow(session) != nil, !session.isUnderSheet, session.passwords.question == nil else { return false }
            session.glance.collapse(animated: false)
        case .browser:
            guard let session, glanceWindow(session) != nil, !session.isUnderSheet, session.passwords.question == nil else { return false }
            session.glance.expand(byKeyboard: true)
        case .esc, .answer:
            guard let session, let shown else { return false }
            return reply(session, in: shown, agrees: step.action == .answer)
        case .escWelcome:
            guard let welcome else { return false }
            return reply(app, in: welcome, agrees: false)
        case .repack:
            guard let session, let browser = session.browser, let shown, shown.attachedSheet == nil, session.passwords.question == nil,
                  !browser.isListing, !isRunning(session) else { return false }
            session.extractAndRepack(browser)
        case .edit:
            guard let session, let browser = session.browser, let shown, shown.attachedSheet == nil, session.passwords.question == nil,
                  !browser.isListing, !isRunning(session), !browser.editSession.isEdited, let file = browser.archive.files.first else { return false }
            browser.editSession.delete([file.path])
            guard browser.editSession.isEdited else { return false }
        case .pack:
            let file = folder.url.appending(path: "note \(packs.count + 1).txt")
            try? Data("note".utf8).write(to: file)
            packs[file] = .waiting
            bringForward()
            app.pack([file])
        case .closeWelcome:
            guard let welcome, WindowCloseCommand.canClose(welcome) else { return false }
            WindowCloseCommand.shared.perform(in: welcome, app: app)
        case .dock:
            let isOut = NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && !($0 is NSPanel) && $0.canBecomeMain }
            guard !isOut else { return false }
            // Shows the last archive again, also one that was put aside.
            let last = app.mostRecentArchiveSession
            if let item = item(of: last), aside.remove(item) != nil { wanted.insert(item) }
            bringForward()
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        case .quit:
            // One that nothing holds up would end Stow.
            guard app.isBusy || app.archiveSessions.contains(where: { $0.browser?.asksBeforeClosing == true }) else { return false }
            let edited = app.archiveSessions.filter { $0.browser?.asksBeforeClosing == true }
            bringForward()
            let reply = delegate.applicationShouldTerminate(NSApp)
            // It shows what holds it up, also an archive that was put aside.
            for session in app.archiveSessions {
                if let item = item(of: session), glanceWindow(session) != nil || edited.contains(where: { $0 === session }), aside.contains(item) { either.insert(item) }
            }
            quitting = reply == .terminateLater
        case .idle:
            guard !app.archiveSessions.contains(where: { window($0) != nil }), !app.hasLifetimeWork else { return false }
            app.releaseIdleResources()
        }
        return true
    }

    private func close(_ item: Item, asking: Bool) {
        // A Pack request that's ready at that moment shows the archive again.
        let requests = app.archiveSessions.flatMap(\.packRequests).compactMap(\.origins.first)
        if packs.contains(where: { $0.value == .waiting && !requests.contains($0.key) }) { either.insert(item) }
        if asking {
            closing.insert(item)
            if quitting { either.insert(item) }
        } else {
            wanted.remove(item)
            aside.remove(item)
        }
    }

    /// Something shows the archive used last, and one that has closed counts while its step goes on: it comes
    /// back with that step (`mostRecentArchiveSession`), unless the step is done first. Otherwise a closed
    /// archive comes back only when its step asks or fails (`look`).
    private func bringForward() {
        for (item, id) in stepping where !wanted.contains(item) {
            guard let session = app.archiveSessions.first(where: { $0.sessionID == id }) else { continue }
            if session.keepsClosedArchive || self.item(of: session) == item && isRunning(session) { either.insert(item) }
        }
    }

    /// Esc, or the other answer, in what's in front of an archive's window.
    private func reply(_ session: AppState, in window: NSWindow, agrees: Bool) -> Bool {
        let item = item(of: session)
        // One sheet at a time: a Pack sheet can be up while a password or a failure waits its turn.
        let isPack = window.attachedSheet.map { $0 === session.packSheetWindow } ?? false
        if !isPack, let question = session.passwords.question {
            // Opening needs it, a step only stops.
            let opens = session.browser == nil
            if agrees { session.passwords.answer("swordfish", to: question.id) }
            else {
                guard Self.key("\u{1b}", 53, in: window.attachedSheet ?? window) else { return false }
                if opens, let item { close(item, asking: false) }
            }
            return true
        }
        guard let sheet = window.attachedSheet else { return false }
        if Self.isPrompt(sheet) {
            guard agrees ? Self.key("d", 2, .command, in: sheet) : Self.key("\u{1b}", 53, in: sheet) else { return false }
            guard let item else { return true }
            if closing.remove(item) != nil, agrees {
                close(item, asking: false)
                if quitting { either.insert(item) }
            }
            if !agrees { quitting = false }
            return true
        }
        if !isPack, session.openFailure != nil {
            guard !agrees, Self.key("\u{1b}", 53, in: sheet) else { return false }
            if session.browser == nil, let item { close(item, asking: false) }
            return true
        }
        guard !agrees, session.packRequest != nil, isPack else { return false }
        let source = session.packRequest?.origins.first
        guard Self.key("\u{1b}", 53, in: sheet) else { return false }
        if let source, packs[source] != nil { packs[source] = .ended }
        return true
    }

    private func answerDialog() {
        guard let dialog = NSApp.modalWindow, dialog.isVisible, Self.isPrompt(dialog), Self.key("\u{1b}", 53, in: dialog) else { return }
        if isLogging { print("WINDOWS   a dialog of its own, cancelled") }
        hadDialog = true
        quitting = false
    }

    // MARK: Checking

    private func faults(closed: Bool = false) -> [Fault] {
        var found: [Fault] = []
        func fault(_ rule: Rule, _ what: String) { found.append(Fault(rule: rule, what: what)) }
        var hasReason = false
        for (index, session) in app.archiveSessions.enumerated() {
            let item = item(of: session), name = item.map { "“\($0.rawValue)”" } ?? "nothing", place = session === app ? "the welcome" : index == 1 ? "the first archive's window" : "another archive's window"
            let browser = browserWindow(session), glance = glanceWindow(session)
            let host = window(session), sheet = host?.attachedSheet
            let isPrompt = sheet.map(Self.isPrompt) ?? false
            if browser != nil, glance != nil { fault(.shownOnce, "\(name) is in more than one window") }
            // The welcome stays under a sheet, until that's answered, and until it's clear that the archive opens.
            if browser != nil, session.browser != nil, let welcome, welcome.attachedSheet == nil { fault(.shownOnce, "the welcome is beside \(name) (\(place))") }
            if browser != nil, !session.usesBrowserWindow { fault(.noEmptyWindow, "\(place) is empty") }
            if glance != nil, session.browser == nil, !session.isOpening, session.openFailure == nil { fault(.noEmptyWindow, "Glance is empty (\(place))") }
            if session.glance.isShown, glance == nil { fault(.openArchiveIsShown, "Glance is taken to be on screen, and isn't (\(name))") }
            if session.browser != nil, host == nil || host === welcome, let item, !aside.contains(item), !either.contains(item), !wanted.contains(item) {
                fault(.closedArchiveIsGone, "\(name) is still held without a window")
            }
            // What waits for an answer.
            func asks(_ what: String, isSeen: Bool) {
                hasReason = true
                if !isSeen { fault(.questionsAreSeen, "\(what) for \(name) waits where nobody can see it (\(place))") }
            }
            if session.openFailure != nil { asks("why it can't be opened", isSeen: sheet != nil) }
            if session.passwords.question != nil { asks("the password", isSeen: glance != nil || sheet != nil) }
            if session.packRequest != nil { asks("a Pack sheet", isSeen: sheet != nil) }
            else if !session.packRequests.isEmpty { asks("a Pack request", isSeen: false) }
            if isPrompt { hasReason = true }
            if let sheet, !isPrompt, session.openFailure == nil, session.passwords.question == nil, session.packRequest == nil,
               session.cloudDownload == nil, session.browser?.editSession.notice == nil {
                fault(.noStaleSheet, "a sheet that asks nothing is on \(name) (\(place), \(type(of: sheet)))")
            }
            if session.isOpening, session.passwords.question == nil { fault(.settles, "\(name) never opens") }
            if isRunning(session), session.passwords.question == nil { fault(.settles, "a step never ends in \(name)") }
            if index > 0, host == nil, !aside.contains(where: { $0 == item }), !(session.browser?.asksBeforeClosing ?? false) {
                fault(.noLeftoverSession, "\(name) has no window and nothing to do, but Stow keeps it\(session.hasLifetimeWork ? " as work" : "")")
            }
            // The title bar, in full windows.
            if let browser, let model = session.browser, glance == nil {
                if browser.title != model.title { fault(.titleBarIsTheArchives, "the title is “\(browser.title)” for \(name)") }
                if (browser.toolbar?.items.count ?? 0) < 2 { fault(.titleBarIsTheArchives, "\(name) has no toolbar (\(place))") }
            }
            if let host, host !== welcome, session.browser?.arrivesAfterWait == true, Self.shows("Opening “", in: host) {
                fault(.openingCardGoes, "“Opening…” stays over \(name) (\(place))")
            }
        }
        if app.isBusy || app.hasLifetimeWork, !hasReason {
            fault(.busyOnlyWithWork, "Stow takes itself to be at work\(app.isBusy ? " and refuses to quit" : "")")
        }
        let owned = app.archiveSessions.flatMap { [$0.archiveWindow, $0.glance.window] }.compactMap(\.self)
        for window in Self.scene("archive") + Self.scene("glance") where Self.isOut(window) && !owned.contains(where: { $0 === window }) {
            fault(.noOrphanWindow, "a window of no archive is open: “\(window.title)”")
        }
        for item in Item.allCases where !either.contains(item) {
            let session = session(item)
            let isShown = session.map { glanceWindow($0) != nil || browserWindow($0) != nil } ?? false
            if wanted.contains(item), !isShown { fault(.openArchiveIsShown, "“\(item.rawValue)” was opened, and isn't on screen") }
            let isWaiting = waiting.contains(item) && session.map { $0.packRequest != nil } == true
            if !wanted.contains(item), !aside.contains(item), isShown, !isWaiting { fault(.closedArchiveIsGone, "“\(item.rawValue)” was closed, and is on screen") }
        }
        for item in Item.allCases {
            let count = access[item] ?? 0, isOpen = app.archiveSessions.contains { self.item(of: $0) == item && $0.browser != nil }
            // One that's asking for its password has been given it already.
            if session(item)?.isOpening == true { continue }
            // A step that goes on after its window has closed still needs it.
            if !isOpen, count == 1, app.isBusy { continue }
            if count != (isOpen ? 1 : 0) { fault(.accessGoesWithTheArchive, "“\(item.rawValue)” is \(isOpen ? "open" : "closed"), with access given \(count) times") }
        }
        let requests = app.archiveSessions.flatMap(\.packRequests).compactMap(\.origins.first)
        for (source, state) in packs where [.waiting, .shown].contains(state) && !requests.contains(source) {
            fault(.packRequestsAreKept, "the Pack sheet for \(source.lastPathComponent) \(state == .shown ? "went without being cancelled" : "never came up")")
        }
        if keptToolbars > 0 { fault(.toolbarGoesBeforeTheArchive, "\(keptToolbars) windows closed with a toolbar and without its archive") }
        for session in app.archiveSessions {
            if let browser = session.browser, let shown = glanceWindow(session) ?? browserWindow(session), browser.editingWindow !== shown {
                fault(.asksInItsWindow, "“\(browser.title)” takes \(browser.editingWindow?.identifier?.rawValue ?? "no window") for its own, and is in \(shown.identifier?.rawValue ?? "another")")
            }
        }
        if closed {
            for folder in extracted where FileManager.default.fileExists(atPath: folder.path) { fault(.extractedFilesGo, folder.lastPathComponent) }
        }
        return found
    }

    /// Whether something in the window is called this, as an assistive app would find it.
    private static func shows(_ name: String, in window: NSWindow) -> Bool {
        func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
        }
        func find(_ element: AXUIElement, _ depth: Int) -> Bool {
            if (copy(element, kAXDescriptionAttribute) as? String)?.hasPrefix(name) == true { return true }
            guard depth < 40 else { return false }
            return (copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains { find($0, depth + 1) }
        }
        let windows = copy(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.first { copy($0, kAXIdentifierAttribute) as? String == window.identifier?.rawValue }.map { find($0, 0) } ?? false
    }

    // MARK: Running

    func run(_ steps: [Step]) async throws -> Outcome {
        try await startOver()
        var outcome = Outcome()
        try await play(steps, &outcome)
        try await check(&outcome, "at the end")
        if outcome.faults.isEmpty {
            try await closeEverything(&outcome)
        }
        if outcome.faults.isEmpty {
            try await check(&outcome, "once everything is closed", closed: true)
        }
        if outcome.faults.isEmpty { try await tryAgain(&outcome) }
        return outcome
    }

    /// The same steps with `a` opened first and opened beside another.
    func compare(_ steps: [Step]) async throws -> Outcome {
        var outcome = Outcome(), pictures: [String] = [], performed: [[Step]] = [], moments: [[String]] = []
        hadDialog = false
        for order in [[Item.a, .b], [.b, .a]] {
            try await startOver()
            var one = Outcome()
            // `a` is the last one used either way.
            try await play((order + [.a]).map { Step(action: .open, item: $0) }, &one)
            try await play(steps, &one)
            try await settle()
            var picture = self.picture()
            if let last = pictures.last, last != picture {
                try await pass(.milliseconds(1200))
                picture = self.picture()
            }
            pictures.append(picture)
            outcome.performed = Array(one.performed.dropFirst(3))
            performed.append(outcome.performed)
            moments.append(one.moments)
            outcome.trace += [order[0] == .a ? "opened first" : "opened beside another"] + one.trace.dropFirst(3).map { "  \($0)" } + ["  at the end   [\(state())]", "  \(picture)"]
        }
        // With a Pack sheet on `a`, the question about its changes goes on the other window if that's in front, and is
        // a dialog if it isn't. Which one is in front is what differs here.
        // And 60 ms after a step a sheet is up in one and not yet in the other: an Esc has nothing to act on, and
        // a window that closes goes, where it would have stayed under the sheet.
        let isRace = (performed[0] != performed[1] || moments[0] != moments[1]) && steps.contains { $0.pause != .settled }
        if pictures[0] != pictures[1], !hadDialog, !isRace {
            outcome.faults = [Fault(rule: .sameInEveryWindow, what: "opened first: \(pictures[0]); beside another: \(pictures[1])")]
        }
        return outcome
    }

    /// What a person sees of each archive, without which window it's in.
    private func picture() -> String {
        var parts = [Item.a, .b].map { item -> String in
            guard let session = session(item) else { return "\(item.rawValue) closed" }
            var words = [item.rawValue]
            let browser = browserWindow(session), glance = glanceWindow(session)
            words.append(glance != nil ? "in Glance" : browser != nil ? "in the Browser" : "put aside")
            if session.browser?.editSession.isEdited == true { words.append("edited") }
            if isRunning(session) { words.append("running") }
            if session.passwords.question != nil { words.append("asks for a password") }
            if let sheet = window(session)?.attachedSheet { words.append(Self.isPrompt(sheet) ? "with a question" : "with a sheet") }
            if let browser {
                let mask = browser.styleMask.intersection([.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]).rawValue
                words.append("(“\(browser.title)”, \(browser.titlebarAppearsTransparent ? "clear" : "opaque") title bar, title \(browser.titleVisibility.rawValue), style \(mask) \(browser.toolbarStyle.rawValue), \(browser.toolbar?.items.count ?? 0) toolbar items, tabs \(browser.tabbingMode.rawValue))")
            }
            return words.joined(separator: " ")
        }
        parts.append("Pack sheets: \(app.archiveSessions.reduce(0) { $0 + $1.packRequests.count })")
        parts.append(app.isBusy ? "busy" : app.hasLifetimeWork ? "at work" : "idle")
        return parts.joined(separator: ", ")
    }

    private func play(_ steps: [Step], _ outcome: inout Outcome) async throws {
        var hasSettled = true
        for step in steps {
            let from = state()
            if !hasSettled { outcome.moments.append(picture()) }
            guard perform(step) else { continue }
            hasSettled = step.pause == .settled
            guardAccess()
            hide()
            outcome.performed.append(step)
            outcome.trace.append("\(step)   [\(from)]")
            if isLogging { print("WINDOWS   \(outcome.trace.last ?? "")") }
            switch step.pause {
            // Clicks, keys and what Finder sends each get a pass of the run loop of their own.
            case .none: await Self.nextPass()
            case .turn: await Task.yield()
            case .milliseconds(let count): try await pass(.milliseconds(count))
            case .settled: try await settle()
            case .asked:
                let end = ContinuousClock.now + .seconds(3)
                while !app.archiveSessions.contains(where: { $0.browser != nil && $0.passwords.question != nil }), ContinuousClock.now < end { await Task.yield() }
            }
        }
    }

    private static func nextPass() async {
        await withCheckedContinuation { done in RunLoop.main.perform { done.resume() } }
    }

    /// A fault is one that's still there after a while.
    private func check(_ outcome: inout Outcome, _ when: String, closed: Bool = false) async throws {
        let settled = try await settle()
        var found = faults(closed: closed)
        if !found.isEmpty || !settled {
            try await pass(.milliseconds(1200))
            let after = faults(closed: closed)
            found = after.filter { fault in found.contains { $0.rule == fault.rule } || !settled }
            if !settled, found.isEmpty, try await !settle() { found.append(Fault(rule: .settles, what: "something keeps changing")) }
        }
        outcome.trace.append("\(when)   [\(state())]")
        outcome.faults += found
    }

    /// As a person closes everything: answer what's asked, close what's on screen, and open what was put
    /// aside to close it too.
    private func closeEverything(_ outcome: inout Outcome) async throws {
        func leftovers() -> [Fault] { faults().filter { [.noEmptyWindow, .shownOnce, .noOrphanWindow].contains($0.rule) } }
        for _ in 0..<24 {
            try await settle(for: .milliseconds(120))
            if !leftovers().isEmpty {
                try await pass(.milliseconds(1200))
                outcome.faults = leftovers()
                if !outcome.faults.isEmpty {
                    outcome.trace.append("while closing everything   [\(state())]")
                    return
                }
            }
            let sessions = app.archiveSessions
            if let session = sessions.first(where: { window($0)?.attachedSheet != nil || $0.passwords.question != nil }), let window = window(session) {
                let isSave = window.attachedSheet.map(Self.isPrompt) ?? false
                _ = reply(session, in: window, agrees: isSave)
            } else if let session = sessions.first(where: { glanceWindow($0) != nil || browserWindow($0) != nil }) {
                if isRunning(session) { session.browser?.cancelActivity() }
                else if session.browser != nil, session.browser?.isListing != true { session.closeArchive() }
                else if let window = window(session) { WindowCloseCommand.shared.perform(in: window, app: session) }
            } else if let put = sessions.first(where: { $0.browser != nil }), let item = item(of: put), let url = urls[item] {
                app.openPreferred(url)
            } else if let welcome, WindowCloseCommand.canClose(welcome) {
                WindowCloseCommand.shared.perform(in: welcome, app: app)
            } else {
                break
            }
        }
        (wanted, aside, either, closing, waiting) = ([], [], [], [], [])
        for (source, _) in packs { packs[source] = .ended }
    }

    private func tryAgain(_ outcome: inout Outcome) async throws {
        app.openPreferred(try #require(urls[.a]))
        guardAccess()
        wanted = [.a]
        var again = Outcome()
        try await check(&again, "opened again")
        guard !again.faults.isEmpty else { return }
        outcome.faults += again.faults.map { Fault(rule: .stillWorks, what: "opening an archive afterwards: \($0)") }
        outcome.trace += again.trace
    }

    /// By force where it takes that, so one sequence says nothing about the next.
    private func startOver() async throws {
        (wanted, aside, either, closing, waiting, stepping, packs, quitting) = ([], [], [], [], [], [:], [:], false)
        for round in 0..<8 {
            for session in app.archiveSessions {
                if let question = session.passwords.question { session.passwords.answer(nil, to: question.id) }
                session.openFailure = nil
                session.browser?.cancelActivity()
                session.browser?.editSession.discardChanges()
                while session.packRequest != nil { session.packRequest = nil }
                session.cancelOpening()
                for window in [window(session), browserWindow(session)].compactMap(\.self) {
                    if let sheet = window.attachedSheet, !Self.isPrompt(sheet) || round > 2 { window.endSheet(sheet) }
                    else if let sheet = window.attachedSheet { _ = Self.key("d", 2, .command, in: sheet) }
                }
                session.glance.close()
                if session.browser != nil { session.closeArchive() }
            }
            // Stow closes its windows itself, if it can.
            for _ in 0..<(round == 0 ? 20 : 4) where !isAsAtTheStart { try await pass(.milliseconds(20)) }
            for session in app.archiveSessions { browserWindow(session)?.close() }
            for window in Self.scene("archive") + Self.scene("glance") + Self.scene("welcome") where window.isVisible { window.close() }
            if round > 0 { app.additionalSessions.removeAll { round > 2 || !$0.usesBrowserWindow && !$0.hasLifetimeWork } }
            // Takes back an archive whose window closed on a failed step.
            app.archiveSessions.forEach { $0.prepareToShowMainWindow() }
            try await settle(for: .milliseconds(round == 0 ? 60 : 150), atMost: .seconds(2))
            if isAsAtTheStart { break }
        }
        try #require(isAsAtTheStart, "Stow couldn't be brought back to the start: \(state())")
        access = [:]
        keptToolbars = 0
        extracted = []
        guarded = []
        guardAccess()
        SettingsKeys.setLastWindow(.browser, in: app.presentationDefaults)
    }

    private var isAsAtTheStart: Bool {
        app.archiveSessions.count == 1 && !app.usesBrowserWindow && !app.glance.isShown && app.packRequests.isEmpty
            && !app.hasLifetimeWork && !["archive", "glance"].contains { !Self.scene($0).filter(Self.isOut).isEmpty }
    }

    /// The same fault with as few steps as possible, and with time to settle after each if it needs no
    /// certain moment. In no more than `limit` runs, which take a few seconds each.
    func shortened(_ found: Outcome, keeping rule: Rule, within limit: Int,
                   _ run: (Desk, [Step]) async throws -> Outcome) async throws -> (result: Outcome, timing: String) {
        var best = found, runs = 0
        func fails(_ steps: [Step], tries: Int = 1) async throws -> Outcome? {
            for _ in 0..<tries where runs < limit {
                runs += 1
                print("WINDOWS   again: \(Step.text(steps))")
                let outcome = try await run(self, steps)
                if outcome.faults.contains(where: { $0.rule == rule }) { return outcome }
            }
            return nil
        }
        guard let again = try await fails(found.performed, tries: 3) else { return (found, "rarely, not again in \(runs) runs") }
        best = again
        var size = max(1, best.performed.count / 2)
        while true {
            var start = 0, isShorter = false
            while start < best.performed.count {
                var candidate = best.performed
                candidate.removeSubrange(start..<min(start + size, candidate.count))
                if !candidate.isEmpty, let outcome = try await fails(candidate) { (best, isShorter) = (outcome, true) } else { start += size }
            }
            if size == 1, !isShorter { break }
            size = max(1, size / 2)
        }
        for index in best.performed.indices where best.performed[index].pause != .settled {
            var candidate = best.performed
            candidate[index].pause = .settled
            if let outcome = try await fails(candidate), outcome.performed.count == candidate.count { best = outcome }
        }
        guard best.performed.contains(where: { $0.pause != .settled }) else { return (best, "with any time in between") }
        return (best, runs < limit ? "only with these pauses" : "maybe only with these pauses, as short as it got in \(runs) runs")
    }
}

private extension SettingsKeys {
    static func setLastWindow(_ window: ArchiveWindow, in store: UserDefaults) { store.set(window.rawValue, forKey: lastArchiveWindow) }
}
