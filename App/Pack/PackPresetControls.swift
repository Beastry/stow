import AppKit
import SwiftUI

/// The line above the Pack sentence that picks a preset (#448). It's there once someone has made one;
/// the sentence under it is still what says what will happen, and every word in it still changes.
///
/// When the job no longer matches the preset, the line ends in what becomes of the difference:
/// it's used once unless people say otherwise, and the menu holds the other two answers.
struct PackPresetRow: View {
    let presets: PackPresets
    let chosen: PackPreset?
    let isChanged: Bool
    /// False while something in the sheet can't be saved, such as a CPU limit that isn't a number.
    let canSave: Bool
    let choose: (PackPreset?) -> Void
    let update: () -> Void
    let saveAsNew: () -> Void
    @Environment(\.reducesMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Space.s) {
            Text("Preset").foregroundStyle(.secondary)
            Token(title: chosen?.shortName ?? String(localized: "pack.preset.none", defaultValue: "None",
                                                     comment: "Pack sheet: no packing preset is chosen")) {
                if !presets.isReadable {
                    Text("Your presets can’t be read")
                }
                ForEach(presets.presets) { preset in
                    check(preset.name, isOn: preset.id == chosen?.id) { choose(preset) }
                }
                Divider()
                check(String(localized: "pack.preset.none", defaultValue: "None",
                             comment: "Pack sheet: no packing preset is chosen"), isOn: chosen == nil) { choose(nil) }
                Divider()
                Button("Save as New Preset…", action: saveAsNew)
                    .disabled(!presets.isReadable || !canSave)
                Button("Packing Settings…") { SettingsRouter.shared.show(.packing) }
            }
            .accessibilityLabel(String(localized: "Preset: \(chosen?.name ?? String(localized: "pack.preset.none", defaultValue: "None", comment: "Pack sheet: no packing preset is chosen"))"))
            Spacer(minLength: Space.m)
            if let chosen, isChanged {
                HStack(spacing: Space.s) {
                    Text("Changes").foregroundStyle(.secondary)
                    Token(title: String(localized: "Use Once")) {
                        check(String(localized: "Use Once"), isOn: true) {}
                        if presets[chosen.id] != nil {
                            Button("Update “\(chosen.shortName)”", action: update).disabled(!canSave)
                        }
                        Button("Save as New Preset…", action: saveAsNew)
                            .disabled(!presets.isReadable || !canSave)
                        Divider()
                        Button("Undo Changes") { choose(chosen) }
                    }
                    .help(String(localized: "This archive uses your changes. “\(chosen.name)” stays as it was."))
                }
                .transition(.opacity)
            }
        }
        .font(.callout)
        .animation(Motion.byKeyboard ? nil : Motion.resolved(Motion.status, reduceMotion: reduceMotion), value: isChanged)
        .accessibilityElement(children: .contain)
    }

    /// A menu item with a check mark that acts on every click: choosing the preset in use again
    /// brings back what it says.
    private func check(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: { _ in action() }))
    }
}

/// Where a preset saves this archive (#448): beside the name, because no panel will ask. Without a
/// preset's folder there's no such line, and Pack… asks as always.
struct PackFolderRow: View {
    let folder: PackPreset.Destination
    /// Where it is now; nil when it can't be used.
    let current: URL?
    let choose: () -> Void
    let ask: () -> Void

