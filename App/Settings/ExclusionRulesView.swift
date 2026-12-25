import SwiftUI

/// Settings › Packing › Leave out of archives (#446): the rules every way of packing follows. Each
/// row says what its rule does in words; the pencil opens it and the switch rests it.
struct ExclusionRulesSection: View {
    @AppStorage(PackExclusions.key) private var stored = ""
    /// The editor that's open. A new rule isn't told apart by its id: once added it's in the list
    /// under the same one, and its pencil would open the New Rule editor again (#463).
    private enum Editor: Equatable { case new, rule(PackExclusions.Rule.ID) }
    @State private var editing: Editor?
    @State private var draft = PackExclusions.Rule(kind: .name, pattern: "")
    @State private var confirmsNewList = false

    private var exclusions: PackExclusions { PackExclusions(encoded: stored) }

    var body: some View {
        let exclusions = exclusions
        Section {
            if exclusions.isReadable {
                ForEach(exclusions.rules) { rule in row(rule, in: exclusions) }
                HStack {
                    Button("Add Rule…") {
                        draft = .init(kind: .name, pattern: "")
                        editing = .new
                    }
                    .popover(isPresented: isEditing(.new), arrowEdge: .bottom) {
                        ExclusionRuleEditor(rule: draft, exclusions: exclusions, isNew: true, apply: save)
                    }
                    Spacer()
                    suggestions(exclusions)
                }
            } else {
                LabeledContent {
                    Button("Start a New List…") { confirmsNewList = true }
                } label: {
                    Text("These rules can’t be read")
                    Text("They may be from a newer version of Stow. Nothing is left out because of them.")
                }
            }
        } header: {
            Text("Leave out of archives")
        } footer: {
            if !exclusions.isReadable {
                EmptyView()
            } else if exclusions.rules.isEmpty {
                Text("Skip things like “node_modules” or “.log” files in every new archive. Without rules, nothing is left out this way.")
            } else {
                Text("What you choose to pack always goes in, and so does everything inside an app or another package. A folder that matches is left out with everything in it.")
            }
        }
        .alert("Start a new list of rules?", isPresented: $confirmsNewList) {
            Button("Cancel", role: .cancel) {}
            Button("Start a New List", role: .destructive) { stored = "" }
        } message: {
            Text("The saved rules that can’t be read are removed.")
        }
        .onAppear(perform: openForReview)
    }

    private func row(_ rule: PackExclusions.Rule, in exclusions: PackExclusions) -> some View {
        // Not LabeledContent: it lines the switch up by its baseline, a point below the words.
        HStack(spacing: Space.m) {
            Text(verbatim: rule.title)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(rule.title)
                .accessibilityHidden(true) // the switch says it
            Spacer(minLength: 0)
            Button { editing = .rule(rule.id) } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless)
                .help(String(localized: "Edit Rule"))
                .accessibilityLabel(String(localized: "Edit Rule"))
                .accessibilityHint(rule.title)
                .popover(isPresented: isEditing(.rule(rule.id)), arrowEdge: .bottom) {
                    ExclusionRuleEditor(rule: rule, exclusions: exclusions, isNew: false, apply: save)
                }
            Toggle(rule.title, isOn: Binding(get: { rule.isEnabled }, set: { isOn in
                var changed = exclusions
                guard let index = changed.rules.firstIndex(where: { $0.id == rule.id }) else { return }
                changed.rules[index].isEnabled = isOn
                save(changed)
            }))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
        }
    }

    /// A starting set nobody gets without asking: checked is in the list and on.
    private func suggestions(_ exclusions: PackExclusions) -> some View {
        Menu("Suggested Rules") {
            ForEach(PackExclusions.suggested) { suggestion in
                Toggle(suggestion.title, isOn: Binding(get: { exclusions.includes(suggestion) }, set: { isOn in
                    var changed = exclusions
                    changed.set(suggestion, included: isOn)
                    save(changed)
                }))
            }
            Divider()
            Button("Add All") {
                var changed = exclusions
                for suggestion in PackExclusions.suggested { changed.set(suggestion, included: true) }
                save(changed)
            }
            .disabled(PackExclusions.suggested.allSatisfy(exclusions.includes))
        }
        .fixedSize()
    }

    private func isEditing(_ editor: Editor) -> Binding<Bool> {
        Binding(get: { editing == editor }, set: { if !$0, editing == editor { editing = nil } })
    }

    private func save(_ changed: PackExclusions) { stored = changed.encoded }

    /// Design review: `-StowRuleEditor new` or the number of a rule opens that editor.
    private func openForReview() {
        guard let choice = UserDefaults.standard.string(forKey: "StowRuleEditor") else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            let rules = exclusions.rules
            editing = Int(choice).flatMap { rules.indices.contains($0 - 1) ? .rule(rules[$0 - 1].id) : nil } ?? .new
        }
    }
}

