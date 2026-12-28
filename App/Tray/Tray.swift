import AppKit
import Quartz
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// The Tray: a shelf that lives in the menu bar and collects files from anywhere. It comes out
/// when files are dragged to it and dismisses on an outside click unless kept open. An unused
/// drag reveal tucks away after the drag ends. Showing and hiding never clear collected files.
@Observable
final class TrayController {
    /// What was dropped on the Tray (the top level).
    var items: [TrayItem] = []
    /// Folders browsed into, outermost first; empty at the top level.
    private(set) var path: [TrayItem] = []
    var selection: Set<UUID> = []
    private(set) var anchor: UUID?
    private(set) var isShown = false
    private(set) var isEnabled: Bool

    func setEnabled(_ enabled: Bool) {
        settings.set(enabled, forKey: SettingsKeys.trayEnabled)
        applySettings()
    }
    var isHovered = false {
        didSet {
            // The pointer on it after a drag means people turned to it: it stays like any Tray.
            if isHovered, !isDragging { revealedByDrag = false }
        }
    }
    var isPinned: Bool {
        didSet {
            settings.set(isPinned, forKey: SettingsKeys.trayPinned)
            retainAfterInteraction()
        }
    }
    /// Something that went wrong, told inside the Tray (it has no window to hang a sheet on).
    var failure: Failure? {
        didSet { if let failure { ProblemLog.shared.record(failure, in: .tray, stopRequested: false) } }
    }
    /// Rows an action needed whose files aren't there or can't be read (#393), and the action
    /// waiting on them. Said in the footer, with Locate, Remove, or going on without them.
    private(set) var notice: TrayUnavailableNotice?
    /// Security-scoped bookmarks made while each drop's grant was good. They bring a renamed file
    /// back within reach; see `TrayLocator`.
    @ObservationIgnored private var bookmarks: [UUID: Data] = [:]
    /// Scopes started from those bookmarks, held while their rows are on the Tray.
    @ObservationIgnored private var accessScopes: [UUID: URL] = [:]
    @ObservationIgnored private var availabilityTask: Task<Void, Never>?
    @ObservationIgnored private var availabilityObservers: [(NotificationCenter, any NSObjectProtocol)] = []
    /// The folder name being typed for Collect into a Folder; nil when not asking.
    var collectingName: String? { didSet { if collectingName != oldValue { collectProblem = nil } } }
    /// Why that name can't be used, said under the field so the question stays open.
    private(set) var collectProblem: String?
    /// The folder the new folder goes in, shown in the question's Where menu. Defaults to the
    /// app-managed temporary root (#179); a Where choice keeps the folder after packing.
    private(set) var collectDestination: URL?
    /// True while Collect's Where is the temporary root (default for #179).
    var isCollectingTemporarily: Bool {
        guard let collectDestination else { return false }
        return TrayTemporaryGroups.isOwned(collectDestination)
    }
    /// The folder Collect just made, so the summary can say where it went; cleared by the next action.
    private(set) var collected: URL?
    /// The `collected` note is about Save To, so it says "Saved in", not "Collected in".
    private(set) var collectedBySaving = false
    private(set) var isSavingTemporaryResult = false
    /// Collect is copying. The footer says so once it takes a moment; on most disks it doesn't.
    private(set) var isCollecting = false
    private(set) var showsCollecting = false
    @ObservationIgnored private var collectTask: Task<URL, any Error>?
    /// The rows stay as they are until their files are copied.
    var isCopying: Bool { isSavingTemporaryResult || isCollecting }
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var savePanel: NSOpenPanel?
    /// Successful exports remain browsable/shareable, including through Remove/Undo, for this
    /// Tray session. No persistent folder permission is created merely by choosing Save To.
    @ObservationIgnored private var exportedResultScopes: [URL] = []
    /// Rows a drop (or Add Files…) just named — new ones and ones already on the Tray — so the
    /// view can point them out for a moment. Cleared by itself.
    private(set) var arrived: Set<UUID> = []
    @ObservationIgnored private var arrivalTask: Task<Void, Never>?
    /// The Tray's own history: Remove and Clear Tray can be undone (⌘Z) while the Tray is in front.
    /// Its own, so ⌘Z in the Tray never reaches an archive's staged edits.
    /// Each removal is one step, grouped here rather than by event, so two quick removals never undo together.
    let undoManager: UndoManager = {
        let manager = UndoManager()
        manager.groupsByEvent = false
        return manager
    }()
    weak var app: AppState?
    /// Where Pack hands its files. Tests take them here instead of opening the Pack sheet.
    @ObservationIgnored lazy var startPack: (_ urls: [URL], _ cleanup: [URL]) -> Void = { [weak self] urls, cleanup in
        self?.app?.pack(urls, cleanupTemporaryGroups: cleanup)
    }

    @ObservationIgnored private var panel: TrayPanel?
    @ObservationIgnored private var statusItem: NSStatusItem?
    @ObservationIgnored private var dragMonitor: Any?
    @ObservationIgnored private var dragEndMonitor: Any?
    @ObservationIgnored private var dragChangeCount = NSPasteboard(name: .drag).changeCount
    /// Files are being dragged in another app, from the drag's first move to the button coming up.
    @ObservationIgnored private var isDragging = false
    /// A drag of files brought the Tray out and nothing has been dropped on it yet: it goes back
    /// once the drag ends. A drop, the pointer on it or opening it by hand clears this.
    @ObservationIgnored private var revealedByDrag = false
    @ObservationIgnored private var tuckTask: Task<Void, Never>?
    /// Brings the Tray out once files have been held over its menu-bar icon for a moment.
    @ObservationIgnored private var springTask: Task<Void, Never>?
    /// The icon shows a full tray for a moment after files are dropped on it.
    @ObservationIgnored private var confirmTask: Task<Void, Never>?
    @ObservationIgnored private let dismissal = TrayDismissalMonitor()
    /// Timer/state tests inject false so real desktop clicks cannot dismiss their fixture panel.
    @ObservationIgnored private let monitorsSystemEvents: Bool
    private var relatedInteractions: Set<UUID> = []
    var hasRelatedInteraction: Bool { !relatedInteractions.isEmpty }
    @ObservationIgnored private var shareSessions: [UUID: TrayShareSession] = [:]
    var isDropTargeted = false
    @ObservationIgnored private var rowMonitor: Any?
    @ObservationIgnored private var moveObserver: (any NSObjectProtocol)?
    /// Where people dragged the Tray to, if they did; it comes back out there until Stow quits.
    @ObservationIgnored var placedFrame: CGRect?
    /// True while Stow itself positions the panel, so that move isn't taken as the person's.
    @ObservationIgnored private var isPlacing = false
    /// Where the icon of a menu-bar helper from Stow 0.1.19 or earlier is, while that helper hands
    /// the Tray over (`LegacyTrayAgent`).
    @ObservationIgnored private var pendingAgentStatusFrame: CGRect?
    /// Keeps Stow's icon out of the menu bar while such a helper still shows its own (#440).
    @ObservationIgnored private var isStatusItemDeferred = false
    @ObservationIgnored private var press: (point: NSPoint, id: UUID)?
    @ObservationIgnored private var dragStarted = false
    /// The row under the pointer, as rows report it (multi-item drag out starts from here).
    @ObservationIgnored var hoveredRow: UUID?

    @ObservationIgnored private let settings: UserDefaults

