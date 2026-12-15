import CoreML
import Foundation
import os
import Synchronization
import CAimeCore

/// One model step. The score pointers borrow full rows of the live logp tensor.
enum DecoderSearch {
    struct Row {
        let scores: UnsafePointer<Float16>
        let ids: [Int]
        let score: Float
    }

    struct Pick {
        let token: Int
        let parent: Int
        let score: Float
    }

    #if AIME_BEAM_AUDIT
    private static let audit = Mutex([0, 0])
    static var calls: [Int] { audit.withLock { $0 } }
    @TaskLocal static var cancelAfterSelection = false
    @TaskLocal static var capture: (@Sendable ([Row], Int, Int, Bool) -> Void)?
    #endif

    static func select(_ rows: [Row], keep: Int, eos: Int, first: Bool) -> [Pick] {
        #if AIME_BEAM_AUDIT
        capture?(rows, keep, eos, first)
        #endif
        let result = rustSelect(rows, keep: keep, eos: eos, first: first)
        #if AIME_BEAM_AUDIT
        audit.withLock { $0[result == nil ? 1 : 0] += 1 }
        #endif
        return result ?? []
    }

    private static func rustSelect(_ rows: [Row], keep: Int, eos: Int, first: Bool) -> [Pick]? {
        guard (1...8).contains(rows.count), keep == 8 || keep == 16 || keep == 24,
              let eosID = Int32(exactly: eos) else { return nil }
        return withUnsafeTemporaryAllocation(of: AimeBeamRow.self, capacity: rows.count) { input in
            withUnsafeTemporaryAllocation(of: AimeBeamPick.self, capacity: rows.count * keep) { output in
                // Nest at most eight borrows. Every ID list must stay live through the same C call.
                func borrow(_ index: Int) -> Int32 {
                    if index == rows.count {
                        return aime_beam(input.baseAddress, rows.count, keep, eosID, first ? 1 : 0,
                                         output.baseAddress, output.count)
                    }
                    let row = rows[index]
                    return row.ids.withUnsafeBufferPointer { ids in
                        input[index] = AimeBeamRow(scores: row.scores, ids: ids.baseAddress,
                                                   count: ids.count, score: row.score)
                        return borrow(index + 1)
                    }
                }
                let count = Int(borrow(0))
                guard (0...output.count).contains(count) else { return nil }
                var result = [Pick]()
                result.reserveCapacity(count)
                for item in output.prefix(count) {
                    let token = Int(item.token), parent = Int(item.parent)
                    guard rows.indices.contains(parent), (0..<32_000).contains(token),
                          item.score.isFinite else { return nil }
                    result.append(Pick(token: token, parent: parent, score: item.score))
                }
                return result
            }
        }
    }
}

