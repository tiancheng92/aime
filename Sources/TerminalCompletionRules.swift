import Foundation
#if !AIME_TERMINAL_PACK
import CAimeCore
import zlib
#endif

/// Match the bundled catalog in memory. Never invoke a CLI or a shell generator.
enum TerminalCompletionRules {
    struct Item: Decodable, Equatable, Sendable {
        let value: String
        let detail: String
    }

    enum Source: Equatable, Sendable {
        case branches, scripts, directories, paths
    }

    #if !AIME_TERMINAL_PACK
    /// Supplied only by a trusted local shell. Never infer local data from a terminal display.
    struct LocalValues: Sendable {
        var branches: [String] = []
        var scripts: [String] = []
        var directories: [String] = []
        var paths: [String] = []
    }

    static func localSource(beforeCursor: String, afterCursor: String) -> Source? {
        match(beforeCursor, afterCursor)?.source
    }

    /// One immutable parse per shell revision. Keep the matched candidates while
    /// waiting for ZLE or the local filesystem, without caching any prompt text globally.
    struct Request: Sendable {
        private let context: Match?
        private let tail: String
        let pathKind: String?
        var source: Source? { context?.source }

        init(beforeCursor: String, afterCursor: String, offerPaths: Bool = false, fallback: String? = nil) {
            let parsed = match(beforeCursor, afterCursor)
            context = parsed
            tail = parsed == nil || beforeCursor.hasSuffix(" ") ? "" : String(afterCursor.prefix { $0 != " " })
            pathKind = offerPaths ? TerminalCompletionRules.pathKind(beforeCursor, parsed, fallback) : nil
        }

        func menu(local: LocalValues = .init(), arguments: [Item] = [], optionsOnly: Bool = false) -> Menu {
            guard let context else { return merged([], with: arguments, optionsOnly: optionsOnly) }
            return context.menu(local, endingIn: tail, arguments: arguments, optionsOnly: optionsOnly)
        }

        func suggestions(local: LocalValues) -> [Item] { menu(local: local).items }
    }

    static func shellPathKind(beforeCursor: String, fallback: String? = nil) -> String? {
        pathKind(beforeCursor, match(beforeCursor, ""), fallback)
    }

    private static func pathKind(_ beforeCursor: String, _ context: Match?, _ fallback: String?) -> String? {
        // For an unindexed executable the shell sends only the requested type,
        // never its argument text. A known command still needs a positional slot.
        if beforeCursor.isEmpty { return fallback }
        switch context?.pathDecision {
        case 1: return fallback
        case 2: return "files"
        case 3: return "directories"
        default: return nil
        }
    }

    static func optionMenu(beforeCursor: String, arguments: [Item] = []) -> Menu {
        guard beforeCursor.hasSuffix(" ") else { return merged([], with: arguments, optionsOnly: true) }
        // Reuse the ordinary flag matcher, including exclusions and used flags.
        return Request(beforeCursor: beforeCursor + "-", afterCursor: "")
            .menu(arguments: arguments, optionsOnly: true)
    }

    static func optionPage(beforeCursor: String) -> [Item] { optionMenu(beforeCursor: beforeCursor).items }

    // Keep positions in the immutable signed catalog and the original ARGS
    // until a page is drawn. Only ZLE knows the quoted insertion suffix.
    struct Menu: RandomAccessCollection, Sendable {
        private let leading: [Item]
        private let packed: [AimeTerminalItem]
        private let arguments: [Item]
        private let argumentPositions: [UInt32]

        init(items: [Item]) {
            self.init(items: items, packed: [], arguments: [], argumentPositions: [])
        }

        fileprivate init(items: [Item], packed: [AimeTerminalItem], arguments: [Item], argumentPositions: [UInt32]) {
            leading = items
            self.packed = packed
            self.arguments = arguments
            self.argumentPositions = argumentPositions
        }

        var startIndex: Int { 0 }
        var endIndex: Int { leading.count + packed.count + argumentPositions.count }
        subscript(index: Int) -> Item {
            if index < leading.count { return leading[index] }
            let offset = index - leading.count
            if offset < packed.count {
                // Only the process-wide catalog can construct these rows. Both
                // offsets were bounds checked by Rust before being retained.
                return catalog!.decode(packed[offset])
            }
            return arguments[Int(argumentPositions[offset - packed.count]) - 1]
        }