    init(settings: UserDefaults = .standard, monitorsSystemEvents: Bool = true) {
        self.settings = settings
        self.monitorsSystemEvents = monitorsSystemEvents
        isEnabled = SettingsKeys.flag(SettingsKeys.trayEnabled, in: settings)
        isPinned = SettingsKeys.flag(SettingsKeys.trayPinned, in: settings)
        // A disk coming or going can take rows' files with it, or bring them back.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            let observer = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleAvailabilityCheck() }
            }
            availabilityObservers.append((workspace, observer))
        }
    }

    private let size = TrayView.size

    // MARK: - Menu bar

    /// Installs or removes the menu-bar icon and the drag watcher to match Settings.
    func applySettings() {
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                      queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applySettings() }
            }
        }
        // Installing a status item writes its own defaults, which posts didChange again: only act
        // when a Tray setting really changed, and never re-entrantly.
        let wanted = (enabled: SettingsKeys.flag(SettingsKeys.trayEnabled, in: settings),
                      icon: SettingsKeys.flag(SettingsKeys.trayMenuBarIcon, in: settings),
                      drags: SettingsKeys.flag(SettingsKeys.trayShowWhileDragging, in: settings),
                      border: SettingsKeys.trayBorder(in: settings),
                      pinned: SettingsKeys.flag(SettingsKeys.trayPinned, in: settings))
        guard !isApplying, applied.map({ $0 != wanted }) ?? true else { return }
        isApplying = true
        defer { isApplying = false }
        applied = wanted
        isEnabled = wanted.enabled
        if isPinned != wanted.pinned { isPinned = wanted.pinned }
        if !wanted.enabled {
            hide()
            showReceiving(false)
            reconcileOutsidePress()
        }
        if wanted.enabled && wanted.icon { installStatusItem() } else { removeStatusItem() }
        // The icon is the only place a drag brings the Tray out: without it, drags leave it alone.
        if wanted.enabled && wanted.icon && wanted.drags { startWatchingDrags() } else { stopWatchingDrags() }
        panel?.border = wanted.border
    }
    @ObservationIgnored private var isApplying = false
    @ObservationIgnored private var applied: (enabled: Bool, icon: Bool, drags: Bool, border: TrayBorder, pinned: Bool)?

    private func installStatusItem() {
        guard !isStatusItemDeferred, statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.statusImage(receiving: false)
        item.button?.toolTip = String(localized: "Tray — gather files from anywhere")
        item.button?.action = #selector(StatusTarget.clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let target = StatusTarget(tray: self)
        item.button?.target = target
        statusTarget = target
        // Files dropped on the icon go into the Tray. The status bar window passes drags to its
        // delegate; clicks still go to the button.
        let dropTarget = StatusDropTarget(tray: self)
        item.button?.window?.registerForDraggedTypes([.fileURL])
        item.button?.window?.delegate = dropTarget
        statusDropTarget = dropTarget
        statusItem = item
    }

    func showStatusMenu() {
        guard let statusItem, let button = statusItem.button, let target = statusTarget else { return }
        let token = beginRelatedInteraction()
        defer { endRelatedInteraction(token) }
        // Native and short (#290), grouped the way an app menu is: what it opens, then Settings…,
        // then Quit on its own at the bottom. Settings… goes straight to the Tray page.
        let menu = NSMenu()
        let groups: [[(String, Selector)]] = [
            [(String(localized: "Open Stow"), #selector(StatusTarget.openStow)),
             (String(localized: "Create Archive"), #selector(StatusTarget.createArchive))],
            [(String(localized: "Settings…"), #selector(StatusTarget.settings))],
            [(String(localized: "Quit Stow"), #selector(StatusTarget.quit))]
        ]
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for (title, action) in group {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = target
                menu.addItem(item)
            }
        }
        target.pendingCommand = nil
        // Let the status item track the menu itself, as every other menu extra does: it opens
        // straight under the icon with the icon highlighted. popUp(positioning:at:in:) opened it
        // over the menu bar first and then moved it down a frame later. performClick returns
        // once the menu closes; detaching the menu keeps left-click toggling the Tray.
        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
        let command = target.pendingCommand
        target.pendingCommand = nil
        // popUp has returned and the related-interaction token is released before presentation.
        if let command { DispatchQueue.main.async { [weak target] in target?.perform(command) } }
    }

    @ObservationIgnored private var statusTarget: StatusTarget?
    @ObservationIgnored private var statusDropTarget: StatusDropTarget?
    @ObservationIgnored private var defaultsObserver: (any NSObjectProtocol)?

    private func removeStatusItem() {
        iconDragExited()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        statusTarget = nil
        statusDropTarget = nil
    }

    var hasMenuBarIcon: Bool { statusItem != nil }

    /// True while Stow has a menu-bar icon that isn't drawn yet. A cold wake creates it while Stow
    /// is still launching, and it reaches the screen only once the launch work is done.
    var isStatusItemPending: Bool { TrayStatusItemDisplay.isPending(statusItem) }

    /// Returns once Stow's menu-bar icon is on screen (see `TrayStatusItemDisplay`).
    func statusItemOnScreen() async {
        await TrayStatusItemDisplay.waitUntilOnScreen { [weak self] in self?.statusItem }
    }

    /// Keeps Stow's icon out of the menu bar while a helper from Stow 0.1.19 or earlier still
    /// shows the Tray's icon, so there's never two (`LegacyTrayAgent`, #440).
    func setStatusItemDeferred(_ deferred: Bool) {
        isStatusItemDeferred = deferred
        if deferred {
            removeStatusItem()
        } else if isEnabled && SettingsKeys.flag(SettingsKeys.trayMenuBarIcon, in: settings) {
            installStatusItem()
            if SettingsKeys.flag(SettingsKeys.trayShowWhileDragging, in: settings) {
                startWatchingDrags()
            }
        }
    }

    /// The menu-bar icon; while files are dragged it shows the tray taking something in, and
    /// for a moment after a drop on it, a full tray.
    private static func statusImage(receiving: Bool, received: Bool = false) -> NSImage? {
        NSImage(systemSymbolName: received ? "tray.full" : receiving ? "tray.and.arrow.down" : "tray",
                accessibilityDescription: String(localized: "Tray"))
    }

    // MARK: - Drags (#180)

    /// While files are dragged in another app, the menu-bar icon shows the tray taking something
    /// in, so people know where to go. Passing by brings nothing out: dropping on the icon adds
    /// the files, and holding them over it brings the Tray out (`iconDragEntered`). Mouse-drag
    /// monitors need no Accessibility permission; the drag pasteboard's change count tells a new
    /// drag from an old one.
    private func startWatchingDrags() {
        guard dragMonitor == nil else { return }
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouseDragged() }
        }
        dragEndMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouseUp() }
        }
    }

    private func stopWatchingDrags() {
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        if let dragEndMonitor { NSEvent.removeMonitor(dragEndMonitor) }
        dragMonitor = nil
        dragEndMonitor = nil
        if isDragging { mouseUp() }
    }

    private func mouseDragged() {
        let pasteboard = NSPasteboard(name: .drag)
        if pasteboard.changeCount != dragChangeCount {
            dragChangeCount = pasteboard.changeCount
            // A new drag. Only files count; text or a window being moved never shows the Tray, and
            // ends anything a missed mouse-up left behind.
            guard pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
                if isDragging { mouseUp() }
                return
            }
            beginFileDrag()
        }
    }

    func beginFileDrag() {
        guard isEnabled else { return }
        isDragging = true
        if !isShown { showReceiving(true) }
    }

    private func mouseUp() {
        endFileDrag(overTray: isShown && contentFrameShown().contains(NSEvent.mouseLocation))
    }

    func endFileDrag(overTray: Bool) {
        let ended = isDragging
        isDragging = false
        guard ended else { return }
        showReceiving(false)
        // Let go over the Tray: people brought the files to it, and a drop of promised files can
        // take a while to arrive. It stays like any Tray.
        if overTray { revealedByDrag = false }
        guard revealedByDrag else { return }
        // A drop lands on mouse-up too: give it a moment to arrive before deciding nothing came.
        tuckTask?.cancel()
        tuckTask = Task { [weak self] in
            try? await Task.sleep(for: TrayRules.unusedDragGrace)
            guard let self, !Task.isCancelled, self.isShown else { return }
            if self.canDismissAutomatically,
               TrayRules.shouldTuckAfterDrag(revealedByDrag: self.revealedByDrag, isDragging: self.isDragging,
                                            pinned: self.isPinned, isHovered: self.isHovered) {
                self.hide()
            }
        }
    }

    /// The menu-bar icon shows the tray taking something in while files are dragged.
    private func showReceiving(_ receiving: Bool) {
        statusItem?.button?.image = Self.statusImage(receiving: receiving, received: confirmTask != nil)
    }

    // MARK: - Drops on the icon

    /// Files dragged onto the menu-bar icon: it takes them unless they come from the Tray itself.
    /// Held there for the system's spring-loading delay (as Finder opens a folder), the Tray comes
    /// out so they can go somewhere in it; dropped, they go into the Tray.
    func iconAccepts(_ pasteboard: NSPasteboard) -> Bool {
        isEnabled && !dragStarted
            && pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    func iconDragEntered(_ pasteboard: NSPasteboard) -> Bool {
        guard iconAccepts(pasteboard) else { return false }
        statusItem?.button?.highlight(true)
        springTask?.cancel()
        guard !isShown, SettingsKeys.flag(SettingsKeys.trayShowWhileDragging, in: settings) else { return true }
        let delay = TrayRules.springDelay(system: UserDefaults.standard.object(forKey: "com.apple.springing.delay") as? Double)
        springTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, !self.isShown else { return }
            self.springTask = nil
            self.show(fromDrag: true)
        }
        return true
    }

    func iconDragExited() {
        springTask?.cancel()
        springTask = nil
        statusItem?.button?.highlight(false)
    }

    func dropOnIcon(_ pasteboard: NSPasteboard) -> Bool {
        iconDragExited()
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard iconAccepts(pasteboard), !urls.isEmpty else { return false }
        add(urls)
        confirmTask?.cancel()
        confirmTask = Task { [weak self] in
            try? await Task.sleep(for: TrayRules.dropConfirmation)
            guard let self, !Task.isCancelled else { return }
            self.confirmTask = nil
            self.showReceiving(self.isDragging)
        }
        // The drag is over; its mouse-up may not reach the drag watcher over Stow's own window.
        endFileDrag(overTray: true)
        showReceiving(false)
        return true
    }

    /// Where the Tray lives right now.
    private var home: TrayHome {
        if let placedFrame, Self.onScreen(placedFrame) != nil { return .placed }
        if pendingAgentStatusFrame != nil { return .menuBar }
        return statusItem?.button?.window?.screen == nil ? .screenEdge : .menuBar
    }

    /// The Tray's frame as it comes out, without the margin its shadow is drawn in.
    private func contentFrameShown() -> CGRect {
        frame().insetBy(dx: TrayView.shadowMargin, dy: TrayView.shadowMargin)
    }

    /// The menu-bar icon's frame on screen, while it's showing.
    private func iconFrame() -> CGRect? {
        guard let button = statusItem?.button, let window = button.window, window.screen != nil else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    // MARK: - Showing

    func toggle() { isShown ? hide() : show() }

    /// Whether the Tray's content is showing; the view animates it in and out with
    /// `Motion.presence` (DESIGN.md › Motion), while the window itself just orders in and out.
    var isPresented = false
    /// The edge the Tray comes from and goes back to: the menu bar, or the screen's right edge.
    private(set) var edge: UnitPoint = .top

    /// Brings the Tray out for a helper from Stow 0.1.19 or earlier that was clicked (`LegacyTrayAgent`),
    /// under that helper's icon on its display (secondary displays have negative coordinates too).
    func showFromAgent(at statusFrame: CGRect?, fromDrag: Bool) {
        pendingAgentStatusFrame = statusFrame
        defer { pendingAgentStatusFrame = nil }
        if fromDrag, NSEvent.pressedMouseButtons != 0 {
            isDragging = true
        }
        show(fromDrag: fromDrag)
    }

    /// A drag brings the Tray out without taking the keyboard from the app being dragged from;
    /// asking for it (menu-bar icon, toolbar, ⌥⌘T) makes it key, so its controls show as active.
    func show(fromDrag: Bool = false) {
        guard isEnabled || UserDefaults.standard.string(forKey: "StowScene") != nil else { return }
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.border = SettingsKeys.trayBorder(in: settings)
        isPlacing = true
        panel.setFrame(frame(), display: false)
        isPlacing = false
        // Moved by hand, it grows from its own middle; otherwise from the menu bar or screen edge.
        let home = home
        edge = switch home {
        case .placed: .center
        case .menuBar: .top
        case .screenEdge: .trailing
        }
        revealedByDrag = fromDrag
        tuckTask?.cancel()
        isShown = true
        scheduleAvailabilityCheck()
        dismissal.isRelatedWindow = { [weak self] in self?.isRelatedWindow($0) ?? false }
        dismissal.canDismiss = { [weak self] in self?.canDismissAutomatically ?? false }
        dismissal.interact = { [weak self] in self?.retainAfterInteraction() }
        dismissal.dismiss = { [weak self] in self?.dismissForOutsideInteraction() }
        dismissal.mouseReleased = { [weak self] in self?.mouseUp() }
        dismissal.outsidePress = { [weak self] in self?.reconcileOutsidePress() }
        if monitorsSystemEvents { dismissal.start() }
        if fromDrag { panel.orderFrontRegardless() } else { panel.makeKeyAndOrderFront(nil) }
        // Nothing moves when ⌥⌘T brought it out. Decided now, while the key press is current.
        let animation = Motion.presence(true, reduceMotion: DisplayPreferences.reducesMotionNow)
        guard let animation else {
            isPresented = true
            return
        }
        // The next turn, so the hidden state has been drawn once and there's something to animate from.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isShown else { return }
            withAnimation(animation) { self.isPresented = true }
        }
    }

    func hide() {
        isShown = false
        notice = nil
        revealedByDrag = false
        tuckTask?.cancel()
        dismissal.stop()
        isDropTargeted = false
        if let preview = ownedPreview { preview.orderOut(nil) }
        guard let panel else { return }
        // Esc and ⌥⌘T: gone at once. Otherwise `Motion.exit`, quicker than it came.
        guard let animation = Motion.presence(false, reduceMotion: DisplayPreferences.reducesMotionNow) else {
            isPresented = false
            panel.orderOut(nil)
            return
        }
        withAnimation(animation) { isPresented = false } completion: { [weak self] in
            // Brought back out while it was leaving: stay.
            if self?.isShown == false { panel.orderOut(nil) }
        }
    }

    /// Under the menu-bar icon when there is one, otherwise at the right edge of the screen; the
    /// window is larger by the margin its shadow is drawn in.
    private func frame() -> CGRect {
        if let placedFrame, let kept = Self.onScreen(placedFrame) { return kept }
        return contentFrame().insetBy(dx: -TrayView.shadowMargin, dy: -TrayView.shadowMargin)
    }

    /// The frame pulled back inside the screen it's mostly on (its shadow margin may overhang);
    /// nil when that screen has gone.
    private static func onScreen(_ frame: CGRect) -> CGRect? {
        guard let visible = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) })?.visibleFrame else { return nil }
        let margin = TrayView.shadowMargin
        var kept = frame
        kept.origin.x = min(max(kept.minX, visible.minX - margin), visible.maxX - kept.width + margin)
        kept.origin.y = min(max(kept.minY, visible.minY - margin), visible.maxY - kept.height + margin)
        return kept
    }

    private func contentFrame() -> CGRect {
        if let anchor = pendingAgentStatusFrame,
           let screen = Self.screen(containing: anchor) {
            return Self.anchoredFrame(under: anchor, on: screen.visibleFrame, size: size)
        }
        if let anchor = iconFrame(), let screen = statusItem?.button?.window?.screen {
            return Self.anchoredFrame(under: anchor, on: screen.visibleFrame, size: size)
        }
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return CGRect(x: screen.maxX - size.width - 16, y: screen.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    private static func screen(containing anchor: CGRect) -> NSScreen? {
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        return NSScreen.screens.first { $0.frame.contains(center) }
            ?? NSScreen.screens.first { $0.frame.intersects(anchor) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    static func anchoredFrame(under anchor: CGRect, on visible: CGRect, size: CGSize = TrayView.size) -> CGRect {
        let x = min(max(anchor.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        return CGRect(x: x, y: visible.maxY - size.height - 8, width: size.width, height: size.height)
    }

    // MARK: - Dismissal

    /// A menu, picker or successful drop turns a drag reveal into an ordinary open Tray.
    func retainAfterInteraction() {
        revealedByDrag = false
        tuckTask?.cancel()
    }

    var canDismissAutomatically: Bool {
        isShown && !isPinned && !isDragging && !dragStarted && !isDropTargeted
            && relatedInteractions.isEmpty && ownedPreview == nil && !dismissal.isTrackingMenu
    }

    /// Recover from a missed drag-end/drop-target callback before classifying a new click.
    /// Menus, pickers, Quick Look and pin still independently protect the panel.
    func reconcileOutsidePress() {
        isDragging = false
        dragStarted = false
        isDropTargeted = false
        press = nil
        showReceiving(false)
        retainAfterInteraction()
    }

    func dismissForOutsideInteraction() {
        guard canDismissAutomatically else { return }
        hide()
    }

    /// A token spans synchronous panels and asynchronous permission/share flows alike.
    @discardableResult
    func beginRelatedInteraction() -> UUID {
        retainAfterInteraction()
        let token = UUID()
        relatedInteractions.insert(token)
        return token
    }

    func endRelatedInteraction(_ token: UUID) { relatedInteractions.remove(token) }

    private var ownedPreview: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let preview = QLPreviewPanel.shared(),
              preview.isVisible, let panel, preview.dataSource === panel else { return nil }
        return preview
    }

    func isRelatedWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        if let statusWindow = statusItem?.button?.window, window === statusWindow { return true }
        if let preview = ownedPreview, window === preview { return true }
        var ancestor: NSWindow? = window
        while let candidate = ancestor {
            if candidate === panel { return true }
            ancestor = candidate.sheetParent ?? candidate.parent
        }
        return false
    }

    isolated deinit {
        for folder in exportedResultScopes { folder.stopAccessingSecurityScopedResource() }
        for scope in accessScopes.values { scope.stopAccessingSecurityScopedResource() }
        for (center, observer) in availabilityObservers { center.removeObserver(observer) }
        availabilityTask?.cancel()
        dismissal.stop()
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        if let dragEndMonitor { NSEvent.removeMonitor(dragEndMonitor) }
        if let rowMonitor { NSEvent.removeMonitor(rowMonitor) }
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        tuckTask?.cancel()
        arrivalTask?.cancel()
    }

    // MARK: - Items

    /// What the Tray shows right now: the top level, or the children of the folder browsed into.
    var visibleItems: [TrayItem] {
        guard let folder = path.last?.url else { return items }
        return browsed[folder] ?? []
    }
    @ObservationIgnored private var browsed: [URL: [TrayItem]] = [:]

    var folderTitle: String? { path.last?.name }

    func add(_ urls: [URL]) {
        // Something was dropped on it (or added by hand): it stays out like any Tray.
        retainAfterInteraction()
        notice = nil
        let new = TrayRules.add(urls, to: items)
        items = new.rows
        if !path.isEmpty { path = [] }
        collected = nil
        // Dropped again where the row already says it is: the drop's grant may be what it lacked.
        let unusable = new.named.filter { !$0.isAvailable }
        let regained = unusable.isEmpty ? [] : revalidate(unusable).filter(\.isAvailable)
        pointOut(Set(new.named.map(\.id)), added: new.added.count)
        makeBookmarks(for: new.added + new.relinked + regained)
    }

    // MARK: - Availability (#393)

    /// Checks where every row's file is now: when the Tray comes out, when it's clicked back into,
    /// and when a disk comes or goes. A renamed or moved file keeps its row under its new name;
    /// one that's gone, in the Trash, on a disk that isn't connected or out of reach says so.
    func scheduleAvailabilityCheck() {
        guard items.contains(where: { $0.url != nil }) else { return }
        availabilityTask?.cancel()
        availabilityTask = Task { [weak self] in await self?.refreshAvailability() }
    }

    /// Off the main actor: a network volume can take its time to answer.
    func refreshAvailability() async {
        let requests = items.compactMap(availabilityRequest)
        guard !requests.isEmpty else { return }
        let results = await TrayLocator.locateAll(requests)
        // A newer check took over: give back what this one opened, and leave the rows to it.
        guard !Task.isCancelled else {
            for result in results {
                if case .available(let found) = result.outcome { found.scope?.stopAccessingSecurityScopedResource() }
            }
            return
        }
        apply(results)
    }

    /// Checks rows again right before an action uses them, and returns them as they are now.
    @discardableResult
    func revalidate(_ rows: [TrayItem]) -> [TrayItem] {
        apply(rows.compactMap(availabilityRequest).map {
            TrayLocator.Result(request: $0, outcome: TrayLocator.locate($0.url, identity: $0.identity, bookmark: $0.bookmark))
        })
        return zip(rows, currentRows(rows.map(\.id))).map { $1 ?? $0 }
    }

    private func availabilityRequest(_ item: TrayItem) -> TrayLocator.Request? {
        guard let url = item.url else { return nil }
        return TrayLocator.Request(id: item.id, url: url, identity: item.identity, bookmark: bookmarks[item.id])
    }

    /// The rows as the Tray has them now: at the top level, or in the folder browsed into.
    private func currentRows(_ ids: [UUID]) -> [TrayItem?] {
        let rows = Dictionary((items + (browsedFolderItems ?? [])).map { ($0.id, $0) }) { first, _ in first }
        return ids.map { rows[$0] }
    }

    private var browsedFolderItems: [TrayItem]? {
        path.last?.url.flatMap { browsed[$0] }
    }

    /// In one pass, and set once: looking for each row, and drawing after each, took longer than the check.
    private func apply(_ results: [TrayLocator.Result]) {
        var top = items, children = browsedFolderItems ?? []
        let places = Dictionary(top.indices.map { (top[$0].id, (isTop: true, index: $0)) }
            + children.indices.map { (children[$0].id, (isTop: false, index: $0)) }) { first, _ in first }
        for result in results {
            let id = result.request.id
            var scope: URL?
            if case .available(let found) = result.outcome { scope = found.scope }
            // A row removed or relinked since the check began: the answer is about something else now.
            guard let place = places[id], case let row = place.isTop ? top[place.index] : children[place.index],
                  row.url == result.request.url, row.identity == result.request.identity else {
                scope?.stopAccessingSecurityScopedResource()
                continue
            }
            // Another row's file has taken the name of this row's, which is gone.
            let isOthers = if case .available(let found) = result.outcome, let identity = found.identity,
                              row.identity?.isSame(as: identity) == false {
                top.contains { $0.id != id && $0.identity?.isSame(as: identity) == true }
            } else { false }
            var changed = row
            switch isOthers ? .unavailable(.missing, at: nil) : result.outcome {
            case .available(let found):
                changed.update(to: found)
            case .unavailable(let state, let place):
                changed.availability = state
                // Moved where Stow can't read it, or into the Trash: the row says where it went.
                if let place {
                    changed.url = place
                    changed.name = place.lastPathComponent
                }
            }
            if place.isTop { top[place.index] = changed } else { children[place.index] = changed }
            if let scope { keepAccess(scope, for: id) } else if !changed.isAvailable { releaseAccess(for: [id]) }
        }
        if top != items { items = top }
        if let folder = path.last?.url, children != browsed[folder] ?? [] { browsed[folder] = children }
        // Browsing into a folder that's no longer there: back to the Tray's top level.
        if let top = path.first, let row = items.first(where: { $0.id == top.id }), !row.isAvailable {
            path = []
            selection = []
            anchor = nil
        }
        pruneNotice()
    }

    /// The rows the notice is about that still can't be used, and how many of the action's other
    /// rows can: both counted afresh, so Locate and Remove show at once.
    var noticeRows: (unavailable: [TrayItem], usable: Int) {
        guard let notice else { return ([], 0) }
        let rows = currentRows(notice.targets).compactMap(\.self)
        return (rows.filter { !$0.isAvailable }, rows.filter(\.isAvailable).count)
    }

    /// Gone once nothing it's about is unavailable any more.
    private func pruneNotice() {
        if notice != nil, noticeRows.unavailable.isEmpty { notice = nil }
    }

    private func keepAccess(_ scope: URL, for id: UUID) {
        // One start per row: a second start for the same file is given back at once.
        if let held = accessScopes[id] {
            if held == scope { scope.stopAccessingSecurityScopedResource(); return }
            held.stopAccessingSecurityScopedResource()
        }
        accessScopes[id] = scope
    }

    private func releaseAccess(for ids: some Sequence<UUID>) {
        for id in ids { accessScopes.removeValue(forKey: id)?.stopAccessingSecurityScopedResource() }
    }

    private func makeBookmarks(for rows: [TrayItem]) {
        let files = rows.filter { !$0.isTemporaryGroup }.compactMap { row in row.url.map { (id: row.id, url: $0) } }
        guard !files.isEmpty else { return }
        Task { [weak self] in
            let made = await TrayLocator.bookmarks(for: files)
            self?.bookmarks.merge(made) { _, new in new }
        }
    }

    // MARK: - Rows outside this process

    /// The Tray's rows, to restore in the Stow that a relaunch opens (`TrayRelaunchCheckpoint`).
    /// Never throws: a row whose file is gone or offline keeps its identity and bookmark without a
    /// `transferBookmark`, so it comes back marked and the rows beside it come back usable.
    /// Temporary groups (#179) are left out, since the next launch deletes them.
    func exportSnapshot() -> TrayHandoffSnapshot {
        let rows: [TrayHandoffRow] = items.compactMap { item in
            guard let url = item.url, !item.isTemporaryGroup else { return nil }
            let selected = selection.contains(item.id)
            let existingHostBookmark = bookmarks[item.id]

            if !item.isAvailable {
                return TrayHandoffRow(
                    id: item.id,
                    name: item.name,
                    size: item.size,
                    isFolder: item.isFolder,
                    path: url.path,
                    identity: item.identity,
                    availability: item.availability,
                    transferBookmark: nil,
                    hostBookmark: existingHostBookmark,
                    selected: selected
                )
            }

            let sameAtURL: Bool = {
                guard let identity = item.identity else { return true }
                return TrayFileIdentity(of: url)?.isSame(as: identity) == true
            }()
            if sameAtURL, !TrayLocator.isInTrash(url), TrayLocator.isReadable(url.path),
               let transferBookmark = TrayHandoffChannel.makeTransferBookmark(for: url) {
                let hostBookmark: Data?
                if let existingHostBookmark {
                    hostBookmark = existingHostBookmark
                } else if let created = try? url.bookmarkData(options: .withSecurityScope) {
                    bookmarks[item.id] = created
                    hostBookmark = created
                } else {
                    hostBookmark = nil
                }
                return TrayHandoffRow(
                    id: item.id,
                    name: item.name,
                    size: item.size,
                    isFolder: item.isFolder,
                    path: url.path,
                    identity: item.identity,
                    availability: .available,
                    transferBookmark: transferBookmark,
                    hostBookmark: hostBookmark,
                    selected: selected
                )
            }

            switch TrayLocator.locate(url, identity: item.identity, bookmark: existingHostBookmark) {
            case .available(let found):
                defer { found.scope?.stopAccessingSecurityScopedResource() }
                if let transferBookmark = TrayHandoffChannel.makeTransferBookmark(for: found.url) {
                    let hostBookmark: Data?
                    if let existingHostBookmark {
                        hostBookmark = existingHostBookmark
                    } else if let created = try? found.url.bookmarkData(options: .withSecurityScope) {
                        bookmarks[item.id] = created
                        hostBookmark = created
                    } else {
                        hostBookmark = nil
                    }
                    return TrayHandoffRow(
                        id: item.id,
                        name: found.url.lastPathComponent,
                        size: found.isFolder ? item.size : found.size,
                        isFolder: found.isFolder,
                        path: found.url.path,
                        identity: found.identity ?? item.identity,
                        availability: .available,
                        transferBookmark: transferBookmark,
                        hostBookmark: hostBookmark,
                        selected: selected
                    )
                }
                return TrayHandoffRow(
                    id: item.id,
                    name: found.url.lastPathComponent,
                    size: found.isFolder ? item.size : found.size,
                    isFolder: found.isFolder,
                    path: found.url.path,
                    identity: found.identity ?? item.identity,
                    availability: .missing,
                    transferBookmark: nil,
                    hostBookmark: existingHostBookmark,
                    selected: selected
                )

            case .unavailable(let state, let place):
                let currentURL = place ?? url
                return TrayHandoffRow(
                    id: item.id,
                    name: place?.lastPathComponent ?? item.name,
                    size: item.size,
                    isFolder: item.isFolder,
                    path: currentURL.path,
                    identity: item.identity,
                    availability: state,
                    transferBookmark: nil,
                    hostBookmark: existingHostBookmark,
                    selected: selected
                )
            }
        }

        let savedLanguage = AppLanguage.saved()
        let agentSettings = TrayAgentSettings(
            showWhileDragging: SettingsKeys.flag(SettingsKeys.trayShowWhileDragging, in: settings),
            preferredLanguage: savedLanguage == .system ? nil : savedLanguage.rawValue
        )
        return TrayHandoffSnapshot(
            rows: rows,
            anchorID: anchor,
            placement: placedFrame,
            isPinned: isPinned,
            settings: agentSettings
        )
    }

    private struct RestoredRow {
        var item: TrayItem
        var scopedURL: URL?
        var hostBookmark: Data?
        var needsNewBookmark: Bool
    }

    private func restoreRow(_ row: TrayHandoffRow) -> RestoredRow {
        if let data = row.transferBookmark,
           let resolved = TrayHandoffChannel.resolveTransferBookmark(data, expectedIdentity: row.identity) {
            let url = resolved.url
            let values = try? URL(filePath: url.path).resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey])
            let isFolder = values?.isDirectory == true && values?.isPackage != true
            let size = isFolder ? 0 : Int64(values?.fileSize ?? Int(row.size))
            let availability: TrayAvailability = TrayLocator.isInTrash(url) ? .inTrash : .available
            let item = TrayItem(
                id: row.id,
                name: url.lastPathComponent,
                size: size,
                url: url,
                isFolder: isFolder,
                isTemporaryGroup: false,
                identity: resolved.identity ?? row.identity,
                availability: availability
            )
            let moved = TrayLocator.canonical(url.path) != TrayLocator.canonical(row.path)
            let needsNewBookmark = availability.isAvailable && (row.hostBookmark == nil || moved)
            return RestoredRow(
                item: item,
                scopedURL: resolved.scopedURL,
                hostBookmark: row.hostBookmark,
                needsNewBookmark: needsNewBookmark
            )
        }

        if !row.availability.isAvailable {
            let item = TrayItem(
                id: row.id,
                name: row.name,
                size: row.size,
                url: row.url,
                isFolder: row.isFolder,
                isTemporaryGroup: false,
                identity: row.identity,
                availability: row.availability
            )
            return RestoredRow(
                item: item,
                scopedURL: nil,
                hostBookmark: row.hostBookmark,
                needsNewBookmark: false
            )
        }

        switch TrayLocator.locate(row.url, identity: row.identity, bookmark: row.hostBookmark) {
        case .available(let found):
            let item = TrayItem(
                id: row.id,
                name: found.url.lastPathComponent,
                size: found.isFolder ? 0 : found.size,
                url: found.url,
                isFolder: found.isFolder,
                isTemporaryGroup: false,
                identity: found.identity ?? row.identity,
                availability: .available
            )
            let moved = TrayLocator.canonical(found.url.path) != TrayLocator.canonical(row.path)
            return RestoredRow(
                item: item,
                scopedURL: found.scope,
                hostBookmark: row.hostBookmark,
                needsNewBookmark: row.hostBookmark == nil || moved
            )
        case .unavailable(let state, let place):
            let currentURL = place ?? row.url
            let item = TrayItem(
                id: row.id,
                name: place?.lastPathComponent ?? row.name,
                size: row.size,
                url: currentURL,
                isFolder: row.isFolder,
                isTemporaryGroup: false,
                identity: row.identity,
                availability: state
            )
            return RestoredRow(
                item: item,
                scopedURL: nil,
                hostBookmark: row.hostBookmark,
                needsNewBookmark: false
            )
        }
    }

    /// Restores rows, scopes, bookmarks, selection, anchor, placement and pin from `exportSnapshot()`
    /// or from a helper from Stow 0.1.19 or earlier. Each row resolves on its own, so a missing file
    /// never holds back the rows beside it.
    func restore(_ snapshot: TrayHandoffSnapshot, replaceExisting: Bool) {
        availabilityTask?.cancel()
        availabilityTask = nil

        if replaceExisting || items.isEmpty {
            if replaceExisting {
                releaseAccess(for: Array(accessScopes.keys))
                bookmarks.removeAll()
                path = []
                browsed = [:]
                notice = nil
                collected = nil
                failure = nil
                undoManager.removeAllActions()
            }
            var restoredItems: [TrayItem] = []
            var restoredSelection: Set<UUID> = []
            var needsBookmarks: [TrayItem] = []

            for row in snapshot.rows {
                let restored = restoreRow(row)
                restoredItems.append(restored.item)
                if let scope = restored.scopedURL { keepAccess(scope, for: restored.item.id) }
                if let hostBookmark = restored.hostBookmark { bookmarks[restored.item.id] = hostBookmark }
                if restored.needsNewBookmark { needsBookmarks.append(restored.item) }
                if row.selected { restoredSelection.insert(restored.item.id) }
            }

            items = restoredItems
            let validIDs = Set(restoredItems.map(\.id))
            selection = restoredSelection.intersection(validIDs)
            anchor = snapshot.anchorID.flatMap { validIDs.contains($0) ? $0 : nil }
            placedFrame = snapshot.placement
            if isPinned != snapshot.isPinned { isPinned = snapshot.isPinned }
            makeBookmarks(for: needsBookmarks)
            scheduleAvailabilityCheck()
            return
        }

        // Merge into an existing shelf without dropping rows already added to Stow.
        var needsBookmarks: [TrayItem] = []
        for row in snapshot.rows {
            let restored = restoreRow(row)
            if let index = matchingRowIndex(for: restored.item) {
                let existingID = items[index].id
                if restored.item.isAvailable || !items[index].isAvailable {
                    let updated = restored.item
                    items[index].name = updated.name
                    items[index].size = updated.size
                    items[index].url = updated.url
                    items[index].isFolder = updated.isFolder
                    if let identity = updated.identity { items[index].identity = identity }
                    items[index].availability = updated.availability
                    if let scope = restored.scopedURL {
                        keepAccess(scope, for: existingID)
                    } else if !items[index].isAvailable {
                        releaseAccess(for: [existingID])
                    }
                    if let hostBookmark = restored.hostBookmark, bookmarks[existingID] == nil {
                        bookmarks[existingID] = hostBookmark
                    }
                    if restored.needsNewBookmark || (items[index].isAvailable && bookmarks[existingID] == nil) {
                        needsBookmarks.append(items[index])
                    }
                } else {
                    restored.scopedURL?.stopAccessingSecurityScopedResource()
                    if let hostBookmark = restored.hostBookmark, bookmarks[existingID] == nil {
                        bookmarks[existingID] = hostBookmark
                    }
                }
            } else {
                items.append(restored.item)
                if let scope = restored.scopedURL { keepAccess(scope, for: restored.item.id) }
                if let hostBookmark = restored.hostBookmark { bookmarks[restored.item.id] = hostBookmark }
                if restored.needsNewBookmark { needsBookmarks.append(restored.item) }
                if row.selected { selection.insert(restored.item.id) }
            }
        }
        if placedFrame == nil { placedFrame = snapshot.placement }
        if anchor == nil, let candidate = snapshot.anchorID, items.contains(where: { $0.id == candidate }) {
            anchor = candidate
        }
        makeBookmarks(for: needsBookmarks)
        scheduleAvailabilityCheck()
    }

    /// Adds files dropped on a helper from Stow 0.1.19 or earlier while it was handing the Tray over.
    func appendDropsFromAgent(_ rows: [TrayHandoffRow]) {
        guard !rows.isEmpty else { return }
        retainAfterInteraction()
        notice = nil
        collected = nil

        var touchedIDs: Set<UUID> = []
        var addedCount = 0
        var needsBookmarks: [TrayItem] = []

        for row in rows {
            let restored = restoreRow(row)
            if let index = matchingRowIndex(for: restored.item) {
                let existingID = items[index].id
                items[index].name = restored.item.name
                items[index].size = restored.item.size
                items[index].url = restored.item.url
                items[index].isFolder = restored.item.isFolder
                if let identity = restored.item.identity { items[index].identity = identity }
                items[index].availability = restored.item.availability
                if let scope = restored.scopedURL {
                    keepAccess(scope, for: existingID)
                } else if !items[index].isAvailable {
                    releaseAccess(for: [existingID])
                }
                if let hostBookmark = restored.hostBookmark { bookmarks[existingID] = hostBookmark }
                if items[index].isAvailable { needsBookmarks.append(items[index]) }
                touchedIDs.insert(existingID)
            } else {
                items.append(restored.item)
                if let scope = restored.scopedURL { keepAccess(scope, for: restored.item.id) }
                if let hostBookmark = restored.hostBookmark { bookmarks[restored.item.id] = hostBookmark }
                if restored.needsNewBookmark || (restored.item.isAvailable && bookmarks[restored.item.id] == nil) {
                    needsBookmarks.append(restored.item)
                }
                touchedIDs.insert(restored.item.id)
                addedCount += 1
            }
        }

        if !path.isEmpty { path = [] }
        pointOut(touchedIDs, added: addedCount)
        makeBookmarks(for: needsBookmarks)
        scheduleAvailabilityCheck()
    }

    private func matchingRowIndex(for candidate: TrayItem) -> Int? {
        if let byID = items.firstIndex(where: { $0.id == candidate.id }) { return byID }
        if let byIdentity = items.firstIndex(where: { TrayRules.isSameFile($0, candidate) }) { return byIdentity }
        if let standardPath = candidate.url?.standardizedFileURL.path,
           let byPath = items.firstIndex(where: { $0.url?.standardizedFileURL.path == standardPath }) {
            return byPath
        }
        return nil
    }

    /// Stops `action` before it uses rows whose files aren't usable, and asks about them in the
    /// footer instead. `skipping` goes on with the rest without asking (the notice's own button).
    /// Returns the rows to act on, or nil when the action has to wait.
    private func usableTargets(_ rows: [TrayItem], for action: TrayUnavailableNotice.Action?,
                               skipping: Bool = false) -> [TrayItem]? {
        let checked = revalidate(rows)
        let unusable = checked.filter { $0.url != nil && !$0.isAvailable }
        let usable = checked.filter(\.isAvailable)
        guard !unusable.isEmpty else { notice = nil; return usable }
        // Nothing left to act on, or an action that writes something: ask first.
        if usable.isEmpty || (action != nil && !skipping) {
            withAnimation(Motion.current(Motion.status)) {
                notice = TrayUnavailableNotice(targets: checked.map(\.id), action: action)
            }
            return nil
        }
        notice = nil
        return usable
    }

    /// The notice's button that goes on without the missing rows.
    func continueWithoutUnavailable() {
        guard let action = notice?.action, noticeRows.usable > 0 else { return }
        notice = nil
        switch action {
        case .pack: pack(skippingUnavailable: true)
        case .extract: extract(skippingUnavailable: true)
        case .collect: beginCollecting(skippingUnavailable: true)
        case .openInMainWindow: sendToMainWindow(skippingUnavailable: true)
        }
    }

    /// The notice's Remove: takes the rows it's about off the Tray (undoable, like any removal).
    func removeUnavailable() {
        let ids = noticeRows.unavailable.map(\.id)
        notice = nil
        guard !ids.isEmpty else { return }
        takeOff(Set(ids), actionName: String(localized: "Remove from Tray"))
    }

    func dismissNotice() { notice = nil }

    /// A row Locate can help with: one at the Tray's top level whose file can't be found or read.
    /// A disk that isn't connected wants connecting, and a file in the Trash putting back.
    func locatable(_ row: TrayItem) -> TrayItem? {
        guard path.isEmpty, items.contains(where: { $0.id == row.id }) else { return nil }
        switch row.availability {
        case .missing, .noAccess: return row
        case .available, .inTrash, .offline: return nil
        }
    }

    var locatableSelection: TrayItem? {
        guard selection.count == 1, let id = selection.first, let row = items.first(where: { $0.id == id }) else { return nil }
        return locatable(row)
    }

    /// Locate…: people point Stow at the file, wherever it is now. The Open panel also gives
    /// Stow access to it. Choosing a file already on the Tray keeps that row and drops this one.
    func locate(_ id: UUID) {
        guard path.isEmpty, let row = items.first(where: { $0.id == id }) else { return }
        let interaction = beginRelatedInteraction()
        defer { endRelatedInteraction(interaction) }
        let picker = NSOpenPanel()
        picker.canChooseFiles = !row.isFolder
        picker.canChooseDirectories = row.isFolder
        picker.allowsMultipleSelection = false
        picker.prompt = String(localized: "Choose")
        picker.message = String(localized: "Locate “\(row.name)”")
        // Where it was seen last: its new place when it moved out of reach, else its old folder.
        if let url = row.url {
            picker.directoryURL = row.availability == .noAccess ? url : url.deletingLastPathComponent()
        }
        NSApp.activate()
        if picker.runModal() == .OK, let url = picker.url { relink(id, to: url) }
        panel?.makeKey()
    }

    /// Points a row at the file people chose for it, keeping its place and selection.
    func relink(_ id: UUID, to url: URL) {
        let chosen = TrayItem(url: url)
        func isChosenFile(_ other: TrayItem) -> Bool {
            other.url?.standardizedFileURL.path == url.standardizedFileURL.path || TrayRules.isSameFile(other, chosen)
        }
        if let other = items.first(where: { $0.id != id && isChosenFile($0) }) {
            items.removeAll { $0.id == id }
            selection.remove(id)
            releaseAccess(for: [id])
            pruneNotice()
            mark([other.id], announcing: String(localized: "Already on the Tray"))
            return
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].update(to: TrayLocator.Found(url: url, identity: chosen.identity, size: chosen.size, isFolder: chosen.isFolder))
        releaseAccess(for: [id])
        makeBookmarks(for: [items[index]])
        pruneNotice()
        mark([id], announcing: String(localized: "Found “\(items[index].name)”"))
    }

    /// Marks the rows that just arrived and lets them go after a moment, fading out like any
    /// status change (DESIGN.md › Motion). Rows dropped a second time are marked too: that is
    /// the answer to "did it go in?" when nothing new was added.
    private func pointOut(_ ids: Set<UUID>, added: Int) {
        guard !ids.isEmpty else { return }
        let already = ids.count - added
        let announcement = switch (added, already) {
        case (0, _): String(localized: "Already on the Tray")
        case (_, 0): String(localized: "Added \(added) items to the Tray")
        default: String(localized: "Added \(added) items to the Tray, \(already) already there")
        }
        mark(ids, announcing: announcement)
    }

    private func mark(_ ids: Set<UUID>, announcing announcement: String) {
        arrived = ids
        AccessibilityNotification.Announcement(announcement).post()
        arrivalTask?.cancel()
        arrivalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self else { return }
            withAnimation(Motion.current(Motion.status)) { self.arrived = [] }
        }
    }

    /// Design review: rows pointed out as if just dropped, held until the scene is captured.
    func showArrivalForDemo(_ ids: Set<UUID>) { arrived = ids }

    /// Design review: the footer asking about rows that can't be used (#393).
    func showNoticeForDemo(_ targets: [UUID], action: TrayUnavailableNotice.Action?) {
        notice = TrayUnavailableNotice(targets: targets, action: action)
    }

    /// Design review: the footer while Save To copies a temporary result.
    func showSavingForDemo() { isSavingTemporaryResult = true }

    /// Design review: the folder-name question answered with a name that's taken.
    func showCollectProblemForDemo(_ name: String) {
        collectingName = name
        collectProblem = String(localized: "This folder already has an item named “\(name)”.")
    }

    /// A row's own ⓧ: that row only, whatever else is selected.
    func remove(_ item: TrayItem) {
        takeOff([item.id], actionName: String(localized: "Remove from Tray"))
    }

    /// Remove from Tray (right-click and More menus): everything selected. Nothing selected, nothing removed (Clear
    /// Tray is for all of it). The files themselves never move.
    func removeSelected() {
        guard path.isEmpty, !selection.isEmpty else { return }
        takeOff(selection, actionName: String(localized: "Remove from Tray"))
    }

    func clear() {
        guard !isCopying else { return }
        path = []
        takeOff(Set(items.map(\.id)), actionName: String(localized: "Clear Tray"))
    }

    /// Takes rows off the Tray and registers putting them back, so ⌘Z restores them in place.
    /// Owned temporary groups (#179) are deleted from disk when their row leaves; Undo only
    /// restores the row when the folder is still present.
    private func takeOff(_ ids: Set<UUID>, actionName: String) {
        guard !isCopying else { return }
        let removed = items.enumerated().filter { entry in
            guard ids.contains(entry.element.id) else { return false }
            guard entry.element.isTemporaryGroup, let url = entry.element.url else { return true }
            return !packProtects(url)
        }.map { (index: $0.offset, item: $0.element) }
        guard !removed.isEmpty else { return }
        let selected = selection
        let removedIDs = Set(removed.map { $0.item.id })
        // The arrow keys go on from here, not from the top.
        if let place = items.firstIndex(where: { $0.id == cursor }), removedIDs.contains(items[place].id) {
            cursor = items[..<place].last { !removedIDs.contains($0.id) }?.id
        }
        items.removeAll { removedIDs.contains($0.id) }
        selection.subtract(removedIDs)
        collected = nil
        releaseAccess(for: removedIDs)
        pruneNotice()
        for entry in removed where entry.item.isTemporaryGroup {
            if let url = entry.item.url, TrayTemporaryGroups.isOwned(url) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        registerUndo(actionName) { tray in
            tray.putBack(removed, selection: selected.intersection(removedIDs), actionName: actionName)
        }
    }

    /// Drops a temporary group row after successful pack cleanup without deleting again.
    func removeCleanedTemporaryGroup(at url: URL) {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let ids = Set(items.filter {
            $0.isTemporaryGroup && $0.url?.resolvingSymlinksInPath().standardizedFileURL.path == path
        }.map(\.id))
        guard !ids.isEmpty else { return }
        items.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        releaseAccess(for: ids)
        pruneNotice()
        if let collected, collected.resolvingSymlinksInPath().standardizedFileURL.path == path {
            self.collected = nil
        }
    }

    /// One undo step. While undoing or redoing, the manager is already collecting the inverse step.
    private func registerUndo(_ actionName: String, _ handler: @escaping (TrayController) -> Void) {
        let grouping = !undoManager.isUndoing && !undoManager.isRedoing
        if grouping { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self, handler: handler)
        undoManager.setActionName(actionName)
        if grouping { undoManager.endUndoGrouping() }
    }

    /// Undo: the rows return where they were (a file dropped again since isn't doubled), ringed
    /// like a drop, and the step can be redone.
    private func putBack(_ removed: [(index: Int, item: TrayItem)], selection restored: Set<UUID>, actionName: String) {
        let present = Set(items.compactMap { $0.url?.standardizedFileURL.path })
        var back: [TrayItem] = []
        for entry in removed.sorted(by: { $0.index < $1.index }) {
            if let path = entry.item.url?.standardizedFileURL.path, present.contains(path) { continue }
            // Dropped again under a new name since: that row is this file.
            if items.contains(where: { TrayRules.isSameFile($0, entry.item) }) { continue }
            // Temporary groups deleted on takeOff cannot return unless the folder was restored.
            if entry.item.isTemporaryGroup, let url = entry.item.url,
               !FileManager.default.fileExists(atPath: url.path) { continue }
            items.insert(entry.item, at: min(entry.index, items.count))
            back.append(entry.item)
        }
        let ids = Set(back.map(\.id))
        selection = restored.intersection(ids)
        registerUndo(actionName) { tray in tray.takeOff(ids, actionName: actionName) }
        guard !ids.isEmpty else { return }
        // Their files may have moved or gone while they were off the Tray.
        scheduleAvailabilityCheck()
        mark(ids, announcing: String(localized: "Put back on the Tray"))
    }

    /// Right-click or ⌃-click on a row: the menu acts on that row. Selected already, the whole
    /// selection stays; otherwise the row becomes the selection first, as in Finder.
    func selectForMenu(_ id: UUID) {
        guard !selection.contains(id) else { return }
        selection = [id]
        anchor = id
        cursor = id
        collected = nil
    }

    func click(_ item: TrayItem, command: Bool, shift: Bool) {
        let result = TrayRules.select(item.id, in: visibleItems.map(\.id), current: selection, anchor: anchor,
                                      command: command, shift: shift)
        collected = nil
        selection = result.selection
        anchor = result.anchor
        cursor = item.id
    }

    /// The row the keyboard is on: the last one clicked, or the arrow keys went to.
    private(set) var cursor: UUID?

    /// The arrow keys: the row above or below, which is selected; ⇧ extends the selection to it, as in Finder.
    /// With the keyboard on none, or on one that has gone, they start at that end of the rows.
    func move(up: Bool, extending: Bool) {
        let rows = visibleItems
        let next = if let index = rows.firstIndex(where: { $0.id == cursor }) { up ? index - 1 : index + 1 } else { up ? rows.count - 1 : 0 }
        guard !rows.isEmpty else { return }
        click(rows[min(max(next, 0), rows.count - 1)], command: false, shift: extending)
    }

    /// Return opens the row the keyboard is on.
    func openCursor() {
        guard let row = visibleItems.first(where: { $0.id == cursor }) else { return }
        open(row)
    }

    func open(_ item: TrayItem) {
        // A row whose file can't be used says so in the footer, with Locate and Remove.
        guard let item = usableTargets([item], for: nil)?.first else { return }
        if item.isFolder, let url = item.url {
            browsed[url] = TrayRules.children(of: url)
            path.append(item)
            selection = []
            anchor = nil
            cursor = nil
        } else if item.isArchive, let url = item.url {
            app?.openInBrowser(url)
        } else if let url = item.url {
            NSWorkspace.shared.open(url)
        }
    }

    func goBack() {
        guard !path.isEmpty else { return }
        path.removeLast()
        selection = []
        anchor = nil
        cursor = nil
    }

    /// The selection, or everything shown when nothing is selected.
    var targets: [TrayItem] {
        let chosen = visibleItems.filter { selection.contains($0.id) }
        return chosen.isEmpty ? visibleItems : chosen
    }
    /// The targets' files that can be used now; rows that can't say why themselves.
    var targetURLs: [URL] { targets.filter(\.isAvailable).compactMap(\.url) }
    var packActionTitle: String {
        selection.isEmpty ? String(localized: "Pack All Shown") : String(localized: "Pack Selected")
    }
    var opensArchiveInMainWindow: Bool {
        let urls = targetURLs
        return urls.count == 1 && ArchiveTypes.type(forFileName: urls[0].lastPathComponent) != nil
    }
    var mainWindowActionTitle: String {
        opensArchiveInMainWindow ? String(localized: "Open Archive in Full Window") : String(localized: "Open Packing Window…")
    }

    // MARK: - Actions

    func pack() { pack(skippingUnavailable: false) }

    /// Pack never meets a missing file late (#393): rows that can't be used stop it here, with
    /// the choice to pack the others, before the sheet suggests a name or a place.
    func pack(skippingUnavailable: Bool) {
        guard !isCopying else { return }
        let shown = targets
        if shown.allSatisfy({ $0.url == nil }) { // sample items
            app?.packRequest = PackRequest(files: shown.map { PackFile(path: $0.name, size: $0.size) })
            NSApp.activate()
            return
        }
        guard let chosen = usableTargets(shown, for: .pack, skipping: skippingUnavailable) else { return }
        let urls = chosen.compactMap(\.url)
        guard !urls.isEmpty else { return }
        // Only top-level owned temporary groups: packing their children must not delete the parent.
        let cleanup = path.isEmpty
            ? chosen.filter(\.isTemporaryGroup).compactMap(\.url).filter { TrayTemporaryGroups.isOwned($0) }
            : []
        startPack(urls, cleanup)
        NSApp.activate()
    }

    var canExtract: Bool { targets.contains { $0.isArchive && $0.url != nil } }

    func extract() { extract(skippingUnavailable: false) }

    func extract(skippingUnavailable: Bool) {
        let archives = targets.filter { $0.isArchive && $0.url != nil }
        guard !archives.isEmpty,
              let usable = usableTargets(archives, for: .extract, skipping: skippingUnavailable) else { return }
        let urls = usable.compactMap(\.url)
        guard !urls.isEmpty else { return }
        app?.system.perform(.extractHere, on: urls)
    }

    /// Asks for the folder's name inside the Tray. Defaults to an app-managed temporary group
    /// (#179); Where remains available to Keep / save the group somewhere persistent.
    func beginCollecting(remembered: URL? = GatherDestination.remembered(), skippingUnavailable: Bool = false) {
        guard !isCopying, targets.contains(where: { $0.url != nil }),
              let usable = usableTargets(targets, for: .collect, skipping: skippingUnavailable), !usable.isEmpty else { return }
        failure = nil
        collected = nil
        // remembered still feeds collectPlaces; the default destination is temporary.
        _ = remembered
        collectDestination = TrayTemporaryGroups.root()
        collectingName = suggestedName(in: collectDestination)
        panel?.makeKey()
    }

    /// "New Folder", or the first free variant once there's a folder to check.
    private func suggestedName(in folder: URL?) -> String {
        let base = String(localized: "New Folder")
        return folder.map { TrayRules.freeName(base, in: $0) } ?? base
    }

    /// The folders the items come from, for the Where menu.
    var collectSources: [GatherDestination.Source] { GatherDestination.sources(of: targetURLs) }

    /// Other places offered in the Where menu: the folder last chosen for a mix, Desktop and
    /// Downloads, leaving out any already listed as a source.
    var collectPlaces: [URL] {
        let listed = Set(collectSources.map(\.folder.standardizedFileURL.path))
        var seen = listed
        let home = FolderAccess.home
        let candidates = [GatherDestination.remembered(), home.appending(path: "Desktop", directoryHint: .isDirectory),
                          home.appending(path: "Downloads", directoryHint: .isDirectory)].compactMap { $0 }
        return candidates.filter {
            !TrayTemporaryGroups.isOwned($0) && seen.insert($0.standardizedFileURL.path).inserted
        }
    }

    var collectsFromSeveralFolders: Bool { collectSources.count > 1 }

    /// Picks where the new folder goes. A name Stow suggested follows the folder ("New Folder 2"
    /// if that one has a "New Folder"); a name people typed stays.
    func chooseCollectDestination(_ folder: URL) {
        let typed = collectingName
        let suggested = typed == suggestedName(in: collectDestination)
        collectDestination = folder
        if suggested { collectingName = suggestedName(in: folder) }
        collectProblem = nil
    }

    /// The Where menu's Other…: any folder, from an Open panel (which also lets Stow write there).
    func chooseOtherCollectDestination() {
        let interaction = beginRelatedInteraction()
        defer { endRelatedInteraction(interaction) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = collectDestination
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose where the new folder goes.")
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { chooseCollectDestination(url) }
        self.panel?.makeKey()
    }

    /// Copies the items into a new folder where people chose, named by them, and puts that
    /// folder on the Tray in their place. Copies, never moves: the originals stay where they were.
    func collectIntoFolder(copy: @escaping @Sendable ([URL], String, URL) async throws -> URL = {
        try await TrayCollection.collect($0, named: $1, into: $2)
    }) async {
        guard !isCopying else { return }
        guard let typed = collectingName else { return }
        let chosen = targets.filter { $0.url != nil && $0.isAvailable }
        let urls = chosen.compactMap(\.url)
        guard !urls.isEmpty else { collectingName = nil; return }
        // Return in the name field before a folder was chosen: say what's missing, keep the question.
        guard let parent = collectDestination else {
            collectProblem = String(localized: "Choose where the new folder goes.")
            return
        }
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        // A name that can't be used is answered under the field, which keeps what was typed.
        guard !name.isEmpty, !PathParts.hasSlash(name) else {
            collectProblem = String(localized: "Enter a name without a slash.")
            return
        }
        guard !FileManager.default.fileExists(atPath: parent.appending(path: name).path) else {
            collectProblem = String(localized: "This folder already has an item named “\(name)”.")
            return
        }
        collectingName = nil
        let interaction = beginRelatedInteraction()
        let authorizedFolder = await FolderAccess.shared.writableFolder(
            parent, for: .explained(String(localized: "Stow needs access to this folder to collect the Tray’s items into it.")))
        endRelatedInteraction(interaction)
        guard let folder = authorizedFolder else { collectingName = typed; return }
        if chosen.contains(where: { $0.isTemporaryGroup && ($0.url.map(packProtects) ?? false) }) {
            collectingName = typed
            collectProblem = String(localized: "A temporary item is still needed for packing.")
            return
        }
        let destination = folder.appending(path: name, directoryHint: .isDirectory)
        do {
            // Only knowable once the folder is readable: ask again, with what was typed.
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                collectingName = typed
                collectDestination = folder
                collectProblem = String(localized: "This folder already has an item named “\(name)”.")
                return
            }
            try await collecting { try await copy(urls, name, folder) }
        } catch where error is CancellationError || EngineError(error).failure == .cancelled {
            // Nothing was collected; the rows and the question stay.
            collectingName = typed
            return
        } catch let retained as TrayCollection.RetainedCopies {
            failure = Self.failure(String(localized: "Couldn’t collect the files."), retained)
            return
        } catch let recursive as TrayCollection.RecursiveDestination {
            collectingName = typed
            collectDestination = folder
            collectProblem = recursive.localizedDescription
            return
        } catch {
            failure = Failure(error, .copy, name: name, destination: folder)
            return
        }
        // Remember mix destinations only for persistent folders — never the temporary root (#179).
        let temporary = TrayTemporaryGroups.isOwned(folder)
        if !temporary {
            GatherDestination.remember(folder, for: urls)
        }
        let ids = Set(chosen.map(\.id))
        let absorbedTemps = chosen.filter(\.isTemporaryGroup).compactMap(\.url)
        path = []
        items.removeAll { ids.contains($0.id) }
        releaseAccess(for: ids)
        // Inputs that were themselves owned temps are disposable once copied into the new folder.
        for url in absorbedTemps where TrayTemporaryGroups.isOwned(url) {
            try? FileManager.default.removeItem(at: url)
        }
        let made = TrayItem(url: destination, isTemporaryGroup: temporary)
        items.append(made)
        selection = []
        collectedBySaving = false
        withAnimation(Motion.current(Motion.status)) { collected = destination }
        mark([made.id], announcing: Self.collectedTitle(destination, temporary: temporary))
    }

    /// Keeps the Tray out, and its rows, while `copy` runs.
    private func collecting(_ copy: @escaping () async throws -> URL) async throws {
        isCollecting = true
        let interaction = beginRelatedInteraction()
        let task = Task { try await copy() }
        collectTask = task
        let notice = Task {
            try await Task.sleep(for: .milliseconds(300))
            showsCollecting = true
        }
        defer {
            notice.cancel()
            collectTask = nil
            showsCollecting = false
            isCollecting = false
            endRelatedInteraction(interaction)
        }
        _ = try await task.value
    }

    func cancelCollecting() { collectTask?.cancel() }

    private func packProtects(_ folder: URL) -> Bool {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return app?.archiveSessions.contains { session in
            session.pendingCommands > 0 || session.packing.separate.protects(folder)
                || session.packRequests.flatMap(\.origins).contains { PathParts.contains($0.standardizedFileURL.path, in: path) }
        } ?? false
    }

    /// Save To acts on one complete owned result, never on a folder's children or unrelated inputs.
    var temporaryResultToSave: TrayItem? {
        // An existing Pack sheet, gather or retryable job may own this group's cleanup. Wait
        // for packing to finish/dismiss instead of racing its source removal with export.
        // Read the concrete states, not AppState.isBusy (which itself includes Tray saving).
        let hasPackingWork = app?.archiveSessions.contains {
            $0.pendingCommands > 0 || !$0.packRequests.isEmpty || $0.packing.hasActivity
                || $0.archiveDraft?.packRequest != nil || $0.archiveDraft?.isSaving == true
        } ?? false
        guard !hasPackingWork, path.isEmpty, targets.count == 1, let item = targets.first,
              item.isTemporaryGroup, item.isAvailable, let url = item.url, TrayExport.isOwnedResult(url) else { return nil }
        return item
    }

    func beginSavingTemporaryResult() {
        guard !isCopying, saveTask == nil, temporaryResultToSave != nil else { return }
        saveTask = Task { [weak self] in
            await self?.saveTemporaryResult()
            self?.saveTask = nil
        }
    }

    func cancelSavingTemporaryResult() {
        saveTask?.cancel()
        savePanel?.cancel(nil)
    }

    /// The injected boundaries let transaction tests exercise cancellation without desktop panels.
    func saveTemporaryResult(chooseDestination: (() async -> URL?)? = nil,
                             copy: @escaping @Sendable (URL, URL) async throws -> URL = { try await TrayExport.save($0, into: $1) }) async {
        guard !isCopying, let item = temporaryResultToSave, let source = item.url else { return }
        isSavingTemporaryResult = true
        let interaction = beginRelatedInteraction()
        defer {
            savePanel = nil
            isSavingTemporaryResult = false
            endRelatedInteraction(interaction)
        }
        failure = nil
        let destination: URL?
        if let chooseDestination {
            destination = await chooseDestination()
        } else {
            let picker = NSOpenPanel()
            savePanel = picker
            picker.canChooseFiles = false
            picker.canChooseDirectories = true
            picker.canCreateDirectories = true
            picker.prompt = String(localized: "Save Here")
            picker.message = String(localized: "Choose where to save “\(item.name)”.")
            picker.directoryURL = settings.string(forKey: TrayExport.destinationKey).map { URL(filePath: $0) }
            NSApp.activate()
            let response = if let panel { await picker.beginSheetModal(for: panel) } else { await picker.begin() }
            destination = response == .OK ? picker.url : nil
        }
        guard let destination, !Task.isCancelled else { return }
        let scoped = destination.startAccessingSecurityScopedResource()
        var retainsScope = false
        defer { if scoped && !retainsScope { destination.stopAccessingSecurityScopedResource() } }
        do {
            let result = try await copy(source, destination)
            // Copy has committed: even if Cancel arrives now, keep and report the valid output.
            if scoped {
                exportedResultScopes.append(destination)
                retainsScope = true
            }
            settings.set(destination.path, forKey: TrayExport.destinationKey)
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                let saved = TrayItem(url: result)
                items[index] = saved
                if selection.remove(item.id) != nil { selection.insert(saved.id) }
                collected = result
                collectedBySaving = true
                mark([saved.id], announcing: String(localized: "Saved “\(saved.name)”."))
            }
            // A preview or an already-open Pack request can still own the temporary path.
            // Reclaim it in the normal abandoned-group sweep on the next launch, not here.
            if !isPinned { hide() }
        } catch is CancellationError {
            // The private copy was discarded; rows, selection and the original remain.
        } catch let retained as TrayCollection.RetainedCopies {
            failure = Self.failure(String(localized: "Couldn’t save the Tray result."), retained)
        } catch {
            failure = Failure(error, .copy, name: item.name, destination: destination)
        }
    }

    private static func failure(_ title: String, _ retained: TrayCollection.RetainedCopies) -> Failure {
        var failure = Failure(title, advice: PublicationRecovery.retained(retained.locations).message,
                              code: ErrorCode(.copy, .unknown), error: retained.copyError)
        failure.diagnostic = String(describing: retained.copyError) + "\nCleanup: " + String(describing: retained.cleanupError)
        return failure
    }

    /// "Collected in “Desktop”", or a temporary note when the group is app-owned (#179).
    static func collectedTitle(_ made: URL, temporary: Bool = false, saved: Bool = false) -> String {
        if temporary {
            return String(localized: "Collected for packing")
        }
        if saved {
            return String(localized: "Saved in “\(FileManager.default.displayName(atPath: made.deletingLastPathComponent().path))”")
        }
        return String(localized: "Collected in “\(FileManager.default.displayName(atPath: made.deletingLastPathComponent().path))”")
    }

    func revealCollected() {
        guard let collected else { return }
        NSWorkspace.shared.activateFileViewerSelecting([collected])
    }

    func share(from view: NSView?) {
        guard let urls = usableTargets(targets, for: nil)?.compactMap(\.url), !urls.isEmpty,
              let view = view ?? panel?.contentView else { return }
        let token = beginRelatedInteraction()
        let session = TrayShareSession(items: urls) { [weak self] in
            self?.endRelatedInteraction(token)
            self?.shareSessions[token] = nil
        }
        shareSessions[token] = session
        session.show(from: view)
    }

    func reveal() {
        guard let urls = usableTargets(targets, for: nil)?.compactMap(\.url), !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// One archive opens in the browser; anything else becomes a Pack sentence in the main window.
    func sendToMainWindow(skippingUnavailable: Bool = false) {
        guard targets.contains(where: { $0.url != nil }),
              let urls = usableTargets(targets, for: .openInMainWindow, skipping: skippingUnavailable)?.compactMap(\.url),
              !urls.isEmpty else { return }
        if urls.count == 1 && ArchiveTypes.type(forFileName: urls[0].lastPathComponent) != nil {
            urls.forEach { app?.openInBrowser($0) }
        } else {
            app?.pack(urls)
        }
        NSApp.activate()
    }

    func quickLook() {
        guard let urls = usableTargets(targets, for: nil)?.compactMap(\.url), !urls.isEmpty, let panel else { return }
        retainAfterInteraction()
        panel.previewURLs = urls
        panel.makeKey()
        let preview = QLPreviewPanel.shared()!
        if preview.isVisible { preview.reloadData() } else { preview.makeKeyAndOrderFront(nil) }
    }

    // MARK: - Panel

    /// Stationary: when macOS reveals the desktop (a click on the wallpaper, the default since
    /// macOS 14), it moves the other windows off the screen. A Tray brought out from the menu bar
    /// then went with them and showed only as a sliver at the bottom edge (#287).
    static let panelBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    func releaseHiddenPanel() {
        guard !isShown, !hasRelatedInteraction, !dragStarted else { return }
        // Ancestors supply Back and preserve the stable row IDs used by selection and Undo.
        let folders = Set(path.compactMap(\.url))
        browsed = browsed.filter { folders.contains($0.key) }
        guard let panel, !panel.isVisible else { return }
        if let rowMonitor { NSEvent.removeMonitor(rowMonitor); self.rowMonitor = nil }
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver); self.moveObserver = nil }
        panel.contentView = nil
        self.panel = nil
        press = nil
        hoveredRow = nil
        isHovered = false
    }

    private func makePanel() -> TrayPanel {
        let panel = TrayPanel(contentRect: frame(),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        panel.level = .floating
        panel.collectionBehavior = Self.panelBehavior
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        // The view draws the shadow: the window server's follows the square frame once the panel is
        // key, which showed as square corners behind the rounded panel.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        let host = TrayHostingView(rootView: TrayView(tray: self).environment(app ?? AppState()))
        host.sizingOptions = []
        host.trayUndoManager = undoManager
        panel.contentView = host
        panel.trayUndoManager = undoManager
        panel.dragEnded = { [weak self] in
            self?.dragStarted = false
            self?.press = nil
            self?.mouseUp()
        }
        installRowDrag(in: panel)
        // Clicked back into after working elsewhere, where files may have been moved or deleted.
        let keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel,
                                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleAvailabilityCheck() }
        }
        availabilityObservers.append((NotificationCenter.default, keyObserver))
        moveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel,
                                                              queue: .main) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel, !self.isPlacing else { return }
                self.placedFrame = panel.frame
            }
        }
        return panel
    }

    /// Dragging any selected row drags every selected item out (files are real, so plain URLs).
    private func installRowDrag(in panel: TrayPanel) {
        rowMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]) { [weak self, weak panel] event in
            let box = TrayEventBox(event: event)
            return MainActor.assumeIsolated {
                TrayEventBox(event: self?.handleRow(box.event, in: panel) ?? box.event)
            }.event
        }
    }

    private func handleRow(_ event: NSEvent?, in panel: TrayPanel?) -> NSEvent? {
        guard let event, let panel, event.window === panel else { return event }
        switch event.type {
        case .rightMouseDown:
            if let hoveredRow { selectForMenu(hoveredRow) }
        case .leftMouseDown where event.modifierFlags.contains(.control):
            if let hoveredRow { selectForMenu(hoveredRow) }
        case .leftMouseDown:
            press = hoveredRow.map { (event.locationInWindow, $0) }
            dragStarted = false
        case .leftMouseDragged:
            guard let press, !dragStarted else { return dragStarted ? nil : event }
            let moved = hypot(event.locationInWindow.x - press.point.x, event.locationInWindow.y - press.point.y)
            guard moved > 4 else { return event }
            if !selection.contains(press.id) { selection = [press.id]; anchor = press.id; cursor = press.id }
            // Rows whose files can't be used don't go along; their rows say why.
            let urls = visibleItems.filter { selection.contains($0.id) && $0.isAvailable }.compactMap(\.url)
            guard !urls.isEmpty, let view = panel.contentView else { return event }
            dragStarted = true
            let point = view.convert(event.locationInWindow, from: nil)
            let dragItems = urls.enumerated().map { index, url in
                let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                let offset = CGFloat(min(index, 4)) * 6
                item.setDraggingFrame(NSRect(x: point.x - 24 + offset, y: point.y - 24 - offset, width: 48, height: 48),
                                      contents: NSWorkspace.shared.icon(forFile: url.path))
                return item
            }
            view.beginDraggingSession(with: dragItems, event: event, source: panel)
            return nil
        default:
            press = nil
            dragStarted = false
        }
        return event
    }
}

