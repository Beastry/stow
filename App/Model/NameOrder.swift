import Foundation

/// Names in Finder's order for the current language: symbols, then numbers by value, then letters,
/// with Chinese by pinyin where that's the custom. Case and accents only settle ties.
///
/// `localizedStandardCompare` is that order, but asking it about every pair took 6 s for 100,000
/// names. A big folder asks it once about the characters its names use, then compares names by
/// their characters' places.
nonisolated enum NameOrder {
    /// Below this many names, comparing them directly is quicker than ranking their characters.
    static let rankedSize = 100

    /// Positions in `names`, in the order to show them.
    static func order(of names: [String]) -> [Int] {
        guard names.count >= rankedSize else {
            let texts = names.map { $0 as NSString }
            return names.indices.sorted { precedes(texts[$0], texts[$1]) }
        }
        return ranked(names)
    }

    /// Positions in `paths`, with everything in a folder right after the folder.
    static func order(ofPaths paths: [String]) -> [Int] {
        paths.count < 2 ? Array(paths.indices) : ranked(paths)
    }

    private static func precedes(_ lhs: NSString, _ rhs: NSString) -> Bool {
        let result = lhs.localizedStandardCompare(rhs as String)
        return result == .orderedSame ? (lhs as String) < (rhs as String) : result == .orderedAscending
    }

    // MARK: - Ranks

    /// 0 is a character that doesn't count (a joiner, a combining accent), and a slash comes before
    /// everything else, so a folder's contents stay together.
    private static let slash: UInt16 = 1
    private static let digit: UInt16 = .max

    private static func ranked(_ names: [String]) -> [Int] {
        // Precomposed, so "é" is one character however it was stored.
        var texts = names.map { name in
            name.utf8.allSatisfy { $0 < 0x80 } ? name : name.precomposedStringWithCanonicalMapping
        }
        var ranks = [UInt16](repeating: 0, count: 0x11_0000)
        var used: [Unicode.Scalar] = []
        func note(_ text: String) {
            for scalar in text.unicodeScalars where ranks[Int(scalar.value)] == 0 {
                ranks[Int(scalar.value)] = 1
                used.append(scalar)
            }
        }
        texts.forEach(note)
        let spelledOut = Dictionary(uniqueKeysWithValues: used.compactMap { scalar in spelling(of: scalar).map { (scalar, $0) } })
        if !spelledOut.isEmpty {
            spelledOut.values.forEach(note)
            for index in texts.indices where texts[index].unicodeScalars.contains(where: { spelledOut[$0] != nil }) {
                texts[index] = texts[index].unicodeScalars.map { spelledOut[$0] ?? String($0) }.joined()
            }
        }
        // A few characters short of `UInt16`: no real archive comes near it.
        guard used.count < 60_000 else {
            let texts = names.map { $0 as NSString }
            return names.indices.sorted { precedes(texts[$0], texts[$1]) }
        }
        let digitRank = rank(used, into: &ranks)

        var keys: [UInt8] = [], ends = [0]
        keys.reserveCapacity(texts.reduce(0) { $0 + $1.utf8.count * 2 })
        ends.reserveCapacity(texts.count + 1)
        func append(_ rank: UInt16) {
            keys.append(UInt8(rank >> 8))
            keys.append(UInt8(rank & 0xFF))
        }
        var number: [UInt8] = [], isNumber = false
        // Numbers compare by how many digits they have, then by the digits, whatever their size.
        func endNumber() {
            append(digitRank)
            append(UInt16(clamping: number.count))
            keys += number
            number.removeAll(keepingCapacity: true)
            isNumber = false
        }
        for text in texts {
            for scalar in text.unicodeScalars {
                let rank = ranks[Int(scalar.value)]
                if rank == digit {
                    isNumber = true
                    let value = UInt8(scalar.properties.numericValue ?? 0)
                    if value != 0 || !number.isEmpty { number.append(value) }
                } else {
                    if isNumber { endNumber() }
                    if rank != 0 { append(rank) }
                }
            }
            if isNumber { endNumber() }
            ends.append(keys.count)
        }

        return keys.withUnsafeBytes { keys in
            names.indices.sorted { lhs, rhs in
                let left = ends[lhs + 1] - ends[lhs], right = ends[rhs + 1] - ends[rhs]
                let shared = min(left, right)
                let result = shared == 0 ? 0 : memcmp(keys.baseAddress! + ends[lhs], keys.baseAddress! + ends[rhs], shared)
                if result != 0 { return result < 0 }
                if left != right { return left < right }
                return precedes(names[lhs] as NSString, names[rhs] as NSString)
            }
        }
    }

    /// The letters one character stands for, where this language sorts it as them: "ß" as "ss".
    private static func spelling(of scalar: Unicode.Scalar) -> String? {
        guard !scalar.isASCII else { return nil }
        let character = String(scalar)
        let letters = ["ß": "ss", "ẞ": "SS", "æ": "ae", "Æ": "AE", "œ": "oe", "Œ": "OE"][character]
            ?? character.precomposedStringWithCompatibilityMapping
        guard letters.unicodeScalars.count > 1, !letters.unicodeScalars.contains(scalar),
              // The 一 keeps macOS off a shortcut for short Latin names, which has "ßa" after "ssb".
              comes(letters + "一a", before: character + "一b"), comes(character + "一a", before: letters + "一b") else { return nil }
        return letters
    }

    private static func comes(_ lhs: String, before rhs: String) -> Bool {
        lhs.localizedStandardCompare(rhs) == .orderedAscending
    }

    /// Gives every character in `used` its place, and returns the one numbers take.
    private static func rank(_ used: [Unicode.Scalar], into ranks: inout [UInt16]) -> UInt16 {
        var characters: [Unicode.Scalar] = ["0"]
        for scalar in used {
            if scalar == "/" {
                ranks[Int(scalar.value)] = slash
            } else if scalar.properties.generalCategory == .decimalNumber {
                ranks[Int(scalar.value)] = digit
            } else {
                characters.append(scalar)
            }
        }
        let sorted = characters.map { (scalar: $0, text: String($0) as NSString) }.sorted { precedes($0.text, $1.text) }
        var next = slash, last: String?, digits = slash
        for (scalar, text) in sorted {
            let text = text as String
            // One that doesn't count changes nothing about where the letter after it goes.
            if comes(text + "a", before: "b"), comes("az", before: text + "b") {
                ranks[Int(scalar.value)] = 0
                continue
            }
            // Two that differ only in case, accent or width leave it to what follows.
            if let last, comes(text + "a", before: last + "b") {} else { next += 1 }
            last = text
            if scalar == "0" { digits = next } else { ranks[Int(scalar.value)] = next }
        }
        return digits
    }
}
