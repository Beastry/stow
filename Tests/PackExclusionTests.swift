import Foundation
import Testing
@testable import Stow

private typealias Rule = PackExclusions.Rule

private func rules(_ rules: Rule...) -> PackExclusions { PackExclusions(rules: rules) }

private func name(_ pattern: String, _ scope: Rule.Scope = .anything) -> Rule { Rule(kind: .name, scope: scope, pattern: pattern) }
private func suffix(_ pattern: String, _ scope: Rule.Scope = .anything) -> Rule { Rule(kind: .suffix, scope: scope, pattern: pattern) }
private func wildcard(_ pattern: String, _ scope: Rule.Scope = .anything) -> Rule { Rule(kind: .wildcard, scope: scope, pattern: pattern) }

/// Files by relative path ("a/b.txt"); a path ending in "/" is an empty folder.
private func write(_ files: [String: String], in folder: URL) throws {
    for (path, text) in files {
        let url = folder.appending(path: path)
        let parent = path.hasSuffix("/") ? url : url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if !path.hasSuffix("/") { try Data(text.utf8).write(to: url) }
    }
}

private extension PackRequest {
    var paths: Set<String> { Set(files.map(\.path)) }
    var leftOutPaths: [String] { leftOut.map(\.file.path) }
}

@Suite("Packing exclusion rules")
struct PackExclusionRuleTests {
    struct Example: Sendable, CustomTestStringConvertible {
        let kind: PackExclusions.Rule.Kind
        let pattern: String
        let matches: [String]
        let others: [String]
        var testDescription: String { "\(kind) \(pattern)" }
    }

