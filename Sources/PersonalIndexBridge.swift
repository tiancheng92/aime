import Foundation
import CAimeCore

enum PersonalLookup: UInt8 {
    case exact, completions, prefixes
}

#if AIME_CORE_CHECK
import Synchronization

enum PersonalIndexAudit {
    private static let counts = Mutex([Int](repeating: 0, count: 3))

    static func record(_ mode: PersonalLookup) {
        counts.withLock { $0[Int(mode.rawValue)] += 1 }
    }

    static func verify() {
        let values = counts.withLock { $0 }
        precondition(values.contains { $0 > 0 }, "No personal word queries")
        let fields = zip(["exact", "completions", "prefixes"], values).map { "\($0)=\($1)" }.joined(separator: " ")
        FileHandle.standardError.write(Data("M05 \(fields)\n".utf8))
    }
}
#endif

/// Immutable Rust-owned storage. All output is copied and bounds-checked before use.
final class NativePersonalIndex: @unchecked Sendable {
    fileprivate let handle: UnsafeMutableRawPointer
    private let count: Int

    let mask: Int

    convenience init?(entries: [Entry]) {
        self.init(codes: entries.lazy.map(\.word.code))
    }

    fileprivate init?<Codes: Collection>(codes: Codes) where Codes.Element == String {
        mask = 0
        guard aime_core_abi_version() == 1, codes.count <= Int32.max else { return nil }
        var bytes = [UInt8]()
        var offsets: [UInt32] = [0]
        offsets.reserveCapacity(codes.count + 1)
        bytes.reserveCapacity(codes.count * 10)
        for code in codes {
            guard !code.isEmpty, code.utf8.count <= Int(UInt32.max) - bytes.count else { return nil }
            bytes.append(contentsOf: code.utf8)
            offsets.append(UInt32(bytes.count))
        }
        let result = bytes.withUnsafeBufferPointer { buffer in
            offsets.withUnsafeBufferPointer {
                aime_personal_create(buffer.baseAddress, buffer.count, $0.baseAddress, $0.count)
            }
        }
        guard let result else { return nil }
        count = codes.count
        handle = result
    }

    init?(deriving raw: NativePersonalIndex, mask: Int) {
        guard (1...2047).contains(mask),
              let result = withExtendedLifetime(raw, { aime_personal_derive(raw.handle, UInt32(mask)) }) else { return nil }
        self.mask = mask
        count = raw.count
        handle = result
    }

    deinit { aime_personal_free(handle) }

    typealias Entry = PinyinLexicon.PersonalWordIndex.Entry

    struct Tail {
        let start: Int
        let entry: Entry
        let group: Int
        var word: PinyinWord { entry.word }
        let leads: Bool
    }

    /// Full pinyin uses implicit suffix starts. Shuangpin decodes once, with
    /// offsets into that spelling parallel to the eligible raw key positions.
    func tails(spelling: [UInt8], offsets: [UInt32], complete: Bool, fuzzy: NativePersonalIndex?,
               slots: [Entry], changes: PinyinLexicon.PersonalWordIndex.Changes, rerank: Bool) -> [Tail]? {
        guard slots.count == count, !spelling.isEmpty, spelling.count <= Int32.max else { return nil }
        let starts = offsets.isEmpty ? max(0, spelling.count - 2) : offsets.count
        var result = [Tail]()
        var first = 0, matchedStarts = 0
        // Only Swift has the word text and live use counts. Distinct readings
        // can spell the same word: retain the first code before ranking by use.
        func collect(_ buffer: UnsafeMutableBufferPointer<AimePersonalTail>) -> Bool {
            var rows = buffer
            guard rows.allSatisfy({ $0.start >= first && $0.start < starts && $0.id < count }) else { return false }
            if rerank && rows.count > 1 {
                rows.sort { a, b in
                    if a.start != b.start { return a.start < b.start }
                    if a.group != b.group { return a.group < b.group }
                    return changes.ranked(slots[Int(a.id)]).precedes(changes.ranked(slots[Int(b.id)]))
                }
            }
            var i = 0
            while i < rows.count {
                let start = Int(rows[i].start)
                var exact = [(entry: Entry, group: Int)]()
                var more = [(entry: Entry, missing: Int)]()
                var seen = Set<String>()
                while i < rows.count, rows[i].start == start {
                    let row = rows[i]
                    i += 1
                    guard let entry = changes.current(slots[Int(row.id)]) else { continue }
                    if row.group < 2 {
                        if exact.count < 2, !exact.contains(where: { $0.entry.word.text == entry.word.text }) {
                            exact.append((entry, Int(row.group)))
                        }
                    } else if entry.word.text.count >= 2, seen.insert(entry.word.text).inserted {
                        // The caller only needs the two most frequent completions.
                        if more.count == 2 {
                            guard entry.precedes(more[1].entry) else { continue }
                            more.removeLast()
                        }
                        let at = more.first.map { entry.precedes($0.entry) ? 0 : 1 } ?? 0
                        more.insert((entry, Int(row.missing)), at: at)
                    }
                }
                let before = result.count
                for (entry, group) in exact where entry.word.text.count >= 2 {
                    result.append(Tail(start: start, entry: entry, group: group, leads: entry.word.text.count >= 3))
                }
                let length = spelling.count - (offsets.isEmpty ? start : Int(offsets[start]))
                for (entry, missing) in more {
                    let near = missing <= 4 && length >= 2 * missing
                    let leads = near && (start == 0 || entry.word.text.count >= 3)
                    result.append(Tail(start: start, entry: entry, group: 2, leads: leads))
                }
                if result.count > before {
                    matchedStarts += 1
                    if start == 0 || matchedStarts == 3 { break }
                }
            }
            return true
        }
        return withUnsafeTemporaryAllocation(of: AimePersonalTail.self, capacity: 32) { small in
            repeat {
                var page = AimePersonalPage()
                let status = withExtendedLifetime(fuzzy) {
                    aime_personal_tail_page(handle, fuzzy?.handle, spelling, spelling.count, offsets, offsets.count,
                                            complete ? 1 : 0, first, small.baseAddress, small.count, &page)
                }
                guard status == 0 else { return nil }
                defer { if page.rows != nil { aime_personal_tail_free(&page) } }
                if page.count != 0 {
                    guard page.rows != nil || page.count <= small.count,
                          let rows = page.rows ?? small.baseAddress,
                          collect(.init(start: rows, count: Int(page.count))) else { return nil }
                }
                // A whole-input match wins immediately. At most three different
                // heads can be converted, even when every Rime conversion fails.
                if page.next == 0 || result.first?.start == 0 || matchedStarts == 3 { break }
                guard page.next > first, page.next < starts else { return nil }
                first = Int(page.next)
            } while first < starts
            return result
        }
    }

