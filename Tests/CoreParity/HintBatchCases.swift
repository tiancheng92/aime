import Foundation

enum HintBatchCases {
    /// Compare both operations on mixed pages with the independent SQLite lookup path.
    static func verify(resources: URL, snapshots: [[String]]) throws {
        let table = try Data(contentsOf: resources.appendingPathComponent("pinyin-readings.bin"), options: .mappedIfSafe)
        var mask = 0, count = 0
        var requests = [NativeHints.Request]()
        var expected = [String?]()
        func checkPage() {
            guard !requests.isEmpty else { return }
            var actual = [String?](repeating: "reserved", count: expected.count)
            precondition(NativeHints.batch(requests, mask: mask, table: table, annotations: &actual),
                         "Invalid batch for mask \(mask)")
            if let i = expected.indices.first(where: { expected[$0] != actual[$0] }) {
                fatalError("Hint mismatch at \(i) for mask \(mask), \(requests[i / 3 * 2])")
            }
            count += requests.count
            requests.removeAll(keepingCapacity: true)
            expected.removeAll(keepingCapacity: true)
        }

        for row in snapshots where row.first == "hint" {
            let word = row[1], input = row[2]
            guard let rowMask = Int(row[3]), (0...2047).contains(rowMask), (1...8).contains(word.count),
                  word.unicodeScalars.allSatisfy(\.properties.isIdeographic),
                  (1...192).contains(input.utf8.count), input.utf8.allSatisfy({ (97...122).contains($0) }) else { continue }
            if rowMask != mask || requests.count == 90 { checkPage() }
            mask = rowMask
            // Leave a protected slot before each pair to detect index drift.
            expected.append("reserved")
            for i in 4...5 {
                requests.append(.init(index: expected.count, word: word, input: input, force: i == 5))
                expected.append(row[i] == "<nil>" ? nil : row[i])
            }
        }
        checkPage()
        precondition(count > 49_000)
        let request = NativeHints.Request(index: 0, word: "角色", input: "jiaose", force: false)
        var result: [String?] = ["reserved"]
        precondition(!NativeHints.batch([request], mask: 0, table: table.prefix(64), annotations: &result))
        precondition(result == ["reserved"])
        let hints = PinyinCorrectionHints(databaseURL: resources.appendingPathComponent("pinyin-readings.sqlite3"))
        let before = PinyinCorrectionHints.auditQueries
        hints.annotate([request], mask: 0, annotations: &result)
        precondition(result == ["jué sè"] && PinyinCorrectionHints.auditQueries == before)
        print("M14 批量注音与 SQLite 逐词结果一致，共 \(count) 项")
    }
}
