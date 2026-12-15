import Foundation
import SQLite3

/// Build the same SQLite rows on every run, using a separate writer and one transaction.
/// Row order determines the tie-breaker. The bulk of the corpus has bounded prefix buckets.
enum PersonalCorpus {
    static let mask = 1 << 8 // in/ing
    static let code = "xingquexuan"
    static let fixed: [(String, String, Int)] = [
        (code, "星阙轩", 7), (code, "星雀轩", 7), (code, "星鹊轩", 25),
        ("xinquexuan", "星阙轩", 90), ("xinquexuan", "新阙轩", 90),
        ("xingque", "星阙", 60), ("xingque", "星阙轩", 5), ("xinque", "新阙", 8),
        ("xing", "星", 60), ("xing", "行星", 6),
        ("xingheye", "星河夜", 3), ("xingheyehang", "星河夜航", 5),
        ("xingheyue", "星河月", 4), ("lanxing", "蓝星", 10), ("lanxin", "蓝心", 15)
    ]
    private static let syllables = [
        "an", "bei", "chun", "dong", "fan", "gu", "hai", "jing",
        "ke", "lan", "lin", "ming", "nan", "pan", "qin", "ran",
        "shan", "ting", "wan", "xi", "yin", "yun", "zhi", "cao",
        "di", "feng", "guang", "hong", "jian", "lu", "mu", "nian"
    ]
    private static let glyphs = Array("安北春冬凡谷海景科兰林明南盼琴然山庭晚溪音云知草地风光虹剑路木年")

    static func row(_ i: Int, second: Bool = false) -> (code: String, term: String, uses: Int) {
        if i < fixed.count {
            let (key, term, uses) = fixed[i]
            return (key, second ? "重" + term : term, uses)
        }
        // Odd multiplier permutes the 20 bits used for four syllables without collisions.
        let bits = (i &* 0x9e3779b1 &+ 0x51aa7 &+ (second ? 0x80000 : 0)) & 0xfffff
        var code = "", text = ""
        for shift in [15, 10, 5, 0] {
            let digit = (bits >> shift) & 31
            code += syllables[digit]
            text.append(glyphs[digit])
        }
        return (code, text, (bits >> 5) % 31)
    }

    static func load(_ file: URL, count: Int, second: Bool = false) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(db) }
        guard rc == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        func execute(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        try execute("BEGIN IMMEDIATE")
        if second { try execute("DELETE FROM pinyin_words") }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "INSERT INTO pinyin_words(code,term,uses) VALUES(?,?,?)", -1,
                                 &statement, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        for i in 0..<count {
            let item = row(i, second: second)
            let ok = item.code.withCString { code in
                item.term.withCString { term in
                    defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                    return sqlite3_bind_text(statement, 1, code, -1, nil) == SQLITE_OK
                        && sqlite3_bind_text(statement, 2, term, -1, nil) == SQLITE_OK
                        && sqlite3_bind_int64(statement, 3, Int64(item.uses)) == SQLITE_OK
                        && sqlite3_step(statement) == SQLITE_DONE
                }
            }
            guard ok else { throw CocoaError(.fileWriteUnknown) }
        }
        try execute("COMMIT")
    }
}
