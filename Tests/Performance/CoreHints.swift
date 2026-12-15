import Foundation

/// The audit process reads the real dictionary. Timing uses fixed readings
/// and excludes database queries, fixture setup and audit counters.
@main
private enum CoreHints {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2 && CommandLine.arguments[1].hasPrefix("/"),
                     "Usage: CoreHints /absolute/path/to/Rime")
        #if AIME_HINTS_AUDIT
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let checks = try HintCases.snapshot(resources: root)
        let result: [String: Any] = ["checks": checks, "calls": NativeHints.calls,
                                     "queries": PinyinCorrectionHints.auditQueries]
        #else
        let scenes = PinyinCorrectionHints.benchmarkWork()
        precondition(scenes.count == 4)
        let n = 10_000
        var checks = [Int]()
        var metrics = [[String: Any]]()
        for (scene, work) in scenes {
            var samples = [UInt64]()
            samples.reserveCapacity(n)
            var checksum = 0
            for i in 0..<256 { checksum &+= work(i) }
            checksum = 0
            let cpu = clock()
            for i in 0..<n {
                let start = DispatchTime.now().uptimeNanoseconds
                checksum &+= work(i)
                samples.append(DispatchTime.now().uptimeNanoseconds - start)
            }
            let cpuNS = Double(clock() - cpu) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
            checks.append(checksum)
            samples.sort()
            metrics.append(["scene": scene, "n": n, "cpu_ns": cpuNS, "p50_ns": samples[(n - 1) / 2],
                            "p95_ns": samples[(n * 95 - 1) / 100], "p99_ns": samples[(n * 99 - 1) / 100],
                            "max_ns": samples[n - 1]])
        }
        let result: [String: Any] = ["checks": checks, "metrics": metrics]
        #endif
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    }
}
