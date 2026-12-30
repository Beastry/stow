import AppKit
import SwiftUI

/// "Pack “Project” as a ZIP for Windows PCs, without a password, as one file."
/// Every choice is a token in a sentence, and the report underneath says what that sentence will do.
/// Rarer choices (compression level, checking the result) wait under More Options, whose
/// heading says what they're set to while it's closed.
struct PackSheet: View {
    let request: PackRequest
    var draft: ArchiveDraft? = nil
    var didCreate: ([URL]) -> Void = { _ in }
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.reducesMotion) private var reduceMotion
    @State private var options: PackOptions
    @State private var separateArchives = false
    @State private var cpuLimit = CPUCoreLimitInput()
    @AppStorage("PackCPUCores") private var globalCPUCores = 0
    @State private var password = PackPassword()
    @State private var savedPasswords = SavedPasswords.shared
    /// Optional ZIP archive comment (#395). Empty omits it. Hidden for every other format.
    @State private var archiveComment = ""
    @FocusState private var focus: Field?
    /// The archive's name, which a preset can fill in (#448).
    @State private var nameField = PackNameField(suggested: "", source: "")
    @AppStorage(PackPresets.key) private var storedPresets = ""
    @State private var presets = PackPresets()
    /// The preset this archive started from, as it was when it was picked.
    @State private var preset: PackPreset?
    @State private var naming = PackNaming.plain
    /// Where the archive goes without asking, and access to it; no access means Stow asks after all.
    @State private var folder: PackPreset.Destination?
    @State private var folderAccess: PackDestinationAccess?
    @State private var isSavingPreset = false
    @State private var presetProblem: String?
    @State private var overrides: [String: String] = [:]
    @State private var showDetails = false
    @State private var showLeftOut = false
    /// `request` with nothing left out, read once someone turns their rules off for this archive (#446).
    @State private var everything: PackRequest?
    @State private var showMore = false
    /// Where More Options' title starts after the disclosure triangle; the closed summary lines up with it.
    @State private var titleInset: CGFloat = 0
    @State private var middleHeight: CGFloat?
    @State private var sheetWindow: NSWindow?
    @State private var sheetSize = CGSize.zero
    @State private var overflow = ScrollEdges()
    /// Where the middle is scrolled to; opening More Options moves it.
    @State private var scrollPosition = ScrollPosition()
    @State private var isChoosing = false
    /// Which Custom… opened the part-size editor; it pops out of that control.
    @State private var editingSplit: SplitEditorAnchor?
    /// Which Number of Parts… opened the part-count editor (#322).
    @State private var editingCount: SplitEditorAnchor?

    private enum SplitEditorAnchor { case sentence, options }

    init(request: PackRequest, draft: ArchiveDraft? = nil, didCreate: @escaping ([URL]) -> Void = { _ in }) {
        self.request = request
        self.draft = draft
        self.didCreate = didCreate
        // What `restore` sets once the sheet appears. Drawn with other choices first, the report would be made twice.
        var options = draft?.configuration?.options ?? PackPreferences.options(initialFormat: request.initialFormat)
        options.usesPassword = false // the field takes the keyboard when this changes
        _options = State(initialValue: options)
    }

    private var report: PackReport {
        lastReport.report(for: packed, options: options, password: password.value, overrides: overrides)
    }
    @State private var lastReport = LastPackReport()

    /// What the archive is made from: what was chosen, less what the person's rules leave out
    /// unless More Options turned them off.
    private var packed: PackRequest { options.ignoresExclusions ? everything ?? request : request }

    /// The folders the rules passed over haven't been looked into yet.
    private var isReadingLeftOut: Bool { options.ignoresExclusions && everything == nil && !request.leftOut.isEmpty }

    private var hasExclusions: Bool { request.exclusions.isActive || !request.leftOut.isEmpty }

    private var name: String { nameField.text }
    private var archiveName: String { Compatibility.archiveName(name, for: options.audience) }

    /// A sheet takes its height from its content's minimum, and a scroll view's is almost nothing.
    /// So the middle asks for all of itself, up to what fits on screen beside the sentence, name
    /// and buttons (about 380 pt); past that it scrolls.
    private var middleMinHeight: CGFloat {
        // Design review: -StowPackWhole YES lifts the screen budget so a view-tree snapshot shows it all.
        if UserDefaults.standard.bool(forKey: "StowPackWhole") { return middleHeight ?? 0 }
        let screen = sheetWindow?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        // A sheet starts at its presenter's top, not the display's top. Reserve room for
        // fixed controls and validation below that anchor so an error cannot fall offscreen.
        let top = min(visible.maxY, sheetWindow?.sheetParent?.frame.maxY ?? visible.maxY)
        let budget = top - visible.minY - 380
        return min(middleHeight ?? 0, max(budget, 80))
    }

    /// More Options' place in the scrolling middle.
    private static let moreOptionsID = "moreOptions"

    private enum Field: Hashable { case password, confirmation, comment }

    var body: some View {
        let report = report
        VStack(alignment: .leading, spacing: Space.xl) {
            // Draft creation and quick Pack share the sentence and one configuration state.
            VStack(alignment: .leading, spacing: Space.m) {
                if preset != nil || !presets.isEmpty || !presets.isReadable || presetProblem != nil { presetRow }
                sentence
            }
            // The middle grows with what people open (names, options). It asks for its full height,
            // so the sheet fits it when it can; when the screen can't, only the middle scrolls and
            // the sentence, name and buttons stay where they are. One copy of the fields, so focus
            // and typing survive the switch.
            ScrollView {
                middle(report)
                    .padding(Space.xs) // room for focus rings inside the clip…
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { middleHeight = $0 }
            }
            .followsKeyboardFocus(margin: Space.xl)
            .scrollPosition($scrollPosition)
            .frame(minHeight: middleMinHeight, idealHeight: middleMinHeight)
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: ScrollEdges.self, of: ScrollEdges.init) { _, edges in overflow = edges }
            // Whichever edge has more beyond it fades out, so a cut-off section reads as "scroll for more".
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: overflow.above ? Space.xl : 0)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: overflow.below ? Space.xl : 0)
                }
            }
            .onChange(of: showMore) { _, opened in
                // Opening More Options at the foot of a short screen would grow it out of sight;
                // bring its heading to the top instead. When everything fits there's nothing to
                // scroll and this does nothing. It waits for the section to finish opening: until
                // then the middle isn't tall enough to scroll, and an earlier scroll was measured
                // to go nowhere. A move in space, so a spring; none when a key opened it or under
                // Reduce Motion, where the middle just jumps (DESIGN.md › Motion).
                guard opened else { return }
                let animation = Motion.byKeyboard || reduceMotion ? nil : Motion.appear
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard showMore else { return }
                    withAnimation(animation) { scrollPosition.scrollTo(id: Self.moreOptionsID, anchor: .top) }
                }
            }
            .padding(-Space.xs) // …without moving the content off the sheet's grid
            VStack(alignment: .leading, spacing: Space.l) {
                VStack(alignment: .leading, spacing: Space.s) {
                    saveRow
                    if let folder {
                        PackFolderRow(folder: folder, current: openFolder, choose: chooseFolder) { setFolder(nil) }
                    }
                }
                if !cpuLimit.isValid(available: availableCores) {
                    // Names the setting: with More Options closed, this line is all that shows.
                    Label(String(localized: "Enter a whole number from 1 to \(availableCores) for CPU threads."), systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                footer(report)
            }
        }
        .disabled(isChoosing)
        .padding(Space.xxl)
        .frame(width: 580)
        .fixedSize(horizontal: false, vertical: true)
        // The default form sizing caps a sheet to its presenter and can clip the fixed
        // sentence/footer. Fit the content using the screen-bounded scrolling middle.
        .presentationSizing(.fitted)
        .background {
            WindowReader {
                sheetWindow = $0
                if draft == nil { app.packSheetWindow = $0 }
                fitSheet()
            }
        }
        .onGeometryChange(for: CGSize.self, of: \.size) { sheetSize = $0; fitSheet() }
        .animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.token, reduceMotion: reduceMotion), value: options)
        .onChange(of: options.usesPassword) { _, uses in
            // Choosing "with a password" means typing one next.
            if uses { focus = .password }
        }
        .onChange(of: savedPasswords.revision) { followSavedPassword() }
        .onChange(of: cpuLimit) { _, input in
            if input.isValid(available: availableCores) {
                options.threads = input.overrideValue(available: availableCores)
            }
        }
        .onChange(of: options.threads) { _, value in
            // Reset More Options restores inheritance, including clearing any invalid edit.
            if value == nil, cpuLimit.isCustom {
                cpuLimit = CPUCoreLimitInput(inherited: inheritedThreadLimit, available: availableCores)
            }
        }
        .onChange(of: globalCPUCores) { _, _ in
            if !cpuLimit.isCustom {
                cpuLimit = CPUCoreLimitInput(inherited: inheritedThreadLimit, available: availableCores)
            }
        }
        .onChange(of: storedPresets, initial: true) { _, stored in presets = PackPresets(encoded: stored) }
        .onAppear {
            restore()
            draft?.choices = { configuration }
        }
        .sheet(isPresented: $isSavingPreset) {
            PackPresetEditor(newPreset, isNew: true, editsOptions: false, exampleName: request.sourceName) { saved in
                // The archive keeps its name unless the new preset names it.
                preset = saved
                presetProblem = nil
                setFolder(saved.destination)
                naming = saved.naming()
                if saved.nameTemplate != nil { nameField.fill(with: naming) }
            }
        }
        .task(id: options.ignoresExclusions) {
            guard isReadingLeftOut else { return }
            // Turned back on halfway, the rest isn't needed.
            everything = try? await request.includingLeftOut()
        }
    }

    /// AppKit can retain the sheet's initial frame after SwiftUI updates its min/max size.
    /// Follow the fitted content, whose width and scrolling height are bounded above. Applying
    /// an absolute size (never a delta) avoids feeding window-size changes back into layout.
    private func fitSheet() {
        DispatchQueue.main.async {
            guard let window = sheetWindow, sheetSize.width > 0, sheetSize.height > 0,
                  let content = window.contentView,
                  abs(content.frame.width - sheetSize.width) > 1 || abs(content.frame.height - sheetSize.height) > 1 else { return }
            window.setContentSize(sheetSize)
        }
    }

    // MARK: Preset

    private var presetRow: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            PackPresetRow(presets: presets, chosen: preset, isChanged: isChangedFromPreset, canSave: canSavePreset,
                          choose: choose, update: updatePreset) { isSavingPreset = true }
            if let presetProblem {
                Text(verbatim: presetProblem).font(.callout).foregroundStyle(.red)
            }
        }
    }

    /// Whatever a preset keeps is something else now: the options, or the folder.
    private var isChangedFromPreset: Bool {
        guard let preset else { return false }
        var original = options
        preset.settings.apply(to: &original)
        return PackPreset.Settings(options) != PackPreset.Settings(original) || folder?.path != preset.destination?.path
            || passwordReference(for: preset) != preset.passwordReference
    }

    /// The saved password in use, as a preset would keep it.
    private var passwordReference: String? { options.usesPassword ? password.picked?.id : nil }

    /// What `preset` would keep of it. One that asks each time goes on asking, as a saved password was
    /// only this archive's answer. An empty field changes nothing: that may be a Keychain that's locked.
    private func passwordReference(for preset: PackPreset) -> String? {
        preset.passwordReference == nil || password.value.isEmpty ? preset.passwordReference : passwordReference
    }

    private var canSavePreset: Bool { cpuLimit.isValid(available: availableCores) }

    /// This archive's choices, for people to name.
    private var newPreset: PackPreset {
        PackPreset(name: preset.map { presets.availableName(basedOn: $0.name) } ?? "", settings: .init(options),
                   nameTemplate: preset?.nameTemplate, destination: folder, passwordReference: passwordReference)
    }

    /// Everything the preset says, or without one, how the Pack window starts.
    private func choose(_ chosen: PackPreset?) {
        password.follow(preset: chosen?.passwordReference, after: preset?.passwordReference, from: savedPasswords)
        preset = chosen
        presetProblem = nil
        if let chosen {
            chosen.settings.apply(to: &options)
        } else {
            options = PackPreferences.options(initialFormat: request.initialFormat)
        }
        cpuLimit = CPUCoreLimitInput(threads: options.threads, inherited: inheritedThreadLimit, available: availableCores)
        naming = chosen?.naming() ?? .plain
        nameField.fill(with: naming)
        setFolder(chosen?.destination)
    }

    /// The preset picked in Finder's menu, as it's saved now (#451). Without it the sheet starts as it
    /// does for anyone, and says why: packing some other way unasked would be worse than asking.
    private func start(with id: PackPreset.ID) {
        let presets = PackPresets.load()
        if let preset = presets[id] {
            choose(preset)
        } else if presets.isReadable {
            presetProblem = String(localized: "The preset you picked in Finder was deleted. Choose how to pack below.")
        } else {
            presetProblem = String(localized: "Your presets can’t be read")
        }
    }

    private func updatePreset() {
        guard let preset, canSavePreset else { return }
        let settings = PackPreset.Settings(options), folder = folder
        let password = passwordReference(for: preset)
        do throws(PackPresets.Problem) {
            self.preset = try PackPresets.edit { presets throws(PackPresets.Problem) in
                try presets.update(preset.id, settings: settings, destination: folder, passwordReference: password)
            }
            presetProblem = nil
        } catch {
            presetProblem = error.explanation
        }
    }

    /// Where the archive goes without asking; nil while there's no such folder or it can't be used.
    /// Design review (#448): -StowPackFolderReady YES shows a sample preset's folder as available.
    private var openFolder: URL? {
        folderAccess?.folder ?? (request.isSample && UserDefaults.standard.bool(forKey: "StowPackFolderReady") ? folder?.url : nil)
    }

    /// Opens the folder now, so the sheet says beforehand whether it can be used.
    private func setFolder(_ destination: PackPreset.Destination?) {
        folder = destination
        folderAccess = destination.flatMap { try? PackDestinationAccess($0) }
        if let renewed = folderAccess?.renewed { renewFolder(renewed) }
    }

    /// The same folder with a bookmark that works again. This isn't a change to the preset, so the
    /// one it came from is brought up to date without asking.
    private func renewFolder(_ renewed: PackPreset.Destination) {
        if let preset, preset.destination?.path == folder?.path {
            self.preset?.destination = renewed
            _ = try? PackPresets.edit { presets throws(PackPresets.Problem) in
                guard var saved = presets[preset.id], saved.destination == preset.destination else { return }
                saved.destination = renewed
                try presets.save(saved)
            }
        }
        folder = renewed
    }

    private func chooseFolder() {
        Task {
            guard let chosen = await PackDestination.choose(for: archiveName + "." + options.format.fileExtension,
                                                            startingAt: folderAccess?.folder ?? folder?.url) else { return }
            do {
                let destination = try PackPreset.Destination(remembering: chosen)
                if destination.path == folder?.path { renewFolder(destination) }
                setFolder(destination)
                presetProblem = nil
            } catch {
                presetProblem = PackPreset.Destination.notRemembered(chosen)
            }
        }
    }

    // MARK: Sentence

    private var sentence: some View {
        FlowLayout(spacing: 7, lineSpacing: 8) {
            ForEach(Array(PackSentence.segments(from: String(localized: "pack.sentence",
                defaultValue: "Pack {subject} as a {format} for {audience}, {password}, {split}.",
                comment: "Pack sheet sentence. Keep the five {…} placeholders (any order); each becomes a menu or the item name.")).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .text(let text): Text(text)
                case let .slot(slot, suffix): sentenceSlot(slot, suffix: suffix)
                }
            }
        }
        .font(.title2)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func sentenceSlot(_ slot: PackSentence.Slot, suffix: String) -> some View {
        switch slot {
        case .subject:
            subject(suffix: suffix)
        case .format:
            Token(title: options.format.displayName, suffix: suffix) {
                ForEach(options.audience.formats) { format in
                    Button(format.displayName) { options.setFormat(format) }
                }
                if !options.audience.formats.contains(options.format) {
                    Button(options.format.displayName) { options.setCustomFormat(options.format) }
                }
                Divider()
                Button("More Options") { showMore = true }
            }
        case .audience:
            Token(title: options.audience.phrase, suffix: suffix) {
                ForEach(Audience.allCases) { audience in
                    Button(audience.phrase.sentenceCased) {
                        setAudience(audience)
                    }
                }
            }
        case .password:
            Token(title: options.usesPassword ? String(localized: "with a password") : String(localized: "without a password"),
                  suffix: suffix, isEnabled: options.format.supportsPassword,
                  disabledHelp: String(localized: "\(options.format.displayName) can’t be password-protected")) {
                Button("Without a password") { options.usesPassword = false }
                Button("With a password") { options.usesPassword = true }
            }
        case .split:
            Token(title: options.splitPhrase, suffix: suffix, isEnabled: options.format.supportsSplit,
                  disabledHelp: String(localized: "A \(options.format.displayName) is always one file")) {
                ForEach(SplitSize.allCases) { split in
                    Button(split.phrase.sentenceCased) { options.setSplit(split) }
                }
                Divider()
                Button("Custom…") { editingSplit = .sentence }
                if options.format.supportsPartCount {
                    Button("Number of Parts…") { editingCount = .sentence }
                }
            }
            // Out of the words that were clicked, not down in More Options where it may be scrolled away.
            .popover(isPresented: isEditingSplit(from: .sentence), arrowEdge: .bottom) { splitEditor }
            .popover(isPresented: isEditingCount(from: .sentence), arrowEdge: .bottom) { countEditor }
        }
    }

    private func isEditingSplit(from anchor: SplitEditorAnchor) -> Binding<Bool> {
        Binding(get: { editingSplit == anchor }, set: { if !$0, editingSplit == anchor { editingSplit = nil } })
    }

    private func isEditingCount(from anchor: SplitEditorAnchor) -> Binding<Bool> {
        Binding(get: { editingCount == anchor }, set: { if !$0, editingCount == anchor { editingCount = nil } })
    }

    private var countEditor: some View {
        let estimate = report.estimatedSize
        let name = archiveName, format = options.format
        return PartCountEditor(initial: options.partCount) { count in
            let parts = SplitArchive.partCount(total: estimate, requested: count)
            let names = Compatibility.partNames(archiveName: name, format: format, parts: parts)
            guard parts == count else {
                return String(localized: "Too small for \(count) parts: about \(parts).") + "\n" + names
            }
            return String(localized: "About \(SplitSize.formatBytes(max(1, estimate / Int64(count)))) each for these items.") + "\n" + names
        } apply: { count in
            options.setPartCount(count)
        }
    }

    private var splitEditor: some View {
        let estimate = report.estimatedSize
        // Starts from the size in use, so 700 MB can become 650 MB without retyping the unit.
        let name = archiveName, format = options.format
        return SplitSizeEditor(initial: options.split) { size in
            let parts = size.parts(for: estimate)
            // The second line the editor keeps for its status names what comes out.
            let names = Compatibility.partNames(archiveName: name, format: format, parts: parts)
            return (parts > 1 ? String(localized: "About \(parts) parts for these items.")
                              : String(localized: "These items probably fit in one part.")) + "\n" + names
        } apply: { size in
            options.setSplit(size)
        }
    }

    @ViewBuilder
    private func subject(suffix: String) -> some View {
        if request.roots.count == 1, let root = request.roots.first {
            Text(verbatim: "“\(root)”" + suffix)
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 300)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            // One archive or one per item is part of what the sentence says (#366): "Pack 7 items
            // as a ZIP…" or "Pack each of the 7 items as a ZIP…". Together is the default.
            Token(title: separateArchives ? String(localized: "each of the \(request.roots.count) items")
                                          : String(localized: "\(request.roots.count) items"),
                  suffix: suffix) {
                Button("All in One Archive") { separateArchives = false }
                Button("Each in Its Own Archive") { separateArchives = true }
            }
            .accessibilityLabel(separateArchives ? String(localized: "Each item in its own archive")
                                                 : String(localized: "All items in one archive"))
        }
    }

    private func middle(_ report: PackReport) -> some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            if options.usesPassword { passwordField }
            if options.format == .zip { zipCommentField }
            ReportView(report: report, audience: options.audience,
                       partsNote: separateArchives ? nil : Compatibility.partsNote(for: options, parts: report.parts, archiveName: archiveName),
                       rules: rulesNote(report), preset: presetNote,
                       overrides: $overrides, showDetails: $showDetails, showLeftOut: $showLeftOut)
            moreOptions(report)
                .id(Self.moreOptionsID)
        }
    }

    /// The preset wants something its format can't do (#448): said first, as nobody chose it here.
    private var presetNote: PackReport.Note? {
        guard let preset, options.format == preset.settings.format, let detail = preset.settings.conflictExplanation else { return nil }
        return .init(tone: .caution, title: String(localized: "“\(preset.shortName)” can’t be followed completely"), detail: detail)
    }

    /// What to say about the person's own rules beyond the items they left out (#446).
    private func rulesNote(_ report: PackReport) -> ReportView.RulesNote? {
        if !request.exclusions.isReadable { return .unreadable }
        if isReadingLeftOut { return .reading }
        if options.ignoresExclusions, hasExclusions { return .off }
        if report.isEmptiedByRules { return .nothingLeft }
        return report.emptied.isEmpty ? nil : .someEmpty
    }

    // MARK: Password

    /// Only once the second entry has gone wrong — not while it's still a correct beginning.
    private var showsMismatch: Bool {
        guard password.needsConfirmation, !password.confirmation.isEmpty, password.confirmation != password.value else { return false }
        return !password.value.hasPrefix(password.confirmation) || focus != .confirmation
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                Image(systemName: "key.fill").accessibilityHidden(true).foregroundStyle(.secondary)
                    .frame(width: 18)
                Group {
                    if password.isRevealed {
                        TextField("Password", text: $password.text)
                            .autocorrectionDisabled()
                            .font(.body.monospaced()) // l, 1 and I read apart
                    } else {
                        SecureField("Password", text: $password.text)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($focus, equals: .password)
                .revealsKeyboardFocus(focus == .password)
                .onSubmit { if password.needsConfirmation { focus = .confirmation } }
                suggestButton
            }
            if password.needsConfirmation {
                HStack(spacing: Space.s) {
                    Color.clear.frame(width: 18, height: 1)
                    SecureField("Re-enter Password", text: $password.confirmation)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .focused($focus, equals: .confirmation)
                        .revealsKeyboardFocus(focus == .confirmation)
                    // Same width as Suggest above, so both fields line up end to end.
                    suggestButton.hidden().accessibilityHidden(true)
                }
                .transition(.opacity)
            }
            if showsMismatch {
                Label {
                    Text("Passwords don’t match")
                } icon: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                }
                .font(.callout)
                .padding(.leading, 18 + Space.s)
                .transition(.opacity)
            }
            // The same option, in the same place, as the sheet that asks for a password to open one.
            Toggle("Show password", isOn: Binding(get: { password.isRevealed }, set: { setRevealsPassword($0) }))
                .revealsKeyboardFocus()
                .padding(.leading, 18 + Space.s)
            if !savedPasswords.entries.isEmpty {
                // Dots don't say which one it is, and a preset may have picked it.
                Menu(password.picked.map { String(localized: "Saved Password: \($0.displayName.shortened(to: 32))") }
                     ?? String(localized: "Use Saved Password")) {
                    ForEach(savedPasswords.entries) { entry in
                        Toggle(savedPasswords.title(of: entry), isOn: Binding(get: { password.picked?.id == entry.id },
                                                                              set: { _ in useSavedPassword(entry) }))
                            .help(entry.identity.path)
                            .accessibilityHint(entry.identity.path)
                    }
                }
                .revealsKeyboardFocus()
                .padding(.leading, 18 + Space.s)
            }
            if let note = password.note {
                Label {
                    switch note {
                    case .unreadable: Text("Couldn’t read that password from Keychain.")
                    case .removed(let archive): Text("The saved password for “\(archive)” was removed. Enter a password to use instead.")
                    case .removedFromPreset: Text("The saved password this preset uses was removed. Enter a password to use instead.")
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 18 + Space.s)
            }
        }
        .onAppear { savedPasswords.load() }
        .animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion), value: password.needsConfirmation)
        .animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion), value: showsMismatch)
        // Slides down from the sentence that asked for it; goes faster than it came.
        .transition(AnyTransition.asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)),
                                removal: .opacity.animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.exit, reduceMotion: reduceMotion))))
    }

    private func useSavedPassword(_ entry: ArchivePasswordEntry) {
        password.pick(entry, from: savedPasswords)
        if password.note != .unreadable { focus = .password }
    }

    /// Another window saved or removed a password: one picked here stays right, or is taken out and
    /// the field asks for one.
    private func followSavedPassword() {
        if !password.follow(savedPasswords) { focus = .password }
    }

    /// Asked right before packing, more than once: choosing a folder can take a while.
    private func canUsePassword(for options: PackOptions) -> Bool {
        guard options.usesPassword, !password.isReady(for: options, checking: savedPasswords) else { return true }
        focus = .password
        return false
    }

    private var suggestButton: some View {
        Button("Suggest") {
            password.suggest(Self.suggestedPassword())
            focus = .password
        }
        .controlSize(.large)
        .revealsKeyboardFocus()
    }

    private func setRevealsPassword(_ reveals: Bool) {
        Composition.finish()
        password.reveal(reveals)
        // Swapping the secure field for a plain one would otherwise drop the caret.
        focus = .password
    }

    /// Shown only for ZIP, including one 7-Zip writes as ZIP64. Other formats have no field.
    private var zipCommentField: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Comment")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            // No placeholder: the label is right above.
            TextField(text: $archiveComment, prompt: nil, axis: .vertical) { EmptyView() }
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity)
                .focused($focus, equals: .comment)
                .revealsKeyboardFocus(focus == .comment)
                .accessibilityLabel(Text("Archive comment"))
            caption(String(localized: "Stored in the ZIP and shown in Archive Info. Leave blank to omit it.",
                           comment: "Pack sheet. Caption for the optional ZIP archive comment."))
            if ArchiveComment.plain(archiveComment).utf8.count > ZipComment.maximumLength {
                caption(String(localized: "A ZIP comment holds at most 65,535 bytes. Only the beginning is stored.",
                               comment: "Pack sheet. Shown when the ZIP comment is longer than the format allows."))
            }
        }
    }

    // MARK: More options

    private var levelCaption: String {
        guard options.format.isCompressed else { return String(localized: "A TAR collects files without compressing them.") }
        if options.format == .tarZst, options.level == .store {
            // zstd has no stored mode (Zstd.level(for:)), so say what Store means here.
            return String(localized: "Zstandard always compresses; Store uses its fastest level.")
        }
        return options.level.detail
    }

    /// One fact in More Options' closed heading. `planned` is something that will happen after
    /// packing (checking the archive): a dotted check, so it never reads as the filled check of a
    /// pack that was verified. `changed` is something Reset would undo, marked as in the open rows.
    private struct SummaryItem: Identifiable {
        enum Mark { case none, planned, changed }
        let text: String
        var mark = Mark.none
        var id: String { text }
    }

    /// What More Options is set to, so a closed section still says what it holds. Compression
    /// always; a planned check while it's on; then every choice that differs from the purpose, or
    /// from the preset, last and marked, so the heading reads "usual, usual, changed, changed — Reset". The
    /// password goes without saying (the sentence has it); the part size is named only when it's
    /// one Reset would change.
    private var summaryItems: [SummaryItem] {
        let defaults = usualOptions
        var usual = [SummaryItem(text: compressionSummary)]
        var changed: [SummaryItem] = []
        func add(_ text: String, changed isChanged: Bool, otherwise mark: SummaryItem.Mark = .none) {
            if isChanged { changed.append(.init(text: text, mark: .changed)) } else { usual.append(.init(text: text, mark: mark)) }
        }
        if options.verify {
            add(String(localized: "Will verify archive contents"), changed: options.verify != defaults.verify, otherwise: .planned)
        } else if defaults.verify {
            add(String(localized: "Won’t verify archive contents"), changed: true)
        }
        if options.format == .dmg {
            add(options.diskImageFilesystem.title, changed: options.diskImageFilesystem != defaults.diskImageFilesystem)
        }
        if options.partCount != defaults.partCount || options.split != defaults.split {
            add(options.splitPhrase.sentenceCased, changed: true)
        }
        if options.format == .dmg {
            if options.diskImageApplicationsLink != defaults.diskImageApplicationsLink {
                add(options.diskImageApplicationsLink ? String(localized: "Applications shortcut")
                                                      : String(localized: "No Applications shortcut"), changed: true)
            }
            if options.diskImageFinderChrome != defaults.diskImageFinderChrome {
                add(options.diskImageFinderChrome ? String(localized: "Finder window layout")
                                                  : String(localized: "No Finder window layout"), changed: true)
            }
        }
        // A preset's own exceptions are named too, without the mark: they're as saved, not changed.
        if changesHelperFiles || options.dropsMacHelperFiles != options.audience.dropsMacHelperFiles {
            add(options.dropsMacHelperFiles
                ? String(localized: "Finder support files omitted")
                : String(localized: "Finder support files included"), changed: changesHelperFiles)
        }
        if changesMacMetadata || (options.format == .zip && options.effectiveKeepsMacMetadata != options.audience.keepsMacMetadata) {
            add(options.effectiveKeepsMacMetadata
                ? String(localized: "Finder tags and attributes kept")
                : String(localized: "Finder tags and attributes omitted"), changed: changesMacMetadata)
        }
        if hasExclusions, options.ignoresExclusions || changesRules {
            add(options.ignoresExclusions ? String(localized: "Your rules are off") : String(localized: "Your rules are on"),
                changed: changesRules)
        }
        if options.format == .sevenZip, options.usesPassword, !options.encryptFilenames || changesFileNames {
            add(options.encryptFilenames ? String(localized: "File names hidden") : String(localized: "File names visible"),
                changed: changesFileNames)
        }
        if let threads = options.threads {
            add(threads == 1 ? String(localized: "1 CPU thread") : String(localized: "\(threads) CPU threads"),
                changed: threads != defaults.threads)
        }
        return usual + changed
    }

    /// The same facts as one line, for the accessibility label.
    private var optionsSummary: String {
        summaryItems.map(\.text).joined(separator: " · ")
    }

    // MARK: Changed from the usual

    /// The preset this archive is still like enough to compare with: once it's for someone else, the
    /// usual choices are that purpose's.
    private var comparedPreset: PackPreset? { preset.flatMap { $0.settings.audience == options.audience ? $0 : nil } }

    /// What Reset would bring back: the preset's choices, or the purpose's from Settings. Changes in
    /// this job remain local.
    private var usualOptions: PackOptions {
        var usual = options
        guard let settings = comparedPreset?.settings else {
            usual.resetToPurposeDefaults()
            return usual
        }
        settings.applyDetails(to: &usual)
        usual.level = !usual.format.isCompressed ? .store
            : settings.format.isCompressed ? settings.level : PackPreferences.level(for: usual.audience)
        return usual
    }

    private var changesHelperFiles: Bool { options.dropsMacHelperFiles != usualOptions.dropsMacHelperFiles }

    private var changesMacMetadata: Bool {
        options.format == .zip && options.effectiveKeepsMacMetadata != usualOptions.effectiveKeepsMacMetadata
    }

    private var changesRules: Bool { hasExclusions && options.ignoresExclusions != usualOptions.ignoresExclusions }

    private var changesFileNames: Bool {
        options.format == .sevenZip && options.usesPassword && options.encryptFilenames != usualOptions.encryptFilenames
    }

    /// Something in More Options does other than the usual. Compared by what it does, so a choice
    /// the current format ignores (file-name encryption for a ZIP) doesn't count.
    private var isCustomized: Bool {
        let defaults = usualOptions
        return options.level != defaults.level
            || options.verify != defaults.verify
            || options.split != defaults.split
            || options.partCount != defaults.partCount
            || changesHelperFiles
            || changesMacMetadata
            || changesRules
            || changesFileNames
            || (cpuLimit.isCustom && (defaults.threads == nil || cpuLimit.overrideValue(available: availableCores) != defaults.threads))
            || options.diskImageFilesystem != defaults.diskImageFilesystem
            || options.diskImageApplicationsLink != defaults.diskImageApplicationsLink
            || options.diskImageFinderChrome != defaults.diskImageFinderChrome
    }

    /// Checkboxes for a purpose's defaults show what will happen; `PackOptions` decides what to store.
    private var includesHelperFiles: Binding<Bool> {
        Binding(get: { !options.dropsMacHelperFiles }, set: { options.setIncludesMacHelperFiles($0) })
    }

    private var storesMacMetadata: Binding<Bool> {
        Binding(get: { options.effectiveKeepsMacMetadata }, set: { options.setKeepsMacMetadata($0) })
    }

    private var compressionSummary: String {
        if options.format == .tarZst, options.level == .store {
            return String(localized: "\(CompressionLevel.fastest.title) compression") // zstd has no stored mode
        }
        guard options.format.isCompressed, options.level != .store else { return String(localized: "No compression") }
        return String(localized: "\(options.level.title) compression")
    }

    /// How many parts, beside the menu that sets their size. Their names and what opening them
    /// takes are in the report, which says what the whole sentence will do.
    private func splitCaption(_ report: PackReport) -> String? {
        guard options.format.supportsSplit else {
            return String(localized: "A \(options.format.displayName) is always one file")
        }
        guard options.isSplit else { return nil }
        if separateArchives { return String(localized: "Splitting applies to each archive.") }
        if let count = options.partCount, report.parts < count {
            return String(localized: "Too small for \(count) parts: about \(report.parts).")
        }
        if options.partCount != nil { return String(localized: "Cut once the archive is made, nearly equal in size.") }
        return report.parts > 1 ? String(localized: "About \(report.parts) parts for these items.")
                                : String(localized: "These items probably fit in one part.")
    }

    private var passwordCaption: String {
        guard options.format.supportsPassword else {
            return String(localized: "\(options.format.displayName) can’t be password-protected. Choose ZIP or 7Z to add one.")
        }
        guard options.usesPassword else { return String(localized: "Anyone with the file can open it and see the names inside.") }
        if options.format == .sevenZip {
            return options.encryptFilenames
                ? String(localized: "File names are hidden until the password is entered.")
                : String(localized: "File names stay visible; only the contents need the password.")
        }
        if options.format == .dmg { return String(localized: "File names are hidden until the password is entered.") }
        return String(localized: "File names stay visible without the password.")
    }

    /// Grouped by what each choice is about: what comes out (size, parts, checking), what a disk
    /// image looks like, who can read the names, what a Mac adds, and how hard the Mac works.
    /// Something people expect that a format can't do says why (a DMG is one file, a TAR has no
    /// password); a choice that only exists with one format (DMG layout, ZIP metadata, 7Z name
    /// encryption with a password) appears only with it.
    private func moreOptions(_ report: PackReport) -> some View {
        // Closed, the facts sit under the title, lined up with it, so the disclosure triangle stays
        // on the title's line however many lines the facts take.
        VStack(alignment: .leading, spacing: Space.xs) {
            moreOptionsGroup(report)
            if !showMore {
                summary
                    .padding(.leading, titleInset)
                    .contentShape(.rect)
                    .onTapGesture {
                        withAnimation(Motion.presence(true, reduceMotion: reduceMotion)) { showMore = true }
                    }
            }
        }
        .font(.callout)
        .coordinateSpace(.named(Self.moreOptionsID))
    }

    private func moreOptionsGroup(_ report: PackReport) -> some View {
        // Keep the header's custom ring outside the expanded content. Applying it to the
        // entire DisclosureGroup suppresses the children's native rings and makes every
        // Tab stop look like the same large focused group.
        VStack(alignment: .leading, spacing: 0) {
            DisclosureGroup(isExpanded: $showMore.keyboardAware) {
                EmptyView()
            } label: {
                // Full-strength title, and the current settings beside it while closed: the section is
                // easy to find and says whether it's worth opening. The whole line opens it.
                Text("More Options")
                    .fontWeight(.medium)
                    .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named(Self.moreOptionsID)).minX }) { titleInset = $0 }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                    .onTapGesture {
                        withAnimation(Motion.presence(!showMore, reduceMotion: reduceMotion)) { showMore.toggle() }
                    }
            }
            .font(.callout)
            .focusRing(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            if showMore {
                moreOptionsContent(report)
            }
        }
    }

    private func moreOptionsContent(_ report: PackReport) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Space.m, verticalSpacing: Space.l) {
            configurationRows
            groupDivider
            optionRow("Compression") {
                Picker("Compression", selection: levelBinding) {
                    ForEach(CompressionLevel.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .revealsKeyboardFocus()
                .fixedSize()
                .disabled(!options.format.isCompressed)
                caption(levelCaption)
            }
            // The same choices as the sentence's last words, bound to the same state.
            optionRow("Split archives") {
                if options.format.supportsSplit {
                    PackSplitPicker(options: $options) { editingSplit = .options } editCount: { editingCount = .options }
                        .revealsKeyboardFocus()
                    .popover(isPresented: isEditingSplit(from: .options), arrowEdge: .trailing) { splitEditor }
                    .popover(isPresented: isEditingCount(from: .options), arrowEdge: .trailing) { countEditor }
                } else {
                    Text(SplitSize.none.phrase.sentenceCased)
                }
                if let text = splitCaption(report) { caption(text) }
            }
            optionRow("Verify") {
                Toggle("Verify archive contents after packing", isOn: $options.verify)
                    .revealsKeyboardFocus()
                caption(String(localized: "Reads back the new archive to check its contents. Takes extra time; does not scan for malware."))
            }

            if options.format == .dmg {
                groupDivider
                optionRow("Disk format") {
                    Picker("Disk format", selection: $options.diskImageFilesystem) {
                        ForEach(DiskImageFilesystem.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .revealsKeyboardFocus()
                    .fixedSize()
                    caption(options.diskImageFilesystem.detail)
                }
                optionRow("Layout") {
                    // Each caption stays with its own checkbox; the pairs sit further apart than
                    // a checkbox and its caption, closer than two rows.
                    VStack(alignment: .leading, spacing: Space.m) {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Toggle("Applications shortcut", isOn: $options.diskImageApplicationsLink)
                                .revealsKeyboardFocus()
                            caption(String(localized: "Adds a link to /Applications so people can drag apps in Finder."))
                        }
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Toggle("Finder window layout", isOn: $options.diskImageFinderChrome)
                                .revealsKeyboardFocus()
                            caption(String(localized: "Adds icon positions, a solid window background, and a volume icon when an app icon is available, without mounting."))
                        }
                    }
                }
            }

            groupDivider
            // Who can see what. The password itself is chosen in the sentence; this says what it covers.
            optionRow("Encryption") {
                if options.format == .sevenZip, options.usesPassword {
                    Toggle("Encrypt file names", isOn: $options.encryptFilenames)
                        .revealsKeyboardFocus()
                }
                caption(passwordCaption)
            }

            groupDivider
            if hasExclusions {
                optionRow("Your rules") {
                    Toggle("Leave out items that match your rules", isOn: Binding(
                        get: { !options.ignoresExclusions }, set: { options.ignoresExclusions = !$0 }
                    ))
                    .revealsKeyboardFocus()
                    caption(String(localized: "The rules are in Settings › Packing. This choice is for this archive only."))
                }
            }
            optionRow("Mac support files") {
                Toggle("Include .DS_Store and other Finder files", isOn: includesHelperFiles)
                    .revealsKeyboardFocus()
                if changesHelperFiles { changedCaption }
            }
            if options.format == .zip {
                optionRow("Mac metadata") {
                    Toggle("Store Finder tags and extended attributes", isOn: storesMacMetadata)
                        .revealsKeyboardFocus()
                    caption(String(localized: "They travel in a “__MACOSX” folder that a Mac reads back when extracting."))
                    if changesMacMetadata { changedCaption }
                }
            }

            groupDivider
            // The field's own range sits beside it ("of 8"), so the caption can say why someone
            // would change it; that it's a ceiling some formats stay under goes in the tooltip.
            optionRow("CPU threads") {
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    TextField("CPU threads", text: Binding(get: { cpuLimit.text }, set: { cpuLimit.edit($0) }),
                              prompt: Text(verbatim: "1–\(availableCores)"))
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 60)
                        .accessibilityLabel(Text("CPU threads"))
                        .help(String(localized: "Packing uses at most this many at once. Some formats use fewer."))
                        .revealsKeyboardFocus()
                    Text("of \(availableCores)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                caption(String(localized: "Use fewer to keep your Mac responsive while it packs."))
            }

            // Open, Reset sits under the rows it puts back, with its reach in words rather than
            // only in a tooltip: these choices, this archive; compression and Settings stay.
            if isCustomized {
                groupDivider
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    VStack(alignment: .leading, spacing: Space.xs) {
                        resetButton.revealsKeyboardFocus()
                        caption(comparedPreset.map { String(localized: "Puts back what “\($0.shortName)” has saved, for this archive only.") }
                            ?? String(localized: "Puts back the usual choices for \(options.audience.phrase), for this archive only. Compression stays as you set it, and Settings don’t change."))
                    }
                }
                .transition(.opacity)
            }

            // The way to a first preset. Once there is one, the line above the sentence has this.
            if presets.isEmpty, presets.isReadable, preset == nil {
                groupDivider
                optionRow("Preset") {
                    Button("Save as Preset…") { isSavingPreset = true }
                        .revealsKeyboardFocus()
                        .disabled(!canSavePreset)
                    caption(String(localized: "Keeps these choices under a name, to pick for other archives."))
                }
            }
        }
        .padding(.top, Space.m)
        .padding(.leading, Space.xs)
        .padding(.leading, titleInset)
    }

    /// The closed heading's facts, wrapping whole (never cut off: the changed ones come last and
    /// are the ones worth reading), with Reset straight after the changed ones it undoes.
    private var summary: some View {
        let items = summaryItems
        let label = String(localized: "Set to \(optionsSummary)")
        return FlowLayout(spacing: Space.s, lineSpacing: Space.xs) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                summaryItem(item, isLast: index == items.count - 1)
                    // One spoken line for the facts, as before; Reset stays its own button.
                    .accessibilityHidden(index > 0)
                    .modifier(SpokenAs(label: index == 0 ? label : nil))
            }
            // Only while something differs: a Reset that's always there says nothing.
            if isCustomized { resetButton.revealsKeyboardFocus() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summaryItem(_ item: SummaryItem, isLast: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            switch item.mark {
            case .none: EmptyView()
            case .planned:
                // Hollow: it hasn't happened yet. The finished pack shows the filled check.
                Image(systemName: "checkmark.circle.dotted")
                    .foregroundStyle(.secondary)
            case .changed:
                Image(systemName: "pencil.circle.fill")
                    .foregroundStyle(.accentText)
            }
            // Each fact keeps its words together, so a line never starts at "CPU threads".
            Text(verbatim: item.text.replacingOccurrences(of: " ", with: "\u{00A0}") + (isLast ? "" : " ·"))
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    /// Short and in the sentence's amber, like the other words here that change things.
    private var resetButton: some View {
        Button {
            options = usualOptions
            cpuLimit = CPUCoreLimitInput(threads: options.threads, inherited: inheritedThreadLimit, available: availableCores)
        } label: {
            Label("Reset These Options", systemImage: "arrow.uturn.backward")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.accentText)
        .fixedSize()
        .help(resetHelp)
        .accessibilityLabel(String(localized: "Reset More Options"))
        .accessibilityHint(resetHelp)
        .transition(.opacity)
    }

    private var resetHelp: String {
        comparedPreset.map { String(localized: "Go back to what “\($0.shortName)” has saved") }
            ?? String(localized: "Go back to the usual choices for \(options.audience.phrase)")
    }

    /// Between groups: a hairline across both columns, inside the grid's own spacing.
    private var groupDivider: some View {
        Divider().gridCellUnsizedAxes(.horizontal)
    }

    /// Under a purpose choice someone changed: what Reset would undo.
    private var changedCaption: some View {
        Label {
            Text(comparedPreset.map { String(localized: "Changed from “\($0.shortName)”.") }
                ?? String(localized: "Changed from the usual choice for \(options.audience.phrase)."))
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "pencil.circle.fill").foregroundStyle(.accentText).accessibilityHidden(true)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var availableCores: Int { max(1, ProcessInfo.processInfo.activeProcessorCount) }

    private var inheritedThreadLimit: Int? {
        globalCPUCores > 0 ? min(globalCPUCores, availableCores) : nil
    }

    private func optionRow(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            VStack(alignment: .leading, spacing: Space.xs) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var levelBinding: Binding<CompressionLevel> {
        Binding(get: { options.level }, set: { options.level = $0 })
    }

    // MARK: Direct configuration

    /// The sentence is the primary route. These controls edit the same state, with all formats
    /// available and no implicit change of recipient policy when an advanced format is chosen.
    @ViewBuilder private var configurationRows: some View {
        optionRow("Format") {
            Picker("Format", selection: Binding(get: { options.format }, set: { options.setCustomFormat($0) })) {
                ForEach(PackFormat.allCases) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .revealsKeyboardFocus()
            .fixedSize()
        }
        optionRow("For") {
            Picker("For", selection: Binding(get: { options.audience }, set: { setAudience($0) })) {
                ForEach(Audience.allCases) { Text($0.phrase.sentenceCased).tag($0) }
            }
            .labelsHidden()
            .revealsKeyboardFocus()
            .fixedSize()
        }
        optionRow("Password") {
            Picker("Password", selection: $options.usesPassword) {
                Text("Without a password").tag(false)
                Text("With a password").tag(true)
            }
            .labelsHidden()
            .revealsKeyboardFocus()
            .fixedSize()
            .disabled(!options.format.supportsPassword)
            if !options.format.supportsPassword {
                caption(String(localized: "\(options.format.displayName) can’t be password-protected"))
            }
        }
        optionRow("Where") {
            if let directory = openFolder ?? request.directory {
                HStack(spacing: Space.xs) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: directory.path))
                        .resizable()
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                    Text(verbatim: FileManager.default.displayName(atPath: directory.path))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(directory.path)
                caption(openFolder != nil ? String(localized: "Packing starts without asking again.")
                                            : String(localized: "Suggested. You’ll confirm the folder next."))
            } else {
                Text("You’ll choose a folder next.")
                    .foregroundStyle(.secondary)
            }
        }
    }


    // MARK: Footer

    /// The chosen side of a neutral switch on the sheet's plain background: the grey macOS gives it
    /// in an inactive window. `controlColor`, which Glance's switch uses on glass, is white on white
    /// here, so the other side looked chosen.
    private static let chosenSegment = Color(nsColor: NSColor(name: nil) { appearance in
        NSColor(white: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.35 : 0.78, alpha: 1)
    })

    /// What the archive is called and, for several items, whether there's one archive or one for
    /// each. The sentence's first menu says the same (#366), but nothing about "7 items" tells
    /// people that choice is in it, so it's also here, in the open, where its result is named.
    private var saveRow: some View {
        HStack(spacing: Space.s) {
            if separateArchives { separateNamesRow } else { nameRow }
            if request.roots.count > 1 {
                Spacer(minLength: Space.s)
                Picker("Archives to make", selection: $separateArchives) {
                    Text("One Archive").tag(false)
                    Text("One per Item").tag(true)
                }
                .pickerStyle(.segmented)
                // Neutral, so the accent stays with Pack… (#497).
                .tint(Self.chosenSegment)
                .labelsHidden()
                .revealsKeyboardFocus()
                .fixedSize()
                .layoutPriority(1)
            }
        }
        .frame(minHeight: 24) // the name field's height, so the window keeps its size
    }

    private var nameRow: some View {
        HStack(spacing: Space.s) {
            Text("Save as")
                .foregroundStyle(.secondary)
            HStack(spacing: Space.xs) {
                TextField("Name", text: $nameField.text)
                    .textFieldStyle(.roundedBorder)
                    // Gives way to the switch beside it rather than pushing it out.
                    .frame(minWidth: 120, maxWidth: 220)
                Text("." + options.format.fileExtension)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize() // ".tar.zst" wrapped after "tar."
                    .contentTransition(.opacity)
            }
            if archiveName != name.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                Text("→ \(archiveName)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("Characters \(options.audience.phrase) don’t allow are replaced.")
            }
        }
    }

    /// Separate packing has no one name to type. The row lists each archive's name — uniquified
    /// when the suggested folder is already known — at the same height as the field it stands in
    /// for, so the footer doesn't move. The help tag lists every name.
    private var separateNamesRow: some View {
        let names = request.separateNames(audience: options.audience, format: options.format, naming: naming, in: openFolder)
            .map { "“\($0).\(options.format.fileExtension)”" }
        func list(_ count: Int) -> Text {
            let shown = names.prefix(count).joined(separator: String(localized: "list.separator", defaultValue: ", ",
                                                                     comment: "Between names in a short list (Chinese uses 、)."))
            let rest = names.count - min(count, names.count)
            return Text(rest > 0 ? String(localized: "\(shown) and \(rest) more") : shown)
        }
        return HStack(spacing: Space.s) {
            Text("Save as")
                .foregroundStyle(.secondary)
            // One name whole says more than two run together around an ellipsis.
            ViewThatFits(in: .horizontal) {
                list(2)
                list(1)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .help(names.joined(separator: "\n"))
        }
        .frame(minHeight: 22)
        .accessibilityElement(children: .combine)
    }

    private func footer(_ report: PackReport) -> some View {
        HStack {
            // Said as an estimate, in words: the size depends on how well these files compress.
            Text(separateArchives ? String(localized: "\(request.roots.count) archives, about \(report.estimatedSize.bytes) in all")
                                  : estimateText(report))
                .font(.callout)
                .foregroundStyle(.secondary)
                .liveNumber()
                .help(String(localized: "An estimate from how well files like these usually compress."))
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
            // The ellipsis is the folder panel's: with a preset's folder at hand, nothing is asked.
            Button(openFolder == nil ? "Pack…" : "Pack", action: pack)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(isChoosing || app.packing.isRunning || !cpuLimit.isValid(available: availableCores) || (!separateArchives && report.included.isEmpty) || report.isEmptiedByRules || isReadingLeftOut || (options.usesPassword && !password.isUsable(for: options)))
        }
    }

    private func estimateText(_ report: PackReport) -> String {
        let size = report.estimatedSize.bytes
        return report.parts > 1 ? String(localized: "About \(size) in \(report.parts) parts")
                                : String(localized: "About \(size)")
    }

    // MARK: Actions

    private func restore() {
        defer {
            cpuLimit = CPUCoreLimitInput(threads: options.threads, inherited: inheritedThreadLimit, available: availableCores)
            // Design review: -StowPackCPUText <text> types that into the CPU field; "none" clears it
            // (an empty launch argument never arrives).
            if let text = UserDefaults.standard.string(forKey: "StowPackCPUText") { cpuLimit.edit(text == "none" ? "" : text) }
            // Design review (#395): -StowPackComment <text> fills the ZIP comment ("\n" for a new line).
            if let text = UserDefaults.standard.string(forKey: "StowPackComment") {
                archiveComment = text.replacingOccurrences(of: "\\n", with: "\n")
            }
        }
        if let configuration = draft?.configuration {
            options = configuration.options
            nameField = configuration.nameField ?? PackNameField(for: request)
            // Renamed in the draft's title since: that's the name people typed.
            nameField.text = request.suggestedName
            preset = configuration.preset
            naming = configuration.naming
            setFolder(configuration.folder)
            if let format = request.initialFormat, format != options.format {
                options.setCustomFormat(format)
            }
            overrides = configuration.overrides
            archiveComment = configuration.archiveComment
            password.reveal(SettingsKeys.flag(SettingsKeys.showPassword))
            password.follow(preset: preset?.passwordReference, after: nil, from: savedPasswords)
            return
        }
        nameField = PackNameField(for: request)
        options = PackPreferences.options(initialFormat: request.initialFormat)
        // Settings › Passwords: visible by default also lets Chinese and Japanese input methods work.
        // Before the preset, whose saved password isn't put on screen by it.
        password.reveal(SettingsKeys.flag(SettingsKeys.showPassword))
        if let id = request.preset { start(with: id) }
        // Design review: -StowPackDetails YES opens both disclosures.
        if UserDefaults.standard.bool(forKey: "StowPackDetails") { showDetails = true; showLeftOut = true; showMore = true }
        // Design review: -StowPackPassword YES starts with "with a password" (formats that allow one).
        if UserDefaults.standard.bool(forKey: "StowPackPassword"), options.format.supportsPassword { options.usesPassword = true }
        // Design review: -StowPackPasswordReview mismatch|shown fills in a sample password in that state;
        // removed shows a saved one that's gone.
        switch UserDefaults.standard.string(forKey: "StowPackPasswordReview") {
        case "mismatch": password.text = "harbor-sample"; password.confirmation = "harbor-smaple"
        case "shown": password.text = "harbor-sample"; setRevealsPassword(true)
        case "removed": password.showRemovedForDemo("Harbor Rebrand Handoff.zip")
        default: break
        }
        // Design review: -StowPackMore YES opens More Options alone; -StowPackChanged YES changes two
        // choices from the purpose (support files, CPU threads); -StowPackParts 5 splits in five parts;
        // -StowPackCountEditor sentence|options opens Number of Parts…; -StowPackSplitEditor sentence|options
        // opens the part-size editor from that control once the sheet is up.
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "StowPackMore") { showMore = true }
        // Design review (#448): -StowPackPreset 1 picks the first saved preset, -StowPackSavePreset YES opens New Preset.
        let saved = PackPresets.load().presets, number = defaults.integer(forKey: "StowPackPreset")
        if saved.indices.contains(number - 1) { choose(saved[number - 1]) }
        if defaults.bool(forKey: "StowPackSavePreset") {
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                isSavingPreset = true
            }
        }
        // Design review (#446): -StowPackIgnoreRules YES turns the person's rules off for this archive.
        if defaults.bool(forKey: "StowPackIgnoreRules") { options.ignoresExclusions = true }
        // Design review (#366): -StowPackSeparate YES packs each item into its own archive.
        if defaults.bool(forKey: "StowPackSeparate"), request.roots.count > 1 { separateArchives = true }
        if defaults.bool(forKey: "StowPackChanged") {
            options.includeMacHelperFiles = options.audience.dropsMacHelperFiles
            options.threads = min(2, ProcessInfo.processInfo.activeProcessorCount)
        }
        // Design review (#322): `-StowPackParts 5` uses five parts; `-StowPackCountEditor sentence|options` opens its editor.
        if defaults.integer(forKey: "StowPackParts") > 0 { options.setPartCount(defaults.integer(forKey: "StowPackParts")) }
        if let anchor = defaults.string(forKey: "StowPackCountEditor") {
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                editingCount = anchor == "options" ? .options : .sentence
            }
        }
        if let anchor = defaults.string(forKey: "StowPackSplitEditor") {
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                editingSplit = anchor == "options" ? .options : .sentence
            }
        }
    }

    private func setAudience(_ audience: Audience) {
        PackPreferences.applyDefaults(to: &options, for: audience)
    }

    /// What the draft's next Pack window starts from.
    private var configuration: ArchiveDraft.Configuration {
        .init(options: options, name: name, overrides: overrides, archiveComment: archiveComment,
              preset: preset, naming: naming, nameField: nameField, folder: folder)
    }

    private func pack() {
        Composition.finish()
        guard cpuLimit.isValid(available: availableCores), canUsePassword(for: options) else { return }
        // Recheck at dispatch as well as disabling the button; never run with stale valid input.
        options.threads = cpuLimit.overrideValue(available: availableCores)
        let combinedName = archiveName
        let format = options.format
        let fileName = combinedName + "." + format.fileExtension
        guard !request.isSample else {
            app.packing.simulate(name: fileName)
            dismiss()
            return
        }
        let separate = separateArchives
        let packed = packed, options = options, comment = archiveComment, report = report
        let overrides = overrides, threads = inheritedThreadLimit, naming = naming
        isChoosing = true
        Task {
            defer { isChoosing = false }
            guard let (destination, access) = await destination(for: fileName, separate: separate) else { return }
            if let directory = request.cleanupDirectory {
                let source = directory.resolvingSymlinksInPath().standardizedFileURL.path
                let target = destination.resolvingSymlinksInPath().standardizedFileURL.path
                guard !PathParts.contains(target, in: source) else {
                    _ = await Prompts.explain(Failure(
                        String(localized: "Choose a folder outside the temporary source."),
                        advice: String(localized: "The temporary source is removed after packing."),
                        code: ErrorCode(.pack, .unknown)))
                    return
                }
            }
            var plan = PackPlan(request: packed, options: options, comment: comment, overrides: overrides,
                                threads: threads, name: combinedName, naming: naming, destination: destination, access: access)
            if !separate, !ArchiveCreation.existing(named: combinedName, format: format, in: destination).isEmpty {
                var free = 2
                while !ArchiveCreation.existing(named: "\(combinedName) \(free)", format: format, in: destination).isEmpty { free += 1 }
                guard let choice = await PackDestination.resolveConflict(
                    fileName: fileName, keepBothName: "\(combinedName) \(free).\(format.fileExtension)", in: destination
                ) else { return }
                plan.conflict = choice
            }
            var report: PackReport? = report
            if let draft {
                guard let files = await draft.reviewed(plan.request.files) else {
                    // The draft's window says what's gone.
                    if draft.problem != nil { dismiss() }
                    return
                }
                if files != plan.request.files {
                    plan.request.files = files
                    report = nil
                }
            }
            // The saved password can have been replaced or removed while the folder was being chosen.
            guard canUsePassword(for: options) else { return }
            plan.password = password.value
            guard !app.packing.isRunning else { return }
            // A preset says who it's for itself; one used now and then doesn't change what the next
            // Pack window starts with.
            if preset == nil { PackPreferences.rememberAudience(options.audience) }
            draft?.beganSaving()
            let finished: (Result<[URL], Error>) -> Void = { result in
                draft?.finishedSaving(result)
                if case .success(let urls) = result, draft != nil { didCreate(urls) }
            }
            if separate {
                app.packing.startSeparate(plan.separateJobs(), cleanupDirectory: request.cleanupDirectory,
                                          cleanupOnlyOnSuccess: request.cleanupOnlyOnSuccess, completion: finished)
            } else {
                app.packing.start(plan.job(report), allowsRetry: draft == nil, completion: finished)
            }
            dismiss()
        }
    }

    /// The preset's folder, if it can still be used at this moment, or the one people choose now.
    /// Nil when they cancel. Nothing else ever stands in for a folder that can't be reached.
    private func destination(for fileName: String, separate: Bool) async -> (URL, PackDestinationAccess?)? {
        var message = separate ? String(localized: "Choose where to save the separate archives.") : nil
        if let folder {
            // A disk can have been ejected since the sheet opened.
            setFolder(folder)
            if let folderAccess { return (folderAccess.folder, folderAccess) }
            message = String(localized: "“\(folder.name)” isn’t available. Choose where to save “\(fileName)”.")
        }
        let severalFolders = GatherDestination.sources(of: request.origins).count > 1
        guard let chosen = await PackDestination.choose(for: fileName, startingAt: request.directory,
                                                        severalFolders: severalFolders, message: message) else { return nil }
        guard let folder else {
            GatherDestination.remember(chosen, for: request.origins)
            return (chosen, nil)
        }
        // The very folder that couldn't be reached: allowed again, so the preset has it back.
        if chosen.standardizedFileURL.path == folder.path, let renewed = try? PackPreset.Destination(remembering: chosen) {
            renewFolder(renewed)
        }
        return (chosen, nil)
    }

    static func suggestedPassword() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return (0..<4).map { _ in String((0..<4).map { _ in alphabet.randomElement()! }) }.joined(separator: "-")
    }
}