private struct TrayEventBox: @unchecked Sendable { let event: NSEvent? }

/// Holds the status item's action (NSStatusBarButton needs an Objective-C target).
/// Takes files dropped on the menu-bar icon, as its window's delegate (#180).
private final class StatusDropTarget: NSObject, NSWindowDelegate, NSDraggingDestination {
    weak var tray: TrayController?
    init(tray: TrayController) { self.tray = tray }

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        tray?.iconDragEntered(sender.draggingPasteboard) == true ? .copy : []
    }
    func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        tray?.iconAccepts(sender.draggingPasteboard) == true ? .copy : []
    }
    func draggingExited(_ sender: (any NSDraggingInfo)?) { tray?.iconDragExited() }
    func draggingEnded(_ sender: any NSDraggingInfo) { tray?.iconDragExited() }
    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        tray?.dropOnIcon(sender.draggingPasteboard) ?? false
    }
}

/// What the menu-bar icon's menu does. Its commands run from the main queue, once the menu has closed.
final class StatusTarget: NSObject, NSMenuItemValidation {
    enum Command { case openStow, createArchive, settings, quit }
    var pendingCommand: Command?
    weak var tray: TrayController?
    init(tray: TrayController) { self.tray = tray }
    @objc func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            tray?.showStatusMenu()
        } else { tray?.toggle() }
    }
    @objc func openStow() { pendingCommand = .openStow }
    @objc func createArchive() { pendingCommand = .createArchive }
    @objc func settings() { pendingCommand = .settings }
    @objc func quit() { pendingCommand = .quit }

    func perform(_ command: Command) {
        switch command {
        case .openStow: tray?.app?.presentMostRecentArchive()
        case .createArchive: tray?.app?.beginNewArchive()
        case .settings: SettingsRouter.shared.show(.tray)
        case .quit: ApplicationLifecycle.quit()
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(createArchive) { return tray?.app?.passwords.question == nil }
        return true
    }
}

