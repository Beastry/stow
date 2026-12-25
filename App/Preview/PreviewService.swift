import AppKit
import AVFoundation
import CoreText
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// What a hover or inspector preview shows, read from the entry's real bytes.
enum RichPreview: @unchecked Sendable {
    case image(NSImage)
    case text(String, markdown: Bool)
    case table([[String]])
    case font(CTFont, name: String)
    /// `media`: the extracted file, when AVFoundation can play it (#323); hover cards play it.
    case audio(artwork: NSImage?, title: String?, artist: String?, duration: Double?, media: URL? = nil)
    case video(frame: NSImage?, duration: Double?, media: URL? = nil)
    case thumbnail(NSImage)
    case unavailable(String)

    /// The file a player needs, for audio and video.
    var media: URL? {
        switch self {
        case .audio(_, _, _, _, let media), .video(_, _, let media): media
        default: nil
        }
    }

    /// About how much memory it holds.
    var bytes: Int {
        func size(_ image: NSImage?) -> Int {
            (image?.representations ?? []).reduce(0) { $0 + $1.pixelsWide * $1.pixelsHigh * 4 }
        }
        return switch self {
        case .image(let image), .thumbnail(let image): size(image)
        case .audio(let artwork, _, _, _, _): size(artwork)
        case .video(let frame, _, _): size(frame)
        case .text(let text, _): text.utf8.count
        case .table, .font, .unavailable: 4_096
        }
    }
}

private final class KeptPreview {
    let preview: RichPreview
    init(_ preview: RichPreview) { self.preview = preview }
}

/// Thumbnails and previews of a window's archive. Files come from its `PreviewCache`; nothing is
/// extracted until a view on screen asks, and requests arriving together share one engine trip.
final class PreviewService {
    /// Larger files only preview on request (Space, Open): thumbnails shouldn't fill the disk.
    static let thumbnailLimit: Int64 = 48 << 20
    static let hoverLimit: Int64 = 160 << 20
    /// The biggest archive read for a file it gives no size for.
    static let unmeasuredLimit = 16 << 20

    let cache: PreviewCache
    /// The password that opened the archive, if it needed one. Set by the browser.
    var password: (Archive) -> String? = { _ in nil }
    var originalFile: (ArchiveEntry, Archive) -> (ArchiveEntry, Archive)? = { _, _ in nil }
    var stagedSource: (ArchiveEntry, Archive) -> URL? = { _, _ in nil }

    private let thumbnails = NSCache<NSString, NSImage>()
    /// The last few files looked at, so going back to one shows it at once instead of reading it again.
    private let previews = NSCache<NSString, KeptPreview>()
    private var failed = Set<String>()
    private var batch: [ArchiveEntry] = []
    private var batchTask: Task<[String: URL], Never>?
    private var batchArchive: Archive.ID?
    private let appIcons = NSCache<NSString, NSImage>()
    private var appIconFailures = Set<String>()
    private var appIconBatch: [ArchiveEntry] = []
    private var appIconBatchTask: Task<[String: NSImage], Never>?
    private var appIconBatchArchive: Archive.ID?

    func releaseCachedImages() {
        thumbnails.removeAllObjects()
        previews.removeAllObjects()
        appIcons.removeAllObjects()
    }

    func passwordDidChange() {
        failed.removeAll()
        appIconFailures.removeAll()
        batchTask?.cancel()
        batchTask = nil
        batch = []
        batchArchive = nil
    }

    init(cache: PreviewCache = PreviewCache()) {
        self.cache = cache
        thumbnails.countLimit = 2_000
        previews.countLimit = 24
        previews.totalCostLimit = 24 << 20
    }

    /// Whether a tile should try for a real thumbnail rather than the type's icon.
    static func wantsThumbnail(_ entry: ArchiveEntry) -> Bool {
        guard !entry.isFolder, entry.size > 0, entry.size <= thumbnailLimit else { return false }
        switch entry.kind {
        case .image, .vector, .document, .video, .audio, .font, .text, .data: return true
        default: return false
        }
    }

