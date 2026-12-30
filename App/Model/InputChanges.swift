import AppKit

/// What became of files somebody added to an archive that isn't written yet (#565). They're listed when
/// they're added, and read when it's packed, which can be hours later.
nonisolated struct InputChanges: Sendable {
    struct Changed: Sendable {
        /// As it was listed.
        var before: PackFile
        /// As it is now.
        var now: PackFile
    }

    typealias Present = (Prompt, NSWindow?) async -> Prompt.Answer

    private(set) var changed: [Changed] = []
    /// Not there any more, or something of another kind is. What was in such a folder isn't looked for: a
    /// link in its place would lead elsewhere.
    private(set) var lost: [PackFile] = []

    /// `files` list a folder before what's in it.
    @concurrent static func find(in files: [PackFile]) async throws(CancellationError) -> InputChanges {
        var found = InputChanges()
        var gone: Set<String> = []
        for file in files {
            if Task.isCancelled { throw CancellationError() }
            guard let before = file.revision, let path = file.source?.path, !PathParts.isInside(file.path, anyOf: gone) else { continue }
            guard let revision = InputRevision(at: path), revision.kind == before.kind else {
                found.lost.append(file)
                gone.insert(file.path)
                continue
            }
            guard !before.allows(revision, at: path) else { continue }
            var now = file
            now.revision = revision
            now.size = revision.content?.size ?? file.size
            found.changed.append(.init(before: file, now: now))
        }
        return found
    }

    enum Outcome: Sendable {
        /// With these as they are now; empty when nothing changed.
        case goesOn([PackFile])
        case stays
        /// What to say. It can't go on without them.
        case lost(String)
    }

    /// Looks at `files` again, and asks about those that are another version now.
    @MainActor static func review(_ files: [PackFile], advice: String, present: Present) async -> Outcome {
        guard let changes = try? await find(in: files), !Task.isCancelled else { return .stays }
        if let what = changes.whatIsLost { return .lost(what + " " + advice) }
        guard !changes.changed.isEmpty else { return .goesOn([]) }
        let prompt = changes.question
        guard prompt.choices[await present(prompt, nil).choice].role == .primary, !Task.isCancelled else { return .stays }
        return .goesOn(changes.changed.map(\.now))
    }
}

extension InputChanges {
    /// Names what changed, as adding files that are there already does. One file is shown both ways.
    var question: Prompt {
        let names = changed.map { PathParts.name(of: $0.now.source?.path ?? $0.now.path) }
        let title = switch names.count {
        case 0, 1: String(localized: "“\(names.first ?? "")” changed after you added it.")
        case 2: String(localized: "“\(names[0])” and “\(names[1])” changed after you added them.")
        default: String(localized: "“\(names[0])” and \(names.count - 1) other items changed after you added them.")
        }
        func described(_ file: PackFile) -> String? {
            guard file.revision?.kind == .file, let content = file.revision?.content else { return nil }
            return String(localized: "\(content.size.bytes), \(content.date.formatted(date: .abbreviated, time: .shortened))")
        }
        var details: [(label: String, value: String)] = []
        if changed.count == 1, let before = described(changed[0].before), let now = described(changed[0].now) {
            details = [(String(localized: "When you added it"), before), (String(localized: "Now"), now)]
        } else if changed.count > 1 {
            details = zip(names, changed).prefix(3).compactMap { name, change in described(change.now).map { (name, $0) } }
        }
        return Prompt(symbol: "doc.badge.clock.fill", title: title,
                      message: names.count == 1
                          ? String(localized: "Stow can put it in as it is now. If you cancel, nothing is written.")
                          : String(localized: "Stow can put them in as they are now. If you cancel, nothing is written."),
                      details: details,
                      choices: [.init(title: String(localized: "Cancel"), role: .cancel),
                                .init(title: names.count == 1 ? String(localized: "Use Current Version")
                                          : String(localized: "Use Current Versions"), role: .primary)])
    }

    /// Nil when all of it is still there.
    var whatIsLost: String? {
        let names = lost.map { PathParts.name(of: $0.source?.path ?? $0.path) }
        return switch names.count {
        case 0: nil
        case 1: String(localized: "“\(names[0])” was moved or deleted, or something else has its name now.")
        case 2: String(localized: "“\(names[0])” and “\(names[1])” were moved or deleted, or something else has their names now.")
        default: String(localized: "“\(names[0])” and \(names.count - 1) other items were moved or deleted, or something else has their names now.")
        }
    }
}
