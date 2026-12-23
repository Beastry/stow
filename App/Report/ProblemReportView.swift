import SwiftUI
import UniformTypeIdentifiers

/// Report a Problem (#455): choose which problem, read the whole report, then copy, save or take it
/// to GitHub. A window of its own, so the failure it tells about and its archive stay where they are.
struct ProblemReportView: View {
    static let window = "problem-report"

    @State private var reporter = ProblemReporter.shared
    @State private var copied = false
    @State private var isSaving = false
    @State private var saveProblem: String?
    @Environment(\.colorSchemeContrast) private var contrast

    private var report: String { ProblemReport.text(for: reporter.selected) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text("This is the whole report. It names no files, folders or passwords, and it stays on this Mac until you send it yourself.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !reporter.log.records.isEmpty { chooser }
            preview
            VStack(alignment: .leading, spacing: Space.s) {
                actions
                Text(saveProblem ?? String(localized: "Issues on GitHub are public."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(Space.xl)
        .frame(width: 520)
        .fixedSize(horizontal: true, vertical: true)
        .fileExporter(isPresented: $isSaving, document: ReportFile(text: report), contentType: .plainText,
                      defaultFilename: ProblemReport.fileName) { result in
            if case .failure(let error) = result { saveProblem = error.localizedDescription } else { saveProblem = nil }
        }
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Picker("Problem", selection: $reporter.selection) {
                ForEach(reporter.log.records) { record in
                    Text(verbatim: "\(record.code.area.title) · \(record.code) · \(Self.when(record.date))")
                        .tag(Optional(record.id))
                }
                Divider()
                Text("Not in this list").tag(ProblemRecord.ID?.none)
            }
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text("Stow keeps the last \(ProblemLog.limit) problems for two weeks, only on this Mac.")
                    .foregroundStyle(.secondary)
                Button("Clear") {
                    reporter.selection = nil
                    reporter.log.clear()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.accentText)
                .help("Forget these problems")
            }
            .font(.caption)
        }
    }

    private var preview: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        return Text(verbatim: report)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.m)
            .background(.primary.opacity(0.04), in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(ContrastStyle.resolve(contrast).borderOpacity))
                    .allowsHitTesting(false)
            }
            .accessibilityLabel("Report")
            .accessibilityValue(report)
    }

    private var actions: some View {
        HStack(spacing: Space.s) {
            Button("Save…") { isSaving = true }
            Spacer(minLength: Space.m)
            Button(copied ? String(localized: "Copied") : String(localized: "Copy")) { copy() }
            Button("Copy and Open GitHub") {
                copy()
                NSWorkspace.shared.open(ProblemReport.newIssue)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .help("Copies the report and opens a new issue in your browser, where you paste it")
        }
    }

    private func copy() {
        ProblemReport.copy(report)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    private static func when(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}

/// What Save… writes: the report's text and nothing else.
private struct ReportFile: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data((text + "\n").utf8))
    }
}

/// "Report a Problem…" for a failure, wherever its other actions are.
struct ReportProblemButton: View {
    let failure: Failure

    var body: some View {
        Button("Report a Problem…") { ProblemReporter.shared.open(for: failure) }
    }
}

extension EnvironmentValues {
    /// Off in an app-modal prompt, where another window couldn't be used.
    @Entry var offersProblemReport = true
}
