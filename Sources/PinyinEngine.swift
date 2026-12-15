import AppKit
import CRime
import os
import Synchronization

private extension PinyinCandidateSettings {
    /// The compiled Rime schema for this dictionary and keyboard scheme (before fuzzy rules).
    var baseSchema: String { scheme.shuangpinSchema ?? dictionary.schema }
}

/// One instance per input session. All calls run on the input method's main thread.
final class PinyinEngine {
    private enum Candidate {
        case rime(RimeSessionId, Int, String?)
        case imported(PinyinWord)
        /// A personal word whose reading continues the typed letters (qiaodan → 乔丹之石).
        case completion(PinyinWord)
        case literal, domain, emoji, radical, expansion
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
    private var menuBuffer = AIRimeBuffer()
    // An expanded menu must use the same model availability as its first page.
    private var menuReranker: NeuralReranker?
    private var lastCorrection: (input: String, match: PinyinTypoCorrection.Match?)?
    private var menuAnnotations = [String?]()
    // Share the current list with its caller until the next query or selection.
    // Finishing the annotations must not discard a resumable Rime prefix.
    private var menuSnapshot: (input: String, words: [String], editIndex: Int?)?
    // Only the current expansion may keep the preceding unselected Rime composition.
    private var expandingMenu = false
    private var pendingHints: IndexSet?
    private(set) var technicalInput = false
    private struct EditPage {
        let input: String
        let context: String
        let following: String
        let settings: PinyinCandidateSettings
        let revision: PinyinLexicon.QueryRevision
        let generation: UInt64
        let model: NeuralReranker?
        let words: [String]
        let actions: [Candidate]
        var labels: [String?]
        var pendingHints: IndexSet?
        let longest: Int
        let correction: (input: String, match: PinyinTypoCorrection.Match?)?
    }
    // Selection can change Rime ranking in another focused client too.
    private static let selectionGeneration = Mutex<UInt64>(0)
    private var edits = [EditPage]()
    private var replay: EditPage?
    private var learnableRepair: (input: String, word: String)?
    #if AIME_CORE_CHECK
    private(set) var editHits = 0
    #endif
    #if AIME_CANDIDATE_AUDIT
    private(set) var resolvedHintRows = 0
    #endif

    func endEdits() {
        menuSnapshot?.editIndex = nil
        edits.removeAll(keepingCapacity: true)
        replay = nil
    }
    #if AIME_CORE_CHECK
    private(set) var resumedMenuCount = 0
    #endif
    var candidateAnnotations: [String?] {
        resolveHints(in: menuAnnotations.indices)
        return menuAnnotations
    }

    func annotations(for range: Range<Int>) -> [String?] {
        let visible = range.clamped(to: menuAnnotations.indices)
        resolveHints(in: visible)
        return Array(menuAnnotations[visible])
    }

    private func resolveHints(in range: Range<Int>) {
        guard let pendingHints, pendingHints.intersects(integersIn: range), let menuSnapshot else { return }
        for part in pendingHints.rangeView(of: range) {
            #if AIME_CANDIDATE_AUDIT
            resolvedHintRows += part.count
            #endif
            applyCorrectionHints(input: menuSnapshot.input, words: menuSnapshot.words, range: part, annotations: &menuAnnotations)
        }
        // A nil annotation is a completed lookup too.
        self.pendingHints?.remove(integersIn: range)
        if self.pendingHints?.isEmpty == true { self.pendingHints = nil }
        // Only the active, cacheable menu owns this slot. A fresh query or
        // expansion detaches it before the edit history can change.
        if let index = menuSnapshot.editIndex {
            edits[index].labels = menuAnnotations
            edits[index].pendingHints = self.pendingHints
        }
    }
    private var activeDictionary: PinyinDictionary?
    private var activeBaseSchema = ""
    private var activeSchema = ""
    private(set) var maxLocalCandidateLength = 0
    private(set) var candidateSettings = PinyinCandidateSettings()
    var initialCandidateLimit: Int { max(18, candidateSettings.pageSize * 2) }
    var currentSettings: PinyinCandidateSettings? { try? lexicon?.candidateSettings() }

    /// Toneless syllables of a run of Chinese characters, phrase-aware when the readings database is available.
    func readingSyllables(of text: String) -> [String]? {
        correctionHints?.standardSyllables(for: text) ?? AITextCandidate.syllables(of: text)
    }
    /// The keys that type `text` again in the current scheme, for reconverting a selection: phrase-aware full
    /// pinyin with `'` before a syllable that starts with a vowel (xi'an, fang'an), or two shuangpin keys a syllable.
    func spelling(retyping text: String) -> String? {
        guard !text.isEmpty, text.unicodeScalars.allSatisfy(\.properties.isIdeographic),
              let syllables = readingSyllables(of: text), syllables.count == text.count else { return nil }
        let scheme = self.scheme
        if scheme.isShuangpin {
            guard let decoder = ShuangpinDecoder.shared(scheme, resources: Self.resourceRoot) else { return nil }
            var keys = ""
            for syllable in syllables {
                guard let code = decoder.keys(for: syllable) else { return nil }
                keys += code
            }
            return keys
        }
        var keys = ""
        for syllable in syllables {
            if !keys.isEmpty, let first = syllable.first, "aoe".contains(first) { keys += "'" }
            keys += syllable
        }
        return keys
    }
    var settingsDatabaseURL: URL? { lexicon?.databaseURL }
    var offlineResources: URL? { Self.resourceRoot }
    var offlineSyllables: Set<Substring> { Self.syllables }
    var candidateFuzzyGroups: [String] { candidateSettings.fuzzyGroups }
    /// The keyboard scheme in effect, read fresh so key handling follows the settings window at once.
    var scheme: PinyinScheme { currentSettings?.scheme ?? candidateSettings.scheme }
    /// Decoder for the scheme of the current candidate pass; nil in full pinyin.
    private var decoder: ShuangpinDecoder?

    /// Full-pinyin code for personal and professional word lookups: the input without separators, or in
    /// shuangpin its decoded reading. Empty while a shuangpin syllable is half typed or the keys are invalid.
    private func lookupCode(for input: String) -> String {
        guard candidateSettings.scheme.isShuangpin else { return input.lowercased().replacingOccurrences(of: "'", with: "") }
        return decoder?.completePinyin(for: input) ?? ""
    }

