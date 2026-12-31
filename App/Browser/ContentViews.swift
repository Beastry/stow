import AppKit
import SwiftUI

// MARK: - Grid

/// Fixed-size tiles in computed rows, so every tile's frame is known without measuring: keyboard
/// Up/Down, the marquee and scroll-into-view are arithmetic, and a lazy stack of rows keeps
/// 100,000 entries smooth.
struct GridMetrics {
    /// Glance's compact window takes smaller tiles (#370): three across where the Browser's
    /// tiles fit two, so icons stay a way to scan rather than a few big pictures.
    enum Density { case regular, compact }

    static let minimumTile: CGFloat = 128
    static let maximumTile: CGFloat = 176
    static let tileHeight: CGFloat = 158
    static let spacing = Space.l
    static let inset = Space.xl

    let columns: Int
    let tileWidth: CGFloat
    let tileHeight: CGFloat
    let spacing: CGFloat
    let inset: CGFloat
    /// The thumbnail's height inside a tile.
    let thumbnailHeight: CGFloat

    init(width: CGFloat, density: Density = .regular) {
        let minimum: CGFloat, maximum: CGFloat
        switch density {
        case .regular:
            (minimum, maximum) = (Self.minimumTile, Self.maximumTile)
            (tileHeight, spacing, inset, thumbnailHeight) = (Self.tileHeight, Self.spacing, Self.inset, 84)
        case .compact:
            (minimum, maximum) = (100, 132)
            (tileHeight, spacing, inset, thumbnailHeight) = (124, Space.m, Space.l, 60)
        }
        let usable = max(width - inset * 2, minimum)
        columns = max(1, Int((usable + spacing) / (minimum + spacing)))
        tileWidth = min(maximum, (usable - spacing * CGFloat(columns - 1)) / CGFloat(columns))
    }

    func rows(for count: Int) -> Int { (count + columns - 1) / columns }

    func frame(of index: Int) -> CGRect {
        CGRect(x: inset + CGFloat(index % columns) * (tileWidth + spacing),
               y: inset + CGFloat(index / columns) * (tileHeight + spacing),
               width: tileWidth, height: tileHeight)
    }

    /// Tiles the rectangle touches, without visiting the ones it can't.
    func indices(in rect: CGRect, count: Int) -> [Int] {
        let rowSpan = tileHeight + spacing
        let first = max(0, Int((rect.minY - inset) / rowSpan))
        let last = min(rows(for: count) - 1, Int((rect.maxY - inset) / rowSpan))
        guard first <= last else { return [] }
        return (first...last).flatMap { row in
            (0..<columns).map { row * columns + $0 }.filter { $0 < count && frame(of: $0).intersects(rect) }
        }
    }
}

struct ContentGrid: View {
    @Bindable var model: BrowserModel
    var isSearchFocused: Binding<Bool>
    var density: GridMetrics.Density = .regular
    @State private var hover = HoverPreviewModel()
    @State private var scroller = FileScroller()
    @State private var marquee: (start: CGPoint, current: CGPoint, base: Set<ArchiveEntry.ID>, toggling: Bool)?
    @FocusState private var isFocused: Bool

