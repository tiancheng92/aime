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
    typealias Entry = PinyinLexicon.PersonalWordIndex.Entry
    private let slots: [Entry]
    private final class Storage {
        let handle: UnsafeMutableRawPointer
        init(_ handle: UnsafeMutableRawPointer) { self.handle = handle }
        deinit { aime_abbr_free(handle) }
    }
    private let storage: Storage
    private let changes: PinyinLexicon.PersonalWordIndex.Changes
    private var delta: NativeAbbreviationIndex?
    private let syllables: Set<Substring>
    private let decoder: ShuangpinDecoder?

    func setDelta(_ snapshot: PinyinLexicon.PersonalWordIndex?) {
        delta = snapshot.flatMap { NativeAbbreviationIndex(source: $0, syllables: syllables, decoder: decoder) }
    }

    struct Hit {
        let start: Int
        let entries: [Entry]
        var words: [PinyinWord] { entries.map(\.word) }
    }

    init(sharing template: NativeAbbreviationIndex, changes: PinyinLexicon.PersonalWordIndex.Changes) {
        slots = template.slots
        storage = template.storage
        self.changes = changes
        syllables = template.syllables
        decoder = template.decoder
    }

    #if AIME_CORE_CHECK
    var sharedStorageID: ObjectIdentifier { ObjectIdentifier(storage) }
    #endif

    init?(source: PinyinLexicon.PersonalWordIndex, syllables: Set<Substring>, decoder: ShuangpinDecoder?) {
        guard aime_core_abi_version() == 1, source.base.count <= Int32.max, !syllables.isEmpty else { return nil }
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
        let entries = source.base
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
        storage = Storage(result)
        slots = entries
        changes = source.changes
        self.syllables = syllables
        self.decoder = decoder
        if let added = source.delta { setDelta(added) }
        #if AIME_CORE_CHECK
        AbbreviationAudit.record("build")
        #endif
    }


    /// A miss is a hit at the end of the input. nil indicates an invalid response.
    func longest(_ keys: [UInt8], starts: ArraySlice<UInt32>, rank: UInt64, limit: Int) -> Hit? {
        var remaining = starts
        while !remaining.isEmpty {
            guard let base = first(keys, starts: remaining, rank: rank, limit: limit) else { return nil }
            let other = delta?.first(keys, starts: remaining, rank: rank, limit: limit)
            let start = min(base.start, other?.start ?? keys.count)
            let a = base.start == start ? base.entries : []
            let b = other?.start == start ? other?.entries ?? [] : []
            if !a.isEmpty || !b.isEmpty || start == keys.count {
                if b.isEmpty { return Hit(start: start, entries: a) }
                if a.isEmpty { return Hit(start: start, entries: b) }
                return Hit(start: start, entries: Array((a + b).sorted { $0.precedes($1) }.prefix(limit)))
            }
            // All matching base IDs at this boundary were deleted.
            remaining = remaining.drop(while: { $0 <= start })
        }
        return Hit(start: keys.count, entries: [])
    }

    private func first(_ keys: [UInt8], starts: ArraySlice<UInt32>, rank: UInt64, limit: Int) -> Hit? {
        let miss = Hit(start: keys.count, entries: [])
        guard !starts.isEmpty, !slots.isEmpty, limit > 0 else { return miss }
        let rerank = rank != 0
        var start = UInt32.max
        func query(_ output: UnsafeMutableBufferPointer<UInt32>) -> Int {
            starts.withUnsafeBufferPointer {
                Int(aime_abbr_lookup(storage.handle, keys, keys.count, $0.baseAddress, $0.count, &start,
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
                guard let entry = changes.current(slots[Int(id)]) else { continue }
                if !rerank { best.append(entry); continue }
                // Only the top few are needed, even for thousands of identical abbreviations.
                if best.count == limit {
                    if !entry.precedes(best[limit - 1]) { continue }
                    best.removeLast()
                }
                best.insert(entry, at: best.firstIndex { entry.precedes($0) } ?? best.count)
            }
            return Hit(start: Int(start), entries: best)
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
