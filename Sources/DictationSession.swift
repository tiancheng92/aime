import AVFoundation
import Speech

enum DictationEvent: Equatable {
    case recording
    case partial(String)
    case localFallback
    case final(String)
    case failure(String)
}

/// Start, stop, cancel and all event delivery run on the main thread.
@MainActor
protocol Dictating: AnyObject {
    func start(_ receive: @escaping (DictationEvent) -> Void)
    func stop()
    func cancel()
}

@MainActor
protocol DictationAudioRecording: AnyObject {
    var url: URL { get }
    func wav() throws -> Data
}

@MainActor
final class MicrophoneWAV: NSObject, DictationAudioRecording, AVAudioRecorderDelegate {
    static let format: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
    ]
    static let seconds = 120
    static let byteLimit = 8 * 1024 * 1024
    private let directory: URL
    private let recorder: AVAudioRecorder
    var url: URL { recorder.url }
    private let report: @Sendable (DictationEvent) -> Void

    init(report: @escaping @Sendable (DictationEvent) -> Void) throws {
        self.report = report
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("aime-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            recorder = try AVAudioRecorder(url: directory.appendingPathComponent("audio.wav"), settings: Self.format)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        super.init()
        recorder.delegate = self
        guard recorder.record(forDuration: Double(Self.seconds)) else { throw AIError("麦克风启动失败，请检查声音输入设备。") }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let report = self.report
        report(flag ? .partial("录音已结束") : .failure("录音中断，请检查声音输入设备。"))
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let report = self.report
        report(.failure("录音编码失败，请重新开始听写。"))
    }

    func wav() throws -> Data {
        recorder.delegate = nil
        recorder.stop()
        return try Self.read(recorder.url)
    }

    static func read(_ url: URL) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= byteLimit else { throw AIError("听写录音为空或超过 8 MiB。") }
        return try Data(contentsOf: url)
    }

    deinit {
        recorder.delegate = nil
        recorder.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class DictationSession: Dictating {
    typealias PermissionRequest = (@escaping @Sendable (Bool) -> Void) -> Void

    private let settings: AISettings
    private let makeRecording: (@escaping @Sendable (DictationEvent) -> Void) throws -> DictationAudioRecording
    typealias FileRecognition = @MainActor (URL, @escaping @Sendable (Result<String, Error>) -> Void) throws -> () -> Void
    private let transcribe: @Sendable (Data, DictationRoute, AISettings) async throws -> String
    private let recognizeFile: FileRecognition
    private var cancelFileRecognition: (() -> Void)?
    private var capturedConfig: AIConfiguration?
    private var configObserver: NSObjectProtocol?
    private var audio: DictationAudioRecording?
    private var transcription: Task<Void, Never>?
    private let requestMicrophone: PermissionRequest
    private let requestRecognition: PermissionRequest
    private var id: UUID?
    private var receive: ((DictationEvent) -> Void)?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var engine: AVAudioEngine?
    private var deviceChange: NSObjectProtocol?
    private var timeout: DispatchWorkItem?
    private var lastPartial = ""
    /// `ModernTranscription.Live` on macOS 26+, kept untyped for the older deployment target.
    private var live: ModernTranscription.Live?
    private let useModern: @MainActor () -> Bool
    /// Personal phrases offered to the recognizer as likely words.
    var vocabulary: @MainActor () -> [String] = { [] }

    init(settings: AISettings = .shared, requestMicrophone: @escaping PermissionRequest = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) },
         requestRecognition: @escaping PermissionRequest = { reply in
             SFSpeechRecognizer.requestAuthorization { reply($0 == .authorized) }
         },
         makeRecording: @escaping (@escaping @Sendable (DictationEvent) -> Void) throws -> DictationAudioRecording = { try MicrophoneWAV(report: $0) },
         recognizeFile: @escaping FileRecognition = DictationSession.recognizeFileOnDevice,
         useModern: @escaping @MainActor () -> Bool = DictationSession.modernRecognitionReady,
         transcribe: @escaping @Sendable (Data, DictationRoute, AISettings) async throws -> String = { try await CloudASR.transcribe(wav: $0, route: $1, settings: $2) }) {
        self.settings = settings
        self.makeRecording = makeRecording
        self.transcribe = transcribe
        self.recognizeFile = recognizeFile
        self.requestMicrophone = requestMicrophone
        self.requestRecognition = requestRecognition
        self.useModern = useModern
    }

    /// SpeechAnalyzer is used once the Mandarin model is installed; checking also starts its download.
    static func modernRecognitionReady() -> Bool {
        ModernTranscription.refresh()
        return ModernTranscription.isReady
    }

    func start(_ receive: @escaping (DictationEvent) -> Void) {
        cancel()
        let id = UUID()
        self.id = id
        self.receive = receive
        let config = try? settings.configuration()
        let route = config?.dictationRoute ?? .apple
        if route != .apple {
            capturedConfig = config
            configObserver = NotificationCenter.default.addObserver(forName: .aiConfigurationChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.id == id else { return }
                    _ = self.configIsCurrent()
                }
            }
        }
        requestMicrophone { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self, self.id == id else { return }
                guard allowed else {
                    self.finish(.failure("请在系统设置 → 隐私与安全性 → 麦克风中允许 AIME 录音。"))
                    return
                }
                if route != .apple {
                    guard self.configIsCurrent() else { return }
                    self.recordWAV(id: id)
                    return
                }
                self.requestRecognition { [weak self] allowed in
                    DispatchQueue.main.async {
                        guard let self, self.id == id else { return }
                        if allowed {
                            if self.useModern() { self.recordModern(id: id) } else { self.record(id: id) }
                        } else {
                            self.finish(.failure("请在系统设置 → 隐私与安全性 → 语音识别中允许 AIME 听写。"))
                        }
                    }
                }
            }
        }
    }

    private func recordWAV(id: UUID) {
        do {
            audio = try makeRecording { [weak self] event in
                DispatchQueue.main.async {
                    guard let self, self.id == id, self.audio != nil, self.transcription == nil else { return }
                    if case .failure = event { self.finish(event) }
                    else { self.receive?(event) }
                }
            }
            receive?(.recording)
        } catch { finish(.failure(error.localizedDescription)) }
    }

    private func configIsCurrent() -> Bool {
        guard let capturedConfig, (try? settings.configuration()) == capturedConfig else {
            finish(.failure("听写设置已更改，本次录音已取消。"))
            return false
        }
        return true
    }

    private func recognize(_ audio: DictationAudioRecording, id: UUID) {
        guard configIsCurrent(), let route = capturedConfig?.dictationRoute else { return }
        do {
            let wav = try audio.wav()
            schedule(after: 60, id: id) { session in
                session.transcription?.cancel()
                session.fallback(id: id, reason: "等待在线听写结果超时")
            }
            transcription = Task { @MainActor [weak self, transcribe, settings] in
                guard self?.id == id, !Task.isCancelled, self?.configIsCurrent() == true else { return }
                do {
                    let text = try await transcribe(wav, route, settings).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard self?.id == id, !Task.isCancelled, self?.configIsCurrent() == true else { return }
                    guard !text.isEmpty else { throw AIError("未返回识别文字") }
                    self?.finish(.final(text))
                } catch {
                    guard self?.id == id, !Task.isCancelled, self?.configIsCurrent() == true else { return }
                    if error is CancellationError { self?.finish(.failure("在线听写已取消。")); return }
                    self?.fallback(id: id, reason: error.localizedDescription)
                }
            }
        } catch { finish(.failure(error.localizedDescription)) }
    }

    private func fallback(id: UUID, reason: String) {
        guard configIsCurrent(), let url = audio?.url else { return }
        let failure: @Sendable (String) -> DictationEvent = { local in
            .failure("云端听写失败（" + reason + "），本机听写也未完成（" + local + "）。")
        }
        schedule(after: 60, id: id) { $0.finish(failure("等待本机识别超时")) }
        receive?(.localFallback)
        guard self.id == id else { return }
        requestRecognition { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self, self.id == id, self.configIsCurrent() else { return }
                guard allowed else {
                    self.finish(failure("请在系统设置 → 隐私与安全性 → 语音识别中授权"))
                    return
                }
                do {
                    self.cancelFileRecognition = try self.recognizeFile(url) { [weak self] result in
                        DispatchQueue.main.async {
                            guard let self, self.id == id, self.configIsCurrent() else { return }
                            switch result {
                            case .success(let text): self.finish(.final(text))
                            case .failure(let error): self.finish(failure(error.localizedDescription))
                            }
                        }
                    }
                } catch { self.finish(failure(error.localizedDescription)) }
            }
        }
    }

    private static func deviceRecognizer() throws -> SFSpeechRecognizer {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw AIError("本机的普通话设备端识别暂不可用。请检查系统听写中的普通话语言资源。")
        }
        return recognizer
    }

    static func recognizeFileOnDevice(_ url: URL, completion: @escaping @Sendable (Result<String, Error>) -> Void) throws -> () -> Void {
        if ModernTranscription.isReady {
            return ModernTranscription.recognizeFile(url, completion: completion)
        }
        let recognizer = try deviceRecognizer()
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.taskHint = .dictation
        let task = recognizer.recognitionTask(with: request) { result, error in
            if result?.isFinal == true, let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                completion(.success(text))
            } else if let error { completion(.failure(AIError(recognitionError(error)))) }
            else if result?.isFinal == true { completion(.failure(AIError("没有识别到语音"))) }
        }
        return { withExtendedLifetime(recognizer) { task.cancel() } }
    }

    private func record(id: UUID) {
        let recognizer: SFSpeechRecognizer
        do { recognizer = try Self.deviceRecognizer() }
        catch { finish(.failure(error.localizedDescription)); return }
        self.recognizer = recognizer
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            finish(.failure("找不到可用的麦克风。请检查声音输入设备。"))
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = vocabulary()
        self.request = request
        // The read-only tap buffer is Sendable; the request reads its own copy on the audio thread.
        nonisolated(unsafe) let feed = request
        do {
            try input.installAudioTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                feed.append(AVAudioPCMBuffer(copying: buffer))
            }
        } catch {
            finish(.failure("麦克风启动失败：\(error.localizedDescription)"))
            return
        }
        self.engine = engine
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.id == id else { return }
                let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard let event = Self.deviceRecognitionEvent(text: text, isFinal: result?.isFinal == true,
                                                              error: error, stopped: self.engine == nil,
                                                              lastPartial: &self.lastPartial) else { return }
                if case .partial = event { self.receive?(event) }
                else { self.finish(event) }
            }
        }
        do {
            try engine.start()
        } catch {
            finish(.failure("麦克风启动失败：\(error.localizedDescription)"))
            return
        }
        deviceChange = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                              object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.id == id, self.engine != nil else { return }
                self.finish(.failure("声音输入设备已切换，请重新开始听写。"))
            }
        }
        // End the buffer before the recognizer's roughly one-minute task limit.
        schedule(after: 55, id: id) { $0.stop() }
        receive?(.recording)
    }

    private func recordModern(id: UUID) {
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            finish(.failure("找不到可用的麦克风。请检查声音输入设备。"))
            return
        }
        let live = ModernTranscription.Live()
        self.live = live
        self.engine = engine
        let vocabulary = vocabulary()
        Task { @MainActor [weak self] in
            do {
                try await live.start(on: engine, vocabulary: vocabulary, onText: { [weak self] text in
                    guard let self, self.id == id, self.live === live else { return }
                    self.lastPartial = text
                    self.receive?(.partial(text))
                }, onEnd: { [weak self] result in
                    guard let self, self.id == id, self.live === live else { return }
                    switch result {
                    case .success(let text) where !text.isEmpty: self.finish(.final(text))
                    case .success: self.finish(Self.deviceTimeoutEvent(lastPartial: self.lastPartial))
                    case .failure(let error):
                        NSLog("AIME modern dictation failed: %@", String(describing: error))
                        if self.engine == nil, !self.lastPartial.isEmpty { self.finish(.final(self.lastPartial)) }
                        else { self.finish(.failure("普通话听写失败：\(error.localizedDescription)")) }
                    }
                })
                guard let self, self.id == id, self.live === live else { return }
                try engine.start()
            } catch {
                guard let self, self.id == id, self.live === live else { return }
                // Fall back to the legacy recognizer for this session.
                live.cancel()
                engine.inputNode.removeTap(onBus: 0)
                self.live = nil
                self.engine = nil
                self.record(id: id)
                return
            }
            guard let self, self.id == id, self.live === live else { return }
            self.deviceChange = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                       object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.id == id, self.engine != nil else { return }
                    self.finish(.failure("声音输入设备已切换，请重新开始听写。"))
                }
            }
            // Stay within the two-minute recording limit shared with cloud dictation.
            self.schedule(after: 115, id: id) { $0.stop() }
            self.receive?(.recording)
        }
    }

    static func deviceRecognitionEvent(text: String, isFinal: Bool, error: Error?,
                                       stopped: Bool, lastPartial: inout String) -> DictationEvent? {
        if isFinal, !text.isEmpty { return .final(text) }
        if let error {
            if stopped, !lastPartial.isEmpty { return .final(lastPartial) }
            return .failure(recognitionError(error))
        }
        if isFinal {
            if !lastPartial.isEmpty { return .final(lastPartial) }
            return .failure("没有识别到语音。请重新开始听写。")
        }
        if !text.isEmpty {
            lastPartial = text
            return .partial(text)
        }
        return nil
    }

    static func deviceTimeoutEvent(lastPartial: String) -> DictationEvent {
        lastPartial.isEmpty ? .failure("等待听写结果超时，请重新开始。") : .final(lastPartial)
    }

    static func recognitionError(_ error: Error) -> String {
        let failure = error as NSError
        if failure.domain == "kLSRErrorDomain", failure.code == 201 {
            return "请在系统设置 → 键盘中开启听写，或在 AIME 设置 → AI 服务 → 听写识别中选择「大模型」。"
        }
        return "普通话听写失败：\(error.localizedDescription)"
    }

    func stop() {
        guard let id, transcription == nil else { return }
        if let audio {
            recognize(audio, id: id)
            return
        }
        guard task != nil || live != nil else {
            finish(.failure("听写尚未开始。"))
            return
        }
        guard engine != nil else { return }
        releaseMicrophone()
        schedule(after: 10, id: id) { $0.finish(Self.deviceTimeoutEvent(lastPartial: $0.lastPartial)) }
    }

    func cancel() {
        id = nil
        receive = nil
        lastPartial = ""
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        capturedConfig = nil
        cancelFileRecognition?()
        cancelFileRecognition = nil
        audio = nil
        transcription?.cancel()
        transcription = nil
        timeout?.cancel()
        timeout = nil
        releaseMicrophone()
        task?.cancel()
        task = nil
        recognizer = nil
        live?.cancel()
        live = nil
    }

    private func releaseMicrophone() {
        if let deviceChange { NotificationCenter.default.removeObserver(deviceChange) }
        deviceChange = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        request?.endAudio()
        request = nil
        live?.finish()
    }

    private func finish(_ event: DictationEvent) {
        let handler = receive
        cancel()
        handler?(event)
    }

    private func schedule(after seconds: TimeInterval, id: UUID, action: @escaping (DictationSession) -> Void) {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.id == id else { return }
            action(self)
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    isolated deinit { cancel() }
}
