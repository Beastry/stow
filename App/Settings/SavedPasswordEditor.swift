import SwiftUI

/// Edit Saved Password (#324): a name of its own for an entry, and another password in its place, typed
/// twice or seen while it's typed. The saved one is never shown, and the archive is never touched, so the
/// sheet says that it keeps the password it was made with. Nothing changes until Save.
struct SavedPasswordEditor: View {
    private let entry: ArchivePasswordEntry
    @State private var name: String
    @State private var password = PackPassword()
    @State private var problem: String?
    @FocusState private var focus: Field?
    @Environment(\.dismiss) private var dismiss

    private enum Field: Hashable { case name, password, confirmation }

    init(_ entry: ArchivePasswordEntry) {
        self.entry = entry
        _name = State(initialValue: entry.name ?? "")
    }

    /// What the name would be saved as, or why it can't be. Nothing in the field is the archive's own.
    private var newName: Result<String?, PackPresets.Problem> {
        if name == entry.name ?? "" { return .success(entry.name) }
        do throws(PackPresets.Problem) {
            return .success(try PackPresets.name(from: name))
        } catch .noName {
            return .success(nil)
        } catch {
            return .failure(error)
        }
    }

    private var canSave: Bool {
        guard case .success(let name) = newName else { return false }
        return password.value.isEmpty ? password.confirmation.isEmpty && name != entry.name : password.isChecked
    }

    /// Only once the second entry has gone wrong, not while it's still a correct beginning.
    private var showsMismatch: Bool {
        guard password.needsConfirmation, !password.confirmation.isEmpty, password.confirmation != password.value else { return false }
        return !password.value.hasPrefix(password.confirmation) || focus != .confirmation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit Saved Password").font(.headline)
                Text(verbatim: entry.place)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(entry.identity.path)
            }
            .padding([.horizontal, .top], Space.xl)
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text(verbatim: entry.archiveName))
                        .focused($focus, equals: .name)
                        .onSubmit(save)
                } footer: {
                    if case .failure(let problem) = newName {
                        correction(problem.explanation)
                    } else {
                        Text("Shown instead of the archive’s name, here and when you pack.")
                    }
                }
                Section {
                    if password.isRevealed {
                        LabeledContent("New Password") {
                            TextField("New Password", text: $password.text, prompt: Text("Unchanged"))
                                .labelsHidden()
                                .autocorrectionDisabled()
                                .font(.body.monospaced()) // l, 1 and I read apart
                                .focused($focus, equals: .password)
                                .onSubmit(save)
                        }
                    } else {
                        SecureField("New Password", text: $password.text, prompt: Text("Unchanged"))
                            .focused($focus, equals: .password)
                            .onSubmit { if password.value.isEmpty { save() } else { focus = .confirmation } }
                        SecureField("Re-enter Password", text: $password.confirmation)
                            .focused($focus, equals: .confirmation)
                            .onSubmit(save)
                    }
                    Toggle("Show password", isOn: Binding(get: { password.isRevealed }, set: {
                        Composition.finish()
                        password.reveal($0)
                        focus = .password
                    }))
                } footer: {
                    // One takes the other's place, so the buttons stay where they are.
                    Text("Changes only what Stow has saved. The archive keeps the password it was made with.")
                        .opacity(showsMismatch ? 0 : 1)
                        .accessibilityHidden(showsMismatch)
                        .overlay(alignment: .topLeading) {
                            if showsMismatch { correction(String(localized: "Passwords don’t match")) }
                        }
                }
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
                        .disabled(!canSave)
                }
            }
            .padding([.horizontal, .bottom], Space.xl)
        }
        .frame(width: 460)
        .onAppear {
            password.reveal(SettingsKeys.flag(SettingsKeys.showPassword))
            focus = .name
        }
    }

    private func save() {
        Composition.finish()
        guard canSave, case .success(let name) = newName else { return }
        do throws(ArchivePasswordVault.UpdateProblem) {
            try ArchivePasswordVault.update(entry, name: name, password: password.value)
            dismiss()
        } catch {
            problem = switch error {
            case .missing: String(localized: "This saved password was removed in the meantime.")
            case .failed: String(localized: "Stow couldn’t save this in your Keychain. Nothing has changed.")
            }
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
