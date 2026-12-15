import Foundation
import SQLite3

enum PinyinDictionary: String, CaseIterable, Hashable {
    case wanxiang

    var title: String {
        switch self {
        case .wanxiang: return "万象拼音（中英文词库）"
        }
    }
}

struct PinyinDomain: Hashable {
    let rawValue: String
    let title: String
    let entries: Int
}

struct PinyinCandidateSettings: Hashable {
    var dictionary: PinyinDictionary = .wanxiang
    var scheme: PinyinScheme = .quanpin
    var fuzzyMask = 0
    var fuzzyNaturalRank = false
    var domains: Set<PinyinDomain> = []
    var pageSize = 5
    var emojiEnabled = false
    var neuralRerankEnabled = true
    var pinyinCorrectionHintEnabled = true
    var offlineCorrectionEnabled = true
    var followupCorrectionEnabled = true
    var predictionEnabled = false
    static let predictionCounts = 1...20
    var predictionCount = 3
    var continuousPredictionEnabled = true

    var fuzzyGroups: [String] {
        PinyinLexicon.groups.enumerated().compactMap { fuzzyMask & (1 << $0.offset) != 0 ? $0.element : nil }
    }

    func matchesConversionSettings(_ other: PinyinCandidateSettings) -> Bool {
        dictionary == other.dictionary
            && scheme == other.scheme
            && fuzzyMask == other.fuzzyMask
            && fuzzyNaturalRank == other.fuzzyNaturalRank
            && domains == other.domains
            && neuralRerankEnabled == other.neuralRerankEnabled
            && offlineCorrectionEnabled == other.offlineCorrectionEnabled
    }
}

enum AppInputMode: String, Codable { case chinese, english }

struct AppInputRule: Equatable {
    let bundleID: String
    let name: String
    let mode: AppInputMode
}

enum BrowserMatchKind: String, Codable { case exact, regex }

struct BrowserSiteRule: Equatable, Codable {
    var kind: BrowserMatchKind
    var pattern: String
    var mode: AppInputMode
}

struct BrowserRules {
    var addressBarMode: AppInputMode?
    private(set) var sites: [BrowserSiteRule] = []
    private var matches: [(String) -> Bool] = []

    init() {}

    init(addressBarMode: AppInputMode?, sites: [BrowserSiteRule]) throws {
        self.addressBarMode = addressBarMode
        self.sites = sites
        matches = try sites.enumerated().map { index, rule in
            switch rule.kind {
            case .exact:
                guard let domain = Self.normalizedHost(rule.pattern) else {
                    throw PinyinDataError("第 \(index + 1) 条规则需要有效的主机名，例如 docs.example.com。")
                }
                return { $0 == domain }
            case .regex:
                guard !rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let regex = try? NSRegularExpression(pattern: rule.pattern, options: .caseInsensitive) else {
                    throw PinyinDataError("第 \(index + 1) 条规则的正则表达式为空或格式有误。")
                }
                return { host in
                    let range = NSRange(host.startIndex..., in: host)
                    // ICU periodically checks this callback during backtracking on user-written patterns.
                    let deadline = ContinuousClock.now + .milliseconds(10)
                    var found = false
                    regex.enumerateMatches(in: host, options: .reportProgress, range: range) { result, _, stop in
                        if result != nil { found = true }
                        if found || ContinuousClock.now >= deadline { stop.pointee = true }
                    }
                    return found
                }
            }
        }
    }

    func mode(forHost host: String) -> AppInputMode? {
        guard !matches.isEmpty, let domain = Self.normalizedHost(host),
              let index = matches.firstIndex(where: { $0(domain) }) else { return nil }
        return sites[index].mode
    }

