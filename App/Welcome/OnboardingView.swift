import SwiftUI

struct OnboardingView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var associations = Associations()
    @State private var integration = IntegrationSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text("Welcome to Stow")
                .font(.title.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: Space.l) {
                ForEach(OnboardingStep.allCases) { step in
                    HStack(alignment: .top, spacing: Space.m) {
                        Image(systemName: step.systemImage)
                            .font(.title2)
                            .foregroundStyle(.accentText)
                            .frame(width: 28)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Text(step.title).font(.headline).accessibilityAddTraits(.isHeader)
                            Text(detail(for: step))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if step == .archives {
                                // The Finder menu's own symbols for the same three actions.
                                VStack(alignment: .leading, spacing: Space.xs) {
                                    ability("Preview without extracting", systemImage: "eye")
                                    ability("Extract into a folder you choose", systemImage: "folder.badge.plus")
                                    ability("Pack for Windows, Mac, Linux and the web", systemImage: "archivebox")
                                }
                                .padding(.vertical, Space.xs)
                            }
                            action(for: step)
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Get Started", action: finish)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .background {
                        // Escape does the same: there's nothing here to cancel.
                        Button(action: finish) { EmptyView() }
                            .keyboardShortcut(.cancelAction)
                            .focusable(false) // Tab skips it
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
            }
        }
        .padding(Space.xl)
        .frame(width: 560)
        .fixedSize(horizontal: true, vertical: true)
        // The heading says the title; the window keeps it for the Window menu and VoiceOver.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .onAppear(perform: refresh)
        // Closing the window counts as skipping: it never comes back by itself (Help › Welcome to Stow does).
        .onDisappear {
            Onboarding.markCompleted()
            OnboardingRouter.shared.isFirstLaunchGuide = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func ability(_ text: LocalizedStringKey, systemImage: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: systemImage)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func detail(for step: OnboardingStep) -> String {
        switch step {
        case .fileTypes:
            let names = associations.rows.filter { $0.type.suggested && $0.opensWithStow }.map(\.type.name)
            return Onboarding.fileTypeSummary(names)
        case .finder:
            return integration.finderExtensionEnabled
                ? String(localized: "The Finder menu is on.") : String(localized: "The Finder menu is off.")
        default: return step.detail
        }
    }

    @ViewBuilder private func action(for step: OnboardingStep) -> some View {
        switch step {
        case .archives:
            // Honest about where it goes: the browser downloads it, and nothing opens by itself.
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Button("Download Sample Archive") {
                    app.downloadSample()
                }
                .help("Opens the download in your browser")
                Text("It downloads in your browser. Open the ZIP to try Stow.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .fileTypes:
            Button("Choose File Types…") { showSettings(.fileTypes) }
        case .finder:
            Button("Finder & Permissions…") { showSettings(.integration) }
        case .tray:
            Button(app.tray.isEnabled ? String(localized: "Show Tray") : String(localized: "Enable Tray")) {
                app.tray.setEnabled(true)
                app.tray.show()
            }
        }
    }

    private func showSettings(_ pane: SettingsPane) {
        SettingsRouter.shared.show(pane)
    }

    private func refresh() {
        associations.refresh()
        integration.refresh()
    }

    private func finish() {
        Onboarding.markCompleted()
        if OnboardingRouter.shared.isFirstLaunchGuide, app.archiveDraft == nil,
           !app.archiveSessions.contains(where: { $0.usesBrowserWindow || $0.glance.isShown }) {
            app.showMainWindow()
        }
        dismissWindow(id: "onboarding")
    }
}
