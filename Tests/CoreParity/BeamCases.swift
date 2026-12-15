import Foundation

enum BeamCases {
    private typealias Expected = (token: Int, parent: Int, score: Float)

    // Full stable sorts provide an independent reference for both bounded Rust selections.
    private static func reference(_ rows: [DecoderSearch.Row], keep: Int, eos: Int, first: Bool) -> [Expected] {
        var finished = [Expected](), active = [Expected]()
        for (parent, row) in rows.enumerated() {
            let local = row.ids.filter { !first || $0 != eos }
                .filter { row.scores[$0].isFinite }
                .sorted { row.scores[$0] > row.scores[$1] }
            for id in local.prefix(keep) {
                let pick = (id, parent, row.score + Float(row.scores[id]))
                if id == eos { finished.append(pick) } else { active.append(pick) }
            }
        }
        return finished + active.sorted { $0.score > $1.score }.prefix(keep)
    }

    /// Count complete search steps, including steps that produce no picks.
    @discardableResult
    static func verify() -> Int {
        let width = 32_000
        var scores = [Float16](repeating: .nan, count: 8 * width)
        var count = 0
        #if AIME_BEAM_AUDIT
        let before = DecoderSearch.calls
        #endif

        func fill(_ parent: Int, _ entries: [(Int, Float16)]) -> [Int] {
            for (token, value) in entries { scores[parent * width + token] = value }
            return entries.map { $0.0 }
        }

        @discardableResult
        func check(_ ids: [[Int]], parents: [Float] = [0], keep: Int = 8, eos: Int = 1,
                   first: Bool = false, expected: [Expected]? = nil) -> Int {
            let step = count
            count += 1
            return scores.withUnsafeBufferPointer { buffer in
                let base = buffer.baseAddress!
                let rows = ids.indices.map { i in
                    DecoderSearch.Row(scores: base + i * width, ids: ids[i], score: parents[i])
                }
                let baseline = reference(rows, keep: keep, eos: eos, first: first)
                let actual = DecoderSearch.select(rows, keep: keep, eos: eos, first: first)
                guard actual.count == baseline.count, expected == nil || expected?.count == actual.count else {
                    fatalError("Beam step \(step) returned \(actual.count) picks, reference returned \(baseline.count)")
                }
                for (i, pick) in actual.enumerated() {
                    guard pick.token == baseline[i].token, pick.parent == baseline[i].parent,
                          pick.score.bitPattern == baseline[i].score.bitPattern else {
                        fatalError("Beam mismatch at step \(step), pick \(i): \(pick) vs \(baseline[i])")
                    }
                    if let goal = expected?[i] {
                        guard pick.token == goal.token, pick.parent == goal.parent,
                              pick.score.bitPattern == goal.score.bitPattern else {
                            fatalError("Unexpected pick at step \(step), pick \(i): \(pick) vs \(goal)")
                        }
                    }
                }
                return actual.count
            }
        }

        check([[]], expected: [])
        // Duplicate allowed IDs may outnumber the vocabulary. Every ID still has to be checked.
        scores[7] = -0.5
        check([Array(repeating: 7, count: width + 1)], parents: [-1],
              expected: Array(repeating: (7, 0, -1.5), count: 8))
        let invalid = fill(0, [(0, .infinity), (1, -.infinity), (2, .nan), (3, .signalingNaN)])
        check([invalid], expected: [])
        // At a tie the first eight entries survive. EOS uses one local slot
        // except on the first step, where it is skipped before ranking.
        let tied = [8, 1, 3, 5, 2, 7, 6, 9, 4, 10]
        for token in tied { scores[token] = 0 }
        check([tied], expected: [1, 8, 3, 5, 2, 7, 6, 9].map { ($0, 0, 0) })
        check([tied], first: true, expected: [8, 3, 5, 2, 7, 6, 9, 4].map { ($0, 0, 0) })
        // Finished picks follow parent order, even with duplicate EOS and
        // a higher-scoring later parent. Active ties retain their row order.
        let a = fill(0, [(8, 0), (1, -4), (4, 0), (3, 1), (3, 1), (1, -4)])
        let b = fill(1, [(1, 0), (7, 0), (9, -1), (2, 0), (5, -2)])
        check([a, b], parents: [-2, -1], expected: [
            (1, 0, -6), (1, 0, -6), (1, 1, -1),
            (3, 0, -1), (3, 0, -1), (7, 1, -1), (2, 1, -1),
            (8, 0, -2), (4, 0, -2), (9, 1, -2), (5, 1, -3)
        ])
        let small = Float(bitPattern: 0x3380_0000) // 2^-24, the smallest positive binary16 subnormal
        let edge = fill(0, [(4, -Float16.zero), (0, 0), (6, .leastNonzeroMagnitude), (12, -.infinity),
                            (31_999, -.leastNonzeroMagnitude), (9, .nan), (11, .infinity), (13, 65_504), (14, -65_504)])
        check([edge], parents: [-Float.zero], expected: [
            (13, 0, 65_504), (6, 0, small), (4, 0, -Float.zero), (0, 0, 0),
            (31_999, 0, -small), (14, 0, -65_504)
        ])
        // Distinct local scores round to one Float32 total. Sorting the
        // accumulated scores directly in allowed-ID order would invert 2/3.
        let x = fill(0, [(2, -1), (3, 0)])
        let y = fill(1, [(4, 0)])
        let large: Float = -33_554_432
        check([x, y], parents: [large, large], expected: [(3, 0, large), (2, 0, large), (4, 1, large)])

        // Make every parent competitive and scatter repeated tokens around each cutoff.
        var groups = [[Int]]()
        for parent in 0..<8 {
            let tokens = (0..<91).map { ($0 * 11_117 + parent * 419) % width }
            for (i, token) in tokens.enumerated() {
                scores[parent * width + token] = Float16((i * 23 + parent) % 11 - 5) / 8
            }
            scores[parent * width + 31_999] = 1
            groups.append([31_999] + tokens + Array(tokens.prefix(7)))
        }
        for n in 1...8 {
            let rows = Array(groups.prefix(n))
            let parents = (0..<n).map { -Float($0 % 3) / 8 }
            for keep in [8, 16, 24] {
                for first in [false, true] {
                    check(rows, parents: parents, keep: keep, eos: 31_999, first: first)
                }
            }
        }
        let eosOnly = [[Int]](repeating: [Int](repeating: 31_999, count: 25), count: 8)
        let allFinished: [Expected] = (0..<8).flatMap { parent in
            Array(repeating: (31_999, parent, Float(1)), count: 24)
        }
        check(eosOnly, parents: [Float](repeating: 0, count: 8), keep: 24, eos: 31_999, expected: allFinished)
        check(eosOnly, parents: [Float](repeating: 0, count: 8), keep: 24, eos: 31_999, first: true, expected: [])

        #if AIME_BEAM_BENCH
        // Groups of eight expose every finite value in the output, including
        // low-scoring and negative values that never reach a full-vocabulary top K.
        let group = Array(0..<8)
        var finite = 0
        for start in stride(from: 0, to: 65_536, by: 8) {
            for i in group { scores[i] = Float16(bitPattern: UInt16(start + i)) }
            finite += check([group], parents: [-Float.zero], eos: 31_999)
        }
        precondition(finite == 63_488)
        for i in scores.indices {
            scores[i] = Float16(bitPattern: UInt16(truncatingIfNeeded: i * 40_503 + 7_351))
        }
        let full = [[Int]](repeating: Array(0..<width), count: 8)
        for keep in [8, 16, 24] {
            check(full, parents: [0, -1, -2, -3, -4, -5, -6, -7], keep: keep)
        }
        #endif
        #if AIME_BEAM_AUDIT
        let calls = DecoderSearch.calls
        precondition(calls[1] == before[1] && calls[0] == before[0] + count)
        #endif
        return count
    }
}
