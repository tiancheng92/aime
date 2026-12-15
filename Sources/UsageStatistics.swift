import Foundation
import OSLog
import SQLite3
import Synchronization

/// Token counts shared by text and transcription responses. Only the provider determines the cost currency.
struct ResponseUsage {
    let input: Int?
    let output: Int?
    let total: Int?
    let cachedInput: Int?
    let cost: Double?
    let serviceTier: String?

    init?(_ reply: [String: Any]) {
        guard let usage = reply["usage"] as? [String: Any] else { return nil }
        func tokens(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let count = number as? Int, count >= 0 else { return nil }
            return count
        }
        let details = usage["prompt_tokens_details"] as? [String: Any]
        let inputDetails = usage["input_token_details"] as? [String: Any]
        let hit = tokens(usage["prompt_cache_hit_tokens"])
            ?? tokens(details?["cached_tokens"])
            ?? tokens(inputDetails?["cached_tokens"])
        let miss = tokens(usage["prompt_cache_miss_tokens"])
        if let reported = tokens(usage["prompt_tokens"]) ?? tokens(usage["input_tokens"]) { input = reported }
        else if let hit, let miss, hit <= Int.max - miss { input = hit + miss }
        else { input = nil }
        output = tokens(usage["completion_tokens"]) ?? tokens(usage["output_tokens"])
        total = tokens(usage["total_tokens"])
        if let input, let hit, hit <= input, miss == nil || miss == input - hit { cachedInput = hit }
        else if let input, hit == nil, let miss, miss <= input { cachedInput = input - miss }
        else { cachedInput = nil }

        serviceTier = reply["service_tier"] as? String
        if let number = usage["cost"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
           number.doubleValue.isFinite, number.doubleValue >= 0 {
            cost = number.doubleValue
        } else {
            cost = nil
        }
    }
}

struct DailyUsage: Equatable {
    let day: String
    var characters = 0
    var inputTokens = 0
    var outputTokens = 0
    var totalTokens = 0
    var incompleteRequests = 0
    var requests = 0
    var missingInput = 0
    var missingOutput = 0
    var missingTotal = 0

    var trackedRequests = 0
    var localHits = 0
    var cacheRequests = 0
    var cacheInputTokens = 0
    var cachedInputTokens = 0
    var cnyRequests = 0
    var usdRequests = 0
    var cnyNanounits = 0
    var usdNanounits = 0

    var localCacheText: String {
        percentage(localHits, outOf: Double(localHits) + Double(trackedRequests), covered: trackedRequests)
    }

    var serverCacheText: String {
        percentage(cachedInputTokens, outOf: Double(cacheInputTokens), covered: cacheRequests)
    }

    private func percentage(_ hits: Int, outOf denominator: Double, covered: Int) -> String {
        guard denominator > 0 else { return covered < requests ? "未知" : "—" }
        let percent = String(format: "%.1f%%", 100 * Double(hits) / denominator)
        return covered < requests ? percent + "（部分）" : percent
    }

    var costText: String {
        guard requests > 0 else { return "0" }
        func amount(_ nanounits: Int) -> String {
            NSDecimalNumber(decimal: Decimal(nanounits) / 1_000_000_000).stringValue
        }
        var amounts: [String] = []
        if cnyRequests > 0 { amounts.append("¥" + amount(cnyNanounits)) }
        if usdRequests > 0 { amounts.append("$" + amount(usdNanounits)) }
        guard !amounts.isEmpty else { return "未知" }
        // Each currency gets its own line; the two are never added together.
        return amounts.joined(separator: "\n") + (costCoverageIsPartial ? "（部分）" : "")
    }

    /// Some responses in this row carry no price, so the cost is a lower bound.
    var costCoverageIsPartial: Bool { cnyRequests + usdRequests < requests }

    /// Responses that should have reported tokens but reported some of them missing.
    var hasMissingTokens: Bool { missingInput + missingOutput + missingTotal > 0 }

