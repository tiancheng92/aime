import Foundation
import AVFoundation
import os

private final class MockASR: URLProtocol, @unchecked Sendable {
    private struct State: Sendable {
        var reply: @Sendable (MockASR) -> Void = { _ in preconditionFailure("意外的网络请求") }
        var requests = 0
        var expectedURL = "https://api.deepseek.com/v1/tools/asr"
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    static var reply: @Sendable (MockASR) -> Void {
        get { state.withLock { $0.reply } }
        set { state.withLock { $0.reply = newValue } }
    }
    static var requests: Int {
        get { state.withLock { $0.requests } }
        set { state.withLock { $0.requests = newValue } }
    }
    static var expectedURL: String {
        get { state.withLock { $0.expectedURL } }
        set { state.withLock { $0.expectedURL = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        precondition(request.url?.absoluteString == Self.expectedURL, "请求被发往其他地址")
        Self.reply(self)
    }
    override func stopLoading() {}

    func finish(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    func readBody() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { preconditionFailure("缺少上传正文") }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            precondition(count >= 0)
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

@main
enum CloudASRCheck {
    static func wave(rate: Int = 16000, channels: Int = 1, frames: Int = 8) -> Data {
        let frameSize = channels * 2
        let size = frames * frameSize
        var data = Data("RIFF".utf8)
        func append(_ value: Int, bytes: Int) {
            for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * shift))) }
        }
        append(36 + size, bytes: 4)
        data.append(Data("WAVEfmt ".utf8))
        append(16, bytes: 4)
        append(1, bytes: 2)
        append(channels, bytes: 2)
        append(rate, bytes: 4)
        append(rate * frameSize, bytes: 4)
        append(frameSize, bytes: 2)
        append(16, bytes: 2)
        data.append(Data("data".utf8))
        append(size, bytes: 4)
        data.append(Data(repeating: 0xfe, count: size))
        return data
    }

    static func checkTrimSilence() throws {
        // 1.5 s silence, 0.5 s tone, 1.5 s silence at 16 kHz mono (clear of the margin + minimumCut boundary).
        let rate = 16000
        var samples = [Int16](repeating: 0, count: rate * 3 / 2)
        samples += (0..<rate / 2).map { Int16(8000 * sin(Double($0) * 2 * .pi * 440 / Double(rate))) }
        samples += [Int16](repeating: 0, count: rate * 3 / 2)
        var wav = wave(rate: rate, frames: samples.count)
        wav.replaceSubrange(44..<wav.count, with: samples.withUnsafeBytes { Data($0) })
        let trimmed = CloudASR.trimSilence(wav)
        // Data slices can start at nonzero indices. The scanner borrows
        // the exact WAV span, without reading either surrounding byte.
        let wrapped = Data([0xff]) + wav + Data([0xff])
        precondition(CloudASR.trimSilence(wrapped.dropFirst().dropLast()) == trimmed)
        try CloudASR.validateWAV(trimmed)
        let seconds = Double(trimmed.count - 44) / Double(rate * 2)
        precondition(abs(seconds - 1.5) < 0.05, "裁掉首尾静音后应保留语音与前后各 0.5 秒：\(seconds)")
        // Speakers on different channels must both survive the cut.
        var stereo = [Int16](repeating: 0, count: rate * 10)
        for i in 0..<(rate / 2) {
            stereo[rate * 3 + 2 * i] = .min
            stereo[rate * 6 + 2 * i + 1] = .max
        }
        var stereoWav = wave(rate: rate, channels: 2, frames: rate * 5)
        stereoWav.replaceSubrange(44..<stereoWav.count, with: stereo.withUnsafeBytes { Data($0) })
        let cropped = CloudASR.trimSilence(stereoWav)
        try CloudASR.validateWAV(cropped)
        precondition(cropped.dropFirst(44) == stereoWav[(44 + rate * 4)..<(44 + rate * 16)],
                     "双声道只应裁去两端各一秒的静音")
        // Hold-to-talk with no real silence: gaps between words, a loud phrase, then a soft trailing word.
        func tone(_ seconds: Double, _ amplitude: Double) -> [Int16] {
            (0..<Int(seconds * Double(rate))).map { Int16(amplitude * sin(Double($0) * 2 * .pi * 220 / Double(rate))) }
        }
        let speech = tone(0.2, 200) + tone(1, 8000) + tone(0.2, 200) + tone(0.5, 450) + tone(0.6, 200) + [Int16](repeating: 0, count: rate * 2)
        var spoken = wave(rate: rate, frames: speech.count)
        spoken.replaceSubrange(44..<spoken.count, with: speech.withUnsafeBytes { Data($0) })
        let kept = CloudASR.trimSilence(spoken)
        let keptSeconds = Double(kept.count - 44) / Double(rate * 2)
        precondition(abs(keptSeconds - 3.0) < 0.05, "人声及字间间隙之后保留 0.5 秒，只裁去较长的静音：\(keptSeconds)")
        let short = Array(speech.prefix(Int(2.3 * Double(rate))))
        var tight = wave(rate: rate, frames: short.count)
        tight.replaceSubrange(44..<tight.count, with: short.withUnsafeBytes { Data($0) })
        precondition(CloudASR.trimSilence(tight) == tight, "首尾没有明显静音时应原样上传")
        // A soft speaker over steady room noise: the loudest window / 30 lies below the noise floor.
        let noisy = tone(2, 113) + tone(0.5, 2828) + tone(2, 113)
        var room = wave(rate: rate, frames: noisy.count)
        room.replaceSubrange(44..<room.count, with: noisy.withUnsafeBytes { Data($0) })
        let roomSeconds = Double(CloudASR.trimSilence(room).count - 44) / Double(rate * 2)
        precondition(abs(roomSeconds - 1.5) < 0.05, "底噪之上轻声说话时仍应裁掉首尾的噪声段：\(roomSeconds)")
        precondition(CloudASR.trimSilence(wave(frames: 1600)) == wave(frames: 1600), "无明显语音时应原样上传")
        precondition(CloudASR.trimSilence(Data("not a wav".utf8)) == Data("not a wav".utf8))
    }

