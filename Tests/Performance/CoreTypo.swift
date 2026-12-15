import Foundation
import CAimeCore

@main
enum CoreTypo {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let syllables = Set(try String(contentsOf: root.appendingPathComponent("syllables.txt"), encoding: .utf8)
            .split(separator: "\n"))
        let (pairs, errors) = TypoCases.generate()
        let edited = errors.map(\.0)
        let negative = ["","n","ni","n'i","ü","中文","Xcode","ni hao","zhong1","\u{0}abc","abc!","a😀b","nǐhǎo"]
        var cases = pairs.map(\.0) + edited + negative
        cases += [3,4,5,20,21,22,23,63,64,65].map { String(repeating: "a", count: $0) }
        cases += edited.prefix(100).flatMap { ["wo"+$0+"le", "ni"+$0, $0+"shijie"] }
        // A reproducible spread of mutations not used in the 634-case threshold test.
        let rows = try String(contentsOf: root.appendingPathComponent("typo-words.tsv"), encoding: .utf8)
        for (i, row) in rows.split(separator: "\n").enumerated() where i % 19 == 0 {
            var code = Array(row.prefix { $0 != "\t" }.utf8)
            guard code.count >= 3 else { continue }
            let k = (i / 19) % code.count
            code.insert(UInt8(97 + (i % 26)), at: k)
            cases.append(String(decoding: code, as: UTF8.self))
        }

        func heap() -> Int {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            return stats.size_in_use
        }
        let initialHeap = heap()
        let start = DispatchTime.now().uptimeNanoseconds
        let matcher = PinyinTypoCorrection(resources: root)
        let initTime = DispatchTime.now().uptimeNanoseconds - start
        let allocated = heap() - initialHeap
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        guard let index = matcher.lookup else { fatalError("Missing typo index") }
        let table = PinyinTypoCorrection.SyllableTable(syllables)
        let checks: [[String]] = cases.map { code in
            guard let match = matcher.match(code, table: table) else { return [code] }
            return [code, match.spelling, match.word, String(match.wholeWord), String(match.confident)]
        }

        var stats = [[String: Any]]()
        var digest = 0
        func measure(_ scene: String, count: Int, work: (Int) -> Int) {
            var samples = [UInt64]()
            samples.reserveCapacity(count)
            let begin = clock()
            for i in 0..<count {
                let t = DispatchTime.now().uptimeNanoseconds
                digest &+= work(i)
                samples.append(DispatchTime.now().uptimeNanoseconds - t)
            }
            let cpu = Double(clock() - begin) / Double(CLOCKS_PER_SEC) * 1e6
            let sorted = samples.sorted()
            func percentile(_ p: Int) -> Double { Double(sorted[(count*p - 1)/100]) / 1e3 }
            stats.append(["scene":scene, "n":count, "cpu_us":cpu/Double(count), "cpu_total_ms":cpu/1000,
                          "p50_us":percentile(50), "p95_us":percentile(95), "p99_us":percentile(99),
                          "max_us":percentile(100), "samples_ns":samples])
        }
        for (scene, input) in [("typo", edited), ("normal", pairs.map(\.0)), ("miss", ["qxjfkp","xqqzvpkf","zjqvqb"]) ] {
            measure(scene, count: max(1200, input.count * 5)) { i in
                matcher.match(input[i % input.count], table: table)?.spelling.utf8.count ?? 0
            }
        }
        #if AIME_CORE_CHECK
        TypoAudit.verify()
        #endif
        // Amortize clock resolution over a block of calls. Printed sample is per 100 calls.
        measure("abi100", count: 1000) { _ in
            var versions = 0
            for _ in 0..<100 { versions += Int(aime_core_abi_version()) }
            return versions
        }
        let segment = Array("nihaao".utf8)[...]
        measure("native_probe", count: 3000) { _ in
            var hits = 0
            precondition(index.probe(segment, valid: false) { _, _ in hits += 1 })
            return hits
        }
        let output: [String: Any] = ["checks": checks, "metrics": stats, "init_ns": initTime,
                                     "heap_delta": allocated, "peak_rss": usage.ru_maxrss, "digest": digest]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: output))
    }
}
