import CoreML
import Foundation
import os
import Synchronization

/// Simplified Chinese decoding for zhen-feather-1206. All mutable beam state belongs to one request.
final class ZhiyiDecoder: @unchecked Sendable {
    private static let instances = Mutex<[String: ZhiyiDecoder]>([:])
    /// Missing or broken resources are retried at most once a minute instead of on every keystroke.
    private static let failures = Mutex<[String: TimeInterval]>([:])
    private static let beam = 8
    private static let past = 20
    private static let firstTokenGroups = 3
    private static let vocab = 32_000

    private struct Vocabulary: Decodable {
        let prefix: String
        let texts: [String]
        let zh: [Int]
        let allowed: [String: String]
    }

    private let encoder: NeuralReranker
    private let memory: MLModel
    private let step: MLModel
    private let vocab: Vocabulary
    private let byInitial: [Character: [Int]]
    private let prefixIDs: [Int32]

    static func shared(resources: URL) -> ZhiyiDecoder? {
        let key = resources.standardizedFileURL.path
        if let existing = instances.withLock({ $0[key] }) { return existing }
        let now = ProcessInfo.processInfo.systemUptime
        if let failed = failures.withLock({ $0[key] }), now - failed < 60 { return nil }
        guard let created = ZhiyiDecoder(resources: resources) else {
            failures.withLock { $0[key] = now }
            return nil
        }
        return instances.withLock { map in
            if let existing = map[key] { return existing }
            map[key] = created
            return created
        }
    }

    private init?(resources: URL) {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let encoder = NeuralReranker.shared(resources: resources),
              let data = try? Data(contentsOf: resources.appendingPathComponent("zhiyi_decoder.json")),
              let vocab = try? JSONDecoder().decode(Vocabulary.self, from: data),
              vocab.texts.count == Self.vocab, vocab.zh.allSatisfy(vocab.texts.indices.contains),
              let memory = try? MLModel(contentsOf: resources.appendingPathComponent("ZhiyiMemory.mlmodelc"), configuration: config),
              let step = try? MLModel(contentsOf: resources.appendingPathComponent("ZhiyiStep.mlmodelc"), configuration: config)
        else { return nil }
        self.encoder = encoder
        self.memory = memory
        self.step = step
        self.vocab = vocab
        prefixIDs = encoder.tokenizer.encodeContext(vocab.prefix)
        var byInitial = [Character: [Int]]()
        for (id, text) in vocab.texts.enumerated() {
            if let first = text.first { byInitial[first, default: []].append(id) }
        }
        self.byInitial = byInitial
    }

    func compose(context: String, spelling: String, syllables: Set<Substring>) -> String? {
        guard !Task.isCancelled, let units = segment(spelling, syllables: syllables), !units.isEmpty else { return nil }
        // The step model keeps `past` tokens of history. Longer spellings decode as consecutive, evenly sized
        // pieces, each continuing from the text already composed.
        let piece = min(Self.past, encoder.tokenizer.maxSlots)
        let count = (units.count + piece - 1) / piece
        let size = (units.count + count - 1) / count
        var result = ""
        for start in stride(from: 0, to: units.count, by: size) {
            guard let text = compose(context: context + result, units: Array(units[start..<min(start + size, units.count)]))
            else { return nil }
            result += text
        }
        return result
    }

    private func compose(context: String, units: [String]) -> String? {
        guard !Task.isCancelled else { return nil }
        let ids = units.compactMap { encoder.tokenizer.units[$0] }
        let chars = units.map { Set(vocab.allowed[$0] ?? "") }
        guard ids.count == units.count, chars.allSatisfy({ !$0.isEmpty }) else { return nil }
        // Precompute allowed token rows once per pointer, independent of beam history.
        let choices = chars.indices.map { i in
            chars[i].flatMap { byInitial[$0] ?? [] }.filter { id in
                let text = vocab.texts[id]
                return i + text.count <= chars.count &&
                    text.enumerated().allSatisfy { chars[i + $0.offset].contains($0.element) }
            }.sorted()
        }
        guard let candidates = try? decode(context: context, units: ids, choices: choices, limit: Self.beam),
              let best = candidates.first, !Task.isCancelled else { return nil }
        guard candidates.count > 1 else { return best.text }
        // Upstream compose_lm: teacher-force the beam in one batch, with the unbiased LM start and no EOS.
        let tokens = candidates.map { encoder.tokenizer.encodeCandidate($0.text) }
        guard tokens.allSatisfy({ !$0.isEmpty && $0.count <= Self.past + 1 }),
              let rescored = try? decode(context: context, forced: tokens, limit: candidates.count),
              rescored.count == candidates.count, !Task.isCancelled else { return Task.isCancelled ? nil : best.text }
        return zip(candidates, rescored).max { $0.0.score + 0.5 * $0.1.score < $1.0.score + 0.5 * $1.1.score }?.0.text
    }