    // MARK: - Thumbnails

    func cachedThumbnail(for entry: ArchiveEntry, in archive: Archive, side: CGFloat) -> NSImage? {
        thumbnailKey(entry, archive, side).flatMap { thumbnails.object(forKey: $0 as NSString) }
    }

    /// A Quick Look thumbnail at `side` points, or nil if the file has none. Call from a view's
    /// task: a cancelled request (scrolled away) stops before anything is extracted.
    func thumbnail(for entry: ArchiveEntry, in archive: Archive, side: CGFloat) async -> NSImage? {
        // A search result inside an inner archive (#21) isn't in `archive` to extract.
        guard archive.source != nil, Self.wantsThumbnail(entry), archive.entry(at: entry.path) != nil,
              let key = thumbnailKey(entry, archive, side) else { return nil }
        if let image = thumbnails.object(forKey: key as NSString) { return image }
        guard !failed.contains(key) else { return nil }
        // Let a fast scroll pass by before extracting anything.
        try? await Task.sleep(for: .milliseconds(60))
        guard !Task.isCancelled else { return nil }

        let url: URL?
        if let staged = stagedSource(entry, archive) {
            url = staged
        } else if let (original, base) = originalFile(entry, archive) {
            url = try? await cache.file(for: original, in: base, password: password(archive))
        } else if let hit = cache.cachedFile(for: entry, in: archive) {
            url = hit
        } else {
            url = await batchedFile(for: entry, in: archive)
        }
        guard let url, !Task.isCancelled else { return nil }
        let image = await Self.quickLookThumbnail(of: Self.quickLookFile(for: url), side: side)
        guard !Task.isCancelled else { return nil }
        if let image {
            thumbnails.setObject(image, forKey: key as NSString)
        } else {
            failed.insert(key)
        }
        return image
    }

    private func thumbnailKey(_ entry: ArchiveEntry, _ archive: Archive, _ side: CGFloat) -> String? {
        cache.key(for: entry, in: archive).map { "\($0)\n\(Int(side))" }
    }

