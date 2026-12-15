import Darwin
import Foundation

/// The harness appends benchmarkAbbreviations to each version of PinyinEngine.
/// Its byte input excludes Rime and decoding. The "tail" scene uses the complete engine.
@main
private enum CoreAbbreviation {
    private typealias Index = PinyinLexicon.PersonalWordIndex
    private static let count = 50_001
    private static let first = PinyinWord(text: "乔丹之石", code: "qiaodanzhishi")
    private static let second = PinyinWord(text: "乔丹之诗", code: first.code)

    private static func seed(_ store: PinyinLexicon) throws {
        var rows: [(term: String, code: String, weight: Int)] = [
            (first.text, first.code, 81), (second.text, second.code, 80),
            ("乔丹之书", "qiaodanzhishu", 70), ("丹之石", "danzhishi", 100),
            ("知之至智", "zhizhizhizhi", 71), ("之知之至", "zhizhizhizhi", 71)
        ]
        // Force many successful matches in one initial bucket. Different weights
        // and ties make dropping the tail of the bucket observable after ranking.
        let ji = Array("基机积季吉纪集记")
        for i in 0..<128 {
            let text = String([ji[0], ji[i >> 6], ji[(i >> 3) & 7], ji[i & 7]])
            rows.append((text, "jijijiji", 32 + (i * 17) % 29))
        }
        let summary = try store.batchImportPersonalWords(rows)
        precondition(summary.imported == rows.count)
        try PersonalCorpus.load(store.databaseURL, count: count - rows.count)
        let actual = try store.personalWordCount()
        precondition(actual == count)
    }

    private static func memory() -> [String: Int] {
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        var info = rusage_info_v4(), usage = rusage()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(result == 0 && getrusage(RUSAGE_SELF, &usage) == 0)
        return ["heap_bytes": heap.size_in_use, "phys_bytes": Int(info.ri_phys_footprint),
                "peak_phys_bytes": Int(info.ri_lifetime_max_phys_footprint), "peak_rss_bytes": usage.ru_maxrss]
    }

    private final class Report {
        var checks = [[String: Any]]()
        var metrics = [[String: Any]]()
        var snapshots = [String: [String: Int]]()
        var digest = 0

        func append(_ scene: String, _ times: [UInt64], cpuTicks: clock_t) {
            let n = times.count
            let cpu = Double(cpuTicks) * 1e6 / Double(CLOCKS_PER_SEC)
            let sorted = times.sorted()
            func us(_ p: Int) -> Double { Double(sorted[(n * p - 1) / 100]) / 1e3 }
            metrics.append(["scene": scene, "n": n, "cpu_us": cpu / Double(n), "cpu_total_ms": cpu / 1e3,
                            "p50_us": us(50), "p95_us": us(95), "p99_us": us(99), "max_us": us(100),
                            "over_50ms": times.filter { $0 > 50_000_000 }.count,
                            "over_100ms": times.filter { $0 > 100_000_000 }.count,
                            "samples_ns": times])
        }

        func measure(_ scene: String, n: Int = 1_000, _ work: (Int) throws -> Int) rethrows {
            var times = [UInt64]()
            times.reserveCapacity(n)
            var total = 0
            let cpu = clock()
            for i in 0..<n {
                let start = DispatchTime.now().uptimeNanoseconds
                total += try work(i)
                times.append(DispatchTime.now().uptimeNanoseconds - start)
            }
            let elapsed = clock() - cpu
            digest += total
            append(scene, times, cpuTicks: elapsed)
        }

        func record(_ scene: String, _ input: String, _ hits: [PinyinWord], limit: Int = 3) {
            checks.append(["scene": scene, "input": input, "limit": limit,
                           "words": hits.map(\.text), "codes": hits.map(\.code)])
        }

        func hot(_ scene: String, _ inputs: [String], _ engine: PinyinEngine, _ index: Index) {
            let keys = inputs.map { Array($0.utf8) }
            var expected = 0
            for (i, input) in inputs.enumerated() {
                let hits = engine.benchmarkAbbreviations(keys[i], in: index, limit: 3)
                record(scene, input, hits)
                expected += hits.count
            }
            precondition((expected == 0) == (scene == "long_miss"))
            let prior = digest
            measure(scene, n: 250 * keys.count) { i in
                engine.benchmarkAbbreviations(keys[i % keys.count], in: index, limit: 3).count
            }
            precondition(digest - prior == 250 * expected)
        }

        func tails(_ engine: PinyinEngine) {
            // The higher-weight 丹之石 starts later. It must not displace 乔丹之石.
            let inputs = ["woxihuanqiaodanzh", "woxihuanqdzs", "woxihuanqiaodanzhishi", "woxihuan'qiao'dan'zh"]
            var expected = 0
            for input in inputs {
                let words = engine.candidates(for: input, limit: 9)
                if !input.contains("'") { precondition(words.contains("我喜欢乔丹之石"), input) }
                checks.append(["scene": "tail", "input": input, "words": words,
                               "annotations": engine.candidateAnnotations,
                               "remainder": words.indices.map { engine.remainder(after: $0) }])
                expected += words.count
            }
            let prior = digest
            measure("tail") { i in engine.candidates(for: inputs[i % inputs.count], limit: 9).count }
            precondition(digest - prior == 250 * expected)
        }
    }

