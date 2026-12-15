import Foundation

/// Run each layout and engine build in its own process with the same Rime resources.
@main
private enum CoreShuangpinTyping {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3, args[1].hasPrefix("/"),
              let scheme = PinyinScheme(rawValue: args[2]), scheme.isShuangpin else {
            fatalError("Usage: CoreShuangpinTyping /absolute/path/to/Resources/Rime flypy|mspy|sogou")
        }
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let files = FileManager.default
        for file in ["build/ai_pinyin_wanxiang.table.bin", "shuangpin-\(scheme.rawValue).tsv",
                     "pinyin-readings.sqlite3", "syllables.txt", "typo-words.tsv"] {
            precondition(files.isReadableFile(atPath: resources.appendingPathComponent(file).path), file)
        }
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try run(scheme: scheme, resources: resources, home: home)
    }

    private static func run(scheme: PinyinScheme, resources: URL, home: URL) throws {
        let database = home.appendingPathComponent("settings.sqlite3").standardizedFileURL
        let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"),
                                  databaseURL: database)
        guard let lexicon = engine.lexicon, lexicon.databaseURL == database, engine.offlineResources != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try lexicon.setScheme(scheme)
        precondition(engine.scheme == scheme)
        var checks = [[String: Any]]()
        var metrics = [[String: Any]]()

        // Snapshot previews before the next query changes Rime's session.
        func inspect(_ scene: String, input: String, limit: Int) -> [String] {
            let menu = engine.candidates(for: input, limit: limit)
            checks.append(["scene": scene, "input": input, "words": menu,
                           "pinyin": engine.fullPinyin(for: input), "annotations": engine.candidateAnnotations,
                           "remainder": menu.indices.map { engine.remainder(after: $0) }])
            return menu
        }

        func measure(_ name: String, _ words: [String], limit: Int = 18) {
            let scene = scheme.rawValue + "_" + name
            let inputs = words.flatMap { word in
                (1...word.count).map { String(word.prefix($0)) } + [String(word.dropLast()), word]
            }
            let repetitions = (1_000 + inputs.count - 1) / inputs.count
            var expected = 0
            for input in inputs { expected += inspect(scene, input: input, limit: limit).count }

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

        // Keep raw keystrokes independent of the decoder under test.
        let flypy = scheme == .flypy
        let hao = flypy ? "hc" : "hk"
        let xing = flypy ? "xk" : "x;"
        let greeting = "ni" + hao
        let world = flypy ? "uijp" : "uijx"
        let phrase = xing + "qtxr"
        let tail = "ni'" + hao
        let segmented = phrase + "'" + tail
        measure("typing", [greeting + world, "vsgo", "woxihr", flypy ? "bwjk" : "bzj;",
                           flypy ? "womfmktmjm" : "womfm;tmjm", flypy ? "uhhd" : "uhhl"])
        measure("special", ["in" + hao, tail + "'" + world, "x;", ";x", "x;'qt'xr",
                            xing + "tqxr", "ni''" + hao, "n'" + hao, "xvqv", "xyqt"], limit: 90)
        precondition(engine.fullPinyin(for: "in" + hao) == "nihao")
        precondition(engine.fullPinyin(for: tail) == "nihao")
        precondition(engine.fullPinyin(for: phrase) == "xingquexuan")

        for (code, term) in [("xingquexuan", "星阙轩"), ("xingqueyun", "星阙云"),
                             ("yuexianxing", "月弦星"), ("yuexianyun", "月弦云")] {
            try lexicon.upsertPersonalWord(code: code, term: term)
        }
        measure("personal", [phrase, segmented, "xqx", greeting + phrase, "wo'" + phrase,
                             xing + "'qt'xr", "ytxm" + xing, phrase + "vsgo"])

        // Selection can teach the engine. Only exercise it after all timed queries.
        let scene = scheme.rawValue + "_selection"
        func select(_ word: String, in input: String, expecting suffix: String) -> String {
            let menu = inspect(scene, input: input, limit: 18)
            guard let index = menu.firstIndex(of: word), engine.remainder(after: index) == suffix,
                  let rest = engine.select(index), rest == suffix, engine.select(index) == nil else {
                fatalError("\(scene) failed to select \(word) in \(input), candidates \(menu)")
            }
            checks[checks.count - 1]["selected"] = word
            checks[checks.count - 1]["remaining"] = rest
            return rest
        }
        let rest = select("星阙轩", in: segmented, expecting: tail)
        _ = select("你好", in: rest, expecting: "")

        var result: [String: Any] = ["checks": checks, "metrics": metrics]
        #if AIME_SHUANGPIN_AUDIT
        result["calls"] = ShuangpinAudit.totals
        #endif
        let output = try JSONSerialization.data(withJSONObject: result,
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }
}
