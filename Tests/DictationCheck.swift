import AVFoundation

private final class RecordedWAV: DictationAudioRecording {
    let url: URL
    var power: Float = -160
    init(_ url: URL) { self.url = url }
    func averagePower() -> Float { power }
    func wav() throws -> Data { try MicrophoneWAV.read(url) }
}

@MainActor
private final class MockTranscriber {
    var uploads: [Data] = []
    var routes: [DictationRoute] = []
    var replies: [CheckedContinuation<String, Error>] = []

    func transcribe(_ data: Data, route: DictationRoute, settings: AISettings) async throws -> String {
        uploads.append(data)
        routes.append(route)
        return try await withCheckedThrowingContinuation { replies.append($0) }
    }
}

@main
enum DictationCheck {
    static func flushCallbacks() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
    }

    @MainActor
    static func checkLevel() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        buffer.frameLength = 480
        let meter = DictationLevelMeter()
        func tone(_ amplitude: Float) {
            let channels = buffer.floatChannelData!
            for frame in 0..<480 {
                channels[0][frame] = 0
                channels[1][frame] = amplitude * sin(2 * Float.pi * Float(frame) / 48)
            }
            meter.measure(buffer)
        }
        tone(0)
        precondition(meter.sample() == 0)
        tone(0.0001)
        precondition(meter.sample() == 0, "底噪不能使音量条跳动")
        tone(0.02)
        let soft = meter.sample()
        precondition(soft > 0 && soft < 0.5, "应读取非首声道的声音")
        tone(0.8)
        let loud = meter.sample()
        precondition(loud > soft && loud < 1)
        tone(0)
        let release = meter.sample()
        precondition(release > 0 && release < loud, "音量应平滑衰减")
        for _ in 0..<24 { _ = meter.sample() }
        precondition(meter.sample() == 0)
        for dB: Float in [-160, -55, -30, -10, 10, .nan, .infinity] {
            precondition((0...1).contains(meter.sample(recorderPower: dB)))
        }
    }

    @MainActor
    static func checkText() {
        let english = ModernTranscription.Live.preview(finalized: "我在用 new ", volatile: "build")
        precondition(english.confirmed == "我在用new" && english.partial == " build")
        let chinese = ModernTranscription.Live.preview(finalized: "明天 ", volatile: " 开会")
        precondition(chinese.confirmed == "明天" && chinese.partial == "开会")
        let cases: [(String, String)] = [
            ("我想一下..啊..叫那个小李来修一下 啊 那个 bug", "我想一下，叫那个小李来修一下bug"),
            ("好啊，那我们走吧。", "好啊，那我们走吧。"),
            ("嗯，这个方案可以。", "这个方案可以。"),
            ("那个人是谁？", "那个人是谁？"),
            ("呃 我觉得 嗯 还行吧", "我觉得还行吧"),
            ("版本是 v1.2 还是 3.5 呢", "版本是v1.2还是3.5呢"),
            ("我刚 push 了 new build 啊", "我刚push了new build"),
            ("嗯", "嗯"),
            ("就是说，我们明天开会，就是，十点。", "我们明天开会，十点。"),
            ("他说：“好的”", "他说：“好的”"),
            ("是这样 啊。", "是这样。"),
            ("a.b... 嗯？ 继续! 版本 v1.2.3", "a.b？继续！版本v1.2.3"),
            ("嗯 嗯，那个", "嗯嗯，那个"),
            ("UH? OK; 没问题", "OK；没问题"),
            ("仅有一个词", "仅有一个词"),
            ("e\u{301}   test👩🏻‍💻 结果", "e\u{301} test👩🏻‍💻结果"),
            ("A\u{037E} B", "A；B"),
            ("a.\u{FE0F}b", "a.\u{FE0F}b"),
        ]
        for (input, expected) in cases {
            let output = DictationText.clean(input)
            precondition(output == expected, "听写整理：\(input) → \(output)，应为 \(expected)")
        }
        precondition(DictationText.tidy("明天上午 10:00开项目评审会 ，记得带上 测试报告。") == "明天上午10:00开项目评审会，记得带上测试报告。")
        precondition(DictationText.tidy("用 Kubernetes 部署 new build") == "用Kubernetes部署new build")
        precondition(DictationText.tidy("\nabc　   def　中文  test\t") == "abc def中文test")
    }

    static func main() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let settings = AISettings(databaseURL: temp.appendingPathComponent("settings.sqlite3"))
        var microphones: [(Bool) -> Void] = []
        var recognitions: [(Bool) -> Void] = []
        let session = DictationSession(settings: settings, requestMicrophone: { microphones.append($0) },
                                       requestRecognition: { recognitions.append($0) }, useModern: { false })
        var events: [DictationEvent] = []
        let receive: (DictationEvent) -> Void = {
            precondition(Thread.isMainThread)
            events.append($0)
        }
        session.start(receive)
        session.cancel()
        session.start(receive)
        microphones[0](true)
        flushCallbacks()
        precondition(recognitions.isEmpty && events.isEmpty, "旧会话触发了新授权")
        microphones[1](false)
        flushCallbacks()
        guard case .failure(let microphoneError)? = events.last else { fatalError("麦克风拒绝未报告") }
        precondition(events.count == 1 && microphoneError.contains("麦克风"))

        session.start(receive)
        microphones[2](true)
        flushCallbacks()
        precondition(recognitions.count == 1)
        session.cancel()
        recognitions[0](true)
        flushCallbacks()
        precondition(events.count == 1, "取消后继续启动录音")

        session.start(receive)
        microphones[3](true)
        flushCallbacks()
        recognitions[1](false)
        flushCallbacks()
        guard case .failure(let speech)? = events.last else { fatalError("语音授权拒绝未报告") }
        precondition(events.count == 2 && speech.contains("语音识别"))

        session.start(receive)
        session.stop()
        session.stop()
        microphones[4](true)
        flushCallbacks()
        precondition(events.count == 3 && recognitions.count == 2, "停止后继续启动录音")
        precondition(DictationSession.recognitionError(NSError(domain: "kLSRErrorDomain", code: 201)).contains("听写识别中选择「大模型」"))
        precondition(!DictationSession.recognitionError(NSError(domain: "test", code: 201)).contains("键盘中开启听写"))

        var partial = ""
        precondition(DictationSession.deviceRecognitionEvent(text: "明天开会", isFinal: false, error: nil, stopped: false, lastPartial: &partial) == .transcript(confirmed: "", partial: "明天开会"))
        precondition(partial == "明天开会")
        precondition(DictationSession.deviceRecognitionEvent(text: "", isFinal: true, error: nil, stopped: true, lastPartial: &partial) == .final("明天开会"),
                     "松手后空 final 应回退到最近一次有效 partial")
        precondition(DictationSession.deviceRecognitionEvent(text: "", isFinal: false, error: NSError(domain: "kAFAssistantErrorDomain", code: 1110), stopped: true, lastPartial: &partial) == .final("明天开会"),
                     "松手后识别收尾报错但已有 partial 时应上屏")
        precondition(DictationSession.deviceTimeoutEvent(lastPartial: partial) == .final("明天开会"),
                     "松手后等待 final 超时但已有 partial 时应上屏")
        if case .failure = DictationSession.deviceRecognitionEvent(text: "", isFinal: false, error: NSError(domain: "test", code: 1), stopped: false, lastPartial: &partial) {} else {
            fatalError("未松手时的识别报错仍应失败")
        }
        var emptyPartial = ""
        if case .failure = DictationSession.deviceRecognitionEvent(text: "", isFinal: true, error: nil, stopped: true, lastPartial: &emptyPartial) {} else {
            fatalError("无任何识别文字时的空 final 应失败")
        }
        if case .failure = DictationSession.deviceTimeoutEvent(lastPartial: "") {} else {
            fatalError("无任何识别文字时的超时应失败")
        }

        let wavURL = temp.appendingPathComponent("test.wav")
        do {
            let file = try AVAudioFile(forWriting: wavURL, settings: MicrophoneWAV.format)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 160)!
            buffer.frameLength = 160
            for i in 0..<160 { buffer.floatChannelData![0][i] = 0 }
            try file.write(from: buffer)
        }
        let bytes = try MicrophoneWAV.read(wavURL)
        try CloudASR.validateWAV(bytes)
        let oversized = temp.appendingPathComponent("too-large.wav")
        FileManager.default.createFile(atPath: oversized.path, contents: Data())
        let large = try FileHandle(forWritingTo: oversized)
        try large.truncate(atOffset: UInt64(MicrophoneWAV.byteLimit + 1))
        try large.close()
        precondition((try? MicrophoneWAV.read(oversized)) == nil)

        var config = try settings.configuration()
        config.dictationProvider = .cloud
        config.provider = .deepSeek
        config.deepSeekDictationEnabled = true
        try settings.save(config, replacing: settings.configuration(), keys: [.deepSeek: "test-key"])
        var microphone: ((Bool) -> Void)?
        var recordingEvents: ((DictationEvent) -> Void)?
        var localAuth: [(Bool) -> Void] = []
        var localResults: [(Result<String, Error>) -> Void] = []
        var localCancels = 0
        let mock = MockTranscriber()
        let recording = RecordedWAV(wavURL)
        let online = DictationSession(settings: settings, requestMicrophone: { microphone = $0 },
                                      requestRecognition: { localAuth.append($0) },
                                      makeRecording: { report in recordingEvents = report; return recording },
                                      recognizeFile: { url, reply in
                                          let localBytes = try Data(contentsOf: url)
                                          precondition(url == wavURL && localBytes == bytes, "应在本机识别原录音")
                                          localResults.append(reply)
                                          return { localCancels += 1 }
                                      },
                                      useModern: { false },
                                      transcribe: mock.transcribe)
        online.localOnly = { true }
        online.start(receive)
        microphone?(true)
        flushCallbacks()
        precondition(localAuth.count == 1 && recordingEvents == nil && mock.uploads.isEmpty,
                     "临时隐私模式必须绕过云录音与上传，直接申请本机语音识别")
        localAuth.removeFirst()(false)
        flushCallbacks()
        precondition(recordingEvents == nil && mock.uploads.isEmpty)
        online.localOnly = { false }
        events = []
        online.start(receive)
        microphone?(false)
        flushCallbacks()
        guard case .failure(let reason)? = events.last, reason.contains("麦克风") else { fatalError("云端听写未报告权限拒绝") }
        func record() {
            let start = events.count
            online.start(receive)
            microphone?(true)
            flushCallbacks()
            precondition(events.dropFirst(start).first == .recording)
        }
        recording.power = -20
        let before = events.count
        let started = ProcessInfo.processInfo.systemUptime
        record()
        flushCallbacks()
        guard case .level(let level)? = events.last, level > 0 && level <= 1 else { fatalError("云端录音未传递音量") }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        precondition(events.count - before - 1 <= Int(elapsed * 30) + 1, "音量回调超过 30 Hz")
        online.cancel()
        let cancelledCount = events.count
        flushCallbacks()
        precondition(mock.uploads.isEmpty && events.count == cancelledCount, "取消后应立即停止音量回调")
        recording.power = -160
        record()
        recordingEvents?(.recordingEnded)
        flushCallbacks()
        precondition(events.last == .recordingEnded && mock.uploads.isEmpty, "录音到时应停止计量并保留松手提交的行为")
        online.cancel()
        record()
        recordingEvents?(.failure("录音中断"))
        flushCallbacks()
        online.stop()
        precondition(mock.uploads.isEmpty && events.last == .failure("录音中断"))

        record()
        online.stop(); online.stop()
        let stoppedCount = events.count
        flushCallbacks()
        precondition(events.count == stoppedCount, "等待转写时不得继续发送音量")
        precondition(mock.uploads == [bytes], "只在松手时提交一次")
        online.cancel()
        record()
        let restart = events.count
        mock.replies[0].resume(returning: "迟到")
        flushCallbacks()
        precondition(events.dropFirst(restart).allSatisfy { $0 == .level(0) }, "被取消的旧录音不得发回文字或音量")
        online.stop()
        flushCallbacks()
        mock.replies[1].resume(returning: "云端听写")
        flushCallbacks()
        precondition(events.last == .final("云端听写"))

        precondition(localAuth.isEmpty && mock.routes == [.deepSeek, .deepSeek])

        record()
        let deepSeek = try settings.configuration()
        var router = deepSeek
        router.provider = .compatible
        router.compatible.baseURL = "https://openrouter.ai/api/v1"
        router.openRouterDictationModel = "example/speech-model"
        try settings.save(router, replacing: deepSeek, keys: [.compatible: "router-key"])
        online.stop()
        flushCallbacks()
        guard case .failure? = events.last, mock.uploads.count == 2 else { fatalError("更换云服务后不得上传原录音") }

        func releaseToRouter() {
            record()
            online.stop()
            flushCallbacks()
            precondition(mock.routes.last == .openRouter("example/speech-model"))
        }
        releaseToRouter()
        mock.replies.last!.resume(returning: "路由正确")
        flushCallbacks()
        precondition(events.last == .final("路由正确") && localAuth.isEmpty)

        func cloudFailure() {
            mock.replies.last!.resume(throwing: AIError("网络未连接"))
            flushCallbacks()
            precondition(events.last == .localFallback)
        }
        releaseToRouter(); cloudFailure()
        localAuth.last!(true)
        flushCallbacks()
        localResults.last?(.success("本机保底文字"))
        flushCallbacks()
        precondition(localResults.count == 1 && events.last == .final("本机保底文字"))

        releaseToRouter(); cloudFailure()
        localAuth.last!(false)
        flushCallbacks()
        guard case .failure(let reason)? = events.last, reason.contains("网络未连接"), reason.contains("语音识别中授权") else {
            fatalError("云端失败且本机权限不足，应保留两种失败原因")
        }

        releaseToRouter(); cloudFailure()
        online.cancel()
        localAuth.last!(true)
        flushCallbacks()
        precondition(localResults.count == 1, "取消后迟到的授权不得开始本机识别")

        releaseToRouter(); cloudFailure()
        localAuth.last!(true)
        flushCallbacks()
        let previousCancels = localCancels
        online.cancel()
        localResults.last?(.success("已取消"))
        flushCallbacks()
        precondition(localCancels == previousCancels + 1 && events.last != .final("已取消"))

        releaseToRouter()
        let permissionCount = localAuth.count
        let beforeEdit = try settings.configuration()
        var modelEdit = beforeEdit
        modelEdit.openRouterDictationModel = "example/other-model"
        try settings.save(modelEdit, replacing: beforeEdit, keys: [:])
        mock.replies.last!.resume(throwing: AIError("过期的请求"))
        flushCallbacks()
        guard case .failure(let changed)? = events.last, changed.contains("设置已更改"), localAuth.count == permissionCount else {
            fatalError("等待回复时更换模型后，不得接受上一请求或发起本机重试")
        }
        checkLevel()
        checkText()
        print("听写检查通过：实时音量、分段预览、去除多余语气词、本机权限、系统听写关闭提示、三种识别路由、WAV 校验、同段录音本机保底、取消和路由切换。")
    }
}