    private static func run(_ resources: URL, _ home: URL, _ report: Report) throws {
        let database = home.appendingPathComponent("personal.sqlite3").standardizedFileURL
        let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"),
                                  databaseURL: database)
        guard let store = engine.lexicon, store.databaseURL == database, engine.offlineResources != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try seed(store)
        // Finish process-wide initialization before isolating the incremental index cost.
        _ = NeuralReranker.shared(resources: resources)
        let query = Array("qdzs".utf8)
        let short = ["qdzs", "xqx", "qiaodzs", "qdzhis"]
        do {
            let index = try store.personalWordIndex()
            report.snapshots["indexed"] = memory()
            let cpu = clock(), start = DispatchTime.now().uptimeNanoseconds
            let cold = engine.benchmarkAbbreviations(query, in: index, limit: 3)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start, ticks = clock() - cpu
            report.snapshots["first"] = memory()
            report.append("first", [elapsed], cpuTicks: ticks)
            report.record("first", "qdzs", cold)
            precondition(cold.first == first)
            for (input, limit) in [("qd", 3), ("qdzs", 0), ("qdzs", 1), ("qdzs", 9),
                                   ("qiaodanzhishi", 3), ("qiaodanzhis", 3), ("zzzz", 9)] {
                let result = engine.benchmarkAbbreviations(Array(input.utf8), in: index, limit: limit)
                report.record("boundary", input, result, limit: limit)
            }
            report.hot("short", short, engine, index)
            report.hot("repeat", ["zzzz", "zhzzzh", "zhizhzz", "zhizhizhzh"], engine, index)
            report.hot("long_miss", [32, 64, 128, 256].map { String(repeating: "j", count: $0) }, engine, index)
            report.hot("dense", ["jjjj", "jijjj", "jjjij", "jijijij"], engine, index)
            report.snapshots["stable"] = memory()
            report.tails(engine)

            try report.measure("learn", n: 32) { _ in
                try store.learn(second)
                return 1
            }
            let current = try store.personalWordIndex()
            precondition(current === index)
            precondition(engine.benchmarkAbbreviations(query, in: current, limit: 3).first == second)
            report.hot("after_learn", short, engine, current)
            report.record("after_learn", "jjjj", engine.benchmarkAbbreviations(Array("jjjj".utf8), in: current, limit: 3))
            report.snapshots["learned"] = memory()

            func change(_ scheme: PinyinScheme, scene: String, input: String) throws {
                try store.setScheme(scheme)
                _ = engine.candidates(for: "", limit: 0) // refresh settings without building the new bucket
                precondition(engine.candidateSettings.scheme == scheme)
                let keys = Array(input.utf8)
                var hits = [PinyinWord]()
                report.measure(scene, n: 1) { _ in
                    hits = engine.benchmarkAbbreviations(keys, in: current, limit: 3)
                    return hits.count
                }
                precondition(hits.first == second)
                report.record(scene, input, hits)
            }
            try change(.flypy, scene: "switch_flypy", input: "qdvu")
            report.hot("flypy", ["qdvu", "qndvu", "qndjvu", "qndjviu"], engine, current)
            report.snapshots["flypy"] = memory()
            try change(.quanpin, scene: "switch_quanpin", input: "qdzs")
        }
        let other = try PinyinLexicon(url: database, domainDatabaseURL: nil)
        try other.deletePersonalWord(code: second.code, term: second.text)
        var reloaded = [PinyinWord]()
        try report.measure("delete_reload", n: 1) { _ in
            let current = try store.personalWordIndex()
            reloaded = engine.benchmarkAbbreviations(query, in: current, limit: 3)
            return reloaded.count
        }
        precondition(reloaded.first == first && !reloaded.contains(second))
        report.record("delete_reload", "qdzs", reloaded)
        report.snapshots["reloaded"] = memory()
    }

    static func main() throws {
        precondition(CommandLine.arguments.count == 2 && CommandLine.arguments[1].hasPrefix("/"),
                     "Usage: CoreAbbreviation /absolute/path/to/Resources/Rime")
        let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        for name in ["syllables.txt", "shuangpin-flypy.tsv", "build/ai_pinyin_wanxiang.table.bin"] {
            precondition(files.isReadableFile(atPath: resources.appendingPathComponent(name).path), name)
        }
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let report = Report()
        report.snapshots["before"] = memory()
        try autoreleasepool { try run(resources, home, report) }
        report.snapshots["released"] = memory()
        #if AIME_CORE_CHECK
        let abbr = AbbreviationAudit.counts
        precondition(abbr["failed", default: 0] == 0)
        precondition(abbr["lookup", default: 0] > 0 && abbr["build", default: 0] > 0)
        #else
        let abbr = [String: Int]()
        #endif
        let output: [String: Any] = ["metrics": report.metrics, "memory": report.snapshots, "checks": report.checks,
                                     "digest": report.digest, "count": count, "abbr": abbr]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    }
}
