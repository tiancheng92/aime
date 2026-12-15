import Foundation

/// Capture the public results in a fixed order, including misses. A missing
/// reading is distinct from a present but empty string in the JSON comparison.
enum HintCases {
    static func snapshot(resources: URL) throws -> [[String]] {
        let url = resources.appendingPathComponent("pinyin-readings.sqlite3")
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw CocoaError(.fileReadNoSuchFile) }
        let hints = PinyinCorrectionHints(databaseURL: url)
        var rows = [[String]]()
        func field(_ value: String?) -> String { value ?? "<nil>" }

        @discardableResult
        func record(_ word: String, _ input: String, _ mask: Int = 0) -> String? {
            let annotation = hints.annotation(for: word, coveredInput: input, fuzzyMask: mask)
            let reading = hints.standardReading(for: word, coveredInput: input, fuzzyMask: mask)
            rows.append(["hint", word, input, String(mask), field(annotation), field(reading)])
            return annotation
        }

        // Known positives also catch a missing or unreadable readings database.
        for (word, input, tone) in [
            ("角色", "jiaose", "jué sè"), ("给予", "geiyu", "jǐ yǔ"), ("称职", "chengzhi", "chèn zhí"),
            ("回溯", "huishuo", "huí sù"), ("模棱两可", "molingliangke", "mó léng liǎng kě"),
            ("并", "bign", "bìng"), ("双", "shuangx", "shuāng")
        ] {
            let actual = record(word, input)
            precondition(actual == tone, "Unexpected hint for \(word) / \(input): \(field(actual))")
        }
        for (word, input) in [
            ("角色", "juese"), ("角色", "js"), ("角色", "jues"), ("中国", "zhg"), ("张", "zh"),
            ("略", "lue"), ("虐", "nve"), ("为什么", "weishenme"), ("北京大学星", "beijingdaxue"),
            ("中国人民大学", "zhongguorenmin"), ("为什么而活", "weisme")
        ] {
            let actual = record(word, input)
            precondition(actual == nil, "Unexpected correction for \(word) / \(input)")
        }

        // Each group has a witness. Include overlapping finals and polyphonic
        // choices where a fuzzy match can outrank a closer spelling.
        let fuzzy = [
            ("长", "zang"), ("长", "cang"), ("上", "sang"), ("你好吗", "lihao"),
            ("行", "fang"), ("花", "fa"), ("张", "zhan"), ("灯", "den"),
            ("任命", "renmin"), ("香", "xian"), ("双", "shuan"), ("黄", "fan")
        ]
        for mask in 0...2047 {
            for (word, input) in fuzzy { record(word, input, mask) }
        }
        for mask in [-1, 2048, 2049, Int.max] { record("长", "zang", mask) }

        // Exercise each unfinished prefix and every adjacent transposition,
        // including edits across syllable and sub-phrase boundaries.
        for (word, input) in [
            ("为", "wei"), ("嗯", "en"), ("略", "lve"), ("虐", "nue"), ("居", "jv"), ("去", "qv"),
            ("学", "xve"), ("鱼", "yv"), ("女", "nv"), ("绿", "lv"), ("重庆", "chongqing"),
            ("重庆", "zhongqing"), ("银行", "yinxing"), ("银行", "yinhang"), ("知道", "zhidao"),
            ("人民", "renming"), ("西安", "xian"), ("你好", "nihao"), ("重排模型", "chongpaimoxing"),
            ("看得懂", "kandedong"), ("更好地", "genghaode"), ("类似的", "leiside"),
            ("卡住了吗", "kazhulema"), ("中华人民共和国", "zhonghuarenmingongheguo"),
            ("行重长乐行重长乐", "xingchongchanglehangzhongzhangyue")
        ] {
            let keys = Array(input)
            for end in 0...keys.count { record(word, String(keys.prefix(end))) }
            for i in 1..<keys.count {
                var typo = keys
                typo.swapAt(i - 1, i)
                record(word, String(typo), 2047)
            }
        }

        for (word, input) in [
            ("", ""), ("", "ni"), ("长", "ZHANG"), ("长", "zhǎng"), ("角", "jue\0se"),
            ("西安", "xi'an"), ("嗯", "ń"), ("好", "ha\u{030c}o"), ("𠮷", "ji"), ("你🙂", "ni"),
            ("塔·拉夏", "talaxia"), ("iPhone手机", "iphoneshouji"), ("你好！", "nihao")
        ] { record(word, input, 2047) }
        for n in [1, 5, 6, 7, 12, 13, 47, 48, 49, 64, 65, 191, 192, 193, 4096, 4097] {
            record("长", String(repeating: "a", count: n), 2047)
        }

        func entry(_ word: String, _ typed: String?) {
            let syllables = hints.standardSyllables(for: word, typedCode: typed)
            let code = hints.standardCode(for: word, typedCode: typed)
            rows.append(["entry", word, field(typed), field(syllables?.joined(separator: " ")), field(code)])
        }
        for (word, typed) in [
            ("重做", "zhongzuo"), ("卡住了吗", "kazhulema"), ("重排模型", "chongpaimoxin"),
            ("单按", "danan"), ("行", "hang"), ("行", "xing"), ("月弦行", "yuexianhang"),
            ("蓝色大肥鱼", "lansdfy"), ("塔·拉夏", "talaxia"), ("上传git", "shangcgit"),
            ("测试一下AI的功能", ""), ("Latin", "latin"), ("第2次", "dierci"), ("", ""), ("🙂", "a")
        ] {
            entry(word, nil)
            entry(word, typed)
        }
        for n in [7, 8, 9, 32, 33, 96, 97] {
            let word = String(repeating: "双", count: n)
            let input = String(repeating: "shuang", count: n)
            record(word, input)
            entry(word, input)
        }
        // A personal word can exceed both the 192-key hint limit and the
        // 2048-word packet size. Its final polyphonic character still follows
        // the typed reading, including when the full word has no dictionary row.
        let longWord = String(repeating: "双", count: 700) + "月弦行"
        let longCode = String(repeating: "shuang", count: 700) + "yuexian"
        for ending in ["xing", "hang"] {
            let typed = longCode + ending
            let result = hints.standardSyllables(for: longWord, typedCode: typed)
            precondition(result?.last == ending && result?.joined() == typed)
        }
        return rows
    }
}
