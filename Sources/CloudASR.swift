import Foundation

enum CloudASR {
    static func transcribe(wav: Data, route: DictationRoute, settings: AISettings, session: URLSession = AIHTTP.defaultSession) async throws -> String {
        try Task.checkCancellation()
        let wav = trimSilence(wav)
        try validateWAV(wav)
        let config = try settings.configuration()
        guard config.dictationRoute == route else { throw CancellationError() }
        let boundary = UUID().uuidString
        let key: String
        let endpoint: URL
        let provider: String
        var body = Data()
        switch route {
        case .apple:
            throw CancellationError()
        case .deepSeek:
            provider = "DeepSeek"
            endpoint = URL(string: "https://api.deepseek.com/v1/tools/asr")!
            key = try settings.deepSeekDictationKey(in: config)
        case .openRouter(let model):
            provider = "OpenRouter"
            endpoint = URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!
            key = try settings.openRouterDictationKey(in: config)
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(model)\r\n".utf8)
        }
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 75)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        try settings.verifyDictationUpload(using: config)
        let started = Date()
        let data = try await AIHTTP.send(request, service: "\(provider) 语音识别", session: session)
        struct Transcription: Decodable { let text: String }
        guard let reply = try? JSONDecoder().decode(Transcription.self, from: data) else {
            throw AIError("\(provider) 语音识别返回的数据格式无效。")
        }
        let usage = parseUsage(data, route: route)
        // Transcription is usually billed by audio length; a reply without token counts is complete.
        UsageStatistics(databaseURL: settings.databaseURL).recordRequest(
            input: usage?.input, output: usage?.output, total: usage?.total,
            cachedInput: usage?.cachedInput, estimatedUSD: usage?.usd, billedByTokens: false, at: started
        )
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AIError("\(provider) 未识别到文字。") }
        return text
    }

    private struct ASRUsage {
        let input: Int?
        let output: Int?
        let total: Int?
        let cachedInput: Int?
        let usd: Double?
    }

    private static func parseUsage(_ data: Data, route: DictationRoute) -> ASRUsage? {
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let usage = reply["usage"] as? [String: Any] else { return nil }
        func tokens(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let count = number as? Int, count >= 0 else { return nil }
            return count
        }
        let promptDetails = usage["prompt_tokens_details"] as? [String: Any]
        let inputDetails = usage["input_token_details"] as? [String: Any]
        let hit = tokens(usage["prompt_cache_hit_tokens"])
            ?? tokens(promptDetails?["cached_tokens"])
            ?? tokens(inputDetails?["cached_tokens"])
        let miss = tokens(usage["prompt_cache_miss_tokens"])
        let input: Int?
        if let reported = tokens(usage["prompt_tokens"]) ?? tokens(usage["input_tokens"]) {
            input = reported
        } else if let hit, let miss, hit <= Int.max - miss {
            input = hit + miss
        } else {
            input = nil
        }
        let output = tokens(usage["completion_tokens"]) ?? tokens(usage["output_tokens"])
        let total = tokens(usage["total_tokens"])
        let cachedInput: Int?
        if let input, let hit, hit <= input, miss == nil || miss == input - hit { cachedInput = hit }
        else if let input, hit == nil, let miss, miss <= input { cachedInput = input - miss }
        else { cachedInput = nil }
        let usd: Double?
        if case .openRouter = route,
           let cost = usage["cost"] as? NSNumber, CFGetTypeID(cost) != CFBooleanGetTypeID(),
           cost.doubleValue.isFinite, cost.doubleValue >= 0 {
            usd = cost.doubleValue
        } else {
            usd = nil
        }
        return ASRUsage(input: input, output: output, total: total, cachedInput: cachedInput, usd: usd)
    }

    static func openRouterModels(session: URLSession = AIHTTP.defaultSession) async throws -> [String] {
        let url = URL(string: "https://openrouter.ai/api/v1/models?output_modalities=transcription")!
        return try await AIHTTP.models(at: url, key: nil, outputModality: "transcription", service: "OpenRouter 转写模型目录", session: session)
    }

    /// Cuts leading and trailing silence from a 16-bit PCM WAV before upload, keeping `margin` around speech.
    /// A side is trimmed only when that removes at least `minimumCut`, so it needs about `margin + minimumCut`
    /// of silence. Returns the input unchanged when it cannot be parsed, no frame rises above the noise floor,
    /// or neither side has that much silence.
    static func trimSilence(_ wav: Data, margin: Double = 0.5, minimumCut: Double = 0.5) -> Data {
        let bytes = [UInt8](wav)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        func tag(_ at: Int, _ name: String) -> Bool { bytes[at..<at + 4].elementsEqual(name.utf8) }
        guard bytes.count >= 12, tag(0, "RIFF"), tag(8, "WAVE") else { return wav }
        var cursor = 12
        var format: Range<Int>?
        var audio: Range<Int>?
        while cursor + 8 <= bytes.count {
            let size = u32(cursor + 4)
            let start = cursor + 8
            guard start + size <= bytes.count else { return wav }
            if tag(cursor, "fmt ") { format = start..<start + size }
            if tag(cursor, "data") { audio = start..<start + size }
            cursor = start + size + size % 2
        }
        guard let format, format.count >= 16, let audio, u16(format.lowerBound) == 1, u16(format.lowerBound + 14) == 16 else { return wav }
        let channels = u16(format.lowerBound + 2)
        let rate = u32(format.lowerBound + 4)
        let frameBytes = channels * 2
        guard channels > 0, rate > 0, audio.count >= frameBytes else { return wav }
        let frames = audio.count / frameBytes
        let window = max(1, rate / 50)  // 20 ms
        var levels: [Double] = []
        levels.reserveCapacity(frames / window + 1)
        var frame = 0
        while frame < frames {
            let end = min(frames, frame + window)
            var sum = 0.0
            for index in frame..<end {
                let at = audio.lowerBound + index * frameBytes
                let sample = Double(Int16(bitPattern: UInt16(u16(at))))
                sum += sample * sample
            }
            levels.append((sum / Double(end - frame)).squareRoot())
            frame = end
        }
        // Voice is whatever is about 10 dB above the quietest windows or within 30 dB of the loudest, whichever
        // is lower: a hold-to-talk recording often has no real silence, so its quietest windows are the gaps
        // between words, and a threshold tied only to them would cut soft onsets and trailing particles.
        // The absolute floor (about -55 dBFS) keeps hiss from counting, and the threshold always stays a little
        // above the quietest windows: for a soft speaker in a noisy room the loudest window / 30 can fall below
        // the noise, which would make every window count as voice and leave the silence untrimmed.
        let sorted = levels.sorted()
        let quiet = sorted[sorted.count / 10]
        let threshold = max(60, quiet * 1.5, min(quiet * 3, sorted[sorted.count - 1] / 30))
        guard let first = levels.firstIndex(where: { $0 > threshold }),
              let last = levels.lastIndex(where: { $0 > threshold }) else { return wav }
        let pad = Int(margin * Double(rate))
        // Trim a side only when it holds a clear stretch of silence; a short one is not worth the risk.
        let cut = Int(minimumCut * Double(rate))
        var startFrame = max(0, first * window - pad)
        var endFrame = min(frames, (last + 1) * window + pad)
        if startFrame < cut { startFrame = 0 }
        if frames - endFrame < cut { endFrame = frames }
        guard startFrame > 0 || endFrame < frames else { return wav }
        let body = bytes[(audio.lowerBound + startFrame * frameBytes)..<(audio.lowerBound + endFrame * frameBytes)]
        var out = Data()
        func put32(_ value: Int) { out.append(contentsOf: (0..<4).map { UInt8((value >> ($0 * 8)) & 0xFF) }) }
        out.append(contentsOf: "RIFF".utf8); put32(36 + body.count); out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8); put32(16); out.append(contentsOf: bytes[format.lowerBound..<format.lowerBound + 16])
        out.append(contentsOf: "data".utf8); put32(body.count); out.append(contentsOf: body)
        return out
    }

    static func validateWAV(_ wav: Data) throws {
        guard wav.count <= 8 * 1024 * 1024 else { throw AIError("云端听写的录音文件最大为 8 MiB。") }
        let invalid = AIError("云端听写的录音须为有效的 16 位 PCM WAV 文件。")
        try wav.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func u16(_ at: Int) -> Int { Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt16.self))) }
            func u32(_ at: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
            func tag(_ at: Int, _ name: String) -> Bool { bytes[at..<at + 4].elementsEqual(name.utf8) }
            guard bytes.count >= 12, tag(0, "RIFF"), u32(4) == bytes.count - 8, tag(8, "WAVE") else { throw invalid }
            var bytesPerFrame = 0
            var sampleRate = 0
            var audioSize: Int?
            var cursor = 12
            while cursor < bytes.count {
                guard bytes.count - cursor >= 8 else { throw invalid }
                let size = u32(cursor + 4)
                let start = cursor + 8
                let end = start + size + size % 2
                guard end <= bytes.count else { throw invalid }
                if tag(cursor, "fmt ") {
                    guard sampleRate == 0, size >= 16, u16(start) == 1, u16(start + 14) == 16 else { throw invalid }
                    let channels = u16(start + 2)
                    sampleRate = u32(start + 4)
                    bytesPerFrame = channels * 2
                    guard [1, 2].contains(channels),
                          [8000, 16000, 22050, 24000, 32000, 44100, 48000].contains(sampleRate),
                          u32(start + 8) == sampleRate * bytesPerFrame, u16(start + 12) == bytesPerFrame else { throw invalid }
                } else if tag(cursor, "data") {
                    guard audioSize == nil else { throw invalid }
                    audioSize = size
                }
                cursor = end
            }
            guard bytesPerFrame > 0, let audioSize, audioSize > 0, audioSize % bytesPerFrame == 0 else { throw invalid }
            guard audioSize / bytesPerFrame <= sampleRate * 120 else { throw AIError("云端听写的录音最长为 120 秒。") }
        }
    }
}
