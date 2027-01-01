import Foundation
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
        guard (1...16).contains(rows.count), keep == 8 || keep == 16 || keep == 24,
              let eosID = Int32(exactly: eos) else { return nil }
        return withUnsafeTemporaryAllocation(of: AimeBeamRow.self, capacity: rows.count) { input in
            withUnsafeTemporaryAllocation(of: AimeBeamPick.self, capacity: rows.count * keep) { output in
                // Nest at most sixteen borrows. Every ID list must stay live through the same C call.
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
                    guard rows.indices.contains(parent), (0..<12_288).contains(token),
                          item.score.isFinite else { return nil }
                    result.append(Pick(token: token, parent: parent, score: item.score))
                }
                return result
            }
        }
    }
}

/// A pinned VimeML zh-v2 model provides pinyin-constrained decoding and free continuation.
final class VimeDecoder: @unchecked Sendable {
    enum MarkLanguage { case chinese, english }

    private static let instances = Mutex<[URL: VimeDecoder]>([:])
    private let model: NeuralReranker
    private let texts: [String]
    private let index: Readings
    private let longest: Int
    private let quotations: [String: String]
    private let han: [[Int]]
    private let byPrefix: [String: [Int]]
    private let marks: [MarkLanguage: [Int]]
    private static let width = 16

    private struct Readings: Decodable {
        let moves: [String: [Int]]
        let readings: [String: Set<String>]
    }

    static func shared(resources: URL) -> VimeDecoder? {
        instances.withLock { cache in
            if let existing = cache[resources] { return existing }
            guard let decoder = VimeDecoder(resources: resources) else { return nil }
            cache[resources] = decoder
            return decoder
        }
    }

    private init?(resources: URL) {
        func load<T: Decodable>(_ name: String) -> T? {
            guard let data = try? Data(contentsOf: resources.appendingPathComponent(name)) else { return nil }
            return try? JSONDecoder().decode(T.self, from: data)
        }
        guard let model = NeuralReranker.shared(resources: resources),
              let index: Readings = load("vime-readings.json"), !index.moves.isEmpty,
              index.moves.values.allSatisfy({ $0.allSatisfy { (264..<VimeTokenizer.size).contains($0) } })
        else { return nil }
        self.model = model
        self.index = index
        self.longest = index.moves.keys.map(\.utf8.count).max() ?? 0
        self.quotations = load("vime-quotes.json") ?? [:]
        let tokens = model.tokenizer.texts
        self.texts = tokens
        var byPrefix = [String: [Int]]()
        var han = [[Int]](repeating: [], count: 7)
        var marks: [MarkLanguage: [Int]] = [.english: [], .chinese: []]
        for i in 264..<tokens.count {
            let text = tokens[i]
            if text.unicodeScalars.allSatisfy(\.properties.isIdeographic) {
                for length in 1..<text.count {
                    byPrefix[String(text.prefix(length)), default: []].append(i)
                }
                if text.count <= 6 {
                    for length in text.count...6 { han[length].append(i) }
                }
            } else if text.count == 1, "，。！？、：；）》】”’".contains(text) {
                marks[.chinese]?.append(i)
            } else if text.count == 1, ",.?!:;)".contains(text) {
                marks[.english]?.append(i)
            }
        }
        self.byPrefix = byPrefix
        self.han = han
        self.marks = marks
    }

    private struct Path {
        var ids = [Int32]()
        var score: Float = 0
        var parent: Int32
        var overlap = 0
    }

    // One list of choices per parent, with log probabilities already normalized across the full vocabulary.
    private func expand(_ paths: [Path], scores: [Float16], choices: [[Int]]) -> [Path] {
        let picks = scores.withUnsafeBufferPointer { buffer in
            let rows = paths.indices.map { i in
                DecoderSearch.Row(scores: buffer.baseAddress! + i * VimeTokenizer.size,
                                  ids: choices.count == 1 ? choices[0] : choices[i], score: paths[i].score)
            }
            return DecoderSearch.select(rows, keep: Self.width, eos: 3, first: true)
        }
        #if AIME_BEAM_AUDIT
        if DecoderSearch.cancelAfterSelection { withUnsafeCurrentTask { $0?.cancel() } }
        #endif
        return picks.map { pick in
            let path = paths[pick.parent]
            return Path(ids: path.ids + [Int32(pick.token)], score: pick.score, parent: path.parent, overlap: path.overlap)
        }
    }

