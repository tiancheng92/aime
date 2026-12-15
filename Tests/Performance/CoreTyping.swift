import Foundation

/// Run the same typing and correction inputs in a fresh process for each measurement.
@main
private enum CoreTyping {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2 && CommandLine.arguments[1].hasPrefix("/"),
                     "Usage: CoreTyping /absolute/path/to/Resources/Rime")
        let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        for file in ["build/ai_pinyin_wanxiang.table.bin", "shuangpin-flypy.tsv",
                     "pinyin-readings.sqlite3", "syllables.txt", "typo-words.tsv"] {
            precondition(files.isReadableFile(atPath: resources.appendingPathComponent(file).path), file)
        }
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try run(resources: resources, home: home)
    }

    private static func run(resources: URL, home: URL) throws {
        let database = home.appendingPathComponent("settings.sqlite3").standardizedFileURL
        #if AIME_INTEGRATION
        // A fresh process loads Core ML asynchronously. Keep that CPU work
        // out of the first typing batch. CoreRerankTyping times cold queries.
        precondition(NeuralReranker.shared(resources: resources) != nil)
        #endif
        let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"),
                                  databaseURL: database)
        guard let lexicon = engine.lexicon, lexicon.databaseURL == database, engine.offlineResources != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var checks = [[String: Any]]()
        var metrics = [[String: Any]]()
        func measure(_ scene: String, _ words: [String], limit: Int, repetitions: Int = 30, prefixes: Bool = true) {
            let inputs = prefixes ? words.flatMap { word in
                (1...word.count).map { String(word.prefix($0)) } + [String(word.dropLast()), word]
            } : words
            // Materialize every candidate before the next query mutates the Rime session.
            // JSON null distinguishes a missing annotation or remainder from an empty string.
            var expected = 0
            for input in inputs {
                let menu = engine.candidates(for: input, limit: limit)
                expected += menu.count
                checks.append(["scene": scene, "input": input, "words": menu,
                               "annotations": engine.candidateAnnotations,
                               "remainder": menu.indices.map { engine.remainder(after: $0) }])
            }
            var samples = [UInt64]()
            samples.reserveCapacity(inputs.count * repetitions)
            var count = 0
            let startCPU = clock()
            for _ in 0..<repetitions {
                for input in inputs {
                    let start = DispatchTime.now().uptimeNanoseconds
                    count += engine.candidates(for: input, limit: limit).count
                    samples.append(DispatchTime.now().uptimeNanoseconds - start)
                }
            }
            let cpu = Double(clock() - startCPU) * 1_000_000 / Double(CLOCKS_PER_SEC)
            precondition(expected > 0 && count == expected * repetitions, "Unstable candidate count in \(scene)")
            let sorted = samples.sorted()
            let n = sorted.count
            func percentile(_ p: Int) -> Double { Double(sorted[(n * p - 1) / 100]) / 1_000 }
            metrics.append(["scene": scene, "n": n, "cpu_us": cpu / Double(n), "cpu_total_ms": cpu / 1_000,
                            "p50_us": percentile(50), "p95_us": percentile(95), "p99_us": percentile(99),
                            "max_us": Double(sorted[n - 1]) / 1_000, "samples_ns": samples,
                            "over_50ms": samples.filter { $0 > 50_000_000 }.count,
                            "over_100ms": samples.filter { $0 > 100_000_000 }.count])
        }

        #if AIME_PERSONAL_TYPING
        try PersonalCorpus.load(database, count: 50_001)
        try lexicon.setFuzzy("in/ing", enabled: true)
        let coldStart = DispatchTime.now().uptimeNanoseconds
        let first = engine.candidates(for: PersonalCorpus.code, limit: 18)
        let cold = DispatchTime.now().uptimeNanoseconds - coldStart
        precondition(first.first == "星鹊轩")
        metrics.append(["scene": "personal_first", "n": 1, "first_us": Double(cold) / 1_000])
        checks.append(["input": PersonalCorpus.code, "words": first, "annotations": engine.candidateAnnotations,
                       "remainder": first.indices.map { engine.remainder(after: $0) }])
        // Include Rime, abbreviation and raw-key paths in these timings.
        let personal = ["xingquexuan", "xinquexuan", "xingqu", "xinque", "xingquexuanhao", "xqx",
                        "lanxing", "lanxin", "woxihuanxingquexuan", "nihaoshijie", "xing'que", "foobar"]
        measure("personal_full", personal, limit: 18, repetitions: 10)
        measure("personal_expanded", personal, limit: 90, repetitions: 10)
        measure("personal_tails", ["xqx", "xingqx", "xing'qx", "woxihuanxingquex", "woxihuanxingqx",
                                    "wo'xingquexuan", "nihaoxingquexuan", "woxihuanxinqx", "xqxxqxxqx"],
                limit: 18, repetitions: 120, prefixes: false)
        try lexicon.setScheme(.flypy)
        measure("personal_flypy", ["xkqtxr", "xkqtxr'ni'hc", "nihcuijx", "vi", "uitm", "womfmktmjm"],
                limit: 18, repetitions: 25)
        #if AIME_CORE_CHECK
        PersonalIndexAudit.verify()
        TypoAudit.verify()
        #endif
        #else
        let full = ["nihaoshijie", "jintianxiawu", "zhongguo", "fang'an", "zufang", "chongqing",
                    "shanghaishi", "womenmingtianjian", "zhidao", "jueshe", "qiaodanzhishi", "nnihao",
                    "iPhone", "woaini", "zhexie", "xingqiwu"]
        measure("quanpin", full, limit: 18)
        measure("expanded", full, limit: 90)
        try lexicon.setScheme(.flypy)
        measure("shuangpin", ["nihcuijx", "qbdjvivi", "uhhd", "vl", "uitm", "vi", "bkjk", "womfmktmjm"], limit: 18)
        precondition(checks.count == 398)
        try lexicon.setScheme(.quanpin)
        try lexicon.setOfflineCorrectionEnabled(true)
        let (normal, errors) = TypoCases.generate()
        measure("corrected", (normal + errors).map(\.0), limit: 18, repetitions: 3, prefixes: false)
        precondition(checks.count == 1052)
        #if AIME_CORE_CHECK
        TypoAudit.verify()
        #endif
        #endif
        var result: [String: Any] = ["checks": checks, "metrics": metrics]
        #if AIME_PERSONAL_TYPING && AIME_CORE_CHECK
        result["abbr"] = AbbreviationAudit.counts
        #endif
        let output = try JSONSerialization.data(withJSONObject: result,
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }
}
