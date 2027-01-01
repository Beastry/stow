import SwiftUI

/// How a check of one or more archives is going, and what it found: the batch panel's form in the
/// same corner, a row per archive. The words are exact. A green check means everything read had a
/// checksum and matched it; an archive that was read without errors but had nothing to compare gets
/// a quiet hollow one. A line under the rows says what a check can't tell (#447).
struct VerifyStack: View {
    let queue: VerifyQueue
    @Environment(\.reducesMotion) private var reduceMotion

    @State private var showsAllResults = DemoScene.batchStartsExpanded
    private let visibleRows = 4
    /// As the batch panel: a cut row says the list scrolls.
    private let expandedHeight: CGFloat = 176

    var body: some View {
        ZStack {
            if !queue.jobs.isEmpty {
                panel.transition(.rise(reduceMotion: reduceMotion))
            }
        }
        .animation(Motion.presence(!queue.jobs.isEmpty, reduceMotion: reduceMotion), value: queue.jobs.isEmpty)
        .onChange(of: queue.jobs.count) { _, count in
            if count <= visibleRows { showsAllResults = false }
        }
    }

    private var panel: some View {
        // As the batch panel in a low window: the rows scroll, the header and the footer stay.
        ViewThatFits(in: .vertical) {
            panel { rows }
            panel { ScrollingRows { ForEach(showsAllResults ? queue.jobs : collapsedJobs) { VerifyRow(job: $0, queue: queue) } } }
        }
    }

