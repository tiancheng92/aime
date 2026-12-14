import CoreML
import Foundation
import os
import Synchronization

/// Pure-Swift 32k Unigram Viterbi tokenizer matching Zhiyi zhen-feather-1206's
/// `tokenizer.json` (`prepend_scheme: always`) and `tokenizer.candidates.json` (`never`).
final class ZhiyiTokenizer {
    let bosID: Int32
    let eosID: Int32
    let unkID: Int32
    let maskID: Int32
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
    private var byteTokens: [Int32]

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
              let parsed = try? JSONDecoder().decode(CompactVocab.self, from: data) else { return nil }
        bosID = parsed.bos
        eosID = parsed.eos
        unkID = parsed.unk
        maskID = parsed.mask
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
            let id = Int32(index)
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

    func encodeContext(_ text: String) -> [Int32] {
        encode(text, prependMetaspace: true)
    }

    func encodeCandidate(_ text: String) -> [Int32] {
        encode(text, prependMetaspace: false)
    }

    private func encode(_ raw: String, prependMetaspace: Bool) -> [Int32] {
        guard !raw.isEmpty else { return [] }
        let cleaned = raw.replacingOccurrences(of: "<mask>", with: " ")
        let normalized = cleaned.replacingOccurrences(of: " ", with: "\u{2581}")
        let prefixed = (prependMetaspace && !normalized.hasPrefix("\u{2581}"))
            ? ("\u{2581}" + normalized)
            : normalized

        // Metaspace(split=true): split before every U+2581 (keeping U+2581 on the right chunk).
        var result = [Int32]()
        result.reserveCapacity(prefixed.count)
        let metaspace: Character = "\u{2581}"
        var start = prefixed.startIndex
        var idx = prefixed.index(after: start)
        while idx < prefixed.endIndex {
            if prefixed[idx] == metaspace {
                viterbiEncode(prefixed[start..<idx], into: &result)
                start = idx
            }
            idx = prefixed.index(after: idx)
        }
        if start < prefixed.endIndex {
            viterbiEncode(prefixed[start..<prefixed.endIndex], into: &result)
        }
        return result
    }

    @inline(__always)
    private func child(of node: Int, byte: UInt8) -> Int? {
        var low = Int(edgeStart[node]), high = Int(edgeStart[node + 1])
        while low < high {
            let mid = (low + high) >> 1
            let value = edgeBytes[mid]
            if value == byte { return Int(edgeTargets[mid]) }
            if value < byte { low = mid + 1 } else { high = mid }
        }
        return nil
    }

    private func viterbiEncode(_ segment: Substring, into out: inout [Int32]) {
        let utf8 = Array(segment.utf8)
        let n = utf8.count
        guard n > 0 else { return }

        var bestScore = Array(repeating: -Float.infinity, count: n + 1)
        var bestPrev = Array(repeating: -1, count: n + 1)
        var bestToken = Array(repeating: unkID, count: n + 1)
        bestScore[0] = 0

        for i in 0..<n {
            let base = bestScore[i]
            guard base.isFinite else { continue }
            var node = 0
            var matched = false
            var j = i
            while j < n, let next = child(of: node, byte: utf8[j]) {
                node = next
                j += 1
                let tid = tokenIDs[node]
                if tid >= 0 {
                    matched = true
                    let candScore = base + scores[node]
                    if candScore > bestScore[j] {
                        bestScore[j] = candScore
                        bestPrev[j] = i
                        bestToken[j] = tid
                    }
                }
            }
            // UTF-8 byte fallback when no vocabulary piece starts at i.
            if !matched {
                let step = utf8CharLength(utf8[i])
                let end = min(n, i + step)
                let fallbackScore = base - 100.0 * Float(end - i)
                if fallbackScore > bestScore[end] {
                    bestScore[end] = fallbackScore
                    bestPrev[end] = i
                    bestToken[end] = -2 // sentinel: emit byteTokens[i..<end]
                }
            }
        }

        // Backtrack token spans.
        var spans = [(start: Int, end: Int, token: Int32)]()
        var pos = n
        while pos > 0 {
            let prev = bestPrev[pos]
            guard prev >= 0 else { break }
            spans.append((prev, pos, bestToken[pos]))
            pos = prev
        }
        for span in spans.reversed() {
            if span.token == -2 {
                for b in span.start..<span.end {
                    out.append(byteTokens[Int(utf8[b])])
                }
            } else {
                out.append(span.token)
            }
        }
    }

