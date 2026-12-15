import Foundation

/// One sample is a batch. Keep the clock and JSON output out of the per-key loop.
@main @MainActor
private enum CorePreedit {
    static func main() throws {
        let session = CompositionBridge()
        let keys = "nihaoshijie".map(String.init)
        let batch = 20_000
        var checks = [Int]()
        var metrics = [[String: Any]]()

        @inline(never) func run(_ count: Int, segmented: Bool) -> Int {
            var checksum = 0
            for _ in 0..<count {
                for key in keys {
                    _ = session.insert(key)
                    checksum += session.candidateInput.utf8.count + session.caret
                }
                if segmented {
                    _ = session.choose("你", remainder: "haoshijie")
                    _ = session.choose("好", remainder: "shijie")
                    _ = session.move(left: true, boundary: 0)
                    _ = session.delete(backward: true)
                    checksum += session.converted.utf8.count + session.spelling.utf8.count + session.caret
                }
                checksum += session.rawInput.utf8.count
                session.reset()
            }
            return checksum
        }

        for segmented in [false, true] {
            // Each key contributes its prefix length twice. Undoing 好
            // restores 你 + haoshijie with the caret just after hao.
            let expected = 2 * (1...keys.count).reduce(0, +) + keys.count
                + (segmented ? "你".utf8.count + "haoshijie".utf8.count + 3 : 0)
            precondition(run(1_000, segmented: segmented) == expected * 1_000)
            var samples = [UInt64]()
            for _ in 0..<10 {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = run(batch, segmented: segmented)
                samples.append(DispatchTime.now().uptimeNanoseconds - start)
                precondition(result == expected * batch && session.rawInput.isEmpty)
                checks.append(result)
            }
            let sorted = samples.sorted()
            let middle = sorted.count / 2
            let median = Double(sorted[middle - 1] + sorted[middle]) / Double(2 * batch)
            metrics.append(["scene": segmented ? "undo" : "insert", "sequences_per_batch": batch,
                            "samples_ns": samples, "n": samples.count,
                            "median_ns_per_sequence": median])
        }
        let data = try JSONSerialization.data(withJSONObject: ["checks": checks, "metrics": metrics])
        FileHandle.standardOutput.write(data)
    }
}
