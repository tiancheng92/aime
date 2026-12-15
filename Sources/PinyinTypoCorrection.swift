import Foundation
import CryptoKit

/// One keyboard slip in a frequent word. The index contains canonical readings only.
/// No live Rime session or user dictionary is touched while exploring alternate inputs.
struct PinyinTypoCorrection: Sendable {
    private struct Entry: Sendable {
        let word: String
        let frequency: Int
    }

    struct Match: Equatable {
        let spelling: String
        let word: String
        let wholeWord: Bool
        let confident: Bool

        // Confidence already excludes valid syllable paths, possible single
        // initials and weakly separated repairs. Keep unfinished keys intact.
        func canLearn(_ input: String) -> Bool {
            wholeWord && confident && (2...8).contains(word.count)
                && !input.hasPrefix(spelling) && !spelling.hasPrefix(input)
        }

        /// A partial Rime row may already display the intended word because
        /// its last syllable was abbreviated. Never eat a key *after* the
        /// complete word, or reinterpret a still-growing spelling. For an
        /// ambiguous repair, preserve any plausible next syllable as well.
        func repairsAbbreviation(in input: String, remainder: String, table: SyllableTable) -> Bool {
            guard wholeWord, !remainder.isEmpty, input.hasSuffix(remainder),
                  !input.hasPrefix(spelling), !spelling.hasPrefix(input), !table.syllables.isEmpty else { return false }
            if remainder.utf8.count == 1, !"aeiouv".contains(remainder) {
                // Keep a new initial after a complete syllable or an
                // abbreviated one (e.g. deng-l-y for 登录 + y).
                let covered = Array(input.utf8.dropLast())
                let edges = table.edges(covered).prefix
                if edges[covered.count] || (covered.count > 0 && edges[covered.count - 1]) { return false }
            }
            if confident { return true }
            return remainder.utf8.count > 1 && !table.syllables.contains { $0.hasPrefix(remainder) }
        }
    }

    /// scripts/prepare-typo-index.py stores TSV byte offsets and frequencies.
    /// Keep the dictionary mapped and materialize only the words that hit.
    private struct CompiledWords: Sendable {
        let source: Data
        let table: Data
        let slots: Int
        var codes: Data { table[(44 + slots * 8)...] }

