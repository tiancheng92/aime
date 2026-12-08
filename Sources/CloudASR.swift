import Foundation

enum CloudASR {
    static func transcribe(wav: Data, route: DictationRoute, settings: AISettings, session: URLSession = AIHTTP.defaultSession) async throws -> String {
        try Task.checkCancellation()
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
        let data = try await AIHTTP.send(request, service: "\(provider) 语音识别", session: session)
        struct Transcription: Decodable { let text: String }
        guard let reply = try? JSONDecoder().decode(Transcription.self, from: data) else {
            throw AIError("\(provider) 语音识别返回的数据格式无效。")
        }
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AIError("\(provider) 未识别到文字。") }
        return text
    }

    static func openRouterModels(session: URLSession = AIHTTP.defaultSession) async throws -> [String] {
        let url = URL(string: "https://openrouter.ai/api/v1/models?output_modalities=transcription")!
        return try await AIHTTP.models(at: url, key: nil, outputModality: "transcription", service: "OpenRouter 转写模型目录", session: session)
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
