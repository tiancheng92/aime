import CAimeCore
import CryptoKit
import Foundation
import Synchronization

/// Serialize Core ML decoding across clients. A cancelled keystroke waiting for the model costs no inference.
actor OfflineInput {
    static let shared = OfflineInput()

    /// Common Wanxiang words with their weights. Used only to demote rare or invented predictions.
    private var words: (root: URL, table: PredictionWeights?)?

    private static let warming = Atomic<Bool>(false)

    /// Loads the decoder and the word table in the background, once per process. Called at launch and whenever
    /// someone types with prediction on, so turning prediction on later never makes the first one wait seconds.
    nonisolated static func prewarm(resources: URL) {
        guard warming.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { return }
        Task.detached(priority: .utility) { await shared.warmUp(resources: resources) }
    }

    func warmUp(resources: URL) {
        if let decoder = ZhiyiDecoder.shared(resources: resources) {
            _ = decoder.predict(context: "今天", limit: 1)
            // Warming at model load is too early. Keep this on the offline
            // actor, after the decoder's first prediction and off the key path.
            if !Task.isCancelled { NeuralReranker.shared(resources: resources)?.prewarmLongerContext() }
        }
        _ = table(in: resources)?.lookup(["今天"])
    }

    func sentence(resources: URL, context: String, parts: [(text: String, literal: Bool)],
                  syllables: Set<Substring>) -> String? {
        guard !Task.isCancelled, !parts.isEmpty, let model = ZhiyiDecoder.shared(resources: resources) else { return nil }
        var result = ""
        for part in parts {
            guard !Task.isCancelled else { return nil }
            if part.literal {
                result += part.text
            } else {
                guard let decoded = model.compose(context: context + result, spelling: part.text, syllables: syllables),
                      !decoded.isEmpty else { return nil }
                result += decoded
            }
        }
        return result
    }

    /// Rescore the homophones that were actually available at commit time. No spelling remains
    /// to decode, so give the reranker complete phrases without pinyin slots or a text cache.
    func followupCorrection(resources: URL, context: String, original: String, alternatives: [String],
                            following: String) -> String? {
        guard !Task.isCancelled, !original.isEmpty, !following.isEmpty, !alternatives.isEmpty,
              let model = NeuralReranker.shared(resources: resources) else { return nil }
        let words = [original] + alternatives.prefix(NeuralReranker.maxCandidates - 1)
        let phrases = words.map { $0 + following }
        // scoreRaw normally truncates long candidates. Here that could drop the evidence from
        // just one phrase and bias the comparison, so skip the entire group instead.
        guard !Task.isCancelled,
              let scores = model.scoreRaw(context: "", unitSlots: [], candidates: phrases, requireCompleteCandidates: true),
              let best = scores.indices.max(by: { scores[$0] < scores[$1] }), best != 0 else { return nil }

        // Require both a clear winner and a substantial gain over the *same* choice without
        // the new text. Otherwise a common homophone could keep displacing the user's word.
        let single = original.count == 1
        let margin: Float = single ? 2.5 : 1.25
        guard scores.indices.allSatisfy({ $0 == best || scores[best] - scores[$0] >= margin }),
              !Task.isCancelled, let prior = model.scoreRaw(context: "", unitSlots: [], candidates: words),
              (scores[best] - scores[0]) - (prior[best] - prior[0]) >= (single ? 3.5 : 2.5) else { return nil }

        // Let a strong left context veto the local match. Recheck only the proposed change
        // and the original, since other completions can skew a close contextual comparison.
        if !context.isEmpty {
            guard !Task.isCancelled,
                  let pair = model.scoreRaw(context: String(context.suffix(128)), unitSlots: [],
                                            candidates: [phrases[0], phrases[best]]),
                  pair[1] - pair[0] >= (single ? 1 : -1.5) else { return nil }
        }
        return Task.isCancelled ? nil : words[best]
    }

    /// Next words after `context`. `habits` are the user's own learned next words, offered first.
    func predictions(resources: URL, context: String, limit: Int, habits: [String] = []) -> [String] {
        guard !Task.isCancelled, (1...((Int.max - 8) / 2)).contains(limit),
              let model = ZhiyiDecoder.shared(resources: resources) else { return [] }
        // Over-generate: junk, near-duplicates and words already on screen are removed below.
        let english = context.last.map { $0.isASCII && $0.isLetter } == true
        let scored = model.scoredPredictions(context: context, limit: limit * 2 + 8,
                                             marks: english ? .english : .chinese)
        guard !Task.isCancelled else { return [] }
        if english { return Self.rank(scored, weights: nil) }
        let weights = table(in: resources)?.lookup(scored.map(\.text))
        let ranked = Self.rank(scored, weights: weights)
        guard !Task.isCancelled else { return [] }
        return Self.merge(ranked: ranked, habits: habits, recent: context.suffix(6), limit: limit)
    }

    // MARK: - Ranking

    /// A word this many nats below the best one is a guess, not a prediction.
    static let predictionMargin: Float = 4
    /// Below this score (about 0.25% likely) a word is left out even when the best one is weak too.
    static let predictionFloor: Float = -6

    /// Feather also uses two-character marks (…… and ——) and symbols such as ＋.
    static func isPredictionMark(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isPunctuation || $0.isSymbol }
    }

    /// Dictionary words keep the model's order; rare (weight under 2000) and unknown words lose up to a few nats.
    /// Common words get no bonus, so generic words such as 可以 or 我们 are not pushed further up.
    /// Weak words are dropped, so a large prediction count is a limit and the list is not padded to reach it.
    static func rank(_ scored: [(text: String, score: Float)], weights: [UInt32]?) -> [String] {
        precondition(weights == nil || weights?.count == scored.count)
        var ranked = [(text: String, score: Float)]()
        var hasMark = false
        for (i, item) in scored.enumerated() where !isJunk(item.text) {
            // The decoder already orders complete units by probability. Keep the best mark
            // without applying a dictionary penalty or crowding out the words with punctuation.
            if isPredictionMark(item.text) {
                guard !hasMark, item.score >= -4 else { continue }
                hasMark = true
                ranked.append(item)
                continue
            }
            // An unavailable table leaves model scores intact. Zero is an unknown word.
            let weight = weights?[i] ?? 2000
            ranked.append((item.text, item.score + 1.5 * quality(weight == 0 ? nil : Int(weight), length: item.text.count)))
        }
        ranked.sort { $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score }
        guard let best = ranked.first?.score else { return [] }
        let cutoff = max(best - predictionMargin, predictionFloor)
        // The best word always stays: the model's top guess is still the most useful one to offer.
        return ranked.enumerated().compactMap { $0.offset == 0 || $0.element.score >= cutoff ? $0.element.text : nil }
    }

    private static func quality(_ weight: Int?, length: Int) -> Float {
        // Longer phrases are often valid compositions that no dictionary lists.
        guard let weight else { return length >= 4 ? -2 : -3 }
        let ratio = Float(max(weight, 1)) / 2000
        return max(-2, min(0, log(ratio)))
    }

    /// Three identical characters in a row (留留留) or a word that repeats its own first half (公司公司).
    static func isJunk(_ text: String) -> Bool {
        let chars = Array(text)
        if chars.count >= 3, (2..<chars.count).contains(where: { chars[$0] == chars[$0 - 1] && chars[$0] == chars[$0 - 2] }) {
            return true
        }
        return chars.count >= 4 && chars.count % 2 == 0 && chars[..<(chars.count / 2)] == chars[(chars.count / 2)...]
    }

    /// Learned words first, leaving at least one slot to the model when it has results. Model words that only extend
    /// the same start (什么样, 什么样子, 什么杂质…) are limited so the list stays varied.
    static func merge(ranked: [String], habits: [String], recent: Substring, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var result = [String](), seen = Set<String>()
        // List separators can recur within the same short context (苹果、香蕉、).
        let fresh = { (word: String) in (isPredictionMark(word) || !recent.contains(word)) && seen.insert(word).inserted }
        let habitSlots = ranked.isEmpty || limit == 1 ? limit : limit - 1
        for word in habits where result.count < habitSlots && fresh(word) { result.append(word) }
        var byPrefix = [String: Int](), byFirst = [Character: Int]()
        for word in ranked where result.count < limit {
            let prefix = String(word.prefix(2))
            guard byPrefix[prefix, default: 0] < 2, word.first.map({ byFirst[$0, default: 0] < 3 }) ?? false,
                  fresh(word) else { continue }
            byPrefix[prefix, default: 0] += 1
            if let first = word.first { byFirst[first, default: 0] += 1 }
            result.append(word)
        }
        return result
    }

    private func table(in resources: URL) -> PredictionWeights? {
        if words?.root != resources {
            words = (resources, PredictionWeights(resources: resources))
        }
        return words?.table
    }
}

