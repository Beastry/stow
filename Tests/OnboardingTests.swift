import AppKit
import Testing
@testable import Stow

@Suite("Onboarding")
struct OnboardingTests {
    private func withStore(_ body: (UserDefaults) throws -> Void) throws {
        let name = "OnboardingTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        try body(store)
    }

    @Test func showsOnFirstLaunch() throws {
        try withStore { store in
            #expect(Onboarding.shouldShowAutomatically(defaults: store, arguments: ["Stow"],
                                                       environment: [:], testCaseClassPresent: false))
        }
    }

    @Test func notAfterCompletion() throws {
        try withStore { store in
            Onboarding.markCompleted(in: store)
            #expect(store.bool(forKey: "onboarding.completed"))
            #expect(!Onboarding.shouldShowAutomatically(defaults: store, arguments: ["Stow"],
                                                        environment: [:], testCaseClassPresent: false))
        }
    }

    @Test func notInDemoScenes() throws {
        try withStore { store in
            for scene in ["grid", "onboarding"] {
                #expect(!Onboarding.shouldShowAutomatically(defaults: store, arguments: ["Stow", "-StowScene", scene],
                                                            environment: [:], testCaseClassPresent: false))
            }
        }
    }

    @Test func notInTestHosts() throws {
        try withStore { store in
            #expect(!Onboarding.shouldShowAutomatically(defaults: store, arguments: ["Stow"],
                environment: ["XCTestConfigurationFilePath": "/tmp/tests.xctestconfiguration"], testCaseClassPresent: false))
            #expect(!Onboarding.shouldShowAutomatically(defaults: store, arguments: ["Stow"],
                                                        environment: [:], testCaseClassPresent: true))
        }
    }

    @Test func resetPreservesCompletion() throws {
        try withStore { store in
            #expect(!SettingsKeys.resettable.contains { $0.key == "onboarding.completed" })
            Onboarding.markCompleted(in: store)
            store.set("dark", forKey: SettingsKeys.appearance)
            SettingsKeys.reset(in: store)
            #expect(store.object(forKey: SettingsKeys.appearance) == nil)
            #expect(store.bool(forKey: "onboarding.completed"))
        }
    }

    @Test func fileTypeSummaryComposesOneList() {
        #expect(Onboarding.fileTypeSummary(["ZIP"]) == "Opening with Stow now: ZIP")
        #expect(Onboarding.fileTypeSummary(["ZIP", "RAR", "7Z"]) == "Opening with Stow now: ZIP, RAR, and 7Z")
        #expect(Onboarding.fileTypeSummary(["ZIP", "RAR", "7Z", "TAR"]) == "Opening with Stow now: ZIP, RAR, 7Z, and 1 more")
        #expect(Onboarding.fileTypeSummary(["ZIP", "RAR", "7Z", "TAR", "GZIP"]) == "Opening with Stow now: ZIP, RAR, 7Z, and 2 more")
        #expect(Onboarding.fileTypeSummary([]) == "No everyday file types open with Stow yet.")
    }

    @Test func checklistOrderAndLabels() {
        #expect(OnboardingStep.allCases.map(\.rawValue) == ["archives", "fileTypes", "finder", "tray"])
        #expect(OnboardingStep.allCases.allSatisfy { !$0.title.isEmpty && !$0.detail.isEmpty && !$0.systemImage.isEmpty })
    }
}

/// The real window, opened by the app that hosts the tests.
@Suite("Onboarding window", .serialized)
@MainActor
struct OnboardingWindowTests {
    private func openWindow() async throws -> NSWindow {
        OnboardingRouter.shared.open()
        try await wait { self.window?.isVisible == true }
        return try #require(window)
    }

    private var window: NSWindow? {
        NSApp.windows.first { ClosedWindows.scene(of: $0) == "onboarding" }
    }

    private func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(done())
    }

    /// Runs `body` with the host's own first-run state put back afterwards.
    private func keepingCompletion(_ body: () async throws -> Void) async throws {
        let saved = UserDefaults.standard.object(forKey: Onboarding.completedKey)
        defer { UserDefaults.standard.set(saved, forKey: Onboarding.completedKey) }
        try await body()
    }

    /// The heading says the title, so the title bar doesn't; the window still has it.
    @Test func theTitleIsKeptButNotShown() async throws {
        try await keepingCompletion {
            let window = try await openWindow()
            defer { window.close() }
            #expect(window.title == "Welcome to Stow")
            #expect(window.titleVisibility == .hidden)
        }
    }

    /// Get Started is the only button that closes the window; Return and Escape both do what it does.
    @Test(arguments: [("\r", UInt16(36)), ("\u{1b}", UInt16(53))])
    func returnAndEscapeFinish(characters: String, keyCode: UInt16) async throws {
        try await keepingCompletion {
            let window = try await openWindow()
            defer { window.close() }
            UserDefaults.standard.removeObject(forKey: Onboarding.completedKey)
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, characters: characters,
                                                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
            #expect(window.performKeyEquivalent(with: key))
            try await wait { !window.isVisible }
            #expect(UserDefaults.standard.bool(forKey: Onboarding.completedKey))
        }
    }
}
