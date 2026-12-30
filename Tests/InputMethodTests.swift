import AppKit
import SwiftUI
import Testing
@testable import Stow

/// Passwords and names typed with an input method (#38, item 8). The word that's being composed is marked
/// text: on screen, but not typed yet.
@Suite("Input methods", .serialized)
@MainActor
struct InputMethodTests {
    enum Place: CaseIterable { case question, card, pack, rule, preset }

    private static let anywhere = NSRange(location: NSNotFound, length: 0)

    /// One of the windows that ask for a password or a name, with the keyboard in that field.
    @MainActor
    private final class Bench {
        let window: TestWindow
        let editor: NSTextView
        /// What the window's button handed on: nil for Cancel.
        private(set) var answers: [String?] { get { box.answers } set { box.answers = newValue } }
        private let box: Box
        private let settings: TestSettings
        private let close: () -> Void

        private final class Box { var answers: [String?] = [] }

        init(_ place: Place, shown: Bool = true) async throws {
            let box = Box()
            self.box = box
            settings = TestSettings([SettingsKeys.showPassword: shown])
            let question = PasswordPrompt.Question(archiveName: "Harbor.7z", purpose: .open, isRetry: false)
            let draft = ArchiveDraft(), prompt = PasswordPrompt()
            let suite = "InputMethodTests.\(UUID().uuidString)"
            let store = try #require(UserDefaults(suiteName: suite))
            close = { draft.close(); store.removePersistentDomain(forName: suite) }
            var prompted: String? = "Password"
            let view: AnyView
            switch place {
            case .question:
                view = AnyView(PasswordSheet(question: question) { box.answers.append($0) })
            case .card:
                view = AnyView(Color.clear.inWindowPasswordCard(prompt))
                Task { box.answers.append(await prompt.ask(question)) }
            case .pack:
                var options = PackOptions()
                options.setCustomFormat(.sevenZip)
                options.usesPassword = true
                draft.configuration = .init(options: options, name: "Harbor", overrides: [:])
                view = AnyView(PackSheet(request: PackRequest(files: SampleArchive.packCandidates), draft: draft).environment(AppState()))
            case .rule:
                prompted = nil // it's the only field
                view = AnyView(ExclusionRuleEditor(rule: .init(kind: .name, pattern: ""), exclusions: .init(), isNew: true) {
                    box.answers.append($0.rules.last?.pattern)
                })
            case .preset:
                prompted = String(localized: "Client Delivery")
                view = AnyView(PackPresetEditor(PackPreset(name: "", settings: .init(PackOptions())), isNew: true, editsOptions: false,
                                                exampleName: "Harbor", store: store) { box.answers.append($0.name) })
            }
            window = TestWindow(view, size: CGSize(width: 580, height: 700))
            try await window.orderIn()
            let window = window
            func field() -> NSTextField? {
                window.descendant(NSTextField.self) {
                    $0.isEditable && ($0 is NSSecureTextField) != shown && (prompted == nil || prompted == ($0.placeholderString ?? $0.placeholderAttributedString?.string))
                }
            }
            try await window.wait("the field shows") { field() != nil }
            window.makeFirstResponder(try #require(field()))
            try await window.settle()
            editor = try #require(window.editor)
        }

        func compose(_ word: String) async throws {
            editor.setMarkedText(word, selectedRange: NSRange(location: word.utf16.count, length: 0), replacementRange: anywhere)
            try await window.settle()
        }

        func type(_ text: String) async throws {
            editor.insertText(text, replacementRange: anywhere)
            try await window.settle()
        }

        func end() {
            window.close()
            settings.close()
            close()
        }
    }

