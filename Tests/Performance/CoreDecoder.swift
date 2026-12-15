import Foundation

/// Full decoder path, including Core ML, beam search and sentence rescoring.
@main
private enum CoreDecoder {
    private struct Samples {
        var cpu = 0.0
        var times = [UInt64]()

        mutating func measure<T>(_ work: () -> T) -> T {
            let startCPU = clock()
            let start = DispatchTime.now().uptimeNanoseconds
            let result = work()
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            cpu += Double(clock() - startCPU) * 1e9 / Double(CLOCKS_PER_SEC)
            times.append(elapsed)
            return result
        }

        func metric(_ name: String) -> [String: Any] {
            let sorted = times.sorted()
            let n = sorted.count
            func percentile(_ p: Int) -> UInt64 { sorted[(n * p - 1) / 100] }
            return ["scene": name, "n": n, "cpu_ns": cpu / Double(n), "p50_ns": percentile(50),
                    "p95_ns": percentile(95), "p99_ns": percentile(99), "max_ns": sorted[n - 1],
                    "over_50ms": times.filter { $0 > 50_000_000 }.count,
                    "over_100ms": times.filter { $0 > 100_000_000 }.count, "samples_ns": times]
        }
    }

    static func main() async throws {
        let args = CommandLine.arguments
        precondition(args.count == 2 && args[1].hasPrefix("/"), "Usage: CoreDecoder /absolute/path/to/Rime")
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let source = try String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8)
        let syllables = Set(source.split(whereSeparator: \.isWhitespace))
        let start = DispatchTime.now().uptimeNanoseconds
        guard let model = ZhiyiDecoder.shared(resources: resources) else { throw CocoaError(.fileReadCorruptFile) }
        let initUS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
        var initial = memory("decoder_init")
        initial["init_us"] = initUS
        var checks = [[String: Any]]()
        var samples = [String: Samples]()

        let firstStart = DispatchTime.now().uptimeNanoseconds
        let first = model.compose(context: "今天天气很好，我们", spelling: "qugongyuansanbu", syllables: syllables)
        let firstEnd = DispatchTime.now().uptimeNanoseconds
        guard let first, first == "去公园散步" else { fatalError("Missing initial decoder result") }
        checks.append(["scene": "decoder_first", "text": first])

        func record(_ scene: String, context: String, limit: Int, words: [(text: String, score: Float)]) {
            let texts = words.map(\.text)
            precondition(!texts.isEmpty && texts.count <= limit && Set(texts).count == texts.count)
            precondition(words.allSatisfy { !$0.text.isEmpty && $0.score.isFinite })
            if context == "明天" && limit == 20 { precondition(texts.count == 20) }
            if context == "他说下班以后" && limit <= 5 { precondition(texts.first == "我们") }
            if context == "今天天气很好，我们一起去" && limit == 5 { precondition(texts.first == "看看") }
            checks.append(["scene": scene, "context": context, "limit": limit, "words": texts,
                           "score_bits": words.map { Int($0.score.bitPattern) }])
        }

        autoreleasepool {
            let context = "他说下班以后"
            record("decoder_warm", context: context, limit: 5, words: model.scoredPredictions(context: context, limit: 5))
        }
        var warm = memory("decoder_warm")
        warm["first_us"] = Double(firstEnd - firstStart) / 1_000
        warm["first_total_us"] = Double(firstEnd - start) / 1_000

