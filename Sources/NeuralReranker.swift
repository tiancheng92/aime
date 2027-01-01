import Foundation
import Synchronization
import CAimeCore
import CVime

/// SentencePiece Unigram with the VimeML reserved IDs and UTF-8 byte fallback.
final class VimeTokenizer {
    static let size = 12_288
    let texts: [String]
    let maxCandidateTokens = 64

    // Byte trie in flat arrays: node `n` owns edges `edgeStart[n]..<edgeStart[n + 1]`, sorted by byte.
    // Avoids one hash table per node (~38k of them) and hashing on every Viterbi step.
    private let tokenIDs: [Int32]
    private let scores: [Float]
    private let edgeStart: [Int32]
    private let edgeBytes: [UInt8]
    private let edgeTargets: [Int32]
    private let byteTokens: [Int32]

    private struct Vocabulary: Decodable {
        let texts: [String]
        let scores: [Float]
    }

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(Vocabulary.self, from: data),
              parsed.texts.count == Self.size, parsed.scores.count == Self.size,
              parsed.texts.prefix(8).elementsEqual(["<pad>", "<unk>", "<s>", "</s>", "<CTX>", "<READ>", "<OUT>", "\n"]),
              parsed.scores.allSatisfy(\.isFinite) else { return nil }
        texts = parsed.texts
        let bytes = (8...263).map(Int32.init)
        var pieces = [(bytes: [UInt8], id: Int32, score: Float)]()
        for i in texts.indices where i == 7 || i >= 264 {
            guard !texts[i].isEmpty else { return nil }
            pieces.append((Array(texts[i].utf8), Int32(i), parsed.scores[i]))
        }
        // Inserting in byte order appends each node's children already sorted.
        pieces.sort { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes.lexicographicallyPrecedes($1.bytes) }
        var ids: [Int32] = [-1], weights: [Float] = [-.infinity]
        var children: [[(byte: UInt8, node: Int32)]] = [[]]
        for piece in pieces {
            var current = 0
            for byte in piece.bytes {
                if let last = children[current].last, last.byte == byte {
                    current = Int(last.node)
                } else {
                    let next = ids.count
                    ids.append(-1)
                    weights.append(-.infinity)
                    children.append([])
                    children[current].append((byte, Int32(next)))
                    current = next
                }
            }
            // Duplicate pieces keep the last entry, as the former dictionary trie did.
            ids[current] = piece.id
            weights[current] = piece.score
        }
        var starts = [Int32](), edgeBytes = [UInt8](), edgeTargets = [Int32]()
        starts.reserveCapacity(children.count + 1)
        for edges in children {
            starts.append(Int32(edgeBytes.count))
            for edge in edges {
                edgeBytes.append(edge.byte)
                edgeTargets.append(edge.node)
            }
        }
        starts.append(Int32(edgeBytes.count))
        tokenIDs = ids
        scores = weights
        edgeStart = starts
        self.edgeBytes = edgeBytes
        self.edgeTargets = edgeTargets
        byteTokens = bytes
    }

    #if AIME_TOKENIZER_AUDIT
    // Successful rows, successful batches and rejected inputs.
    private static let audit = Mutex([0, 0, 0])
    static var calls: [Int] { audit.withLock { $0 } }
    #endif

    func encodeContext(_ text: String) -> [Int32] { encode(text) }
    func encodeCandidate(_ text: String) -> [Int32] { encode(text) }

    private func encode(_ raw: String) -> [Int32] {
        guard !raw.isEmpty, raw.utf8.count <= Self.maxBytes else { return [] }
        var text = raw
        var end = UInt32(raw.utf8.count), written: UInt32 = 0
        return text.withUTF8 { bytes in
            tokenize(bytes, ends: &end, count: 1, offsets: &written) ?? []
        }
    }

    // Every space can expand to three byte tokens, plus one metaspace per row.
    // The ABI returns the number of IDs as a signed 32-bit integer.
    private static let maxRows = 256
    private static let maxBytes = Int(Int32.max) / 3 - maxRows

    /// Finish Viterbi before truncating each row. Splitting a row can change its optimal prefix.
    func encodeCandidates(_ texts: [String], limit: Int? = nil) -> [[Int32]] {
        candidateSlices(texts, limit: limit).map { Array($0) }
    }

    /// Each slice borrows its part of the single IDs array written by Rust.
    /// Ranking consumes these immediately, before the next inference.
    func candidateSlices(_ texts: [String], limit: Int? = nil) -> [ArraySlice<Int32>] {
        var result = [ArraySlice<Int32>]()
        result.reserveCapacity(texts.count)
        var next = 0
        while next < texts.count {
            var bytes = [UInt8]()
            var ends = [UInt32]()
            ends.reserveCapacity(min(Self.maxRows, texts.count - next))
            while next < texts.count, ends.count < Self.maxRows {
                let text = texts[next]
                guard text.utf8.count <= Self.maxBytes - bytes.count else { break }
                bytes.append(contentsOf: text.utf8)
                ends.append(UInt32(bytes.count))
                next += 1
            }
            guard !ends.isEmpty else { return [] }
            var offsets = Array(repeating: UInt32(0), count: ends.count)
            guard let ids = bytes.withUnsafeBufferPointer({
                tokenize($0, ends: ends, count: ends.count, offsets: &offsets)
            }), offsets.last == UInt32(ids.count) else { return [] }
            var start = 0
            for offset in offsets {
                let end = Int(offset)
                guard start <= end, end <= ids.count else { return [] }
                result.append(ids[start..<end].prefix(max(0, limit ?? (end - start))))
                start = end
            }
        }
        return result
    }

    private func tokenize(_ bytes: UnsafeBufferPointer<UInt8>, ends: UnsafePointer<UInt32>, count: Int,
                          offsets: UnsafeMutablePointer<UInt32>) -> [Int32]? {
        let capacity = 3 * (bytes.count + count)
        var status: Int32 = -1
        let ids = [Int32](unsafeUninitializedCapacity: capacity) { out, initialized in
            status = withTrie { table in
                aime_tokenize(table, bytes.baseAddress, bytes.count, ends, count, 2, out.baseAddress, capacity, offsets)
            }
            initialized = (0...capacity).contains(Int(status)) ? Int(status) : 0
        }
        #if AIME_TOKENIZER_AUDIT
        Self.audit.withLock { $0[status != ids.count ? 2 : count > 1 ? 1 : 0] += 1 }
        #endif
        return status == ids.count ? ids : nil
    }

    /// The descriptor and all six buffers are borrowed within the same synchronous call.
    private func withTrie(_ body: (UnsafePointer<AimeTokenizerTable>) -> Int32) -> Int32 {
        tokenIDs.withUnsafeBufferPointer { ids in
            scores.withUnsafeBufferPointer { weights in
                edgeStart.withUnsafeBufferPointer { starts in
                    edgeBytes.withUnsafeBufferPointer { edges in
                        edgeTargets.withUnsafeBufferPointer { targets in
                            byteTokens.withUnsafeBufferPointer { bytes in
                                var table = AimeTokenizerTable(
                                    ids: ids.baseAddress, scores: weights.baseAddress, starts: starts.baseAddress,
                                    edges: edges.baseAddress, targets: targets.baseAddress, byte_tokens: bytes.baseAddress,
                                    nodes: ids.count, edge_count: edges.count)
                                return body(&table)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// One quantized model shared by foreground ranking and cancellable background decoding.
final class NeuralReranker: @unchecked Sendable {
    static let maxCandidates = 18
    let tokenizer: VimeTokenizer
    private let model: OpaquePointer
    private let predictionLock = NSLock()

    private struct CacheKey: Hashable, Sendable {
        let context: String
        let spelling: String
        let candidates: [String]
        let strict: Bool
    }
    private struct CacheState: Sendable {
        var entries = [CacheKey: [Float]]()
        var order = [CacheKey]()
        var lastRow: (ids: [Int32], values: [Float])?
        var prefix: (ids: [Int32], session: Session)?
    }

    /// One request owns the attention tree until all its new branches have been evaluated.
    final class Session: @unchecked Sendable {
        fileprivate let state: OpaquePointer
        fileprivate(set) var count = 0
        init?() {
            guard let state = vime_state_create() else { return nil }
            self.state = state
        }
        deinit { vime_state_free(state) }
    }
    private let cacheState = Mutex<CacheState>(CacheState())
    // A correction can now need both a plain and a spelling-conditioned comparison.
    private static let maxCacheEntries = 128

    struct Measurements: Sendable {
        var hits = 0
        var misses = 0
        var calls = 0
        var waitNS: UInt64 = 0
        var reusedInputs = 0
    }
    private static let measuring = Atomic<Bool>(false)
    private static let totals = Mutex(Measurements())
    static func measure(_ enabled: Bool) {
        measuring.store(false, ordering: .relaxed)
        totals.withLock { $0 = Measurements() }
        measuring.store(enabled, ordering: .relaxed)
    }
    static var measurements: Measurements { totals.withLock { $0 } }
    static func discardCachedScores() {
        // Resource creation can run for seconds. Never take its lock on IMK.
        let models = resourcesCache.withLock { Array($0.models.values) }
        for model in models { model.cacheState.withLock { $0 = CacheState() } }
    }

    private struct ResourceCache: Sendable {
        var models = [String: NeuralReranker]()
        /// Missing or broken resources are retried at most once a minute.
        var failures = [String: TimeInterval]()
    }
    private static let resourcesCache = Mutex(ResourceCache())

    static func shared(resources: URL) -> NeuralReranker? {
        let key = resources.standardizedFileURL.path
        // Engine startup and next-word prewarming can request the same weights concurrently.
        // Serialize creation too, so only one tokenizer and model are loaded.
        return resourcesCache.withLock { cache in
            if let existing = cache.models[key] { return existing }
            let now = ProcessInfo.processInfo.systemUptime
            if let failed = cache.failures[key], now - failed < 60 { return nil }
            guard let created = NeuralReranker(resources: resources) else {
                cache.failures[key] = now
                return nil
            }
            cache.models[key] = created
            cache.failures[key] = nil
            return created
        }
    }

    init?(resources: URL) {
        let url = resources.appendingPathComponent("vime-800m-q8.safetensors")
        guard let tokenizer = VimeTokenizer(url: resources.appendingPathComponent("vime-vocab.json")),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == 825_171_072,
              let loaded = vime_load(url.path) else { return nil }
        self.tokenizer = tokenizer
        model = loaded
    }

    deinit { vime_close(model) }
    static func releaseScratch() { vime_clear_cache() }

    func prewarm(longerContext: Bool) {
        let ids = [Int32](repeating: 2, count: longerContext ? 32 : 6)
        _ = forward(ids)
    }

    // A request owns its KV state. Release the lock between steps so typing can interrupt a long completion.
    func forward(_ ids: [Int32], parents: [Int32]? = nil, rows: Int = 1, in session: Session? = nil) -> [Float]? {
        guard !Task.isCancelled, ids.count <= 512,
              rows > 0, rows <= ids.count else { return nil }
        let startIndex = (session?.count ?? 0) - 1
        let parents = parents ?? (startIndex..<(startIndex + ids.count)).map(Int32.init)
        guard ids.count == parents.count else { return nil }
        let start = Self.measuring.load(ordering: .relaxed) ? DispatchTime.now().uptimeNanoseconds : nil
        predictionLock.lock()
        defer { predictionLock.unlock() }
        guard !Task.isCancelled else { return nil }
        if let start {
            let waited = DispatchTime.now().uptimeNanoseconds - start
            Self.totals.withLock {
                $0.calls += 1
                $0.waitNS += waited
                if session != nil && parents[0] >= 0 { $0.reusedInputs += 1 }
            }
        }
        let count = rows * VimeTokenizer.size
        let scores = [Float](unsafeUninitializedCapacity: count) { out, written in
            written = vime_forward(model, session?.state, ids, parents, Int32(ids.count), Int32(rows),
                                   out.baseAddress, count) ? count : 0
        }
        guard !scores.isEmpty, !Task.isCancelled else { return nil }
        session?.count += ids.count
        return scores
    }

    func score(context: String, spelling: String, syllables: Set<Substring>, candidates: [String],
               requireCompleteCandidates: Bool = false) -> [Float]? {
        guard candidates.count >= 2 else { return nil }
        return cachedScore(context: String(context.suffix(128)), spelling: spelling,
                           candidates: Array(candidates.prefix(Self.maxCandidates)),
                           strict: requireCompleteCandidates)
    }

    /// Cache each independent comparison, not just the winner. On an edit
    /// before the caret the right-hand ranking and neutral prior stay valid.
    /// Never hold the cache lock during tokenization or a GPU call.
    private func cachedScore(context: String, spelling: String = "", candidates: [String], strict: Bool = false) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        let key = CacheKey(context: context, spelling: spelling, candidates: candidates, strict: strict)
        let cached = cacheState.withLock { $0.entries[key] }
        if Self.measuring.load(ordering: .relaxed) {
            Self.totals.withLock { if cached == nil { $0.misses += 1 } else { $0.hits += 1 } }
        }
        if let cached { return cached }
        guard let logits = scoreRaw(context: context, spelling: spelling, candidates: candidates,
                                    requireCompleteCandidates: strict), !Task.isCancelled else { return nil }
        cacheState.withLock { state in
            guard state.entries.updateValue(logits, forKey: key) == nil else { return }
            state.order.append(key)
            if state.order.count > Self.maxCacheEntries {
                state.entries.removeValue(forKey: state.order.removeFirst())
            }
        }
        return logits
    }

    func rememberNextToken(_ values: [Float], after ids: [Int32]) {
        guard !Task.isCancelled, values.count == VimeTokenizer.size else { return }
        cacheState.withLock { $0.lastRow = (ids, values) }
    }

    private func scoreTree(_ ids: [Int32], parents: [Int32], rows: Int) -> [Float]? {
        let root = ids.count - rows
        let block = 256
        // Bound the temporary logits for long sentences without splitting the shared token tree.
        if rows > block, ids.count <= 2 * block, let session = Session() {
            let tail = ids.count - block
            guard var scores = forward(Array(ids.prefix(block)), parents: Array(parents.prefix(block)),
                                       rows: block - root, in: session),
                  let rest = forward(Array(ids.suffix(tail)), parents: Array(parents.suffix(tail)),
                                     rows: tail, in: session) else { return nil }
            scores += rest
            return scores
        }
        // A long sentence tree can retain more candidate tokens than reusable context.
        guard root >= max(32, rows), ids.count <= block else { return forward(ids, parents: parents, rows: rows) }
        // A single-row miss needs the same causal kernel even after an intervening lookup.
        let cached = rows > 1 ? cacheState.withLock { $0.prefix.take() } : nil
        // The join can change the final tokens. Reuse only the common chain before the first requested row.
        let shared = cached.map { zip($0.ids, ids.prefix(root)).prefix(while: ==).count } ?? 0
        let prefix: (ids: [Int32], session: Session)
        let skip: Int
        if let cached, shared >= 32, cached.session.count + ids.count - shared <= block {
            prefix = cached
            skip = shared
        } else {
            guard let fresh = Session() else { return forward(ids, parents: parents, rows: rows) }
            prefix = (Array(ids.prefix(root)), fresh)
            skip = 0
        }
        let offset = Int32(prefix.session.count - skip)
        let path = skip == 0 ? parents : parents.dropFirst(skip).map { $0 < skip ? $0 : $0 + offset }
        let tokens = skip == 0 ? ids : Array(ids.dropFirst(skip))
        guard let result = forward(tokens, parents: path, rows: rows, in: prefix.session) else { return nil }
        cacheState.withLock { $0.prefix = prefix }
        return result
    }

    /// Re-tokenize the join for plain text. With a reading, the prompt ends at the output marker.
    func scoreRaw(context: String, spelling: String = "", candidates: [String], requireCompleteCandidates: Bool = false) -> [Float]? {
        guard !Task.isCancelled, (1...Self.maxCandidates).contains(candidates.count),
              spelling.utf8.count <= 192,
              candidates.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }) else { return nil }
        let base = tokenizer.encodeContext(context)
        let sequences = tokenizer.candidateSlices(spelling.isEmpty ? candidates.map { context + $0 } : candidates)
        guard sequences.count == candidates.count else { return nil }
        var common = 0
        var ids: [Int32]
        if spelling.isEmpty {
            common = base.count
            for row in sequences {
                common = min(common, row.count)
                for i in 0..<common where row[row.startIndex + i] != base[i] { common = i; break }
            }
            ids = [2] + base[..<common].suffix(128)
        } else {
            // Use the same CTX / READ / OUT prompt as sentence decoding. The typed keys may be incomplete.
            ids = [2, 4] + base.suffix(128) + [5] + tokenizer.encodeCandidate(spelling) + [6]
        }
        // Successive initials often ask for different single tokens from the same distribution.
        if sequences.allSatisfy({ $0.count == common + 1 }) {
            let values: [Float]
            if let row = cacheState.withLock({ $0.lastRow }), row.ids == ids {
                values = row.values
            } else {
                guard let row = scoreTree(ids, parents: (-1..<(ids.count - 1)).map(Int32.init), rows: 1) else { return nil }
                rememberNextToken(row, after: ids)
                values = row
            }
            return sequences.map { values[Int($0.last!)] }
        }
        var parents = (-1..<(ids.count - 1)).map(Int32.init)
        let root = ids.count - 1
        var nodes = [Int: Int]()
        var targets = [[Int]]()
        for row in sequences {
            let suffix = row.dropFirst(common)
            guard !suffix.isEmpty, suffix.count <= (requireCompleteCandidates ? 32 : tokenizer.maxCandidateTokens)
                else { return nil }
            var parent = root, indices = [Int]()
            for i in suffix.indices {
                let token = suffix[i]
                let edge = parent * VimeTokenizer.size + Int(token)
                indices.append(edge - root * VimeTokenizer.size)
                if i == suffix.index(before: suffix.endIndex) { break }
                if let next = nodes[edge] {
                    parent = next
                } else {
                    parents.append(Int32(parent))
                    parent = ids.count
                    nodes[edge] = parent
                    ids.append(token)
                }
            }
            targets.append(indices)
        }
        guard let values = scoreTree(ids, parents: parents, rows: ids.count - root) else { return nil }
        return targets.map { indices in indices.reduce(Float.zero) { $0 + values[$1] } }
    }
}

extension NeuralReranker {
    /// The same confidence and left-context veto apply when the right side
    /// already exists and when it has just been typed after a previous commit.
    func preferredHomophone(context: String, original: String, alternatives: [String], following: String,
                            correctingSpelling: Bool = false) -> String? {
        guard !original.isEmpty, !alternatives.isEmpty, !following.isEmpty else { return nil }
        let words = [original] + alternatives.prefix(NeuralReranker.maxCandidates - 1)
        let phrases = words.map { $0 + following }
        guard !Task.isCancelled,
              let scores = cachedScore(context: "", candidates: phrases, strict: true),
              let best = scores.indices.max(by: { scores[$0] < scores[$1] }), best != 0 else { return nil }

        // Require both a clear winner and a substantial gain over the *same* choice without
        // the new text. Otherwise a common homophone could keep displacing the user's word.
        let single = original.count == 1
        let margin: Float = single ? 2.5 : 1.25
        var evidence = scores
        if scores[best] - scores[0] < margin {
            // A long modifier can dilute the collocation. Require the same winner on the adjacent word.
            guard !single, !correctingSpelling, scores[best] > scores[0], following.count >= 4,
                  let token = tokenizer.encodeContext(following).first else { return nil }
            let adjacent = tokenizer.texts[Int(token)]
            guard adjacent.count >= 2, adjacent.count < following.count, following.hasPrefix(adjacent),
                  adjacent.unicodeScalars.allSatisfy(\.properties.isIdeographic),
                  let local = cachedScore(context: "", candidates: words.map { $0 + adjacent }, strict: true)
            else { return nil }
            evidence = local
        }
        guard evidence.indices.allSatisfy({ $0 == best || evidence[best] - evidence[$0] >= margin }),
              !Task.isCancelled, let prior = cachedScore(context: "", candidates: [original, words[best], following])
        else { return nil }
        let bias = prior[1] - prior[0]
        let gain = (evidence[best] - evidence[0]) - bias
        // Even the winner can be a poor fit if the intended homophone was never offered.
        guard scores[best] - prior[1] - prior[2] >= 1.5,
              scores[best] - scores[0] > bias, gain >= (single ? 3.5 : 2.5),
              !correctingSpelling || gain >= bias else { return nil }

        // Let a strong left context veto the local match. Recheck only the proposed change
        // and the original, since other completions can skew a close contextual comparison.
        if !context.isEmpty {
            guard !Task.isCancelled,
                  let pair = cachedScore(context: String(context.suffix(128)),
                                            candidates: [phrases[0], phrases[best]]),
                  pair[1] - pair[0] >= (single ? 1 : -1.5) else { return nil }
        }
        return Task.isCancelled ? nil : words[best]
    }
}
