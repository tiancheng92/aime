import Foundation
import CAimeCore
#if AIME_RERANK_AUDIT
import Synchronization
#endif

/// The engine has already filtered out partial, personal and protected entries.
/// A nil permutation means the original order stands.
enum CandidateReranking {
    static func shouldScore(spelling: String, hasContext: Bool) -> Bool {
        !spelling.isEmpty && (hasContext || spelling.count >= 10)
    }

    static func order(_ logits: [Float], hasContext: Bool) -> [Int]? {
        // The model supplies at most 12 slots. An ABI index can address up to 256.
        guard (2...256).contains(logits.count) else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: logits.count) { out in
            let status = logits.withUnsafeBufferPointer { scores in
                aime_rerank(scores.baseAddress, scores.count, hasContext ? 1 : 0, out.baseAddress, out.count)
            }
            #if AIME_RERANK_AUDIT
            audit.withLock { $0[status < 0 ? 2 : status == 0 ? 0 : 1] += 1 }
            #endif
            guard status == logits.count, out.allSatisfy({ $0 < logits.count }) else { return nil }
            return out.map(Int.init)
        }
    }

    #if AIME_RERANK_AUDIT
    private static let audit = Mutex([0, 0, 0])
    static var calls: [Int] { audit.withLock { $0 } }
    #endif
}

/// The engine owns source priority and deduplication. Swift retains the live
/// Rime ordinals and suffixes and receives only indices into these four groups.
enum NativeLocalMenu {
    struct Selection {
        let layout: AimeMenuLayout
        let order: [UInt32]
        let longest: Int
    }

    static func merge(base: [String], importedPrefix: Int, explicit: [String], mixed: [(String, String)],
                      terms: [String], input: String, limit: Int, importedEnglish: Bool,
                      completeFirst: Bool, noLocalWord: Bool) -> Selection? {
        let explicitEnd = base.count + explicit.count
        let mixedEnd = explicitEnd + mixed.count
        let count = mixedEnd + terms.count + 1
        guard count <= Int32.max, limit > 0 else { return nil }
        let layout = AimeMenuLayout(imported_prefix: importedPrefix, base_end: base.count,
                                    explicit_end: explicitEnd, mixed_end: mixedEnd,
                                    flags: (importedEnglish ? 1 : 0) | (completeFirst ? 2 : 0) | (noLocalWord ? 4 : 0))
        var packet = Packet(count: count)
        guard packet.append(base), packet.append(explicit), packet.append(mixed.lazy.map { $0.0 }),
              packet.append(terms), packet.append(input) else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: min(count, limit)) { out in
            var longest = 0
            let n = Int(aime_menu_merge(packet.bytes, packet.bytes.count, packet.ends, count, layout, limit,
                                        out.baseAddress, out.count, &longest))
            guard (0...out.count).contains(n), out.prefix(n).allSatisfy({ $0 < count }) else { return nil }
            return Selection(layout: layout, order: Array(out.prefix(n)), longest: longest)
        }
    }

    private struct Packet {
        var bytes = [UInt8]()
        var ends = [UInt32]()

        init(count: Int) {
            bytes.reserveCapacity(count * 9)
            ends.reserveCapacity(count)
        }

        mutating func append(_ text: String) -> Bool {
            guard text.utf8.count <= Int(UInt32.max) - bytes.count else { return false }
            bytes.append(contentsOf: text.utf8)
            ends.append(UInt32(bytes.count))
            return true
        }

        mutating func append(_ rows: some Sequence<String>) -> Bool {
            for text in rows {
                guard append(text) else { return false }
            }
            return true
        }
    }

    // Borrow the coverage closure only for the synchronous Rust call. It runs
    // on the engine thread and never for rows eliminated by the menu limit.
    private typealias Coverage = (Int) -> Bool
    private static let covered: AimeMenuCoverage = { context, index in
        guard let check = context?.assumingMemoryBound(to: Coverage?.self).pointee else { return 0 }
        return check(index) ? 1 : 0
    }

    static func expand(base: [String], extras: [String], input: String, limit: Int, pinFirst: Bool = false,
                       owners: [UInt32] = [], coverage: ((Int) -> Bool)? = nil) -> [Int32]? {
        let count = base.count + extras.count + 1
        guard count <= Int32.max, limit > 0, coverage == nil || owners.count == extras.count else { return nil }
        var packet = Packet(count: count)
        guard packet.append(base), packet.append(extras), packet.append(input) else { return nil }
        let mode: UInt32 = coverage != nil ? 2 : (pinFirst ? 0 : 1)
        var check = coverage
        return withUnsafeTemporaryAllocation(of: Int32.self, capacity: min(count, limit)) { out in
            let n = withUnsafeMutablePointer(to: &check) { context in
                Int(aime_menu_expand(packet.bytes, packet.bytes.count, packet.ends, count, base.count,
                                     limit, mode, owners, covered, context, out.baseAddress, out.count))
            }
            guard (0...out.count).contains(n), out.prefix(n).allSatisfy({
                $0 < 0 ? mode == 2 && Int(~$0) < base.count : Int($0) < count - 1
            }) else { return nil }
            return Array(out.prefix(n))
        }
    }
}