    private var name: String {
        (current.map { FileManager.default.displayName(atPath: $0.path) } ?? folder.name).shortened(to: 32)
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Text("Save in").foregroundStyle(.secondary)
            Token(title: name) {
                Button("Choose Another Folder…", action: choose)
                Button("Ask When Packing", action: ask)
            }
            .accessibilityLabel(String(localized: "Save in “\(name)”"))
            if let current {
                Text(verbatim: GatherDestination.abbreviated(current))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(current.path)
            } else {
                Label {
                    Text("Not available. You’ll choose where to save next.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
                .font(.callout)
                .help(folder.path)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// New Preset and Edit Preset. The Pack window has just said what the preset packs, so there it asks
/// only for a name, how to name the archives and where they go; Settings can change the rest too.
/// Nothing is saved until Save.
struct PackPresetEditor: View {
    @State private var preset: PackPreset
    @State private var template: String
    @State private var options: PackOptions
    @State private var isFolderAvailable = true
    @State private var editingSize = false
    @State private var editingCount = false
    @State private var problem: String?
    @State private var savedPasswords = SavedPasswords.shared
    @FocusState private var isNameFocused: Bool
    @Environment(\.dismiss) private var dismiss

    private let isNew: Bool
    private let editsOptions: Bool
    /// What `{name}` stands for in the example: what's being packed, or a sample in Settings.
    private let exampleName: String
    private let saved: (PackPreset) -> Void
    private let now = Date.now
    private let store: UserDefaults

    init(_ preset: PackPreset, isNew: Bool, editsOptions: Bool, exampleName: String, store: UserDefaults = .standard,
         saved: @escaping (PackPreset) -> Void = { _ in }) {
        self.store = store
        _preset = State(initialValue: preset)
        _template = State(initialValue: preset.nameTemplate ?? "")
        var options = PackOptions()
        preset.settings.apply(to: &options)
        _options = State(initialValue: options)
        self.isNew = isNew
        self.editsOptions = editsOptions
        self.exampleName = exampleName
        self.saved = saved
    }

    /// The preset as Save would keep it, or why it can't.
    private var candidate: PackPreset {
        var candidate = preset
        let text = template.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.nameTemplate = text.isEmpty ? nil : text
        // Untouched, a choice this format can't use stays as it is, and stays explained.
        var original = PackOptions()
        preset.settings.apply(to: &original)
        if options != original { candidate.settings = .init(options) }
        return candidate
    }

    private var invalid: PackPresets.Problem? {
        var presets = PackPresets.load(from: store)
        do throws(PackPresets.Problem) {
            try presets.save(candidate)
            return nil
        } catch {
            return error
        }
    }

    var body: some View {
        let invalid = invalid
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "New Preset" : "Edit Preset")
                .font(.headline)
                .padding([.horizontal, .top], Space.xl)
            Form {
                Section {
                    TextField("Name", text: $preset.name, prompt: Text("Client Delivery"))
                        .focused($isNameFocused)
                        .onSubmit(save)
                } footer: {
                    if let text = invalid?.nameExplanation(typed: preset.name) {
                        correction(text)
                    } else if !editsOptions {
                        Text(verbatim: preset.summary(with: savedPasswords))
                    }
                }
                if editsOptions { packing }
                archives(invalid)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Space.m) {
                if let problem { correction(problem) }
                HStack(spacing: Space.s) {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Save", action: save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(invalid != nil)
                }
            }
            .padding([.horizontal, .bottom], Space.xl)
        }
        .frame(width: 460)
        .onAppear {
            isNameFocused = true
            checkFolder()
            savedPasswords.load()
        }
    }

    // MARK: What it packs

    @ViewBuilder private var packing: some View {
        Section {
            Picker("Pack for", selection: Binding(get: { options.audience }, set: { PackPreferences.applyDefaults(to: &options, for: $0) })) {
                ForEach(Audience.allCases) { Text($0.phrase.sentenceCased).tag($0) }
            }
            Picker("Format", selection: Binding(get: { options.format }, set: { options.setCustomFormat($0) })) {
                ForEach(PackFormat.allCases) { Text($0.displayName).tag($0) }
            }
            Picker("Compression", selection: $options.level) {
                ForEach(CompressionLevel.allCases) { Text($0.title).tag($0) }
            }
            .disabled(!options.format.isCompressed)
            PresetPasswordPicker(usesPassword: $options.usesPassword, reference: $preset.passwordReference, format: options.format)
            LabeledContent {
                PackSplitPicker(options: $options) { editingSize = true } editCount: { editingCount = true }
                    .disabled(!options.format.supportsSplit)
                    .popover(isPresented: $editingSize, arrowEdge: .trailing) {
                        SplitSizeEditor(initial: options.split) { options.setSplit($0) }
                    }
                    .popover(isPresented: $editingCount, arrowEdge: .trailing) {
                        PartCountEditor(initial: options.partCount) { options.setPartCount($0) }
                    }
            } label: {
                Text("Split archives")
                if !options.format.supportsSplit { Text("A \(options.format.displayName) is always one file") }
            }
            Toggle("Verify archive contents after packing", isOn: $options.verify)
        } footer: {
            let others = PackPreset.Settings(options).rarerChoices
            if others.isEmpty {
                Text("To save rarer choices too, set them under More Options in the Pack window and save a preset there.")
            } else {
                Text("Also saved: \(others.joined(separator: " · ")). To change these, pick the preset in the Pack window, change them under More Options and choose Update.")
            }
        }
    }

    // MARK: Each archive

    private func archives(_ invalid: PackPresets.Problem?) -> some View {
        Section {
            // Settings asks this with the other choices; the Pack window has already said there is one.
            if !editsOptions, options.usesPassword, preset.passwordReference != nil || !savedPasswords.entries.isEmpty {
                PresetPasswordPicker(usesPassword: nil, reference: $preset.passwordReference, format: options.format)
            }
            LabeledContent("File name") {
                HStack(spacing: Space.s) {
                    TextField("File name", text: $template, prompt: Text("Usual name"))
                        .labelsHidden()
                        .autocorrectionDisabled()
                        .onSubmit(save)
                    Menu("Insert") {
                        ForEach(PackNameTemplate.Placeholder.allCases) { placeholder in
                            Button(placeholder.title) { insert(placeholder) }
                                .disabled(template.contains(placeholder.token))
                        }
                    }
                    .fixedSize()
                }
            }
            Picker(selection: folderChoice) {
                Text("Ask Each Time").tag(FolderChoice.ask)
                if let folder = preset.destination { Text(verbatim: folder.name).tag(FolderChoice.saved) }
                Divider()
                Text("Choose Folder…").tag(FolderChoice.other)
            } label: {
                Text("Save in")
                if let folder = preset.destination {
                    if isFolderAvailable {
                        Text(verbatim: GatherDestination.abbreviated(folder.url))
                    } else {
                        Text("Not available. Until you choose it again, Stow asks where to save.")
                    }
                }
            }
            // Set up with the rest of Finder's menu, in Settings. The Pack window's New Preset stays short.
            if editsOptions {
                Toggle(isOn: $preset.packsAtOnce) {
                    Text("Pack at once from Finder’s menu")
                    Text("Without the Pack window. Stow asks only for what’s missing, such as a password.")
                }
                if preset.packsAtOnce {
                    // The Pack window would say it before every archive.
                    ForEach(Compatibility.cautions(for: options), id: \.title) { note in
                        Label {
                            Text(verbatim: note.title)
                            Text(verbatim: note.detail)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                        }
                    }
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: Space.xs) {
                if case .template(let problem)? = invalid {
                    correction(problem.explanation)
                } else {
                    Text("Example: \(example)")
                }
                if template.contains("{") {
                    Text("The date is today’s on this Mac. With several items in one archive, the item name is what their names share, or “Archive”.")
                }
            }
        }
    }

    private var example: String {
        let name = candidate.naming(at: now).name(for: exampleName) ?? exampleName
        return "“\(Compatibility.archiveName(name, for: options.audience)).\(options.format.fileExtension)”"
    }

    private func insert(_ placeholder: PackNameTemplate.Placeholder) {
        if !template.isEmpty, !template.hasSuffix(" ") { template += " " }
        template += placeholder.token
    }

    private enum FolderChoice { case ask, saved, other }

    private var folderChoice: Binding<FolderChoice> {
        Binding(get: { preset.destination == nil ? .ask : .saved }, set: { choice in
            switch choice {
            case .ask: preset.destination = nil
            case .saved: break
            case .other: chooseFolder()
            }
        })
    }

    private func chooseFolder() {
        Task {
            guard let folder = await PackDestination.chooseForPreset(startingAt: preset.destination?.url) else { return }
            do {
                preset.destination = try .init(remembering: folder)
                problem = nil
            } catch {
                problem = PackPreset.Destination.notRemembered(folder)
            }
            checkFolder()
        }
    }

    private func checkFolder() {
        isFolderAvailable = preset.destination.map { (try? PackDestinationAccess($0)) != nil } ?? true
    }

    // MARK: Saving

    private func save() {
        Composition.finish()
        guard invalid == nil else { return }
        let candidate = candidate
        do throws(PackPresets.Problem) {
            let kept = try PackPresets.edit(in: store) { presets throws(PackPresets.Problem) in try presets.save(candidate) }
            saved(kept)
            dismiss()
        } catch {
            problem = error.explanation
        }
    }

    private func correction(_ text: String) -> some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        }
        .font(.callout)
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What locks a preset's archives (#324): a password that's asked for each time, or a saved one by its
/// name. The preset keeps a reference to that, so a new password or name in Settings reaches it.
struct PresetPasswordPicker: View {
    /// Nil where that isn't the question any more.
    let usesPassword: Binding<Bool>?
    @Binding var reference: String?
    let format: PackFormat
    @State private var savedPasswords = SavedPasswords.shared

    private enum Choice: Hashable { case none, ask, saved(String) }

    var body: some View {
        Picker(selection: choice) {
            if usesPassword != nil { Text("Without a password").tag(Choice.none) }
            Text("Ask Each Time").tag(Choice.ask)
            if !savedPasswords.entries.isEmpty || reference != nil {
                Section("Saved passwords") {
                    ForEach(savedPasswords.entries) { Text(verbatim: savedPasswords.title(of: $0).shortened(to: 48)).tag(Choice.saved($0.id)) }
                    if let reference, savedPasswords[reference] == nil {
                        Text("Not Available").tag(Choice.saved(reference))
                    }
                }
            }
        } label: {
            Text("Password")
            if !format.supportsPassword {
                Text("\(format.displayName) can’t be password-protected")
            } else if let reference, savedPasswords[reference] == nil {
                if savedPasswords.isReadable {
                    Text("This saved password was removed, so Stow asks for one each time.")
                } else {
                    Text("Your saved passwords can’t be read right now. The Keychain may be locked.")
                }
            } else if reference != nil {
                Text("Read from your Keychain when you pack. A preset never holds the password.")
            } else if usesPassword?.wrappedValue != false {
                Text("Asked for each time. A preset never holds the password.")
            }
        }
        .disabled(!format.supportsPassword)
    }

    private var choice: Binding<Choice> {
        Binding(get: {
            usesPassword?.wrappedValue == false ? .none : reference.map { .saved($0) } ?? .ask
        }, set: { choice in
            usesPassword?.wrappedValue = choice != .none
            reference = if case .saved(let id) = choice { id } else { nil }
        })
    }
}

/// Split archives, wherever it's a menu: sizes, the size or count in use, and the two editors.
struct PackSplitPicker: View {
    @Binding var options: PackOptions
    let editSize: () -> Void
    let editCount: () -> Void

    /// Tags for what isn't a size; no real size is negative.
    private static let customSize = SplitSize(rawValue: -1)
    private static let otherCount = SplitSize(rawValue: -2)
    private static let currentCount = SplitSize(rawValue: -3)

    var body: some View {
        Picker("Split archives", selection: selection) {
            ForEach(SplitSize.allCases) { Text($0.phrase.sentenceCased).tag($0) }
            if options.split.isCustom {
                Text(options.split.phrase.sentenceCased).tag(options.split)
            }
            if options.partCount != nil {
                Text(options.splitPhrase.sentenceCased).tag(Self.currentCount)
            }
            Divider()
            Text("Custom…").tag(Self.customSize)
            if options.format.supportsPartCount {
                Text("Number of Parts…").tag(Self.otherCount)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    /// Sizes pick themselves; Custom… and Number of Parts… open their editor and leave the menu on
    /// what's in use until the editor's Use.
    private var selection: Binding<SplitSize> {
        Binding(get: { options.partCount != nil ? Self.currentCount : options.split }, set: { chosen in
            switch chosen {
            case Self.customSize: editSize()
            case Self.otherCount: editCount()
            case Self.currentCount: break
            default: options.setSplit(chosen)
            }
        })
    }
}

// MARK: - In words

extension PackPreset {
    /// For a word in the sheet and its menus; the whole name is in the list.
    var shortName: String { name.shortened(to: 32) }

    /// What it packs, with the saved password it uses by name.
    func summary(with saved: SavedPasswords) -> String {
        settings.summary(password: passwordReference.flatMap { saved[$0]?.displayName.shortened(to: 32) })
    }
}

extension PackPreset.Destination {
    static func notRemembered(_ folder: URL) -> String {
        String(localized: "Stow couldn’t remember “\(FileManager.default.displayName(atPath: folder.path))”. Choose another folder.")
    }
}

nonisolated extension PackPreset.Settings {
    /// "ZIP for Windows PCs · With a password · In 100 MB parts · Maximum compression"
    var summary: String { summary(password: nil) }

    func summary(password: String?) -> String {
        var facts = [String(localized: "\(format.displayName) for \(audience.phrase)")]
        if asksForPassword {
            facts.append(password.map { String(localized: "With the password “\($0)”", comment: "What a packing preset does; the name of a saved password") }
                         ?? String(localized: "with a password").sentenceCased)
        }
        var options = PackOptions()
        apply(to: &options)
        if options.isSplit { facts.append(options.splitPhrase.sentenceCased) }
        if format.isCompressed { facts.append(level == .store ? String(localized: "No compression") : String(localized: "\(level.title) compression")) }
        return facts.joined(separator: " · ")
    }

    /// What the Settings editor has no control for, when it isn't the usual for `audience`.
    var rarerChoices: [String] {
        var facts: [String] = []
        if let includesMacHelperFiles {
            facts.append(includesMacHelperFiles ? String(localized: "Finder support files included") : String(localized: "Finder support files omitted"))
        }
        if let keepsMacMetadata, format == .zip {
            facts.append(keepsMacMetadata ? String(localized: "Finder tags and attributes kept") : String(localized: "Finder tags and attributes omitted"))
        }
        if !followsRules { facts.append(String(localized: "Your rules are off")) }
        if !encryptsFileNames { facts.append(String(localized: "File names visible")) }
        if let threads { facts.append(threads == 1 ? String(localized: "1 CPU thread") : String(localized: "\(threads) CPU threads")) }
        if format == .dmg {
            if diskImageFilesystem != .hfsPlus { facts.append(diskImageFilesystem.title) }
            if diskImageApplicationsLink { facts.append(String(localized: "Applications shortcut")) }
            if diskImageFinderChrome { facts.append(String(localized: "Finder window layout")) }
        }
        return facts
    }

    /// What the preset asks for and its format can't do, said before packing goes ahead without it.
    var conflictExplanation: String? {
        guard !conflicts.isEmpty else { return nil }
        return conflicts.map { conflict in
            switch conflict {
            case .password: String(localized: "A \(format.displayName) can’t have a password, so anyone with the file can open this archive.")
            case .split: String(localized: "A \(format.displayName) can’t be split this way, so it’s saved as one file.")
            case .macMetadata: String(localized: "Finder tags and other extended attributes only travel in a ZIP.")
            case .diskImage: String(localized: "Its disk image choices only apply to a DMG.")
            }
        }.joined(separator: " ")
    }
}

extension PackNameTemplate.Placeholder {
    var title: String {
        switch self {
        case .name: String(localized: "Item Name")
        case .date: String(localized: "Date")
        case .preset: String(localized: "Preset Name")
        }
    }
}

extension PackNameTemplate.Problem {
    var explanation: String {
        switch self {
        case .empty: String(localized: "Enter a file name.")
        case .separator: String(localized: "A file name can’t contain “/” or “:”.")
        case .control: String(localized: "A file name can’t contain line breaks or tabs.")
        case .leadingDot: String(localized: "Finder hides files whose names start with a dot.")
        case .tooLong: String(localized: "This is too long. Leave room for the item’s name.")
        case .brace: String(localized: "“{” and “}” are only for placeholders. Use Insert to add one.")
        case .unknown(let token): String(localized: "Stow doesn’t know “\(token)”. Use Insert to add a placeholder.")
        case .repeated(let placeholder): String(localized: "Use “\(placeholder.token)” only once.")
        case .fileExtension(let ending): String(localized: "Leave out “\(ending)”. Stow adds the extension.")
        }
    }
}

extension PackPresets.Problem {
    /// Under the name field; nothing while it's still empty.
    func nameExplanation(typed: String) -> String? {
        switch self {
        case .noName where typed.isEmpty, .template: nil
        default: explanation
        }
    }

    var explanation: String {
        switch self {
        case .noName: String(localized: "Enter a name.")
        case .nameTooLong: String(localized: "Enter at most \(PackPresets.maximumNameLength) characters.")
        case .nameCharacters: String(localized: "A name can’t contain line breaks or tabs.")
        case .nameTaken: String(localized: "There’s already a preset with this name.")
        case .tooMany: String(localized: "Stow keeps at most \(PackPresets.maximumPresets) presets. Delete one first.")
        case .template(let problem): problem.explanation
        case .missing: String(localized: "This preset was deleted. Save your choices as a new one.")
        case .unreadable: String(localized: "Your presets can’t be read. Start a new list in Settings › Packing.")
        }
    }
}
