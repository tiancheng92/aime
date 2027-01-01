import Foundation

/// End-to-end tokenization and scoring through the same MLX entry point as the input engine.
@main
private enum CoreTokenizerScoring {
    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 2 && args[1].hasPrefix("/"), "Usage: CoreTokenizerScoring /absolute/path/to/Rime")
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let text = try String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8)
        let syllables = Set(text.split(whereSeparator: { $0.isWhitespace }))
        precondition(syllables.contains("gong") && syllables.contains("shi"))
        let candidates = ["公式", "共识", "公示", "工时", "攻势", "公视", "公事", "共事", "工事",
                          "宫室", "公使", "工师", "共时", "宫市", "弓矢", "公室", "供食", "拱式"]
        precondition(candidates.count == NeuralReranker.maxCandidates)
        let warmup = 64, n = 128
        let passage = String(repeating: "请核对本次发布的版本、上线时间和负责人。", count: 8)
        let contexts = (0..<(warmup + n)).map { i -> String in
            let id = 1000 + i
            switch i % 4 {
            case 0: return "教材第\(id)页，请检查数学"
            case 1: return "第\(id)号通知，请核对学校"
            case 2: return "📋 Project A 第\(id)周，统计研发"
            default: return passage + "附件第\(id)行，双方已达成"
            }
        }
        // score() keys the cache by just the last 128 characters, spelling and candidate list.
        precondition(Set(contexts.map { String($0.suffix(128)) }).count == contexts.count)

        let start = DispatchTime.now().uptimeNanoseconds
        guard let model = NeuralReranker(resources: resources) else { throw CocoaError(.fileReadCorruptFile) }
        let initUS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
        var initial = memory("tokenizer_score_init")
        initial["init_us"] = initUS

        var checks = [Int]()
        checks.reserveCapacity(contexts.count * candidates.count)
        var samples = [UInt64]()
        samples.reserveCapacity(n)
        func score(_ context: String) -> [Float] {
            guard let logits = model.score(context: context, spelling: "gongshi", syllables: syllables,
                                           candidates: candidates), logits.count == candidates.count else {
                fatalError("Incomplete scores for \(context)")
            }
            return logits
        }
        let firstUS = autoreleasepool {
            let begin = DispatchTime.now().uptimeNanoseconds
            let first = score(contexts[0])
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000
            for value in first { checks.append(Int(value.bitPattern)) }
            for context in contexts[1..<warmup] {
                for value in score(context) { checks.append(Int(value.bitPattern)) }
            }
            return elapsed
        }
        var warmMemory = memory("tokenizer_score_warm")
        warmMemory["first_us"] = firstUS
        let cpuStart = clock()
        autoreleasepool {
            for context in contexts.dropFirst(warmup) {
                let begin = DispatchTime.now().uptimeNanoseconds
                let logits = score(context)
                samples.append(DispatchTime.now().uptimeNanoseconds - begin)
                for value in logits { checks.append(Int(value.bitPattern)) }
            }
        }
        let cpu = Double(clock() - cpuStart) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
        let repeatedMemory = withExtendedLifetime(model) { memory("tokenizer_score_repeated") }
        precondition(samples.count == n && checks.count == contexts.count * candidates.count)
        precondition(checks.allSatisfy { Float(bitPattern: UInt32($0)).isFinite })
        let inOrder = samples
        samples.sort()
        func percentile(_ p: Int) -> UInt64 { samples[(n * p - 1) / 100] }
        let timing: [String: Any] = ["scene": "tokenizer_score\(candidates.count)", "n": n, "cpu_ns": cpu,
                                     "p50_ns": percentile(50), "p95_ns": percentile(95),
                                     "p99_ns": percentile(99), "max_ns": samples[n - 1],
                                     "over_50ms": samples.filter { $0 > 50_000_000 }.count,
                                     "over_100ms": samples.filter { $0 > 100_000_000 }.count,
                                     "samples_ns": inOrder]
        let metrics = [initial, warmMemory, repeatedMemory, timing]
        let result: [String: Any] = ["checks": checks, "metrics": metrics]
        let output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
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