/// One rule as a sentence, in a popover out of the control that was clicked, like the Pack sheet's
/// part-size editor. Nothing changes until Add or Save.
struct ExclusionRuleEditor: View {
    @State var rule: PackExclusions.Rule
    let exclusions: PackExclusions
    let isNew: Bool
    let apply: (PackExclusions) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    /// The list with this rule saved in it, or why it can't be.
    private var result: Result<PackExclusions, PackExclusions.Problem> {
        var changed = exclusions
        do throws(PackExclusions.Problem) {
            try changed.save(rule)
            return .success(changed)
        } catch {
            return .failure(error)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(isNew ? "New Rule" : "Edit Rule")
                .font(.headline)
            HStack(spacing: Space.s) {
                Text("Leave out")
                Picker("Items", selection: $rule.scope) {
                    ForEach(PackExclusions.Rule.Scope.allCases) { Text($0.phrase).tag($0) }
                }
                Picker("Match", selection: $rule.kind) {
                    ForEach(PackExclusions.Rule.Kind.allCases) { Text($0.phrase).tag($0) }
                }
            }
            .labelsHidden()
            .fixedSize()
            TextField("Name", text: $rule.pattern, prompt: Text(verbatim: rule.kind.example))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($isFocused)
                .onSubmit(save)
            // Always two lines, so the popover keeps its height as people type.
            status
                .font(.callout)
                .lineLimit(2, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                if !isNew {
                    Button("Remove", role: .destructive) {
                        var changed = exclusions
                        changed.rules.removeAll { $0.id == rule.id }
                        apply(changed)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled((try? result.get()) == nil)
            }
        }
        .padding(Space.l)
        .frame(width: 320)
        .font(.body)
        .controlSize(.regular)
        .onAppear { isFocused = true }
    }

    @ViewBuilder
    private var status: some View {
        switch result {
        case .success:
            Text(hint).foregroundStyle(.secondary)
        case .failure(.empty) where rule.pattern.trimmingCharacters(in: .whitespaces).isEmpty:
            Text(hint).foregroundStyle(.secondary)
        case .failure(let problem):
            Label {
                Text(problem.explanation)
            } icon: {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
        }
    }

    private var hint: String {
        switch rule.kind {
        case .name where rule.pattern.contains(where: { $0 == "*" || $0 == "?" }),
             .suffix where rule.pattern.drop(while: { $0 == "*" }).contains(where: { $0 == "*" || $0 == "?" }):
            String(localized: "“*” and “?” are ordinary characters here. Choose “\(PackExclusions.Rule.Kind.wildcard.phrase)” to use them as wildcards.")
        case .name: String(localized: "The whole name, in upper or lower case.")
        case .suffix: String(localized: "The end of the name, such as “.log” or “.tar.gz”.")
        case .wildcard: String(localized: "“*” stands for any characters and “?” for exactly one.")
        }
    }

    private func save() {
        Composition.finish()
        guard case .success(let changed) = result else { return }
        apply(changed)
        dismiss()
    }
}

private extension PackExclusions.Rule.Scope {
    /// As it reads after "Leave out".
    var phrase: String {
        switch self {
        case .anything: String(localized: "exclusions.scope.anything", defaultValue: "anything", comment: "Rule editor menu: Leave out [anything] [named] …")
        case .folders: String(localized: "exclusions.scope.folders", defaultValue: "folders", comment: "Rule editor menu: Leave out [folders] [named] …")
        case .files: String(localized: "exclusions.scope.files", defaultValue: "files", comment: "Rule editor menu: Leave out [files] [named] …")
        }
    }
}

private extension PackExclusions.Rule.Kind {
    var phrase: String {
        switch self {
        case .name: String(localized: "exclusions.kind.name", defaultValue: "named", comment: "Rule editor menu: Leave out [folders] [named] …")
        case .suffix: String(localized: "exclusions.kind.suffix", defaultValue: "ending in", comment: "Rule editor menu: Leave out [files] [ending in] …")
        case .wildcard: String(localized: "exclusions.kind.wildcard", defaultValue: "matching", comment: "Rule editor menu: Leave out [files] [matching] …")
        }
    }

    /// The field's prompt while it's empty.
    var example: String {
        switch self {
        case .name: "node_modules"
        case .suffix: ".log"
        case .wildcard: "draft-*"
        }
    }
}

private extension PackExclusions.Problem {
    var explanation: String {
        switch self {
        case .empty: String(localized: "Enter part of a name.")
        case .slash: String(localized: "A rule looks at one name at a time, so it can’t contain “/”.")
        case .matchesEverything: String(localized: "This would leave out everything. Add part of a name.")
        case .tooLong: String(localized: "Enter at most \(PackExclusions.maximumPatternLength) characters.")
        case .duplicate: String(localized: "This rule is already in the list.")
        case .tooMany: String(localized: "The list holds at most \(PackExclusions.maximumRules) rules. Remove one first.")
        }
    }
}
