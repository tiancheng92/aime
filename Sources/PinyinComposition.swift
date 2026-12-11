import AppKit
import Carbon
import OSLog

@MainActor
final class PinyinComposition {
    private let contextLog = Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "ai-context")
    private var spelling = ""
    private var segments: [(text: String, raw: String)] = []
    private var converted: String { segments.map(\.text).joined() }
    private var rawInput: String { segments.map(\.raw).joined() + spelling }
    private var caret = 0
    private var selectingPrefix = false
    /// The selected text a reconversion replaced. Cancelling the composition puts it back.
    private var reconverting: String?
    /// Longest selection a reconversion accepts, in characters.
    static let reconvertLimit = 32
    /// Runs when the reconvert key finds nothing selected. The input method switches input sources.
    var switchInputSource: () -> Void = {}
    private var candidateInput: String {
        guard selectingPrefix else { return spelling }
        var prefix = spelling.prefix(caret)
        while prefix.last == "'" { prefix = prefix.dropLast() }
        return String(prefix)
    }
    private var words: [String] = []
    private var loadedAllCandidates = false
    private static let initialCandidateLimit = 18
    private static let fullCandidateLimit = 90
    private var page = 0
    private var selectedSlot = 0
    private var expanded = false
    /// In shuangpin `v` is an initial (小鹤 zh), so the full-pinyin V calculator mode is off.
    private var inVMode: Bool { segments.isEmpty && !engine.scheme.isShuangpin && InputExpansions.isVModeInput(spelling) }
    private var pageWords: ArraySlice<String> {
        expanded ? words[...] : words.dropFirst(page).prefix(engine.candidateSettings.pageSize)
    }
    private var columns: Int { panel?.columnCount ?? engine.candidateSettings.pageSize }
    private var pageObserver: NSObjectProtocol?
    private var candidateTarget: CompositionTarget?
    private let engine: PinyinEngine
    private let settings: ShortcutSettings
    private let aiSettings: AISettings
    private let service: AIService
    private let voice: Dictating
    private var panel: CandidateWindow?
    var inputMode = AppInputMode.chinese
    lazy var trialInputModes = AppInputModeSession(store: engine.lexicon)
    private var english: Bool { inputMode == .english }

    private var aiRound = false
    private var aiRoundManual = false
    private var requestingSuggestion = false
    private var version = 0
    private var work: Task<Void, Never>?
    private var detail: String?
    private var suggestion: String?
    private var predicting = false
    private var predictionField: AXUIElement?
    private var predictionCaret: NSRect?
    private var clearNavigationMark: (() -> Void)?
    /// The client still showing the invisible navigation preedit after its queued cleanup declined to run.
    private var pendingNavigationMark: CompositionTarget?
    /// The last text this composition inserted and where it ended, to learn which word the user writes next.
    private var lastCommit: (text: String, end: Int, target: CompositionTarget)?
    private var anchor: InputAnchor?
    private var initialContext: (target: CompositionTarget, anchor: InputAnchor)?
    /// The client's window level, asked once per composition instead of on every keystroke.
    private var clientLevel: (target: CompositionTarget, level: Int)?
    private let gestureRecognizer = ShortcutGestureRecognizer()
    private let actionMenu: EditorActionMenu
    private let statistics: UsageStatistics?
    private let englishCounter = EnglishInputCounter()
    private var compositionOrigin: Int?
    private enum DictationState {
        case listening, waitingForResult, finalBeforeRelease(String)
    }
    private var dictation: DictationState?
    private var recording: Bool { dictation != nil }
    private var dictationPID: pid_t?
    private var dictationField: AXUIElement?
    /// Latest recognized text of the active dictation.
    private var dictationText = ""
    private var dictationTarget: CompositionTarget?
    /// A dictation whose input position went away: its result goes to the clipboard instead of the document.
    private var orphanTicket: Int?
    private var orphanText = ""
    private var noticePanel: CandidateWindow?
    private var noticeTicket = 0
    private var observer: NSObjectProtocol?
    private var watch: Timer?
    private var activeTarget: CompositionTarget?

    init(engine: PinyinEngine = PinyinEngine(), settings: ShortcutSettings = .shared,
         aiSettings: AISettings = .shared, service: AIService = .shared,
         voice: Dictating? = nil, actionPasteboard: NSPasteboard = .general) {
        self.engine = engine
        self.settings = settings
        self.aiSettings = aiSettings
        self.service = service
        if let voice {
            self.voice = voice
        } else {
            let session = DictationSession(settings: aiSettings)
            session.vocabulary = { [engine] in DictationTerms.vocabulary(engine: engine) }
            self.voice = session
        }
        actionMenu = EditorActionMenu(settings: settings, service: service, engine: engine, pasteboard: actionPasteboard,
                                      actions: AIActionStore(databaseURL: aiSettings.databaseURL))
        englishCounter.didInsert = { [weak actionMenu] text, range, client in
            actionMenu?.noteInsertion(text, at: range.location, in: client)
        }
        statistics = engine.settingsDatabaseURL.map { UsageStatistics(databaseURL: $0) }
        if let path = engine.settingsDatabaseURL?.path {
            pageObserver = DistributedNotificationCenter.default().addObserver(
                forName: .pinyinCandidateSettingsChanged, object: path, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.predicting, self.engine.currentSettings != self.engine.candidateSettings {
                        self.clearAssistance()
                        return
                    }
                    guard let target = self.candidateTarget else { return }
                    _ = self.refreshCandidatesIfChanged(target)
                }
            }
        }
        observer = NotificationCenter.default.addObserver(forName: .aiConfigurationChanged,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.actionMenu.close()
                guard self.aiRound || self.work != nil && !self.spelling.isEmpty else { return }
                self.clearAssistance(keepingCandidatesIn: self.activeTarget)
            }
        }
    }

    isolated deinit {
        if let pageObserver { DistributedNotificationCenter.default().removeObserver(pageObserver) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        work?.cancel()
        watch?.invalidate()
        voice.cancel()
    }

    private var phase: InputPhase {
        if recording { return .recording }
        if english { return .english }
        if aiRound { return .suggesting }
        return spelling.isEmpty ? .idle : .composing
    }

    func applyInputMode(_ mode: AppInputMode, client target: CompositionTarget, whenIdle: Bool = false) {
        guard mode != inputMode else { return }
        // A browser focus update may arrive after the editor has already begun composing.
        if whenIdle && (!spelling.isEmpty || recording || actionMenu.isVisible) { return }
        end(client: target, commit: false)
        inputMode = mode
    }

    func handle(_ event: NSEvent, client target: CompositionTarget) -> Bool {
        let chord = ShortcutKey.chord(code: Int(event.keyCode), modifiers: event.modifierFlags)
        // Carbon delivers both edges to the system IME, including in Command-consuming editors.
        if case .trial = target {
            if event.type == .keyUp { return gestureRecognizer.releaseKey(code: event.keyCode) }
            if event.type == .keyDown, !event.isARepeat, gestureKey(chord, pressed: true, target: target) { return true }
        }
        guard event.type == .keyDown else { return false }
        if recording, event.keyCode == kVK_Escape {
            // Esc is the explicit way to discard a dictation.
            reset()
            gestureRecognizer.cancel()
            return true
        }
        cancelGestures()
        englishCounter.finish()
        if let activeTarget, !target.allowsAssistance || !activeTarget.isSameClient(as: target) {
            reset()
        }
        // A second key can arrive before the queued IMK cleanup runs.
        clearNavigationMark?()
        flushNavigationMark(in: target)
        let text = event.characters ?? ""
        let noModifiers = event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty
        if predicting, handlePrediction(event, plain: noModifiers, in: target) { return true }
        if !english, !recording, !actionMenu.isVisible, segments.isEmpty, caret > 0, !engine.scheme.isShuangpin,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           InputExpansions.acceptsVModeCharacter(text, currentSpelling: spelling) {
            spelling.insert(contentsOf: text, at: spelling.index(spelling.startIndex, offsetBy: caret))
            caret += 1
            update(target)
            return true
        }
        let action = settings.action(for: event, phase: phase)
        if actionMenu.handle(event, target: target) { return true }
        if expanded, action == .cancel || (aiRound && noModifiers && event.keyCode == kVK_Escape) {
            collapseCandidates(target)
            return true
        }
        if let action, perform(action, target) { return true }
        if aiRound, event.keyCode == kVK_Escape, noModifiers {
            clearAssistance()
            show(target)
            return true
        }
        if english {
            if let statistics { englishCounter.expect(event, in: target, statistics: statistics) }
            return false
        }
        if !aiRound && detail != nil { detail = nil; show(target) }
        if !spelling.isEmpty {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let key = Int(event.keyCode)
            func moveCaret(left: Bool, byCharacter: Bool) {
                if left && caret == 0 && undoSegment(target) { return }
                let position = byCharacter
                    ? min(spelling.count, max(0, caret + (left ? -1 : 1)))
                    : engine.syllableCaret(in: spelling, from: caret, movingLeft: left)
                guard position != caret else { return }
                clearAssistance()
                caret = position
                selectingPrefix = !byCharacter && caret > 0 && caret < spelling.count
                reloadWords()
                mark(target)
            }
            if modifiers == .option, key == kVK_LeftArrow || key == kVK_RightArrow {
                moveCaret(left: key == kVK_LeftArrow, byCharacter: true)
                return true
            }
            if modifiers.isEmpty {
                switch key {
                case kVK_LeftArrow, kVK_RightArrow:
                    let left = key == kVK_LeftArrow
                    if expanded {
                        if !words.isEmpty { moveCandidate(by: left ? -1 : 1, in: target) }
                    } else if page > 0 || selectedSlot > 0 {
                        moveCandidate(by: left ? -1 : 1, in: target)
                    } else if !left && caret == spelling.count {
                        if !words.isEmpty { moveCandidate(by: 1, in: target) }
                    } else {
                        moveCaret(left: left, byCharacter: inVMode)
                    }
                    return true
                case kVK_UpArrow, kVK_DownArrow:
                    guard !words.isEmpty else { break }
                    moveVertically(by: key == kVK_DownArrow ? 1 : -1, in: target)
                    return true
                default: break
                }
            }
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            if aiRound { clearAssistance(); show(target) }
            return false
        }
        if isLetter(text) || (text == "'" && !spelling.isEmpty) || completesShuangpinPair(text) {
            if spelling.isEmpty, target.allowsAssistance {
                compositionOrigin = target.selection.location
                captureInitialContext(target)
            }
            spelling.insert(contentsOf: text, at: spelling.index(spelling.startIndex, offsetBy: caret))
            caret += 1
            update(target)
            return true
        }
        if !spelling.isEmpty {
            if noModifiers, !inVMode, (text == "[" || text == "]"), !words.isEmpty {
                if refreshCandidatesIfChanged(target) { return true }
                let index = page + selectedSlot
                if words.indices.contains(index), words[index].count >= 2,
                   !engine.isNonLearning(at: index),
                   words[index].unicodeScalars.contains(where: \.properties.isIdeographic) {
                    let word = words[index]
                    let chosen = String(text == "[" ? word.first! : word.last!)
                    if let rest = select(index, in: target) {
                        if rest.isEmpty {
                            finish(converted + chosen, target, learning: nil)
                        } else if spelling.hasSuffix(rest), spelling.count > rest.count {
                            let consumed = String(spelling.dropLast(rest.count))
                            segments.append((chosen, consumed))
                            spelling = rest
                            caret = rest.count
                            update(target)
                        } else {
                            update(target)
                        }
                        return true
                    }
                }
            }
            switch event.keyCode {
            case 51, 117:
                if event.keyCode == 51 && caret == 0 && undoSegment(target) { return true }
                let at = event.keyCode == 51 ? caret - 1 : caret
                if (0..<spelling.count).contains(at) {
                    spelling.remove(at: spelling.index(spelling.startIndex, offsetBy: at))
                    caret = at
                    if spelling.isEmpty {
                        if !undoSegment(target) { finish("", target) }
                    } else { update(target) }
                }
                return true
            default: break
            }
        }
        let matchedSymbol: String? = {
            if text == "\"" || text == "'" {
                let before = target.anchor(composing: !(converted + spelling).isEmpty, markedText: converted + spelling,
                                           caret: converted.utf16.count + caret)?.before
                return PinyinEngine.punctuation(for: text, preceding: before)
            }
            return PinyinEngine.punctuation(for: text, preceding: nil) ?? (text == "{" || text == "}" ? text : nil)
        }()
        if let symbol = matchedSymbol {
            _ = refreshCandidatesIfChanged(target)
            var prefix = spelling
            var confirmed: String?
            let index = page + selectedSlot
            let learn = !engine.isNonLearning(at: index)
            if words.indices.contains(index), let remainder = select(index, in: target) {
                prefix = words[index] + remainder
                if learn && remainder.isEmpty { confirmed = converted + words[index] }
            }
            finish(converted + prefix + symbol, target, learning: confirmed)
            return true
        }
        if !spelling.isEmpty { finish(rawInput, target) }
        return false
    }

    /// 微软/搜狗双拼 put the `ing` final on `;`: after a lone initial key it is a letter, otherwise punctuation.
    private func completesShuangpinPair(_ text: String) -> Bool {
        guard text == ";", engine.scheme.usesSemicolon, caret > 0 else { return false }
        let head = spelling.prefix(caret)
        let pending = head.reversed().prefix { $0 != "'" }
        return pending.allSatisfy({ $0.isLowercase || $0 == ";" }) && pending.count % 2 == 1
    }

    private func isLetter(_ text: String) -> Bool {
        guard text.utf8.count == 1, let byte = text.utf8.first else { return false }
        return (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// Some IMK clients expose the insertion point only before the first marked text.
    private func captureInitialContext(_ target: CompositionTarget) {
        let needsAI = (try? aiSettings.configuration()).map {
            $0.sentenceMode.allowsLocal || ($0.sentenceMode.allowsCloud && $0.isConfigured && ($0.manualEnabled || $0.automaticEnabled))
        } ?? false
        let needsNeural = engine.currentSettings?.neuralRerankEnabled ?? engine.candidateSettings.neuralRerankEnabled
        if (needsAI || needsNeural), let start = target.anchor() {
            initialContext = (target, start)
        }
    }

    /// Turns the selected Chinese back into its reading and composes it again; the marked text replaces the
    /// selection. False when nothing is selected. A selection that cannot be reconverted shows why instead.
    private func reconvertSelection(_ target: CompositionTarget) -> Bool {
        let range = target.selection
        guard range.location != NSNotFound, range.length > 0 else { return false }
        guard let text = target.text(in: range) else {
            flash("无法读取选中的文字。", target)
            return true
        }
        guard text.count <= Self.reconvertLimit, text.unicodeScalars.allSatisfy(\.properties.isIdeographic) else {
            flash("反查仅支持 \(Self.reconvertLimit) 字以内的中文。", target)
            return true
        }
        guard let keys = engine.spelling(retyping: text) else {
            flash("没有找到「\(text)」的读音。", target)
            return true
        }
        englishCounter.finish()
        clearAssistance()
        inputMode = .chinese
        compositionOrigin = range.location
        captureInitialContext(target)
        reconverting = text
        spelling = keys
        caret = keys.count
        update(target)
        return true
    }

    @discardableResult
    func gestureKey(_ chord: String, pressed: Bool, target: CompositionTarget) -> Bool {
        if !pressed { return gestureRecognizer.up(chord) }
        let byGesture = settings.gestureActions(for: chord)
        guard !byGesture.isEmpty, target.allowsAssistance else { return false }
        if predicting { clearAssistance() }
        let selection = target.selection, marked = target.marked
        var startedHeldRecording = false
        gestureRecognizer.down(chord, actions: byGesture, cancelHeldRecording: { [weak self] in
            // Interrupted while held (another key, focus change): keep what was said.
            if startedHeldRecording, self?.recording == true { self?.releaseDictation() }
        }) { [weak self] action, release in
            guard let self else { return }
            if release {
                if startedHeldRecording { stopRecording(target) }
                return
            }
            guard target.allowsAssistance, target.selection == selection, target.marked == marked else { return }
            switch action {
            case .convert:
                if !spelling.isEmpty {
                    if phase == .composing || phase == .suggesting { scheduleSuggestion(target, manual: true) }
                } else if phase == .idle || phase == .english {
                    englishCounter.finish()
                    actionMenu.directConvert(in: target)
                }
            case .menu: _ = openActionMenu(target, triggerChord: chord)
            case .reconvert:
                guard !recording else { return }
                // While composing, the key switches input sources as the system shortcut would.
                guard spelling.isEmpty, phase == .idle || phase == .english, reconvertSelection(target) else {
                    switchInputSource()
                    return
                }
            case .dictate:
                let held = byGesture[.hold] == .dictate
                if recording {
                    if !held { stopRecording(target) }
                } else if phase == .idle || phase == .english {
                    startRecording(target, held: held)
                    startedHeldRecording = held && recording
                }
            }
        }
        return true
    }

    var usesGlobeGesture: Bool { settings.usesGlobeGesture }

    func cancelGestures() {
        gestureRecognizer.cancel()
        if recording { releaseDictation() }
    }

    func openActionMenu(_ target: CompositionTarget, triggerChord: String? = nil) -> Bool {
        if let triggerChord, actionMenu.handlePreviewShortcut(triggerChord, in: target) { return true }
        guard phase == .idle || phase == .english, target.allowsAssistance else { return false }
        englishCounter.finish()
        clearAssistance()
        actionMenu.open(in: target)
        return true
    }

    func toggleInputMode(_ target: CompositionTarget) -> Bool {
        if let key = settings.modeToggleKey, actionMenu.handlePreviewShortcut(key.chord, in: target) { return true }
        guard ShortcutAction.toggleEnglish.phases.contains(phase) else { return false }
        if !spelling.isEmpty { finish(rawInput, target) }
        reset(keepingEdits: true)
        inputMode = english ? .chinese : .english
        flash(english ? "英" : "中", target)
        return true
    }

    private func numberedSlot(_ number: Int) -> Int? {
        guard number > 0, !expanded || number <= columns else { return nil }
        let rowStart = expanded ? selectedSlot / columns * columns : 0
        return rowStart + number - 1
    }

    private func perform(_ action: ShortcutAction, _ target: CompositionTarget) -> Bool {
        switch action {
        case .toggleEnglish: return toggleInputMode(target)
        case .commit: choose(selectedSlot, target)
        case .candidate(let n):
            if let slot = numberedSlot(n) { choose(slot, target) }
        case .nextPage, .previousPage:
            if refreshCandidatesIfChanged(target) { return true }
            if !expanded, action == .nextPage, !words.isEmpty {
                ensureAllCandidates()
                selectedSlot += page
                page = 0
                expanded = true
                show(target)
            } else if expanded {
                if action == .previousPage && selectedSlot < columns {
                    collapseCandidates(target)
                } else {
                    moveRow(by: action == .nextPage ? 1 : -1)
                }
            } else if page > 0 {
                page = max(0, page - engine.candidateSettings.pageSize)
                selectedSlot = 0
                show(target)
            }
        case .insertRaw:
            finish(rawInput, target)
        case .cancel:
            finish("", target)
        case .acceptSuggestion:
            guard let value = suggestion else { return true }
            if matchesAnchor(target) { finish(value, target, learning: value) }
            else { clearAssistance(keepingCandidatesIn: target) }
        }
        return true
    }

    private func update(_ target: CompositionTarget) {
        work?.cancel()
        if aiRound { detail = nil; suggestion = nil }
        selectingPrefix = false
        reloadWords()
        mark(target)
        scheduleSuggestion(target, manual: false, alreadyShown: true)
    }

    private func reloadWords(full: Bool = false) {
        expanded = false
        page = 0
        selectedSlot = 0
        let limit = full ? Self.fullCandidateLimit : max(Self.initialCandidateLimit, engine.candidateSettings.pageSize * 2)
        let context = (initialContext?.anchor.before ?? "") + converted
        words = engine.candidates(for: candidateInput, limit: limit, context: context)
        loadedAllCandidates = full || words.count < limit
        if engine.candidateSettings.predictionEnabled, let resources = engine.offlineResources {
            OfflineInput.prewarm(resources: resources)
        }
    }

    private func ensureAllCandidates() {
        guard !loadedAllCandidates else { return }
        let context = (initialContext?.anchor.before ?? "") + converted
        words = engine.candidates(for: candidateInput, limit: Self.fullCandidateLimit, context: context)
        loadedAllCandidates = true
    }

    private func collapseCandidates(_ target: CompositionTarget) {
        expanded = false
        let size = engine.candidateSettings.pageSize
        page = selectedSlot / size * size
        selectedSlot %= size
        show(target)
    }

    private func moveRow(by step: Int) {
        let start = (selectedSlot / columns + step) * columns
        guard words.indices.contains(start) else { return }
        selectedSlot = min(start + selectedSlot % columns, words.count - 1)
        panel?.highlight(slot: selectedSlot)
    }

    private func moveVertically(by step: Int, in target: CompositionTarget) {
        if expanded {
            if !refreshCandidatesIfChanged(target) { moveRow(by: step) }
        } else {
            moveCandidate(by: step, in: target)
        }
    }

    private func moveCandidate(by step: Int, in target: CompositionTarget) {
        if refreshCandidatesIfChanged(target) { return }
        let index = page + selectedSlot + step
        if index >= words.count { ensureAllCandidates() }
        guard words.indices.contains(index) else { return }
        if pageWords.indices.contains(index) {
            selectedSlot = index - page
            panel?.highlight(slot: selectedSlot)
        } else {
            let pageSize = engine.candidateSettings.pageSize
            page = index / pageSize * pageSize
            selectedSlot = index - page
            show(target)
        }
    }

    private func refreshCandidatesIfChanged(_ target: CompositionTarget) -> Bool {
        guard !spelling.isEmpty, let settings = engine.currentSettings,
              settings != engine.candidateSettings
        else { return false }
        if aiRound && !settings.matchesConversionSettings(engine.candidateSettings) {
            clearAssistance(keepingCandidatesIn: target)
            return true
        }
        reloadWords()
        show(target)
        return true
    }

    private func mark(_ target: CompositionTarget) {
        target.mark(converted + spelling, caret: converted.utf16.count + caret)
        show(target)
    }

    private func show(_ target: CompositionTarget) {
        let candidates = pageWords
        candidateTarget = candidates.isEmpty ? nil : target
        guard !candidates.isEmpty || detail != nil else { panel?.dismiss(); return }
        let position = predicting ? anchor?.selection.location ?? 0 : converted.utf16.count + caret
        let known = clientLevel.flatMap { $0.target.isSameClient(as: target) ? $0.level : nil }
        let (rect, level) = target.placement(caret: position, knownLevel: known)
        if known == nil { clientLevel = (target, level) }
        if panel == nil { panel = CandidateWindow() }
        let style: CandidateDetailStyle = recording ? .dictation : (aiRound && detail != nil ? .aiSuggestion : .plain)
        let annotations: [String?]? = {
            guard !predicting else { return nil }
            let all = engine.candidateAnnotations
            guard !all.isEmpty, candidates.startIndex < all.endIndex else { return nil }
            let end = min(candidates.endIndex, all.endIndex)
            let slice = Array(all[candidates.startIndex..<end])
            return slice.contains(where: { $0 != nil }) ? slice : nil
        }()
        let labels: [String]?
        if predicting { labels = candidates.indices.map { String($0 - candidates.startIndex + 1) } }
        else { labels = inVMode ? Array(repeating: "", count: candidates.count) : nil }
        panel?.show(words: candidates, at: rect, clientLevel: level, target: target, settings: settings, detail: detail,
                    labels: labels, annotations: annotations, detailStyle: style,
                    expandedColumns: expanded ? engine.candidateSettings.pageSize : nil,
                    selectedSlot: selectedSlot, onHover: { [weak self] in self?.selectedSlot = $0 }) { [weak self] slot in
            guard let self else { return }
            if self.predicting {
                // A click is not an IMK key callback, so the host can answer the focus check at once.
                if self.words.indices.contains(self.page + slot) { _ = self.acceptPrediction(self.words[self.page + slot], in: target) }
            } else if !self.spelling.isEmpty { self.choose(slot, target) }
        }
    }

    private func select(_ index: Int, in target: CompositionTarget) -> String? {
        let remaining = target.allowsAssistance ? engine.select(index) : engine.remainder(after: index)
        guard let remaining, selectingPrefix else { return remaining }
        let prefix = candidateInput
        guard prefix.hasSuffix(remaining) else { return nil }
        return String(spelling.dropFirst(prefix.count - remaining.count).drop(while: { $0 == "'" }))
    }

    private func choose(_ slot: Int, _ target: CompositionTarget) {
        // A settings update may reach the database before its window notification.
        if refreshCandidatesIfChanged(target) { return }
        if words.isEmpty, slot == 0 {
            finish(rawInput, target)
            return
        }
        let index = page + slot
        let learn = !engine.isNonLearning(at: index)
        guard pageWords.indices.contains(index), let rest = select(index, in: target) else { return }
        let value = words[index]
        if rest.isEmpty {
            finish(converted + value, target, learning: learn ? converted + value : nil)
        } else {
            guard spelling.hasSuffix(rest), spelling.count > rest.count else { return }
            let consumed = String(spelling.dropLast(rest.count))
            segments.append((value, consumed))
            spelling = rest
            caret = rest.count
            update(target)
        }
    }

    private func undoSegment(_ target: CompositionTarget) -> Bool {
        guard let last = segments.popLast() else { return false }
        spelling = last.raw + spelling
        caret = last.raw.count
        update(target)
        return true
    }

    private func clearAssistance(keepingCandidatesIn target: CompositionTarget? = nil) {
        let sameClient = target.map { activeTarget?.isSameClient(as: $0) == true } ?? false
        let previousAnchor = anchor
        // A debounced cloud round has not read the document yet.
        let pendingRound = aiRound && previousAnchor == nil
        version &+= 1
        work?.cancel(); work = nil
        watch?.invalidate(); watch = nil
        if recording { voice.cancel() }
        dictation = nil
        dictationPID = nil
        dictationField = nil
        aiRound = false
        aiRoundManual = false
        requestingSuggestion = false
        suggestion = nil
        if predicting {
            predicting = false
            words = []
            page = 0
            selectedSlot = 0
            expanded = false
            loadedAllCandidates = false
        }
        predictionField = nil
        predictionCaret = nil
        detail = nil
        anchor = nil
        activeTarget = nil
        if let target, sameClient, !spelling.isEmpty, target.allowsAssistance {
            let mark = target.marked
            // Without a snapshot, the live range tells whether the host keeps marked text at all.
            let recordedMark = previousAnchor?.marked ?? (pendingRound ? mark : nil)
            let unmarkedHost = recordedMark?.location == NSNotFound
            if (mark.location != NSNotFound && mark.length > 0) || unmarkedHost {
                let changed = engine.currentSettings.map { $0 != engine.candidateSettings } ?? false
                if changed { reloadWords() }
                show(target)
                if changed, pendingRound || previousAnchor.map({ $0 == suggestionAnchor(target) }) == true {
                    scheduleSuggestion(target, manual: false)
                }
                return
            }
        }
        panel?.dismiss()
        candidateTarget = nil
    }

    func reset(keepingEdits: Bool = false) {
        actionMenu.close()
        if !keepingEdits { actionMenu.forgetEdits() }
        englishCounter.cancel()
        clearAssistance()
        initialContext = nil
        clientLevel = nil
        compositionOrigin = nil
        selectingPrefix = false
        expanded = false
        loadedAllCandidates = false
        spelling = ""; segments.removeAll(); caret = 0; page = 0; words = []
        reconverting = nil
    }

    /// Never leave the zero-width preedit behind: a host may keep marked text when it loses focus.
    private func flushNavigationMark(in target: CompositionTarget) {
        guard let pending = pendingNavigationMark else { return }
        pendingNavigationMark = nil
        if spelling.isEmpty, pending.isSameClient(as: target) { target.mark("", caret: 0) }
    }

    func end(client: CompositionTarget, commit: Bool) {
        cancelGestures()
        clearNavigationMark = nil
        flushNavigationMark(in: client)
        if commit, spelling.isEmpty, !recording {
            // A host may confirm an already committed range when the user selects a word to correct.
            englishCounter.finish()
            clearAssistance()
            return
        }
        if spelling.isEmpty { reset() }
        else {
            finish(commit ? (converted + spelling) : "", client)
            if !commit { actionMenu.forgetEdits() }
        }
    }

    func mouseDown(in target: CompositionTarget) {
        cancelGestures()
        clearNavigationMark = nil
        flushNavigationMark(in: target)
        if !spelling.isEmpty { end(client: target, commit: false) }
        else { reset(keepingEdits: true) }
        actionMenu.forgetEdits(keepingCorrection: true)
    }

    private func insertionOrigin(in target: CompositionTarget) -> Int {
        guard target.allowsAssistance else { return NSNotFound }
        let selection = target.selection
        let original = compositionOrigin ?? selection.location
        // Some hosts keep a stale marked range origin and hide the inline text from IMK.
        guard case .system = target, !spelling.isEmpty, selection.length == 0,
              selection.location < NSNotFound, selection.location >= converted.utf16.count + caret else { return original }
        let start = selection.location - converted.utf16.count - caret
        guard start != original else { return original }
        let inline = converted + spelling
        let range = NSRange(location: start, length: inline.utf16.count)
        if let matches = target.containsText(inline, in: range) { return matches ? start : original }
        let mark = target.marked
        return mark.location != NSNotFound && mark.length == range.length ? start : original
    }

    private func finish(_ text: String, _ target: CompositionTarget, learning word: String? = nil) {
        // Cancelling a reconversion (Esc, deleting every key, losing focus) restores the text it replaced.
        if text.isEmpty, let original = reconverting {
            reset(keepingEdits: true)
            target.insert(original)
            return
        }
        let spelling = rawInput
        let clearingMark = text.isEmpty
        let origin = clearingMark ? NSNotFound : insertionOrigin(in: target)
        reset(keepingEdits: true)
        if clearingMark { target.mark("", caret: 0) }
        target.insert(text)
        let inserted = text
        if !clearingMark, target.allowsAssistance {
            actionMenu.noteInsertion(inserted, at: origin, in: target)
            statistics?.record(text: inserted)
            notePredictionHabit(inserted, at: origin, weight: word == inserted ? 1 : 0, in: target)
            if let word {
                engine.recordConfirmedWord(spelling: spelling, text: word)
                if word == inserted { schedulePrediction(after: inserted, origin: origin, in: target) }
            }
        }
    }

    private func flash(_ message: String, _ target: CompositionTarget) {
        detail = message
        show(target)
        let ticket = version
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.version == ticket, self.detail == message else { return }
            self.detail = nil
            self.show(target)
        }
    }

    private func matchesPredictionInput(_ target: CompositionTarget) -> Bool {
        guard let anchor, activeTarget?.isSameClient(as: target) == true, !english, !actionMenu.isVisible,
              engine.currentSettings == engine.candidateSettings else { return false }
        guard let current = target.anchor() else { return false }
        guard let predictionCaret else { return current == anchor }
        // Clearing a preedit may change an absent marked range to an empty one.
        return current.selection == anchor.selection && current.before.isEmpty && current.after.isEmpty
            && (current.marked.location == NSNotFound || current.marked.length == 0)
            && target.placement(caret: 0, knownLevel: 0).0 == predictionCaret
    }

    private func matchesAnchor(_ target: CompositionTarget, inKeyCallback: Bool = false) -> Bool {
        guard let anchor, target.allowsAssistance else { return false }
        if predicting {
            guard matchesPredictionInput(target) else { return false }
            if let predictionField {
                // During a synchronous IMK key event the host may be waiting for our reply.
                let synchronous = inKeyCallback && predictionCaret != nil
                return target.focusedElementLookup(timeout: synchronous ? 0.005 : 0.025)
                    .matches(predictionField, allowTransientTimeout: synchronous)
            }
            return true
        }
        if aiRound {
            let conversionMatches = engine.currentSettings?.matchesConversionSettings(engine.candidateSettings) == true
            return conversionMatches && anchor == suggestionAnchor(target)
        }
        if recording, case .system = target {
            guard let dictationPID, dictationPID == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
            if let dictationField, !target.focusedElementLookup(timeout: 0.10).matches(dictationField) {
                return false
            }
        }
        return anchor == target.anchor(includeSelected: recording)
    }

    private func suggestionAnchor(_ target: CompositionTarget) -> InputAnchor? {
        let start = initialContext.flatMap { $0.target.isSameClient(as: target) ? $0.anchor : nil }
        return target.anchor(composing: true, markedText: converted + spelling,
                             caret: converted.utf16.count + caret, initial: start)
    }

    private func watchPosition(_ target: CompositionTarget) {
        activeTarget = target
        watch?.invalidate()
        watch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let expected = self.anchor?.selection
                if !target.allowsAssistance || (expected != nil && expected != target.selection)
                    || (self.aiRound && self.suggestion == nil && self.engine.currentSettings?.matchesConversionSettings(self.engine.candidateSettings) != true)
                    || ((self.suggestion != nil || self.recording || self.predicting) && !self.matchesAnchor(target)) {
                    if self.recording { self.releaseDictation() } else { self.clearAssistance(keepingCandidatesIn: target) }
                }
            }
        }
    }
}