/// The Tray's window: can take the keyboard, drives Quick Look for real files, and is the drag source.
final class TrayPanel: NSPanel, QLPreviewPanelDataSource, NSDraggingSource {
    nonisolated(unsafe) var previewURLs: [URL] = []
    var border: TrayBorder = .accent
    var trayUndoManager: UndoManager?
    var dragEnded: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var undoManager: UndoManager? { trayUndoManager ?? super.undoManager }

    private var editingText: NSTextView? {
        (firstResponder as? NSTextView).flatMap { $0.isEditable ? $0 : nil }
    }

    /// ⌘Z and ⇧⌘Z go straight to the Tray's own history (outside a text field), whichever
    /// responder SwiftUI has made first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if editingText == nil, event.charactersIgnoringModifiers?.lowercased() == "z", let undo = trayUndoManager {
            if modifiers == .command { if undo.canUndo { undo.undo() }; return true }
            if modifiers == [.command, .shift] { if undo.canRedo { undo.redo() }; return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        let box = TrayPreviewBox(panel: panel)
        MainActor.assumeIsolated { box.panel?.dataSource = self }
    }
    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        let box = TrayPreviewBox(panel: panel)
        MainActor.assumeIsolated {
            if let panel = box.panel, panel.dataSource === self { panel.dataSource = nil }
        }
    }
    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURLs.count }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURLs.indices.contains(index) ? previewURLs[index] as NSURL : nil
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragEnded?()
    }

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .move, .link] : .copy
    }
}

