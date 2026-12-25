import AppKit
import SwiftUI

/// An icon-view tile's picture: the file's real Quick Look thumbnail once it's ready, the type's
/// icon until then (or for good, when there's nothing better). Sample archives keep their art.
struct LiveThumbnail: View {
    let entry: ArchiveEntry
    let model: BrowserModel
    var side: CGFloat = 96

    @State private var image: NSImage?

    var body: some View {
        let archive = model.archive
        Group {
            if archive.source == nil {
                EntryThumbnail(entry: entry, style: .tile)
            } else if let target = archive.dropTarget(at: entry.path) {
                DropTargetIcon(target: target).padding(4)
            } else if ArchivedAppIcon.applies(to: entry) {
                ArchivedAppIconView(entry: entry, model: model).padding(4)
            } else if let image = image ?? model.previews.cachedThumbnail(for: entry, in: archive, side: side) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .shadow(color: .black.opacity(0.12), radius: 1.5, y: 0.5)
                    .transition(.opacity.animation(Motion.current(Motion.preview)))
            } else {
                NativeIcon(type: entry.contentType)
                    .padding(4)
            }
        }
        // Only tiles on screen exist, so only they ask; scrolling away cancels the request.
        .task(id: "\(archive.id)\(entry.id)\(model.previewRevision)") {
            guard archive.source != nil, PreviewService.wantsThumbnail(entry) else { return }
            image = nil
            if let thumbnail = await model.previews.thumbnail(for: entry, in: archive, side: side) {
                image = thumbnail
            }
        }
    }
}