    @Test(arguments: [
        Example(kind: .name, pattern: "build", matches: ["build", "Build", "BUILD"], others: ["build.sh", "rebuild", "build ", ""]),
        // Nothing in a name is special, and a leading dot is a character like any other.
        Example(kind: .name, pattern: "a*b?.txt", matches: ["a*b?.txt"], others: ["aXbY.txt", "ab.txt"]),
        Example(kind: .name, pattern: ".env", matches: [".env", ".ENV"], others: ["env", "prod.env"]),
        Example(kind: .name, pattern: "[x]{y}\\z", matches: ["[x]{y}\\z"], others: ["x", "xyz"]),
        Example(kind: .suffix, pattern: ".log", matches: ["a.log", "A.LOG", "a.tar.log", "..log"], others: [".log", "catalog", "a.log.txt", "log"]),
        Example(kind: .suffix, pattern: ".tar.gz", matches: ["a.tar.gz", "a.b.Tar.Gz"], others: ["a.gz", "a.tar", ".tar.gz", "atar.gz"]),
        Example(kind: .suffix, pattern: ".gz", matches: ["a.gz", "a.tar.gz"], others: [".gz", "agz"]),
        Example(kind: .wildcard, pattern: "?.log", matches: ["a.log", "é.log", "👩‍👩‍👧.log"], others: ["ab.log", ".log"]),
        Example(kind: .wildcard, pattern: "*.log", matches: ["a.log", ".log", "a.b.LOG"], others: ["a.log.txt", "log"]),
        Example(kind: .wildcard, pattern: "draft-*", matches: ["draft-", "Draft-1.txt"], others: ["draft", "my draft-1"]),
        Example(kind: .wildcard, pattern: "a*b*c", matches: ["abc", "aXbYc", "abcbc", "abbbc"], others: ["ab", "acb", "abcd"]),
        Example(kind: .wildcard, pattern: "*a?c*", matches: ["abc", "xxaaacyy"], others: ["ac", "xacx"]),
        Example(kind: .wildcard, pattern: ".*", matches: [".git", ".DS_Store", "."], others: ["a.git"]),
        Example(kind: .wildcard, pattern: "[ab].txt", matches: ["[ab].txt"], others: ["a.txt"]),
    ])
    func matchesNames(_ example: Example) throws {
        let saved = try PackExclusions.pattern(from: example.pattern, kind: example.kind)
        #expect(saved == example.pattern)
        let matcher = PackExclusions.Matcher(rules(Rule(kind: example.kind, pattern: saved)))
        for name in example.matches { #expect(matcher.rule(for: name) != nil, "\(name)") }
        for name in example.others { #expect(matcher.rule(for: name) == nil, "\(name)") }
    }

    /// APFS keeps whichever form a name was written in, so both forms of an accent are one name.
    @Test func bothFormsOfAnAccentMatch() {
        let composed = "Caf\u{E9}", decomposed = "Cafe\u{301}"
        for (pattern, item) in [(composed, decomposed), (decomposed, composed)] {
            #expect(PackExclusions.Matcher(rules(name(pattern))).rule(for: item) != nil)
            #expect(PackExclusions.Matcher(rules(name(pattern.uppercased()))).rule(for: item) != nil)
            #expect(PackExclusions.Matcher(rules(suffix("." + pattern))).rule(for: "x." + item) != nil)
            #expect(PackExclusions.Matcher(rules(wildcard("*" + pattern + "?"))).rule(for: "x" + item + "1") != nil)
        }
        #expect(PackExclusions.Matcher(rules(name("Cafe"))).rule(for: composed) == nil)
        // The Mac's language doesn't come into it: a Turkish I is still an i.
        #expect(PackExclusions.Matcher(rules(name("BUILD-I"))).rule(for: "build-i") != nil)
    }

    @Test func foldersFilesLinksAndPackagesEachHaveTheirScope() {
        func applies(_ scope: Rule.Scope, isFolder: Bool = false, isLink: Bool = false, isPackage: Bool = false) -> Bool {
            PackExclusions.Matcher(rules(name("x", scope))).rule(for: "x", isFolder: isFolder, isLink: isLink, isPackage: isPackage) != nil
        }
        #expect(applies(.anything) && applies(.files) && !applies(.folders))
        #expect(applies(.anything, isFolder: true) && !applies(.files, isFolder: true) && applies(.folders, isFolder: true))
        #expect(applies(.anything, isLink: true) && !applies(.files, isLink: true) && !applies(.folders, isLink: true))
        for scope in Rule.Scope.allCases { #expect(applies(scope, isFolder: true, isPackage: true)) }
    }

    @Test func theFirstMatchingRuleIsTheReasonAndRulesThatAreOffDoNothing() {
        var off = wildcard("*.log")
        off.isEnabled = false
        let first = suffix(".log"), second = name("a.log")
        let matcher = PackExclusions.Matcher(rules(off, first, second))
        #expect(matcher.rule(for: "a.log")?.id == first.id)
        #expect(PackExclusions.Matcher(rules(off)).isEmpty)
        #expect(!rules(off).isActive && rules(off, first).isActive)
        #expect(PackExclusions.Matcher(PackExclusions()).rule(for: "a.log") == nil)
    }

    /// The pattern that makes a backtracking matcher take longer than anyone will wait.
    @Test(.timeLimit(.minutes(1))) func theWorstWildcardStaysCheap() throws {
        let hostile = try PackExclusions.pattern(from: String(repeating: "a*", count: 126) + "b", kind: .wildcard)
        let list = PackExclusions(rules: (0..<PackExclusions.maximumRules).map { _ in Rule(kind: .wildcard, pattern: hostile) })
        let matcher = PackExclusions.Matcher(list)
        #expect(matcher.rule(for: String(repeating: "a", count: 255)) == nil)
    }

    @Test func patternsAreTidiedOrRefused() throws {
        func problem(_ text: String, _ kind: Rule.Kind) -> PackExclusions.Problem? {
            do throws(PackExclusions.Problem) {
                _ = try PackExclusions.pattern(from: text, kind: kind)
                return nil
            } catch { return error }
        }
        #expect(try PackExclusions.pattern(from: "  node_modules\n", kind: .name) == "node_modules")
        #expect(try PackExclusions.pattern(from: "log", kind: .suffix) == ".log")
        #expect(try PackExclusions.pattern(from: "*.log", kind: .suffix) == ".log")
        #expect(try PackExclusions.pattern(from: "tar.gz", kind: .suffix) == ".tar.gz")
        #expect(try PackExclusions.pattern(from: "a***b**", kind: .wildcard) == "a*b*")
        for kind in Rule.Kind.allCases {
            #expect(problem("  ", kind) == .empty)
            #expect(problem("..", kind) == .empty)
            #expect(problem("a/b", kind) == .slash)
            #expect(problem(String(repeating: "a", count: 256), kind) == .tooLong)
        }
        #expect(problem("*", .suffix) == .empty)
        for everything in ["*", "**", "?", "*?*"] { #expect(problem(everything, .wildcard) == .matchesEverything) }
        #expect(problem("*", .name) == nil, "a file can be called *")
    }

    @Test func savingARuleReplacesItsOwnAndRefusesAnother() throws {
        var list = PackExclusions()
        var rule = name("Build", .folders)
        try list.save(rule)
        #expect(throws: PackExclusions.Problem.duplicate) { try list.save(name("build", .folders)) }
        try list.save(name("build", .files)) // another scope is another rule
        rule.pattern = " dist "
        try list.save(rule)
        #expect(list.rules.map(\.pattern) == ["dist", "build"])
        #expect(list.rules[0].id == rule.id, "a preset can go on referring to it")
        #expect(throws: PackExclusions.Problem.slash) { try list.save(name("a/b")) }
        list.rules = (0..<PackExclusions.maximumRules).map { name("rule \($0)") }
        #expect(throws: PackExclusions.Problem.tooMany) { try list.save(name("one more")) }
        list.rules[3].pattern = "edited"
        try list.save(list.rules[3])
    }

    @Test func savedRulesSurviveAndKeepTheirForm() throws {
        let rule = Rule(id: "1", kind: .suffix, scope: .files, pattern: ".tar.gz", isEnabled: false)
        let saved = PackExclusions(rules: [rule]).encoded
        // Version 1, as presets (#448) and older Stows will find it. Change it only with the version.
        #expect(saved == #"{"rules":[{"id":"1","isEnabled":false,"kind":"suffix","pattern":".tar.gz","scope":"files"}],"version":1}"#)
        #expect(PackExclusions(encoded: saved) == PackExclusions(rules: [rule]))
        #expect(PackExclusions().encoded.isEmpty)
        #expect(PackExclusions(encoded: "") == PackExclusions())

        let name = "PackExclusions.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        #expect(PackExclusions.load(from: store) == PackExclusions())
        store.set(saved, forKey: PackExclusions.key)
        #expect(PackExclusions.load(from: store).rules == [rule])
        #expect(QuickCompress.options(in: store).exclusions.rules == [rule])
    }

    /// Half a list would quietly pack what the lost rules were for, so it's all or nothing, said aloud.
    @Test(arguments: [
        "{", "[]", "null", #"{"version":1}"#,
        #"{"rules":[],"version":2}"#,
        #"{"rules":[{"id":"1","isEnabled":true,"kind":"regex","pattern":"a","scope":"files"}],"version":1}"#,
        #"{"rules":[{"id":"1","isEnabled":true,"kind":"name","pattern":"a/b","scope":"files"}],"version":1}"#,
        #"{"rules":[{"id":"1","isEnabled":true,"kind":"wildcard","pattern":"*","scope":"files"}],"version":1}"#,
        #"{"rules":[{"id":"1","isEnabled":true,"kind":"name","pattern":"a","scope":"files"},{"id":"1","isEnabled":true,"kind":"name","pattern":"b","scope":"files"}],"version":1}"#,
    ])
    func rulesThatCannotBeTrustedAreNotUsed(_ saved: String) {
        let list = PackExclusions(encoded: saved)
        #expect(!list.isReadable && list.rules.isEmpty && !list.isActive)
    }

    @Test func suggestionsAreValidAndOnlyEverAsked() throws {
        #expect(!PackExclusions().isActive, "nothing is left out until someone says so")
        var list = PackExclusions()
        for suggestion in PackExclusions.suggested {
            #expect(try PackExclusions.pattern(from: suggestion.pattern, kind: suggestion.kind) == suggestion.pattern)
            #expect(!list.includes(suggestion))
            list.set(suggestion, included: true)
            #expect(list.includes(suggestion))
        }
        #expect(list.rules.count == PackExclusions.suggested.count)
        #expect(PackExclusions(encoded: list.encoded) == list)
        #expect(!PackExclusions.suggested.contains { $0.pattern == ".git" }, "history isn't clutter")

        // One already typed by hand is the same rule: it's turned on, not added twice.
        var typed = name("NODE_MODULES")
        typed.isEnabled = false
        var own = rules(typed)
        let suggestion = PackExclusions.suggested[0]
        #expect(!own.includes(suggestion))
        own.set(suggestion, included: true)
        #expect(own.rules.count == 1 && own.rules[0].id == typed.id && own.includes(suggestion))
        own.set(suggestion, included: false)
        #expect(own.rules.isEmpty)

        // A suggestion edited into something else keeps its identity; the original gets another.
        var edited = PackExclusions()
        edited.set(suggestion, included: true)
        edited.rules[0].pattern = "vendor"
        edited.set(suggestion, included: true)
        #expect(Set(edited.rules.map(\.id)).count == 2)
        #expect(PackExclusions(encoded: edited.encoded) == edited)
    }
}

@Suite("Packing exclusions while reading")
struct PackExclusionScanTests {
    @Test func matchingFoldersAreLeftOutWholeAndNotOpened() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let project = temp.url.appending(path: "Project", directoryHint: .isDirectory)
        try write(["src/main.js": "main", "src/app.log": "log", ".log": "hidden", ".hidden/keep.txt": "keep",
                   "node_modules/a/index.js": "a", "node_modules/a/b.log": "b", "web/node_modules/c/index.js": "c",
                   "build": "a file called build", "out/build/x.o": "x"], in: project)
        let closed = project.appending(path: "node_modules")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path) }

        let list = rules(name("node_modules"), name("build", .folders), suffix(".log", .files))
        let request = PackRequest.collect([project], exclusions: list)
        #expect(request.paths == ["Project", "Project/src", "Project/src/main.js", "Project/.log", "Project/.hidden",
                                  "Project/.hidden/keep.txt", "Project/web", "Project/build", "Project/out"])
        #expect(request.leftOutPaths == ["Project/node_modules", "Project/out/build", "Project/src/app.log", "Project/web/node_modules"])
        #expect(request.leftOut.map(\.rule.pattern) == ["node_modules", "build", ".log", "node_modules"])
        #expect(request.exclusions == list)