private struct TrayPreviewBox: @unchecked Sendable { let panel: QLPreviewPanel? }

/// The Tray's content view hands Edit › Undo the Tray's history, so the menu reads
/// "Undo Remove from Tray" while the Tray is in front.
final class TrayHostingView<Content: View>: NSHostingView<Content> {
    var trayUndoManager: UndoManager?
    override var undoManager: UndoManager? { trayUndoManager ?? super.undoManager }
}

// MARK: - View

/// Glance's arrangement in a smaller frame: the controls on the glass, the files on a solid card
/// (DESIGN.md › "Content is the hero"). Radii are concentric: panel 20 ⊃ card 12 (8 in) ⊃ rows 8 (4 in).
struct TrayView: View {
    let tray: TrayController
    @Environment(AppState.self) private var app
    @Environment(\.reducesMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(SettingsKeys.trayBorder) private var borderName = TrayBorder.accent.rawValue
    @State private var isTargeted = false
    /// What the pin just changed, said for a moment under it; nil the rest of the time.
    @State private var pinNote: PinNote? = Self.pinNoteForDemo
    @FocusState private var isListFocused: Bool

    static let radius = Radius.card + Space.s
    static let size = CGSize(width: 300, height: 440)
    /// The header's circular controls (Back, Keep Tray Open, Close), and how far each reaches
    /// past its symbol.
    static let controlSize: CGFloat = 26
    static let controlInset: CGFloat = 4
    /// How long the pin's note stays before it fades.
    static let pinNoteDuration: Duration = .seconds(2)

    /// Design review: the note the scene starts with, held until it's captured.
    static var pinNoteForDemo: PinNote?

    struct PinNote: Equatable {
        let id = UUID()
        let pinned: Bool
    }
    /// Room around the panel for its shadow.
    static let shadowMargin: CGFloat = 24
    private var border: TrayBorder { TrayBorder(rawValue: borderName) ?? .accent }
    private var isEmpty: Bool { tray.visibleItems.isEmpty }
    private var hasFooter: Bool {
        tray.failure != nil || tray.notice != nil || tray.collectingName != nil || !tray.items.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            card
                .overlay(alignment: .topTrailing) {
                    if let pinNote { pinNoteCapsule(pinNote) }
                }
                .padding(.horizontal, Space.s)
                // Same 8 below the card as beside it when there's no footer.
                .padding(.bottom, hasFooter ? 0 : Space.s)
            if hasFooter { footer }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // The whole panel takes the drop, so letting go over the header or footer still lands;
        // the card is what lights up.
        .dropDestination(for: URL.self) { urls, _ in
            tray.add(urls)
            return true
        } isTargeted: { isTargeted = $0; tray.isDropTargeted = $0 }
        .accessibleGlass(in: RoundedRectangle(cornerRadius: Self.radius))
        .overlay {
            // Increase Contrast draws the chosen colour at full strength.
            RoundedRectangle(cornerRadius: Self.radius)
                .strokeBorder(border.color.opacity(ContrastStyle.resolve(contrast).increased ? 1 : 0.45), lineWidth: 1)
        }
        .background {
            RoundedRectangle(cornerRadius: Self.radius)
                .fill(.black.opacity(0.001))
                .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
        }
        // In from its edge and back out to it: a slight scale and a fade, a fade alone under Reduce Motion.
        .scaleEffect(tray.isPresented || reduceMotion ? 1 : 0.96, anchor: tray.edge)
        .opacity(tray.isPresented ? 1 : 0)
        .padding(Self.shadowMargin)
        .onHover { tray.isHovered = $0 }
        .onKeyPress(.space) {
            // It's typed in the name of the folder to collect into.
            guard tray.collectingName == nil else { return .ignored }
            tray.quickLook()
            return .handled
        }
        // Motion review: `-StowBurst tray-pin` clicks the pin, then presses Space on it.
        .onReceive(NotificationCenter.default.publisher(for: DemoBurst.request)) { note in
            switch note.object as? String {
            case "tray-pin-on": setPinned(true)
            case "tray-pin-off": setPinned(false)
            default: break
            }
        }
    }


    // MARK: Header

    private var header: some View {
        HStack(spacing: Space.s) {
            if let title = tray.folderTitle {
                Button("Back", systemImage: "chevron.left") { tray.goBack() }
                    .accessibilityLabel(String(localized: "Back"))
                    .labelStyle(.iconOnly)
                    .buttonStyle(ActionButtonStyle(iconOnly: true, height: Self.controlSize))
                    .help("Back to the Tray")
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle).accessibilityAddTraits(.isHeader)
            } else {
                Text("Tray").font(.headline).accessibilityAddTraits(.isHeader)
                if !tray.items.isEmpty {
                    Text("\(tray.items.count)")
                        .font(.caption.weight(.semibold))
                        .liveNumber()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                }
            }
            Spacer(minLength: Space.s)
            // Keep Tray Open and Close share Glance's window-control look: kept open is the filled
            // pin inside an accent ring, so it reads by shape as well as colour (#282). Close
            // stays beside it because it still closes a Tray that's kept open.
            HStack(spacing: 2) {
                Toggle(isOn: Binding(get: { tray.isPinned }, set: { setPinned($0) })) {
                    Label("Keep Tray Open", systemImage: tray.isPinned ? "pin.fill" : "pin")
                        .contentTransition(reduceMotion || Motion.byKeyboard ? .identity : .symbolEffect(.replace))
                }
                .toggleStyle(.button)
                .accessibilityLabel(String(localized: "Keep Tray Open"))
                .buttonStyle(ActionButtonStyle(iconOnly: true, height: Self.controlSize, isOn: tray.isPinned))
                .help(tray.isPinned ? String(localized: "The Tray stays open until you close it")
                                    : String(localized: "Keep the Tray open when you click elsewhere or switch apps"))
                Button("Close", systemImage: "xmark") { tray.hide() }
                    .accessibilityLabel(String(localized: "Close"))
                    .buttonStyle(ActionButtonStyle(iconOnly: true, height: Self.controlSize))
                    .help("Close the Tray. Its files stay for next time.")
                    // While a folder name is being typed, Escape cancels that instead.
                    .keyboardShortcut(tray.collectingName == nil && !tray.isCopying && tray.notice == nil
                                      ? .cancelAction : nil)
            }
            .labelStyle(.iconOnly)
        }
        // The circles reach past their symbols: pull them in so the symbols keep their old places.
        .padding(.leading, tray.folderTitle == nil ? Space.l : Space.l - Self.controlInset)
        .padding(.trailing, Space.l - Self.controlInset)
        .padding(.top, Space.m - Self.controlInset)
        .padding(.bottom, Space.s - Self.controlInset)
        // The header is the Tray's title bar: drag it to move the panel. The buttons in it keep
        // their clicks. (SwiftUI never passes a background drag to AppKit, so
        // `isMovableByWindowBackground` alone doesn't move it.)
        .contentShape(.rect)
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
    }

