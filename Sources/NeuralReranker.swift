import CoreML
import Foundation
import os
import Synchronization
import CAimeCore

/// 32k Unigram Viterbi tokenizer matching Zhiyi zhen-feather-1206's
/// `tokenizer.json` (`prepend_scheme: always`) and `tokenizer.candidates.json` (`never`).
final class ZhiyiTokenizer {
    let bosID: Int32
    let eosID: Int32
    let unkID: Int32
    let maskID: Int32
    let vocabSize: Int
    let maxContextTokens: Int
    let maxCandidateTokens: Int
    let maxSlots: Int
    let units: [String: Int32]

    // Byte trie in flat arrays: node `n` owns edges `edgeStart[n]..<edgeStart[n + 1]`, sorted by byte.
    // Avoids one hash table per node (~38k of them) and hashing on every Viterbi step.
    private let tokenIDs: [Int32]
    private let scores: [Float]
    private let edgeStart: [Int32]
    private let edgeBytes: [UInt8]
    private let edgeTargets: [Int32]
    private let byteTokens: [Int32]

    private struct CompactVocab: Decodable {
        let bos: Int32
        let eos: Int32
        let unk: Int32
        let mask: Int32
        let context_tokens: Int
        let candidate_tokens: Int
        let max_slots: Int
        let vocab: [[JSONEntry]]
        let units: [String: Int32]

