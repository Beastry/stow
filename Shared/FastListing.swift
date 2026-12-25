import Foundation
import Synchronization

/// A byte-level reader for `7zz l -slt`, for the common formats only (ZIP, 7z, RAR, tar). A
/// 100,000-entry archive lists as well over a million lines; this reads them without making a
/// string per line or a dictionary per entry, about twice as fast as `parseListing` end to end.
/// Everything else (single streams, disk images, …) goes through `parseListing`, which knows
/// their quirks; this returns nil for those.
nonisolated extension SevenZip {
    private static let fastTypes: Set<String> = ["zip", "7z", "Rar", "Rar5", "tar"]

    /// The listing, and the indices of ZIP entries stored without the UTF-8 flag (7-Zip lists it
    /// under "Characteristics") whose names aren't ASCII.
    static func parseListingFast(_ text: String) -> (listing: ArchiveListing, legacy: [Int])? {
        var text = text
        return text.withUTF8 { parseFast($0) }
    }

    fileprivate struct Fields: Sendable {
        var path: String?
        var isFolder = false
        /// The Unix mode says it's a link.
        var hasLinkMode = false
        var size: Int64?
        var packedSize: Int64?
        var modified: Date?
        var encrypted = false
        var link: String?
        var utf8Flag = false
        /// Written on DOS or Windows.
        var isFromWindows = false
    }

    private static func parseFast(_ bytes: UnsafeBufferPointer<UInt8>) -> (listing: ArchiveListing, legacy: [Int])? {
        var parser = ListingParser()
        parser.consumeLines(bytes)
        return parser.finish()
    }

    /// A `ListingParser` that 7-Zip's output handler can feed from its own queue. It hands entries over
    /// as they come (`onEntries`), and the text they came from isn't kept: for half a million entries
    /// that's 150 MB (`isCut`).
    final class ListingStream: Sendable {
        private struct State {
            var parser: ListingParser
            var isCut = false
            var isCancelled = false
        }

        private let state: Mutex<State>
        private let hasPackedSizes: Bool
        private let onEntries: (@Sendable ([ListedEntry]) -> Void)?

        init(hasPackedSizes: Bool = true, onEntries: (@Sendable ([ListedEntry]) -> Void)? = nil) {
            self.hasPackedSizes = hasPackedSizes
            self.onEntries = onEntries
            state = Mutex(State(parser: ListingParser(hasPackedSizes: hasPackedSizes)))
        }

        /// Whether text was left out, so 7-Zip's output isn't all there.
        var isCut: Bool { state.withLock { $0.isCut } }

        /// True when the text itself has to be kept: it holds the archive's properties, or something
        /// this parser doesn't read.
        func consume(_ chunk: Data) -> Bool {
            let keeps = state.withLock { state in
                guard !state.isCancelled else { return true }
                let keeps = !state.parser.isInEntries
                state.parser.consume(chunk)
                if !keeps { state.isCut = true }
                return keeps
            }
            deliver(minimum: 2_048)
            return keeps
        }

        func reset() { state.withLock { $0.parser = ListingParser(hasPackedSizes: hasPackedSizes) } }
        /// No more entries are handed over.
        func cancel() { state.withLock { $0.isCancelled = true } }

        /// The listing, once the output has ended. Its last entries are only handed over with `deliverRest`.
        func finish() -> (listing: ArchiveListing, legacy: [Int])? { state.withLock { $0.parser.finish() } }
        func deliverRest() { deliver(minimum: 1) }

        private func deliver(minimum: Int) {
            guard let onEntries else { return }
            while true {
                let entries = state.withLock { $0.isCancelled ? [] : $0.parser.takeEntries(minimum: minimum) }
                if entries.isEmpty { return }
                onEntries(entries)
            }
        }
    }

    /// Reads `7zz l -slt` as it arrives (issue #22): feed each chunk of output to `consume` while
    /// 7-Zip is still listing, then `finish`. Parsing overlaps the listing instead of starting
    /// after it, and a chunk is read once, as bytes. Gives up (nil from `finish`) as soon as the
    /// header names a format the fast path doesn't know; `parseListing` takes those.
    struct ListingParser: Sendable {
        private var type: String?
        private var physicalSize: Int64?
        private var archiveFields: [String: String] = [:]
        /// False when the sizes 7-Zip gives aren't those of single files: in a solid archive, and for
        /// a TAR that came out of a compressed stream.
        private var hasPackedSizes: Bool
        private var dates = DateReader()
        private var entries: [ListedEntry] = []
        private var legacy: [Int] = []
        private var delivered = 0
        private var current = Fields()
        private var hasFields = false
        private var section = 0 // 0: preamble, 1: archive properties ("--"), 2: entries ("----------")
        private var rejected = false
        /// Archive properties that hold several lines (a ZIP's comment) are printed between a "{"
        /// line and a "}" line, as the archive wrote them: text an archive's author chose, not
        /// 7-Zip's. See `HeaderBlocks`.
        private var blocks = HeaderBlocks()
        private var finished = false
        /// The end of the last chunk, up to its last newline: a line cut in two.
        private var carry: [UInt8] = []

        init(hasPackedSizes: Bool = true) { self.hasPackedSizes = hasPackedSizes }

        /// Entries read so far.
        var count: Int { entries.count }
        /// False once the header named a format only `parseListing` reads.
        var isUsable: Bool { !rejected }
        /// Past the archive's own properties.
        var isInEntries: Bool { section == 2 && !rejected }

        /// The next piece of output, cut anywhere.
        mutating func consume(_ chunk: Data) {
            guard !rejected, !chunk.isEmpty else { return }
            chunk.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                guard let last = bytes.lastIndex(of: 10) else {
                    carry.append(contentsOf: bytes)
                    return
                }
                let complete = UnsafeBufferPointer(rebasing: bytes[...last])
                if carry.isEmpty {
                    consumeLines(complete)
                } else {
                    var joined = carry
                    carry = []
                    joined.append(contentsOf: complete)
                    joined.withUnsafeBufferPointer { consumeLines($0) }
                }
                carry.append(contentsOf: bytes[(last + 1)...])
            }
        }

        /// Drains completed entries without losing the authoritative listing or legacy indices.
        mutating func takeEntries(minimum: Int = 1) -> [ListedEntry] {
            precondition(minimum > 0)
            // After a several-line property, what looks like entries may still be that property's
            // text: nothing is handed over until the output has ended.
            guard finished || !blocks.sealed else { return [] }
            guard entries.count - delivered >= minimum else { return [] }
            let end = minimum > 1 ? delivered + minimum : entries.count
            defer { delivered = end }
            return Array(entries[delivered..<end])
        }

        /// The listing, once the output has ended.
        mutating func finish() -> (listing: ArchiveListing, legacy: [Int])? {
            if !carry.isEmpty {
                let rest = carry
                carry = []
                rest.withUnsafeBufferPointer { consumeLines($0) }
            }
            flush()
            finished = true
            guard !rejected, let type, SevenZip.fastTypes.contains(type), section == 2 else { return nil }
            return (ArchiveListing(type: type, physicalSize: physicalSize, entries: entries,
                                   startOffset: SevenZip.startOffset(archiveFields),
                                   tailSize: archiveFields["Tail Size"].flatMap { Int64($0) },
                                   volumes: SevenZip.volumes(archiveFields)), legacy)
        }

        private mutating func flush() {
            defer { current = Fields(); hasFields = false }
            guard section == 2, hasFields, var entry = SevenZip.entry(from: current) else { return }
            if !hasPackedSizes { entry.packedSize = nil }
            if !current.utf8Flag, type == "zip", !entry.path.utf8.allSatisfy({ $0 < 0x80 }) { legacy.append(entries.count) }
            entries.append(entry)
        }

        /// Whole lines; a final line without its newline counts as whole too.
        fileprivate mutating func consumeLines(_ bytes: UnsafeBufferPointer<UInt8>) {
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count, !rejected {
                let newline = memchr(base + start, 10, bytes.count - start)
                let end = newline.map { UnsafeRawPointer($0) - UnsafeRawPointer(base) } ?? bytes.count
                let whole = UnsafeBufferPointer(rebasing: bytes[start..<end])
                start = end + 1
                line(whole)
            }
        }

        private mutating func line(_ whole: UnsafeBufferPointer<UInt8>) {
            // A stray carriage return goes, except on names: "Icon\r" really ends in one.
            let isPath = whole.count >= 7 && SevenZip.matches(UnsafeBufferPointer(rebasing: whole[..<7]), "Path = ")
            let line = !isPath && whole.last == 13 ? UnsafeBufferPointer(rebasing: whole.dropLast()) : whole

            if section == 0, SevenZip.matches(line, "--") { section = 1; return }
            if section == 1 {
                let isOpening = SevenZip.matches(line, "{"), isClosing = SevenZip.matches(line, "}")
                if blocks.skips(isOpening: isOpening, isClosing: isClosing) { return }
                // See `parseSections`: the archive in the joined parts comes next.
                if type == "Split", SevenZip.matches(line, "----") {
                    self = ListingParser(hasPackedSizes: hasPackedSizes)
                    return
                }
            } else if section == 2, SevenZip.matches(line, "}") || SevenZip.matches(line, "----------") {
                // No entry prints either line, so the "----------" before these "entries" was text
                // inside a several-line property that closed itself early: they were never listed.
                guard delivered == 0 else { rejected = true; return }
                entries.removeAll()
                legacy.removeAll()
                current = Fields()
                hasFields = false
                blocks.sealed = true
                if SevenZip.matches(line, "}") { section = 1 }
                return
            }
            if section == 1, SevenZip.matches(line, "----------") {
                guard let type, SevenZip.fastTypes.contains(type) else { rejected = true; return }
                section = 2
                if archiveFields["Solid"] == "+" { hasPackedSizes = false }
                return
            }
            guard section > 0 else { return }
            if line.isEmpty { flush(); return }
            guard let separator = SevenZip.separatorIndex(in: line) else { return }
            let key = UnsafeBufferPointer(rebasing: line[..<separator])
            let value = UnsafeBufferPointer(rebasing: line[min(separator + 3, line.count)...])
            if section == 1 {
                blocks.sawProperty(isEmpty: value.isEmpty,
                                   isDiagnostic: SevenZip.matches(key, "ERROR") || SevenZip.matches(key, "WARNING"))
                if blocks.sealed { return }
                if type == nil, SevenZip.matches(key, "Type") { type = SevenZip.string(value) }
                if physicalSize == nil, SevenZip.matches(key, "Physical Size") { physicalSize = SevenZip.number(value) }
                // Every part of a set, not only the one it was opened with.
                if SevenZip.matches(key, "Total Physical Size") { physicalSize = SevenZip.number(value) ?? physicalSize }
                if SevenZip.matches(key, "Offset") || SevenZip.matches(key, "Embedded Stub Size") || SevenZip.matches(key, "Tail Size")
                    || SevenZip.matches(key, "Solid") || SevenZip.matches(key, "Volumes") {
                    archiveFields[SevenZip.string(key)] = archiveFields[SevenZip.string(key)] ?? SevenZip.string(value)
                }
                return
            }
            if isPath {
                flush()
                current.path = SevenZip.string(value)
            } else if SevenZip.matches(key, "Folder") {
                if SevenZip.matches(value, "+") { current.isFolder = true }
            } else if SevenZip.matches(key, "Size") {
                current.size = SevenZip.number(value)
            } else if SevenZip.matches(key, "Packed Size") {
                current.packedSize = SevenZip.number(value)
            } else if SevenZip.matches(key, "Modified") {
                current.modified = dates.date(value)
            } else if SevenZip.matches(key, "Attributes") {
                // "D drwxr-xr-x", " lrwxr-xr-x", "A -rw-r--r--": DOS flags, then a Unix mode string.
                let text = value[..<(value.lastIndex { $0 != 32 }.map { $0 + 1 } ?? 0)]
                let mode = text[(text.lastIndex(of: 32).map { $0 + 1 } ?? 0)...]
                if value.first == UInt8(ascii: "D") || mode.first == UInt8(ascii: "d") { current.isFolder = true }
                current.hasLinkMode = mode.count == 10 && mode.first == UInt8(ascii: "l")
            } else if SevenZip.matches(key, "Encrypted") {
                current.encrypted = SevenZip.matches(value, "+")
            } else if SevenZip.matches(key, "Symbolic Link") {
                current.link = value.isEmpty ? nil : SevenZip.string(value)
            } else if SevenZip.matches(key, "Host OS") {
                current.isFromWindows = SevenZip.isWindows(SevenZip.string(value))
            } else if SevenZip.matches(key, "Characteristics") {
                current.utf8Flag = SevenZip.string(value).contains("UTF8")
            }
            hasFields = true
        }
    }

    /// Where " = " (or a closing " =") splits a line into key and value.
    private static func separatorIndex(in line: UnsafeBufferPointer<UInt8>) -> Int? {
        guard line.count >= 2 else { return nil }
        for index in 0..<(line.count - 1) where line[index] == 32 && line[index + 1] == 61 {
            if index + 2 == line.count || line[index + 2] == 32 { return index }
        }
        return nil
    }

    private static func matches(_ bytes: UnsafeBufferPointer<UInt8>, _ literal: StaticString) -> Bool {
        guard bytes.count == literal.utf8CodeUnitCount else { return false }
        return bytes.elementsEqual(UnsafeBufferPointer(start: literal.utf8Start, count: literal.utf8CodeUnitCount))
    }

    private static func string(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    private static func number(_ bytes: UnsafeBufferPointer<UInt8>) -> Int64? {
        guard !bytes.isEmpty else { return nil }
        var value: Int64 = 0
        for byte in bytes {
            guard (48...57).contains(byte) else { return nil }
            value = value &* 10 &+ Int64(byte - 48)
        }
        return value
    }

    private static func entry(from fields: Fields) -> ListedEntry? {
        guard let path = fields.path, !path.isEmpty else { return nil }
        let isSymlink = fields.link != nil || fields.hasLinkMode
        let isUnknown = fields.size == nil && !fields.isFolder && !isSymlink
        return ListedEntry(
            path: path,
            isFolder: fields.isFolder,
            isSymlink: isSymlink,
            linkTarget: fields.link,
            size: fields.size ?? 0,
            packedSize: isUnknown ? nil : fields.packedSize,
            modified: fields.modified,
            isEncrypted: fields.encrypted,
            hasBackslashes: fields.isFromWindows && path.utf8.contains(UInt8(ascii: "\\")) ? true : nil,
            isSizeUnknown: isUnknown ? true : nil
        )
    }
}

