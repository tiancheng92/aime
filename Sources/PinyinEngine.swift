import AppKit
import CRime
import CryptoKit
import os

private extension PinyinDictionary {
    var schema: String {
        switch self {
        case .wanxiang: return "ai_pinyin_wanxiang"
        }
    }
    var fingerprintFile: String {
        switch self {
        case .wanxiang: return "fuzzy-version-wanxiang"
        }
    }
}

private extension PinyinCandidateSettings {
    /// The compiled Rime schema for this dictionary and keyboard scheme (before fuzzy rules).
    var baseSchema: String { scheme.shuangpinSchema ?? dictionary.schema }
}

/// One instance per input session. All calls run on the input method's main thread.
final class PinyinEngine {
    private enum Candidate {
        case rime(RimeSessionId, Int)
        case imported(PinyinWord)
        case literal, emoji, radical, expansion
        case segment(String)
    }
    private let api = rime_get_api().pointee
    private var session: RimeSessionId = 0
    private var fuzzySession: RimeSessionId = 0
    private var englishSession: RimeSessionId = 0
    private var radicalSession: RimeSessionId = 0
    private var navigationSession: RimeSessionId = 0
    private var navigationSchema = ""
    let lexicon: PinyinLexicon?
    private let correctionHints: PinyinCorrectionHints?
    private var displayed = [Candidate]()
    private(set) var candidateAnnotations = [String?]()
    private var activeDictionary: PinyinDictionary?
    private var activeBaseSchema = ""
    private var activeSchema = ""
    private(set) var maxLocalCandidateLength = 0
    private(set) var candidateSettings = PinyinCandidateSettings()
    var currentSettings: PinyinCandidateSettings? { try? lexicon?.candidateSettings() }

    /// Toneless syllables of a run of Chinese characters, phrase-aware when the readings database is available.
    func readingSyllables(of text: String) -> [String]? {
        correctionHints?.standardSyllables(for: text) ?? AITextCandidate.syllables(of: text)
    }
    var settingsDatabaseURL: URL? { lexicon?.databaseURL }
    var candidateFuzzyGroups: [String] { candidateSettings.fuzzyGroups }
    /// The keyboard scheme in effect, read fresh so key handling follows the settings window at once.
    var scheme: PinyinScheme { currentSettings?.scheme ?? candidateSettings.scheme }
    /// Decoder for the scheme of the current candidate pass; nil in full pinyin.
    private var decoder: ShuangpinDecoder? { ShuangpinDecoder.shared(candidateSettings.scheme, resources: Self.resourceRoot) }

    /// Full-pinyin code for personal and professional word lookups: the input without separators, or in
    /// shuangpin its decoded reading. Empty while a shuangpin syllable is half typed or the keys are invalid.
    private func lookupCode(for input: String) -> String {
        guard candidateSettings.scheme.isShuangpin else { return input.lowercased().replacingOccurrences(of: "'", with: "") }
        guard let decoded = decoder?.decode(input), decoded.isComplete else { return "" }
        return decoded.pinyin
    }

    /// Full-pinyin spelling of raw keystrokes for consumers that only read full pinyin (the AI model,
    /// the reranker, personal words). Full-pinyin input is returned unchanged.
    func fullPinyin(for input: String) -> String {
        guard scheme.isShuangpin else { return input }
        return ShuangpinDecoder.shared(scheme, resources: Self.resourceRoot)?.pinyin(for: input) ?? input
    }

