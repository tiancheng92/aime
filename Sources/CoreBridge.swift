import Foundation
import CAimeCore
#if AIME_CORE_CHECK
import Synchronization

enum TypoAudit {
    private static let probes = Mutex(0)
    static func record() { probes.withLock { $0 += 1 } }
    static func verify() {
        let count = probes.withLock { $0 }
        precondition(count > 0, "No typo probes")
        FileHandle.standardError.write(Data("M01 probes=\(count)\n".utf8))
    }
}
#endif

/// The opaque index is immutable. Swift holds the only owning reference, and
/// each concurrent caller borrows it only for the duration of one probe.
final class NativeTypoIndex: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer

    convenience init?(codes: some Collection<String>) {
        var bytes = [UInt8]()
        bytes.reserveCapacity(codes.count * 10)
        for code in codes {
            bytes.append(contentsOf: code.utf8)
            bytes.append(10)
        }
        self.init(serializedCodes: Data(bytes))
    }

    init?(serializedCodes bytes: Data) {
        guard aime_core_abi_version() == 1, MemoryLayout<AimeTypoHit>.stride == 24,
              let index = bytes.withUnsafeBytes({ raw in
                  aime_typo_create(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
              }) else { return nil }
        handle = index
    }

    deinit { aime_typo_free(handle) }

    /// Publish only a fully validated batch. Invalid requests leave the index usable.
    func probe(_ input: ArraySlice<UInt8>, valid: Bool,
               consume: (UnsafeBufferPointer<UInt8>, Int) -> Void) -> Bool {
        func query(_ output: UnsafeMutableBufferPointer<AimeTypoHit>) -> Int {
            let n = input.withUnsafeBufferPointer {
                Int(aime_typo_probe(handle, $0.baseAddress, $0.count, valid ? 1 : 0,
                                    output.baseAddress, output.count))
            }
            guard n >= 0 else { return n }
            guard n <= output.count else { return -4 }
            for i in 0..<n {
                let length = Int(output[i].length)
                let weight = output[i].multiplier
                guard (1...22).contains(length), abs(length - input.count) <= 1,
                      weight == 1 || (weight == 3 && length == input.count) || (weight == 4 && length == input.count - 1),
                      withUnsafeBytes(of: output[i].code, { $0.prefix(length).allSatisfy { (97...122).contains($0) } })
                else { return -4 }
            }
            for i in 0..<n {
                let hit = output[i]
                withUnsafeBytes(of: hit.code) { raw in
                    consume(UnsafeBufferPointer(start: raw.bindMemory(to: UInt8.self).baseAddress,
                                                count: Int(hit.length)), Int(hit.multiplier))
                }
            }
            return n
        }
        var status = withUnsafeTemporaryAllocation(of: AimeTypoHit.self, capacity: 64, query)
        if status == -2 {
            // The common buffer can be too small for dense dictionaries. The ABI
            // leaves it untouched. Retry once with room for all possible edits.
            let maximum = 21 * (1 + 6 + 3) + 22 * 26
            status = withUnsafeTemporaryAllocation(of: AimeTypoHit.self, capacity: maximum, query)
        }
        return status >= 0
    }
}

#if canImport(CRime)
import CRime

/// One Rust-owned set spanning every batch of the current Rime iterator.
final class NativeCandidateRows {
    private let handle: UnsafeMutableRawPointer

    init?(excluding words: some Collection<String>, batch: Int) {
        // Rust reads CRime's descriptors in place, without a second row array.
        guard MemoryLayout<AIRimeRow>.stride == 32, MemoryLayout<AIRimeRow>.alignment == 8,
              MemoryLayout<AIRimeRow>.offset(of: \.offset) == 0,
              MemoryLayout<AIRimeRow>.offset(of: \.length) == 8,
              MemoryLayout<AIRimeRow>.offset(of: \.suffix_length) == 16,
              MemoryLayout<AIRimeRow>.offset(of: \.index) == 24 else { return nil }
        var bytes = [UInt8](), ends = [Int]()
        if !words.isEmpty {
            bytes.reserveCapacity(words.count * 8)
            ends.reserveCapacity(words.count)
            for word in words {
                bytes.append(contentsOf: word.utf8)
                ends.append(bytes.count)
            }
        }
        guard let filter = aime_rows_create(bytes, bytes.count, ends, ends.count, batch) else { return nil }
        handle = filter
    }

    deinit { aime_rows_free(handle) }

    func select(_ rows: UnsafeMutableBufferPointer<AIRimeRow>, count: Int, from storage: AIRimeBuffer,
                consume: (Int) -> Void) -> Bool {
        guard count > 0 else { return true }
        let last = rows[count - 1]
        // Only the initialized prefix up to the final word is readable.
        let used = last.offset + last.length
        guard used <= storage.capacity else { return false }
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: count) { positions in
            let n = Int(aime_rows_select(handle, storage.bytes, used, rows.baseAddress, count,
                                         positions.baseAddress, count))
            guard n >= 0, n <= count else { return false }
            var previous = -1
            for i in 0..<n {
                let index = Int(positions[i])
                guard index > previous, index < count else { return false }
                previous = index
                consume(index)
            }
            return true
        }
    }
}
#endif