extension PinyinComposition {
    /// The input position went away mid-dictation (focus, caret or app changed): stop listening but keep the
    /// recognition, then hand the text over through the clipboard and the recent-dictation menu.
    private func releaseDictation() {
        guard let state = dictation else { return }
        let ticket = version
        let text = dictationText
        // Clearing the state first keeps reset() from cancelling the voice session.
        dictation = nil
        reset()
        switch state {
        case .finalBeforeRelease(let final):
            voice.cancel()
            deliverOrphan(final)
        case .listening:
            orphanTicket = ticket
            orphanText = text
            voice.stop()
        case .waitingForResult:
            orphanTicket = ticket
            orphanText = text
        }
    }

    private func receiveOrphaned(_ event: DictationEvent) {
        switch event {
        case .partial(let text): orphanText = DictationText.clean(text)
        case .final(let text): deliverOrphan(text)
        case .failure: deliverOrphan(orphanText)
        case .recording, .localFallback: break
        }
    }

    private func deliverOrphan(_ raw: String) {
        let target = dictationTarget
        orphanTicket = nil
        orphanText = ""
        dictationTarget = nil
        let text = DictationText.clean(raw)
        guard !text.isEmpty else { return }
        guard (try? aiSettings.configuration())?.isConfigured == true else { handOver(text, near: target); return }
        // Polish first, so the clipboard and the menu get the same text an insertion would have ended with.
        if let target { notice("输入位置已改变，正在润色听写内容…", near: target) }
        Task { @MainActor in
            handOver(await actionMenu.polishOrphanedDictation(text), near: target)
        }
    }

