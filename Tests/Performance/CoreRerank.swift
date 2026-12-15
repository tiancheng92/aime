import Foundation

/// Fixed model outputs. Measure the complete call, including input
/// access, C ABI, permutation validation and construction of the Swift array.
@main
private enum CoreRerank {
    static func main() throws {
        #if AIME_RERANK_AUDIT
        let total = RerankCases.verify()
        let result: [String: Any] = ["checks": [total],
                                    "calls": CandidateReranking.calls]
        #else
        let n = 40_000
        var checks = [Int]()
        var metrics = [[String: Any]]()
        for size in [0, 1, 2, 9, 12] {
            for context in [false, true] {
                let rows = fixtures(size, context)
                func score(_ i: Int) -> Int {
                    guard let order = CandidateReranking.order(rows[i % rows.count], hasContext: context)
                    else { return 0 }
                    return order[0] + order[order.count - 1] * 16 + 1
                }
                var checksum = 0
                for i in 0..<512 { checksum &+= score(i) }
                var samples = [UInt64]()
                samples.reserveCapacity(n)
                let cpuStart = clock()
                for i in 0..<n {
                    let start = DispatchTime.now().uptimeNanoseconds
                    checksum &+= score(i)
                    samples.append(DispatchTime.now().uptimeNanoseconds - start)
                }
                let cpu = Double(clock() - cpuStart) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
                checks.append(checksum)
                samples.sort()
                metrics.append(["scene": "rank_\(size)_" + (context ? "context" : "plain"), "n": n,
                                "cpu_ns": cpu, "p50_ns": samples[n / 2 - 1], "p95_ns": samples[n * 95 / 100 - 1],
                                "p99_ns": samples[n * 99 / 100 - 1], "max_ns": samples[n - 1]])
            }
        }
        let result: [String: Any] = ["checks": checks, "metrics": metrics]
        #endif
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }

    private static func fixtures(_ n: Int, _ context: Bool) -> [[Float]] {
        let penalty: Float = context ? 0.35 : 0.45
        var rows = [(0..<n).map { -Float($0) }, (0..<n).map { Float($0) * 2 },
                    (0..<n).map { Float($0) * penalty }, (0..<n).map { Float(($0 * 7 + 2) % 5) - 2 }]
        for lead in [Float(1.5).nextDown, 1.5, Float(1.5).nextUp] {
            rows.append((0..<n).map { $0 == 1 ? lead : -Float($0) })
        }
        rows.append((0..<n).map { $0 % 2 == 0 ? 0 : 5 })
        return rows
    }
}