    static func checkWAV() throws {
        func reject(_ data: Data, _ reason: String) {
            do { try CloudASR.validateWAV(data); preconditionFailure("应拒绝无效录音") }
            catch { precondition(error.localizedDescription.contains(reason)) }
        }
        for rate in [8000, 16000, 22050, 24000, 32000, 44100, 48000] {
            try CloudASR.validateWAV(wave(rate: rate, channels: 2))
        }
        try CloudASR.validateWAV(wave(rate: 8000, frames: 8000 * 120))
        reject(wave(rate: 8000, frames: 8000 * 120 + 1), "120 秒")
        let maxFrames = (8 * 1024 * 1024 - 44) / 2
        try CloudASR.validateWAV(wave(rate: 48000, frames: maxFrames))
        reject(wave(rate: 48000, frames: maxFrames + 1), "8 MiB")
        reject(wave(rate: 96000), "WAV")
        reject(wave(channels: 3), "WAV")
        reject(wave(frames: 0), "WAV")
        reject(wave().dropLast(), "WAV")
        var padded = wave()
        padded.insert(contentsOf: [0x4a, 0x55, 0x4e, 0x4b, 1, 0, 0, 0, 0xab, 0], at: 12)
        padded[4] += 10
        try CloudASR.validateWAV(padded)
        padded.remove(at: 21)
        padded[4] -= 1
        reject(padded, "WAV")
        for index in [0, 4, 8, 16, 20, 28, 32, 34, 40] {
            var malformed = wave()
            malformed[index] = 0xff
            reject(malformed, "WAV")
        }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160)!
        samples.frameLength = 160
        samples.int16ChannelData![0].initialize(repeating: 0, count: 160)
        do {
            let file = try AVAudioFile(forWriting: fileURL, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            try file.write(from: samples)
        }
        try CloudASR.validateWAV(Data(contentsOf: fileURL))
    }

