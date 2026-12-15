import AppKit
import Carbon
import OSLog

@MainActor
final class PinyinComposition {
    private let contextLog = Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "ai-context")
    private let preedit = CompositionBridge()
    private var spelling: String { preedit.spelling }
    private var converted: String { preedit.converted }
    private var rawInput: String { preedit.rawInput }
    private var caret: Int { preedit.caret }
    private var selectingPrefix: Bool { preedit.selectingPrefix }
    /// The selected text a reconversion replaced. Cancelling the composition puts it back.
    private var reconverting: String?
    /// Longest selection a reconversion accepts, in characters.
    static let reconvertLimit = 32
    /// Runs when the reconvert key finds nothing selected. The input method switches input sources.
    var switchInputSource: () -> Void = {}
    private var presentation = 0
    private var menu = PinyinEngine.Menu() {
        didSet { presentation &+= 1 }
    }
    /// Read-only view of the complete current menu, including offscreen rows.
    var words: [String] { menu.words }
    private var page = 0
    private var selectedSlot = 0
    private var expanded = false
    /// In shuangpin `v` is an initial (小鹤 zh), so the full-pinyin V calculator mode is off.
    private var inVMode: Bool {
        // Reading the live scheme checks the settings database. Only V input needs it here.
        !preedit.hasSegments && InputExpansions.isVModeInput(spelling) && !engine.scheme.isShuangpin
    }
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
    var allowsTerminalCompletion: Bool {
        english && spelling.isEmpty && !recording && !predicting && !actionMenu.isVisible && !aiRound
    }

    private var aiRound = false
    private var aiRoundManual = false
    private var requestingSuggestion = false
    private var version = 0
    private var work: Task<Void, Never>?
    private var detail: String?
    private var suggestion: String?
    /// Corrections share the post-commit panel and its focus checks with next-word predictions.
    private struct RecentWord {
        let original: String
        let alternatives: [String]
        let learnedAfter: String?
    }
    private struct FollowupCorrection {
        let source: PolishSource
        let original: String
        let corrected: String
        let before: String?
        let after: String?
        var replacement: String { corrected + source.original.dropFirst(original.count) }
    }
    private var recentWords = [RecentWord]()
    private var followup: FollowupCorrection?
    private var predicting = false
    private var pendingPrediction: String?
    private var predictionField: AXUIElement?
    private var predictionCaret: NSRect?
    // Some clients report absolute offsets but cannot read text. Only clients without
    // either capability need an IMK preedit to prevent the key reaching the application.
    private var screenOnlyPrediction: Bool { predictionCaret != nil && anchor?.selection.location == 0 }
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
        case listening(hint: String?, partialLength: Int = 0), waitingForResult, finalBeforeRelease(String, hint: String)

        var style: CandidateDetailStyle {
            switch self {
            case .listening(let hint, let length): return .dictation(hint: hint, partialLength: length)
            case .waitingForResult: return .dictation(hint: nil)
            case .finalBeforeRelease(_, let hint): return .dictation(hint: hint)
            }
        }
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
                    if !self.recentWords.isEmpty, self.engine.currentSettings?.followupCorrectionEnabled != true {
                        self.recentWords.removeAll()
                    }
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

    func handle(_ event: NSEvent, client target: CompositionTarget, terminalMenuActive: Bool = false) -> Bool {
        // Carbon delivers both edges to the system IME, including in Command-consuming editors.
        if case .trial = target {
            if event.type == .keyUp { return gestureRecognizer.releaseKey(code: event.keyCode) }
            if event.type == .keyDown, !event.isARepeat {
                let chord = ShortcutKey.chord(code: Int(event.keyCode), modifiers: event.modifierFlags)
                if gestureKey(chord, pressed: true, target: target) { return true }
            }
        }
        guard event.type == .keyDown else { return false }
        if recording, event.keyCode == kVK_Escape {
            // Esc is the explicit way to discard a dictation.
            reset()
            gestureRecognizer.cancel()
            return true
        }
        cancelGestures()
        // ZLE edits a private buffer while filtering its menu. A delayed
        // selectedRange query here can block the reply to that same shell.
        if terminalMenuActive { englishCounter.cancel() }
        else { englishCounter.finish() }
        if let activeTarget, !target.allowsAssistance || !activeTarget.isSameClient(as: target) {
            reset()
        }
        // A second key can arrive before the queued IMK cleanup runs.
        clearNavigationMark?()
        flushNavigationMark(in: target)
        let text = event.characters ?? ""
        let modifiers = event.modifierFlags.intersection([.control, .command, .option, .shift])
        let noModifiers = modifiers.isEmpty
        let plainOrShift = noModifiers || modifiers == .shift
        if predicting, handlePrediction(event, plain: noModifiers, in: target) { return true }
        if spelling.isEmpty, !isLetter(text) || !plainOrShift {
            recentWords.removeAll()
        }
        if !english, !recording, !actionMenu.isVisible, !preedit.hasSegments, caret > 0, plainOrShift,
           InputExpansions.acceptsVModeCharacter(text, currentSpelling: spelling), !engine.scheme.isShuangpin,
           preedit.insert(text) {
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
            if !terminalMenuActive, let statistics { englishCounter.expect(event, in: target, statistics: statistics) }
            return false
        }
        if !aiRound && detail != nil { detail = nil; show(target) }
        if !spelling.isEmpty {
            let key = Int(event.keyCode)
            func moveCaret(left: Bool, byCharacter: Bool) {
                let boundary = byCharacter ? nil : engine.syllableCaret(in: spelling, from: caret, movingLeft: left)
                switch preedit.move(left: left, boundary: boundary) {
                case .edit: update(target) // undid the previous segment
                case .move:
                    clearAssistance(animateDismissal: true)
                    reloadWords()
                    mark(target)
                default: break
                }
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
        guard plainOrShift else {
            if aiRound { clearAssistance(); show(target) }
            return false
        }
        if isLetter(text) || (text == "'" && !spelling.isEmpty) || (text == ";" && engine.scheme.usesSemicolon && caret > 0) {
            if spelling.isEmpty {
                // anchor() checks focus and secure input before reading the selection.
                // Only the selection-only path needs its own permission check.
                if let start = initialAnchor(target) {
                    initialContext = (target, start)
                    compositionOrigin = start.selection.location
                } else if target.allowsAssistance {
                    compositionOrigin = target.selection.location
                }
            }
            // A semicolon is punctuation unless it completes a shuangpin pair.
            if preedit.insert(text) {
                update(target)
                return true
            }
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
                        if preedit.choose(chosen, remainder: rest) == .commit {
                            finish(converted + chosen, target, learning: nil)
                        } else {
                            update(target)
                        }
                        return true
                    }
                }
            }
            switch event.keyCode {
            case 51, 117:
                if preedit.delete(backward: event.keyCode == 51) {
                    if spelling.isEmpty { finish("", target) }
                    else { update(target) }
                }
                return true
            default: break
            }
        }
        let matchedSymbol: String? = {
            if text == "\"" || text == "'" {
                let inline = converted + spelling
                let before = target.anchor(composing: !inline.isEmpty, markedText: inline,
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
            if words.indices.contains(index), let suffix = select(index, in: target),
               let remainder = preedit.remainderForPunctuation(suffix) {
                prefix = words[index] + remainder
                if learn && remainder.isEmpty { confirmed = converted + words[index] }
            }
            finish(converted + prefix + symbol, target, learning: confirmed)
            return true
        }
        if !spelling.isEmpty { finish(rawInput, target) }
        return false
    }

    private func isLetter(_ text: String) -> Bool {
        guard text.utf8.count == 1, let byte = text.utf8.first else { return false }
        return (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// Some IMK clients expose the insertion point only before the first marked text.
    private func initialAnchor(_ target: CompositionTarget) -> InputAnchor? {
        let needsAI = (try? aiSettings.configuration()).map {
            $0.sentenceMode.allowsLocal || ($0.sentenceMode.allowsCloud && $0.isConfigured && ($0.manualEnabled || $0.automaticEnabled))
        } ?? false
        guard needsAI || (engine.currentSettings?.neuralRerankEnabled ?? engine.candidateSettings.neuralRerankEnabled)
        else { return nil }
        return target.anchor()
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
        guard let keys = engine.spelling(retyping: text), !keys.isEmpty else {
            flash("没有找到「\(text)」的读音。", target)
            return true
        }
        englishCounter.finish()
        clearAssistance()
        inputMode = .chinese
        compositionOrigin = range.location
        if let start = initialAnchor(target) { initialContext = (target, start) }
        guard preedit.reconvert(keys) else {
            flash("没有找到「\(text)」的读音。", target)
            return true
        }
        reconverting = text
        update(target)
        return true
    }

    @discardableResult
    func gestureKey(_ chord: String, pressed: Bool, target: CompositionTarget) -> Bool {
        if !pressed { return gestureRecognizer.up(chord) }
        let byGesture = settings.gestureActions(for: chord)
        guard !byGesture.isEmpty, target.allowsAssistance else { return false }
        if predicting { clearAssistance() }
        recentWords.removeAll()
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
        if !spelling.isEmpty { finish(rawInput, target, animateDismissal: false) }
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
        case .commit: choose(selectedSlot, target, defaultCommit: true)
        case .candidate(let n):
            if let slot = numberedSlot(n) { choose(slot, target) }
        case .nextPage, .previousPage:
            if refreshCandidatesIfChanged(target) { return true }
            if !expanded, action == .nextPage, pageWords.indices.contains(page + selectedSlot) {
                // The literal spelling can move from the end of a short
                // list to the last grid row. Keep the user's choice.
                let selected = words[page + selectedSlot]
                ensureAllCandidates()
                selectedSlot = words.firstIndex(of: selected) ?? 0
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
        reloadWords()
        mark(target)
        scheduleSuggestion(target, manual: false, alreadyShown: true)
    }

    private func reloadWords() {
        expanded = false
        page = 0
        selectedSlot = 0
        let context = (initialContext?.anchor.before ?? "") + converted
        menu = engine.menu(for: preedit.candidateInput, context: context)
        if engine.candidateSettings.predictionEnabled, let resources = engine.offlineResources {
            OfflineInput.prewarm(resources: resources)
        }
    }

    private func ensureAllCandidates() {
        guard menu.canExpand else { return }
        let context = (initialContext?.anchor.before ?? "") + converted
        menu = engine.menu(for: preedit.candidateInput, context: context, expanding: true)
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
        let extending = index >= words.count && menu.canExpand
        if extending {
            ensureAllCandidates()
            // Exactly one initial batch is still a new query. Refresh its
            // callbacks even when the requested next row does not exist.
            if index >= words.count {
                let last = max(0, words.count - 1)
                let size = engine.candidateSettings.pageSize
                page = last / size * size
                selectedSlot = last % size
                show(target)
                return
            }
        }
        guard words.indices.contains(index) else { return }
        if pageWords.indices.contains(index) {
            selectedSlot = index - page
            // A page may straddle the initial 18-row limit. The panel did
            // not yet contain the newly loaded slots or their annotations.
            if extending { show(target) }
            else { panel?.highlight(slot: selectedSlot) }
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
        let ticket = version
        // An IMK placement query can synchronously deliver the next page key.
        // A page change need not replace the menu or cancel AI work.
        presentation &+= 1
        let shown = presentation
        let candidates = pageWords
        candidateTarget = candidates.isEmpty ? nil : target
        guard !candidates.isEmpty || detail != nil || followup != nil else { panel?.dismiss(); return }
        let position = predicting ? anchor?.selection.location ?? 0 : converted.utf16.count + caret
        let known = clientLevel.flatMap { $0.target.isSameClient(as: target) ? $0.level : nil }
        let (rect, level) = target.placement(caret: position, knownLevel: known)
        guard ticket == version, presentation == shown else { return }
        if known == nil { clientLevel = (target, level) }
        if panel == nil { panel = CandidateWindow() }
        let style: CandidateDetailStyle = dictation?.style
            ?? (aiRound && detail != nil ? .aiSuggestion : .plain)
        let annotations: [String?]? = {
            guard !predicting else { return nil }
            let labels = engine.annotations(for: candidates.indices)
            return labels.contains(where: { $0 != nil }) ? labels : nil
        }()
        let labels: [String]?
        if predicting { labels = candidates.indices.map { String($0 - candidates.startIndex + 1) } }
        else { labels = inVMode ? Array(repeating: "", count: candidates.count) : nil }
        let correction = followup.map { item in
            CandidateWindow.Correction(text: "\(item.original) → \(item.corrected)",
                                       shortcut: settings.label(for: .acceptSuggestion)) { [weak self] in
                guard let self, self.work == nil, self.matchesPredictionInput(target) else { return }
                self.acceptFollowup(item, in: target)
            }
        }
        let canToggle = expanded || words.count > engine.candidateSettings.pageSize
        let toggleGrid: (() -> Void)? = canToggle ? { [weak self] in
            guard let self, self.presentation == shown, let target = self.candidateTarget else { return }
            if self.expanded { self.collapseCandidates(target) }
            else { _ = self.perform(.nextPage, target) }
        } : nil
        panel?.show(words: candidates, at: rect, clientLevel: level, target: target, settings: settings, detail: detail,
                    labels: labels, annotations: annotations, detailStyle: style,
                    suggestionPending: requestingSuggestion && suggestion == nil, prediction: predicting, correction: correction,
                    expandedColumns: expanded ? engine.candidateSettings.pageSize : nil,
                    selectedSlot: selectedSlot, onHover: { [weak self] slot in
                        guard let self, self.presentation == shown else { return }
                        self.selectedSlot = slot
                    }, onToggleGrid: toggleGrid) { [weak self] slot in
            guard let self, self.presentation == shown else { return }
            if self.predicting {
                // A click is not an IMK key callback, so the host can answer the focus check at once.
                if self.words.indices.contains(self.page + slot) { _ = self.acceptPrediction(self.words[self.page + slot], in: target) }
            } else if !self.spelling.isEmpty { self.choose(slot, target) }
        }
    }

    private func select(_ index: Int, in target: CompositionTarget) -> String? {
        target.allowsAssistance ? engine.select(index) : engine.remainder(after: index)
    }

    private func choose(_ slot: Int, _ target: CompositionTarget, defaultCommit: Bool = false) {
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
        switch preedit.choose(value, remainder: rest) {
        case .commit:
            // A number, click, explicit segment or reconversion is the user's decision, even for slot 1.
            let reconsider = defaultCommit && index == 0 && !expanded && !selectingPrefix && !preedit.hasSegments
                && reconverting == nil && learn && target.allowsAssistance
            let alternatives = reconsider ? engine.homophones(for: spelling, in: words) : []
            let confirmed = converted + value
            finish(confirmed, target, learning: learn ? confirmed : nil, alternatives: alternatives, candidateSelected: true)
        case .edit: update(target)
        default: break
        }
    }

    private func clearAssistance(keepingCandidatesIn target: CompositionTarget? = nil,
                                 alreadyShown: Bool = false, animateDismissal: Bool = false) {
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
        followup = nil
        if predicting {
            predicting = false
            menu = PinyinEngine.Menu()
            page = 0
            selectedSlot = 0
            expanded = false
        }
        pendingPrediction = nil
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
                if changed || !alreadyShown || panel?.isPresenting != true { show(target) }
                if changed, pendingRound || previousAnchor.map({ $0 == suggestionAnchor(target) }) == true {
                    scheduleSuggestion(target, manual: false, alreadyShown: true)
                }
                return
            }
        }
        panel?.dismiss(animated: animateDismissal)
        candidateTarget = nil
    }

    func reset(keepingEdits: Bool = false, animateDismissal: Bool = false) {
        actionMenu.close()
        recentWords.removeAll()
        if !keepingEdits { actionMenu.forgetEdits() }
        englishCounter.cancel()
        clearAssistance(animateDismissal: animateDismissal)
        initialContext = nil
        clientLevel = nil
        compositionOrigin = nil
        preedit.reset()
        expanded = false
        selectedSlot = 0
        page = 0
        menu = PinyinEngine.Menu()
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
            finish(commit ? (converted + spelling) : "", client, animateDismissal: false)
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

    private func finish(_ text: String, _ target: CompositionTarget, learning word: String? = nil,
                        alternatives: [String] = [], candidateSelected: Bool = false, animateDismissal: Bool = true) {
        // Cancelling a reconversion (Esc, deleting every key, losing focus) restores the text it replaced.
        if text.isEmpty, let original = reconverting {
            reset(keepingEdits: true, animateDismissal: animateDismissal)
            target.insert(original)
            return
        }
        let originalSpelling = word == nil ? "" : rawInput
        let clearingMark = text.isEmpty
        let origin = clearingMark ? NSNotFound : insertionOrigin(in: target)
        let previous = recentWords
        reset(keepingEdits: true, animateDismissal: animateDismissal)
        let insertionTicket = version
        if clearingMark { target.mark("", caret: 0) }
        target.insert(text)
        let inserted = text
        if !clearingMark, target.allowsAssistance {
            statistics?.record(text: inserted)
            guard version == insertionTicket, spelling.isEmpty else { return }
            actionMenu.noteInsertion(inserted, at: origin, in: target)
            let adjacent = lastCommit?.end == origin && lastCommit?.target.isSameClient(as: target) == true
            let learnedAfter = notePredictionHabit(inserted, at: origin, weight: word == inserted ? 1 : 0, in: target)
            if word == inserted, engine.candidateSettings.followupCorrectionEnabled, inserted.count <= 12,
               inserted.unicodeScalars.allSatisfy(\.properties.isIdeographic) {
                if adjacent { recentWords = Array(previous.suffix(2)) }
                recentWords.append(RecentWord(original: inserted, alternatives: alternatives, learnedAfter: learnedAfter))
            }
            if let word {
                engine.recordConfirmedWord(spelling: originalSpelling, text: word)
                if word == inserted {
                    schedulePostCommit(after: inserted, origin: origin, in: target, allowEnglish: candidateSelected)
                }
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

    // Layout and backing-scale rounding may shift a terminal caret by a point while idle.
    // This tolerance is for keeping or closing the panel only. Inserts require an exact match.
    private func matchesCaret(_ current: NSRect, _ expected: NSRect, allowRounding: Bool) -> Bool {
        current == expected || (allowRounding && current.size == expected.size &&
            abs(current.minX - expected.minX) <= 1 && abs(current.minY - expected.minY) <= 1)
    }

    private func matchesPredictionInput(_ target: CompositionTarget, allowRounding: Bool = false) -> Bool {
        guard let anchor, activeTarget?.isSameClient(as: target) == true, !english, !actionMenu.isVisible,
              engine.currentSettings == engine.candidateSettings else { return false }
        guard let current = target.anchor() else { return false }
        // After a commit, IMK can alternate between an absent and an empty marked range.
        guard current.marked.location == NSNotFound || current.marked.length == 0,
              current.selection == anchor.selection, current.before == anchor.before,
              current.after == anchor.after else { return false }
        guard let predictionCaret else { return true }
        return matchesCaret(target.placement(caret: current.selection.location, knownLevel: 0).0, predictionCaret,
                            allowRounding: allowRounding)
    }

    private func matchesAnchor(_ target: CompositionTarget, inKeyCallback: Bool = false, allowRounding: Bool = false) -> Bool {
        guard let anchor, target.allowsAssistance else { return false }
        if predicting {
            guard matchesPredictionInput(target, allowRounding: allowRounding) else { return false }
            if let predictionField {
                // During a synchronous IMK key event the host may be waiting for our reply.
                return target.focusedElementLookup(timeout: inKeyCallback ? 0.005 : 0.025)
                    .matches(predictionField, allowTransientTimeout: inKeyCallback)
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
                let ticket = self.version
                let expected = self.anchor?.selection
                if !target.allowsAssistance || (expected != nil && expected != target.selection)
                    || (self.aiRound && self.suggestion == nil && self.engine.currentSettings?.matchesConversionSettings(self.engine.candidateSettings) != true)
                    || ((self.suggestion != nil || self.recording || self.predicting) && !self.matchesAnchor(target, allowRounding: true)) {
                    guard self.version == ticket else { return }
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
        case .finalBeforeRelease(let final, _):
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
        case .transcript(let confirmed, let partial): orphanText = DictationText.clean(confirmed + partial)
        case .final(let text): deliverOrphan(text)
        case .failure: deliverOrphan(orphanText)
        case .recording, .recordingEnded, .level, .localFallback: break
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
        // Short drafts cannot run the decoder. Avoid a synchronous IMK
        // focus query for each of these keystrokes.
        guard spelling.utf8.count >= 4, target.allowsAssistance else { return }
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

    // IMK can return the old preedit or selection for a few frames after insertText.
    // Keep the observations local until the caller verifies that no newer key has arrived.
    private func committedAnchor(for text: String, origin: Int, in target: CompositionTarget,
                                 allowScreenCaret: Bool) async -> (anchor: InputAnchor, caret: NSRect?)? {
        let end = origin + text.utf16.count
        var previous: InputAnchor?
        let retryDelays = [8, 12, 20]
        for attempt in 0...retryDelays.count {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(retryDelays[attempt - 1])) }
            guard !Task.isCancelled, target.allowsAssistance else { return nil }
            guard let snapshot = target.anchor(), snapshot.selection.length == 0,
                  snapshot.marked.location == NSNotFound || snapshot.marked.length == 0 else { continue }
            if snapshot.selection.location == end, snapshot.before.hasSuffix(text) {
                return (snapshot, nil)
            }
            guard allowScreenCaret, case .system = target, snapshot.before.isEmpty, snapshot.after.isEmpty,
                  snapshot.selection.location == end ||
                    (origin == 0 && snapshot.selection.location == 0 && (target.length ?? 0) == 0) else { continue }
            // Without readable context require a stable position and a real caret. Use
            // only the text we just committed, never synthesize the missing document.
            guard previous == snapshot, attempt == retryDelays.count else { previous = snapshot; continue }
            let rect = target.placement(caret: snapshot.selection.location, knownLevel: 0).0
            guard rect.height > 0, target.anchor() == snapshot else { return nil }
            return (snapshot, rect)
        }
        return nil
    }

    func schedulePostCommit(after text: String, origin: Int, in target: CompositionTarget, allowEnglish: Bool = false) {
        let options = engine.candidateSettings
        let chinese = text.unicodeScalars.last?.properties.isIdeographic == true
        let checkEarlier = chinese && options.followupCorrectionEnabled && recentWords.dropLast().contains { !$0.alternatives.isEmpty }
        guard options.predictionEnabled || checkEarlier, spelling.isEmpty, !english, !recording, !actionMenu.isVisible,
              origin >= 0, origin < NSNotFound - text.utf16.count,
              chinese || (allowEnglish && !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isLetter }),
              let resources = engine.offlineResources else { return }
        let ticket = version
        predicting = true
        activeTarget = target
        work = Task { @MainActor [weak self] in
            let focus = await CompositionTarget.postCommitFocus {
                guard target.allowsAssistance else { return .unavailable(.invalidUIElement) }
                return target.predictionFocus()
            }
            guard !Task.isCancelled, let self, self.version == ticket, self.predicting else { return }
            if case .unavailable = focus { self.clearAssistance(); return }
            // Only predict an English mark after a confirmed candidate in readable text.
            // Raw input, English pass-through and screen-only terminals keep their key handling.
            let observed = await self.committedAnchor(for: text, origin: origin, in: target,
                                                      allowScreenCaret: chinese && options.predictionEnabled)
            // Even synchronous IMK reads can reenter handle(_:client:) and start a new composition.
            guard !Task.isCancelled, self.version == ticket, self.predicting else { return }
            guard let (snapshot, caret) = observed else { self.clearAssistance(); return }
            if case .element(let field) = focus { self.predictionField = field }
            self.predictionCaret = caret
            self.anchor = snapshot
            let context = caret == nil ? snapshot.before : text
            if options.predictionEnabled {
                // Learned habits first, then the rest of a personal word the text begins (乔丹 → 之石).
                let lexicon = chinese ? self.engine.lexicon : nil
                let habits = ((try? lexicon?.predictionHabits(after: text, limit: options.predictionCount)) ?? [])
                    + ((try? lexicon?.personalContinuations(after: context, limit: 2)) ?? [])
                let result = await OfflineInput.shared.predictions(resources: resources, context: context,
                                                                   limit: options.predictionCount, habits: habits)
                guard !Task.isCancelled, self.version == ticket else { return }
                self.menu = PinyinEngine.Menu(result.filter {
                    !OfflineInput.isPredictionMark($0) || !snapshot.after.hasPrefix($0)
                })
            }
            if checkEarlier, self.predictionCaret == nil, self.settings.key(for: .acceptSuggestion)?.chord.isEmpty == false {
                let correction = await self.checkRecentWords(self.recentWords, at: snapshot, in: target, resources: resources)
                guard !Task.isCancelled, self.version == ticket else { return }
                self.followup = correction
            }
            guard !Task.isCancelled, self.version == ticket else { return }
            let valid = (!self.words.isEmpty || self.followup != nil) && self.matchesAnchor(target)
            guard !Task.isCancelled, self.version == ticket, self.predicting else { return }
            self.work = nil
            guard valid else { self.clearAssistance(); return }
            self.selectedSlot = 0
            self.watchPosition(target)
            self.show(target)
        }
    }

    private func checkRecentWords(_ recent: [RecentWord], at snapshot: InputAnchor, in target: CompositionTarget,
                                  resources: URL) async -> FollowupCorrection? {
        for index in recent.indices.dropLast().reversed() {
            let item = recent[index]
            guard !item.alternatives.isEmpty else { continue }
            let following = recent[(index + 1)...].map(\.original).joined()
            let suffix = item.original + following
            let start = snapshot.selection.location - suffix.utf16.count
            guard start >= 0, following.count <= 12, snapshot.before.hasSuffix(suffix) else { continue }
            let corrected = await OfflineInput.shared.followupCorrection(
                resources: resources, context: String(snapshot.before.dropLast(suffix.count)),
                original: item.original, alternatives: item.alternatives, following: following)
            guard !Task.isCancelled else { return nil }
            guard let corrected else { continue }
            // Replace through the caret in one edit so the host leaves it after the unchanged suffix.
            let range = NSRange(location: start, length: suffix.utf16.count)
            guard target.matchesText(suffix, in: range) else { continue }
            let source = PolishSource(selection: snapshot.selection, range: range, original: suffix)
            let next = recent[index + 1]
            return FollowupCorrection(source: source, original: item.original, corrected: corrected,
                                      before: item.learnedAfter, after: next.learnedAfter == nil ? nil : next.original)
        }
        return nil
    }

    private func acceptFollowup(_ correction: FollowupCorrection, in target: CompositionTarget) {
        let ticket = version
        work = Task { @MainActor [weak self] in
            // The host may not answer focus queries until the IMK key callback returns.
            guard !Task.isCancelled, let self, self.version == ticket else { return }
            guard self.matchesAnchor(target) else { self.clearAssistance(); return }
            // replace verifies the new text itself. The old anchor becomes invalid during that edit.
            self.watch?.invalidate()
            self.watch = nil
            self.recentWords.removeAll()
            self.actionMenu.forgetEdits()
            do {
                try await target.replace(correction.source, with: correction.replacement)
                guard !Task.isCancelled, self.version == ticket else { return }
                if self.engine.currentSettings?.predictionEnabled == true {
                    try? self.engine.lexicon?.correctPredictionHabits(from: correction.original, to: correction.corrected,
                                                                      before: correction.before, after: correction.after)
                }
                self.actionMenu.noteInsertion(correction.replacement, at: correction.source.range.location, in: target)
                self.clearAssistance()
            } catch {
                guard !Task.isCancelled, self.version == ticket else { return }
                self.clearAssistance()
                self.flash("未能确认后文纠错，请检查原文。", target)
            }
        }
    }

    func handlePrediction(_ event: NSEvent, plain: Bool, in target: CompositionTarget) -> Bool {
        // A new key may arrive before the deferred digit check. Verify and commit the choice
        // before the next event can change the text, then handle that event as ordinary input.
        if let pendingPrediction {
            _ = acceptPrediction(pendingPrediction, in: target, inKeyCallback: true, continuePredicting: false)
            return false
        }
        // A letter can arrive while the next-word lookup is still pending.
        // Let the next strip reuse the one fading out from the previous commit.
        let startsWord = plain && isLetter(event.characters ?? "")
        let action = settings.action(for: event, phase: .composing)
        guard work == nil, !words.isEmpty || followup != nil,
              matchesPredictionInput(target, allowRounding: action == .cancel) else {
            clearAssistance(animateDismissal: work != nil && startsWord)
            return false
        }
        if let followup, settings.action(for: event, phase: .suggesting) == .acceptSuggestion {
            acceptFollowup(followup, in: target)
            return true
        }
        if words.isEmpty {
            let cancel = action == .cancel
            if cancel { recentWords.removeAll() }
            clearAssistance(animateDismissal: cancel || startsWord)
            return cancel
        }
        if plain, let text = event.characters, text.utf8.count == 1, let number = Int(text) {
            guard let slot = numberedSlot(number), slot < pageWords.count else { clearAssistance(); return false }
            return choosePrediction(words[page + slot], in: target)
        }

        let screenCaret = screenOnlyPrediction ? predictionCaret : nil
        let field = predictionField
        let key = Int(event.keyCode)
        // Predictions own only the keys that open or move through the grid. On the single row, the previous-page
        // key and the arrow keys keep their usual meaning in the document and close the predictions.
        if plain && key == kVK_Space {
            clearAssistance(animateDismissal: true)
            return false
        } else if action == .cancel {
            recentWords.removeAll()
            clearAssistance(animateDismissal: true)
        } else if action == .nextPage || (action == .previousPage && expanded) {
            _ = perform(action!, target)
        } else if expanded && plain && (key == kVK_UpArrow || key == kVK_DownArrow) {
            moveVertically(by: key == kVK_DownArrow ? 1 : -1, in: target)
        } else {
            clearAssistance(animateDismissal: startsWord)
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
                      self.matchesCaret(target.placement(caret: 0, knownLevel: 0).0, screenCaret,
                                        allowRounding: action == .cancel) else { return }
                if let field, !target.focusedElementLookup(timeout: 0.025).matches(field, allowTransientTimeout: false) { return }
                guard self.version == ticket, self.spelling.isEmpty else { return }
                target.mark("", caret: 0)
                self.pendingNavigationMark = nil
            }
            // Keep the preedit through the host's key dispatch. The next key flushes it immediately.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(12)) { [weak self] in
                guard let self, self.version == ticket else { return }
                self.clearNavigationMark?()
            }
        }
        return true
    }

    func choosePrediction(_ word: String, in target: CompositionTarget) -> Bool {
        // Clients with only a screen caret forward the key unless we insert during this callback.
        guard case .system = target, !screenOnlyPrediction else {
            return acceptPrediction(word, in: target, inKeyCallback: true)
        }
        // A document editor may block AX focus queries until this IMK key callback returns.
        guard work == nil else { return true }
        pendingPrediction = word
        let ticket = version
        work = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(8))
            guard !Task.isCancelled, let self, self.version == ticket else { return }
            // Never replay a digit into a different field after focus or selection changed.
            _ = self.acceptPrediction(word, in: target)
        }
        return true
    }

    /// Learn a word written right after the previous commit, at the same place in the same client. Only while
    /// prediction is on, so nothing is collected for users who never enabled it.
    @discardableResult
    func notePredictionHabit(_ text: String, at origin: Int, weight: Int, in target: CompositionTarget) -> String? {
        let previous = lastCommit
        lastCommit = origin < NSNotFound - text.utf16.count ? (text, origin + text.utf16.count, target) : nil
        guard weight > 0, engine.candidateSettings.predictionEnabled, let previous,
              previous.end == origin, previous.target.isSameClient(as: target) else { return nil }
        return try? engine.lexicon?.recordPredictionHabit(after: previous.text, next: text, weight: weight)
    }

    func acceptPrediction(_ word: String, in target: CompositionTarget, inKeyCallback: Bool = false,
                          continuePredicting: Bool = true) -> Bool {
        let ticket = version
        let valid = predicting && matchesAnchor(target, inKeyCallback: inKeyCallback)
        guard version == ticket else { return false }
        guard valid, let origin = anchor?.selection.location else { clearAssistance(); return false }
        clearAssistance(animateDismissal: true)
        recentWords.removeAll()
        let insertionTicket = version
        target.insert(word)
        statistics?.record(text: word)
        // insertText may have already dispatched the next key. Do not restart
        // prediction on top of its preedit, or replace the new client's state.
        guard version == insertionTicket, spelling.isEmpty else { return true }
        actionMenu.noteInsertion(word, at: origin, in: target)
        if OfflineInput.isPredictionMark(word) {
            lastCommit = nil
            return true
        }
        notePredictionHabit(word, at: origin, weight: 2, in: target)
        if continuePredicting && engine.candidateSettings.continuousPredictionEnabled {
            schedulePostCommit(after: word, origin: origin, in: target)
        }
        return true
    }
}

private extension PinyinComposition {
    func scheduleSuggestion(_ target: CompositionTarget, manual: Bool, alreadyShown: Bool = false) {
        func clearRound() {
            guard aiRound else { return }
            // update() already marked and displayed the new candidates without the old
            // suggestion. Only a pending indicator or a settings change needs another layout.
            clearAssistance(keepingCandidatesIn: target, alreadyShown: alreadyShown && !requestingSuggestion && detail == nil)
        }
        guard !spelling.isEmpty, let policy = try? aiSettings.configuration() else {
            clearRound()
            return
        }
        if !manual, policy.sentenceMode == .localOnly || policy.sentenceMode == .localFirst {
            clearRound()
            scheduleLocalSentence(target)
            return
        }
        guard policy.sentenceMode.allowsCloud, !manual || policy.manualEnabled else {
            if !manual { clearRound() }
            return
        }
        let autoEligible = policy.automaticEnabled && engine.maxLocalCandidateLength >= policy.minimumLength
        guard manual || aiRoundManual || autoEligible, target.allowsAssistance else {
            clearRound()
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
        let hint = held ? "松开上屏" : "再次触发听写上屏"
        dictation = .listening(hint: nil)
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
            // The position watcher already tracks focus. Meter ticks must never
            // query the host over IMK/AX, rebuild text or reposition the panel.
            if case .level(let level) = event {
                if case .listening = self.dictation { self.panel?.updateDictationLevel(level) }
                return
            }
            guard self.matchesAnchor(target) else {
                self.releaseDictation()
                if self.orphanTicket == ticket { self.receiveOrphaned(event) }
                return
            }
            switch event {
            case .level: return
            case .recording:
                guard case .listening = self.dictation else { return }
                self.dictation = .listening(hint: hint)
                self.detail = "请开始说话…"
            case .recordingEnded:
                guard case .listening = self.dictation else { return }
                self.dictation = .listening(hint: nil)
                self.detail = "录音已结束，" + hint
            case .transcript(let confirmed, let partial):
                guard case .listening = self.dictation else { return }
                // Clean the whole phrase to preserve spaces and punctuation across
                // the boundary. Cleaning may also remove fillers from the prefix.
                let text = DictationText.clean(confirmed + partial)
                let stable = partial.isEmpty ? text : text.commonPrefix(with: DictationText.clean(confirmed))
                self.dictation = .listening(hint: hint, partialLength: text.utf16.count - stable.utf16.count)
                self.dictationText = text
                self.detail = self.dictationText.isEmpty ? "请开始说话…" : self.dictationText
            case .localFallback:
                if case .listening = self.dictation { self.dictation = .listening(hint: nil) }
                self.detail = "云端识别不可用，正切换 Apple 本机识别…"
            case .final(let text):
                if case .waitingForResult = self.dictation {
                    self.commitDictation(text, to: target)
                    return
                }
                guard case .listening = self.dictation else { return }
                self.dictation = .finalBeforeRelease(text, hint: hint)
                self.panel?.resetDictationLevel()
                self.dictationText = DictationText.clean(text)
                self.detail = self.dictationText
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
        case .finalBeforeRelease(let text, _):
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
