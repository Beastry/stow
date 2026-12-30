import Foundation
import Testing
@testable import Stow

/// A preset that packs at once, picked in Finder's menu (#567). It swaps the saved passwords, so it takes its
/// turn with the suites that do.
extension VaultTests {
    @Suite("Packing at once with a preset", .serialized)
    @MainActor
    struct DirectPackTests {
        private static let secret = "sample harbor 4"

        /// What was asked, and what became of it. Each question is answered as the test says, by default with Cancel.
        @MainActor
        private final class Finder {
            let temp: TemporaryFolder, fake = FakeBookmarks(), jobs = BackgroundJobs(delay: .milliseconds(20))
            let actions: SystemActions, app: AppState
            private(set) var asked: [String] = []
            private(set) var notes: [PackPassword.Note?] = []
            private(set) var revealed: [URL] = []
            private(set) var failures: [Failure] = []
            var folder: URL?
            var conflict: ArchiveCreation.Conflict?
            var password: String?
            var afterFailure: Failure.Action?

            init() throws {
                temp = try TemporaryFolder()
                actions = SystemActions(jobs: jobs)
                app = AppState()
                actions.app = app
                actions.bookmarks = fake.bookmarks
                actions.reveal = { [unowned self] in revealed += $0 }
                actions.explainer = { [unowned self] failure, _ in
                    failures.append(failure)
                    defer { afterFailure = nil }
                    return afterFailure
                }
                actions.chooseFolder = { [unowned self] name in asked.append("another folder for \(name)"); return folder }
                actions.packQuestions.folder = { [unowned self] name, _ in asked.append("folder for \(name)"); return folder }
                actions.packQuestions.conflict = { [unowned self] name, format, folder in
                    guard !ArchiveCreation.existing(named: name, format: format, in: folder).isEmpty else { return .keepBoth }
                    asked.append("\(name) is taken")
                    return conflict
                }
                actions.packQuestions.password = { [unowned self] password, _, name in
                    asked.append("password for \(name)")
                    notes.append(password.note)
                    guard let typed = self.password else { return nil }
                    var given = password
                    given.text = typed
                    given.confirmation = typed
                    return given
                }
            }

            func write(_ files: [String: String]) throws {
                for (path, text) in files {
                    let url = temp.url.appending(path: path)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(text.utf8).write(to: url)
                }
            }

            func item(_ name: String) -> URL { temp.url.appending(path: name) }

            /// Everything in the preset's folder.
            func made(in name: String = "Out") -> [String] { TemporaryFolder.contents(of: item(name)) }
        }

        private func options(_ audience: Audience = .mac, _ format: PackFormat = .zip, _ change: (inout PackOptions) -> Void = { _ in }) -> PackOptions {
            var options = PackOptions()
            options.setAudience(audience)
            options.setCustomFormat(format)
            change(&options)
            return options
        }

        private func preset(_ options: PackOptions, template: String? = nil, in folder: PackPreset.Destination?,
                            password: String? = nil) -> PackPreset {
            PackPreset(name: "Client", settings: .init(options), nameTemplate: template, destination: folder,
                       passwordReference: password, packsAtOnce: true)
        }

        private func with(_ store: any ArchivePasswordStoring, _ body: () async throws -> Void) async throws {
            let previous = ArchivePasswordVault.store
            ArchivePasswordVault.store = store
            SavedPasswords.shared.load()
            defer {
                ArchivePasswordVault.store = previous
                SavedPasswords.shared.load()
            }
            try await body()
        }

