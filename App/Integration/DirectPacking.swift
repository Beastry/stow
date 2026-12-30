import AppKit
import SwiftUI

/// What a preset that packs at once (`PackPreset.packsAtOnce`) makes of a selection in Finder (#567): the
/// archive the Pack window would make if nothing were changed in it.
struct DirectPack: Sendable {
    let request: PackRequest
    let options: PackOptions
    let report: PackReport
    let naming: PackNaming
    /// The archive's, without its extension.
    let name: String
    /// The Pack window would show something that isn't true of every archive this preset makes, and that costs
    /// people files or a password: it opens instead, and says what. What's only true of the preset, such as a
    /// format some app can't open, was said where it's edited.
    let needsReview: Bool

    @concurrent
    static func reading(_ items: [URL], with preset: PackPreset, startingWith defaults: PackOptions,
                        rules: PackExclusions) async throws(CancellationError) -> DirectPack {
        var options = defaults
        preset.settings.apply(to: &options)
        var request = try await PackRequest.gather(items, exclusions: rules)
        if options.ignoresExclusions { request = try await request.includingLeftOut() }
        let report = request.report(options: options)
        var field = PackNameField(for: request)
        let naming = preset.naming()
        field.fill(with: naming)
        return DirectPack(request: request, options: options, report: report, naming: naming,
                          name: Compatibility.archiveName(field.text, for: options.audience),
                          needsReview: !preset.settings.conflicts.isEmpty || report.included.isEmpty
                              || report.isEmptiedByRules || !report.leftOutLinks.isEmpty
                              || (!options.ignoresExclusions && !rules.isReadable))
    }

    /// What it asks for when the preset doesn't say, each on its own. Nil when people cancel, and then nothing is made.
    @MainActor struct Questions {
        var folder: @MainActor (_ fileName: String, _ request: PackRequest) async -> URL? = { fileName, request in
            BackgroundJobs.current?.pause()
            defer { BackgroundJobs.current?.resume() }
            await ApplicationLifecycle.shared.comeForward()
            guard let folder = await PackDestination.choose(
                for: fileName, startingAt: request.directory,
                severalFolders: GatherDestination.sources(of: request.origins).count > 1) else { return nil }
            GatherDestination.remember(folder, for: request.origins)
            return folder
        }
        var conflict: @MainActor (_ name: String, _ format: PackFormat, _ folder: URL) async -> ArchiveCreation.Conflict? = {
            await PackDestination.conflict(named: $0, format: $1, in: $2)
        }
        /// Starts from what the preset's saved password came to, which may be a note about why there's none.
        var password: @MainActor (_ password: PackPassword, _ options: PackOptions, _ fileName: String) async -> PackPassword? = { password, options, fileName in
            await Prompts.show { answer in
                NewPasswordCard(fileName: fileName, options: options, password: password, answer: answer)
            }
        }
    }
}

extension SystemActions {
    /// Compress with a preset that packs at once, behind Finder as Quick Compress is.
    func pack(_ items: [URL], with preset: PackPreset) async {
        guard !items.contains(where: FolderAccess.isGone) else {
            _ = await explain(EngineError(CocoaError(.fileReadNoSuchFile)), packing: items, in: items[0].deletingLastPathComponent())
            return
        }
        guard await canRead(items, asking: { String(localized: "Stow needs to read “\($0)” to compress it.") }) else { return }
        let job = jobs.begin(.compress, name: items.count == 1 ? items[0].lastPathComponent : preset.name)
        defer { jobs.end(job) }
        await jobs.serving(job) { await pack(items, with: preset, as: job) }
    }

