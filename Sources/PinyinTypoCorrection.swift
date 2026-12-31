import Foundation
import CryptoKit

/// One keyboard slip in a frequent word. The index contains canonical readings only.
/// No live Rime session or user dictionary is touched while exploring alternate inputs.
struct PinyinTypoCorrection: Sendable {
    private static let maxCodeLength = 22

    private struct Entry: Sendable {
        let word: String
        let frequency: Int
    }

    struct Match: Equatable {
        let spelling: String
        let word: String
        let leading: Int
        let trailing: Int
        let confident: Bool
        let evidence: Evidence
        var pairedKeys = false
        var wholeWord: Bool { leading == 0 && trailing == 0 }

        enum Evidence { case none, strong, initial, mixedInitial, ambiguousInitial, repeatedVowel, habit, context }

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
            guard (wholeWord || (confident && trailing == 0 && remainder.utf8.count < input.utf8.count - leading)),
                  !remainder.isEmpty, input.hasSuffix(remainder),
                  !input.hasPrefix(spelling), !spelling.hasPrefix(input), !table.syllables.isEmpty else { return false }
            if remainder.utf8.count == 1, !"aeiouv".contains(remainder) {
                // Keep a new initial after a complete syllable or an
                // abbreviated one (e.g. deng-l-y for 登录 + y).
                let covered = Array(input.utf8.dropLast())
                let edges = table.edges(covered).prefix
                if edges[covered.count] || (covered.count > 0 && edges[covered.count - 1]) { return false }
            }
            if confident { return true }
            return remainder.utf8.count > 1 && !table.prefixes.contains(remainder[...])
        }
    }

    /// scripts/prepare-typo-index.py stores TSV byte offsets and a mixed-pinyin filter.
    /// Keep the dictionary mapped and materialize only the words that hit.
    private struct CompiledWords: Sendable {
        let source: Data
        let table: Data
        let slots: Int
        var codes: Data { table[(44 + slots * 8)...] }

        init?(_ url: URL) {
            let binary = url.deletingPathExtension().appendingPathExtension("bin")
            guard let data = try? Data(contentsOf: binary, options: .mappedIfSafe),
                  data.count > 44, data.starts(with: "AIMETYP2".utf8),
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

        private func hash(_ key: some Sequence<UInt8>) -> UInt32 {
            key.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
        }

        // A false positive only keeps the existing candidate in front.
        func mayAbbreviate(_ key: ArraySlice<UInt8>) -> Bool {
            let start = Int(hash(key)), step = (start >> 16) | 1
            for i in 0..<5 {
                let bit = (start + i * step) & (slots * 32 - 1)
                if table[44 + slots * 4 + bit / 8] & (1 << (bit % 8)) == 0 { return false }
            }
            return true
        }

        func entry(for key: UnsafeBufferPointer<UInt8>) -> Entry? {
            guard (1...PinyinTypoCorrection.maxCodeLength).contains(key.count) else { return nil }
            let hash = hash(key)
            return table.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Entry? in
                source.withUnsafeBytes { (text: UnsafeRawBufferPointer) -> Entry? in
                    var slot = Int(hash) & (slots - 1)
                    for _ in 0..<slots {
                        let pos = 44 + slot * 4
                        let start = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: pos, as: UInt32.self))) - 1
                        let end = start + key.count
                        guard start >= 0 else { return nil }
                        if end < text.count, text[end] == 9, text[start..<end].elementsEqual(key) {
                            let term = text[(end + 1)...].prefix { $0 != 9 }
                            guard !term.isEmpty, term.endIndex < text.count else { return nil }
                            let digits = text[(term.endIndex + 1)...].prefix { $0 != 10 }
                            guard let frequency = UInt32(String(decoding: digits, as: UTF8.self)), frequency > 0 else { return nil }
                            return Entry(word: String(decoding: term, as: UTF8.self), frequency: Int(frequency))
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

    func frequency(of code: String) -> Int { entry(for: code)?.frequency ?? 0 }

    // Check only windows spanning the suspected name, e.g. API inside dong-hua-pian.
    func containsWord(covering name: String, in code: String) -> Bool {
        guard (1...Self.maxCodeLength).contains(name.utf8.count) else { return false }
        let bytes = Array(code.utf8)
        for span in bytes.ranges(of: Array(name.utf8)) {
            for i in max(0, span.upperBound - Self.maxCodeLength)...span.lowerBound {
                for j in span.upperBound...min(bytes.count, i + Self.maxCodeLength) {
                    if let compiled {
                        if bytes[i..<j].withUnsafeBufferPointer({ compiled.entry(for: $0) != nil }) { return true }
                    } else if words[String(decoding: bytes[i..<j], as: UTF8.self)] != nil { return true }
                }
            }
        }
        return false
    }

    func frequentWord(for code: String, minimum: Int = 1) -> String? {
        guard let hit = entry(for: code), hit.frequency >= minimum else { return nil }
        return hit.word
    }

    /// Keep just the single edit. A doubled key is different from a stray key.
    static func slip(from input: String, to spelling: String) -> String? {
        let prefix = input.commonPrefix(with: spelling)
        var typed = input.dropFirst(prefix.count), intended = spelling.dropFirst(prefix.count)
        while let last = typed.last, last == intended.last {
            typed.removeLast()
            intended.removeLast()
        }
        guard typed != intended, max(typed.count, intended.count) <= 1 ||
                (typed.count == 2 && typed.elementsEqual(intended.reversed())) else { return nil }
        if intended.isEmpty, typed.first == prefix.last { return "\(typed)\(typed)>\(typed)" }
        return "\(typed)>\(intended)"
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
                guard fields.count == 3, (1...Self.maxCodeLength).contains(fields[0].utf8.count),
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
        let prefixes: Set<Substring>
        let byInitial: [UInt8: [String]]
        let index: NativeSyllableIndex?

        init(_ syllables: Set<Substring>) {
            self.syllables = syllables
            prefixes = Set(syllables.flatMap { syllable in syllable.indices.map { syllable[...$0] } })
            byInitial = Dictionary(grouping: syllables.filter { $0.utf8.count > 1 }.map(String.init)) { $0.utf8.first! }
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

        func unfinished(_ code: String, prefix: [Bool]) -> Bool {
            let end = code.utf8.count
            return (max(0, end - 5)..<end).contains { prefix[$0] && prefixes.contains(code.suffix(end - $0)) }
        }
    }

    func match(_ spelling: String, syllables: Set<Substring>) -> Match? {
        match(spelling, table: SyllableTable(syllables))
    }

    /// A broken syllable can belong to either adjacent word. Compare distinct spellings, not cuts.
    func alternatives(_ input: String, table: SyllableTable, lexicon: PinyinLexicon) -> [String]? {
        guard let lookup, let compiled, let index = table.index, (10...64).contains(input.utf8.count) else { return nil }
        let keys = Array(input.utf8)
        let (prefix, suffix) = table.edges(keys)
        guard !prefix[keys.count], !table.unfinished(input, prefix: prefix), keys[0] != keys[1],
              !compiled.mayAbbreviate(keys[...]) else { return nil }
        // Respect an abbreviation between two intact words.
        for i in 0..<(keys.count - 1) where prefix[i] {
            for j in (i + 2)...min(keys.count, i + 22) where suffix[j] && compiled.mayAbbreviate(keys[i..<j]) {
                let tail = input.dropFirst(j)
                guard tail.isEmpty || table.syllables.contains(tail) || frequency(of: String(tail)) > 0 else { continue }
                if i == 0 || table.syllables.contains(input.prefix(i)) || frequency(of: String(input.prefix(i))) > 0 {
                    return nil
                }
                // A vowel in a two-key fragment can belong to a single broken syllable.
                if j == i + 2, keys[i..<j].contains(where: { "aeiouv".utf8.contains($0) }) { continue }
                if (max(1, i - 22)..<i).contains(where: {
                    prefix[$0] && frequency(of: String(decoding: keys[$0..<i], as: UTF8.self)) > 0
                }) { return nil }
                break
            }
        }
        let mask = (1 << PinyinLexicon.groups.count) - 1
        let canonical = PinyinLexicon.fuzzyCanonical(input, mask: mask)
        var scores = [String: Int]()
        var budget = 24
        outer: for start in stride(from: keys.count - 4, through: 0, by: -1) where prefix[start] {
            for stop in (start + 4)...min(start + 21, keys.count) where suffix[stop] {
                // Use the stricter probe so only adjacent transpositions compete.
                guard lookup.probe(keys[start..<stop], valid: true, consume: { bytes, weight in
                    guard weight > 1 || bytes.count >= stop - start else { return }
                    // A short opening word can be two initials and the start of the next word.
                    if weight == 1, stop == 4, suffix[2], compiled.mayAbbreviate(keys[..<2]) { return }
                    let code = String(decoding: bytes, as: UTF8.self)
                    let spelling = String(input.prefix(start)) + code + input.dropFirst(stop)
                    guard !spelling.hasPrefix(input), weight == 4 || !input.hasPrefix(spelling),
                          weight == 4 || PinyinLexicon.fuzzyCanonical(spelling, mask: mask) != canonical else { return }
                    scores[spelling] = max(scores[spelling] ?? 0, weight * frequency(of: code))
                }) else { return nil }
                budget -= 1
                if budget == 0 { break outer }
            }
        }
        // A repeated or transposed pair may span two words missing from the frequent-word list.
        let hasWord = scores.count < 4 && (4...min(22, keys.count - 2)).contains { size in
            prefix[size] && frequency(of: String(input.prefix(size))) >= 10_000
                || suffix[keys.count - size] && frequency(of: String(input.suffix(size))) >= 10_000
        }
        if hasWord, let left = prefix.lastIndex(of: true), let right = suffix.firstIndex(of: true) {
            // Each key can be at most five letters from the edge of its six-letter syllable.
            for i in stride(from: max(0, right - 7), to: min(keys.count - 1, left + 6), by: 1) {
                var fixed = keys
                if keys[i] == keys[i + 1] { fixed.remove(at: i) } else { fixed.swapAt(i, i + 1) }
                let code = String(decoding: fixed, as: UTF8.self)
                guard scores[code] == nil, !input.hasPrefix(code), index.covers(code[...]) else { continue }
                scores[code] = 0
            }
        }
        guard !scores.isEmpty, !couldBeMixed(input, table: table, lexicon: lexicon) else { return nil }
        return scores.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(4).map(\.key)
    }

    /// A repeated key may straddle two words, e.g. bian-s + she-hui-ren.
    func couldBeMixed(_ input: String, repairing match: Match? = nil, table: SyllableTable, lexicon: PinyinLexicon) -> Bool {
        guard let compiled, input.utf8.count >= 5 else { return true }
        let keys = Array(input.utf8)
        func known(_ part: ArraySlice<UInt8>) -> Bool {
            part.withUnsafeBufferPointer { compiled.entry(for: $0) != nil }
        }
        for i in 2..<(keys.count - 1) {
            let left = keys[..<i], right = keys[i...]
            if compiled.mayAbbreviate(left) && known(right)
                || known(left) && (compiled.mayAbbreviate(right) || known(right)) { return true }
        }
        // Check a possible single initial against the full dictionary, including unfinished names.
        var segments = [input], codes = [String]()
        if let match, !match.wholeWord {
            segments.append(String(input.dropFirst(match.leading).dropLast(match.trailing)))
        }
        for code in segments {
            let bytes = Array(code.utf8)
            if bytes.count > 1, bytes[0] == bytes[1] { return true }
            guard !compiled.mayAbbreviate(bytes[...]) else { return true }
            codes.append(code)
            let (prefix, suffix) = table.edges(bytes)
            for i in bytes.indices where prefix[i] {
                if i + 1 < bytes.count, bytes[i] == bytes[i + 1], compiled.mayAbbreviate(bytes[i...]) {
                    return true
                }
                // The native trie skips the suffix pass for complete spellings.
                guard prefix[bytes.count] || suffix[i + 1], let units = table.byInitial[bytes[i]] else { continue }
                let before = String(code.prefix(i)), after = String(code.dropFirst(i + 1))
                for unit in units { codes.append(before + unit + after) }
            }
        }
        return (try? lexicon.hasSystemPrefix(codes)) != false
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
        // A possible initial is never safe for automatic decoding or learning.
        let partial = !valid && bytes.indices.contains { i in
            prefix[i] && suffix[i + 1] && !"aeiouv".utf8.contains(bytes[i])
                && (i == 0 || bytes[i - 1] != bytes[i]) && (i + 1 == end || bytes[i + 1] != bytes[i])
        }

        // A mixed reading can precede a syllable or a common word, not just the end of the input.
        func mayAbbreviate(from start: Int) -> Bool {
            ((start + 2)...min(end, start + 22)).contains { stop in
                guard suffix[stop], compiled?.mayAbbreviate(bytes[start..<stop]) != false else { return false }
                let rest = spelling.suffix(end - stop)
                return rest.isEmpty || syllables.contains(rest) || frequency(of: String(rest)) >= 10_000
            }
        }

        // Confidence needs only the highest score for a different spelling.
        // A new winner always leaves the old winner in second place.
        var best: (spelling: String, score: Int, word: String, start: Int, stop: Int, weight: Int)?
        var runnerUp = 0
        var abbreviated = false
        let mask = (1 << PinyinLexicon.groups.count) - 1
        let canonical = PinyinLexicon.fuzzyCanonical(spelling, mask: mask)
        func probe(_ start: Int, _ stop: Int, anchored: Bool = false) {
            let original = bytes[start..<stop]
            let whole = start == 0 && stop == end
            func rank(_ code: String, _ multiplier: Int, _ entry: Entry) {
                // A missing final letter is usually an unfinished syllable, not an error.
                if stop == end, code.utf8.starts(with: original) { return }
                let fixed = whole ? code : String(decoding: bytes[..<start], as: UTF8.self) + code + String(decoding: bytes[stop...], as: UTF8.self)
                // Fuzzy pairs (z/zh, in/ing, etc.) belong to Rime. An internal
                // repeated key can instead collapse to the same fuzzy spelling
                // even though the original has no valid syllable boundary.
                let repeatedInside = (!abbreviated || anchored) && !valid && multiplier == 4 && !spelling.hasPrefix(fixed)
                guard repeatedInside || PinyinLexicon.fuzzyCanonical(fixed, mask: mask) != canonical else { return }
                var score = multiplier * entry.frequency
                guard score > 0 else { return }
                if let current = best {
                    if fixed == current.spelling {
                        // Prefer covering the trailing keys over crossing a word boundary for the same repair.
                        score = max(score, current.score)
                        if stop < current.stop || (stop == current.stop && start >= current.start) {
                            best?.score = score
                            return
                        }
                    } else if score > current.score || (score == current.score && fixed < current.spelling) {
                        runnerUp = current.score
                    } else {
                        runnerUp = max(runnerUp, score)
                        return
                    }
                }
                best = (fixed, score, entry.word, start, stop, multiplier)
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
        if !valid && end >= 6 {
            abbreviated = (1...(end - 2)).contains { start in
                prefix[start] && (best == nil || !syllables.contains(spelling.prefix(start)))
                    && mayAbbreviate(from: start)
            }
        }
        if best == nil && !valid && end >= 9 {
            // Try one frequent word boundary before shorter cuts can split the word being repaired.
            var boundary = 0, weight = 0
            for i in stride(from: min(21, end - 5), through: max(4, end - 21), by: -1) where prefix[i] {
                let f = frequency(of: String(spelling.prefix(i)))
                if f > weight { weight = f; boundary = i }
            }
            if boundary > 0 && (!abbreviated || !mayAbbreviate(from: boundary)) {
                for stop in stride(from: end, through: max(boundary + 5, end - 2), by: -1) where suffix[stop] {
                    probe(boundary, stop, anchored: true)
                }
            }
        }
        // A close call or an internal transposition still needs the other segment boundaries.
        let uncertain = best.map {
            $0.start > 0 && ($0.score < runnerUp * 3 || ($0.stop < end && $0.weight == 3))
        } ?? true
        if !valid && end >= 6 && uncertain {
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
        let whole = best.start == 0 && best.stop == end
        let separated = best.score >= runnerUp * 3
        let confident = !valid && !partial && separated
        let internalEdit = !best.spelling.hasPrefix(spelling) && !spelling.hasPrefix(best.spelling)
        let unfinished = !valid && table.unfinished(spelling, prefix: prefix)
        if !whole && !confident {
            // A plausible initial may still merit an alternative after a complete multi-syllable prefix.
            guard !abbreviated, separated, internalEdit, best.start >= 4, best.stop - best.start >= 5,
                  !syllables.contains(spelling.prefix(best.start)), !unfinished else { return nil }
        }
        func evidence() -> Match.Evidence {
            guard best.stop - best.start >= 5, internalEdit else { return .none }
            guard whole || max(best.start, end - best.stop) >= 4 else { return .none }
            if valid {
                guard whole, separated, best.weight == 4,
                      let key = spelling.commonPrefix(with: best.spelling).last,
                      "aeiou".contains(key) else { return .none }
                return .repeatedVowel
            }
            if best.weight == 1 && best.spelling.utf8.count < end { return .none }
            // Keep an unfinished final syllable, including zh/ch/sh and longer prefixes.
            guard !unfinished else { return .none }
            if partial || (abbreviated && best.weight != 4) {
                guard separated, Self.slip(from: spelling, to: best.spelling) != nil else { return .none }
                if abbreviated {
                    // A short abbreviation inside a word can be accidental. Respect it at a word boundary.
                    guard whole || (best.start >= 4 && !syllables.contains(spelling.prefix(best.start))) else { return .none }
                    for i in 0...(end - 2) where prefix[i] && mayAbbreviate(from: i) {
                        if i == best.start || frequency(of: String(spelling.prefix(i))) > 0 { return .none }
                        if best.start > 0, i > best.start,
                           frequency(of: String(decoding: bytes[best.start..<i], as: UTF8.self)) > 0 { return .none }
                    }
                }
                return .ambiguousInitial
            }
            if bytes.indices.contains(where: { prefix[$0] && suffix[$0 + 1] && !"aeiouv".utf8.contains(bytes[$0]) }) {
                guard confident && best.weight == 4 else { return .none }
                if !abbreviated { return .initial }
                return best.word.count >= 3 && best.stop == end ? .mixedInitial : .none
            }
            if abbreviated { return confident && best.weight == 4 && !whole && best.stop == end ? .mixedInitial : .none }
            if confident { return .strong }
            return best.score >= runnerUp * 2 ? .habit : .none
        }
        let pairedKeys = whole && !valid && best.weight >= 3 && end >= 5 && internalEdit && !unfinished
        return Match(spelling: best.spelling, word: best.word, leading: best.start, trailing: end - best.stop,
                     confident: confident, evidence: evidence(), pairedKeys: pairedKeys)
    }
}
