import Foundation
import SQLite3

enum PinyinDictionary: String, CaseIterable, Hashable {
    case ice

    var title: String {
        switch self {
        case .ice: return "雾凇拼音（中英文词库）"
        }
    }
}

struct PinyinDomain: Hashable {
    let rawValue: String
    let title: String
    let entries: Int
}

struct PinyinCandidateSettings: Hashable {
    var dictionary: PinyinDictionary = .ice
    var fuzzyMask = 0
    var fuzzyNaturalRank = false
    var domains: Set<PinyinDomain> = []
    var pageSize = 5
    var emojiEnabled = false
    var fuzzyGroups: [String] {
        PinyinLexicon.groups.enumerated().compactMap { fuzzyMask & (1 << $0.offset) != 0 ? $0.element : nil }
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
            return String(cString: buffer)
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
    private typealias MixedRow = (domain: PinyinDomain, code: [UInt8], term: String, reading: String)
    private var mixedByPrefix = [String: [MixedRow]]()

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
    deinit { sqlite3_close(systemWords); sqlite3_close(domainDB); sqlite3_close(db) }

    static let initials = ["z/zh", "c/ch", "s/sh", "n/l", "f/h", "f/hu"]
    static let finals = ["an/ang", "en/eng", "in/ing", "ian/iang", "uan/uang"]
    // SQLite stores these names. The engine uses their indices as mask bits.
    static let groups = initials + finals

    func candidateSettings() throws -> PinyinCandidateSettings {
        var result = PinyinCandidateSettings()
        try run("""
            SELECT name, value FROM pinyin_preferences WHERE name IN ('system_dictionary','candidate_page_size','emoji_enabled','fuzzy_natural_rank')
            UNION ALL SELECT 'option', name FROM pinyin_options WHERE enabled=1
            """) { row in
            let key = String(cString: sqlite3_column_text(row, 0))
            let value = String(cString: sqlite3_column_text(row, 1))
            if key == "system_dictionary" {
                result.dictionary = PinyinDictionary(rawValue: value) ?? .ice
            } else if key == "candidate_page_size" {
                if let count = Int(value), (1...9).contains(count) { result.pageSize = count }
            } else if key == "emoji_enabled" {
                result.emojiEnabled = value == "1"
            } else if key == "fuzzy_natural_rank" {
                result.fuzzyNaturalRank = value == "1"
            } else if value.hasPrefix("domain."), let domain = domainsByID[String(value.dropFirst("domain.".count))] {
                result.domains.insert(domain)
            } else if let index = Self.groups.firstIndex(of: value) {
                result.fuzzyMask |= 1 << index
            }
        }
        return result
    }

    func fuzzyMask() throws -> Int { try candidateSettings().fuzzyMask }

    func selectedDictionary() throws -> PinyinDictionary { try candidateSettings().dictionary }

    func candidatePageSize() throws -> Int { try candidateSettings().pageSize }

    func pairedPunctuationEnabled() throws -> Bool {
        var enabled = true
        try run("SELECT value FROM pinyin_preferences WHERE name='paired_punctuation'") { row in
            enabled = String(cString: sqlite3_column_text(row, 0)) != "0"
        }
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

    private func setPreference(_ name: String, _ value: String) throws {
        try run("""
            INSERT INTO pinyin_preferences(name,value) VALUES(?,?)
            ON CONFLICT(name) DO UPDATE SET value=excluded.value
            """, [name, value])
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
    }

    func setDomain(_ domain: PinyinDomain, enabled: Bool) throws {
        try setOption("domain." + domain.rawValue, enabled: enabled)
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
            rows.append((domain, Array(String(cString: sqlite3_column_text(row, 1)).utf8),
                         String(cString: sqlite3_column_text(row, 2)), String(cString: sqlite3_column_text(row, 3))))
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
                      let word = MixedDomainWord(term: row.term, reading: row.reading),
                      separators.allSatisfy({ $0 <= i || $0 >= end || word.boundaries.contains($0 - i) }),
                      let text = word.rendering(original[i..<end], syllables: syllables) else { continue }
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
    }

    func words(for input: String, limit: Int) throws -> [String] {
        var words = [String]()
        try run("SELECT term FROM pinyin_words WHERE code=? ORDER BY uses DESC, rowid LIMIT ?",
                [input, String(limit)]) { words.append(String(cString: sqlite3_column_text($0, 0))) }
        return words
    }

    static func fuzzyCanonical(_ code: String, mask: Int) -> String {
        guard mask != 0 else { return code }
        var chars = Array(code)
        // 0: z/zh, 1: c/ch, 2: s/sh
        if (mask & 0b111) != 0 {
            var out = [Character]()
            out.reserveCapacity(chars.count)
            var i = 0
            while i < chars.count {
                let c = chars[i]
                let nextIsH = i + 1 < chars.count && chars[i + 1] == "h"
                if nextIsH && ((c == "z" && (mask & (1 << 0)) != 0)
                               || (c == "c" && (mask & (1 << 1)) != 0)
                               || (c == "s" && (mask & (1 << 2)) != 0)) {
                    out.append(c)
                    i += 2
                } else {
                    out.append(c)
                    i += 1
                }
            }
            chars = out
        }
        // 3: n/l (l only appears as initial in pinyin)
        if (mask & (1 << 3)) != 0 {
            chars = chars.map { $0 == "l" ? "n" : $0 }
        }
        // 4: f/h (skip h after z/c/s)
        if (mask & (1 << 4)) != 0 {
            for i in chars.indices where chars[i] == "h" {
                let prev: Character? = i > 0 ? chars[i - 1] : nil
                if prev != "z" && prev != "c" && prev != "s" {
                    chars[i] = "f"
                }
            }
        }
        // 5: f/hu (skip hu after z/c/s)
        if (mask & (1 << 5)) != 0 {
            var out = [Character]()
            out.reserveCapacity(chars.count)
            var i = 0
            while i < chars.count {
                let prev: Character? = i > 0 ? chars[i - 1] : nil
                if chars[i] == "h", i + 1 < chars.count, chars[i + 1] == "u",
                   prev != "z" && prev != "c" && prev != "s" {
                    out.append("f")
                    i += 2
                } else {
                    out.append(chars[i])
                    i += 1
                }
            }
            chars = out
        }
        var s = String(chars)
        // 9: ian/iang, 10: uan/uang, 6: an/ang, 7: en/eng, 8: in/ing
        if (mask & (1 << 9)) != 0 { s = s.replacingOccurrences(of: "iang", with: "ian") }
        if (mask & (1 << 10)) != 0 { s = s.replacingOccurrences(of: "uang", with: "uan") }
        if (mask & (1 << 6)) != 0 { s = s.replacingOccurrences(of: "ang", with: "an") }
        if (mask & (1 << 7)) != 0 { s = s.replacingOccurrences(of: "eng", with: "en") }
        if (mask & (1 << 8)) != 0 { s = s.replacingOccurrences(of: "ing", with: "in") }
        return s
    }

    /// Returns exact matches first, then fuzzy matches (when fuzzyMask != 0) from personal lexicon.
    func matchingPersonalWords(for input: String, fuzzyMask: Int, limit: Int) throws -> [PinyinWord] {
        guard limit > 0, !input.isEmpty else { return [] }
        var result = [PinyinWord]()
        var seen = Set<String>()
        try run("SELECT code, term FROM pinyin_words WHERE code=? ORDER BY uses DESC, rowid LIMIT ?",
                [input, String(limit)]) { row in
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            if seen.insert(term).inserted { result.append(PinyinWord(text: term, code: code)) }
        }
        guard fuzzyMask != 0, result.count < limit else { return result }
        let targetCanonical = Self.fuzzyCanonical(input, mask: fuzzyMask)
        try run("SELECT code, term FROM pinyin_words ORDER BY uses DESC, rowid") { row in
            guard result.count < limit else { return }
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            guard code != input, !seen.contains(term) else { return }
            if Self.fuzzyCanonical(code, mask: fuzzyMask) == targetCanonical {
                seen.insert(term)
                result.append(PinyinWord(text: term, code: code))
            }
        }
        return result
    }

    /// Matches multi-character personal phrases that cover a prefix of a longer input (e.g. "qiaodanzhishizhenhao").
    func personalPrefixMatches(for input: String, fuzzyMask: Int, limit: Int) throws -> [(word: PinyinWord, rest: String)] {
        guard limit > 0, input.count >= 5 else { return [] }
        var result = [(word: PinyinWord, rest: String)]()
        var seen = Set<String>()
        try run("SELECT code, term FROM pinyin_words WHERE length(code) >= 4 AND length(code) < ? ORDER BY length(code) DESC, uses DESC, rowid",
                [String(input.utf8.count)]) { row in
            guard result.count < limit else { return }
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            guard term.count >= 2, !seen.contains(term) else { return }
            if input.hasPrefix(code) {
                let rest = String(input.dropFirst(code.count))
                if !rest.isEmpty {
                    seen.insert(term)
                    result.append((PinyinWord(text: term, code: code), rest))
                }
            }
        }
        guard fuzzyMask != 0, result.count < limit else { return result }
        let canonicalInput = Self.fuzzyCanonical(input, mask: fuzzyMask)
        try run("SELECT code, term FROM pinyin_words WHERE length(code) >= 4 ORDER BY length(code) DESC, uses DESC, rowid") { row in
            guard result.count < limit else { return }
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            guard term.count >= 2, !seen.contains(term) else { return }
            let canonicalCode = Self.fuzzyCanonical(code, mask: fuzzyMask)
            guard canonicalCode.count >= 4, canonicalCode.count < canonicalInput.count,
                  canonicalInput.hasPrefix(canonicalCode) else { return }
            let minLen = max(4, canonicalCode.count)
            let maxLen = min(input.count - 1, code.count + 4)
            guard minLen <= maxLen else { return }
            for len in stride(from: maxLen, through: minLen, by: -1) {
                let prefix = String(input.prefix(len))
                if Self.fuzzyCanonical(prefix, mask: fuzzyMask) == canonicalCode {
                    let rest = String(input.dropFirst(len))
                    if !rest.isEmpty {
                        seen.insert(term)
                        result.append((PinyinWord(text: term, code: code), rest))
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
    }

    func deletePersonalWord(code: String, term: String) throws {
        try run("DELETE FROM pinyin_words WHERE code=? AND term=?", [code, term])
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
        let dictionaryMask = try selectedDictionary() == .ice ? "2" : "1"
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
            let latin = columns[0].lowercased().utf8.split { !(97...122).contains($0) }
                .map { String(decoding: $0, as: UTF8.self) }
            guard !parts.isEmpty, parts.allSatisfy({ syllables.contains($0) || latin.contains($0) }) else {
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
