import Foundation

/// A/B the identical right-context checks with the score cache cold and hot.
@main
enum ContextReuse {
    static func main() throws {
        let path = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let model = NeuralReranker.shared(resources: path) else { throw CocoaError(.fileReadCorruptFile) }
        let mail = ["又想", "油箱", "幽香", "有想", "优享"]
        let cases: [(String, String, [String], String, String?)] = [
            ("帮我把", "邮箱", ["油箱", "幽香", "油香", "优享", "又想"], "加满", "油箱"),
            ("", "邮箱", mail, "加满", "油箱"),
            ("", "邮箱", mail, "地址", nil),
            ("我们的QQ", "邮箱", mail, "加满", nil)
        ]
        func run() {
            for (context, original, alternative, tail, expected) in cases {
                let choice = model.preferredHomophone(context: context, original: original,
                                                       alternatives: alternative, following: tail)
                precondition(choice == expected, "Incorrect homophone for \(tail)")
            }
        }
        try verifyScratch(model)
        run()
        for cold in [true, false] {
            NeuralReranker.measure(true)
            var samples: [Double] = []
            for _ in 0..<48 {
                if cold { NeuralReranker.discardCachedScores() }
                let start = DispatchTime.now().uptimeNanoseconds
                run()
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            samples.sort()
            let m = NeuralReranker.measurements
            precondition(cold ? m.calls >= 48 * cases.count : m.calls == 0 && m.hits >= 48 * cases.count)
            print(cold ? "cold" : "warm", "p50_ms", samples[23], "p95_ms", samples[45],
                  "hits", m.hits, "misses", m.misses, "predictions", m.calls, "lock_ns", m.waitNS,
                  "reused_inputs", m.reusedInputs)
        }
        NeuralReranker.measure(false)
        run()
        precondition(NeuralReranker.measurements.calls == 0 && NeuralReranker.measurements.hits == 0)
    }

    static func verifyScratch(_ model: NeuralReranker) throws {
        let prefix = String(repeating: "会议记录里还提到项目启动时间，请仔细检查。", count: 5)
        let choices = ["发布记录", "发货地址", "发生故障"]
        NeuralReranker.discardCachedScores()
        guard let fresh = model.scoreRaw(context: prefix + "更新", candidates: choices) else { throw CocoaError(.fileReadCorruptFile) }
        NeuralReranker.discardCachedScores()
        NeuralReranker.measure(true)
        precondition(model.scoreRaw(context: prefix, candidates: ["他", "她", "它"]) != nil)
        precondition(model.scoreRaw(context: prefix, candidates: ["去", "我", "有"]) != nil)
        precondition(NeuralReranker.measurements.calls == 1)
        guard let reused = model.scoreRaw(context: prefix + "更新", candidates: choices) else { throw CocoaError(.fileReadCorruptFile) }
        // MLX uses different attention kernels for a full prompt and an incremental branch.
        precondition(NeuralReranker.measurements.reusedInputs == 1 && fresh.count == reused.count)
        precondition(zip(fresh, reused).allSatisfy { abs($0 - $1) < 0.1 })
        NeuralReranker.discardCachedScores()

        // The second block starts inside a candidate. It must still see the first block's ancestors.
        let long = "甲乙丙丁戊己庚辛壬癸".map { String(repeating: String($0), count: 32) }
        NeuralReranker.measure(true)
        guard let batch = model.scoreRaw(context: "", candidates: long) else { throw CocoaError(.fileReadCorruptFile) }
        precondition(NeuralReranker.measurements.calls == 2 && NeuralReranker.measurements.reusedInputs == 1)
        let separate = long.compactMap { model.scoreRaw(context: "", candidates: [$0])?.first }
        precondition(batch.count == long.count && separate.count == long.count)
        precondition(zip(batch, separate).allSatisfy { abs($0 - $1) < 0.1 })
        NeuralReranker.measure(false)

        // Alternate candidate counts and shared prefix lengths.
        // Compare every logit with a fresh allocation, including during a purge.
        let cases: [(String, [String])] = [
            ("", ["邮箱", "油箱"]),
            ("帮我把", ["油箱", "邮箱", "幽香", "有想"]),
            ("请核对数学", ["公式", "公示", "共识"]),
            (String(repeating: "明天见", count: 30), ["想", "像", "向"]),
            (String(repeating: "参考资料和数据", count: 42), ["文件", "文档"])
        ]
        @Sendable func scores(_ index: Int) -> [UInt32]? {
            let (context, words) = cases[index]
            return model.scoreRaw(context: context, candidates: words)?.map(\.bitPattern)
        }
        let expected = try cases.indices.map { index in
            NeuralReranker.releaseScratch()
            guard let result = scores(index) else { throw CocoaError(.fileReadCorruptFile) }
            return result
        }
        NeuralReranker.releaseScratch()
        NeuralReranker.measure(true)
        for index in [0, 1, 2, 0, 3, 2, 3] { precondition(scores(index) == expected[index]) }
        // Evict just the last distribution. The long prefix still exists for branched queries.
        precondition(model.scoreRaw(context: "", candidates: ["他", "她"]) != nil)
        precondition(scores(3) == expected[3])
        NeuralReranker.releaseScratch()
        precondition(scores(0) == expected[0])
        NeuralReranker.measure(false)
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            if i.isMultiple(of: 7) { NeuralReranker.releaseScratch() }
            let index = i % cases.count
            precondition(scores(index) == expected[index])
        }
    }
}
