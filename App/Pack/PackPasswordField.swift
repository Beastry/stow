import SwiftUI

/// The password a new archive gets, typed twice or shown, suggested, or picked from the saved ones: in the
/// Pack window, and on the card that asks for it when nothing else is left to choose (`NewPasswordCard`).
struct PackPasswordField: View {
    @Binding var password: PackPassword
    let focus: FocusState<PackSheet.Field?>.Binding
    @State private var savedPasswords = SavedPasswords.shared
    @Environment(\.reducesMotion) private var reduceMotion

    var body: some View {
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
                .focused(focus, equals: .password)
                .revealsKeyboardFocus(focus.wrappedValue == .password)
                .onSubmit { if password.needsConfirmation { focus.wrappedValue = .confirmation } }
                suggestButton
            }
            if password.needsConfirmation {
                HStack(spacing: Space.s) {
                    Color.clear.frame(width: 18, height: 1)
                    SecureField("Re-enter Password", text: $password.confirmation)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .focused(focus, equals: .confirmation)
                        .revealsKeyboardFocus(focus.wrappedValue == .confirmation)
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
                    case .unreadable, .declined: Text("Couldn’t read that password from Keychain.")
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
    }

    private var showsMismatch: Bool {
        guard password.needsConfirmation, !password.confirmation.isEmpty, password.confirmation != password.value else { return false }
        return !password.value.hasPrefix(password.confirmation) || focus.wrappedValue != .confirmation
    }

    private func useSavedPassword(_ entry: ArchivePasswordEntry) {
        password.pick(entry, from: savedPasswords)
        if password.note != .unreadable, password.note != .declined { focus.wrappedValue = .password }
    }

    private var suggestButton: some View {
        Button("Suggest") {
            password.suggest(Self.suggestedPassword())
            focus.wrappedValue = .password
        }
        .controlSize(.large)
        .revealsKeyboardFocus()
    }

    private func setRevealsPassword(_ reveals: Bool) {
        Composition.finish()
        password.reveal(reveals)
        // Swapping the secure field for a plain one would otherwise drop the caret.
        focus.wrappedValue = .password
    }

    private static func suggestedPassword() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return (0..<4).map { _ in String((0..<4).map { _ in alphabet.randomElement()! }) }.joined(separator: "-")
    }
}
