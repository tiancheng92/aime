import CRime
import Foundation

/// Each worker has an independent Rime process and staging directory. Only
/// read shared Rime tables and publish disjoint, fully verified blocks.
@main
private enum PrepareFuzzy {
    typealias Pair = FuzzySchema.Pair

    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--lexicons" {
            try PrepareLexicons.run(in: URL(fileURLWithPath: args[2], isDirectory: true))
            return
        }
        guard args.count == 6, let worker = Int(args[4]), let workers = Int(args[5]),
              (0..<workers).contains(worker) else { throw CocoaError(.fileReadInvalidFileName) }
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let user = URL(fileURLWithPath: args[2], isDirectory: true)
        let cache = URL(fileURLWithPath: args[3], isDirectory: true)
        let staging = user.appendingPathComponent("build")
        let output = resources.appendingPathComponent("Fuzzy")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var started = false
        var count = 0, generated = 0
        let end = 1 << PinyinLexicon.groups.count
        for dictionary in PinyinDictionary.allCases {
            let version = try String(contentsOf: resources.appendingPathComponent(dictionary.fingerprintFile),
                                     encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            for scheme in PinyinScheme.allCases {
                for first in stride(from: 1 + worker * FuzzySchema.blockSize, to: end, by: workers * FuzzySchema.blockSize) {
                    let schemas = try (first..<min(end, first + FuzzySchema.blockSize)).map { mask in
                        let settings = PinyinCandidateSettings(dictionary: dictionary, scheme: scheme, fuzzyMask: mask)
                        guard let schema = FuzzySchema(settings: settings, version: version, resources: resources)
                        else { throw CocoaError(.fileReadCorruptFile) }
                        return schema
                    }
                    let name = FuzzySchema.blockName(.init(dictionary: dictionary, scheme: scheme, fuzzyMask: first))
                    let cached = cache.appendingPathComponent(name + ".lzfse")
                    func publish(_ data: Data) throws -> Bool {
                        guard let pairs = FuzzySchema.unpack(data), pairs.count == schemas.count else { return false }
                        var records = Data()
                        let build = resources.appendingPathComponent("build")
                        for (schema, pair) in zip(schemas, pairs) {
                            guard schema.id.utf8.count == 29, !pair.config.isEmpty, !pair.prism.isEmpty,
                                  pair.digest == Pair.checksum(schema.id, pair.config, pair.prism) else { return false }
                            if schema.direct {
                                try pair.config.write(to: build.appendingPathComponent(schema.id + ".schema.yaml"))
                                try pair.prism.write(to: build.appendingPathComponent(schema.id + ".prism.bin"))
                            }
                            records.append(contentsOf: schema.id.utf8)
                            records.append(pair.digest)
                        }
                        try data.write(to: output.appendingPathComponent(name + ".lzfse"), options: .atomic)
                        try FuzzySchema.catalog(records, name: name, version: version)
                            .write(to: output.appendingPathComponent(name + ".index"), options: .atomic)
                        return true
                    }
                    count += schemas.count
                    if let data = try? Data(contentsOf: cached), try publish(data) { continue }
                    if !started {
                        ai_rime_initialize(resources.path, user.path, resources.appendingPathComponent("build").path, staging.path)
                        started = true
                    }
                    let pairs = try schemas.map { schema in
                        let source = user.appendingPathComponent(schema.id + ".schema.yaml")
                        try schema.definition.write(to: source, atomically: true, encoding: .utf8)
                        guard rime_get_api().pointee.deploy_schema(source.path) != 0 else { throw CocoaError(.fileWriteUnknown) }
                        let config = try Data(contentsOf: staging.appendingPathComponent(schema.id + ".schema.yaml"))
                        let prism = try Data(contentsOf: staging.appendingPathComponent(schema.id + ".prism.bin"))
                        guard config.range(of: Data("schema_id: \(schema.id)".utf8)) != nil,
                              prism.starts(with: "Rime::Prism/".utf8) else { throw CocoaError(.fileReadCorruptFile) }
                        return FuzzySchema.Pair(id: schema.id, config: config, prism: prism)
                    }
                    let data = try (encoder.encode(pairs) as NSData).compressed(using: .lzfse) as Data
                    guard try publish(data) else { throw CocoaError(.fileReadCorruptFile) }
                    try data.write(to: cached, options: .atomic)
                    generated += schemas.count
                }
            }
        }
        print("已验证 \(count) 份模糊音方案，其中新编译 \(generated) 份。")
    }
}