    /// Called once after a host commit. The personal code comes from the entry's own reading, not from the
    /// keystrokes: half-typed (`nih`), abbreviated, key-order-slipped or shuangpin input all store the same
    /// full-pinyin code, so a word learned in one keyboard scheme is typed the same way in every other.
    func recordConfirmedWord(spelling: String, text: String) {
        guard text.count >= 2,
              text.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
              text.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || $0 == "·" || $0 == "-"
              }) else { return }

        // What the user spelled, as full pinyin. Only used to settle polyphonic characters and for mixed words.
        var typed = spelling
        if scheme.isShuangpin {
            let decoded = ShuangpinDecoder.shared(scheme, resources: Self.resourceRoot)?.decode(spelling)
            typed = decoded?.isComplete == true ? decoded!.pinyin : ""
        }
        let typedCode = typed.lowercased().replacingOccurrences(of: "'", with: "")
        let typedIsPinyin = !typedCode.isEmpty && typedCode.utf8.allSatisfy({ (97...122).contains($0) })

        let fuzzyMask = currentSettings?.fuzzyMask ?? candidateSettings.fuzzyMask
        var alternateCodes = [String]()
        let code: String
        let pureHan = text.unicodeScalars.allSatisfy { $0.properties.isIdeographic || $0 == "·" }
        if pureHan {
            let hanCount = text.unicodeScalars.filter(\.properties.isIdeographic).count
            guard hanCount >= 2 else { return }
            let typedSyllables = typedIsPinyin
                ? Self.segmentCompleteSyllables(typedCode, expectedCount: hanCount, fuzzyMap: [:], mask: 0) : nil
            // Without the readings database, fall back to a complete typed spelling.
            guard let syllables = correctionHints?.standardSyllables(for: text, typedCode: typedIsPinyin ? typedCode : nil)
                    ?? typedSyllables else { return }
            code = syllables.joined()
            if fuzzyMask != 0 {
                alternateCodes = Self.fuzzyAlternateCodes(for: syllables, fuzzyMap: Self.fuzzySyllableMap(mask: fuzzyMask),
                                                          mask: fuzzyMask, limit: 64)
            }
        } else {
            // Mixed words such as iPhone手机: Han runs from readings, Latin runs as written.
            if let standard = correctionHints?.standardCode(for: text) {
                code = standard
            } else {
                guard typedIsPinyin else { return }
                code = typedCode
            }
        }
        try? lexicon?.recordNewWord(PinyinWord(text: text, code: code), alternateCodes: alternateCodes)
    }

    private static let fuzzySyllableMaps = OSAllocatedUnfairLock<[Int: [String: [String]]]>(initialState: [:])

    private static func fuzzySyllableMap(mask: Int) -> [String: [String]] {
        if let cached = fuzzySyllableMaps.withLock({ $0[mask] }) { return cached }
        var map = [String: [String]]()
        let syls = Self.syllables
        for syl in syls {
            let text = String(syl)
            let canonical = PinyinLexicon.fuzzyCanonical(text, mask: mask)
            map[canonical, default: []].append(text)
        }
        if !syls.isEmpty {
            let frozen = map
            fuzzySyllableMaps.withLock { $0[mask] = frozen }
        }
        return map
    }

    /// Splits `code` into exactly `expectedCount` complete pinyin syllables (standard or fuzzy-valid).
    /// Rejects abbreviated/incomplete inputs such as `shur` ("输入") or `dangq` ("当前").
    private static func segmentCompleteSyllables(_ code: String, expectedCount: Int,
                                                 fuzzyMap: [String: [String]], mask: Int) -> [String]? {
        guard !Self.syllables.isEmpty, expectedCount >= 2, expectedCount <= 32 else { return nil }
        let chars = Array(code)
        let n = chars.count
        var failed = Set<Int>()

        func isValidSyllable(_ sub: String) -> Bool {
            if Self.syllables.contains(Substring(sub)) { return true }
            guard mask != 0, sub.count >= 2, sub.contains(where: { "aeiouv".contains($0) }) else { return false }
            let canonical = PinyinLexicon.fuzzyCanonical(sub, mask: mask)
            return fuzzyMap[canonical] != nil
        }

        func dfs(_ pos: Int, _ remaining: Int) -> [String]? {
            if remaining == 0 { return pos == n ? [] : nil }
            let left = n - pos
            if left < remaining || left > remaining * 6 { return nil }
            let key = pos * 1024 + remaining
            if failed.contains(key) { return nil }
            let maxLen = min(6, left - (remaining - 1))
            for len in stride(from: maxLen, through: 1, by: -1) {
                let piece = String(chars[pos..<(pos + len)])
                guard isValidSyllable(piece) else { continue }
                if let tail = dfs(pos + len, remaining - 1) {
                    return [piece] + tail
                }
            }
            failed.insert(key)
            return nil
        }

        return dfs(0, expectedCount)
    }

    private static func fuzzyAlternateCodes(for syllables: [String], fuzzyMap: [String: [String]],
                                            mask: Int, limit: Int) -> [String] {
        var combinations = [""]
        for syl in syllables {
            let canonical = PinyinLexicon.fuzzyCanonical(syl, mask: mask)
            let variants = fuzzyMap[canonical] ?? [syl]
            var next = [String]()
            next.reserveCapacity(min(limit, combinations.count * variants.count))
            for prefix in combinations {
                for variant in variants {
                    next.append(prefix + variant)
                    if next.count >= limit { break }
                }
                if next.count >= limit { break }
            }
            combinations = next
        }
        return combinations
    }

    // librime is process-wide; lock-protected shared state keeps static caches data-race free.
    private struct ProcessState: Sendable {
        var initialized = false
        var syllables = Set<Substring>()
        var missingLetter = Set<String>()
        var emojiFile: URL?
        var resourceRoot: URL?
        var fuzzyRoot: URL?
        var resourceVersions = [PinyinDictionary: String]()
        var compiledSchemas = [PinyinCandidateSettings: String]()
        var retryAfter = [PinyinCandidateSettings: TimeInterval]()
    }
    private static let processState = OSAllocatedUnfairLock<ProcessState>(initialState: ProcessState())
    private static var initialized: Bool {
        get { processState.withLock { $0.initialized } }
        set { processState.withLock { $0.initialized = newValue } }
    }
    private static var syllables: Set<Substring> {
        get { processState.withLock { $0.syllables } }
        set { processState.withLock { $0.syllables = newValue } }
    }
    private static var missingLetter: Set<String> {
        get { processState.withLock { $0.missingLetter } }
        set { processState.withLock { $0.missingLetter = newValue } }
    }
    private static var emojiFile: URL? {
        get { processState.withLock { $0.emojiFile } }
        set { processState.withLock { $0.emojiFile = newValue } }
    }
    private static var resourceRoot: URL? {
        get { processState.withLock { $0.resourceRoot } }
        set { processState.withLock { $0.resourceRoot = newValue } }
    }
    private struct RerankerState: Sendable {
        var resources: URL?
        var instance: NeuralReranker?
    }
    private static let rerankerState = OSAllocatedUnfairLock<RerankerState>(initialState: RerankerState())
    private static let rerankerQueue = DispatchQueue(label: "io.github.tiancheng92.aime.reranker-init", qos: .userInitiated)

    private static func neuralReranker() -> NeuralReranker? {
        let (existing, res) = rerankerState.withLock { ($0.instance, $0.resources) }
        if let existing { return existing }
        guard let res, let loaded = NeuralReranker.shared(resources: res) else { return nil }
        return rerankerState.withLock { state in
            if let already = state.instance { return already }
            state.instance = loaded
            return loaded
        }
    }
    private static let emojiByWord: [String: [String]] = {
        guard let emojiFile, let data = try? String(contentsOf: emojiFile, encoding: .utf8) else { return [:] }
        var words: [String: [String]] = [:]
        for line in data.split(separator: "\n") {
            // OpenCC rows contain the lookup word, followed by the original word and its emoji alternatives.
            let fields = line.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2 else { continue }
            words[String(fields[0])] = fields[1].split(separator: " ").dropFirst().map(String.init)
        }
        return words
    }()

    convenience init() {
        let settings = PinyinLexicon.settingsURL
        self.init(resources: Bundle.main.resourceURL?.appendingPathComponent("Rime"),
                  userDirectory: settings.deletingLastPathComponent().appendingPathComponent("Rime"), databaseURL: settings)
    }

    init(resources: URL?, userDirectory: URL, databaseURL: URL? = nil) {
        lexicon = try? PinyinLexicon(url: databaseURL ?? userDirectory.appendingPathComponent("settings.sqlite3"),
                                     domainDatabaseURL: resources?.appendingPathComponent("domain-lexicons.sqlite3"))
        correctionHints = resources.map { PinyinCorrectionHints(databaseURL: $0.appendingPathComponent("pinyin-readings.sqlite3")) }
        Self.initialize(resources: resources, userDirectory: userDirectory)
        guard Self.initialized else { return }
        candidateSettings = currentSettings ?? PinyinCandidateSettings()
        if candidateSettings.fuzzyMask != 0 { _ = Self.fuzzySchema(candidateSettings) }
        session = api.create_session()
        selectDictionary(candidateSettings)
    }

    private func selectDictionary(_ settings: PinyinCandidateSettings) {
        let schema = settings.baseSchema
        guard activeDictionary != settings.dictionary || activeBaseSchema != schema, session != 0 else { return }
        api.clear_composition(session)
        if api.select_schema(session, schema) != 0 {
            activeDictionary = settings.dictionary
            activeBaseSchema = schema
        } else {
            activeDictionary = nil
            activeBaseSchema = ""
        }
        guard activeDictionary == .wanxiang, englishSession == 0 else { return }
        let english = api.create_session()
        guard english != 0 else { return }
        if api.select_schema(english, "melt_eng") != 0 {
            englishSession = english
        } else {
            _ = api.destroy_session(english)
        }
    }

    private static func initialize(resources: URL?, userDirectory: URL) {
        guard !initialized else { return }
        guard let resources else { return }
        let built = resources.appendingPathComponent("build")
        guard FileManager.default.fileExists(atPath: built.appendingPathComponent("ai_pinyin_wanxiang.table.bin").path) else { return }
        if let data = try? String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8) {
            Self.syllables = Set(data.split(separator: "\n"))
            // Only admit omissions with a unique dictionary spelling, such as gon → gong.
            // Shorter fragments and ambiguous repairs provide weak evidence of a language boundary.
            var origins = [String: Set<Substring>]()
            for syllable in Self.syllables where syllable.count >= 4 {
                for i in syllable.indices {
                    let shortened = String(syllable[..<i]) + syllable[syllable.index(after: i)...]
                    origins[shortened, default: []].insert(syllable)
                }
            }
            Self.missingLetter = Set(origins.compactMap { $0.value.count == 1 ? $0.key : nil })
        }
        let staging = userDirectory.appendingPathComponent("build")
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            NSLog("AIME: 无法打开本机拼音词频目录。")
            return
        }
        ai_rime_initialize(resources.path, userDirectory.path, built.path, staging.path)
        emojiFile = resources.appendingPathComponent("opencc/emoji.txt")
        resourceRoot = resources
        fuzzyRoot = userDirectory
        for dictionary in PinyinDictionary.allCases {
            resourceVersions[dictionary] = try? String(contentsOf: resources.appendingPathComponent(dictionary.fingerprintFile),
                                                      encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        rerankerState.withLock { $0.resources = resources }
        rerankerQueue.async {
            _ = Self.neuralReranker()
        }
        initialized = true
    }

    deinit {
        if session != 0 { _ = api.destroy_session(session) }
        if fuzzySession != 0 { _ = api.destroy_session(fuzzySession) }
        if englishSession != 0 { _ = api.destroy_session(englishSession) }
        if radicalSession != 0 { _ = api.destroy_session(radicalSession) }
        if navigationSession != 0 { _ = api.destroy_session(navigationSession) }
    }

    func syllableCaret(in input: String, from caret: Int, movingLeft: Bool) -> Int {
        let end = input.count
        guard (0...end).contains(caret) else { return min(end, max(0, caret)) }
        guard movingLeft ? caret > 0 : caret < end else { return caret }
        var run = input[...]
        if input.contains(where: { $0.isUppercase }) {
            if Self.isEnglishWord(run) { return movingLeft ? 0 : end }
            let inside = input.index(input.startIndex, offsetBy: movingLeft ? caret - 1 : caret)
            while !run.isEmpty {
                let latin = run.first!.isUppercase
                var boundary = latin ? Self.latinEnd(in: run, shuangpin: decoder) : run.firstIndex(where: { $0.isUppercase }) ?? run.endIndex
                // Keep a mixed-case name such as OpenAI together.
                while latin && boundary < run.endIndex && run[boundary].isUppercase {
                    boundary = Self.latinEnd(in: run[boundary...], shuangpin: decoder)
                }
                if inside < boundary {
                    if latin { return input.distance(from: input.startIndex, to: movingLeft ? run.startIndex : boundary) }
                    run = run[..<boundary]
                    break
                }
                run = run[boundary...]
            }
        }

        let start = input.distance(from: input.startIndex, to: run.startIndex)
        let fallback = movingLeft ? caret - 1 : caret + 1
        guard session != 0 else { return fallback }
        // Navigation recomposes the input. Keep candidate indices in their original live sessions.
        if navigationSession == 0 { navigationSession = api.create_session() }
        guard navigationSession != 0 else { return fallback }
        let schema = Self.fuzzySchema(candidateSettings) ?? candidateSettings.baseSchema
        if schema != navigationSchema {
            guard api.select_schema(navigationSession, schema) != 0 else { return fallback }
            navigationSchema = schema
        }
        api.clear_composition(navigationSession)
        guard api.set_input(navigationSession, String(run)) != 0 else { return fallback }
        api.set_caret_pos(navigationSession, caret - start)
        _ = api.simulate_key_sequence(navigationSession, movingLeft ? "{Control+Left}" : "{Control+Right}")
        let offset = api.get_caret_pos(navigationSession)
        guard (0...run.count).contains(offset) else { return fallback }
        let position = start + offset
        return (movingLeft ? position < caret : position > caret) ? position : fallback
    }

    func candidates(for input: String, limit: Int, context: String = "") -> [String] {
        candidateAnnotations.removeAll(keepingCapacity: true)
        candidateSettings = currentSettings ?? candidateSettings
        selectDictionary(candidateSettings)
        guard limit > 0, !input.isEmpty else {
            displayed.removeAll(keepingCapacity: true)
            maxLocalCandidateLength = 0
            return []
        }

        // In shuangpin v/u are the zh/sh initials and rq/sj/xq are ordinary codes, so the full-pinyin
        // shortcuts (v calculator, u radical lookup, date words) switch off.
        let fullPinyinShortcuts = !candidateSettings.scheme.isShuangpin

        // V-mode: Chinese numerals, RMB financial uppercase & math calculator.
        if fullPinyinShortcuts, InputExpansions.isVModeInput(input) {
            let items = Array(InputExpansions.vModeCandidates(for: input).prefix(limit))
            displayed = Array(repeating: .expansion, count: items.count)
            candidateAnnotations = items.map(\.annotation)
            maxLocalCandidateLength = 0
            return items.map(\.text)
        }

        // U-mode: Rime radical_pinyin decomposition lookup with Mandarin pinyin annotations.
        if fullPinyinShortcuts, let radical = radicalCandidates(for: input, limit: limit) {
            return radical
        }

        var words = textCandidates(for: input, limit: limit)
        var annotations = Array<String?>(repeating: nil, count: words.count)

        applyNeuralRerank(input: input, context: context, words: &words, annotations: &annotations)
        applyCorrectionHints(input: input, words: words, annotations: &annotations)

        // Date / time / weekday quick expansions (rq/date, sj/time, xq/week).
        if fullPinyinShortcuts, let expansion = InputExpansions.dateTimeCandidates(for: input) {
            var mergedWords = [String]()
            var mergedActions = [Candidate]()
            var mergedAnnotations = [String?]()
            var seen = Set<String>()
            func appendItem(_ word: String, _ action: Candidate, _ annotation: String?) {
                guard mergedWords.count < limit, seen.insert(word).inserted else { return }
                mergedWords.append(word)
                mergedActions.append(action)
                mergedAnnotations.append(annotation)
            }
            if expansion.pinFirst {
                for item in expansion.items { appendItem(item.text, .expansion, item.annotation) }
                for (i, word) in words.enumerated() { appendItem(word, displayed[i], annotations[i]) }
            } else {
                if let first = words.first {
                    appendItem(first, displayed[0], annotations[0])
                }
                for item in expansion.items { appendItem(item.text, .expansion, item.annotation) }
                for i in words.indices.dropFirst() { appendItem(words[i], displayed[i], annotations[i]) }
            }
            words = mergedWords
            displayed = mergedActions
            annotations = mergedAnnotations
        }

        guard candidateSettings.emojiEnabled, Self.initialized, limit > 1, !words.isEmpty else {
            candidateAnnotations = annotations
            return words
        }

        var result = [String](), actions = [Candidate](), finalAnnotations = [String?]()
        var seen = Set(words)
        for (index, word) in words.enumerated() {
            guard result.count < limit else { break }
            result.append(word)
            actions.append(displayed[index])
            finalAnnotations.append(annotations[index])
            guard result.count < limit, let alternatives = Self.emojiByWord[word], remainder(after: index) == "" else { continue }
            for emoji in alternatives where result.count < limit && seen.insert(emoji).inserted {
                result.append(emoji)
                actions.append(.emoji)
                finalAnnotations.append(nil)
            }
        }
        if let raw = words.firstIndex(of: input), !result.contains(input) {
            result[result.count - 1] = input
            actions[actions.count - 1] = displayed[raw]
            finalAnnotations[finalAnnotations.count - 1] = annotations[raw]
        }
        displayed = actions
        candidateAnnotations = finalAnnotations
        return result
    }

    private func radicalCandidates(for input: String, limit: Int) -> [String]? {
        guard Self.initialized, limit > 0, input.hasPrefix("u"), input.count >= 2 else { return nil }
        let tail = input.dropFirst()
        guard tail.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 }) else { return nil }
        let query = tail.replacingOccurrences(of: "'", with: "")
        guard !query.isEmpty else { return nil }
        if radicalSession == 0 {
            let created = api.create_session()
            guard created != 0 else { return nil }
            if api.select_schema(created, "radical_pinyin") != 0 {
                radicalSession = created
            } else {
                _ = api.destroy_session(created)
                return nil
            }
        }
        api.clear_composition(radicalSession)
        guard api.set_input(radicalSession, query) != 0 else { return nil }
        var iterator = RimeCandidateListIterator()
        guard api.candidate_list_begin(radicalSession, &iterator) != 0 else { return nil }
        defer { api.candidate_list_end(&iterator) }

        var words = [String]()
        var actions = [Candidate]()
        var annotations = [String?]()
        var seen = Set<String>()
        while words.count < limit, api.candidate_list_next(&iterator) != 0 {
            guard let text = iterator.candidate.text else { break }
            let word = String(cString: text)
            // Skip echo_translator's raw ASCII fallback so English words like "user" fall through cleanly.
            guard word != query, word.unicodeScalars.contains(where: { !$0.isASCII }) else { continue }
            if seen.insert(word).inserted {
                words.append(word)
                actions.append(.radical)
                annotations.append(InputExpansions.pinyinReading(for: word))
            }
        }
        guard !words.isEmpty else { return nil }
        displayed = actions
        candidateAnnotations = annotations
        maxLocalCandidateLength = 0
        return words
    }

    func isEmoji(at index: Int) -> Bool {
        guard displayed.indices.contains(index) else { return false }
        if case .emoji = displayed[index] { return true }
        return false
    }

    func isNonLearning(at index: Int) -> Bool {
        guard displayed.indices.contains(index) else { return false }
        switch displayed[index] {
        case .emoji, .radical, .expansion: return true
        default: return false
        }
    }

    private func applyNeuralRerank(input: String, context: String, words: inout [String], annotations: inout [String?]) {
        guard candidateSettings.neuralRerankEnabled, Self.initialized,
              !input.contains(where: \.isUppercase),
              let reranker = Self.neuralReranker() else { return }

        // Zhiyi reads full pinyin; shuangpin keystrokes are decoded first.
        let spelling = candidateSettings.scheme.isShuangpin ? (decoder?.pinyin(for: input) ?? "") : input
        guard !spelling.isEmpty else { return }
        let trimmedContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasContext = !trimmedContext.isEmpty
        // Without preceding context, Wanxiang + Rime userdb already hold exact word frequency and user adaptation;
        // only intervene on longer phrases/sentences where a strong margin exists.
        if !hasContext && spelling.count < 10 { return }

        // Only rerank Rime candidates that cover the ENTIRE input (never mix prefixes, personal/domain words, or literals).
        // When fuzzyNaturalRank is off, never let fuzzy-only candidates leapfrog exact-pinyin candidates. With fuzzy
        // groups on, the list after the first entry comes from fuzzySession, so a word there counts as exact when
        // the exact session offers the same word covering the whole input; otherwise only one candidate would be
        // eligible and rerank never ran.
        let allowFuzzyPromote = candidateSettings.fuzzyNaturalRank || candidateSettings.fuzzyMask == 0
        var exactIndex: [String: Int]?
        func isExactReading(_ word: String) -> Bool {
            if exactIndex == nil { exactIndex = exactCandidateIndices(limit: 128) }
            guard let index = exactIndex?[word] else { return false }
            return preview(session: session, index: index)?.suffix == ""
        }
        var eligibleIndices = [Int]()
        var eligibleWords = [String]()
        eligibleIndices.reserveCapacity(NeuralReranker.maxCandidates)
        eligibleWords.reserveCapacity(NeuralReranker.maxCandidates)
        for index in words.indices {
            guard eligibleIndices.count < NeuralReranker.maxCandidates else { break }
            guard case .rime(let sid, _) = displayed[index],
                  (allowFuzzyPromote || sid == session || isExactReading(words[index])),
                  remainder(after: index) == "",
                  words[index].unicodeScalars.contains(where: \.properties.isIdeographic) else { continue }
            eligibleIndices.append(index)
            eligibleWords.append(words[index])
        }
        guard eligibleIndices.count >= 2,
              let logits = reranker.score(context: hasContext ? context : "", spelling: spelling,
                                          syllables: Self.syllables, candidates: eligibleWords),
              logits.count == eligibleIndices.count else { return }

        let combined: [Float]
        if hasContext {
            // Gentle Wanxiang rank prior preserves Wanxiang's order on near-ties while letting
            // clear contextual disambiguation (typical logit margin +2..+9) promote cleanly.
            combined = logits.enumerated().map { $0.element - 0.35 * Float($0.offset) }
        } else {
            guard let best = logits.max(), best - logits[0] >= 1.5 else { return }
            combined = logits.enumerated().map { $0.element - 0.45 * Float($0.offset) }
        }

        let sortedOrder = eligibleIndices.indices.sorted { a, b in
            if combined[a] != combined[b] { return combined[a] > combined[b] }
            return a < b
        }
        guard sortedOrder != Array(eligibleIndices.indices) else { return }

        let originalWords = eligibleIndices.map { words[$0] }
        let originalDisplayed = eligibleIndices.map { displayed[$0] }
        let originalAnnotations = eligibleIndices.map { annotations[$0] }
        for (slot, source) in sortedOrder.enumerated() {
            let dest = eligibleIndices[slot]
            words[dest] = originalWords[source]
            displayed[dest] = originalDisplayed[source]
            annotations[dest] = originalAnnotations[source]
        }
    }

    /// The first index of each word among the exact-pinyin session's first `limit` candidates (any coverage).
    private func exactCandidateIndices(limit: Int) -> [String: Int] {
        var result = [String: Int]()
        var iterator = RimeCandidateListIterator()
        guard session != 0, api.candidate_list_begin(session, &iterator) != 0 else { return result }
        defer { api.candidate_list_end(&iterator) }
        var seen = 0
        while seen < limit, api.candidate_list_next(&iterator) != 0 {
            guard let text = iterator.candidate.text else { break }
            seen += 1
            let word = String(cString: text)
            if result[word] == nil { result[word] = Int(iterator.index) }
        }
        return result
    }

    private func applyCorrectionHints(input: String, words: [String], annotations: inout [String?]) {
        let scheme = candidateSettings.scheme
        let shuangpin = scheme.isShuangpin ? decoder : nil
        guard candidateSettings.pinyinCorrectionHintEnabled,
              let hints = correctionHints,
              !words.isEmpty, !scheme.isShuangpin || shuangpin != nil,
              input.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 || (scheme.usesSemicolon && $0 == 59) }) else { return }

        guard !input.replacingOccurrences(of: "'", with: "").isEmpty else { return }
        let fuzzyMask = candidateSettings.fuzzyMask

        for index in words.indices {
            guard annotations[index] == nil else { continue }
            let word = words[index]
            guard !word.isEmpty, word.count <= 8,
                  word.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { continue }

            // The keystrokes this candidate converts; separators are kept so shuangpin pairs stay aligned.
            let coveredRaw: String
            switch displayed[index] {
            case .literal, .emoji, .radical, .expansion:
                continue
            case .imported:
                coveredRaw = input
            case .segment(let rest):
                if rest.isEmpty {
                    coveredRaw = input
                } else if input.hasSuffix(rest), input.count > rest.count {
                    coveredRaw = String(input.dropLast(rest.count))
                } else {
                    continue
                }
            case .rime:
                guard let rest = remainder(after: index) else { continue }
                if rest.isEmpty {
                    coveredRaw = input
                } else if input.hasSuffix(rest), input.count > rest.count {
                    coveredRaw = String(input.dropLast(rest.count))
                } else {
                    continue
                }
            }
            guard let shuangpin else {
                annotations[index] = hints.annotation(for: word, coveredInput: coveredRaw.replacingOccurrences(of: "'", with: ""),
                                                      fuzzyMask: fuzzyMask)
                continue
            }
            // Shuangpin is judged on its full-pinyin reading. A pending zero-initial key has no reading yet.
            guard let decoded = shuangpin.decode(coveredRaw), !decoded.pinyin.isEmpty,
                  decoded.syllables.last.map({ !$0.partial || !$0.pinyin.isEmpty }) ?? false else { continue }
            if decoded.hasSwap, decoded.isComplete {
                annotations[index] = hints.standardReading(for: word, coveredInput: decoded.pinyin, fuzzyMask: fuzzyMask)
            } else {
                annotations[index] = hints.annotation(for: word, coveredInput: decoded.pinyin, fuzzyMask: fuzzyMask)
            }
        }
    }

    private func textCandidates(for input: String, limit: Int) -> [String] {
        let local = localCandidates(for: input, limit: limit)
        guard activeDictionary == .wanxiang, englishSession != 0, limit > 0, !input.isEmpty,
              input.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || $0 == 39 }) else { return local }

        // The upstream prism generates uppercase aliases for short acronyms and lowercase aliases from four letters.
        let lower = input.lowercased()
        let lookup = input.utf8.count <= 3 ? input.uppercased() : lower
        api.clear_composition(englishSession)
        guard api.set_input(englishSession, lookup) != 0 else { return local }
        var iterator = RimeCandidateListIterator()
        guard api.candidate_list_begin(englishSession, &iterator) != 0 else { return local }
        defer { api.candidate_list_end(&iterator) }

        // Preserve imported words, professional matches and the normal space-bar selection.
        let pinned = displayed.prefix {
            if case .rime = $0 { return false }
            return true
        }.count
        let oneSyllable = candidateSettings.scheme.isShuangpin ? input.utf8.count <= 2
            : input.utf8.count <= 2 || Self.syllables.contains(lower[...])
        let chineseSlots = oneSyllable ? candidateSettings.pageSize : 1
        let split = min(local.count, max(pinned, chineseSlots))
        var words = Array(local.prefix(split)), actions = Array(displayed.prefix(split))
        var seen = Set(words)
        let englishEnd = min(limit, split + 9)
        while words.count < englishEnd, api.candidate_list_next(&iterator) != 0 {
            let index = Int(iterator.index)
            guard let text = iterator.candidate.text else { continue }
            let word = String(cString: text)
            guard !seen.contains(word), preview(session: englishSession, index: index)?.suffix == "" else { continue }
            seen.insert(word)
            words.append(word)
            actions.append(.rime(englishSession, index))
        }
        guard words.count > split else { return local }
        for (word, action) in zip(local.dropFirst(split), displayed.dropFirst(split)) {
            guard words.count < limit else { break }
            if seen.insert(word).inserted {
                words.append(word)
                actions.append(action)
            }
        }
        if limit > 1, !seen.contains(input), let raw = local.firstIndex(of: input) {
            words[words.count - 1] = input
            actions[actions.count - 1] = displayed[raw]
        }
        displayed = actions
        // English prefix completions must not trigger a Chinese AI request merely because they are long.
        maxLocalCandidateLength = 0
        for (word, action) in zip(words, actions) where word != input {
            if case .rime(let source, _) = action, source == englishSession { continue }
            maxLocalCandidateLength = max(maxLocalCandidateLength, word.count)
        }
        return words
    }

    private func localCandidates(for input: String, limit: Int) -> [String] {
        let domains = candidateSettings.domains
        // Mixed professional-term matching aligns full-pinyin readings with keystrokes; not in shuangpin.
        let matches = candidateSettings.scheme.isShuangpin ? []
            : (try? lexicon?.mixedMatches(in: input, enabled: domains, syllables: Self.syllables)) ?? []
        let mixed = mixedCandidates(for: input, matches: matches, limit: limit)
        // Restore the full composition last. Rime candidate actions refer to its live session.
        let base = baseCandidates(for: input, limit: limit)
        let baseActions = displayed
        guard limit > 0 else { return [] }
        let termCode = candidateSettings.scheme.isShuangpin ? lookupCode(for: input) : input
        let terms = termCode.isEmpty ? [] : (try? lexicon?.domainWords(for: termCode, enabled: domains, limit: limit)) ?? []
        let code = input.lowercased().replacingOccurrences(of: "'", with: "")
        let explicitImports = input.contains(where: { $0.isUppercase })
            ? (try? lexicon?.words(for: code, limit: limit)) ?? [] : []
        let importedEnglish = zip(base, baseActions).contains { word, action in
            if case .imported = action { return word.utf8.contains { (65...90).contains($0) || (97...122).contains($0) } }
            return false
        }
        guard !terms.isEmpty || !mixed.isEmpty || !explicitImports.isEmpty || importedEnglish else { return base }

        var words = [String](), actions = [Candidate](), seen = Set<String>()
        func append(_ word: String, _ action: Candidate) {
            if words.count < limit, seen.insert(word).inserted {
                words.append(word)
                actions.append(action)
            }
        }
        for word in explicitImports { append(word, .imported(PinyinWord(text: word, code: code))) }
        var firstSystem = 0
        while firstSystem < baseActions.count, case .imported = baseActions[firstSystem] {
            append(base[firstSystem], baseActions[firstSystem])
            firstSystem += 1
        }
        if base.indices.contains(firstSystem), mixed.isEmpty {
            let first = base[firstSystem]
            let shortChinese = first.count <= 3 && first.unicodeScalars.allSatisfy { $0.properties.isIdeographic }
            if ((shortChinese || terms.contains(first)) && remainder(after: firstSystem) == "")
                || (first == input && maxLocalCandidateLength == 0) {
                append(first, baseActions[firstSystem])
            }
        }
        for (word, rest) in mixed { append(word, .segment(rest)) }
        for word in terms { append(word, .literal) }
        for (word, action) in zip(base, baseActions) { append(word, action) }
        if (!mixed.isEmpty || !explicitImports.isEmpty || importedEnglish) && !seen.contains(input) && limit > 1 {
            if words.count == limit { words.removeLast(); actions.removeLast() }
            append(input, .literal)
        }
        displayed = actions
        maxLocalCandidateLength = words.lazy.filter { $0 != input }.map(\.count).max() ?? 0
        return words
    }

    private func mixedCandidates(for input: String, matches: [PinyinMixedMatch], limit: Int) -> [(String, String)] {
        guard !matches.isEmpty, limit > 0 else { return [] }
        var prefix = "", cursor = input.startIndex
        var partials = [(String, String)]()
        func suffix(from index: String.Index) -> String { String(input[index...].drop(while: { $0 == "'" })) }
        for match in matches {
            let gap = String(input[cursor..<match.range.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: "'")))
            if !gap.isEmpty {
                guard let word = baseCandidates(for: gap, limit: 1).first, remainder(after: 0) == "",
                      word != gap || Self.isEnglishWord(gap[...]) else { break }
                prefix += word
                partials.append((prefix, suffix(from: match.range.lowerBound)))
            }
            prefix += match.text
            cursor = match.range.upperBound
            partials.append((prefix, suffix(from: cursor)))
        }
        guard cursor > input.startIndex else { return [] }
        let tail = suffix(from: cursor)
        if tail.isEmpty { return Array(partials.reversed()) }
        let endings = baseCandidates(for: tail, limit: min(9, limit))
        var finished = [(String, String)]()
        for (i, word) in endings.enumerated() where word != tail {
            if let rest = remainder(after: i), tail.hasSuffix(rest) {
                finished.append((prefix + word, rest))
            }
        }
        // Keep the term itself selectable on the first page when more pinyin follows.
        return Array(finished.prefix(1)) + partials.reversed() + finished.dropFirst()
    }

    private func baseCandidates(for input: String, limit: Int) -> [String] {
        guard limit > 0, input.contains(where: { $0.isUppercase }) else {
            return plainCandidates(for: input, limit: limit)
        }
        // Preserve standalone English words, including mixed-case names such as iPhone.
        if Self.isEnglishWord(input[...]) {
            displayed = [.literal]
            maxLocalCandidateLength = 0
            return [input]
        }
        var rest = input[...]
        var prefix = ""
        var hasConversion = false
        var tail = ""
        while !rest.isEmpty {
            if rest.first!.isUppercase {
                let end = Self.latinEnd(in: rest, shuangpin: decoder)
                prefix += rest[..<end]
                rest = rest[end...]
            } else {
                let end = rest.firstIndex(where: { $0.isUppercase }) ?? rest.endIndex
                let pinyin = String(rest[..<end])
                if end == rest.endIndex { tail = pinyin; break }
                let words = plainCandidates(for: pinyin, limit: 1)
                if let word = words.first, word != pinyin, remainder(after: 0) == "" {
                    hasConversion = true
                    prefix += word
                } else { prefix += pinyin }
                rest = rest[end...]
            }
        }
        let words = plainCandidates(for: tail, limit: limit)
        var combined = [String]()
        var actions = [Candidate]()
        var longest = 0
        if !hasConversion && !tail.isEmpty && (words.first == tail || remainder(after: 0) != "") {
            combined.append(input)
            actions.append(.literal)
        }
        if tail.isEmpty && hasConversion {
            combined.append(prefix)
            actions.append(.literal)
            longest = prefix.count
        }
        for (word, action) in zip(words, displayed) where hasConversion || word != tail {
            // Leave room for the original spelling when a boundary is ambiguous.
            guard combined.count < max(1, limit - 1) else { break }
            let value = prefix + word
            combined.append(value)
            actions.append(action)
            longest = max(longest, value.count)
        }
        if combined.count < limit && !combined.contains(input) {
            combined.append(input)
            actions.append(.literal)
        }
        displayed = actions
        maxLocalCandidateLength = longest
        return combined
    }

    private static func latinEnd(in text: Substring, shuangpin: ShuangpinDecoder? = nil) -> String.Index {
        let capitals = text.prefix(while: { $0.isUppercase })
        let lower = text[capitals.endIndex...].prefix(while: { !$0.isUppercase })
        let word = text[..<lower.endIndex]
        guard !lower.isEmpty, !isEnglishWord(word) else { return word.endIndex }

        // Prefer full syllables, then accept one unambiguous omitted letter within the entire tail.
        // Rime gets the original keystrokes so its partial selections retain exact source offsets.
        // In shuangpin a syllable is a two-key code and the "omission" is a lone trailing key.
        var omissions = [lower.endIndex: 0]
        for start in lower.indices.reversed() {
            if lower[start] == "'" {
                omissions[start] = omissions[lower.index(after: start)]
                continue
            }
            for last in lower[start...].prefix(shuangpin == nil ? 6 : 2).indices {
                let end = lower.index(after: last)
                guard let rest = omissions[end] else { continue }
                let fragment = lower[start..<end]
                let complete = shuangpin.map { $0.isCode(fragment) } ?? syllables.contains(fragment)
                if complete {
                    omissions[start] = min(omissions[start] ?? 1, rest)
                    if rest == 0 { break }
                } else if rest == 0, shuangpin == nil ? missingLetter.contains(String(fragment))
                            : fragment.count == 1 && end == lower.endIndex {
                    omissions[start] = 1
                }
            }
        }
        if capitals.count > 1, omissions[capitals.endIndex] != nil { return capitals.endIndex }
        for count in 0...1 {
            for boundary in lower.indices.reversed() where omissions[boundary] == count && boundary > text.index(after: text.startIndex) {
                if isEnglishWord(text[..<boundary]) { return boundary }
            }
        }
        // An acronym has a visible case boundary even while its following pinyin is incomplete.
        return capitals.count > 1 ? capitals.endIndex : word.endIndex
    }

    private static let englishWordCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])

    private static func isEnglishWord(_ text: Substring) -> Bool {
        let key = String(text)
        if let cached = englishWordCache.withLock({ $0[key] }) { return cached }
        let valid = NSSpellChecker.shared.checkSpelling(of: key, startingAt: 0, language: "en_US", wrap: false,
                                                        inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        englishWordCache.withLock { cache in
            if cache.count >= 1024 { cache.removeAll(keepingCapacity: true) }
            cache[key] = valid
        }
        return valid
    }

    private func plainCandidates(for input: String, limit: Int) -> [String] {
        displayed.removeAll(keepingCapacity: true)
        maxLocalCandidateLength = 0
        if session != 0 { api.clear_composition(session) }
        guard !input.isEmpty, limit > 0 else { return [] }
        let shuangpin = decoder
        let code = shuangpin == nil ? input.replacingOccurrences(of: "'", with: "") : lookupCode(for: input)
        let personalMatches = code.isEmpty ? []
            : (try? lexicon?.matchingPersonalWords(for: code, fuzzyMask: candidateSettings.fuzzyMask, limit: limit)) ?? []
        let exactPersonal = personalMatches.filter { $0.code == code }
        let fuzzyPersonal = personalMatches.filter { $0.code != code }
        var words = exactPersonal.map(\.text)
        displayed = exactPersonal.map { .imported($0) }
        var seen = Set(words)
        maxLocalCandidateLength = words.map(\.count).max() ?? 0
        // Also surface multi-character personal phrases as prefix segments in longer sentences.
        if words.count < limit, code.count >= 5,
           let prefixes = try? lexicon?.personalPrefixMatches(for: code, fuzzyMask: candidateSettings.fuzzyMask, limit: 3),
           !prefixes.isEmpty {
            for (word, pinyinRest) in prefixes {
                guard words.count < limit else { break }
                // Rime continues from keystrokes, so a shuangpin rest maps back to the keys at a syllable boundary.
                guard let rest = shuangpin.map({ $0.rawSuffix(of: input, pinyinSuffix: pinyinRest) }) ?? pinyinRest,
                      !rest.isEmpty else { continue }
                guard activeDictionary == candidateSettings.dictionary, api.set_input(session, rest) != 0,
                      let tail = preview(session: session, index: 0), tail.word != rest else { continue }
                if tail.suffix.isEmpty {
                    let combined = word.text + tail.word
                    if seen.insert(combined).inserted {
                        words.append(combined)
                        displayed.append(.segment(""))
                        maxLocalCandidateLength = max(maxLocalCandidateLength, combined.count)
                    }
                }
                guard words.count < limit else { break }
                if seen.insert(word.text).inserted {
                    words.append(word.text)
                    displayed.append(.segment(rest))
                    maxLocalCandidateLength = max(maxLocalCandidateLength, word.text.count)
                }
            }
            if session != 0 { api.clear_composition(session) }
        }
        guard words.count < limit, activeDictionary == candidateSettings.dictionary else { return words }
        guard api.set_input(session, input) != 0 else {
            for word in fuzzyPersonal where words.count < limit && seen.insert(word.text).inserted {
                words.append(word.text)
                displayed.append(.imported(word))
                maxLocalCandidateLength = max(maxLocalCandidateLength, word.text.count)
            }
            return words
        }
        var selectedSession = session
        let first = preview(session: session, index: 0)
        if candidateSettings.fuzzyMask != 0, let schema = Self.fuzzySchema(candidateSettings) {
            if fuzzySession == 0 { fuzzySession = api.create_session() }
            if fuzzySession != 0 {
                if schema != activeSchema, api.select_schema(fuzzySession, schema) != 0 { activeSchema = schema }
                api.clear_composition(fuzzySession)
                if schema == activeSchema, api.set_input(fuzzySession, input) != 0 {
                    // Keep the best complete exact match ahead of more frequent fuzzy matches
                    // unless the user enables natural frequency ranking for fuzzy pinyin.
                    if !candidateSettings.fuzzyNaturalRank,
                       let first, first.suffix.isEmpty, first.word != input, words.count < limit,
                       seen.insert(first.word).inserted {
                        words.append(first.word)
                        displayed.append(.rime(session, 0))
                        maxLocalCandidateLength = max(maxLocalCandidateLength, first.word.count)
                    }
                    selectedSession = fuzzySession
                }
            }
        }
        for word in fuzzyPersonal where words.count < limit && seen.insert(word.text).inserted {
            words.append(word.text)
            displayed.append(.imported(word))
            maxLocalCandidateLength = max(maxLocalCandidateLength, word.text.count)
        }
        if words.isEmpty, input.count > 1, first?.suffix.isEmpty != true,
           input.utf8.allSatisfy({ (97...122).contains($0) }) {
            // A real English word keeps its literal spelling. An otherwise unrecognized input
            // such as "fuiguo" can have a complete fuzzy reading ("回国" with f/h enabled).
            if selectedSession != session, let fuzzy = preview(session: selectedSession, index: 0),
               fuzzy.suffix.isEmpty, fuzzy.word != input, !Self.isEnglishWord(input[...]) {
                words.append(fuzzy.word)
                displayed.append(.rime(selectedSession, 0))
                seen.insert(fuzzy.word)
                maxLocalCandidateLength = fuzzy.word.count
            }
            if words.count < limit {
                words.append(input)
                displayed.append(.literal)
                seen.insert(input)
            }
        }
        var iterator = RimeCandidateListIterator()
        guard api.candidate_list_begin(selectedSession, &iterator) != 0 else { return words }
        defer { api.candidate_list_end(&iterator) }
        while words.count < limit, api.candidate_list_next(&iterator) != 0 {
            guard let text = iterator.candidate.text else { break }
            let word = String(cString: text)
            if seen.insert(word).inserted {
                displayed.append(.rime(selectedSession, Int(iterator.index)))
                words.append(word)
                maxLocalCandidateLength = max(maxLocalCandidateLength, word.count)
            }
        }
        return words
    }

    /// Returns unconverted pinyin. Nil means the candidate is stale and must not be committed.
    func remainder(after index: Int) -> String? {
        guard displayed.indices.contains(index) else { return nil }
        if case .segment(let rest) = displayed[index] { return rest }
        guard case .rime(let source, let rimeIndex) = displayed[index] else { return "" }
        return preview(session: source, index: rimeIndex)?.suffix
    }

    private func preview(session: RimeSessionId, index: Int) -> (word: String, suffix: String)? {
        // librime returns false when the requested candidate is already highlighted.
        _ = api.highlight_candidate(session, index)
        var preview = ai_rime_preview()
        guard api.get_candidate_preview(session, &preview) != 0 else { return nil }
        defer { _ = api.free_candidate_preview(&preview) }
        guard let selected = preview.selected_text else { return nil }
        let remaining = preview.text_after_selection.map { String(cString: $0) } ?? ""
        return (String(cString: selected), String(remaining.drop(while: { $0 == "'" })))
    }

    func select(_ index: Int) -> String? {
        guard let rest = remainder(after: index) else { return nil }
        switch displayed[index] {
        case .imported(let word):
            try? lexicon?.learn(word)
        case .literal, .segment, .emoji, .radical, .expansion: break
        case .rime(let source, let rimeIndex):
            guard api.select_candidate(source, rimeIndex) != 0 else { return nil }
            var commit = ai_rime_commit()
            if api.get_commit(source, &commit) != 0 { _ = api.free_commit(&commit) }
        }
        displayed.removeAll(keepingCapacity: true)
        return rest
    }

    static func punctuation(for key: String, preceding: String?) -> String? {
        if key == "\"" || key == "'" {
            let (opening, closing): (Character, Character) = key == "\"" ? ("“", "”") : ("‘", "’")
            let lastQuote = preceding?.last(where: { $0 == opening || $0 == closing })
            return String(lastQuote == opening ? closing : opening)
        }
        return [",": "，", ".": "。", "?": "？", "!": "！", ":": "：", ";": "；", "\\": "、",
                "(": "（", ")": "）", "[": "【", "]": "】", "<": "《", ">": "》"][key]
    }
}