        // Decode contiguous catalog rows under one borrow. A page can
        // cross either boundary between local, catalog and dynamic rows.
        func page(_ range: Range<Int>) -> [Item] {
            precondition(range.lowerBound >= 0 && range.upperBound <= endIndex)
            if range == leading.indices { return leading }
            let start = leading.count, end = start + packed.count
            if range.lowerBound >= start, range.upperBound <= end, !range.isEmpty {
                return catalog!.decode(packed[(range.lowerBound - start)..<(range.upperBound - start)])
            }
            return range.map { self[$0] }
        }

        var items: [Item] { page(indices) }

        func hasSuggestion(_ item: Item) -> Bool {
            leading.contains(item) || (!packed.isEmpty && catalog?.contains(item, in: packed) == true)
        }

        func argumentPosition(at index: Int, in arguments: [Item]) -> Int? {
            guard indices.contains(index), !arguments.isEmpty else { return nil }
            let offset = index - leading.count - packed.count
            if offset >= 0 {
                let position = Int(argumentPositions[offset])
                guard arguments.indices.contains(position - 1), arguments[position - 1] == self[index] else { return nil }
                return position
            }
            return firstPosition(of: self[index], in: arguments)
        }
    }

    static func merging(_ catalog: [Item], with arguments: [Item]) -> [Item] {
        merged(catalog, with: arguments).items
    }

    static func merged(_ catalog: [Item], with arguments: [Item], optionsOnly: Bool = false) -> Menu {
        guard !arguments.isEmpty else { return Menu(items: catalog) }
        // Invalid or oversized input must never leave a selectable partial menu.
        return merge(catalog, arguments, mode: optionsOnly ? 1 : 0) ?? Menu(items: [])
    }