    func matches(for key: String, mode: PersonalLookup, slots: [Entry]) -> [Entry]? {
        guard slots.count == count, !key.isEmpty else { return nil }
        var key = key
        return key.withUTF8 { input in
            func query(_ buffer: UnsafeMutableBufferPointer<UInt32>) -> Int {
                Int(aime_personal_lookup(handle, input.baseAddress, input.count, mode.rawValue,
                                         buffer.baseAddress, buffer.count))
            }
            return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 32) { small in
                let n = query(small)
                guard (0...count).contains(n) else { return nil }
                if n <= small.count {
                    let ids = small.prefix(n)
                    guard ids.allSatisfy({ $0 < count }) else { return nil }
                    return ids.map { slots[Int($0)] }
                }
                var large = [UInt32](repeating: 0, count: n)
                guard large.withUnsafeMutableBufferPointer({ query($0) }) == n,
                      large.allSatisfy({ $0 < count }) else { return nil }
                return large.map { slots[Int($0)] }
            }
        }
    }
}

/// Separate written names from their spoken readings (e.g. K8s / k ba s).
/// Keep original case on the host and pass only normalized keys to Rust.
struct NativeLatinNames {
    private let names: [String]
    private let index: NativePersonalIndex

    init?<Terms: Sequence>(_ terms: Terms) where Terms.Element == String {
        var names = [String](), seen = Set<String>()
        for term in terms where term.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }) {
            for run in term.split(whereSeparator: { !$0.isASCII || !($0.isLetter || $0.isNumber) })
                where (3...32).contains(run.utf8.count) && run.first?.isLetter == true {
                if seen.insert(run.lowercased()).inserted { names.append(String(run)) }
            }
        }
        guard !names.isEmpty, let index = NativePersonalIndex(codes: names.lazy.map { $0.lowercased() }) else { return nil }
        self.names = names
        self.index = index
    }

    static func query(_ input: String, syllables: NativeSyllableIndex, personal: Self?, domains: Self?,
                      digit: Bool = false) -> (names: [PinyinMixedMatch], acceptsDigit: Bool) {
        guard personal != nil || domains != nil, (3...192).contains(input.utf8.count),
              input.utf8.allSatisfy({ $0 < 128 }) else { return ([], false) }
        let bytes = Array(input.lowercased().utf8)
        return withUnsafeTemporaryAllocation(of: AimeLatinHit.self, capacity: digit ? 0 : bytes.count / 3) { hits in
            let count = withExtendedLifetime((personal, domains)) {
                syllables.withHandle {
                    aime_latin_matches($0, personal?.index.handle, domains?.index.handle, bytes, bytes.count,
                                       digit ? 1 : 0, hits.baseAddress, hits.count)
                }
            }
            if digit { return ([], count == 1) }
            guard count > 0, count <= hits.count else { return ([], false) }
            var matches = [PinyinMixedMatch]()
            for hit in hits.prefix(Int(count)) {
                guard hit.start < hit.end, hit.end <= bytes.count, hit.domain <= 1,
                      let names = (hit.domain == 0 ? personal : domains)?.names,
                      names.indices.contains(Int(hit.id)) else { return ([], false) }
                let start = input.utf8.index(input.startIndex, offsetBy: Int(hit.start))
                let end = input.utf8.index(input.startIndex, offsetBy: Int(hit.end))
                let typed = input[start..<end]
                let name = names[Int(hit.id)]
                guard typed.lowercased() == name.lowercased() else { return ([], false) }
                let text = typed.contains(where: \.isUppercase) ? String(typed) : name
                matches.append(PinyinMixedMatch(range: start..<end, text: text))
            }
            return (matches, false)
        }
    }
}
