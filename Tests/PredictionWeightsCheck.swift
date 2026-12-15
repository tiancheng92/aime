import Foundation
import SQLite3

@main
enum PredictionWeightsCheck {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let path = root.appendingPathComponent("prediction-words.sqlite3").path
        var handle: OpaquePointer?
        precondition(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        guard let table = PredictionWeights(resources: root) else { fatalError("预测词频索引无效") }
        var rows: OpaquePointer?
        precondition(sqlite3_prepare_v2(handle, "SELECT term,weight FROM words", -1, &rows, nil) == SQLITE_OK)
        defer { sqlite3_finalize(rows) }
        var terms = [String](), expected = [UInt32](), count = 0
        func check() {
            precondition(table.lookup(terms) == expected)
            terms.removeAll(keepingCapacity: true)
            expected.removeAll(keepingCapacity: true)
        }
        var state = sqlite3_step(rows)
        while state == SQLITE_ROW {
            terms.append(String(cString: sqlite3_column_text(rows, 0)))
            expected.append(UInt32(sqlite3_column_int64(rows, 1)))
            count += 1
            if terms.count == 48 { check() }
            state = sqlite3_step(rows)
        }
        check()
        precondition(state == SQLITE_DONE && count >= 10_000)
        let mixed = table.lookup(["今天", "鿿鿿鿿鿿鿿鿿", "今天"])!
        precondition(mixed[0] > 0 && mixed[1] == 0 && mixed[0] == mixed[2])
        precondition(table.lookup(["", "ABC", "𠮷野", "这是一个很长的词语", "1", "a\0b", "👋"]) == Array(repeating: 0, count: 7))
        let scored: [(String, Float)] = [("未知", -1), ("常见", -1.1)]
        precondition(OfflineInput.rank(scored, weights: [0, 2000]).first == "常见")
        precondition(OfflineInput.rank(scored, weights: nil).first == "未知")

        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        precondition(PredictionWeights(resources: temp) == nil)
        var broken = try Data(contentsOf: root.appendingPathComponent("prediction-words.bin"))
        broken[16] ^= 1
        try broken.write(to: temp.appendingPathComponent("prediction-words.bin"))
        precondition(PredictionWeights(resources: temp) == nil)
        print("M17 预测词频与随包词库逐条一致，共 \(count) 条。缺表、损坏和未收录检查通过。")

        guard CommandLine.arguments.contains("--bench") else { return }
        var stmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(handle, "SELECT weight FROM words WHERE term=?", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let sample = ["看看", "旅游", "旅行", "看电视", "游泳", "今天", "我们", "回家", "上班", "工作", "怎么", "很好",
                      "下班", "很高兴", "什么", "中文输入法", "没有", "你们", "一起", "明天", "天气", "吃饭", "这个", "没有这个词条"]
        for size in [14, 48] {
            let words = (0..<size).map { sample[$0 % sample.count] }
            func sqlite() -> [UInt32] {
                words.map {
                    defer { sqlite3_reset(stmt) }
                    sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    return sqlite3_step(stmt) == SQLITE_ROW ? UInt32(sqlite3_column_int64(stmt, 0)) : 0
                }
            }
            let reference = sqlite()
            var times = [[UInt64](), [UInt64]()]
            for i in 0..<1020 {
                for variant in [i % 2, 1 - i % 2] {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = variant == 0 ? sqlite() : table.lookup(words)
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    precondition(result == reference)
                    if i >= 20 { times[variant].append(elapsed) }
                }
            }
            print("预测词频 \(size) 项，SQLite 和 Rust 中位数及 P95（纳秒）", times.map { let sorted = $0.sorted(); return [sorted[499], sorted[949]] })
        }
    }
}
