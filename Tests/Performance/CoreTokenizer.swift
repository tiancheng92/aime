import Foundation

/// Tokenization only. The vocabulary and the runtime candidate limit come from the shipped assets.
@main
private enum CoreTokenizer {
    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 2 && args[1].hasPrefix("/"), "Usage: CoreTokenizer /absolute/path/to/Rime")
        let url = URL(fileURLWithPath: args[1], isDirectory: true).appendingPathComponent("zhiyi_vocab.json")
        let start = DispatchTime.now().uptimeNanoseconds
        guard let tokenizer = ZhiyiTokenizer(url: url) else { throw CocoaError(.fileReadCorruptFile) }
        let initUS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
        var initial = memory("tokenizer_init")
        initial["init_us"] = initUS
        let limit = tokenizer.maxCandidateTokens
        precondition(limit > 0)
        let passage = String(repeating: "请核对本次发布的版本、上线时间和负责人。", count: 12)
        let decoder = url.deletingLastPathComponent().appendingPathComponent("zhiyi_decoder.json")
        struct Prompt: Decodable { let prefix: String }
        let prefix = try JSONDecoder().decode(Prompt.self, from: Data(contentsOf: decoder)).prefix
        let contexts: [(String, [String], Int)] = [
            ("compose", [prefix, prefix + "今天天气很好", prefix + "这个问题", prefix + "AIME 输入法"], 4_000),
            ("short", ["请检查数学", "她刚走进办公室，", "请核对学校", "今天天气很好，我们去公园"], 4_000),
            ("english", ["How are you?", "Swift and Rust", "Hello, world!", "Check the spelling."], 4_000),
            ("mixed", ["修复 Swift 6 编译错误", "AIME 输入法 v1.2.3", "请检查 HTTP 502 和 DNS", "明天 10:30 开会"], 4_000),
            ("emoji", ["今天晴朗☀️", "👩🏽‍💻 写代码", "出发去旅行🚄🇨🇳", "家人👨‍👩‍👧‍👦一起吃饭🍜"], 4_000),
            ("mask", ["<mask>北京<mask>大学", "  多个  空格 ", "a<mask><mask>b", "▁前缀 <mask> 结束"], 4_000),
            ("long", [String(passage.prefix(128)), passage], 1_200)
        ]
        let batches = [
            ["公式", "共识", "公示", "工时", "攻势", "公视", "公事", "共事", "工事", "宫室", "公使", "工师"],
            ["北京大学", "北京大学星", "北京大学红楼", "北京大学校史", "北京", "背景",
             "AIME 输入法", "AI 助手", "🙂", "北<mask>京", " 北京 大学", String(passage.prefix(48))]
        ]
        func batch(_ texts: [String]) -> [[Int32]] {
            tokenizer.encodeCandidates(texts, limit: limit)
        }

        // Compare all token IDs, including boundaries, outside the timed work.
        var checks = [tokenizer.maxContextTokens, limit]
        func record(_ tokens: [Int32]) {
            checks.append(tokens.count)
            checks.append(contentsOf: tokens.map(Int.init))
        }
        for (_, texts, _) in contexts {
            for text in texts {
                record(tokenizer.encodeContext(text))
                record(tokenizer.encodeCandidate(text))
            }
        }
        for texts in batches {
            let rows = batch(texts)
            precondition(rows.count == 12 && rows == texts.map { Array(tokenizer.encodeCandidate($0).prefix(limit)) })
            for row in rows { record(row) }
        }
        precondition(tokenizer.encodeCandidate(String(passage.prefix(48))).count > limit)

        // Two process snapshots around identical warmed work estimate retained memory.
        // No per-call sampling, timing arrays or serialized output are live in this interval.
        func replay(_ repetitions: Int) -> Int {
            autoreleasepool {
                var count = 0
                for i in 0..<repetitions {
                    for (_, texts, _) in contexts {
                        count &+= tokenizer.encodeContext(texts[i % texts.count]).count
                    }
                    count &+= batch(batches[i % batches.count]).reduce(0) { $0 + $1.count }
                }
                return count
            }
        }
        let warm = replay(32)
        let warmMemory = memory("tokenizer_warm")
        let repeated = replay(256)
        let repeatedMemory = memory("tokenizer_repeated")
        precondition(repeated == warm * 8)
        var metrics = [initial, warmMemory, repeatedMemory]

        func measure(_ scene: String, _ n: Int, _ work: (Int) -> Int) {
            var samples = [UInt64]()
            samples.reserveCapacity(n)
            var checksum = 0
            let cpuStart = clock()
            for i in 0..<n {
                let begin = DispatchTime.now().uptimeNanoseconds
                checksum &+= work(i)
                samples.append(DispatchTime.now().uptimeNanoseconds - begin)
            }
            let cpu = Double(clock() - cpuStart) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
            checks.append(checksum)
            samples.sort()
            func percentile(_ p: Int) -> UInt64 { samples[(n * p - 1) / 100] }
            metrics.append(["scene": "tokenizer_" + scene, "n": n, "cpu_ns": cpu,
                            "p50_ns": percentile(50), "p95_ns": percentile(95),
                            "p99_ns": percentile(99), "max_ns": samples[n - 1]])
        }
        for (scene, texts, n) in contexts {
            measure(scene, n) { i in tokenizer.encodeContext(texts[i % texts.count]).count }
        }
        for (i, scene) in ["batch12", "batch12_mixed"].enumerated() {
            measure(scene, 1_200) { _ in batch(batches[i]).reduce(0) { $0 + $1.count } }
        }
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
