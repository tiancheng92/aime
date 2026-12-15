import Foundation
import SQLite3
#if AIME_HINTS_AUDIT
import Synchronization
#endif

/// Looks up standard tone-marked Mandarin pinyin hints for candidates produced via
/// mispronunciations (错音), keystroke transpositions/typos, or fuzzy-pinyin mismatches.
///
/// Designed for zero false positives: valid standard full spellings, 简拼 initial abbreviations,
/// standard u/v equivalences, word-completion tails and mid-typing prefixes return `nil`.
/// One deliberate exception: with a nasal fuzzy group on, a final syllable that is both a prefix and
/// the fuzzy twin of the reading (`renmin` for 任命 rèn mìng, `zhan` for 张) is hinted, because
/// finished fuzzy input and unfinished exact input are indistinguishable there.
final class PinyinCorrectionHints {
    struct Reading {
        let codes: [String]
        let toned: String
        let weight: Int
    }

    private struct CuoyinEntry {
        let wrongCodes: [String]
        let correctCodes: [String]
        let toned: String
    }

    private let databaseURL: URL
    private lazy var menuTable: Data? = {
        let url = databaseURL.deletingPathExtension().appendingPathExtension("bin")
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }()
    #if AIME_HINTS_AUDIT
    private static let queries = Mutex(0)
    static var auditQueries: Int { queries.withLock { $0 } }
    #endif
    private var opened = false
    private var db: OpaquePointer?
    private var charStmt: OpaquePointer?
    private var wordStmt: OpaquePointer?
    private var cuoyinStmt: OpaquePointer?

    private var charCache = [Character: [Reading]]()
    private var wordCache = [String: [Reading]]()
    private var cuoyinCache = [String: [CuoyinEntry]]()

    private static let maxWordLength = 8
    private static let maxCacheEntries = 4096

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    func trimCaches(critical: Bool) {
        wordCache.removeAll()
        cuoyinCache.removeAll()
        if critical {
            charCache.removeAll()
            if let db { sqlite3_db_release_memory(db) }
        }
    }

    deinit {
        sqlite3_finalize(charStmt)
        sqlite3_finalize(wordStmt)
        sqlite3_finalize(cuoyinStmt)
        sqlite3_close(db)
    }

    /// Older bundles and unusual inputs (e.g. a spelling longer than 192
    /// bytes) use the original individual lookups for the entire page.
    func annotate(_ requests: [NativeHints.Request], mask: Int, annotations: inout [String?]) {
        guard !requests.isEmpty else { return }
        if let menuTable, NativeHints.batch(requests, mask: mask, table: menuTable, annotations: &annotations) {
            return
        }
        for request in requests {
            annotations[request.index] = request.force
                ? standardReading(for: request.word, coveredInput: request.input, fuzzyMask: mask)
                : annotation(for: request.word, coveredInput: request.input, fuzzyMask: mask)
        }
    }

    /// Returns a tone-marked pinyin hint (e.g. `"jué sè"`, `"zhī dào"`, `"bìng"`) when
    /// `coveredInput` (lowercase ASCII letters with `'` removed) does not match any valid
    /// standard spelling, 简拼 abbreviation, or non-fuzzy mid-typing prefix of `word`.
    func annotation(for word: String, coveredInput: String, fuzzyMask: Int) -> String? {
        guard let hint = mismatchHint(for: word, coveredInput: coveredInput, fuzzyMask: fuzzyMask) else { return nil }
        // Rime's word completion offers longer words (北京大学星 for beijingdaxue) whose typed
        // part is correct; only the untyped tail lacks syllables. Fuzzy prefixes still get hinted.
        return isCompletion(Array(coveredInput.utf8), chars: Array(word), fuzzyMask: 0) ? nil : hint
    }

