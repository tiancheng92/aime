import CAimeCore
import Foundation
#if AIME_SPELLING_AUDIT
import Synchronization
#endif

enum SpellingBridge {
    private static let compatible = aime_core_abi_version() == 1

    static func canonical(_ code: String, mask: Int) -> String? {
        guard compatible, (1...2047).contains(mask), (1...Int(Int32.max)).contains(code.utf8.count) else { return nil }
        var input = code
        return input.withUTF8 { bytes in
            var count: Int32 = 0
            let result = String(unsafeUninitializedCapacity: bytes.count) { out in
                count = aime_fuzzy_canonical(bytes.baseAddress, bytes.count, UInt32(mask), out.baseAddress, out.count)
                guard count > 0, count <= bytes.count else { return 0 }
                return Int(count)
            }
            return count > 0 && count <= bytes.count ? result : nil
        }
    }
}

/// The immutable native trie owns a copy of this exact syllable snapshot.
/// Destruction is deferred until the last reader releases the Swift owner.
final class NativeSyllableIndex: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer

    init?(syllables: Set<Substring>) {
        guard !syllables.isEmpty, aime_core_abi_version() == 1 else { return nil }
        var rows = [UInt8]()
        rows.reserveCapacity(syllables.count * 5)
        for word in syllables {
            let bytes = word.utf8
            guard (1...6).contains(bytes.count), bytes.allSatisfy({ (97...122).contains($0) }) else { return nil }
            rows.append(contentsOf: bytes)
            rows.append(10)
        }
        guard let index = rows.withUnsafeBufferPointer({ aime_edges_create($0.baseAddress, $0.count) }) else { return nil }
        handle = index
    }

    deinit { aime_edges_free(handle) }

    func withHandle<T>(_ action: (UnsafeRawPointer) -> T) -> T {
        withExtendedLifetime(self) { action(handle) }
    }

    func split(_ code: String, count: Int) -> [String]? {
        guard (2...32).contains(count), (count...count * 6).contains(code.utf8.count) else { return nil }
        var code = code
        return code.withUTF8 { bytes in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { ends in
                guard aime_syllable_split(handle, bytes.baseAddress, bytes.count, ends.baseAddress, count) == count else { return nil }
                var syllables = [String]()
                syllables.reserveCapacity(count)
                var start = 0
                for offset in ends {
                    let end = Int(offset)
                    guard start < end, end <= bytes.count else { return nil }
                    syllables.append(String(decoding: bytes[start..<end], as: UTF8.self))
                    start = end
                }
                return start == bytes.count ? syllables : nil
            }
        }
    }

    /// Boundary probes need just the last prefix flag. Borrow the substring
    /// for the FFI call and consume the flag before the scratch buffer expires.
    func covers(_ text: Substring) -> Bool {
        var text = text
        return text.withUTF8 { input in
            withEdges(input) { buffer, n in buffer[n - 1] != 0 } ?? false
        }
    }

    func edges(_ bytes: [UInt8]) -> (prefix: [Bool], suffix: [Bool])? {
        bytes.withUnsafeBufferPointer { input in
            withEdges(input) { buffer, n in
                (buffer.prefix(n).map { $0 != 0 }, buffer.suffix(n).map { $0 != 0 })
            }
        }
    }

    private func withEdges<T>(_ input: UnsafeBufferPointer<UInt8>,
                              _ consume: (UnsafeMutableBufferPointer<UInt8>, Int) -> T) -> T? {
        guard (1..<Int(Int32.max)).contains(input.count) else { return nil }
        let n = input.count + 1
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 2 * n) { buffer in
            let count = aime_syllable_edges(handle, input.baseAddress, input.count, buffer.baseAddress,
                                            buffer.baseAddress! + n, n)
            guard count == n else { return nil }
            return consume(buffer, n)
        }
    }
}

#if AIME_SPELLING_AUDIT
// Compiled only in the parity driver. Keep counter contention out of timings.
enum SpellingAudit {
    private static let counts = Mutex((edges: 0, fuzzy: 0))
    static func edges() { counts.withLock { $0.edges += 1 } }
    static func fuzzy() { counts.withLock { $0.fuzzy += 1 } }
    static var totals: (edges: Int, fuzzy: Int) { counts.withLock { $0 } }
}
#endif
