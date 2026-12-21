import Foundation
import UniformTypeIdentifiers

/// The rules for what packing leaves out by name (#446): one list, edited in Settings › Packing and
/// read by every way of making an archive.
///
/// **What a rule looks at.** One item's own name, never its path, so nothing in a rule crosses a
/// `/` and a pattern can't contain one. Upper and lower case count as the same, by Unicode's
/// lower-case mapping whatever the Mac's language, and so do the two ways of writing an accent
/// ("é" as one character or as "e" plus an accent).
///
/// | Kind | Matches | Example |
/// | --- | --- | --- |
/// | `name` | the whole name, every character literal | `build` leaves out `Build`, not `build.sh` |
/// | `suffix` | the end of a longer name | `.tar.gz` leaves out `a.tar.gz`, not `a.gz`; `.gz` leaves out both; `.env` leaves out `prod.env`, not `.env` |
/// | `wildcard` | the whole name, with `*` for any run of characters (or none) and `?` for exactly one | `?.log` leaves out `a.log`, not `ab.log`; `*.log` leaves out `.log` too |
///
/// A leading dot isn't special, and there are no other special characters: `[`, `{` and `\` stand
/// for themselves.
///
/// **What a match does.** A folder goes with everything in it, and isn't opened to find out what
/// that is. A link goes by its own name and is never followed.
///
/// **What rules never touch** (`PackExclusionWalk`): the items people chose, and whatever is inside
/// an app or another package.
///
/// **Cost.** No regular expressions and no recursion: a name is compared with each rule once, and a
/// wildcard takes at most name length × pattern length steps. Patterns stop at 255 characters, as
/// names do, and a list at 200 rules.
nonisolated struct PackExclusions: Equatable, Sendable {
    struct Rule: Codable, Hashable, Identifiable, Sendable {
        enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
            case name, suffix, wildcard
            var id: Self { self }
        }

        /// A link is neither a folder nor a file: only a rule for `anything` matches one. A package
        /// is both, a folder on disk that Finder shows as a file.
        enum Scope: String, Codable, CaseIterable, Identifiable, Sendable {
            case anything, folders, files
            var id: Self { self }
        }

        /// Stays the same however the rule is edited, so a preset (#448) can refer to it.
        var id = UUID().uuidString
        var kind: Kind
        var scope = Scope.anything
        /// As `pattern(from:kind:)` left it.
        var pattern: String
        var isEnabled = true

        /// The same rule, apart from its identity and whether it's on.
        func matchesSameNames(as other: Rule) -> Bool {
            kind == other.kind && scope == other.scope && pattern.lowercased() == other.pattern.lowercased()
        }
    }

    static let maximumRules = 200
    static let maximumPatternLength = 255

    var rules: [Rule] = []
    /// False when what's saved is damaged or from a newer Stow. Nothing is left out then, and
    /// packing says so instead of quietly including what a rule was meant to keep out.
    var isReadable = true

    /// Some rule is on.
    var isActive: Bool { rules.contains(where: \.isEnabled) }

    // MARK: - Patterns

    enum Problem: Error, Equatable, Sendable {
        case empty, slash, matchesEverything, tooLong, duplicate, tooMany
    }

    /// What a rule stores for what people typed: spaces around it go, and a suffix gets the dot it
    /// starts with, so "log" and "*.log" both mean ".log" and never match "catalog".
    static func pattern(from text: String, kind: Rule.Kind) throws(Problem) -> String {
        var pattern = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .suffix {
            pattern = String(pattern.drop { $0 == "*" })
            if !pattern.isEmpty, !pattern.hasPrefix(".") { pattern = "." + pattern }
        }
        guard pattern.contains(where: { $0 != "." }) else { throw .empty }
        guard !pattern.unicodeScalars.contains("/") else { throw .slash }
        guard pattern.count <= maximumPatternLength else { throw .tooLong }
        if kind == .wildcard {
            guard pattern.contains(where: { $0 != "*" && $0 != "?" }) else { throw .matchesEverything }
            while pattern.contains("**") { pattern = pattern.replacingOccurrences(of: "**", with: "*") }
        }
        return pattern
    }

    /// Adds `rule`, or puts it in the place of the one with its identity.
    mutating func save(_ rule: Rule) throws(Problem) {
        var rule = rule
        rule.pattern = try Self.pattern(from: rule.pattern, kind: rule.kind)
        guard !rules.contains(where: { $0.id != rule.id && $0.matchesSameNames(as: rule) }) else { throw .duplicate }
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            guard rules.count < Self.maximumRules else { throw .tooMany }
            rules.append(rule)
        }
    }

    // MARK: - Suggested rules

    /// What developer tools make again by themselves, plus logs and Finder's own file. Offered in
    /// Settings, never on by themselves. `build` and `dist` are for folders only, because scripts
    /// often have those names. Version control isn't here: leaving `.git` out loses history.
    static let suggested: [Rule] = [
        .init(id: "suggested.node_modules", kind: .name, pattern: "node_modules"),
        .init(id: "suggested.build", kind: .name, scope: .folders, pattern: "build"),
        .init(id: "suggested.dist", kind: .name, scope: .folders, pattern: "dist"),
        .init(id: "suggested.swift-build", kind: .name, scope: .folders, pattern: ".build"),
        .init(id: "suggested.derived-data", kind: .name, scope: .folders, pattern: "DerivedData"),
        .init(id: "suggested.gradle", kind: .name, scope: .folders, pattern: ".gradle"),
        .init(id: "suggested.pycache", kind: .name, scope: .folders, pattern: "__pycache__"),
        .init(id: "suggested.venv", kind: .name, scope: .folders, pattern: ".venv"),
        .init(id: "suggested.log", kind: .suffix, scope: .files, pattern: ".log"),
        .init(id: "suggested.ds-store", kind: .name, scope: .files, pattern: ".DS_Store"),
    ]

    func includes(_ suggestion: Rule) -> Bool {
        rules.contains { $0.isEnabled && $0.matchesSameNames(as: suggestion) }
    }

    /// Turning a suggestion on adds it, or turns on the same rule already in the list. Off removes it.
    mutating func set(_ suggestion: Rule, included: Bool) {
        guard included else { return rules.removeAll { $0.matchesSameNames(as: suggestion) } }
        if let index = rules.firstIndex(where: { $0.matchesSameNames(as: suggestion) }) {
            rules[index].isEnabled = true
        } else if rules.count < Self.maximumRules {
            var rule = suggestion
            // The list may still hold this suggestion, edited into another rule.
            if rules.contains(where: { $0.id == rule.id }) { rule.id = UUID().uuidString }
            rules.append(rule)
        }
    }
}

