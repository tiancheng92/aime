import Foundation
import os
import Synchronization

/// How keystrokes spell pinyin. Shuangpin layouts reuse Wanxiang's algebra over the same
/// dictionary and user dictionary, so learned weights are shared with full pinyin.
enum PinyinScheme: String, CaseIterable, Hashable, Sendable, Codable {
    case quanpin, flypy, mspy, sogou

    var title: String {
        switch self {
        case .quanpin: return "全拼"
        case .flypy: return "小鹤双拼"
        case .mspy: return "微软双拼"
        case .sogou: return "搜狗双拼"
        }
    }

    var isShuangpin: Bool { self != .quanpin }

    /// Rime schema compiled at build time from scripts/prepare-shuangpin.py.
    var shuangpinSchema: String? { isShuangpin ? "ai_shuangpin_" + rawValue : nil }

    /// Microsoft and Sogou put the `ing` final on the semicolon key.
    var usesSemicolon: Bool { self == .mspy || self == .sogou }
}

/// One decoded syllable: the full-pinyin reading and the keystrokes (character offsets) it came from.
struct ShuangpinSyllable: Equatable {
    let pinyin: String
    let range: Range<Int>
    /// The input typed the final before the initial; `pinyin` is the intended reading.
    let swapped: Bool
    /// A lone trailing key: `pinyin` is only the reading's common prefix (`zh` for 小鹤 `v`).
    let partial: Bool
}

struct ShuangpinDecoding: Equatable {
    let syllables: [ShuangpinSyllable]
    var pinyin: String { syllables.map(\.pinyin).joined() }
    var isComplete: Bool { !syllables.contains(where: \.partial) }
    var hasSwap: Bool { syllables.contains(where: \.swapped) }
}

final class ShuangpinDecoder: Sendable, Codable, Equatable {
    let scheme: PinyinScheme
    private let standard: [String: String]
    private let swaps: [String: String]
    private let prefixes: [String: String]
    private let codes: [String: String]

    // The fixed lookup table is derived from the serialized maps.
    private let native: NativeShuangpin
    private enum CodingKeys: String, CodingKey { case scheme, standard, swaps, prefixes, codes }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        scheme = try values.decode(PinyinScheme.self, forKey: .scheme)
        standard = try values.decode([String: String].self, forKey: .standard)
        swaps = try values.decode([String: String].self, forKey: .swaps)
        prefixes = try values.decode([String: String].self, forKey: .prefixes)
        codes = try values.decode([String: String].self, forKey: .codes)
        guard let table = NativeShuangpin(standard, swaps, prefixes) else {
            throw DecodingError.dataCorruptedError(forKey: .standard, in: values, debugDescription: "Invalid shuangpin table")
        }
        native = table
    }

    static func == (lhs: ShuangpinDecoder, rhs: ShuangpinDecoder) -> Bool {
        lhs.scheme == rhs.scheme && lhs.standard == rhs.standard && lhs.swaps == rhs.swaps
            && lhs.prefixes == rhs.prefixes && lhs.codes == rhs.codes
    }

    /// Loaded decoders, and nil for a layout whose table is missing or invalid, so a damaged install
    /// costs one failed read instead of a file read on every keystroke.
    private static let cache = Mutex<[String: ShuangpinDecoder?]>([:])

    static func shared(_ scheme: PinyinScheme, resources: URL?) -> ShuangpinDecoder? {
        // Before the engine knows its resources there is nothing to remember yet.
        guard scheme.isShuangpin, let resources else { return nil }
        let key = resources.path + "\n" + scheme.rawValue
        if let cached = cache.withLock({ $0[key] }) { return cached }
        let name = "shuangpin-\(scheme.rawValue)"
        var decoder = CompiledLexicons.load(ShuangpinDecoder.self, name, in: resources)
        if decoder?.scheme != scheme {
            decoder = (try? String(contentsOf: resources.appendingPathComponent(name + ".tsv"), encoding: .utf8))
                .flatMap { ShuangpinDecoder(scheme: scheme, table: $0) }
        }
        if decoder == nil { NSLog("AIME: 无法读取\(scheme.title)键位表。") }
        cache.withLock { $0[key] = .some(decoder) }
        return decoder
    }

    /// `table` rows: code, syllable, kind ("std" | "swap").
    init?(scheme: PinyinScheme, table: String) {
        var standard = [String: String](), swaps = [String: String]()
        var byKey = [String: [String]]()
        var codes = [String: String]()
        for line in table.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            guard fields.count == 3, fields[0].count == 2 else { continue }
            let code = String(fields[0]), syllable = String(fields[1])
            if fields[2] == "swap" {
                swaps[code] = swaps[code] ?? syllable
            } else {
                // A code shared by alternates (微软 lv/lve) keeps the first, shortest reading.
                if let existing = standard[code], existing.count <= syllable.count {} else { standard[code] = syllable }
                byKey[String(code.first!), default: []].append(syllable)
                if codes[syllable] == nil { codes[syllable] = code }
            }
        }
        guard standard.count > 300 else { return nil }
        self.scheme = scheme
        self.standard = standard
        self.swaps = swaps
        self.codes = codes
        // A lone key stands for the common start of every reading whose code begins with it.
        prefixes = byKey.mapValues { readings in
            readings.dropFirst().reduce(readings[0]) { String($0.commonPrefix(with: $1)) }
        }
        guard let table = NativeShuangpin(standard, swaps, prefixes) else { return nil }
        native = table
    }

    /// The two keys that type a full-pinyin syllable (小鹤 `zhi` → `vi`).
    func keys(for syllable: String) -> String? { codes[syllable] }

    func isCode(_ pair: Substring) -> Bool { pair.count == 2 && standard[String(pair)] != nil }

    /// Decodes raw keystrokes. `'` separates syllables; a lone key before a separator or at the end
    /// is a partial syllable. Returns nil when a complete pair is neither a code nor a known key-order slip.
    func decode(_ input: String) -> ShuangpinDecoding? {
        native.decode(input)
    }

    /// Full-pinyin spelling for consumers that only understand full pinyin (AI, reranker, personal words).
    /// Syllables are joined without separators, like ordinary full-pinyin input.
    func pinyin(for input: String) -> String? {
        native.pinyin(input, completeOnly: false)
    }

    func completePinyin(for input: String) -> String? {
        native.pinyin(input, completeOnly: true)
    }

    /// Maps a suffix of decoded full pinyin (`rest`) back to the raw keystrokes that produced it.
    /// Only whole-syllable suffixes have a raw counterpart.
    func rawSuffix(of input: String, pinyinSuffix rest: String) -> String? {
        native.rawSuffix(input, rest)
    }
}
