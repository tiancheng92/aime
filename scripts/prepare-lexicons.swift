import CryptoKit
import Foundation

enum PrepareLexicons {
    static func run(in root: URL) throws {
        func read(_ file: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        }
        func write(_ bytes: Data, as name: String) throws {
            let payload = Data(SHA256.hash(data: bytes)) + bytes
            try payload.write(to: root.appendingPathComponent(name + ".bin"), options: .atomic)
        }
        func store<T: Codable & Equatable>(_ table: T, as name: String) throws {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try write(encoder.encode(table), as: name)
            guard CompiledLexicons.load(T.self, name, in: root) == table else { throw CocoaError(.fileReadCorruptFile) }
        }

        let spelling = try CompiledLexicons.Spelling(text: read("syllables.txt"))
        let abbreviations = try CompiledLexicons.abbreviations(read("en_dicts/en_ext.dict.yaml"))
        let emoji = try CompiledLexicons.emoji(read("opencc/emoji.txt"))
        guard !spelling.syllables.isEmpty, !abbreviations.isEmpty, !emoji.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try store(spelling, as: "spelling")
        try store(abbreviations, as: "english-abbreviations")
        func storeGroups(_ groups: [String: [String]], as name: String) throws {
            let rows = groups.sorted { $0.key < $1.key }.map { ([$0.key] + $0.value).joined(separator: "\0") }
            try write(Data(rows.joined(separator: "\n").utf8), as: name)
            guard CompiledLexicons.loadGroups(name, in: root) == groups else { throw CocoaError(.fileReadCorruptFile) }
        }
        try storeGroups(emoji, as: "emoji")
        // Alternate readings for learning are identical across keyboard layouts.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("FuzzySyllables"),
                                                withIntermediateDirectories: true)
        let ordered = spelling.syllables.sorted()
        for mask in 1..<(1 << PinyinLexicon.groups.count) {
            let groups = Dictionary(grouping: ordered) { PinyinLexicon.fuzzyCanonical($0, mask: mask) }
            try storeGroups(groups, as: "FuzzySyllables/\(mask)")
        }

        for scheme in PinyinScheme.allCases where scheme.isShuangpin {
            let name = "shuangpin-\(scheme.rawValue)"
            guard let table = try ShuangpinDecoder(scheme: scheme, table: read(name + ".tsv"))
            else { throw CocoaError(.fileReadCorruptFile) }
            try store(table, as: name)
        }
        let mixed = try DomainMixedCompiler.prepare(in: root)
        print("已预编译 \(spelling.syllables.count) 个音节、\(abbreviations.count) 个英文缩写、\(emoji.count) 个 Emoji 词、\(mixed) 个混排词及双拼键位。")
    }
}
