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
private struct MixedDomainWord {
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
    private var lastDataVersion: Int64 = -1
    private var cachedCandidateSettings: PinyinCandidateSettings?
    private var cachedPairedPunctuation: Bool?
    private var cachedPersonalIndex: PersonalWordIndex?
    private typealias MixedRow = (domain: PinyinDomain, code: [UInt8], word: MixedDomainWord)
    private var mixedByPrefix = [String: [MixedRow]]()

    private final class PersonalWordIndex {
        struct Entry {
            let word: PinyinWord
            let rank: Int
            let codeLen: Int
        }

        let entries: [Entry]
        let exactByCode: [String: [Entry]]
        let hasPrefixEntries: Bool
        private var fuzzyByMask: [Int: [String: [Entry]]] = [:]

        init(words: [PinyinWord]) {
            var list = [Entry]()
            list.reserveCapacity(words.count)
            var exact = [String: [Entry]]()
            exact.reserveCapacity(words.count)
            var anyPrefix = false
            for (rank, word) in words.enumerated() {
                let len = word.code.utf8.count
                let entry = Entry(word: word, rank: rank, codeLen: len)
                list.append(entry)
                exact[word.code, default: []].append(entry)
                if len >= 4 && word.text.count >= 2 { anyPrefix = true }
            }
            entries = list
            exactByCode = exact
            hasPrefixEntries = anyPrefix
        }

