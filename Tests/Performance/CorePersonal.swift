import Darwin
import Foundation
import Synchronization

private struct MemoryReading: Encodable, Sendable {
    var heap_bytes: Int
    var phys_bytes: UInt64
    var peak_phys_bytes: UInt64
    var peak_rss_bytes: Int
    var samples = 1

    init() {
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        var info = rusage_info_v4(), usage = rusage()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(result == 0 && getrusage(RUSAGE_SELF, &usage) == 0)
        heap_bytes = heap.size_in_use
        phys_bytes = info.ri_phys_footprint
        peak_phys_bytes = info.ri_lifetime_max_phys_footprint
        peak_rss_bytes = usage.ru_maxrss // Darwin reports bytes.
    }
}

/// Sample only during construction. Heap and footprint maxima are sampled independently.
/// The two kernel high-water marks cover the process lifetime.
private final class PeakSampler: Sendable {
    private let peak = Mutex(MemoryReading())
    private func sample() {
        let now = MemoryReading()
        peak.withLock {
            $0.heap_bytes = max($0.heap_bytes, now.heap_bytes)
            $0.phys_bytes = max($0.phys_bytes, now.phys_bytes)
            $0.peak_phys_bytes = max($0.peak_phys_bytes, now.peak_phys_bytes)
            $0.peak_rss_bytes = max($0.peak_rss_bytes, now.peak_rss_bytes)
            $0.samples += 1
        }
    }

    func during(_ work: () throws -> Void) rethrows -> MemoryReading {
        let queue = DispatchQueue(label: "aime.benchmark.personal-memory")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(3))
        timer.setEventHandler { self.sample() }
        timer.resume()
        defer { timer.cancel() }
        try work()
        timer.cancel()
        queue.sync {}
        sample()
        return peak.withLock { $0 }
    }
}

private typealias Index = PinyinLexicon.PersonalWordIndex

private struct Metric: Encodable {
    let scene: String
    let n: Int
    let cpu_us, cpu_total_ms, total_ms, p50_us, p95_us, p99_us, max_us: Double
    let over_50ms, over_100ms: Int
}

private struct Check: Encodable {
    let phase, kind, input: String
    let mask, limit: Int
    // Array order is the result order. For completion the denominator is the effective
    // reading length, which may be shorter than the original under the fuzzy mask.
    struct Hit: Encodable {
        let text, code, rest: String
        let missing, covered, total: Int
    }
    let hits: [Hit]
}

private final class Results: Encodable {
    let count: Int
    var checks = [Check]()
    var metrics = [Metric]()
    var memory = [String: MemoryReading]()
    var digest = 0

    init(count: Int) { self.count = count }

    func measure(_ scene: String, n: Int = 1, _ work: (Int) throws -> Int) rethrows {
        var samples = [UInt64]()
        samples.reserveCapacity(n)
        var hits = 0
        let cpuStart = clock(), wallStart = DispatchTime.now().uptimeNanoseconds
        for i in 0..<n {
            let start = DispatchTime.now().uptimeNanoseconds
            hits &+= try work(i)
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        let wall = Double(DispatchTime.now().uptimeNanoseconds - wallStart) / 1e6
        let cpu = Double(clock() - cpuStart) * 1e6 / Double(CLOCKS_PER_SEC)
        digest &+= hits
        samples.sort()
        func percentile(_ p: Int) -> Double { Double(samples[(n * p - 1) / 100]) / 1e3 }
        metrics.append(Metric(scene: scene, n: n, cpu_us: cpu / Double(n), cpu_total_ms: cpu / 1e3,
                              total_ms: wall, p50_us: percentile(50), p95_us: percentile(95),
                              p99_us: percentile(99), max_us: percentile(100),
                              over_50ms: samples.filter { $0 > 50_000_000 }.count,
                              over_100ms: samples.filter { $0 > 100_000_000 }.count))
    }
}

private extension Results {
    /// Keep output materialization outside the timed loops.
    func check(_ phase: String, _ index: Index, expected: [String]) {
        let words = PinyinLexicon.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: 0, limit: 9, in: index)
        precondition(words.map(\.text) == expected, "Unexpected order at \(phase)")
        func record(_ kind: String, _ key: String, _ mask: Int, _ limit: Int, _ hits: [Check.Hit]) {
            precondition(hits.count <= limit && Set(hits.map(\.text)).count == hits.count)
            if expected.isEmpty { precondition(hits.isEmpty) }
            checks.append(Check(phase: phase, kind: kind, input: key, mask: mask, limit: limit, hits: hits))
        }
        for mask in [0, PersonalCorpus.mask] {
            for (key, limit) in [(PersonalCorpus.code, 9), ("xinquexuan", 9), ("lanxing", 1), ("miss", 9)] {
                let hits = PinyinLexicon.matchingPersonalWords(for: key, fuzzyMask: mask, limit: limit, in: index)
                record("match", key, mask, limit, hits.map {
                    .init(text: $0.text, code: $0.code, rest: "", missing: 0, covered: key.count, total: key.count)
                })
            }
            for key in ["xingquexuanhao", "xinquexuanhao", "xinghao", "xing", "misshao"] {
                let hits = PinyinLexicon.personalPrefixMatches(for: key, fuzzyMask: mask, limit: 9, in: index)
                record("prefix", key, mask, 9, hits.map {
                    .init(text: $0.word.text, code: $0.word.code, rest: $0.rest, missing: 0,
                          covered: key.count - $0.rest.count, total: key.count)
                })
            }
            for key in ["xin", "xing", "xingh", "xingqu", "xinqu", "xingquexua", PersonalCorpus.code, "abcd"] {
                let hits = PinyinLexicon.personalCompletions(for: key, fuzzyMask: mask, limit: 9, in: index)
                record("completion", key, mask, 9, hits.map { match in
                    let code = match.word.code
                    let exact = code.hasPrefix(key) && code.count > key.count && key.count * 2 >= code.count
                    let covered = exact ? key.count : PinyinLexicon.fuzzyCanonical(key, mask: mask).count
                    precondition(match.missing > 0 && covered >= match.missing && key.count >= 4)
                    return .init(text: match.word.text, code: code, rest: "", missing: match.missing,
                                 covered: covered, total: covered + match.missing)
                })
            }
        }
    }