    /// Toneless full-pinyin syllables for `word`, one per Han character, taken from the entry itself rather
    /// than from keystrokes. Dictionary phrases are matched longest-first (重排模型 → 重排 chóng pái + 模型);
    /// the database omits phrases equal to their per-character composition, so the rest compose each
    /// character's most common reading. `typedCode` (letters the user spelled) only settles polyphonic
    /// characters outside known phrases, and only when the whole code is a valid reading of the word.
    func standardSyllables(for word: String, typedCode: String? = nil) -> [String]? {
        let chars = Array(word.filter { $0 != "·" })
        guard !chars.isEmpty, chars.allSatisfy({ $0.unicodeScalars.allSatisfy(\.properties.isIdeographic) }),
              openIfNeeded() else { return nil }
        let perChar = chars.map { charReadings(for: $0) }
        guard perChar.allSatisfy({ !$0.isEmpty }) else { return nil }
        var result = perChar.map { $0[0].codes[0] }
        var inPhrase = Array(repeating: false, count: chars.count)
        var start = 0
        while start < chars.count {
            var end = min(chars.count, start + Self.maxWordLength)
            while end >= start + 2 {
                if let best = wordReadings(for: String(chars[start..<end])).first(where: { $0.codes.count == end - start }) {
                    result.replaceSubrange(start..<end, with: best.codes)
                    for index in start..<end { inPhrase[index] = true }
                    break
                }
                end -= 1
            }
            start = end >= start + 2 ? end : start + 1
        }
        guard let typedCode, let typed = Self.align(Array(typedCode.utf8), readings: perChar) else { return result }
        // Outside phrases any valid reading the user typed stands. Inside, it stands only when some dictionary
        // phrase around that character lists it: 卡住了 typed `ka zhu le` keeps kǎ (卡住 has kǎ zhù), while
        // 重做 typed `zhong zuo` becomes chóng zuò.
        for index in chars.indices where typed[index] != result[index] {
            guard inPhrase[index] else {
                result[index] = typed[index]
                continue
            }
            // A phrase needs at least two characters. The final character
            // cannot itself start one when checking a competing reading.
            outer: for lower in max(0, index - Self.maxWordLength + 1)...min(index, chars.count - 2) {
                for upper in max(lower + 2, index + 1)...min(chars.count, lower + Self.maxWordLength) where upper > index {
                    let span = Array(typed[lower..<upper])
                    if wordReadings(for: String(chars[lower..<upper])).contains(where: { $0.codes == span }) {
                        result[index] = typed[index]
                        break outer
                    }
                }
            }
        }
        return result
    }

    /// Full-pinyin code for a personal entry: Han runs use `standardSyllables`, ASCII letter runs are
    /// lowercased (iPhone手机 → iphoneshouji). Nil when the entry holds anything else (digits, punctuation).
    func standardCode(for word: String, typedCode: String? = nil) -> String? {
        if let syllables = standardSyllables(for: word, typedCode: typedCode) { return syllables.joined() }
        var code = "", han = ""
        for ch in word {
            if ch == "·" || ch.unicodeScalars.allSatisfy(\.properties.isIdeographic) {
                han.append(ch)
                continue
            }
            guard ch.isASCII, ch.isLetter else { return nil }
            if !han.isEmpty {
                guard let syllables = standardSyllables(for: han) else { return nil }
                code += syllables.joined()
                han = ""
            }
            code += ch.lowercased()
        }
        if !han.isEmpty {
            guard let syllables = standardSyllables(for: han) else { return nil }
            code += syllables.joined()
        }
        return code.isEmpty || code == word.lowercased() ? nil : code
    }

    /// Splits `input` into one reading per character, or nil when no split uses only valid readings.
    private static func align(_ input: [UInt8], readings: [[Reading]]) -> [String]? {
        guard let aligned = NativeHints.run(.align, input, count: readings.count, group: { readings[$0] },
                                            result: { n, ids in
            (0..<n).map { readings[$0][Int(ids[$0])].codes[0] }
        }), !aligned.isEmpty else { return nil }
        return aligned
    }