    func tokenText(_ tokens: Int, missing: Int) -> String {
        if missing == 0 { return String(tokens) }
        return missing == requests ? "未知" : "≥\(tokens)"
    }
}

final class UsageStatistics: @unchecked Sendable {
    // A read in the settings window includes completed submissions from all input clients in this process.
    private static let queue = DispatchQueue(label: "io.github.tiancheng92.inputmethod.aime.usage-statistics", qos: .utility)
    private static let newCounters = ["tracked_requests", "local_hits", "cache_requests", "cache_input", "cached_input",
                                      "cny_requests", "usd_requests", "cny_nanounits", "usd_nanounits"]
    private static let counters = ["characters", "input", "output", "total", "incomplete", "requests",
                                   "missing_input", "missing_output", "missing_total"] + newCounters
    private static let selectColumns = (["day"] + counters).joined(separator: ",")
    private static let upsert = """
        INSERT INTO daily_usage(\(selectColumns))
        VALUES(\(Array(repeating: "?", count: counters.count + 1).joined(separator: ",")))
        ON CONFLICT(day) DO UPDATE SET \(counters.map { "\($0)=\($0)+excluded.\($0)" }.joined(separator: ","))
        """
    private let databaseURL: URL
    private let log = Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "usage")
    private var database: OpaquePointer?
    private var updateStatement: OpaquePointer?
    private let pendingCharacters = Mutex<[String: Int]>([:])

    init(databaseURL: URL) { self.databaseURL = databaseURL }
    deinit {
        sqlite3_finalize(updateStatement)
        sqlite3_close(database)
    }

    static func visibleCount(_ text: String) -> Int {
        text.reduce(into: 0) { count, character in
            if !character.isWhitespace && character.unicodeScalars.contains(where: {
                ![.control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator].contains($0.properties.generalCategory)
            }) { count += 1 }
        }
    }