    func predict(context: String, limit: Int) -> [String] {
        scoredPredictions(context: context, limit: limit).map(\.text)
    }

    /// Next words with their summed log-probabilities, best first.
    func scoredPredictions(context: String, limit: Int) -> [(text: String, score: Float)] {
        guard limit > 0 else { return [] }
        // Completed words accumulate across steps even though only eight paths stay active.
        return (try? decode(context: context, limit: limit).map { ($0.text, $0.score) }) ?? []
    }

    // Prefer a complete segmentation to a greedy split that leaves dangling consonants.
    private func segment(_ spelling: String, syllables: Set<Substring>) -> [String]? {
        let limit = encoder.tokenizer.maxSlots
        // The same input bound as the engine's sentence segments. Long readings are split before decoding.
        guard !spelling.isEmpty, spelling.utf8.count <= 192,
              spelling.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 }) else { return nil }
        var units = [String]()
        for chunk in spelling.split(separator: "'", omittingEmptySubsequences: false) {
            let bytes = Array(chunk.utf8)
            guard !bytes.isEmpty else { return nil }
            var cost = [Int](repeating: Int.max, count: bytes.count + 1)
            var path = [String](repeating: "", count: bytes.count)
            cost[bytes.count] = 0
            for i in bytes.indices.reversed() {
                for end in stride(from: min(i + 6, bytes.count), through: i + 1, by: -1) where cost[end] != Int.max {
                    let s = String(decoding: bytes[i..<end], as: UTF8.self)
                    let full = syllables.contains(s[...]) && encoder.tokenizer.units["f:" + s] != nil
                    let unit = (full ? "f:" : "p:") + s
                    let candidate = cost[end] + (full ? 1 : limit + 1)
                    if candidate < cost[i], vocab.allowed[unit] != nil {
                        cost[i] = candidate
                        path[i] = unit
                    }
                }
            }
            var i = 0
            while i < bytes.count {
                guard !path[i].isEmpty else { return nil }
                units.append(path[i])
                i += path[i].utf8.count - 2
            }
        }
        return units
    }

    private struct Hypothesis {
        var text = ""
        var score: Float = 0
        var previous: Int32 = 0
        var parent = 0
    }

    private func decode(context: String, units: [Int32] = [], choices: [[Int]] = [],
                        forced: [[Int32]] = [], limit: Int) throws -> [Hypothesis] {
        try Task.checkCancellation()
        let compose = !units.isEmpty
        let lm = !forced.isEmpty
        let tokenizer = encoder.tokenizer
        let tail = String(context.suffix(512))
        var tokens = tokenizer.encodeContext(compose ? vocab.prefix + tail : tail)
        if compose, tokens.count > 160 {
            tokens = prefixIDs + tokens.suffix(160 - prefixIDs.count)
        } else if !compose {
            tokens = Array(tokens.suffix(tokenizer.maxContextTokens))
        }
        var input = [tokenizer.bosID] + tokens + [tokenizer.eosID]
        let prefix = input.count
        var uids = [Int32](repeating: 0, count: prefix)
        if compose {
            input += Array(repeating: tokenizer.maskID, count: units.count) + [tokenizer.eosID]
            uids += units + [0]
        }
        guard let encoded = encoder.encode(inputIDs: input, unitIDs: uids, prefixLen: prefix),
              let hidden = encoded.featureValue(for: "hidden")?.multiArrayValue,
              hidden.dataType == .float16, hidden.count % 256 == 0, hidden.count / 256 >= input.count else { return [] }
        let length = hidden.count / 256
        let table = encoder.ngram
        let none = ZhiyiNGramTable.noneID
        func left(_ offset: Int) -> Int64 {
            let index = prefix - 1 - offset
            return index >= 0 ? table.oldID(for: input[index]) : none
        }
        let rows = [table.hash2(salt: 11, left(2), left(1)),
                    table.hash3(salt: 12, left(3), left(2), left(1)),
                    table.hash2(salt: 13, none, none), table.hash2(salt: 14, left(1), none)]
        let extra = try MLMultiArray(zeros: [1, 4, 64])
        for (i, row) in rows.enumerated() { table.writeRow(row, to: extra.half + i * 64) }
        try Task.checkCancellation()
        let encodedMemory = try memory.prediction(from: MLDictionaryFeatureProvider(dictionary: ["hidden": hidden, "extra": extra]))
        guard let cross = encodedMemory.featureValue(for: "cross")?.multiArrayValue,
              let slotStates = encodedMemory.featureValue(for: "slots")?.multiArrayValue,
              slotStates.dataType == .float16, slotStates.shape.map(\.intValue) == [1, length, 384],
              slotStates.strides.last?.intValue == 1 else { return [] }
        let crossMask = try MLMultiArray(zeros: [1, 1, length + 4])
        for i in input.count..<length { crossMask.half[i] = -10000 }

        let width = Self.beam
        let prev = try MLMultiArray(zeros: [width], .int32)
        let position = try MLMultiArray(zeros: [1], .int32)
        let mode = try MLMultiArray(zeros: [1], .int32)
        mode.ints[0] = compose ? 2 : (lm ? 0 : 1)
        let first = try MLMultiArray(zeros: [1])
        let slots = try MLMultiArray(zeros: [width, 384])
        let pastMask = try MLMultiArray(zeros: [1, 1, 1, Self.past + 1])
        for i in 0..<Self.past { pastMask.half[i] = -10000 }
        var past = try MLMultiArray(zeros: [4, 2, width, Self.past, 384])
        var scratch = try MLMultiArray(zeros: [4, 2, width, Self.past, 384])
        var beams = [Hypothesis](repeating: Hypothesis(), count: lm ? forced.count : 1)
        var done = [String: Float]()
        let last = lm ? (forced.map(\.count).max() ?? 1) - 1 : (compose ? Self.past : 6)
        // Copy only the active prefix of each parent's KV cache, then append this step's two rows per layer.
        func commit(_ t: Int, _ beams: [Hypothesis], _ present: MLMultiArray) {
            for layer in 0..<8 {
                let base = layer * width
                let offset = (layer / 2) * present.strides[0].intValue + (layer % 2) * present.strides[1].intValue
                for (j, beam) in beams.enumerated() {
                    let dst = scratch.half + (base + j) * Self.past * 384
                    let src = past.half + (base + beam.parent) * Self.past * 384
                    dst.update(from: src, count: t * 384)
                    (dst + t * 384).update(from: present.half + offset + beam.parent * present.strides[2].intValue, count: 384)
                }
            }
            swap(&past, &scratch)
            pastMask.half[t] = 0
        }
        func worseThanFinished(_ score: Float) -> Bool {
            done.count >= limit && score < done.values.sorted(by: >)[limit - 1]
        }
        // Next-word search keeps only eight paths, which crowd onto a few starts (什么样, 什么样子…). Expand the
        // best first tokens in groups of eight instead, sharing the first step.
        // Short lists already fill from the best starts; only longer ones pay for the extra groups.
        let groups = compose || lm ? 1 : min(Self.firstTokenGroups, limit / 16 + 1)
        var firstTokens = [Hypothesis]()
        var firstPresent: MLMultiArray?
        var group = 0
        var t = 0
        while true {
            try Task.checkCancellation()
            first.half[0] = t == 0 ? 1 : 0
            position.ints[0] = Int32(t)
            for (j, beam) in beams.enumerated() {
                prev.ints[j] = beam.previous
                if compose {
                    let offset = (prefix + beam.text.count) * slotStates.strides[1].intValue
                    (slots.half + j * 384).update(from: slotStates.half + offset, count: 384)
                }
            }
            let feed = try MLDictionaryFeatureProvider(dictionary: [
                "prev": prev, "position": position, "mode": mode, "first": first, "slots": slots,
                "past": past, "past_mask": pastMask, "cross": cross, "cross_mask": crossMask
            ])
            let result = try step.prediction(from: feed)
            try Task.checkCancellation()
            guard let logp = result.featureValue(for: "logp")?.multiArrayValue,
                  let present = result.featureValue(for: "present")?.multiArrayValue,
                  logp.dataType == .float16, logp.shape.map(\.intValue) == [width, Self.vocab],
                  logp.strides.last?.intValue == 1,
                  present.dataType == .float16, present.shape.map(\.intValue) == [4, 2, width, 384],
                  present.strides.last?.intValue == 1 else { return [] }
            let keep = t == 0 ? width * groups : width
            var next = [Hypothesis]()
            for (j, beam) in beams.enumerated() {
                let scores = logp.half + j * logp.strides[0].intValue
                if lm {
                    var b = beam
                    b.parent = j
                    if t < forced[j].count {
                        b.previous = forced[j][t]
                        guard (0..<Self.vocab).contains(Int(b.previous)) else { return [] }
                        b.score += Float(scores[Int(b.previous)])
                        guard b.score.isFinite else { return [] }
                    }
                    next.append(b)
                    continue
                }
                let offset = beam.text.count
                let eos = Int(tokenizer.eosID)
                let ids = compose ? (offset == units.count ? [eos] : choices[offset]) : (t == last ? [eos] : vocab.zh)
                var best = [(Int, Float)]()
                var cutoff = -Float.infinity
                for id in ids {
                    if id == eos && t == 0 { continue }
                    let score = Float(scores[id])
                    guard score.isFinite, score > cutoff else { continue }
                    let at = best.firstIndex { $0.1 < score } ?? best.count
                    best.insert((id, score), at: at)
                    if best.count > keep { best.removeLast() }
                    if best.count == keep { cutoff = best[keep - 1].1 }
                }
                for (id, score) in best {
                    let total = beam.score + score
                    if id == eos {
                        if !compose && offset < 2 { continue }
                        if let old = done[beam.text] {
                            done[beam.text] = max(old, total) + log1p(exp(-abs(old - total)))
                        } else { done[beam.text] = total }
                    } else if t < last {
                        next.append(Hypothesis(text: beam.text + vocab.texts[id], score: total,
                                               previous: Int32(id), parent: j))
                    }
                }
            }
            if lm {
                beams = next
                if t == last { return beams }
            } else {
                next.sort { $0.score > $1.score }
                if t == 0 && groups > 1 {
                    firstTokens = next
                    firstPresent = present
                }
                beams = Array(next.prefix(width))
                if beams.isEmpty || worseThanFinished(beams[0].score) || t >= Self.past {
                    // This group is finished. Start the next group of first tokens from the shared first step.
                    group += 1
                    guard let firstPresent, group * width < firstTokens.count else { break }
                    beams = Array(firstTokens[(group * width)..<min(firstTokens.count, (group + 1) * width)])
                    guard !worseThanFinished(beams[0].score) else { break }
                    for i in 0..<Self.past { pastMask.half[i] = -10000 }
                    commit(0, beams, firstPresent)
                    t = 1
                    continue
                }
            }
            guard t < Self.past else { break }
            commit(t, beams, present)
            t += 1
        }
        var ranked = done.map { Hypothesis(text: $0.key, score: $0.value) }
        ranked.sort { $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score }
        return Array(ranked.prefix(limit))
    }
}

private extension MLMultiArray {
    convenience init(zeros shape: [Int], _ type: MLMultiArrayDataType = .float16) throws {
        try self.init(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        memset(dataPointer, 0, count * (type == .int32 ? 4 : 2))
    }
    var half: UnsafeMutablePointer<Float16> { dataPointer.assumingMemoryBound(to: Float16.self) }
    var ints: UnsafeMutablePointer<Int32> { dataPointer.assumingMemoryBound(to: Int32.self) }
}
