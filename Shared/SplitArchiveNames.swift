import Foundation

/// Which files are parts of one split archive, by name alone: nothing here looks at the disk. Apart
/// from the rest of `SplitArchive` because the Finder extension needs it and never opens a file.
nonisolated enum SplitArchive {
    /// What can be cut into numbered parts: everything Pack splits, and TARs packed in other ways.
    private static let endings = [".zip", ".7z", ".tar"] + ArchiveTypes.compressedTarEndings
    /// The ones 7-Zip doesn't read. Stow's own readers (`LZ4`, `Lzip`) take one file, so the parts are joined first.
    private static let joinedEndings = [".tar.lz4", ".tlz4", ".tar.lz"]

    /// "name.tar.gz" for "name.tar.gz.002"; nil for a name that isn't a numbered part's.
    static func baseName(_ name: String) -> String? {
        let suffix = (name as NSString).pathExtension
        guard suffix.count >= 3, suffix.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              Int(suffix) != nil else { return nil }
        let base = (name as NSString).deletingPathExtension
        guard endings.contains(where: base.lowercased().hasSuffix) else { return nil }
        return base
    }

    /// "name.tar.lz4" for "name.tar.lz4.001"; nil for parts that 7-Zip puts together itself.
    static func joinedName(_ name: String) -> String? {
        baseName(name).flatMap { base in joinedEndings.contains(where: base.lowercased().hasSuffix) ? base : nil }
    }

    /// `name.zip.001`, `name.7z.001` or `name.tar.gz.001`: the part a split archive opens through. `name.z01` and
    /// `name.r00` come first in a folder too, though those sets open through another part.
    static func isFirstPart(_ url: URL) -> Bool {
        if let part = LinkedPart(url.lastPathComponent) { return part.kind != .numberedRAR && part.number == 1 }
        return baseName(url.lastPathComponent) != nil && Int(url.pathExtension) == 1
    }

    /// Files chosen together, with the parts of one split archive as one: its lowest part among
    /// them, which stands where the first of them stood. Reading that part finds the others beside
    /// it; on their own they can't be read, and would be reported as missing parts (#465).
    ///
    /// Linked parts (#502) are one archive too, through the file their set opens with when it's among
    /// them. `isWhole` says which files only look like a part; names alone can't tell.
    static func onePerArchive(_ urls: [URL], isWhole: (URL) -> Bool = { _ in false }) -> [URL] {
        let linked = urls.map { url in LinkedPart(url.lastPathComponent).flatMap { $0.number > 0 && isWhole(url) ? nil : $0 } }
        // "name.zip" is an archive of its own unless a "name.z01" was chosen with it.
        let sets = Set(zip(urls, linked).compactMap { url, part in part.flatMap { $0.number > 0 ? $0.setKey(in: url) : nil } })
        func place(_ index: Int) -> (key: String, order: Int)? {
            let url = urls[index]
            if let part = linked[index] {
                let key = part.setKey(in: url)
                return sets.contains(key) ? (key, part.number) : nil
            }
            guard let base = baseName(url.lastPathComponent), let number = Int(url.pathExtension) else { return nil }
            return (url.deletingLastPathComponent().standardizedFileURL.path + "/" + base, number)
        }
        let places = urls.indices.map(place)
        var lowest: [String: Int] = [:]
        for index in urls.indices {
            guard let (key, order) = places[index] else { continue }
            if let other = lowest[key].flatMap({ places[$0]?.order }), other <= order { continue }
            lowest[key] = index
        }
        return urls.indices.compactMap { index in
            guard let key = places[index]?.key else { return urls[index] }
            return lowest.removeValue(forKey: key).map { urls[$0] }
        }
    }
}

/// One part of a set whose parts have headers of their own, so they can't be joined end to end
/// (#502). 7-Zip reads them side by side and finds each by its name, which is all this looks at.
nonisolated struct LinkedPart: Hashable, Sendable {
    enum Kind: Sendable {
        /// `Name.z01`, `Name.z02` …, then `Name.zip`, the last one, which the set opens with.
        case zip
        /// `Name.rar`, then `Name.r00`, `Name.r01` …
        case rar
        /// `Name.part1.rar`, `Name.part2.rar` …
        case numberedRAR
    }

    let kind: Kind
    /// "Name", without anything that tells the parts apart.
    let stem: String
    /// From 1. `Name.zip` and `Name.rar` are 0: on their own they may be whole archives.
    let number: Int
    /// The extension as written, "part" as written, and how many digits follow it.
    private let ending: String
    private let word: String
    private let width: Int

    init?(_ name: String) {
        let ending = (name as NSString).pathExtension, lower = ending.lowercased()
        let rest = (name as NSString).deletingPathExtension
        guard !rest.isEmpty, !ending.isEmpty else { return nil }
        let digits = lower.dropFirst()
        var kind = Kind.zip, stem = rest, number = 0, word = "", width = 0
        if lower == "rar" {
            let last = (rest as NSString).pathExtension, count = last.dropFirst(4)
            if last.lowercased().hasPrefix("part"), let value = Self.number(count), value > 0,
               !(rest as NSString).deletingPathExtension.isEmpty {
                (kind, number, word, width) = (.numberedRAR, value, String(last.prefix(4)), count.count)
                stem = (rest as NSString).deletingPathExtension
            } else {
                kind = .rar
            }
        } else if lower.first == "z", digits.count >= 2, let value = Self.number(digits), value > 0 {
            number = value
        } else if let letter = lower.first, letter == "r" || letter == "s", digits.count == 2, let value = Self.number(digits) {
            // After .r99 comes .s00.
            (kind, number) = (.rar, value + (letter == "s" ? 101 : 1))
        } else if lower != "zip" {
            return nil
        }
        (self.kind, self.stem, self.number, self.ending, self.word, self.width) = (kind, stem, number, ending, word, width)
    }

    private static func number(_ digits: Substring) -> Int? {
        guard (1...5).contains(digits.count), digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return Int(digits)
    }

    /// The part a set opens with: `Name.zip`, `Name.rar` or `Name.part1.rar`.
    var mainNumber: Int { kind == .numberedRAR ? 1 : 0 }
    var isMain: Bool { number == mainNumber }

    /// What another part of the same set is called, as 7-Zip looks for it.
    func name(_ number: Int) -> String {
        let isUpper = ending.first?.isUppercase == true
        switch kind {
        case .zip:
            if number == 0 { return stem + (isUpper ? ".ZIP" : ".zip") }
            return stem + (isUpper ? ".Z" : ".z") + String(format: "%02d", number)
        case .rar:
            if number == 0 { return stem + (isUpper ? ".RAR" : ".rar") }
            // r00 … r99, s00 … z99.
            let letter = Character(UnicodeScalar(UInt8(ascii: "r") + UInt8(min((number - 1) / 100, 8))))
            return stem + "." + String(letter) + String(format: "%02d", (number - 1) % 100)
        case .numberedRAR:
            return stem + "." + word + String(format: "%0*d", width, number) + "." + ending
        }
    }

    /// The names the set's main file can have. `part10` follows `part1` in one set and `part01` in another.
    var mainNames: [String] {
        guard kind == .numberedRAR, width > 1 else { return [name(mainNumber)] }
        return stride(from: width, through: 1, by: -1).map { stem + "." + word + String(format: "%0*d", $0, 1) + "." + ending }
    }

    /// The same for every part of one set in one folder.
    fileprivate func setKey(in url: URL) -> String {
        "\(kind)|" + url.deletingLastPathComponent().standardizedFileURL.path + "/" + stem
    }
}
