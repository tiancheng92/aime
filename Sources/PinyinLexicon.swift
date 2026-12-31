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

struct PinyinDomain: Hashable, Sendable {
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
    var inlinePredictionEnabled = true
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
    var domainIDs: Set<String>? = nil
}

/// nil inherits, an explicit empty selection disables professional dictionaries.
/// A removed or unavailable catalog cannot accidentally disable the next rule.
struct DomainOverrides: Hashable, Sendable {
    var app: Set<String>?
    var site: Set<String>?

    func resolved(in catalog: [String: PinyinDomain]) -> Set<PinyinDomain>? {
        for case let ids? in [site, app] {
            if ids.isEmpty { return [] }
            let available = Set(ids.compactMap { catalog[$0] })
            if !available.isEmpty { return available }
        }
        return nil
    }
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

    func match(forHost host: String) -> (index: Int, rule: BrowserSiteRule)? {
        guard !matches.isEmpty, let domain = Self.normalizedHost(host),
              let index = matches.firstIndex(where: { $0(domain) }) else { return nil }
        return (index, sites[index])
    }

    func rule(forHost host: String) -> BrowserSiteRule? { match(forHost: host)?.rule }

    func mode(forHost host: String) -> AppInputMode? { rule(forHost: host)?.mode }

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

struct PinyinWord: Hashable, Sendable {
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
    var unchanged = [PinyinWord]()
    var inFileDuplicates = 0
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
    private var revisionStmt: OpaquePointer?
    private var menuContextVersion: Int64 = 0
    private var observedWordVersion: Int64?
    private var wordVersionStmt: OpaquePointer?
    private var domainWordStmt: OpaquePointer?
    private var mixedRowsStmt: OpaquePointer?
    private var cachedCandidateSettings: (version: Int64, value: PinyinCandidateSettings)?
    // Session-local only. Never write an app or a website into global word options.
    var domainOverrides = DomainOverrides() {
        didSet {
            guard oldValue != domainOverrides else { return }
            cachedCandidateSettings = nil
            background?.prewarm(domainOverrides)
        }
    }
    private typealias Snapshot = (version: Int64, value: PersonalWordIndex)
    private var cachedPersonalIndex: Snapshot? {
        didSet {
            guard background != nil, let oldValue, oldValue.value !== cachedPersonalIndex?.value,
                  oldValue.value.count > 128 else { return }
            let retired = RetiredIndex(value: oldValue.value)
            Self.learningQueue.async { withExtendedLifetime(retired) {} }
        }
    }
    private var background: Background?
    private typealias MixedRow = (domain: PinyinDomain, code: [UInt8], word: MixedDomainWord)
    private var hasMixedIndex = false
    private var mixedByPrefix = [UInt32: [MixedRow]]()
    private var habitWrites = 0
    private var cachedChoiceScores: (key: String, day: Int, revision: Int64, scores: [String: Double])?
    private var cachedSlips: (day: Int, revision: Int64, patterns: Set<String>)?

    final class PersonalWordIndex {
        fileprivate let identity = UUID()
        fileprivate let receipt = Receipt()
        fileprivate let templateID: UUID?
        fileprivate var deletionEpoch: Int64
        fileprivate var pins: [String: String]
        // Published entries are immutable. Only the session's sparse layer
        // knows about uncommitted selections and superseded base rows.
        final class Entry: Sendable {
            let word: PinyinWord
            let codeLen: Int
            /// Insertion order: breaks ties between equal use counts, like `ORDER BY uses DESC, rowid`.
            let order: Int
            let uses: Int

            init(word: PinyinWord, uses: Int, order: Int) {
                self.word = word
                self.uses = uses
                self.order = order
                codeLen = word.code.utf8.count
            }

            /// Whether this entry ranks ahead of `other`: more uses first, then the earlier entry.
            func precedes(_ other: Entry) -> Bool { uses != other.uses ? uses > other.uses : order < other.order }
        }

        // Stable row IDs permit targeted invalidation without walking the
        // dictionary on the first keystroke after a small external edit.
        final class Changes {
            fileprivate var hidden = Set<Int>()
            fileprivate var boosted = [Int: Entry]()
            @inline(__always) func ranked(_ item: Entry) -> Entry {
                boosted.isEmpty ? item : (boosted[item.order] ?? item)
            }
            @inline(__always) func current(_ item: Entry) -> Entry? {
                !hidden.isEmpty && hidden.contains(item.order) ? nil : ranked(item)
            }
        }
        let changes = Changes()
        let base: [Entry]
        private var rowMap: [Int: Entry]?
        var count: Int { base.count - changes.hidden.count + (delta?.count ?? 0) }
        var isEmpty: Bool { count == 0 }
        var entries: [Entry] {
            guard hasDelta || !changes.boosted.isEmpty else { return base }
            var recent = delta?.entries ?? []
            if !changes.boosted.isEmpty {
                recent.append(contentsOf: changes.boosted.values)
                recent.sort { $0.precedes($1) }
            }
            var merged = [Entry](), i = 0
            merged.reserveCapacity(count)
            for entry in base where !changes.hidden.contains(entry.order) && changes.boosted[entry.order] == nil {
                while i < recent.count && recent[i].precedes(entry) { merged.append(recent[i]); i += 1 }
                merged.append(entry)
            }
            merged += recent.dropFirst(i)
            return merged
        }

        func prepareUpdates() {
            if rowMap == nil { rowMap = Dictionary(base.lazy.map { ($0.order, $0) }, uniquingKeysWith: { _, new in new }) }
        }
        // The native IDs keep the original order when a learn reorders entries.
        private let slots: [Entry]
        private let exactIndex: NativePersonalIndex?
        private(set) var latinNames: NativeLatinNames?
        private var latinRows = [Int: Entry]()
        private(set) var delta: PersonalWordIndex?
        fileprivate var hasDelta = false
        // Count tombstones too: a sustained stream of deletions must eventually
        // compact even when no new rows have been inserted.
        fileprivate var pendingRowCount: Int { changes.hidden.count + (delta?.count ?? 0) }
        fileprivate var optimisticRowCount: Int { changes.boosted.count }
        private var fuzzyIndex: NativePersonalIndex?
        private(set) var rankRevision: UInt64 = 0
        var abbreviationCache: (scheme: PinyinScheme, index: NativeAbbreviationIndex)?
        private(set) var hasPrefixEntries: Bool
        #if AIME_CORE_CHECK
        var sharedStorageIDs: [ObjectIdentifier] {
            [exactIndex.map(ObjectIdentifier.init), fuzzyIndex.map(ObjectIdentifier.init),
             abbreviationCache?.index.sharedStorageID].compactMap { $0 }
        }
        #endif
        /// Chinese words of three or more characters by their first two characters, for continuations.
        private var openings: [String: [Entry]]?
        var byOpening: [String: [Entry]] {
            if let openings { return openings }
            var map = [String: [Entry]]()
            for entry in base where entry.word.text.count >= 3
                && entry.word.text.unicodeScalars.allSatisfy(\.properties.isIdeographic) {
                map[String(entry.word.text.prefix(2)), default: []].append(entry)
            }
            openings = map
            return map
        }

        fileprivate func continuations(_ prefix: String) -> [Entry] {
            let rows = byOpening[prefix] ?? []
            guard hasDelta || !changes.boosted.isEmpty else { return rows }
            return rows.compactMap(changes.current) + (delta?.continuations(prefix) ?? [])
        }

        // The template is frozen before publication. Arrays, maps and native
        // handles are retained by reference. A session owns all mutable state.
        fileprivate init(sharing template: PersonalWordIndex) {
            templateID = template.identity
            deletionEpoch = template.deletionEpoch
            pins = template.pins
            base = template.base
            slots = template.slots
            rowMap = template.rowMap
            exactIndex = template.exactIndex
            fuzzyIndex = template.fuzzyIndex
            latinRows = template.latinRows
            latinNames = template.latinNames
            openings = template.openings
            hasPrefixEntries = template.hasPrefixEntries
            if let warm = template.abbreviationCache {
                abbreviationCache = (warm.scheme, NativeAbbreviationIndex(sharing: warm.index, changes: changes))
            }
        }

        /// `words` most used first.
        init(words: [(word: PinyinWord, uses: Int, order: Int)], deletionEpoch: Int64 = 0,
             pins: [String: String] = [:]) {
            templateID = nil
            self.deletionEpoch = deletionEpoch
            self.pins = pins
            var list = [Entry]()
            list.reserveCapacity(words.count)
            var anyPrefix = false
            for item in words {
                let entry = Entry(word: item.word, uses: item.uses, order: item.order)
                list.append(entry)
                if entry.codeLen >= 4 && item.word.text.count >= 2 { anyPrefix = true }
            }
            base = list
            // A blank legacy reading cannot be typed, but remains visible in settings.
            slots = list.contains { $0.codeLen == 0 } ? list.filter { $0.codeLen > 0 } : list
            exactIndex = NativePersonalIndex(entries: slots)
            for entry in list where entry.word.text.utf8.contains(where: Self.latin) { latinRows[entry.order] = entry }
            latinNames = NativeLatinNames(list.lazy.map(\.word.text))
            hasPrefixEntries = anyPrefix
        }

        // Keep Rust's base tables immutable. Detached entries stay alive only
        // as tombstones in the old slot arrays until a compact snapshot arrives.
        fileprivate func apply(ids: Set<Int>, rows: [PersonalRow], pins: [String: String], epoch: Int64) {
            self.pins = pins
            deletionEpoch = epoch
            guard !ids.isEmpty else { return }
            var replaceLatin = rows.contains { $0.word.text.utf8.contains(where: Self.latin) }
            prepareUpdates()
            for id in ids {
                guard let entry = rowMap?[id], changes.hidden.insert(id).inserted else { continue }
                changes.boosted.removeValue(forKey: id)
                if entry.word.text.utf8.contains(where: Self.latin) { replaceLatin = true }
            }
            var additions = [PersonalRow]()
            for old in delta?.entries ?? [] {
                if !ids.contains(old.order) {
                    additions.append((old.word, old.uses, old.order))
                } else if old.word.text.utf8.contains(where: Self.latin) { replaceLatin = true }
            }
            additions.append(contentsOf: rows)
            additions.sort { $0.uses != $1.uses ? $0.uses > $1.uses : $0.order < $1.order }
            let updated = additions.isEmpty ? nil : PersonalWordIndex(words: additions)
            hasPrefixEntries = hasPrefixEntries || updated?.hasPrefixEntries == true
            rankRevision &+= 1
            delta = updated
            hasDelta = true
            if replaceLatin {
                for id in ids { latinRows.removeValue(forKey: id) }
                for entry in updated?.latinRows.values ?? [:].values { latinRows[entry.order] = entry }
                latinNames = NativeLatinNames(latinRows.values.sorted { $0.precedes($1) }.lazy.map(\.word.text))
            }
            abbreviationCache?.index.setDelta(updated)
        }