        let report = request.report(options: PackOptions())
        #expect(report.leftOutByRule.map(\.rule.pattern) == ["node_modules", "build", ".log"])
        #expect(report.leftOutByRule.map(\.files.count) == [2, 1, 1])
        #expect(!report.isEmptiedByRules)
    }

    @Test func withoutRulesNothingChanges() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["P/node_modules/a.js": "a", "P/.DS_Store": "", "P/build/b.log": "b"], in: temp.url)
        let root = temp.url.appending(path: "P", directoryHint: .isDirectory)
        var off = name("node_modules")
        off.isEnabled = false
        let plain = PackRequest.collect([root])
        let gathered = try await PackRequest.gather([root], exclusions: rules(off))
        #expect(plain.paths == ["P", "P/node_modules", "P/node_modules/a.js", "P/.DS_Store", "P/build", "P/build/b.log"])
        #expect(gathered.files == plain.files)
        #expect(plain.leftOut.isEmpty && gathered.leftOut.isEmpty)
        #expect(gathered.report(options: PackOptions()) == Compatibility.report(for: plain.files, options: PackOptions()))
    }

    /// Whoever picks an item wants it, whatever it's called.
    @Test func chosenItemsAlwaysGoIn() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["node_modules/a/node_modules/b.js": "b", "node_modules/a/x.log": "x", "one.log": "1",
                   "Other/node_modules/c.js": "c"], in: temp.url)
        let chosen = ["node_modules", "one.log", "Other"].map { temp.url.appending(path: $0) }
        let request = PackRequest.collect(chosen, exclusions: rules(name("node_modules"), wildcard("node*"), suffix(".log")))
        // The rules that match the chosen folder rest inside it; the others still apply there.
        #expect(request.paths == ["node_modules", "node_modules/a", "node_modules/a/node_modules",
                                  "node_modules/a/node_modules/b.js", "one.log", "Other"])
        #expect(request.leftOutPaths == ["Other/node_modules", "node_modules/a/x.log"])
    }

    /// In a Tray group each item was put there by hand; the folder around them is only Stow's.
    @Test func itemsOfATrayGroupCountAsChosen() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let group = temp.url.appending(path: "Group", directoryHint: .isDirectory)
        try write(["app.log": "1", "build/build/x.o": "x", "src/build/y.o": "y", "src/z.log": "z"], in: group)
        let list = rules(suffix(".log"), name("build"))
        let request = PackRequest.collect([group], exclusions: list, groups: [group])
        #expect(request.paths == ["Group", "Group/app.log", "Group/build", "Group/build/build", "Group/build/build/x.o", "Group/src"])
        #expect(request.leftOutPaths == ["Group/src/build", "Group/src/z.log"])
        #expect(PackRequest.collect([group], exclusions: list).paths == ["Group", "Group/src"])
    }

    @Test func packagesStayWholeButCanBeLeftOutByName() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let root = temp.url.appending(path: "Root", directoryHint: .isDirectory)
        try write(["Tool.app/Contents/Resources/build/a.log": "a", "Tool.app/Contents/Info.plist": "",
                   "Kit.framework/Versions/A/build/b.log": "b", "after/c.log": "c", "Old.app/Contents/d.log": "d"], in: root)
        let request = PackRequest.collect([root], exclusions: rules(name("build"), suffix(".log"), name("Old.app", .files)))
        #expect(request.paths.contains("Root/Tool.app/Contents/Resources/build/a.log"))
        #expect(request.paths.contains("Root/Kit.framework/Versions/A/build/b.log"))
        #expect(request.leftOutPaths == ["Root/Old.app", "Root/after/c.log"], "the rules are back after a package")

        let app = root.appending(path: "Tool.app", directoryHint: .isDirectory)
        #expect(PackRequest.collect([app], exclusions: rules(name("build"), suffix(".log"))).leftOut.isEmpty)
    }

    @Test func linksAreNeverFollowed() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let root = temp.url.appending(path: "Root", directoryHint: .isDirectory)
        try write(["Outside/secret.log": "secret", "Root/keep.txt": "keep"], in: temp.url)
        let manager = FileManager.default
        try manager.createSymbolicLink(at: root.appending(path: "linked"), withDestinationURL: temp.url.appending(path: "Outside"))
        try manager.createSymbolicLink(at: root.appending(path: "build"), withDestinationURL: temp.url.appending(path: "Outside"))
        let list = rules(name("build", .folders), suffix(".log"))
        let request = PackRequest.collect([root], exclusions: list)
        #expect(request.paths == ["Root", "Root/keep.txt", "Root/linked", "Root/build"], "a link isn't a folder")
        #expect(request.leftOut.isEmpty)
        #expect(PackRequest.collect([root], exclusions: rules(name("build"))).leftOutPaths == ["Root/build"])
    }

    @Test func namesLikeAppleDoubleAreToldFromTheRealThing() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let root = temp.url.appending(path: "Root", directoryHint: .isDirectory)
        try write(["._notes.txt": "my own notes", "._empty": "", "._folder/inside.txt": "inside", "._folder/._deep": "deep", "plain.txt": "plain"], in: root)
        try Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]).write(to: root.appending(path: "._photo.jpg"))
        try Data(count: 4096).write(to: root.appending(path: "._zeroed"))
        var options = PackOptions()
        options.setAudience(.windows)
        let report = PackRequest.collect([root]).report(options: options)
        #expect(Set(report.included.map(\.path)) == ["Root", "Root/._notes.txt", "Root/._folder", "Root/._folder/inside.txt",
                                                     "Root/._folder/._deep", "Root/plain.txt"])
        #expect(report.included.count == 6 && report.renames.isEmpty)
        // A rule goes by the name alone. Finder's own never get as far as the rules: they aren't read.
        let ruled = PackRequest.collect([root], exclusions: rules(wildcard("._*")))
        #expect(ruled.leftOutPaths == ["Root/._folder", "Root/._notes.txt"])

        // Chosen by hand, each is what it is.
        let chosen = PackRequest.collect(["._photo.jpg", "._empty", "._notes.txt"].map { root.appending(path: $0) }).report(options: options)
        #expect(chosen.excluded.map(\.path) == ["._photo.jpg", "._empty"])
        #expect(chosen.included.map(\.path) == ["._notes.txt"])
    }

    /// The warnings are about what goes in, not about what the rules already kept out.
    @Test func compatibilityLooksOnlyAtWhatGoesIn() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let root = temp.url.appending(path: "Root", directoryHint: .isDirectory)
        try write(["build/what?.txt": "bad name", "build/.DS_Store": "x", "ok.txt": "ok"], in: root)
        try FileManager.default.createSymbolicLink(atPath: root.appending(path: "build/link").path, withDestinationPath: "ok.txt")
        var options = PackOptions()
        options.setAudience(.windows)
        let before = PackRequest.collect([root]).report(options: options)
        #expect(before.renames.count == 1 && before.excluded.count == 1 && before.leftOutLinks.count == 1)
        let after = PackRequest.collect([root], exclusions: rules(name("build"))).report(options: options)
        #expect(after.renames.isEmpty && after.excluded.isEmpty && after.leftOutLinks.isEmpty)
        #expect(after.leftOut.count == 1 && after.totalBytes == 2)
    }

    @Test func anEmptiedSelectionSaysWhichFolders() throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["Logs/a.log": "a", "Cache/b.log": "b", "Kept/c.txt": "c", "Bare/": "", "Finder/.DS_Store": "x"], in: temp.url)
        func report(_ names: String..., rules list: PackExclusions = rules(suffix(".log"), name(".DS_Store"))) -> PackReport {
            PackRequest.collect(names.map { temp.url.appending(path: $0, directoryHint: .isDirectory) }, exclusions: list)
                .report(options: PackOptions())
        }
        #expect(report("Logs", "Cache").isEmptiedByRules)
        #expect(report("Logs", "Cache").emptied == ["Logs", "Cache"])
        #expect(report("Logs", "Kept").emptied == ["Logs"])
        #expect(!report("Logs", "Kept").isEmptiedByRules)
        #expect(!report("Bare").isEmptiedByRules, "it was empty to begin with")
        #expect(!report("Finder").isEmptiedByRules, "and so was this, to anyone looking")
        #expect(!report("Logs", rules: PackExclusions()).isEmptiedByRules)
    }

    @Test func turningTheRulesOffBringsEverythingBack() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let root = temp.url.appending(path: "Root", directoryHint: .isDirectory)
        try write(["node_modules/a/b.js": "b", "x.log": "x", "keep.txt": "k", "node_modules/c.log": "c"], in: root)
        let request = PackRequest.collect([root], exclusions: rules(name("node_modules"), suffix(".log")))
        let everything = try await request.includingLeftOut()
        #expect(everything.paths == PackRequest.collect([root]).paths)
        #expect(everything.files.count == everything.paths.count)
        #expect(everything.leftOut.isEmpty)
        #expect(everything.exclusions == request.exclusions && everything.roots == request.roots)

        var options = PackOptions()
        options.ignoresExclusions = true
        options.resetToPurposeDefaults()
        #expect(!options.ignoresExclusions)
    }

    @Test func readingStopsWhenCancelled() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["Root/a.txt": "a", "Root/b/c.txt": "c"], in: temp.url)
        let root = temp.url.appending(path: "Root", directoryHint: .isDirectory)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await PackRequest.gather([root], exclusions: rules(name("b")))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