    /// Requests from tiles appearing in the same moment ride in one extraction.
    private func batchedFile(for entry: ArchiveEntry, in archive: Archive) async -> URL? {
        if batchTask == nil || batchArchive != archive.id {
            batch = []
            batchArchive = archive.id
            let password = password(archive)
            batchTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, let self else { return [:] }
                let entries = batch
                batch = []
                batchTask = nil
                return (try? await cache.files(for: entries, in: archive, password: password)) ?? [:]
            }
        }
        batch.append(entry)
        return await batchTask?.value[entry.path]
    }

    @concurrent
    static func quickLookThumbnail(of url: URL, side: CGFloat, scale: CGFloat = 2) async -> NSImage? {
        let load = await ThumbnailLoad(url: url, side: side, scale: scale)
        return await load.image()
    }

    // MARK: - App icons

    func cachedAppIcon(for entry: ArchiveEntry, in archive: Archive) -> NSImage? {
        guard ArchivedAppIcon.applies(to: entry) else { return nil }
        return cache.key(for: entry, in: archive).flatMap { appIcons.object(forKey: $0 as NSString) }
    }

    /// The app's own icon, read out of the archive (`ArchivedAppIcon`), or nil when it names none
    /// Stow can read. Apps appearing together are read in one request.
    func appIcon(for entry: ArchiveEntry, in archive: Archive) async -> NSImage? {
        guard archive.source != nil, ArchivedAppIcon.applies(to: entry), archive.entry(at: entry.path) != nil,
              let key = cache.key(for: entry, in: archive) else { return nil }
        if let image = appIcons.object(forKey: key as NSString) { return image }
        guard !appIconFailures.contains(key) else { return nil }
        if appIconBatchTask == nil || appIconBatchArchive != archive.id {
            appIconBatch = []
            appIconBatchArchive = archive.id
            let password = password(archive)
            appIconBatchTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(25))
                guard let self else { return [:] }
                let apps = appIconBatch.map(\.path)
                appIconBatch = []
                appIconBatchTask = nil
                return await ArchivedAppIcon.load(apps, in: archive, password: password)
            }
        }
        if !appIconBatch.contains(where: { $0.path == entry.path }) { appIconBatch.append(entry) }
        guard let icons = await appIconBatchTask?.value else { return nil }
        if let image = icons[entry.path] {
            appIcons.setObject(image, forKey: key as NSString)
            return image
        }
        appIconFailures.insert(key)
        return nil
    }

    /// Icons read elsewhere (a disk image's window) for the views that show the same apps.
    func remember(appIcons icons: [String: NSImage], in archive: Archive) {
        for (path, image) in icons {
            guard let entry = archive.entry(at: path), let key = cache.key(for: entry, in: archive) else { continue }
            appIcons.setObject(image, forKey: key as NSString)
        }
    }

    // MARK: - Files on request

    /// The entry on disk, extracting it if needed (Space, Open, nested archives).
    func file(for entry: ArchiveEntry, in archive: Archive,
              using passwordOverride: String? = nil,
              onProgress: (@Sendable (Double) -> Void)? = nil) async throws(EngineError) -> URL {
        if let url = stagedSource(entry, archive) { return url }
        if let (original, base) = originalFile(entry, archive) {
            return try await cache.file(for: original, in: base, password: passwordOverride ?? password(archive), onProgress: onProgress)
        }
        return try await cache.file(for: entry, in: archive, password: passwordOverride ?? password(archive), onProgress: onProgress)
    }

    // MARK: - Rich previews

    /// Read before and still in memory: shown in the same frame, with nothing in between.
    func keptPreview(for entry: ArchiveEntry, in archive: Archive) -> RichPreview? {
        guard let key = cache.key(for: entry, in: archive).map({ $0 as NSString }),
              let kept = previews.object(forKey: key)?.preview else { return nil }
        // A player's file may have made room for others since.
        if let media = kept.media, !FileManager.default.fileExists(atPath: media.path) {
            previews.removeObject(forKey: key)
            return nil
        }
        return kept
    }

    func richPreview(for entry: ArchiveEntry, in archive: Archive) async -> RichPreview {
        if let kept = keptPreview(for: entry, in: archive) { return kept }
        let preview = await readPreview(for: entry, in: archive)
        // What couldn't be shown is asked for again: a password may have opened it since.
        if case .unavailable = preview { return preview }
        if let key = cache.key(for: entry, in: archive) {
            previews.setObject(KeptPreview(preview), forKey: key as NSString, cost: preview.bytes)
        }
        return preview
    }

    private func readPreview(for entry: ArchiveEntry, in archive: Archive) async -> RichPreview {
        guard archive.source != nil else { return .unavailable(String(localized: "Sample content")) }
        guard archive.entry(at: entry.path) != nil else {
            return .unavailable(String(localized: "Inside another archive — open it to preview"))
        }
        guard entry.size <= Self.hoverLimit else { return .unavailable(String(localized: "Too large to preview here — press Space")) }
        // bzip2 and a few others don't say how big what's inside is. One that small is quick to read.
        let isUnmeasured = entry.size == 0 && entry.packedSize == nil
            && archive.source.flatMap { Self.fileSize($0.url) }.map { $0 <= Self.unmeasuredLimit } == true
        guard entry.size > 0 || isUnmeasured else { return .unavailable(String(localized: "Empty file")) }
        let url: URL
        do {
            url = try await file(for: entry, in: archive)
        } catch {
            return .unavailable(error.failure == .passwordRequired || error.failure == .wrongPassword
                                ? String(localized: "Locked — needs the archive’s password") : error.message)
        }
        guard !Task.isCancelled else { return .unavailable("") }
        if isUnmeasured, Self.fileSize(url) == 0 {
            return .unavailable(String(localized: "Empty file"))
        }
        return await Self.read(url, kind: entry.kind)
    }

    nonisolated private static func fileSize(_ url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    @concurrent
    static func read(_ url: URL, kind: EntryKind) async -> RichPreview {
        let ext = url.pathExtension.lowercased()
        switch kind {
        case .image:
            if let image = downsampled(url, maxPixels: 900) { return .image(image) }
        case .text where ext != "rtf", .data where ext != "plist", .other:
            if ext == "csv" || ext == "tsv", let rows = table(url, tabs: ext == "tsv") { return .table(rows) }
            if let text = textPrefix(url) { return .text(text, markdown: ext == "md" || ext == "markdown") }
        case .font:
            if let font = font(url) { return font }
        case .audio:
            return await audio(url)
        case .video:
            return await video(url)
        default:
            break
        }
        if let image = await quickLookThumbnail(of: url, side: 420) { return .thumbnail(image) }
        return .unavailable(String(localized: "No preview for this kind of file"))
    }

    nonisolated private static func downsampled(_ url: URL, maxPixels: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: CGSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2))
    }

    // MARK: - Files for Quick Look

    /// What Quick Look is handed for a file. It goes by the name, so ".gitignore" and "Cargo.lock" came up
    /// as a blank icon and "index.ts" as a broken video. When what's inside is text, it gets a copy whose
    /// name says so (on APFS that takes no space); the panel's title stays the file's own name.
    nonisolated static func quickLookFile(for url: URL) -> URL {
        let name = url.lastPathComponent
        guard hidesItsText(name), textPrefix(url) != nil else { return url }
        // Beside a file read for a preview, so both are removed together. Somebody's own file isn't touched.
        let folder = PreviewCache.owns(url)
            ? url.deletingLastPathComponent().appending(path: ".stow-as-text", directoryHint: .isDirectory)
            : PreviewCache.placeholders.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let copy = folder.appending(path: name + ".txt")
        if FileManager.default.fileExists(atPath: copy.path) { return copy }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url.resolvingSymlinksInPath(), to: copy)
        } catch {
            return url
        }
        return copy
    }

    /// Whether macOS can't tell from the name alone that a file is text.
    nonisolated static func hidesItsText(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic else { return true }
        return EntryKind.infer(fromName: name) == .text && !type.conforms(to: .text)
    }

    /// The first few kilobytes, as text — enough to fill a preview card.
    nonisolated static func textPrefix(_ url: URL, bytes: Int = 12_000) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: bytes), !data.isEmpty else { return nil }
        if data.prefix(2) == Data([0xFF, 0xFE]) || data.prefix(2) == Data([0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        // Bytes 0–8 almost never appear in text: this is binary.
        if data.prefix(1024).contains(where: { $0 < 9 }) { return nil }
        // A cut in the middle of a UTF-8 sequence: drop the partial character.
        for trim in 0...3 {
            if let text = String(data: data.dropLast(trim), encoding: .utf8) { return text }
        }
        return legacyText(data) ?? String(data: data, encoding: .windowsCP1252)
    }

    /// Text from before UTF-8, read the way legacy names in a ZIP are: in the encoding that makes the
    /// most sense of its lines.
    nonisolated private static func legacyText(_ data: Data) -> String? {
        // The last line may be cut in the middle of a character.
        let lines = data.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D })
        let telling = (lines.count > 1 ? lines.dropLast() : lines[...]).lazy
            .filter { $0.contains { $0 >= 0x80 } }.prefix(40).map { Data($0.filter { $0 >= 0x20 }) }
        guard let encoding = NameEncoding.bestGuess(for: Array(telling)) else { return nil }
        for trim in 0...3 {
            if let text = encoding.decode(data.dropLast(trim)) { return text }
        }
        return nil
    }

    nonisolated static func table(_ url: URL, tabs: Bool) -> [[String]]? {
        guard let text = textPrefix(url, bytes: 8_000) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).prefix(14)
        let separator: Character = tabs ? "\t" : (lines.first?.filter { $0 == ";" }.count ?? 0) > (lines.first?.filter { $0 == "," }.count ?? 0) ? ";" : ","
        let rows = lines.map { line -> [String] in
            var cells: [String] = [], cell = "", quoted = false
            for character in line {
                if character == "\"" { quoted.toggle() } else if character == separator, !quoted {
                    cells.append(cell); cell = ""
                } else { cell.append(character) }
            }
            cells.append(cell)
            return Array(cells.prefix(6)).map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return rows.isEmpty ? nil : rows
    }

    nonisolated private static func font(_ url: URL) -> RichPreview? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let descriptor = descriptors.first else { return nil }
        let font = CTFontCreateWithFontDescriptor(descriptor, 48, nil)
        return .font(font, name: CTFontCopyFullName(font) as String)
    }

    nonisolated private static func audio(_ url: URL) async -> RichPreview {
        let asset = AVURLAsset(url: url)
        let metadata = (try? await asset.load(.commonMetadata)) ?? []
        var artwork: NSImage?
        if let item = metadata.first(where: { $0.commonKey == .commonKeyArtwork }),
           let data = try? await item.load(.dataValue) {
            artwork = NSImage(data: data)
        }
        let duration = try? await asset.load(.duration).seconds
        let playable = (try? await asset.load(.isPlayable)) == true
        return .audio(artwork: artwork, title: await metadataString(.commonKeyTitle, in: metadata),
                      artist: await metadataString(.commonKeyArtist, in: metadata),
                      duration: duration.flatMap { $0.isFinite ? $0 : nil }, media: playable ? url : nil)
    }

    nonisolated private static func metadataString(_ key: AVMetadataKey, in metadata: [AVMetadataItem]) async -> String? {
        guard let item = metadata.first(where: { $0.commonKey == key }) else { return nil }
        return try? await item.load(.stringValue)
    }

    nonisolated private static func video(_ url: URL) async -> RichPreview {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration))?.seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 900, height: 900)
        let time = CMTime(seconds: min(1, (duration ?? 0) / 3), preferredTimescale: 600)
        var frame: NSImage?
        if let image = try? await generator.image(at: time).image {
            frame = NSImage(cgImage: image, size: CGSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2))
        }
        if frame == nil, let thumbnail = await quickLookThumbnail(of: url, side: 420) { frame = thumbnail }
        var playable = (try? await asset.load(.isPlayable)) == true
        if playable { playable = !((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty }
        return .video(frame: frame, duration: duration.flatMap { $0.isFinite ? $0 : nil }, media: playable ? url : nil)
    }
}

