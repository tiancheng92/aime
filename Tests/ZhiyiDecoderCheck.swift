import Foundation

@main
enum ZhiyiDecoderCheck {
    static func main() async throws {
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        #if AIME_BEAM_AUDIT
        let steps = BeamCases.verify()
        let initialSearch = DecoderSearch.calls
        precondition(initialSearch == [steps, 0])
        #endif
        #if AIME_TOKENIZER_AUDIT
        let cases = try TokenizerCases.verify(resources: resources)
        print("M08 知意分词对照通过，共 \(cases) 个序列，Rust 单行、批量及异常次数 \(ZhiyiTokenizer.calls)")
        #endif
        #if AIME_NGRAM_AUDIT
        let elements = try NGramCases.verify(resources: resources)
        let initialCalls = ZhiyiNGramTable.calls
        print("M09 N-Gram 对照通过，共 \(elements) 个 Float16，编码器、解码器、按行查表及异常次数 \(initialCalls)")
        #endif
        let source = try String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8)
        let syllables = Set(source.split(whereSeparator: \.isWhitespace))
        guard let model = ZhiyiDecoder.shared(resources: resources) else { fatalError("知意解码模型加载失败") }
        precondition(model === ZhiyiDecoder.shared(resources: resources))
        precondition(ZhiyiDecoder.shared(resources: resources.appendingPathComponent("missing")) == nil)

        // Feather 1212 upstream test_vectors.safetensors, Simplified cases comp0–2.
        for (context, input, expected) in [
            ("今天天气很好，我们", "qugongyuansanbu", "去公园散步"),
            ("", "womenmingtianjian", "我们明天见"),
            ("这个问题", "wmyijingjiejuele", "我们已经解决了"),
            ("这个问题", "w'm'yi'jing'jie'jue'le", "我们已经解决了"),
            ("", "w'm'ming'tian'jian", "我们明天见"),
        ] {
            let result = model.compose(context: context, spelling: input, syllables: syllables)
            precondition(result == expected, "整句样例偏差过大，\(input) → \(result ?? "无")")
        }

        for bad in ["", "ni''hao", "'ni", "ni'", "foo123", "OpenAI", "ni好", String(repeating: "ni", count: 97)] {
            precondition(model.compose(context: "", spelling: bad, syllables: syllables) == nil, "错误接受了 \(bad)")
        }
        // Longer than the decoder's 20-token history: composed in consecutive pieces, never truncated.
        for count in [20, 21, 24, 40] {
            let long = model.compose(context: String(repeating: "输入", count: 300),
                                     spelling: Array(repeating: "ni", count: count).joined(separator: "'"), syllables: syllables)
            precondition(long?.count == count, "\(count) 个音节的长句未完整转换：\(long ?? "无")")
        }
        let sentence = "jintiantianqihenhaowomenyiqiqugongyuansanburanhouzaihuijiachifan"
        let composed = model.compose(context: "", spelling: sentence, syllables: syllables)
        precondition(composed?.hasPrefix("今天天气很好") == true && composed?.hasSuffix("吃饭") == true,
                     "长句分段转换偏差过大：\(composed ?? "无")")

        // The upstream FP32 and shipped Q4 models differ in rank. Check the winning word and top-five overlap.
        for (context, gold) in [
            ("今天天气很好，我们一起去", ["看看", "旅游", "旅行", "看电视", "游泳"]),
            ("他说下班以后", ["我们", "下班", "回来", "可以", "没有"])
        ] {
            let words = model.predict(context: context, limit: 5)
            precondition(words.first == gold.first && Set(words).intersection(gold).count >= 3,
                         "下一词样例偏差过大，\(context) → \(words)")
            precondition(words.count == 5 && Set(words).count == 5 && words.allSatisfy { $0.count >= 2 })
        }
        let pages = model.predict(context: "明天", limit: 20)
        precondition(pages.count == 20 && Set(pages).count == 20, "多页预测被单步束宽截断")
        precondition(model.predict(context: "他说下班以后", limit: 1) == ["我们"])
        precondition(model.predict(context: "他说下班以后", limit: 0).isEmpty)

