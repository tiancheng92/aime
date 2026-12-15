import Foundation

/// Run twice in separate processes with the same dedicated home to exercise the disk cache.
@main
private enum FuzzyStartup {
    static func main() throws {
        let args = CommandLine.arguments
        let mode = args.count == 6 ? args[5] : "first"
        guard (5...6).contains(args.count), ["first", "prepare", "verify"].contains(mode), args[1].hasPrefix("/"), args[2].hasPrefix("/"),
              let scheme = PinyinScheme(rawValue: args[3]), let mask = Int(args[4]),
              (0..<(1 << PinyinLexicon.groups.count)).contains(mask) else {
            preconditionFailure("Usage: FuzzyStartup /resources/Rime /temporary/home quanpin|flypy|mspy|sogou decimalMask [first|prepare|verify]")
        }
        let files = FileManager.default
        let resources = URL(fileURLWithPath: args[1], isDirectory: true).standardizedFileURL
        let home = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL
        let database = home.appendingPathComponent("settings.sqlite3")
        let rime = home.appendingPathComponent("Rime", isDirectory: true)
        let marker = home.appendingPathComponent(".aime-fuzzy-startup")
        try files.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let reused = files.fileExists(atPath: marker.path)
        if !reused {
            let contents = try files.contentsOfDirectory(atPath: home.path)
            precondition(!contents.contains { $0 == "Rime" || $0.hasPrefix("settings.sqlite3") },
                         "Refusing to use an existing settings database or Rime directory")
            try Data().write(to: marker, options: .withoutOverwriting)
        }
        for path in [home, database, rime, marker] {
            precondition((try? files.destinationOfSymbolicLink(atPath: path.path)) == nil)
        }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }

        // Map the same syllables to each keyboard without prewarming the engine's shared decoder.
        let decoder: ShuangpinDecoder?
        if scheme.isShuangpin {
            let table = resources.appendingPathComponent("shuangpin-\(scheme.rawValue).tsv")
            decoder = ShuangpinDecoder(scheme: scheme, table: try String(contentsOf: table, encoding: .utf8))
            precondition(decoder != nil)
        } else { decoder = nil }
        func keys(_ spelling: String) -> String {
            spelling.split(separator: " ").map { part -> String in
                guard let decoder else { return String(part) }
                guard let pair = decoder.keys(for: String(part)) else { preconditionFailure("Missing key pair for \(part)") }
                return pair
            }.joined()
        }
        let examples = [("zong guo", "中国"), ("ci fan", "吃饭"), ("seng ri", "生日"), ("liu nai", "牛奶"),
                        ("hei ji", "飞机"), ("fei jia", "回家"), ("ban mang", "帮忙"), ("shen ri", "生日"),
                        ("xin qi", "星期"), ("lian xiang", "亮相"), ("guan chang", "广场")]
        precondition(examples.count == PinyinLexicon.groups.count)
        let enabled = examples.indices.filter { mask & (1 << $0) != 0 }
        let probe = keys(mask == 0 || enabled.contains(8) ? "xing que xuan" : examples[enabled[0]].0)

        var metrics = [[String: Any]]()
        func measure<T>(_ scene: String, n: Int = 1, _ work: () throws -> T) rethrows -> T {
            var samples = [UInt64]()
            samples.reserveCapacity(n)
            var result: T?
            let cpuStart = clock(), wallStart = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<n {
                let start = DispatchTime.now().uptimeNanoseconds
                result = try work()
                samples.append(DispatchTime.now().uptimeNanoseconds - start)
            }
            let wall = Double(DispatchTime.now().uptimeNanoseconds - wallStart) / 1e3
            let cpu = Double(clock() - cpuStart) * 1e6 / Double(CLOCKS_PER_SEC)
            samples.sort()
            func us(_ p: Int) -> Double { Double(samples[(n * p - 1) / 100]) / 1e3 }
            metrics.append(["scene": scene, "n": n, "cpu_us": cpu / Double(n), "cpu_total_ms": cpu / 1e3,
                            "wall_us": wall / Double(n), "wall_total_ms": wall / 1e3,
                            "p50_us": us(50), "p95_us": us(95), "p99_us": us(99), "max_us": us(100)])
            return result!
        }