    func firstLookups(_ store: PinyinLexicon) throws {
        var exact = [PinyinWord](), fuzzy = [PinyinWord]()
        try measure("first_exact") { _ in
            exact = try store.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: 0, limit: 9)
            return exact.count
        }
        memory["first_exact"] = MemoryReading()
        let index = try store.personalWordIndex()
        precondition(exact == PinyinLexicon.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: 0, limit: 9, in: index))
        measure("first_fuzzy") { _ in
            fuzzy = PinyinLexicon.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: PersonalCorpus.mask, limit: 9, in: index)
            return fuzzy.count
        }
        memory["first_fuzzy"] = MemoryReading()
        precondition(fuzzy == PinyinLexicon.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: PersonalCorpus.mask,
                                                                  limit: 9, in: index))
        for (name, mask) in [("first_completion", 0), ("first_fuzzy_completion", PersonalCorpus.mask)] {
            measure(name) { _ in
                PinyinLexicon.personalCompletions(for: "xingqu", fuzzyMask: mask, limit: 9, in: index).count
            }
            memory[name] = MemoryReading()
        }
    }

    func hotLookups(_ index: Index) {
        var keys = [PersonalCorpus.code, "xinquexuan", "lanxing", "lanxin"]
        if count > 0 {
            let start = PersonalCorpus.fixed.count
            for i in 0..<32 {
                keys.append(PersonalCorpus.code)
                keys.append(PersonalCorpus.row(start + i * (count - 1 - start) / 31).code)
            }
        }
        let prefixes = keys.map { $0 + "hao" }
        let completions = keys.map { String($0.dropLast()) }
        for mask in [0, PersonalCorpus.mask] {
            let prefix = mask == 0 ? "" : "fuzzy_"
            measure(mask == 0 ? "exact" : "fuzzy", n: 1_200) { i in
                PinyinLexicon.matchingPersonalWords(for: keys[i % keys.count], fuzzyMask: mask,
                                                   limit: 9, in: index).count
            }
            measure(prefix + "prefix", n: 1_200) { i in
                PinyinLexicon.personalPrefixMatches(for: prefixes[i % prefixes.count], fuzzyMask: mask,
                                                   limit: 9, in: index).count
            }
            measure(prefix + "completion", n: 1_200) { i in
                PinyinLexicon.personalCompletions(for: completions[i % completions.count], fuzzyMask: mask,
                                                  limit: 9, in: index).count
            }
        }
    }

    /// Include initial index construction and all three query modes.
    func published(_ store: PinyinLexicon, expected: [String]) throws -> Index {
        let first = try store.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: 0, limit: 9)
        precondition(first.map(\.text) == expected)
        let index = try store.personalWordIndex()
        for mask in [0, PersonalCorpus.mask] {
            let hits = PinyinLexicon.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: mask, limit: 9, in: index)
            let parts = PinyinLexicon.personalPrefixMatches(for: "xingquexuanhao", fuzzyMask: mask, limit: 9, in: index)
            let more = PinyinLexicon.personalCompletions(for: "xingqu", fuzzyMask: mask, limit: 9, in: index)
            precondition(hits.prefix(expected.count).map(\.text) == expected &&
                         hits.isEmpty == expected.isEmpty && parts.isEmpty == expected.isEmpty &&
                         more.isEmpty == expected.isEmpty)
        }
        return index
    }

    func update(_ store: PinyinLexicon) throws {
        // An empty table cannot learn. Use the same controlled words only *after* the
        // zero-row baseline and restore zero rows in the replacement transaction.
        if count == 0 {
            try PersonalCorpus.load(store.databaseURL, count: PersonalCorpus.fixed.count)
            let index = try published(store, expected: ["星鹊轩", "星阙轩", "星雀轩"])
            check("learn_fixture", index, expected: ["星鹊轩", "星阙轩", "星雀轩"])
        }
        let pair = [PinyinWord(text: "星雀轩", code: PersonalCorpus.code), PinyinWord(text: "星阙轩", code: PersonalCorpus.code)]
        try measure("learn", n: 200) { i in
            try store.learn(pair[i % 2])
            return 1
        }
        let order = ["星阙轩", "星雀轩", "星鹊轩"]
        let changed = try published(store, expected: order)
        check("learned", changed, expected: order)
        memory["learned"] = MemoryReading()
    }

    func replace(_ store: PinyinLexicon) throws {
        let previous = try store.personalWordIndex()
        try measure("batch") { _ in
            try PersonalCorpus.load(store.databaseURL, count: count, second: true)
            return count
        }
        let order = count == 0 ? [] : ["重星鹊轩", "重星阙轩", "重星雀轩"]
        let peak = try PeakSampler().during {
            try measure("batch_reload") { _ in
                let current = try published(store, expected: order)
                precondition(current !== previous)
                return order.count
            }
            withExtendedLifetime(previous) { memory["overlap"] = MemoryReading() }
        }
        memory["rebuild_peak"] = peak
        let retained = PinyinLexicon.matchingPersonalWords(for: PersonalCorpus.code, fuzzyMask: 0, limit: 9, in: previous)
        precondition(retained.map(\.text) == ["星阙轩", "星鹊轩"])
        let finalCount = try store.personalWordCount()
        precondition(finalCount == count)
        check("reloaded", try store.personalWordIndex(), expected: order)
    }

    func run(_ file: URL) throws {
        let store = try PinyinLexicon(url: file, domainDatabaseURL: nil)
        precondition(store.databaseURL == file && store.availableDomains.isEmpty)
        try measure("seed") { _ in
            try PersonalCorpus.load(file, count: count)
            return count
        }
        let loaded = try store.personalWordCount()
        precondition(loaded == count)
        memory["seeded"] = MemoryReading()
        let peak = try PeakSampler().during { try firstLookups(store) }
        memory["build_peak"] = peak
        check("initial", try store.personalWordIndex(), expected: count == 0 ? [] : ["星鹊轩", "星阙轩", "星雀轩"])
        hotLookups(try store.personalWordIndex())
        memory["stable"] = MemoryReading()
        try update(store)
        let other = try PinyinLexicon(url: file, domainDatabaseURL: nil)
        try measure("delete") { _ in
            try other.deletePersonalWord(code: PersonalCorpus.code, term: "星雀轩")
            return 1
        }
        let remaining = ["星阙轩", "星鹊轩"]
        try measure("delete_reload") { _ in
            _ = try published(store, expected: remaining)
            return remaining.count
        }
        check("deleted", try store.personalWordIndex(), expected: remaining)
        memory["deleted"] = MemoryReading()
        try replace(store)
        memory["reloaded"] = MemoryReading()
        if count > 0 { try foregroundAfterEdit(store) }
    }

    /// A second connection changes a live dictionary. Time the first IMK-side
    /// exact query separately from the time until the full index is published.
    private func foregroundAfterEdit(_ writer: PinyinLexicon) throws {
        let reader = try PinyinLexicon(url: writer.databaseURL, domainDatabaseURL: nil)
        reader.enableBackgroundLearning(domainDatabaseURL: nil)
        PinyinLexicon.waitForBackgroundWork()
        let code = PersonalCorpus.code
        func read() throws -> [String] {
            let index = try reader.personalWordIndex(lookup: code)
            return PinyinLexicon.matchingPersonalWords(for: code, fuzzyMask: 0, limit: 9, in: index).map(\.text)
        }
        let original = try read()
        precondition(original.first == "重星鹊轩")
        try writer.deletePersonalWord(code: code, term: "重星鹊轩")
        try writer.upsertPersonalWord(code: code, term: "星阙宣", uses: 100)
        let expected = ["星阙宣", "重星阙轩", "重星雀轩"]
        try measure("external_edit_first_key") { _ in
            let actual = try read()
            precondition(actual == expected)
            return actual.count
        }
        try measure("external_edit_finish") { _ in
            PinyinLexicon.waitForBackgroundWork()
            let actual = try read()
            precondition(actual == expected)
            return actual.count
        }
        check("foreground", try reader.personalWordIndex(), expected: expected)
    }
}

@main
private enum CorePersonal {
    static func main() throws {
        guard CommandLine.arguments.count == 2, let count = Int(CommandLine.arguments[1]),
              [0, 1_000, 10_000, 50_001, 100_000, 500_000].contains(count) else {
            preconditionFailure("Usage: CorePersonal <0|1000|10000|50001|100000|500000>")
        }
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = Results(count: count)
        let db = home.appendingPathComponent("personal.sqlite3").standardizedFileURL
        precondition(!files.fileExists(atPath: db.path))
        output.memory["before"] = MemoryReading()
        try autoreleasepool { try output.run(db) }
        output.memory["released"] = MemoryReading()
        #if AIME_CORE_CHECK
        PersonalIndexAudit.verify()
        #endif
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(output), as: UTF8.self))
    }
}