    /// Full-pinyin spelling of raw keystrokes for consumers that only read full pinyin (the AI model,
    /// the reranker, personal words). Full-pinyin input is returned unchanged.
    func fullPinyin(for input: String) -> String {
        let scheme = self.scheme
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
        let settings = currentSettings ?? candidateSettings
        let scheme = settings.scheme
        var typed = spelling
        if scheme.isShuangpin {
            typed = ShuangpinDecoder.shared(scheme, resources: Self.resourceRoot)?.completePinyin(for: spelling) ?? ""
        }
        let typedCode = typed.lowercased().replacingOccurrences(of: "'", with: "")
        let typedIsPinyin = !typedCode.isEmpty && typedCode.utf8.allSatisfy({ (97...122).contains($0) })

        let fuzzyMask = settings.fuzzyMask
        var alternateCodes = [String]()
        let code: String
        let pureHan = text.unicodeScalars.allSatisfy { $0.properties.isIdeographic || $0 == "·" }
        if pureHan {
            let hanCount = text.unicodeScalars.filter(\.properties.isIdeographic).count
            guard hanCount >= 2 else { return }
            // Only consult the syllable trie when the readings dictionary lacks this entry.
            let typedReading = typedIsPinyin ? typedCode : nil
            guard let syllables = correctionHints?.standardSyllables(for: text, typedCode: typedReading)
                    ?? typedReading.flatMap({ Self.syllableTable.index?.split($0, count: hanCount) }) else { return }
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

    private static let fuzzySyllableMaps = Mutex<[Int: [String: [String]]]>([:])

    // Discard derived data only. A displayed page, its Rime handles, and
    // the user's edit history must survive a memory warning mid-composition.
    static func trimSharedCaches(critical: Bool) {
        englishPages.withLock { $0.removeAll() }
        englishWordCache.withLock { $0.removeAll() }
        fuzzySyllableMaps.withLock { if critical || $0.count > 1 { $0.removeAll() } }
    }

    func trimReadings(critical: Bool) {
        correctionHints?.trimCaches(critical: critical)
    }

    private static func fuzzySyllableMap(mask: Int) -> [String: [String]] {
        if let cached = fuzzySyllableMaps.withLock({ $0[mask] }) { return cached }
        let map = resourceRoot.flatMap { CompiledLexicons.loadGroups("FuzzySyllables/\(mask)", in: $0) }
            ?? Dictionary(grouping: syllables.map(String.init).sorted()) { PinyinLexicon.fuzzyCanonical($0, mask: mask) }
        if !map.isEmpty { fuzzySyllableMaps.withLock { $0[mask] = map } }
        return map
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
        var syllableTable = PinyinTypoCorrection.SyllableTable([])
        var missingLetter = Set<String>()
        var resourceRoot: URL?
        var fuzzyRoot: URL?
        var resourceVersions = [PinyinDictionary: String]()
        var compiledSchemas = [PinyinCandidateSettings: String]()
        var retryAfter = [PinyinCandidateSettings: TimeInterval]()
    }
    private static let processState = Mutex<ProcessState>(ProcessState())
    private static var initialized: Bool {
        get { processState.withLock { $0.initialized } }
        set { processState.withLock { $0.initialized = newValue } }
    }
    private static var syllableTable: PinyinTypoCorrection.SyllableTable {
        processState.withLock { $0.syllableTable }
    }
    private static var syllables: Set<Substring> { syllableTable.syllables }
    private static var missingLetter: Set<String> {
        get { processState.withLock { $0.missingLetter } }
        set { processState.withLock { $0.missingLetter = newValue } }
    }
    private static var resourceRoot: URL? {
        get { processState.withLock { $0.resourceRoot } }
        set { processState.withLock { $0.resourceRoot = newValue } }
    }
    private struct RerankerState: Sendable {
        var resources: URL?
        var instance: NeuralReranker?
        var loading = false
        var retryAfter: TimeInterval = 0
    }
    private static let rerankerState = Mutex<RerankerState>(RerankerState())
    private static let rerankerQueue = DispatchQueue(label: "io.github.tiancheng92.aime.reranker-init", qos: .userInitiated)
    private static let typoCorrection = PinyinTypoCorrection(resources: resourceRoot)

    /// Only the preload queue may enter the shared model cache. Its lock can
    /// be held for seconds while Core ML compiles or loads an encoder.
    private static func neuralReranker(startingWith root: URL? = nil) -> NeuralReranker? {
        rerankerState.withLock { state in
            if let instance = state.instance { return instance }
            if let root { state.resources = root }
            guard !state.loading, let resources = state.resources,
                  state.retryAfter <= ProcessInfo.processInfo.systemUptime else { return nil }
            state.loading = true
            rerankerQueue.async {
                let model = NeuralReranker.shared(resources: resources)
                rerankerState.withLock {
                    $0.instance = model
                    $0.retryAfter = model == nil ? ProcessInfo.processInfo.systemUptime + 60 : 0
                    $0.loading = false
                }
            }
            return nil
        }
    }

    #if AIME_CORE_CHECK
    static var rerankerReady: Bool { rerankerState.withLock { $0.instance != nil } }
    #endif
    #if AIME_RERANK_AUDIT
    static func pauseRerankerLoad() { rerankerQueue.suspend() }
    static func resumeRerankerLoad() { rerankerQueue.resume() }
    #endif

    private static let emojiByWord: [String: [String]] = {
        guard let root = resourceRoot else { return [:] }
        if let words = CompiledLexicons.loadGroups("emoji", in: root) { return words }
        guard let text = try? String(contentsOf: root.appendingPathComponent("opencc/emoji.txt"), encoding: .utf8) else { return [:] }
        return CompiledLexicons.emoji(text)
    }()

    convenience init() {
        let settings = PinyinLexicon.settingsURL
        self.init(resources: Bundle.main.resourceURL?.appendingPathComponent("Rime"),
                  userDirectory: settings.deletingLastPathComponent().appendingPathComponent("Rime"), databaseURL: settings,
                  backgroundLearning: true)
    }

    init(resources: URL?, userDirectory: URL, databaseURL: URL? = nil, backgroundLearning: Bool = false) {
        let domains = resources?.appendingPathComponent("domain-lexicons.sqlite3")
        lexicon = try? PinyinLexicon(url: databaseURL ?? userDirectory.appendingPathComponent("settings.sqlite3"),
                                     domainDatabaseURL: domains)
        if backgroundLearning { lexicon?.enableBackgroundLearning(domainDatabaseURL: domains) }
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
        guard activeDictionary != settings.dictionary || activeBaseSchema != schema else { return }
        // The layout belongs to this candidate session. Keep its immutable
        // decoder for lookups, reranking and each visible page of hints.
        decoder = ShuangpinDecoder.shared(settings.scheme, resources: Self.resourceRoot)
        guard session != 0 else { return }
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
        if let spelling = CompiledLexicons.spelling(in: resources)
            ?? (try? String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8))
                .map(CompiledLexicons.Spelling.init) {
            let table = PinyinTypoCorrection.SyllableTable(Set(spelling.syllables.map { $0[...] }))
            processState.withLock { $0.syllableTable = table }
            Self.missingLetter = spelling.missingLetter
        }
        let staging = userDirectory.appendingPathComponent("build")
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            NSLog("AIME: 无法打开本机拼音词频目录。")
            return
        }
        ai_rime_initialize(resources.path, userDirectory.path, built.path, staging.path)
        resourceRoot = resources
        fuzzyRoot = userDirectory
        for dictionary in PinyinDictionary.allCases {
            resourceVersions[dictionary] = try? String(contentsOf: resources.appendingPathComponent(dictionary.fingerprintFile),
                                                      encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = neuralReranker(startingWith: resources)
        DispatchQueue.global(qos: .userInitiated).async { _ = Self.typoCorrection }
        initialized = true
    }

    deinit {
        free(menuBuffer.bytes)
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
        let schema = Self.fuzzySchema(candidateSettings) ?? candidateSettings.baseSchema
        guard prepareScratchSession(String(run), schema: schema) else { return fallback }
        api.set_caret_pos(navigationSession, caret - start)
        _ = api.simulate_key_sequence(navigationSession, movingLeft ? "{Control+Left}" : "{Control+Right}")
        let offset = api.get_caret_pos(navigationSession)
        guard (0...run.count).contains(offset) else { return fallback }
        let position = start + offset
        return (movingLeft ? position < caret : position > caret) ? position : fallback
    }

    /// Recomposition for navigation and typo previews must leave all live candidate indices intact.
    private func prepareScratchSession(_ input: String, schema: String) -> Bool {
        if navigationSession == 0 { navigationSession = api.create_session() }
        guard navigationSession != 0 else { return false }
        if schema != navigationSchema {
            guard api.select_schema(navigationSession, schema) != 0 else { return false }
            navigationSchema = schema
        }
        api.clear_composition(navigationSession)
        return api.set_input(navigationSession, input) != 0
    }

    /// A context click may refer to either end of a multi-character word.
    /// Keep the original ordinals and composition untouched while inspecting it.
    func sentenceAlternatives(_ sentence: String, at offset: Int, spelling: String) -> [(Range<Int>, [String])] {
        let characters = Array(sentence)
        guard characters.indices.contains(offset), characters.count <= 192 else { return [] }
        let typed = lookupCode(for: spelling)
        let readings = readingSyllables(of: sentence)
        var groups = [(Range<Int>, [String])]()
        for length in [2, 1, 3, 4] {
            for start in max(0, offset - length + 1)...offset {
                let range = start..<(start + length)
                guard range.upperBound <= characters.count else { continue }
                let word = String(characters[range])
                guard word.unicodeScalars.allSatisfy(\.properties.isIdeographic),
                      let sounds = readingSyllables(of: word), sounds.count == length else { continue }
                var codes = [sounds.joined()]
                if let readings, readings.count == characters.count {
                    let left = readings[..<start].joined(), right = readings[range.upperBound...].joined()
                    if typed.hasPrefix(left), typed.hasSuffix(right), typed.count > left.count + right.count {
                        let actual = String(typed.dropFirst(left.count).dropLast(right.count))
                        if actual != codes[0], actual.count <= length * 6 { codes.insert(actual, at: 0) }
                    }
                }
                // A nasal ending can be the very mistake under correction.
                if length == 2, sounds[0].hasSuffix("ang") {
                    codes.append(String(sounds[0].dropLast()) + sounds[1])
                }
                var choices = [String](), seen: Set<String> = [word]
                var visited = Set<String>()
                for code in codes where visited.insert(code).inserted {
                    let previous = choices.count
                    var options = (try? lexicon?.words(for: code, limit: 5)) ?? []
                    if prepareScratchSession(code, schema: candidateSettings.dictionary.schema) {
                        _ = readCandidates(navigationSession, limit: 24) { term, _, rest in
                            if rest?.isEmpty != false && term.count == length { options.append(term) }
                            return true
                        }
                    }
                    for option in options where option.count == length && !seen.contains(option) {
                        guard option.unicodeScalars.allSatisfy(\.properties.isIdeographic),
                              readingSyllables(of: option)?.joined() == code else { continue }
                        seen.insert(option)
                        choices.append(option)
                        if choices.count == 12 || choices.count - previous == 6 { break }
                    }
                    if choices.count == 12 { break }
                }
                if !choices.isEmpty { groups.append((range, choices)) }
            }
        }
        return groups
    }

    /// Immutable query result. The host keeps a presentation generation
    /// separately since several pages can share the same query.
    struct Menu {
        let words: [String]
        let canExpand: Bool

        init(_ words: [String] = [], canExpand: Bool = false) {
            self.words = words
            self.canExpand = canExpand
        }
    }

    /// Normal typing and expansion share one host entry. Defer annotations
    /// until IMK has accepted the mark and the host knows the visible range.
    func menu(for input: String, context: String, following: String = "", expanding: Bool = false,
              reuse: Bool = true) -> Menu {
        let limit = expanding ? 90 : initialCandidateLimit
        let cacheable = reuse && !expanding && (5...192).contains(input.utf8.count)
            && context.utf8.count <= 2048 && following.utf8.count <= 1024
        if !reuse { endEdits() }
        if cacheable, let index = edits.lastIndex(where: { $0.input == input }), case let entry = edits[index],
           entry.context == context, entry.following == following, entry.settings == currentSettings,
           entry.generation == Self.selectionGeneration.withLock({ $0 }),
           entry.revision == lexicon?.queryRevision(recheck: true),
           entry.model === (entry.settings.neuralRerankEnabled ? Self.neuralReranker() : nil) {
            // Reuse only the value snapshot. A Rime ordinal is never submitted
            // to a session that has since composed a different spelling.
            candidateSettings = entry.settings
            menuReranker = entry.model
            displayed = entry.actions
            menuAnnotations = entry.labels
            maxLocalCandidateLength = entry.longest
            menuSnapshot = (input, entry.words, index)
            pendingHints = entry.pendingHints
            technicalInput = false
            lastCorrection = entry.correction
            replay = entry
            #if AIME_CORE_CHECK
            editHits += 1
            #endif
            return Menu(entry.words, canExpand: entry.words.count == limit)
        }
        let words = candidates(for: input, limit: limit, context: context, following: following,
                               expanding: expanding, deferHints: true)
        if cacheable, menuSnapshot != nil, !words.isEmpty, words.count == displayed.count,
           let revision = lexicon?.queryRevision() {
            prefetchRemainders(Array(displayed.indices))
            if displayed.allSatisfy({ if case .rime(_, _, nil) = $0 { return false }; return true }) {
                edits.removeAll { $0.input == input }
                if edits.count >= 12 { edits.removeFirst() }
                menuSnapshot?.editIndex = edits.count
                edits.append(EditPage(input: input, context: context, following: following, settings: candidateSettings,
                                      revision: revision, generation: Self.selectionGeneration.withLock { $0 },
                                      model: menuReranker, words: words, actions: displayed, labels: menuAnnotations,
                                      pendingHints: pendingHints, longest: maxLocalCandidateLength,
                                      correction: lastCorrection?.input == input ? lastCorrection : nil))
            }
        }
        return Menu(words, canExpand: !expanding && words.count == limit)
    }

    func candidates(for input: String, limit: Int, context: String = "", following: String = "",
                    expanding: Bool = false, deferHints: Bool = false) -> [String] {
        let previous = expanding && replay == nil ? menuSnapshot : nil
        replay = nil
        learnableRepair = nil
        technicalInput = false
        menuSnapshot = nil
        pendingHints = nil
        menuAnnotations.removeAll(keepingCapacity: true)
        let previousSettings = candidateSettings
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

        if fullPinyinShortcuts, InputExpansions.isTechnicalToken(input, completePinyin: Self.isFullPinyin) {
            // A path, identifier or version is one literal selection. It must
            // never reach Rime's key interpreter, learning or the AI scheduler.
            technicalInput = true
            displayed = [.expansion]
            menuAnnotations = [nil]
            maxLocalCandidateLength = 0
            return [input]
        }

        // V-mode: Chinese numerals, RMB financial uppercase & math calculator.
        if fullPinyinShortcuts, InputExpansions.isVModeInput(input) {
            let items = Array(InputExpansions.vModeCandidates(for: input).prefix(limit))
            displayed = Array(repeating: .expansion, count: items.count)
            menuAnnotations = items.map(\.annotation)
            maxLocalCandidateLength = 0
            return items.map(\.text)
        }

        // U-mode: Rime radical_pinyin decomposition lookup with Mandarin pinyin annotations.
        if fullPinyinShortcuts, let radical = radicalCandidates(for: input, limit: limit) {
            return radical
        }

        if !expanding {
            menuReranker = candidateSettings.neuralRerankEnabled ? Self.neuralReranker() : nil
        }
        let prefix = previous?.input == input && previousSettings == candidateSettings ? previous?.words : nil
        var words = textCandidates(for: input, limit: limit, prefix: prefix)
        var annotations = Array<String?>(repeating: nil, count: words.count)

        applyNeuralRerank(input: input, context: context, words: &words, annotations: &annotations)
        applyContextChoices(input: input, context: context, following: following, words: &words, annotations: &annotations)
        if fullPinyinShortcuts, candidateSettings.offlineCorrectionEnabled, limit >= 2,
           (4...64).contains(input.utf8.count), input.utf8.allSatisfy({ (97...122).contains($0) }),
           allowsCorrection(of: input, words: words), let correction = offlineCorrection(for: input) {
            mergeCorrection(correction, input: input, context: context, limit: limit, words: &words, annotations: &annotations)
        }
        func finishMenu(_ result: [String], _ labels: [String?]) -> [String] {
            if !result.isEmpty { menuSnapshot = (input, result, nil) }
            menuAnnotations = labels
            if candidateSettings.pinyinCorrectionHintEnabled, !result.isEmpty {
                if deferHints {
                    pendingHints = IndexSet(integersIn: result.indices)
                } else {
                    applyCorrectionHints(input: input, words: result, range: result.indices, annotations: &menuAnnotations)
                }
            }
            return result
        }

        // Date / time / weekday and emoji rows carry their own actions.
        // Only Rust selects the winning source index for a displayed word.
        func insert(_ extras: [String], pinFirst: Bool = false, owners: [UInt32] = [],
                    coverage: ((Int) -> Bool)? = nil, extra: (Int) -> (Candidate, String?)) -> Bool {
            guard let order = NativeLocalMenu.expand(base: words, extras: extras, input: input, limit: limit,
                                                      pinFirst: pinFirst, owners: owners, coverage: coverage) else {
                displayed.removeAll(keepingCapacity: true)
                maxLocalCandidateLength = 0
                return false
            }
            var mergedWords = [String](), mergedActions = [Candidate](), mergedLabels = [String?]()
            mergedWords.reserveCapacity(order.count)
            mergedActions.reserveCapacity(order.count)
            mergedLabels.reserveCapacity(order.count)
            for source in order {
                if source < words.count {
                    // A complemented row restores the original spelling with its original action.
                    let i = Int(source < 0 ? ~source : source)
                    mergedWords.append(source < 0 ? input : words[i])
                    mergedActions.append(displayed[i])
                    mergedLabels.append(annotations[i])
                } else {
                    let i = Int(source) - words.count
                    let (action, label) = extra(i)
                    mergedWords.append(extras[i])
                    mergedActions.append(action)
                    mergedLabels.append(label)
                }
            }
            words = mergedWords
            displayed = mergedActions
            annotations = mergedLabels
            return true
        }
        if fullPinyinShortcuts, let expansion = InputExpansions.dateTimeCandidates(for: input) {
            guard insert(expansion.items.map(\.text), pinFirst: expansion.pinFirst, extra: {
                (.expansion, expansion.items[$0].annotation)
            }) else { return [] }
        }

        guard candidateSettings.emojiEnabled, Self.initialized, limit > 1, !words.isEmpty else {
            return finishMenu(words, annotations)
        }
        // Do not pack ordinary menus. Once a complete hit is known, the
        // merger requests only the remaining previews that can still fit.
        let emojiByWord = Self.emojiByWord
        var alternatives = [String](), owners = [UInt32]()
        for i in words.indices.prefix(limit - 1) {
            guard let items = emojiByWord[words[i]], !items.isEmpty,
                  !owners.isEmpty || menuRemainder(after: i) == "" else { continue }
            alternatives.append(contentsOf: items)
            owners.append(contentsOf: repeatElement(UInt32(i), count: items.count))
        }
        if let first = owners.first {
            guard insert(alternatives, owners: owners, coverage: { [self] i in
                i == first || menuRemainder(after: i) == ""
            }, extra: { _ in (.emoji, nil) }) else { return [] }
        }
        return finishMenu(words, annotations)
    }

    /// A rejected row (e.g. a duplicate) does not use a slot. Fetch only as many
    /// more raw rows as necessary, retaining the real Rime ordinal for selection.
    @discardableResult
    @inline(__always)
    private func readCandidates(_ source: RimeSessionId, limit: Int, startingAt start: Int32 = 0, batchSize: Int = 128,
                                filter: NativeCandidateRows? = nil,
                                finished: () -> Bool = { false },
                                accept: (String, Int, String?) -> Bool) -> Bool {
        guard source != 0, limit > 0 else { return false }
        var iterator = RimeCandidateListIterator()
        let opened = start == 0 ? api.candidate_list_begin(source, &iterator)
            : api.candidate_list_from_index(source, &iterator, start)
        guard opened != 0 else { return false }
        defer {
            api.candidate_list_end(&iterator)
            // Keep small pages reusable, release unusually long input promptly.
            if menuBuffer.capacity > 16384 {
                free(menuBuffer.bytes)
                menuBuffer = AIRimeBuffer()
            }
        }
        let capacity = min(batchSize, limit)
        let english: Int32 = source == englishSession ? 1 : 0
        return withUnsafeTemporaryAllocation(of: AIRimeRow.self, capacity: capacity) { rows in
            var remaining = limit
            var checkStart = start != 0
            while remaining > 0 {
                let request = min(capacity, remaining)
                let count = ai_rime_next_rows(source, &iterator, english,
                                              rows.baseAddress, request, &menuBuffer)
                if checkStart {
                    guard count > 0, rows[0].index == start else { return false }
                    checkStart = false
                }
                func decode(_ offset: Int, _ length: Int) -> String {
                    guard length != 0 else { return "" }
                    let bytes = UnsafeBufferPointer(start: menuBuffer.bytes + offset, count: length)
                    return String(decoding: bytes, as: UTF8.self)
                }
                func visit(_ i: Int) {
                    let row = rows[i]
                    let word = decode(row.offset, row.length)
                    let suffix = row.suffix_length < 0 ? nil : decode(row.offset + row.length, row.suffix_length)
                    if accept(word, Int(row.index), suffix) { remaining -= 1 }
                }
                if let filter {
                    guard filter.select(rows, count: count, from: menuBuffer, consume: visit) else { return false }
                } else {
                    for i in 0..<count { visit(i) }
                }
                if count < request || finished() { break }
            }
            return true
        }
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
        var words = [String]()
        var actions = [Candidate]()
        var annotations = [String?]()
        var seen = Set<String>()
        readCandidates(radicalSession, limit: limit) { word, _, _ in
            // Skip echo_translator's ASCII fallback so English words like "user" fall through.
            guard word != query, word.unicodeScalars.contains(where: { !$0.isASCII }),
                  seen.insert(word).inserted else { return false }
            words.append(word)
            actions.append(.radical)
            annotations.append(InputExpansions.pinyinReading(for: word))
            return true
        }
        guard !words.isEmpty else { return nil }
        displayed = actions
        menuAnnotations = annotations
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

    /// Resolve the source only on a context click. A composed sentence may
    /// contain a personal completion. In that case edit its stored word,
    /// never the synthetic sentence or a guessed abbreviation.
    struct CandidateInfo: Equatable {
        let source: String
        let entry: PinyinWord?
    }

    func candidateInfo(at index: Int, input: String, text: String) -> CandidateInfo? {
        guard displayed.indices.contains(index), !input.isEmpty else { return nil }
        if let menuSnapshot {
            guard menuSnapshot.input == input, menuSnapshot.words.indices.contains(index),
                  menuSnapshot.words[index] == text else { return nil }
        } else if !isNonLearning(at: index) { return nil }
        func info(_ source: String, _ code: String? = nil) -> CandidateInfo {
            let key = code.flatMap { !$0.isEmpty && $0.utf8.allSatisfy({ (97...122).contains($0) }) ? $0 : nil }
            return CandidateInfo(source: source, entry: key.map { PinyinWord(text: text, code: $0) })
        }
        func standardCode(rest: String) -> String? {
            guard input.hasSuffix(rest) else { return nil }
            let typed = lookupCode(for: String(input.dropLast(rest.count)))
            return correctionHints?.standardCode(for: text, typedCode: typed) ?? readingSyllables(of: text)?.joined()
        }
        switch displayed[index] {
        case .imported(let word): return CandidateInfo(source: "个人词库", entry: word)
        case .completion(let word): return CandidateInfo(source: "个人词补全", entry: word)
        case .rime(let sid, let ordinal, _):
            guard let row = preview(session: sid, index: ordinal), text.hasSuffix(row.word) else { return nil }
            if sid == englishSession { return info("英文词库", text.lowercased()) }
            let source = text == row.word ? (sid == fuzzySession ? "万象拼音 · 模糊音" : "万象拼音") : "中英混排"
            return info(source, standardCode(rest: row.suffix))
        case .segment(let rest): return info("组合与纠错", standardCode(rest: rest))
        case .domain: return info("专业词库", lookupCode(for: input))
        case .literal: return text == input ? info("原始拼写") : info("中英混排", standardCode(rest: ""))
        case .emoji: return info("Emoji")
        case .radical: return info("拆字反查")
        case .expansion: return info("快捷输入")
        }
    }

    /// Only reconsider an exact reading from the same batch of ordinary candidates. Never
    /// turn a spelling correction, abbreviation or completion into a second, different guess.
    func homophones(for input: String, in words: [String]) -> [String] {
        guard candidateSettings.followupCorrectionEnabled, let first = words.first,
              (1...8).contains(first.count), first.unicodeScalars.allSatisfy(\.properties.isIdeographic),
              let reading = readingSyllables(of: first), reading.joined() == lookupCode(for: input) else { return [] }
        var alternatives = [String]()
        for word in words.dropFirst() where word.count == first.count && word != first {
            guard word.unicodeScalars.allSatisfy(\.properties.isIdeographic),
                  readingSyllables(of: word) == reading else { continue }
            alternatives.append(word)
            if alternatives.count == 5 { break }
        }
        return alternatives
    }

    /// Limit both learning and promotion to whole words with the exact typed
    /// reading. Mixed text, alternate spellings, repairs and suffixes stay put.
    private func exactChoice(at index: Int, term: String, code: String) -> Bool {
        guard (2...4).contains(term.count), term.unicodeScalars.allSatisfy(\.properties.isIdeographic),
              !code.isEmpty else { return false }
        switch displayed[index] {
        case .imported(let word): return word.code == code && word.text == term
        case .rime(let source, _, _):
            return source != englishSession && readingSyllables(of: term)?.joined() == code
        default: return false
        }
    }

    private func applyContextChoices(input: String, context: String, following: String,
                                     words: inout [String], annotations: inout [String?]) {
        guard candidateSettings.neuralRerankEnabled, words.count >= 2,
              !context.isEmpty || !following.isEmpty, !input.contains(where: \.isUppercase),
              (2...4).contains(words[0].count) else { return }
        // Never promote a system word over an imported word, nor change an
        // explicitly pinned reading. Read the pin only when a pair could win.
        let learned = candidateSettings.followupCorrectionEnabled && !following.isEmpty
            ? (try? lexicon?.followupScores(context: context, following: following)) ?? [:] : [:]
        let scores = learned.isEmpty ? (try? lexicon?.contextScores(after: context)) ?? [:] : learned
        let right = String(following.prefix(6).prefix { $0.unicodeScalars.allSatisfy(\.properties.isIdeographic) })
        let considerRight = menuReranker != nil && right.count >= 2
        guard !scores.isEmpty || considerRight else { return }
        let code = lookupCode(for: input)
        guard exactChoice(at: 0, term: words[0], code: code), menuRemainder(after: 0) == "" else { return }
        let personal: Bool
        switch displayed[0] {
        case .imported(let word):
            guard !scores.isEmpty, (try? lexicon?.candidateRecord(word).pinned) == false else { return }
            personal = true
        default: personal = false
        }
        func eligible(_ i: Int) -> Bool {
            guard words[i].count == words[0].count else { return false }
            switch displayed[i] {
            case .imported where personal, .rime where !personal: break
            default: return false
            }
            return exactChoice(at: i, term: words[i], code: code) && menuRemainder(after: i) == ""
        }
        func promote(_ slot: Int) {
            words.swapAt(0, slot)
            displayed.swapAt(0, slot)
            annotations.swapAt(0, slot)
        }
        if !scores.isEmpty {
            let remembered = words.indices.compactMap { i -> (Int, Double)? in
                guard let score = scores[words[i]], i == 0 || eligible(i) else { return nil }
                return (i, score)
            }.sorted { $0.1 > $1.1 }
            if let best = remembered.first,
               best.1 - (remembered.dropFirst().first?.1 ?? 0) >= 0.75 {
                if best.0 != 0 { promote(best.0) }
                if !learned.isEmpty { return }
            }
        }
        guard considerRight, !personal, let model = menuReranker else { return }
        // Only rescore existing exact homophones. The right context belongs
        // to the host document, never to the composing text or a remote call.
        var slots = [Int]()
        for i in words.indices.dropFirst().prefix(17) where eligible(i) {
            slots.append(i)
            if slots.count == 5 { break }
        }
        guard !slots.isEmpty, let preferred = model.preferredHomophone(
            context: context, original: words[0], alternatives: slots.map { words[$0] }, following: right
        ), let chosen = slots.first(where: { words[$0] == preferred }) else { return }
        promote(chosen)
    }

    private func applyNeuralRerank(input: String, context: String, words: inout [String], annotations: inout [String?]) {
        guard candidateSettings.neuralRerankEnabled, let reranker = menuReranker, Self.initialized,
              !input.contains(where: \.isUppercase) else { return }

        // Zhiyi reads full pinyin; shuangpin keystrokes are decoded first.
        let spelling = candidateSettings.scheme.isShuangpin ? (decoder?.pinyin(for: input) ?? "") : input
        guard !spelling.isEmpty else { return }
        let trimmedContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasContext = !trimmedContext.isEmpty
        // Without preceding context, Wanxiang + Rime userdb already hold exact word frequency and user adaptation;
        // only intervene on longer phrases/sentences where a strong margin exists.
        guard CandidateReranking.shouldScore(spelling: spelling, hasContext: hasContext) else { return }

        // Only rerank Rime candidates that cover the ENTIRE input (never mix prefixes, personal/domain words, or literals).
        // When fuzzyNaturalRank is off, never let fuzzy-only candidates leapfrog exact-pinyin candidates. With fuzzy
        // groups on, the list after the first entry comes from fuzzySession, so a word there counts as exact when
        // the exact session offers the same word covering the whole input; otherwise only one candidate would be
        // eligible and rerank never ran.
        let allowFuzzyPromote = candidateSettings.fuzzyNaturalRank || candidateSettings.fuzzyMask == 0
        let pool = words.indices.filter { index in
            guard case .rime(_, _, let saved) = displayed[index], saved?.isEmpty != false else { return false }
            return words[index].unicodeScalars.contains(where: \.properties.isIdeographic)
        }
        guard pool.count >= 2 else { return }
        var eligibleIndices = [Int]()
        var eligibleWords = [String]()
        eligibleIndices.reserveCapacity(NeuralReranker.maxCandidates)
        eligibleWords.reserveCapacity(NeuralReranker.maxCandidates)
        var exactIndex: [String: Int]?
        // With protected fuzzy ordering, some complete rows may still fail
        // the exact-session check. Only those can require further lookups.
        prefetchRemainders(pool, completeLimit: NeuralReranker.maxCandidates)
        for index in pool {
            guard eligibleIndices.count < NeuralReranker.maxCandidates else { break }
            guard case .rime(let sid, _, _) = displayed[index], menuRemainder(after: index) == "" else { continue }
            if !allowFuzzyPromote && sid != session {
                if exactIndex == nil {
                    let wanted = Set(pool.compactMap { slot -> String? in
                        guard case .rime(let source, _, let saved) = displayed[slot],
                              source != session, saved?.isEmpty != false else { return nil }
                        return words[slot]
                    })
                    exactIndex = exactCandidateIndices(for: wanted, limit: 128)
                }
                guard let ordinal = exactIndex?[words[index]],
                      preview(session: session, index: ordinal)?.suffix == "" else { continue }
            }
            eligibleIndices.append(index)
            eligibleWords.append(words[index])
        }
        guard eligibleIndices.count >= 2,
              let logits = reranker.score(context: hasContext ? context : "", spelling: spelling,
                                          syllables: Self.syllables, candidates: eligibleWords),
              logits.count == eligibleIndices.count,
              let sortedOrder = CandidateReranking.order(logits, hasContext: hasContext) else { return }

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
    private func exactCandidateIndices(for wanted: Set<String>, limit: Int) -> [String: Int] {
        var result = [String: Int]()
        readCandidates(session, limit: limit, batchSize: 32, finished: { result.count == wanted.count }) { word, index, _ in
            if wanted.contains(word), result[word] == nil { result[word] = index }
            return true
        }
        return result
    }

    private func offlineCorrection(for input: String) -> PinyinTypoCorrection.Match? {
        guard Self.initialized, input.utf8.count >= 4 else { return nil }
        // Candidates and sentence decoding ask about the same keystrokes in turn.
        if let lastCorrection, lastCorrection.input == input { return lastCorrection.match }
        // Only a proposed correction needs the system spell checker. Starting it
        // for every ordinary four-letter prefix blocks the first composition.
        let match = Self.typoCorrection.match(input, table: Self.syllableTable).flatMap {
            Self.isEnglishWord(input[...]) ? nil : $0
        }
        lastCorrection = (input, match)
        return match
    }

    /// Only an explicitly selected, dictionary-backed whole-word repair
    /// can train a spelling preference. Model output never enters this path.
    func confirmsTypo(_ input: String, term: String) -> Bool {
        learnableRepair?.input == input && learnableRepair?.word == term
    }

    /// Used for decoding only. Marked text, ranges, undo and candidate selection always use the original keys.
    func correctedPinyinForDecoding(_ spelling: String) -> String {
        guard candidateSettings.offlineCorrectionEnabled, !candidateSettings.scheme.isShuangpin,
              let correction = offlineCorrection(for: spelling), correction.confident,
              (try? lexicon?.matchingPersonalWords(for: spelling, fuzzyMask: candidateSettings.fuzzyMask, limit: 1))?.isEmpty == true,
              (try? lexicon?.personalPrefixMatches(for: spelling, fuzzyMask: candidateSettings.fuzzyMask, limit: 1))?.isEmpty == true,
              (try? lexicon?.domainWords(for: spelling, enabled: candidateSettings.domains, limit: 1))?.isEmpty == true
        else { return spelling }
        return correction.spelling
    }

    // Test eligibility before invoking the typo index and NSSpellChecker.
    // A mixed, personal or segmented candidate protects the whole menu.
    private func allowsCorrection(of input: String, words: [String]) -> Bool {
        for i in displayed.indices {
            switch displayed[i] {
            case .imported, .completion, .segment, .domain: return false
            case .literal where words[i] != input: return false
            default: break
            }
        }
        return true
    }

    private func mergeCorrection(_ correction: PinyinTypoCorrection.Match, input: String, context: String, limit: Int,
                                 words: inout [String], annotations: inout [String?]) {
        var word = correction.word
        if !correction.wholeWord {
            guard prepareScratchSession(correction.spelling, schema: candidateSettings.baseSchema),
                  let result = preview(session: navigationSession, index: 0), result.suffix.isEmpty,
                  result.word.contains(word), result.word.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { return }
            word = result.word
        }
        guard limit >= 3 || words.isEmpty || words.first == input else { return }
        let remembered = correction.canLearn(input) && (try? lexicon?.prefersTypo(input, term: word)) == true
        let promote = remembered || (correction.wholeWord && correction.spelling.utf8.count == input.utf8.count
            && stronglyPrefersCorrection(word, over: words.first, input: input, context: context))
        var slot = promote ? 0 : min(2, words.count, max(1, limit - 2))
        if let existing = words.firstIndex(of: word) {
            guard existing > 0, let suffix = menuRemainder(after: existing) else { return }
            if suffix.isEmpty {
                guard existing >= 5 || promote else { return }
            } else if existing < initialCandidateLimit {
                // Preserve the default action and ordinary segmentation. Give
                // an explicitly selected repair its full spelling even when
                // Rime also offered that word as a much shorter abbreviation.
                guard correction.repairsAbbreviation(in: input, remainder: suffix, table: Self.syllableTable) else { return }
                if existing < 5 && !promote { slot = min(existing, limit - 2) }
            }
            // A duplicate found only in the expanded list must retain the
            // whole-word action and position it had on the first page.
            words.remove(at: existing)
            let action = displayed.remove(at: existing)
            displayed.insert(suffix.isEmpty ? action : .segment(""), at: slot)
            annotations.remove(at: existing)
        } else {
            displayed.insert(.segment(""), at: slot)
        }
        words.insert(word, at: slot)
        if correction.canLearn(input) { learnableRepair = (input, word) }
        // The reading must cover the whole corrected spelling, so only annotate the word that converts all of it.
        let reading = candidateSettings.pinyinCorrectionHintEnabled && word.count <= 8
            ? correctionHints?.standardReading(for: word, coveredInput: correction.spelling, fuzzyMask: 0) : nil
        annotations.insert(reading, at: slot)
        maxLocalCandidateLength = max(maxLocalCandidateLength, word.count)
        if words.count > limit {
            words.removeLast()
            displayed.removeLast()
            annotations.removeLast()
        }
        if !words.contains(input) {
            if words.count == limit {
                words.removeLast()
                displayed.removeLast()
                annotations.removeLast()
            }
            words.append(input)
            displayed.append(.literal)
            annotations.append(nil)
        }
    }

    /// A common neighbor can win even without context. Require both a large lead and a clear
    /// gain over that prior. Only a strong contextual result needs the second, cacheable comparison.
    private func stronglyPrefersCorrection(_ word: String, over first: String?, input: String, context: String) -> Bool {
        guard candidateSettings.neuralRerankEnabled, let model = menuReranker,
              !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let first, first != word, first.count == word.count,
              case .rime(let source, _, _) = displayed.first, source == session, menuRemainder(after: 0) == "",
              correctionHints?.standardSyllables(for: first, typedCode: input)?.joined() == input else { return false }
        func lead(_ preceding: String) -> Float? {
            guard let logits = model.score(context: preceding, spelling: input, syllables: Self.syllables,
                                           candidates: [first, word]), logits.count == 2 else { return nil }
            return logits[1] - logits[0]
        }
        guard let contextual = lead(context), contextual >= 4, let neutral = lead("") else { return false }
        return contextual - neutral >= 3
    }

    private func applyCorrectionHints(input: String, words: [String], range: Range<Int>, annotations: inout [String?]) {
        let scheme = candidateSettings.scheme
        let shuangpin = scheme.isShuangpin ? decoder : nil
        guard candidateSettings.pinyinCorrectionHintEnabled,
              let hints = correctionHints,
              !words.isEmpty, !scheme.isShuangpin || shuangpin != nil,
              input.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 || (scheme.usesSemicolon && $0 == 59) }) else { return }

        guard input.utf8.contains(where: { $0 != 39 }) else { return }
        let fuzzyMask = candidateSettings.fuzzyMask
        // Many rows leave the same suffix. Check the boundary and materialize
        // the covered spelling only once for each suffix in this batch.
        var readings = [String: (code: String, swapped: Bool)]()
        func reading(removing rest: String) -> (code: String, swapped: Bool)? {
            if let cached = readings[rest] { return cached }
            let raw: String
            if rest.isEmpty {
                raw = input
            } else {
                guard input.hasSuffix(rest), input.count > rest.count else { return nil }
                raw = String(input.dropLast(rest.count))
            }
            let result: (String, Bool)
            if let shuangpin {
                guard let decoded = shuangpin.decode(raw),
                      let last = decoded.syllables.last, !last.partial || !last.pinyin.isEmpty else { return nil }
                let pinyin = decoded.pinyin
                guard !pinyin.isEmpty else { return nil }
                result = (pinyin, decoded.hasSwap && decoded.isComplete)
            } else {
                result = (raw.utf8.contains(39) ? raw.replacingOccurrences(of: "'", with: "") : raw, false)
            }
            readings[rest] = result
            return result
        }

        var requests = [NativeHints.Request]()
        let eligible = range.filter { index in
            let word = words[index]
            return annotations[index] == nil && !word.isEmpty && word.count <= 8
                && word.unicodeScalars.allSatisfy(\.properties.isIdeographic)
        }
        prefetchRemainders(eligible)
        requests.reserveCapacity(eligible.count)
        for index in eligible {
            let word = words[index]

            // The keystrokes this candidate converts; separators are kept so shuangpin pairs stay aligned.
            let rest: String
            switch displayed[index] {
            case .literal, .domain, .emoji, .radical, .expansion, .completion:
                continue
            case .imported:
                rest = ""
            case .segment, .rime:
                guard let suffix = menuRemainder(after: index) else { continue }
                rest = suffix
            }
            guard let reading = reading(removing: rest) else { continue }
            requests.append(.init(index: index, word: word, input: reading.code, force: reading.swapped))
        }
        hints.annotate(requests, mask: fuzzyMask, annotations: &annotations)
    }

    // Continue an untouched ordinary session only when every original ordinal
    // is present, in order. Any insertion, shuffle, changed dictionary or
    // intervening lookup takes the regular path. Check the personal index
    // again in case a word was imported while the menu was open.
    private func extendMenu(_ prefix: [String], input: String, limit: Int) -> [String]? {
        guard !prefix.isEmpty, prefix.count == displayed.count, prefix.count < limit,
              let start = Int32(exactly: prefix.count), candidateSettings.fuzzyMask == 0,
              candidateSettings.domains.isEmpty, !input.contains(where: \.isUppercase),
              activeDictionary == candidateSettings.dictionary, session != 0,
              displayed.indices.allSatisfy({ i in
                  if case .rime(let source, let ordinal, _) = displayed[i] { return source == session && ordinal == i }
                  return false
              }), (try? lexicon?.personalWordIndex().isEmpty) == true,
              let raw = api.get_input(session), String(cString: raw) == input else { return nil }
        let remaining = limit - prefix.count
        guard let filter = NativeCandidateRows(excluding: prefix, batch: remaining) else { return nil }
        var words = prefix
        let resumed = readCandidates(session, limit: remaining, startingAt: start, filter: filter) { word, index, _ in
            displayed.append(.rime(session, index, nil))
            words.append(word)
            maxLocalCandidateLength = max(maxLocalCandidateLength, word.count)
            return true
        }
        #if AIME_CORE_CHECK
        if resumed { resumedMenuCount += 1 }
        #endif
        return resumed ? words : nil
    }

    // A mixed or personal lookup can replace the composition while building
    // the menu. Only skip the reset for the very same live spelling.
    private func canReuseComposition(_ source: RimeSessionId, _ input: String) -> Bool {
        guard expandingMenu, !input.isEmpty, let raw = api.get_input(source) else { return false }
        return String(cString: raw) == input
    }

    // The independent melt_eng table is shared between input sessions. Keep
    // only complete, unfiltered pages of short English prefixes. Selection
    // always goes through the live Rime session and invalidates all prefixes.
    private struct EnglishRow: Sendable {
        let word: String
        let ordinal: Int
    }
    private static let englishPages = Mutex<[String: [EnglishRow]]>([:])

    private func textCandidates(for input: String, limit: Int, prefix: [String]?) -> [String] {
        expandingMenu = prefix != nil
        defer { expandingMenu = false }
        let local = prefix.flatMap { extendMenu($0, input: input, limit: limit) }
            ?? localCandidates(for: input, limit: limit)
        guard activeDictionary == .wanxiang, englishSession != 0, limit > 0, !input.isEmpty,
              input.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || $0 == 39 }) else { return local }

        // The upstream prism generates uppercase aliases for short acronyms and lowercase aliases from four letters.
        let lower = input.lowercased()
        let lookup = input.utf8.count <= 3 ? input.uppercased() : lower
        // Preserve imported words, professional matches and the normal space-bar selection.
        let pinned = displayed.prefix {
            if case .rime = $0 { return false }
            return true
        }.count
        let oneSyllable = candidateSettings.scheme.isShuangpin ? input.utf8.count <= 2
            : input.utf8.count <= 2 || Self.syllables.contains(lower[...])
        let chineseSlots = oneSyllable ? candidateSettings.pageSize : 1
        let split = min(local.count, max(pinned, chineseSlots))
        let slots = min(9, limit - split)
        guard slots > 0 else { return local }
        // An English choice in another client may have invalidated the
        // shared page since we first displayed this spelling.
        api.clear_composition(englishSession)
        guard api.set_input(englishSession, lookup) != 0 else { return local }
        var words = [String](), actions = [Candidate](), seen = Set<String>()
        func append(_ word: String, _ index: Int) -> Bool {
            // Pure pinyin often yields no English rows. Only copy the pinned
            // prefix when the English session actually offers a completion.
            if words.isEmpty {
                let capacity = min(limit, local.count + 9)
                words.reserveCapacity(capacity)
                actions.reserveCapacity(capacity)
                words.append(contentsOf: local.prefix(split))
                actions.append(contentsOf: displayed.prefix(split))
                seen = Set(words)
                seen.reserveCapacity(capacity)
            }
            guard seen.insert(word).inserted else { return false }
            words.append(word)
            actions.append(.rime(englishSession, index, ""))
            return true
        }
        // A duplicate in the pinned prefix may require a tenth result from
        // Rime. In that case use its iterator so the menu still fills up.
        let short = lookup.utf8.count <= 3
        if short, let page = Self.englishPages.withLock({ $0[lookup] }),
           !page.prefix(slots).contains(where: { local.prefix(split).contains($0.word) }) {
            for row in page.prefix(slots) { _ = append(row.word, row.ordinal) }
        } else {
            var filtered = false
            readCandidates(englishSession, limit: slots) { word, index, suffix in
                guard suffix == "" else { return false }
                if append(word, index) { return true }
                filtered = true
                return false
            }
            if short, !filtered, words.count == split + 9 {
                let page = (split..<words.count).compactMap { i -> EnglishRow? in
                    guard case .rime(_, let ordinal, _) = actions[i] else { return nil }
                    return EnglishRow(word: words[i], ordinal: ordinal)
                }
                Self.englishPages.withLock {
                    if $0.count >= 128 { $0.removeAll(keepingCapacity: true) }
                    $0[lookup] = page
                }
            }
        }
        guard words.count > split else { return local }
        for index in split..<local.count {
            guard words.count < limit else { break }
            let word = local[index]
            if seen.insert(word).inserted {
                words.append(word)
                actions.append(displayed[index])
            }
        }
        if limit > 1, !seen.contains(input), let raw = local.firstIndex(of: input) {
            words[words.count - 1] = input
            actions[actions.count - 1] = displayed[raw]
        }
        displayed = actions
        // English prefix completions must not trigger a Chinese AI request merely because they are long.
        maxLocalCandidateLength = 0
        for index in words.indices where words[index] != input {
            if case .rime(let source, _, _) = actions[index], source == englishSession { continue }
            maxLocalCandidateLength = max(maxLocalCandidateLength, words[index].count)
        }
        return words
    }

