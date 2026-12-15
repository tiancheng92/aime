import Foundation

/// Run each scheme in a fresh process, with the same signed Rime and Core ML resources.
@main
private enum CoreRerankTyping {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3, args[1].hasPrefix("/"),
              let scheme = PinyinScheme(rawValue: args[2]), scheme == .quanpin || scheme == .flypy else {
            fatalError("Usage: CoreRerankTyping /absolute/path/to/Resources/Rime quanpin|flypy")
        }
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let files = FileManager.default
        for file in ["build/ai_pinyin_wanxiang.table.bin", "shuangpin-flypy.tsv", "pinyin-readings.sqlite3",
                     "syllables.txt", "ZhiyiReranker.mlmodelc", "zhiyi_vocab.json", "zhiyi_ngram.bin"] {
            precondition(files.isReadableFile(atPath: resources.appendingPathComponent(file).path), file)
        }
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0,
              setenv("TMPDIR", home.path + "/", 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try run(scheme: scheme, resources: resources, home: home)
    }

    private typealias Probe = (input: String, context: String)

    private struct Menu: Equatable {
        let words: [String]
        let annotations: [String?]
        let remainders: [String?]

        init(_ words: [String], engine: PinyinEngine) {
            self.words = words
            annotations = engine.candidateAnnotations
            remainders = words.indices.map { engine.remainder(after: $0) }
            precondition(!words.isEmpty && words.count == annotations.count)
        }

        func snapshot(_ probe: Probe) -> [String: Any] {
            ["input": probe.input, "context": probe.context, "words": words,
             "annotations": annotations, "remainders": remainders]
        }
    }

