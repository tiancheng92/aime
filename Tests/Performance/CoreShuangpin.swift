import Foundation

/// One cold layout per process. Audit counters run outside the timing loops.
@main
private enum CoreShuangpin {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        #if AIME_SHUANGPIN_AUDIT
        try ShuangpinCases.verify(resources: root)
        let before = ShuangpinAudit.totals
        for scheme in [PinyinScheme.flypy, .mspy, .sogou] {
            let decoder = ShuangpinDecoder.shared(scheme, resources: root)!
            for first in "abcdefghijklmnopqrstuvwxyz;'" {
                for second in "abcdefghijklmnopqrstuvwxyz;'" {
                    let pair = String([first, second])
                    let reference = decoder.decode(pair)
                    precondition(decoder.pinyin(for: pair) == reference?.pinyin)
                    precondition(decoder.completePinyin(for: pair) == (reference?.isComplete == true ? reference?.pinyin : nil))
                    let rest = reference?.pinyin ?? "no"
                    let suffix = decoder.rawSuffix(of: pair, pinyinSuffix: rest)
                    precondition((suffix != nil) == (reference != nil))
                }
            }
        }
        let calls = zip(ShuangpinAudit.totals, before).map(-)
        precondition(calls.prefix(4).allSatisfy { $0 == 3 * 28 * 28 } && calls[4] > 0 && calls[5] == 0)
        print("M03 supported pairs: decode=\(calls[0]) pinyin=\(calls[1]) complete=\(calls[2]) suffix=\(calls[3]) misses=\(calls[4]) errors=\(calls[5])")
        #else
        let scheme = PinyinScheme(rawValue: CommandLine.arguments[2])!
        let name = scheme.rawValue
        let heap = heapBytes()
        let start = DispatchTime.now().uptimeNanoseconds
        let decoder = ShuangpinDecoder.shared(scheme, resources: root)!
        let initNS = DispatchTime.now().uptimeNanoseconds - start
        let heapDelta = heapBytes() - heap
        let hao = scheme == .flypy ? "hc" : "hk", xing = scheme == .flypy ? "xk" : "x;"
        let keys = ["ni" + hao, "in" + hao + "ui", "ni'" + hao + "'ui", "woxihr", "vsgo",
                    xing + "qtxr", "NI" + hao.uppercased(), "n''h", ";x", "b;", "vl", "v'i'u'o",
                    "womfmk", "xyqt", "a", "xqx", "vi", "o", "v'ni", "nini" + xing]
        let inputs = keys.flatMap { s in (1...s.count).map { String(s.prefix($0)) } }
        let suffixes = [(xing + "qtxr'ni'" + hao, "nihao"), ("NI''" + hao.uppercased(), "hao"),
                        ("in" + hao + "'ui", "haoshi"), ("ni'" + hao, "ao"), ("n'ni", "ni"),
                        ("woxihr", "missing"), ("ni''", ""), (xing + "qt", "que"), ("ni" + xing, "xing")]
        let long = [32, 64, 96].map { String(repeating: "ni", count: $0) }
        var metrics: [[String: Any]] = [["scene": name + "_load", "init_us": Double(initNS) / 1_000,
                                        "heap_bytes": heapDelta]]
        var checks = [Int]()
        func measure(_ label: String, _ n: Int = 20_000, _ work: (Int) -> Int) {
            var samples = [UInt64]()
            samples.reserveCapacity(n)
            var sum = 0
            for i in 0..<256 { sum &+= work(i) }
            let cpu = clock()
            for i in 0..<n {
                let start = DispatchTime.now().uptimeNanoseconds
                sum &+= work(i)
                samples.append(DispatchTime.now().uptimeNanoseconds - start)
            }
            let cpuNS = Double(clock() - cpu) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
            checks.append(sum)
            samples.sort()
            metrics.append(["scene": name + "_" + label, "n": n, "cpu_ns": cpuNS,
                            "p50_ns": samples[(n-1)/2], "p95_ns": samples[(n*95-1)/100],
                            "p99_ns": samples[(n*99-1)/100], "max_ns": samples.last!])
        }
        func decode(_ key: String) -> Int {
            guard let value = decoder.decode(key) else { return -1 }
            return value.syllables.count + (value.syllables.last?.pinyin.utf8.count ?? 0)
                + (value.isComplete ? 2 : 0) + (value.hasSwap ? 4 : 0)
        }
        measure("decode") { decode(inputs[$0 % inputs.count]) }
        measure("joined") { decoder.pinyin(for: inputs[$0 % inputs.count])?.utf8.count ?? -1 }
        measure("complete") { decoder.completePinyin(for: inputs[$0 % inputs.count])?.utf8.count ?? -1 }
        measure("suffix") { i in
            let (keys, tail) = suffixes[i % suffixes.count]
            return decoder.rawSuffix(of: keys, pinyinSuffix: tail)?.utf8.count ?? -1
        }
        measure("long", 1_200) { decode(long[$0 % long.count]) }
        let output: [String: Any] = ["checks": checks, "metrics": metrics]
        print(String(decoding: try JSONSerialization.data(withJSONObject: output), as: UTF8.self))
        #endif
    }

    private static func heapBytes() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }
}
