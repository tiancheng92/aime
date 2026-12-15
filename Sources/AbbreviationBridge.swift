import CAimeCore
import Foundation
#if AIME_CORE_CHECK
import Synchronization

enum AbbreviationAudit {
    private static let totals = Mutex(["build": 0, "lookup": 0, "failed": 0, "batch": 0, "retry": 0])
    static var counts: [String: Int] { totals.withLock { $0 } }
    static func record(_ action: String) { totals.withLock { $0[action, default: 0] += 1 } }
}
#endif

/// One keyboard layout on one personal lexicon snapshot. IDs refer to the
/// original entry order, even after a learn moves an entry up the ranked list.
final class NativeAbbreviationIndex {
    private typealias Entry = PinyinLexicon.PersonalWordIndex.Entry
    private let slots: [Entry]
    private let handle: UnsafeMutableRawPointer
    private let originalRank: UInt64

    struct Hit {
        let start: Int
        let words: [PinyinWord]
    }

    init?(source: PinyinLexicon.PersonalWordIndex, syllables: Set<Substring>, decoder: ShuangpinDecoder?) {
        guard aime_core_abi_version() == 1, source.entries.count <= Int32.max, !syllables.isEmpty else { return nil }
        // The syllable set also includes readings the layout cannot type. Keep
        // these for longest-first splitting, then reject any unmappable unit.
        func packed(_ string: some StringProtocol) -> UInt32? {
            var result: UInt32 = 0
            for byte in string.utf8 {
                guard byte == 59 || (97...122).contains(byte) else { return nil }
                result = result << 5 | UInt32(byte == 59 ? 27 : byte - 96)
            }
            return result
        }
        var readings = [UInt32](), keys = [UInt32]()
        for syllable in syllables where (1...6).contains(syllable.utf8.count) {
            guard let reading = packed(syllable) else { return nil }
            readings.append(reading)
            if let decoder {
                if let pair = decoder.keys(for: String(syllable)) {
                    guard pair.utf8.count == 2, let code = packed(pair) else { return nil }
                    keys.append(code)
                } else { keys.append(0) }
            } else { keys.append(reading) }
        }
        let entries = source.entries
        var bytes = [UInt8](), offsets: [UInt32] = [0], counts = [UInt8]()
        bytes.reserveCapacity(entries.count * 12)
        offsets.reserveCapacity(entries.count + 1)
        counts.reserveCapacity(entries.count)
        for entry in entries {
            let word = entry.word
            let count = word.text.count
            if (2...12).contains(count), (count...count * 6).contains(entry.codeLen),
               word.text.unicodeScalars.allSatisfy(\.properties.isIdeographic) {
                guard entry.codeLen <= Int(UInt32.max) - bytes.count else { return nil }
                bytes.append(contentsOf: word.code.utf8)
                counts.append(UInt8(count))
            } else { counts.append(0) }
            offsets.append(UInt32(bytes.count))
        }
        guard let result = aime_abbr_create(bytes, bytes.count, offsets, offsets.count, counts,
                                             readings, keys, readings.count) else { return nil }
        handle = result
        slots = entries
        originalRank = source.rankRevision
        #if AIME_CORE_CHECK
        AbbreviationAudit.record("build")
        #endif
    }

    deinit { aime_abbr_free(handle) }

    /// A miss is a hit at the end of the input. nil indicates an invalid response.
    func longest(_ keys: [UInt8], starts: ArraySlice<UInt32>, rank: UInt64, limit: Int) -> Hit? {
        let miss = Hit(start: keys.count, words: [])
        guard !starts.isEmpty, !slots.isEmpty, limit > 0 else { return miss }
        let rerank = rank != originalRank
        var start = UInt32.max
        func query(_ output: UnsafeMutableBufferPointer<UInt32>) -> Int {
            starts.withUnsafeBufferPointer {
                Int(aime_abbr_lookup(handle, keys, keys.count, $0.baseAddress, $0.count, &start,
                                     output.baseAddress, output.count, rerank ? 1 : 0))
            }
        }
        #if AIME_CORE_CHECK
        AbbreviationAudit.record("lookup")
        if starts.count > 1 { AbbreviationAudit.record("batch") }
        #endif
        let capacity = min(slots.count, rerank ? 32 : limit)
        func collect(_ ids: UnsafeBufferPointer<UInt32>) -> Hit? {
            var best = [Entry]()
            best.reserveCapacity(min(ids.count, limit))
            var previous: UInt32?
            for id in ids {
                guard id < slots.count, previous == nil || id > previous! else { return nil }
                previous = id
                let entry = slots[Int(id)]
                if !rerank { best.append(entry); continue }
                // Only the top few are needed, even for thousands of identical abbreviations.
                if best.count == limit {
                    if !entry.precedes(best[limit - 1]) { continue }
                    best.removeLast()
                }
                best.insert(entry, at: best.firstIndex { entry.precedes($0) } ?? best.count)
            }
            return Hit(start: Int(start), words: best.map(\.word))
        }
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: capacity) { small in
            let n = query(small)
            if n == 0 { return miss }
            guard n > 0, n <= slots.count, starts.contains(start) else { return nil }
            if n <= capacity { return collect(UnsafeBufferPointer(rebasing: small.prefix(n))) }
            guard rerank else { return nil }
            #if AIME_CORE_CHECK
            AbbreviationAudit.record("retry")
            #endif
            let first = start
            var ids = [UInt32](repeating: 0, count: n)
            guard ids.withUnsafeMutableBufferPointer({ query($0) }) == n, start == first else { return nil }
            return ids.withUnsafeBufferPointer(collect)
        }
    }
}