        // A mark occupies one candidate, never a prefix/suffix of a word. Both paths
        // share the encoded context, but punctuation must not change the word beam.
        for (context, expected) in [("你吃饭了吗", "？"), ("我最近在看《三体", "》"), ("苹果、香蕉", "、")] {
            let raw = model.scoredPredictions(context: context, limit: 20, marks: .chinese)
            let words = raw.filter { !OfflineInput.isPredictionMark($0.text) }.map(\.text)
            precondition(words == Array(model.predict(context: context, limit: 20).prefix(words.count)))
            precondition(!words.isEmpty && words.allSatisfy { $0.unicodeScalars.allSatisfy(\.properties.isIdeographic) })
            let results = await OfflineInput.shared.predictions(resources: resources, context: context, limit: 3)
            precondition(results.filter(OfflineInput.isPredictionMark) == [expected],
                         "中文标点预测异常：\(context) → \(results)")
        }
        for (context, expected) in [("Are you sure", "?"), ("Thank you so much", "!")] {
            let results = await OfflineInput.shared.predictions(resources: resources, context: context, limit: 5)
            precondition(results == [expected], "英文标点预测异常：\(context) → \(results)")
        }
        precondition(OfflineInput.isPredictionMark("……") && OfflineInput.isPredictionMark("——"))
        let punctuation = OfflineInput.rank([("。", -1), ("，", -1.1), ("可以", -2)], weights: [0, 0, 2500])
        precondition(punctuation == ["。", "可以"])
        precondition(OfflineInput.rank([("。", -9)], weights: nil).isEmpty)

        let mail = ["又想", "油箱", "幽香", "有想", "优享"]
        let formula = ["共识", "公示", "攻势", "公事", "工时"]
        let checks: [(String, String, [String], String, String?)] = [
            ("帮我把", "邮箱", ["油箱", "幽香", "油香", "优享", "又想"], "加满", "油箱"),
            ("", "邮箱", mail, "加满", "油箱"),
            ("", "邮箱", mail, "地址", nil),
            ("我们的QQ", "邮箱", mail, "加满", nil), // Strong evidence from the left blocks a false correction.
            ("", "公式", formula, "期满后", "公示"),
            ("", "公式", formula, "推导", nil),
            ("", "公式", formula, "的", nil),
            ("", "反应", ["反映", "帆影"], "客户提出的问题", "反映"),
            ("", "反应", ["反映", "帆影"], "速度", nil),
            ("", "借口", ["接口", "街口", "戒口", "解扣", "截口"], "超时", "接口"),
            ("", "邮箱", ["又想"], "加满", nil), // Never synthesize a word absent from the candidates.
            ("", "邮箱", [], "加满", nil),
            ("", "邮箱", mail, "", nil),
            ("", "邮箱", mail, "加满" + String(repeating: "油", count: 128), nil),
        ]
        for (context, original, alternatives, following, expected) in checks {
            let result = await OfflineInput.shared.followupCorrection(
                resources: resources, context: context, original: original, alternatives: alternatives, following: following)
            precondition(result == expected, "后文纠错偏差，\(context)[\(original)]\(following) → \(result ?? "无")")
        }