    private func text(_ path: Path) -> String {
        let full = path.ids.map { texts[Int($0)] }.joined()
        return path.overlap == 0 ? full : String(full.dropFirst(path.overlap))
    }

    func compose(context: String, spelling: String, syllables: Set<Substring>) -> String? {
        guard !Task.isCancelled, !spelling.isEmpty, spelling.utf8.count <= 192,
              spelling.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 }) else { return nil }
        let chunks = spelling.split(separator: "'", omittingEmptySubsequences: false)
        guard chunks.allSatisfy({ !$0.isEmpty }) else { return nil }
        let keys = chunks.joined()
        let bytes = Array(keys.utf8)
        let size = bytes.count
        let explicit = chunks.count > 1 && chunks.allSatisfy {
            syllables.contains($0) || $0.count == 1 || ["zh", "ch", "sh"].contains($0)
        }
        var boundaries = [0: 0], offset = 0
        for (i, chunk) in chunks.enumerated() {
            offset += chunk.utf8.count
            boundaries[offset] = i + 1
        }
        var moves = [[(end: Int, tokens: [Int])]](repeating: [], count: size + 1)
        var full = [[Int]](repeating: [], count: size + 1)
        // With no surrounding text, keep standalone readings such as yishen distinct from yisheng.
        let shortStandalone = context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && size < 10
        let allowCompletion = chunks.count == 1 && size >= 5 && !shortStandalone
        for start in bytes.indices.reversed() {
            if explicit && boundaries[start] == nil { continue }
            for end in (start + 1)...min(size, start + longest) where end == size || !moves[end].isEmpty {
                let code = String(decoding: bytes[start..<end], as: UTF8.self)
                let exact = index.moves[code]
                var ids = exact ?? []
                // A final syllable can be between its initial and its full spelling, e.g. gongne.
                if allowCompletion, end == size, code.utf8.count >= 2 {
                    for n in 2...min(5, code.utf8.count) {
                        let tail = code.suffix(n)
                        guard let options = index.moves[String(code.dropLast(n - 1))] else { continue }
                        for id in options {
                            guard let last = texts[id].last,
                                  !ids.contains(id), let readings = index.readings[String(last)],
                                  readings.contains(where: {
                                      $0.count > n && $0.hasPrefix(tail) &&
                                      index.moves[String(code.dropLast(n)) + $0]?.contains(id) == true
                                  }) else { continue }
                            ids.append(id)
                        }
                    }
                }
                guard !ids.isEmpty else { continue }
                if chunks.count == 1, exact != nil, end == size || !full[end].isEmpty, syllables.contains(code[...]) {
                    full[start].append(end)
                }
                if explicit {
                    guard let a = boundaries[start], let b = boundaries[end] else { continue }
                    let units = chunks[a..<b].map(String.init)
                    ids = ids.filter { id in
                        let word = texts[id]
                        return word.count == units.count && zip(word, units).allSatisfy {
                            index.readings[String($0)]?.contains($1) == true
                        }
                    }
                } else if chunks.count > 1 && boundaries.keys.contains(where: { $0 > start && $0 < end }) {
                    continue
                }
                if !ids.isEmpty { moves[start].append((end, ids)) }
            }
        }
        // Keep every boundary on a complete reading, including ambiguous splits such as xi/an and xian.
        if !full[0].isEmpty {
            var reachable = Set([0])
            for i in bytes.indices where reachable.contains(i) { reachable.formUnion(full[i]) }
            for i in reachable where i < size { moves[i].removeAll { !reachable.contains($0.end) } }
        }
        guard !moves[0].isEmpty, let session = NeuralReranker.Session() else { return nil }
        let reading = model.tokenizer.encodeCandidate(keys)
        let tail = String(context.suffix(128))
        let ctx = model.tokenizer.encodeContext(tail).suffix(min(128, 508 - size - reading.count))
        let prompt: [Int32] = [2, 4] + ctx + [5] + reading + [6]
        guard let initial = model.forward(prompt, in: session) else { return nil }
        var buckets = [[Path]](repeating: [], count: size + 1)
        buckets[0] = [Path(parent: Int32(prompt.count - 1))]
        var finished = [String: Float]()
        for position in 0...size where !buckets[position].isEmpty {
            guard !Task.isCancelled else { return nil }
            var seen = Set<[Int32]>()
            var paths = [Path]()
            for path in buckets[position].sorted(by: { $0.score > $1.score }) where seen.insert(path.ids).inserted {
                paths.append(path)
                if paths.count == Self.width { break }
            }
            buckets[position].removeAll()
            let values: [Float]
            if position == 0 {
                values = initial
            } else {
                let first = session.count
                guard let scores = model.forward(paths.compactMap { $0.ids.last }, parents: paths.map(\.parent),
                                                 rows: paths.count, in: session) else { return nil }
                values = scores
                for i in paths.indices { paths[i].parent = Int32(first + i) }
            }
            if position == size {
                for (i, path) in paths.enumerated() {
                    let word = text(path)
                    let score = path.score + values[i * VimeTokenizer.size + 3]
                    finished[word] = max(finished[word] ?? -.infinity, score)
                }
            } else {
                let scores = values.map(Float16.init)
                for move in moves[position] {
                    buckets[move.end] += expand(paths, scores: scores, choices: [move.tokens])
                }
            }
        }
        // Drop the decoder's attention buffers before scoring the final candidates.
        _ = consume session
        let candidates = finished.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(10)
        guard !Task.isCancelled, let first = candidates.first else { return nil }
        guard candidates.count > 1, let prior = model.scoreRaw(context: tail, candidates: candidates.map(\.key))
            else { return Task.isCancelled ? nil : first.key }
        let weight: Float = shortStandalone ? 1 : 1.6
        let combined = zip(candidates, prior).map { (text: $0.key, score: $0.value + weight * $1) }
        return combined.max(by: { $0.score < $1.score })?.text
    }

    /// Prefer an unambiguous quotation, including a partially typed second clause.
    func quotation(after context: String) -> String? {
        let tail = context.suffix(37)
        let separator = tail.lastIndex(where: { "，。！？；、,!?;".contains($0) })
        let first = separator.map { tail[..<$0] } ?? tail
        let entered = separator.map { tail[$0...] } ?? ""
        for length in stride(from: min(16, tail.count), through: 4, by: -1) {
            if let line = quotations[String(tail.suffix(length))] { return line }
            guard first.count >= length, let mark = entered.first,
                  let line = quotations[String(first.suffix(length))],
                  line.first == mark || (mark == "," && line.first == "，"),
                  line.dropFirst().hasPrefix(entered.dropFirst()), entered.count < line.count else { continue }
            return String(line.dropFirst(entered.count))
        }
        return nil
    }

    /// Three identical characters in a row (留留留) or a word that repeats its own first half (公司公司).
    static func isRepetition(_ text: String) -> Bool {
        let chars = Array(text)
        if chars.count >= 3, (2..<chars.count).contains(where: { chars[$0] == chars[$0 - 1] && chars[$0] == chars[$0 - 2] }) {
            return true
        }
        return chars.count >= 4 && chars.count % 2 == 0 && chars[..<(chars.count / 2)] == chars[(chars.count / 2)...]
    }

    /// A continuation may already end in the next few characters of the document.
    static func missingPart(of word: String, before following: String) -> String? {
        guard !word.isEmpty, !following.isEmpty, !word.contains(where: \.isNewline),
              !following.hasPrefix(word), !word.hasPrefix(following) else { return nil }
        for n in stride(from: min(word.count - 1, following.count), through: 1, by: -1)
            where following.hasPrefix(word.suffix(n)) {
            return String(word.dropLast(n))
        }
        return word.first == following.first && word.first?.isPunctuation == true ? nil : word
    }

    /// Compare continuing at the caret with finishing a token that started before it.
    private func predictionStart(_ ids: [Int32], in session: NeuralReranker.Session) -> (scores: [Float], partial: [Path])? {
        var overlaps = [(length: Int, tokens: [Int])]()
        var suffix = ""
        for id in ids.dropFirst().reversed() {
            let piece = texts[Int(id)]
            guard piece.unicodeScalars.allSatisfy(\.properties.isIdeographic) else { break }
            suffix = piece + suffix
            guard suffix.count <= 6 else { break }
            overlaps.append((suffix.count, byPrefix[suffix] ?? []))
        }
        while overlaps.last?.tokens.isEmpty == true { overlaps.removeLast() }
        guard let scores = model.forward(ids, rows: overlaps.count + 1, in: session) else { return nil }
        var partial = [Path](), replaced: Float = 0
        for (i, overlap) in overlaps.enumerated() {
            let offset = (overlaps.count - i - 1) * VimeTokenizer.size
            let position = ids.count - i - 1
            // Subtract the log probability of the pieces already typed, e.g. 中华 + 人民.
            replaced += scores[offset + Int(ids[position])]
            for token in overlap.tokens {
                partial.append(Path(ids: [Int32(token)], score: scores[offset + token] - replaced,
                                    parent: Int32(position - 1), overlap: overlap.length))
            }
        }
        let next = overlaps.isEmpty ? scores : Array(scores.suffix(VimeTokenizer.size))
        model.rememberNextToken(next, after: ids)
        return (next, partial)
    }

    /// Keep short bridges that predict the first token on the right, then score the full join.
    func insertion(after context: String, before following: String, personal: [String]) -> String? {
        let tail = String(following.prefix(8))
        guard !Task.isCancelled, let next = model.tokenizer.encodeContext(tail).first,
              let session = NeuralReranker.Session() else { return nil }
        let ids: [Int32] = [2] + model.tokenizer.encodeContext(context).suffix(128)
        guard let (scores, partial) = predictionStart(ids, in: session) else { return nil }
        var choices = han[6]
        if context.last?.isPunctuation == false, following.first?.isPunctuation == false,
           let comma = marks[.chinese]?.first(where: { texts[$0] == "，" }) { choices.append(comma) }
        let first = choices.sorted { scores[$0] > scores[$1] }.prefix(64)
        let root = Int32(session.count - 1)
        var paths = first.map { Path(ids: [Int32($0)], score: scores[$0], parent: root) }
        if !partial.isEmpty { paths = Array((paths + partial).sorted { $0.score > $1.score }.prefix(64)) }
        var candidates = [String: Float]()
        for depth in 1...2 {
            let start = session.count
            guard !paths.isEmpty, let rows = model.forward(paths.compactMap { $0.ids.last },
                                                          parents: paths.map(\.parent), rows: paths.count, in: session) else { break }
            var longer = [Path]()
            for (i, path) in paths.enumerated() {
                guard !Task.isCancelled else { return nil }
                let word = text(path)
                let offset = i * VimeTokenizer.size
                if let missing = Self.missingPart(of: word, before: following), !Self.isRepetition(missing),
                   !context.hasSuffix(missing.count == 1 ? missing + missing : missing) {
                    // A piece spanning both sides already includes the start of the following text.
                    let score = missing == word ? path.score + rows[offset + Int(next)] : path.score
                    candidates[missing] = max(candidates[missing] ?? -.infinity, score)
                }
                guard depth == 1, i < 8, !following.hasPrefix(word) else { continue }
                for token in han[6].sorted(by: { rows[offset + $0] > rows[offset + $1] }).prefix(8) {
                    longer.append(Path(ids: path.ids + [Int32(token)], score: path.score + rows[offset + token],
                                       parent: Int32(start + i), overlap: path.overlap))
                }
            }
            paths = longer
        }
        let ranked = candidates.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        var seen = Set<String>()
        let words = (personal + ranked.map(\.key)).filter { seen.insert($0).inserted }.prefix(NeuralReranker.maxCandidates)
        guard let joined = model.scoreRaw(context: context, candidates: words.map { $0 + tail },
                                          requireCompleteCandidates: true),
              let best = joined.indices.max(by: { joined[$0] < joined[$1] }) else { return nil }
        return words[best]
    }

    /// Generate at most one sentence. Never offer a truncated, repetitive or low-confidence tail.
    func completion(after context: String) -> String? {
        guard !Task.isCancelled, context.suffix(16).filter({ $0.isLetter }).count >= 3,
              let session = NeuralReranker.Session() else { return nil }
        let prefix: [Int32] = [2] + model.tokenizer.encodeContext(String(context.suffix(512))).suffix(384)
        guard var scores = model.forward(prefix, in: session) else { return nil }
        var result = "", total: Float = 0, count = 0
        for _ in 0..<20 {
            guard !Task.isCancelled, let token = scores.indices.max(by: { scores[$0] < scores[$1] }) else { return nil }
            let piece = texts[token]
            let stop = token == 3 || token == 7 || "。！？；".contains(piece)
            if stop || (result.count > 1 && "，、：".contains(piece)) {
                let body = result.drop(while: { $0.isPunctuation })
                guard body.count >= 3, total >= -2.1 * Float(count),
                      !context.hasSuffix(body), !Self.isRepetition(String(body)) else { return nil }
                if stop && token >= 264 { result += piece }
                return result
            }
            guard token >= 264, scores[token] >= -4.2, result.count + piece.count <= 28,
                  piece.unicodeScalars.allSatisfy(\.properties.isIdeographic)
                    || (result.isEmpty && "，、：".contains(piece) && context.last?.isPunctuation == false)
            else { return nil }
            result += piece
            total += scores[token]
            count += 1
            guard let next = model.forward([Int32(token)], in: session) else { return nil }
            scores = next
        }
        return nil
    }

    func predict(context: String, limit: Int) -> [String] {
        scoredPredictions(context: context, limit: limit).map(\.text)
    }

    func scoredPredictions(context: String, limit: Int, marks language: MarkLanguage? = nil) -> [(text: String, score: Float)] {
        guard !Task.isCancelled, limit > 0, let session = NeuralReranker.Session() else { return [] }
        let ids: [Int32] = [2] + model.tokenizer.encodeContext(String(context.suffix(512))).suffix(115)
        guard let (root, partial) = predictionStart(ids, in: session) else { return [] }
        var candidates = [String: Float]()
        if let language, let mark = marks[language]?.max(by: { root[$0] < root[$1] }) {
            candidates[texts[mark]] = root[mark]
        }
        if language == .english { return candidates.map { ($0.key, $0.value) } }
        var paths = [Path(parent: Int32(ids.count - 1))]
        var choices = [han[6]]
        // The existing segmentation and all replacements share the probability of the typed prefix.
        let normalizer = Float(log(partial.reduce(1.0) { $0 + exp(Double($1.score)) }))
        var scores = root.map(Float16.init)
        for step in 0..<6 {
            guard !Task.isCancelled else { return [] }
            var expanded = expand(paths, scores: scores, choices: choices)
            if step == 0, !partial.isEmpty {
                expanded = Array((expanded + partial).sorted { $0.score > $1.score }.prefix(Self.width))
            }
            choices.removeAll(keepingCapacity: true)
            var next = [Path]()
            for path in expanded {
                let word = text(path)
                candidates[word] = max(candidates[word] ?? -.infinity, path.score)
                if word.count < 6 {
                    next.append(path)
                    choices.append(han[6 - word.count])
                }
            }
            guard !Task.isCancelled else { return [] }
            guard let best = next.first else { break }
            // Extending a path only adds nonpositive log probabilities. Keep ties for the text sort.
            if candidates.count >= limit, candidates.values.filter({ $0 > best.score }).count >= limit { break }
            let first = session.count
            guard let values = model.forward(next.compactMap { $0.ids.last }, parents: next.map(\.parent),
                                             rows: next.count, in: session) else { return [] }
            scores = values.map(Float16.init)
            for i in next.indices { next[i].parent = Int32(first + i) }
            paths = next
        }
        return candidates.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(limit).map { ($0.key, $0.value - normalizer) }
    }
}