// MARK: - In words

nonisolated extension PackExclusions.Rule {
    /// The rule as a phrase: "Folders named “build”", "Files ending in “.log”".
    var title: String {
        switch (scope, kind) {
        case (.anything, .name): String(localized: "Anything named “\(pattern)”")
        case (.anything, .suffix): String(localized: "Anything ending in “\(pattern)”")
        case (.anything, .wildcard): String(localized: "Anything matching “\(pattern)”")
        case (.folders, .name): String(localized: "Folders named “\(pattern)”")
        case (.folders, .suffix): String(localized: "Folders ending in “\(pattern)”")
        case (.folders, .wildcard): String(localized: "Folders matching “\(pattern)”")
        case (.files, .name): String(localized: "Files named “\(pattern)”")
        case (.files, .suffix): String(localized: "Files ending in “\(pattern)”")
        case (.files, .wildcard): String(localized: "Files matching “\(pattern)”")
        }
    }
}

// MARK: - Saving

nonisolated extension PackExclusions {
    /// `UserDefaults` key; the value is `encoded`. Absent or empty means no rules.
    static let key = "PackExclusions"
    /// Raised when a rule can say something an older Stow would misread.
    static let version = 1

    private struct Envelope: Codable {
        var version: Int
        var rules: [Rule]
    }

    /// `{"rules":[{"id":…,"isEnabled":true,"kind":"name","pattern":"node_modules","scope":"anything"}],"version":1}`,
    /// or nothing without rules.
    var encoded: String {
        guard !rules.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(Envelope(version: Self.version, rules: rules)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// All of the saved rules or, when any of it can't be trusted, none (`isReadable`).
    init(encoded: String) {
        guard !encoded.isEmpty else { return }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(encoded.utf8)),
              envelope.version == Self.version, envelope.rules.count <= Self.maximumRules,
              Set(envelope.rules.map(\.id)).count == envelope.rules.count,
              envelope.rules.allSatisfy({ (try? Self.pattern(from: $0.pattern, kind: $0.kind)) == $0.pattern }) else {
            isReadable = false
            return
        }
        rules = envelope.rules
    }

    static func load(from store: UserDefaults = .standard) -> PackExclusions {
        PackExclusions(encoded: store.string(forKey: key) ?? "")
    }
}

// MARK: - Matching

nonisolated extension PackExclusions {
    /// The rules that are on, prepared once for all the names they'll be compared with.
    struct Matcher: Sendable {
        private struct Prepared: Sendable {
            let rule: Rule
            let pattern: String
            /// Wildcards only.
            let characters: [Character]
        }

        private var rules: [Prepared]
        private var hasWildcards: Bool

        init(_ exclusions: PackExclusions) {
            rules = exclusions.rules.filter(\.isEnabled).map { rule in
                let pattern = rule.pattern.lowercased()
                return Prepared(rule: rule, pattern: pattern, characters: rule.kind == .wildcard ? Array(pattern) : [])
            }
            hasWildcards = rules.contains { $0.rule.kind == .wildcard }
        }

        var isEmpty: Bool { rules.isEmpty }

        /// The first rule, in the list's order, that leaves out an item called `name`.
        func rule(for name: String, isFolder: Bool = false, isLink: Bool = false,
                  isPackage: @autoclosure () -> Bool = false) -> Rule? {
            guard !rules.isEmpty else { return nil }
            let name = name.lowercased()
            let characters = hasWildcards ? Array(name) : []
            return rules.first { prepared in
                let isNamed = switch prepared.rule.kind {
                case .name: name == prepared.pattern
                case .suffix: name.hasSuffix(prepared.pattern) && name.count > prepared.pattern.count
                case .wildcard: Self.matches(prepared.characters, characters)
                }
                guard isNamed else { return false }
                return switch prepared.rule.scope {
                case .anything: true
                case .folders: isFolder && !isLink
                case .files: !isLink && (!isFolder || isPackage())
                }
            }?.rule
        }

        /// The rules that wouldn't leave out `name` themselves.
        func sparing(_ name: String, isFolder: Bool, isLink: Bool = false, isPackage: Bool = false) -> Matcher {
            var matcher = self
            while let rule = matcher.rule(for: name, isFolder: isFolder, isLink: isLink, isPackage: isPackage) {
                matcher.rules.removeAll { $0.rule.id == rule.id }
            }
            return matcher
        }

        /// Remembers only the last `*`: when the characters after it stop matching, it takes one
        /// more and they're tried again. At most `name.count × pattern.count` steps.
        private static func matches(_ pattern: [Character], _ name: [Character]) -> Bool {
            var inPattern = 0, inName = 0
            var star: Int?
            var resume = 0
            while inName < name.count {
                if inPattern < pattern.count, pattern[inPattern] == "*" {
                    star = inPattern
                    resume = inName
                    inPattern += 1
                } else if inPattern < pattern.count, pattern[inPattern] == "?" || pattern[inPattern] == name[inName] {
                    inPattern += 1
                    inName += 1
                } else if let star {
                    resume += 1
                    inName = resume
                    inPattern = star + 1
                } else {
                    return false
                }
            }
            return pattern[inPattern...].allSatisfy { $0 == "*" }
        }
    }
}

/// Applies the rules while one chosen folder is read, item by item, parents first.
///
/// The chosen item itself always goes in, and a rule that would have left it out is off inside it:
/// whoever picks `node_modules` wants all of it, the `node_modules` folders deeper down included.
/// Inside a package no rule applies, since an app without its `build` folder is a broken app; the
/// package itself can be left out by its own name.
nonisolated struct PackExclusionWalk {
    private let rules: PackExclusions.Matcher
    private var inside: PackExclusions.Matcher
    /// The folder's own items were picked one by one, as in a Tray group: each is a chosen item.
    private let choseChildren: Bool
    /// How deep the package around the current item is; the chosen folder is 0.
    private var package: Int?

    /// `root` is the chosen item. Without rules, nothing is ever asked of the disk.
    init(_ rules: PackExclusions.Matcher, root: URL, choseChildren: Bool = false) {
        self.rules = rules
        self.choseChildren = choseChildren
        guard !rules.isEmpty else { inside = rules; return }
        let isPackage = Self.isPackage(root)
        inside = rules.sparing(root.lastPathComponent, isFolder: true, isPackage: isPackage)
        if isPackage { package = 0 }
    }

    /// The rule that leaves out `file`, `level` folders below the chosen one (its own items are 1).
    /// When it's a folder, the caller skips what's in it.
    mutating func rule(for file: PackFile, level: Int) -> PackExclusions.Rule? {
        guard !rules.isEmpty else { return nil }
        if let package {
            if level > package { return nil }
            self.package = nil
        }
        let name = file.source?.lastPathComponent ?? (file.path as NSString).lastPathComponent
        let isPackage = file.isFolder && (file.source.map(Self.isPackage) ?? false)
        let isChosen = choseChildren && level == 1
        if !isChosen, let rule = inside.rule(for: name, isFolder: file.isFolder, isLink: file.isLink, isPackage: isPackage) {
            return rule
        }
        if isChosen { inside = rules.sparing(name, isFolder: file.isFolder, isLink: file.isLink, isPackage: isPackage) }
        if isPackage { package = level }
        return nil
    }

    /// What Finder shows as one item, plus frameworks and other bundles it shows as folders.
    static func isPackage(_ folder: URL) -> Bool {
        let values = try? folder.resourceValues(forKeys: [.isPackageKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else { return false }
        if values?.isPackage == true { return true }
        let name = folder.pathExtension
        return !name.isEmpty && UTType(filenameExtension: name, conformingTo: .directory)?.conforms(to: .bundle) == true
    }
}
