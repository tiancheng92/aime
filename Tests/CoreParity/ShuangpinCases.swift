#if AIME_CORE_CHECK
import Foundation

enum ShuangpinCases {
    static func verify(resources: URL) throws {
        for scheme in [PinyinScheme.flypy, .mspy, .sogou] {
            let name = "shuangpin-" + scheme.rawValue
            let table = try String(contentsOf: resources.appendingPathComponent(name + ".tsv"), encoding: .utf8)
            guard let text = ShuangpinDecoder(scheme: scheme, table: table),
                  let compiled = CompiledLexicons.load(ShuangpinDecoder.self, name, in: resources),
                  let shared = ShuangpinDecoder.shared(scheme, resources: resources),
                  text == compiled, compiled == shared else {
                fatalError("Missing or inconsistent \(name) decoder")
            }
            for decoder in [text, compiled] { verifyLayout(decoder) }

            // Generated tables omit swaps that collide with a standard code.
            // Force a collision to test priority independently of the generator.
            guard let collision = ShuangpinDecoder(scheme: scheme, table: table + "\nni\thao\tswap\n") else {
                fatalError("Failed to load colliding \(name) table")
            }
            compare(collision, "ni")
            precondition(collision.decode("ni")?.pinyin == "ni" && collision.decode("ni")?.hasSwap == false)
            precondition(ShuangpinDecoder(scheme: scheme, table: "bad\nn\tni\tstd\nni\tni\tstd\n") == nil)

            precondition(ShuangpinDecoder(scheme: scheme, table: table + "\nni\t你\tstd\n") == nil)
        }
    }

    private static func verifyLayout(_ decoder: ShuangpinDecoder) {
        let keys = "abcdefghijklmnopqrstuvwxyz;'"
        for first in keys {
            compare(decoder, String(first))
            for second in keys {
                let pair = String([first, second])
                compare(decoder, pair)
                compare(decoder, pair.uppercased())
            }
        }
        let hao = decoder.scheme == .flypy ? "hc" : "hk"
        let shuang = decoder.scheme == .flypy ? "ul" : "ud"
        precondition(decoder.keys(for: "luo") == "lo" && decoder.completePinyin(for: "lo") == "lo")
        precondition(decoder.isCode("ni") && !decoder.isCode("in"))
        precondition(decoder.decode("in")?.hasSwap == true && decoder.completePinyin(for: "in") == "ni")
        precondition(decoder.pinyin(for: "v") == "zh" && decoder.completePinyin(for: "v") == nil)
        if decoder.scheme.usesSemicolon {
            precondition(decoder.pinyin(for: "o") == "" && decoder.completePinyin(for: "o") == nil)
            precondition(decoder.completePinyin(for: "b;") == "bing" && decoder.decode(";b")?.hasSwap == true)
        }

        let segmented = "''Ni''" + hao.uppercased() + "'uI'"
        let suffix = hao.uppercased() + "'uI'"
        precondition(decoder.rawSuffix(of: segmented, pinyinSuffix: "haoshi") == suffix)
        precondition(decoder.rawSuffix(of: segmented, pinyinSuffix: "aoshi") == nil)
        for phrase in [segmented, "in" + hao + "v'ni", "ni'o'v", "v'i'u'o", "nI'b;';b", "ni'" + shuang + "in"] {
            // Replay every insertion and backspace with the same decoder.
            var typed = ""
            for key in phrase {
                typed.append(key)
                compare(decoder, typed)
            }
            while !typed.isEmpty {
                typed.removeLast()
                compare(decoder, typed)
            }
        }

        for invalid in ["ni1", "ni vi", "a\0", "ni\n", "x:", "Nï", "中文", "ni’vi", "🙂", "Ki'vi"] {
            precondition(decoder.decode(invalid) == nil)
            compare(decoder, invalid)
        }
        // Six-letter readings can expand beyond 192 bytes while the keys still fit.
        let full = String(repeating: shuang, count: 96)
        precondition(decoder.decode(full)?.syllables.count == 96)
        let long = String(repeating: shuang, count: 256)
        let expanded = String(repeating: "shuang", count: 256)
        precondition(decoder.decode(long)?.syllables.last?.range == 510..<512)
        precondition(decoder.completePinyin(for: long) == expanded)
        precondition(decoder.rawSuffix(of: long, pinyinSuffix: expanded) == long)
        precondition(decoder.rawSuffix(of: long, pinyinSuffix: "shuang") == shuang)
        precondition(decoder.decode(long + "n")?.syllables.last?.range == 512..<513)
        precondition(decoder.completePinyin(for: long + "n") == nil && decoder.decode(long + "!") == nil)
        for input in [String(full.dropLast()), full, full + "n", full + "ni",
                      String(repeating: "'", count: 190) + "NI", String(repeating: "v'", count: 96)] {
            compare(decoder, input)
        }
    }

    private static func compare(_ decoder: ShuangpinDecoder, _ input: String) {
        let expected = decoder.decode(input)
        let complete = expected.flatMap { $0.isComplete ? $0.pinyin : nil }
        guard decoder.pinyin(for: input) == expected?.pinyin, decoder.completePinyin(for: input) == complete else {
            fatalError("\(decoder.scheme) decoding mismatch for \(input.debugDescription)")
        }
        precondition(decoder.rawSuffix(of: input, pinyinSuffix: "") == (expected == nil ? nil : ""))
        precondition(decoder.rawSuffix(of: input, pinyinSuffix: "!") == nil)
        guard let expected else { return }
        var tail = ""
        for syllable in expected.syllables.reversed() {
            tail = syllable.pinyin + tail
            if !syllable.pinyin.isEmpty {
                let raw = String(input.dropFirst(syllable.range.lowerBound))
                precondition(decoder.rawSuffix(of: input, pinyinSuffix: tail) == raw)
            }
            if syllable.pinyin.count > 1 {
                precondition(decoder.rawSuffix(of: input, pinyinSuffix: String(tail.dropFirst())) == nil)
            }
        }
    }
}
#endif