    private func panel(@ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            header
            rows()
            if summary.passed > 0, !queue.isActive { limits }
            if canExpand || !queue.isActive { footer }
        }
        .padding(Space.m)
        .frame(width: BatchStack.width)
        .accessibleGlass(in: .rect(cornerRadius: Radius.panel))
    }

    private var summary: VerifyQueue.Summary { queue.summary }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Group {
                if let symbol = quietSymbol {
                    Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
                } else {
                    ActivityGlyph(glyph)
                }
            }
            // The glyph sits on the headline, not between it and the tally.
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if !tally.isEmpty {
                    // Four outcomes don't fit on one line: two and two, never broken words.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Space.m) { labels(tally[...]) }
                        Grid(alignment: .leading, horizontalSpacing: Space.m, verticalSpacing: 2) {
                            GridRow { labels(tally.prefix(2)) }
                            GridRow { labels(tally.dropFirst(2)) }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            // The spacer would otherwise take half the width and wrap the headline.
            .layoutPriority(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(([headline] + tally.map(\.words)).joined(separator: ", "))
            Spacer(minLength: Space.s)
            // A single archive's row has its own Stop.
            if queue.isActive, queue.jobs.count > 1 {
                Button("Stop All") { queue.cancelAll() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Stop checking. The archives aren’t changed.")
            }
        }
    }

    private func labels(_ outcomes: ArraySlice<Outcome>) -> some View {
        ForEach(outcomes, id: \.symbol) { outcome in
            Label {
                Text(outcome.words).liveNumber()
            } icon: {
                Image(systemName: outcome.symbol).foregroundStyle(outcome.color)
            }
            .labelStyle(TallyLabelStyle())
            .fixedSize()
        }
    }

    private var glyph: ActivityGlyph.State {
        if summary.pending > 0 { return .running(summary.progress) }
        if summary.failed > 0 { return .failed }
        return summary.stopped > 0 ? .stopped : .done
    }

    /// Finished without a failure, but not everything could be compared or even read.
    private var quietSymbol: String? {
        guard summary.pending == 0, summary.failed == 0 else { return nil }
        if summary.unsupported > 0 { return VerifyRow.unsupportedSymbol }
        return summary.stopped == 0 && !summary.isFullyCompared ? VerifyRow.readSymbol : nil
    }

    private var headline: String {
        let total = queue.jobs.count
        if summary.pending > 0 {
            return total == 1 ? String(localized: "Checking the archive")
                : String(localized: "\(summary.finished) of \(total) archives finished")
        }
        if summary.failed > 0 { return String(localized: "\(summary.failed) archives need attention") }
        if summary.unsupported > 0 { return String(localized: "\(summary.unsupported) archives couldn’t be checked") }
        if summary.stopped > 0 {
            return summary.passed == 0 ? String(localized: "Check stopped") : String(localized: "Stopped before all were checked")
        }
        return summary.isFullyCompared ? String(localized: "No damage found") : String(localized: "Read without errors")
    }

    private struct Outcome {
        let symbol: String
        let color: Color
        let words: String
    }

    /// Every outcome with a count, once several archives didn't all end the same way.
    private var tally: [Outcome] {
        guard queue.jobs.count > 1, summary.failed + summary.unsupported + summary.stopped > 0 else { return [] }
        var outcomes: [Outcome] = []
        if summary.passed > 0 {
            outcomes.append(summary.isFullyCompared
                ? Outcome(symbol: "checkmark.circle.fill", color: .green, words: String(localized: "\(summary.passed) passed"))
                : Outcome(symbol: VerifyRow.readSymbol, color: .secondary, words: String(localized: "\(summary.passed) passed")))
        }
        if summary.unsupported > 0 {
            outcomes.append(Outcome(symbol: VerifyRow.unsupportedSymbol, color: .secondary,
                                    words: String(localized: "\(summary.unsupported) unsupported")))
        }
        if summary.stopped > 0 {
            outcomes.append(Outcome(symbol: "minus.circle", color: .secondary,
                                    words: String(localized: "\(summary.stopped) stopped")))
        }
        if summary.failed > 0 {
            outcomes.append(Outcome(symbol: CheckupFinding.Severity.caution.symbol,
                                    color: CheckupFinding.Severity.caution.color,
                                    words: String(localized: "\(summary.failed) failed")))
        }
        return outcomes
    }

    // MARK: Rows

    @ViewBuilder private var rows: some View {
        if showsAllResults {
            ScrollingRows { ForEach(queue.jobs) { VerifyRow(job: $0, queue: queue) } }
                .frame(maxHeight: expandedHeight)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
        } else {
            ForEach(collapsedJobs) { VerifyRow(job: $0, queue: queue) }
        }
    }

    /// Up to four rows in queue order: a failure, an unsupported archive or the one being read is
    /// never the one hidden behind Show All.
    private var collapsedJobs: [VerifyQueue.Job] {
        let jobs = queue.jobs
        guard jobs.count > visibleRows else { return jobs }
        func rank(_ job: VerifyQueue.Job) -> Int {
            switch job.phase {
            case .failed: 0
            case .running: 1
            case .unsupported: 2
            default: 3
            }
        }
        return jobs.indices.sorted { (rank(jobs[$0]), $0) < (rank(jobs[$1]), $1) }
            .prefix(visibleRows).sorted().map { jobs[$0] }
    }

    // MARK: Footer

    private var limits: some View {
        Text("Checks find damage. They don’t scan for malware or show who made an archive.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, Space.xs)
    }

    private var canExpand: Bool { queue.jobs.count > visibleRows }

    private var footer: some View {
        HStack(spacing: Space.s) {
            if canExpand {
                let title = showsAllResults ? String(localized: "Show Fewer Results")
                    : String(localized: "Show All \(queue.jobs.count) Results")
                Button {
                    // Growing the list is movement: none under Reduce Motion or from the keyboard.
                    withAnimation(reduceMotion || Motion.byKeyboard ? nil : Motion.appear) { showsAllResults.toggle() }
                } label: {
                    Label(title, systemImage: "chevron.down")
                        .labelStyle(DisclosureLabelStyle(isExpanded: showsAllResults))
                }
                .foregroundStyle(.accentText)
                .accessibilityLabel(title)
            }
            Spacer(minLength: Space.s)
            if !queue.isActive {
                Button("Clear Results") {
                    queue.clearFinished()
                    showsAllResults = false
                }
                .foregroundStyle(.secondary)
                .help("Remove these results from the list. The archives aren’t changed.")
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .font(.callout)
        .padding(.top, Space.xs)
    }
}

private struct VerifyRow: View {
    /// Read to the end without errors, with nothing (or not everything) to compare.
    static let readSymbol = "checkmark.circle"
    static let unsupportedSymbol = "questionmark.circle"

    let job: VerifyQueue.Job
    let queue: VerifyQueue

    var body: some View {
        HStack(spacing: Space.s) {
            glyph
            VStack(alignment: .leading, spacing: 1) {
                Text(job.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Group {
                    Text(detail).liveNumber()
                    if job.leavesOutEdits { Text(Self.withoutEdits) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }
            .help(explanation)
            Spacer(minLength: 0)
            if !job.isFinished {
                Button("Stop", systemImage: "xmark") { queue.cancel(job.id) }
                    .accessibilityLabel(String(localized: "Stop checking “\(job.name)”"))
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Stop checking “\(job.name)”")
            } else if let action = job.action {
                Button(action.title, systemImage: action.symbol) { queue.follow(action, for: job.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .accessibilityLabel(action.title)
                    .help(action.title)
            }
        }
        // #93: one leaf label from pure strings, as BatchRow; the row's controls stay reachable
        // through its actions.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityValue(progressValue)
        .accessibilityActions {
            if !job.isFinished {
                Button("Stop") { queue.cancel(job.id) }
            } else if let action = job.action {
                Button(action.title) { queue.follow(action, for: job.id) }
            }
            if let failure {
                Button("Copy Details") { ErrorReport.Copyable(failure).copy() }
                ReportProblemButton(failure: failure)
            }
        }
        .contextMenu {
            if let failure {
                Button("Copy Error Details (\(failure.code.description))") { ErrorReport.Copyable(failure).copy() }
                ReportProblemButton(failure: failure)
            }
            if job.isFinished {
                if job.action != .tryAgain { Button("Check Again") { queue.follow(.tryAgain, for: job.id) } }
                if job.action != .showInFinder { Button("Show in Finder") { queue.follow(.showInFinder, for: job.id) } }
            }
        }
    }

    @ViewBuilder private var glyph: some View {
        switch job.phase {
        case .waiting: activity(.waiting)
        case .running(let progress): activity(.running(progress))
        case .passed(let report) where report.coverage == .all: activity(.done)
        case .passed: quiet(Self.readSymbol)
        case .failed: activity(.failed)
        case .unsupported: quiet(Self.unsupportedSymbol)
        case .cancelled: activity(.stopped)
        }
    }

    private func activity(_ state: ActivityGlyph.State) -> ActivityGlyph { ActivityGlyph(state) }

    private func quiet(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(.secondary)
            .frame(width: 18)
            .accessibilityHidden(true)
    }

    private var failure: Failure? {
        switch job.phase {
        case .failed(let failure), .unsupported(let failure): failure
        default: nil
        }
    }

    private static var withoutEdits: String { String(localized: "Saved archive only — your unsaved changes weren’t checked") }

    private var detail: String {
        switch job.phase {
        case .waiting: String(localized: "Waiting")
        // Before 7-Zip has read anything the ring turns; no "0%" claims a start.
        case .running(let progress):
            progress > 0 ? progress.formatted(.percent.precision(.fractionLength(0))) : String(localized: "Preparing…")
        case .passed(let report): Self.words(for: report)
        case .failed(let failure), .unsupported(let failure): failure.brief
        case .cancelled: String(localized: "Stopped")
        }
    }

    static func words(for report: IntegrityReport) -> String {
        if report.end != nil { return String(localized: "No damage up to its end, but there’s more after that") }
        return switch (report.coverage, report.basis) {
        case (.all, .files): String(localized: "Every file matches its checksum")
        case (.all, .stream): String(localized: "The data matches its checksum")
        case (.all, .blocks): String(localized: "Every block matches its checksum")
        case (.some, _): String(localized: "\(report.checked) of \(report.files) files match; the rest have no checksum")
        case (.none, _): String(localized: "Read to the end; it has no checksums to compare")
        case (.empty, _): String(localized: "Nothing inside to check")
        }
    }

    /// The whole explanation, for the pointer.
    private var explanation: String {
        switch job.phase {
        case .passed(let report): Checkup.integrityFinding(report).detail
        case .failed(let failure), .unsupported(let failure): failure.title + ". " + failure.advice
        default: ""
        }
    }

    private var spokenLabel: String {
        let note = switch job.phase {
        case .failed(let failure), .unsupported(let failure): AccessibilityText.failure(failure)
        case .running: ""
        default: detail
        }
        return AccessibilityText.activity(title: job.name, note: [note, job.leavesOutEdits ? Self.withoutEdits : ""]
            .filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private var progressValue: String {
        if case .running(let progress) = job.phase { AccessibilityText.progress(progress) } else { "" }
    }
}
