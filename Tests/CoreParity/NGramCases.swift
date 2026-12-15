import Foundation

#if AIME_NGRAM_BENCH
@main
#endif
enum NGramCases {
    #if AIME_NGRAM_BENCH
    static func main() throws {
        let count = try verify(resources: URL(fileURLWithPath: CommandLine.arguments[1]))
        #if AIME_NGRAM_AUDIT
        let calls = ZhiyiNGramTable.calls
        #else
        let calls = [Int]()
        #endif
        let result: [String: Any] = ["checks": [count], "calls": calls]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
    }
    #endif

    /// Count the individual Float16 bit patterns compared, including zero padding.
    @discardableResult
    static func verify(resources: URL) throws -> Int {
        let url = resources.appendingPathComponent("zhiyi_ngram.bin")
        guard let table = ZhiyiNGramTable(url: url), table.rows == 1_000_003 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        file.withUnsafeBytes { bytes in
            let size = bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            precondition(Int(size) == table.vocabSize)
            for i in 0..<table.vocabSize {
                let id = bytes.loadUnaligned(fromByteOffset: 12 + i * 4, as: Int32.self)
                precondition(table.oldID(for: Int32(i)) == Int64(id))
            }
        }
        // Fixed vectors from signed 64-bit wrapping arithmetic with arithmetic right shifts.
        precondition(ZhiyiNGramTable.noneID == -7 && table.oldID(for: -1) == -7)
        precondition(table.oldID(for: Int32(table.vocabSize)) == -7)
        precondition(table.referenceHash(salt: 1, 2, 108) == 745_824)
        precondition(table.referenceHash(salt: 2, -7, 2, 108) == 959_230)
        precondition(table.referenceHash(salt: 11, -2_147_483_648, 2_147_483_647) == 150_648)
        precondition(table.referenceHash(salt: 12, 2_147_483_647, -2_147_483_648, -1) == 351_373)
        precondition(table.referenceHash(salt: 13, -7, -7) == 932_980)
        precondition(table.referenceHash(salt: 14, 2, -7) == 449_109)

        var count = checkSequences(table)
        count += checkRows(table, [0, 1_000_002, 0, 961, 745_824, 959_230, 961])
        #if AIME_NGRAM_BENCH
        for start in stride(from: 0, to: table.rows, by: 4096) {
            count += checkRows(table, (start..<min(start + 4096, table.rows)).map { Int32($0) })
        }
        #endif
        checkInvalidRequests(table)
        count += try checkFixtures()
        #if AIME_NGRAM_AUDIT
        let calls = ZhiyiNGramTable.calls
        precondition(calls.count == 4 && calls[3] == 0)
        precondition(calls.prefix(3).allSatisfy { $0 > 0 })
        #endif
        return count
    }