/// Whether a scroll view has content past its top or bottom edge.
private struct ScrollEdges: Equatable {
    var above = false
    var below = false

    init() {}

    init(_ geometry: ScrollGeometry) {
        above = geometry.contentOffset.y > 1
        below = geometry.contentOffset.y + geometry.containerSize.height < geometry.contentSize.height - 1
    }
}

/// Speaks a view as one static text with `label`; does nothing without one.
private struct SpokenAs: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityAddTraits(.isStaticText)
        } else {
            content
        }
    }
}

/// A sentence word you can change. Looks like text, behaves like a menu. The new-archive draft's
/// heading uses it for the extension, so the format reads the same way there.
struct Token<Items: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    private var contrastStyle: ContrastStyle { .resolve(contrast) }
    let title: String
    var suffix = ""
    var isEnabled = true
    var disabledHelp = ""
    @ViewBuilder let items: () -> Items
    @State private var isHovering = false
    @Environment(\.reducesMotion) private var reduceMotion

    var body: some View {
        if isEnabled {
            // Punctuation sits against the chip's edge in sentence colour (-2 takes up the glyph's own
            // left margin); being in the same row, it wraps with the chip and never starts a line.
            HStack(spacing: -2) {
                menu
                if !suffix.isEmpty { Text(suffix) }
            }
        } else {
            fixed
        }
    }

    private var menu: some View {
        Menu {
            items()
        } label: {
            // The small chevron is the Mac's pull-down cue: it says "this word is a menu" without
            // a hover. It stays put while the word beside it blurs over to the new choice.
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(title)
                    .fontWeight(.semibold)
                    .id(title)
                    // Blur-replace scales a little, so Reduce Motion gets the cross-fade alone.
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
                Image(systemName: "chevron.down")
                    .font(.footnote.weight(.bold))
                    .opacity(contrastStyle.increased ? 1 : 0.6)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.accentText)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.leading, 6)
        .padding(.trailing, 5)
        .padding(.vertical, 1)
        .background(.tint.opacity(isHovering ? 0.16 : 0.08), in: .rect(cornerRadius: 6))
        .onHover { isHovering = $0 }
        .help(String(localized: "Click to change"))
    }

    /// A word this format decides ("as one file" for a DMG): plain sentence text, not a faded
    /// button, with its punctuation attached in the same colour. The reason is in the tooltip
    /// and spoken after it.
    private var fixed: some View {
        Text(title + suffix)
            .foregroundStyle(contrastStyle.increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .id(title)
            .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
            .fixedSize()
            .help(disabledHelp)
            .accessibilityHint(disabledHelp)
    }
}