/// Reads "2026-10-20 00:13:47" and "2026-10-20 00:13:47.2028110", local time. Asking the calendar
/// for every file of a large archive takes a second per 100,000, so it's asked for a day's midnight once,
/// and the time is counted from there, unless the clocks change that day.
nonisolated struct DateReader: Sendable {
    private let calendar = Calendar(identifier: .gregorian)
    /// By day, as year, month and day in one number; nil for a day that isn't 24 hours long.
    private var midnights: [Int: Date?] = [:]

    mutating func date(_ text: UnsafeBufferPointer<UInt8>) -> Date? {
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for byte in text[range] {
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard text.count >= 19, text[4] == UInt8(ascii: "-"), text[7] == UInt8(ascii: "-"), text[10] == UInt8(ascii: " "),
              text[13] == UInt8(ascii: ":"), text[16] == UInt8(ascii: ":"),
              let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19) else { return nil }
        var fraction = 0.0
        if text.count > 20, text.count <= 35, text[19] == UInt8(ascii: "."), let digits = number(20..<text.count) {
            fraction = Double(digits) / pow(10, Double(text.count - 20))
        }
        let whole: Date?
        if hour < 24, minute < 60, second < 60, let midnight = midnight(year, month, day) {
            whole = midnight + Double(hour * 3600 + minute * 60 + second)
        } else {
            whole = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
        }
        return whole.map { $0 + fraction }
    }

    private mutating func midnight(_ year: Int, _ month: Int, _ day: Int) -> Date? {
        let key = (year * 100 + month) * 100 + day
        if let known = midnights[key] { return known }
        let start = calendar.date(from: DateComponents(year: year, month: month, day: day))
        let end = calendar.date(from: DateComponents(year: year, month: month, day: day + 1))
        let midnight = start.flatMap { start in end.flatMap { $0.timeIntervalSince(start) == 86_400 ? start : nil } }
        if midnights.count >= 8_192 { midnights.removeAll(keepingCapacity: true) }
        midnights[key] = .some(midnight)
        return midnight
    }
}

