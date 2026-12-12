import AVFoundation
import Speech

/// On-device recognition with SpeechAnalyzer and SpeechTranscriber, which handles Chinese mixed with English
/// terms much better than SFSpeechRecognizer. It is used only when the Mandarin model is already installed;
/// otherwise the caller uses the legacy recognizer and the model downloads for next time.
@MainActor
enum ModernTranscription {
    static let locale = Locale(identifier: "zh-CN")
    private(set) static var isReady = false
    private static var checking = false
    private static var installing = false

    /// Refreshes `isReady`; with `install`, also downloads the Mandarin model in the background when it is missing.
    static func refresh(install: Bool = true) {
        guard !checking else { return }
        checking = true
        Task { @MainActor in
            defer { checking = false }
            let installed = await SpeechTranscriber.installedLocales
            isReady = installed.contains { matches($0) }
            guard install, !isReady, !installing,
                  await SpeechTranscriber.supportedLocales.contains(where: { matches($0) }) else { return }
            installing = true
            defer { installing = false }
            let module = SpeechTranscriber(locale: locale, preset: .transcription)
            if let request = try? await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try? await request.downloadAndInstall()
            }
            isReady = await SpeechTranscriber.installedLocales.contains { matches($0) }
        }
    }

    private static func matches(_ candidate: Locale) -> Bool {
        candidate.language.languageCode?.identifier == "zh" && candidate.region?.identifier == "CN"
    }

    /// Live dictation needs `fastResults` as well: with `volatileResults` alone the Mandarin model holds back
    /// every partial result until the input ends, so nothing would show while the user is speaking.
    private static func transcriber(live: Bool) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [],
                          reportingOptions: live ? [.volatileResults, .fastResults] : [], attributeOptions: [])
    }

    private static func context(_ vocabulary: [String]) -> AnalysisContext {
        let context = AnalysisContext()
        if !vocabulary.isEmpty { context.contextualStrings[.general] = vocabulary }
        return context
    }

    /// Transcribes a recorded file (the local fallback when cloud recognition fails).
    static func recognizeFile(_ url: URL, vocabulary: [String] = [],
                              completion: @escaping @Sendable (Result<String, Error>) -> Void) -> () -> Void {
        let task = Task {
            do {
                let module = transcriber(live: false)
                let file = try AVAudioFile(forReading: url)
                let analyzer = try await SpeechAnalyzer(inputAudioFile: file, modules: [module],
                                                        analysisContext: context(vocabulary), finishAfterFile: true)
                var text = ""
                for try await result in module.results { text += String(result.text.characters) }
                withExtendedLifetime(analyzer) {}
                try Task.checkCancellation()
                let cleaned = DictationText.tidy(text)
                completion(cleaned.isEmpty ? .failure(AIError("没有识别到语音")) : .success(cleaned))
            } catch is CancellationError {
            } catch {
                completion(.failure(error))
            }
        }
        return { task.cancel() }
    }

    /// Streams microphone audio into the analyzer. `onText` separates confirmed and provisional text.
    /// `onEnd` receives the final transcript once the input ends.
    @MainActor
    final class Live {
        private var input: AsyncStream<AnalyzerInput>.Continuation?
        private var analyzer: SpeechAnalyzer?
        private var work: Task<Void, Never>?
        private var finalized = ""
        private var volatile = ""
        private var ended = false
        var hasStarted: Bool { analyzer != nil }

        /// Converts tap buffers on the audio thread; the converter is used only there.
        private final class Converter: @unchecked Sendable {
            let converter: AVAudioConverter?
            let output: AVAudioFormat
            let input: AsyncStream<AnalyzerInput>.Continuation
            init(from: AVAudioFormat, to: AVAudioFormat, input: AsyncStream<AnalyzerInput>.Continuation) {
                converter = from == to ? nil : AVAudioConverter(from: from, to: to)
                output = to
                self.input = input
            }
            /// Nonisolated so the tap block is not inferred to be main-actor isolated: it runs on the audio
            /// thread, and an isolation check there crashes the input method.
            nonisolated func install(on node: AVAudioInputNode, format: AVAudioFormat, meter: DictationLevelMeter) throws {
                try node.installAudioTap(onBus: 0, bufferSize: 4096, format: format) { [self] buffer, _ in
                    let pcm = AVAudioPCMBuffer(copying: buffer)
                    meter.measure(pcm)
                    push(pcm)
                }
            }
            nonisolated func push(_ buffer: AVAudioPCMBuffer) {
                guard let converter else { input.yield(AnalyzerInput(buffer: buffer)); return }
                let ratio = output.sampleRate / buffer.format.sampleRate
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
                guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
                nonisolated(unsafe) var consumed = false
                var error: NSError?
                converter.convert(to: converted, error: &error) { _, status in
                    if consumed { status.pointee = .noDataNow; return nil }
                    consumed = true
                    status.pointee = .haveData
                    return buffer
                }
                if error == nil, converted.frameLength > 0 { input.yield(AnalyzerInput(buffer: converted)) }
            }
        }

        /// Installs the microphone tap and starts analysis. Throws when no analyzer format is available.
        func start(on engine: AVAudioEngine, vocabulary: [String], meter: DictationLevelMeter,
                   onText: @escaping @MainActor (String, String) -> Void,
                   onEnd: @escaping @MainActor (Result<String, Error>) -> Void) async throws {
            let module = ModernTranscription.transcriber(live: true)
            let node = engine.inputNode
            let natural = node.outputFormat(forBus: 0)
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: natural) else {
                throw AIError("本机语音识别不支持当前麦克风格式。")
            }
            // The user may have released the shortcut while awaiting the audio format.
            guard !ended else { throw CancellationError() }
            let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
            self.input = input
            let converter = Converter(from: natural, to: format, input: input)
            try converter.install(on: node, format: natural, meter: meter)
            let analyzer = SpeechAnalyzer(modules: [module])
            self.analyzer = analyzer
            work = Task { @MainActor [weak self] in
                do {
                    try await analyzer.setContext(ModernTranscription.context(vocabulary))
                    try await analyzer.start(inputSequence: stream)
                    for try await result in module.results {
                        guard let self else { return }
                        let text = String(result.text.characters)
                        if result.isFinal { self.finalized += text; self.volatile = "" } else { self.volatile = text }
                        let current = Self.preview(finalized: self.finalized, volatile: self.volatile)
                        if !current.confirmed.isEmpty || !current.partial.isEmpty { onText(current.confirmed, current.partial) }
                    }
                    guard let self, !self.ended else { return }
                    self.ended = true
                    onEnd(.success(DictationText.tidy(self.finalized + self.volatile)))
                } catch {
                    guard let self, !self.ended, !Task.isCancelled else { return }
                    self.ended = true
                    onEnd(.failure(error))
                }
            }
        }

        /// Tidy across the boundary so a space between English words survives.
        static func preview(finalized: String, volatile: String) -> (confirmed: String, partial: String) {
            let confirmed = DictationText.tidy(finalized)
            let full = DictationText.tidy(finalized + volatile)
            guard full.hasPrefix(confirmed) else { return ("", full) }
            return (confirmed, String(full.dropFirst(confirmed.count)))
        }

        /// Ends the audio input; the final transcript arrives through `onEnd`.
        func finish() {
            input?.finish()
            input = nil
            guard let analyzer else { return }
            Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
        }

        func cancel() {
            ended = true
            input?.finish()
            input = nil
            work?.cancel()
            work = nil
            if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
            analyzer = nil
        }
    }
}