        /// Every entry of an archive with what's in it.
        private func contents(of archive: URL, password: String? = nil, in temp: TemporaryFolder) async throws -> [String: String] {
            let folder = temp.url.appending(path: "read-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let listing = try await ArchiveEngine.shared.list(archive, password: password)
            var opened = Archive(listing: listing, url: archive)
            opened.source?.password = password
            _ = try await Extraction.run(opened, selection: nil, to: folder, options: .init()) { _ in }
            var found: [String: String] = [:]
            for path in TemporaryFolder.contents(of: folder) {
                found[path] = (try? String(contentsOf: folder.appending(path: path), encoding: .utf8)) ?? "folder"
            }
            return found
        }

        // MARK: The same archive

        /// Format, purpose, naming, rules, split and password: each as the Pack window's plan has it.
        @Test func itMakesWhatThePackWindowMakes() async throws {
            let settings = TestSettings([PackExclusions.key: PackExclusions(rules: [
                .init(kind: .suffix, scope: .anything, pattern: ".log")]).encoded])
            defer { settings.close() }
            let noise = (0..<9_000).map { "\($0 &* 2_654_435_761 % 1_000_003)" }.joined(separator: " ")
            let cases: [(PackOptions, String?)] = [
                (options(), nil),
                (options(.windows) { $0.setSplit(.custom(20_000)!) }, "{preset} {name}"),
                (options(.windows, .sevenZip) { $0.usesPassword = true }, "{name} {date}"),
                (options(.linux, .tarGz) { $0.ignoresExclusions = true }, "{name}")
            ]
            for (index, (options, template)) in cases.enumerated() {
                let finder = try Finder()
                defer { finder.temp.cleanUp() }
                try finder.write(["Site/index.html": "home", "Site/what?.txt": "odd name", "Site/debug.log": "log",
                                  "Site/.DS_Store": "finder", "Site/data.txt": noise])
                finder.password = Self.secret
                let out = try finder.fake.folder("Out", in: finder.temp), window = try finder.fake.folder("Window", in: finder.temp)
                let made = preset(options, template: template, in: out)

                // As `PackSheet` does it, with nothing changed.
                var chosen = PackPreferences.options()
                made.settings.apply(to: &chosen)
                var request = try await PackRequest.gather([finder.item("Site")], exclusions: PackExclusions.load())
                if chosen.ignoresExclusions { request = try await request.includingLeftOut() }
                var field = PackNameField(for: request)
                field.fill(with: made.naming())
                let plan = PackPlan(request: request, options: chosen, password: chosen.usesPassword ? Self.secret : "",
                                    name: Compatibility.archiveName(field.text, for: chosen.audience), destination: window.url)
                let controller = PackController()
                let expected = try await withCheckedThrowingContinuation { done in
                    controller.start(plan.job()) { done.resume(with: $0) }
                }

                await finder.actions.pack([finder.item("Site")], with: made)
                #expect(finder.made() == finder.made(in: "Window") && !finder.made().isEmpty, "case \(index)")
                #expect(finder.revealed.map(\.lastPathComponent) == expected.map(\.lastPathComponent))
                #expect(finder.failures.isEmpty && finder.app.packRequest == nil && finder.jobs.jobs.isEmpty)
                #expect(finder.asked == (chosen.usesPassword ? ["password for \(plan.name).7z"] : []))
                let password = chosen.usesPassword ? Self.secret : nil
                let direct = try await contents(of: try #require(finder.revealed.first), password: password, in: finder.temp)
                #expect(try await contents(of: try #require(expected.first), password: password, in: finder.temp) == direct, "case \(index)")
                #expect(direct.keys.contains { $0.hasSuffix("debug.log") } == chosen.ignoresExclusions, "case \(index)")
                #expect(direct.values.contains(noise))
                #expect(finder.fake.isBalanced, "Its folder is let go")
            }
        }

        // MARK: Passwords

        @Test func aSavedPasswordIsUsedWithoutAsking() async throws {
            let store = SampleStore("Handoff.zip")
            try await with(store) {
                let finder = try Finder()
                defer { finder.temp.cleanUp() }
                try finder.write(["note.txt": "private"])
                let made = preset(options(.mac, .sevenZip) { $0.usesPassword = true }, in: try finder.fake.folder("Out", in: finder.temp),
                                  password: SampleStore.entry("Handoff.zip").id)
                #expect(made.asksNothing)
                await finder.actions.pack([finder.item("note.txt")], with: made)
                #expect(finder.asked.isEmpty && finder.made() == ["note.7z"])
                let archive = try #require(finder.revealed.first)
                await expectEngineFailure(.passwordRequired) { _ = try await ArchiveEngine.shared.list(archive) }
                #expect(try await contents(of: archive, password: "sample password for Handoff.zip", in: finder.temp) == ["note.txt": "private"])
            }
        }

        /// Asked each time, removed, unreadable, or not one a ZIP can have: people are asked, and Cancel makes nothing.
        @Test func aMissingPasswordIsAskedForAndCancelMakesNothing() async throws {
            for reason in ["asked for", "removed", "locked", "unfit"] {
                let store = SampleStore("Handoff.zip")
                if reason == "unfit" { store.set("пароль", for: "Handoff.zip") }
                try await with(store) {
                    let finder = try Finder()
                    defer { finder.temp.cleanUp() }
                    try finder.write(["note.txt": "private"])
                    let made = preset(options(.windows) { $0.usesPassword = true }, in: try finder.fake.folder("Out", in: finder.temp),
                                      password: reason == "asked for" ? nil : reason == "removed" ? "gone" : SampleStore.entry("Handoff.zip").id)
                    if reason == "locked" { store.isLocked = true }
                    await finder.actions.pack([finder.item("note.txt")], with: made)
                    #expect(finder.asked == ["password for note.zip"], "\(reason)")
                    #expect(finder.notes == [reason == "removed" ? .removedFromPreset : reason == "locked" ? .unreadable : nil], "\(reason)")
                    #expect(finder.made().isEmpty && finder.revealed.isEmpty && finder.failures.isEmpty && finder.app.packRequest == nil, "\(reason)")
                    #expect(finder.jobs.jobs.isEmpty && finder.fake.isBalanced, "\(reason)")

                    finder.password = Self.secret
                    await finder.actions.pack([finder.item("note.txt")], with: made)
                    #expect(finder.made() == ["note.zip"], "\(reason)")
                    let archive = finder.item("Out/note.zip")
                    #expect(try await contents(of: archive, password: Self.secret, in: finder.temp) == ["note.txt": "private"], "\(reason)")
                    await #expect(throws: (any Error).self, "\(reason)") { try await contents(of: archive, in: finder.temp) }
                }
            }
        }

        private nonisolated final class DecliningStore: ArchivePasswordStoring, @unchecked Sendable {
            let base = SampleStore("Handoff.zip")
            func password(for identity: ArchivePasswordIdentity) -> String? { nil }
            func answer(for identity: ArchivePasswordIdentity) -> ArchivePasswordAnswer { .declined }
            func save(_ password: String, for identity: ArchivePasswordIdentity, displayName: String, reference: String?) throws {}
            func change(_ identity: ArchivePasswordIdentity, _ change: ArchivePasswordChange) throws {}
            func forget(_ identity: ArchivePasswordIdentity) throws {}
            func wipe() throws {}
            func entries() throws -> [ArchivePasswordEntry] { try base.entries() }
        }

        /// A "no" to macOS's own question about the Keychain ends it. A second question would ask the same thing again.
        @Test func turningDownTheKeychainStopsIt() async throws {
            try await with(DecliningStore()) {
                let finder = try Finder()
                defer { finder.temp.cleanUp() }
                try finder.write(["note.txt": "private"])
                finder.password = Self.secret
                let made = preset(options { $0.usesPassword = true }, in: try finder.fake.folder("Out", in: finder.temp),
                                  password: SampleStore.entry("Handoff.zip").id)
                await finder.actions.pack([finder.item("note.txt")], with: made)
                #expect(finder.asked.isEmpty && finder.made().isEmpty && finder.failures.isEmpty && finder.revealed.isEmpty)
                #expect(finder.app.packRequest == nil && finder.jobs.jobs.isEmpty)
            }
        }

        // MARK: Folders and names

        @Test func aPresetWithoutAFolderAsksForOne() async throws {
            let finder = try Finder()
            defer { finder.temp.cleanUp() }
            try finder.write(["a-01.txt": "a", "a-02.txt": "b", "Other/keep.txt": ""])
            let items = ["a-01.txt", "a-02.txt"].map(finder.item), made = preset(options(), template: "{name} {preset}", in: nil)
            #expect(!made.asksNothing)
            let before = finder.temp.contents()
            await finder.actions.pack(items, with: made)
            let name = finder.asked.first ?? ""
            #expect(name.hasPrefix("folder for ") && name.hasSuffix(" Client.zip") && finder.asked.count == 1)
            #expect(finder.temp.contents() == before)
            finder.folder = finder.item("Other")
            await finder.actions.pack(items, with: made)
            #expect(finder.revealed.map { "folder for " + $0.lastPathComponent } == [name])
            #expect(finder.made(in: "Other").count == 2)
        }

        @Test func aNameThatIsTakenIsAskedAbout() async throws {
            let finder = try Finder()
            defer { finder.temp.cleanUp() }
            try finder.write(["note.txt": "new", "Out/note.zip": "old"])
            let made = preset(options(), in: try finder.fake.folder("Out", in: finder.temp))
            await finder.actions.pack([finder.item("note.txt")], with: made)
            #expect(finder.asked == ["note is taken"] && finder.made() == ["note.zip"])
            finder.conflict = .keepBoth
            await finder.actions.pack([finder.item("note.txt")], with: made)
            #expect(finder.made() == ["note 2.zip", "note.zip"])
            #expect(try String(contentsOf: finder.item("Out/note.zip"), encoding: .utf8) == "old")
        }

        /// "Replace" was the answer to one file. It isn't carried to another folder after a failure.
        @Test func replacingIsNotCarriedToAnotherFolder() async throws {
            let finder = try Finder()
            defer { finder.temp.cleanUp() }
            try finder.write(["note.txt": "new", "Other/note.zip": "someone's"])
            let out = try finder.fake.folder("Out", in: finder.temp)
            finder.actions.packQuestions.conflict = { _, _, folder in
                // The disk goes away right after the question.
                try? FileManager.default.removeItem(at: folder)
                return .replace
            }
            finder.afterFailure = .chooseFolder
            finder.folder = finder.item("Other")
            await finder.actions.pack([finder.item("note.txt")], with: preset(options(), in: out))
            #expect(finder.failures.count == 1 && finder.asked == ["another folder for note.zip"])
            #expect(finder.made(in: "Other") == ["note 2.zip", "note.zip"])
            #expect(try String(contentsOf: finder.item("Other/note.zip"), encoding: .utf8) == "someone's")
        }

        @Test func stoppingLeavesNothing() async throws {
            let finder = try Finder()
            defer { finder.temp.cleanUp() }
            try finder.write(["note.txt": "new"])
            let made = preset(options(), in: try finder.fake.folder("Out", in: finder.temp))
            finder.actions.packQuestions.conflict = { [jobs = finder.jobs] _, _, _ in
                for job in jobs.jobs { jobs.stop(job.id) }
                return .keepBoth
            }
            await finder.actions.pack([finder.item("note.txt")], with: made)
            #expect(finder.made().isEmpty && finder.failures.isEmpty && finder.revealed.isEmpty && finder.jobs.jobs.isEmpty)
        }

        // MARK: What has to be seen first

        /// The Pack window opens with the preset picked, nothing is asked beside it, and nothing is made.
        @Test func whatNeedsALookOpensThePackWindow() async throws {
            for reason in ["folder gone", "folder refused", "format can't", "unreadable rules", "rules leave nothing", "links left out"] {
                let rules = switch reason {
                case "unreadable rules": "{broken"
                case "rules leave nothing": PackExclusions(rules: [.init(kind: .suffix, scope: .anything, pattern: ".txt")]).encoded
                default: ""
                }
                let settings = TestSettings([PackExclusions.key: rules])
                defer { settings.close() }
                let finder = try Finder()
                defer { finder.temp.cleanUp() }
                try finder.write(["Site/note.txt": "text"])
                if reason == "links left out" {
                    try FileManager.default.createSymbolicLink(atPath: finder.item("Site/link").path, withDestinationPath: "note.txt")
                }
                var made = preset(options(.windows), in: try finder.fake.folder("Out", in: finder.temp))
                if reason == "format can't" { made.settings.asksForPassword = true; made.settings.format = .tar }
                if reason == "folder gone" { try FileManager.default.removeItem(at: finder.item("Out")) }
                if reason == "folder refused" { finder.fake.allows = false }
                let before = finder.temp.contents()
                await finder.actions.pack([finder.item("Site")], with: made)
                let deadline = ContinuousClock.now + .seconds(10)
                while finder.app.packRequest == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                let request = try #require(finder.app.packRequest, "\(reason)")
                finder.app.packRequest = nil
                #expect(request.preset == made.id && request.roots == ["Site"], "\(reason)")
                #expect(finder.asked.isEmpty && finder.failures.isEmpty && finder.revealed.isEmpty, "\(reason)")
                #expect(finder.temp.contents() == before && finder.jobs.jobs.isEmpty && finder.fake.isBalanced, "\(reason)")
            }
        }

        /// Finder's menu can be older than the list: what's saved now decides.
        @Test func onlyAPresetThatStillSaysSoPacksAtOnce() async throws {
            let finder = try Finder()
            defer { finder.temp.cleanUp() }
            try finder.write(["note.txt": "text"])
            var list = PackPresets()
            let direct = try list.save(preset(options(), in: nil))
            var usual = preset(options(), in: nil)
            usual.id = UUID().uuidString
            usual.name = "Usual"
            usual.packsAtOnce = false
            try list.save(usual)
            let settings = TestSettings([PackPresets.key: list.encoded])
            defer { settings.close() }
            func settle() async throws {
                let deadline = ContinuousClock.now + .seconds(10)
                while finder.actions.pendingRequests > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            }
            finder.actions.perform(.compressWithPreset, ref: direct.id, on: [finder.item("note.txt")])
            try await settle()
            #expect(finder.asked == ["folder for note.zip"] && finder.app.packRequest == nil)
            for id in [usual.id, "deleted"] {
                finder.actions.perform(.compressWithPreset, ref: id, on: [finder.item("note.txt")])
                try await settle()
                let deadline = ContinuousClock.now + .seconds(10)
                while finder.app.packRequest == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                #expect(finder.app.packRequest?.preset == id)
                finder.app.packRequest = nil
            }
            #expect(finder.asked.count == 1)
        }

        @Test func aFileThatIsGoneIsNamed() async throws {
            let finder = try Finder()
            defer { finder.temp.cleanUp() }
            let made = preset(options(), in: try finder.fake.folder("Out", in: finder.temp))
            await finder.actions.pack([finder.item("gone.txt")], with: made)
            #expect(finder.failures.count == 1 && finder.made().isEmpty && finder.asked.isEmpty)
        }
    }
}