/// Owned by the decoder actor. No pointers to the signed resource escape a call.
struct PredictionWeights {
    private let data: Data

    init?(resources: URL) {
        let url = resources.appendingPathComponent("prediction-words.bin")
        guard let file = try? Data(contentsOf: url, options: .mappedIfSafe), file.count > 32,
              file.starts(with: "AIMEPRD1".utf8),
              SHA256.hash(data: file.dropLast(32)).elementsEqual(file.suffix(32)) else { return nil }
        data = file
    }

    func lookup(_ words: [String]) -> [UInt32]? {
        if words.isEmpty { return [] }
        guard words.count <= Int32.max else { return nil }
        var bytes = [UInt8](), ends = [UInt32]()
        bytes.reserveCapacity(words.count * 9)
        ends.reserveCapacity(words.count)
        for word in words {
            guard word.utf8.count <= Int(UInt32.max) - bytes.count else { return nil }
            bytes.append(contentsOf: word.utf8)
            ends.append(UInt32(bytes.count))
        }
        var weights = [UInt32](repeating: 0, count: words.count)
        let count = data.withUnsafeBytes { buffer in
            aime_prediction_weights(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count - 32,
                                    bytes, bytes.count, ends, ends.count, &weights)
        }
        return count == words.count ? weights : nil
    }
}
