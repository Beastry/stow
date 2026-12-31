import SwiftUI

/// The Browser (#160): the archive's files and, beside them, Details, which is always there. The
/// title bar holds the archive identity and password access on the leading side, and at the
/// trailing end Search, the view modes and editing (Delete, Save) (#242).
/// Floating glass controls sit over the files: navigation above them, and the archive controls below
/// (Glance, Extract All) on the leading side and Actions on the trailing side: the selection's, or
/// with nothing selected, installing an archive that's one app.
/// There is no folder pane: the files, the path, Back, Forward, Up and Search get you everywhere.
struct BrowserView: View {
    @Bindable var model: BrowserModel
    @State private var editingDelegate = EditingWindowDelegate()
    @Environment(AppState.self) private var app
    @Environment(\.reducesMotion) private var reduceMotion
    @AppStorage(SettingsKeys.nextStepsShown) private var showsNextSteps = true
    @AppStorage(SettingsKeys.nextStepsHidden) private var hiddenSteps = NextStepsSettings.encode(NextStepsSettings.defaultHidden)
    /// Whether Search has the keyboard. The field lives in the toolbar, which SwiftUI hosts apart
    /// from this view, so the field keeps its own focus state and mirrors it here (#231).
    @State private var isSearchFocused = false
    /// Archive Info, reachable from the title menu regardless of selection.
    @State private var showsArchiveInfo = false
    /// How tall the floating controls are (taller while a failure card shows), so the files keep
    /// exactly that much room below their last row.
    @State private var floatingHeight: CGFloat = 62
    /// The unsaved-changes or changed-on-disk bar under them, while there is one.
    @State private var editingBarHeight: CGFloat = 0
    /// The window's width, which the title bar shares between the archive's name and Search.
    @State private var windowWidth: CGFloat = 1100
    /// The title bar's height, which `TitleBarBackdrop` keeps the files out from under.
    @State private var titleBarHeight: CGFloat = 52
    /// Search opened by its button or ⌘F; it closes again when it lets go of the keyboard empty.
    @State private var isSearchExpanded = false
    @State private var searchFocusRequest = 0
    /// Search's width as drawn: `titleBar.searchWidth`, stepped there while Search opens or closes.
    @State private var shownSearchWidth = TitleBarLayout.buttonWidth
    @State private var searchWasOpen = false
    @State private var searchWidthMove: Task<Void, Never>?
    /// Taking over from the opening card, when it was seen.
    @State private var arrival: ArchiveArrival

    init(model: BrowserModel) {
        self.model = model
        _arrival = State(initialValue: ArchiveArrival(afterWait: model.arrivesAfterWait))
    }