        func fuzzyIndex(for mask: Int) -> [String: [Entry]] {
            if let cached = fuzzyByMask[mask] { return cached }
            var index = [String: [Entry]]()
            index.reserveCapacity(entries.count)
            for entry in entries {
                let canonical = PinyinLexicon.fuzzyCanonical(entry.word.code, mask: mask)
                index[canonical, default: []].append(entry)
            }
            fuzzyByMask[mask] = index
            return index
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
        try run("CREATE TABLE IF NOT EXISTS pinyin_word_confirmations (code TEXT NOT NULL, term TEXT NOT NULL, confirmations INTEGER NOT NULL, PRIMARY KEY(code,term)) WITHOUT ROWID")
        try run("""
            CREATE TABLE IF NOT EXISTS ai_word_forms (
                spelling TEXT NOT NULL COLLATE NOCASE, form TEXT NOT NULL,
                confirmations INTEGER NOT NULL, counterexamples INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(spelling,form)
            ) WITHOUT ROWID
            """)
        if let url = domainDatabaseURL?.deletingLastPathComponent().appendingPathComponent("syllables.txt"),
           let list = try? String(contentsOf: url, encoding: .utf8) {
            aiSyllables = Set(list.split(whereSeparator: \.isWhitespace).map(String.init))
        }
        if let url = domainDatabaseURL?.deletingLastPathComponent().appendingPathComponent("system-words.sqlite3"),
           sqlite3_open_v2(url.path, &systemWords, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            sqlite3_close(systemWords)
            systemWords = nil
        }
        if let domainDatabaseURL,
           sqlite3_open_v2(domainDatabaseURL.path, &domainDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
            do {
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
        sqlite3_close(systemWords)
        sqlite3_close(domainDB)
        sqlite3_close(db)
    }

    private func invalidateCache() {
        cachedCandidateSettings = nil
        cachedPairedPunctuation = nil
        cachedPersonalIndex = nil
    }

    private func ensureFreshCache() {
        guard let db else { return }
        if dataVersionStmt == nil {
            _ = sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &dataVersionStmt, nil)
        }
        guard let stmt = dataVersionStmt else {
            invalidateCache()
            return
        }
        let rc = sqlite3_step(stmt)
        let version = rc == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : -1
        sqlite3_reset(stmt)
        if version != lastDataVersion || version < 0 {
            lastDataVersion = version
            invalidateCache()
        }
    }

    private func personalWordIndex() throws -> PersonalWordIndex {
        ensureFreshCache()
        if let cachedPersonalIndex { return cachedPersonalIndex }
        var words = [PinyinWord]()
        try run("SELECT code, term FROM pinyin_words ORDER BY uses DESC, rowid") { row in
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            words.append(PinyinWord(text: term, code: code))
        }
        let index = PersonalWordIndex(words: words)
        cachedPersonalIndex = index
        return index
    }

    static let initials = ["z/zh", "c/ch", "s/sh", "n/l", "f/h", "f/hu"]
    static let finals = ["an/ang", "en/eng", "in/ing", "ian/iang", "uan/uang"]
    // SQLite stores these names. The engine uses their indices as mask bits.
    static let groups = initials + finals

    func candidateSettings() throws -> PinyinCandidateSettings {
        ensureFreshCache()
        if let cachedCandidateSettings { return cachedCandidateSettings }
        var result = PinyinCandidateSettings()
        try run("""
            SELECT name, value FROM pinyin_preferences WHERE name IN ('system_dictionary','input_scheme','candidate_page_size','emoji_enabled','fuzzy_natural_rank','neural_rerank_enabled','pinyin_correction_hint_enabled')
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
            } else if value.hasPrefix("domain."), let domain = domainsByID[String(value.dropFirst("domain.".count))] {
                result.domains.insert(domain)
            } else if let index = Self.groups.firstIndex(of: value) {
                result.fuzzyMask |= 1 << index
            }
        }
        cachedCandidateSettings = result
        return result
    }

    func fuzzyMask() throws -> Int { try candidateSettings().fuzzyMask }

    func selectedDictionary() throws -> PinyinDictionary { try candidateSettings().dictionary }

    func candidatePageSize() throws -> Int { try candidateSettings().pageSize }

    func pairedPunctuationEnabled() throws -> Bool {
        ensureFreshCache()
        if let cachedPairedPunctuation { return cachedPairedPunctuation }
        var enabled = true
        try run("SELECT value FROM pinyin_preferences WHERE name='paired_punctuation'") { row in
            enabled = String(cString: sqlite3_column_text(row, 0)) != "0"
        }
        cachedPairedPunctuation = enabled
        return enabled
    }

    func setPairedPunctuation(_ enabled: Bool) throws {
        try setPreference("paired_punctuation", enabled ? "1" : "0")
    }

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

    private func setPreference(_ name: String, _ value: String) throws {
        try run("""
            INSERT INTO pinyin_preferences(name,value) VALUES(?,?)
            ON CONFLICT(name) DO UPDATE SET value=excluded.value
            """, [name, value])
        invalidateCache()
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

    private func mixedRows(prefix: String, in domainDB: OpaquePointer) throws -> [MixedRow] {
        if let cached = mixedByPrefix[prefix] { return cached }
        var rows = [MixedRow]()
        // Stored codes contain only a-z. The partial index covers this contiguous prefix range.
        try run("""
            SELECT domain,code,term,reading FROM terms
            WHERE code >= ? AND code < ? AND term GLOB '*[A-Za-z]*'
            ORDER BY length(code) DESC, (term GLOB '*[A-Z]*') DESC, weight DESC,term
            """, [prefix, prefix + "{"], on: domainDB) { row in
            guard let domain = domainsByID[String(cString: sqlite3_column_text(row, 0))] else { return }
            let term = String(cString: sqlite3_column_text(row, 2))
            let reading = String(cString: sqlite3_column_text(row, 3))
            guard let word = MixedDomainWord(term: term, reading: reading) else { return }
            rows.append((domain, Array(String(cString: sqlite3_column_text(row, 1)).utf8), word))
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
            for row in try mixedRows(prefix: key, in: domainDB) where enabled.contains(row.domain) {
                let end = i + row.code.count
                guard end <= lower.count, lower[i..<end].elementsEqual(row.code) else { continue }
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
        let parts = input.lowercased().split(separator: "'", omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty, !parts.dropLast().contains(where: { $0.isEmpty }) else { return [] }
        let code = parts.joined()
        let slots = Array(repeating: "?", count: enabled.count).joined(separator: ",")
        let sql = "SELECT term,reading FROM terms WHERE code=? AND domain IN (\(slots)) ORDER BY weight DESC,term"
        var seen = Set<String>(), words = [String]()
        try run(sql, [code] + enabled.map(\.rawValue), on: domainDB) { row in
            guard words.count < limit else { return }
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
        invalidateCache()
    }

    func words(for input: String, limit: Int) throws -> [String] {
        guard limit > 0, !input.isEmpty else { return [] }
        let index = try personalWordIndex()
        guard let bucket = index.exactByCode[input] else { return [] }
        return bucket.prefix(limit).map(\.word.text)
    }

    static func fuzzyCanonical(_ code: String, mask: Int) -> String {
        guard mask != 0, !code.isEmpty else { return code }
        let bytes = Array(code.utf8)
        let count = bytes.count
        let bA: UInt8 = 97, bC: UInt8 = 99, bE: UInt8 = 101, bF: UInt8 = 102, bG: UInt8 = 103
        let bH: UInt8 = 104, bI: UInt8 = 105, bL: UInt8 = 108, bN: UInt8 = 110, bO: UInt8 = 111
        let bS: UInt8 = 115, bU: UInt8 = 117, bV: UInt8 = 118, bZ: UInt8 = 122

        var stage = [UInt8]()
        stage.reserveCapacity(count)
        let hasZ = (mask & (1 << 0)) != 0
        let hasC = (mask & (1 << 1)) != 0
        let hasS = (mask & (1 << 2)) != 0
        let hasNL = (mask & (1 << 3)) != 0
        let hasFH = (mask & (1 << 4)) != 0
        let hasFHU = (mask & (1 << 5)) != 0

        // Step 1: z/zh, c/ch, s/sh, n/l
        var i = 0
        while i < count {
            var c = bytes[i]
            if i + 1 < count, bytes[i + 1] == bH,
               (c == bZ && hasZ) || (c == bC && hasC) || (c == bS && hasS) {
                stage.append(c)
                i += 2
                continue
            }
            if hasNL && c == bL { c = bN }
            stage.append(c)
            i += 1
        }

        // Step 2: f/hu (must run before f/h; skip h after z/c/s)
        if hasFHU {
            var out = [UInt8]()
            out.reserveCapacity(stage.count)
            let n = stage.count
            i = 0
            while i < n {
                let prev: UInt8 = i > 0 ? stage[i - 1] : 0
                if stage[i] == bH, prev != bZ && prev != bC && prev != bS {
                    let rem = n - i
                    if rem >= 4, stage[i + 1] == bO, stage[i + 2] == bN, stage[i + 3] == bG {
                        out.append(contentsOf: [bF, bE, bN, bG])
                        i += 4
                        continue
                    }
                    if rem >= 2, stage[i + 1] == bU {
                        if rem >= 3, stage[i + 2] == bA || stage[i + 2] == bO {
                            out.append(bF)
                            i += 2
                            continue
                        }
                        if rem >= 3, stage[i + 2] == bI {
                            out.append(contentsOf: [bF, bE, bI])
                            i += 3
                            continue
                        }
                        if rem >= 3, stage[i + 2] == bN {
                            let next = rem >= 4 ? stage[i + 3] : 0
                            let isVowel = next == bA || next == bE || next == bI || next == bO || next == bU || next == bV
                            if !isVowel {
                                out.append(contentsOf: [bF, bE, bN])
                                i += 3
                                continue
                            }
                        }
                        out.append(contentsOf: [bF, bU])
                        i += 2
                        continue
                    }
                }
                out.append(stage[i])
                i += 1
            }
            stage = out
        }

        // Step 3: f/h (skip h after z/c/s)
        if hasFH {
            for idx in stage.indices where stage[idx] == bH {
                let prev: UInt8 = idx > 0 ? stage[idx - 1] : 0
                if prev != bZ && prev != bC && prev != bS { stage[idx] = bF }
            }
        }

        // Step 4: nasal finals (ian/iang, uan/uang, an/ang, en/eng, in/ing)
        let hasAN = (mask & (1 << 6)) != 0
        let hasEN = (mask & (1 << 7)) != 0
        let hasIN = (mask & (1 << 8)) != 0
        let hasIAN = (mask & (1 << 9)) != 0
        let hasUAN = (mask & (1 << 10)) != 0
        if hasAN || hasEN || hasIN || hasIAN || hasUAN {
            var out = [UInt8]()
            out.reserveCapacity(stage.count)
            for b in stage {
                if b == bG, out.count >= 2, out[out.count - 1] == bN {
                    let prev = out[out.count - 2]
                    if prev == bA {
                        if hasAN { continue }
                        if out.count >= 3 {
                            let beforeA = out[out.count - 3]
                            if (beforeA == bI && hasIAN) || (beforeA == bU && hasUAN) { continue }
                        }
                    } else if prev == bE && hasEN {
                        continue
                    } else if prev == bI && hasIN {
                        continue
                    }
                }
                out.append(b)
            }
            stage = out
        }
        return String(decoding: stage, as: UTF8.self)
    }

    /// Returns exact matches first, then fuzzy matches (when fuzzyMask != 0) from personal lexicon.
    func matchingPersonalWords(for input: String, fuzzyMask: Int, limit: Int) throws -> [PinyinWord] {
        guard limit > 0, !input.isEmpty else { return [] }
        let index = try personalWordIndex()
        var result = [PinyinWord]()
        var seen = Set<String>()
        if let exact = index.exactByCode[input] {
            for entry in exact {
                guard result.count < limit else { return result }
                if seen.insert(entry.word.text).inserted { result.append(entry.word) }
            }
        }
        guard fuzzyMask != 0, result.count < limit else { return result }
        let targetCanonical = Self.fuzzyCanonical(input, mask: fuzzyMask)
        if let bucket = index.fuzzyIndex(for: fuzzyMask)[targetCanonical] {
            for entry in bucket {
                guard result.count < limit else { break }
                guard entry.word.code != input, seen.insert(entry.word.text).inserted else { continue }
                result.append(entry.word)
            }
        }
        return result
    }

    /// Matches multi-character personal phrases that cover a prefix of a longer input (e.g. "qiaodanzhishizhenhao").
    func personalPrefixMatches(for input: String, fuzzyMask: Int, limit: Int) throws -> [(word: PinyinWord, rest: String)] {
        guard limit > 0, input.count >= 5 else { return [] }
        let index = try personalWordIndex()
        guard index.hasPrefixEntries else { return [] }
        var result = [(word: PinyinWord, rest: String)]()
        var seen = Set<String>()
        let inputLen = input.count
        for len in stride(from: inputLen - 1, through: 4, by: -1) {
            guard result.count < limit else { return result }
            let prefix = String(input.prefix(len))
            guard let bucket = index.exactByCode[prefix] else { continue }
            for entry in bucket where entry.word.text.count >= 2 {
                guard result.count < limit else { return result }
                guard seen.insert(entry.word.text).inserted else { continue }
                let rest = String(input.dropFirst(len))
                if !rest.isEmpty { result.append((entry.word, rest)) }
            }
        }
        guard fuzzyMask != 0, result.count < limit else { return result }
        let canonicalInput = Self.fuzzyCanonical(input, mask: fuzzyMask)
        guard canonicalInput.count > 4 else { return result }
        let fuzzyMap = index.fuzzyIndex(for: fuzzyMask)
        var candidates = [(entry: PersonalWordIndex.Entry, canonicalCode: String)]()
        for len in stride(from: canonicalInput.count - 1, through: 4, by: -1) {
            let prefix = String(canonicalInput.prefix(len))
            guard let bucket = fuzzyMap[prefix] else { continue }
            for entry in bucket where entry.word.text.count >= 2 && !seen.contains(entry.word.text) {
                candidates.append((entry, prefix))
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.entry.codeLen != rhs.entry.codeLen { return lhs.entry.codeLen > rhs.entry.codeLen }
            return lhs.entry.rank < rhs.entry.rank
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

    func personalWords(matching query: String = "") throws -> [PersonalWordEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var entries = [PersonalWordEntry]()
        try run("SELECT code, term, uses FROM pinyin_words ORDER BY uses DESC, rowid DESC") { row in
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            let uses = Int(sqlite3_column_int64(row, 2))
            if needle.isEmpty || code.lowercased().contains(needle) || term.lowercased().contains(needle) {
                entries.append(PersonalWordEntry(code: code, term: term, uses: uses))
            }
        }
        return entries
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

    func upsertPersonalWord(code rawCode: String, term rawTerm: String, uses: Int = 0, replacing original: PersonalWordEntry? = nil) throws {
        let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PinyinDataError("词条不能为空，且不能包含控制字符。")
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
        invalidateCache()
        notify(.pinyinCandidateSettingsChanged)
    }

    func deletePersonalWord(code: String, term: String) throws {
        try run("DELETE FROM pinyin_words WHERE code=? AND term=?", [code, term])
        invalidateCache()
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
        invalidateCache()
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
        try run("UPDATE pinyin_words SET uses=uses+1 WHERE code=? AND term=?", [word.code, word.text])
        invalidateCache()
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
            if known { invalidateCache() }
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    /// One-time repair for entries learned before personal codes came from the entry itself: older builds
    /// stored the keystrokes (`went` for 问题, `shuangping` for 双拼). `standardCode(code, term)` returns the
    /// entry's code, or nil to keep the row. Colliding rows merge their counts; pending words that become
    /// system words are dropped, and merged pending words reaching the learning threshold are promoted.
    @discardableResult
    func normalizePersonalCodes(_ standardCode: (_ code: String, _ term: String) -> String?) throws -> Int {
        var done = false
        try run("SELECT 1 FROM pinyin_preferences WHERE name='personal_codes_normalized' AND value='1'") { _ in done = true }
        guard !done else { return 0 }
        func rows(_ sql: String) throws -> [(code: String, term: String, count: Int)] {
            var result = [(code: String, term: String, count: Int)]()
            try run(sql) { row in
                result.append((String(cString: sqlite3_column_text(row, 0)), String(cString: sqlite3_column_text(row, 1)),
                               Int(sqlite3_column_int64(row, 2))))
            }
            return result
        }
        var changed = 0
        try run("BEGIN IMMEDIATE")
        do {
            for row in try rows("SELECT code, term, uses FROM pinyin_words") where row.term.count >= 2 {
                guard let code = standardCode(row.code, row.term), code != row.code else { continue }
                try run("""
                    INSERT INTO pinyin_words(code, term, uses) VALUES(?, ?, ?)
                    ON CONFLICT(code, term) DO UPDATE SET uses=uses+excluded.uses
                    """, [code, row.term, String(row.count)])
                try run("DELETE FROM pinyin_words WHERE code=? AND term=?", [row.code, row.term])
                changed += 1
            }
            for row in try rows("SELECT code, term, confirmations FROM pinyin_word_confirmations") {
                guard row.term.count >= 2 else {
                    try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [row.code, row.term])
                    changed += 1
                    continue
                }
                guard let code = standardCode(row.code, row.term), code != row.code else { continue }
                try run("""
                    INSERT INTO pinyin_word_confirmations(code, term, confirmations) VALUES(?, ?, ?)
                    ON CONFLICT(code, term) DO UPDATE SET confirmations=confirmations+excluded.confirmations
                    """, [code, row.term, String(row.count)])
                try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [row.code, row.term])
                changed += 1
            }
            for row in try rows("SELECT code, term, confirmations FROM pinyin_word_confirmations") {
                var known = false
                try run("SELECT 1 FROM pinyin_words WHERE code=? AND term=?", [row.code, row.term]) { _ in known = true }
                if !known, let systemWords {
                    try run("SELECT 1 FROM system_words WHERE code=? AND term=? AND (dictionaries & 2) != 0 LIMIT 1",
                            [row.code, row.term], on: systemWords) { _ in known = true }
                }
                if !known, row.count >= (try learningThreshold()) {
                    try run("INSERT INTO pinyin_words(code, term) VALUES(?, ?) ON CONFLICT(code, term) DO NOTHING",
                            [row.code, row.term])
                    known = true
                }
                if known {
                    try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [row.code, row.term])
                    changed += 1
                }
            }
            try setPreference("personal_codes_normalized", "1")
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        if changed > 0 { notify(.pinyinCandidateSettingsChanged) }
        return changed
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
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let columns = trimmed.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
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
            try run("SELECT 1 FROM pinyin_words WHERE code=? AND term=?", [word.code, word.text]) { _ in present = true }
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
        var existing = [PinyinWord: Int]()
        try run("SELECT code, term, uses FROM pinyin_words") { row in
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
            if let currentWeight = existing[key] {
                if overwriteWeight && currentWeight != item.weight {
                    updates.append(item)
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
            for item in inserts {
                try run("""
                    INSERT INTO pinyin_words(code, term, uses) VALUES(?, ?, ?)
                    ON CONFLICT(code, term) DO NOTHING
                    """, [item.code, item.term, String(item.weight)])
                try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [item.code, item.term])
            }
            for item in updates {
                try run("UPDATE pinyin_words SET uses=? WHERE code=? AND term=?",
                        [String(item.weight), item.code, item.term])
            }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        invalidateCache()
        notify(.pinyinCandidateSettingsChanged)
        return summary
    }

    func batchRemovePersonalWords(_ items: [(term: String, code: String?)]) throws -> Int {
        guard !items.isEmpty else { return 0 }
        var removed = 0
        try run("BEGIN IMMEDIATE")
        do {
            for item in items {
                if let code = item.code, !code.isEmpty {
                    try run("DELETE FROM pinyin_words WHERE code=? AND term=?", [code, item.term])
                } else {
                    try run("DELETE FROM pinyin_words WHERE term=?", [item.term])
                }
                removed += Int(sqlite3_changes(db))
            }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        if removed > 0 {
            invalidateCache()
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
            for word in preview.words {
                try run("INSERT INTO pinyin_words(code,term) VALUES(?,?) ON CONFLICT(code,term) DO NOTHING",
                        [word.code, word.text])
                added += Int(sqlite3_changes(db))
            }
            try run("COMMIT")
            if added > 0 {
                invalidateCache()
                notify(.pinyinCandidateSettingsChanged)
            }
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        return added
    }

    private func run(_ sql: String, _ values: [String] = [], on connection: OpaquePointer? = nil,
                     row: (OpaquePointer) -> Void = { _ in }) throws {
        let db = connection ?? self.db
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw PinyinDataError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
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