    private static func normalizedHost(_ host: String) -> String? {
        if host.contains(":") {
            let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            var address = in6_addr()
            guard !literal.utf8.contains(0), inet_pton(AF_INET6, literal, &address) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        // URLComponents applies IDNA. Setting only the host keeps paths, ports and credentials out.
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        guard var domain = components.url?.host()?.lowercased(), !host.contains("[") else { return nil }
        if domain.hasSuffix(".") { domain.removeLast() }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard !domain.isEmpty, domain.utf8.count <= 253, labels.allSatisfy({
            $0.wholeMatch(of: #/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/#) != nil
        }) else { return nil }
        return domain
    }
}

extension Notification.Name {
    static let pinyinCandidateSettingsChanged = Notification.Name("io.github.tiancheng92.inputmethod.aime.candidateSettingsChanged")
    static let pinyinAppRulesChanged = Notification.Name("io.github.tiancheng92.inputmethod.aime.appRulesChanged")
}

struct PinyinWord: Hashable {
    let text: String
    let code: String
}

struct PersonalWordEntry: Equatable {
    let code: String
    let term: String
    let uses: Int
}

struct PendingWordEntry: Equatable {
    let code: String
    let term: String
    let confirmations: Int
}

struct PinyinMixedMatch {
    let range: Range<String.Index>
    let text: String
}

/// Locate written English runs in the stored reading so typed case can be kept at those offsets.
struct MixedDomainWord {
    let term: String
    let hasSpokenSymbol: Bool
    let boundaries: Set<Int>
    let runs: [(text: Range<String.Index>, code: Range<Int>)]

    init?(term: String, reading: String) {
        let parts = reading.split(separator: " ")
        var ends = [0]
        for part in parts { ends.append(ends.last! + part.utf8.count) }
        let englishRuns = term.ranges(of: #/[a-zA-Z]+(?:[-.][a-zA-Z]+)*/#)
        var runs = [(text: Range<String.Index>, code: Range<Int>)]()
        var next = 0
        for range in englishRuns {
            let letters = term[range].filter(\.isLetter).lowercased()
            guard let index = parts[next...].firstIndex(of: Substring(letters)) else { return nil }
            runs.append((range, ends[index]..<ends[index + 1]))
            next = index + 1
        }
        guard !runs.isEmpty, term.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return nil }
        self.term = term
        self.hasSpokenSymbol = term.utf8.contains { (48...57).contains($0) || $0 == 43 || $0 == 35 }
        self.boundaries = Set(ends)
        self.runs = runs
    }

    // Build-time metadata uses byte offsets, never process-local String.Index values.
    // One symbol flag, boundary count, sorted boundaries, then four bytes per
    // English run (term start/end in UTF-8, spelling start/end in ASCII).
    init?(term: String, codeLength: Int, layout: UnsafeBufferPointer<UInt8>) {
        guard layout.count >= 2, layout[0] <= 1 else { return nil }
        let first = 2 + Int(layout[1])
        guard first >= 4, first < layout.count, (layout.count - first).isMultiple(of: 4),
              layout[2] == 0, layout[first - 1] == codeLength else { return nil }
        let ends = layout[2..<first].map(Int.init)
        guard zip(ends, ends.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
        var runs = [(text: Range<String.Index>, code: Range<Int>)]()
        for i in stride(from: first, to: layout.count, by: 4) {
            let a = Int(layout[i]), b = Int(layout[i + 1])
            let x = Int(layout[i + 2]), y = Int(layout[i + 3])
            guard a < b, b <= term.utf8.count, x < y, y <= codeLength,
                  let start = term.utf8.index(term.utf8.startIndex, offsetBy: a).samePosition(in: term),
                  let end = term.utf8.index(term.utf8.startIndex, offsetBy: b).samePosition(in: term),
                  start >= (runs.last?.text.upperBound ?? term.startIndex) else { return nil }
            runs.append((start..<end, x..<y))
        }
        self.term = term
        self.runs = runs
        self.boundaries = Set(ends)
        self.hasSpokenSymbol = layout[0] == 1
    }

    func rendering(_ bytes: ArraySlice<UInt8>, syllables: Set<Substring>) -> String? {
        var rendered = "", cursor = term.startIndex, distinct = hasSpokenSymbol
        for run in runs {
            let spelling = bytes[(bytes.startIndex + run.code.lowerBound)..<(bytes.startIndex + run.code.upperBound)]
            let explicit = spelling.contains(where: { (65...90).contains($0) })
            let original = term[run.text]
            // A lower-case pinyin syllable such as "ai" alone cannot establish an English boundary.
            distinct = distinct || explicit || (spelling.count >= 2 && !syllables.contains(Substring(original.lowercased())))
            rendered += term[cursor..<run.text.lowerBound]
            rendered += explicit && spelling.count == original.utf8.count ? String(decoding: spelling, as: UTF8.self) : String(original)
            cursor = run.text.upperBound
        }
        return distinct ? rendered + term[cursor...] : nil
    }
}

struct PinyinImportPreview {
    var words = [PinyinWord]()
    var duplicates = 0
    var invalidLines = [Int]()
}

struct PinyinDataError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The engine and the settings window open separate connections to the same user database.
final class PinyinLexicon {
    static let settingsURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIME/settings.sqlite3")
    static let bundledDomains = Bundle.main.resourceURL?.appendingPathComponent("Rime/domain-lexicons.sqlite3")
    let databaseURL: URL
    private var db: OpaquePointer?
    private var domainDB: OpaquePointer?
    private var systemWords: OpaquePointer?
    private var aiSyllables = Set<String>()
    private(set) var availableDomains = [PinyinDomain]()
    private var domainsByID = [String: PinyinDomain]()
    private var dataVersionStmt: OpaquePointer?
    private var wordVersionStmt: OpaquePointer?
    private var domainWordStmt: OpaquePointer?
    private var mixedRowsStmt: OpaquePointer?
    private var cachedCandidateSettings: (version: Int64, value: PinyinCandidateSettings)?
    private var cachedPersonalIndex: (version: Int64, value: PersonalWordIndex)?
    private typealias MixedRow = (domain: PinyinDomain, code: [UInt8], word: MixedDomainWord)
    private var hasMixedIndex = false
    private var mixedByPrefix = [String: [MixedRow]]()
    private var habitWrites = 0

    final class PersonalWordIndex {
        /// Entries are shared by every bucket, so a use count changed in place reorders all of them consistently.
        final class Entry {
            let word: PinyinWord
            let codeLen: Int
            /// Insertion order: breaks ties between equal use counts, like `ORDER BY uses DESC, rowid`.
            let order: Int
            fileprivate(set) var uses: Int

            init(word: PinyinWord, uses: Int, order: Int) {
                self.word = word
                self.uses = uses
                self.order = order
                codeLen = word.code.utf8.count
            }

            /// Whether this entry ranks ahead of `other`: more uses first, then the earlier entry.
            func precedes(_ other: Entry) -> Bool { uses != other.uses ? uses > other.uses : order < other.order }
        }

        private(set) var entries: [Entry]
        // The native IDs keep the original order when a learn reorders entries.
        private let slots: [Entry]
        private let exactIndex: NativePersonalIndex?
        private var fuzzyIndex: NativePersonalIndex?
        private(set) var rankRevision: UInt64 = 0
        var abbreviationCache: (scheme: PinyinScheme, index: NativeAbbreviationIndex)?
        let hasPrefixEntries: Bool
        /// Chinese words of three or more characters by their first two characters, for continuations.
        private(set) lazy var byOpening: [String: [Entry]] = {
            var map = [String: [Entry]]()
            for entry in entries where entry.word.text.count >= 3
                && entry.word.text.unicodeScalars.allSatisfy(\.properties.isIdeographic) {
                map[String(entry.word.text.prefix(2)), default: []].append(entry)
            }
            return map
        }()

        /// `words` most used first.
        init(words: [(word: PinyinWord, uses: Int, order: Int)]) {
            var list = [Entry]()
            list.reserveCapacity(words.count)
            var anyPrefix = false
            for item in words {
                let entry = Entry(word: item.word, uses: item.uses, order: item.order)
                list.append(entry)
                if entry.codeLen >= 4 && item.word.text.count >= 2 { anyPrefix = true }
            }
            entries = list
            // A blank legacy reading cannot be typed, but remains visible in settings.
            slots = list.contains { $0.codeLen == 0 } ? list.filter { $0.codeLen > 0 } : list
            exactIndex = NativePersonalIndex(entries: slots)
            hasPrefixEntries = anyPrefix
        }

        private func nativeIndex(mask: Int) -> NativePersonalIndex? {
            guard mask != 0 else { return exactIndex }
            guard let exactIndex else { return nil }
            if fuzzyIndex?.mask != mask {
                fuzzyIndex = NativePersonalIndex(deriving: exactIndex, mask: mask)
            }
            return fuzzyIndex
        }

        func tails(_ spelling: [UInt8], offsets: [UInt32], complete: Bool, mask: Int) -> [NativePersonalIndex.Tail] {
            let folded = mask == 0 ? nil : nativeIndex(mask: mask)
            guard let result = exactIndex?.tails(spelling: spelling, offsets: offsets, complete: complete,
                                                fuzzy: folded, slots: slots, rerank: rankRevision != 0) else {
                NSLog("AIME: 个人词尾段查询失败")
                return []
            }
            return result
        }

        private func matches(_ key: String, mask: Int, mode: PersonalLookup) -> [Entry] {
            guard !key.isEmpty else { return [] }
            guard var result = nativeIndex(mask: mask)?.matches(for: key, mode: mode, slots: slots) else {
                NSLog("AIME: 个人词索引查询失败")
                return []
            }
            #if AIME_CORE_CHECK
            PersonalIndexAudit.record(mode)
            #endif
            // A learn can change the order of equal readings, but must preserve
            // the traversal order between distinct codes.
            guard rankRevision != 0, result.count > 1 else { return result }
            if mode == .exact { return result.sorted { $0.precedes($1) } }
            var start = 0
            while start < result.count {
                let code = PinyinLexicon.fuzzyCanonical(result[start].word.code, mask: mask)
                var end = start + 1
                while end < result.count && PinyinLexicon.fuzzyCanonical(result[end].word.code, mask: mask) == code {
                    end += 1
                }
                if end > start + 1 { result[start..<end].sort { $0.precedes($1) } }
                start = end
            }
            return result
        }

        func bucket(_ key: String, mask: Int = 0) -> [Entry]? {
            let hits = matches(key, mask: mask, mode: .exact)
            return hits.isEmpty ? nil : hits
        }

        func completions(_ key: String, mask: Int, visit: (String, Entry) -> Void) {
            for entry in matches(key, mask: mask, mode: .completions) {
                visit(PinyinLexicon.fuzzyCanonical(entry.word.code, mask: mask), entry)
            }
        }

        func prefixes(_ input: String, mask: Int, visit: (String, Entry) -> Bool) {
            for entry in matches(input, mask: mask, mode: .prefixes) {
                let code = PinyinLexicon.fuzzyCanonical(entry.word.code, mask: mask)
                // Rust's four-byte minimum also admits shorter non-ASCII legacy readings.
                guard code.count >= 4 else { continue }
                if !visit(code, entry) { return }
            }
        }

        fileprivate static func lowerBound(_ count: Int, precedes: (Int) -> Bool) -> Int {
            var low = 0, high = count
            while low < high {
                let mid = (low + high) / 2
                if precedes(mid) { low = mid + 1 } else { high = mid }
            }
            return low
        }

        /// Counts one more use of a word and moves it within every list it belongs to. Returns false when the
        /// word is not indexed, so the caller reloads instead.
        func noteUse(of word: PinyinWord) -> Bool {
            guard let entry = bucket(word.code)?.first(where: { $0.word.text == word.text }) else { return false }
            let from = Self.lowerBound(entries.count) { entries[$0].precedes(entry) }
            guard from < entries.count, entries[from] === entry else { return false }
            entry.uses += 1
            // A higher count only ever moves the entry forward.
            guard from > 0, entry.precedes(entries[from - 1]) else { return true }
            let to = Self.lowerBound(from) { entries[$0].precedes(entry) }
            entries.remove(at: from)
            entries.insert(entry, at: to)
            rankRevision &+= 1
            return true
        }
    }

    init(url: URL, domainDatabaseURL: URL? = PinyinLexicon.bundledDomains) throws {
        databaseURL = url.standardizedFileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw PinyinDataError("无法打开本机词库。")
        }
        sqlite3_busy_timeout(db, 1500)
        try run("CREATE TABLE IF NOT EXISTS pinyin_options (name TEXT PRIMARY KEY, enabled INTEGER NOT NULL)")
        try run("CREATE TABLE IF NOT EXISTS pinyin_preferences (name TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try run("""
            CREATE TABLE IF NOT EXISTS app_input_rules (
                bundle_id TEXT PRIMARY KEY COLLATE NOCASE, name TEXT NOT NULL,
                mode TEXT NOT NULL CHECK(mode IN ('chinese','english'))
            )
            """)
        try run("CREATE TABLE IF NOT EXISTS pinyin_words (code TEXT NOT NULL, term TEXT NOT NULL, uses INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(code, term))")
        // Usage statistics share this database. Only committed word changes affect the index, across all connections.
        for event in ["INSERT", "DELETE", "UPDATE"] {
            let changed = event == "UPDATE"
                ? "WHEN OLD.code != NEW.code OR OLD.term != NEW.term OR OLD.uses != NEW.uses OR OLD.rowid != NEW.rowid" : ""
            try run("""
                CREATE TRIGGER IF NOT EXISTS pinyin_words_\(event) AFTER \(event) ON pinyin_words \(changed)
                BEGIN
                    INSERT INTO pinyin_preferences(name,value) VALUES('personal_words_version',1)
                    ON CONFLICT(name) DO UPDATE SET value=value+1;
                END
                """)
        }
        try run("CREATE TABLE IF NOT EXISTS pinyin_word_confirmations (code TEXT NOT NULL, term TEXT NOT NULL, confirmations INTEGER NOT NULL, PRIMARY KEY(code,term)) WITHOUT ROWID")
        // Learned next words: what the user chose or typed right after a commit. Local only, never sent anywhere.
        try run("CREATE TABLE IF NOT EXISTS prediction_habits (previous TEXT NOT NULL, next TEXT NOT NULL, uses INTEGER NOT NULL, updated INTEGER NOT NULL, PRIMARY KEY(previous,next)) WITHOUT ROWID")
        try run("""
            CREATE TABLE IF NOT EXISTS ai_word_forms (
                spelling TEXT NOT NULL COLLATE NOCASE, form TEXT NOT NULL,
                confirmations INTEGER NOT NULL, counterexamples INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(spelling,form)
            ) WITHOUT ROWID
            """)
        if let root = domainDatabaseURL?.deletingLastPathComponent() {
            if let spelling = CompiledLexicons.spelling(in: root) {
                aiSyllables = spelling.syllables
            } else if let list = try? String(contentsOf: root.appendingPathComponent("syllables.txt"), encoding: .utf8) {
                aiSyllables = Set(list.split(whereSeparator: \.isWhitespace).map(String.init))
            }
        }
        if let url = domainDatabaseURL?.deletingLastPathComponent().appendingPathComponent("system-words.sqlite3"),
           sqlite3_open_v2(url.path, &systemWords, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            sqlite3_close(systemWords)
            systemWords = nil
        }
        if let domainDatabaseURL,
           sqlite3_open_v2(domainDatabaseURL.path, &domainDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
            do {
                hasMixedIndex = sqlite3_table_column_metadata(domainDB, nil, "aime_mixed_v1", "layout",
                                                               nil, nil, nil, nil, nil) == SQLITE_OK
                try run("SELECT slug,title,entries FROM domains ORDER BY rowid", on: domainDB) { row in
                    let domain = PinyinDomain(rawValue: String(cString: sqlite3_column_text(row, 0)),
                                              title: String(cString: sqlite3_column_text(row, 1)),
                                              entries: Int(sqlite3_column_int64(row, 2)))
                    availableDomains.append(domain)
                    domainsByID[domain.rawValue] = domain
                }
            } catch {
                availableDomains.removeAll()
                domainsByID.removeAll()
                NSLog("AIME: 无法读取专业词库目录。")
            }
        }
    }
    deinit {
        sqlite3_finalize(dataVersionStmt)
        sqlite3_finalize(wordVersionStmt)
        sqlite3_finalize(domainWordStmt)
        sqlite3_finalize(mixedRowsStmt)
        sqlite3_close(systemWords)
        sqlite3_close(domainDB)
        sqlite3_close(db)
    }

    private func version(_ sql: String, statement: inout OpaquePointer?) throws -> Int64 {
        if statement == nil {
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw PinyinDataError(String(cString: sqlite3_errmsg(db)))
            }
        }
        defer { sqlite3_reset(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw PinyinDataError(String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func personalWordsVersion() throws -> Int64 {
        try version("SELECT COALESCE((SELECT value FROM pinyin_preferences WHERE name='personal_words_version'),0)",
                    statement: &wordVersionStmt)
    }

    func personalWordIndex() throws -> PersonalWordIndex {
        let revision = try personalWordsVersion()
        if let cachedPersonalIndex, cachedPersonalIndex.version == revision { return cachedPersonalIndex.value }
        var words = [(word: PinyinWord, uses: Int, order: Int)]()
        try run("SELECT code, term, uses, rowid FROM pinyin_words ORDER BY uses DESC, rowid") { row in
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            words.append((PinyinWord(text: term, code: code), Int(sqlite3_column_int64(row, 2)), Int(sqlite3_column_int64(row, 3))))
        }
        let index = PersonalWordIndex(words: words)
        cachedPersonalIndex = (revision, index)
        return index
    }

    static let initials = ["z/zh", "c/ch", "s/sh", "n/l", "f/h", "f/hu"]
    static let finals = ["an/ang", "en/eng", "in/ing", "ian/iang", "uan/uang"]
    // SQLite stores these names. The engine uses their indices as mask bits.
    static let groups = initials + finals

    func candidateSettings() throws -> PinyinCandidateSettings {
        let revision = try version("PRAGMA data_version", statement: &dataVersionStmt)
        if let cachedCandidateSettings, cachedCandidateSettings.version == revision { return cachedCandidateSettings.value }
        var result = PinyinCandidateSettings()
        try run("""
            SELECT name, value FROM pinyin_preferences WHERE name IN (
                'system_dictionary','input_scheme','candidate_page_size','emoji_enabled','fuzzy_natural_rank',
                'neural_rerank_enabled','pinyin_correction_hint_enabled','offline_correction_enabled',
                'followup_correction_enabled','prediction_enabled','prediction_count','continuous_prediction_enabled')
            UNION ALL SELECT 'option', name FROM pinyin_options WHERE enabled=1
            """) { row in
            let key = String(cString: sqlite3_column_text(row, 0))
            let value = String(cString: sqlite3_column_text(row, 1))
            if key == "system_dictionary" {
                result.dictionary = PinyinDictionary(rawValue: value) ?? .wanxiang
            } else if key == "input_scheme" {
                result.scheme = PinyinScheme(rawValue: value) ?? .quanpin
            } else if key == "candidate_page_size" {
                if let count = Int(value), (1...9).contains(count) { result.pageSize = count }
            } else if key == "emoji_enabled" {
                result.emojiEnabled = value == "1"
            } else if key == "fuzzy_natural_rank" {
                result.fuzzyNaturalRank = value == "1"
            } else if key == "neural_rerank_enabled" {
                result.neuralRerankEnabled = value != "0"
            } else if key == "pinyin_correction_hint_enabled" {
                result.pinyinCorrectionHintEnabled = value != "0"
            } else if key == "offline_correction_enabled" {
                result.offlineCorrectionEnabled = value != "0"
            } else if key == "followup_correction_enabled" {
                result.followupCorrectionEnabled = value != "0"
            } else if key == "prediction_enabled" {
                result.predictionEnabled = value == "1"
            } else if key == "prediction_count" {
                if let count = Int(value), PinyinCandidateSettings.predictionCounts.contains(count) { result.predictionCount = count }
            } else if key == "continuous_prediction_enabled" {
                result.continuousPredictionEnabled = value != "0"
            } else if value.hasPrefix("domain."), let domain = domainsByID[String(value.dropFirst("domain.".count))] {
                result.domains.insert(domain)
            } else if let index = Self.groups.firstIndex(of: value) {
                result.fuzzyMask |= 1 << index
            }
        }
        cachedCandidateSettings = (revision, result)
        return result
    }

    func fuzzyMask() throws -> Int { try candidateSettings().fuzzyMask }

    func selectedDictionary() throws -> PinyinDictionary { try candidateSettings().dictionary }

    func candidatePageSize() throws -> Int { try candidateSettings().pageSize }

    func learningThreshold() throws -> Int {
        var count = 3
        try run("SELECT value FROM pinyin_preferences WHERE name='learning_threshold'") { row in
            if let value = Int(String(cString: sqlite3_column_text(row, 0))), value > 0 { count = value }
        }
        return count
    }

    func setLearningThreshold(_ count: Int) throws {
        guard count > 0 else { throw PinyinDataError("上屏次数必须为正整数。") }
        try setPreference("learning_threshold", String(count))
    }

    func setDictionary(_ dictionary: PinyinDictionary) throws {
        try setPreference("system_dictionary", dictionary.rawValue)
        notify(.pinyinCandidateSettingsChanged)
    }

    func setScheme(_ scheme: PinyinScheme) throws {
        try setPreference("input_scheme", scheme.rawValue)
        notify(.pinyinCandidateSettingsChanged)
    }

    func setCandidatePageSize(_ count: Int) throws {
        guard (1...9).contains(count) else { throw PinyinDataError("每页可显示 1 到 9 个候选词。") }
        try setPreference("candidate_page_size", String(count))
        notify(.pinyinCandidateSettingsChanged)
    }

    func setEmojiEnabled(_ enabled: Bool) throws {
        try setPreference("emoji_enabled", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    func setFuzzyNaturalRank(_ enabled: Bool) throws {
        try setPreference("fuzzy_natural_rank", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    func setNeuralRerankEnabled(_ enabled: Bool) throws {
        try setPreference("neural_rerank_enabled", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    func setPinyinCorrectionHintEnabled(_ enabled: Bool) throws {
        try setPreference("pinyin_correction_hint_enabled", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    func setOfflineCorrectionEnabled(_ enabled: Bool) throws {
        try setPreference("offline_correction_enabled", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    func setFollowupCorrectionEnabled(_ enabled: Bool) throws {
        try setPreference("followup_correction_enabled", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    func setPredictionEnabled(_ enabled: Bool) throws {
        try setPreference("prediction_enabled", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    func setPredictionCount(_ count: Int) throws {
        guard PinyinCandidateSettings.predictionCounts.contains(count) else { throw PinyinDataError("预测数量须为 1 到 20。") }
        try setPreference("prediction_count", String(count))
        notify(.pinyinCandidateSettingsChanged)
    }

    static let maxPredictionHabits = 20_000

    /// The context a learned next word follows: the trailing Chinese characters of the previous commit.
    /// A word of up to four characters is its own key; a longer commit keys on its last two characters.
    static func predictionKey(after text: String) -> String? {
        let run = String(String.UnicodeScalarView(text.unicodeScalars.reversed().prefix { $0.properties.isIdeographic }.reversed()))
        guard !run.isEmpty else { return nil }
        return run.count <= 4 ? run : String(run.suffix(2))
    }

    static func isPredictableWord(_ text: String) -> Bool {
        (2...6).contains(text.count) && text.unicodeScalars.allSatisfy(\.properties.isIdeographic)
    }

    /// `weight` 2 for an accepted prediction (offered from then on), 1 for a word typed right after a commit
    /// (offered from the second time).
    @discardableResult
    func recordPredictionHabit(after previous: String, next: String, weight: Int) throws -> String? {
        guard weight > 0, let key = Self.predictionKey(after: previous), Self.isPredictableWord(next) else { return nil }
        try run("""
            INSERT INTO prediction_habits(previous,next,uses,updated) VALUES(?,?,?,?)
            ON CONFLICT(previous,next) DO UPDATE SET uses=uses+excluded.uses, updated=excluded.updated
            """, [key, next, String(weight), String(Int(Date().timeIntervalSince1970))])
        habitWrites += 1
        if habitWrites % 100 == 0 { try prunePredictionHabits() }
        return key
    }

    /// Move only this commit's contribution. Do not recreate a habit cleared while
    /// the suggestion was visible, or erase earlier intentional uses of the pair.
    func correctPredictionHabits(from original: String, to corrected: String, before: String?, after: String?) throws {
        guard before != nil || after != nil else { return }
        func move(_ previous: String, _ next: String, to newPrevious: String, _ newNext: String) throws {
            guard let key = Self.predictionKey(after: previous), Self.isPredictableWord(next) else { return }
            try run("UPDATE prediction_habits SET uses=uses-1 WHERE previous=? AND next=? AND uses>0", [key, next])
            guard sqlite3_changes(db) == 1 else { return }
            try run("DELETE FROM prediction_habits WHERE previous=? AND next=? AND uses=0", [key, next])
            try recordPredictionHabit(after: newPrevious, next: newNext, weight: 1)
        }
        try run("BEGIN IMMEDIATE")
        do {
            if let before { try move(before, original, to: before, corrected) }
            if let after { try move(original, after, to: corrected, after) }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    /// Keep the store bounded: forget the least used, oldest pairs first.
    func prunePredictionHabits(keeping limit: Int = PinyinLexicon.maxPredictionHabits) throws {
        try run("""
            DELETE FROM prediction_habits WHERE (previous,next) IN (
                SELECT previous,next FROM prediction_habits ORDER BY uses ASC, updated ASC
                LIMIT max(0, (SELECT count(*) FROM prediction_habits) - ?))
            """, [String(limit)])
    }

    func predictionHabits(after previous: String, limit: Int) throws -> [String] {
        guard limit > 0, let key = Self.predictionKey(after: previous) else { return [] }
        var words = [String]()
        try run("SELECT next FROM prediction_habits WHERE previous=? AND uses>=2 ORDER BY uses DESC, updated DESC, next LIMIT ?",
                [key, String(limit)]) { row in words.append(String(cString: sqlite3_column_text(row, 0))) }
        return words
    }

    /// The rest of personal words that the end of `context` begins with, two characters or more of it:
    /// after 乔丹, 之石 for 乔丹之石. Longer overlaps first, then the most used.
    func personalContinuations(after context: String, limit: Int) throws -> [String] {
        guard limit > 0 else { return [] }
        let run = Array(String(String.UnicodeScalarView(context.unicodeScalars.reversed()
            .prefix { $0.properties.isIdeographic }.prefix(8).reversed())))
        guard run.count >= 2 else { return [] }
        let index = try personalWordIndex()
        var result = [String](), seen = Set<String>()
        for overlap in stride(from: run.count, through: 2, by: -1) where result.count < limit {
            let typed = String(run.suffix(overlap))
            let found = (index.byOpening[String(typed.prefix(2))] ?? [])
                .filter { $0.word.text.count > overlap && $0.word.text.hasPrefix(typed) }
                .sorted { $0.precedes($1) }
            for entry in found where result.count < limit {
                let rest = String(entry.word.text.dropFirst(overlap))
                if seen.insert(rest).inserted { result.append(rest) }
            }
        }
        return result
    }

    func predictionHabitCount() throws -> Int {
        var count = 0
        try run("SELECT count(*) FROM prediction_habits") { row in count = Int(sqlite3_column_int64(row, 0)) }
        return count
    }

    @discardableResult
    func clearPredictionHabits() throws -> Int {
        let count = try predictionHabitCount()
        try run("DELETE FROM prediction_habits")
        return count
    }

    func setContinuousPredictionEnabled(_ enabled: Bool) throws {
        try setPreference("continuous_prediction_enabled", enabled ? "1" : "0")
        notify(.pinyinCandidateSettingsChanged)
    }

    private func setPreference(_ name: String, _ value: String) throws {
        try run("""
            INSERT INTO pinyin_preferences(name,value) VALUES(?,?)
            ON CONFLICT(name) DO UPDATE SET value=excluded.value
            """, [name, value])
        cachedCandidateSettings = nil
    }

    func appRules() throws -> [AppInputRule] {
        var rules = [AppInputRule]()
        try run("SELECT bundle_id,name,mode FROM app_input_rules ORDER BY name COLLATE NOCASE,bundle_id") { row in
            if let mode = AppInputMode(rawValue: String(cString: sqlite3_column_text(row, 2))) {
                rules.append(AppInputRule(bundleID: String(cString: sqlite3_column_text(row, 0)),
                                          name: String(cString: sqlite3_column_text(row, 1)), mode: mode))
            }
        }
        return rules
    }

    func inputModes(for bundleID: String?) throws -> (rule: AppInputMode?, defaultMode: AppInputMode) {
        var modes: (rule: AppInputMode?, defaultMode: AppInputMode) = (nil, .chinese)
        try run("""
            SELECT (SELECT mode FROM app_input_rules WHERE bundle_id=NULLIF(?, '')),
                   (SELECT value FROM pinyin_preferences WHERE name='default_input_mode')
            """, [bundleID ?? ""]) { row in
            modes.rule = sqlite3_column_text(row, 0).flatMap { AppInputMode(rawValue: String(cString: $0)) }
            modes.defaultMode = sqlite3_column_text(row, 1).flatMap { AppInputMode(rawValue: String(cString: $0)) } ?? .chinese
        }
        return modes
    }

    func appInputMode(bundleID: String) throws -> AppInputMode? { try inputModes(for: bundleID).rule }

    func defaultInputMode() throws -> AppInputMode { try inputModes(for: nil).defaultMode }

    func setDefaultInputMode(_ mode: AppInputMode) throws {
        try setPreference("default_input_mode", mode.rawValue)
        notify(.pinyinAppRulesChanged)
    }

    func terminalInputMode() throws -> AppInputMode? {
        var mode: AppInputMode?
        try run("SELECT value FROM pinyin_preferences WHERE name='terminal_input_mode'") { row in
            mode = AppInputMode(rawValue: String(cString: sqlite3_column_text(row, 0)))
        }
        return mode
    }

    func setTerminalInputMode(_ mode: AppInputMode?) throws {
        if let mode { try setPreference("terminal_input_mode", mode.rawValue) }
        else { try run("DELETE FROM pinyin_preferences WHERE name='terminal_input_mode'") }
        notify(.pinyinAppRulesChanged)
    }

    enum TerminalCompletionTrigger: String, Equatable, Sendable {
        case tab, automatic
    }

    struct TerminalCompletionSettings: Equatable, Sendable {
        var enabled = false
        var localResources = false
        var trigger: TerminalCompletionTrigger = .tab
    }

    func terminalCompletionSettings() throws -> TerminalCompletionSettings {
        var settings = TerminalCompletionSettings()
        try run("""
            SELECT name,value FROM pinyin_preferences
            WHERE name IN ('terminal_completion','terminal_local_resources','terminal_completion_trigger')
            """) { row in
            let value = String(cString: sqlite3_column_text(row, 1))
            switch String(cString: sqlite3_column_text(row, 0)) {
            case "terminal_completion": settings.enabled = value == "1"
            case "terminal_local_resources": settings.localResources = value == "1"
            case "terminal_completion_trigger": settings.trigger = TerminalCompletionTrigger(rawValue: value) ?? .tab
            default: break
            }
        }
        return settings
    }

    func setTerminalCompletion(_ enabled: Bool) throws {
        try setPreference("terminal_completion", enabled ? "1" : "0")
        notify(.pinyinAppRulesChanged)
    }

    func setTerminalCompletionTrigger(_ trigger: TerminalCompletionTrigger) throws {
        try setPreference("terminal_completion_trigger", trigger.rawValue)
        notify(.pinyinAppRulesChanged)
    }

    func setTerminalLocalResources(_ enabled: Bool) throws {
        try setPreference("terminal_local_resources", enabled ? "1" : "0")
        notify(.pinyinAppRulesChanged)
    }

    func setAppRule(_ rule: AppInputRule) throws {
        guard !rule.bundleID.isEmpty, !rule.name.isEmpty,
              rule.bundleID.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              rule.bundleID.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PinyinDataError("无法识别应用的标识或名称。")
        }
        try run("""
            INSERT INTO app_input_rules(bundle_id,name,mode) VALUES(?,?,?)
            ON CONFLICT(bundle_id) DO UPDATE SET name=excluded.name, mode=excluded.mode
            """, [rule.bundleID, rule.name, rule.mode.rawValue])
        notify(.pinyinAppRulesChanged)
    }

    func removeAppRule(bundleID: String) throws {
        try run("DELETE FROM app_input_rules WHERE bundle_id=?", [bundleID])
        notify(.pinyinAppRulesChanged)
    }

    func browserRules() throws -> BrowserRules {
        var addressMode: AppInputMode?
        var sites: [BrowserSiteRule] = []
        var encoded: Data?
        try run("""
            SELECT name,value FROM pinyin_preferences
            WHERE name IN ('browser_address_mode', 'browser_site_rules')
            """) { row in
            let name = String(cString: sqlite3_column_text(row, 0))
            let value = String(cString: sqlite3_column_text(row, 1))
            if name == "browser_address_mode" { addressMode = AppInputMode(rawValue: value) }
            else { encoded = Data(value.utf8) }
        }
        if let encoded { sites = try JSONDecoder().decode([BrowserSiteRule].self, from: encoded) }
        return try BrowserRules(addressBarMode: addressMode, sites: sites)
    }

    func setBrowserAddressMode(_ mode: AppInputMode?) throws {
        if let mode { try setPreference("browser_address_mode", mode.rawValue) }
        else { try run("DELETE FROM pinyin_preferences WHERE name='browser_address_mode'") }
        notify(.pinyinAppRulesChanged)
    }

    func setBrowserSites(_ rules: [BrowserSiteRule], replacing expected: [BrowserSiteRule]? = nil) throws {
        _ = try BrowserRules(addressBarMode: nil, sites: rules)
        let encoded = String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)
        try run("BEGIN IMMEDIATE")
        do {
            if let expected, try browserRules().sites != expected {
                throw PinyinDataError("网站规则已在其他窗口更新，请重新载入后再操作。")
            }
            try setPreference("browser_site_rules", encoded)
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        notify(.pinyinAppRulesChanged)
    }

    private func notify(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(name, object: databaseURL.path,
                                                                      userInfo: nil, deliverImmediately: true)
    }

    func setFuzzy(_ group: String, enabled: Bool) throws {
        guard Self.groups.contains(group) else { throw PinyinDataError("未知模糊音音组。") }
        try setOption(group, enabled: enabled)
        notify(.pinyinCandidateSettingsChanged)
    }

    func setDomain(_ domain: PinyinDomain, enabled: Bool) throws {
        try setOption("domain." + domain.rawValue, enabled: enabled)
        notify(.pinyinCandidateSettingsChanged)
    }

    static let mixedSourceSQL = """
        SELECT domain,code,term,reading FROM terms
        WHERE code >= ? AND code < ? AND term GLOB '*[A-Za-z]*'
        ORDER BY length(code) DESC, (term GLOB '*[A-Z]*') DESC, weight DESC,term
        """

    private func mixedRows(prefix: String, in domainDB: OpaquePointer) throws -> [MixedRow] {
        if let cached = mixedByPrefix[prefix] { return cached }
        var rows = [MixedRow]()
        if mixedRowsStmt == nil {
            let prepared = "SELECT domain,code,term,reading,layout FROM aime_mixed_v1 WHERE prefix=? ORDER BY ordinal"
            mixedRowsStmt = try prepare(hasMixedIndex ? prepared : Self.mixedSourceSQL, on: domainDB)
        }
        guard let mixedRowsStmt else { return [] }
        try run(mixedRowsStmt, hasMixedIndex ? [prefix] : [prefix, prefix + "{"]) { row in
            guard let domain = domainsByID[String(cString: sqlite3_column_text(row, 0))] else { return }
            let code = Array(String(cString: sqlite3_column_text(row, 1)).utf8)
            let term = String(cString: sqlite3_column_text(row, 2))
            var compiled: MixedDomainWord?
            if hasMixedIndex, let data = sqlite3_column_blob(row, 4) {
                let layout = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self),
                                                 count: Int(sqlite3_column_bytes(row, 4)))
                compiled = MixedDomainWord(term: term, codeLength: code.count, layout: layout)
            }
            // Older bundles derive run offsets from the reading. Reject
            // inconsistent entries before rendering a slice of the typed keys.
            guard let word = compiled ?? MixedDomainWord(term: term, reading: String(cString: sqlite3_column_text(row, 3))),
                  word.runs.allSatisfy({ $0.code.upperBound <= code.count })
            else { return }
            rows.append((domain, code, word))
        }
        mixedByPrefix[prefix] = rows
        return rows
    }

    func mixedMatches(in input: String, enabled: Set<PinyinDomain>, syllables: Set<Substring>) throws -> [PinyinMixedMatch] {
        guard !enabled.isEmpty, input.utf8.count >= 3, let domainDB else { return [] }
        var original = [UInt8](), positions = [String.Index](), separators = Set<Int>()
        for i in input.indices {
            if input[i] == "'" {
                guard separators.insert(original.count).inserted else { return [] }
            } else {
                guard let byte = input[i].asciiValue else { return [] }
                original.append(byte)
                positions.append(i)
            }
        }
        let lower = original.map { (65...90).contains($0) ? $0 + 32 : $0 }
        guard lower.count >= 3 else { return [] }
        // Overlapping terms can start earlier yet cover less, e.g. 川H before HTTPS证书.
        var coverage = Array(repeating: 0, count: lower.count + 1)
        var choices = [Int: (end: Int, text: String)]()
        for i in (0...(lower.count - 3)).reversed() {
            coverage[i] = coverage[i + 1]
            let key = String(decoding: lower[i..<i+3], as: UTF8.self)
            for row in try mixedRows(prefix: key, in: domainDB) {
                let end = i + row.code.count
                guard end <= lower.count, lower[i..<end].elementsEqual(row.code),
                      enabled.contains(row.domain) else { continue }
                let score = row.code.count + coverage[end]
                guard score > coverage[i] || (score == coverage[i] && choices[i] == nil),
                      separators.allSatisfy({ $0 <= i || $0 >= end || row.word.boundaries.contains($0 - i) }),
                      let text = row.word.rendering(original[i..<end], syllables: syllables) else { continue }
                choices[i] = (end, text)
                coverage[i] = score
            }
        }
        var matches = [PinyinMixedMatch](), position = 0
        while position < lower.count {
            if let choice = choices[position] {
                let range = positions[position]..<input.index(after: positions[choice.end - 1])
                matches.append(PinyinMixedMatch(range: range, text: choice.text))
                position = choice.end
            } else { position += 1 }
        }
        return matches
    }

    func domainWords(for input: String, enabled: Set<PinyinDomain>, limit: Int) throws -> [String] {
        guard !enabled.isEmpty, limit > 0, let domainDB else { return [] }
        let lower = input.lowercased()
        guard !lower.isEmpty else { return [] }
        let parts = lower.utf8.contains(39) ? lower.split(separator: "'", omittingEmptySubsequences: false) : []
        guard !parts.dropLast().contains(where: { $0.isEmpty }) else { return [] }
        let code = parts.isEmpty ? lower : parts.joined()
        // The primary key starts with code. Most prefixes have no exact row,
        // so seek once, then check the enabled domains only for actual hits.
        if domainWordStmt == nil {
            domainWordStmt = try prepare("SELECT term,reading,domain FROM terms WHERE code=? ORDER BY weight DESC,term",
                                         on: domainDB)
        }
        guard let domainWordStmt else { return [] }
        var seen = Set<String>(), words = [String]()
        try run(domainWordStmt, [code]) { row in
            guard words.count < limit else { return }
            let domain = String(cString: sqlite3_column_text(row, 2))
            guard enabled.contains(where: { $0.rawValue == domain }) else { return }
            if parts.count > 1 {
                // A typed apostrophe must land between syllables. Other boundaries may be omitted.
                let reading = String(cString: sqlite3_column_text(row, 1))
                var syllables = reading.split(separator: " ").makeIterator()
                for part in parts {
                    var joined = ""
                    while joined.utf8.count < part.utf8.count, let next = syllables.next() { joined += next }
                    guard joined == part else { return }
                }
            }
            let term = String(cString: sqlite3_column_text(row, 0))
            if seen.insert(term).inserted { words.append(term) }
        }
        return words
    }

    private func setOption(_ name: String, enabled: Bool) throws {
        try run("INSERT INTO pinyin_options(name,enabled) VALUES(?,?) ON CONFLICT(name) DO UPDATE SET enabled=excluded.enabled",
                [name, enabled ? "1" : "0"])
        cachedCandidateSettings = nil
    }

    /// Personal words, most used first: the recognizer vocabulary and the pool for dictation hints.
    func personalTerms(limit: Int) throws -> [String] {
        guard limit > 0 else { return [] }
        return try personalWordIndex().entries.prefix(limit).map(\.word.text)
    }

    private var latinDomainTerms: (domains: Set<PinyinDomain>, terms: [String])?

    /// Latin words (GitHub, Kubernetes) of the enabled professional lexicons, including those inside mixed
    /// terms such as Kubernetes集群, for spelling hints.
    func domainLatinTerms(enabled: Set<PinyinDomain>) throws -> [String] {
        guard !enabled.isEmpty, let domainDB else { return [] }
        if let latinDomainTerms, latinDomainTerms.domains == enabled { return latinDomainTerms.terms }
        let slots = Array(repeating: "?", count: enabled.count).joined(separator: ",")
        var terms = [String]()
        try run("SELECT DISTINCT term FROM terms WHERE domain IN (\(slots)) AND term GLOB '*[A-Za-z]*' LIMIT 50000",
                enabled.map(\.rawValue), on: domainDB) { row in
            let term = String(cString: sqlite3_column_text(row, 0))
            if term.utf8.allSatisfy({ $0 < 128 }) {
                if term.count >= 3 { terms.append(term) }
            } else {
                terms += term.split(whereSeparator: { !$0.isASCII || !($0.isLetter || $0.isNumber) })
                    .filter { $0.count >= 3 && $0.contains(where: \.isLetter) }.map(String.init)
            }
        }
        terms = Array(NSOrderedSet(array: terms)) as? [String] ?? terms
        latinDomainTerms = (enabled, terms)
        return terms
    }

    func words(for input: String, limit: Int) throws -> [String] {
        guard limit > 0, !input.isEmpty else { return [] }
        let index = try personalWordIndex()
        guard let bucket = index.bucket(input) else { return [] }
        return bucket.prefix(limit).map(\.word.text)
    }

    static func fuzzyCanonical(_ code: String, mask: Int) -> String {
        guard mask != 0, !code.isEmpty else { return code }
        guard let result = SpellingBridge.canonical(code, mask: mask) else { return code }
        #if AIME_SPELLING_AUDIT
        SpellingAudit.fuzzy()
        #endif
        return result
    }

    /// Returns exact matches first, then fuzzy matches (when fuzzyMask != 0) from personal lexicon.
    func matchingPersonalWords(for input: String, fuzzyMask: Int, limit: Int) throws -> [PinyinWord] {
        guard limit > 0, !input.isEmpty else { return [] }
        return try Self.matchingPersonalWords(for: input, fuzzyMask: fuzzyMask, limit: limit, in: personalWordIndex())
    }

    static func matchingPersonalWords(for input: String, fuzzyMask: Int, limit: Int,
                                      in index: PersonalWordIndex) -> [PinyinWord] {
        var result = [PinyinWord]()
        var seen = Set<String>()
        if let exact = index.bucket(input) {
            for entry in exact {
                guard result.count < limit else { return result }
                if seen.insert(entry.word.text).inserted { result.append(entry.word) }
            }
        }
        guard fuzzyMask != 0, result.count < limit else { return result }
        let targetCanonical = Self.fuzzyCanonical(input, mask: fuzzyMask)
        if let bucket = index.bucket(targetCanonical, mask: fuzzyMask) {
            for entry in bucket {
                guard result.count < limit else { break }
                guard entry.word.code != input, seen.insert(entry.word.text).inserted else { continue }
                result.append(entry.word)
            }
        }
        return result
    }

    /// Personal words (two or more characters) whose reading continues the typed letters, for completion:
    /// `qiaodan` → 乔丹之石 (qiaodanzhishi). The input must cover at least half of the reading so that short
    /// prefixes do not flood ordinary words. Most used first.
    static func personalCompletions(for input: String, fuzzyMask: Int, limit: Int,
                                    in index: PersonalWordIndex) -> [(word: PinyinWord, missing: Int)] {
        guard limit > 0, input.count >= 4, input.utf8.allSatisfy({ (97...122).contains($0) }) else { return [] }
        var found = [(entry: PersonalWordIndex.Entry, missing: Int)]()
        var seen = Set<String>()
        for mask in fuzzyMask == 0 ? [0] : [0, fuzzyMask] {
            let key = mask == 0 ? input : Self.fuzzyCanonical(input, mask: mask)
            index.completions(key, mask: mask) { code, entry in
                guard code.count > key.count, key.count * 2 >= code.count, entry.word.text.count >= 2,
                      entry.word.code != input, seen.insert(entry.word.text).inserted else { return }
                found.append((entry, code.count - key.count))
            }
        }
        found.sort { $0.entry.precedes($1.entry) }
        return found.prefix(limit).map { ($0.entry.word, $0.missing) }
    }

    /// Matches multi-character personal phrases that cover a prefix of a longer input (e.g. "qiaodanzhishizhenhao").
    func personalPrefixMatches(for input: String, fuzzyMask: Int, limit: Int) throws -> [(word: PinyinWord, rest: String)] {
        guard limit > 0, input.count >= 5 else { return [] }
        return try Self.personalPrefixMatches(for: input, fuzzyMask: fuzzyMask, limit: limit, in: personalWordIndex())
    }

    static func personalPrefixMatches(for input: String, fuzzyMask: Int, limit: Int,
                                      in index: PersonalWordIndex) -> [(word: PinyinWord, rest: String)] {
        guard index.hasPrefixEntries else { return [] }
        var result = [(word: PinyinWord, rest: String)]()
        var seen = Set<String>()
        let inputLen = input.count
        guard limit > 0 else { return [] }
        index.prefixes(input, mask: 0) { prefix, entry in
            if entry.word.text.count >= 2, seen.insert(entry.word.text).inserted {
                result.append((entry.word, String(input.dropFirst(prefix.count))))
            }
            return result.count < limit
        }
        guard fuzzyMask != 0, result.count < limit else { return result }
        let canonicalInput = Self.fuzzyCanonical(input, mask: fuzzyMask)
        guard canonicalInput.count > 4 else { return result }
        var candidates = [(entry: PersonalWordIndex.Entry, canonicalCode: String)]()
        index.prefixes(canonicalInput, mask: fuzzyMask) { prefix, entry in
            if entry.word.text.count >= 2 && !seen.contains(entry.word.text) {
                candidates.append((entry, prefix))
            }
            return true
        }
        candidates.sort { lhs, rhs in
            if lhs.entry.codeLen != rhs.entry.codeLen { return lhs.entry.codeLen > rhs.entry.codeLen }
            return lhs.entry.precedes(rhs.entry)
        }
        for (entry, canonicalCode) in candidates {
            guard result.count < limit else { break }
            guard !seen.contains(entry.word.text) else { continue }
            let minLen = max(4, canonicalCode.count)
            let maxLen = min(inputLen - 1, entry.word.code.count + 4)
            guard minLen <= maxLen else { continue }
            for len in stride(from: maxLen, through: minLen, by: -1) {
                let prefix = String(input.prefix(len))
                if Self.fuzzyCanonical(prefix, mask: fuzzyMask) == canonicalCode {
                    let rest = String(input.dropFirst(len))
                    if !rest.isEmpty {
                        seen.insert(entry.word.text)
                        result.append((entry.word, rest))
                    }
                    break
                }
            }
        }
        return result
    }

    func personalWordCount() throws -> Int {
        var count = 0
        try run("SELECT count(*) FROM pinyin_words") { row in count = Int(sqlite3_column_int64(row, 0)) }
        return count
    }

    func pendingWordCount() throws -> Int {
        var count = 0
        try run("SELECT count(*) FROM pinyin_word_confirmations") { row in count = Int(sqlite3_column_int64(row, 0)) }
        return count
    }

    func personalWords(matching query: String = "") throws -> [PersonalWordEntry] {
        try personalWordPage(matching: query, offset: 0, limit: .max).entries
    }

    func personalWordPage(matching query: String, offset: Int, limit: Int) throws -> (total: Int, entries: [PersonalWordEntry]) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sql = "SELECT code, term, uses FROM pinyin_words ORDER BY uses DESC, rowid DESC"
        var entries = [PersonalWordEntry]()
        func entry(_ row: OpaquePointer) -> PersonalWordEntry {
            PersonalWordEntry(code: String(cString: sqlite3_column_text(row, 0)),
                              term: String(cString: sqlite3_column_text(row, 1)),
                              uses: Int(sqlite3_column_int64(row, 2)))
        }
        // Keep the total and page in the same snapshot even if another
        // process learns a word between the two queries.
        if needle.isEmpty, offset != 0 || limit != .max {
            try run("BEGIN")
            do {
                let total = try personalWordCount()
                if offset < total {
                    try run(sql + " LIMIT ? OFFSET ?", [String(limit), String(offset)]) { entries.append(entry($0)) }
                }
                try run("COMMIT")
                return (total, entries)
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }
        // Match with Swift's Unicode semantics, but retain only the requested page.
        var total = 0
        try run(sql) { row in
            let word = entry(row)
            guard needle.isEmpty || word.code.lowercased().contains(needle) || word.term.lowercased().contains(needle) else { return }
            if total >= offset, entries.count < limit { entries.append(word) }
            total += 1
        }
        return (total, entries)
    }

    func pendingWords(matching query: String = "") throws -> [PendingWordEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var entries = [PendingWordEntry]()
        try run("SELECT code, term, confirmations FROM pinyin_word_confirmations ORDER BY confirmations DESC, code, term") { row in
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            let count = Int(sqlite3_column_int64(row, 2))
            if needle.isEmpty || code.lowercased().contains(needle) || term.lowercased().contains(needle) {
                entries.append(PendingWordEntry(code: code, term: term, confirmations: count))
            }
        }
        return entries
    }

    /// A term as typed or pasted, without the invisible format characters (zero-width spaces, direction marks,
    /// soft hyphens) that copied text often carries. The zero-width joiner stays: emoji sequences need it.
    static func cleanedTerm(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: raw.unicodeScalars.filter { $0.properties.generalCategory != .format || $0.value == 0x200D })
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func upsertPersonalWord(code rawCode: String, term rawTerm: String, uses: Int = 0, replacing original: PersonalWordEntry? = nil) throws {
        let term = Self.cleanedTerm(rawTerm)
        guard !term.isEmpty else { throw PinyinDataError("词条不能为空。") }
        guard term.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PinyinDataError("词条不能包含换行、制表符等控制字符。")
        }
        let normalizedCode = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "ü", with: "v")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "'", with: "")
        guard !normalizedCode.isEmpty, normalizedCode.utf8.allSatisfy({ (97...122).contains($0) }) else {
            throw PinyinDataError("拼音编码只能包含英文字母（可带空格或撇号分隔）。")
        }
        guard uses >= 0 else {
            throw PinyinDataError("权重（使用次数）不能为负数。")
        }
        try run("BEGIN IMMEDIATE")
        do {
            if let original, (original.code != normalizedCode || original.term != term) {
                try run("DELETE FROM pinyin_words WHERE code=? AND term=?", [original.code, original.term])
            }
            try run("""
                INSERT INTO pinyin_words(code, term, uses) VALUES(?, ?, ?)
                ON CONFLICT(code, term) DO UPDATE SET uses=excluded.uses
                """, [normalizedCode, term, String(uses)])
            try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [normalizedCode, term])
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        notify(.pinyinCandidateSettingsChanged)
    }

    func deletePersonalWord(code: String, term: String) throws {
        try run("DELETE FROM pinyin_words WHERE code=? AND term=?", [code, term])
        notify(.pinyinCandidateSettingsChanged)
    }

    func promotePendingWord(code: String, term: String) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try run("INSERT INTO pinyin_words(code, term, uses) VALUES(?, ?, 0) ON CONFLICT(code, term) DO NOTHING", [code, term])
            try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [code, term])
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        notify(.pinyinCandidateSettingsChanged)
    }

    func deletePendingWord(code: String, term: String) throws {
        try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [code, term])
    }

    func exportPersonalWordsTSV() throws -> String {
        let entries = try personalWords()
        return entries.map { "\($0.term)\t\($0.code)" }.joined(separator: "\n") + (entries.isEmpty ? "" : "\n")
    }

    func learn(_ word: PinyinWord) throws {
        let before = try personalWordsVersion()
        try run("UPDATE pinyin_words SET uses=uses+1 WHERE code=? AND term=?", [word.code, word.text])
        // Choosing a personal word is frequent; with tens of thousands of words a reload would stall the next
        // keystroke. When this update is the only change since the index was loaded, apply it in place.
        guard let cached = cachedPersonalIndex, cached.version == before, sqlite3_changes(db) == 1 else { return }
        let after = try personalWordsVersion()
        if after == before + 1, cached.value.noteUse(of: word) { cachedPersonalIndex = (after, cached.value) }
    }

    func recordNewWord(_ word: PinyinWord, alternateCodes: [String] = []) throws {
        guard word.text.count >= 2 else { return }
        guard let systemWords else { throw PinyinDataError("无法读取系统词库的新词校验索引。") }
        var candidateCodes = [word.code]
        for alt in alternateCodes where alt != word.code && !candidateCodes.contains(alt) {
            candidateCodes.append(alt)
        }
        let codeSlots = Array(repeating: "?", count: candidateCodes.count).joined(separator: ",")
        try run("BEGIN IMMEDIATE")
        do {
            let settings = try candidateSettings()
            let pair = [word.code, word.text]
            var known = false
            try run("SELECT 1 FROM pinyin_words WHERE code IN (\(codeSlots)) AND term=? LIMIT 1",
                    candidateCodes + [word.text]) { _ in known = true }
            if !known, let domainDB, !settings.domains.isEmpty {
                let slots = Array(repeating: "?", count: settings.domains.count).joined(separator: ",")
                try run("SELECT 1 FROM terms WHERE code IN (\(codeSlots)) AND term=? AND domain IN (\(slots)) LIMIT 1",
                        candidateCodes + [word.text] + settings.domains.map(\.rawValue), on: domainDB) { _ in known = true }
            }
            if !known {
                let mask = "2"
                try run("SELECT 1 FROM system_words WHERE code IN (\(codeSlots)) AND term=? AND (dictionaries & ?) != 0 LIMIT 1",
                        candidateCodes + [word.text, mask], on: systemWords) { _ in known = true }
            }
            if !known {
                try run("""
                    INSERT INTO pinyin_word_confirmations VALUES(?,?,1)
                    ON CONFLICT(code,term) DO UPDATE SET confirmations=confirmations+1
                    """, pair)
                try run("""
                    INSERT INTO pinyin_words(code,term)
                    SELECT code,term FROM pinyin_word_confirmations WHERE code=? AND term=? AND confirmations>=?
                    """, pair + [String(try learningThreshold())])
                known = sqlite3_changes(db) != 0
            }
            if known { try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", pair) }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func recordAICorrection(candidate: AITextCandidate, edited: String) throws {
        guard let (part, form) = candidate.correction(in: edited) else { return }
        let key = part.source.lowercased()
        try run("BEGIN IMMEDIATE")
        do {
            if part.appliedForm {
                try run("UPDATE ai_word_forms SET counterexamples=counterexamples+1 WHERE spelling=? AND form=?",
                        [key, part.text])
            }
            try run("""
                INSERT INTO ai_word_forms(spelling,form,confirmations) VALUES(?,?,1)
                ON CONFLICT(spelling,form) DO UPDATE SET confirmations=confirmations+1
                """, [key, form])
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func conversionHints(for text: String, isEnglish: (String) -> Bool) throws -> AIConversionHints {
        let threshold = String(try learningThreshold())
        let dictionaryMask = try selectedDictionary() == .wanxiang ? "2" : "1"
        var result = AIConversionHints()
        var seen = Set<String>()
        for (_, raw) in AIConversionHints.tokens(in: text) {
            let key = raw.lowercased()
            guard seen.insert(key).inserted else { continue }
            var forms: [(text: String, negatives: Int)] = []
            try run("""
                SELECT form,counterexamples FROM ai_word_forms WHERE spelling=? AND confirmations>=?
                ORDER BY confirmations DESC,form LIMIT 4
                """, [key, threshold]) { row in
                    forms.append((String(cString: sqlite3_column_text(row, 0)), Int(sqlite3_column_int(row, 1))))
                }
            let personal = try words(for: key, limit: 3)
            let english = isEnglish(key)
            // Automatic spelling is reserved for distinctive internal capitalization in a long name.
            if forms.count == 1, let form = forms.first, form.negatives < 2, key.count > 4, !english,
               personal.allSatisfy({ $0 == form.text }), form.text.lowercased() == key,
               form.text.dropFirst().contains(where: \.isUppercase), form.text.contains(where: \.isLowercase) {
                result.automatic[key] = form.text
            } else {
                var offered = Set<String>()
                for form in forms.map(\.text) + personal where result.personal.count < 3 && offered.insert(form).inserted {
                    result.personal.append(["spelling": raw, "form": form])
                }
            }
            guard raw == key, key.count >= 4, !english, !aiSyllables.isEmpty, let systemWords else { continue }
            var meanings: [[String: String]] = []
            var splits = Set<String>()
            // A complete dictionary word establishes both a reading and its meaning.
            try run("SELECT term FROM system_words WHERE code=? AND (dictionaries & ?)!=0 LIMIT 64",
                    [key, dictionaryMask], on: systemWords) { row in
                guard meanings.count < 2 else { return }
                let term = String(cString: sqlite3_column_text(row, 0))
                guard let sounds = AITextCandidate.syllables(of: term), sounds.count > 1,
                      sounds.joined() == key, sounds.allSatisfy(aiSyllables.contains) else { return }
                let boundary = sounds.joined(separator: " ")
                if splits.insert(boundary).inserted { meanings.append(["reading": boundary, "word": term]) }
            }
            if meanings.count == 2 { result.readings.append((raw, meanings)) }
        }
        return result
    }

    func preview(_ text: String, syllables: Set<String>) throws -> PinyinImportPreview {
        var result = PinyinImportPreview()
        var seen = Set<PinyinWord>()
        let lookup = try prepare("SELECT 1 FROM pinyin_words WHERE code=? AND term=?")
        defer { sqlite3_finalize(lookup) }
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            var columns = trimmed.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            if !columns.isEmpty { columns[0] = Self.cleanedTerm(columns[0]) }
            guard columns.count == 2, !columns[0].isEmpty,
                  columns[0].rangeOfCharacter(from: .controlCharacters) == nil else {
                result.invalidLines.append(index + 1)
                continue
            }
            let reading = columns[1].lowercased().replacingOccurrences(of: "ü", with: "v")
            let parts = reading.split(whereSeparator: { $0 == " " || $0 == "'" }).map(String.init)
            let latin = Set(columns[0].lowercased().utf8.split { !(97...122).contains($0) }
                .map { String(decoding: $0, as: UTF8.self) })
            guard !parts.isEmpty, parts.allSatisfy({ Self.canSegmentReading($0, syllables: syllables, latin: latin) }) else {
                result.invalidLines.append(index + 1)
                continue
            }
            let word = PinyinWord(text: columns[0], code: parts.joined())
            if !seen.insert(word).inserted { result.duplicates += 1; continue }
            var present = false
            try run(lookup, [word.code, word.text]) { _ in present = true }
            if present { result.duplicates += 1 } else { result.words.append(word) }
        }
        return result
    }

    private static func canSegmentReading(_ text: String, syllables: Set<String>, latin: Set<String>) -> Bool {
        if syllables.contains(text) || latin.contains(text) { return true }
        guard !text.isEmpty, text.utf8.allSatisfy({ (97...122).contains($0) }) else { return false }
        let chars = Array(text)
        let count = chars.count
        let maxTokenLength = max(6, latin.map(\.count).max() ?? 0)
        var reachable = Array(repeating: false, count: count + 1)
        reachable[0] = true
        for start in 0..<count where reachable[start] {
            let limit = min(count, start + maxTokenLength)
            for end in (start + 1)...limit where !reachable[end] {
                let piece = String(chars[start..<end])
                if syllables.contains(piece) || latin.contains(piece) {
                    reachable[end] = true
                }
            }
        }
        return reachable[count]
    }

    struct BatchImportSummary: Sendable {
        var imported = 0
        var updated = 0
        var skipped = 0
    }

    func batchImportPersonalWords(_ items: [(term: String, code: String, weight: Int)],
                                  overwriteWeight: Bool = false,
                                  dryRun: Bool = false) throws -> BatchImportSummary {
        var summary = BatchImportSummary()
        guard !items.isEmpty else { return summary }
        var existing = [PinyinWord: Int]()
        // Use the leading column of the (code, term) primary key for small imports.
        // Compare terms in Swift as before, including canonically equivalent Unicode.
        // Large batches and legacy non-pinyin codes retain the single table scan.
        var codes = Set<String>()
        for item in items {
            guard item.code.utf8.allSatisfy({ (97...122).contains($0) }) else { codes.removeAll(); break }
            codes.insert(item.code)
            if codes.count > 512 { codes.removeAll(); break }
        }
        var query = "SELECT code, term, uses FROM pinyin_words"
        if !codes.isEmpty {
            let slots = Array(repeating: "?", count: codes.count).joined(separator: ",")
            query += " WHERE code IN (\(slots))"
        }
        try run(query, Array(codes)) { row in
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            let uses = Int(sqlite3_column_int64(row, 2))
            existing[PinyinWord(text: term, code: code)] = uses
        }
        var seen = Set<PinyinWord>()
        var inserts = [(term: String, code: String, weight: Int)]()
        var updates = [(term: String, code: String, weight: Int)]()
        for item in items {
            let key = PinyinWord(text: item.term, code: item.code)
            guard seen.insert(key).inserted else {
                summary.skipped += 1
                continue
            }
            if let index = existing.index(forKey: key) {
                let current = existing[index]
                if overwriteWeight && current.value != item.weight {
                    // Swift compares canonical equivalents equally, whereas
                    // SQLite's primary key matches the exact stored bytes.
                    updates.append((current.key.text, current.key.code, item.weight))
                    summary.updated += 1
                } else {
                    summary.skipped += 1
                }
            } else {
                inserts.append(item)
                summary.imported += 1
            }
        }
        guard !dryRun, !inserts.isEmpty || !updates.isEmpty else { return summary }
        try run("BEGIN IMMEDIATE")
        do {
            if !inserts.isEmpty {
                let insert = try prepare("""
                    INSERT INTO pinyin_words(code, term, uses) VALUES(?, ?, ?)
                    ON CONFLICT(code, term) DO NOTHING
                    """)
                defer { sqlite3_finalize(insert) }
                let clear = try prepare("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?")
                defer { sqlite3_finalize(clear) }
                for item in inserts {
                    try run(insert, [item.code, item.term, String(item.weight)])
                    try run(clear, [item.code, item.term])
                }
            }
            if !updates.isEmpty {
                let update = try prepare("UPDATE pinyin_words SET uses=? WHERE code=? AND term=?")
                defer { sqlite3_finalize(update) }
                for item in updates {
                    try run(update, [String(item.weight), item.code, item.term])
                }
            }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        notify(.pinyinCandidateSettingsChanged)
        return summary
    }

    func batchRemovePersonalWords(_ items: [(term: String, code: String?)]) throws -> Int {
        guard !items.isEmpty else { return 0 }
        var removed = 0
        try run("BEGIN IMMEDIATE")
        do {
            let exact = try prepare("DELETE FROM pinyin_words WHERE code=? AND term=?")
            defer { sqlite3_finalize(exact) }
            let allReadings = try prepare("DELETE FROM pinyin_words WHERE term=?")
            defer { sqlite3_finalize(allReadings) }
            for item in items {
                if let code = item.code, !code.isEmpty {
                    try run(exact, [code, item.term])
                } else {
                    try run(allReadings, [item.term])
                }
                removed += Int(sqlite3_changes(db))
            }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        if removed > 0 {
            notify(.pinyinCandidateSettingsChanged)
        }
        return removed
    }

    @discardableResult
    func save(_ preview: PinyinImportPreview) throws -> Int {
        guard preview.invalidLines.isEmpty else { throw PinyinDataError("词库含无效行，请修正后重新导入。") }
        var added = 0
        try run("BEGIN IMMEDIATE")
        do {
            let insert = try prepare("INSERT INTO pinyin_words(code,term) VALUES(?,?) ON CONFLICT(code,term) DO NOTHING")
            defer { sqlite3_finalize(insert) }
            for word in preview.words {
                try run(insert, [word.code, word.text])
                added += Int(sqlite3_changes(db))
            }
            try run("COMMIT")
            if added > 0 {
                notify(.pinyinCandidateSettingsChanged)
            }
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        return added
    }

    private func prepare(_ sql: String, on connection: OpaquePointer? = nil) throws -> OpaquePointer {
        let db = connection ?? self.db
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw PinyinDataError(String(cString: sqlite3_errmsg(db)))
        }
        return statement
    }

    private func run(_ sql: String, _ values: [String] = [], on connection: OpaquePointer? = nil,
                     row: (OpaquePointer) -> Void = { _ in }) throws {
        let statement = try prepare(sql, on: connection)
        defer { sqlite3_finalize(statement) }
        try run(statement, values, row: row)
    }

    private func run(_ statement: OpaquePointer, _ values: [String],
                     row: (OpaquePointer) -> Void = { _ in }) throws {
        let db = sqlite3_db_handle(statement)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                throw PinyinDataError(String(cString: sqlite3_errmsg(db)))
            }
        }
        var rc = sqlite3_step(statement)
        while rc == SQLITE_ROW { row(statement); rc = sqlite3_step(statement) }
        guard rc == SQLITE_DONE else { throw PinyinDataError(String(cString: sqlite3_errmsg(db))) }
    }
}