        init?(_ url: URL) {
            let binary = url.deletingPathExtension().appendingPathExtension("bin")
            guard let data = try? Data(contentsOf: binary, options: .mappedIfSafe),
                  data.count > 44, data.starts(with: "AIMETYP1".utf8),
                  let text = try? Data(contentsOf: url, options: .mappedIfSafe), !text.isEmpty else { return nil }
            let count = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))) }
            guard count.nonzeroBitCount == 1, 44 + count * 8 < data.count else { return nil }
            var digest = SHA256()
            digest.update(data: text)
            digest.update(data: data.dropFirst(40))
            guard digest.finalize().elementsEqual(data[8..<40]) else { return nil }
            source = text
            table = data
            slots = count
        }

        func entry(for key: UnsafeBufferPointer<UInt8>) -> Entry? {
            guard (1...22).contains(key.count) else { return nil }
            let hash = key.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
            return table.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Entry? in
                source.withUnsafeBytes { (text: UnsafeRawBufferPointer) -> Entry? in
                    var slot = Int(hash) & (slots - 1)
                    for _ in 0..<slots {
                        let pos = 44 + slot * 8
                        let start = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: pos, as: UInt32.self))) - 1
                        let end = start + key.count
                        guard start >= 0 else { return nil }
                        if end < text.count, text[end] == 9, text[start..<end].elementsEqual(key) {
                            let freq = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: pos + 4, as: UInt32.self))
                            let term = text[(end + 1)...].prefix { $0 != 9 }
                            return Entry(word: String(decoding: term, as: UTF8.self), frequency: Int(freq))
                        }
                        slot = (slot + 1) & (slots - 1)
                    }
                    return nil
                }
            }
        }
    }

    private let compiled: CompiledWords?
    private let words: [String: Entry]

    private func entry(for code: String) -> Entry? {
        guard let compiled else { return words[code] }
        var code = code
        return code.withUTF8 { compiled.entry(for: $0) }
    }

    let lookup: NativeTypoIndex?

    init(resources: URL?) {
        let url = resources?.appendingPathComponent("typo-words.tsv")
        compiled = url.flatMap(CompiledWords.init)
        if let compiled {
            words = [:]
            lookup = NativeTypoIndex(serializedCodes: compiled.codes)
            return
        }
        var index = [String: Entry]()
        if let url, let text = try? String(contentsOf: url, encoding: .utf8) {
            index.reserveCapacity(32_000)
            for row in text.split(separator: "\n") {
                let fields = row.split(separator: "\t")
                guard fields.count == 3, (1...22).contains(fields[0].utf8.count),
                      fields[0].utf8.allSatisfy({ (97...122).contains($0) }), let frequency = Int(fields[2]),
                      (1...Int.max / 12).contains(frequency) else { continue }
                index[String(fields[0])] = Entry(word: String(fields[1]), frequency: frequency)
            }
        }
        words = index
        lookup = NativeTypoIndex(codes: index.keys)
    }

    /// The trie and the set must describe the same dictionary snapshot.
    struct SyllableTable: Sendable {
        let syllables: Set<Substring>
        let index: NativeSyllableIndex?

        init(_ syllables: Set<Substring>) {
            self.syllables = syllables
            index = NativeSyllableIndex(syllables: syllables)
        }

        func edges(_ bytes: [UInt8]) -> (prefix: [Bool], suffix: [Bool]) {
            guard let result = index?.edges(bytes) else {
                // Without a valid segmentation only the two outer boundaries are known.
                var prefix = [Bool](repeating: false, count: bytes.count + 1)
                var suffix = prefix
                prefix[0] = true
                suffix[bytes.count] = true
                return (prefix, suffix)
            }
            #if AIME_SPELLING_AUDIT
            SpellingAudit.edges()
            #endif
            return result
        }
    }

    func match(_ spelling: String, syllables: Set<Substring>) -> Match? {
        match(spelling, table: SyllableTable(syllables))
    }

    func match(_ spelling: String, table: SyllableTable) -> Match? {
        let syllables = table.syllables
        guard let lookup, (4...64).contains(spelling.utf8.count),
              spelling.utf8.allSatisfy({ (97...122).contains($0) }),
              entry(for: spelling) == nil, !syllables.contains(spelling[...]) else { return nil }
        let bytes = Array(spelling.utf8)
        let end = bytes.count

        let (prefix, suffix) = table.edges(bytes)
        let valid = prefix[end]
        // Leave mixed full spelling + a single initial to the decoder. In particular, never
        // erase a pending final consonant merely because the preceding word is frequent.
        let partial = !valid && bytes.indices.contains { i in
            prefix[i] && suffix[i + 1] && !"aeiouv".utf8.contains(bytes[i])
                && (i == 0 || bytes[i - 1] != bytes[i]) && (i + 1 == end || bytes[i + 1] != bytes[i])
        }

        // Confidence needs only the highest score for a different spelling.
        // A new winner always leaves the old winner in second place.
        var best: (spelling: String, score: Int, word: String, whole: Bool)?
        var runnerUp = 0
        let mask = (1 << PinyinLexicon.groups.count) - 1
        let canonical = PinyinLexicon.fuzzyCanonical(spelling, mask: mask)
        func probe(_ start: Int, _ stop: Int) {
            let original = bytes[start..<stop]
            let whole = start == 0 && stop == end
            func rank(_ code: String, _ multiplier: Int, _ entry: Entry) {
                // A missing final letter is usually an unfinished syllable, not an error.
                if stop == end, code.utf8.starts(with: original) { return }
                let fixed = whole ? code : String(decoding: bytes[..<start], as: UTF8.self) + code + String(decoding: bytes[stop...], as: UTF8.self)
                // Fuzzy pairs (z/zh, in/ing, etc.) belong to Rime. An internal
                // repeated key can instead collapse to the same fuzzy spelling
                // even though the original has no valid syllable boundary.
                let repeatedInside = whole && !valid && multiplier == 4 && !spelling.hasPrefix(code)
                guard repeatedInside || PinyinLexicon.fuzzyCanonical(fixed, mask: mask) != canonical else { return }
                let score = multiplier * entry.frequency
                guard score > 0 else { return }
                if let current = best {
                    if fixed == current.spelling {
                        // Several segment boundaries can produce the same repair.
                        guard score > current.score else { return }
                    } else if score > current.score || (score == current.score && fixed < current.spelling) {
                        runnerUp = current.score
                    } else {
                        runnerUp = max(runnerUp, score)
                        return
                    }
                }
                best = (fixed, score, entry.word, whole)
            }
            guard lookup.probe(original, valid: valid, consume: { bytes, weight in
                if let compiled {
                    guard let hit = compiled.entry(for: bytes) else { return }
                    rank(String(decoding: bytes, as: UTF8.self), weight, hit)
                } else {
                    let code = String(decoding: bytes, as: UTF8.self)
                    if let hit = words[code] { rank(code, weight, hit) }
                }
            }) else { return }
            #if AIME_CORE_CHECK
            TypoAudit.record()
            #endif
        }

        if end <= 21 { probe(0, end) }
        if best == nil && !valid && end >= 6 {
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
        guard let best else { return nil }
        let confident = !valid && !partial && best.score >= runnerUp * 3
        guard best.whole || confident else { return nil }
        return Match(spelling: best.spelling, word: best.word, wholeWord: best.whole, confident: confident)
    }
}
