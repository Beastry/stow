import AppKit
import SwiftUI

/// The opening card's sibling on the desktop: badge, name, what's happening, and a track that fills.
/// One row per job, in the batch panel's width.
struct BackgroundProgressView: View {
    let jobs: [BackgroundJob]
    /// Jobs past the last row.
    var more = 0
    let stop: (BackgroundJob.ID) -> Void

    static let visibleRows = 4
    static let width: CGFloat = 320
    /// Room around the glass for the shadow the view draws itself, as the Tray does.
    static let shadowMargin: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(jobs) { job in
                BackgroundJobRow(job: job) { stop(job.id) }.transition(.opacity)
            }
            if more > 0 {
                Text("and \(more) more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
                    .help(job.name)
                // The words beside it say the same.
                ProgressTrack(fraction: job.fraction).accessibilityHidden(true)
                HStack(spacing: Space.s) {
                    Text(detail)
                    Spacer(minLength: Space.s)
                    if let fraction = job.fraction {
                        // Rounded down: 100% is when it's done, and then the row is gone.
                        Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down)).liveNumber()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Button("Stop", systemImage: "xmark", action: stop)
                .accessibilityLabel(stopLabel)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Stop and clean up unfinished files")
                .disabled(job.isStopping)
        }
    }

    private var detail: String {
        if job.isStopping { return String(localized: "Stopping…") }
        return switch job.kind {
        case .extract where job.count > 1: String(localized: "Extracting \(job.position) of \(job.count)")
        case .extract: String(localized: "Extracting…")
        case .compress: String(localized: "Compressing…")
        }
    }

    private var stopLabel: String {
        switch job.kind {
        case .extract: String(localized: "Stop extracting “\(job.name)”")
        case .compress: String(localized: "Stop compressing “\(job.name)”")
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

// MARK: - On screen

/// Puts `BackgroundJobs` on the Dock icon and in the panel. Nothing here may activate Stow or take
/// the keyboard: Finder is the app in front, and stays so (#413, #417).
@Observable
final class BackgroundProgressPresenter {
    /// What the panel draws. It follows the jobs a moment later than they change, so that the window
    /// has made room before a row comes in and keeps it until a row has gone.
    private(set) var rows: [BackgroundJob] = []
    private(set) var more = 0

    @ObservationIgnored private let jobs: BackgroundJobs
    @ObservationIgnored private(set) var panel: BackgroundProgressPanel?
    /// Where the panel is: the screen someone was pointing at when it came up.
    @ObservationIgnored private var corner = CGRect.zero
    @ObservationIgnored private var presenting: Task<Void, Never>?

    init(jobs: BackgroundJobs) {
        self.jobs = jobs
    }

    func stop(_ id: BackgroundJob.ID) { jobs.stop(id) }

    func update() {
        let badge = Self.badge(for: jobs.jobs)
        if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }
        let shown = jobs.shown
        let next = Array(shown.prefix(BackgroundProgressView.visibleRows))
        let left = rows.filter { row in shown.contains { $0.id == row.id } }
        if jobs.isAsking, next.isEmpty || left.count < rows.count {
            // The question can hold the main thread until it's answered: no time to fade.
            presenting?.cancel()
            rows = left
            if left.isEmpty {
                more = 0
                panel?.orderOut(nil)
            } else {
                panel?.place(in: corner, size: size(of: left.count))
            }
        }
        if next.map(\.id) == rows.map(\.id), shown.count - next.count == more {
            if rows != next { rows = next }
            return
        }
        presenting?.cancel()
        presenting = Task { await present(next.count) }
    }

    private func present(_ count: Int) async {
        if count > 0 {
            if rows.isEmpty { corner = Self.pointerScreen?.visibleFrame ?? corner }
            let panel = panel ?? BackgroundProgressPanel(content: BackgroundProgressPanelView(presenter: self))
            self.panel = panel
            // Room for what's coming and what's going; the empty part is clear.
            panel.place(in: corner, size: size(of: max(count, rows.count)))
            panel.orderFrontRegardless()
            // The new size has to be drawn before the row moves into it.
            guard (try? await Task.sleep(for: .milliseconds(20))) != nil else { return }
        }
        let shown = jobs.shown
        let comesIn = shown.count > rows.count + more
        // Coming and going is a fade under Reduce Motion; the other rows making room isn't.
        let moves = !rows.isEmpty && !shown.isEmpty
        withAnimation(moves && DisplayPreferences.reducesMotionNow ? nil : Motion.current(comesIn ? Motion.status : Motion.exit)) {
            rows = Array(shown.prefix(BackgroundProgressView.visibleRows))
            more = shown.count - rows.count
        }
        guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
        if rows.isEmpty {
            panel?.orderOut(nil)
        } else {
            panel?.place(in: corner, size: size(of: rows.count))
        }
    }

    /// Every row is as tall as the next, so any names measure it.
    private func size(of count: Int) -> CGSize {
        let jobs = (0..<count).map { _ in BackgroundJob(id: UUID(), kind: .extract, name: "Archive.zip") }
        let more = max(more, self.jobs.shown.count - count)
        return NSHostingView(rootView: BackgroundProgressView(jobs: jobs, more: more, stop: { _ in })).fittingSize
    }

    private static var pointerScreen: NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
    }

    /// The Dock icon's number, over everything that's running. Nil with nothing running.
    static func badge(for jobs: [BackgroundJob]) -> String? {
        let working = jobs.filter(\.isWorking)
        guard !working.isEmpty else { return nil }
        return "\(Int(working.map(\.progress).reduce(0, +) / Double(working.count) * 100))%"
    }
}

/// The rows at the bottom of the panel's window, which is sometimes taller than they are.
private struct BackgroundProgressPanelView: View {
    let presenter: BackgroundProgressPresenter
    @Environment(\.reducesMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if !presenter.rows.isEmpty {
                BackgroundProgressView(jobs: presenter.rows, more: presenter.more, stop: presenter.stop)
                    .transition(.rise(reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}

/// Never key, never main, and never brings Stow forward.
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
        // Hidden with ⌘H, Stow still extracts what Finder asks for.
        canHide = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        // Inside a plain view: as a window's own content view, a hosting view sizes that window too,
        // even with no sizing options. Against `place` that ended in a layout loop, and a crash.
        let host = FirstClickHostingView(rootView: content)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        let container = NSView(frame: host.frame)
        container.addSubview(host)
        contentView = container
    }

    /// Whether it's the only one on screen, not counting the menu-bar icon's own window.
    static func isAlone(among windows: [NSWindow]) -> Bool {
        let visible = windows.filter { $0.isVisible && [.normal, .floating].contains($0.level) }
        return !visible.isEmpty && visible.allSatisfy { $0 is BackgroundProgressPanel }
    }

    /// The bottom trailing corner of a screen, clear of the Dock. The margin for the shadow may hang
    /// over the edge; the glass stands `Space.l` off it.
    func place(in visible: CGRect, size: CGSize) {
        let margin = BackgroundProgressView.shadowMargin - Space.l
        setFrame(CGRect(x: visible.maxX - size.width + margin, y: visible.minY - margin,
                        width: size.width, height: size.height), display: true)
    }
}

/// The panel is never key, and a click in such a window only counts when the view says so. Stop has
/// to work on the first one.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