@MainActor
@Suite("Packing exclusions in drafts", .serialized)
struct PackExclusionDraftTests {
    @Test func aDraftHoldsWhatTheRulesLetInWhenItWasAdded() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["One/node_modules/a.js": "a", "One/keep.txt": "1", "Two/node_modules/b.js": "b", "Two/keep.txt": "2"], in: temp.url)
        var list = rules(name("node_modules"))
        let draft = ArchiveDraft(options: PackOptions(), rules: { list })
        defer { draft.close() }
        await draft.add([temp.url.appending(path: "One", directoryHint: .isDirectory)])
        #expect(Set(draft.files.map(\.path)) == ["One", "One/keep.txt"])
        #expect(draft.leftOut.map(\.file.path) == ["One/node_modules"])

        // A rule edited later has no say over what's already in the draft.
        list = PackExclusions()
        await draft.add([temp.url.appending(path: "Two", directoryHint: .isDirectory)])
        #expect(Set(draft.files.map(\.path)).isSuperset(of: ["One/keep.txt", "Two/node_modules/b.js"]))
        #expect(!draft.files.contains { $0.path.hasPrefix("One/node_modules") })

        await draft.prepareSave()?.value
        let request = try #require(draft.packRequest)
        #expect(request.leftOut.map(\.file.path) == ["One/node_modules"])
        #expect(request.report(options: PackOptions()).leftOut.count == 1)
        draft.packRequest = nil

        draft.selection = ["One"]
        draft.removeSelection()
        #expect(draft.leftOut.isEmpty)
        draft.undoManager.undo()
        #expect(draft.leftOut.count == 1 && draft.files.contains { $0.path == "One/keep.txt" })
        draft.undoManager.undo()
        draft.undoManager.undo()
        #expect(draft.leftOut.isEmpty && draft.files.isEmpty)
    }

    @Test func theSameNameTwiceKeepsEachItsOwnLeftovers() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["1/App/x.log": "1", "1/App/a.txt": "1", "2/App/x.log": "2", "2/App/a.txt": "2"], in: temp.url)
        let draft = ArchiveDraft(options: PackOptions(), rules: { rules(suffix(".log")) })
        defer { draft.close() }
        await draft.add([temp.url.appending(path: "1/App", directoryHint: .isDirectory)])
        await draft.add([temp.url.appending(path: "2/App", directoryHint: .isDirectory)])
        let roots = Set(draft.files.filter { !$0.path.contains("/") }.map(\.path))
        #expect(roots.count == 2)
        #expect(Set(draft.leftOut.map { $0.file.path }) == Set(roots.map { $0 + "/x.log" }))
    }
}