/// Quick Look callbacks can stall or arrive after cancellation. Finish the view's wait exactly
/// once, even if the system generator never calls back, and stop work when a view disappears.
final class ThumbnailLoad {
    private let generate: (@escaping @Sendable (NSImage?) -> Void) -> Void
    private let cancelGeneration: () -> Void
    private var continuation: CheckedContinuation<NSImage?, Never>?
    private var deadline: Task<Void, Never>?

    init(generate: @escaping (@escaping @Sendable (NSImage?) -> Void) -> Void,
         cancel: @escaping () -> Void) {
        self.generate = generate
        cancelGeneration = cancel
    }

    convenience init(url: URL, side: CGFloat, scale: CGFloat) {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                                   scale: scale, representationTypes: .thumbnail)
        let generator = QLThumbnailGenerator.shared
        self.init(generate: { completion in
            generator.generateBestRepresentation(for: request) { representation, _ in
                completion(representation?.nsImage)
            }
        }, cancel: { generator.cancel(request) })
    }

    func image(timeout: Duration = .seconds(10)) async -> NSImage? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                guard !Task.isCancelled else { finish(nil); return }
                generate { [weak self] image in
                    Task { @MainActor in self?.finish(image) }
                }
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.cancel()
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    private func cancel() {
        guard continuation != nil else { return }
        cancelGeneration()
        finish(nil)
    }

    private func finish(_ image: NSImage?) {
        deadline?.cancel()
        deadline = nil
        let waiting = continuation
        continuation = nil
        waiting?.resume(returning: image)
    }
}