    private static func run(scheme: PinyinScheme, resources: URL, home: URL) throws {
        func keys(_ full: String, _ fly: String) -> String { scheme == .flypy ? fly : full }
        let university = keys("beijingdaxue", "bwjkdaxt")
        let formula = keys("gongshi", "gsui")
        let pronoun = keys("tashuo", "tauo")
        let contextual: [Probe] = [(formula, "请检查数学"), (formula, "请核对学校"),
                                   (keys("sanbu", "sjbu"), "今天天气很好，我们去公园"),
                                   (pronoun, "她刚走进办公室，"), (pronoun, "他刚走进办公室，")]
        let plain: [Probe] = [(keys("gongshang", "gsuh"), ""), (keys("zhangcheng", "vhig"), ""),
                              (formula, ""), (pronoun, ""), (university, "")]
        let limit = 9
        let database = home.appendingPathComponent("settings.sqlite3").standardizedFileURL
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed(_ since: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - since) / 1_000 }
        let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"),
                                  databaseURL: database)
        let initUS = elapsed(start)
        guard let store = engine.lexicon, store.databaseURL == database, engine.offlineResources != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try store.setScheme(scheme)
        try store.setNeuralRerankEnabled(true)
        try store.setPinyinCorrectionHintEnabled(true)
        try store.setOfflineCorrectionEnabled(false)

        func query(_ probe: Probe) -> [String] {
            engine.candidates(for: probe.input, limit: limit, context: probe.context)
        }
        // No synchronous model accessor or warm-up call before either cold query.
        let firstProbe: Probe = (university, "")
        let second = contextual[3]
        let readyAtFirst = PinyinEngine.rerankerReady
        let firstStart = DispatchTime.now().uptimeNanoseconds
        let firstWords = query(firstProbe)
        let firstUS = elapsed(firstStart)
        let first = Menu(firstWords, engine: engine)
        precondition(first.words.first == "北京大学")
        let readyAtContext = PinyinEngine.rerankerReady
        let contextStart = DispatchTime.now().uptimeNanoseconds
        let displayed = query(second)
        let contextUS = elapsed(contextStart)
        let before = Menu(displayed, engine: engine)
        precondition(displayed.contains("她说") && displayed.contains("他说"))
        let waitStart = DispatchTime.now().uptimeNanoseconds
        while !PinyinEngine.rerankerReady {
            guard elapsed(waitStart) < 30_000_000 else { fatalError("Reranker unavailable after 30 seconds") }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        let readyUS = elapsed(start)
        // Hold the host's returned words. Re-read the live annotation and selection state without a new query.
        let after = Menu(displayed, engine: engine)
        precondition(before == after, "Reranker startup changed the displayed menu")
        var cold: [String: Any] = ["init_us": initUS, "first_us": firstUS, "context_us": contextUS,
                                   "ready_us": readyUS, "preserved": before == after,
                                   "first": first.snapshot(firstProbe), "before": before.snapshot(second),
                                   "after": after.snapshot(second)]
        cold["ready_at_first"] = readyAtFirst
        cold["ready_at_context"] = readyAtContext

        var checks = [[String: Any]]()
        var metrics = [[String: Any]]()
        @discardableResult
        func inspect(_ scene: String, _ probe: Probe, first: String? = nil) -> Menu {
            let menu = Menu(query(probe), engine: engine)
            if let first { precondition(menu.words.first == first, "\(scene) \(probe) → \(menu.words)") }
            var row = menu.snapshot(probe)
            row["scene"] = scene
            checks.append(row)
            return menu
        }

        let expected = ["公式", "公示", "散步", "她说", "他说"]
        let scoredStart = DispatchTime.now().uptimeNanoseconds
        let ranked = zip(contextual, expected).map { inspect("context", $0, first: $1) }
        cold["context_batch_us"] = elapsed(scoredStart)
        precondition(engine.fullPinyin(for: plain[0].input).count == 9)
        precondition(engine.fullPinyin(for: plain[1].input).count == 10)
        let neutral = plain.map { inspect("plain", $0) }

        // Only synchronous candidate generation is timed. All selections and dictionary writes come later.
        func measure(_ name: String, _ inputs: [Probe], _ reference: [Menu]) {
            let repetitions = 100
            var samples = [UInt64]()
            samples.reserveCapacity(inputs.count * repetitions)
            var count = 0
            let cpuStart = clock()
            for _ in 0..<repetitions {
                for probe in inputs {
                    let begin = DispatchTime.now().uptimeNanoseconds
                    count += query(probe).count
                    samples.append(DispatchTime.now().uptimeNanoseconds - begin)
                }
            }
            let cpu = Double(clock() - cpuStart) * 1_000_000 / Double(CLOCKS_PER_SEC)
            precondition(count == reference.reduce(0) { $0 + $1.words.count } * repetitions)
            let sorted = samples.sorted()
            let n = sorted.count
            func percentile(_ p: Int) -> Double { Double(sorted[(n * p - 1) / 100]) / 1_000 }
            metrics.append(["scene": scheme.rawValue + "_" + name, "n": n,
                            "cpu_us": cpu / Double(n), "cpu_total_ms": cpu / 1_000,
                            "p50_us": percentile(50), "p95_us": percentile(95), "p99_us": percentile(99),
                            "max_us": Double(sorted[n - 1]) / 1_000, "samples_ns": samples])
        }
        measure("context", contextual, ranked)
        measure("plain", plain, neutral)

        var heap = malloc_statistics_t(), info = rusage_info_v4(), usage = rusage()
        malloc_zone_statistics(nil, &heap)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(status == 0 && getrusage(RUSAGE_SELF, &usage) == 0)
        metrics.append(["scene": scheme.rawValue + "_memory", "heap_bytes": heap.size_in_use,
                        "phys_bytes": Int(info.ri_phys_footprint), "peak_phys_bytes": Int(info.ri_lifetime_max_phys_footprint),
                        "peak_rss_bytes": usage.ru_maxrss])
        try store.setNeuralRerankEnabled(false)
        let disabled = contextual.map { inspect("disabled", $0) }
        precondition(disabled[0] == disabled[1] && disabled[3] == disabled[4])
        if !readyAtContext { precondition(before == disabled[3], "Unexpected cold context order") }
        if !readyAtFirst { precondition(first == Menu(query(firstProbe), engine: engine), "Unexpected cold first order") }
        precondition(inspect("disabled", plain[0]) == neutral[0])
        inspect("disabled", plain[1])
        try store.setNeuralRerankEnabled(true)
        try store.setFuzzyNaturalRank(false)
        try store.setFuzzy("s/sh", enabled: true)
        try store.setFuzzy("an/ang", enabled: true)
        for i in 0...1 {
            let fuzzy = inspect("fuzzy", contextual[i], first: expected[i])
            guard let index = fuzzy.words.firstIndex(of: "公司"), index > 0,
                  fuzzy.annotations[index] == "gōng sī" else { fatalError("Unexpected fuzzy ranking: \(fuzzy)") }
        }
        try store.setFuzzy("s/sh", enabled: false)
        try store.setFuzzy("an/ang", enabled: false)
        try store.upsertPersonalWord(code: "xingquexuan", term: "星阙轩")
        let personal = keys("xingquexuan", "xkqtxr")
        inspect("personal", (personal, "明天继续推进"), first: "星阙轩")

        func select(_ probe: Probe, word: String, hint: String? = nil, rest: String = "") {
            let menu = inspect("selection", probe)
            guard let index = menu.words.firstIndex(of: word), menu.annotations[index] == hint,
                  menu.remainders[index] == rest, engine.select(index) == rest, engine.select(index) == nil else {
                fatalError("Cannot select \(word) in \(probe) → \(menu)")
            }
            checks[checks.count - 1]["selected"] = word
            checks[checks.count - 1]["remaining"] = rest
        }
        select(contextual[1], word: "公示")
        select((keys("jiaose", "jnse"), "他演的"), word: "角色", hint: "jué sè")
        let tail = keys("ni'hao", "ni'hc")
        select((personal + "'" + tail, "明天继续推进"), word: "星阙轩", rest: tail)
        select((tail, "星阙轩"), word: "你好")
        var result: [String: Any] = ["cold": cold, "checks": checks, "metrics": metrics]
        #if AIME_RERANK_AUDIT
        result["calls"] = CandidateReranking.calls
        #endif
        let output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }
}