extension PinyinEngine {
    private static var fuzzyRoot: URL? {
        get { processState.withLock { $0.fuzzyRoot } }
        set { processState.withLock { $0.fuzzyRoot = newValue } }
    }
    private static var resourceVersions: [PinyinDictionary: String] {
        get { processState.withLock { $0.resourceVersions } }
        set { processState.withLock { $0.resourceVersions = newValue } }
    }
    private static var compiledSchemas: [PinyinCandidateSettings: String] {
        get { processState.withLock { $0.compiledSchemas } }
        set { processState.withLock { $0.compiledSchemas = newValue } }
    }
    private static var retryAfter: [PinyinCandidateSettings: TimeInterval] {
        get { processState.withLock { $0.retryAfter } }
        set { processState.withLock { $0.retryAfter = newValue } }
    }
    private static let fuzzyRules: [String: [String]] = [
        "z/zh": ["^zh/z", "^z([^h])/zh$1"],
        "c/ch": ["^ch/c", "^c([^h])/ch$1"],
        "s/sh": ["^sh/s", "^s([^h])/sh$1"],
        "n/l": ["^n/l", "^l/n"],
        "f/h": ["^f/h", "^h/f"],
        "f/hu": ["^hu$/fu", "^hong$/feng", "^hu([in])$/fe$1", "^hu([ao])/f$1",
                 "^fu$/hu", "^feng$/hong", "^fe([in])$/hu$1", "^f([ao])/hu$1"],
        "an/ang": ["^([^iu]*)an$/$1ang", "^([^iu]*)ang$/$1an"],
        "en/eng": ["en$/eng", "eng$/en"],
        "in/ing": ["in$/ing", "ing$/in"],
        "ian/iang": ["ian$/iang", "iang$/ian"],
        "uan/uang": ["uan$/uang", "uang$/uan"]
    ]

