import CryptoKit
import Foundation
import Synchronization

/// The build tool and fallback loader share the exact same text parsers.
/// Each optional index is independent so unused dictionaries stay unloaded.
enum CompiledLexicons {
    struct Spelling: Codable, Equatable {
        let syllables: Set<String>
        let missingLetter: Set<String>

        init(text: String) {
            syllables = Set(text.split(separator: "\n").map(String.init))
            // Only a unique omission (gon → gong) signals a language boundary.
            var origins = [String: Set<String>]()
            for syllable in syllables where syllable.count >= 4 {
                for i in syllable.indices {
                    let shortened = String(syllable[..<i]) + syllable[syllable.index(after: i)...]
                    origins[shortened, default: []].insert(syllable)
                }
            }
            missingLetter = Set(origins.compactMap { $0.value.count == 1 ? $0.key : nil })
        }
    }

    // Every client opens a lexicon. The signed spelling table is immutable
    // within one process and can be shared by all sessions and the engine.
    private static let spellingCache = Mutex<(URL, Spelling)?>(nil)

    static func spelling(in root: URL) -> Spelling? {
        if let cached = spellingCache.withLock({ $0 }), cached.0 == root { return cached.1 }
        guard let table = load(Spelling.self, "spelling", in: root) else { return nil }
        spellingCache.withLock { $0 = (root, table) }
        return table
    }

    static func abbreviations(_ text: String) -> Set<String> {
        Set(text.split(separator: "\n").compactMap { line in
            guard let tab = line.firstIndex(of: "\t") else { return nil }
            let word = line[..<tab]
            return (3...6).contains(word.utf8.count) && word.utf8.allSatisfy { (65...90).contains($0) }
                ? word.lowercased() : nil
        })
    }

    static func emoji(_ text: String) -> [String: [String]] {
        var words: [String: [String]] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2 else { continue }
            // The first OpenCC result is the original word.
            words[String(fields[0])] = fields[1].split(separator: " ").dropFirst().map(String.init)
        }
        return words
    }

    static func payload(_ name: String, in root: URL) -> Data? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(name + ".bin"),
                                   options: .mappedIfSafe), data.count > 32 else { return nil }
        let bytes = data.dropFirst(32)
        guard SHA256.hash(data: bytes).elementsEqual(data.prefix(32)) else { return nil }
        return bytes
    }

    static func load<T: Decodable>(_ type: T.Type, _ name: String, in root: URL) -> T? {
        guard let data = payload(name, in: root) else { return nil }
        return try? PropertyListDecoder().decode(type, from: data)
    }

    // A flat stream of UTF-8 strings avoids allocating thousands of intermediate
    // plist arrays. NUL separates alternatives, LF separates complete entries.
    static func loadGroups(_ name: String, in root: URL) -> [String: [String]]? {
        guard let data = payload(name, in: root) else { return nil }
        return data.withUnsafeBytes { buffer in
            var words = [String: [String]]()
            words.reserveCapacity(name == "emoji" ? 5_000 : 420)
            for row in buffer.split(separator: 10) {
                let values = row.split(separator: 0)
                guard let key = values.first else { return nil }
                words[String(decoding: key, as: UTF8.self)] = values.dropFirst().map { String(decoding: $0, as: UTF8.self) }
            }
            return words
        }
    }
}
