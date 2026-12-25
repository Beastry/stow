import SwiftUI

/// Archive facts: Details shows them while nothing is selected, and the title menu opens them during
/// any selection. The three figures people compare come first; routine facts and the archive's
/// ordinary notes wait behind More Archive Information, so a normal archive promotes nothing.
struct ArchiveInfoView: View {
    let model: BrowserModel
    static var opensForDemo = false
    /// Design review: More Archive Information starts open (`-StowScene details-more`).
    static var disclosesForDemo = false
    @State private var showsMore = ArchiveInfoView.disclosesForDemo
    @Environment(\.reducesMotion) private var reduceMotion

    var body: some View {
        let archive = model.archive
        let saved = model.editSession.isEdited ? model.level.savedArchive : nil
        let packedArchive = saved ?? archive
        let packed = Self.packedFigures(packedArchive)
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(alignment: .top, spacing: Space.m) {
                ArchiveBadge(model: model)
                VStack(alignment: .leading, spacing: 2) {
                    Text(archive.name)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(archive.name)
                    Text("\(archive.format.displayName) archive")
                        .font(.callout)
                        .foregroundStyle(.secondaryText)
                }
            }
            VStack(alignment: .leading, spacing: Space.s) {
                // Each figure says whether it already counts the pending edits (in the accent, as
                // the files' own “New” tags are) or still describes the saved archive.
                PropertyList([
                    PropertyRow(String(localized: "Files in archive"), archive.files.count.formatted(),
                                detail: saved == nil ? nil : String(localized: "Including unsaved changes"), tone: .pending),
                    PropertyRow(String(localized: "Total file size"), archive.totalSize.bytes(isPartial: archive.isTotalSizePartial),
                                detail: saved == nil ? nil : String(localized: "Including unsaved changes"), tone: .pending),
                    PropertyRow(packedArchive.packedSizeIncludesContainer ? String(localized: "Archive file size")
                                : String(localized: "Packed file data"), packed.value,
                                detail: saved == nil ? nil : String(localized: "From the last saved archive")),
                ])
                // The password's status and its action are one control, right under the figures.
                ArchiveLockRow(model: model)
            }
            DisclosureGroup(isExpanded: $showsMore.keyboardAware) {
                VStack(alignment: .leading, spacing: Space.m) {
                    let rows = Self.moreRows(isEncrypted: archive.isEncrypted, change: packed.change)
                    if !rows.isEmpty {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            PropertyList(rows)
                            if packed.change != nil {
                                Text("Compared with the files before compression. When the archive reports only its total size, the format’s own overhead is included.")
                                    .font(.caption)
                                    .foregroundStyle(.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    // ZIP comments are edited here and written only by Save (#396). Other formats
                    // keep the read-only comment, when they have one. An encrypted ZIP explains
                    // why it can't be changed instead of offering a field.
                    if Self.offersCommentEditor(archive) {
                        ArchiveCommentEditor(model: model)
                    } else if archive.format == .zip, archive.isEncrypted {
                        if let comment = archive.comment {
                            ArchiveCommentView(text: comment)
                        }
                        Text("This archive is encrypted, so its comment can’t be changed.")
                            .font(.caption)
                            .foregroundStyle(.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let comment = archive.comment {
                        ArchiveCommentView(text: comment)
                    }
                    if let finderComment = archive.finderComment {
                        ArchiveCommentView(text: finderComment, kind: .finder)
                    }
                    if !archive.checkup.isEmpty {
                        ArchiveFindingRows(findings: archive.checkup)
                    }
                }
                .padding(.top, Space.s)
            } label: {
                Text("More Archive Information")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondaryText)
            }
            // The disclosure's own ring cut through the label and past Details' edge; round the
            // whole row instead, inside the panel.
            .focusRing(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            // Opened from the keyboard (Space on the disclosure) it just opens (DESIGN.md › Motion).
            .animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion), value: showsMore)
            .onReceive(NotificationCenter.default.publisher(for: DemoBurst.request)) { note in
                if note.object as? String == "archive-info" { $showsMore.keyboardAware.wrappedValue.toggle() }
            }
        }
    }

    /// A ZIP on disk that isn't encrypted can take a new comment. Samples and other formats can't.
    static func offersCommentEditor(_ archive: Archive) -> Bool {
        archive.format == .zip && archive.source != nil && !archive.isEncrypted
    }

    /// The disclosed facts. An encrypted archive's password row already says so above, so
    /// Encryption only appears here when it's None. The size change is a ratio worth looking up,
    /// not a warning, so it lives here rather than beside the packed figure.
    static func moreRows(isEncrypted: Bool, change: String?) -> [PropertyRow] {
        (isEncrypted ? [] : [PropertyRow(String(localized: "Encryption"), String(localized: "None"))])
            + (change.map { [PropertyRow(String(localized: "Size change"), $0)] } ?? [])
    }

    static func packedFigures(_ archive: Archive) -> (value: String, change: String?) {
        guard let packed = archive.packedSize else { return (String(localized: "Not reported by the archive"), nil) }
        let total = archive.totalSize
        guard total > 0, !archive.isTotalSizePartial else { return (packed.bytes, nil) }
        let fraction = Double(packed) / Double(total)
        let change = fraction > 1
            ? String(localized: "\(Int(((fraction - 1) * 100).rounded()))% larger")
            : String(localized: "\(Int(((1 - fraction) * 100).rounded()))% smaller")
        return (packed.bytes, change)
    }
}

/// One comment in Archive Info (#327, #399): the author's words as plain text in a quiet inset
/// that scrolls past a few lines, with a button that copies all of it. The ZIP/ZIP64 archive
/// comment and Finder's comment on the archive file share this shape and stay separate fields.
/// Says "Copied" for a moment, as the error details' button does; no animation. Copying does not
/// write the comment back.
struct ArchiveCommentView: View {
    enum Kind {
        /// The ZIP/ZIP64 comment stored in the archive (#327).
        case archive
        /// Finder's comment on the archive file (#399).
        case finder
    }

    let text: String
    var kind: Kind = .archive
    @State private var copied = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.chip, style: .continuous)
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.secondaryText)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Space.s)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? String(localized: "Copied") : String(localized: "Copy"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .font(.caption)
                .help(copyHelp)
                .accessibilityLabel(copied ? String(localized: "Copied") : copyAccessibilityLabel)
            }
            ScrollView {
                Text(verbatim: text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 132)
            .fixedSize(horizontal: false, vertical: true)
            .background(.quaternary.opacity(0.5), in: shape)
            .overlay {
                if ContrastStyle.resolve(contrast).increased {
                    shape.strokeBorder(.primary.opacity(ContrastStyle(increased: true).borderOpacity))
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(textAccessibilityLabel)
        }
    }

    private var title: LocalizedStringKey {
        switch kind {
        case .archive: "Comment"
        case .finder: "Finder Comment"
        }
    }

    private var copyHelp: LocalizedStringKey {
        switch kind {
        case .archive: "Copy the archive’s comment"
        case .finder: "Copy the Finder comment"
        }
    }

    private var copyAccessibilityLabel: String {
        switch kind {
        case .archive: String(localized: "Copy Comment")
        case .finder: String(localized: "Copy Finder Comment")
        }
    }

    private var textAccessibilityLabel: String {
        switch kind {
        case .archive: String(localized: "Archive comment")
        case .finder: String(localized: "Finder comment")
        }
    }
}