    private static func isFullPinyin(_ text: Substring) -> Bool {
        syllableTable.index?.covers(text) == true
    }

    func acceptsTechnicalKey(_ key: String, after input: String) -> Bool {
        guard !candidateSettings.scheme.isShuangpin, key.utf8.count == 1 else { return false }
        if input.isEmpty { return key == "/" || key == "~" || key == "$" || key == "_" }
        if key == ":", InputExpansions.schemes.contains(input.lowercased()) { return true }
        if technicalInput {
            if input.contains(" ") || input.contains("://") {
                return key.utf8.first.map { (33...126).contains($0) } == true
            }
            if key == ":" { return input.first == "." || input.contains("/") }
            return "/._-@+~".contains(key) || key.first?.isNumber == true
        }
        if key == "@" { return input.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) } }
        if key == "." || key == "+" {
            return input.utf8.count >= 2 && !input.contains("'") && !Self.isFullPinyin(input[...])
        }
        if key == "_" { return true }
        if key == "/" { return !Self.isFullPinyin(input[...]) }
        return false
    }

    private func latinNames(in input: String, digit: Bool = false,
                            snapshot: PinyinLexicon.PersonalWordIndex? = nil) -> (names: [PinyinMixedMatch], acceptsDigit: Bool) {
        guard !candidateSettings.scheme.isShuangpin, (3...192).contains(input.utf8.count),
              let table = Self.syllableTable.index, let lexicon else { return ([], false) }
        let personal = snapshot ?? (try? lexicon.personalWordIndex(lookup: lookupCode(for: input)))
        guard personal?.latinNames != nil || !candidateSettings.domains.isEmpty else { return ([], false) }
        return NativeLatinNames.query(input, syllables: table, personal: personal?.latinNames,
                                      domains: lexicon.domainNames(enabled: candidateSettings.domains), digit: digit)
    }

    func acceptsNameDigit(_ digit: String, after input: String) -> Bool {
        latinNames(in: input + digit, digit: true).acceptsDigit
    }

    func nameHints(for input: String) -> [String] {
        var seen = Set<String>()
        return Array(latinNames(in: input).names.map(\.text).filter { seen.insert($0).inserted }.prefix(3))
    }

    private func localCandidates(for input: String, limit: Int) -> [String] {
        let domains = candidateSettings.domains
        let snapshot = try? lexicon?.personalWordIndex(lookup: lookupCode(for: input))
        // Mixed professional-term matching aligns full-pinyin readings with keystrokes; not in shuangpin.
        let matches = domains.isEmpty || candidateSettings.scheme.isShuangpin ? []
            : (try? lexicon?.mixedMatches(in: input, enabled: domains, syllables: Self.syllables)) ?? []
        var mixed = mixedCandidates(for: input, matches: matches, limit: limit)
        let names = latinNames(in: input, snapshot: snapshot).names
        if !names.isEmpty, !names.allSatisfy({ name in matches.contains { $0.range.contains(name.range) } }) {
            mixed += mixedCandidates(for: input, matches: names, limit: limit)
        }
        // Restore the full composition last. Rime candidate actions refer to its live session.
        let base: [String]
        if input.utf8.contains(where: { (48...57).contains($0) }) {
            // Sending digits to a live Rime session would select an unrelated row.
            displayed = [.literal]
            maxLocalCandidateLength = 0
            base = [input]
        } else {
            base = baseCandidates(for: input, limit: limit, snapshot: snapshot)
        }
        let baseActions = displayed
        guard limit > 0 else { return [] }
        let termCode = domains.isEmpty ? "" : (candidateSettings.scheme.isShuangpin ? lookupCode(for: input) : input)
        let terms = termCode.isEmpty ? [] : (try? lexicon?.domainWords(for: termCode, enabled: domains, limit: limit)) ?? []
        let code = input.contains(where: { $0.isUppercase })
            ? input.lowercased().replacingOccurrences(of: "'", with: "") : ""
        let explicitImports = code.isEmpty ? [] : (try? lexicon?.words(for: code, limit: limit)) ?? []
        let importedEnglish = baseActions.indices.contains { index in
            if case .imported = baseActions[index] {
                return base[index].utf8.contains { (65...90).contains($0) || (97...122).contains($0) }
            }
            return false
        }
        guard !terms.isEmpty || !mixed.isEmpty || !explicitImports.isEmpty || importedEnglish else { return base }

        // Preview only the eligible first system row. Its live session stays
        // in Swift; Rust decides whether and where to include each source.
        let firstSystem = baseActions.prefix {
            if case .imported = $0 { return true }
            return false
        }.count
        var completeFirst = false
        if base.indices.contains(firstSystem), mixed.isEmpty {
            let first = base[firstSystem]
            let shortChinese = first.count <= 3 && first.unicodeScalars.allSatisfy { $0.properties.isIdeographic }
            completeFirst = (shortChinese || terms.contains(first)) && menuRemainder(after: firstSystem) == ""
        }
        guard let selection = NativeLocalMenu.merge(
            base: base, importedPrefix: firstSystem, explicit: explicitImports, mixed: mixed, terms: terms,
            input: input, limit: limit, importedEnglish: importedEnglish, completeFirst: completeFirst,
            noLocalWord: maxLocalCandidateLength == 0
        ) else {
            displayed.removeAll(keepingCapacity: true)
            maxLocalCandidateLength = 0
            return []
        }
        let layout = selection.layout
        var words = [String](), actions = [Candidate]()
        words.reserveCapacity(selection.order.count)
        actions.reserveCapacity(selection.order.count)
        for source in selection.order {
            let i = Int(source)
            if i < layout.base_end {
                words.append(base[i])
                actions.append(baseActions[i])
            } else if i < layout.explicit_end {
                let word = explicitImports[i - layout.base_end]
                words.append(word)
                actions.append(.imported(PinyinWord(text: word, code: code)))
            } else if i < layout.mixed_end {
                let (word, rest) = mixed[i - layout.explicit_end]
                words.append(word)
                actions.append(.segment(rest))
            } else {
                let offset = i - layout.mixed_end
                words.append(offset == terms.count ? input : terms[offset])
                actions.append(offset == terms.count ? .literal : .domain)
            }
        }
        displayed = actions
        maxLocalCandidateLength = selection.longest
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
                guard let word = baseCandidates(for: gap, limit: 1).first, menuRemainder(after: 0) == "",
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
        var endings = baseCandidates(for: tail, limit: min(9, limit))
        if menuReranker != nil, endings.count >= 2 {
            var labels = [String?](repeating: nil, count: endings.count)
            applyNeuralRerank(input: tail, context: prefix, words: &endings, annotations: &labels)
        }
        var finished = [(String, String)]()
        for (i, word) in endings.enumerated() where word != tail {
            if let rest = menuRemainder(after: i), tail.hasSuffix(rest) {
                finished.append((prefix + word, rest))
            }
        }
        // Keep the term itself selectable on the first page when more pinyin follows.
        return Array(finished.prefix(1)) + partials.reversed() + finished.dropFirst()
    }

    private func baseCandidates(for input: String, limit: Int, snapshot: PinyinLexicon.PersonalWordIndex? = nil) -> [String] {
        guard limit > 0, input.contains(where: { $0.isUppercase }) else {
            return plainCandidates(for: input, limit: limit, snapshot: snapshot)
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
                if let word = words.first, word != pinyin, menuRemainder(after: 0) == "" {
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
        if !hasConversion && !tail.isEmpty && (words.first == tail || menuRemainder(after: 0) != "") {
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

    private static let englishWordCache = Mutex<[String: Bool]>([:])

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

    private func plainCandidates(for input: String, limit: Int, snapshot: PinyinLexicon.PersonalWordIndex? = nil) -> [String] {
        // Check for external changes once per lookup. The tail, exact and prefix
        // matches must all come from the same revision of the personal lexicon.
        let index = input.isEmpty || limit <= 0 ? nil : snapshot ?? (try? lexicon?.personalWordIndex(lookup: lookupCode(for: input)))
        let tails = personalTailCandidates(for: input, limit: limit, in: index)
        var words = rimeAndPersonalCandidates(for: input, limit: limit, in: index)
        guard !tails.isEmpty else { return words }
        let code = lookupCode(for: input)
        var slot = displayed.prefix {
            if case .imported(let word) = $0 { return word.code == code }
            return false
        }.count
        for tail in tails where !words.contains(tail.text) {
            let at = min(words.count, tail.leads ? slot : slot + 1)
            words.insert(tail.text, at: at)
            displayed.insert(.completion(tail.word), at: at)
            maxLocalCandidateLength = max(maxLocalCandidateLength, tail.text.count)
            slot = at + 1
        }
        if words.count > limit {
            words.removeLast(words.count - limit)
            displayed.removeLast(displayed.count - limit)
        }
        return words
    }

    /// Personal words that the end of the input begins or abbreviates, placed after any exact personal words.
    /// The tail may be the whole input (qiaodan, qdzs → 乔丹之石) or follow a head that Rime converts in full
    /// (woxihuanqiaodanzh → 我喜欢乔丹之石); the longest matching tail wins. A completion with at most four
    /// letters missing and two thirds typed is the likely intent and leads, as does a whole personal word of three
    /// or more characters after a head. Other matches follow the first ordinary candidate.
    private func personalTailCandidates(for input: String, limit: Int,
                                        in index: PinyinLexicon.PersonalWordIndex?) -> [(text: String, word: PinyinWord, leads: Bool)] {
        guard limit > 1, let index, !index.isEmpty else { return [] }
        let shuangpin = decoder
        let raw = Array(input.lowercased().utf8)
        // Key positions in the raw input, skipping separators.
        let positions = raw.indices.filter { raw[$0] != 39 }
        let keys = positions.map { raw[$0] }
        guard keys.count >= 3, keys.allSatisfy({ (97...122).contains($0) || ($0 == 59 && shuangpin != nil) }) else { return [] }
        let starts: [Int]
        var spelling = keys, offsets = [UInt32](), complete = true
        if let shuangpin {
            // A tail starts on a key pair. Separators make the pairing ambiguous, so only the whole input then.
            guard let decoding = shuangpin.decode(input) else { return [] }
            if positions.count == raw.count {
                starts = decoding.syllables.map(\.range.lowerBound).filter { keys.count - $0 >= 3 }
                spelling = []
                for unit in decoding.syllables {
                    if offsets.count < starts.count { offsets.append(UInt32(spelling.count)) }
                    spelling.append(contentsOf: unit.pinyin.utf8)
                }
                complete = decoding.isComplete
            } else {
                guard let joined = shuangpin.decode(String(decoding: keys, as: UTF8.self)) else { return [] }
                starts = [0]
                offsets = [0]
                spelling = Array(joined.pinyin.utf8)
                complete = joined.isComplete
            }
        } else {
            starts = Array(0...(keys.count - 3))
        }
        let mask = candidateSettings.fuzzyMask
        // Batch the spelling work on this snapshot. Only nonempty matches
        // return across the ABI, in longest-suffix order.
        var tails = index.tails(spelling, offsets: offsets, complete: complete, mask: mask)[...]
        var conversions = 0
        // A single lookup finds the first eligible suffix. Only resume the
        // search if a head conversion or word filter rejects that match.
        let search = abbreviationIndex(in: index)
        var boundaries = starts.compactMap { start -> UInt32? in
            guard start == 0 || keys.count - start >= 4 else { return nil }
            return UInt32(exactly: start)
        }[...]
        var hit: NativeAbbreviationIndex.Hit?
        for (ordinal, start) in starts.enumerated() {
            var matches = [(word: PinyinWord, leads: Bool)]()
            func add(_ word: PinyinWord, leads: Bool) {
                guard matches.count < 3, word.text.count >= 2, !matches.contains(where: { $0.word.text == word.text }) else { return }
                matches.append((word, leads))
            }
            while let tail = tails.first, tail.start == ordinal {
                add(tail.word, leads: tail.leads)
                tails.removeFirst()
            }
            // After a head, an abbreviation needs more to go on: four keys and a word of three characters.
            if start == 0 || keys.count - start >= 4 {
                if let search, !boundaries.isEmpty, (hit?.start ?? -1) < start {
                    boundaries = boundaries.drop(while: { $0 < start })
                    hit = search.longest(keys, starts: boundaries, rank: index.rankRevision, limit: 3)
                    if hit == nil {
                        NSLog("AIME: abbreviation lookup failed")
                        boundaries = []
                    }
                }
                if let hit, hit.start == start {
                    for word in hit.words where start == 0 || word.text.count >= 3 {
                        add(word, leads: false)
                    }
                }
            }
            guard !matches.isEmpty else { continue }
            guard start > 0 else { return matches.map { ($0.word.text, $0.word, $0.leads) } }
            // Each head costs a Rime pass; give up after a few heads that do not convert.
            conversions += 1
            guard conversions <= 3, session != 0, activeDictionary == candidateSettings.dictionary else { return [] }
            let head = String(decoding: raw[..<positions[start]], as: UTF8.self)
            api.clear_composition(session)
            let converted = api.set_input(session, head) != 0 ? preview(session: session, index: 0) : nil
            api.clear_composition(session)
            guard let converted, converted.suffix.isEmpty,
                  converted.word.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { continue }
            return matches.map { (converted.word + $0.word.text, $0.word, $0.leads) }
        }
        return []
    }

    private func abbreviationIndex(in source: PinyinLexicon.PersonalWordIndex) -> NativeAbbreviationIndex? {
        let scheme = candidateSettings.scheme
        if let cached = source.abbreviationCache, cached.scheme == scheme { return cached.index }
        source.abbreviationCache = nil
        guard let index = NativeAbbreviationIndex(source: source, syllables: Self.syllables, decoder: decoder) else {
            NSLog("AIME: unable to build abbreviation index")
            return nil
        }
        source.abbreviationCache = (scheme, index)
        return index
    }

    #if AIME_ABBR_BENCH
    func benchmarkAbbreviations(_ keys: [UInt8], in index: PinyinLexicon.PersonalWordIndex, limit: Int) -> [PinyinWord] {
        abbreviationIndex(in: index)?.longest(keys, starts: [0], rank: index.rankRevision, limit: limit)?.words ?? []
    }
    #endif

    private func rimeAndPersonalCandidates(for input: String, limit: Int, in index: PinyinLexicon.PersonalWordIndex?) -> [String] {
        displayed.removeAll(keepingCapacity: true)
        maxLocalCandidateLength = 0
        if session != 0, !canReuseComposition(session, input) { api.clear_composition(session) }
        guard !input.isEmpty, limit > 0 else { return [] }
        let shuangpin = decoder
        let capacity = min(limit, 128)
        var words = [String](), fuzzyPersonal = [PinyinWord]()
        words.reserveCapacity(capacity)
        displayed.reserveCapacity(capacity)
        var code = ""
        if let index, !index.isEmpty {
            code = shuangpin == nil
                ? (input.utf8.contains(39) ? input.replacingOccurrences(of: "'", with: "") : input)
                : lookupCode(for: input)
            if !code.isEmpty {
                for word in PinyinLexicon.matchingPersonalWords(for: code, fuzzyMask: candidateSettings.fuzzyMask,
                                                               limit: limit, in: index) {
                    if word.code != code { fuzzyPersonal.append(word); continue }
                    words.append(word.text)
                    displayed.append(.imported(word))
                    maxLocalCandidateLength = max(maxLocalCandidateLength, word.text.count)
                }
            }
        }
        var seen = Set(words)
        // Also surface multi-character personal phrases as prefix segments in longer sentences.
        if words.count < limit, code.count >= 5, let index, index.hasPrefixEntries {
            let prefixes = PinyinLexicon.personalPrefixMatches(for: code, fuzzyMask: candidateSettings.fuzzyMask,
                                                              limit: 3, in: index)
            for (word, pinyinRest) in prefixes {
                guard words.count < limit else { break }
                var rest = pinyinRest
                if let shuangpin {
                    guard let raw = shuangpin.rawSuffix(of: input, pinyinSuffix: pinyinRest) else { continue }
                    rest = raw
                } else if !input.hasSuffix(pinyinRest) {
                    // Count the letters actually typed, even for fuzzy matches, and keep separators inside the tail.
                    let consumed = code.count - pinyinRest.count
                    let letters = input.indices.lazy.filter { input[$0] != "'" }
                    guard let start = letters.dropFirst(consumed).first else { continue }
                    rest = String(input[start...])
                }
                guard !rest.isEmpty else { continue }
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
            if !prefixes.isEmpty, session != 0 { api.clear_composition(session) }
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
                if !canReuseComposition(fuzzySession, input) { api.clear_composition(fuzzySession) }
                if schema == activeSchema, api.set_input(fuzzySession, input) != 0 {
                    // Keep the best complete exact match ahead of more frequent fuzzy matches
                    // unless the user enables natural frequency ranking for fuzzy pinyin.
                    if !candidateSettings.fuzzyNaturalRank,
                       let first, first.suffix.isEmpty, first.word != input, words.count < limit,
                       seen.insert(first.word).inserted {
                        words.append(first.word)
                        displayed.append(.rime(session, 0, first.suffix))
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
                displayed.append(.rime(selectedSession, 0, fuzzy.suffix))
                seen.insert(fuzzy.word)
                maxLocalCandidateLength = fuzzy.word.count
            }
            if words.count < limit {
                words.append(input)
                displayed.append(.literal)
                seen.insert(input)
            }
        }
        let initial = selectedSession == session ? first?.suffix : nil
        let remaining = limit - words.count
        guard remaining > 0, let filter = NativeCandidateRows(excluding: seen, batch: remaining) else { return words }
        readCandidates(selectedSession, limit: remaining, filter: filter) { word, index, suffix in
            displayed.append(.rime(selectedSession, index, index == 0 ? initial ?? suffix : suffix))
            words.append(word)
            maxLocalCandidateLength = max(maxLocalCandidateLength, word.count)
            return true
        }
        return words
    }

    /// Query only the requested actions, in batches. Keep the iterator buffer
    /// separate in time: no accepted row is decoded during these lookups.
    private func prefetchRemainders(_ indices: [Int], completeLimit: Int = .max) {
        guard !indices.isEmpty else { return }
        withUnsafeTemporaryAllocation(of: AIRimePreviewRow.self, capacity: min(indices.count, 128)) { rows in
            var count = 0, needed = completeLimit
            func flush() {
                guard count > 0 else { return }
                let inspected = ai_rime_preview_rows(rows.baseAddress, count, needed, &menuBuffer)
                for i in 0..<inspected {
                    let row = rows[i]
                    guard row.length >= 0 else { continue }
                    if row.length == 0 { needed -= 1 }
                    let suffix = row.length == 0 ? "" : String(decoding: UnsafeBufferPointer(
                        start: menuBuffer.bytes + row.offset, count: row.length), as: UTF8.self)
                    displayed[row.slot] = .rime(row.session, Int(row.index), suffix)
                }
                count = 0
            }
            for slot in indices {
                if needed == 0 { break }
                guard case .rime(let source, let index, let saved) = displayed[slot] else { continue }
                if let saved {
                    if saved.isEmpty { needed -= 1 }
                    continue
                }
                rows[count] = AIRimePreviewRow(session: source, index: Int32(index), slot: slot, offset: 0, length: -1)
                count += 1
                if count == rows.count { flush() }
            }
            flush()
        }
        if menuBuffer.capacity > 16384 {
            free(menuBuffer.bytes)
            menuBuffer = AIRimeBuffer()
        }
    }

    /// A snapshot is valid only while assembling the current menu. Reordering
    /// carries the suffix with its action. Public reads and selection always
    /// revalidate against the live session.
    private func menuRemainder(after index: Int) -> String? {
        guard displayed.indices.contains(index), case .rime(let source, let ordinal, let saved) = displayed[index]
        else { return remainder(after: index) }
        if let saved { return saved }
        guard let suffix = remainder(after: index) else { return nil }
        displayed[index] = .rime(source, ordinal, suffix)
        return suffix
    }

    #if AIME_CORE_CHECK
    func verifyMenuPreviews() -> Int {
        var verified = 0
        for i in displayed.indices {
            guard case .rime(_, _, let suffix?) = displayed[i] else { continue }
            precondition(menuRemainder(after: i) == suffix && remainder(after: i) == suffix)
            verified += 1
        }
        return verified
    }
    #endif

    /// Returns unconverted pinyin. Nil means the candidate is stale and must not be committed.
    func remainder(after index: Int) -> String? {
        guard displayed.indices.contains(index) else { return nil }
        if case .segment(let rest) = displayed[index] { return rest }
        guard case .rime(let source, let rimeIndex, let saved) = displayed[index] else { return "" }
        if replay != nil { return saved }
        let current = preview(session: source, index: rimeIndex)
        if source == englishSession, let menuSnapshot,
           current?.word != menuSnapshot.words[index] || current?.suffix != "" {
            // Never commit a different English completion at a stale ordinal.
            Self.englishPages.withLock { $0.removeAll(keepingCapacity: true) }
            return nil
        }
        return current?.suffix
    }

    private func preview(session: RimeSessionId, index: Int) -> (word: String, suffix: String)? {
        // librime returns false when the requested candidate is already highlighted.
        _ = api.highlight_candidate(session, index)
        var preview = ai_rime_preview()
        guard api.get_candidate_preview(session, &preview) != 0 else { return nil }
        defer { _ = api.free_candidate_preview(&preview) }
        guard let selected = preview.selected_text else { return nil }
        let remaining = preview.text_after_selection.map { String(cString: $0) } ?? ""
        let suffix = remaining.utf8.first == 39 ? String(remaining.drop(while: { $0 == "'" })) : remaining
        return (String(cString: selected), suffix)
    }

    func select(_ index: Int, learningAfter context: String? = nil) -> String? {
        if let page = replay {
            guard page.words.indices.contains(index), let covered = remainder(after: index) else { return nil }
            let words = candidates(for: page.input, limit: initialCandidateLimit, context: page.context,
                                   following: page.following, deferHints: true)
            guard words.indices.contains(index), words[index] == page.words[index],
                  remainder(after: index) == covered else {
                displayed.removeAll()
                endEdits()
                return nil
            }
        }
        guard let rest = remainder(after: index) else { return nil }
        endEdits()
        Self.selectionGeneration.withLock { $0 &+= 1 }
        switch displayed[index] {
        case .imported(let word), .completion(let word):
            try? lexicon?.learn(word)
        case .literal, .domain, .segment, .emoji, .radical, .expansion: break
        case .rime(let source, let rimeIndex, _):
            guard api.select_candidate(source, rimeIndex) != 0 else { return nil }
            if source == englishSession { Self.englishPages.withLock { $0.removeAll(keepingCapacity: true) } }
            var commit = ai_rime_commit()
            if api.get_commit(source, &commit) != 0 { _ = api.free_commit(&commit) }
        }
        if let context, rest.isEmpty, candidateSettings.neuralRerankEnabled,
           let menuSnapshot, menuSnapshot.words.indices.contains(index),
           exactChoice(at: index, term: menuSnapshot.words[index], code: lookupCode(for: menuSnapshot.input)) {
            try? lexicon?.recordContextChoice(after: context, term: menuSnapshot.words[index])
        }
        menuSnapshot = nil
        pendingHints = nil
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
        guard let resources = resourceRoot else { return nil }
        if let id = FuzzySchema.prebuiltID(settings, version: version, resources: resources) {
            compiledSchemas[settings] = id
            return id
        }
        guard let schema = FuzzySchema(settings: settings, version: version, resources: resources) else { return nil }
        let id = schema.id
        do {
            try deployFuzzy(schema, resources: resources, root: root)
            compiledSchemas[settings] = id
            return id
        } catch {
            retryAfter[settings] = ProcessInfo.processInfo.systemUptime + 30
            NSLog("AIME: 无法准备本次模糊音方案。")
            return nil
        }
    }

    private static func deployFuzzy(_ schema: FuzzySchema, resources: URL, root: URL) throws {
        let id = schema.id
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
        try schema.definition.write(to: source, atomically: true, encoding: .utf8)
        if let pair = schema.precompiled(in: resources) {
            // Keep the same locked, ready-last publication as a local deployment.
            try pair.config.write(to: outputs[0], options: .atomic)
            try pair.prism.write(to: outputs[1], options: .atomic)
        } else {
            guard rime_get_api().pointee.deploy_schema(source.path) != 0,
                  outputs.allSatisfy({ fm.fileExists(atPath: $0.path) }) else { throw POSIXError(.EIO) }
        }
        try Data().write(to: ready, options: .atomic)
    }
}

extension PinyinEngine {
    private static let abbreviations: Set<String> = {
        guard let root = resourceRoot else { return [] }
        if let words = CompiledLexicons.load(Set<String>.self, "english-abbreviations", in: root) { return words }
        guard let text = try? String(contentsOf: root.appendingPathComponent("en_dicts/en_ext.dict.yaml"), encoding: .utf8)
        else { return [] }
        return CompiledLexicons.abbreviations(text)
    }()

    /// Preserve a known acronym between full syllables only if the whole input cannot be full pinyin.
    private func recognizingAbbreviation(in raw: String) -> String {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 7, bytes.allSatisfy({ (97...122).contains($0) }) else { return raw }
        let (prefix, suffix) = Self.syllableTable.edges(bytes)
        guard !prefix[bytes.count] else { return raw }
        for i in 2..<(bytes.count - 4) where prefix[i] {
            for j in stride(from: min(i + 6, bytes.count - 2), through: i + 3, by: -1) where suffix[j] {
                let word = String(decoding: bytes[i..<j], as: UTF8.self)
                if Self.abbreviations.contains(word) {
                    return raw.prefix(i) + word.uppercased() + raw.dropFirst(j)
                }
            }
        }
        return raw
    }

    /// A scheduling hint only. An incomplete syllable can still be a valid
    /// abbreviation, so never use this to reject a local conversion.
    func endsOnSyllable(_ input: String) -> Bool {
        let boundary = input.lastIndex { !$0.isLowercase && $0 != ";" }
        let tail = input[(boundary.map { input.index(after: $0) } ?? input.startIndex)...]
        guard !tail.isEmpty else { return false }
        if candidateSettings.scheme.isShuangpin { return decoder?.decode(String(tail))?.isComplete == true }
        return Self.syllableTable.index?.covers(tail) == true
    }

    /// Keep the same Latin boundaries as ordinary candidates. Never send shuangpin keys as full pinyin.
    func sentenceSegments(_ input: String) -> [(text: String, literal: Bool)] {
        guard !input.isEmpty, input.utf8.count <= 192,
              candidateSettings.scheme.isShuangpin || !Self.isEnglishWord(input[...]) else { return [] }
        var parts = [(text: String, literal: Bool)]()
        let names = latinNames(in: input).names
        if !names.isEmpty {
            var cursor = input.startIndex
            func appendPinyin(until end: String.Index) {
                let code = input[cursor..<end].trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !code.isEmpty { parts.append((code, false)) }
            }
            for name in names {
                appendPinyin(until: name.range.lowerBound)
                parts.append((name.text, true))
                cursor = name.range.upperBound
            }
            appendPinyin(until: input.endIndex)
            return parts.contains(where: { !$0.literal }) ? parts : []
        }
        let expanded = candidateSettings.scheme.isShuangpin ? input : recognizingAbbreviation(in: input)
        var rest = expanded[...]
        while let first = rest.first {
            if first.isUppercase {
                let end = Self.latinEnd(in: rest, shuangpin: decoder)
                parts.append((String(rest[..<end]), true))
                rest = rest[end...]
            } else {
                let end = rest.firstIndex(where: \.isUppercase) ?? rest.endIndex
                let raw = String(rest[..<end])
                if candidateSettings.scheme.isShuangpin {
                    guard let decoded = decoder?.decode(raw), decoded.isComplete else { return [] }
                    parts.append((decoded.syllables.map(\.pinyin).joined(separator: "'"), false))
                } else {
                    parts.append((correctedPinyinForDecoding(raw), false))
                }
                rest = rest[end...]
            }
        }
        return parts.contains(where: { !$0.literal }) ? parts : []
    }
}