/// What the archives really hold, read back by the engine.
@MainActor
@Suite("Packing exclusions in archives", .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled — run scripts/fetch-7zip.sh"))
struct PackExclusionArchiveTests {
    private static let list = rules(name("node_modules"), name("build", .folders), suffix(".log", .files))

    private func sources(in temp: TemporaryFolder) throws -> [URL] {
        try write(["Site/index.html": "<p>site</p>", "Site/node_modules/a/index.js": "a", "Site/debug.log": "log",
                   "Site/sub/build/out.o": "out", "Site/sub/code.c": "int main;", "Site/Tool.app/Contents/build/x.log": "kept",
                   "Docs/read.me": "docs", "Docs/._mine.txt": "my own", "Docs/build/page.html": "page", "notes.log": "chosen"], in: temp.url)
        // Finder's own, which stays out as it always has.
        try Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]).write(to: temp.url.appending(path: "Docs/._read.me"))
        return ["Site", "Docs", "notes.log"].map { temp.url.appending(path: $0) }
    }

    private static let site: [String: String] = ["Site/index.html": "<p>site</p>", "Site/sub/code.c": "int main;",
                                                 "Site/Tool.app/Contents/build/x.log": "kept"]

    /// Every file in the archive with its bytes, and every folder's path.
    private func open(_ archive: URL, in temp: TemporaryFolder) async throws -> (files: [String: String], folders: Set<String>) {
        let operation = try await ArchiveEngine.shared.extract(archive, paths: [], password: nil) { _ in }
        defer { ArchiveEngine.shared.discard(operation) }
        let folder = temp.url.appending(path: "Opened \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try await ArchiveEngine.shared.receive(operation, into: folder)
        var files: [String: String] = [:], folders: Set<String> = []
        // By the archive's own list: FileManager's leaves out names that start with "._".
        for entry in try await ArchiveEngine.shared.list(archive).entries {
            if entry.isFolder {
                folders.insert(entry.path)
            } else {
                files[entry.path] = String(decoding: try Data(contentsOf: folder.appending(path: entry.path)), as: UTF8.self)
            }
        }
        #expect(Set(try FileManager.default.subpathsOfDirectory(atPath: folder.path)).isSubset(of: folders.union(files.keys)))
        return (files, folders)
    }

    private func output(_ temp: TemporaryFolder) throws -> URL {
        let folder = temp.url.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test(arguments: [PackFormat.zip, .sevenZip, .tarGz])
    func oneArchiveHoldsExactlyWhatTheRulesLetIn(format: PackFormat) async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let request = try await PackRequest.gather(try sources(in: temp), exclusions: Self.list)
        var options = PackOptions()
        options.setAudience(.linux)
        options.setCustomFormat(format)
        let report = request.report(options: options)
        let result = try await ArchiveCreation.run(
            report.items, totalBytes: report.totalBytes, attributes: false,
            request: CreateRequest(operationID: UUID().uuidString, archiveName: "All", format: format),
            named: "All", in: try output(temp)) { _ in }
        let opened = try await open(try #require(result.placed.first), in: temp)
        #expect(opened.files == Self.site.merging(["Docs/read.me": "docs", "Docs/._mine.txt": "my own", "notes.log": "chosen"]) { $1 })
        #expect(opened.folders == ["Site", "Site/sub", "Site/Tool.app", "Site/Tool.app/Contents", "Site/Tool.app/Contents/build", "Docs"])
    }

    /// Each archive gets its own share, and a queued one keeps the rules it was submitted with.
    @Test func separateArchivesFollowTheSameRules() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        var list = Self.list
        let request = try await PackRequest.gather(try sources(in: temp), exclusions: list)
        let destination = try output(temp)
        let reports = request.separateReports(options: PackOptions(), password: "", overrides: [:])
        #expect(reports.map(\.0) == ["Site", "Docs", "notes"])
        #expect(reports.map(\.1.leftOut.count) == [3, 1, 0])
        let jobs = reports.map { name, report in
            PackController.Job(items: report.items, totalBytes: report.totalBytes, attributes: false,
                               request: CreateRequest(operationID: UUID().uuidString, archiveName: name, format: .zip),
                               name: name, destination: destination)
        }
        let queue = SeparatePackQueue()
        queue.start(jobs, cleanupDirectory: nil, cleanupOnlyOnSuccess: false, cleaned: { _ in }, completion: { _ in })
        list.rules = [name("index.html")]
        #expect(request.exclusions == Self.list)
        let deadline = ContinuousClock.now + .seconds(30)
        while queue.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(queue.rows.allSatisfy { $0.phase == .completed })
        let expected: [[String: String]] = [Self.site, ["Docs/read.me": "docs", "Docs/._mine.txt": "my own"], ["notes.log": "chosen"]]
        for (row, files) in zip(queue.rows, expected) {
            #expect(try await open(try #require(row.placed.first), in: temp).files == files)
        }
    }

    @Test func quickCompressUsesTheRulesItWasStartedWith() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        let items = try sources(in: temp)
        var options = PackOptions()
        options.exclusions = Self.list
        let archive = temp.url.appending(path: "Site.zip")
        try await EnginePacker().pack([items[0]], options: options, to: archive) { _ in }
        #expect(try await open(archive, in: temp).files == Self.site)
    }

    /// There's no window to say it in beforehand, so it stops and says why.
    @Test func quickCompressRefusesWhatItCannotExplain() async throws {
        let temp = try TemporaryFolder()
        defer { temp.cleanUp() }
        try write(["Logs/a.log": "a"], in: temp.url)
        let logs = temp.url.appending(path: "Logs", directoryHint: .isDirectory)
        let archive = temp.url.appending(path: "Logs.zip")
        for list in [Self.list, PackExclusions(encoded: "{broken")] {
            var options = PackOptions()
            options.exclusions = list
            await expectEngineFailure(.failed) { try await EnginePacker().pack([logs], options: options, to: archive) { _ in } }
            #expect(!FileManager.default.fileExists(atPath: archive.path))
        }
    }
}