        private static func latin(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }

        fileprivate func nativeIndex(mask: Int) -> NativePersonalIndex? {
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
                                                fuzzy: folded, slots: slots, changes: changes, rerank: rankRevision != 0) else {
                NSLog("AIME: 个人词尾段查询失败")
                return []
            }
            guard let delta else { return result }
            let extra = delta.tails(spelling, offsets: offsets, complete: complete, mask: mask)
            guard !extra.isEmpty else { return result }
            return (result + extra).sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                if $0.group != $1.group { return $0.group < $1.group }
                return $0.entry.precedes($1.entry)
            }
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
            if rankRevision != 0 {
                result = result.compactMap(changes.current)
            }
            if hasDelta {
                if let delta {
                    let extra = delta.matches(key, mask: mask, mode: mode)
                    if !extra.isEmpty {
                        result += extra
                        result.sort { first, second in
                            if mode == .exact { return first.precedes(second) }
                            let a = PinyinLexicon.fuzzyCanonical(first.word.code, mask: mask)
                            let b = PinyinLexicon.fuzzyCanonical(second.word.code, mask: mask)
                            if a == b { return first.precedes(second) }
                            return mode == .prefixes ? a.count > b.count : a < b
                        }
                        return result
                    }
                }
            }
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

        /// Update only this input client's ranking, never the shared Rust ordinals.
        func noteUse(of word: PinyinWord) -> Bool {
            guard let entry = bucket(word.code)?.first(where: { $0.word.text == word.text }) else { return false }
            if let delta, changes.hidden.contains(entry.order) || rowMap?[entry.order] == nil {
                let recorded = delta.noteUse(of: word)
                if recorded { rankRevision &+= 1 }
                return recorded
            }
            guard entry.uses < Int.max else { return false }
            changes.boosted[entry.order] = Entry(word: entry.word, uses: entry.uses + 1, order: entry.order)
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
        try run("""
            CREATE TABLE IF NOT EXISTS app_domain_rules (
                bundle_id TEXT PRIMARY KEY COLLATE NOCASE, domains TEXT NOT NULL
            ) WITHOUT ROWID
            """)
        try run("CREATE TABLE IF NOT EXISTS pinyin_words (code TEXT NOT NULL, term TEXT NOT NULL, uses INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(code, term))")
        try run("CREATE TABLE IF NOT EXISTS pinyin_word_pins (code TEXT PRIMARY KEY, term TEXT NOT NULL) WITHOUT ROWID")
        try run("""
            CREATE TRIGGER IF NOT EXISTS pinyin_words_unpin AFTER DELETE ON pinyin_words
            BEGIN
                DELETE FROM pinyin_word_pins WHERE code=OLD.code AND term=OLD.term;
            END
            """)
        // Store only numeric row IDs, never deleted vocabulary. A long idle
        // reader that misses the retained window requests a fresh snapshot.
        try run("CREATE TABLE IF NOT EXISTS pinyin_delta (seq INTEGER PRIMARY KEY, old_id INTEGER, new_id INTEGER)")
        try run("""
            CREATE TABLE IF NOT EXISTS pinyin_word_metadata (
                code TEXT NOT NULL, term TEXT NOT NULL, source TEXT NOT NULL,
                last_used INTEGER, selections INTEGER NOT NULL DEFAULT 0, created INTEGER NOT NULL,
                PRIMARY KEY(code,term)
            ) WITHOUT ROWID
            """)
        try run("""
            CREATE TRIGGER IF NOT EXISTS pinyin_metadata_delete AFTER DELETE ON pinyin_words
            BEGIN DELETE FROM pinyin_word_metadata WHERE code=OLD.code AND term=OLD.term; END
            """)
        try run("""
            CREATE TRIGGER IF NOT EXISTS pinyin_delta_trim AFTER INSERT ON pinyin_delta WHEN NEW.seq%256=0
            BEGIN DELETE FROM pinyin_delta WHERE seq<=NEW.seq-8192; END
            """)
        // Usage statistics share this database. Only committed word changes affect the index, across all connections.
        for event in ["INSERT", "DELETE", "UPDATE"] {
            let changed = event == "UPDATE"
                ? "WHEN OLD.code != NEW.code OR OLD.term != NEW.term OR OLD.uses != NEW.uses OR OLD.rowid != NEW.rowid" : ""
            let oldID = event == "INSERT" ? "NULL" : "OLD.rowid"
            let newID = event == "DELETE" ? "NULL" : "NEW.rowid"
            try run("""
                CREATE TRIGGER IF NOT EXISTS pinyin_delta_\(event) AFTER \(event) ON pinyin_words \(changed)
                BEGIN INSERT INTO pinyin_delta(old_id,new_id) VALUES(\(oldID),\(newID)); END
                """)
            try run("""
                CREATE TRIGGER IF NOT EXISTS pinyin_words_\(event) AFTER \(event) ON pinyin_words \(changed)
                BEGIN
                    INSERT INTO pinyin_preferences(name,value) VALUES('personal_words_version',1)
                    ON CONFLICT(name) DO UPDATE SET value=value+1;
                END
                """)
        }
        try run("""
            CREATE TRIGGER IF NOT EXISTS pinyin_words_forget AFTER DELETE ON pinyin_words
            BEGIN
                INSERT INTO pinyin_preferences(name,value) VALUES('personal_learning_epoch',1)
                ON CONFLICT(name) DO UPDATE SET value=value+1;
            END
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS pinyin_context_choices (
                previous TEXT NOT NULL, term TEXT NOT NULL, uses INTEGER NOT NULL, day INTEGER NOT NULL,
                PRIMARY KEY(previous,term)
            ) WITHOUT ROWID
            """)
        try run("CREATE INDEX IF NOT EXISTS pinyin_context_term ON pinyin_context_choices(term)")
        try installCacheVersions()
        try run("""
            CREATE TRIGGER IF NOT EXISTS pinyin_context_forget AFTER DELETE ON pinyin_words
            BEGIN
                DELETE FROM pinyin_context_choices WHERE term=OLD.term;
            END
            """)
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
        if let domainDatabaseURL {
            // Only the shipped system index is immutable. Domain catalogs can change after a cache trim.
            let system = domainDatabaseURL.deletingLastPathComponent().appendingPathComponent("system-words.sqlite3")
            systemWords = Self.bundledDictionary(URL(fileURLWithPath: system.path).absoluteString + "?immutable=1")
            domainDB = Self.bundledDictionary(domainDatabaseURL.path)
        }
        if let domainDB {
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
    // Only packaged, read-only files are eligible. The limit is virtual
    // address space. SQLite falls back to its pager if mapping is unavailable.
    private static func bundledDictionary(_ file: String) -> OpaquePointer? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        sqlite3_exec(handle, "PRAGMA mmap_size=67108864", nil, nil, nil)
        return handle
    }

    deinit {
        sqlite3_finalize(revisionStmt)
        sqlite3_finalize(wordVersionStmt)
        sqlite3_finalize(domainWordStmt)
        sqlite3_finalize(mixedRowsStmt)
        sqlite3_close(systemWords)
        sqlite3_close(domainDB)
        sqlite3_close(db)
    }

    // The same file also holds statistics, shortcuts and AI settings. Use
    // transactional revisions so those writes never evict a valid edit page.
    // Personal words and pins already have their own sequence in pinyin_delta.
    private static let candidateKeys = """
        'system_dictionary','input_scheme','candidate_page_size','emoji_enabled','fuzzy_natural_rank',
        'neural_rerank_enabled','pinyin_correction_hint_enabled','offline_correction_enabled',
        'followup_correction_enabled','prediction_enabled','inline_prediction_enabled','prediction_count','continuous_prediction_enabled'
        """

    private func installCacheVersions() throws {
        try run("""
            CREATE TABLE IF NOT EXISTS pinyin_cache_versions (
                id INTEGER PRIMARY KEY CHECK (id=1), settings INTEGER NOT NULL DEFAULT 0,
                context INTEGER NOT NULL DEFAULT 0
            )
            """)
        for table in ["pinyin_options", "pinyin_preferences", "pinyin_context_choices"] {
            let field = table == "pinyin_context_choices" ? "context" : "settings"
            // The preference triggers embed candidateKeys when SQLite creates them.
            let version = table == "pinyin_preferences" ? 2 : 1
            for event in ["INSERT", "UPDATE", "DELETE"] {
                var condition = ""
                if table == "pinyin_preferences" {
                    let rows = event == "UPDATE" ? ["OLD", "NEW"] : [event == "DELETE" ? "OLD" : "NEW"]
                    // Bulk imports advance the legacy counter once per row.
                    // Skip SQLite's transient IN table for that hot case.
                    condition = "WHEN " + rows.map {
                        "(\($0).name <> 'personal_words_version' AND \($0).name <> 'personal_learning_epoch' AND \($0).name IN (\(Self.candidateKeys)))"
                    }.joined(separator: " OR ")
                }
                try run("""
                    CREATE TRIGGER IF NOT EXISTS \(table)_revision_v\(version)_\(event) AFTER \(event) ON \(table) \(condition)
                    BEGIN
                        INSERT INTO pinyin_cache_versions(id,\(field)) VALUES(1,1)
                        ON CONFLICT(id) DO UPDATE SET \(field)=\(field)+1;
                    END
                    """)
                if table == "pinyin_preferences" {
                    try run("DROP TRIGGER IF EXISTS pinyin_preferences_revision_v1_\(event)")
                }
            }
        }
    }

    private func cacheVersions() throws -> (settings: Int64, context: Int64) {
        if revisionStmt == nil {
            revisionStmt = try prepare("SELECT settings,context FROM pinyin_cache_versions WHERE id=1")
        }
        defer { sqlite3_reset(revisionStmt) }
        switch sqlite3_step(revisionStmt) {
        case SQLITE_DONE: return (0, 0)
        case SQLITE_ROW: return (sqlite3_column_int64(revisionStmt, 0), sqlite3_column_int64(revisionStmt, 1))
        default: throw PinyinDataError(String(cString: sqlite3_errmsg(db)))
        }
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
        try version("SELECT COALESCE(max(seq),0) FROM pinyin_delta",
                    statement: &wordVersionStmt)
    }

    // One writer for all IMK sessions in this process. Only the worker opens and
    // accesses its own connection. No foreground callback ever waits on this queue.
    private static let learningQueue = DispatchQueue(label: "io.github.tiancheng92.aime.lexicon", qos: .userInitiated)

    static func waitForBackgroundWork() {
        learningQueue.sync {}
    }

    #if AIME_CORE_CHECK
    static func pauseBackgroundWork(until barrier: DispatchSemaphore) {
        learningQueue.async { _ = barrier.wait(timeout: .now() + 10) }
    }
    #endif

    // The queue only releases the old index. It never reads its mutable ranking.
    private struct RetiredIndex: @unchecked Sendable {
        let value: PersonalWordIndex
    }

    // Mutable acknowledgement ranges belong to a single session snapshot,
    // even when five input clients share the writer. Access under Background.lock.
    fileprivate final class Receipt: @unchecked Sendable {
        var acknowledged: (first: Int64, last: Int64)?
        var invalidated = false
        var pending = 0
    }

    private struct FileIdentity: Hashable {
        let url: URL
        let volume: UInt64?
        let file: UInt64?

        init(_ path: URL) {
            url = path.standardizedFileURL.resolvingSymlinksInPath()
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            volume = (attributes?[.systemNumber] as? NSNumber)?.uint64Value
            file = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    private struct StoreKey: Hashable {
        let database: FileIdentity
        let domains: FileIdentity?
    }

    private final class Registry: @unchecked Sendable {
        private struct WeakWorker { weak var value: Background? }
        private var workers = [StoreKey: WeakWorker]()
        private let lock = NSLock()

        func acquire(_ key: StoreKey) -> Background {
            lock.withLock {
                if let old = workers[key]?.value { return old }
                workers = workers.filter { $0.value.value != nil }
                let worker = Background(key: key)
                workers[key] = WeakWorker(value: worker)
                worker.start()
                return worker
            }
        }
    }

    private static let registry = Registry()

    /// One writer, warmup and maintenance schedule per physical database and
    /// resource set. Only completed, immutable templates are shared with readers.
    private final class Background: @unchecked Sendable {
        private let key: StoreKey
        var url: URL { key.database.url }
        var domains: URL? { key.domains?.url }
        let domainCache = DomainCache()
        private var connection: PinyinLexicon? // learningQueue only
        private let lock = NSLock()
        private var building = false
        private var ready: Snapshot?
        private var warmups = Set<DomainOverrides>()
        private var scheduledRevision: Int64?
        private let backupTimer = DispatchSource.makeTimerSource(queue: learningQueue)
        private let compactTimer = DispatchSource.makeTimerSource(queue: learningQueue)
        #if AIME_CORE_CHECK
        private var builds = 0
        private var checks = 0
        private var domainLoads = 0
        var audit: (ObjectIdentifier, Int, Int, Int) { lock.withLock { (ObjectIdentifier(self), builds, checks, domainLoads) } }
        #endif

        init(key: StoreKey) { self.key = key }

        func start() {
            backupTimer.schedule(deadline: .now() + 3600, repeating: 3600, leeway: .seconds(60))
            backupTimer.setEventHandler { [weak self] in self?.checkBackup() }
            backupTimer.resume()
            compactTimer.setEventHandler { [weak self] in self?.refresh() }
            compactTimer.schedule(deadline: .distantFuture)
            compactTimer.resume()
            prewarm(DomainOverrides())
            refresh()
            checkBackup()
        }

        deinit {
            backupTimer.cancel()
            compactTimer.cancel()
            if let ready {
                let retired = RetiredIndex(value: ready.value)
                PinyinLexicon.learningQueue.async { withExtendedLifetime(retired) {} }
            }
        }

        // A single delayed task absorbs bursts of small edits across all
        // sessions. Large changes and a nearly full delta bypass this delay.
        func compact(through revision: Int64, pending: Int) {
            if pending >= 96 { refresh(); return }
            lock.withLock {
                guard ready?.version != revision, scheduledRevision != revision else { return }
                scheduledRevision = revision
                compactTimer.schedule(deadline: .now() + .milliseconds(400), leeway: .milliseconds(50))
            }
        }

        private func store() throws -> PinyinLexicon {
            if let connection { return connection }
            guard FileIdentity(url) == key.database else { throw PinyinDataError("词库文件已替换。") }
            let store = try PinyinLexicon(url: url, domainDatabaseURL: domains)
            store.domainCache = domainCache
            connection = store
            return store
        }

        func prewarm(_ overrides: DomainOverrides) {
            guard lock.withLock({ warmups.insert(overrides).inserted }) else { return }
            learningQueue.async { [self] in
                defer { _ = lock.withLock { warmups.remove(overrides) } }
                guard let store = try? store() else { return }
                store.domainOverrides = overrides
                defer { store.domainOverrides = DomainOverrides() }
                #if AIME_CORE_CHECK
                lock.withLock { domainLoads += 1 }
                #endif
                guard let active = try? store.candidateSettings().domains, !active.isEmpty else { return }
                _ = try? store.domainLatinTerms(enabled: active)
            }
        }

        private var nextCheck = Date.distantPast
        func checkBackup() {
            learningQueue.async { [self] in
                guard Date() >= nextCheck else { return }
                nextCheck = Date().addingTimeInterval(3500)
                #if AIME_CORE_CHECK
                lock.withLock { checks += 1 }
                #endif
                do { try store().backupIfDue() }
                catch { NSLog("AIME: 未能完成个人词库的定期备份。") }
            }
        }

        func refresh() {
            guard lock.withLock({
                guard !building else { return false }
                scheduledRevision = nil
                compactTimer.schedule(deadline: .distantFuture)
                building = true
                return true
            }) else { return }
            learningQueue.async { [self] in
                defer { lock.withLock { building = false } }
                do {
                    let store = try store()
                    let version = try store.personalWordsVersion()
                    guard !lock.withLock({ ready?.version == version }) else { return }
                    let deletionEpoch = try store.epoch(.personal)
                    let rows = try store.personalRows()
                    let pins = try store.pinnedWords()
                    guard try store.personalWordsVersion() == version else { return }
                    let index = PersonalWordIndex(words: rows, deletionEpoch: deletionEpoch, pins: pins)
                    index.prepareUpdates()
                    let settings = try store.candidateSettings()
                    if settings.fuzzyMask != 0 { _ = index.nativeIndex(mask: settings.fuzzyMask) }
                    if settings.predictionEnabled { _ = index.byOpening }
                    if !store.aiSyllables.isEmpty, index.hasPrefixEntries {
                        let decoder = ShuangpinDecoder.shared(settings.scheme, resources: domains?.deletingLastPathComponent())
                        if !settings.scheme.isShuangpin || decoder != nil,
                           let abbreviations = NativeAbbreviationIndex(source: index,
                                syllables: Set(store.aiSyllables.map { $0[...] }), decoder: decoder) {
                            index.abbreviationCache = (settings.scheme, abbreviations)
                        }
                    }
                    // A different process may have committed while Rust was building.
                    guard try store.personalWordsVersion() == version else {
                        compact(through: try store.personalWordsVersion(), pending: 0)
                        return
                    }
                    let retired = lock.withLock {
                        #if AIME_CORE_CHECK
                        builds += 1
                        #endif
                        let old = ready
                        ready = (version, index)
                        return old
                    }
                    withExtendedLifetime(retired) {}
                } catch {
                    NSLog("AIME: 个人词索引预载失败，下次查询重试。")
                }
            }
        }

        func current(_ cached: Snapshot?, revision: Int64) -> Snapshot? {
            let selected: Snapshot? = lock.withLock {
                if let cached, !cached.value.receipt.invalidated {
                    if cached.version == revision {
                        // A startup snapshot or compacted base can finish while a
                        // selected candidate is still waiting for the writer.
                        if cached.value.receipt.pending > 0 || ready?.version != revision ||
                            cached.value.templateID == ready?.value.identity {
                            return cached
                        }
                    } else if let ack = cached.value.receipt.acknowledged, cached.version >= ack.first - 1,
                              revision > cached.version, revision <= ack.last {
                        // Only this client's contiguous commits have already been ranked.
                        return (revision, cached.value)
                    }
                }
                guard let ready, ready.version == revision else { return nil }
                return ready
            }
            guard let selected else { return nil }
            if selected.value === cached?.value { return selected }
            return (selected.version, PersonalWordIndex(sharing: selected.value))
        }

        func invalidated(_ snapshot: Snapshot) -> Bool {
            lock.withLock { snapshot.value.receipt.invalidated }
        }

        func recentBase(before revision: Int64) -> Snapshot? {
            guard let ready = lock.withLock({ ready }), ready.version < revision, revision - ready.version <= 128 else { return nil }
            return (ready.version, PersonalWordIndex(sharing: ready.value))
        }

        func submit(epoch: Int64, category: LearningCategory, optimistic: Receipt?,
                    write: @escaping @Sendable (PinyinLexicon) throws -> Void) {
            if let optimistic { lock.withLock { optimistic.pending += 1 } }
            learningQueue.async { [self] in
                var applied: Int64?
                do {
                    let store = try store()
                    try store.transaction {
                        guard try store.epoch(category) == epoch else { return }
                        try write(store)
                        if optimistic != nil, sqlite3_changes(store.db) == 1 {
                            applied = try store.personalWordsVersion()
                        }
                    }
                } catch {
                    applied = nil
                    NSLog("AIME: 未能保存本次输入学习。")
                }
                guard let optimistic else { return }
                lock.withLock {
                    optimistic.pending -= 1
                    guard let applied else { optimistic.invalidated = true; return }
                    if let old = optimistic.acknowledged, old.last + 1 == applied {
                        optimistic.acknowledged = (old.first, applied)
                    } else {
                        optimistic.acknowledged = (applied, applied)
                    }
                }
            }
        }
    }

    func enableBackgroundLearning(domainDatabaseURL: URL?) {
        guard background == nil else { return }
        // Settings and the writer retain their normal retry allowance.
        sqlite3_busy_timeout(db, 2)
        let key = StoreKey(database: FileIdentity(databaseURL), domains: domainDatabaseURL.map(FileIdentity.init))
        let worker = Self.registry.acquire(key)
        domainCache = worker.domainCache
        background = worker
        if domainOverrides != DomainOverrides() { worker.prewarm(domainOverrides) }
    }

    #if AIME_CORE_CHECK
    var sharedIndexAudit: (worker: ObjectIdentifier, builds: Int, backupChecks: Int, warmups: Int)? {
        background?.audit
    }
    #endif

    private enum LearningCategory: String, Sendable {
        case personal = "personal_learning_epoch"
        case prediction = "prediction_learning_epoch"
    }

    private func epoch(_ category: LearningCategory) throws -> Int64 {
        var value: Int64 = 0
        try run("SELECT value FROM pinyin_preferences WHERE name=?", [category.rawValue]) {
            value = sqlite3_column_int64($0, 0)
        }
        return value
    }

    private func advanceEpoch(_ category: LearningCategory) throws {
        try run("""
            INSERT INTO pinyin_preferences(name,value) VALUES(?,1)
            ON CONFLICT(name) DO UPDATE SET value=value+1
            """, [category.rawValue])
    }

    /// The writer checks the deletion barrier and applies the mutation in the
    /// same transaction. Synchronous management calls can also use this body.
    private func transaction(_ body: () throws -> Void) throws {
        if sqlite3_get_autocommit(db) == 0 { try body(); return }
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    fileprivate typealias PersonalRow = (word: PinyinWord, uses: Int, order: Int)

    private func personalRows(code: String? = nil, sample: Bool = false) throws -> [PersonalRow] {
        var words = [PersonalRow]()
        let suffix: String
        if sample { suffix = " LIMIT 129" }
        else if code != nil { suffix = " WHERE code=? ORDER BY uses DESC, rowid LIMIT 90" }
        else { suffix = " ORDER BY uses DESC, rowid" }
        try run("SELECT code, term, uses, rowid FROM pinyin_words" + suffix, code.map { [$0] } ?? []) { row in
            let code = String(cString: sqlite3_column_text(row, 0))
            let term = String(cString: sqlite3_column_text(row, 1))
            words.append((PinyinWord(text: term, code: code), Int(sqlite3_column_int64(row, 2)), Int(sqlite3_column_int64(row, 3))))
        }
        return words
    }

    func personalWordIndex(lookup: @autoclosure () -> String = "") throws -> PersonalWordIndex {
        let revision = try personalWordsVersion()
        observedWordVersion = revision
        if let background {
            if let snapshot = background.current(cachedPersonalIndex, revision: revision) {
                if snapshot.version != cachedPersonalIndex?.version && snapshot.value.optimisticRowCount >= 96 {
                    background.compact(through: revision, pending: snapshot.value.optimisticRowCount)
                }
                cachedPersonalIndex = snapshot
                return snapshot.value
            }
            if let cachedPersonalIndex, background.invalidated(cachedPersonalIndex) {
                self.cachedPersonalIndex = nil
            }
            // Never turn a large import or a burst of writes into a synchronous
            // index build. Keep exact lookup available while the worker catches up.
            if let old = cachedPersonalIndex ?? background.recentBase(before: revision),
               old.version < revision, revision - old.version <= 128,
               old.value.pendingRowCount + Int(revision - old.version) <= 128 {
                var ids = Set<Int>(), changes = 0
                try run("SELECT old_id,new_id FROM pinyin_delta WHERE seq>? AND seq<=?", [String(old.version), String(revision)]) { stmt in
                    changes += 1
                    for column: Int32 in 0...1 where sqlite3_column_type(stmt, column) != SQLITE_NULL {
                        ids.insert(Int(sqlite3_column_int64(stmt, column)))
                    }
                }
                if Int64(changes) == revision - old.version {
                    var changed = [PersonalRow]()
                    let list = Array(ids)
                    for offset in stride(from: 0, to: list.count, by: 500) {
                        let batch = list.dropFirst(offset).prefix(500)
                        let params = Array(repeating: "?", count: batch.count).joined(separator: ",")
                        try run("SELECT code,term,uses,rowid FROM pinyin_words WHERE rowid IN (\(params))", batch.map(String.init)) { stmt in
                            let word = PinyinWord(text: String(cString: sqlite3_column_text(stmt, 1)),
                                                  code: String(cString: sqlite3_column_text(stmt, 0)))
                            changed.append((word, Int(sqlite3_column_int64(stmt, 2)), Int(sqlite3_column_int64(stmt, 3))))
                        }
                    }
                    let pins = try pinnedWords(), current = try epoch(.personal)
                    if try personalWordsVersion() == revision {
                        old.value.apply(ids: ids, rows: changed, pins: pins, epoch: current)
                        cachedPersonalIndex = (revision, old.value)
                        background.compact(through: revision, pending: old.value.pendingRowCount)
                        return old.value
                    }
                }
            }
            // Small dictionaries are immediately available, even during startup.
            // Never scan a large table on the input callback.
            let generation = try epoch(.personal)
            var rows = try personalRows(sample: true)
            if rows.count > 128 {
                background.refresh()
                let code = lookup()
                let hits = code.isEmpty ? [] : try personalRows(code: code)
                if let old = cachedPersonalIndex, old.version < revision, old.value.deletionEpoch == generation {
                    // No deletion since this snapshot. Keep abbreviation, prefix
                    // and fuzzy matches unless this exact bucket itself changed.
                    if hits.isEmpty || old.value.bucket(code)?.prefix(90).map(\.word) == hits.map(\.word) {
                        return old.value
                    }
                } else {
                    cachedPersonalIndex = nil
                }
                return PersonalWordIndex(words: hits, deletionEpoch: generation, pins: try pinnedWords(code: code))
            }
            rows.sort { $0.uses != $1.uses ? $0.uses > $1.uses : $0.order < $1.order }
            let index = PersonalWordIndex(words: rows, deletionEpoch: generation, pins: try pinnedWords())
            cachedPersonalIndex = (revision, index)
            return index
        }
        if let cachedPersonalIndex, cachedPersonalIndex.version == revision { return cachedPersonalIndex.value }
        let index = PersonalWordIndex(words: try personalRows(), pins: try pinnedWords())
        cachedPersonalIndex = (revision, index)
        return index
    }

    static let initials = ["z/zh", "c/ch", "s/sh", "n/l", "f/h", "f/hu"]
    static let finals = ["an/ang", "en/eng", "in/ing", "ian/iang", "uan/uang"]
    // SQLite stores these names. The engine uses their indices as mask bits.
    static let groups = initials + finals

    func candidateSettings() throws -> PinyinCandidateSettings {
        let (revision, context) = try cacheVersions()
        menuContextVersion = context
        if let cachedCandidateSettings, cachedCandidateSettings.version == revision { return cachedCandidateSettings.value }
        var result = PinyinCandidateSettings()
        try run("""
            SELECT name, value FROM pinyin_preferences WHERE name IN (\(Self.candidateKeys))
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
            } else if key == "inline_prediction_enabled" {
                result.inlinePredictionEnabled = value != "0"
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
        if let selected = domainOverrides.resolved(in: domainsByID) { result.domains = selected }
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

    struct QueryRevision: Equatable {
        let settings: Int64
        let context: Int64
        let words: Int64
        let snapshot: UUID
        let rank: UInt64
        let day: Int
    }

    /// Check local writes, other connections and in-memory optimistic reranks.
    /// During background startup a partial personal snapshot is not reusable.
    func queryRevision(recheck: Bool = false) -> QueryRevision? {
        // Both call sites have just read candidateSettings(). A delta can
        // advance the word sequence without replacing the current object.
        guard let current = cachedPersonalIndex?.value, let settings = cachedCandidateSettings?.version else { return nil }
        if recheck, (try? personalWordIndex()) !== current { return nil }
        // After a large import an exact-only query may still be using a
        // previous index for prefixes. Never replay a page from that gap.
        guard let words = cachedPersonalIndex?.version, words == observedWordVersion else { return nil }
        return QueryRevision(settings: settings, context: menuContextVersion, words: words,
                             snapshot: current.identity, rank: current.rankRevision,
                             day: Int(Date().timeIntervalSince1970 / 86400))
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

    func setInlinePredictionEnabled(_ enabled: Bool) throws {
        try setPreference("inline_prediction_enabled", enabled ? "1" : "0")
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
        if let background {
            background.submit(epoch: try epoch(.prediction), category: .prediction, optimistic: nil) { store in
                try store.recordPredictionHabit(after: previous, next: next, weight: weight)
            }
            return key
        }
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
        if let background {
            background.submit(epoch: try epoch(.prediction), category: .prediction, optimistic: nil) { store in
                try store.correctPredictionHabits(from: original, to: corrected, before: before, after: after)
            }
            return
        }
        func move(_ previous: String, _ next: String, to newPrevious: String, _ newNext: String) throws {
            guard let key = Self.predictionKey(after: previous), Self.isPredictableWord(next) else { return }
            try run("UPDATE prediction_habits SET uses=uses-1 WHERE previous=? AND next=? AND uses>0", [key, next])
            guard sqlite3_changes(db) == 1 else { return }
            try run("DELETE FROM prediction_habits WHERE previous=? AND next=? AND uses=0", [key, next])
            try recordPredictionHabit(after: newPrevious, next: newNext, weight: 1)
        }
        try transaction {
            if let before { try move(before, original, to: before, corrected) }
            if let after { try move(original, after, to: corrected, after) }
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
            let found = index.continuations(String(typed.prefix(2)))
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
        var count = 0
        try transaction {
            count = try predictionHabitCount()
            try run("DELETE FROM prediction_habits")
            try advanceEpoch(.prediction)
        }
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

    // Read mode and vocabulary together so a concurrent edit cannot mix revisions.
    func inputModes(for bundleID: String?) throws -> (rule: AppInputMode?, defaultMode: AppInputMode, domainIDs: Set<String>?) {
        var modes: (rule: AppInputMode?, defaultMode: AppInputMode, domainIDs: Set<String>?) = (nil, .chinese, nil)
        try run("""
            SELECT (SELECT mode FROM app_input_rules WHERE bundle_id=NULLIF(?1, '')),
                   (SELECT value FROM pinyin_preferences WHERE name='default_input_mode'),
                   (SELECT domains FROM app_domain_rules WHERE bundle_id=NULLIF(?1, ''))
            """, [bundleID ?? ""]) { row in
            modes.rule = sqlite3_column_text(row, 0).flatMap { AppInputMode(rawValue: String(cString: $0)) }
            modes.defaultMode = sqlite3_column_text(row, 1).flatMap { AppInputMode(rawValue: String(cString: $0)) } ?? .chinese
            if modes.rule != nil, let raw = sqlite3_column_text(row, 2) {
                modes.domainIDs = try? JSONDecoder().decode(Set<String>.self, from: Data(String(cString: raw).utf8))
            }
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
        try transaction {
            try run("DELETE FROM app_domain_rules WHERE bundle_id=?", [bundleID])
            try run("DELETE FROM app_input_rules WHERE bundle_id=?", [bundleID])
        }
        notify(.pinyinAppRulesChanged)
    }

    func appDomainIDs(for bundleID: String?) throws -> Set<String>? {
        try inputModes(for: bundleID).domainIDs
    }

    func setAppDomainIDs(_ ids: Set<String>?, for bundleID: String) throws {
        try transaction {
            guard try appInputMode(bundleID: bundleID) != nil else { throw PinyinDataError("应用规则已移除。") }
            if let ids {
                let encoded = String(decoding: try JSONEncoder().encode(ids.sorted()), as: UTF8.self)
                try run("INSERT OR REPLACE INTO app_domain_rules(bundle_id,domains) VALUES(?,?)", [bundleID, encoded])
            } else {
                try run("DELETE FROM app_domain_rules WHERE bundle_id=?", [bundleID])
            }
        }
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

    private func mixedRows(prefix key: UInt32, in domainDB: OpaquePointer) throws -> [MixedRow] {
        if let cached = mixedByPrefix[key] { return cached }
        let prefix = String(decoding: [UInt8(key >> 16), UInt8(truncatingIfNeeded: key >> 8),
                                        UInt8(truncatingIfNeeded: key)], as: UTF8.self)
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
        mixedByPrefix[key] = rows
        return rows
    }

    func mixedMatches(in input: String, enabled: Set<PinyinDomain>, syllables: Set<Substring>) throws -> [PinyinMixedMatch] {
        guard !enabled.isEmpty, input.utf8.count >= 3, let domainDB else { return [] }
        guard input.utf8.allSatisfy({ $0 < 128 }) else { return [] }
        var original = Array(input.utf8), positions = [String.Index](), separators = Set<Int>()
        if original.contains(39) {
            original.removeAll(keepingCapacity: true)
            for i in input.utf8.indices {
                if input.utf8[i] == 39 {
                    guard separators.insert(original.count).inserted else { return [] }
                } else {
                    original.append(input.utf8[i])
                    positions.append(i)
                }
            }
        }
        func sourceIndex(_ offset: Int) -> String.Index {
            positions.isEmpty ? input.utf8.index(input.startIndex, offsetBy: offset) : positions[offset]
        }
        var lower = original
        for i in lower.indices where (65...90).contains(lower[i]) { lower[i] += 32 }
        guard lower.count >= 3 else { return [] }
        // Overlapping terms can start earlier yet cover less, e.g. 川H before HTTPS证书.
        var coverage = Array(repeating: 0, count: lower.count + 1)
        var choices = [Int: (end: Int, text: String)]()
        for i in (0...(lower.count - 3)).reversed() {
            coverage[i] = coverage[i + 1]
            let key = UInt32(lower[i]) << 16 | UInt32(lower[i + 1]) << 8 | UInt32(lower[i + 2])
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
                let range = sourceIndex(position)..<input.index(after: sourceIndex(choice.end - 1))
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

    // Only immutable strings and Rust-owned read-only handles cross the lock.
    private final class DomainCache: @unchecked Sendable {
        struct Value: Sendable {
            let domains: Set<PinyinDomain>
            let terms: [String]
            let names: NativeLatinNames?
        }
        private var recent = [Value]()
        private let lock = NSLock()

        func value(for domains: Set<PinyinDomain>) -> Value? {
            lock.withLock {
                guard let i = recent.firstIndex(where: { $0.domains == domains }) else { return nil }
                if i > 0 { recent.insert(recent.remove(at: i), at: 0) }
                return recent.first
            }
        }

        func clear() {
            let retired = lock.withLock { let old = recent; recent = []; return old }
            PinyinLexicon.learningQueue.async { withExtendedLifetime(retired) {} }
        }

        func insert(_ item: Value) {
            let retired = lock.withLock { () -> [Value] in
                guard !recent.contains(where: { $0.domains == item.domains }) else { return [] }
                recent.insert(item, at: 0)
                var dropped = [Value]()
                while recent.count > 1 && (recent.count > 4 || recent.reduce(0, { $0 + $1.terms.count }) > 75_000) {
                    dropped.append(recent.removeLast())
                }
                return dropped
            }
            withExtendedLifetime(retired) {}
        }
    }
    private var domainCache = DomainCache()

    var indexStatus: String {
        let personal: String
        if let index = cachedPersonalIndex?.value {
            personal = "已就绪 \(index.count) 条" + (index.hasDelta ? "（含近期变更）" : "")
        } else { personal = background == nil ? "尚未加载" : "等待首次查询" }
        let domains = cachedCandidateSettings.map { settings in
            let names = settings.value.domains.map(\.title).sorted()
            return names.isEmpty ? "未启用" : names.prefix(3).joined(separator: "、") + (names.count > 3 ? " 等 \(names.count) 个" : "")
        } ?? "尚未读取"
        return "个人词索引　\(personal)\n专业词库　\(domains)"
    }

    func trimCaches(critical: Bool = false) {
        domainCache.clear()
        mixedByPrefix.removeAll()
        if critical {
            cachedChoiceScores = nil
            cachedSlips = nil
            if let domainDB { sqlite3_db_release_memory(domainDB) }
            if let systemWords { sqlite3_db_release_memory(systemWords) }
        }
    }

    func domainNames(enabled: Set<PinyinDomain>) -> NativeLatinNames? {
        try? namesForDomains(enabled)?.names
    }

    static func latinParts(of term: String) -> [String] {
        if term.utf8.allSatisfy({ $0 < 128 }) { return term.count >= 3 ? [term] : [] }
        let pieces: [Substring] = term.split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
        return pieces.filter { $0.count >= 3 && $0.contains(where: \.isLetter) }.map(String.init)
    }

    private func namesForDomains(_ enabled: Set<PinyinDomain>) throws -> DomainCache.Value? {
        guard !enabled.isEmpty, let domainDB else { return nil }
        if let hit = domainCache.value(for: enabled) { return hit }
        let slots = Array(repeating: "?", count: enabled.count).joined(separator: ",")
        let compiled = sqlite3_table_column_metadata(domainDB, nil, "aime_names_v1", "name", nil, nil, nil, nil, nil) == SQLITE_OK
        let sql = compiled
            ? "SELECT name FROM aime_names_v1 WHERE domain IN (\(slots)) ORDER BY ordinal LIMIT 50000"
            : "SELECT DISTINCT term FROM terms WHERE domain IN (\(slots)) AND term GLOB '*[A-Za-z]*' LIMIT 50000"
        var seen = Set<String>(), terms = [String]()
        try run(sql, enabled.map(\.rawValue), on: domainDB) { row in
            let term = String(cString: sqlite3_column_text(row, 0))
            for name in compiled ? [term] : Self.latinParts(of: term) where seen.insert(name).inserted {
                terms.append(name)
            }
        }
        let value = DomainCache.Value(domains: enabled, terms: terms, names: NativeLatinNames(terms))
        domainCache.insert(value)
        return value
    }

    func domainLatinTerms(enabled: Set<PinyinDomain>) throws -> [String] {
        try namesForDomains(enabled)?.terms ?? []
    }

    /// Take the highest weighted terms from each enabled domain, round-robin.
    func domainTerms(enabled: Set<PinyinDomain>, limit: Int) throws -> [String] {
        guard !enabled.isEmpty, let domainDB, limit > 0 else { return [] }
        var groups = [[String]]()
        for id in enabled.map(\.rawValue).sorted() {
            var terms = [String]()
            try run("SELECT term FROM terms WHERE domain=? ORDER BY weight DESC,term LIMIT ?",
                    [id, String(limit)], on: domainDB) { terms.append(String(cString: sqlite3_column_text($0, 0))) }
            groups.append(terms)
        }
        var seen = Set<String>(), result = [String]()
        for offset in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where group.indices.contains(offset) && seen.insert(group[offset]).inserted {
                result.append(group[offset])
                if result.count == limit { return result }
            }
        }
        return result
    }

    func words(for input: String, limit: Int) throws -> [String] {
        guard limit > 0, !input.isEmpty else { return [] }
        let index = try personalWordIndex(lookup: input)
        guard let bucket = index.bucket(input) else { return [] }
        return bucket.prefix(limit).map(\.word.text)
    }

    func systemHomophones(for syllables: [String]) throws -> [String] {
        guard let systemWords else { return [] }
        var words: [String] = []
        try run("SELECT term FROM system_words WHERE code=? AND (dictionaries & 2)!=0 LIMIT 8",
                [syllables.joined()], on: systemWords) { row in
            let word = String(cString: sqlite3_column_text(row, 0))
            if AITextCandidate.syllables(of: word) == syllables { words.append(word) }
        }
        return words
    }

    /// Two hits already make a spelling ambiguous. A missing index cannot clear it for correction.
    func systemTerms(for code: String) throws -> [String]? {
        guard let systemWords else { return nil }
        var terms = [String]()
        try run("SELECT term FROM system_words WHERE code=? LIMIT 2", [code], on: systemWords) { row in
            terms.append(String(cString: sqlite3_column_text(row, 0)))
        }
        return terms
    }

    func hasSystemPrefix(_ codes: [String]) throws -> Bool {
        guard let systemWords else { return true }
        let query = try prepare("SELECT 1 FROM system_words WHERE code>=?1 AND code<?1 || '{' LIMIT 1", on: systemWords)
        defer { sqlite3_finalize(query) }
        var found = false
        for code in codes {
            try run(query, [code]) { _ in found = true }
            if found { return true }
        }
        return false
    }

    /// Both vowels can be intentional at a word boundary, e.g. 报答 + 澳门.
    func separatesWords(_ units: [String]) throws -> Bool {
        guard units.count >= 4 else { return false }
        for i in 2...(units.count - 2) where units[i - 1].last == units[i].first {
            let left = try (2...min(4, i)).contains {
                try systemTerms(for: units[(i - $0)..<i].joined())?.isEmpty != true
            }
            if left, try (2...min(4, units.count - i)).contains(where: {
                try systemTerms(for: units[i..<(i + $0)].joined())?.isEmpty != true
            }) { return true }
        }
        return false
    }

    /// A homophone can split a longer name or idiom even when the full sentence is unknown.
    func overlapsWord(_ range: Range<Int>, characters: [Character], units: [String]) throws -> Bool {
        guard let systemWords, characters.count == units.count else { return true }
        let query = try prepare("SELECT 1 FROM system_words WHERE code=? AND term=?", on: systemWords)
        defer { sqlite3_finalize(query) }
        var found = false
        for start in 0..<range.upperBound {
            let minimum = max(start + 2, start < range.lowerBound ? range.lowerBound + 1 : range.upperBound + 1)
            guard minimum <= units.count else { continue }
            for end in minimum...units.count {
                try run(query, [units[start..<end].joined(), String(characters[start..<end])]) { _ in found = true }
                if found { return true }
            }
        }
        return false
    }

    /// Protect a dictionary prefix and two consecutive words, including less frequent names.
    func isSystemSpelling(_ code: String, units: [String]) throws -> Bool {
        guard let systemWords, units.count >= 4 else { return true }
        if try hasSystemPrefix([code]) { return true }
        var found = false
        let pair = try prepare("""
            SELECT 1 FROM system_words WHERE code=? AND EXISTS(SELECT 1 FROM system_words WHERE code=?) LIMIT 1
            """, on: systemWords)
        defer { sqlite3_finalize(pair) }
        for i in 2...(units.count - 2) {
            try run(pair, [units[..<i].joined(), units[i...].joined()]) { _ in found = true }
            if found { return true }
        }
        return false
    }

    static func fuzzyCanonical(_ code: String, mask: Int) -> String {
        guard mask != 0, !code.isEmpty else { return code }
        guard let result = SpellingBridge.canonical(code, mask: mask) else { return code }
        #if AIME_SPELLING_AUDIT
        SpellingAudit.fuzzy()
        #endif
        return result
    }

    // Imported weights may start at one. A real selection, including a pending one, takes precedence.
    func unselectedPersonalWord(for code: String) throws -> PinyinWord? {
        let index = try personalWordIndex(lookup: code)
        guard index.pins[code] == nil, let first = index.bucket(code)?.first, first.uses <= 1 else { return nil }
        var eligible = false
        try run("""
            SELECT 1 FROM pinyin_words w LEFT JOIN pinyin_word_metadata m USING(code,term)
            WHERE w.code=? AND w.term=? AND w.uses=? AND COALESCE(m.selections,0)=0
            """, [code, first.word.text, String(first.uses)]) { _ in eligible = true }
        return eligible ? first.word : nil
    }

    /// Returns exact matches first, then fuzzy matches (when fuzzyMask != 0) from personal lexicon.
    func matchingPersonalWords(for input: String, fuzzyMask: Int, limit: Int) throws -> [PinyinWord] {
        guard limit > 0, !input.isEmpty else { return [] }
        return try Self.matchingPersonalWords(for: input, fuzzyMask: fuzzyMask, limit: limit, in: personalWordIndex(lookup: input))
    }

    static func matchingPersonalWords(for input: String, fuzzyMask: Int, limit: Int,
                                      in index: PersonalWordIndex) -> [PinyinWord] {
        var result = [PinyinWord]()
        var seen = Set<String>()
        // A pin applies only to its exact reading. It never changes usage
        // counts or displaces the ordinary first choice of a fuzzy spelling.
        if limit > 0, let pinned = index.pins[input] {
            result.append(PinyinWord(text: pinned, code: input))
            seen.insert(pinned)
        }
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
            if sqlite3_changes(db) > 0, original == nil || original?.code != normalizedCode || original?.term != term {
                try markSource(.manual, pair: [normalizedCode, term])
            }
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
            if sqlite3_changes(db) > 0 { try markSource(.learned, pair: [code, term]) }
            try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [code, term])
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        notify(.pinyinCandidateSettingsChanged)
    }

    func deletePendingWord(code: String, term: String) throws {
        try transaction {
            try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", [code, term])
            try advanceEpoch(.personal)
        }
    }

    func exportPersonalWordsTSV() throws -> String {
        let entries = try personalWords()
        return entries.map { "\($0.term)\t\($0.code)" }.joined(separator: "\n") + (entries.isEmpty ? "" : "\n")
    }

    func learn(_ word: PinyinWord) throws {
        if let background {
            let generation = try epoch(.personal)
            let index = cachedPersonalIndex?.value
            let id = index?.noteUse(of: word) == true ? index?.receipt : nil
            background.submit(epoch: generation, category: .personal, optimistic: id) { store in
                try store.countSelection(word)
            }
            return
        }
        let before = try personalWordsVersion()
        try transaction { try countSelection(word) }
        // Choosing a personal word is frequent; with tens of thousands of words a reload would stall the next
        // keystroke. When this update is the only change since the index was loaded, apply it in place.
        guard let cached = cachedPersonalIndex, cached.version == before, sqlite3_changes(db) == 1 else { return }
        let after = try personalWordsVersion()
        if after == before + 1, cached.value.noteUse(of: word) { cachedPersonalIndex = (after, cached.value) }
    }

    func recordNewWord(_ word: PinyinWord, alternateCodes: [String] = []) throws {
        guard word.text.count >= 2 else { return }
        if let background {
            let overrides = domainOverrides
            background.submit(epoch: try epoch(.personal), category: .personal, optimistic: nil) { store in
                store.domainOverrides = overrides
                defer { store.domainOverrides = DomainOverrides() }
                try store.recordNewWord(word, alternateCodes: alternateCodes)
            }
            return
        }
        guard let systemWords else { throw PinyinDataError("无法读取系统词库的新词校验索引。") }
        var candidateCodes = [word.code]
        for alt in alternateCodes where alt != word.code && !candidateCodes.contains(alt) {
            candidateCodes.append(alt)
        }
        let codeSlots = Array(repeating: "?", count: candidateCodes.count).joined(separator: ",")
        try transaction {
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
                if known { try markSource(.learned, pair: pair) }
            }
            if known { try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", pair) }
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
            if !seen.insert(word).inserted { result.duplicates += 1; result.inFileDuplicates += 1; continue }
            var present = false
            try run(lookup, [word.code, word.text]) { _ in present = true }
            if present { result.duplicates += 1; result.unchanged.append(word) } else { result.words.append(word) }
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
                    if sqlite3_changes(db) > 0 { try markSource(.mcp, pair: [item.code, item.term]) }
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
                if sqlite3_changes(db) > 0 {
                    added += 1
                    try markSource(.file, pair: [word.code, word.text])
                }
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

extension PinyinLexicon {
    // Only a right click reads the editable state. A normal keystroke sees
    // pins in the same immutable snapshot as the other personal matches.
    private func pinnedWords(code: String? = nil) throws -> [String: String] {
        var result = [String: String]()
        let suffix = code == nil ? "" : " WHERE code=?"
        try run("SELECT code,term FROM pinyin_word_pins" + suffix, code.map { [$0] } ?? []) { row in
            result[String(cString: sqlite3_column_text(row, 0))] = String(cString: sqlite3_column_text(row, 1))
        }
        return result
    }

    struct CandidateRecord: Equatable {
        let word: PinyinWord
        fileprivate var rowID: Int64?
        fileprivate var pin: String?
        fileprivate(set) var uses: Int?
        fileprivate(set) var confirmations: Int?
        var pinned: Bool { pin == word.text }
    }

    enum CandidateEdit {
        case pin, unpin, increase, decrease, forget
    }

    struct CandidateChange {
        let before: CandidateRecord
        let after: CandidateRecord
    }

    func candidateRecord(_ word: PinyinWord) throws -> CandidateRecord {
        var record = CandidateRecord(word: word)
        try run("""
            SELECT w.rowid,w.uses,c.confirmations,p.term FROM (SELECT ? AS code, ? AS term) AS requested
            LEFT JOIN pinyin_words w USING(code,term)
            LEFT JOIN pinyin_word_confirmations c USING(code,term)
            LEFT JOIN pinyin_word_pins p USING(code)
            """, [word.code, word.text]) { row in
            if sqlite3_column_type(row, 0) != SQLITE_NULL {
                record.rowID = sqlite3_column_int64(row, 0)
                record.uses = Int(sqlite3_column_int64(row, 1))
            }
            if sqlite3_column_type(row, 2) != SQLITE_NULL { record.confirmations = Int(sqlite3_column_int64(row, 2)) }
            if let pin = sqlite3_column_text(row, 3) { record.pin = String(cString: pin) }
        }
        return record
    }

    @discardableResult
    func editCandidate(_ record: CandidateRecord, _ edit: CandidateEdit) throws -> CandidateChange {
        let word = record.word
        guard !word.code.isEmpty, word.code.utf8.allSatisfy({ (97...122).contains($0) }),
              !word.text.isEmpty, Self.cleanedTerm(word.text) == word.text,
              word.text.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PinyinDataError("无法确认这个候选的词条或读音。")
        }
        var next = record
        switch edit {
        case .pin:
            next.pin = word.text
            next.uses = record.uses ?? 0
        case .unpin:
            if record.pinned { next.pin = nil }
        case .increase:
            let count = record.uses ?? 0
            guard count < Int.max - 1 else { throw PinyinDataError("权重已达到上限。") }
            next.uses = count + 1
        case .decrease:
            if let uses = record.uses, uses > 0 { next.uses = uses - 1 }
        case .forget:
            if record.pinned { next.pin = nil }
            next.uses = nil
            next.confirmations = nil
        }
        if next.uses != nil { next.confirmations = nil }
        return try replaceCandidate(record, with: next)
    }

    func undoCandidateEdit(_ change: CandidateChange) throws {
        _ = try replaceCandidate(change.after, with: change.before)
    }

    /// Menus keep running while the settings window or another client can
    /// change this reading. Compare and apply together, including on undo.
    private func replaceCandidate(_ old: CandidateRecord, with next: CandidateRecord) throws -> CandidateChange {
        let word = old.word
        let pair = [word.code, word.text]
        var saved = next
        try transaction {
            guard old.word == next.word, old != next, try candidateRecord(word) == old else {
                throw PinyinDataError("词条已变化，请重新打开候选菜单。")
            }
            if let uses = next.uses {
                if old.uses != nil {
                    try run("UPDATE pinyin_words SET uses=? WHERE code=? AND term=?", [String(uses)] + pair)
                } else {
                    // Restoring a forgotten entry preserves insertion order for tied weights.
                    try run("INSERT INTO pinyin_words(code,term,uses,rowid) VALUES(?,?,?,NULLIF(?,''))",
                            pair + [String(uses), next.rowID.map(String.init) ?? ""])
                    try markSource(.manual, pair: pair)
                }
            } else if old.uses != nil {
                try run("DELETE FROM pinyin_words WHERE code=? AND term=?", pair)
            }
            if let count = next.confirmations {
                try run("INSERT INTO pinyin_word_confirmations(code,term,confirmations) VALUES(?,?,?)", pair + [String(count)])
            } else if old.confirmations != nil {
                try run("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?", pair)
            }
            if old.pin != next.pin {
                if let pin = next.pin {
                    guard try candidateRecord(PinyinWord(text: pin, code: word.code)).uses != nil else {
                        throw PinyinDataError("原置顶词已删除，无法恢复。")
                    }
                    try run("INSERT OR REPLACE INTO pinyin_word_pins(code,term) VALUES(?,?)", [word.code, pin])
                } else {
                    try run("DELETE FROM pinyin_word_pins WHERE code=?", [word.code])
                }
                try run("INSERT INTO pinyin_delta DEFAULT VALUES")
                try run("""
                    INSERT INTO pinyin_preferences(name,value) VALUES('personal_words_version',1)
                    ON CONFLICT(name) DO UPDATE SET value=value+1
                    """)
            }
            // DELETE already advances this barrier via pinyin_words_forget.
            if old.uses == nil || next.uses != nil { try advanceEpoch(.personal) }
            saved = try candidateRecord(word)
        }
        notify(.pinyinCandidateSettingsChanged)
        return CandidateChange(before: old, after: saved)
    }
}

extension PinyinLexicon {
    /// Ordinary choices keep two preceding Han characters. An accepted
    /// follow-up correction additionally needs the next one or two Han
    /// characters, so "邮箱地址" and "油箱加满" stay independent.
    static func choiceKey(after context: String) -> String? {
        let key = context.suffix(2)
        guard key.count == 2, key.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { return nil }
        return String(key)
    }

    func recordContextChoice(after context: String, term: String,
                             day: Int = Int(Date().timeIntervalSince1970 / 86400)) throws {
        guard let key = Self.choiceKey(after: context), (2...4).contains(term.count),
              term.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { return }
        try adjustChoice(key: key, term: term, day: day)
    }

    private static func followupKey(context: String, following: String) -> String? {
        let next = following.prefix(2).prefix { $0.unicodeScalars.allSatisfy(\.properties.isIdeographic) }
        guard !next.isEmpty else { return nil }
        return ">" + (choiceKey(after: context) ?? "") + "/" + next
    }

    func recordFollowup(context: String, following: String, term: String, undo: Bool = false,
                        day: Int = Int(Date().timeIntervalSince1970 / 86400)) throws {
        guard let key = Self.followupKey(context: context, following: following), (1...8).contains(term.count),
              term.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { return }
        try adjustChoice(key: key, term: term, day: day, undo: undo)
    }

    func followupScores(context: String, following: String,
                        day: Int = Int(Date().timeIntervalSince1970 / 86400)) throws -> [String: Double] {
        guard let key = Self.followupKey(context: context, following: following) else { return [:] }
        return try choiceScores(key: key, day: day)
    }

    func recordTypo(_ input: String, term: String, day: Int = Int(Date().timeIntervalSince1970 / 86400)) throws {
        guard (4...21).contains(input.utf8.count), input.utf8.allSatisfy({ (97...122).contains($0) }),
              (2...8).contains(term.count), term.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { return }
        try adjustChoice(key: "!" + input, term: term, day: day)
    }

    func prefersTypo(_ input: String, term: String,
                     day: Int = Int(Date().timeIntervalSince1970 / 86400)) throws -> Bool {
        try choiceScores(key: "!" + input, day: day)[term] != nil
    }

    /// Reuse confirmed whole words. Repeating one word alone must never train a general rule.
    func learnedSlips(day: Int = Int(Date().timeIntervalSince1970 / 86400),
                      classify: (String, String) -> String?) throws -> Set<String> {
        let revision = try cacheVersions().context
        if let cachedSlips, cachedSlips.day == day, cachedSlips.revision == revision { return cachedSlips.patterns }
        var examples = [String: String](), patterns = Set<String>()
        try run("""
            SELECT term,uses,day,previous FROM pinyin_context_choices
            WHERE previous GLOB '!*' AND uses>=2 ORDER BY day DESC,uses DESC LIMIT 64
            """) { row in
            guard Self.choiceScore(row, day: day) >= 1.5 else { return }
            let word = String(cString: sqlite3_column_text(row, 0))
            let input = String(String(cString: sqlite3_column_text(row, 3)).dropFirst())
            guard let slip = classify(input, word) else { return }
            if let other = examples[slip], other != word { patterns.insert(slip) }
            examples[slip] = word
        }
        cachedSlips = (day, revision, patterns)
        return patterns
    }

    private func adjustChoice(key: String, term: String, day: Int, undo: Bool = false) throws {
        if let background {
            background.submit(epoch: try epoch(.personal), category: .personal, optimistic: nil) { store in
                try store.adjustChoice(key: key, term: term, day: day, undo: undo)
            }
            return
        }
        try transaction {
            if undo {
                try run("UPDATE pinyin_context_choices SET uses=uses-1 WHERE previous=? AND term=? AND uses>0", [key, term])
                try run("DELETE FROM pinyin_context_choices WHERE previous=? AND term=? AND uses=0", [key, term])
                return
            }
            let settings = try candidateSettings()
            switch key.first {
            case "!": guard settings.offlineCorrectionEnabled else { return }
            case ">": guard settings.followupCorrectionEnabled else { return }
            default: guard settings.neuralRerankEnabled else { return }
            }
            try run("""
                INSERT INTO pinyin_context_choices(previous,term,uses,day) VALUES(?,?,1,?)
                ON CONFLICT(previous,term) DO UPDATE SET
                    uses=CASE WHEN excluded.day-day>60 THEN 1 ELSE min(uses+1,16) END,
                    day=excluded.day
                """, [key, term, String(day)])
            // Bound each lookup as well as the whole store. These run off the IMK thread.
            try run("""
                DELETE FROM pinyin_context_choices WHERE previous=? AND term IN (
                    SELECT term FROM pinyin_context_choices WHERE previous=? ORDER BY day DESC, uses DESC
                    LIMIT -1 OFFSET 32)
                """, [key, key])
            try run("""
                DELETE FROM pinyin_context_choices WHERE (previous,term) IN (
                    SELECT previous,term FROM pinyin_context_choices ORDER BY day,uses
                    LIMIT max(0, (SELECT count(*) FROM pinyin_context_choices)-10000))
                """)
        }
    }

    func contextScores(after context: String, day: Int = Int(Date().timeIntervalSince1970 / 86400)) throws -> [String: Double] {
        guard let key = Self.choiceKey(after: context) else { return [:] }
        return try choiceScores(key: key, day: day)
    }

    private static func choiceScore(_ row: OpaquePointer, day: Int) -> Double {
        let age = max(0, Double(day) - sqlite3_column_double(row, 2))
        return sqlite3_column_double(row, 1) * exp2(-age / 30)
    }

    private func choiceScores(key: String, day: Int) throws -> [String: Double] {
        let revision = try cacheVersions().context
        if let cached = cachedChoiceScores, cached.key == key, cached.day == day,
           cached.revision == revision { return cached.scores }
        var scores = [String: Double]()
        try run("SELECT term,uses,day FROM pinyin_context_choices WHERE previous=? AND uses>=2", [key]) { row in
            let score = Self.choiceScore(row, day: day)
            if score >= 1.5 { scores[String(cString: sqlite3_column_text(row, 0))] = score }
        }
        cachedChoiceScores = (key, day, revision, scores)
        return scores
    }

    func contextChoiceCount() throws -> Int {
        var count = 0
        try run("SELECT count(*) FROM pinyin_context_choices") { count = Int(sqlite3_column_int64($0, 0)) }
        return count
    }

    @discardableResult
    func clearContextChoices() throws -> Int {
        var removed = 0
        try transaction {
            try run("DELETE FROM pinyin_context_choices")
            removed = Int(sqlite3_changes(db))
            try advanceEpoch(.personal)
        }
        return removed
    }
}

extension PinyinLexicon {
    enum WordSource: String, Codable, CaseIterable {
        case unknown = "未知", learned = "自动学习", manual = "手动", file = "文件导入", mcp = "MCP"
    }

    struct ManagedWord: Codable, Equatable {
        let code: String
        let term: String
        let weight: Int
        let source: WordSource
        let selections: Int
        let lastUsed: Int64?
        let created: Int64?
        let pinned: Bool
        var entry: PersonalWordEntry { .init(code: code, term: term, uses: weight) }
        var key: PinyinWord { .init(text: term, code: code) }

        func inactive(at now: Date = Date()) -> Bool {
            guard let since = lastUsed ?? created else { return false }
            return now.timeIntervalSince1970 - Double(since) > 90 * 86400
        }
    }

    private func markSource(_ source: WordSource, pair: [String]) throws {
        try run("""
            INSERT OR IGNORE INTO pinyin_word_metadata(code,term,source,created)
            VALUES(?,?,?,unixepoch())
            """, pair + [source.rawValue])
    }

    private func countSelection(_ word: PinyinWord) throws {
        let pair = [word.code, word.text]
        try run("UPDATE pinyin_words SET uses=uses+1 WHERE code=? AND term=?", pair)
        guard sqlite3_changes(db) > 0 else { return }
        try run("""
            INSERT INTO pinyin_word_metadata(code,term,source,created,last_used,selections)
            VALUES(?,?,'未知',0,unixepoch(),1)
            ON CONFLICT(code,term) DO UPDATE SET last_used=excluded.last_used,selections=selections+1
            """, pair)
    }

    func managedWords() throws -> [ManagedWord] {
        var words = [ManagedWord]()
        try run("""
            SELECT w.code,w.term,w.uses,m.source,m.selections,m.last_used,m.created,p.term
            FROM pinyin_words w LEFT JOIN pinyin_word_metadata m USING(code,term)
            LEFT JOIN pinyin_word_pins p USING(code,term) ORDER BY w.rowid
            """) { row in
            func text(_ i: Int32) -> String { sqlite3_column_text(row, i).map { String(cString: $0) } ?? "" }
            let date = sqlite3_column_int64(row, 5), created = sqlite3_column_int64(row, 6)
            words.append(.init(code: text(0), term: text(1), weight: Int(sqlite3_column_int64(row, 2)),
                               source: WordSource(rawValue: text(3)) ?? .unknown,
                               selections: Int(sqlite3_column_int64(row, 4)),
                               lastUsed: date > 0 ? date : nil, created: created > 0 ? created : nil,
                               pinned: sqlite3_column_type(row, 7) != SQLITE_NULL))
        }
        return words
    }

    func unusualReading(_ word: ManagedWord) -> Bool {
        guard !aiSyllables.isEmpty else { return word.code.isEmpty || !word.code.utf8.allSatisfy { (97...122).contains($0) } }
        let latin = Set(word.term.lowercased().split { !$0.isASCII || !$0.isLetter }.map(String.init))
        return !Self.canSegmentReading(word.code, syllables: aiSyllables, latin: latin)
    }

    func adjustWeights(_ words: [PersonalWordEntry], by amount: Int) throws {
        guard !words.isEmpty, [-1, 1].contains(amount) else { return }
        try transaction {
            let statement = try prepare("UPDATE pinyin_words SET uses=max(0,uses+?) WHERE code=? AND term=? AND uses=?")
            defer { sqlite3_finalize(statement) }
            for entry in words {
                guard amount < 0 || entry.uses < Int.max else { throw PinyinDataError("权重已达上限。") }
                try run(statement, [String(amount), entry.code, entry.term, String(entry.uses)])
                guard sqlite3_changes(db) == 1 else { throw PinyinDataError("词库已更新，请刷新后再调权。") }
            }
        }
        notify(.pinyinCandidateSettingsChanged)
    }

    private struct Archive: Codable {
        let version: Int
        let saved: Date
        let words: [ManagedWord]
    }

    private var archiveDirectory: URL {
        databaseURL.deletingLastPathComponent()
            .appendingPathComponent(databaseURL.lastPathComponent + ".personal-backups", isDirectory: true)
    }

    private func validateArchiveDirectory() throws {
        let type = try archiveDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard type.isDirectory == true, type.isSymbolicLink == false else { throw PinyinDataError("个人词库备份目录无效。") }
    }

    func backups() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: archiveDirectory.path) else { return [] }
        try validateArchiveDirectory()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let files = try FileManager.default.contentsOfDirectory(at: archiveDirectory, includingPropertiesForKeys: Array(keys))
        return files.filter { file in
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", name.hasPrefix("words-"), name.utf8.count == 56,
                  name.dropFirst(19).first == "-", Self.backupDate(file) != nil,
                  UUID(uuidString: String(name.suffix(36))) != nil,
                  let type = try? file.resourceValues(forKeys: keys) else { return false }
            return type.isRegularFile == true && type.isSymbolicLink == false
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func automaticBackups() throws -> Bool {
        var enabled = false
        try run("SELECT value FROM pinyin_preferences WHERE name='personal_backups'") {
            enabled = sqlite3_column_int($0, 0) != 0
        }
        return enabled
    }

    func setAutomaticBackups(_ enabled: Bool) throws {
        if enabled, try !automaticBackups() { try backup() }
        try setPreference("personal_backups", enabled ? "1" : "0")
    }

    func backupIfDue(now: Date = Date()) throws {
        guard try automaticBackups() else { return }
        if let last = try backups().first, let saved = Self.backupDate(last),
           now.timeIntervalSince(saved) < 86400 { return }
        guard try personalWordCount() > 0 else { return }
        _ = try backup(now: now)
    }

    static func backupDate(_ file: URL) -> Date? {
        guard let stamp = Int64(file.lastPathComponent.dropFirst(6).prefix(13)) else { return nil }
        return Date(timeIntervalSince1970: Double(stamp) / 1000)
    }

    @discardableResult
    func backup(now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: archiveDirectory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try validateArchiveDirectory()
        let name = "words-\(Int64(now.timeIntervalSince1970 * 1000))-\(UUID().uuidString).json"
        let target = archiveDirectory.appendingPathComponent(name)
        let data = try JSONEncoder().encode(Archive(version: 1, saved: now, words: managedWords()))
        guard data.count <= 256 * 1024 * 1024 else { throw PinyinDataError("个人词库备份超过 256 MB。") }
        try data.write(to: target, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        // unlink never recursively removes a directory, even if a path was replaced after listing.
        for file in try backups().dropFirst(14) where file != target { _ = unlink(file.path) }
        return target
    }

    private func readBackup(_ file: URL) throws -> [ManagedWord] {
        guard try backups().contains(file), let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 256 * 1024 * 1024
        else { throw PinyinDataError("备份文件不可用。") }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file))
        guard archive.version == 1, archive.saved.timeIntervalSince1970.isFinite,
              archive.words.allSatisfy({
            !$0.term.isEmpty && !$0.term.utf8.contains(0) && !$0.code.utf8.contains(0) && $0.weight >= 0 && $0.selections >= 0
        }) else { throw PinyinDataError("备份不完整或版本不兼容。") }
        return archive.words
    }

    struct RestorePreview {
        fileprivate let words: [ManagedWord]
        fileprivate let revision: Int64
        let added: Int
        let removed: Int
        let updated: Int
    }

    func restorePreview(_ file: URL) throws -> RestorePreview {
        let restored = try readBackup(file)
        let revision = try personalWordsVersion()
        let current = try managedWords()
        let old = Dictionary(current.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let fresh = Set(restored.map(\.key))
        let changed = restored.filter { old[$0.key] != nil && old[$0.key] != $0 }.count
        return .init(words: restored, revision: revision, added: fresh.subtracting(old.keys).count,
                     removed: Set(old.keys).subtracting(fresh).count, updated: changed)
    }

    func restore(_ preview: RestorePreview) throws {
        guard try personalWordsVersion() == preview.revision else {
            throw PinyinDataError("预览后词库已变化，请重新预览。")
        }
        // Keep the previous state recoverable even if the replacement later fails.
        try backup()
        try transaction {
            guard try personalWordsVersion() == preview.revision else {
                throw PinyinDataError("预览后词库已变化，请重新预览。")
            }
            // Rebuild in insertion order to preserve the tie-breaker. The
            // normal deletion triggers also forget context for removed words.
            try run("CREATE TEMP TABLE retained_choices AS SELECT * FROM pinyin_context_choices WHERE term IN (SELECT term FROM pinyin_words)")
            try run("DELETE FROM pinyin_words")
            try run("DELETE FROM pinyin_word_pins")
            let word = try prepare("INSERT INTO pinyin_words(code,term,uses) VALUES(?,?,?)")
            defer { sqlite3_finalize(word) }
            let metadata = try prepare("""
                INSERT INTO pinyin_word_metadata(code,term,source,created,last_used,selections)
                VALUES(?,?,?,?,NULLIF(?,''),?)
                """)
            defer { sqlite3_finalize(metadata) }
            let clear = try prepare("DELETE FROM pinyin_word_confirmations WHERE code=? AND term=?")
            defer { sqlite3_finalize(clear) }
            for item in preview.words {
                let pair = [item.code, item.term]
                try run(word, pair + [String(item.weight)])
                try run(metadata, pair + [item.source.rawValue, String(item.created ?? 0),
                                          item.lastUsed.map(String.init) ?? "", String(item.selections)])
                try run(clear, pair)
                if item.pinned { try run("INSERT INTO pinyin_word_pins(code,term) VALUES(?,?)", pair) }
            }
            try run("INSERT OR IGNORE INTO pinyin_context_choices SELECT * FROM retained_choices WHERE term IN (SELECT term FROM pinyin_words)")
            try run("DROP TABLE retained_choices")
            try advanceEpoch(.personal)
        }
        notify(.pinyinCandidateSettingsChanged)
    }
}