    static func checkTextCatalog(session: URLSession) async throws {
        let gateway = "https://catalog.invalid:8443/ai/v1"
        for (address, expected, key) in [
            (gateway + "/", gateway + "/models", "compatible-test"),
            (gateway + "/chat/completions", gateway + "/models", "rotated-test"),
            ("https://api.deepseek.com", "https://api.deepseek.com/models", "deepseek-test"),
            ("https://openrouter.ai/api/v1", "https://openrouter.ai/api/v1/models/user", "openrouter-test"),
            ("https://openrouter.ai/api/v1/chat/completions", "https://openrouter.ai/api/v1/models/user", "openrouter-chat-test")
        ] {
            MockASR.expectedURL = expected
            MockASR.reply = { mock in
                precondition(mock.request.httpMethod == "GET" && mock.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
                precondition(mock.request.httpBody == nil && mock.request.httpBodyStream == nil)
                mock.finish(200, """
                {"data":[{"id":"z/chat:free"},{"id":"a/chat","architecture":{"output_modalities":["text","image"]}},
                         {"id":"z/chat:free"},{"id":"audio","architecture":{"output_modalities":["audio"]}},{"id":""}]}
                """)
            }
            let models = try await AIEndpoint(baseURL: address).models(apiKey: key, session: session)
            precondition(models == ["a/chat", "z/chat:free"])
        }
        let endpoint = AIEndpoint(baseURL: gateway)
        MockASR.expectedURL = gateway + "/models"
        MockASR.reply = { $0.finish(401, "private-response") }
        do { _ = try await endpoint.models(apiKey: "rejected-test", session: session); preconditionFailure("未报告目录鉴权失败") }
        catch let error as AIError {
            let message = error.localizedDescription
            precondition(message.contains("401") && !message.contains("rejected-test") && !message.contains("private-response"))
        }
        let count = MockASR.requests
        for (address, key) in [(gateway, ""), (gateway, "  "), (gateway, "key\nheader"), (gateway + "?token=test", "key")] {
            do { _ = try await AIEndpoint(baseURL: address).models(apiKey: key, session: session); preconditionFailure("接受了无效目录参数") }
            catch is AIError {}
        }
        precondition(MockASR.requests == count)
    }

    static func main() async throws {
        try checkWAV()
        try checkTrimSilence()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = AISettings(databaseURL: root.appendingPathComponent("settings.sqlite3"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockASR.self]
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let wav = wave()
        var route = DictationRoute.deepSeek
        func transcribe() async throws -> String {
            try await CloudASR.transcribe(wav: wav, route: route, settings: settings, session: session)
        }
        do { _ = try await transcribe(); preconditionFailure("设备端模式仍发起云端识别") }
        catch is CancellationError {}
        let original = try settings.configuration()
        var cloud = original
        cloud.dictationProvider = .cloud
        cloud.provider = .deepSeek
        cloud.deepSeekDictationEnabled = true
        cloud.compatible.baseURL = "https://openrouter.ai/api/v1"
        try settings.save(cloud, replacing: original, keys: [.deepSeek: "demo-deepseek", .compatible: "demo-compatible"])
        for address in ["http://api.deepseek.com", "https://proxy.invalid", "https://api.deepseek.com:8443"] {
            var invalid = try settings.configuration()
            invalid.deepSeek.baseURL = address
            do { _ = try settings.deepSeekDictationKey(in: invalid); preconditionFailure("错误地址取得了密钥") }
            catch is AIError {}
        }
        precondition(MockASR.requests == 0)
        @Sendable func checkUpload(_ mock: MockASR, key: String, model: String? = nil) {
            let request = mock.request
            precondition(request.httpMethod == "POST")
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
            let prefix = "multipart/form-data; boundary="
            let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
            precondition(contentType.hasPrefix(prefix))
            let boundary = contentType.dropFirst(prefix.count)
            precondition(!boundary.isEmpty)
            var expected = Data()
            if let model {
                expected.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(model)\r\n".utf8)
            }
            expected.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
            expected.append(wav)
            expected.append(Data("\r\n--\(boundary)--\r\n".utf8))
            precondition(mock.readBody() == expected, "上传正文与录音不符")
        }
        MockASR.reply = { mock in
            checkUpload(mock, key: "demo-deepseek")
            mock.finish(200, #"{"request_id":"demo","text":" 上海的天气如何？ ","duration_ms":3200}"#)
        }
        let text = try await transcribe()
        precondition(text == "上海的天气如何？")
        func expectError(_ message: String) async throws {
            do { _ = try await transcribe(); preconditionFailure("缺少预期错误") }
            catch let error as AIError {
                precondition(error.localizedDescription.contains(message), error.localizedDescription)
                precondition(!error.localizedDescription.contains("sensitive"))
            }
        }
        for status in [400, 401, 402, 403, 408, 413, 429, 500, 503, 504] {
            MockASR.reply = { $0.finish(status, "sensitive") }
            try await expectError("HTTP \(status)")
        }
        MockASR.reply = { $0.finish(200, #"{"text":" "}"#) }
        try await expectError("未识别到文字")
        MockASR.reply = { $0.finish(200, "sensitive") }
        try await expectError("数据格式无效")
        for (code, message) in [(URLError.notConnectedToInternet, "网络"), (.timedOut, "超时")] {
            MockASR.reply = { $0.client?.urlProtocol($0, didFailWithError: URLError(code)) }
            try await expectError(message)
        }

        let deepSeek = try settings.configuration()
        var router = deepSeek
        let model = "openai/whisper-1"
        router.provider = .compatible
        router.openRouterDictationModel = model
        try settings.save(router, replacing: deepSeek, keys: [:])
        let beforeChange = MockASR.requests
        for staleRoute in [DictationRoute.deepSeek, .openRouter("example/other"), .apple] {
            route = staleRoute
            do { _ = try await transcribe(); preconditionFailure("路由变化后录音仍发送") }
            catch is CancellationError {}
        }
        for address in ["http://openrouter.ai/api/v1", "https://openrouter.ai.invalid", "https://openrouter.ai:8443"] {
            var invalid = try settings.configuration()
            invalid.compatible.baseURL = address
            do { _ = try settings.openRouterDictationKey(in: invalid); preconditionFailure("错误地址取得了密钥") }
            catch is AIError {}
        }
        precondition(beforeChange == MockASR.requests)
        route = .openRouter(model)
        MockASR.expectedURL = "https://openrouter.ai/api/v1/audio/transcriptions"
        MockASR.reply = { mock in
            checkUpload(mock, key: "demo-compatible", model: model)
            mock.finish(200, #"{"text":"下午开会","usage":{"input_tokens":120,"output_tokens":18,"total_tokens":138,"cost":0.0012}}"#)
        }
        let routerText = try await transcribe()
        precondition(routerText == "下午开会")
        let stats = UsageStatistics(databaseURL: settings.databaseURL)
        let today = try stats.days().first!
        // Previous 2xx ASR calls without token counts (1 text + 1 empty-text) are billed by duration, not incomplete,
        // while this OpenRouter response records exact tokens and USD cost; HTTP 4xx/5xx errors are excluded.
        precondition(today.inputTokens == 120 && today.outputTokens == 18 && today.totalTokens == 138,
                     "云端听写返回的 token 未计入统计：in=\(today.inputTokens) out=\(today.outputTokens) total=\(today.totalTokens)")
        precondition(today.usdRequests == 1 && today.usdNanounits == 1_200_000,
                     "OpenRouter 云端听写费用未计入统计：\(today.usdRequests) / \(today.usdNanounits)")
        precondition(today.requests == 3 && today.incompleteRequests == 0,
                     "仅 2xx 云端听写响应应计入请求数，HTTP 错误不应计入：req=\(today.requests) inc=\(today.incompleteRequests)")
        MockASR.reply = { $0.finish(429, "sensitive") }
        try await expectError("OpenRouter")
        let redirected = URL(string: "https://redirect.invalid/upload")!
        MockASR.reply = { mock in
            let response = HTTPURLResponse(url: mock.request.url!, statusCode: 307, httpVersion: nil,
                                           headerFields: ["Location": redirected.absoluteString])!
            var next = mock.request
            next.url = redirected
            mock.client?.urlProtocol(mock, wasRedirectedTo: next, redirectResponse: response)
            mock.finish(307, "")
        }
        let beforeRedirect = MockASR.requests
        try await expectError("重定向")
        precondition(MockASR.requests == beforeRedirect + 1)

        let (starts, signal) = AsyncStream<Void>.makeStream()
        MockASR.reply = { _ in signal.yield(()); signal.finish() }
        let pending = Task { try await transcribe() }
        for await _ in starts { break }
        pending.cancel()
        do { _ = try await pending.value; preconditionFailure("取消后返回了识别结果") }
        catch is CancellationError {}
        // A different notification path keeps the reader's cached route stale while sharing the same SQLite file.
        let alias = root.appendingPathComponent("writer")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let writer = AISettings(databaseURL: alias.appendingPathComponent("settings.sqlite3"))
        let previous = try writer.configuration()
        let uploads = MockASR.requests
        try writer.save(previous, replacing: previous, keys: [.compatible: "rotated-demo-key"])
        do { _ = try await transcribe(); preconditionFailure("更换密钥后仍用旧密钥上传") }
        catch is CancellationError {}
        let rotated = try writer.configuration()
        var revoked = rotated
        revoked.dictationProvider = .apple
        try writer.save(revoked, replacing: rotated, keys: [:])
        let stale = try settings.configuration()
        precondition(stale.dictationRoute == route && stale.compatible.sealedKey == previous.compatible.sealedKey)
        do { _ = try await transcribe(); preconditionFailure("撤回授权后仍上传录音") }
        catch is CancellationError {}
        precondition(MockASR.requests == uploads)
        MockASR.expectedURL = "https://openrouter.ai/api/v1/models?output_modalities=transcription"
        MockASR.reply = { mock in
            precondition(mock.request.httpMethod == "GET")
            precondition(mock.request.value(forHTTPHeaderField: "Authorization") == nil)
            precondition(mock.request.httpBody == nil && mock.request.httpBodyStream == nil)
            mock.finish(200, """
            {"data":[{"id":"x/stt","architecture":{"output_modalities":["transcription"]}},{"id":"x/stt"},
                     {"id":"a/model:free"},{"id":"x/chat","architecture":{"output_modalities":["text"]}},{"id":"x/bad id"}]}
            """)
        }
        let models = try await CloudASR.openRouterModels(session: session)
        precondition(models == ["a/model:free", "x/stt"])
        for (body, reason) in [("{}", "格式"), (#"{"data":[]}"#, "暂无")] {
            MockASR.reply = { $0.finish(200, body) }
            do { _ = try await CloudASR.openRouterModels(session: session); preconditionFailure("意外的模型目录") }
            catch let error as AIError { precondition(error.localizedDescription.contains(reason)) }
        }
        try await checkTextCatalog(session: session)
        print("文本模型目录的认证与地址、云端听写的 WAV 边界、转写目录、凭据、上传格式、重定向及取消检查通过。")
    }
}
