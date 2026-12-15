import Foundation

/// Inputs cover reachable prefixes, dead ends and long runs.
@main
enum CoreSpelling {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let words = try String(contentsOf: root.appendingPathComponent("syllables.txt"), encoding: .utf8)
        let syllables = Set(words.split(separator: "\n"))
        precondition(!syllables.isEmpty)
        let keys = ["nihaoshijie", "jintianxiawu", "zhongguo", "chongqing", "woaini", "xingqitian",
                    "shurufa", "gongnneng", "xian", "zhangsan", "xinquexuan", "nishishuide",
                    "woaiceshigpulianxiang", "shenghuo", "yunyingshang", "zuotianwanshang", "qxjfkp", "fuwuuqi"]
        let inputs = keys.flatMap { key in (1...key.count).map { String(key.prefix($0)) } }
        let bytes = inputs.map { Array($0.utf8) }
        let long = [64, 127, 192].flatMap { n in
            [Array(String(repeating: "a", count: n).utf8),
             Array((String(repeating: "ninhao", count: 32).prefix(n / 2) + "x" + String(repeating: "a", count: n - n / 2 - 1)).utf8)]
        }
        let masks = [1, 7, 8, 16, 32, 48, 256, 264, 1984, 2047]
        let heap = heapBytes()
        let start = DispatchTime.now().uptimeNanoseconds
        let table = PinyinTypoCorrection.SyllableTable(syllables)
        let initialNS = DispatchTime.now().uptimeNanoseconds - start
        let delta = heapBytes() - heap
        precondition(table.index != nil)
        #if AIME_SPELLING_AUDIT
        SpellingCases.verify(syllables: syllables)
        let before = SpellingAudit.totals
        for data in bytes + long {
            let result = table.edges(data)
            precondition(result.prefix[0] && result.suffix[data.count])
        }
        for mask in masks {
            for code in inputs {
                precondition(!PinyinLexicon.fuzzyCanonical(code, mask: mask).isEmpty)
            }
        }
        let end = SpellingAudit.totals
        let edges = end.edges - before.edges, fuzzy = end.fuzzy - before.fuzzy
        precondition(edges == bytes.count + long.count && fuzzy == inputs.count * masks.count)
        print("M02 calls: edges=\(edges), fuzzy=\(fuzzy)")
        #else
        var metrics = [[String: Any]]()
        func measure(_ scene: String, _ count: Int, _ work: (Int) -> Int) {
            var samples = [UInt64]()
            samples.reserveCapacity(count)
            var checksum = 0
            for i in 0..<512 { checksum &+= work(i) }
            let cpu = clock()
            for i in 0..<count {
                let begin = DispatchTime.now().uptimeNanoseconds
                checksum &+= work(i)
                samples.append(DispatchTime.now().uptimeNanoseconds - begin)
            }
            let ns = Double(clock() - cpu) * 1e9 / Double(CLOCKS_PER_SEC) / Double(count)
            samples.sort()
            metrics.append(["scene": scene, "n": count, "checksum": checksum, "cpu_ns": ns,
                            "p50_ns": samples[count / 2], "p95_ns": samples[count * 95 / 100],
                            "p99_ns": samples[count * 99 / 100], "max_ns": samples.last!])
        }
        func edgeWork(_ data: [UInt8]) -> Int {
            let result = table.edges(data)
            return (result.prefix[data.count] ? 1 : 0) + (result.suffix[data.count / 2] ? 2 : 0)
        }
        measure("edges", 12_000) { edgeWork(bytes[$0 % bytes.count]) }
        measure("edges_long", 1_200) { edgeWork(long[$0 % long.count]) }
        measure("fuzzy", 100_000) { i in
            let result = PinyinLexicon.fuzzyCanonical(inputs[i % inputs.count], mask: masks[i % masks.count])
            return result.utf8.count + Int(result.utf8.last ?? 0)
        }
        measure("fuzzy_all", 100_000) { i in
            PinyinLexicon.fuzzyCanonical(inputs[i % inputs.count], mask: 2047).utf8.count
        }
        let result: [String: Any] = ["metrics": metrics, "heap_delta": delta, "init_ns": initialNS]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
        #endif
    }

    private static func heapBytes() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }
}