    private func pack(_ items: [URL], with preset: PackPreset, as job: BackgroundJob.ID) async {
        // As they are now: Settings may change while a question is open.
        let defaults = PackPreferences.options(), rules = PackExclusions.load(), threads = PackPreferences.threads
        // Reading a big folder takes a while, and Stop ends that too.
        guard let direct = try? await jobs.run(job, name: jobs.name(of: job), { _ in
            try await DirectPack.reading(items, with: preset, startingWith: defaults, rules: rules)
        }) else { return }
        var access: PackDestinationAccess?
        if let folder = preset.destination, !direct.needsReview {
            access = try? PackDestinationAccess(folder, bookmarks: bookmarks)
            if let renewed = access?.renewed { PackPresets.renewFolder(of: preset.id, from: folder, to: renewed) }
        }
        // The window says what's wrong, and with a folder that can't be reached, asks for another.
        guard !direct.needsReview, access != nil || preset.destination == nil else {
            jobs.end(job)
            return await review(items, preset: preset.id)
        }
        let format = direct.options.format, fileName = direct.name + "." + format.fileExtension
        var folder = access?.folder
        if folder == nil { folder = await packQuestions.folder(fileName, direct.request) }
        guard let folder, let conflict = await packQuestions.conflict(direct.name, format, folder) else { return }
        // Last, so it's the password as it's saved at this moment, and nobody unlocks a Keychain for nothing.
        var password = PackPassword()
        if direct.options.usesPassword {
            password.follow(preset: preset.passwordReference, after: nil, from: .shared)
            // They were asked for their Keychain and said no. That's an answer to all of this.
            if password.note == .declined { return }
            if !password.isUsable(for: direct.options) {
                guard let given = await packQuestions.password(password, direct.options, fileName) else { return }
                password = given
            }
            guard password.isUsable(for: direct.options) else { return }
        }
        let plan = PackPlan(request: direct.request, options: direct.options, password: password.value, threads: threads,
                            name: direct.name, naming: direct.naming, destination: folder, access: access, conflict: conflict)
        await create(plan.job(direct.report), named: fileName, from: items, as: job)
    }

    private func create(_ planned: PackController.Job, named fileName: String, from items: [URL], as job: BackgroundJob.ID) async {
        var pack = planned
        while true {
            do {
                let now = pack
                let made = try await jobs.run(job, name: fileName) { report in
                    defer { withExtendedLifetime(now.access) {} }
                    return try await ArchiveCreation.run(now.items, totalBytes: now.totalBytes, attributes: now.attributes, request: now.request,
                                                         named: now.name, in: now.destination, conflict: now.conflict, onProgress: report)
                }
                jobs.end(job)
                return reveal(made.placed)
            } catch {
                switch await explain(EngineError(error), packing: items, in: pack.destination) {
                case .tryAgain:
                    continue
                case .chooseFolder:
                    guard let folder = await chooseFolder(fileName) else { return }
                    pack.move(to: folder)
                case .showInFinder, .openInStow, .openInFinder, nil:
                    return
                }
            }
        }
    }

    /// The Pack window with the preset picked: for one that says so, and whenever a preset can't pack at once.
    func review(_ items: [URL], preset: PackPreset.ID?) async {
        // Finder's menu can be older than the preset, and have left Finder in front.
        if Prompts.comesForward { await ApplicationLifecycle.shared.comeForward() }
        app?.pack(items, preset: preset, fromFinder: true)
    }
}

/// "Choose a password for “Report.zip”": all that's left to ask when a preset packs at once and its password
/// is asked for each time, or its saved one is gone. The field and its rules are the Pack window's.
struct NewPasswordCard: View {
    let fileName: String
    let options: PackOptions
    @State var password: PackPassword
    let answer: (PackPassword?) -> Void
    @FocusState private var focus: PackSheet.Field?

    var body: some View {
        PromptCard(symbol: "lock.fill", title: String(localized: "Choose a password for “\(fileName)”"),
                   message: String(localized: "Whoever opens the archive needs it. Stow can’t recover it for you.")) {
            VStack(alignment: .leading, spacing: Space.s) {
                PackPasswordField(password: $password, focus: $focus)
                if !password.value.isEmpty, !options.canUse(password.value) {
                    Label {
                        Text(verbatim: SevenZip.zipPasswordRule)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 18 + Space.s)
                }
            }
            .padding(.leading, 32 + Space.m)
        } buttons: {
            Button("Cancel", role: .cancel) { answer(nil) }
                .keyboardShortcut(.cancelAction)
            Button("Pack") {
                Composition.finish()
                if password.isUsable(for: options) { answer(password) }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.glassProminent)
            .disabled(!password.isUsable(for: options))
        }
        .onAppear {
            // Settings › Passwords: visible by default also lets Chinese and Japanese input methods work.
            if password.value.isEmpty { password.reveal(SettingsKeys.flag(SettingsKeys.showPassword)) }
            focus = .password
        }
        .onChange(of: SavedPasswords.shared.revision) {
            if !password.follow(.shared) { focus = .password }
        }
    }
}