/// 7-Zip prints an archive property that holds several lines (a ZIP's or RAR's comment) as
///
///     Comment =
///     {
///     the lines, exactly as the archive wrote them
///     }
///
/// Those lines are the archive author's, and can spell anything 7-Zip prints itself: a property, the
/// "----------" that starts the entries, whole entries, or the closing "}". Both listing parsers
/// skip the block, and once one has opened ("sealed") they take no further archive properties:
/// the ones Stow reads (type, sizes, offsets) are all printed before a comment, and whatever
/// follows an early "}" may be the comment going on. Entries never print a line that is just "}"
/// or "----------", so meeting one among them shows the same thing there (see the parsers).
/// 7-Zip's own several-line ERROR and WARNING come before the sizes and do not seal.
nonisolated struct HeaderBlocks: Sendable {
    private(set) var isInside = false
    var sealed = false
    /// Set when the last line was a property without a value, so a "{" line now opens its block:
    /// whether that property is one of 7-Zip's own diagnostics.
    private var mayOpen: Bool?

    /// For each line of the archive properties, before it is read: true when it belongs to a block.
    mutating func skips(isOpening: Bool, isClosing: Bool) -> Bool {
        defer { mayOpen = nil }
        if isInside {
            if isClosing { isInside = false }
            return true
        }
        guard isOpening, let isDiagnostic = mayOpen else { return false }
        isInside = true
        if !isDiagnostic { sealed = true }
        return true
    }

    /// After a "key = value" line of the archive properties.
    mutating func sawProperty(isEmpty: Bool, isDiagnostic: Bool) {
        mayOpen = isEmpty ? isDiagnostic : nil
    }
}