    private static func day(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    func record(text: String, at date: Date = Date()) {
        let count = Self.visibleCount(text)
        guard count > 0 else { return }
        let day = Self.day(for: date)
        // Merge bursts only while the writer is busy. Schedule before unlocking
        // so a subsequent days() on any instance still observes every submission.
        pendingCharacters.withLock { pending in
            let schedule = pending.isEmpty
            pending[day, default: 0] += count
            guard schedule else { return }
            Self.queue.async { [self] in
                let batch = pendingCharacters.withLock { counts in
                    defer { counts = [:] }
                    return counts
                }
                for (day, characters) in batch {
                    write(DailyUsage(day: day, characters: characters))
                }
            }
        }
    }

    func recordLocalHit(at date: Date = Date()) {
        append(DailyUsage(day: Self.day(for: date), localHits: 1))
    }

    /// - Parameter billedByTokens: false for responses that are not metered in tokens at all (such as
    ///   transcriptions billed by duration); their missing token counts are not "incomplete usage".
    func recordRequest(input: Int?, output: Int?, total: Int?, cachedInput: Int? = nil,
                       estimatedCNY: Double? = nil, estimatedUSD: Double? = nil, billedByTokens: Bool = true,
                       at date: Date = Date()) {
        var input = input.flatMap { $0 >= 0 ? $0 : nil }
        var output = output.flatMap { $0 >= 0 ? $0 : nil }
        var total = total.flatMap { $0 >= 0 ? $0 : nil }
        // Any two of the three determine the third.
        if total == nil, let input, let output, input <= Int.max - output { total = input + output }
        if input == nil, let output, let total, output <= total { input = total - output }
        if output == nil, let input, let total, input <= total { output = total - input }
        let metered = billedByTokens || input != nil || output != nil || total != nil
        let hits = cachedInput.flatMap { hits in input.flatMap { (0...$0).contains(hits) ? hits : nil } }
        func nanounits(_ amount: Double?) -> Int? {
            guard let amount, amount >= 0, amount.isFinite else { return nil }
            return Int(exactly: (amount * 1_000_000_000).rounded())
        }
        let cny = estimatedUSD == nil ? nanounits(estimatedCNY) : nil
        let usd = estimatedCNY == nil ? nanounits(estimatedUSD) : nil
        append(DailyUsage(day: Self.day(for: date), inputTokens: input ?? 0, outputTokens: output ?? 0,
                          totalTokens: total ?? 0,
                          incompleteRequests: metered && (input == nil || output == nil || total == nil) ? 1 : 0,
                          requests: 1, missingInput: metered && input == nil ? 1 : 0, missingOutput: metered && output == nil ? 1 : 0,
                          missingTotal: metered && total == nil ? 1 : 0, trackedRequests: 1, cacheRequests: hits == nil ? 0 : 1,
                          cacheInputTokens: hits == nil ? 0 : (input ?? 0), cachedInputTokens: hits ?? 0,
                          cnyRequests: cny == nil ? 0 : 1, usdRequests: usd == nil ? 0 : 1,
                          cnyNanounits: cny ?? 0, usdNanounits: usd ?? 0))
    }

    private func connection() throws -> OpaquePointer {
        if let database { return database }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let handle else { sqlite3_close(handle); throw error(rc) }
        sqlite3_busy_timeout(handle, 1500)
        func execute(_ sql: String) throws {
            let rc = sqlite3_exec(handle, sql, nil, nil, nil)
            guard rc == SQLITE_OK else { throw error(rc) }
        }
        do {
            // IMK clients can open the same pre-upgrade database from different processes.
            try execute("BEGIN IMMEDIATE")
            let fields = Self.counters.map { "\($0) INTEGER NOT NULL DEFAULT 0" }.joined(separator: ",")
            try execute("CREATE TABLE IF NOT EXISTS daily_usage (day TEXT PRIMARY KEY, \(fields))")
            for name in Self.newCounters where sqlite3_table_column_metadata(handle, nil, "daily_usage", name,
                                                                            nil, nil, nil, nil, nil) != SQLITE_OK {
                try execute("ALTER TABLE daily_usage ADD COLUMN \(name) INTEGER NOT NULL DEFAULT 0")
            }
            try execute("COMMIT")
        } catch {
            sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            sqlite3_close(handle)
            throw error
        }
        database = handle
        return handle
    }

    private func error(_ code: Int32) -> NSError {
        NSError(domain: "AIME.Usage", code: Int(code), userInfo: [NSLocalizedDescriptionKey: "无法访问使用统计（SQLite \(code)）。"])
    }

    private func statement(_ sql: String) throws -> OpaquePointer {
        var result: OpaquePointer?
        let rc = sqlite3_prepare_v2(try connection(), sql, -1, &result, nil)
        guard rc == SQLITE_OK, let result else { throw error(rc) }
        return result
    }

    private func append(_ row: DailyUsage) {
        Self.queue.async { [self] in write(row) }
    }

    // All writes and reads share the same serial queue. Rebind every column,
    // including zeroes, before stepping the cached UPSERT.
    private func write(_ row: DailyUsage) {
        do {
            let update = try updateStatement ?? statement(Self.upsert)
            updateStatement = update
            defer { sqlite3_reset(update) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let bound = sqlite3_bind_text(update, 1, row.day, -1, transient)
            guard bound == SQLITE_OK else { throw error(bound) }
            let counts = [row.characters, row.inputTokens, row.outputTokens, row.totalTokens, row.incompleteRequests,
                          row.requests, row.missingInput, row.missingOutput, row.missingTotal,
                          row.trackedRequests, row.localHits, row.cacheRequests, row.cacheInputTokens, row.cachedInputTokens,
                          row.cnyRequests, row.usdRequests, row.cnyNanounits, row.usdNanounits]
            for (i, count) in counts.enumerated() {
                let rc = sqlite3_bind_int64(update, Int32(i + 2), Int64(count))
                guard rc == SQLITE_OK else { throw error(rc) }
            }
            let rc = sqlite3_step(update)
            guard rc == SQLITE_DONE else { throw error(rc) }
        } catch { log.error("统计写入失败：\(error.localizedDescription, privacy: .public)") }
    }

    func days(at date: Date = Date()) throws -> [DailyUsage] {
        let today = Self.day(for: date)
        return try Self.queue.sync {
            let query = try statement("""
                SELECT \(Self.selectColumns)
                FROM daily_usage ORDER BY day DESC
                """)
            defer { sqlite3_finalize(query) }
            var result: [DailyUsage] = []
            var rc = sqlite3_step(query)
            while rc == SQLITE_ROW {
                guard let rawDay = sqlite3_column_text(query, 0) else { rc = sqlite3_step(query); continue }
                func count(_ column: Int32) -> Int { Int(sqlite3_column_int64(query, column)) }
                result.append(DailyUsage(day: String(cString: rawDay), characters: count(1),
                                        inputTokens: count(2), outputTokens: count(3), totalTokens: count(4),
                                        incompleteRequests: count(5), requests: count(6), missingInput: count(7),
                                        missingOutput: count(8), missingTotal: count(9),
                                        trackedRequests: count(10), localHits: count(11), cacheRequests: count(12),
                                        cacheInputTokens: count(13), cachedInputTokens: count(14), cnyRequests: count(15),
                                        usdRequests: count(16), cnyNanounits: count(17), usdNanounits: count(18)))
                rc = sqlite3_step(query)
            }
            guard rc == SQLITE_DONE else { throw error(rc) }
            if let index = result.firstIndex(where: { $0.day == today }) {
                let current = result.remove(at: index)
                result.insert(current, at: 0)
            } else { result.insert(DailyUsage(day: today), at: 0) }
            return result
        }
    }
}