/// The entry's real content — picture, text, table, font, artwork or a video frame — for hover
/// previews, the inspector and the column view's preview column.
struct RichPreviewView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    private var contrastStyle: ContrastStyle { .resolve(contrast) }
    let entry: ArchiveEntry
    let model: BrowserModel
    /// The inspector's way: take the height the content needs, up to `fittedMaxHeight`, instead of
    /// filling a frame the caller sets — a few lines of text stay a few lines tall, a photo keeps its
    /// shape. Hover previews and the column view's preview keep their fixed frames.
    let fitsContent: Bool
    /// Hover cards play audio and video in place (#323); Details shows the still and the length.
    let playsMedia: Bool
    @Environment(\.reducesMotion) private var reduceMotion

    /// What was read, and for which entry.
    @State private var loaded: (id: String, entry: ArchiveEntry, preview: RichPreview)?
    /// The entry whose reading takes longer than `patience`.
    @State private var slow: String?
    /// How tall the last content was, for the placeholder that stands in for the next.
    @State private var lastHeight: CGFloat?

    /// How long the last entry's content stays while the next one's is read. Most files take a few hundredths
    /// of a second; an icon and a spinner in between made Details blink and jump at every click.
    static let patience = Duration.milliseconds(250)
    nonisolated static let fittedMaxHeight: CGFloat = 260
    private static let fittedMinHeight: CGFloat = 44
    nonisolated fileprivate static let fittedPlaceholderHeight: CGFloat = 120

    init(entry: ArchiveEntry, model: BrowserModel, preview: RichPreview? = nil, fitsContent: Bool = false,
         playsMedia: Bool = false) {
        self.entry = entry
        self.model = model
        self.fitsContent = fitsContent
        self.playsMedia = playsMedia
        _loaded = State(initialValue: preview.map { ("\(model.archive.id)\(entry.id)\(model.previewRevision)", entry, $0) })
    }

    var body: some View {
        let archive = model.archive
        let id = "\(archive.id)\(entry.id)\(model.previewRevision)"
        ZStack {
            if archive.source == nil {
                EntryThumbnail(entry: entry, style: .large)
            } else if let shown = shown(id: id) {
                content(shown.preview, of: shown.entry)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { lastHeight = $0 }
                    .allowsHitTesting(shown.entry.id == entry.id)
                    .accessibilityHidden(shown.entry.id != entry.id)
            } else if entry.kind == .other {
                // It may turn out to be text; until then it looks as it will if it isn't.
                EntryThumbnail(entry: entry, style: .large)
            } else {
                VStack(spacing: Space.s) {
                    NativeIcon(type: entry.contentType).frame(width: 64, height: 64)
                    ProgressView().controlSize(.small)
                        .opacity(slow == id ? 1 : 0)
                }
                .previewFrame(fitting: fitsContent, height: lastHeight ?? Self.fittedPlaceholderHeight)
            }
        }
        .task(id: id) {
            guard archive.source != nil, loaded?.id != id else { return }
            let wait = Task {
                try? await Task.sleep(for: Self.patience)
                if !Task.isCancelled { slow = id }
            }
            defer { wait.cancel() }
            let result = await model.previews.richPreview(for: entry, in: archive)
            guard !Task.isCancelled else { return }
            loaded = (id, entry, result)
        }
    }

    /// This entry's content when it's there, otherwise the last entry's for a moment (`patience`): the
    /// name beside it has changed already, and the picture follows.
    private func shown(id: String) -> (entry: ArchiveEntry, preview: RichPreview)? {
        if let loaded, loaded.id == id { return (entry, loaded.preview) }
        if let kept = model.previews.keptPreview(for: entry, in: model.archive) { return (entry, kept) }
        guard slow != id, let loaded else { return nil }
        return (loaded.entry, loaded.preview)
    }

    @ViewBuilder
    private func content(_ preview: RichPreview, of entry: ArchiveEntry) -> some View {
        switch preview {
        case .image(let image), .thumbnail(let image):
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .clipShape(.rect(cornerRadius: Radius.chip))
                .previewFrame(fitting: fitsContent, picture: image.size)
        case .text(let text, let markdown):
            page {
                Group {
                    if markdown {
                        Text(Self.markdown(text))
                            .font(.system(size: 11))
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        // Code and logs keep their lines: long ones run off the edge instead of wrapping.
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(40).enumerated()),
                                    id: \.offset) { _, line in
                                Text(line.isEmpty ? " " : String(line).replacingOccurrences(of: "\t", with: "    "))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .font(.system(size: 10, design: .monospaced))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: fitsContent ? nil : .infinity, alignment: .topLeading)
                .padding(Space.m)
            }
        case .table(let rows):
            page {
                Grid(alignment: .leading, horizontalSpacing: Space.m, verticalSpacing: 3) {
                    ForEach(rows.indices, id: \.self) { index in
                        GridRow {
                            ForEach(rows[index].indices, id: \.self) { column in
                                Text(rows[index][column])
                                    .fontWeight(index == 0 ? .semibold : .regular)
                                    .lineLimit(1)
                            }
                        }
                        if index == 0 { Divider() }
                    }
                }
                .font(.system(size: 10).monospacedDigit())
                .frame(maxWidth: .infinity, maxHeight: fitsContent ? nil : .infinity, alignment: .topLeading)
                .padding(Space.m)
            }
        case .font(let font, let name):
            page {
                VStack(spacing: Space.s) {
                    Text("Aa").font(Font(font))
                    Text(name).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Text("Pack my box with five dozen liquor jugs")
                        .font(Font(CTFontCreateCopyWithAttributes(font, 13, nil, nil)))
                        .lineLimit(1)
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, maxHeight: fitsContent ? nil : .infinity)
            }
        case .audio(let artwork, let title, let artist, let duration, let media):
            VStack(spacing: Space.s) {
                Group {
                    if let artwork {
                        Image(nsImage: artwork).resizable().aspectRatio(contentMode: .fit)
                            .clipShape(.rect(cornerRadius: Radius.chip))
                    } else {
                        Image(systemName: "music.note")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: Radius.chip))
                    }
                }
                .frame(maxHeight: .infinity)
                VStack(spacing: 1) {
                    Text(title ?? entry.name).font(.callout.weight(.medium)).lineLimit(1)
                    Text([artist, duration.map(Self.clock)].compactMap(\.self).joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                // Under the words, the system's own control bar: nothing plays until Play.
                if playsMedia, let media {
                    HoverMediaPlayer(url: media, kind: .audio, startsPlaying: false)
                        .frame(height: 30)
                        // AVKit draws its bar as a full-height capsule inset 5.5 pt from each
                        // side, over a black backing. Widen the player by that inset and keep
                        // only the capsule, so the bar lines up with the artwork's edges.
                        .padding(.horizontal, -5.5)
                        .clipShape(.capsule)
                        .id(media)
                }
            }
            .frame(height: fitsContent ? 180 : nil)
        case .video(let frame, _, let media?) where playsMedia:
            // Muted and looping from the first frame; Reduce Motion leaves it on Play (#323).
            HoverMediaPlayer(url: media, kind: .video, startsPlaying: !reduceMotion, poster: frame)
                // The clip's own shape, as its still had: no black bars around a wide clip.
                .aspectRatio(frame.map { $0.size.width / max($0.size.height, 1) } ?? 4 / 3, contentMode: .fit)
                .clipShape(.rect(cornerRadius: Radius.chip))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(media)
        case .video(let frame, let duration, _):
            ZStack(alignment: .bottomTrailing) {
                if let frame {
                    Image(nsImage: frame).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(.rect(cornerRadius: Radius.chip))
                } else {
                    NativeIcon(type: entry.contentType).frame(width: 72, height: 72)
                }
                if let duration {
                    Label(Self.clock(duration), systemImage: "play.fill")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(DisplayPreferences.reducesTransparency(reduceTransparency) ? 1 : 0.55), in: .capsule)
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            .previewFrame(fitting: fitsContent, picture: frame?.size ?? .zero)
        case .unavailable where entry.kind == .other:
            EntryThumbnail(entry: entry, style: .large)
        case .unavailable(let reason):
            let isLocked = reason == String(localized: "Locked — needs the archive’s password")
            VStack(spacing: Space.s) {
                NativeIcon(type: entry.contentType).frame(width: 72, height: 72)
                    .overlay(alignment: .bottomTrailing) {
                        // The same lock as the title bar and Archive Info, in the accent while
                        // locked, so they read as one thing.
                        if isLocked {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.accentText)
                                .frame(width: 22, height: 22)
                                .background(DisplayPreferences.reducesTransparency(reduceTransparency)
                                            ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.regularMaterial),
                                            in: .circle)
                                .overlay { Circle().strokeBorder(.primary.opacity(contrastStyle.faintBorderOpacity)) }
                                .offset(x: 4, y: 4)
                                .accessibilityHidden(true)
                        }
                    }
                if !reason.isEmpty {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if isLocked {
                    // A spinner in place while this file's password is checked; clicking it then
                    // cancels, as the title bar's lock and Archive Info's line do (#104). Both titles
                    // and the glyph stay in the layout (hidden), so the button keeps one size.
                    let title = model.isUnlocking ? String(localized: "Unlocking…") : String(localized: "Enter Password…")
                    Button {
                        if model.isUnlocking { model.cancelUnlocking() } else { model.unlockArchive(for: entry) }
                    } label: {
                        Label {
                            ZStack {
                                Text("Enter Password…").hidden()
                                Text("Unlocking…").hidden()
                                Text(title)
                            }
                        } icon: {
                            ZStack {
                                Image(systemName: "lock.fill").hidden()
                                if model.isUnlocking {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "lock.fill")
                                }
                            }
                        }
                    }
                    .accessibilityLabel(title)
                    .accessibilityHint(model.isUnlocking ? String(localized: "Cancel Unlocking") : "")
                    .help(model.isUnlocking ? String(localized: "Unlocking — click to cancel")
                          : String(localized: "Enter the archive’s password to preview or extract files"))
                    .padding(.top, Space.xs)
                }
            }
            .padding(.vertical, fitsContent ? Space.m : 0)
            .previewFrame(fitting: fitsContent)
        }
    }

    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        let paper = Color(nsColor: .textBackgroundColor)
        return PageCard(height: fitsContent ? Self.fittedMinHeight...Self.fittedMaxHeight : nil) {
            content()
                .foregroundStyle(.primary)
            // Where the page runs on past the card, the words fade out rather than being cut in half.
            LinearGradient(stops: [.init(color: paper.opacity(0), location: 0), .init(color: paper, location: 0.85)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        }
        .background(paper)
        .clipShape(.rect(cornerRadius: Radius.chip))
        .overlay { RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(.primary.opacity(contrastStyle.borderOpacity)) }
    }

    /// Enough Markdown for a glance: headings, bullets and inline styles, line by line.
    static func markdown(_ text: String) -> AttributedString {
        var result = AttributedString()
        for (index, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(60).enumerated() {
            if index > 0 { result += AttributedString("\n") }
            var body = String(line)
            var heading = 0
            while body.hasPrefix("#") { body.removeFirst(); heading += 1 }
            if heading > 0 { body = body.trimmingCharacters(in: .whitespaces) }
            if body.hasPrefix("- ") || body.hasPrefix("* ") { body = "•  " + body.dropFirst(2) }
            var piece = (try? AttributedString(markdown: body, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(body)
            if heading > 0 { piece.font = .system(size: heading == 1 ? 15 : 13, weight: .semibold) }
            result += piece
        }
        return result
    }

    static func clock(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

private extension View {
    /// A preview's frame: all the room it's offered, or — fitting its content — the full width at
    /// `height` (its own height when nil).
    @ViewBuilder
    func previewFrame(fitting: Bool, height: CGFloat? = nil) -> some View {
        if fitting {
            frame(maxWidth: .infinity).frame(height: height)
        } else {
            frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The same for a picture: fitting, it's as tall as its shape asks for at the width on offer.
    @ViewBuilder
    func previewFrame(fitting: Bool, picture: CGSize) -> some View {
        if fitting {
            PictureCard(picture: picture) { self }
        } else {
            frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A page and the fade over its last lines. The card is as tall as the page, within `height`; without
/// one it takes the space it's offered. It's all worked out in one pass: measuring the page first and
/// setting the card's height afterwards drew every page for one frame in the height of the page before.
nonisolated private struct PageCard: Layout {
    let height: ClosedRange<CGFloat>?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let offered = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 240, height: 120))
        guard let height else { return offered }
        let page = subviews[0].sizeThatFits(ProposedViewSize(width: offered.width, height: nil))
        return CGSize(width: offered.width, height: min(max(page.height, height.lowerBound), height.upperBound))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // Long text hangs below the card, which clips it, and never stretches it.
        let page = ProposedViewSize(width: bounds.width, height: height == nil ? bounds.height : nil)
        let runsOn = height == nil || subviews[0].sizeThatFits(page).height > bounds.height
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: page)
        let fade = runsOn ? bounds.height * 0.2 : 0
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.maxY - fade), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: fade))
    }
}

/// A picture as wide as the space on offer and as tall as its shape then asks for, between a sliver and
/// `fittedMaxHeight`.
nonisolated private struct PictureCard: Layout {
    let picture: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 240, height: 120)).width
        guard width.isFinite, picture.width > 0, picture.height > 0 else {
            return CGSize(width: width, height: RichPreviewView.fittedPlaceholderHeight)
        }
        return CGSize(width: width, height: min(max(width * picture.height / picture.width, 80), RichPreviewView.fittedMaxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews {
            view.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(bounds.size))
        }
    }
}

/// A list or column row's icon: the real thumbnail when one is already made, otherwise the
/// type's icon. (Sample archives keep their art.)
struct RowIcon: View {
    let entry: ArchiveEntry
    let model: BrowserModel

    var body: some View {
        let archive = model.archive
        if archive.source == nil {
            EntryThumbnail(entry: entry, style: .row)
        } else if let target = archive.dropTarget(at: entry.path) {
            DropTargetIcon(target: target)
        } else if ArchivedAppIcon.applies(to: entry) {
            ArchivedAppIconView(entry: entry, model: model)
        } else if Self.showsThumbnail(entry), let image = model.previews.cachedThumbnail(for: entry, in: archive, side: 96) {
            // A page is white on the white list; the shadow follows its edge (or a picture's
            // outline) so it never fades into the row.
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .clipShape(.rect(cornerRadius: 2))
                .shadow(color: .black.opacity(0.3), radius: 0.5, y: 0.25)
                .padding(1)
        } else {
            NativeIcon(type: entry.contentType)
        }
    }

    /// As the sample's rows: text, data and fonts keep their type's icon, since a page of text
    /// 18 pt tall reads as a blank page. A tile has the room for theirs.
    static func showsThumbnail(_ entry: ArchiveEntry) -> Bool {
        switch entry.kind {
        case .text, .data, .font: false
        default: true
        }
    }
}

/// A disk image's "drag here" shortcut, drawn as the folder it points at (Applications), as Finder
/// draws it in the image's window.
struct DropTargetIcon: View {
    let target: DiskImageLayout.DropTarget

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: target.folder))
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
    }
}