        // App ranking: no junk or invented repeats, varied starts, words already on screen left out.
        precondition(OfflineInput.isJunk("留留留留") && OfflineInput.isJunk("公司公司") && OfflineInput.isJunk("哈哈哈")
                     && !OfflineInput.isJunk("看看") && !OfflineInput.isJunk("谢谢您") && !OfflineInput.isJunk("问问题"))
        let ranked = OfflineInput.rank([("我亲妈", -1), ("看看", -1.2), ("什么杂症", -0.5), ("留留留", 0)],
                                       weights: [179, 90_000, 0, 0])
        precondition(ranked == ["看看", "什么杂症", "我亲妈"], "罕见或未收录的组合应排在常用词之后：\(ranked)")
        // A large count is only a limit: words far below the best one, or unlikely on their own, are dropped.
        let cut = OfflineInput.rank([("看看", -1), ("可以", -4.9), ("就让", -5.5), ("很弱", -8)], weights: nil)
        precondition(cut == ["看看", "可以"], "远低于首项的预测应被舍弃：\(cut)")
        let weak = OfflineInput.rank([("其次", -6.5), ("然后", -7)], weights: nil)
        precondition(weak == ["其次"], "都很弱时只保留首项：\(weak)")
        let merged = OfflineInput.merge(ranked: ["什么", "什么样", "什么样子", "可以", "明天", "我们"], habits: ["查收", "明天", "稍等"],
                                        recent: "说好明天", limit: 4)
        precondition(merged == ["查收", "稍等", "什么", "什么样"], "习惯词与模型结果合并错误：\(merged)")
        precondition(OfflineInput.merge(ranked: ["可以"], habits: ["查收", "稍等"], recent: "", limit: 2) == ["查收", "可以"])
        precondition(OfflineInput.merge(ranked: [], habits: ["查收", "稍等"], recent: "", limit: 2) == ["查收", "稍等"])
        for context in ["请帮我", "我已经把文件发给你了，请", "这个方案的优点是", "明天"] {
            let words = await OfflineInput.shared.predictions(resources: resources, context: context, limit: 20)
            let starts = Dictionary(grouping: words) { String($0.prefix(2)) }
            precondition(!words.isEmpty && words.count <= 20 && Set(words).count == words.count && !words.contains(where: OfflineInput.isJunk)
                         && starts.values.allSatisfy { $0.count <= 2 } && !words.contains { context.suffix(6).contains($0) },
                         "「\(context)」的预测为空、超过 20 个或仍有重复和废词：\(words)")
        }
        #if AIME_BEAM_AUDIT
        let beforeCancel = DecoderSearch.calls
        let searches = beforeCancel[0] - initialSearch[0]
        precondition(searches > 0 && beforeCancel[1] == 0)
        let interrupted = await Task.detached {
            DecoderSearch.$cancelAfterSelection.withValue(true) {
                let result = model.predict(context: "明天", limit: 20)
                return Task.isCancelled && result.isEmpty
            }
        }.value
        precondition(interrupted)
        let cancelledPrediction = await Task.detached {
            await DecoderSearch.$cancelAfterSelection.withValue(true) {
                let result = await OfflineInput.shared.predictions(resources: resources, context: "明天", limit: 5,
                                                                   habits: ["开会"])
                return Task.isCancelled && result.isEmpty
            }
        }.value
        precondition(cancelledPrediction)
        #endif
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            let correction = await OfflineInput.shared.followupCorrection(
                resources: resources, context: "", original: "邮箱", alternatives: mail, following: "加满")
            return correction == nil && model.compose(context: "", spelling: "womenmingtianjian", syllables: syllables) == nil &&
                model.predict(context: "他说下班以后", limit: 5).isEmpty
        }
        let stopped = await cancelled.value
        precondition(stopped)
        #if AIME_BEAM_AUDIT
        precondition(DecoderSearch.calls == [beforeCancel[0] + 2, 0])
        precondition(model.predict(context: "明天", limit: 20) == pages)
        print("M10 搜索对照通过，固定输出 \(steps) 步，真实模型 Rust 搜索 \(searches) 步，预取消与首步取消通过")
        #endif
        #if AIME_NGRAM_AUDIT
        let calls = zip(ZhiyiNGramTable.calls, initialCalls).map { $0 - $1 }
        precondition(calls[0] > 0 && calls[1] > 0 && calls[2] == 0 && calls[3] == 0)
        print("M09 实际模型调用，编码器、解码器、按行查表及异常次数 \(calls)")
        #endif
        print("知意整句、简拼与分隔符、后文纠错、下一词、边界及取消检查通过")
    }
}
