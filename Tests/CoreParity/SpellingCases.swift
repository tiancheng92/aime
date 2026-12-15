#if AIME_CORE_CHECK
import CryptoKit
import Foundation

enum SpellingCases {
    static let fuzzyInputs = [
        "", "h", "ho", "hon", "hu", "hun", "hong", "huhuihuohua", "hhhu",
        "zhua'chuishunzhong", "zhhuachhuishhong", "zhchshlnfh",
        "hunahunehunihunohunuhunvhunxhun", "hulholghulv", "huangliangshang",
        "anggangenggginggianguang", "ialgualg", "ZHANG-Hui_123", "hUn\0hong",
        "中文lü👋hu\u{301}e\u{301}h", "hun中hu\nzhang"
    ]

    static let edgeInputs = [
        "a", "z", "xian", "fangan", "changan", "shuang", "nihao", "zhongguo",
        "xnihao", "nixhao", "nihaox", "nihaonnihao", "zhongguorenmin",
        String(repeating: "shuang", count: 32),
        String(repeating: "a", count: 95) + "x" + String(repeating: "a", count: 96)
    ]

    static func verify(syllables: Set<Substring>) {
        let words = syllables.sorted().map { String($0) }
        // Frozen against a6db3dd for all masks. 0xff separates UTF-8 results,
        // including the empty and embedded-NUL fixtures. The dictionary may change.
        var output = Data()
        for mask in 0...2047 {
            for code in fuzzyInputs {
                output.append(contentsOf: PinyinLexicon.fuzzyCanonical(code, mask: mask).utf8)
                output.append(255)
            }
            if mask != 0 {
                for code in words {
                    guard let canonical = SpellingBridge.canonical(code, mask: mask),
                          !canonical.isEmpty, canonical.utf8.count <= code.utf8.count else {
                        fatalError("Missing normalization for \(code), mask \(mask)")
                    }
                }
            }
        }
        let digest = SHA256.hash(data: output).map { String(format: "%02x", $0) }.joined()
        precondition(digest == "ed8a35f9f27104bca1c1e8c138c213911a1f10bdd61328231e739160783650c0",
                     "Unexpected fuzzy normalization: \(digest)")

        for mask in [Int.min, -1, 2048, 2049, Int.max] {
            guard SpellingBridge.canonical("zhang", mask: mask) == nil else {
                fatalError("Accepted invalid mask \(mask)")
            }
        }
        for code in [String(repeating: "zh", count: 2048), String(repeating: "👋", count: 1024)] {
            let expected = code.replacingOccurrences(of: "zh", with: "z")
            guard let actual = SpellingBridge.canonical(code, mask: 2047),
                  actual.utf8.elementsEqual(expected.utf8),
                  SpellingBridge.canonical(code + "zh", mask: 2047) == expected + "z" else {
                fatalError("Incorrect normalization of long UTF-8 text")
            }
        }

        // A complete input has only the end suffix bit set. Force incomplete inputs
        // too, so each real syllable participates in both directions of the search.
        verifyEdges(syllables, inputs: edgeInputs + words.flatMap { [$0, "xxx" + $0, $0 + "xxx"] })
        let custom = ["a", "aa", "aaa", "abcdef", "abcdefxabcdef", "xabcd", "abcz", "zabcdef"]
        verifyEdges(["a", "aa", "ab", "abc", "abcd", "abcde", "abcdef", "bc", "cd", "z"], inputs: custom)
        verifyEdges(["abcdef"], inputs: custom)

        let long = String(repeating: "shuang", count: 128)
        let split = NativeSyllableIndex(syllables: ["shuang"])!.edges(Array((long + "x" + long).utf8))!
        precondition(split.prefix[long.utf8.count] && split.suffix[long.utf8.count + 1])
        precondition(!split.prefix[long.utf8.count + 1] && !split.suffix[long.utf8.count])
        precondition(PinyinLexicon.fuzzyCanonical(String(repeating: "zh", count: 2049), mask: 1)
                     == String(repeating: "z", count: 2049))

        let splitIndex = NativeSyllableIndex(syllables: ["a", "aa", "aaa", "abc", "bcd"])!
        precondition(splitIndex.split("aaaa", count: 2) == ["aaa", "a"])
        precondition(splitIndex.split("abcd", count: 2) == ["a", "bcd"])
        precondition(splitIndex.split("abcx", count: 2) == nil)
        precondition(splitIndex.split("a", count: 33) == nil)
        let invalid: [Set<Substring>] = [[], [""], ["a", "abcdefg"], ["A"], ["ü"], ["a\nb"], ["a\0b"]]
        for table in invalid where NativeSyllableIndex(syllables: table) != nil {
            fatalError("Accepted invalid syllables \(table)")
        }

        let table = PinyinTypoCorrection.SyllableTable(syllables)
        for code in ["", "Ni", "xi'an", "lü"] {
            let bytes = Array(code.utf8)
            let actual = table.edges(bytes)
            precondition(actual.prefix.indices.filter { actual.prefix[$0] } == [0])
            precondition(actual.suffix.indices.filter { actual.suffix[$0] } == [bytes.count])
        }
        for (code, mask) in [("zhang", 2049), ("zhang", 0), ("", 1)] {
            precondition(PinyinLexicon.fuzzyCanonical(code, mask: mask) == code)
        }
    }

    private static func verifyEdges(_ syllables: Set<Substring>, inputs: [String]) {
        guard let index = NativeSyllableIndex(syllables: syllables) else {
            fatalError("Rejected a valid table of \(syllables.count) syllables")
        }
        for code in inputs {
            let bytes = Array(code.utf8)
            guard let actual = index.edges(bytes), actual.prefix.count == bytes.count + 1,
                  actual.suffix.count == bytes.count + 1, actual.prefix[0], actual.suffix[bytes.count] else {
                fatalError("Syllable boundary mismatch for \(code), table size \(syllables.count)")
            }
            let embedded = ("前" + code + "后").dropFirst().dropLast()
            precondition(index.covers(embedded) == actual.prefix[bytes.count])
            if syllables.contains(code[...]) { precondition(actual.prefix[bytes.count]) }
            if actual.prefix[bytes.count] { precondition(!actual.suffix.dropLast().contains(true)) }
            if code.hasPrefix("xxx"), syllables.contains(code.dropFirst(3)) { precondition(actual.suffix[3]) }
            if code.hasSuffix("xxx"), syllables.contains(code.dropLast(3)) { precondition(actual.prefix[bytes.count - 3]) }
            if code == "abcdefxabcdef" {
                precondition(actual.prefix[6] && !actual.prefix[7] && !actual.suffix[6] && actual.suffix[7])
            }
        }
        for code in ["", "Ni", "a1", "xi'an", "lü", "a\0b"] {
            guard !index.covers(code[...]), index.edges(Array(code.utf8)) == nil else {
                fatalError("Accepted invalid spelling \(code.debugDescription)")
            }
        }
    }
}
#endif