    /// Return and Esc finish and drop the word. Neither submits, and neither closes the window.
    @Test(arguments: Place.allCases)
    func keysAreTheInputMethodsWhileItComposes(in place: Place) async throws {
        let bench = try await Bench(place)
        defer { bench.end() }
        InputMethod.start(finishing: "港口")
        defer { InputMethod.stop() }
        try await bench.type("a")
        try await bench.compose("gang kou")
        try #require(bench.editor.hasMarkedText())
        try await bench.window.press(.enter)
        #expect(bench.editor.string == "a港口" && bench.answers.isEmpty)
        try await bench.compose("gang")
        try await bench.window.press(.escape)
        #expect(bench.editor.string == "a港口" && !bench.editor.hasMarkedText() && bench.answers.isEmpty)
        #expect(bench.window.editor === bench.editor)
        // Now they're the window's again. Pack would ask for a folder.
        guard place != .pack else { return }
        try await bench.window.press(.enter)
        #expect(bench.answers == ["a港口"])
    }

    /// A hidden password can't be composed: macOS keeps input methods out of it. What's typed arrives whole.
    @Test(arguments: [Place.question, .card])
    func aHiddenPasswordHasNoMarkedText(in place: Place) async throws {
        let bench = try await Bench(place, shown: false)
        defer { bench.end() }
        try await bench.type("a")
        try await bench.compose("gang")
        #expect(!bench.editor.hasMarkedText() && bench.answers.isEmpty)
        try await bench.type("港口")
        try await bench.window.press(.enter)
        #expect(bench.answers == ["a港口"])
    }

    /// A click on the button doesn't end the word. What's on screen counts, not only what came before it.
    @Test(arguments: [Place.question, .card, .rule, .preset])
    func aButtonTakesTheWordThatsStillComposed(in place: Place) async throws {
        let bench = try await Bench(place)
        defer { bench.end() }
        try await bench.type("a")
        try await bench.compose("gang")
        try bench.window.pressDefaultButton()
        try await bench.window.settle()
        #expect(bench.answers == ["agang"])
    }

    /// An archive locked with less than the password on screen can't be opened again by whoever made it.
    @Test(.enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
    func anArchiveIsLockedWithThePasswordOnScreen() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let source = folder.url.appending(path: "a.txt"), out = folder.url.appending(path: "Out")
        try Data("a".utf8).write(to: source)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let settings = TestSettings([SettingsKeys.showPassword: true])
        defer { settings.close() }
        var options = PackOptions()
        options.setCustomFormat(.sevenZip)
        options.usesPassword = true
        options.encryptFilenames = true
        let draft = ArchiveDraft(), app = AppState()
        defer { draft.close() }
        draft.configuration = .init(options: options, name: "Harbor", overrides: [:], folder: try .init(remembering: out))
        var request = try await PackRequest.gather([source], exclusions: .init())
        request.suggestedNameOverride = "Harbor"
        let window = TestWindow(PackSheet(request: request, draft: draft).environment(app), size: CGSize(width: 580, height: 700))
        defer { window.close() }
        try await window.orderIn()
        func field() -> NSTextField? { window.descendant(NSTextField.self) { $0.isEditable && $0.placeholderString == "Password" } }
        try await window.wait("the password field shows") { field() != nil }
        window.makeFirstResponder(try #require(field()))
        try await window.settle()
        let editor = try #require(window.editor)
        editor.insertText("harbor", replacementRange: Self.anywhere)
        editor.setMarkedText("gang", selectedRange: NSRange(location: 4, length: 0), replacementRange: Self.anywhere)
        try await window.settle()
        try window.pressDefaultButton()
        let archive = out.appending(path: "Harbor.7z")
        let deadline = ContinuousClock.now + .seconds(20)
        while !FileManager.default.fileExists(atPath: archive.path) || app.packing.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await ArchiveEngine.shared.list(archive, password: "harborgang").entries.count == 1)
    }

    /// The name in the title bar of an archive that's being put together, when Create is clicked.
    @Test func aDraftIsNamedAsItsTitleBarShows() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let source = folder.url.appending(path: "a.txt")
        try Data("a".utf8).write(to: source)
        let draft = ArchiveDraft()
        defer { draft.close() }
        await draft.add([source])
        draft.name = "Harbor"
        @Bindable var binding = draft
        let window = TestWindow(TextField("Name", text: $binding.name), size: CGSize(width: 300, height: 60))
        defer { window.close() }
        try await window.orderIn()
        window.makeFirstResponder(try #require(window.descendant(NSTextField.self)))
        try await window.settle()
        let editor = try #require(window.editor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.setMarkedText("gang", selectedRange: NSRange(location: 4, length: 0), replacementRange: Self.anywhere)
        try await window.settle()
        await draft.prepareSave()?.value
        #expect(draft.packRequest?.suggestedName == "Harborgang")
    }
}

/// A file's name in an open archive, typed with an input method. Its field is AppKit's, inside views that take
/// keys too.
@Suite("Input methods in a file's name", .serialized)
@MainActor
struct InputMethodRenameTests {
    private static let anywhere = NSRange(location: NSNotFound, length: 0)

