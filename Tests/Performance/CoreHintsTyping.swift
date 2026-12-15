import Foundation

/// One process per scheme. Use the same signed Rime assets for every run.
@main
private enum CoreHintsTyping {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3, args[1].hasPrefix("/"),
              let scheme = PinyinScheme(rawValue: args[2]), scheme == .quanpin || scheme == .flypy else {
            fatalError("Usage: CoreHintsTyping /absolute/path/to/Resources/Rime quanpin|flypy")
        }
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let files = FileManager.default
        for file in ["build/ai_pinyin_wanxiang.table.bin", "shuangpin-flypy.tsv",
                     "pinyin-readings.sqlite3", "syllables.txt"] {
            precondition(files.isReadableFile(atPath: resources.appendingPathComponent(file).path), file)
        }
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0,
              setenv("TMPDIR", home.path + "/", 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try run(scheme: scheme, resources: resources, home: home)
    }

    private typealias Probe = (input: String, word: String, hint: String?)

    private static func probes(for scheme: PinyinScheme) -> [Probe] {
        let flypy = scheme == .flypy
        func keys(_ full: String, _ fly: String) -> String { flypy ? fly : full }
        var probes: [Probe] = [
            (keys("nihao", "nihc"), "你好", nil), ("nih", "你好", nil),
            (keys("nihoa", "inhc"), "你好", "nǐ hǎo"),
            (keys("nihoa'shijie", "inhc'uijp"), "你好世界", "nǐ hǎo shì jiè"),
            (keys("jiaose", "jnse"), "角色", "jué sè"), (keys("juese", "jtse"), "角色", nil),
            (keys("geiyu", "gwyu"), "给予", "jǐ yǔ"), ("jiyu", "给予", nil),
            (keys("huishuo", "hvuo"), "回溯", "huí sù"), (keys("huisu", "hvsu"), "回溯", nil),
            (keys("zidao", "zidc"), "知道", "zhī dào"), (keys("zhidao", "vidc"), "知道", nil),
            (keys("lihao", "lihc"), "你好", "nǐ hǎo"),
            (keys("renmin", "rfmb"), "任命", "rèn mìng"), (keys("renming", "rfmk"), "人民", "rén mín"),
            (keys("cang", "ch"), "长", "cháng"), (keys("zang", "zh"), "长", "zhǎng"),
            (keys("zhang", "vh"), "长", nil), (keys("yinhang", "ybhh"), "银行", nil),
            (keys("beijingdaxue", "bwjkdaxt"), "北京大学星", nil)
        ]
        if flypy {
            probes += [("vsog", "中国", "zhōng guó"), ("byhh", "银行", "yín háng"),
                       ("inhcm", "你好吗", nil), ("jtes", "角色", "jué sè"),
                       ("wbjkdaxt", "北京大学", "běi jīng dà xué")]
        } else {
            probes += [("zg", "中国", nil), ("jues", "角色", nil), ("bign", "并", "bìng"),
                       ("molingliangke", "模棱两可", "mó léng liǎng kě"), ("wei", "为", nil)]
        }
        return probes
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

    private static func run(scheme: PinyinScheme, resources: URL, home: URL) throws {
        let probes = probes(for: scheme)
        var checks = [[String: Any]]()
        var metrics = [[String: Any]]()
        #if AIME_HINTS_AUDIT
        var queries = [String: Int]()
        #endif

        for (name, limit) in [("first", 18), ("expanded", 90)] {
            // Each engine owns a fresh hint cache. Rime and OS page caches are process/system wide.
            let scene = scheme.rawValue + "_" + name
            let database = home.appendingPathComponent(name + ".sqlite3").standardizedFileURL
            let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"),
                                      databaseURL: database)
            guard let store = engine.lexicon, store.databaseURL == database, engine.offlineResources != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try store.setScheme(scheme)
            try store.setPinyinCorrectionHintEnabled(true)
            try store.setOfflineCorrectionEnabled(false)
            for group in ["z/zh", "c/ch", "n/l", "in/ing"] { try store.setFuzzy(group, enabled: true) }

            #if AIME_HINTS_AUDIT
            var coldMenus = [(words: [String], hints: [String?])]()
            #endif
            // Only the untimed audit retains the initial menus for comparison.
            func measure(_ phase: String, repetitions: Int) -> Int {
                let key = scene + "_" + phase
                var samples = [UInt64]()
                samples.reserveCapacity(probes.count * repetitions)
                var count = 0
                #if AIME_HINTS_AUDIT
                let before = PinyinCorrectionHints.auditQueries
                #endif
                let startCPU = clock()
                for _ in 0..<repetitions {
                    for probe in probes {
                        let start = DispatchTime.now().uptimeNanoseconds
                        let menu = engine.candidates(for: probe.input, limit: limit)
                        count += menu.count
                        samples.append(DispatchTime.now().uptimeNanoseconds - start)
                        #if AIME_HINTS_AUDIT
                        if phase == "cold" { coldMenus.append((menu, engine.candidateAnnotations)) }
                        #endif
                    }
                }
                let cpu = Double(clock() - startCPU) * 1_000_000 / Double(CLOCKS_PER_SEC)
                #if AIME_HINTS_AUDIT
                queries[key] = PinyinCorrectionHints.auditQueries - before
                #endif
                let sorted = samples.sorted()
                let n = sorted.count
                func percentile(_ p: Int) -> Double { Double(sorted[(n * p - 1) / 100]) / 1_000 }
                metrics.append(["scene": key, "n": n, "cpu_us": cpu / Double(n), "cpu_total_ms": cpu / 1_000,
                                "first_us": Double(samples[0]) / 1_000,
                                "p50_us": percentile(50), "p95_us": percentile(95), "p99_us": percentile(99),
                                "max_us": Double(sorted[n - 1]) / 1_000, "samples_ns": samples]
                    .merging(memory()) { current, _ in current })
                return count
            }
            let cold = measure("cold", repetitions: 1)
            let repetitions = (1_000 + probes.count - 1) / probes.count
            let hot = measure("hot", repetitions: repetitions)
            precondition(cold > 0 && hot == cold * repetitions, "Unstable candidate count in \(scene)")

            func inspect(_ probe: Probe, _ label: String, coldIndex: Int? = nil) {
                let menu = engine.candidates(for: probe.input, limit: limit)
                let hints = engine.candidateAnnotations
                #if AIME_HINTS_AUDIT
                if let coldIndex {
                    precondition(coldMenus[coldIndex].words == menu && coldMenus[coldIndex].hints == hints,
                                 "Cold and warm menus differ in \(label) for \(probe.input)")
                }
                #endif
                guard menu.count == hints.count, let index = menu.firstIndex(of: probe.word),
                      hints[index] == probe.hint else {
                    fatalError("\(label) \(probe.input) → \(probe.word) expected \(String(describing: probe.hint)), got \(Array(zip(menu, hints)))")
                }
                if limit == 90 && probe.word == "知道" && probe.hint == nil {
                    // Verify a hint outside the first page actually made it into the expanded menu.
                    precondition(hints.dropFirst(18).contains("zì dǎo"))
                }
                checks.append(["scene": label, "input": probe.input, "words": menu, "annotations": hints,
                               "remainders": menu.indices.map { engine.remainder(after: $0) }])
            }
            for (index, probe) in probes.enumerated() {
                inspect(probe, scene, coldIndex: index)
            }
            try store.setPinyinCorrectionHintEnabled(false)
            inspect((scheme == .flypy ? "jnse" : "jiaose", "角色", nil), scene + "_disabled")
        }

        var result: [String: Any] = ["checks": checks, "metrics": metrics]
        #if AIME_HINTS_AUDIT
        result["queries"] = queries
        result["calls"] = NativeHints.calls
        #endif
        let output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }
}
