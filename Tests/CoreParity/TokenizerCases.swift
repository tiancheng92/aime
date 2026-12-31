import Foundation

#if AIME_TOKENIZER_BENCH
@main
#endif
enum TokenizerCases {
    #if AIME_TOKENIZER_BENCH
    static func main() throws {
        let count = try verify(resources: URL(fileURLWithPath: CommandLine.arguments[1]))
        let result: [String: Any] = ["checks": [count], "calls": VimeTokenizer.calls]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
    }
    #endif

    /// Number of individual context, candidate and batched token sequences compared.
    @discardableResult
    static func verify(resources: URL) throws -> Int {
        let url = resources.appendingPathComponent("vime-vocab.json")
        guard let tokenizer = VimeTokenizer(url: url) else { throw CocoaError(.fileReadCorruptFile) }
        let prompt = "已输入的上文: 今天天气很好"
        let texts = [
            prompt, "中文  English", "中 <mask> 国 ", "一<mask>龿", "中<mask>👋", "中<mask>\u{301}",
            "", " ", "   ", " a", "a  b ", "▁", "▁▁", "▁a▁b", "a▁b", "a▁\u{301}b",
            "<mask>", "<mask><mask>", "  <mask>  ", "中<mask>文", "a<mask>\u{301}b", "<<mask>>",
            "<MASK>", "<mas", "<bos>", "<0xE4>", "\0a\0b", "a\tb\r\nc", "a\u{a0}b\u{3000}c",
            "▁\u{301}", " \u{301}a", "a\u{600}▁b", "\u{301}a", "e\u{301}", "é", "lüè", "lu\u{308}e\u{300}",
            "你好世界", "请检查数学公式", "AIME 输入法  3D", "OpenAI接口", "中文English123！",
            "👋🏽", "👩‍💻🇨🇳", "👨‍👩‍👧‍👦", "☕️", "𠮷野家", "한글", "العربية", "\u{10ffff}",
            "a \u{903}b", "a \u{200d}b", "a \u{200c}b", "a<mask>\u{fe0f}b", "a\u{600}<mask>b",
            "a \u{1f3fb}b", "a \u{20e3}b", "a<mask>👩‍💻▁A", "👩‍💻<mask>韩▁𠮷",
            "同词", "同词", String(repeating: "中英 OpenAI🙂<mask>", count: 96)
        ]
        #if AIME_TOKENIZER_AUDIT
        let prior = VimeTokenizer.calls
        precondition(!tokenizer.encodeContext(prompt).isEmpty)
        var promptCalls = prior
        promptCalls[0] += 1
        precondition(VimeTokenizer.calls == promptCalls, "Decoder prompt should use a single Rust call")
        #endif
        // VimeML 800M SentencePiece reference outputs, including literal controls and byte fallback.
        let examples: [(String, [Int32])] = [
            ("我爱中国", [280, 496, 337]), ("床前明月光，", [1847, 347, 543, 294, 450, 264]),
            ("AIME 输入法", [3655, 7900, 268, 3262, 444]), ("🚀", [248, 167, 162, 136]),
            ("<CTX>", [4645, 8512, 1190, 2421]), ("解<mask>码", [943, 4645, 3891, 429, 900, 2421, 1741]),
            ("\n", [7]), (" bed   time ", [268, 876, 2358, 268, 268, 268, 5169, 4242, 268])
        ]
        for (text, ids) in examples {
            precondition(tokenizer.encodeContext(text) == ids && tokenizer.encodeCandidate(text) == ids)
        }
        func compare(_ tokenizer: VimeTokenizer, _ texts: [String], limits: [Int?]) -> Int {
            let candidates = texts.map(tokenizer.encodeCandidate)
            for i in texts.indices {
                precondition(tokenizer.encodeContext(texts[i]) == candidates[i])
            }
            for limit in limits {
                let batch = tokenizer.encodeCandidates(texts, limit: limit)
                precondition(batch.count == texts.count)
                for i in texts.indices {
                    let expected = candidates[i].prefix(limit ?? candidates[i].count)
                    precondition(batch[i].elementsEqual(expected), "Batch mismatch at \(i), limit \(String(describing: limit))")
                }
            }
            return texts.count * (2 + limits.count)
        }
        var count = compare(tokenizer, [], limits: [nil, 0])
        count += compare(tokenizer, [""], limits: [nil, 0, 1])
        count += compare(tokenizer, ["", "公式", "共识", "公示", "AIME v1", " ", "👋🏽", ""], limits: [nil, 1, 16])
        count += compare(tokenizer, texts, limits: [nil, 0, 1, 2, tokenizer.maxCandidateTokens, 65_537])
        for size in [12, 256, 257] {
            let batch = (0..<size).map { texts[$0 % (texts.count - 1)] }
            count += compare(tokenizer, batch, limits: [nil, 1, tokenizer.maxCandidateTokens])
        }
        // A Viterbi path can span the former 64 KiB cutoff, including in a batch.
        let almost = String(repeating: "🙂", count: 16_383) + "abc"
        let full = almost + "d"
        count += compare(tokenizer, [almost], limits: [nil, 16])
        count += compare(tokenizer, [full], limits: [nil, 16])
        count += compare(tokenizer, [full, "a"], limits: [16])
        count += compare(tokenizer, ["前", full + "e", "后"], limits: [nil, 16])

        #if AIME_TOKENIZER_BENCH
        let pieces = tokenizer.texts
        for start in stride(from: 0, to: pieces.count, by: 12) {
            let group = Array(pieces[start..<min(start + 12, pieces.count)])
            count += compare(tokenizer, group, limits: [nil, tokenizer.maxCandidateTokens])
            count += compare(tokenizer, [group.joined()], limits: [tokenizer.maxCandidateTokens])
        }
        #endif
        #if AIME_TOKENIZER_AUDIT
        let calls = VimeTokenizer.calls
        precondition(calls[0] > 0 && calls[1] > 0 && calls[2] == 0)
        #endif
        return count
    }
}
