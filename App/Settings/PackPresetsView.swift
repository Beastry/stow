import SwiftUI

/// Settings › Packing › Presets (#448): every preset as its name over what it packs. The pencil opens
/// it, as with the rules below; the menu beside it copies or deletes it.
struct PackPresetsSection: View {
    @AppStorage(PackPresets.key) private var stored = ""
    @State private var editing: Editor?
    @State private var deleting: PackPreset?
    @State private var problem: String?
    @State private var confirmsNewList = false
    @State private var savedPasswords = SavedPasswords.shared

    private struct Editor: Identifiable {
        var preset: PackPreset
        var isNew: Bool
        var id: String { preset.id }
    }

    var body: some View {
        let presets = PackPresets(encoded: stored)
        Section {
            if presets.isReadable {
                ForEach(presets.presets) { row($0) }
                Button("New Preset…") {
                    editing = Editor(preset: PackPreset(name: "", settings: .init(PackPreferences.options())), isNew: true)
                }
                .disabled(presets.presets.count >= PackPresets.maximumPresets)
            } else {
                LabeledContent {
                    Button("Start a New List…") { confirmsNewList = true }
                } label: {
                    Text("These presets can’t be read")
                    Text("They may be from a newer version of Stow. They’re kept as they are, and your other settings aren’t affected.")
                }
            }
        } header: {
            Text("Presets")
        } footer: {
            if let problem {
                Text(verbatim: problem)
            } else if presets.isReadable, presets.isEmpty {
                Text("Keep a set of packing choices under a name, with its own file names and folder if you like, and pick it in the Pack window.")
            } else if presets.isReadable {
                Text("Pick one in the Pack window, or add it to Finder’s menu in Finder & Permissions. Editing or deleting it doesn’t change archives that are already being packed.")
            }
        }
        .sheet(item: $editing) { editor in
            PackPresetEditor(editor.preset, isNew: editor.isNew, editsOptions: true,
                             exampleName: String(localized: "Project", comment: "Sample item name in the example of a preset's file name"))
        }
        .alert("Delete “\(deleting?.shortName ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { preset in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { change { $0.remove(preset.id) } }
        } message: { _ in
            Text("Archives made with it stay where they are, and one being packed now finishes as it was set up.")
        }
        .alert("Start a new list of presets?", isPresented: $confirmsNewList) {
            Button("Cancel", role: .cancel) {}
            Button("Start a New List", role: .destructive) { stored = "" }
        } message: {
            Text("The saved presets that can’t be read are removed.")
        }
        .onAppear {
            // Only a preset that uses a saved password needs to know what they're called.
            if presets.presets.contains(where: { $0.passwordReference != nil }) { savedPasswords.load() }
            openForReview()
        }
    }

    private func row(_ preset: PackPreset) -> some View {
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: preset.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: facts(preset))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if let caution = caution(preset) {
                    Label {
                        Text(verbatim: caution)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    }
                    .font(.callout)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button { editing = Editor(preset: preset, isNew: false) } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless)
                .help(String(localized: "Edit Preset"))
                .accessibilityLabel(String(localized: "Edit Preset"))
                .accessibilityHint(preset.name)
            Menu {
                Button("Duplicate") { change { presets throws(PackPresets.Problem) in try presets.duplicate(preset.id) } }
                Divider()
                Button("Delete…", role: .destructive) { deleting = preset }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "More"))
            .accessibilityLabel(String(localized: "More"))
            .accessibilityHint(preset.name)
        }
    }

    private func facts(_ preset: PackPreset) -> String {
        var facts = [preset.summary(with: savedPasswords)]
        if let folder = preset.destination {
            facts.append(String(localized: "Saves in “\(folder.name)”", comment: "What a packing preset does: its archives go to this folder"))
        }
        if preset.packsAtOnce {
            facts.append(String(localized: "Packs at once from Finder", comment: "What a packing preset does: picked in Finder's menu, it doesn't open the Pack window"))
        }
        return facts.joined(separator: " · ")
    }

    private func caution(_ preset: PackPreset) -> String? {
        if let conflict = preset.settings.conflictExplanation { return conflict }
        guard let reference = preset.passwordReference, savedPasswords.isReadable, savedPasswords[reference] == nil else { return nil }
        return String(localized: "Its saved password was removed, so Stow asks for one each time.")
    }

    private func change<Result>(_ edit: (inout PackPresets) throws(PackPresets.Problem) -> Result) {
        do throws(PackPresets.Problem) {
            _ = try PackPresets.edit(edit)
            problem = nil
        } catch {
            problem = error.explanation
        }
    }

    /// Design review: `-StowPresetEditor new` or the number of a preset opens that editor.
    private func openForReview() {
        guard let choice = UserDefaults.standard.string(forKey: "StowPresetEditor") else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            let presets = PackPresets.load().presets
            editing = Int(choice).flatMap { presets.indices.contains($0 - 1) ? Editor(preset: presets[$0 - 1], isNew: false) : nil }
                ?? Editor(preset: PackPreset(name: "", settings: .init(PackPreferences.options())), isNew: true)
        }
    }
}