    // Each call borrows a single UTF-8 slab and the cumulative end offsets.
    private static func withFields<T>(count: Int, value: (Int) -> String,
                                      call: (UnsafeBufferPointer<UInt8>, UnsafePointer<UInt32>) -> T) -> T? {
        let size = (0..<count).reduce(0) { $0 + value($1).utf8.count }
        guard size <= 1 << 20 else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: count) { offsets in
            let ends = offsets.baseAddress!
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: size) { bytes in
                var at = 0
                for i in 0..<count {
                    var text = value(i)
                    text.withUTF8 { src in
                        if !src.isEmpty { (bytes.baseAddress! + at).initialize(from: src.baseAddress!, count: src.count) }
                        at += src.count
                    }
                    ends[i] = UInt32(at)
                }
                return call(UnsafeBufferPointer(bytes), ends)
            }
        }
    }

    static func firstPosition(of item: Item, in rows: [Item]) -> Int? {
        guard !rows.isEmpty, rows.count <= 16_448 else { return nil }
        let count = 2 * (rows.count + 1)
        let index = withFields(count: count, value: { i in
            let row = i < 2 ? item : rows[i / 2 - 1]
            return i.isMultiple(of: 2) ? row.value : row.detail
        }) { bytes, ends in
            aime_completion_argument(bytes.baseAddress, bytes.count, ends, count)
        }
        guard let index, index > 0, index <= rows.count else { return nil }
        return Int(index)
    }

    private static func positions(count: Int, capacity: Int, value: (Int) -> String,
                                  call: (UnsafeBufferPointer<UInt8>, UnsafePointer<UInt32>, UnsafeMutablePointer<UInt32>) -> Int32) -> [UInt32]? {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: capacity) { output in
            let out = output.baseAddress!
            let n = withFields(count: count, value: value) { call($0, $1, out) }
            guard let n, n >= 0, Int(n) <= capacity else { return nil }
            var previous: UInt32 = 0
            for i in 0..<Int(n) {
                guard out[i] > previous, out[i] <= capacity else { return nil }
                previous = out[i]
            }
            return Array(UnsafeBufferPointer(start: out, count: Int(n)))
        }
    }

    private static func merge(_ catalog: [Item], _ arguments: [Item], mode: UInt32) -> Menu? {
        guard arguments.count <= 16_384, catalog.count <= 16_384 else { return nil }
        let count = catalog.count + arguments.count
        let indices = positions(count: count, capacity: arguments.count, value: { i in
            i < catalog.count ? catalog[i].value : arguments[i - catalog.count].value
        }) { bytes, ends, out in
            aime_completion_merge(bytes.baseAddress, bytes.count, ends, count, catalog.count, mode, out, arguments.count)
        }
        guard let indices else { return nil }
        return Menu(items: catalog, packed: [], arguments: arguments, argumentPositions: indices)
    }

    static func suggestions(beforeCursor: String, afterCursor: String) -> [Item] {
        suggestions(beforeCursor: beforeCursor, afterCursor: afterCursor, local: LocalValues())
    }

    static func suggestions(beforeCursor: String, afterCursor: String, local: LocalValues) -> [Item] {
        Request(beforeCursor: beforeCursor, afterCursor: afterCursor).suggestions(local: local)
    }

    static func suffix(for item: Item, beforeCursor: String, afterCursor: String) -> String? {
        suffix(for: item, beforeCursor: beforeCursor, afterCursor: afterCursor, local: LocalValues())
    }

    /// The ZLE adapter keeps later arguments private and sends only the current word's tail.
    static func canInsert(beforeCursor: String, afterCursor: String) -> Bool {
        var before = beforeCursor, after = afterCursor
        return before.withUTF8 { a in
            after.withUTF8 { b in
                aime_completion_can_insert(a.baseAddress, a.count, b.baseAddress, b.count) == 1
            }
        }
    }

    static func validSuffix(_ suffix: String) -> Bool {
        var text = suffix
        return text.withUTF8 { aime_completion_valid_suffix($0.baseAddress, $0.count) == 1 }
    }

    /// Return the whole continuation so ZLE can verify the existing tail before inserting the gap.
    static func suffix(for item: Item, beforeCursor: String, afterCursor: String, local: LocalValues) -> String? {
        guard canInsert(beforeCursor: beforeCursor, afterCursor: afterCursor),
              let match = match(beforeCursor, afterCursor),
              match.contains(item, local: local, tail: afterCursor) else { return nil }
        var value = item.value, prefix = match.prefix, tail = afterCursor
        let length = value.withUTF8 { text in
            prefix.withUTF8 { left in
                tail.withUTF8 { right in
                    aime_completion_suffix(text.baseAddress, text.count, left.baseAddress, left.count,
                                           right.baseAddress, right.count)
                }
            }
        }
        guard length > 0, Int(length) == value.utf8.count - prefix.utf8.count else { return nil }
        return String(decoding: value.utf8.suffix(Int(length)), as: UTF8.self)
    }

    private struct Match: Sendable {
        let prefix: String
        let source: Source?
        let allowDash: Bool
        let pathDecision: UInt32
        let packed: [AimeTerminalItem]

        private func localPositions(_ names: [String], tail: String) -> [UInt32]? {
            guard !names.isEmpty, names.count <= 512 else { return nil }
            let flags: UInt32 = (allowDash ? 1 : 0) | (source == .directories ? 2 : 0)
            var left = prefix, right = tail
            return positions(count: names.count, capacity: names.count, value: { names[$0] }) { bytes, ends, out in
                left.withUTF8 { a in
                    right.withUTF8 { b in
                        aime_completion_local(bytes.baseAddress, bytes.count, ends, names.count,
                                              a.baseAddress, a.count, b.baseAddress, b.count,
                                              flags, out, names.count)
                    }
                }
            }
        }

        func contains(_ item: Item, local: LocalValues, tail: String) -> Bool {
            if source == nil { return catalog?.contains(item, in: packed) == true }
            return menu(local, endingIn: tail, arguments: [], optionsOnly: false).hasSuggestion(item)
        }

        func menu(_ local: LocalValues, endingIn tail: String, arguments: [Item], optionsOnly: Bool) -> Menu {
            let names: [String], detail: String
            switch source {
            case .branches: names = local.branches; detail = "本地分支"
            case .scripts: names = local.scripts; detail = "项目脚本"
            case .directories: names = local.directories; detail = "目录"
            case .paths: names = local.paths; detail = "本地路径"
            case nil: names = []; detail = ""
            }
            var result = [Item]()
            if !names.isEmpty {
                guard let positions = localPositions(names, tail: tail) else { return Menu(items: []) }
                result.reserveCapacity(positions.count)
                for position in positions {
                    let name = names[Int(position) - 1]
                    let value = source == .directories && !name.hasSuffix("/") ? name + "/" : name
                    result.append(Item(value: value, detail: detail))
                }
            }
            guard !packed.isEmpty else { return merged(result, with: arguments, optionsOnly: optionsOnly) }
            return catalog?.menu(packed, prefix: prefix, tail: tail, local: result,
                                 arguments: arguments, optionsOnly: optionsOnly) ?? Menu(items: [])
        }
    }

    private struct PackedCatalog: Sendable {
        let bytes: Data
        let capacity: Int

        init?(directory: URL?) {
            guard let url = directory?.appendingPathComponent("terminal.bin"),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  (24...Int(UInt32.max)).contains(data.count) else { return nil }
            // The app signature covers this resource. CRC catches accidental
            // damage before any offsets are used by the matcher.
            let body = data.dropLast(4)
            let checksum = body.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)) }
            guard checksum == data.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: body.count, as: UInt32.self) })
            else { return nil }
            let header = body.withUnsafeBytes { buffer in
                (0..<5).map { buffer.loadUnaligned(fromByteOffset: 4 * $0, as: UInt32.self) }
            }
            guard header[0] == 0x31315441, header[1] == body.count,
                  (1...16_384).contains(header[4]) else { return nil }
            bytes = body
            capacity = Int(header[4])
        }

        private func string(_ offset: UInt32, in raw: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
            let i = Int(offset)
            guard i >= 20, i <= raw.count - 4 else { return nil }
            let n = Int(raw.loadUnaligned(fromByteOffset: i, as: UInt32.self))
            guard n <= raw.count - i - 4 else { return nil }
            return UnsafeRawBufferPointer(rebasing: raw[(i + 4)..<(i + 4 + n)])
        }

        // For a packed-only request, verify the first row with this spelling.
        // A later duplicate with a different description cannot be selected.
        func contains(_ item: Item, in entries: [AimeTerminalItem]) -> Bool? {
            var value = item.value
            return bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let position = entries.withUnsafeBufferPointer { rows in
                    value.withUTF8 { text in
                        aime_completion_find(raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                                             rows.baseAddress, rows.count, text.baseAddress, text.count)
                    }
                }
                if position == -5 { return false }
                guard position > 0, position <= entries.count else {
                    return nil
                }
                let row = entries[Int(position) - 1]
                guard let detail = string(row.detail, in: raw) else { return nil }
                return item.detail == String(decoding: detail, as: UTF8.self)
            }
        }

        private func decode(_ row: AimeTerminalItem, in raw: UnsafeRawBufferPointer) -> Item {
            let value = string(row.value, in: raw)!
            let detail = string(row.detail, in: raw)!
            return Item(value: String(decoding: value, as: UTF8.self),
                        detail: String(decoding: detail, as: UTF8.self))
        }

        func decode(_ row: AimeTerminalItem) -> Item {
            bytes.withUnsafeBytes { decode(row, in: $0) }
        }

        func decode(_ rows: ArraySlice<AimeTerminalItem>) -> [Item] {
            bytes.withUnsafeBytes { raw in rows.map { decode($0, in: raw) } }
        }

        // Borrow the catalog in place. Only the local values and dynamic
        // arguments cross as strings, once. The two groups use distinct
        // deduplication rules and retain their original positions.
        func menu(_ entries: [AimeTerminalItem], prefix: String, tail: String,
                  local: [Item], arguments: [Item], optionsOnly: Bool) -> Menu? {
            guard local.count <= 64, arguments.count <= 64 else { return nil }
            var left = prefix, right = tail
            let fieldCount = local.count + arguments.count
            let capacity = entries.count + arguments.count
            return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: capacity) { output in
                let count = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    entries.withUnsafeBufferPointer { rows in
                        left.withUTF8 { a in
                            right.withUTF8 { b -> Int32 in
                                let data = raw.bindMemory(to: UInt8.self).baseAddress
                                if fieldCount == 0 {
                                    return aime_completion_filter(data, raw.count, rows.baseAddress, rows.count,
                                                                  a.baseAddress, a.count, b.baseAddress, b.count,
                                                                  output.baseAddress, capacity)
                                }
                                return withFields(count: fieldCount, value: { i in
                                    i < local.count ? local[i].value : arguments[i - local.count].value
                                }) { slab, ends in
                                    var fields = AimeCompletionValues(bytes: slab.baseAddress, len: slab.count, ends: ends,
                                                                      local_count: local.count, argument_count: arguments.count,
                                                                      options_only: optionsOnly ? 1 : 0)
                                    return aime_completion_menu(data, raw.count, rows.baseAddress, rows.count,
                                                                a.baseAddress, a.count, b.baseAddress, b.count,
                                                                &fields, output.baseAddress, capacity)
                                } ?? -1
                            }
                        }
                    }
                }
                guard count >= 0, count <= capacity else { return nil }
                var previous: UInt32 = 0
                var kept = 0
                for position in output.prefix(Int(count)) {
                    guard previous < position, position <= capacity else { return nil }
                    previous = position
                    if position <= entries.count { kept += 1 }
                }
                // An unfiltered page can keep the original array intact.
                let rows = kept == entries.count ? entries : output.prefix(kept).map { entries[Int($0) - 1] }
                let args = output[kept..<Int(count)].map { $0 - UInt32(entries.count) }
                return Menu(items: local, packed: rows, arguments: arguments, argumentPositions: args)
            }
        }

        #if AIME_TERMINAL_AUDIT || AIME_COMPLETION_AUDIT
        func values(_ entries: [AimeTerminalItem]) -> [Item] {
            bytes.withUnsafeBytes { raw in
                entries.compactMap { row in
                    guard let value = string(row.value, in: raw), let detail = string(row.detail, in: raw) else { return nil }
                    return Item(value: String(decoding: value, as: UTF8.self), detail: String(decoding: detail, as: UTF8.self))
                }
            }
        }

        #endif

        var commands: Set<String> {
            bytes.withUnsafeBytes { raw in
                func word(_ i: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: i, as: UInt32.self)) }
                let table = word(8), count = word(12)
                guard table >= 20, table <= raw.count, count <= (raw.count - table) / 4 else { return [] }
                var names = Set<String>()
                for i in 0..<count {
                    let offset = word(table + i * 4)
                    guard offset >= 20, offset <= raw.count - 40,
                          let name = string(UInt32(word(offset)), in: raw) else { return [] }
                    names.insert(String(decoding: name, as: UTF8.self))
                }
                return names
            }
        }

        func query(_ before: String, _ after: String) -> Match? {
            var left = before, right = after
            var fields = AimeTerminalMatch()
            return withUnsafeTemporaryAllocation(of: AimeTerminalItem.self, capacity: capacity) { output in
                let count = bytes.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
                    left.withUTF8 { a in
                        right.withUTF8 { b in
                            aime_terminal_match(data.baseAddress?.assumingMemoryBound(to: UInt8.self), data.count,
                                                a.baseAddress, a.count, b.baseAddress, b.count,
                                                &fields, output.baseAddress, output.count)
                        }
                    }
                }
                guard count >= 0, Int(count) <= output.count, fields.prefix_start <= left.utf8.count,
                      fields.source <= 4, fields.flags < 16 else {
                    return nil
                }
                let sources: [Source?] = [nil, .branches, .scripts, .directories, .paths]
                let prefix = String(decoding: left.utf8.dropFirst(Int(fields.prefix_start)), as: UTF8.self)
                return Match(prefix: prefix, source: sources[Int(fields.source)],
                             allowDash: fields.flags & 1 != 0,
                             pathDecision: fields.flags >> 2, packed: Array(output.prefix(Int(count))))
            }
        }
    }

    private static let catalog = PackedCatalog(directory: Bundle.main.resourceURL?.appendingPathComponent("TerminalCatalog"))
    static var supportedCommands: Set<String> { catalog?.commands ?? [] }
    static var native: Bool { catalog != nil }
    static var completionNative: Bool { aime_core_abi_version() == 1 }

    private static func match(_ before: String, _ after: String) -> Match? {
        // The shell deliberately omits the command for dynamic-only requests.
        // Leave the mapped catalog cold, including its checksum, until needed.
        guard !before.isEmpty, before.utf8.count <= 2048, after.utf8.count <= 2048 else { return nil }
        return catalog?.query(before, after)
    }

    #if AIME_TERMINAL_AUDIT || AIME_COMPLETION_AUDIT
    static func rawMatch(_ before: String, _ after: String) -> (prefix: String, source: Source?, allowDash: Bool, rows: [Item])? {
        guard let result = match(before, after), let catalog else { return nil }
        return (result.prefix, result.source, result.allowDash, catalog.values(result.packed))
    }
    #endif
    #endif
}