    private func handOver(_ text: String, near target: CompositionTarget?) {
        DictationHistory.shared.add(text)
        DictationHistory.shared.copy(text)
        guard let target else { return }
        notice("输入位置已改变，听写内容已复制到剪贴板，可直接粘贴。也可在输入法菜单「最近听写」中找回。", near: target)
    }

    /// A short message next to the pointer, used when the original input position is gone.
    private func notice(_ message: String, near target: CompositionTarget) {
        let panel = noticePanel ?? CandidateWindow()
        noticePanel = panel
        let mouse = NSEvent.mouseLocation
        panel.show(words: [], at: NSRect(x: mouse.x + 12, y: mouse.y - 28, width: 0, height: 18),
                   clientLevel: Int(CGWindowLevelForKey(.popUpMenuWindow)), target: target, settings: settings,
                   detail: message) { _ in }
        noticeTicket &+= 1
        let ticket = noticeTicket
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.noticeTicket == ticket else { return }
            self.noticePanel?.dismiss()
        }
    }
}

private extension PinyinComposition {
    func localSentence(context: String) async -> String? {
        guard !Task.isCancelled, !inVMode, !selectingPrefix, !engine.isNonLearning(at: 0),
              spelling.utf8.count >= 4, let resources = engine.offlineResources else { return nil }
        return await OfflineInput.shared.sentence(resources: resources, context: context,
                                                   parts: engine.sentenceSegments(spelling), syllables: engine.offlineSyllables)
    }

