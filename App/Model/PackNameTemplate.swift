import Foundation

/// How a packing preset names its archives (#448): ordinary text and up to three placeholders.
///
/// | Placeholder | Stands for |
/// | --- | --- |
/// | `{name}` | What's being packed, without its extension (all of it: `Site.tar.gz` gives `Site`). A folder keeps its whole name. Several items in one archive are "Archive", or the new archive's own name. With One per Item, each archive gets its own item's name |
/// | `{date}` | The day on this Mac, in its time zone, as `2026-12-22`: the same in every language, and in order when sorted. Read once, when the preset is chosen, so what the window shows is what's written, and every archive of one job has the same date |
/// | `{preset}` | The preset's name |
///
/// **What a template can't do.** It names one file: a `/` or `:` is refused, and one in a value
/// becomes `-`. It can't start with a dot, hold control characters or spell the extension, which
/// Stow adds. Each placeholder is used once at most. The result still goes through
/// `Compatibility.archiveName` for the recipient's rules, and through the same check for names that
/// are taken as any other archive.
///
/// **Length.** The result is at most `maximumBytes` as the disk counts them, which leaves room for
/// `.tar.zst.001` and a number. A long item name is what gives way, never the text or the date.
nonisolated struct PackNameTemplate: Hashable, Sendable {
    enum Placeholder: String, CaseIterable, Identifiable, Sendable {
        case name, date, preset
        var id: Self { self }
        var token: String { "{\(rawValue)}" }
    }

    enum Problem: Error, Equatable, Sendable {
        case empty, separator, control, leadingDot, tooLong, brace
        case unknown(String), repeated(Placeholder), fileExtension(String)
    }

    private enum Segment: Hashable, Sendable {
        case text(String), placeholder(Placeholder)
    }

    /// UTF-8 bytes of the decomposed name, what APFS and HFS+ count towards their 255.
    static let maximumBytes = 220
    /// The template's own words. With a date and `maximumPresetBytes`, this leaves the item's name 30.
    static let maximumTextBytes = 120
    private static let maximumPresetBytes = 60

    /// As it's saved: trimmed, with the placeholders in lower case.
    let text: String
    private let segments: [Segment]

    init(_ typed: String) throws(Problem) {
        // Chinese input methods type full-width braces.
        var rest = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "｛", with: "{").replacingOccurrences(of: "｝", with: "}")[...]
        guard !rest.isEmpty else { throw .empty }
        var segments: [Segment] = []
        var used: Set<Placeholder> = []
        while let opening = rest.firstIndex(of: "{") {
            if opening > rest.startIndex { segments.append(.text(String(rest[..<opening]))) }
            guard let closing = rest[opening...].firstIndex(of: "}") else { throw .brace }
            let word = rest[rest.index(after: opening)..<closing]
            guard !word.contains("{") else { throw .brace }
            guard let placeholder = Placeholder(rawValue: word.trimmingCharacters(in: .whitespaces).lowercased()) else {
                throw .unknown("{\(word)}")
            }
            guard used.insert(placeholder).inserted else { throw .repeated(placeholder) }
            segments.append(.placeholder(placeholder))
            rest = rest[rest.index(after: closing)...]
        }
        if !rest.isEmpty { segments.append(.text(String(rest))) }

        let words = segments.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        guard !words.contains("}") else { throw .brace }
        guard !words.unicodeScalars.contains(where: { $0 == "/" || $0 == ":" }) else { throw .separator }
        guard !words.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { throw .control }
        guard words.decomposedBytes <= Self.maximumTextBytes else { throw .tooLong }
        if case .text(let first)? = segments.first, first.hasPrefix(".") { throw .leadingDot }
        if case .text(let last)? = segments.last,
           let ending = PackFormat.allCases.map({ "." + $0.fileExtension }).filter({ last.lowercased().hasSuffix($0) }).max(by: { $0.count < $1.count }) {
            throw .fileExtension(ending)
        }
        self.segments = segments
        text = segments.map {
            switch $0 {
            case .text(let text): text
            case .placeholder(let placeholder): placeholder.token
            }
        }.joined()
    }

    /// The archive's name, without its extension.
    func filled(name: String, preset: String, date: Date, timeZone: TimeZone) -> String {
        let day = Self.day(date, in: timeZone)
        // A preset can be called "../Clients"; a file can't.
        let preset = String(Self.fileSafe(preset).drop { $0 == "." || $0 == " " }).truncated(toBytes: Self.maximumPresetBytes)
        let others = segments.reduce(0) { total, segment in
            switch segment {
            case .text(let text): total + text.decomposedBytes
            case .placeholder(.date): total + day.decomposedBytes
            case .placeholder(.preset): total + preset.decomposedBytes
            case .placeholder(.name): total
            }
        }
        let name = Self.fileSafe(name).truncated(toBytes: Self.maximumBytes - others)
        let result = segments.map { segment in
            switch segment {
            case .text(let text): text
            case .placeholder(.name): name
            case .placeholder(.date): day
            case .placeholder(.preset): preset
            }
        }.joined().trimmingCharacters(in: .whitespaces)
        // Only an item that is hidden itself (".env") names a hidden archive, as without a preset.
        guard segments.first != .placeholder(.name) else { return result }
        return String(result.drop { $0 == "." || $0 == " " })
    }

    static func day(_ date: Date, in timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04ld-%02ld-%02ld", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    private static func fileSafe(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.map {
            $0 == "/" || $0 == ":" || $0.properties.generalCategory == .control ? "-" : $0
        }))
    }
}

nonisolated extension String {
    /// The bytes a name takes on disk, where accents are stored apart from their letters.
    var decomposedBytes: Int { decomposedStringWithCanonicalMapping.utf8.count }

    /// As many whole characters as fit in `limit` bytes on disk.
    func truncated(toBytes limit: Int) -> String {
        guard decomposedBytes > limit else { return self }
        var result = "", used = 0
        for character in self {
            used += String(character).decomposedBytes
            guard used <= limit else { break }
            result.append(character)
        }
        return result
    }
}

/// What names the archives of one job: a preset's template with the day it was chosen, or nothing,
/// which names them as Stow always has.
nonisolated struct PackNaming: Equatable, Sendable {
    var template: PackNameTemplate?
    var preset = ""
    var date = Date.distantPast
    var timeZone = TimeZone.gmt

    static let plain = PackNaming()

    /// The template's name for `source`; nil without a template, or when it comes to nothing.
    func name(for source: String) -> String? {
        let name = template?.filled(name: source, preset: preset, date: date, timeZone: timeZone)
        return name?.isEmpty == true ? nil : name
    }
}

/// The Name field, and where its text came from. Choosing a preset fills it in again, but a name
/// someone typed is never lost: it becomes what `{name}` stands for.
nonisolated struct PackNameField: Equatable, Sendable {
    /// What the field shows.
    var text: String
    /// The name without a preset, and what `{name}` stands for until someone types another.
    private let suggested: String
    private let source: String
    private var filled: String
    private var typed: String?

    init(suggested: String, source: String) {
        self.suggested = suggested
        self.source = source
        text = suggested
        filled = suggested
    }

    init(for request: PackRequest) {
        self.init(suggested: request.suggestedName, source: request.sourceName)
    }

    mutating func fill(with naming: PackNaming) {
        if text != filled {
            let name = text.trimmingCharacters(in: .whitespaces)
            typed = name.isEmpty ? nil : name
        }
        text = naming.name(for: typed ?? source) ?? typed ?? suggested
        filled = text
    }
}
