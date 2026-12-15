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
        // Alternate candidate counts, padding, prefix lengths and input shapes.
        // Compare every logit with a fresh allocation, including during a purge.
        let cases: [(String, [Int32], [String])] = [
            ("", [], ["邮箱", "油箱"]),
            ("帮我把", [1, 2], ["油箱", "邮箱", "幽香", "有想"]),
            ("请核对数学", [], ["公式", "公示", "共识"]),
            (String(repeating: "明天见", count: 30), [1], ["想", "像", "向"]),
            (String(repeating: "参考资料和数据", count: 42), [], ["文件", "文档"])
        ]
        @Sendable func scores(_ index: Int) -> [UInt32]? {
            let (context, slots, words) = cases[index]
            return model.scoreRaw(context: context, unitSlots: slots, candidates: words)?.map(\.bitPattern)
        }
        let expected = try cases.indices.map { index in
            NeuralReranker.releaseScratch()
            guard let result = scores(index) else { throw CocoaError(.fileReadCorruptFile) }
            return result
        }
        NeuralReranker.releaseScratch()
        NeuralReranker.measure(true)
        for index in [0, 1, 2, 0] { precondition(scores(index) == expected[index]) }
        precondition(NeuralReranker.measurements.reusedInputs == 3)
        NeuralReranker.releaseScratch()
        precondition(scores(0) == expected[0] && NeuralReranker.measurements.reusedInputs == 3)
        NeuralReranker.measure(false)
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            if i.isMultiple(of: 7) { NeuralReranker.releaseScratch() }
            let index = i % cases.count
            precondition(scores(index) == expected[index])
        }
    }
}