    /// The tone-marked reading of `word` that best fits `coveredInput`, whether or not the input matches it.
    /// Used when the keystrokes were already corrected upstream (a shuangpin key-order slip).
    func standardReading(for word: String, coveredInput: String, fuzzyMask: Int) -> String? {
        let chars = Array(word)
        guard !chars.isEmpty, chars.count <= Self.maxWordLength,
              word.unicodeScalars.allSatisfy(\.properties.isIdeographic), openIfNeeded() else { return nil }
        if chars.count == 1 { return bestReading(from: charReadings(for: chars[0]), for: coveredInput, fuzzyMask: fuzzyMask)?.toned }
        let direct = wordReadings(for: word)
        if !direct.isEmpty { return bestReading(from: direct, for: coveredInput, fuzzyMask: fuzzyMask)?.toned }
        let segments = segmentReadings(for: chars)
        return segments.isEmpty ? nil : bestComposedToned(from: segments, for: coveredInput, fuzzyMask: fuzzyMask)
    }

    private func mismatchHint(for word: String, coveredInput: String, fuzzyMask: Int) -> String? {
        guard !coveredInput.isEmpty,
              coveredInput.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }

        let chars = Array(word)
        guard !chars.isEmpty, chars.count <= Self.maxWordLength,
              coveredInput.count >= chars.count,
              word.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { return nil }

        guard openIfNeeded() else { return nil }

        // Skip packing the most common single-character hits. Only an exact
        // match can bypass alternate spellings and nasal fuzzy-prefix rules.
        if chars.count == 1 {
            let readings = charReadings(for: chars[0])
            guard !readings.isEmpty else { return nil }
            let first = readings[0]
            if first.codes.count == 1, first.codes[0] == coveredInput { return nil }
            if matches(Array(coveredInput.utf8), readings: readings, chars: chars, fuzzyMask: fuzzyMask) { return nil }
            return bestReading(from: readings, for: coveredInput, fuzzyMask: fuzzyMask)?.toned
        }

        let inputBytes = Array(coveredInput.utf8)

        // 1. Curated mispronunciations (cuoyin) take priority over generic character fallback,
        // because individual characters (e.g. 角 jiǎo in 角色 jué sè) have valid standalone readings.
        if chars.count >= 2 {
            let cuoyinEntries = cuoyinHints(for: word)
            if !cuoyinEntries.isEmpty {
                let standardReadings = wordReadings(for: word)
                if !standardReadings.isEmpty {
                    if matches(inputBytes, readings: standardReadings, chars: chars, fuzzyMask: fuzzyMask) {
                        return nil
                    }
                    return bestReading(from: standardReadings, for: coveredInput, fuzzyMask: fuzzyMask)?.toned
                        ?? cuoyinEntries[0].toned
                }
                if cuoyinEntries.contains(where: { !$0.correctCodes.isEmpty && matches(inputBytes, reading: $0.correctCodes, chars: chars, fuzzyMask: fuzzyMask) }) {
                    return nil
                }
                for entry in cuoyinEntries {
                    if matches(inputBytes, reading: entry.wrongCodes, chars: chars, fuzzyMask: fuzzyMask) {
                        return entry.toned
                    }
                }
                return cuoyinEntries[0].toned
            }
        }

        // 2. Exact multi-character dictionary entry (all polyphonic, tone-sandhi, multi-reading,
        // and cuoyin-referenced phrases are stored explicitly in word_readings).
        let directReadings = wordReadings(for: word)
        if !directReadings.isEmpty {
            if matches(inputBytes, readings: directReadings, chars: chars, fuzzyMask: fuzzyMask) {
                return nil
            }
            return bestReading(from: directReadings, for: coveredInput, fuzzyMask: fuzzyMask)?.toned
        }

