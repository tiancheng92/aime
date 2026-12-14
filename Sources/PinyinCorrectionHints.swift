import Foundation
import SQLite3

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

    deinit {
        sqlite3_finalize(charStmt)
        sqlite3_finalize(wordStmt)
        sqlite3_finalize(cuoyinStmt)
        sqlite3_close(db)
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
            outer: for lower in max(0, index - Self.maxWordLength + 1)...index {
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
        var chosen = [String]()
        func search(_ position: Int, _ index: Int) -> Bool {
            if index == readings.count { return position == input.count }
            for reading in readings[index] {
                let code = reading.codes[0].utf8
                guard input[position...].starts(with: code) else { continue }
                chosen.append(reading.codes[0])
                if search(position + code.count, index + 1) { return true }
                chosen.removeLast()
            }
            return false
        }
        return search(0, 0) ? chosen : nil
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

        // A single character has exactly one possible split. Compare the
        // original spelling directly without a byte array or a DFS table.
        if chars.count == 1 {
            let readings = charReadings(for: chars[0])
            guard !readings.isEmpty else { return nil }
            if coveredInput.utf8.count <= 6, readings.contains(where: {
                $0.codes.count == 1 && Self.syllableMatches(piece: coveredInput, target: $0.codes[0],
                                                             char: chars[0], isLast: true, fuzzyMask: fuzzyMask)
            }) { return nil }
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
                    if standardReadings.contains(where: { matches(inputBytes, reading: $0.codes, chars: chars, fuzzyMask: fuzzyMask) }) {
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
            if directReadings.contains(where: { matches(inputBytes, reading: $0.codes, chars: chars, fuzzyMask: fuzzyMask) }) {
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
        for (index, char) in chars.enumerated() {
            let readings = charReadings(for: char)
            guard !readings.isEmpty else { return false }
            singles.append(Segment(charStart: index, charLength: 1, readings: readings))
        }
        return matchesSegments(input, segments: singles, chars: chars, fuzzyMask: fuzzyMask)
    }

    /// Whether the whole input is a valid spelling of a proper prefix of `chars`.
    private func isCompletion(_ input: [UInt8], chars: [Character], fuzzyMask: Int) -> Bool {
        guard chars.count >= 2 else { return false }
        for length in stride(from: min(chars.count - 1, input.count), through: 1, by: -1) {
            let prefix = Array(chars.prefix(length))
            if length == 1 {
                if charReadings(for: prefix[0]).contains(where: { matches(input, reading: $0.codes, chars: prefix, fuzzyMask: fuzzyMask) }) {
                    return true
                }
                continue
            }
            if wordReadings(for: String(prefix)).contains(where: { matches(input, reading: $0.codes, chars: prefix, fuzzyMask: fuzzyMask) }) {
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
        let charStart: Int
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
                        matched = Segment(charStart: i, charLength: span, readings: found)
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
                segments.append(Segment(charStart: i, charLength: 1, readings: single))
                i += 1
            }
        }
        return segments
    }

    /// Checks whether `input` can be partitioned into slices matching every syllable in `reading`.
    private func matches(_ input: [UInt8], reading: [String], chars: [Character], fuzzyMask: Int) -> Bool {
        let k = reading.count
        guard k == chars.count, input.count >= k, input.count <= 6 * k else { return false }
        let n = input.count
        var visited = [Bool](repeating: false, count: (n + 1) * (k + 1))

        func dfs(_ pos: Int, _ idx: Int) -> Bool {
            if idx == k { return pos == n }
            let remainingChars = n - pos
            let remainingSyls = k - idx
            if remainingChars < remainingSyls || remainingChars > remainingSyls * 6 { return false }
            let key = pos * (k + 1) + idx
            if visited[key] { return false }
            visited[key] = true

            let target = reading[idx]
            let isLast = idx == k - 1
            // Each later syllable consumes at most six keys. The last must consume all remaining keys.
            let minLen = max(1, remainingChars - (remainingSyls - 1) * 6)
            let maxLen = min(6, remainingChars - (remainingSyls - 1))
            for len in minLen...maxLen {
                let piece = String(decoding: input[pos..<(pos + len)], as: UTF8.self)
                if Self.syllableMatches(piece: piece, target: target, char: chars[idx], isLast: isLast, fuzzyMask: fuzzyMask) {
                    if dfs(pos + len, idx + 1) { return true }
                }
            }
            return false
        }

        return dfs(0, 0)
    }

    /// Checks whether ANY combination of segment readings matches `input`.
    private func matchesSegments(_ input: [UInt8], segments: [Segment], chars: [Character], fuzzyMask: Int) -> Bool {
        let totalChars = chars.count
        let n = input.count
        guard n >= totalChars, n <= 6 * totalChars else { return false }
        let segCount = segments.count
        var visited = [Bool](repeating: false, count: (n + 1) * (segCount + 1))

        func dfsSegment(_ pos: Int, _ segIdx: Int) -> Bool {
            if segIdx == segCount { return pos == n }
            let seg = segments[segIdx]
            let remainingChars = totalChars - seg.charStart
            let remainingInput = n - pos
            if remainingInput < remainingChars || remainingInput > remainingChars * 6 { return false }
            let key = pos * (segCount + 1) + segIdx
            if visited[key] { return false }
            visited[key] = true

            let isLastSegment = segIdx == segCount - 1
            let afterChars = remainingChars - seg.charLength

            for reading in seg.readings {
                // Match each syllable within this segment.
                func dfsWithin(_ curPos: Int, _ sylIdx: Int) -> Bool {
                    if sylIdx == reading.codes.count {
                        return dfsSegment(curPos, segIdx + 1)
                    }
                    let leftSyls = reading.codes.count - sylIdx
                    let minNeededAfter = afterChars + (leftSyls - 1)
                    let minEnd = max(curPos + 1, n - minNeededAfter * 6)
                    let maxEnd = min(n - minNeededAfter, curPos + 6)
                    guard minEnd <= maxEnd else { return false }
                    let target = reading.codes[sylIdx]
                    let isLast = isLastSegment && (sylIdx == reading.codes.count - 1)
                    let ch = chars[seg.charStart + sylIdx]
                    for end in minEnd...maxEnd {
                        let piece = String(decoding: input[curPos..<end], as: UTF8.self)
                        if Self.syllableMatches(piece: piece, target: target, char: ch, isLast: isLast, fuzzyMask: fuzzyMask) {
                            if dfsWithin(end, sylIdx + 1) { return true }
                        }
                    }
                    return false
                }
                if dfsWithin(pos, 0) { return true }
            }
            return false
        }

        return dfsSegment(0, 0)
    }

    /// Determines whether typed syllable `piece` is a valid standard spelling, 简拼,
    /// u/v equivalent, or non-fuzzy mid-typing prefix of `target`.
    private static func syllableMatches(piece: String, target: String, char: Character, isLast: Bool, fuzzyMask: Int) -> Bool {
        // 1. Exact match.
        if piece == target { return true }

        // 2. Standard u/v equivalences and common `嗯` -> `en` input.
        let alternate = standardAlternate(for: target)
        if piece == alternate { return true }
        if char == "嗯", target == "eng", piece == "en" { return true }

        // 3. Valid 简拼 (1-letter initial or 2-letter zh/ch/sh initial).
        if piece.count == 1, target.first == piece.first { return true }
        if piece.count == 2, (piece == "zh" || piece == "ch" || piece == "sh"), target.hasPrefix(piece) {
            return true
        }

        // 4. Mid-typing trailing prefix on the final syllable only.
        // Do NOT excuse nasal-fuzzy prefixes like `min` for `ming` when `in/ing` fuzzy is active.
        if isLast, piece.count < target.count {
            let isPrefix = target.hasPrefix(piece) || (alternate?.hasPrefix(piece) ?? false)
            if isPrefix {
                if fuzzyMask != 0,
                   PinyinLexicon.fuzzyCanonical(piece, mask: fuzzyMask) == PinyinLexicon.fuzzyCanonical(target, mask: fuzzyMask) {
                    return false
                }
                return true
            }
        }
        return false
    }

    private static func standardAlternate(for target: String) -> String? {
        if target == "nve" { return "nue" }
        if target == "lve" { return "lue" }
        if let first = target.utf8.first, (first == 106 || first == 113 || first == 120 || first == 121),
           target.utf8.dropFirst().first == 117 { // j,q,x,y + u
            var swapped = Array(target.utf8)
            swapped[1] = 118 // v
            return String(decoding: swapped, as: UTF8.self)
        }
        return nil
    }

    // MARK: - Best Reading Selection

    private func bestReading(from readings: [Reading], for coveredInput: String, fuzzyMask: Int) -> Reading? {
        guard let first = readings.first else { return nil }
        if readings.count == 1 { return first }
        let inputCanonical = fuzzyMask != 0 ? PinyinLexicon.fuzzyCanonical(coveredInput, mask: fuzzyMask) : ""
        let inputBytes = Array(coveredInput.utf8)
        var best = first
        var bestFuzzy = false
        var bestDistance = Int.max
        for reading in readings {
            let joined = reading.codes.joined()
            let fuzzyMatch = fuzzyMask != 0 && PinyinLexicon.fuzzyCanonical(joined, mask: fuzzyMask) == inputCanonical
            let dist = Self.damerauLevenshtein(inputBytes, Array(joined.utf8))
            if fuzzyMatch != bestFuzzy {
                if fuzzyMatch {
                    best = reading; bestFuzzy = true; bestDistance = dist
                }
            } else if dist < bestDistance || (dist == bestDistance && reading.weight > best.weight) {
                best = reading; bestFuzzy = fuzzyMatch; bestDistance = dist
            }
        }
        return best
    }

    private func bestComposedToned(from segments: [Segment], for coveredInput: String, fuzzyMask: Int) -> String? {
        // Combine up to top 3 readings per segment, capped at 16 combinations for O(1) latency.
        var combos = [Reading(codes: [], toned: "", weight: 0)]
        for seg in segments {
            let choices = Array(seg.readings.prefix(3))
            guard !choices.isEmpty else { return nil }
            if combos.count * choices.count > 16 {
                // Fall back to highest-weight choice for remaining segments.
                let top = choices[0]
                combos = combos.map {
                    Reading(codes: $0.codes + top.codes,
                            toned: $0.toned.isEmpty ? top.toned : $0.toned + " " + top.toned,
                            weight: $0.weight + top.weight)
                }
            } else {
                var next = [Reading]()
                next.reserveCapacity(combos.count * choices.count)
                for base in combos {
                    for choice in choices {
                        next.append(Reading(
                            codes: base.codes + choice.codes,
                            toned: base.toned.isEmpty ? choice.toned : base.toned + " " + choice.toned,
                            weight: base.weight + choice.weight
                        ))
                    }
                }
                combos = next
            }
        }
        return bestReading(from: combos, for: coveredInput, fuzzyMask: fuzzyMask)?.toned
    }

    private static func damerauLevenshtein(_ a: [UInt8], _ b: [UInt8]) -> Int {
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        // A transposition looks back two rows. Reuse those rows rather than storing the full matrix.
        var older = [Int](repeating: 0, count: n + 1)
        var previous = Array(0...n)
        var current = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            current[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var best = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    best = min(best, older[j - 2] + 1)
                }
                current[j] = best
            }
            swap(&older, &previous)
            swap(&previous, &current)
        }
        return previous[n]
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
