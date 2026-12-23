import AppKit
import Testing
@testable import Stow

@MainActor
@Suite("Tray enablement and lifetime", .serialized)
struct TrayLifecycleTests {
    @Test func delayedPresentationKeepsQuitConfirmationAboveItsParent() {
        let parent = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let alert = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        #expect(ApplicationLifecycle.foregroundSurface(for: parent, modal: alert) === alert)
        #expect(ApplicationLifecycle.foregroundSurface(for: parent, modal: nil) === parent)
    }

    @Test func explicitWindowRequestSelectsOnlyItsOwnVisibleScene() {
        let main = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let settings = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        main.identifier = NSUserInterfaceItemIdentifier("main-instance")
        settings.identifier = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")
        main.orderFrontRegardless()
        settings.orderFrontRegardless()
        defer { main.orderOut(nil); settings.orderOut(nil) }
        #expect(ApplicationLifecycle.window(for: "main", in: [settings, main]) === main)
        #expect(ApplicationLifecycle.window(for: "com_apple_SwiftUI_Settings_window", in: [main, settings]) === settings)
        #expect(ApplicationLifecycle.window(for: "creation", in: [settings, main]) == nil)
        main.orderOut(nil)
        #expect(ApplicationLifecycle.window(for: "main", in: [settings, main]) == nil)
    }