    func showSentence(_ selected: String, local: Bool, in target: CompositionTarget) {
        let candidate = converted + selected
        suggestion = candidate
        detail = (local ? "本机 AI   " : "AI   ") + candidate + "   [" + settings.label(for: .acceptSuggestion) + "]"
        show(target)
    }

    func scheduleLocalSentence(_ target: CompositionTarget) {
        if aiRound { clearAssistance(keepingCandidatesIn: target) }
        guard spelling.utf8.count >= 4 else { return }
        version &+= 1
        let ticket = version
        activeTarget = target
        work = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(24))
            guard !Task.isCancelled, let self, self.version == ticket,
                  self.selectedSlot == 0, self.page == 0, !self.expanded else { return }
            // Read the document only once typing pauses, outside the host's key callback: each read is a
            // round trip to the client, and a burst of keys needs only the last one.
            guard let snapshot = self.suggestionAnchor(target), snapshot.selection.location != NSNotFound else { return }
            self.anchor = snapshot
            let selected = await self.localSentence(context: snapshot.before + self.converted)
            guard !Task.isCancelled, self.version == ticket else { return }
            self.work = nil
            guard let selected, selected != self.words.first, self.page == 0, self.selectedSlot == 0, !self.expanded,
                  (try? self.aiSettings.configuration())?.sentenceMode.allowsLocal == true,
                  self.engine.currentSettings?.matchesConversionSettings(self.engine.candidateSettings) == true,
                  self.suggestionAnchor(target) == snapshot else {
                self.anchor = nil
                self.activeTarget = nil
                return
            }
            self.aiRound = true
            self.watchPosition(target)
            self.showSentence(selected, local: true, in: target)
        }
    }

    func schedulePrediction(after text: String, origin: Int, in target: CompositionTarget) {
        let options = engine.candidateSettings
        guard options.predictionEnabled, !english, !recording, !actionMenu.isVisible,
              origin >= 0, origin < NSNotFound - text.utf16.count, text.unicodeScalars.last?.properties.isIdeographic == true,
              let resources = engine.offlineResources else { return }
        let ticket = version
        predicting = true
        activeTarget = target
        work = Task { @MainActor [weak self] in
            // Return to IMK before asking the host for its post-commit selection.
            await Task.yield()
            guard !Task.isCancelled, let self, self.version == ticket else { return }
            guard let snapshot = target.anchor(),
                  snapshot.marked.location == NSNotFound || snapshot.marked.length == 0,
                  snapshot.selection.length == 0 else { self.clearAssistance(); return }
            switch target.predictionFocus() {
            case .element(let field): self.predictionField = field
            case .untrusted: break
            case .unavailable: self.clearAssistance(); return
            }
            let context: String
            if snapshot.selection.location == origin + text.utf16.count, snapshot.before.hasSuffix(text) {
                context = snapshot.before
            } else if case .system = target, origin == 0, snapshot.selection.location == 0,
                      snapshot.before.isEmpty, snapshot.after.isEmpty, (target.length ?? 0) == 0 {
                // Some clients only expose the on-screen caret. Allow the host to finish echoing the commit.
                try? await Task.sleep(for: .milliseconds(24))
                guard !Task.isCancelled, self.version == ticket else { return }
                let rect = target.placement(caret: 0, knownLevel: 0).0
                guard rect.height > 0, target.anchor() == snapshot else { self.clearAssistance(); return }
                self.predictionCaret = rect
                context = text
            } else {
                self.clearAssistance()
                return
            }
            self.anchor = snapshot
            // Learned habits first, then the rest of a personal word the text begins (乔丹 → 之石).
            let lexicon = self.engine.lexicon
            let habits = ((try? lexicon?.predictionHabits(after: text, limit: options.predictionCount)) ?? [])
                + ((try? lexicon?.personalContinuations(after: context, limit: 2)) ?? [])
            let result = await OfflineInput.shared.predictions(resources: resources, context: context,
                                                               limit: options.predictionCount, habits: habits)
            guard !Task.isCancelled, self.version == ticket else { return }
            self.work = nil
            guard !result.isEmpty, self.matchesAnchor(target) else { self.clearAssistance(); return }
            self.words = result
            self.loadedAllCandidates = true
            self.selectedSlot = 0
            self.watchPosition(target)
            self.show(target)
        }
    }

    func handlePrediction(_ event: NSEvent, plain: Bool, in target: CompositionTarget) -> Bool {
        guard !words.isEmpty, matchesPredictionInput(target) else { clearAssistance(); return false }
        if plain, let text = event.characters, text.utf8.count == 1, let number = Int(text) {
            guard let slot = numberedSlot(number), slot < pageWords.count else { clearAssistance(); return false }
            return choosePrediction(words[page + slot], typed: text, in: target)
        }

        let screenCaret = predictionCaret
        let field = predictionField
        let action = settings.action(for: event, phase: .composing)
        let key = Int(event.keyCode)
        // Predictions own only the keys that open or move through the grid. On the single row, the previous-page
        // key and the arrow keys keep their usual meaning in the document and close the predictions.
        if plain && key == kVK_Space {
            clearAssistance()
            return false
        } else if action == .cancel {
            clearAssistance()
        } else if action == .nextPage || (action == .previousPage && expanded) {
            _ = perform(action!, target)
        } else if expanded && plain && (key == kVK_UpArrow || key == kVK_DownArrow) {
            moveVertically(by: key == kVK_DownArrow ? 1 : -1, in: target)
        } else {
            clearAssistance()
            return false
        }

        // Some clients replay navigation keys unless IMK owns a preedit for this event.
        if let screenCaret {
            let ticket = version
            target.mark("\u{200B}", caret: 0)
            pendingNavigationMark = target
            clearNavigationMark = { [weak self] in
                guard let self else { return }
                self.clearNavigationMark = nil
                guard self.version == ticket, self.spelling.isEmpty, target.allowsAssistance,
                      target.marked == NSRange(location: 0, length: 1),
                      target.placement(caret: 0, knownLevel: 0).0 == screenCaret else { return }
                if let field, !target.focusedElementLookup(timeout: 0.025).matches(field, allowTransientTimeout: false) { return }
                target.mark("", caret: 0)
                self.pendingNavigationMark = nil
            }
            DispatchQueue.main.async { [weak self] in self?.clearNavigationMark?() }
        }
        return true
    }

    func choosePrediction(_ word: String, typed: String, in target: CompositionTarget) -> Bool {
        // Clients with only a screen caret forward the key unless we insert during this callback.
        guard case .system = target, predictionCaret == nil else {
            return acceptPrediction(word, in: target, inKeyCallback: true)
        }
        // A document editor may block AX focus queries until this IMK key callback returns.
        guard work == nil else { return true }
        let ticket = version
        work = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(8))
            guard !Task.isCancelled, let self, self.version == ticket else { return }
            // The digit was already consumed. If only the focus check fails while the caret is unchanged,
            // type it as the host would have, rather than losing the key.
            let caretUnchanged = self.matchesPredictionInput(target)
            if !self.acceptPrediction(word, in: target), caretUnchanged { target.insert(typed) }
        }
        return true
    }

    /// Learn a word written right after the previous commit, at the same place in the same client. Only while
    /// prediction is on, so nothing is collected for users who never enabled it.
    func notePredictionHabit(_ text: String, at origin: Int, weight: Int, in target: CompositionTarget) {
        let previous = lastCommit
        lastCommit = origin < NSNotFound - text.utf16.count ? (text, origin + text.utf16.count, target) : nil
        guard weight > 0, engine.candidateSettings.predictionEnabled, let previous,
              previous.end == origin, previous.target.isSameClient(as: target) else { return }
        try? engine.lexicon?.recordPredictionHabit(after: previous.text, next: text, weight: weight)
    }

    func acceptPrediction(_ word: String, in target: CompositionTarget, inKeyCallback: Bool = false) -> Bool {
        guard predicting, let origin = anchor?.selection.location,
              matchesAnchor(target, inKeyCallback: inKeyCallback) else { clearAssistance(); return false }
        clearAssistance()
        target.insert(word)
        actionMenu.noteInsertion(word, at: origin, in: target)
        statistics?.record(text: word)
        notePredictionHabit(word, at: origin, weight: 2, in: target)
        if engine.candidateSettings.continuousPredictionEnabled {
            schedulePrediction(after: word, origin: origin, in: target)
        }
        return true
    }
}