/// Draft for a ZIP comment (#396). Nothing is written until Save; Cancel or closing Archive Info
/// drops the draft. Layout here is provisional — Claude Code owns the visual treatment.
private struct ArchiveCommentEditor: View {
    let model: BrowserModel
    @State private var draft: String
    @State private var failure: String?
    @State private var isSaving = false
    @State private var copied = false
    @Environment(\.colorSchemeContrast) private var contrast

    init(model: BrowserModel) {
        self.model = model
        _draft = State(initialValue: model.archive.comment ?? "")
    }

    private var saved: String { model.archive.comment ?? "" }
    private var isDirty: Bool { ArchiveComment.plain(draft) != saved }
    /// Other work has the file, so this Save would either clash with it or rewrite a stale copy.
    private var blocked: String? {
        if model.archive.source?.recovery != nil { return model.editSession.readOnlyReason }
        if model.editSession.isSaving || model.editSession.isEdited {
            return String(localized: "Save or discard the other changes to this archive before changing its comment.")
        }
        if model.editSession.isGone { return EngineError(.fileGone).message }
        if model.editSession.changedOnDisk {
            return String(localized: "This archive changed on disk. Reload it before changing its comment.")
        }
        return nil
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.chip, style: .continuous)
        VStack(alignment: .leading, spacing: Space.xs) {
            header
            TextField("Add a comment", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .font(.callout)
                .padding(.horizontal, Space.s)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.5), in: shape)
                .overlay {
                    if ContrastStyle.resolve(contrast).increased {
                        shape.strokeBorder(.primary.opacity(ContrastStyle(increased: true).borderOpacity))
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(String(localized: "Archive comment"))
                .help("Edit the comment stored in this ZIP archive. The file changes only when you save.")
                .disabled(isSaving)
            if let reason = failure ?? blocked {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(failure == nil ? AnyShapeStyle(.secondaryText) : AnyShapeStyle(.red))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer(minLength: Space.s)
                Button("Cancel") {
                    draft = saved
                    failure = nil
                }
                .disabled(!isDirty || isSaving)
                .accessibilityLabel(String(localized: "Cancel Comment"))
                Button(isSaving ? String(localized: "Saving…") : String(localized: "Save")) {
                    save()
                }
                .disabled(!isDirty || isSaving || blocked != nil)
                .accessibilityLabel(String(localized: "Save Comment"))
            }
            .controlSize(.small)
        }
        .onChange(of: model.archive.comment) { old, new in
            if !isSaving, draft == (old ?? "") {
                draft = new ?? ""
                failure = nil
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Comment")
                .font(.callout)
                .foregroundStyle(.secondaryText)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.s)
            if !saved.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(saved, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? String(localized: "Copied") : String(localized: "Copy"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .font(.caption)
                .help("Copy the archive’s comment")
                .accessibilityLabel(copied ? String(localized: "Copied") : String(localized: "Copy Comment"))
            }
        }
    }

    private func save() {
        guard !isSaving, isDirty, blocked == nil else { return }
        let draft = draft
        isSaving = true
        failure = nil
        Task {
            let message = await model.saveArchiveComment(draft)
            isSaving = false
            if let message {
                failure = message
            } else {
                self.draft = model.archive.comment ?? ""
                failure = nil
            }
        }
    }
}

/// The findings that need attention, with the files in Browser and Glance whatever is selected. A
/// normal archive shows nothing here. One tinted card: the most important finding is the label,
/// and opening it gives that finding's consequence, then the rest. Native disclosure, so its
/// keyboard and accessibility behaviour stay the system's.
struct ArchiveNotices: View {
    enum Placement {
        /// Under the Browser's navigation capsule, aligned with it.
        case browser
        /// Under Glance's header, inside its inset.
        case glance