    private func renaming(in place: KeyboardFocusTests.Place) async throws -> (BrowsingWindow, NSTextView) {
        let browsing = try await BrowsingWindow(["a.txt", "b.txt", "c.txt"], in: place)
        browsing.model.select(["a.txt"])
        browsing.model.beginRename(try #require(browsing.model.archive.entry(at: "a.txt")))
        try await browsing.window.wait("the name has the keyboard") { browsing.window.isEditingText }
        return (browsing, try #require(browsing.window.editor))
    }

    private func compose(_ word: String, in editor: NSTextView, _ window: TestWindow) async throws {
        editor.setMarkedText(word, selectedRange: NSRange(location: word.utf16.count, length: 0), replacementRange: Self.anywhere)
        try await window.settle()
    }

    /// Esc drops the word that's being composed, not the whole new name. The next Esc drops that.
    @Test(arguments: KeyboardFocusTests.Place.allCases)
    func escDropsTheWordAndNotTheName(place: KeyboardFocusTests.Place) async throws {
        let (browsing, editor) = try await renaming(in: place), model = browsing.model, window = browsing.window
        defer { browsing.close() }
        InputMethod.start(finishing: "港口")
        defer { InputMethod.stop() }
        try await compose("gang kou", in: editor, window)
        try #require(editor.hasMarkedText())
        try await window.press(.enter)
        #expect(model.renamingPath == "a.txt" && editor.string == "港口.txt")
        try await compose("gang", in: editor, window)
        try await window.press(.escape)
        #expect(model.renamingPath == "a.txt" && editor.string == "港口.txt" && !editor.hasMarkedText())
        #expect(window.editor === editor && model.renameText == "港口.txt")
        try await window.press(.escape)
        #expect(model.renamingPath == nil && model.archive.entry(at: "a.txt") != nil && model.selection == ["a.txt"])
    }

    /// The arrows choose among an input method's words, and move the cursor in the name. The files stay as they are.
    @Test(arguments: KeyboardFocusTests.Place.allCases)
    func arrowsBelongToTheName(place: KeyboardFocusTests.Place) async throws {
        let (browsing, editor) = try await renaming(in: place), model = browsing.model, window = browsing.window
        defer { browsing.close() }
        try await window.press(.right)
        #expect(editor.selectedRange() == NSRange(location: 1, length: 0), "\(editor.selectedRange())")
        try await window.press(.left)
        #expect(editor.selectedRange() == NSRange(location: 0, length: 0), "\(editor.selectedRange())")
        try await window.press(.down)
        try await window.press(.end)
        #expect(model.renamingPath == "a.txt" && model.selection == ["a.txt"] && window.editor === editor)
    }

    /// The Tray shows a preview for Space, but the name of a new folder has spaces.
    @Test func aSpaceIsTypedInTheNameOfATrayFolder() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "a.txt"), settings = TestSettings([:])
        try Data("a".utf8).write(to: file)
        defer { settings.close() }
        let tray = TrayController(monitorsSystemEvents: false)
        defer { tray.collectingName = nil; tray.hide() }
        tray.add([file])
        tray.collectingName = "New"
        let window = TestWindow(TrayView(tray: tray).environment(AppState()), size: CGSize(width: 348, height: 488))
        defer { window.close() }
        try await window.orderIn()
        window.makeFirstResponder(try #require(window.descendant(NSTextField.self) { $0.isEditable }))
        try await window.settle()
        let editor = try #require(window.editor)
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        for key in [TestWindow.Key.space, .character("b")] { try await window.press(key) }
        #expect(tray.collectingName == "New b", "\(tray.collectingName ?? "none")")
    }

    /// A click on the files takes the name as it's on screen, the word that's still composed included.
    @Test(arguments: [KeyboardFocusTests.Place.list, .glanceList])
    func aClickElsewhereTakesTheWordThatsStillComposed(place: KeyboardFocusTests.Place) async throws {
        let (browsing, editor) = try await renaming(in: place), model = browsing.model
        defer { browsing.close() }
        try await compose("gang", in: editor, browsing.window)
        #expect(editor.string == "gang.txt")
        try await browsing.window.click(try browsing.point(of: 2))
        #expect(model.renamingPath == nil && model.archive.entry(at: "gang.txt") != nil, "\(model.archive.files.map(\.path))")
    }
}

/// Stands in for Pinyin or Kana, which tests can't turn on: while a word is composed, Return finishes it and
/// Esc drops it, and nobody else gets the key.
@MainActor
private enum InputMethod {
    private static var word = ""
    private static var original: IMP?
    private static let selector = #selector(NSTextInputContext.handleEvent(_:))

