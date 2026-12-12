import AppKit
import SwiftUI

/// What runs for Finder with no window of Stow's (#419): Extract Here, a quick extraction, Quick
/// Compress.
struct BackgroundJob: Identifiable, Equatable {
    enum Kind { case extract, compress }

    let id: UUID
    var kind: Kind
    /// The archive being read or made.
    var name: String
    /// Nil while nothing can be measured: the track sweeps instead of claiming a number.
    var fraction: Double?
    /// Which archive of the request this is, when there are several.
    var position: Int?
    var count: Int?
}

/// The opening card's sibling on the desktop: badge, name, what's happening, and a track that fills.
/// One row per job, in the batch panel's width.
struct BackgroundProgressView: View {
    let jobs: [BackgroundJob]
    let stop: (BackgroundJob.ID) -> Void

    static let width: CGFloat = 320
    /// Room around the glass for the shadow the view draws itself, as the Tray does.
    static let shadowMargin: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(jobs) { job in BackgroundJobRow(job: job) { stop(job.id) } }
        }
        .padding(Space.m + 2)
        .frame(width: Self.width)
        .accessibleGlass(in: .rect(cornerRadius: Radius.panel))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .padding(Self.shadowMargin)
        .fixedSize()
    }
}

private struct BackgroundJobRow: View {
    let job: BackgroundJob
    let stop: () -> Void

    var body: some View {
        HStack(spacing: Space.m) {
            FormatBadge(format: ArchiveFormat.infer(fromName: job.name) ?? .other, height: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: job.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressTrack(fraction: job.fraction)
                HStack(spacing: Space.s) {
                    Text(detail)
                    Spacer(minLength: Space.s)
                    if let fraction = job.fraction {
                        Text(fraction, format: .percent.precision(.fractionLength(0))).liveNumber()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Button("Stop", systemImage: "xmark", action: stop)
                .accessibilityLabel(String(localized: "Stop"))
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Stop and clean up unfinished files")
        }
    }

    private var detail: String {
        switch job.kind {
        case .extract:
            if let position = job.position, let count = job.count, count > 1 {
                String(localized: "Extracting \(position) of \(count)")
            } else {
                String(localized: "Extracting…")
            }
        case .compress: String(localized: "Compressing…")
        }
    }
}

/// The opening card's track, filled as far as the job has got; the sweep while that isn't known.
struct ProgressTrack: View {
    let fraction: Double?
    @Environment(\.reducesMotion) private var reduceMotion

    var body: some View {
        if let fraction {
            Capsule()
                .fill(.primary.opacity(0.16))
                .frame(height: 4)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(.tint)
                            .frame(width: max(4, proxy.size.width * min(1, max(0, fraction))))
                    }
                }
                .animation(reduceMotion ? nil : .linear(duration: 0.2), value: fraction)
        } else {
            OpeningSweep()
        }
    }
}

/// Never key, never main, and never brings Stow forward: Finder stays the active app (#413, #417).
final class BackgroundProgressPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(content: some View) {
        super.init(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .floating
        collectionBehavior = TrayController.panelBehavior
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        animationBehavior = .none
        contentView = NSHostingView(rootView: content)
    }

    /// The trailing bottom corner of the screen the pointer is on, clear of the Dock.
    func place(on screen: NSScreen) { place(in: screen.visibleFrame) }

    func place(in visible: CGRect) {
        guard let size = contentView?.fittingSize else { return }
        let margin = BackgroundProgressView.shadowMargin - Space.l
        setFrame(CGRect(x: visible.maxX - size.width + margin, y: visible.minY - margin,
                        width: size.width, height: size.height), display: true)
    }
}