    private func utf8CharLength(_ firstByte: UInt8) -> Int {
        if firstByte < 0x80 { return 1 }
        if (firstByte & 0xE0) == 0xC0 { return 2 }
        if (firstByte & 0xF0) == 0xE0 { return 3 }
        if (firstByte & 0xF8) == 0xF0 { return 4 }
        return 1
    }
}

/// Zero-copy mmap reader for Zhiyi's PQ16 hashed n-gram memory table (1,000,003 × 64).
final class ZhiyiNGramTable {
    static let noneID: Int64 = -7

    let rows: Int
    let vocabSize: Int
    private let mapped: Data
    private let idmap: [Int32]
    private let codebooksF16: [Float16] // 16 * 256 * 4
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

        var cb = Array(repeating: Float16(0), count: codebookFloats)
        let cbStart = 12 + idmapBytes
        data.withUnsafeBytes { raw in
            for i in 0..<codebookFloats {
                cb[i] = Float16(raw.loadUnaligned(fromByteOffset: cbStart + i * 4, as: Float.self))
            }
        }
        codebooksF16 = cb
    }

    @inline(__always)
    func oldID(for tokenID: Int32) -> Int64 {
        let idx = Int(tokenID)
        guard idx >= 0 && idx < vocabSize else { return Self.noneID }
        return Int64(idmap[idx])
    }

    @inline(__always)
    func hash2(salt: Int64, _ t1: Int64, _ t2: Int64) -> Int {
        var x = salt &* 0x9E37_79B1 &+ 12345
        x = (x ^ (t1 &+ 1)) &* 0x100_0000_01B3
        x = x ^ (x >> 29)
        x = (x ^ (t2 &+ 1)) &* 0x100_0000_01B3
        x = x ^ (x >> 29)
        let mod = x % Int64(rows)
        return Int(mod < 0 ? mod + Int64(rows) : mod)
    }

    @inline(__always)
    func hash3(salt: Int64, _ t1: Int64, _ t2: Int64, _ t3: Int64) -> Int {
        var x = salt &* 0x9E37_79B1 &+ 12345
        x = (x ^ (t1 &+ 1)) &* 0x100_0000_01B3
        x = x ^ (x >> 29)
        x = (x ^ (t2 &+ 1)) &* 0x100_0000_01B3
        x = x ^ (x >> 29)
        x = (x ^ (t3 &+ 1)) &* 0x100_0000_01B3
        x = x ^ (x >> 29)
        let mod = x % Int64(rows)
        return Int(mod < 0 ? mod + Int64(rows) : mod)
    }

    @inline(__always)
    func writeRow(_ row: Int, to dst: UnsafeMutablePointer<Float16>) {
        let base = codesOffset + row * 16
        mapped.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            codebooksF16.withUnsafeBufferPointer { cb in
                guard let cbBase = cb.baseAddress else { return }
                for p in 0..<16 {
                    let code = Int(ptr[base + p])
                    let srcOffset = (p * 256 + code) * 4
                    let dstOffset = p * 4
                    dst[dstOffset] = cbBase[srcOffset]
                    dst[dstOffset + 1] = cbBase[srcOffset + 1]
                    dst[dstOffset + 2] = cbBase[srcOffset + 2]
                    dst[dstOffset + 3] = cbBase[srcOffset + 3]
                }
            }
        }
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
              let table = ZhiyiNGramTable(url: ngramURL) else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let loaded = try? MLModel(contentsOf: modelURL, configuration: config) else { return nil }
        tokenizer = tok
        ngram = table
        model = loaded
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
    func scoreRaw(context: String, unitSlots: [Int32], candidates: [String]) -> [Float]? {
        let count = min(candidates.count, Self.maxCandidates)
        guard count >= 2 else { return nil }

        let encodedCandidates = candidates.prefix(count).map {
            Array(tokenizer.encodeCandidate($0).prefix(tokenizer.maxCandidateTokens))
        }
        let candTotal = encodedCandidates.reduce(0) { $0 + $1.count }
        let slots = Array(unitSlots.prefix(tokenizer.maxSlots))
        // Sequence: <bos> ctx <eos> (<mask> * slots) <eos> cand_0 ... cand_{M-1} <eos>
        let fixedOverhead = 4 + slots.count + candTotal
        guard fixedOverhead <= Self.maxSequenceLength else { return nil }

        let ctxBudget = min(tokenizer.maxContextTokens, Self.maxSequenceLength - fixedOverhead)
        let rawCtx = context.isEmpty ? [Int32]() : tokenizer.encodeContext(context)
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
        memset(tokNgPtr, 0, seqLen * 128 * MemoryLayout<Float16>.stride)
        memset(markerPtr, 0, Self.maxCandidates * MemoryLayout<Int32>.stride)

        for i in 0..<realLen {
            idsPtr[i] = inputIDs[i]
            unitsPtr[i] = unitIDs[i]
        }
        var markerSet = Set<Int>()
        markerSet.reserveCapacity(mCount)
        for i in 0..<mCount {
            let pos = Int(markers[i])
            markerPtr[i] = markers[i]
            if pos >= 0 && pos < realLen {
                candPtr[pos] = 1.0
                markerSet.insert(pos)
            }
        }

        // Precompute old 256k token IDs for n-gram hashing.
        var oldIDs = [Int64]()
        oldIDs.reserveCapacity(realLen)
        for tid in inputIDs { oldIDs.append(ngram.oldID(for: tid)) }

        let c1 = prefixLen >= 2 ? oldIDs[prefixLen - 2] : ZhiyiNGramTable.noneID
        let c2 = prefixLen >= 3 ? oldIDs[prefixLen - 3] : ZhiyiNGramTable.noneID

        // 1. Context token n-gram keys: 1 <= p < prefixLen - 1
        if prefixLen > 2 {
            for p in 1..<(prefixLen - 1) {
                let prev1 = oldIDs[p - 1]
                let prev2 = p >= 2 ? oldIDs[p - 2] : ZhiyiNGramTable.noneID
                let r2 = ngram.hash2(salt: 1, prev1, oldIDs[p])
                let r3 = ngram.hash3(salt: 2, prev2, prev1, oldIDs[p])
                let base = tokNgPtr.advanced(by: p * 128)
                ngram.writeRow(r2, to: base)
                ngram.writeRow(r3, to: base.advanced(by: 64))
            }
        }

        // 2. Candidate token n-gram keys: first marker ..< realLen - 1
        if mCount > 0 {
            let firstMarker = Int(markers[0])
            if firstMarker >= 0 && firstMarker < realLen - 1 {
                var curStart = firstMarker
                for p in firstMarker..<(realLen - 1) {
                    if markerSet.contains(p) { curStart = p }
                    let off = p - curStart
                    let prev1: Int64
                    let prev2: Int64
                    if off == 0 {
                        prev1 = c1; prev2 = c2
                    } else if off == 1 {
                        prev1 = oldIDs[p - 1]; prev2 = c1
                    } else {
                        prev1 = oldIDs[p - 1]; prev2 = oldIDs[p - 2]
                    }
                    let r2 = ngram.hash2(salt: 1, prev1, oldIDs[p])
                    let r3 = ngram.hash3(salt: 2, prev2, prev1, oldIDs[p])
                    let base = tokNgPtr.advanced(by: p * 128)
                    ngram.writeRow(r2, to: base)
                    ngram.writeRow(r3, to: base.advanced(by: 64))
                }
            }
        }

        // 3. Prefix + padding (+ sliding window) attention masks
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