    /// Pins or unpins, then says for a moment what that means, since the pin alone doesn't tell
    /// whether the Tray hides on an outside click (#282). A key press (Space on the focused pin)
    /// changes it at once; the note still shows, unanimated.
    private func setPinned(_ pinned: Bool) {
        let animation = Motion.byKeyboard ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion)
        let note = PinNote(pinned: pinned)
        withAnimation(animation) {
            tray.isPinned = pinned
            pinNote = note
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.pinNoteDuration)
            // A later toggle has its own note and its own time.
            guard pinNote == note else { return }
            withAnimation(Motion.resolved(Motion.exit, reduceMotion: reduceMotion)) { pinNote = nil }
        }
    }

    /// A small glass capsule under the pin, the way Quick Look's preparing capsule hangs under the
    /// path: it drops 4 pt into place from the pin, and only fades under Reduce Motion. It doesn't
    /// take clicks, so a row under it stays reachable.
    private func pinNoteCapsule(_ note: PinNote) -> some View {
        Label {
            Text(note.pinned ? String(localized: "Stays open until you close it")
                             : String(localized: "Hides when you click elsewhere"))
        } icon: {
            // The pin's own colours: accent while kept open, secondary once it isn't.
            Image(systemName: note.pinned ? "pin.fill" : "pin.slash")
                .foregroundStyle(note.pinned ? AnyShapeStyle(.accentText) : AnyShapeStyle(.secondary))
        }
            .font(.callout.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, Space.m)
            .frame(height: 28)
            .accessibleGlass(in: .capsule)
            .padding(.top, Space.s)
            .padding(.trailing, Space.s)
            .allowsHitTesting(false)
            // The pin's own value says this to VoiceOver; a note that leaves on its own would only repeat it.
            .accessibilityHidden(true)
            .transition(reduceMotion ? .opacity
                        : .asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing))
                                        .combined(with: .offset(y: -4)),
                                      removal: .opacity))
    }

    // MARK: Card

    /// The solid card is the drop target, the same way the welcome window's is: a dashed edge
    /// while empty, the border colour and a light tint while something is held over it.
    private var card: some View {
        Group {
            if isEmpty { empty } else { list }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .overlay {
            if isTargeted { Rectangle().fill(border.color.opacity(0.08)).allowsHitTesting(false) }
        }
        .clipShape(.rect(cornerRadius: Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card)
                .strokeBorder(isTargeted ? AnyShapeStyle(border.color) : AnyShapeStyle(.separator),
                              style: StrokeStyle(lineWidth: isTargeted ? 2 : (isEmpty ? 1.5 : 1),
                                                 dash: isEmpty && !isTargeted ? [7, 6] : []))
        }
        .scaleEffect(isTargeted && !reduceMotion ? 1.015 : 1)
        .animation(Motion.resolved(Motion.target, reduceMotion: reduceMotion), value: isTargeted)
    }

    private var empty: some View {
        VStack(spacing: Space.m) {
            Image(systemName: tray.folderTitle == nil ? "tray.and.arrow.down" : "folder")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondaryText)
                .accessibilityHidden(true)
            if tray.folderTitle == nil {
                VStack(spacing: Space.xs) {
                    Text(isTargeted ? String(localized: "Let go to add") : String(localized: "Drop files here to gather them"))
                        .font(.headline)
                        .contentTransition(.opacity)
                    Text("Collect from different folders, then pack or drag them out together.")
                        .font(.callout)
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                Button("Add Files…") { chooseFiles() }
                    .controlSize(.large)
                    .padding(.top, Space.xs)
            } else {
                Text("This folder is empty").font(.headline)
            }
        }
        .padding(Space.xl)
    }

    private func chooseFiles() {
        let interaction = tray.beginRelatedInteraction()
        defer { tray.endRelatedInteraction(interaction) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add to Tray")
        NSApp.activate()
        if panel.runModal() == .OK { tray.add(panel.urls) }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Only the rows on show are drawn. With all 1,600 of a full Tray it took 2 s to open, and each
                // arrow key 0.6 s.
                LazyVStack(spacing: 2) {
                    ForEach(tray.visibleItems) { item in
                        TrayRow(tray: tray, item: item, isSelected: tray.selection.contains(item.id),
                                hasArrived: tray.arrived.contains(item.id), canRemove: tray.folderTitle == nil,
                                isFocused: isListFocused && tray.cursor == item.id) { isListFocused = true }
                    }
                }
                .padding(Space.xs)
            }
            .keepsTabOrderWhileScrolling()
            // The list has the keyboard, not its rows: one that's scrolled away isn't there to have it. The
            // selection shows which row it's on, as in Finder's lists, so there's no system ring.
            .focusable()
            .focusEffectDisabled()
            .focused($isListFocused)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                tray.move(up: press.key == .upArrow, extending: press.modifiers.contains(.shift))
                return .handled
            }
            .onKeyPress(.return) { tray.openCursor(); return .handled }
            // The arrow keys reach rows below the fold too. Keyboard-speed, so no animation.
            .onChange(of: tray.cursor) { _, row in
                guard let row, Motion.byKeyboard else { return }
                // A turn later: with the pointer over the Tray's top or bottom strip, SwiftUI passed over the
                // second `scrollTo` in each direction.
                Task { proxy.scrollTo(row) }
            }
            // Tab onto the list, Return on a folder and Back out of it leave the keyboard on a row.
            .onChange(of: isListFocused) { _, focused in if focused { selectForKeyboard() } }
            .onChange(of: tray.folderTitle) { selectForKeyboard() }
            // What a drop added may be below the fold: bring the last of it into view.
            .onChange(of: tray.arrived) { _, arrived in
                guard let last = tray.visibleItems.last(where: { arrived.contains($0.id) }) else { return }
                // Scrolling is movement: none under Reduce Motion.
                withAnimation(reduceMotion ? nil : Motion.current(Motion.status)) { proxy.scrollTo(last.id) }
            }
        }
        .contextMenu {
            actionsMenu(counted: false)
            Divider()
            // No count here: the menu can be built before a right-click's new selection is drawn.
            removeButton(counted: false)
        }
    }

    private func selectForKeyboard() {
        guard Motion.byKeyboard, tray.selection.isEmpty else { return }
        isListFocused = true
        tray.move(up: false, extending: false)
    }

    /// Removes the selection from the Tray (the files stay). A menu command, with no key of its own.
    private func removeButton(counted: Bool) -> some View {
        let count = tray.selection.count
        return Button {
            tray.removeSelected()
        } label: {
            Text(counted && count > 1 ? String(localized: "Remove \(count) Items from Tray") : String(localized: "Remove from Tray"))
            Text("The files stay where they are")
        }
        .disabled(tray.selection.isEmpty || tray.folderTitle != nil)
    }

    /// The Tray's commands. `counted` (the More menu) heads them with what they act on and names the
    /// archives Extract takes and where they go. The right-click menu can be built before a
    /// right-click's new selection is drawn, so it leaves the counts out.
    @ViewBuilder private func actionsMenu(counted: Bool) -> some View {
        if counted {
            Section(scopeTitle) {
                Button("Quick Look") { tray.quickLook() }
                // Built when the menu opens, so it knows the row: only for one that can't be found.
                if let row = tray.locatableSelection {
                    Button("Locate “\(row.name)”…") { tray.locate(row.id) }
                }
            }
        } else {
            Button("Quick Look") { tray.quickLook() }
        }
        Section {
            Button(tray.packActionTitle + "…") { tray.pack() }
            Button {
                tray.extract()
            } label: {
                Text(counted ? extractTitle : String(localized: "Extract Archives Beside Originals"))
                if counted, let note = extractNote { Text(note) }
            }
            .disabled(!tray.canExtract)
            .help("Only archives are extracted. Uses each archive’s folder unless you choose another location.")
            Button {
                tray.beginCollecting()
            } label: {
                Text("Collect into a Folder…")
                Text("Copies — the originals stay where they are")
            }
            .disabled(tray.targetURLs.isEmpty)
        }
        Section {
            // Only a temporary result can be saved, so the command isn't a dimmed line everywhere else.
            if tray.temporaryResultToSave != nil {
                Button("Save To…") { tray.beginSavingTemporaryResult() }
                    .disabled(tray.isCopying)
                    .help("Save the selected temporary result to a folder")
            }
            Button("Share…") { tray.share(from: nil) }
            Button("Show in Finder") { tray.reveal() }
            Button(tray.mainWindowActionTitle) { tray.sendToMainWindow() }
        }
    }

    /// What the commands act on: everything shown (in the Tray or the folder browsed into), or the selection.
    private var scopeTitle: String {
        if !tray.selection.isEmpty { return String(localized: "\(tray.targets.count) selected items") }
        let count = tray.visibleItems.count
        if let folder = tray.folderTitle { return String(localized: "All \(count) items in “\(folder)”") }
        return String(localized: "All \(count) items in the Tray")
    }

    private var targetArchives: [URL] { tray.targets.filter(\.isArchive).compactMap(\.url) }

    private var extractTitle: String {
        let count = targetArchives.count
        return count == 0 ? String(localized: "Extract Archives Beside Originals")
            : String(localized: "Extract \(count) Archives Beside Originals")
    }

    /// Where Extract puts things, and what it leaves alone: "Into “Downloads” · 3 other items skipped".
    private var extractNote: String? {
        let archives = targetArchives
        guard !archives.isEmpty else { return nil }
        let folders = Set(archives.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        let place = folders.count == 1
            ? String(localized: "Into “\(FileManager.default.displayName(atPath: folders.first!))”")
            : String(localized: "Next to each archive, in \(folders.count) folders")
        let skipped = tray.targets.count - archives.count
        return skipped > 0 ? String(localized: "\(place) · \(skipped) other items skipped") : place
    }

    // MARK: Footer

    /// One thing at a time under the card: a failure, the folder-name question, or the summary
    /// with Pack — the Tray's one obvious next step.
    @ViewBuilder
    private var footer: some View {
        Group {
            if tray.isSavingTemporaryResult || tray.showsCollecting {
                HStack(spacing: Space.s) {
                    ActivityGlyph(ActivityGlyph.State.running(0))
                    Text(tray.isSavingTemporaryResult ? "Saving Tray result…" : "Collecting files…")
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Spacer(minLength: Space.xs)
                    Button("Cancel", role: .cancel) {
                        if tray.isSavingTemporaryResult { tray.cancelSavingTemporaryResult() } else { tray.cancelCollecting() }
                    }
                        .keyboardShortcut(.cancelAction)
                }
                .font(.callout)
                .transition(.opacity)
            } else if let failure = tray.failure {
                ActivityLabel(phase: .failed(failure), title: failure.title, dismiss: { tray.failure = nil })
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if tray.notice != nil {
                unavailableNotice
                    .transition(.opacity)
            } else if tray.collectingName != nil {
                collectForm
            } else {
                summary
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.m)
        .padding(.bottom, Space.m)
        // A failure turning up is a status change; the rest follow clicks and keys, and don't move.
        .animation(tray.failure == nil ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion), value: tray.failure)
        .animation(Motion.resolved(Motion.status, reduceMotion: reduceMotion), value: tray.notice)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let made = tray.collected {
                collectedNote(made).transition(.opacity)
            }
            summaryRow
        }
    }

    /// What Pack would take, then More and Pack. The count keeps its room before the button grows
    /// (Chinese titles are long); the More menu heads its commands with the scope.
    private var summaryRow: some View {
        HStack(spacing: Space.s) {
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if tray.selection.isEmpty {
                        Text("\(tray.visibleItems.count) items")
                    } else {
                        Text("\(tray.selection.count) selected")
                    }
                }
                .font(.callout.weight(.medium))
                .liveNumber()
                // Rows that can't be used say so themselves, and Pack asks before leaving them out:
                // nothing more here, where Pack All Shown… only just keeps its words.
                Text(tray.targets.reduce(Int64(0)) { $0 + $1.size }.bytes)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .liveNumber()
            }
            .lineLimit(1)
            .layoutPriority(1)
            .accessibilityElement(children: .combine)
            Spacer(minLength: Space.xs)
            Menu {
                actionsMenu(counted: true)
                Divider()
                removeButton(counted: true)
                Button("Clear Tray") { tray.clear() }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .labelStyle(.iconOnly)
            .accessibilityLabel(String(localized: "More"))
            .fixedSize()
            .help("More things to do with these items")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { DemoScene.trayMoreFrame = $0 }
            // Inside the glass, so the buttons can't take a glass style of their own.
            Button {
                tray.pack()
            } label: {
                // The ellipsis as on every Pack: the sentence asks how before anything is written.
                Label(tray.packActionTitle + "…", systemImage: "archivebox").lineLimit(1)
            }
            .accessibilityLabel(tray.packActionTitle + "…")
            .buttonStyle(.borderedProminent)
            .help(tray.selection.isEmpty ? String(localized: "Pack everything shown into an archive")
                  : String(localized: "Pack the selected items into an archive"))
        }
        .controlSize(.large)
    }

    /// An action met rows whose files can't be used (#393): what's wrong, then Remove from Tray and
    /// the way on — the action with the rest, or Locate for one missing file. Laid out like a
    /// failure (caution triangle, title, one sentence, × to dismiss), but the buttons span the
    /// footer so both keep their words.
    private var unavailableNotice: some View {
        let rows = tray.noticeRows
        let action = rows.usable > 0 ? tray.notice?.action : nil
        let locatable = action == nil && rows.unavailable.count == 1 ? tray.locatable(rows.unavailable[0]) : nil
        return VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                ActivityGlyph(.failed)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TrayUnavailableNotice.title(for: rows.unavailable))
                        .fontWeight(.medium)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(TrayUnavailableNotice.detail(for: rows.unavailable))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Dismiss", systemImage: "xmark") { tray.dismissNotice() }
                    .accessibilityLabel(String(localized: "Dismiss"))
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .fontWeight(.semibold)
                    .help("Dismiss")
                    .keyboardShortcut(.cancelAction)
            }
            // One leaf label from plain strings, as the failure card does (#93): Dismiss stays an action.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(TrayUnavailableNotice.title(for: rows.unavailable) + ". "
                                + TrayUnavailableNotice.detail(for: rows.unavailable))
            .accessibilityActions { Button("Dismiss") { tray.dismissNotice() } }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s) {
                    Spacer(minLength: 0)
                    noticeButtons(action: action, locatable: locatable)
                }
                VStack(alignment: .trailing, spacing: Space.s) {
                    noticeButtons(action: action, locatable: locatable)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.callout)
    }

    @ViewBuilder
    private func noticeButtons(action: TrayUnavailableNotice.Action?, locatable: TrayItem?) -> some View {
        Button("Remove from Tray") { tray.removeUnavailable() }
            .help("Take these off the Tray. Nothing is deleted.")
            .fixedSize()
        if let action {
            Button(TrayUnavailableNotice.continueTitle(action)) { tray.continueWithoutUnavailable() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .fixedSize()
        } else if let locatable {
            Button("Locate…") { tray.locate(locatable.id) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .help("Choose the file where it is now")
                .fixedSize()
        }
    }

    private var collectForm: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Collect into a Folder").font(.headline)
                Text(tray.isCollectingTemporarily
                     ? "Stow copies the items into a temporary folder that’s deleted after packing. To keep them, choose a folder in Where."
                     : "Stow puts copies in a new folder. The originals stay where they are.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Name, then Where, as a Save dialog asks them.
            Grid(alignment: .leading, horizontalSpacing: Space.s, verticalSpacing: Space.s) {
                GridRow {
                    Text("Name").font(.callout).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    TextField("Folder name", text: Binding(get: { tray.collectingName ?? "" }, set: { tray.collectingName = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(String(localized: "Folder name"))
                        .onSubmit { Task { await tray.collectIntoFolder() } }
                }
                GridRow {
                    Text("Where").font(.callout).foregroundStyle(.secondary)
                    whereMenu
                }
            }
            // Items from several folders and nothing chosen yet: say why Stow is asking.
            if tray.collectDestination == nil, tray.collectsFromSeveralFolders {
                Text("These come from \(tray.collectSources.count) folders. Choose where the new folder goes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if tray.isCollectingTemporarily, tray.collectsFromSeveralFolders {
                Text("These come from \(tray.collectSources.count) folders. Temporary keeps them together for packing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Right under the fields it is about, like the password sheet's.
            if let problem = tray.collectProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Space.s) {
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel) { tray.collectingName = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Collect") { Task { await tray.collectIntoFolder() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled((tray.collectingName ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                              || tray.collectDestination == nil)
            }
        }
    }

    /// The folders the items come from first (with how many each), then other likely places,
    /// then any folder. The chosen one is ticked; each shows its path, so two "Photos" differ.
    private var whereMenu: some View {
        Menu {
            Section {
                destinationChoice(TrayTemporaryGroups.root(), detail: String(localized: "Deleted after packing"),
                                  title: String(localized: "Temporary"))
            }
            Section {
                ForEach(tray.collectSources, id: \.folder) { source in
                    destinationChoice(source.folder, detail: String(localized: "\(source.count) items"))
                }
            }
            if !tray.collectPlaces.isEmpty {
                Section {
                    ForEach(tray.collectPlaces, id: \.self) { folder in destinationChoice(folder, detail: nil) }
                }
            }
            Divider()
            Button("Other…") { tray.chooseOtherCollectDestination() }
        } label: {
            Label(tray.isCollectingTemporarily
                  ? String(localized: "Temporary")
                  : (tray.collectDestination.map(Self.folderName) ?? String(localized: "Choose a Folder…")),
                  systemImage: tray.isCollectingTemporarily ? "clock" : "folder")
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(tray.collectDestination.map(GatherDestination.abbreviated) ?? "")
        .accessibilityLabel(String(localized: "Where"))
        .accessibilityValue(tray.collectDestination.map(Self.folderName) ?? String(localized: "Not chosen"))
    }

    private func destinationChoice(_ folder: URL, detail: String?, title: String? = nil) -> some View {
        let chosen = tray.collectDestination?.standardizedFileURL.path == folder.standardizedFileURL.path
        let path = GatherDestination.abbreviated(folder)
        return Toggle(isOn: Binding(get: { chosen }, set: { _ in tray.chooseCollectDestination(folder) })) {
            Text(title ?? Self.folderName(folder))
            Text(detail.map { title == nil ? "\(path) · \($0)" : $0 } ?? path)
        }
    }

    private static func folderName(_ folder: URL) -> String {
        FileManager.default.displayName(atPath: folder.path)
    }

    /// After Collect: where the new folder went, and a way to see it. Gone with the next action.
    private func collectedNote(_ made: URL) -> some View {
        HStack(spacing: Space.s) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(TrayController.collectedTitle(made, temporary: TrayTemporaryGroups.isOwned(made), saved: tray.collectedBySaving))
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Space.xs)
            // A button: words alone, blue or amber, sink into the glass. Small, so the title fits beside it.
            Button("Show in Finder") { tray.revealCollected() }
                .controlSize(.small)
                .fixedSize()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

private struct TrayRow: View {
    @Environment(\.colorSchemeContrast) private var contrast
    private var contrastStyle: ContrastStyle { .resolve(contrast) }
    let tray: TrayController
    let item: TrayItem
    let isSelected: Bool
    /// Just dropped (or dropped again): ringed in the accent for a moment.
    let hasArrived: Bool
    let canRemove: Bool
    /// The keyboard is on it.
    let isFocused: Bool
    /// A click brings the keyboard to the list.
    let takeKeyboard: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: Space.s) {
            TrayThumbnail(item: item)
                .accessibilityHidden(true)
                .frame(width: 28, height: 28)
                // A file that can't be used now is still listed, faded, until it's found or removed.
                .opacity(item.isAvailable ? 1 : 0.45)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(item.isAvailable ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondaryText))
                if let brief = item.availability.brief {
                    // Caution: the system's yellow triangle, always with words (DESIGN.md › Colour).
                    Label {
                        Text(brief).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                    .labelStyle(TrayStatusLabelStyle())
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
                } else {
                    Text(item.isFolder ? String(localized: "Folder") : item.size.bytes)
                        .font(.caption).foregroundStyle(.secondaryText).monospacedDigit()
                }
            }
            Spacer(minLength: 0)
            // Shown on hover and for the focused row, so the keyboard reaches it too.
            if canRemove, isHovering || isFocused {
                Button("Remove from Tray", systemImage: "xmark.circle.fill") { tray.remove(item) }
                    .accessibilityLabel(String(localized: "Remove"))
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(contrastStyle.metadata)
                    // A borderless button draws no ring of its own.
                    .focusRing(in: Circle(), outset: 2)
                    .help("Remove from the Tray — the file stays where it is")
            } else if item.isFolder, item.isAvailable {
                Image(systemName: "chevron.right").accessibilityHidden(true).font(.caption).foregroundStyle(contrastStyle.metadata)
            }
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, 6)
        .background(isSelected ? AnyShapeStyle(.tint.opacity(0.2))
                        : hasArrived ? AnyShapeStyle(.tint.opacity(0.08))
                        : AnyShapeStyle(.primary.opacity(isHovering ? 0.05 : 0)),
                    in: .rect(cornerRadius: Radius.chip))
        // A ring rather than a fill, so it never reads as a selection.
        .overlay {
            RoundedRectangle(cornerRadius: Radius.chip)
                .strokeBorder(.tint, lineWidth: 1.5)
                // A selected row already stands out; a ring on top of the fill is one edge too many.
                .opacity(hasArrived && !isSelected ? 1 : 0)
                .allowsHitTesting(false)
        }
        .contentShape(.rect)
        .onHover { hovering in
            isHovering = hovering
            if hovering { tray.hoveredRow = item.id } else if tray.hoveredRow == item.id { tray.hoveredRow = nil }
        }
        // Leaf label + traits/actions; contain+label recursed on archive rows (#93 class of bug).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([item.name, item.availability.brief ?? (item.isFolder ? String(localized: "Folder") : item.size.bytes)]
            .joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction { Task { @MainActor in tray.open(item) } }
        .accessibilityActions {
            if canRemove { Button("Remove") { tray.remove(item) } }
        }
        .onTapGesture(count: 2) { tray.open(item) }
        .simultaneousGesture(TapGesture().onEnded {
            let flags = NSEvent.modifierFlags
            takeKeyboard()
            tray.click(item, command: flags.contains(.command), shift: flags.contains(.shift))
        })
    }
}

/// A picture or video's Finder thumbnail; every other real file's Finder icon; the type's icon for samples.
private struct TrayThumbnail: View {
    let item: TrayItem
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                NativeIcon(type: item.contentType)
            }
        }
        .task(id: [item.url?.path, item.isAvailable ? "available" : "unavailable"]) {
            // A file that's gone has no icon of its own on disk: its type's icon stands in, as for samples.
            guard let url = item.url, item.isAvailable else {
                image = nil
                return
            }
            // At 28 pt only a picture or a video says anything as a preview; a page of text or a PDF
            // is a white square. Everything else gets its Finder icon: the type's badge, an app's
            // own icon, a folder's custom icon.
            guard !item.isFolder, item.contentType.conforms(to: .image) || item.contentType.conforms(to: .movie) else {
                image = NSWorkspace.shared.icon(forFile: url.path)
                return
            }
            // Decorated as Finder draws it, with an edge and shadow around the picture.
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 28, height: 28),
                                                       scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .all)
            request.iconMode = true
            if let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                image = thumbnail.nsImage
            }
        }
    }
}

/// A caption's symbol close to its words, the way Finder's status lines sit.
private struct TrayStatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}
