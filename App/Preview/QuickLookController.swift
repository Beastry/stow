import AppKit
import Quartz
import UniformTypeIdentifiers

/// Drives the system Quick Look panel for a browser window. It sits in the window's responder
/// chain, so the panel finds it as its controller; items are extracted on demand. Until a file
/// arrives — or when there's none to show (a sample entry without a bundled file, a locked archive,
/// a failed extraction) — the panel shows a small page with the entry's icon, name and why, never
/// an empty file: Quick Look draws a zero-byte image or text file as a blank page.
///
/// With one item selected, the arrow keys move the browser's selection and the panel follows — like
/// Finder. With several selected, the panel pages through them itself.
final class QuickLookController: NSResponder, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    weak var model: BrowserModel?
    private weak var window: NSWindow?
    private var items: [Item] = []
    private var loads: Task<Void, Never>?
    /// Files still to read, the next one first, and the one being read.
    private var queue: [Item] = []
    private var reading: Item?
    private var pinned: [URL] = []
    /// How many files are read before anyone looks at them, and twice that many are kept. The rest of
    /// a big selection is read as the panel comes to it: ⌘A and Space on 600 files used to draw 600
    /// waiting pages, in 13 GB of memory, and then extract every file.
    static let ahead = 8
    private var presentationRequested = false
    private var warmup: Task<Void, Never>?
    private var warmupKey: String?
    private var keyObserver: NSObjectProtocol?
    private var sheetObserver: NSObjectProtocol?

    /// Background reads are limited to one small previewable file in an ordinary ZIP.
    static func warmupCandidate(in model: BrowserModel) -> ArchiveEntry? {
        guard !model.isListing, !model.editSession.isEdited, model.archive.source != nil,
              model.archive.format == .zip, !model.archive.isEncrypted else { return nil }
        let entry: ArchiveEntry?
        switch model.selection.count {
        case 0: entry = model.visibleEntries.count == 1 ? model.visibleEntries.first : nil
        case 1: entry = model.selectedEntries.first
        default: return nil
        }
        guard let entry, entry.kind.isPreviewable, entry.size > 0, entry.size <= 8 << 20 else { return nil }
        return entry
    }

    /// A document-open can order Glance on screen before AppKit makes it key.
    private static func canPrepare(in window: NSWindow) -> Bool {
        window.isKeyWindow || (window.isVisible && NSApp.keyWindow == nil && !window.isMiniaturized)
    }

    func prepareSelectedPreview() {
        guard window != nil, !isActive, let model, let entry = Self.warmupCandidate(in: model),
              let key = model.previews.cache.key(for: entry, in: model.archive) else {
            cancelWarmup()
            return
        }
        let archive = model.archive
        guard key != warmupKey else { return }
        cancelWarmup()
        warmupKey = key
        let previews = model.previews
        warmup = Task { [weak self, weak window] in
            var prepared = false
            defer {
                if !Task.isCancelled, !prepared { self?.warmupKey = nil }
            }
            // Let a rapidly changing selection pass before doing any work.
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, let window, Self.canPrepare(in: window),
                  let url = try? await previews.file(for: entry, in: archive), !Task.isCancelled,
                  Self.canPrepare(in: window), self?.isActive == false else { return }
            previews.cache.pin(url)
            defer { previews.cache.unpin(url) }
            // Quick Look activates a preview view when it joins a window and releases it on
            // window close. Give this short-lived renderer its own never-ordered host so
            // closing or transferring the actual archive cannot interrupt that lifecycle.
            let rect = NSRect(x: 0, y: 0, width: 320, height: 180)
            let host = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
            host.isReleasedWhenClosed = false
            host.isExcludedFromWindowsMenu = true
            host.isRestorable = false
            guard let view = QLPreviewView(frame: rect, style: .normal) else { return }
            host.contentView = view
            view.autostarts = false
            view.previewItem = PreviewService.quickLookFile(for: url) as NSURL
            prepared = true
            try? await Task.sleep(for: .seconds(2))
            host.close()
        }
    }

    private func cancelWarmup() {
        warmup?.cancel()
        warmup = nil
        warmupKey = nil
    }

    isolated deinit {
        warmup?.cancel()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        if let sheetObserver { NotificationCenter.default.removeObserver(sheetObserver) }
    }

    /// What the window shows while encrypted files are read before the panel can appear (#104).
    let preparation = QuickLookPreparation()

    nonisolated final class Item: NSObject, QLPreviewItem, @unchecked Sendable {
        let entry: ArchiveEntry
        var url: URL?
        /// Showing a status page while the real file is extracted, or not looked at yet.
        var isPending: Bool
        init(entry: ArchiveEntry, url: URL?, isPending: Bool = false) {
            self.entry = entry
            self.url = url
            self.isPending = isPending
        }
        var previewItemURL: URL! { url }
        var previewItemTitle: String! { entry.name }
    }

    /// Joins the window's responder chain (once). Glance and the full window share one browser, so
    /// moving to another window first leaves the previous one's chain as it was.
    func attach(to window: NSWindow) {
        guard self.window !== window else { return }
        if let previous = self.window, previous.nextResponder === self { previous.nextResponder = nextResponder }
        cancelWarmup()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                             object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareSelectedPreview() }
        }
        if let sheetObserver { NotificationCenter.default.removeObserver(sheetObserver) }
        sheetObserver = NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification,
                                                               object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepBackForSheet() }
        }
        self.window = window
        nextResponder = window.nextResponder
        window.nextResponder = self
        prepareSelectedPreview()
    }

    private var panel: QLPreviewPanel? { QLPreviewPanel.shared() }

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
            && QLPreviewPanel.shared().dataSource === self
    }

    /// Includes a preview waiting for encrypted contents before its panel can appear.
    var isActive: Bool { presentationRequested || isVisible }

    /// The entries shown: the selection in on-screen order, files and packages (folders show as a folder).
    var entries: [Item] { items }

    func show() {
        let openingPanel = !isVisible
        reload(startLoading: false, openingPanel: openingPanel)
        guard !items.isEmpty else { close(); return }
        let pending = items.prefix(Self.ahead).filter(\.isPending)
        let prepareBeforeOpening = !pending.isEmpty && ((openingPanel && items.count == 1) || model?.archive.isEncrypted == true)
        // Give Quick Look the actual file type on first presentation. An HTML placeholder
        // can keep its web renderer even after the extracted audio is ready.
        if prepareBeforeOpening, isVisible { panel?.orderOut(nil) }
        presentationRequested = true
        if prepareBeforeOpening {
            preparation.begin(name: pending.first?.entry.name ?? "", count: pending.count)
            loadPendingItems(presentAfterLoading: true)
        } else {
            presentPanel()
            loadPendingItems()
        }
    }

    private func presentPanel() {
        guard presentationRequested else { return }
        // Extraction can finish after its archive window closes or loses focus. In that
        // case the shared panel would give another window control of this presentation.
        guard let window, window.isKeyWindow || isVisible, let panel else {
            close()
            return
        }
        preparation.end()
        // The archive content can join an already-key window after its listing finishes.
        panel.updateController()
        panel.makeKeyAndOrderFront(nil)
        if panel.currentController as AnyObject? === self { panel.reloadData() }
    }

    func close() {
        cancelWarmup()
        preparation.end()
        presentationRequested = false
        stopReading()
        if QLPreviewPanel.sharedPreviewPanelExists(), panel?.dataSource === self { panel?.orderOut(nil) }
        releasePins()
    }

    /// The panel floats above its window, so it would cover the question or the sheet that window is
    /// about to show. Only a panel that's up: a preview still being read may be what asks (for a
    /// password), and goes on once it's answered.
    ///
    /// Once the sheet is there, not before: as it takes the keyboard the panel looks for its
    /// controller again, finds this one, and a panel on its way out stays.
    private func stepBackForSheet() {
        guard isVisible else { return }
        Task { [weak self] in self?.close() }
    }

    /// The browser's selection changed while the panel is open.
    func selectionChanged() {
        guard isActive else { prepareSelectedPreview(); return }
        show()
    }

    /// Rebuilds the items from the browser's selection and starts extracting what isn't on disk yet.
    func reload(startLoading: Bool = true, openingPanel: Bool = false) {
        guard let model else { return }
        stopReading()
        preparation.end()
        releasePins()
        // In on-screen order; looked up once each, for a selection of 100,000.
        let selected: [(entry: ArchiveEntry, position: Int)] = model.selectedEntries.map { ($0, model.position(of: $0.id) ?? .max) }
        let ordered = selected.sorted { ($0.position, $0.entry.path) < ($1.position, $1.entry.path) }
        items = ordered.map { Item(entry: $0.entry, url: nil, isPending: true) }
        let waitsForFile = openingPanel && (items.count == 1 || model.archive.isEncrypted)
        for item in items.prefix(Self.ahead) { fill(item, waitsForFile: waitsForFile) }
        if startLoading { loadPendingItems() }
    }

    /// Gives an item something to show: its file if that's been read, otherwise a page that says why not.
    private func fill(_ item: Item, waitsForFile: Bool = false) {
        guard let model, item.isPending, item.url == nil else { return }
        let entry = item.entry, archive = model.archive
        if let url = model.previews.cache.cachedFile(for: entry, in: archive) {
            keep(url)
            item.url = PreviewService.quickLookFile(for: url)
            item.isPending = false
        } else if entry.isNavigable {
            item.url = Self.folderPlaceholder(for: entry)
            item.isPending = false
        } else if archive.source == nil {
            // The sample archive is only a listing: its real files are in the app (Resources/Sample),
            // and an entry without one says so rather than opening blank.
            item.url = SampleContent.previewFile(for: entry)
                ?? Self.statusPage(for: entry, status: String(localized: "This sample file has no content to preview."))
            item.isPending = false
        } else if !waitsForFile {
            item.url = Self.statusPage(for: entry, status: String(localized: "Extracting…"))
        }
    }

    /// What the panel is about to show, read if it hasn't been, or was and has since made room.
    func item(at index: Int) -> Item? {
        guard items.indices.contains(index) else { return nil }
        if let url = items[index].url, !items[index].isPending, !FileManager.default.fileExists(atPath: url.path) {
            items[index] = Item(entry: items[index].entry, url: nil, isPending: true)
        }
        let item = items[index]
        fill(item)
        if item.isPending, item !== reading {
            queue.removeAll { $0 === item }
            queue.insert(item, at: 0)
            read()
        }
        return item
    }

    /// Keeps a file through eviction while it's likely to be looked at again.
    private func keep(_ url: URL) {
        guard let model else { return }
        model.previews.cache.pin(url)
        pinned.append(url)
        if pinned.count > Self.ahead * 2 { model.previews.cache.unpin(pinned.removeFirst()) }
    }

    private func stopReading() {
        loads?.cancel()
        loads = nil
        queue = []
        reading = nil
    }

    private func loadPendingItems(presentAfterLoading: Bool = false) {
        for item in items.prefix(Self.ahead) where item.isPending && item !== reading && !queue.contains(where: { $0 === item }) {
            queue.append(item)
        }
        read(presentAfterLoading: presentAfterLoading)
    }

    private func read(presentAfterLoading: Bool = false) {
        guard let model, loads == nil, !queue.isEmpty else { return }
        let archive = model.archive
        let count = queue.count
        loads = Task { [weak self, weak model] in
            // The one being looked at first, then the rest.
            var index = 0
            while !Task.isCancelled, let item = self?.nextToRead() {
                defer { index += 1 }
                guard let model else { return }
                let url: URL
                // Only the window's preparing capsule shows it; with the panel up, its page does.
                let progress = presentAfterLoading ? self?.preparation.reporter(file: index, of: count) : nil
                do throws(EngineError) {
                    url = try await model.previewFile(for: item.entry, in: archive, onProgress: progress)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    item.url = Self.statusPage(for: item.entry, status: Self.message(for: error))
                    item.isPending = false
                    if error.failure == .cancelled {
                        close()
                        return
                    }
                    if !presentAfterLoading { refreshPreview(item) }
                    continue
                }
                guard !Task.isCancelled, let self else { return }
                keep(url)
                item.url = PreviewService.quickLookFile(for: url)
                item.isPending = false
                if !presentAfterLoading { refreshPreview(item) }
            }
            // Releasing the loading task before panel handoff keeps endPreviewPanelControl
            // from cancelling a completed password/read operation.
            guard !Task.isCancelled, let self else { return }
            loads = nil
            if presentAfterLoading, presentationRequested { presentPanel() }
        }
    }

    private func nextToRead() -> Item? {
        reading = queue.isEmpty ? nil : queue.removeFirst()
        return reading
    }

    private func refreshPreview(_ item: Item) {
        guard let panel, panel.dataSource === self else { return }
        guard let index = items.firstIndex(where: { $0 === item }) else { return }
        // Quick Look caches the renderer for an item identity (including an HTML status page).
        let current = panel.currentPreviewItemIndex
        items[index] = Item(entry: item.entry, url: item.url)
        panel.reloadData()
        if items.indices.contains(current) { panel.currentPreviewItemIndex = current }
    }

    private func releasePins() {
        if let model { pinned.forEach { model.previews.cache.unpin($0) } }
        pinned = []
    }

    static func message(for error: EngineError) -> String {
        error.failure == .passwordRequired || error.failure == .wrongPassword
            ? String(localized: "Locked — needs the archive’s password") : error.message
    }

    // MARK: - Placeholders

    /// An empty folder with the entry's name: Quick Look shows a folder's icon and name.
    private static func folderPlaceholder(for entry: ArchiveEntry) -> URL {
        let folder = PreviewCache.placeholders.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let url = folder.appending(path: entry.name, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A page Quick Look can draw: the entry's icon, name, kind and size, and `status`. The panel's
    /// title is still the entry's name (`previewItemTitle`).
    static func statusPage(for entry: ArchiveEntry, status: String) -> URL {
        let folder = PreviewCache.placeholders.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let url = folder.appending(path: "Preview.html")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = iconPNG(for: entry.contentType)
        try? Data(statusHTML(name: entry.name, detail: "\(entry.kindDescription) · \(entry.sizeText)",
                             status: status, iconPNG: png).utf8).write(to: url)
        return url
    }

    /// The type's icon at the size the page shows it, on a Retina display. The system's icon holds every
    /// size up to 1024 pixels, 20 MB written out.
    private static func iconPNG(for type: UTType) -> Data? {
        autoreleasepool {
            let pixels = 256
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSWorkspace.shared.icon(for: type).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .png, properties: [:])
        }
    }

    static func statusHTML(name: String, detail: String, status: String, iconPNG: Data?) -> String {
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let image = iconPNG.map { "<img src=\"data:image/png;base64,\($0.base64EncodedString())\" width=\"128\" height=\"128\" alt=\"\">" } ?? ""
        return """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"><meta name="color-scheme" content="light dark">
        <style>
        html, body { height: 100%; margin: 0; }
        body { display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 6px;
               font: 13px -apple-system, system-ui, sans-serif; color: CanvasText; background: Canvas; text-align: center; padding: 0 24px; }
        .name { font-weight: 600; font-size: 15px; word-break: break-word; }
        .detail, .status { color: GrayText; }
        </style></head>
        <body>\(image)<div class="name">\(escaped(name))</div><div class="detail">\(escaped(detail))</div><div class="status">\(escaped(status))</div></body></html>
        """
    }

    // MARK: - Panel control (found through the responder chain)

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        let panel = PanelBox(panel: panel)
        MainActor.assumeIsolated {
            panel.panel?.dataSource = self
            panel.panel?.delegate = self
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        let panel = PanelBox(panel: panel)
        MainActor.assumeIsolated {
            presentationRequested = false
            preparation.end()
            stopReading()
            releasePins()
            if let panel = panel.panel, panel.dataSource === self {
                panel.dataSource = nil
                panel.delegate = nil
            }
        }
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { ItemBox(item: item(at: index)) }.item
    }

    // MARK: - QLPreviewPanelDelegate

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        let keyCode = event.keyCode
        let shift = event.modifierFlags.contains(.shift)
        let closes = keyCode == 49 // Space
            || event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
                && event.charactersIgnoringModifiers == "y" // the menu's ⌘Y is off while the panel is in front
        return MainActor.assumeIsolated {
            guard let model else { return false }
            let direction: BrowserModel.Direction? = switch keyCode {
            case 123: .left
            case 124: .right
            case 125: .down
            case 126: .up
            default: nil
            }
            if closes { // as it opened
                close()
                return true
            }
            guard let direction else { return false }
            // Several selected: the panel pages through them with ← →.
            if items.count > 1, direction == .left || direction == .right { return false }
            model.move(direction, extending: shift)
            show()
            return true
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        .zero
    }
}

