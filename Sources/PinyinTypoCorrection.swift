import Foundation

/// One keyboard slip in a frequent word. The index contains canonical readings only.
/// No live Rime session or user dictionary is touched while exploring alternate inputs.
struct PinyinTypoCorrection: Sendable {
    private struct Entry: Sendable {
        let word: String
        let frequency: Int
    }

    struct Match {
        let spelling: String
        let word: String
        let wholeWord: Bool
        let confident: Bool
    }

    private let words: [String: Entry]

    init(resources: URL?) {
        var index = [String: Entry]()
        if let url = resources?.appendingPathComponent("typo-words.tsv"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            index.reserveCapacity(32_000)
            for row in text.split(separator: "\n") {
                let fields = row.split(separator: "\t")
                guard fields.count == 3, let frequency = Int(fields[2]) else { continue }
                index[String(fields[0])] = Entry(word: String(fields[1]), frequency: frequency)
            }
        }
        words = index
    }

    private static let neighbors: [UInt8: [UInt8]] = {
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        var keys = [(key: UInt8, x: Int, y: Int)]()
        for (y, row) in rows.enumerated() {
            for (x, key) in row.utf8.enumerated() {
                keys.append((key, 4 * x + [0, 1, 3][y], y))
            }
        }
        return Dictionary(uniqueKeysWithValues: keys.map { center in
            (center.key, keys.filter {
                $0.key != center.key && abs($0.x - center.x) <= 4 && abs($0.y - center.y) <= 1
            }.map(\.key))
        })
    }()

    /// Boundaries with a complete pinyin reading on the left or right of a non-pinyin span.
    static func syllableEdges(_ bytes: [UInt8], syllables: Set<Substring>) -> (prefix: [Bool], suffix: [Bool]) {
        let end = bytes.count
        var prefix = [Bool](repeating: false, count: end + 1)
        var suffix = prefix
        prefix[0] = true
        suffix[end] = true
        func isSyllable(_ start: Int, _ stop: Int) -> Bool {
            syllables.contains(String(decoding: bytes[start..<stop], as: UTF8.self)[...])
        }
        for i in 0..<end where prefix[i] {
            for j in (i + 1)...min(i + 6, end) where isSyllable(i, j) { prefix[j] = true }
        }
        let valid = prefix[end]
        if !valid {
            for j in stride(from: end, through: 1, by: -1) where suffix[j] {
                for i in max(0, j - 6)..<j where isSyllable(i, j) { suffix[i] = true }
            }
        }
        return (prefix, suffix)
    }

    func match(_ spelling: String, syllables: Set<Substring>) -> Match? {
        guard !words.isEmpty, (4...64).contains(spelling.utf8.count),
              spelling.utf8.allSatisfy({ (97...122).contains($0) }),
              words[spelling] == nil, !syllables.contains(spelling[...]) else { return nil }
        let bytes = Array(spelling.utf8)
        let end = bytes.count

        let (prefix, suffix) = Self.syllableEdges(bytes, syllables: syllables)
        let valid = prefix[end]
        // Leave mixed full spelling + a single initial to the decoder. In particular, never
        // erase a pending final consonant merely because the preceding word is frequent.
        let partial = !valid && bytes.indices.contains { i in
            prefix[i] && suffix[i + 1] && !"aeiouv".utf8.contains(bytes[i])
                && (i == 0 || bytes[i - 1] != bytes[i]) && (i + 1 == end || bytes[i + 1] != bytes[i])
        }

        var ranked = [String: (score: Int, word: String, whole: Bool)]()
        let mask = (1 << PinyinLexicon.groups.count) - 1
        let canonical = PinyinLexicon.fuzzyCanonical(spelling, mask: mask)
        func probe(_ start: Int, _ stop: Int) {
            var chunk = Array(bytes[start..<stop])
            let whole = start == 0 && stop == end
            func consider(_ multiplier: Int) {
                let code = String(decoding: chunk, as: UTF8.self)
                guard let entry = words[code] else { return }
                // A missing final letter is usually an unfinished syllable, not an error.
                if stop == end, chunk.starts(with: bytes[start..<stop]) { return }
                let fixed = whole ? code : String(decoding: bytes[..<start] + chunk + bytes[stop...], as: UTF8.self)
                // Leave all fuzzy pairs to the user's enabled Rime rules, including z/zh and in/ing.
                guard PinyinLexicon.fuzzyCanonical(fixed, mask: mask) != canonical else { return }
                let score = multiplier * entry.frequency
                if score > (ranked[fixed]?.score ?? 0) { ranked[fixed] = (score, entry.word, whole) }
            }
            for i in chunk.indices {
                let original = chunk.remove(at: i)
                consider(i < chunk.count && chunk[i] == original ? 4 : 1)
                chunk.insert(original, at: i)
                for key in Self.neighbors[original] ?? [] {
                    chunk[i] = key
                    consider(1)
                }
                chunk[i] = original
                for j in (i + 1)..<min(chunk.count, i + (valid ? 2 : 4)) where chunk[i] != chunk[j] {
                    chunk.swapAt(i, j)
                    consider(j == i + 1 ? 3 : 1)
                    chunk.swapAt(i, j)
                }
            }
            for i in 0...chunk.count {
                chunk.insert(0, at: i)
                for letter: UInt8 in 97...122 {
                    chunk[i] = letter
                    consider(1)
                }
                chunk.remove(at: i)
            }
        }

        if end <= 21 { probe(0, end) }
        if ranked.isEmpty && !valid && end >= 6 {
            // Bound work per key even when the text has many possible syllable boundaries.
            var budget = 8
            outer: for start in stride(from: end - 4, through: 0, by: -1) where prefix[start] {
                for stop in (start + 4)...min(start + 21, end) where suffix[stop] && (start > 0 || stop < end) {
                    probe(start, stop)
                    budget -= 1
                    if budget == 0 { break outer }
                }
            }
        }
        let best = ranked.sorted {
            $0.value.score == $1.value.score ? $0.key < $1.key : $0.value.score > $1.value.score
        }
        guard let first = best.first else { return nil }
        let confident = !valid && !partial && (best.count == 1 || first.value.score >= best[1].value.score * 3)
        guard first.value.whole || confident else { return nil }
        return Match(spelling: first.key, word: first.value.word, wholeWord: first.value.whole, confident: confident)
    }
}