    var body: some View {
        // Keep the navigation inset attached to one stable container as the file view changes.
        ZStack { content }
            .arriving(arrival)
            // Over the files and under the path: the title bar keeps scrolled files out from
            // behind the archive's name and the window controls (#364).
            .overlay(alignment: .top) { TitleBarBackdrop(titleBarHeight: titleBarHeight) }
            // An encrypted preview being read before Quick Look can show it.
            .overlay(alignment: .top) { QuickLookPreparingCapsule(model: model, passwords: app.passwords) }
            .accessibilityElement(children: .contain)
            .accessibilitySortPriority(2)
            .frame(minWidth: Self.minFilesWidth)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    BrowserNavigation(model: model)
                    banners
                }
            }
            // Room for the floating controls: grid, list and columns scroll their last row clear of
            // them, and the files show through around the glass.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear
                    .frame(height: floatingHeight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // The controls themselves float in an overlay over the files rather than in that inset,
            // so Actions can grow upward over the files when it fans out.
            .overlay(alignment: .bottom) {
                floatingControls
                    // While Actions is fanned out it rises over the files; the room below them stays
                    // the row's, so the list doesn't jump under the pointer.
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if !model.isActionStackOpen, !model.isActionStackGrown { floatingHeight = height }
                    }
            }
            // Include the path and floating-controls band in the files column's drop surface.
            // Row-specific targets still route into their folder; the surrounding area uses the
            // current folder and the same read-only refusal / one-gesture Undo path (#305).
            .archiveSurfaceDrop(model: model)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    ExternalEditsBar(model: model)
                    if let name = model.missingArchiveName { ArchiveGoneBar(name: name, isEdited: model.editSession.isEdited) }
                    else if model.editSession.showsExternalChange { ExternalChangeBar(model: model) }
                    // Save is in the title bar; the bar says what's pending and offers Revert.
                    else if model.editSession.isEdited { UnsavedChangesBar(model: model, showsSave: false) }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { editingBarHeight = $0 }
            }
            .arriving(arrival)
            // Over the files' column, where the opening card stood and the files will be.
            .arrivalCard(arrival, name: model.archive.name, phase: app.openingPhase, showsCancel: true, reduceMotion: reduceMotion)
            // The whole column, so a notice or a bar coming or going doesn't resize the window.
            .frame(minHeight: Self.minHeight)
            // Details is part of the window, not an option: no toggle, no close button.
            .inspector(isPresented: .constant(true)) {
                DetailsPane(model: model)
                    // The opening window's empty panel stays over it until the files fade in. Hiding
                    // Details itself, as the files are, showed the column's bare grey meanwhile (#497).
                    .overlay { if !arrival.showsFiles { DetailsPlaceholder() } }
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(1)
                    .inspectorColumnWidth(min: 250, ideal: DetailsPane.idealWidth, max: 400)
            }
            .preference(key: BottomControlsHeight.self, value: floatingHeight + editingBarHeight)
            .task { await arrival.play(reduceMotion: reduceMotion) }
            // The whole window's width, Details included: the title bar spans it (`TitleBarLayout`).
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { titleBarHeight = $0 }
            // The window keeps its title (Window menu, Mission Control); the title bar shows
            // it as the archive's menu instead (`ArchiveTitleMenu`), with a visible chevron.
            .navigationTitle(model.title)
            .navigationSubtitle(model.subtitle)
            .toolbar(removing: .title)
            // The title bar is the window's background, as the floating path and capsules assume
            // (#242). macOS 27.2 started drawing a bar with a hairline under it by default, at rest
            // too; `TitleBarBackdrop` keeps scrolled files from behind the title instead (#364).
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .toolbar { toolbar }
            // ⌘F (Edit › Find…) puts the keyboard in the search field.
            .onChange(of: model.searchFocusRequest) { activateSearch() }
            .onChange(of: model.listedCount > 0, initial: true) { _, shown in
                if shown { LaunchTiming.firstListingShown(entries: model.listedCount) }
            }
            .onChange(of: isSearchFocused) { _, focused in if !focused { isSearchExpanded = false } }
            .onChange(of: titleBar.searchWidth, initial: true) { _, target in followSearchWidth(target) }
            // Weak, as every key handler here: AppKit's title-bar scroll pocket keeps a copy of
            // the environment they live in after the window closes (#441).
            .onKeyPress(.escape) { [weak model] in
                guard let model else { return .ignored }
                if model.renamingPath != nil {
                    if RenameField.isComposing { return .ignored }
                    model.renamingPath = nil
                    return .handled
                }
                if model.quickLook.isActive {
                    model.quickLook.close()
                    return .handled
                }
                // The innermost thing first: a fanned-out Actions stack folds before the selection goes.
                if model.isActionStackOpen {
                    model.isActionStackOpen = false
                    return .handled
                }
                guard !model.selection.isEmpty else { return .ignored }
                model.select([])
                return .handled
            }
            .onChange(of: model.selection) { model.quickLook.selectionChanged() }
            .sheet(isPresented: $model.isChoosingEncoding) { EncodingSheet(model: model) }
            .editingNotice(model, isActive: !app.glance.isShown) { app.extractAndRepack(model) }
            .moveSheet(Bindable(model).moveRequest, isActive: !app.glance.isShown)
            .background {
                WindowReader { window in
                    window.isExcludedFromWindowsMenu = false
                    NSApp.addWindowsItem(window, title: model.archive.name, filename: false)
                    editingDelegate.attach(window, model: model, isShown: !app.glance.isShown)
                    model.quickLook.attach(to: window)
                    model.dragOut.install(in: window)
                }
                .id(ObjectIdentifier(model))
            }
    }

    private var isSearchOpen: Bool { isSearchExpanded || isSearchFocused || !model.query.isEmpty }

    private var titleBar: TitleBarLayout {
        TitleBarLayout(windowWidth: windowWidth, isSearchOpen: isSearchOpen,
                       isEncrypted: model.archive.isEncrypted, saveShowsTitle: model.editSession.canSave)
    }

    /// Opening or closing Search moves its width over a few frames (`ToolbarWidthMotion`); a window
    /// resize, ⌘F or Reduce Motion sets it at once.
    private func followSearchWidth(_ target: CGFloat) {
        let open = isSearchOpen
        let toggled = open != searchWasOpen
        searchWasOpen = open
        searchWidthMove?.cancel()
        searchWidthMove = nil
        guard toggled, let duration = ToolbarWidthMotion.duration(opening: open, byKeyboard: Motion.byKeyboard,
                                                                reduceMotion: reduceMotion) else {
            shownSearchWidth = target
            return
        }
        let start = shownSearchWidth
        searchWidthMove = Task { @MainActor in
            let began = ContinuousClock.now
            while !Task.isCancelled {
                let fraction = (ContinuousClock.now - began) / .seconds(duration)
                shownSearchWidth = start + (target - start) * ToolbarWidthMotion.progress(fraction)
                if fraction >= 1 { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    /// Opens Search, then gives it the keyboard once the field exists.
    private func activateSearch() {
        model.prepareSearch()
        withAnimation(Motion.current(Motion.appear)) { isSearchExpanded = true }
        Task { @MainActor in
            await Task.yield()
            isSearchFocused = true
            searchFocusRequest += 1
        }
    }

    private var searchPrompt: String {
        model.indexingProgress ?? String(localized: "Search \(model.archive.files.count) files")
    }

    /// Room for the files, their columns and the floating controls before Details gives way.
    static let minFilesWidth: CGFloat = 480
    /// Under the title bar: the path, a notice, a few rows and the floating controls. Without it the
    /// window could be dragged down to its title bar and path, and opened that small from then on.
    static let minHeight: CGFloat = 360

    /// The title's menu: the archive as a whole.
    @ViewBuilder
    private var titleMenu: some View {
        Button("Archive Info", systemImage: "info.circle") { showsArchiveInfo = true }
        if let url = model.levels.first?.archive.source?.url {
            Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .disabled(model.missingArchiveName != nil)
        }
        Button("Verify Archive", systemImage: "checkmark.circle") { app.verifyOpenArchive() }
            .disabled(!model.canVerifySavedArchive)
        Button("Rename Archive…", systemImage: "pencil") { Task { await model.renameArchive() } }
            .disabled(model.archive.source == nil || model.editSession.isSaving || model.levels.count != 1 || model.missingArchiveName != nil)
        Divider()
        Button("Close Archive", systemImage: "xmark") { if app.canCloseArchive { app.closeArchive() } }
            .disabled(!app.canCloseArchive)
    }

    /// Notices about the listing itself, under the navigation row.
    @ViewBuilder
    private var banners: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SourceAccessNotice(model: model)
            ArchiveNotices(findings: model.archive.checkup)
            if !model.legacyNames.isEmpty { LegacyNamesBanner(model: model) }
            if let summary = model.searchCoverageSummary {
                DisclosureGroup {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.s) {
                            ForEach(model.searchOmissions) { omission in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: omission.container.path)
                                        Text(omission.reason.description)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Locate") { model.locateSearchOmission(omission) }
                                        .accessibilityLabel(String(localized: "Locate \(omission.container.path)"))
                                        .help("Show this archive in its folder without opening it")
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .keepsTabOrderWhileScrolling()
                } label: {
                    Text(summary)
                }
                .padding(Space.s)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.isSearching, model.visibleEntries.isEmpty {
            NoSearchResultsView(model: model)
        } else if model.visibleEntries.isEmpty, model.folder.isEmpty || model.viewMode != .columns {
            EmptyContentView(model: model) { app.chooseArchives() }
        } else {
            // View-mode switches are keyboard-speed actions: no animation. Search keeps the
            // keyboard when results appear or clearing it restores Columns.
            switch model.isSearching && model.viewMode == .columns ? .list : model.viewMode {
            case .grid:
                if model.showsInstallerCanvas, let canvas = model.installerCanvas {
                    InstallerCanvasView(model: model, canvas: canvas, isSearchFocused: $isSearchFocused)
                        .transition(.opacity)
                } else {
                    ContentGrid(model: model, isSearchFocused: $isSearchFocused)
                }
            case .list: ContentList(model: model, isSearchFocused: $isSearchFocused)
            case .columns: ContentColumns(model: model, isSearchFocused: $isSearchFocused)
            }
        }
    }

    /// The glass along the bottom, laid out as Glance's: the way to Glance on the leading side; the
    /// archive's capsule — Quick Look and Extract All — fixed on the trailing side; and a
    /// selection's Actions just before it, easing out of it. Here there's room for the whole
    /// stack, ⋯ and the edges of the other actions behind the front one. One prominent action at
    /// a time: Extract All carries the accent until Actions shows, for a selection or, with
    /// nothing selected, to install an archive that's one app. While there are changes to save, the
    /// title bar's Save (or the bar's Save a Copy…) is the one; an empty archive has none.
    @ViewBuilder
    private var floatingControls: some View {
        let installsArchive = showsNextSteps && NextStepsSettings(hidden: NextStepsSettings.decode(hiddenSteps))
            .archiveLayout(installable: model.archiveTarget).front != nil
        let showsActions = (!model.selection.isEmpty && showsNextSteps) || model.activity != nil || installsArchive
        let extractsProminently = !showsActions && model.leadsWithExtractAll
        HStack(alignment: .bottom, spacing: Space.s) {
            ArchiveWindowSwitch { app.glance.collapse() }
                .accessibilitySortPriority(0.6)
            Spacer(minLength: 0)
            ZStack {
                if showsActions {
                    NextStepsBar(model: model)
                        .accessibilityElement(children: .contain)
                        .accessibilitySortPriority(0.5)
                        .transition(.emerge(reduceMotion: reduceMotion))
                }
            }
            // The room is a step's before it's the spacer's, so its words are only cut when they must be.
            .layoutPriority(1)
            // Eases out for a click, quicker back in; none for arrow keys, ⌘A or Esc.
            .animation(Motion.presence(showsActions, reduceMotion: reduceMotion), value: showsActions)
            ArchiveActions(model: model, prominent: extractsProminently)
                // The accent passes to the stack or Save as a status change; a key press just swaps it.
                .animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion),
                           value: extractsProminently)
                .accessibilitySortPriority(0.4)
        }
        // The same distance from the window's edges as the path above and Details beside (#242).
        .padding(.horizontal, FloatingGlass.edgeInset)
        .padding(.top, Space.s)
        .padding(.bottom, FloatingGlass.edgeInset)
    }

    /// The title bar (#242): the archive itself on the leading side (its name and menu, then its
    /// password control), and what you do with it grouped at the trailing end: Search, the view
    /// modes, then Delete · Save. Search starts as a magnifying glass and opens leftward into the
    /// room the name leaves, so the controls after it never move. Tray and New Archive aren't about
    /// this archive; they stay in the menu bar (Window › Show Tray ⌥⌘T, File › New Archive ⌘N)
    /// and the Tray's menu-bar icon.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            ArchiveTitleMenu(title: model.title, subtitle: model.subtitle, maxWidth: titleBar.titleMaxWidth) { titleMenu }
                .popover(isPresented: $showsArchiveInfo, arrowEdge: .bottom) {
                    ArchiveInfoPopover(model: model)
                }
                .task {
                    guard ArchiveInfoView.opensForDemo else { return }
                    try? await Task.sleep(for: .milliseconds(500))
                    showsArchiveInfo = true
                }
        }
        .sharedBackgroundVisibility(.hidden)
        // The archive's identity is the last thing to go.
        .overflowPriority(keepsVisible: true)

        // Password access belongs to the archive, so it follows its name, as Glance's lock does.
        if model.archive.isEncrypted {
            ToolbarItem(placement: .navigation) {
                ArchiveUnlockControl(model: model)
            }
            .overflowPriority(keepsVisible: true)
        }

        ToolbarSpacer(.flexible)

        // First of the trailing group, so it has the title bar's free room to open into.
        ToolbarItem {
            ToolbarSearchField(query: $model.query, prompt: searchPrompt, isFocused: $isSearchFocused,
                               focusRequest: searchFocusRequest, width: shownSearchWidth,
                               isOpen: isSearchOpen, activate: activateSearch, close: {
                                   model.query = ""
                                   isSearchFocused = false
                                   isSearchExpanded = false
                               })
        }
        .overflowPriority(keepsVisible: true)

        ToolbarSpacer(.fixed)

        ToolbarItem {
            Picker("View", selection: $model.viewMode) {
                Label("Icons", systemImage: "square.grid.2x2").tag(BrowserModel.ViewMode.grid)
                Label("List", systemImage: "list.bullet").tag(BrowserModel.ViewMode.list)
                Label("Columns", systemImage: "rectangle.split.3x1").tag(BrowserModel.ViewMode.columns)
            }
            .pickerStyle(.segmented)
        }
        .overflowPriority(keepsVisible: false)

        // Editing gets its own capsule, apart from the view modes, so the first edit
        // changes only that capsule.
        ToolbarSpacer(.fixed)

        // Editing, there before the first edit (#216): Delete for the selection, Save for the
        // archive. Both are always shown; they say when there's nothing to do by being disabled.
        ToolbarItemGroup {
            ArchiveEditingControls(model: model)
        }
        .overflowPriority(keepsVisible: true)
    }
}

/// Details before there's anything to tell: its panel, empty, exactly where the real one will be,
/// so only the words arrive with the archive.
struct DetailsPlaceholder: View {
    var body: some View {
        Color.clear
            .detailsPanel()
            .accessibilityHidden(true)
    }
}

/// Hands over the hosting window once it exists (for the responder chain and drag sessions).
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { Reader(onWindow: onWindow) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Reader: NSView {
        let onWindow: (NSWindow) -> Void
        init(onWindow: @escaping (NSWindow) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow(window) }
        }
    }
}

/// Archive Info from the title menu: as tall as what it says, up to 420 pt, then it scrolls.
/// (A fixed 420 pt left half the popover empty for an ordinary archive.)
private struct ArchiveInfoPopover: View {
    let model: BrowserModel
    static let maxHeight: CGFloat = 420
    /// Measured from the content; the cap until the first measurement.
    @State private var contentHeight: CGFloat = Self.maxHeight

    var body: some View {
        ScrollView {
            ArchiveInfoView(model: model)
                .padding(Space.l)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 320, height: min(contentHeight, Self.maxHeight))
    }
}
