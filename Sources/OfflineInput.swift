import CAimeCore
import CryptoKit
import Foundation
import Synchronization

/// Serialize VimeML decoding across clients. A cancelled keystroke waiting for the model costs no inference.
actor OfflineInput {
    static let shared = OfflineInput()

    /// Common Wanxiang words with their weights. Used only to demote rare or invented predictions.
    private var words: (root: URL, table: PredictionWeights?)?

    private static let warming = Atomic<Bool>(false)
    private static let ready = Atomic<Bool>(false)
    nonisolated static var decoderReady: Bool { ready.load(ordering: .relaxed) }

    /// Loads the decoder and the word table in the background, once per process. Called at launch and whenever
    /// someone types with prediction on, so turning prediction on later never makes the first one wait seconds.
    nonisolated static func prewarm(resources: URL) {
        guard warming.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { return }
        Task.detached(priority: .utility) { await shared.warmUp(resources: resources) }
    }

    /// The model stays resident. Its optional ranking table is memory
    /// mapped and can be reopened on demand after pressure or long idle.
    func releaseWordTable() {
        words = nil
    }

    /// Drop idle tensors without unloading the compiled models.
    func releaseScratch() {
        NeuralReranker.releaseScratch()
    }

    func warmUp(resources: URL) {
        if let decoder = VimeDecoder.shared(resources: resources) {
            _ = decoder.predict(context: "今天", limit: 1)
            Self.ready.store(true, ordering: .relaxed)
            // Leave the larger shape until the decoder has made its first prediction.
            if !Task.isCancelled { NeuralReranker.shared(resources: resources)?.prewarm(longerContext: true) }
        }
        _ = table(in: resources)?.lookup(["今天"])
    }

    func sentence(resources: URL, context: String, parts: [(text: String, literal: Bool)],
                  syllables: Set<Substring>) -> String? {
        guard !Task.isCancelled, !parts.isEmpty, let model = VimeDecoder.shared(resources: resources) else { return nil }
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
    /// to decode, so share the same complete-phrase scores as in-place disambiguation.
    func followupCorrection(resources: URL, context: String, original: String, alternatives: [String],
                            following: String) -> String? {
        guard !Task.isCancelled, !original.isEmpty, !following.isEmpty, !alternatives.isEmpty,
              let model = NeuralReranker.shared(resources: resources) else { return nil }
        return model.preferredHomophone(context: context, original: original, alternatives: alternatives,
                                        following: following)
    }

    /// Next words after `context`. `habits` are the user's own learned next words, offered first.
    func predictions(resources: URL, context: String, limit: Int, habits: [String] = []) -> [String] {
        guard !Task.isCancelled, (1...((Int.max - 8) / 2)).contains(limit),
              let model = VimeDecoder.shared(resources: resources) else { return [] }
        let english = context.last.map { $0.isASCII && $0.isLetter } == true
        if english {
            // English only offers punctuation, so suppress weak guesses when a space is more likely.
            let marks = model.scoredPredictions(context: context, limit: 1, marks: .english)
            return marks.compactMap { $0.score >= -2.5 ? $0.text : nil }
        }
        let quote = model.quotation(after: context)
        let preferred = (quote.map { [$0] } ?? []) + habits
        var first = Self.merge(ranked: [], habits: preferred, recent: context.suffix(6), limit: limit)
        if limit == 1 && !first.isEmpty { return first }
        // Leave room for multi-character words even when most first-step choices are single characters.
        let scored = model.scoredPredictions(context: context, limit: max(32, limit * 2 + 8), marks: .chinese)
        guard !Task.isCancelled else { return [] }
        // A confident missing character does not justify guessing the rest of the sentence.
        if quote == nil, let best = scored.first, best.score >= -0.5,
           best.text.count > 1 || Self.isPredictionMark(best.text),
           let sentence = model.completion(after: context), sentence.hasPrefix(best.text), !first.contains(sentence) {
            first.insert(sentence, at: 0)
        }
        guard !Task.isCancelled else { return [] }
        // 么办 is not a standalone word. Give a matching 怎么办 some credit across the caret.
        let words = scored.map(\.text)
        let last = String(context.suffix(1))
        let weights = table(in: resources)?.lookup(words + words.map { last + $0 }).map { values in
            words.indices.map { max(values[$0], values[words.count + $0] / 5) }
        }
        let ranked = Self.rank(scored, weights: weights)
        let rest = ranked.filter { word in !first.contains(where: { $0.hasPrefix(word) }) }
        return Self.merge(ranked: rest, habits: first, recent: context.suffix(6), limit: limit)
    }

    func insertion(resources: URL?, context: String, following: String, habits: [String]) -> String? {
        guard !Task.isCancelled, !context.isEmpty, !following.isEmpty else { return nil }
        let model = resources.flatMap { VimeDecoder.shared(resources: $0) }
        if let line = model?.quotation(after: context) {
            return VimeDecoder.missingPart(of: line, before: following)
        }
        let personal = habits.compactMap { VimeDecoder.missingPart(of: $0, before: following) }
        return model?.insertion(after: context, before: following, personal: personal) ?? personal.first
    }

    // MARK: - Ranking

    /// A word this many nats below the best one is a guess, not a prediction.
    static let predictionMargin: Float = 4
    /// Below this score (about 0.25% likely) a word is left out even when the best one is weak too.
    static let predictionFloor: Float = -6

    /// Compound punctuation also counts as a standalone mark.
    static func isPredictionMark(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isPunctuation || $0.isSymbol }
    }

    /// Dictionary words keep the model's order. Rare (weight under 2000) and unknown words lose up to a few nats.
    /// Common words get no bonus, so generic words such as 可以 or 我们 are not pushed further up.
    /// Weak words are dropped, so a large prediction count is a limit and the list is not padded to reach it.
    static func rank(_ scored: [(text: String, score: Float)], weights: [UInt32]?) -> [String] {
        precondition(weights == nil || weights?.count == scored.count)
        var ranked = [(text: String, score: Float)]()
        ranked.reserveCapacity(scored.count)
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
            // The table only contains words of two or more characters. A single may also be a word prefix.
            if item.text.count == 1 {
                if item.score >= -2.5 { ranked.append((item.text, item.score - 1)) }
                continue
            }
            // An unavailable table leaves model scores intact. Zero is an unknown word.
            let weight = weights?[i] ?? 2000
            let penalty = 1.5 * quality(weight == 0 ? nil : Int(weight), length: item.text.count)
            // A nearly certain name or compound should beat its first character even if unlisted.
            ranked.append((item.text, item.score + (item.score >= -0.3 ? max(-0.5, penalty) : penalty)))
        }
        ranked.sort { $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score }
        guard let best = ranked.first?.score else { return [] }
        let cutoff = max(best - predictionMargin, predictionFloor)
        // The best word always stays: the model's top guess is still the most useful one to offer.
        var words = [String]()
        var singles = 0
        for item in ranked where words.isEmpty || item.score >= cutoff {
            let single = item.text.count == 1 && !isPredictionMark(item.text)
            // Leave space for full words unless two fillings are both likely (生产环 → 境 / 节).
            if single && (singles == 2 || (singles == 1 && item.score < -3)) { continue }
            // A high-confidence single and its full word can both be useful, e.g. 么 and 么办.
            if words.contains(where: { previous in
                if previous.hasPrefix(item.text) { return !single || item.score < -1.5 }
                return item.text.hasPrefix(previous) && (previous.count > 1 || item.score < -2.5)
            }) { continue }
            if single { singles += 1 }
            words.append(item.text)
        }
        return words
    }

    private static func quality(_ weight: Int?, length: Int) -> Float {
        // Longer phrases are often valid compositions that no dictionary lists.
        guard let weight else { return length >= 4 ? -2 : -3 }
        let ratio = Float(max(weight, 1)) / 2000
        return max(-2, min(0, log(ratio)))
    }

    static func isJunk(_ text: String) -> Bool { VimeDecoder.isRepetition(text) }

    /// Learned words first, leaving at least one slot to the model when it has results. Model words that only extend
    /// the same start (什么样, 什么样子, 什么杂质…) are limited so the list stays varied.
    static func merge(ranked: [String], habits: [String], recent: Substring, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var result = [String](), seen = Set<String>()
        // List separators can recur within the same short context (苹果、香蕉、).
        func fresh(_ word: String) -> Bool {
            guard !word.isEmpty, seen.insert(word).inserted else { return false }
            if isPredictionMark(word) { return true }
            // Allow 谢 → 谢谢 without ever extending it to 谢谢谢.
            return word.count == 1 ? !recent.hasSuffix(word + word) : !recent.contains(word)
        }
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
