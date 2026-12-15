import CAimeCore
import Foundation
#if AIME_SHUANGPIN_AUDIT
import Synchronization
#endif

/// The Swift loader already resolves alternate readings. Project those
/// results into one fixed table for this exact decoder, with no global handle.
struct NativeShuangpin: Sendable {
    private let slots: [UInt64]

    init?(_ standard: [String: String], _ swaps: [String: String], _ prefixes: [String: String]) {
        guard aime_core_abi_version() == 1 else { return nil }
        var table = [UInt64](repeating: 0, count: 27 * 28)
        func key(_ b: UInt8) -> Int? {
            if b == 59 { return 26 }
            return (97...122).contains(b) ? Int(b - 97) : nil
        }
        func fill(_ map: [String: String], kind: UInt64) -> Bool {
            for (code, reading) in map {
                let pair = code.utf8, bytes = reading.utf8
                guard pair.count == (kind == 3 ? 1 : 2),
                      let first = key(pair.first!), let second = key(pair.last!),
                      bytes.count <= 6, !bytes.isEmpty || kind == 3 else { return false }
                var word = (kind << 56) | (UInt64(bytes.count) << 48)
                for (offset, byte) in bytes.enumerated() {
                    guard (97...122).contains(byte) else { return false }
                    word |= UInt64(byte) << (offset * 8)
                }
                table[first * 28 + (kind == 3 ? 27 : second)] = word
            }
            return true
        }
        // A standard pair wins even when a custom table also lists it as a swap.
        guard fill(swaps, kind: 2), fill(standard, kind: 1), fill(prefixes, kind: 3) else { return nil }
        slots = table
    }

    private func query<T>(_ input: String, _ work: (UnsafePointer<UInt64>, UnsafeBufferPointer<UInt8>) -> T?) -> T? {
        guard (1...Int(AIME_SHUANGPIN_MAX_KEYS)).contains(input.utf8.count) else { return nil }
        var keys = input
        return slots.withUnsafeBufferPointer { table in
            keys.withUTF8 { bytes in work(table.baseAddress!, bytes) }
        }
    }

    func decode(_ input: String) -> ShuangpinDecoding? {
        if input.isEmpty { return ShuangpinDecoding(syllables: []) }
        return query(input) { table, bytes in
            // A single key must be followed by a separator or end of input.
            let capacity = (bytes.count + 1) / 2
            return withUnsafeTemporaryAllocation(of: AimeShuangpinUnit.self, capacity: capacity) { units in
                let count = aime_shuangpin_decode_units(table, bytes.baseAddress, bytes.count, units.baseAddress, capacity)
                #if AIME_SHUANGPIN_AUDIT
                ShuangpinAudit.record(.decode, count)
                #endif
                guard count >= 0, count <= capacity else { return nil }
                var result = [ShuangpinSyllable]()
                result.reserveCapacity(Int(count))
                for unit in units.prefix(Int(count)) {
                    let slot = Int(unit.slot), start = Int(unit.start)
                    let partial = unit.kind == 3, end = start + (partial ? 1 : 2)
                    guard slot < slots.count, end <= bytes.count, (1...3).contains(unit.kind) else { return nil }
                    var word = table[slot].littleEndian
                    let reading = withUnsafeBytes(of: &word) { data in
                        String(decoding: data.prefix(Int(data[6])), as: UTF8.self)
                    }
                    result.append(ShuangpinSyllable(pinyin: reading, range: start..<end,
                                                    swapped: unit.kind == 2, partial: partial))
                }
                return ShuangpinDecoding(syllables: result)
            }
        }
    }

    func pinyin(_ input: String, completeOnly: Bool) -> String? {
        if input.isEmpty { return "" }
        return query(input) { table, bytes in
            let capacity = ((bytes.count + 1) / 2) * 6
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { buffer in
                let count = aime_shuangpin_pinyin(table, bytes.baseAddress, bytes.count, completeOnly ? 1 : 0,
                                                  buffer.baseAddress, capacity)
                #if AIME_SHUANGPIN_AUDIT
                ShuangpinAudit.record(completeOnly ? .complete : .pinyin, count)
                #endif
                guard count >= 0, count <= capacity else { return nil }
                return String(decoding: buffer.prefix(Int(count)), as: UTF8.self)
            }
        }
    }

    func rawSuffix(_ input: String, _ rest: String) -> String? {
        if input.isEmpty { return rest.isEmpty ? "" : nil }
        guard rest.utf8.count <= Int32.max, rest.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        var suffix = rest
        return query(input) { table, bytes in
            let start = suffix.withUTF8 { tail in
                aime_shuangpin_suffix(table, bytes.baseAddress, bytes.count, tail.baseAddress, tail.count)
            }
            #if AIME_SHUANGPIN_AUDIT
            ShuangpinAudit.record(.suffix, start)
            #endif
            guard start >= 0, start <= bytes.count else { return nil }
            return String(decoding: bytes.dropFirst(Int(start)), as: UTF8.self)
        }
    }
}

#if AIME_SHUANGPIN_AUDIT
// Separate executable only. No locks or counters in the timing or app builds.
enum ShuangpinAudit {
    enum Path: Int { case decode, pinyin, complete, suffix, miss, error }
    private static let counts = Mutex([Int](repeating: 0, count: 6))
    static func record(_ path: Path, _ status: Int32) {
        counts.withLock {
            $0[path.rawValue] += 1
            if status < 0 { $0[(status == -4 ? Path.miss : .error).rawValue] += 1 }
        }
    }
    static var totals: [Int] { counts.withLock { $0 } }
}
#endif