    static func start(finishing word: String) {
        self.word = word
        guard original == nil, let method = class_getInstanceMethod(NSTextInputContext.self, selector) else { return }
        typealias Handle = @convention(c) (NSTextInputContext, Selector, NSEvent) -> Bool
        let handle = unsafeBitCast(method_getImplementation(method), to: Handle.self)
        let selector = selector
        let block: @convention(block) (NSTextInputContext, NSEvent) -> Bool = { context, event in
            MainActor.assumeIsolated {
                let anywhere = NSRange(location: NSNotFound, length: 0)
                guard event.type == .keyDown, let editor = context.client as? NSTextView, editor.hasMarkedText() else {
                    return handle(context, selector, event)
                }
                switch event.keyCode {
                case 36: editor.insertText(self.word, replacementRange: anywhere)
                case 53: editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: anywhere)
                default: return handle(context, selector, event)
                }
                return true
            }
        }
        original = method_setImplementation(method, imp_implementationWithBlock(block))
    }

    static func stop() {
        guard let original, let method = class_getInstanceMethod(NSTextInputContext.self, selector) else { return }
        method_setImplementation(method, original)
        self.original = nil
    }
}

extension VaultTests {
    /// The archive keeps its password, so the one that's saved for it has to be the one that was on screen.
    @Suite("Input methods in a saved password", .serialized)
    @MainActor
    struct SavedPasswordInputTests {
        /// Hidden before the word is done, the word went without a trace: only dots are left to see.
        @Test(arguments: [false, true])
        func savingTakesTheWordThatsStillComposed(hiddenFirst: Bool) async throws {
            let previous = ArchivePasswordVault.store, store = SampleStore("a.zip"), entry = SampleStore.entry("a.zip")
            ArchivePasswordVault.store = store
            let settings = TestSettings([SettingsKeys.showPassword: true])
            defer { settings.close(); ArchivePasswordVault.store = previous; SavedPasswords.shared.load() }
            let window = TestWindow(SavedPasswordEditor(entry), size: CGSize(width: 460, height: 420))
            defer { window.close() }
            try await window.orderIn()
            func field() -> NSTextField? {
                window.descendant(NSTextField.self) {
                    $0.isEditable && ($0.placeholderString ?? $0.placeholderAttributedString?.string) == String(localized: "Unchanged")
                }
            }
            try await window.wait("the password field shows") { field() != nil }
            window.makeFirstResponder(try #require(field()))
            try await window.settle()
            let editor = try #require(window.editor), anywhere = NSRange(location: NSNotFound, length: 0)
            editor.insertText("a", replacementRange: anywhere)
            editor.setMarkedText("gang", selectedRange: NSRange(location: 4, length: 0), replacementRange: anywhere)
            try await window.settle()
            if hiddenFirst {
                try #require(window.descendant(NSSwitch.self)).performClick(nil)
                try await window.settle()
            }
            try window.pressDefaultButton()
            #expect(store.password(for: entry.identity) == "agang")
        }
    }
}