/// Feather-1212 decoding. All mutable beam state belongs to one request.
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
        let marks_zh: [Int]
        let marks_en: [Int]
        let allowed: [String: String]
    }

    // Indices into ZhiyiStep's start vectors and normalization masks.
    enum MarkLanguage {
        case chinese, english

        func stepMode(first: Bool) -> Int32 {
            switch self {
            case .chinese: 3
            case .english: first ? 4 : 5
            }
        }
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
        let marks = Set(vocab.marks_zh + vocab.marks_en)
        guard !vocab.marks_zh.isEmpty, !vocab.marks_en.isEmpty, marks.isDisjoint(with: vocab.zh),
              marks.allSatisfy({ vocab.texts.indices.contains($0) && !vocab.texts[$0].isEmpty }) else { return nil }
        prefixIDs = encoder.tokenizer.encodeContext(vocab.prefix)
        guard prefixIDs.count <= 160, vocab.prefix.isEmpty || !prefixIDs.isEmpty else { return nil }
        var byInitial = [Character: [Int]]()
        for (id, text) in vocab.texts.enumerated() where !marks.contains(id) {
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
        let tokens = encoder.tokenizer.encodeCandidates(candidates.map(\.text))
        guard tokens.count == candidates.count, tokens.allSatisfy({ !$0.isEmpty && $0.count <= Self.past + 1 }),
              let rescored = try? decode(context: context, forced: tokens, limit: candidates.count),
              rescored.count == candidates.count, !Task.isCancelled else { return Task.isCancelled ? nil : best.text }
        return zip(candidates, rescored).max { $0.0.score + 0.5 * $0.1.score < $1.0.score + 0.5 * $1.1.score }?.0.text
    }

    func predict(context: String, limit: Int) -> [String] {
        scoredPredictions(context: context, limit: limit).map(\.text)
    }

    /// Next words with their summed log-probabilities, best first.
    func scoredPredictions(context: String, limit: Int, marks: MarkLanguage? = nil) -> [(text: String, score: Float)] {
        guard limit > 0 else { return [] }
        // Completed words accumulate across steps even though only eight paths stay active.
        return (try? decode(context: context, marks: marks, limit: limit).map { ($0.text, $0.score) }) ?? []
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
                        forced: [[Int32]] = [], marks: MarkLanguage? = nil, limit: Int) throws -> [Hypothesis] {
        try Task.checkCancellation()
        let compose = !units.isEmpty
        let tokenizer = encoder.tokenizer
        let tail = String(context.suffix(512))
        let prompt = compose ? vocab.prefix + tail : tail
        var tokens = tokenizer.encodeContext(prompt)
        guard prompt.isEmpty || !tokens.isEmpty else { return [] }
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
        let extra = try MLMultiArray(shape: [1, 4, 64], dataType: .float16)
        let destination = UnsafeMutableBufferPointer(start: extra.half, count: extra.count)
        guard encoder.ngram.writeExtra(input, prefix: prefix, to: destination) else { return [] }
        try Task.checkCancellation()
        let encodedMemory = try memory.prediction(from: MLDictionaryFeatureProvider(dictionary: ["hidden": hidden, "extra": extra]))
        guard let cross = encodedMemory.featureValue(for: "cross")?.multiArrayValue,
              let slotStates = encodedMemory.featureValue(for: "slots")?.multiArrayValue,
              slotStates.dataType == .float16, slotStates.shape.map(\.intValue) == [1, length, 384],
              slotStates.strides.last?.intValue == 1 else { return [] }
        let crossMask = try MLMultiArray(zeros: [1, 1, length + 4])
        for i in input.count..<length { crossMask.half[i] = -10000 }

        // Reuse the context encoding for both starts. The general start scores punctuation,
        // while the word start keeps short, common words from losing their beam slots.
        let state = DecoderState(cross: cross, mask: crossMask, slots: slotStates, prefix: prefix)
        var results = marks == .english ? [] : try search(state, units: units, choices: choices, forced: forced, limit: limit)
        if let marks, let mark = try search(state, marks: marks, limit: 1).first {
            let index = results.firstIndex { $0.score < mark.score } ?? results.endIndex
            results.insert(mark, at: index)
            if results.count > limit { results.removeLast() }
        }
        return results
    }

    private struct DecoderState {
        let cross, mask, slots: MLMultiArray
        let prefix: Int
    }

    private func search(_ state: DecoderState, units: [Int32] = [], choices: [[Int]] = [],
                        forced: [[Int32]] = [], marks: MarkLanguage? = nil, limit: Int) throws -> [Hypothesis] {
        try Task.checkCancellation()
        let compose = !units.isEmpty
        let lm = !forced.isEmpty
        let width = Self.beam
        let prev = try MLMultiArray(zeros: [width], .int32)
        let position = try MLMultiArray(zeros: [1], .int32)
        let mode = try MLMultiArray(zeros: [1], .int32)
        let first = try MLMultiArray(zeros: [1])
        let slots = try MLMultiArray(zeros: [width, 384])
        let pastMask = try MLMultiArray(zeros: [1, 1, 1, Self.past + 1])
        for i in 0..<Self.past { pastMask.half[i] = -10000 }
        var past = try MLMultiArray(zeros: [4, 2, width, Self.past, 384])
        var scratch = try MLMultiArray(zeros: [4, 2, width, Self.past, 384])
        var beams = [Hypothesis](repeating: Hypothesis(), count: lm ? forced.count : 1)
        var done = [String: Float]()
        let last = marks != nil ? 1 : lm ? (forced.map(\.count).max() ?? 1) - 1 : (compose ? Self.past : 6)
        // Copy only the active prefix of each parent's KV cache, then append this step's two rows per layer.
        func commit(_ t: Int, _ beams: [Hypothesis], _ present: MLMultiArray) {
            // Core ML bridges strides to an NSNumber array. Resolve it and the
            // backing pointers once per step, before copying the eight layers.
            withExtendedLifetime((past, scratch, present)) {
                let strides = present.strides
                let layerStride = strides[0].intValue, pairStride = strides[1].intValue
                let parentStride = strides[2].intValue
                let previous = past.half, target = scratch.half, current = present.half
                for layer in 0..<8 {
                    let base = layer * width
                    let offset = (layer / 2) * layerStride + (layer % 2) * pairStride
                    for (j, beam) in beams.enumerated() {
                        let dst = target + (base + j) * Self.past * 384
                        let src = previous + (base + beam.parent) * Self.past * 384
                        dst.update(from: src, count: t * 384)
                        (dst + t * 384).update(from: current + offset + beam.parent * parentStride, count: 384)
                    }
                }
            }
            swap(&past, &scratch)
            pastMask.half[t] = 0
        }
        func worseThanFinished(_ score: Float) -> Bool {
            guard done.count >= limit else { return false }
            // Equal scores still compete. Only strictly better words count.
            var ahead = 0
            for value in done.values where value > score {
                ahead += 1
                if ahead == limit { return true }
            }
            return false
        }
        // Next-word search keeps only eight paths, which crowd onto a few starts (什么样, 什么样子…). Expand the
        // best first tokens in groups of eight instead, sharing the first step.
        // Short lists already fill from the best starts; only longer ones pay for the extra groups.
        let groups = compose || lm || marks != nil ? 1 : min(Self.firstTokenGroups, limit / 16 + 1)
        var firstTokens = [Hypothesis]()
        var firstPresent: MLMultiArray?
        var group = 0
        var t = 0
        while true {
            try Task.checkCancellation()
            mode.ints[0] = compose ? 2 : (lm ? 0 : (marks?.stepMode(first: t == 0) ?? 1))
            first.half[0] = t == 0 ? 1 : 0
            position.ints[0] = Int32(t)
            for (j, beam) in beams.enumerated() {
                prev.ints[j] = beam.previous
                if compose {
                    let offset = (state.prefix + beam.text.count) * state.slots.strides[1].intValue
                    (slots.half + j * 384).update(from: state.slots.half + offset, count: 384)
                }
            }
            let feed = try MLDictionaryFeatureProvider(dictionary: [
                "prev": prev, "position": position, "mode": mode, "first": first, "slots": slots,
                "past": past, "past_mask": pastMask, "cross": state.cross, "cross_mask": state.mask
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
            let stride = logp.strides[0].intValue
            if lm {
                for (j, beam) in beams.enumerated() {
                    let scores = logp.half + j * stride
                    var b = beam
                    b.parent = j
                    if t < forced[j].count {
                        b.previous = forced[j][t]
                        guard (0..<Self.vocab).contains(Int(b.previous)) else { return [] }
                        b.score += Float(scores[Int(b.previous)])
                        guard b.score.isFinite else { return [] }
                    }
                    next.append(b)
                }
                beams = next
                if t == last { return beams }
            } else {
                let eos = Int(encoder.tokenizer.eosID)
                let picks = withExtendedLifetime(logp) {
                    let scores = UnsafePointer(logp.half)
                    let rows = beams.enumerated().map { j, beam in
                        let offset = beam.text.count
                        let ids: [Int]
                        if compose {
                            ids = offset == units.count ? [eos] : choices[offset]
                        } else if t == last {
                            // A mark is a complete unit. Score its EOS under the original distribution.
                            ids = [eos]
                        } else if let marks {
                            ids = marks == .chinese ? vocab.marks_zh : vocab.marks_en
                        } else {
                            ids = vocab.zh
                        }
                        return DecoderSearch.Row(scores: scores + j * stride, ids: ids, score: beam.score)
                    }
                    return DecoderSearch.select(rows, keep: keep, eos: eos, first: t == 0)
                }
                #if AIME_BEAM_AUDIT
                if DecoderSearch.cancelAfterSelection { withUnsafeCurrentTask { $0?.cancel() } }
                #endif
                try Task.checkCancellation()
                for pick in picks {
                    let beam = beams[pick.parent]
                    if pick.token == eos {
                        if !compose && marks == nil && beam.text.count < 2 { continue }
                        if let old = done[beam.text] {
                            done[beam.text] = max(old, pick.score) + log1p(exp(-abs(old - pick.score)))
                        } else { done[beam.text] = pick.score }
                    } else if t < last {
                        next.append(Hypothesis(text: beam.text + vocab.texts[pick.token], score: pick.score,
                                               previous: Int32(pick.token), parent: pick.parent))
                    }
                }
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