private struct ReportView: View {
    @Environment(\.colorSchemeContrast) private var contrast
    private var contrastStyle: ContrastStyle { .resolve(contrast) }
    let report: PackReport
    let audience: Audience
    /// What a split archive comes out as; it leads, before what changes on the way.
    let partsNote: PackReport.Note?
    /// Something about the person's own rules, apart from the items they left out.
    let rules: RulesNote?
    /// What a preset wants and can't have; before anything else.
    let preset: PackReport.Note?
    @Binding var overrides: [String: String]
    @Binding var showDetails: Bool
    @Binding var showLeftOut: Bool

    enum RulesNote {
        /// The saved rules are damaged or from a newer Stow.
        case unreadable
        /// Turned off for this archive.
        case off
        /// Turned off a moment ago; what they left out is being read.
        case reading
        /// Only empty folders would go in.
        case nothingLeft
        /// Some of the chosen folders would go in empty.
        case someEmpty
    }

    /// Read top-down by what someone might act on: what may not open, what comes out, what changes
    /// on the way (renamed, left out, added), then what's simply true of the format. "All names
    /// work there" is good news worth a line, but never above a change: it goes last.
    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            if let preset { row(preset.tone, preset.title, preset.detail) }
            ForEach(report.notes.filter { $0.tone == .caution }, id: \.title) { note in
                row(note.tone, note.title, note.detail)
            }
            switch rules {
            case .unreadable:
                row(.caution, String(localized: "Your rules for leaving items out can’t be read"),
                    String(localized: "So nothing is left out because of them. You can start a new list in Settings › Packing."))
            case .nothingLeft:
                row(.caution, String(localized: "Your rules leave nothing to pack"),
                    String(localized: "Everything in \(report.emptiedNames) matches one. To pack it anyway, turn your rules off under More Options, or change them in Settings › Packing."))
            default: EmptyView()
            }
            if let partsNote {
                row(partsNote.tone, partsNote.title, partsNote.detail, symbol: "square.stack.3d.up.fill")
            }
            if !report.renames.isEmpty {
                // The names to review sit with the line that counts them.
                VStack(alignment: .leading, spacing: Space.s) {
                    row(.info,
                        String(localized: "\(report.renames.count) names will be adjusted"),
                        audience.normalizesNames
                            ? String(localized: "Characters Windows doesn’t allow are replaced. Your originals stay as they are.")
                            : String(localized: "Names that would clash are numbered. Your originals stay as they are."))
                    VStack(alignment: .leading, spacing: 0) {
                        DisclosureGroup("Review names", isExpanded: $showDetails) { EmptyView() }
                            .font(.callout)
                            .focusRing(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        if showDetails { renameList.padding(.leading, Space.l) }
                    }
                    .padding(.leading, 26)
                }
            }
            if !report.leftOut.isEmpty, rules != .reading { leftOutByRules }
            switch rules {
            case .off:
                row(.info, String(localized: "Your rules are off for this archive"),
                    String(localized: "Everything in the items you chose goes in. The rules stay on for other archives."))
            case .reading:
                row(.info, String(localized: "Your rules are off for this archive"),
                    String(localized: "Reading the items they left out…"))
            case .someEmpty:
                row(.info, String(localized: "Some folders go in empty"),
                    String(localized: "Everything in \(report.emptiedNames) matches one of your rules."))
            default: EmptyView()
            }
            if !report.excluded.isEmpty {
                row(.info,
                    String(localized: "\(report.excluded.count) Mac-only files left out"),
                    audience.dropsMacHelperFiles
                        ? String(localized: "“.DS_Store”, “._” and other Finder files mean nothing on other systems.")
                        : String(localized: "Turned off in More Options. An archive for Macs usually keeps “.DS_Store” and other Finder files."))
            }
            if audience.dropsMacHelperFiles, report.includedMacHelperFiles > 0 {
                // More Options kept what this purpose would leave out: say what the recipient will see.
                row(.info,
                    String(localized: "\(report.includedMacHelperFiles) Mac-only files included"),
                    String(localized: "Turned on in More Options. Other systems show “.DS_Store” and “._” files as extra files."))
            }
            if !report.leftOutLinks.isEmpty {
                row(.info,
                    String(localized: "\(report.leftOutLinks.count) links left out"),
                    String(localized: "\(audience.phrase.prefix(1).uppercased() + audience.phrase.dropFirst()) can’t recreate symbolic links. Choose Macs or Linux to keep them."))
            }
            ForEach(report.notes.filter { $0.tone != .caution }, id: \.title) { note in
                row(note.tone, note.title, note.detail)
            }
            if report.renames.isEmpty, rules != .nothingLeft {
                row(.fine, String(localized: "All names work there"), String(localized: "No characters or names that the other system rejects."))
            }
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: Radius.card))
    }

    /// How many items, and which rules they matched; the items themselves are one click away (#446).
    private var leftOutByRules: some View {
        let groups = report.leftOutByRule
        // Each reason keeps its words together, as More Options' facts do.
        let shown = groups.prefix(3).map { group in
            "\(group.rule.title) (\(group.files.count.formatted()))".replacingOccurrences(of: " ", with: "\u{00A0}")
        }.joined(separator: " · ")
        let rest = groups.count - 3
        let hasFolders = report.leftOut.contains { $0.file.isFolder }
        let reasons = rest > 0 ? String(localized: "\(shown) · \(rest) more rules") : shown
        return VStack(alignment: .leading, spacing: Space.s) {
            row(.info, String(localized: "\(report.leftOut.count) items left out by your rules"),
                hasFolders ? reasons + "\n" + String(localized: "A folder is left out with everything in it.") : reasons)
            VStack(alignment: .leading, spacing: 0) {
                DisclosureGroup("Review items", isExpanded: $showLeftOut.keyboardAware) { EmptyView() }
                    .font(.callout)
                    .focusRing(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                if showLeftOut { leftOutList(groups).padding(.leading, Space.l) }
            }
            .padding(.leading, 26)
        }
    }

    /// Lazy: a rule for logs can leave out thousands.
    private func leftOutList(_ groups: [(rule: PackExclusions.Rule, files: [PackFile])]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xs) {
                // By the whole rule: a draft can hold what one rule left out before and after an edit.
                ForEach(groups, id: \.rule) { group in
                    Text(verbatim: group.rule.title)
                        .foregroundStyle(.secondary)
                        .padding(.top, Space.s)
                    ForEach(group.files, id: \.path) { file in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: file.isFolder ? "folder" : "doc")
                                .font(.caption)
                                .foregroundStyle(contrastStyle.metadata)
                                .frame(width: 16)
                                .accessibilityLabel(file.isFolder ? Text("Folder") : Text("File"))
                            Text(verbatim: file.path)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(file.path)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .font(.callout)
            .padding(.trailing, Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 180)
        .scrollBounceBehavior(.basedOnSize)
    }

    /// Each suggested name is editable; what people type is made safe the same way.
    private var renameList: some View {
        ScrollView {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(report.renames) { rename in
                    GridRow {
                        Text(rename.from.replacingOccurrences(of: "\r", with: "␍"))
                            .strikethrough()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(rename.path)
                        Image(systemName: "arrow.right").accessibilityHidden(true)
                            .font(.caption)
                            .foregroundStyle(contrastStyle.metadata)
                        TextField(rename.suggested, text: binding(for: rename))
                            .revealsKeyboardFocus()
                            .textFieldStyle(.roundedBorder)
                    }
                    .font(.callout.monospaced())
                }
            }
            .padding(.top, Space.s)
            .padding(.trailing, Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 180)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func binding(for rename: PackReport.Rename) -> Binding<String> {
        Binding(get: { overrides[rename.path] ?? rename.to },
                set: { overrides[rename.path] = $0.isEmpty ? nil : $0 })
    }

    /// `symbol` replaces the tone's own for a row that says what comes out rather than what changes.
    private func row(_ tone: PackReport.Tone, _ title: String, _ detail: String, symbol: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: symbol ?? tone.symbol)
                .foregroundStyle(symbol == nil ? AnyShapeStyle(tone.color) : AnyShapeStyle(.secondary))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