    var body: some View {
        GeometryReader { proxy in
            let metrics = GridMetrics(width: proxy.size.width, density: density)
            let entries = model.visibleEntries
            ScrollViewReader { rows in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: metrics.spacing) {
                        ForEach(0..<metrics.rows(for: entries.count), id: \.self) { row in
                            HStack(alignment: .top, spacing: metrics.spacing) {
                                ForEach(entries[row * metrics.columns..<min(entries.count, (row + 1) * metrics.columns)]) { entry in
                                    tile(entry, thumbnailHeight: metrics.thumbnailHeight)
                                        .frame(width: metrics.tileWidth, height: metrics.tileHeight, alignment: .top)
                                }
                            }
                            .id(row)
                        }
                    }
                    .padding(metrics.inset)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .topLeading)
                    .background { marqueeSurface(metrics, count: entries.count) }
                    .overlay(alignment: .topLeading) { marqueeRectangle }
                    .coordinateSpace(.named("grid"))
                    .scrolls(with: scroller)
                }
                .onScrollGeometryChange(for: Int.self) { geometry in
                    // The first row below the path and the notices, which lie over the icons. One scrolled
                    // right to the top there can be a fraction off.
                    let offset = geometry.visibleRect.minY + geometry.contentInsets.top - metrics.inset + 1
                    return max(0, Int(offset / (metrics.tileHeight + metrics.spacing)))
                } action: { _, row in
                    let index = row * metrics.columns
                    if entries.indices.contains(index) { model.recordSearchScrollAnchor(entries[index].id) }
                }
                .onTarget(\.historyScrollTarget, of: model) { target in
                    guard let index = model.position(of: target) else { return false }
                    // With the icons at their top already, `scrollTo` waited for the next scroll and undid it:
                    // the first Page Down in a folder did nothing.
                    if index < metrics.columns { scroller.scroll(.top) } else { rows.scrollTo(index / metrics.columns, anchor: .top) }
                    return true
                }
                .onTarget(\.scrollTarget, of: model) { target in
                    guard let index = model.position(of: target) else { return false }
                    // Keyboard-driven: no animation.
                    rows.scrollTo(index / metrics.columns)
                    return true
                }
            }
            .onAppear { model.gridColumns = metrics.columns }
            .onChange(of: metrics.columns) { _, columns in model.gridColumns = columns }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onAppear { if !isSearchFocused.wrappedValue { isFocused = true } }
        // Search hands the keyboard back to the files when it lets go (Esc, or a click away),
        // and when the window first opens, so arrow keys work straight away.
        .filesTakeKeyboard($isFocused, isSearchFocused: isSearchFocused)
        .browserKeys(model, in: .grid)
        .scrollKeys(scroller, model: model)
        .onChange(of: model.demoHover, initial: true) { if let id = model.demoHover { hover.present(id) } }
    }

    private func tile(_ entry: ArchiveEntry, thumbnailHeight: CGFloat) -> some View {
        GridTile(entry: entry, model: model, thumbnailHeight: thumbnailHeight,
                 isSelected: model.selection.contains(entry.id),
                 showsPath: model.isSearching)
            .onTapGesture(count: 2) { model.open(entry) }
            // Select immediately — don't make single clicks wait for double-click detection.
            .simultaneousGesture(TapGesture().onEnded {
                if model.clickFile(entry, modifiers: NSEvent.modifierFlags, inName: RenameField.isUnderPointer) { isFocused = true }
            })
            .hoverPreview(for: entry, model: hover, browser: model)
            .contextMenu { EntryMenu(model: model, entry: entry) }
            // A folder takes drops itself; over a file the drop goes into the folder on show,
            // and the whole surface says so.
            .archiveDrop(model: model, folder: entry.path, isEnabled: entry.isNavigable)
    }

    /// Clicking empty space finishes a rename, or clears the selection; dragging across it draws the
    /// marquee.
    private func marqueeSurface(_ metrics: GridMetrics, count: Int) -> some View {
        Color.clear
            .contentShape(.rect)
            .onTapGesture {
                if model.clickEmptySpace() { isFocused = true }
            }
            .contextMenu { FolderMenu(model: model) }
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .named("grid"))
                    .onChanged { drag in
                        guard marquee != nil || model.finishRename() else { return }
                        isFocused = true
                        if marquee == nil {
                            let flags = NSEvent.modifierFlags
                            let toggling = flags.contains(.command) || flags.contains(.shift)
                            marquee = (drag.startLocation, drag.location, toggling ? model.selection : [], toggling)
                        }
                        marquee?.current = drag.location
                        guard let marquee else { return }
                        let ids = metrics.indices(in: rectangle(marquee.start, marquee.current), count: count)
                            .map { model.visibleEntries[$0].id }
                        model.marquee(Set(ids), base: marquee.base, toggling: marquee.toggling)
                    }
                    .onEnded { _ in marquee = nil }
            )
    }

    @ViewBuilder
    private var marqueeRectangle: some View {
        if let marquee {
            let rect = rectangle(marquee.start, marquee.current)
            Rectangle()
                .fill(Color.accentColor.opacity(0.12))
                .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1)
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
        }
    }

    private func rectangle(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

private struct GridTile: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let entry: ArchiveEntry
    let model: BrowserModel
    var thumbnailHeight: CGFloat = 84
    let isSelected: Bool
    let showsPath: Bool

    var body: some View {
        VStack(spacing: Space.s) {
            LiveThumbnail(entry: entry, model: model)
                .frame(height: thumbnailHeight)
                .frame(maxWidth: .infinity)
                .padding(Space.s)
                .background(.primary.opacity(isSelected ? 0.08 : 0), in: .rect(cornerRadius: Radius.card))
                .overlay {
                    // Increase Contrast outlines the selection, so it reads by shape as well as by the
                    // tinted name; boxing every tile would make them all look selected.
                    RoundedRectangle(cornerRadius: Radius.card)
                        .strokeBorder(.primary.opacity(ContrastStyle.resolve(contrast).increased && isSelected ? 0.45 : 0))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilityHidden(true)
                .opacity(entry.isHelper ? 0.55 : 1)

            VStack(spacing: 2) {
                EditingName(model: model, entry: entry, showsState: false)
                    .font(.callout)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.selectionText) : AnyShapeStyle(.primary))
                    .background(isSelected ? AnyShapeStyle(.selectionFill) : AnyShapeStyle(.clear),
                                in: .rect(cornerRadius: 5))
                detail
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(.rect)
        .archiveEntryAccessibility(entry: entry,
                                   isRenaming: model.renamingPath == entry.path) {
            model.select([entry.id])
            model.open(entry)
        }
    }

    /// Size (or where, while searching), then a staged edit's tag: "3.9 MB · Renamed".
    private var detail: Text {
        let base = Text(showsPath ? model.searchLocation(of: entry) : entry.sizeText)
        guard let state = model.editSession.state(for: entry.path) else { return base }
        return Text("\(base) · \(Text(state).foregroundStyle(EditingTag.style(for: state)))")
    }
}

// MARK: - Keys

extension View {
    /// The browser's keyboard, shared by the icon grid and column view (the list's table brings
    /// its own arrows and ⌘A): arrows move (⇧ extends), Space is Quick Look, Return opens, letters jump.
    /// The handlers hold the model weakly: a closed window's title bar can keep them (#441).
    func browserKeys(_ model: BrowserModel, in presentation: BrowserModel.ViewMode? = nil) -> some View {
        self
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { [weak model] press in
                // They move the cursor in a name that's being typed.
                guard let model, model.renamingPath == nil, press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
                let direction: BrowserModel.Direction = switch press.key {
                case .upArrow: .up
                case .downArrow: .down
                case .leftArrow: .left
                default: .right
                }
                model.move(direction, extending: press.modifiers.contains(.shift), in: presentation)
                return .handled
            }
            .quickLookKeys(model)
            .onKeyPress(characters: .alphanumerics.union(.punctuationCharacters), phases: .down) { [weak model] press in
                guard let model, press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
                guard model.renamingPath == nil else { return .ignored }
                model.typeSelect(press.characters, in: presentation)
                return .handled
            }
            .onCommand(#selector(NSResponder.selectAll(_:))) { [weak model] in model?.selectAll(in: presentation) }
    }

    /// Space and Return, for every view mode.
    func quickLookKeys(_ model: BrowserModel) -> some View {
        self
            .onKeyPress(keys: [.delete], phases: .down) { [weak model] press in
                guard let model, model.renamingPath == nil, press.modifiers.isDisjoint(with: [.control, .option]), !model.selection.isEmpty else { return .ignored }
                model.editSession.delete(Array(model.selection))
                return .handled
            }
            .onKeyPress(.space) { [weak model] in
                guard let model, model.renamingPath == nil else { return .ignored }
                model.toggleQuickLook()
                return .handled
            }
            .onKeyPress(.return) { [weak model] in
                guard let model, model.renamingPath == nil else { return .ignored }
                guard model.selection.count == 1, let entry = model.selection.first.flatMap(model.listed) else { return .ignored }
                model.open(entry)
                return .handled
            }
    }
}

// MARK: - List

struct ContentList: View {
    /// Room for the widest date in Modified: "Sep 28, 2026" in English, "2026年12月28日" in
    /// Chinese, so the column never shortens a date it has the room to show.
    static let modifiedWidth: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let calendar = Calendar(identifier: .gregorian)
        let widest = (1...12).compactMap { month in
            calendar.date(from: DateComponents(year: 2026, month: month, day: 28))
        }
        .map { date in
            (date.formatted(.dateTime.day().month(.abbreviated).year()) as NSString)
                .size(withAttributes: [.font: font]).width
        }
        .max() ?? 84
        // The cell's own padding on both sides.
        return min(130, max(90, ceil(widest) + 10))
    }()

    @Bindable var model: BrowserModel
    var isSearchFocused: Binding<Bool>
    @State private var hover = HoverPreviewModel()
    /// Takes initial keyboard focus unless Search owns it: filtering can recreate this table
    /// while someone is typing (#177).
    @FocusState private var isFocused: Bool

    /// A header's click arrives as the new order; the table draws its arrow from the model's.
    private var sortOrder: Binding<[ListSort]> {
        Binding { [model.listSort] } set: { order in
            if let sort = order.first { model.sortList(by: sort) }
        }
    }

    var body: some View {
        // The reader keeps a new `listGeneration` to the table. Without it that made the watcher in the
        // table's background again too, which remembers where the list was; the watcher does the scrolling.
        ScrollViewReader { _ in
            Table(of: ArchiveEntry.self, selection: $model.selection, sortOrder: sortOrder) {
                TableColumn(String(localized: "Name"), sortUsing: ListSort(.name)) { entry in
                    HStack(spacing: Space.s) {
                        RowIcon(entry: entry, model: model)
                            .accessibilityHidden(true)
                            .frame(width: 18, height: 18)
                            .rowDisclosure(for: entry, in: model)
                        VStack(alignment: .leading, spacing: 0) {
                            EditingName(model: model, entry: entry).lineLimit(1)
                            if model.isSearching {
                                Text(model.searchLocation(of: entry))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .opacity(entry.isHelper ? 0.55 : 1)
                    .contentShape(.rect)
                    .archiveEntryAccessibility(entry: entry,
                                               isRenaming: model.renamingPath == entry.path) {
                        model.select([entry.id])
                        model.open(entry)
                    }
                    .disclosureAccessibility(for: entry, in: model)
                    .hoverPreview(for: entry, model: hover, browser: model)
                }
                // The name takes whatever room the others leave; their maximums keep it that way.
                // The minimums together (with the cells' spacing) fit the files' narrowest width,
                // `BrowserView.minFilesWidth`, so no column is cut off in the smallest window.
                .width(min: 130, ideal: 320)

                TableColumn(String(localized: "Size"), sortUsing: ListSort(.size)) { entry in
                    Text(entry.sizeFigure)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .width(min: 70, ideal: 84, max: 110)
                .alignment(.trailing)

                TableColumn(String(localized: "Kind"), sortUsing: ListSort(.kind)) { entry in
                    Text(model.kind(of: entry))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                .width(min: 64, ideal: 150, max: 220)

                TableColumn(String(localized: "Modified"), sortUsing: ListSort(.modified)) { entry in
                    Text(entry.modified, format: .dateTime.day().month(.abbreviated).year())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .width(min: Self.modifiedWidth, ideal: max(110, Self.modifiedWidth), max: 140)
            } rows: {
                // Rows SwiftUI counts as draggable, so the table starts the drag; the promises
                // themselves come from `ArchiveTableDragSource`.
                ForEach(model.visibleEntries) { entry in
                    TableRow(entry).itemProvider { NSItemProvider() }
                }
            }
            .id(model.listGeneration)
            .contextMenu(forSelectionType: ArchiveEntry.ID.self) { ids in
                if let id = ids.first, let entry = model.listed(id) {
                    EntryMenu(model: model, entry: entry)
                } else if ids.isEmpty {
                    FolderMenu(model: model)
                }
            } primaryAction: { ids in
                if ids.count == 1, let id = ids.first, let entry = model.listed(id) {
                    model.open(entry)
                }
            }
            .alternatingRowBackgrounds(.disabled)
            .focused($isFocused)
            .onAppear { if !isSearchFocused.wrappedValue { isFocused = true } }
            // Search hands the keyboard back to the files when it lets go (Esc, or a click away),
            // and when the window first opens, so arrow keys work straight away.
            .filesTakeKeyboard($isFocused, isSearchFocused: isSearchFocused)
            .collapsesSelectionOnClick(model) {
                isSearchFocused.wrappedValue = false
                isFocused = true
            }
            .disclosureKeys(model)
            .quickLookKeys(model)
            .onChange(of: model.selection) { model.selectionDidChange() }
            .onChange(of: model.demoHover, initial: true) { if let id = model.demoHover { hover.present(id) } }
        }
    }
}

extension View {
    /// A plain click on one row of a multi-selection selects just that row, as in the grid (#169),
    /// a click anywhere in the list finishes a rename, and the row the model points at scrolls into
    /// view. Applied to a `Table` of `model.visibleEntries`.
    func collapsesSelectionOnClick(_ model: BrowserModel, onFocus: (() -> Void)? = nil) -> some View {
        background { TableWatch(model: model, onFocus: onFocus) }
    }
}

/// Reads what the watcher needs in a view of its own, so a new scroll target doesn't update the table.
private struct TableWatch: View {
    let model: BrowserModel
    var onFocus: (() -> Void)?

    var body: some View {
        TableClickSelection(model: model, generation: model.listGeneration,
                            target: model.historyScrollTarget ?? model.scrollTarget, onFocus: onFocus)
    }
}

/// SwiftUI's `Table` (macOS 27) loses this click: AppKit selects the row once the double-click
/// interval has passed, and SwiftUI writes an empty selection to the binding instead of that row.
/// Selecting the row through the model on mouse-up leaves AppKit's late change nothing to do.
/// Sits behind the table, so its frame says which clicks are the table's. Remove once #169's
/// steps keep the row without it.
struct TableClickSelection: NSViewRepresentable {
    let model: BrowserModel
    /// `BrowserModel.listGeneration`, so a list built again updates this view too.
    var generation = 0
    /// The row to bring into view, if there is one; a new one updates this view.
    var target: ArchiveEntry.ID?
    var onFocus: (() -> Void)?

    func makeNSView(context: Context) -> Watcher { Watcher(model: model, onFocus: onFocus) }
    func updateNSView(_ watcher: Watcher, context: Context) {
        watcher.model = model
        watcher.onFocus = onFocus
        watcher.installDragSource()
        // The new table comes with the layout that follows.
        if watcher.generation != generation { watcher.needsLayout = true }
        // A list on its way out isn't touched: the target is for the view that takes its place.
        if model.isListOnShow { watcher.show(target) }
    }

    final class Watcher: NSView {
        var model: BrowserModel
        var onFocus: (() -> Void)?
        private var monitor: Any?
        /// The table whose rows drag out and take drops (see `ArchiveTableDragSource`).
        private weak var dragTable: NSTableView?
        private var boundsMonitor: (any NSObjectProtocol)?
        private var rebuildMonitor: (any NSObjectProtocol)?
        /// Which build of the list the table is (`BrowserModel.listGeneration`), and where it was
        /// scrolled to before the next: the rows in view from the top down, each with how far it's
        /// scrolled past, and the inset for what floats over the list.
        private(set) var generation: Int
        private var place: (rows: [(id: ArchiveEntry.ID, offset: CGFloat)], inset: CGFloat, isTop: Bool)?
        /// The old table had the keyboard, so the new one takes it. Someone typing a search keeps it.
        private var hadKeyboard = false
        /// The new table is in place but for that inset, which moves the rows when it comes.
        private var awaitsInset = false
        /// The selected row a plain press landed on, while it can still become a click.
        private var press: (row: Int, point: NSPoint)?
        /// A press in the list, outside the name being edited, which ends with it: on this row, or
        /// on none.
        private var endsRename: (row: ArchiveEntry.ID?, extends: Bool)?
        private var showing: Task<Void, Never>?

        init(model: BrowserModel, onFocus: (() -> Void)? = nil) {
            self.model = model
            self.onFocus = onFocus
            generation = model.listGeneration
            super.init(frame: .zero)
            rebuildMonitor = NotificationCenter.default.addObserver(forName: BrowserModel.rowsWillChange, object: nil, queue: nil) { [weak self] note in
                let sender = note.object.map { ObjectIdentifier($0 as AnyObject) }
                let isSorted = note.userInfo?[BrowserModel.rowsAreSorted] as? Bool == true
                MainActor.assumeIsolated {
                    guard let self, sender == ObjectIdentifier(self.model) else { return }
                    self.notePlace(isSorted: isSorted)
                }
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else {
                if let dragTable { ArchiveTableDragSource.uninstall(from: dragTable) }
                dragTable = nil
                stopTrackingScroll()
                return
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                // Local monitors run on the main thread, inside event dispatch.
                let box = TableEventBox(event: event)
                MainActor.assumeIsolated { self?.handle(box.event) }
                return event
            }
            // The table is laid out beside this view a moment later.
            DispatchQueue.main.async { [weak self] in self?.installDragSource() }
        }

        override func layout() {
            super.layout()
            installDragSource()
        }

        func installDragSource() {
            guard window != nil, let table = nearbyTable() else { return }
            if dragTable !== table {
                if let dragTable { ArchiveTableDragSource.uninstall(from: dragTable) }
                trackScroll(in: table)
                if generation != model.listGeneration {
                    if hadKeyboard { window?.makeFirstResponder(table) }
                    takePlace(in: table)
                }
                generation = model.listGeneration
            }
            dragTable = table
            ArchiveTableDragSource.install(on: table, model: model)
        }

        /// The list was built again because rows came or went: the same rows stay in view, and the
        /// keyboard stays with the files. By row, since heights out of view are only estimates. A list at
        /// its top stays there, so new first rows show.
        private func takePlace(in table: NSTableView) {
            // The topmost of the rows that were in view may be the one that went.
            guard let place, !place.isTop, let kept = place.rows.first(where: { model.position(of: $0.id) != nil }),
                  let row = model.position(of: kept.id), row < table.numberOfRows,
                  let scroll = table.enclosingScrollView else { return }
            awaitsInset = scroll.contentInsets.top != place.inset
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: table.rect(ofRow: row).minY + kept.offset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        /// `isSorted`: the rows change places, and the list scrolls to the selection or its top. The place would only cost
        /// time: SwiftUI has yet to give the new table its rows when it's taken (`installDragSource`), and from far
        /// down it then goes through every row above, 1 s for 50,000.
        private func notePlace(isSorted: Bool) {
            // Rows changed again before the new table came: the place from the first time stands.
            guard generation == model.listGeneration else { return }
            let entries = model.visibleEntries
            place = nil
            awaitsInset = false
            guard let table = dragTable else { return }
            // A name being edited has the keyboard inside the table.
            hadKeyboard = (window?.firstResponder as? NSView)?.isDescendant(of: table) == true
            guard !isSorted, table.numberOfRows == entries.count, let scroll = table.enclosingScrollView else { return }
            let top = scroll.contentView.bounds.minY
            let shown = table.rows(in: table.visibleRect)
            let rows = (shown.location..<shown.location + shown.length).filter(entries.indices.contains)
            place = (rows.map { (entries[$0].id, top - table.rect(ofRow: $0).minY) }, scroll.contentInsets.top,
                     top <= 1 - Self.covered(in: table))
        }

        private func stopTrackingScroll() {
            if let boundsMonitor { NotificationCenter.default.removeObserver(boundsMonitor) }
            boundsMonitor = nil
        }

        private func trackScroll(in table: NSTableView) {
            stopTrackingScroll()
            guard let clip = table.enclosingScrollView?.contentView else { return }
            clip.postsBoundsChangedNotifications = true
            boundsMonitor = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                                                                   object: clip, queue: .main) { [weak self, weak table, weak clip] _ in
                MainActor.assumeIsolated {
                    guard let self, let table, let clip else { return }
                    if self.awaitsInset, table.enclosingScrollView?.contentInsets.top == self.place?.inset { self.takePlace(in: table) }
                    guard self.model.isSearching else { return }
                    let row = table.row(at: NSPoint(x: 1, y: max(0, clip.bounds.minY + Self.covered(in: table)) + 1))
                    if self.model.visibleEntries.indices.contains(row) {
                        self.model.recordSearchScrollAnchor(self.model.visibleEntries[row].id)
                    }
                }
            }
        }

        // MARK: Showing a row

        /// Scrolls to the row the model points at. `ScrollViewReader` found no row in a long list, nor
        /// in one just built, so this waits for the table to hold the model's rows and moves it itself.
        func show(_ target: ArchiveEntry.ID?) {
            guard target != nil else { return }
            showing?.cancel()
            showing = Task { [weak self] in
                var placed: CGFloat?, still = 0
                // The rows and the room for what floats over them come with the next layouts.
                for pass in 0..<40 {
                    guard !Task.isCancelled, let self, self.model.isListOnShow else { return }
                    guard let id = self.model.historyScrollTarget ?? self.model.scrollTarget,
                          self.model.position(of: id) != nil else { break }
                    if let y = self.scroll(to: id, atTop: self.model.historyScrollTarget != nil) {
                        still = placed == y ? still + 1 : 0
                        if still == 3 { break }
                        placed = y
                    }
                    try? await Task.sleep(for: .milliseconds(pass < 5 ? 10 : 50))
                }
                guard !Task.isCancelled, let self else { return }
                self.model.scrollTarget = nil
                self.model.historyScrollTarget = nil
            }
        }

        /// How much of the list's top lies under the path, the notices and its own header.
        private static func covered(in table: NSTableView) -> CGFloat {
            (table.enclosingScrollView?.contentInsets.top ?? 0) + (table.headerView?.frame.height ?? 0)
        }

        /// Where the list is scrolled to once the row shows, or nil while the table isn't ready.
        private func scroll(to id: ArchiveEntry.ID, atTop: Bool) -> CGFloat? {
            installDragSource()
            guard generation == model.listGeneration, let table = dragTable, let row = model.position(of: id),
                  table.numberOfRows == model.visibleEntries.count, let scroll = table.enclosingScrollView else { return nil }
            // The place kept from before the list was built again gives way to the row.
            place = nil
            awaitsInset = false
            let clip = scroll.contentView, insets = scroll.contentInsets, covered = Self.covered(in: table)
            let frame = table.rect(ofRow: row)
            var y = clip.bounds.minY
            if atTop || frame.minY < y + covered {
                // With the first row comes the room above it.
                y = (row == 0 ? 0 : frame.minY) - covered
            } else if frame.maxY > clip.bounds.maxY - insets.bottom {
                y = frame.maxY + insets.bottom - clip.bounds.height
            }
            let bottom = max(-covered, table.frame.height + insets.bottom - clip.bounds.height)
            y = min(max(y, -covered), bottom)
            if y != clip.bounds.minY {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
                scroll.reflectScrolledClipView(clip)
            }
            return clip.bounds.minY
        }

        isolated deinit {
            showing?.cancel()
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let dragTable { ArchiveTableDragSource.uninstall(from: dragTable) }
            if let boundsMonitor { NotificationCenter.default.removeObserver(boundsMonitor) }
            if let rebuildMonitor { NotificationCenter.default.removeObserver(rebuildMonitor) }
        }

        func handle(_ event: NSEvent) {
            guard let window else { return }
            // Synthetic test events may omit `event.window`; fall back to windowNumber.
            if let eventWindow = event.window {
                guard eventWindow === window else { return }
            } else if event.windowNumber != 0 {
                guard event.windowNumber == window.windowNumber else { return }
            }
            guard event.type == .leftMouseDown else {
                if let endsRename {
                    self.endsRename = nil
                    // Once the table is done with this mouse-up. The model hears of a new selection
                    // later than that, so a plain click goes by the row it was on.
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        finishRename(selecting: endsRename.extends ? model.selection : Set([endsRename.row].compactMap(\.self)))
                    }
                }
                guard let press else { return }
                self.press = nil
                // A drag (out of the window or across rows) isn't a click.
                let moved = hypot(event.locationInWindow.x - press.point.x, event.locationInWindow.y - press.point.y)
                let entries = model.visibleEntries
                guard moved <= 4, press.row < entries.count else { return }
                let id = entries[press.row].id
                // Once the table is done with this mouse-up.
                let disclosed = RowDisclosure.clicks
                DispatchQueue.main.async { [model] in
                    // Opening or closing a folder in place isn't a click on its row.
                    guard RowDisclosure.clicks == disclosed, model.renamingPath == nil, model.selection.count > 1, model.selection.contains(id) else { return }
                    model.select([id])
                }
                return
            }
            press = nil
            endsRename = nil
            let entries = model.visibleEntries
            guard let table = table(at: event.locationInWindow, in: window) else { return }
            guard model.renamingPath == nil else {
                let row = table.row(at: table.convert(event.locationInWindow, from: nil))
                if RenameField.field(at: event.locationInWindow, in: window) == nil,
                   let scroll = table.enclosingScrollView, scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) {
                    endsRename = (entries.indices.contains(row) ? entries[row].id : nil,
                                  !event.modifierFlags.isDisjoint(with: [.command, .shift]))
                }
                return
            }
            // Prefer the table's own bounds: the background representable can still be zero-sized
            // when tests drive `handle` before SwiftUI finishes laying out the watcher.
            let local = table.convert(event.locationInWindow, from: nil)
            guard table.bounds.contains(local) else { return }
            let row = table.row(at: local)
            guard row >= 0 else { return }
            onFocus?()
            window.makeFirstResponder(table)
            guard event.clickCount == 1,
                  event.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control]),
                  model.selection.count > 1,
                  row < entries.count,
                  model.selection.contains(entries[row].id) else { return }
            // When the table binding has caught up, insist it still agrees. An empty AppKit
            // selection means SwiftUI hasn't mirrored yet (common before the first layout pass).
            if !table.selectedRowIndexes.isEmpty {
                guard table.numberOfRows == entries.count,
                      table.selectedRowIndexes.count == model.selection.count,
                      table.selectedRowIndexes.allSatisfy({ model.selection.contains(entries[$0].id) }),
                      table.selectedRowIndexes.contains(row) else { return }
            }
            press = (row, event.locationInWindow)
        }

        private func finishRename(selecting clicked: Set<ArchiveEntry.ID>) {
            guard let path = model.renamingPath else { return }
            if model.finishRename(selecting: clicked) { return }
            // The name can't be used: the field stays, with the keyboard.
            model.select([path])
            guard let window, let table = nearbyTable() else { return }
            func field(in view: NSView) -> RenameTextField? {
                (view as? RenameTextField) ?? view.subviews.lazy.compactMap(field).first
            }
            if let field = field(in: table) { window.makeFirstResponder(field) }
        }

        private func table(at point: NSPoint, in window: NSWindow) -> NSTableView? {
            // The frame view has no superview, so window coordinates are its hit-test coordinates.
            var view = (window.contentView?.superview ?? window.contentView)?.hitTest(point)
            while let current = view, !(current is NSTableView) { view = current.superview }
            if let table = view as? NSTableView { return table }
            // Off-screen / synthetic events miss hit-testing; pick any table that owns the point.
            return tables(in: window.contentView).first { table in
                table.bounds.contains(table.convert(point, from: nil))
            } ?? nearbyTable()
        }

    }
}

extension NSView {
    /// The table this view sits behind: the nearest one in the views around it (it lives
    /// inside its own scroll view, beside this one).
    func nearbyTable() -> NSTableView? {
        var view: NSView? = superview
        while let current = view {
            if let table = current as? NSTableView { return table }
            for sibling in current.subviews where sibling !== self {
                if let table = tables(in: sibling).first { return table }
            }
            view = current.superview
        }
        return nil
    }

    fileprivate func tables(in root: NSView?) -> [NSTableView] {
        guard let root else { return [] }
        var found: [NSTableView] = []
        func walk(_ view: NSView) {
            if let table = view as? NSTableView { found.append(table) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }
}

/// Events never leave the main thread here; the box only gets them through `assumeIsolated`.
private struct TableEventBox: @unchecked Sendable {
    let event: NSEvent
}

/// The menu of the empty space in a folder that can be changed; there's none in an archive that can only be read.
struct FolderMenu: View {
    let model: BrowserModel
    /// The folder of a column, which needn't be the last one.
    var folder: String?

    var body: some View {
        if model.editSession.format != nil {
            Group {
                Button("New Folder") { model.makeFolder(in: folder) }
                Button("Add Files…") { model.chooseAddFiles(into: folder) }
            }
            .disabled(model.editSession.isSaving)
        }
    }
}

/// A file's menu. On one of several selected files it works on all of them, as in Finder; what only
/// makes sense for one is off then, as it is in the menu bar.
struct EntryMenu: View {
    let model: BrowserModel
    let entry: ArchiveEntry
    private var entries: [ArchiveEntry] { model.menuEntries(for: entry) }

    var body: some View {
        if let hit = model.nestedHits[entry.id] {
            // A search result inside an inner archive: go there first; nothing else reaches it.
            Button(String(localized: "Show in “\(hit.container.name)”"), systemImage: NextStep.openInside.symbol) {
                model.showNested(hit)
            }
            Divider()
            Button("Copy Name", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.name, forType: .string)
            }
        } else {
            actions
        }
    }

    @ViewBuilder private var actions: some View {
        let entries = entries, isOne = entries == [entry]
        // From a row inside a folder that's open in place, into that folder.
        Button("Add Files…") { model.chooseAddFiles(into: isOne && model.depth(of: entry) > 0 ? entry.parent : nil) }
            .disabled(model.editSession.format == nil || model.editSession.isSaving)
            .help(model.editSession.format == nil ? model.editSession.readOnlyReason : String(localized: "Add Files…"))
        // The menu bar says why there are none in an archive that can only be read.
        if model.editSession.format != nil {
            let refusal = model.editSession.refusal(for: entries.map(\.path))
            Group {
                Button("New Folder with Selection") { model.makeFolder(holding: entries) }
                Button("Move To…") { model.chooseMove(entries) }
            }
            .disabled(model.editSession.isSaving || refusal != nil)
            .help(refusal ?? "")
        }
        Button("Rename") { model.beginRename(entry) }
            .disabled(!isOne || model.editSession.format == nil || model.editSession.isSaving || model.editSession.refusal(for: [entry.path]) != nil)
            .help(model.editSession.refusal(for: [entry.path]) ?? (model.editSession.format == nil ? model.editSession.readOnlyReason : String(localized: "Rename")))
        Button("Replace…") { model.chooseReplacement(entry) }
            .disabled(!isOne || entry.isFolder || model.editSession.format == nil || model.editSession.isSaving)
        Button("Delete") { model.editSession.delete(model.selection.contains(entry.id) ? Array(model.selection) : [entry.path]) }
            .disabled(model.editSession.format == nil || model.editSession.isSaving || model.editSession.refusal(for: [entry.path]) != nil)
            .help(model.editSession.refusal(for: [entry.path]) ?? (model.editSession.format == nil ? model.editSession.readOnlyReason : String(localized: "Delete")))
        Divider()
        let real = model.archive.source != nil
        if real, entries.allSatisfy({ !$0.isFolder && $0.kind != .archive }) {
            Button("Open", systemImage: "arrow.up.forward.app") { model.openWithDefaultApp(entries) }
            if isOne, entry.kind != .app, entry.kind != .installer { EditInAppMenu(model: model, entry: entry) }
        }
        if real, isOne, entry.isPackage || entry.kind == .archive || Self.zippedDocuments.contains((entry.name as NSString).pathExtension.lowercased()) {
            Button(entry.kind == .archive ? String(localized: "Open Inside") : String(localized: "Show Package Contents"), systemImage: "shippingbox") {
                model.showPackageContents(entry)
            }
            .disabled(!entry.isFolder && model.isRunningStep)
        }
        if real {
            Button("Quick Look", systemImage: "eye") {
                if !model.selection.contains(entry.id) { model.select([entry.id]) }
                model.quickLook.show()
            }
            Divider()
        }
        let steps = NextStep.suggestions(for: entries, dropTargets: model.archive.dropTargets).filter { !real || ($0 != .quickLook && $0 != .openInside) }
        ForEach(steps) { step in
            Button(step.title, systemImage: step.symbol) { model.run(step, on: entries) }
                .disabled(model.isRunningStep && step != .quickLook)
        }
        Divider()
        Button("Copy Name", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entries.map(\.name).joined(separator: "\n"), forType: .string)
        }
        if model.isSearching, isOne {
            Button("Show in Enclosing Folder", systemImage: "folder") {
                model.navigate(to: entry.parent, selecting: [entry.id])
            }
        }
    }

    /// Documents that are ZIP archives inside: their parts can be browsed like any archive.
    static let zippedDocuments: Set<String> = ["docx", "xlsx", "pptx", "epub", "odt", "ods", "odp", "pages", "key", "numbers"]
}