        // Cancel this task before either call, avoiding scheduler races and leaving the main task usable.
        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            var sample = Samples()
            let stopped = sample.measure {
                let sentence = model.compose(context: "", spelling: "womenmingtianjian", syllables: syllables)
                let words = model.scoredPredictions(context: "他说下班以后", limit: 5)
                return Task.isCancelled && sentence == nil && words.isEmpty
            }
            return (stopped, sample)
        }.value
        precondition(cancelled.0)
        checks.append(["scene": "decoder_cancelled", "stopped": cancelled.0])
        samples["decoder_cancelled"] = cancelled.1

        let contexts = ["他说下班以后", "今天天气很好，我们一起去", "明天", "我们计划周末"]
        let sentences = [("", "womenmingtianjian", "我们明天见"),
                         ("这个问题", "wmyijingjiejuele", "我们已经解决了"),
                         ("今天天气很好，我们", "qugongyuansanbu", "去公园散步"),
                         ("这个问题", "w'm'yi'jing'jie'jue'le", "我们已经解决了")]
        let longContext = String(repeating: "输入", count: 300)
        // Alternate prediction lengths, short sentences and segmented inputs using the same decoder.
        for round in sentences.indices {
            for (offset, limit) in [1, 5, 20].enumerated() {
                let context = contexts[(round + offset) % contexts.count]
                let scene = "decoder_predict_\(limit)"
                let words = autoreleasepool {
                    samples[scene, default: Samples()].measure {
                        model.scoredPredictions(context: context, limit: limit)
                    }
                }
                record(scene, context: context, limit: limit, words: words)
            }
            let (context, spelling, expected) = sentences[round]
            let short = autoreleasepool {
                samples["decoder_compose_short", default: Samples()].measure {
                    model.compose(context: context, spelling: spelling, syllables: syllables)
                }
            }
            guard let short, short == expected else { fatalError("Wrong sentence for \(spelling)") }
            checks.append(["scene": "decoder_compose_short", "context": context, "input": spelling, "text": short])
            for count in [[20, 40], [21, 24], [40, 20], [24, 21]][round] {
                let scene = "decoder_compose_\(count)"
                let spelling = Array(repeating: "ni", count: count).joined(separator: "'")
                let context = round < 2 ? longContext : ""
                let long = autoreleasepool {
                    samples[scene, default: Samples()].measure {
                        model.compose(context: context, spelling: spelling, syllables: syllables)
                    }
                }
                guard let long, long.count == count else { fatalError("Truncated \(count)-syllable composition") }
                checks.append(["scene": scene, "context": context, "input": spelling, "text": long])
            }
        }
        var metrics = [initial, warm, memory("decoder_repeated")]
        // The app asks for more predictions than it shows, then uses the bundled
        // word weights and applies its own quality and duplicate filters.
        let offline = OfflineInput.shared
        await offline.warmUp(resources: resources)
        let mixed = await offline.sentence(resources: resources, context: "", parts: [
            ("AIME · ", true), ("womenmingtianjian", false), (" ✓", true)
        ], syllables: syllables)
        guard let mixed, mixed.hasPrefix("AIME · "), mixed.hasSuffix(" ✓"), mixed.count > 9 else {
            fatalError("Lost literal segments")
        }
        checks.append(["scene": "decoder_mixed", "text": mixed])
        let prompts = ["请帮我", "我已经把文件发给你了，请", "这个方案的优点是", "明天",
                       "今天天气很好，我们一起去", "他说下班以后"]
        for (i, context) in prompts.enumerated() {
            for j in 0..<3 {
                let limit = [1, 5, 20][(i + j) % 3]
                let scene = "app_predict_\(limit)"
                let startCPU = clock()
                let start = DispatchTime.now().uptimeNanoseconds
                let words = await offline.predictions(resources: resources, context: context, limit: limit)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                let cpu = Double(clock() - startCPU) * 1e9 / Double(CLOCKS_PER_SEC)
                samples[scene, default: Samples()].times.append(elapsed)
                samples[scene, default: Samples()].cpu += cpu
                precondition(words.count <= limit && Set(words).count == words.count)
                if limit == 20 { precondition(!words.isEmpty) }
                checks.append(["scene": scene, "context": context, "limit": limit, "words": words])
            }
        }
        metrics.append(memory("app_repeated"))
        for key in samples.keys.sorted() { metrics.append(samples[key]!.metric(key)) }
        let result: [String: Any] = ["checks": checks, "metrics": metrics]
        let output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }

    private static func memory(_ scene: String) -> [String: Any] {
        var heap = malloc_statistics_t(), info = rusage_info_v4(), usage = rusage()
        malloc_zone_statistics(nil, &heap)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(status == 0 && getrusage(RUSAGE_SELF, &usage) == 0)
        return ["scene": scene, "heap_bytes": heap.size_in_use, "phys_bytes": Int(info.ri_phys_footprint),
                "peak_phys_bytes": Int(info.ri_lifetime_max_phys_footprint), "peak_rss_bytes": usage.ru_maxrss]
    }
}