        enum JSONEntry: Decodable {
            case string(String)
            case number(Double)
            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let s = try? c.decode(String.self) { self = .string(s) }
                else { self = .number(try c.decode(Double.self)) }
            }
        }
    }

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(CompactVocab.self, from: data),
              parsed.max_slots > 0, parsed.context_tokens > 0, parsed.candidate_tokens > 0,
              [parsed.bos, parsed.eos, parsed.unk, parsed.mask].allSatisfy({ parsed.vocab.indices.contains(Int($0)) })
        else { return nil }
        bosID = parsed.bos
        eosID = parsed.eos
        unkID = parsed.unk
        maskID = parsed.mask
        vocabSize = parsed.vocab.count
        maxContextTokens = parsed.context_tokens
        maxCandidateTokens = parsed.candidate_tokens
        maxSlots = parsed.max_slots
        units = parsed.units

        var bytes = Array(repeating: parsed.unk, count: 256)
        var pieces = [(bytes: [UInt8], id: Int32, score: Float)]()
        pieces.reserveCapacity(parsed.vocab.count)
        for (index, pair) in parsed.vocab.enumerated() {
            guard pair.count == 2,
                  case .string(let piece) = pair[0],
                  case .number(let score) = pair[1] else { continue }
            guard let id = Int32(exactly: index), Float(score).isFinite else { return nil }
            if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") {
                let hex = piece.dropFirst(3).dropLast(1)
                if let value = UInt8(hex, radix: 16) {
                    bytes[Int(value)] = id
                }
                continue
            }
            // Skip special control tokens from normal Viterbi segmentation.
            if id < 5 { continue }
            pieces.append((Array(piece.utf8), id, Float(score)))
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

    func encodeContext(_ text: String) -> [Int32] { encode(text, mode: 1) }
    func encodeCandidate(_ text: String) -> [Int32] { encode(text, mode: 0) }

    private func encode(_ raw: String, mode: UInt32) -> [Int32] {
        guard !raw.isEmpty, raw.utf8.count <= Self.maxBytes else { return [] }
        var text = raw
        var end = UInt32(raw.utf8.count), written: UInt32 = 0
        return text.withUTF8 { bytes in
            tokenize(bytes, ends: &end, count: 1, mode: mode, offsets: &written) ?? []
        }
    }

    // Every space can expand to three byte tokens, plus one metaspace per row.
    // The ABI returns the number of IDs as a signed 32-bit integer.
    private static let maxRows = 256
    private static let maxBytes = Int(Int32.max) / 3 - maxRows

    /// Finish Viterbi before truncating each row. Splitting a row can change its optimal prefix.
    func encodeCandidates(_ texts: [String], limit: Int? = nil) -> [[Int32]] {
        var result = [[Int32]]()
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
                tokenize($0, ends: ends, count: ends.count, mode: 0, offsets: &offsets)
            }), offsets.last == UInt32(ids.count) else { return [] }
            var start = 0
            for offset in offsets {
                let end = Int(offset)
                guard start <= end, end <= ids.count else { return [] }
                result.append(Array(ids[start..<end].prefix(max(0, limit ?? (end - start)))))
                start = end
            }
        }
        return result
    }

    private func tokenize(_ bytes: UnsafeBufferPointer<UInt8>, ends: UnsafePointer<UInt32>, count: Int,
                          mode: UInt32, offsets: UnsafeMutablePointer<UInt32>) -> [Int32]? {
        let capacity = 3 * (bytes.count + count)
        var status: Int32 = -1
        let ids = [Int32](unsafeUninitializedCapacity: capacity) { out, initialized in
            status = withTrie { table in
                aime_tokenize(table, bytes.baseAddress, bytes.count, ends, count, mode, out.baseAddress, capacity, offsets)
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

/// Zero-copy mmap reader for Zhiyi's PQ16 hashed n-gram memory table (1,000,003 × 64).
final class ZhiyiNGramTable {
    let rows: Int
    let vocabSize: Int
    let mapped: Data
    let idmap: [Int32]
    private let codebookBits: [UInt16] // 16 * 256 * 4 binary16 values, shared read-only
    private let codesOffset: Int

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 12 else { return nil }
        let magic = data.prefix(4)
        guard magic == Data("ZYNG".utf8) else { return nil }

        let rowCount = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        let vocabCount = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
        let idmapBytes = vocabCount * 4
        let codebookFloats = 16 * 256 * 4
        let codebookBytes = codebookFloats * 4
        let codesBytes = rowCount * 16
        let total = 12 + idmapBytes + codebookBytes + codesBytes
        guard data.count == total, rowCount > 0, vocabCount > 0 else { return nil }

        rows = rowCount
        vocabSize = vocabCount
        mapped = data
        codesOffset = 12 + idmapBytes + codebookBytes

        var ids = Array(repeating: Int32(0), count: vocabCount)
        data.withUnsafeBytes { raw in
            for i in 0..<vocabCount {
                ids[i] = raw.loadUnaligned(fromByteOffset: 12 + i * 4, as: Int32.self)
            }
        }
        idmap = ids

        var cb = Array(repeating: UInt16(0), count: codebookFloats)
        let cbStart = 12 + idmapBytes
        let valid = data.withUnsafeBytes { raw in
            for i in 0..<codebookFloats {
                let value = raw.loadUnaligned(fromByteOffset: cbStart + i * 4, as: Float.self)
                guard abs(value) <= Float(Float16.greatestFiniteMagnitude) else { return false }
                cb[i] = Float16(value).bitPattern
            }
            return true
        }
        guard valid else { return nil }
        codebookBits = cb
    }

    #if AIME_NGRAM_AUDIT
    private static let audit = Mutex([0, 0, 0, 0])
    static var calls: [Int] { audit.withLock { $0 } }
    #endif

    /// Borrow the mapped codes and the two small decoded arrays for one synchronous batch.
    /// Rebinding only changes the view of the Float16 bits, with no numeric conversion.
    private func lookup(mode: UInt32, ids: [Int32], prefix: Int, markers: [Int32],
                        output: UnsafeMutableBufferPointer<Float16>) -> Bool {
        let written = mapped.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            idmap.withUnsafeBufferPointer { map in
                codebookBits.withUnsafeBufferPointer { bits in
                    let codes = raw.bindMemory(to: UInt8.self).baseAddress?.advanced(by: codesOffset)
                    var table = AimeNGramTable(idmap: map.baseAddress, codes: codes, codebooks: bits.baseAddress,
                                               vocab_size: map.count, rows: rows, codes_len: raw.count - codesOffset)
                    return output.withMemoryRebound(to: UInt16.self) { dst in
                        aime_ngram(&table, mode, ids, ids.count, prefix, markers,
                                   min(markers.count, NeuralReranker.maxCandidates), dst.baseAddress, dst.count)
                    }
                }
            }
        }
        #if AIME_NGRAM_AUDIT
        Self.audit.withLock { $0[written == output.count ? Int(mode) : 3] += 1 }
        #endif
        return written == output.count
    }

    /// Fill all of tok_ng, including zeros outside the context and candidate spans.
    func writeTokens(_ ids: [Int32], prefix: Int, markers: [Int32],
                     to output: UnsafeMutableBufferPointer<Float16>) -> Bool {
        guard (2...NeuralReranker.maxSequenceLength).contains(ids.count), (2...ids.count).contains(prefix),
              output.count.isMultiple(of: 128), (ids.count...NeuralReranker.maxSequenceLength).contains(output.count / 128),
              output.baseAddress != nil else { return false }
        return lookup(mode: 0, ids: ids, prefix: prefix, markers: markers, output: output)
    }

    /// Four additional rows used by the sentence and next-word decoder.
    func writeExtra(_ ids: [Int32], prefix: Int, to output: UnsafeMutableBufferPointer<Float16>) -> Bool {
        guard (2...NeuralReranker.maxSequenceLength).contains(ids.count), (2...ids.count).contains(prefix),
              output.count == 4 * 64, output.baseAddress != nil else { return false }
        return lookup(mode: 1, ids: ids, prefix: prefix, markers: [], output: output)
    }

    /// Direct reads isolate PQ16 expansion from the model's hash and sequence layout.
    func writeRows(_ indices: [Int32], to output: UnsafeMutableBufferPointer<Float16>) -> Bool {
        guard (1...4096).contains(indices.count), output.count == indices.count * 64,
              indices.allSatisfy({ $0 >= 0 && Int($0) < rows }), output.baseAddress != nil else { return false }
        return lookup(mode: 2, ids: indices, prefix: 0, markers: [], output: output)
    }
}

/// CoreML runner for Zhiyi zhen-feather-1206 context-aware word-choice reranker.
final class NeuralReranker: @unchecked Sendable {
    static let maxCandidates = 12
    static let maxSequenceLength = 256
    private static let buckets = [32, 64, 96, 128, 160, 192, 224, 256]
    private static let slidingWindow = 64
    private static let maskFill: Float16 = -10000.0

    let tokenizer: ZhiyiTokenizer
    let ngram: ZhiyiNGramTable
    private let model: MLModel
    // Foreground ranking and OfflineInput share one encoder. Keep only the synchronous
    // Core ML call serialized; tokenization and input arrays are request-local.
    private let predictionLock = NSLock()

    private struct CacheKey: Hashable, Sendable {
        let context: String
        let spelling: String
        let candidates: [String]
    }
    private struct CacheState: Sendable {
        var entries = [CacheKey: [Float]]()
        var order = [CacheKey]()
    }
    private let cacheState = Mutex<CacheState>(CacheState())
    private static let maxCacheEntries = 64

    private struct ResourceCache: Sendable {
        var models = [String: NeuralReranker]()
        /// Missing or broken resources are retried at most once a minute.
        var failures = [String: TimeInterval]()
    }
    private static let resourcesCache = Mutex(ResourceCache())

    static func shared(resources: URL) -> NeuralReranker? {
        let key = resources.standardizedFileURL.path
        // Engine startup and next-word prewarming can request the same encoder concurrently.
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
        let modelURL = resources.appendingPathComponent("ZhiyiReranker.mlmodelc")
        let vocabURL = resources.appendingPathComponent("zhiyi_vocab.json")
        let ngramURL = resources.appendingPathComponent("zhiyi_ngram.bin")
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelURL.path),
              fm.fileExists(atPath: vocabURL.path),
              fm.fileExists(atPath: ngramURL.path),
              let tok = ZhiyiTokenizer(url: vocabURL),
              let table = ZhiyiNGramTable(url: ngramURL),
              table.rows == 1_000_003, table.vocabSize == tok.vocabSize else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let loaded = try? MLModel(contentsOf: modelURL, configuration: config) else { return nil }
        tokenizer = tok
        ngram = table
        model = loaded
    }

    /// The decoder's short warm-up uses the smallest shape. Exercise the next
    /// shape before a growing document makes ranking cross that boundary.
    /// Synthetic IDs go directly to the encoder, never into the score cache.
    func prewarmLongerContext() {
        let size = Self.buckets[1]
        var ids = [Int32](repeating: tokenizer.unkID, count: size)
        ids[0] = tokenizer.bosID
        ids[size - 1] = tokenizer.eosID
        _ = encode(inputIDs: ids, unitIDs: [Int32](repeating: 0, count: size), prefixLen: size)
    }

    /// Build Zhiyi slot units (`f:<syl>` / `p:<prefix>` / `l:<char>`) from typed pinyin spelling.
    func slotUnits(for spelling: String, syllables: Set<Substring>) -> [Int32] {
        let lower = spelling.lowercased()
        var ids = [Int32]()
        ids.reserveCapacity(min(tokenizer.maxSlots, lower.count))
        for rawChunk in lower.split(separator: "'") {
            let chars = Array(rawChunk)
            var pos = 0
            let n = chars.count
            while pos < n, ids.count < tokenizer.maxSlots {
                var matched = false
                let maxLen = min(6, n - pos)
                for len in stride(from: maxLen, through: 1, by: -1) {
                    let piece = String(chars[pos..<(pos + len)])
                    if syllables.contains(Substring(piece)), let uid = tokenizer.units["f:" + piece] {
                        ids.append(uid)
                        pos += len
                        matched = true
                        break
                    }
                }
                if matched { continue }
                // Partial syllable prefix (zh/ch/sh first, then longest matching `p:` prefix, else letter).
                var partialMatched = false
                let pMax = min(4, n - pos)
                for len in stride(from: pMax, through: 1, by: -1) {
                    let piece = String(chars[pos..<(pos + len)])
                    if let uid = tokenizer.units["p:" + piece] {
                        ids.append(uid)
                        pos += len
                        partialMatched = true
                        break
                    }
                }
                if !partialMatched {
                    let ch = String(chars[pos])
                    if let uid = tokenizer.units["l:" + ch] {
                        ids.append(uid)
                    }
                    pos += 1
                }
            }
        }
        return ids
    }

    /// Score `candidates` (up to `maxCandidates`) given preceding `context` and typed `spelling`.
    func score(context: String, spelling: String, syllables: Set<Substring>, candidates: [String]) -> [Float]? {
        let count = min(candidates.count, Self.maxCandidates)
        guard count >= 2 else { return nil }
        let trimmedCandidates = Array(candidates.prefix(count))
        let tailContext = context.count > 128 ? String(context.suffix(128)) : context
        let key = CacheKey(context: tailContext, spelling: spelling, candidates: trimmedCandidates)
        if let cached = cacheState.withLock({ $0.entries[key] }) { return cached }

        let unitSlots = slotUnits(for: spelling, syllables: syllables)
        guard let logits = scoreRaw(context: tailContext, unitSlots: unitSlots, candidates: trimmedCandidates) else {
            return nil
        }

        cacheState.withLock { state in
            state.entries[key] = logits
            state.order.append(key)
            if state.order.count > Self.maxCacheEntries {
                let oldest = state.order.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
        }
        return logits
    }

    /// Low-level scoring directly from pre-built slot unit IDs (used for upstream test-vector verification).
    func scoreRaw(context: String, unitSlots: [Int32], candidates: [String],
                  requireCompleteCandidates: Bool = false) -> [Float]? {
        let count = min(candidates.count, Self.maxCandidates)
        guard count >= 2 else { return nil }

        let texts = candidates.count == count ? candidates : Array(candidates.prefix(count))
        let encodedCandidates = tokenizer.encodeCandidates(texts, limit: requireCompleteCandidates ? nil : tokenizer.maxCandidateTokens)
        guard encodedCandidates.count == count else { return nil }
        if requireCompleteCandidates && encodedCandidates.contains(where: { $0.count > tokenizer.maxCandidateTokens }) {
            return nil
        }
        let candTotal = encodedCandidates.reduce(0) { $0 + $1.count }
        let slots = Array(unitSlots.prefix(tokenizer.maxSlots))
        // Sequence: <bos> ctx <eos> (<mask> * slots) <eos> cand_0 ... cand_{M-1} <eos>
        let fixedOverhead = 4 + slots.count + candTotal
        guard fixedOverhead <= Self.maxSequenceLength else { return nil }

        let ctxBudget = min(tokenizer.maxContextTokens, Self.maxSequenceLength - fixedOverhead)
        let rawCtx = context.isEmpty ? [Int32]() : tokenizer.encodeContext(context)
        guard context.isEmpty || !rawCtx.isEmpty else { return nil }
        let ctxTokens = rawCtx.count > ctxBudget ? Array(rawCtx.suffix(ctxBudget)) : rawCtx

        var inputIDs = [Int32]()
        inputIDs.reserveCapacity(fixedOverhead + ctxTokens.count)
        inputIDs.append(tokenizer.bosID)
        inputIDs.append(contentsOf: ctxTokens)
        inputIDs.append(tokenizer.eosID)
        let prefixLen = inputIDs.count

        var unitIDs = Array(repeating: Int32(0), count: prefixLen)
        for u in slots {
            inputIDs.append(tokenizer.maskID)
            unitIDs.append(u)
        }
        inputIDs.append(tokenizer.eosID)
        unitIDs.append(0)

        var markers = [Int32]()
        markers.reserveCapacity(count)
        for toks in encodedCandidates {
            markers.append(Int32(inputIDs.count))
            if toks.isEmpty {
                inputIDs.append(tokenizer.unkID)
            } else {
                inputIDs.append(contentsOf: toks)
            }
        }
        inputIDs.append(tokenizer.eosID)
        if unitIDs.count < inputIDs.count {
            unitIDs.append(contentsOf: repeatElement(Int32(0), count: inputIDs.count - unitIDs.count))
        }

        let realLen = inputIDs.count
        guard realLen <= Self.maxSequenceLength else { return nil }
        return predict(inputIDs: inputIDs, unitIDs: unitIDs, markers: markers, prefixLen: prefixLen)
    }

    /// Execute the CoreML word-choice model on exact token/unit/marker sequences.
    func predict(inputIDs: [Int32], unitIDs: [Int32], markers: [Int32], prefixLen: Int) -> [Float]? {
        let mCount = min(markers.count, Self.maxCandidates)
        guard mCount >= 1,
              let out = encode(inputIDs: inputIDs, unitIDs: unitIDs, markers: markers, prefixLen: prefixLen),
              let logitsArr = out.featureValue(for: "logits")?.multiArrayValue,
              logitsArr.dataType == .float32, logitsArr.count >= mCount else { return nil }

        let logitsPtr = logitsArr.dataPointer.assumingMemoryBound(to: Float.self)
        var scores = [Float]()
        scores.reserveCapacity(mCount)
        for i in 0..<mCount {
            guard logitsPtr[i].isFinite else { return nil }
            scores.append(logitsPtr[i])
        }
        return scores
    }

    // One shared encoder for ranking and generation. Empty markers leave the candidate mask at zero.
    func encode(inputIDs: [Int32], unitIDs: [Int32], markers: [Int32] = [], prefixLen: Int) -> MLFeatureProvider? {
        let realLen = inputIDs.count
        let mCount = min(markers.count, Self.maxCandidates)
        guard (2...Self.maxSequenceLength).contains(realLen), unitIDs.count == realLen,
              (2...realLen).contains(prefixLen) else { return nil }
        guard let seqLen = Self.buckets.first(where: { $0 >= realLen }) else { return nil }

        let n = NSNumber(value: seqLen)
        guard let idsArr = try? MLMultiArray(shape: [1, n], dataType: .int32),
              let unitsArr = try? MLMultiArray(shape: [1, n], dataType: .int32),
              let candArr = try? MLMultiArray(shape: [1, n], dataType: .float16),
              let tokNgArr = try? MLMultiArray(shape: [1, n, 128], dataType: .float16),
              let fullArr = try? MLMultiArray(shape: [1, 1, n, n], dataType: .float16),
              let slideArr = try? MLMultiArray(shape: [1, 1, n, n], dataType: .float16),
              let markerArr = try? MLMultiArray(shape: [1, NSNumber(value: Self.maxCandidates)], dataType: .int32)
        else { return nil }

        let idsPtr = idsArr.dataPointer.assumingMemoryBound(to: Int32.self)
        let unitsPtr = unitsArr.dataPointer.assumingMemoryBound(to: Int32.self)
        let candPtr = candArr.dataPointer.assumingMemoryBound(to: Float16.self)
        let tokNgPtr = tokNgArr.dataPointer.assumingMemoryBound(to: Float16.self)
        let fullPtr = fullArr.dataPointer.assumingMemoryBound(to: Float16.self)
        let slidePtr = slideArr.dataPointer.assumingMemoryBound(to: Float16.self)
        let markerPtr = markerArr.dataPointer.assumingMemoryBound(to: Int32.self)

        memset(idsPtr, 0, seqLen * MemoryLayout<Int32>.stride)
        memset(unitsPtr, 0, seqLen * MemoryLayout<Int32>.stride)
        memset(candPtr, 0, seqLen * MemoryLayout<Float16>.stride)
        memset(markerPtr, 0, Self.maxCandidates * MemoryLayout<Int32>.stride)

        for i in 0..<realLen {
            idsPtr[i] = inputIDs[i]
            unitsPtr[i] = unitIDs[i]
        }
        for i in 0..<mCount {
            let pos = Int(markers[i])
            markerPtr[i] = markers[i]
            if pos >= 0 && pos < realLen {
                candPtr[pos] = 1.0
            }
        }

        let tokNg = UnsafeMutableBufferPointer(start: tokNgPtr, count: tokNgArr.count)
        guard ngram.writeTokens(inputIDs, prefix: prefixLen, markers: markers, to: tokNg) else { return nil }

        // Prefix + padding (+ sliding window) attention masks
        let totalMask = seqLen * seqLen
        for i in 0..<totalMask {
            fullPtr[i] = Self.maskFill
            slidePtr[i] = Self.maskFill
        }
        for i in 0..<realLen {
            let row = i * seqLen
            let keyLimit = i < prefixLen ? prefixLen : realLen
            for j in 0..<keyLimit { fullPtr[row + j] = 0 }
            let lo = max(0, i - Self.slidingWindow)
            let hi = min(keyLimit, i + Self.slidingWindow + 1)
            for j in lo..<hi { slidePtr[row + j] = 0 }
        }
        for i in realLen..<seqLen {
            let row = i * seqLen
            fullPtr[row] = 0
            slidePtr[row] = 0
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: idsArr),
            "unit_ids": MLFeatureValue(multiArray: unitsArr),
            "cand_mask": MLFeatureValue(multiArray: candArr),
            "tok_ng": MLFeatureValue(multiArray: tokNgArr),
            "full_mask": MLFeatureValue(multiArray: fullArr),
            "sliding_mask": MLFeatureValue(multiArray: slideArr),
            "marker_pos": MLFeatureValue(multiArray: markerArr),
        ]) else { return nil }
        return predictionLock.withLock {
            try? model.prediction(from: provider)
        }
    }
}