    /// Prewarm the saved combination on the main thread, even if settings opened before the first editor.
    @discardableResult
    static func prepareFuzzy(mask: Int, dictionary: PinyinDictionary, scheme: PinyinScheme = .quanpin) -> Bool {
        if mask == 0 { return true }
        if !initialized {
            initialize(resources: Bundle.main.resourceURL?.appendingPathComponent("Rime"),
                       userDirectory: PinyinLexicon.settingsURL.deletingLastPathComponent().appendingPathComponent("Rime"))
        }
        let settings = PinyinCandidateSettings(dictionary: dictionary, scheme: scheme, fuzzyMask: mask)
        retryAfter[settings] = nil
        return fuzzySchema(settings) != nil
    }

    private static func fuzzySchema(_ current: PinyinCandidateSettings) -> String? {
        let settings = PinyinCandidateSettings(dictionary: current.dictionary, scheme: current.scheme, fuzzyMask: current.fuzzyMask)
        let mask = settings.fuzzyMask
        if let cached = compiledSchemas[settings] { return cached }
        guard let root = fuzzyRoot, let version = resourceVersions[settings.dictionary], !version.isEmpty,
              mask > 0, mask < (1 << PinyinLexicon.groups.count),
              (retryAfter[settings] ?? 0) <= ProcessInfo.processInfo.systemUptime else { return nil }
        let rules = PinyinLexicon.groups.enumerated().filter { mask & (1 << $0.offset) != 0 }
            .flatMap { fuzzyRules[$0.element] ?? [] }
        var speller = "  algebra/+:\n" + rules.map { "    - fuzz/" + $0 + "/" }.joined(separator: "\n") + "\n"
        if settings.scheme.isShuangpin {
            // Fuzzy rules rewrite full pinyin, so they must run before the layout turns it into key pairs:
            // replace the whole list instead of appending.
            guard let url = resourceRoot?.appendingPathComponent("shuangpin-\(settings.scheme.rawValue).algebra"),
                  let algebra = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let quoted = algebra.split(separator: "\n").map { "    - '" + $0.replacingOccurrences(of: "'", with: "''") + "'" }
            speller = "  algebra:\n" + (rules.map { "    - fuzz/" + $0 + "/" } + quoted).joined(separator: "\n") + "\n"
        }
        let base = settings.scheme.shuangpinSchema ?? settings.dictionary.schema
        let template = """
            __include: \(base).schema:/
            schema:
              schema_id: FUZZY_ID
              name: AIME
              dependencies: []
            engine:
              translators: [script_translator]
            translator:
              prism: FUZZY_ID
            speller:
            """ + "\n" + speller
        let digest = SHA256.hash(data: Data((version + "\n" + template).utf8)).prefix(10)
        let id = "ai_fuzzy_" + digest.map { String(format: "%02x", $0) }.joined()
        do {
            try deployFuzzy(id, definition: template.replacingOccurrences(of: "FUZZY_ID", with: id), root: root)
            compiledSchemas[settings] = id
            return id
        } catch {
            retryAfter[settings] = ProcessInfo.processInfo.systemUptime + 30
            NSLog("AIME: 无法准备本次模糊音方案。")
            return nil
        }
    }

    private static func deployFuzzy(_ id: String, definition: String, root: URL) throws {
        let staging = root.appendingPathComponent("build")
        let lock = open(staging.appendingPathComponent(".ai-fuzzy.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(.EIO) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        let ready = staging.appendingPathComponent(id + ".ready")
        let fm = FileManager.default
        let outputs = [id + ".schema.yaml", id + ".prism.bin"].map { staging.appendingPathComponent($0) }
        if fm.fileExists(atPath: ready.path), outputs.allSatisfy({ fm.fileExists(atPath: $0.path) }) { return }
        // Only remove this unfinished content-addressed combination. Other active sessions keep their files.
        for file in [ready] + outputs where fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        let source = root.appendingPathComponent(id + ".schema.yaml")
        try definition.write(to: source, atomically: true, encoding: .utf8)
        guard rime_get_api().pointee.deploy_schema(source.path) != 0,
              outputs.allSatisfy({ fm.fileExists(atPath: $0.path) }) else { throw POSIXError(.EIO) }
        try Data().write(to: ready, options: .atomic)
    }
}
