import Foundation
import SQLite3

/// Build only in the staging application's copy of the professional lexicons.
enum DomainMixedCompiler {
    // Oversize future rows retain their original reading and use the Swift parser.
    private static func layout(_ word: MixedDomainWord) -> [UInt8]? {
        let text = word.term.utf8
        guard text.count <= 255, word.boundaries.count <= 255,
              word.boundaries.allSatisfy({ $0 <= 255 }) else { return nil }
        var bytes: [UInt8] = [word.hasSpokenSymbol ? 1 : 0, UInt8(word.boundaries.count)]
        bytes += word.boundaries.sorted().map(UInt8.init)
        for run in word.runs {
            bytes.append(UInt8(text.distance(from: text.startIndex, to: run.text.lowerBound)))
            bytes.append(UInt8(text.distance(from: text.startIndex, to: run.text.upperBound)))
            bytes.append(UInt8(run.code.lowerBound))
            bytes.append(UInt8(run.code.upperBound))
        }
        return bytes
    }

    @discardableResult
    static func prepare(in resources: URL) throws -> Int {
        let url = resources.appendingPathComponent("domain-lexicons.sqlite3")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            throw CocoaError(.fileWriteUnknown)
        }
        func check(_ rc: Int32, expected: Int32 = SQLITE_OK) throws {
            guard rc == expected else { throw PinyinDataError(String(cString: sqlite3_errmsg(db))) }
        }
        func statement(_ sql: String) throws -> OpaquePointer {
            var stmt: OpaquePointer?
            try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
            guard let stmt else { throw CocoaError(.fileReadCorruptFile) }
            return stmt
        }
        try check(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil))
        var committed = false
        defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        try check(sqlite3_exec(db, """
            CREATE INDEX IF NOT EXISTS aime_domain_weight_v1 ON terms(domain,weight DESC,term);
            DROP TABLE IF EXISTS aime_names_v1;
            CREATE TABLE aime_names_v1(
              domain TEXT NOT NULL, name TEXT NOT NULL, ordinal INTEGER NOT NULL,
              PRIMARY KEY(domain,name)
            ) WITHOUT ROWID;
            DROP TABLE IF EXISTS aime_mixed_v1;
            CREATE TABLE aime_mixed_v1(
              prefix TEXT NOT NULL, ordinal INTEGER NOT NULL, domain TEXT NOT NULL, code TEXT NOT NULL,
              term TEXT NOT NULL, reading TEXT NOT NULL, layout BLOB, PRIMARY KEY(prefix,ordinal)
            ) WITHOUT ROWID;
            """, nil, nil, nil))
        // Restrict the same ordered query as the legacy loader to all lowercase codes.
        let rows = try statement(PinyinLexicon.mixedSourceSQL)
        defer { sqlite3_finalize(rows) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        // Include standalone Latin names, even if there is no mixed-word layout.
        let names = try statement("SELECT domain,term FROM terms WHERE term GLOB '*[A-Za-z]*' ORDER BY code,domain,term,reading")
        let writeName = try statement("INSERT OR IGNORE INTO aime_names_v1 VALUES(?,?,?)")
        defer { sqlite3_finalize(names); sqlite3_finalize(writeName) }
        var ordinal = 0
        while true {
            let rc = sqlite3_step(names)
            if rc == SQLITE_DONE { break }
            try check(rc, expected: SQLITE_ROW)
            for name in PinyinLexicon.latinParts(of: String(cString: sqlite3_column_text(names, 1))) {
                try check(sqlite3_reset(writeName))
                try check(sqlite3_bind_value(writeName, 1, sqlite3_column_value(names, 0)))
                try check(sqlite3_bind_text(writeName, 2, name, -1, transient))
                try check(sqlite3_bind_int64(writeName, 3, Int64(ordinal)))
                try check(sqlite3_step(writeName), expected: SQLITE_DONE)
                ordinal += 1
            }
        }
        try check(sqlite3_bind_text(rows, 1, "a", -1, transient))
        try check(sqlite3_bind_text(rows, 2, "{", -1, transient))
        let insert = try statement("INSERT INTO aime_mixed_v1 VALUES(substr(?2,1,3), ?5, ?1, ?2, ?3, ?4, ?6)")
        defer { sqlite3_finalize(insert) }
        var count = 0
        while true {
            let rc = sqlite3_step(rows)
            if rc == SQLITE_DONE { break }
            try check(rc, expected: SQLITE_ROW)
            let term = String(cString: sqlite3_column_text(rows, 2))
            let reading = String(cString: sqlite3_column_text(rows, 3))
            guard let word = MixedDomainWord(term: term, reading: reading) else { continue }
            try check(sqlite3_reset(insert))
            for i: Int32 in 0..<4 {
                try check(sqlite3_bind_value(insert, i + 1, sqlite3_column_value(rows, i)))
            }
            try check(sqlite3_bind_int64(insert, 5, Int64(count)))
            if let bytes = layout(word) {
                try bytes.withUnsafeBytes {
                    try check(sqlite3_bind_blob(insert, 6, $0.baseAddress, Int32($0.count), transient))
                }
            } else {
                try check(sqlite3_bind_null(insert, 6))
            }
            try check(sqlite3_step(insert), expected: SQLITE_DONE)
            count += 1
        }
        try check(sqlite3_exec(db, "COMMIT", nil, nil, nil))
        committed = true
        try check(sqlite3_exec(db, "VACUUM", nil, nil, nil))
        return count
    }
}
