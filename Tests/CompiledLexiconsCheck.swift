import Foundation

@main
enum CompiledLexiconsCheck {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func read(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
        }
        let spelling = try CompiledLexicons.Spelling(text: read("syllables.txt"))
        let emoji = try CompiledLexicons.emoji(read("opencc/emoji.txt"))
        let abbreviations = try CompiledLexicons.abbreviations(read("en_dicts/en_ext.dict.yaml"))
        precondition(CompiledLexicons.spelling(in: root) == spelling)
        precondition(CompiledLexicons.loadGroups("emoji", in: root) == emoji)
        precondition(CompiledLexicons.load(Set<String>.self, "english-abbreviations", in: root) == abbreviations)
        for scheme in PinyinScheme.allCases where scheme.isShuangpin {
            let name = "shuangpin-\(scheme.rawValue)"
            let reference = try ShuangpinDecoder(scheme: scheme, table: read(name + ".tsv"))
            precondition(reference != nil && CompiledLexicons.load(ShuangpinDecoder.self, name, in: root) == reference)
        }

        var seen = Set<String>(), direct = 0
        let limit = 1 << PinyinLexicon.groups.count
        let ordered = spelling.syllables.sorted()
        for mask in 1..<limit {
            let expected = Dictionary(grouping: ordered) { PinyinLexicon.fuzzyCanonical($0, mask: mask) }
            precondition(CompiledLexicons.loadGroups("FuzzySyllables/\(mask)", in: root) == expected)
        }
        for dictionary in PinyinDictionary.allCases {
            let version = try read(dictionary.fingerprintFile).trimmingCharacters(in: .whitespacesAndNewlines)
            for scheme in PinyinScheme.allCases {
                for mask in 1..<limit {
                    let settings = PinyinCandidateSettings(dictionary: dictionary, scheme: scheme, fuzzyMask: mask)
                    guard let schema = FuzzySchema(settings: settings, version: version, resources: root),
                          seen.insert(schema.id).inserted else {
                        preconditionFailure("模糊音资源不一致：\(scheme) / \(mask)")
                    }
                    let id = FuzzySchema.prebuiltID(settings, version: version, resources: root)
                    if mask.nonzeroBitCount <= 2 || mask == limit - 1 {
                        precondition(id == schema.id)
                        direct += 1
                    } else {
                        precondition(id == nil)
                        autoreleasepool { precondition(schema.precompiled(in: root) != nil) }
                    }
                }
            }
        }

        let settings = PinyinCandidateSettings(dictionary: .wanxiang, scheme: .quanpin, fuzzyMask: 264)
        let version = try read(settings.dictionary.fingerprintFile).trimmingCharacters(in: .whitespacesAndNewlines)
        precondition(FuzzySchema.prebuiltID(settings, version: version + "-changed", resources: root) == nil)
        let fm = FileManager.default
        let copy = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: copy) }
        try fm.createDirectory(at: copy.appendingPathComponent("Fuzzy"), withIntermediateDirectories: true)
        try fm.createDirectory(at: copy.appendingPathComponent("build"), withIntermediateDirectories: true)
        let id = FuzzySchema.prebuiltID(settings, version: version, resources: root)!
        let catalog = "Fuzzy/" + FuzzySchema.blockName(settings) + ".index"
        let prism = "build/" + id + ".prism.bin"
        for file in [catalog, "build/" + id + ".schema.yaml", prism] {
            try fm.copyItem(at: root.appendingPathComponent(file), to: copy.appendingPathComponent(file))
        }
        precondition(FuzzySchema.prebuiltID(settings, version: version, resources: copy) == id)
        for file in [catalog, prism] {
            let url = copy.appendingPathComponent(file)
            let saved = try Data(contentsOf: url)
            try saved.dropLast().write(to: url)
            precondition(FuzzySchema.prebuiltID(settings, version: version, resources: copy) == nil)
            try saved.write(to: url)
        }
        let packed = PinyinCandidateSettings(dictionary: .wanxiang, scheme: .quanpin, fuzzyMask: 7)
        let schema = FuzzySchema(settings: packed, version: version, resources: root)!
        let file = "Fuzzy/" + FuzzySchema.blockName(packed) + ".lzfse"
        let data = try Data(contentsOf: root.appendingPathComponent(file))
        let url = copy.appendingPathComponent(file)
        try data.write(to: url)
        precondition(schema.precompiled(in: copy) != nil)
        let stale = FuzzySchema(settings: packed, version: version + "-changed", resources: root)!
        precondition(stale.precompiled(in: copy) == nil)
        try data.prefix(data.count / 2).write(to: url)
        precondition(schema.precompiled(in: copy) == nil)
        print("辅助词表及 \(seen.count) 份模糊音方案（直读 \(direct) 份）、索引和版本失效检查通过。")
    }
}