    private static func checkSequences(_ table: ZhiyiNGramTable) -> Int {
        let v = Int32(table.vocabSize)
        let sample: [Int32] = [2, 0, 1, v - 1, v, -1, .min, .max, 3, 4, 5, 6, 16, 217, 511]
        var count = 0
        func check(_ length: Int, _ prefix: Int, _ markers: [Int32], padded: Bool = true) {
            let ids = (0..<length).map { sample[$0 % sample.count] }
            let bucket = padded ? (length + 31) / 32 * 32 : length
            let old = ids.map { table.oldID(for: $0) }
            let c1 = old[prefix - 2], c2 = prefix > 2 ? old[prefix - 3] : -7
            let c3 = prefix > 3 ? old[prefix - 4] : -7
            var expected = [Float16](repeating: 0, count: bucket * 128)
            expected.withUnsafeMutableBufferPointer { buffer in
                func write(_ position: Int, _ a: Int64, _ b: Int64) {
                    let base = buffer.baseAddress! + position * 128
                    table.writeRow(table.referenceHash(salt: 1, b, old[position]), to: base)
                    table.writeRow(table.referenceHash(salt: 2, a, b, old[position]), to: base + 64)
                }
                for p in 1..<(prefix - 1) {
                    write(p, p >= 2 ? old[p - 2] : -7, old[p - 1])
                }
                // A malformed first marker disables the entire candidate span.
                // Valid later markers reset history even when not in sorted order.
                let starts = markers.prefix(12).map { Int($0) }
                if let first = starts.first, (0..<(length - 1)).contains(first) {
                    var a = c2, b = c1
                    for p in first..<(length - 1) {
                        if starts.contains(p) { a = c2; b = c1 }
                        write(p, a, b)
                        a = b
                        b = old[p]
                    }
                }
            }
            count += compare(expected) { table.writeTokens(ids, prefix: prefix, markers: markers, to: $0) }
            let extra = [table.referenceHash(salt: 11, c2, c1), table.referenceHash(salt: 12, c3, c2, c1),
                         table.referenceHash(salt: 13, -7, -7), table.referenceHash(salt: 14, c1, -7)]
            count += compare(reference(table, extra)) { table.writeExtra(ids, prefix: prefix, to: $0) }
        }
        check(2, 2, [])
        check(3, 2, [0], padded: false)
        check(7, 2, [2, 3, 5])
        check(11, 3, [5, 8], padded: false)
        for markers: [Int32] in [[], [-1, 3], [15, 3], [16], [.max, 2], [0, 1, 1, 2],
                                [4, 8, 5, 5, .min, .max, 15], [2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]] {
            check(16, 7, markers)
        }
        for length in [31, 32, 33, 63, 64, 65, 95, 96, 127, 128, 159, 160, 191, 192, 223, 224, 255, 256] {
            check(length, length, [])
            check(length, length / 2, [Int32(length / 2 + 3), Int32(length - 5), Int32(length - 2)])
        }
        return count
    }

    private static func reference(_ table: ZhiyiNGramTable, _ rows: [Int]) -> [Float16] {
        var values = [Float16](repeating: 0, count: rows.count * 64)
        values.withUnsafeMutableBufferPointer { buffer in
            for (i, row) in rows.enumerated() {
                table.writeRow(row, to: buffer.baseAddress! + i * 64)
            }
        }
        return values
    }

    private static func checkRows(_ table: ZhiyiNGramTable, _ rows: [Int32]) -> Int {
        compare(reference(table, rows.map { Int($0) })) { table.writeRows(rows, to: $0) }
    }

    private static func compare(_ expected: [Float16], write: (UnsafeMutableBufferPointer<Float16>) -> Bool) -> Int {
        let sentinel = Float16(bitPattern: 0x7e55)
        var actual = [Float16](repeating: sentinel, count: expected.count + 2)
        let ok = actual.withUnsafeMutableBufferPointer {
            write(UnsafeMutableBufferPointer(rebasing: $0[1..<(expected.count + 1)]))
        }
        precondition(ok && actual[0].bitPattern == sentinel.bitPattern && actual.last!.bitPattern == sentinel.bitPattern)
        for i in expected.indices where expected[i].bitPattern != actual[i + 1].bitPattern {
            fatalError("N-gram mismatch at \(i) of \(expected.count): \(expected[i].bitPattern) vs \(actual[i + 1].bitPattern)")
        }
        return expected.count
    }

    private static func checkInvalidRequests(_ table: ZhiyiNGramTable) {
        func reject(_ size: Int, _ write: (UnsafeMutableBufferPointer<Float16>) -> Bool) {
            var out = [Float16](repeating: -19, count: size)
            let ok = out.withUnsafeMutableBufferPointer { write($0) }
            precondition(!ok && out.allSatisfy { $0 == -19 })
        }
        for (length, prefix) in [(0, 0), (1, 1), (3, 1), (3, 4), (257, 2)] {
            let ids = [Int32](repeating: 1, count: length)
            reject(256 * 128) { table.writeTokens(ids, prefix: prefix, markers: [], to: $0) }
            reject(256) { table.writeExtra(ids, prefix: prefix, to: $0) }
        }
        for size in [256, 383, 385, 257 * 128] {
            reject(size) { table.writeTokens([2, 4, 1], prefix: 2, markers: [], to: $0) }
        }
        for size in [255, 257] { reject(size) { table.writeExtra([2, 1], prefix: 2, to: $0) } }
        for rows: [Int32] in [[], [0, -1], [0, Int32(table.rows)], [Int32](repeating: 0, count: 4097)] {
            reject(rows.count * 64) { table.writeRows(rows, to: $0) }
        }
        reject(63) { table.writeRows([0], to: $0) }
    }

