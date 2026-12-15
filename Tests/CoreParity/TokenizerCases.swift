import Foundation
import CryptoKit

#if AIME_TOKENIZER_BENCH
@main
#endif
enum TokenizerCases {
    #if AIME_TOKENIZER_BENCH
    static func main() throws {
        let count = try verify(resources: URL(fileURLWithPath: CommandLine.arguments[1]))
        let result: [String: Any] = ["checks": [count], "calls": ZhiyiTokenizer.calls]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
    }
    #endif

    /// Number of individual context, candidate and batched token sequences compared.
    @discardableResult
    static func verify(resources: URL) throws -> Int {
        let url = resources.appendingPathComponent("zhiyi_vocab.json")
        guard let tokenizer = ZhiyiTokenizer(url: url) else { throw CocoaError(.fileReadCorruptFile) }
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
        let prior = ZhiyiTokenizer.calls
        precondition(!tokenizer.encodeContext(prompt).isEmpty)
        var promptCalls = prior
        promptCalls[0] += 1
        precondition(ZhiyiTokenizer.calls == promptCalls, "Decoder prompt should use a single Rust call")
        #endif
        // SHA-256 of a6db3dd's context and candidate output in corpus order.
        // Each sequence starts with its Int32 length, followed by Int32 IDs (little endian).
        var words = [Int32]()
        func verifyDigest(_ expected: String) {
            let actual = words.withUnsafeBytes { SHA256.hash(data: $0) }.map { String(format: "%02x", $0) }.joined()
            precondition(actual == expected, "Zhiyi token digest mismatch: \(actual)")
            words.removeAll(keepingCapacity: true)
        }
        func compare(_ tokenizer: ZhiyiTokenizer, _ texts: [String], limits: [Int?]) -> Int {
            let candidates = texts.map(tokenizer.encodeCandidate)
            for i in texts.indices {
                for ids in [tokenizer.encodeContext(texts[i]), candidates[i]] {
                    words.append(Int32(ids.count).littleEndian)
                    words.append(contentsOf: ids.map(\.littleEndian))
                }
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

        verifyDigest("0eebe05a6d494c51a59b4b35ea1077cae6ab3b5746513aaa5f36e466833f5ddc")

        #if AIME_TOKENIZER_BENCH
        guard let document = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let rows = document["vocab"] as? [[Any]], !rows.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Keep the original order and duplicate entries, including spellings
        // of controls and byte tokens as literal user text.
        let pieces = rows.compactMap { $0.first as? String }
        for start in stride(from: 0, to: pieces.count, by: 12) {
            let group = Array(pieces[start..<min(start + 12, pieces.count)])
            count += compare(tokenizer, group, limits: [nil, tokenizer.maxCandidateTokens])
            count += compare(tokenizer, [group.joined()], limits: [tokenizer.maxCandidateTokens])
        }
        verifyDigest("911d7d8fa5ca6227d0765576fd06290632bbec327060e379753704ee696410eb")
        #endif

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let small = try fixture(in: directory)
        // Independent expectations prevent a shared loader bug from making
        // two broken paths agree on token IDs.
        let expected: [(String, [Int32])] = [
            ("", []), ("a", [9]), ("ab", [8]), ("aa", [9, 9]), ("abc", [9, 23]),
            ("🙂", [16, 13, 14, 15]), ("Ω", [3, 3]), ("é", [20]), ("e\u{301}", [21]),
            ("a b", [9, 5, 7]), ("a▁\u{301}b", [18]), ("<mask><mask>", [5, 5])
        ]
        for (text, ids) in expected {
            guard small.encodeCandidate(text) == ids else { fatalError("Fixture mismatch for \(text.debugDescription)") }
        }
        precondition(small.encodeContext("a") == [19] && small.encodeContext("▁a") == [19])
        count += compare(small, expected.map { $0.0 } + texts, limits: [nil, 0, 1, 3, 4, 16])
        verifyDigest("d0b5bc984fa23a5a31831a6dca7859d21006d0be39f3be58e01aa72ac147fc25")
        #if AIME_TOKENIZER_AUDIT
        let calls = ZhiyiTokenizer.calls
        precondition(calls[0] > 0 && calls[1] > 0 && calls[2] == 0, "Unexpected calls: \(calls)")
        #endif
        return count
    }

    private static func fixture(in directory: URL) throws -> ZhiyiTokenizer {
        // The later "a" wins despite its lower score. Equal paths retain
        // the first arrival. Only selected bytes have fallback tokens.
        let rows: [[Any]] = [
            ["<pad>", 0], ["<eos>", 0], ["<bos>", 0], ["<unk>", 0], ["<mask>", 0],
            ["▁", 0], ["a", 3], ["b", -1], ["ab", -2], ["a", -1], ["aa", -3], ["ba", -1],
            ["<0xF0>", 0], ["<0x9F>", 0], ["<0x99>", 0], ["<0x82>", 0], ["<0xF0>", 0],
            ["a▁b", 50], ["a▁\u{301}b", 50], ["▁a", -1], ["é", -1], ["e\u{301}", -1],
            ["c", -1], ["bc", -2]
        ]
        let document: [String: Any] = [
            "bos": 2, "eos": 1, "unk": 3, "mask": 4, "context_tokens": 128, "candidate_tokens": 16,
            "max_slots": 24, "vocab": rows, "units": [String: Int32]()
        ]
        let url = directory.appendingPathComponent("vocab.json")
        try JSONSerialization.data(withJSONObject: document).write(to: url)
        guard let tokenizer = ZhiyiTokenizer(url: url) else { throw CocoaError(.fileReadCorruptFile) }
        return tokenizer
    }
}