/// Quick Look calls back on the main thread; these only carry its objects through `assumeIsolated`.
private struct PanelBox: @unchecked Sendable {
    let panel: QLPreviewPanel?
}

private struct ItemBox: @unchecked Sendable {
    let item: QuickLookController.Item?
}

/// An encrypted preview being read before the Quick Look panel can show it (#104). The panel stays
/// hidden until then so the window can ask for the password; for a big file that read takes a
/// while, and the window says so (`QuickLookPreparingCapsule`) rather than seeming to ignore Space.
@Observable
final class QuickLookPreparation {
    struct Request: Equatable {
        let id = UUID()
        /// The first file being read; `count` says how many in all.
        let name: String
        let count: Int
    }

    private(set) var request: Request?
    /// 0 until the engine measures something, then how far the files have got.
    private(set) var progress: Double = 0

    func begin(name: String, count: Int) {
        request = Request(name: name, count: count)
        progress = 0
    }

    func advance(to fraction: Double) {
        guard request != nil, fraction.isFinite else { return }
        progress = min(max(fraction, progress), 1)
    }

    /// Reports the engine's progress through file `index` of `count` as the whole read's.
    func reporter(file index: Int, of count: Int) -> @Sendable (Double) -> Void {
        let id = request?.id
        return { [weak self] fraction in
            Task { @MainActor in
                guard let self, let id, self.request?.id == id else { return }
                self.advance(to: (Double(index) + fraction) / Double(max(count, 1)))
            }
        }
    }

    func end() {
        guard request != nil else { return }
        request = nil
        progress = 0
    }
}