    private static func checkFixtures() throws -> Int {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.bin")
        let map: [Int32] = [.min, -7, -1, 0, 1, 123_456, .max]
        var values = (0..<(16 * 256 * 4)).map { Float($0 - 8192) / 64 }
        values[0] = -Float.zero
        values[1] = Float(Float16.leastNonzeroMagnitude)
        values[2] = Float(Float16.greatestFiniteMagnitude)
        func data(_ rows: UInt32, _ ids: [Int32], _ values: [Float]) -> Data {
            var bytes = Data("ZYNG".utf8)
            [rows, UInt32(ids.count)].withUnsafeBytes { bytes.append(contentsOf: $0) }
            ids.withUnsafeBytes { bytes.append(contentsOf: $0) }
            values.withUnsafeBytes { bytes.append(contentsOf: $0) }
            for row in 0..<Int(rows) {
                for part in 0..<16 { bytes.append(UInt8(truncatingIfNeeded: row + part * 17)) }
            }
            return bytes
        }
        func reject(_ bytes: Data) throws {
            try bytes.write(to: url, options: .atomic)
            precondition(ZhiyiNGramTable(url: url) == nil)
        }
        let valid = data(257, map, values)
        try reject(Data(valid.prefix(11)))
        try reject(Data(valid.dropLast()))
        try reject(valid + Data([0]))
        var bad = valid
        bad[0] = 0
        try reject(bad)
        try reject(data(0, map, values))
        try reject(data(1, [], values))
        for invalid: Float in [.nan, .infinity, -.infinity, 65_505, -65_505, .greatestFiniteMagnitude] {
            var copy = values
            copy[copy.count - 1] = invalid
            try reject(data(1, map, copy))
        }
        try valid.write(to: url, options: .atomic)
        guard let table = ZhiyiNGramTable(url: url) else { throw CocoaError(.fileReadCorruptFile) }
        for i in map.indices { precondition(table.oldID(for: Int32(i)) == Int64(map[i])) }
        let first = reference(table, [0])
        for i in 0..<4 { precondition(first[i].bitPattern == Float16(values[i]).bitPattern) }
        var count = checkRows(table, [0, 255, 256, 0])
        count += checkSequences(table)
        try data(1, [-1], values).write(to: url, options: .atomic)
        guard let tiny = ZhiyiNGramTable(url: url) else { throw CocoaError(.fileReadCorruptFile) }
        count += checkRows(tiny, [0])
        count += checkSequences(tiny)
        return count
    }
}

// Independent signed hashes and PQ expansion are only linked into parity tests.
private extension ZhiyiNGramTable {
    static var noneID: Int64 { -7 }

    func oldID(for tokenID: Int32) -> Int64 {
        guard (0..<vocabSize).contains(Int(tokenID)) else { return Self.noneID }
        return Int64(idmap[Int(tokenID)])
    }

    func referenceHash(salt: Int64, _ tokens: Int64...) -> Int {
        var x = salt &* 0x9E37_79B1 &+ 12345
        for token in tokens {
            x = (x ^ (token &+ 1)) &* 0x100_0000_01B3
            x ^= x >> 29
        }
        let mod = x % Int64(rows)
        return Int(mod < 0 ? mod + Int64(rows) : mod)
    }

    // Compute directly from Float32 values in the original file, independently
    // of the Float16 codebook and the Rust descriptor used by production.
    func writeRow(_ row: Int, to dst: UnsafeMutablePointer<Float16>) {
        mapped.withUnsafeBytes { raw in
            let books = 12 + 4 * vocabSize
            for block in 0..<16 {
                let code = Int(raw[books + 65536 + row * 16 + block])
                for part in 0..<4 {
                    let index = (block * 256 + code) * 4 + part
                    dst[block * 4 + part] = Float16(raw.loadUnaligned(fromByteOffset: books + 4 * index, as: Float.self))
                }
            }
        }
    }
}
