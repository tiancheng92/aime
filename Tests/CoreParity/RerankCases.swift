import Foundation

enum RerankCases {
    private static func reference(_ logits: [Float], hasContext: Bool) -> [Int]? {
        guard logits.count >= 2, hasContext || logits.max()! - logits[0] >= 1.5 else { return nil }
        let prior: Float = hasContext ? 0.35 : 0.45
        let order = logits.indices.sorted { logits[$0] - prior * Float($0) > logits[$1] - prior * Float($1) }
        return order.elementsEqual(logits.indices) ? nil : order
    }

    @discardableResult
    static func verify() -> Int {
        for length in [0, 1, 9, 10, 11] {
            let spelling = String(repeating: "a", count: length)
            for context in [false, true] {
                precondition(CandidateReranking.shouldScore(spelling: spelling, hasContext: context)
                             == (length > 0 && (context || length >= 10)))
            }
        }

        let margin: Float = 1.5
        let prior: Float = 0.35
        var count = 0
        func compare(_ logits: [Float], _ context: Bool, _ expected: [Int]? = nil, exact: Bool = false) {
            let baseline = reference(logits, hasContext: context)
            let actual = CandidateReranking.order(logits, hasContext: context)
            precondition(actual == baseline && (!exact || actual == expected), "Rerank mismatch at row \(count)")
            count += 1
        }
        compare([], true, nil, exact: true)
        compare([0], false, nil, exact: true)
        compare([0, margin.nextDown], false, nil, exact: true)
        compare([0, margin], false, [1, 0], exact: true)
        compare([0, margin.nextUp], false, [1, 0], exact: true)
        compare([0, prior, 2 * prior, 3], true, [3, 0, 1, 2], exact: true)
        compare([0, prior.nextUp], true, [1, 0], exact: true)
        compare([2, -4, 3], false, nil, exact: true)
        compare([2, -4, 3], true, [2, 0, 1], exact: true)
        compare([-.greatestFiniteMagnitude, .greatestFiniteMagnitude], false, [1, 0], exact: true)
        compare(Array((0...12).map(Float.init)), true)

        compare(Array((0..<256).map(Float.init)), false)
        precondition(CandidateReranking.order(Array(repeating: 0, count: 257), hasContext: true) == nil)

        var seed: UInt64 = 0x20261214
        for n in 2...12 {
            for hasContext in [false, true] {
                let penalty: Float = hasContext ? 0.35 : 0.45
                for row in 0..<1024 {
                    let logits: [Float] = (0..<n).map { i in
                        seed = seed &* 6364136223846793005 &+ 1
                        if row % 3 == 0 { return penalty * Float(i) + Float((seed >> 32) % 3) }
                        if row % 3 == 1 { return Float(Int32(truncatingIfNeeded: seed >> 32)) / 268435456 }
                        return Float(Int(seed >> 60) - 8) / 4
                    }
                    compare(logits, hasContext)
                }
            }
        }
        #if AIME_RERANK_AUDIT
        let calls = CandidateReranking.calls
        precondition(calls[0] > 0 && calls[1] > 0 && calls[2] == 0)
        #endif
        for bad in [Float.nan, .infinity, -.infinity] {
            compare([0, bad], false)
            compare([bad, 2, 1], true)
        }
        #if AIME_RERANK_AUDIT
        precondition(CandidateReranking.calls[2] == 0)
        #endif
        return count
    }
}
