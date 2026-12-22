import Compression
import CryptoKit
import Foundation

extension PinyinDictionary {
    var schema: String {
        switch self {
        case .wanxiang: return "ai_pinyin_wanxiang"
        }
    }
    var fingerprintFile: String {
        switch self {
        case .wanxiang: return "fuzzy-version-wanxiang"
        }
    }
}

/// The packager and the runtime must derive exactly the same content-addressed ID.
/// Retain the original template and hash so existing user caches stay valid.
struct FuzzySchema {
    let id: String
    let definition: String
    private let settings: PinyinCandidateSettings
    // Keep one/two-group and all-enabled layouts directly readable by Rime.
    var direct: Bool {
        settings.fuzzyMask.nonzeroBitCount <= 2 || settings.fuzzyMask == (1 << PinyinLexicon.groups.count) - 1
    }

    static let blockSize = 32
    static func blockName(_ settings: PinyinCandidateSettings) -> String {
        let block = (settings.fuzzyMask - 1) / blockSize
        return "\(settings.dictionary.rawValue)-\(settings.scheme.rawValue)-\(block)"
    }

    // Fixed-size records: 29 ASCII bytes of schema ID and a SHA-256 digest.
    // Binding the catalog to its name and version rejects swapped or stale data.
    static func catalog(_ records: Data, name: String, version: String) -> Data {
        Data(SHA256.hash(data: Data((name + "\n" + version + "\n").utf8) + records)) + records
    }

    static func prebuiltID(_ settings: PinyinCandidateSettings, version: String, resources: URL) -> String? {
        guard (1..<(1 << PinyinLexicon.groups.count)).contains(settings.fuzzyMask) else { return nil }
        let name = blockName(settings)
        let size = 29 + SHA256.byteCount
        let offset = SHA256.byteCount + ((settings.fuzzyMask - 1) % blockSize) * size
        guard let data = try? Data(contentsOf: resources.appendingPathComponent("Fuzzy/\(name).index")),
              data.count >= offset + size, data.count <= SHA256.byteCount + blockSize * size,
              catalog(data.dropFirst(SHA256.byteCount), name: name, version: version) == data,
              let id = String(data: data[offset..<(offset + 29)], encoding: .ascii),
              id.hasPrefix("ai_fuzzy_"), id.dropFirst(9).allSatisfy(\.isHexDigit) else { return nil }
        let build = resources.appendingPathComponent("build")
        guard let config = try? Data(contentsOf: build.appendingPathComponent(id + ".schema.yaml")),
              let prism = try? Data(contentsOf: build.appendingPathComponent(id + ".prism.bin")),
              Pair.checksum(id, config, prism) == data[(offset + 29)..<(offset + size)] else { return nil }
        return id
    }

    private static let fuzzyRules: [String: [String]] = [
        "z/zh": ["^zh/z", "^z([^h])/zh$1"],
        "c/ch": ["^ch/c", "^c([^h])/ch$1"],
        "s/sh": ["^sh/s", "^s([^h])/sh$1"],
        "n/l": ["^n/l", "^l/n"],
        "f/h": ["^f/h", "^h/f"],
        "f/hu": ["^hu$/fu", "^hong$/feng", "^hu([in])$/fe$1", "^hu([ao])/f$1",
                 "^fu$/hu", "^feng$/hong", "^fe([in])$/hu$1", "^f([ao])/hu$1"],
        "an/ang": ["^([^iu]*)an$/$1ang", "^([^iu]*)ang$/$1an"],
        "en/eng": ["en$/eng", "eng$/en"],
        "in/ing": ["in$/ing", "ing$/in"],
        "ian/iang": ["ian$/iang", "iang$/ian"],
        "uan/uang": ["uan$/uang", "uang$/uan"]
    ]

    init?(settings: PinyinCandidateSettings, version: String, resources: URL) {
        self.settings = settings
        let mask = settings.fuzzyMask
        guard !version.isEmpty, mask > 0, mask < (1 << PinyinLexicon.groups.count) else { return nil }
        let rules = PinyinLexicon.groups.enumerated().filter { mask & (1 << $0.offset) != 0 }
            .flatMap { Self.fuzzyRules[$0.element] ?? [] }
        var speller = "  algebra/+:\n" + rules.map { "    - fuzz/" + $0 + "/" }.joined(separator: "\n") + "\n"
        if settings.scheme.isShuangpin {
            // Fuzzy rules rewrite full pinyin, so they must run before the layout turns it into key pairs:
            // replace the whole list instead of appending.
            let url = resources.appendingPathComponent("shuangpin-\(settings.scheme.rawValue).algebra")
            guard let algebra = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let quoted = algebra.split(separator: "\n").map { "    - '" + $0.replacingOccurrences(of: "'", with: "''") + "'" }
            speller = "  algebra:\n" + (rules.map { "    - fuzz/" + $0 + "/" } + quoted).joined(separator: "\n") + "\n"
        }
        let base = settings.scheme.shuangpinSchema ?? settings.dictionary.schema
        let template = """
            __include: \(base).schema:/
            schema:
              schema_id: FUZZY_ID
              name: AIME
              dependencies: []
            engine:
              translators: [script_translator]
            translator:
              prism: FUZZY_ID
            speller:
            """ + "\n" + speller
        let digest = SHA256.hash(data: Data((version + "\n" + template).utf8)).prefix(10)
        id = "ai_fuzzy_" + digest.map { String(format: "%02x", $0) }.joined()
        definition = template.replacingOccurrences(of: "FUZZY_ID", with: id)
    }

    // The signed bundle and the build cache use the same bounded blocks.
    static func unpack(_ data: Data) -> [Pair]? {
        let limit = 4 * 1024 * 1024
        guard !data.isEmpty, data.count < limit else { return nil }
        var decoded = Data(count: limit)
        let count = decoded.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(dst.baseAddress!, limit, src.baseAddress!, src.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard count > 0, count < limit else { return nil }
        decoded.count = count
        return try? PropertyListDecoder().decode([Pair].self, from: decoded)
    }

    struct Pair: Codable {
        let config: Data
        let prism: Data
        let digest: Data

        init(id: String, config: Data, prism: Data) {
            self.config = config
            self.prism = prism
            digest = Self.checksum(id, config, prism)
        }

        static func checksum(_ id: String, _ config: Data, _ prism: Data) -> Data {
            var hash = SHA256()
            hash.update(data: Data(id.utf8))
            hash.update(data: Data(SHA256.hash(data: config)))
            hash.update(data: Data(SHA256.hash(data: prism)))
            return Data(hash.finalize())
        }
    }

    func precompiled(in resources: URL) -> Pair? {
        let directory = resources.appendingPathComponent("Fuzzy")
        let block = directory.appendingPathComponent(Self.blockName(settings) + ".lzfse")
        let index = (settings.fuzzyMask - 1) % Self.blockSize
        if let data = try? Data(contentsOf: block, options: .mappedIfSafe) {
            guard let pairs = Self.unpack(data), pairs.indices.contains(index) else { return nil }
            let pair = pairs[index]
            guard !pair.config.isEmpty, !pair.prism.isEmpty,
                  pair.digest == Pair.checksum(id, pair.config, pair.prism) else { return nil }
            return pair
        }
        // Previous bundles only had single-group and all-enabled archives.
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(id + ".plist")),
              let pair = try? PropertyListDecoder().decode(Pair.self, from: data),
              !pair.config.isEmpty, !pair.prism.isEmpty,
              pair.digest == Pair.checksum(id, pair.config, pair.prism) else { return nil }
        return pair
    }
}