        // 3. Phrases omitted by lossless char_top compression or dynamically composed by Rime:
        // segment greedily by longest stored phrase, falling back to single-character readings.
        let segments = segmentReadings(for: chars)
        guard !segments.isEmpty else { return nil }
        if composedMatch(inputBytes, chars: chars, segments: segments, fuzzyMask: fuzzyMask) {
            return nil
        }
        return bestComposedToned(from: segments, for: coveredInput, fuzzyMask: fuzzyMask)
    }

    /// The readings database omits phrases equal to their per-character composition, so the
    /// longest stored sub-phrase (为什 wéi shí inside 为什么) must not hide the per-character reading.
    private func composedMatch(_ input: [UInt8], chars: [Character], segments: [Segment], fuzzyMask: Int) -> Bool {
        if matchesSegments(input, segments: segments, chars: chars, fuzzyMask: fuzzyMask) { return true }
        guard segments.contains(where: { $0.charLength > 1 }) else { return false }
        var singles = [Segment]()
        for char in chars {
            let readings = charReadings(for: char)
            guard !readings.isEmpty else { return false }
            singles.append(Segment(charLength: 1, readings: readings))
        }
        return matchesSegments(input, segments: singles, chars: chars, fuzzyMask: fuzzyMask)
    }

    /// Whether the whole input is a valid spelling of a proper prefix of `chars`.
    private func isCompletion(_ input: [UInt8], chars: [Character], fuzzyMask: Int) -> Bool {
        guard chars.count >= 2 else { return false }
        for length in stride(from: min(chars.count - 1, input.count), through: 1, by: -1) {
            let prefix = Array(chars.prefix(length))
            if length == 1 {
                if matches(input, readings: charReadings(for: prefix[0]), chars: prefix, fuzzyMask: fuzzyMask) {
                    return true
                }
                continue
            }
            if matches(input, readings: wordReadings(for: String(prefix)), chars: prefix, fuzzyMask: fuzzyMask) {
                return true
            }
            let segments = segmentReadings(for: prefix)
            if !segments.isEmpty, composedMatch(input, chars: prefix, segments: segments, fuzzyMask: fuzzyMask) { return true }
        }
        return false
    }

    // MARK: - Database Access

    private func openIfNeeded() -> Bool {
        if opened { return db != nil }
        opened = true
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            db = nil
            return false
        }
        // Older bundles and individual learning queries use this read-only table.
        sqlite3_exec(db, "PRAGMA mmap_size=16777216", nil, nil, nil)
        _ = sqlite3_prepare_v2(db, "SELECT code, toned, weight FROM char_readings WHERE ch = ? ORDER BY weight DESC", -1, &charStmt, nil)
        _ = sqlite3_prepare_v2(db, "SELECT code, toned, weight FROM word_readings WHERE term = ? ORDER BY weight DESC", -1, &wordStmt, nil)
        _ = sqlite3_prepare_v2(db, "SELECT wrong_code, toned FROM cuoyin_hints WHERE term = ?", -1, &cuoyinStmt, nil)
        if charStmt == nil || wordStmt == nil || cuoyinStmt == nil {
            sqlite3_finalize(charStmt); charStmt = nil
            sqlite3_finalize(wordStmt); wordStmt = nil
            sqlite3_finalize(cuoyinStmt); cuoyinStmt = nil
            sqlite3_close(db)
            self.db = nil
            return false
        }
        return true
    }

    private func charReadings(for ch: Character) -> [Reading] {
        if let cached = charCache[ch] { return cached }
        guard let stmt = charStmt else { return [] }
        var result = [Reading]()
        String(ch).withCString { cstr in
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            if sqlite3_bind_text(stmt, 1, cstr, -1, nil) == SQLITE_OK {
                #if AIME_HINTS_AUDIT
                Self.queries.withLock { $0 += 1 }
                #endif
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let codePtr = sqlite3_column_text(stmt, 0),
                          let tonedPtr = sqlite3_column_text(stmt, 1) else { continue }
                    let code = String(cString: codePtr)
                    let toned = String(cString: tonedPtr)
                    let weight = Int(sqlite3_column_int64(stmt, 2))
                    result.append(Reading(codes: [code], toned: toned, weight: weight))
                }
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        if charCache.count >= Self.maxCacheEntries { charCache.removeAll(keepingCapacity: true) }
        charCache[ch] = result
        return result
    }

    private func wordReadings(for word: String) -> [Reading] {
        if let cached = wordCache[word] { return cached }
        guard let stmt = wordStmt else { return [] }
        var result = [Reading]()
        word.withCString { cstr in
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            if sqlite3_bind_text(stmt, 1, cstr, -1, nil) == SQLITE_OK {
                #if AIME_HINTS_AUDIT
                Self.queries.withLock { $0 += 1 }
                #endif
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let codePtr = sqlite3_column_text(stmt, 0),
                          let tonedPtr = sqlite3_column_text(stmt, 1) else { continue }
                    let codes = String(cString: codePtr).split(separator: " ").map(String.init)
                    let toned = String(cString: tonedPtr)
                    let weight = Int(sqlite3_column_int64(stmt, 2))
                    result.append(Reading(codes: codes, toned: toned, weight: weight))
                }
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        if wordCache.count >= Self.maxCacheEntries { wordCache.removeAll(keepingCapacity: true) }
        wordCache[word] = result
        return result
    }

    private func cuoyinHints(for word: String) -> [CuoyinEntry] {
        if let cached = cuoyinCache[word] { return cached }
        guard let stmt = cuoyinStmt else { return [] }
        var result = [CuoyinEntry]()
        word.withCString { cstr in
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            if sqlite3_bind_text(stmt, 1, cstr, -1, nil) == SQLITE_OK {
                #if AIME_HINTS_AUDIT
                Self.queries.withLock { $0 += 1 }
                #endif
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let wrongPtr = sqlite3_column_text(stmt, 0),
                          let tonedPtr = sqlite3_column_text(stmt, 1) else { continue }
                    let wrongCodes = String(cString: wrongPtr).split(separator: " ").map(String.init)
                    let toned = String(cString: tonedPtr)
                    let correctCodes = Self.stripTones(toned).split(separator: " ").map(String.init)
                    result.append(CuoyinEntry(wrongCodes: wrongCodes, correctCodes: correctCodes, toned: toned))
                }
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        if cuoyinCache.count >= Self.maxCacheEntries { cuoyinCache.removeAll(keepingCapacity: true) }
        cuoyinCache[word] = result
        return result
    }

    // MARK: - Segmentation & Matching

    private struct Segment {
        let charLength: Int
        let readings: [Reading]
    }

    private func segmentReadings(for chars: [Character]) -> [Segment] {
        var segments = [Segment]()
        var i = 0
        let count = chars.count
        while i < count {
            var matched: Segment?
            let maxSpan = min(count - i, count - 1)
            if maxSpan >= 2 {
                for span in stride(from: maxSpan, through: 2, by: -1) {
                    let sub = String(chars[i..<(i + span)])
                    let found = wordReadings(for: sub)
                    if !found.isEmpty {
                        matched = Segment(charLength: span, readings: found)
                        break
                    }
                }
            }
            if let matched {
                segments.append(matched)
                i += matched.charLength
            } else {
                let single = charReadings(for: chars[i])
                guard !single.isEmpty else { return [] }
                segments.append(Segment(charLength: 1, readings: single))
                i += 1
            }
        }
        return segments
    }

    /// Offer the whole dictionary entry in one call, preserving reading order.
    private func matches(_ input: [UInt8], readings: [Reading], chars: [Character], fuzzyMask: Int) -> Bool {
        guard !readings.isEmpty, input.count >= chars.count, input.count <= 6 * chars.count else { return false }
        return NativeHints.run(.match, input, mask: fuzzyMask, chars: chars, count: 1,
                               group: { _ in readings }, result: { status, _ in status == 1 }) ?? false
    }

    private func matches(_ input: [UInt8], reading: [String], chars: [Character], fuzzyMask: Int) -> Bool {
        matches(input, readings: [Reading(codes: reading, toned: "", weight: 0)], chars: chars, fuzzyMask: fuzzyMask)
    }

    private func matchesSegments(_ input: [UInt8], segments: [Segment], chars: [Character], fuzzyMask: Int) -> Bool {
        guard input.count >= chars.count, input.count <= 6 * chars.count else { return false }
        return NativeHints.run(.match, input, mask: fuzzyMask, chars: chars, count: segments.count,
                               group: { segments[$0].readings }, result: { status, _ in status == 1 }) ?? false
    }

    private func bestReading(from readings: [Reading], for coveredInput: String, fuzzyMask: Int) -> Reading? {
        guard readings.count > 1 else { return readings.first }
        return NativeHints.run(.best, Array(coveredInput.utf8), mask: fuzzyMask, count: 1,
                               group: { _ in readings }, result: { _, ids in readings[Int(ids[0])] })
    }

    private func bestComposedToned(from segments: [Segment], for coveredInput: String, fuzzyMask: Int) -> String? {
        NativeHints.run(.compose, Array(coveredInput.utf8), mask: fuzzyMask, count: segments.count,
                        group: { segments[$0].readings }, result: { n, ids in
            var text = ""
            for i in 0..<n {
                if !text.isEmpty { text += " " }
                text += segments[i].readings[Int(ids[i])].toned
            }
            return text
        })
    }

    private static func stripTones(_ text: String) -> String {
        // Work on scalars: in "lǜ" the diaeresis sits between u and the tone mark, so a
        // grapheme-level "u\u{0308}" search would never match and ü would become u.
        var result = ""
        var previousWasU = false
        for scalar in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar == "\u{0308}", previousWasU {
                result.unicodeScalars.removeLast()
                result.unicodeScalars.append("v")
                previousWasU = false
            } else if scalar.properties.canonicalCombiningClass == .notReordered {
                result.unicodeScalars.append(scalar)
                previousWasU = scalar == "u"
            }
        }
        return result
    }
}

#if AIME_HINTS_BENCH
extension PinyinCorrectionHints {
    // In-memory fixtures, excluding SQLite and construction from timed work.
    static func benchmarkWork() -> [(String, (Int) -> Int)] {
        let hints = PinyinCorrectionHints(databaseURL: URL(fileURLWithPath: "/dev/null"))
        func reading(_ code: String, _ toned: String, _ weight: Int) -> Reading {
            Reading(codes: code.split(separator: " ").map(String.init), toned: toned, weight: weight)
        }
        let chars = Array("重庆银行")
        let perChar = [[reading("zhong", "zhòng", 10), reading("chong", "chóng", 5)],
                       [reading("qing", "qìng", 9)], [reading("yin", "yín", 8)],
                       [reading("xing", "xíng", 8), reading("hang", "háng", 6)]]
        let parts = perChar.map { Segment(charLength: 1, readings: $0) }
        let phrases = [reading("chong qing yin hang", "chóng qìng yín háng", 8),
                       reading("zhong qing yin hang", "zhòng qìng yín háng", 5),
                       reading("chong qing yin xing", "chóng qìng yín xíng", 4)]
        let inputs = ["chongqingyinhang", "zhongqingyinxing", "chongqingyinhna", "chqyh",
                      "congqingyinhan", "zhqyx", "chongqingyinxin", "chongqingyinhagn"]
        let bytes = inputs.map { Array($0.utf8) }
        let masks = [0, 0, 0, 0, 2047, 7, 256, 0]
        return [
            ("align", { i in
                Self.align(bytes[i % bytes.count], readings: perChar)?.last?.utf8.count ?? -1
            }),
            ("match", { i in
                let j = i % inputs.count
                return hints.matchesSegments(bytes[j], segments: parts, chars: chars, fuzzyMask: masks[j]) ? 1 : 0
            }),
            ("best", { i in
                let j = i % inputs.count
                return hints.bestReading(from: phrases, for: inputs[j], fuzzyMask: masks[j])?.weight ?? -1
            }),
            ("compose", { i in
                let j = i % inputs.count
                return hints.bestComposedToned(from: parts, for: inputs[j], fuzzyMask: masks[j])?.utf8.count ?? -1
            })
        ]
    }
}
#endif