        /// From the window's sides to the card. The Browser's is the path capsule's, so their
        /// edges line up; Glance's header already brings its own.
        var sideInset: CGFloat { self == .browser ? FloatingGlass.edgeInset : 0 }
    }

    let findings: [CheckupFinding]
    var placement: Placement = .browser
    /// Design review: the card starts open (`-StowScene details-notices-open`).
    static var expandsForDemo = false
    @State private var isExpanded = ArchiveNotices.expandsForDemo
    @Environment(\.reducesMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let notices = findings.filter { $0.severity == .caution } + findings.filter { $0.severity == .handled }
        if let first = notices.first {
            let severity = first.severity
            let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            DisclosureGroup(isExpanded: $isExpanded.keyboardAware) {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.m) {
                        // The label already names the first finding; here is what it means.
                        if !first.detail.isEmpty {
                            Text(first.detail)
                                .foregroundStyle(.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                // Under the label's words, past its glyph.
                                .padding(.leading, 22)
                        }
                        if notices.count > 1 {
                            ArchiveFindingRows(findings: Array(notices.dropFirst()))
                        }
                    }
                    // Glyphs under the label's glyph, words under its words.
                    .padding(.leading, 12)
                    .padding(.top, Space.xs)
                    .padding(.bottom, 2)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    FindingGlyph(severity: severity)
                    Text(first.title)
                        .fontWeight(.medium)
                        .lineLimit(isExpanded ? 3 : 1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: isExpanded)
                        .help(first.title)
                    if notices.count > 1, !isExpanded {
                        Text("+\(notices.count - 1) more")
                            .foregroundStyle(.secondaryText)
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
            .font(.callout)
            .padding(.horizontal, Space.m)
            .padding(.vertical, 7)
            // Dark mode needs less: yellow over a dark surface turns olive quickly.
            .background(severity.color.opacity(colorScheme == .dark ? 0.09 : 0.1), in: shape)
            .overlay {
                // Increase Contrast: the border every surface takes then. A yellow edge, however
                // strong, stays faint against the card's own yellow tint in light mode (#104).
                shape.strokeBorder(ContrastStyle.resolve(contrast).increased
                                   ? AnyShapeStyle(.primary.opacity(ContrastStyle(increased: true).borderOpacity))
                                   : AnyShapeStyle(severity.color.opacity(colorScheme == .dark ? 0.18 : 0.28)))
                    .allowsHitTesting(false)
            }
            // The disclosure's own ring hugged its chevron and glyph and crossed the card's corner.
            .focusRing(in: shape)
            .animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion), value: isExpanded)
            .onReceive(NotificationCenter.default.publisher(for: DemoBurst.request)) { note in
                if note.object as? String == "notices" { $isExpanded.keyboardAware.wrappedValue.toggle() }
            }
            .padding(.horizontal, placement.sideInset)
            .padding(.bottom, Space.s)
        }
    }
}

/// Findings as rows: a quiet glyph for the kind, the finding, and what it means. Ordinary notes
/// (fine, info) take the secondary colour, so an all-clear never reads as a badge.
struct ArchiveFindingRows: View {
    let findings: [CheckupFinding]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(findings) { finding in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    FindingGlyph(severity: finding.severity)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(finding.title).font(.callout.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        if !finding.detail.isEmpty {
                            Text(finding.detail)
                                .font(.callout)
                                .foregroundStyle(.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A finding's kind as a glyph. A caution is the system's multicolour warning triangle, which
/// stays legible on the notice's own tint; a fine note is a plain outline, never a green badge.
struct FindingGlyph: View {
    let severity: CheckupFinding.Severity

    var body: some View {
        Group {
            switch severity {
            case .caution:
                Image(systemName: severity.symbol).symbolRenderingMode(.multicolor)
            case .fine:
                Image(systemName: "checkmark.circle").foregroundStyle(.secondaryText)
            case .info, .handled:
                Image(systemName: severity.symbol).foregroundStyle(severity.color)
            }
        }
        .frame(width: 14)
        .accessibilityHidden(true)
    }
}