private extension PinyinComposition {
    func scheduleSuggestion(_ target: CompositionTarget, manual: Bool, alreadyShown: Bool = false) {
        guard !spelling.isEmpty, let policy = try? aiSettings.configuration(), target.allowsAssistance else {
            if aiRound { clearAssistance(keepingCandidatesIn: target) }
            return
        }
        if !manual, policy.sentenceMode == .localOnly || policy.sentenceMode == .localFirst {
            scheduleLocalSentence(target)
            return
        }
        guard policy.sentenceMode.allowsCloud, !manual || policy.manualEnabled else {
            if !manual && aiRound { clearAssistance(keepingCandidatesIn: target) }
            return
        }
        let autoEligible = policy.automaticEnabled && engine.maxLocalCandidateLength >= policy.minimumLength
        guard manual || aiRoundManual || autoEligible else {
            if aiRound { clearAssistance(keepingCandidatesIn: target) }
            return
        }
        if manual, engine.currentSettings?.matchesConversionSettings(engine.candidateSettings) != true {
            clearAssistance()
            reloadWords()
            show(target)
        }
        let keepManual = manual || aiRoundManual
        // A manual trigger for the same version promotes a pending debounce, or reuses an in-flight request.
        if manual, aiRound, (requestingSuggestion || detail != nil && policy.sentenceMode.usesCloudForAutomaticSuggestions),
           matchesAnchor(target) { return }
        version &+= 1
        let ticket = version
        work?.cancel()
        watch?.invalidate()
        aiRound = true; aiRoundManual = keepManual; requestingSuggestion = false; suggestion = nil; detail = nil
        let delay = manual ? 0 : policy.delay
        // A debounced round reads the document only once typing pauses: each read is several round trips
        // to the client, and a burst of keys needs only the last one. Until then `anchor` stays nil.
        var initial: InputAnchor?
        if delay > 0 {
            anchor = nil
            activeTarget = target
        } else {
            guard let snapshot = suggestionAnchor(target) else {
                clearAssistance(); show(target); return
            }
            initial = snapshot
            anchor = snapshot
            watchPosition(target)
        }
        if !alreadyShown { show(target) }
        work = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard let self, !Task.isCancelled, self.version == ticket else { return }
            let snapshot: InputAnchor
            if let initial {
                // Read a moment ago in this run loop turn; any key or reset since then has bumped `version`.
                snapshot = initial
            } else {
                guard self.engine.currentSettings?.matchesConversionSettings(self.engine.candidateSettings) == true else {
                    self.clearAssistance(keepingCandidatesIn: target); return
                }
                guard let current = self.suggestionAnchor(target) else {
                    self.clearAssistance(); self.show(target); return
                }
                snapshot = current
                self.anchor = current
                self.watchPosition(target)
            }
            let candidates: [String] = self.selectingPrefix ? [] : Array(self.words.indices.lazy.compactMap { index -> String? in
                !self.engine.isEmoji(at: index) && self.engine.remainder(after: index) == "" ? self.words[index] : nil
            }.prefix(12))
            self.requestingSuggestion = true
            let context = snapshot.before + self.converted
            // Keep the local result private until convert has exhausted its retries. Without a usable cloud
            // model (for example after its key was removed) the local sentence is still the fallback.
            async let fallback: String? = policy.sentenceMode == .cloudFirst ? self.localSentence(context: context) : nil
            let progress = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.version == ticket, self.matchesAnchor(target) else { return }
                self.detail = "AI 转换中…　Esc 取消"; self.show(target)
            }
            defer {
                progress.cancel()
                if self.version == ticket { self.requestingSuggestion = false }
            }
            do {
                let initial = self.initialContext?.anchor
                self.contextLog.debug("initialSelection=\(initial?.selection.location ?? -1),\(initial?.selection.length ?? -1) initialMark=\(initial?.marked.location ?? -1),\(initial?.marked.length ?? -1) initialBefore=\(initial?.before.utf16.count ?? -1) initialAfter=\(initial?.after.utf16.count ?? -1) selection=\(snapshot.selection.location),\(snapshot.selection.length) mark=\(snapshot.marked.location),\(snapshot.marked.length) before=\(snapshot.before.utf16.count) after=\(snapshot.after.utf16.count)")
                // AI only understands full pinyin; shuangpin keys are decoded first.
                let selected = try await self.service.convert(spelling: self.engine.fullPinyin(for: self.spelling),
                                                              before: context,
                                                              after: snapshot.after, candidates: candidates,
                                                              fuzzyGroups: self.engine.candidateFuzzyGroups)
                guard !Task.isCancelled, self.version == ticket else { return }
                guard self.matchesAnchor(target) else { self.clearAssistance(keepingCandidatesIn: target); return }
                self.showSentence(selected, local: false, in: target)
            } catch {
                guard !Task.isCancelled, self.version == ticket else { return }
                // A newer suggestion elsewhere superseded this one: nothing failed, so nothing to report.
                guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else {
                    self.clearAssistance(keepingCandidatesIn: target); return
                }
                let local = await fallback
                guard !Task.isCancelled, self.version == ticket else { return }
                guard self.matchesAnchor(target), (try? self.aiSettings.configuration()) == policy else {
                    self.clearAssistance(keepingCandidatesIn: target); return
                }
                if let local {
                    guard local != self.words.first, self.page == 0, self.selectedSlot == 0, !self.expanded else {
                        self.clearAssistance(keepingCandidatesIn: target); return
                    }
                    self.showSentence(local, local: true, in: target)
                    return
                }
                self.clearAssistance()
                self.flash(error.localizedDescription, target)
            }
        }
    }

    func startRecording(_ target: CompositionTarget, held: Bool) {
        guard target.allowsAssistance else { return }
        guard let snapshot = target.anchor(includeSelected: true) else { flash("未检测到光标位置，请先点击输入框后再听写。", target); return }
        // A new dictation replaces the voice session that an orphaned one is still waiting on.
        if orphanTicket != nil { deliverOrphan(orphanText) }
        reset()
        anchor = snapshot
        let ticket = version
        dictation = .listening
        dictationText = ""
        dictationTarget = target
        if case .system = target {
            dictationPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            dictationField = target.focusedElement
        }
        detail = "正在准备听写…"
        watchPosition(target)
        show(target)
        voice.start { [weak self] event in
            guard let self else { return }
            if self.orphanTicket == ticket { self.receiveOrphaned(event); return }
            guard self.version == ticket else { return }
            guard self.matchesAnchor(target) else {
                self.releaseDictation()
                if self.orphanTicket == ticket { self.receiveOrphaned(event) }
                return
            }
            switch event {
            case .recording, .partial:
                guard case .listening = self.dictation else { return }
                var text = "正在听写…"
                if case let .partial(part) = event {
                    self.dictationText = DictationText.clean(part)
                    text = self.dictationText
                }
                self.detail = text + (held ? "　松开上屏" : "　再次触发听写上屏")
            case .localFallback:
                self.detail = "云端识别不可用，正切换 Apple 本机识别…"
            case .final(let text):
                if case .waitingForResult = self.dictation {
                    self.commitDictation(text, to: target)
                    return
                }
                guard case .listening = self.dictation else { return }
                self.dictation = .finalBeforeRelease(text)
                self.dictationText = DictationText.clean(text)
                self.detail = self.dictationText + (held ? "　松开上屏" : "　再次触发听写上屏")
            case .failure(let message):
                self.reset(); self.flash(message, target); return
            }
            self.show(target)
        }
    }

    func stopRecording(_ target: CompositionTarget) {
        guard let dictation else { return }
        switch dictation {
        case .listening:
            self.dictation = .waitingForResult
            voice.stop()
            // A pending permission request may fail synchronously on release.
            guard case .waitingForResult = self.dictation else { return }
            guard matchesAnchor(target) else { releaseDictation(); return }
            detail = "正在整理听写文字…"
            show(target)
        case .finalBeforeRelease(let text):
            commitDictation(text, to: target)
        case .waitingForResult: break
        }
    }

    func commitDictation(_ raw: String, to target: CompositionTarget) {
        let text = DictationText.clean(raw)
        guard let range = anchor?.selection, matchesAnchor(target) else {
            dictation = nil
            reset()
            deliverOrphan(text)
            return
        }
        reset()
        dictationTarget = nil
        guard !text.isEmpty else { return }
        DictationHistory.shared.add(text)
        target.insert(text)
        statistics?.record(text: text)
        if (try? aiSettings.configuration())?.isConfigured == true {
            actionMenu.polishDictation(text, at: range.location, in: target)
        }
    }
}