        let engine = measure("init") { PinyinEngine(resources: resources, userDirectory: rime, databaseURL: database) }
        guard let store = engine.lexicon, store.databaseURL == database, engine.offlineResources != nil,
              engine.candidateSettings.fuzzyMask == 0, engine.candidateSettings.scheme == .quanpin else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try measure("settings") {
            if scheme != .quanpin { try store.setScheme(scheme) }
            for i in enabled { try store.setFuzzy(PinyinLexicon.groups[i], enabled: true) }
        }
        var checks = [[String: Any]]()
        func record(_ scene: String, _ input: String, _ words: [String]) {
            checks.append(["scene": scene, "input": input, "words": words, "annotations": engine.candidateAnnotations,
                           "remainder": words.indices.map { engine.remainder(after: $0) }])
        }
        if mode == "prepare" {
            let ok = measure("prepare") { PinyinEngine.prepareFuzzy(mask: mask, dictionary: .wanxiang, scheme: scheme) }
            precondition(ok)
        }
        let first = measure("first") { engine.candidates(for: probe, limit: 18) }
        precondition(!first.isEmpty && engine.candidateSettings.scheme == scheme && engine.candidateSettings.fuzzyMask == mask)
        record("first", probe, first)
        let hot = measure("hot", n: mode == "first" ? 1_000 : 1) { engine.candidates(for: probe, limit: 18) }
        precondition(hot == first)
        record("hot", probe, hot)
        if mode == "first" {
            // Separately sample the same query after startup jobs have had time to finish.
            Thread.sleep(forTimeInterval: 0.5)
            let steady = measure("steady", n: 1_000) { engine.candidates(for: probe, limit: 18) }
            precondition(steady == first)
        }

        // No personal words. Require a complete fuzzy result absent from the unmodified Rime schema.
        let probes = enabled.map { (keys(examples[$0].0), examples[$0].1) }
        for (input, expected) in probes {
            let words = engine.candidates(for: input, limit: 90)
            if scheme == .quanpin && mask == 256 {
                guard let i = words.firstIndex(of: expected), engine.remainder(after: i) == "" else {
                    preconditionFailure("Missing fuzzy conversion \(input) → \(expected)")
                }
            }
            record("enabled", input, words)
        }
        // Keeping saved fuzzy settings would make the next process deploy during init.
        for i in enabled { try store.setFuzzy(PinyinLexicon.groups[i], enabled: false) }
        for (input, expected) in probes {
            let words = engine.candidates(for: input, limit: 90)
            if scheme == .quanpin && mask == 256 {
                precondition(!words.contains(expected), "Control also matched \(input) → \(expected)")
            }
            record("disabled", input, words)
        }
        if scheme != .quanpin { try store.setScheme(.quanpin) }
        // Inspect the actual published files after timing. Merely finding an
        // archive on disk would also count a failed read plus local deployment.
        let version = try String(contentsOf: resources.appendingPathComponent(PinyinDictionary.wanxiang.fingerprintFile),
                                 encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let settings = PinyinCandidateSettings(dictionary: .wanxiang, scheme: scheme, fuzzyMask: mask)
        let direct = FuzzySchema.prebuiltID(settings, version: version, resources: resources)
        let schema = FuzzySchema(settings: settings, version: version, resources: resources)
        var packaged = false
        if let direct {
            precondition(schema?.id == direct)
            packaged = true
        } else if let schema, let pair = schema.precompiled(in: resources) {
            let config = try Data(contentsOf: rime.appendingPathComponent("build/\(schema.id).schema.yaml"))
            let prism = try Data(contentsOf: rime.appendingPathComponent("build/\(schema.id).prism.bin"))
            packaged = pair.config == config && pair.prism == prism
        }
        let output: [String: Any] = ["scheme": scheme.rawValue, "mask": mask, "reused": reused,
                                     "packaged": packaged, "direct": direct != nil, "schema_id": schema?.id ?? settings.scheme.shuangpinSchema ?? settings.dictionary.schema,
                                     "metrics": metrics, "checks": checks]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    }
}
