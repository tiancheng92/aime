import CAimeCore
import Foundation
#if AIME_HINTS_AUDIT
import Synchronization
#endif

/// Menu requests borrow the signed reading table for one synchronous call.
/// Individual requests still support the SQLite path used for word learning.
enum NativeHints {
    enum Mode: UInt32 { case match, best, align, compose }
    typealias Reading = PinyinCorrectionHints.Reading
    private static let compatible = aime_core_abi_version() == 1

    struct Request {
        let index: Int
        let word: String
        let input: String
        let force: Bool
    }

    /// Rows retain their original candidate indices. Words, spellings and
    /// returned annotations are UTF-8, each prefixed by its byte length.
    static func batch(_ requests: [Request], mask: Int, table: Data, annotations: inout [String?]) -> Bool {
        guard compatible, (1...256).contains(requests.count), (0...2047).contains(mask) else { return false }
        var size = 0
        for request in requests {
            let word = request.word.utf8, input = request.input.utf8
            guard annotations.indices.contains(request.index), (1...32).contains(word.count),
                  (1...192).contains(input.count) else { return false }
            size += 3 + word.count + input.count
        }
        // A single bounded scratch region, split into non-overlapping input
        // and output slices. Neither pointer escapes the synchronous batch.
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: size + requests.count * 128) { scratch in
            guard let packet = scratch.baseAddress else { return false }
            var cursor = packet
            for request in requests {
                let word = request.word.utf8, input = request.input.utf8
                cursor[0] = UInt8(word.count)
                cursor[1] = UInt8(input.count)
                cursor[2] = request.force ? 1 : 0
                _ = UnsafeMutableBufferPointer(start: cursor + 3, count: word.count).initialize(from: word)
                _ = UnsafeMutableBufferPointer(start: cursor + 3 + word.count, count: input.count).initialize(from: input)
                cursor += 3 + word.count + input.count
            }
            let out = UnsafeMutableBufferPointer(rebasing: scratch[size...])
            let length = table.withUnsafeBytes { bytes in
                Int(aime_hints_batch(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                     packet, size, requests.count, UInt32(mask), out.baseAddress, out.count))
            }
            guard (requests.count...out.count).contains(length) else { return false }
            var pos = 0
            for request in requests {
                guard pos < length else { return false }
                let size = Int(out[pos])
                pos += 1
                guard size <= length - pos else { return false }
                annotations[request.index] = size > 0 ? String(decoding: out[pos..<(pos + size)], as: UTF8.self) : nil
                pos += size
            }
            return pos == length
        }
    }

    static func run<T>(_ mode: Mode, _ input: [UInt8], mask: Int = 0, chars: [Character] = [],
                       count: Int, group: (Int) -> [Reading],
                       result: (Int, UnsafeMutableBufferPointer<UInt16>) -> T) -> T? {
        let aligning = mode == .align
        let limit = aligning ? Int(Int32.max) : 8
        guard compatible, (1...(aligning ? Int(Int32.max) : 192)).contains(input.count),
              (1...limit).contains(count),
              input.allSatisfy({ (97...122).contains($0) }),
              (0...2047).contains(mask) else { return nil }
        var enMask: UInt32 = 0
        for (index, ch) in chars.enumerated() where ch == "嗯" { enMask |= 1 << index }
        var words = 0, syllables = 0
        for i in 0..<count {
            let rows = group(i)
            guard let first = rows.first, (1...8).contains(first.codes.count),
                  rows.count <= Int(UInt16.max) + 1, !aligning || first.codes.count == 1 else { return nil }
            syllables += first.codes.count
            words += 1 + rows.count * (first.codes.count + 1)
            guard words <= (aligning ? Int(Int32.max) : 2048) else { return nil }
        }
        guard syllables <= limit, chars.isEmpty || chars.count == syllables else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: words) { data in
            var pos = 0
            for i in 0..<count {
                let rows = group(i), size = rows[0].codes.count
                data[pos] = UInt64(rows.count << 8 | size)
                pos += 1
                for row in rows {
                    guard row.codes.count == size else { return nil }
                    data[pos] = UInt64(bitPattern: Int64(row.weight))
                    pos += 1
                    for code in row.codes {
                        let bytes = code.utf8
                        guard (1...6).contains(bytes.count) else { return nil }
                        var packed = UInt64(bytes.count) << 48
                        for (offset, byte) in bytes.enumerated() {
                            packed |= UInt64(byte) << (offset * 8)
                        }
                        data[pos] = packed
                        pos += 1
                    }
                }
            }
            return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: count) { indices in
                let status = input.withUnsafeBufferPointer { bytes in
                    aime_hints(mode.rawValue, bytes.baseAddress, bytes.count, UInt32(mask), enMask,
                               data.baseAddress, words, indices.baseAddress, count)
                }
                #if AIME_HINTS_AUDIT
                audit.withLock { $0[status < 0 ? 4 : Int(mode.rawValue)] += 1 }
                #endif
                if mode == .match {
                    guard status == 0 || status == 1 else { return nil }
                } else if status != 0 || mode != .align {
                    guard status == count else { return nil }
                    for i in 0..<count where Int(indices[i]) >= group(i).count { return nil }
                }
                return result(Int(status), indices)
            }
        }
    }

    #if AIME_HINTS_AUDIT
    private static let audit = Mutex([Int](repeating: 0, count: 5))
    static var calls: [Int] { audit.withLock { $0 } }
    #endif
}
