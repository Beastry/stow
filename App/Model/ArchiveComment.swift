import Foundation

/// An archive comment as plain text to show and copy (#327). The bytes are whatever the archive's
/// author stored; they are never interpreted: no Markdown, no links, no terminal codes.
nonisolated enum ArchiveComment {
    /// Nil when nothing readable is left. Valid UTF-8 is read as UTF-8; anything else in the
    /// encoding chosen for the archive's names, or the one that reads most like text.
    static func text(from bytes: Data, encoding: NameEncoding? = nil) -> String? {
        // A zero byte ends the text for the tools that write comments; what follows is not text.
        let bytes = bytes.prefix(ZipComment.maximumLength).prefix { $0 != 0 }
        guard !bytes.isEmpty else { return nil }
        let decoded = String(data: bytes, encoding: .utf8) ?? encoding?.decode(Data(bytes))
            ?? NameEncoding.bestReading(of: Data(bytes)).name
        let text = plain(decoded)
        return text.isEmpty ? nil : text
    }

    /// Line endings become "\n"; other control characters, and the invisible characters that
    /// reorder or hide text, go. Blank lines at either end go too.
    static func plain(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            defer { previous = scalar }
            switch scalar.value {
            case 0x0D, 0x85, 0x2028, 0x2029: scalars.append("\n")
            case 0x0A: if previous != "\r" { scalars.append("\n") }
            case 0x09: scalars.append(scalar)
            case 0..<0x20, 0x7F...0x9F: continue
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF, 0xFFF9...0xFFFB: continue
            default: scalars.append(scalar)
            }
        }
        let lines = String(scalars).split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0.reversed().drop { $0 == " " || $0 == "\t" }.reversed()) }
        let kept = lines.drop { $0.allSatisfy(\.isWhitespace) }.reversed().drop { $0.allSatisfy(\.isWhitespace) }.reversed()
        return kept.joined(separator: "\n")
    }
}

/// Finder's comment on a file (`com.apple.metadata:kMDItemFinderComment`), as plain text to show
/// and copy (#399). Finder stores that attribute as a property list holding one string. This is
/// not the ZIP/ZIP64 comment inside the archive (`ArchiveComment`), and it is not a comment packed
/// on an entry. Reading changes nothing: there is no way here to write or edit the attribute.
nonisolated enum FinderComment {
    static let attributeName = "com.apple.metadata:kMDItemFinderComment"
    /// A Finder comment is a short property list. Anything larger is refused whole, so a truncated
    /// list is never shown as text.
    static let maximumBytes = 1 << 20

    /// The comment on `url`, or nil when the file has none or it isn't a readable string.
    static func text(at url: URL) -> String? {
        text(from: attribute(atPath: url.path))
    }

    /// Nil unless `data` is a property list whose value is a string with something left to show.
    static func text(from data: Data?) -> String? {
        guard let data, !data.isEmpty, data.count <= maximumBytes,
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let string = object as? String else { return nil }
        let text = ArchiveComment.plain(string)
        return text.isEmpty ? nil : text
    }

    /// The attribute's bytes, without following a link. Nil when it is missing or too large.
    private static func attribute(atPath path: String) -> Data? {
        let length = getxattr(path, attributeName, nil, 0, 0, XATTR_NOFOLLOW)
        guard length > 0, length <= maximumBytes else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard getxattr(path, attributeName, &buffer, length, 0, XATTR_NOFOLLOW) == length else { return nil }
        return Data(buffer)
    }
}