    private func store() -> (UserDefaults, String) {
        let name = "TrayLifecycleTests.\(UUID())"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func migrationSeparatesOldDefaultsFromNewInstallsAndReset() {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        // Registered old defaults do not prove the application was previously installed.
        settings.register(defaults: [SettingsKeys.trayMenuBarIcon: true, SettingsKeys.trayShowWhileDragging: true])
        SettingsKeys.migrateTray(in: settings, persistent: [:])
        #expect(!SettingsKeys.flag(SettingsKeys.trayEnabled, in: settings))
        SettingsKeys.reset(.pane(.tray), in: settings)
        SettingsKeys.migrateTray(in: settings, persistent: [Onboarding.completedKey: true])
        #expect(!SettingsKeys.flag(SettingsKeys.trayEnabled, in: settings), "Reset must not repeat migration")
    }

    @Test(arguments: [(true, false, true), (false, true, true), (false, false, false)])
    func migrationPreservesExistingAvailability(icon: Bool, drag: Bool, expected: Bool) {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        SettingsKeys.migrateTray(in: settings, persistent: [
            Onboarding.completedKey: true,
            SettingsKeys.trayMenuBarIcon: icon,
            SettingsKeys.trayShowWhileDragging: drag
        ])
        #expect(SettingsKeys.flag(SettingsKeys.trayEnabled, in: settings) == expected)
    }

    @Test func disablingRetainsContentsAndCannotBeUndoneByLateReveal() {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        settings.set(true, forKey: SettingsKeys.trayEnabled)
        settings.set(false, forKey: SettingsKeys.trayMenuBarIcon)
        settings.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        let tray = TrayController(settings: settings)
        tray.add([URL(filePath: "/tmp/retained.txt")])
        tray.show()
        tray.collectingName = "My draft"
        tray.setEnabled(false)
        tray.beginFileDrag()
        tray.show(fromDrag: true)
        #expect(!tray.isShown && !tray.hasMenuBarIcon)
        #expect(tray.collectingName == "My draft" && tray.items.count == 1)
        tray.setEnabled(true)
        #expect(!tray.isShown, "Enable is not an instruction to present")
        tray.show()
        #expect(tray.isShown && tray.items.count == 1)
        tray.hide()
    }

    private func filePasteboard(_ paths: [String]) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("TrayLifecycleTests.\(UUID())"))
        pasteboard.clearContents()
        pasteboard.writeObjects(paths.map { URL(filePath: $0) as NSURL })
        return pasteboard
    }

    @Test func filesDroppedOnTheIconGoIntoTheTrayWithoutBringingItOut() {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        settings.set(true, forKey: SettingsKeys.trayEnabled)
        let tray = TrayController(settings: settings)
        let files = filePasteboard(["/tmp/one.txt", "/tmp/two.txt"])
        defer { files.releaseGlobally() }
        #expect(tray.iconDragEntered(files))
        #expect(tray.dropOnIcon(files))
        #expect(tray.items.count == 2)
        #expect(!tray.isShown, "A drop on the icon adds the files; it doesn't bring the Tray out")

        let text = NSPasteboard(name: NSPasteboard.Name("TrayLifecycleTests.\(UUID())"))
        defer { text.releaseGlobally() }
        text.clearContents()
        text.setString("not a file", forType: .string)
        #expect(!tray.iconAccepts(text), "Only files go into the Tray")
        tray.setEnabled(false)
        #expect(!tray.iconAccepts(files), "A Tray that's off takes nothing")
    }

    @Test func holdingFilesOverTheIconBringsTheTrayOut() async throws {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        settings.set(true, forKey: SettingsKeys.trayEnabled)
        let tray = TrayController(settings: settings, monitorsSystemEvents: false)
        defer { tray.hide() }
        let files = filePasteboard(["/tmp/held.txt"])
        defer { files.releaseGlobally() }
        let delay = TrayRules.springDelay(system: UserDefaults.standard.object(forKey: "com.apple.springing.delay") as? Double)

        #expect(tray.iconDragEntered(files))
        tray.iconDragExited()
        try await Task.sleep(for: delay + .milliseconds(300))
        #expect(!tray.isShown, "Passing over the icon brings nothing out")

        #expect(tray.iconDragEntered(files))
        try await Task.sleep(for: delay + .milliseconds(300))
        #expect(tray.isShown, "Held there, the Tray comes out")
        #expect(tray.items.isEmpty, "Coming out adds nothing until the files are dropped")
    }

    @Test func firstOutsideClickRecoversAMissedDragEnd() throws {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        settings.set(true, forKey: SettingsKeys.trayEnabled)
        let tray = TrayController(settings: settings)
        defer { tray.hide() }
        tray.beginFileDrag()
        tray.show(fromDrag: true)
        tray.isDropTargeted = true
        let monitor = TrayDismissalMonitor()
        monitor.canDismiss = { tray.canDismissAutomatically }
        monitor.outsidePress = { tray.reconcileOutsidePress() }
        monitor.dismiss = { tray.dismissForOutsideInteraction() }
        monitor.mouseReleased = { tray.endFileDrag(overTray: false) }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            monitor.handle(event, local: false)
        }
        #expect(!tray.isShown, "A fresh click must not merely clear yesterday's drag state")
        tray.show()
        let picker = tray.beginRelatedInteraction()
        tray.reconcileOutsidePress()
        tray.dismissForOutsideInteraction()
        #expect(tray.isShown, "Recovering drag state must not clear a picker token")
        tray.endRelatedInteraction(picker)
    }

    @Test func revealingTheDesktopLeavesTheTrayWhereItCameOut() throws {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        settings.set(true, forKey: SettingsKeys.trayEnabled)
        settings.set(false, forKey: SettingsKeys.trayMenuBarIcon)
        settings.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        let tray = TrayController(settings: settings, monitorsSystemEvents: false)
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        tray.show()
        defer { tray.hide() }
        let panel = try #require(NSApp.windows.first { $0 is TrayPanel && !before.contains(ObjectIdentifier($0)) })
        // A click on the wallpaper moves every window that isn't stationary off the screen.
        #expect(panel.collectionBehavior.contains(.stationary))
        #expect(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]))
        #expect(panel.collectionBehavior == TrayController.panelBehavior)
    }

    @Test func idleTrayRebuildsItsPanelAndKeepsItsContentsAndUndo() async throws {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        settings.set(true, forKey: SettingsKeys.trayEnabled)
        let tray = TrayController(settings: settings, monitorsSystemEvents: false)
        tray.add([URL(filePath: "/tmp/one.txt"), URL(filePath: "/tmp/two.txt")])
        let original = tray.items.map(\.id)
        tray.remove(tray.items[0])
        tray.click(tray.items[0], command: false, shift: false)
        tray.show()
        defer { tray.hide() }
        let panel = try #require(NSApp.windows.first { $0 is TrayPanel && tray.isRelatedWindow($0) })
        tray.releaseHiddenPanel()
        #expect(tray.isRelatedWindow(panel))
        let interaction = tray.beginRelatedInteraction()
        tray.hide()
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.isVisible && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!panel.isVisible)
        tray.releaseHiddenPanel()
        #expect(tray.isRelatedWindow(panel))
        tray.endRelatedInteraction(interaction)
        tray.releaseHiddenPanel()
        #expect(!tray.isRelatedWindow(panel))
        #expect(panel.contentView == nil)

        tray.show()
        #expect(tray.isShown && tray.selection == [original[1]])
        tray.undoManager.undo()
        #expect(tray.items.map(\.id) == original)
    }

    @Test func idleGlanceRebuildsItsWindowWithTheSameArchive() throws {
        let app = AppState()
        app.openArchive(named: "Idle.zip")
        let model = try #require(app.browser)
        let glance = app.glance
        glance.show(near: .zero, animated: false)
        let first = try #require(glance.window)
        glance.releaseHiddenWindow()
        #expect(glance.window === first)
        glance.close()
        glance.releaseHiddenWindow()
        #expect(glance.window == nil && first.contentViewController == nil)
        glance.show(near: .zero, animated: false)
        #expect(glance.window?.isVisible == true && glance.window !== first && glance.model === model)
        glance.close()
        glance.releaseHiddenWindow()
    }

    @Test func lifetimeMatrixDoesNotConfuseWindowsWorkAndResidency() {
        #expect(AppLifetime.decide(hasWindow: true, hasWork: false, trayEnabled: false, mayTerminate: true) == .regular)
        #expect(AppLifetime.decide(hasWindow: false, hasWork: true, trayEnabled: false, mayTerminate: true) == .wait)
        #expect(AppLifetime.decide(hasWindow: false, hasWork: true, trayEnabled: true, mayTerminate: true) == .wait)
        #expect(AppLifetime.decide(hasWindow: false, hasWork: false, trayEnabled: true, mayTerminate: true) == .resident)
        #expect(AppLifetime.decide(hasWindow: false, hasWork: false, trayEnabled: false, mayTerminate: true) == .terminate)
        #expect(AppLifetime.decide(hasWindow: false, hasWork: false, trayEnabled: false, mayTerminate: false) == .wait)
        // Hidden with ⌘H, the open windows aren't visible: neither quit nor leave the Dock (#413).
        for trayEnabled in [false, true] {
            #expect(AppLifetime.decide(hasWindow: false, hasWork: false, trayEnabled: trayEnabled, mayTerminate: true,
                                       isHidden: true) == .wait)
        }
    }

    /// With saved windows to restore, macOS doesn't call an ordinary launch the default one. Stow
    /// took it for a background launch and quit at once.
    @Test func openingStowItselfAlwaysGetsAWindow() {
        func event(_ eventClass: Int, _ id: Int, launchedAs: Int? = nil) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(eventClass), eventID: AEEventID(id),
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            if let launchedAs {
                event.setParam(NSAppleEventDescriptor(enumCode: OSType(launchedAs)), forKeyword: AEKeyword(keyAEPropData))
            }
            return event
        }
        let open = Int(kCoreEventClass)
        #expect(AppLifetime.isOpenedByItself(isDefault: true, event: nil))
        #expect(AppLifetime.isOpenedByItself(isDefault: false, event: event(open, Int(kAEOpenApplication))))
        // Files, links, the login item, a Service, and a launch macOS says nothing about.
        #expect(!AppLifetime.isOpenedByItself(isDefault: false, event: event(open, Int(kAEOpenDocuments))))
        #expect(!AppLifetime.isOpenedByItself(isDefault: false, event: event(Int(kInternetEventClass), Int(kAEGetURL))))
        #expect(!AppLifetime.isOpenedByItself(isDefault: false, event: event(open, Int(kAEOpenApplication),
                                                                           launchedAs: Int(keyAELaunchedAsLogInItem))))
        #expect(!AppLifetime.isOpenedByItself(isDefault: false, event: event(open, Int(kAEOpenApplication),
                                                                           launchedAs: Int(keyAELaunchedAsServiceItem))))
        #expect(!AppLifetime.isOpenedByItself(isDefault: false, event: nil))
    }
    @Test func aRunningArchiveOperationSurvivesCloseAndCanBeReopened() async throws {
        let app = AppState()
        app.openArchive(named: "Working.zip")
        let model = try #require(app.browser)
        model.previewActivity(.init(step: .extract, itemCount: 1, phase: .running(0.5)))
        app.mainWindowDidClose(.browser)
        await app.closingArchive?.value
        #expect(app.browser == nil && app.isBusy)
        app.prepareToShowMainWindow()
        #expect(app.browser === model && app.isBusy)
        model.previewActivity(.init(step: .extract, itemCount: 1, phase: .done))
        #expect(!app.isBusy)
    }

    @Test func resettingTrayUpdatesLiveEnablementAndPinState() {
        let (settings, name) = store()
        defer { settings.removePersistentDomain(forName: name) }
        settings.set(true, forKey: SettingsKeys.trayEnabled)
        settings.set(false, forKey: SettingsKeys.trayMenuBarIcon)
        settings.set(false, forKey: SettingsKeys.trayShowWhileDragging)
        settings.set(true, forKey: SettingsKeys.trayPinned)
        let tray = TrayController(settings: settings)
        tray.applySettings()
        #expect(tray.isEnabled && tray.isPinned)
        SettingsKeys.reset(.pane(.tray), in: settings)
        tray.applySettings()
        #expect(!tray.isEnabled && !tray.isPinned && !tray.hasMenuBarIcon)
    }

    @Test func failedBackgroundWorkRemainsAvailableForRecovery() async throws {
        let app = AppState()
        app.openArchive(named: "Working.zip")
        let model = try #require(app.browser)
        model.previewActivity(.init(step: .extract, itemCount: 1, phase: .running(0.5)))
        app.mainWindowDidClose(.browser)
        await app.closingArchive?.value
        let failure = Failure(EngineError(.failed, "fixture failure"), .extract, name: "Working.zip")
        model.previewActivity(.init(step: .extract, itemCount: 1, phase: .failed(failure)))
        app.releaseFinishedWork()
        #expect(!app.isBusy && app.hasLifetimeWork)
        app.prepareToShowMainWindow()
        #expect(app.browser === model)
    }

    @Test func settingsRemainsAWorkSurfaceEvenWithAUtilityWindowHost() {
        let settings = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                               styleMask: [.titled], backing: .buffered, defer: false)
        settings.identifier = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")
        settings.orderFrontRegardless()
        defer { settings.orderOut(nil) }
        #expect(ApplicationLifecycle.countsAsWorkWindow(settings))
        settings.orderOut(nil)
        #expect(!ApplicationLifecycle.countsAsWorkWindow(settings))
        let tray = TrayPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        tray.orderFrontRegardless()
        defer { tray.orderOut(nil) }
        #expect(!ApplicationLifecycle.countsAsWorkWindow(tray))
    }

}
