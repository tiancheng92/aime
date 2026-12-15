import Foundation
import Synchronization

/// Capture once on the Swift backend, then replay exactly the same real model
/// outputs in both processes. Only fixed test prompts reach the capture hook.
@main
enum CoreBeam {
    private struct Step: Codable {
        let scene: String
        let scores: Data
        let ids: [Data]
        let parents: [Float]
        let keep: Int
        let eos: Int
        let first: Bool

        init(_ scene: String, _ rows: [DecoderSearch.Row], _ keep: Int, _ eos: Int, _ first: Bool) {
            self.scene = scene
            self.keep = keep
            self.eos = eos
            self.first = first
            var data = Data()
            for row in rows { data.append(contentsOf: UnsafeRawBufferPointer(start: row.scores, count: 64_000)) }
            scores = data
            ids = rows.map { $0.ids.withUnsafeBytes { Data($0) } }
            parents = rows.map(\.score)
        }

        // Restore aligned native arrays once, outside both the search and the timer.
        func replay(_ run: ([DecoderSearch.Row]) -> Void) {
            precondition((1...8).contains(parents.count) && ids.count == parents.count)
            precondition(scores.count == parents.count * 64_000)
            var values = [Float16](repeating: 0, count: parents.count * 32_000)
            _ = values.withUnsafeMutableBytes { scores.copyBytes(to: $0) }
            values.withUnsafeBufferPointer { buffer in
                let rows = ids.indices.map { i in
                    let length = ids[i].count / MemoryLayout<Int>.stride
                    var tokens = [Int](repeating: 0, count: length)
                    _ = tokens.withUnsafeMutableBytes { ids[i].copyBytes(to: $0) }
                    precondition(tokens.allSatisfy { (0..<32_000).contains($0) })
                    return DecoderSearch.Row(scores: buffer.baseAddress! + i * 32_000, ids: tokens, score: parents[i])
                }
                run(rows)
            }
        }
    }

    #if AIME_BEAM_AUDIT
    private static func capture(_ resources: URL, to path: URL) throws {
        let source = try String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8)
        let syllables = Set(source.split(whereSeparator: \.isWhitespace))
        guard let model = ZhiyiDecoder.shared(resources: resources) else { throw CocoaError(.fileReadCorruptFile) }
        let steps = Mutex([Step]())
        func record(_ scene: String, _ work: () -> Void) {
            DecoderSearch.$capture.withValue({ rows, keep, eos, first in
                steps.withLock { $0.append(Step(scene, rows, keep, eos, first)) }
            }, operation: work)
        }
        record("compose") {
            let result = model.compose(context: "今天天气很好，我们", spelling: "qugongyuansanbu", syllables: syllables)
            precondition(result == "去公园散步")
        }
        for limit in [1, 5, 20] {
            record("predict_\(limit)") {
                precondition(model.predict(context: "明天", limit: limit).count == limit)
            }
        }
        let data = try PropertyListEncoder().encode(steps.withLock { $0 })
        try data.write(to: path, options: .atomic)
    }
    #endif

    static func main() throws {
        let path = URL(fileURLWithPath: CommandLine.arguments[2])
        #if AIME_BEAM_AUDIT
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let cases = BeamCases.verify()
        try capture(resources, to: path)
        #endif
        let steps = try PropertyListDecoder().decode([Step].self, from: Data(contentsOf: path))
        let scenes = Set(steps.map(\.scene)).sorted()
        precondition(scenes.count == 4 && steps.contains { $0.keep == 16 })
        var checks = [[Int]]()
        #if !AIME_BEAM_AUDIT
        var metrics = [[String: Any]]()
        #endif
        for scene in scenes {
            #if !AIME_BEAM_AUDIT
            var cpu = 0.0, samples = [UInt64]()
            var totalIDs = 0, checksum = 0
            #endif
            let trace = steps.filter { $0.scene == scene }
            for step in trace {
                step.replay { rows in
                    func search() -> [DecoderSearch.Pick] {
                        DecoderSearch.select(rows, keep: step.keep, eos: step.eos, first: step.first)
                    }
                    let picks = search()
                    checks.append(picks.flatMap { [$0.token, $0.parent, Int($0.score.bitPattern)] })
                    #if !AIME_BEAM_AUDIT
                    totalIDs += rows.reduce(0) { $0 + $1.ids.count }
                    let repeats = scene == "compose" ? 2048 : 96
                    samples.reserveCapacity(repeats * trace.count)
                    let startCPU = clock()
                    for _ in 0..<repeats {
                        let start = DispatchTime.now().uptimeNanoseconds
                        let result = search()
                        samples.append(DispatchTime.now().uptimeNanoseconds - start)
                        checksum &+= result.last?.token ?? 0
                    }
                    cpu += Double(clock() - startCPU) * 1e9 / Double(CLOCKS_PER_SEC)
                    #endif
                }
            }
            #if !AIME_BEAM_AUDIT
            samples.sort()
            let n = samples.count
            func percentile(_ p: Int) -> UInt64 { samples[(n * p - 1) / 100] }
            metrics.append(["scene": "beam_" + scene, "n": n, "steps": trace.count, "ids": totalIDs,
                            "checksum": checksum, "cpu_ns": cpu / Double(n), "p50_ns": percentile(50),
                            "p95_ns": percentile(95), "p99_ns": percentile(99), "max_ns": samples[n - 1]])
            #endif
        }
        #if AIME_BEAM_AUDIT
        let calls = DecoderSearch.calls
        precondition(calls == [cases + 2 * steps.count, 0])
        checks.insert([cases, steps.count], at: 0)
        let result: [String: Any] = ["checks": checks, "calls": calls]
        #else
        let result: [String: Any] = ["checks": checks, "metrics": metrics]
        #endif
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
    }
}
