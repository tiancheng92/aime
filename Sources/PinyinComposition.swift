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
    private var anchor: InputAnchor?
    private var initialContext: (target: CompositionTarget, anchor: InputAnchor)?
    private let gestureRecognizer = ShortcutGestureRecognizer()
    private let actionMenu: EditorActionMenu
    private let statistics: UsageStatistics?
    private let englishCounter = EnglishInputCounter()
    private var compositionOrigin: Int?
    private var punctuationTail: PunctuationTail?
    private enum DictationState {
        case listening, waitingForResult, finalBeforeRelease(String)
    }
    private var dictation: DictationState?
    private var recording: Bool { dictation != nil }
    private var dictationPID: pid_t?
    private var dictationField: AXUIElement?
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
        self.voice = voice ?? DictationSession(settings: aiSettings)
        actionMenu = EditorActionMenu(settings: settings, service: service, engine: engine, pasteboard: actionPasteboard)
        englishCounter.didInsert = { [weak actionMenu] text, range, client in
            actionMenu?.noteInsertion(text, at: range.location, in: client)
        }
        statistics = engine.settingsDatabaseURL.map { UsageStatistics(databaseURL: $0) }
        if let path = engine.settingsDatabaseURL?.path {
            pageObserver = DistributedNotificationCenter.default().addObserver(
                forName: .pinyinCandidateSettingsChanged, object: path, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let target = self.candidateTarget else { return }
                    _ = self.refreshCandidatesIfChanged(target)
                }
            }
        }
        observer = NotificationCenter.default.addObserver(forName: .aiConfigurationChanged,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.actionMenu.close()
                guard self.aiRound else { return }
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
        if whenIdle && (!spelling.isEmpty || punctuationTail != nil || recording || actionMenu.isVisible) { return }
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
        if PairedPunctuation.isSyntheticNavigation(event) { return false }
        if punctuationTail?.matches(target) == false { punctuationTail = nil }
        let cancelDictation = recording && event.keyCode == kVK_Escape
        cancelGestures()
        if cancelDictation { return true }
        englishCounter.finish()
        if let activeTarget, !target.allowsAssistance || !activeTarget.isSameClient(as: target) {
            reset()
        }
        let keyText = event.characters ?? ""
        let plainText = event.modifierFlags.intersection([.control, .command, .option]).isEmpty
            && !keyText.isEmpty && keyText.unicodeScalars.allSatisfy {
                $0.properties.generalCategory != .control && $0.properties.generalCategory != .privateUse
            }
        let noModifiers = event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty
        if !english, !recording, !actionMenu.isVisible, segments.isEmpty, caret > 0, !engine.scheme.isShuangpin,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           InputExpansions.acceptsVModeCharacter(keyText, currentSpelling: spelling) {
            spelling.insert(contentsOf: keyText, at: spelling.index(spelling.startIndex, offsetBy: caret))
            caret += 1
            update(target)
            return true
        }
        if spelling.isEmpty, !actionMenu.isVisible, event.keyCode == kVK_Delete, noModifiers,
           target.backspaceInPair(tail: &punctuationTail, pairedEnabled: pairedPunctuationEnabled,
                                  allowSyntheticDelete: !event.isARepeat) {
            actionMenu.forgetEdits(keepingCorrection: true)
            return true
        }
        let action = settings.action(for: event, phase: phase)
        if punctuationTail != nil, spelling.isEmpty, !plainText, action != .toggleEnglish {
            if event.keyCode == kVK_RightArrow, noModifiers,
               let first = punctuationTail?.text.first {
                finish(String(first), target, pairedSymbol: String(first))
                return true
            }
            flushTail(in: target, preserveSelection: true)
        }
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
            if let symbol = event.characters,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               pairedPunctuationEnabled, target.allowsAssistance {
                if let tail = punctuationTail, tail.matches(target) {
                    if let fullWidth = PairedPunctuation.fullWidthClosers[symbol],
                       !tail.text.hasPrefix(symbol), tail.text.hasPrefix(fullWidth) {
                        finish(fullWidth, target, pairedSymbol: fullWidth)
                        return true
                    }
                }
                if PairedPunctuation.recognizes(symbol) {
                    let closingTail = punctuationTail?.matches(target) == true && punctuationTail?.text.hasPrefix(symbol) == true
                    if !closingTail, symbol == "'" || symbol == "\"",
                       let anchor = target.anchor(), anchor.selection.length == 0,
                       !anchor.after.hasPrefix(symbol) {
                        let contraction = symbol == "'" && anchor.before.last?.isLetter == true
                        if contraction || PairedPunctuation.hasUnclosedQuote(symbol, in: anchor.before) {
                            if punctuationTail != nil { finish(symbol, target); return true }
                            if let statistics { englishCounter.expect(event, in: target, statistics: statistics) }
                            return false
                        }
                    }
                    finish(symbol, target, pairedSymbol: symbol)
                    return true
                }
            }
            if punctuationTail != nil, plainText {
                finish(keyText, target)
                return true
            }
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
                    let step = key == kVK_DownArrow ? 1 : -1
                    if expanded {
                        if !refreshCandidatesIfChanged(target) { moveRow(by: step) }
                    } else {
                        moveCandidate(by: step, in: target)
                    }
                    return true
                default: break
                }
            }
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            if aiRound { clearAssistance(); show(target) }
            return false
        }
        let text = event.characters ?? ""
        if isLetter(text) || (text == "'" && !spelling.isEmpty) || completesShuangpinPair(text) {
            if spelling.isEmpty, target.allowsAssistance { compositionOrigin = target.selection.location }
            // Some IMK clients expose the insertion point only before the first marked text.
            if spelling.isEmpty, target.allowsAssistance {
                let needsAI = (try? aiSettings.configuration()).map {
                    $0.isConfigured && ($0.manualEnabled || $0.automaticEnabled)
                } ?? false
                let needsNeural = engine.currentSettings?.neuralRerankEnabled ?? engine.candidateSettings.neuralRerankEnabled
                if (needsAI || needsNeural), let start = target.anchor() {
                    initialContext = (target, start)
                }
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
            let activeTail = punctuationTail.flatMap { $0.matches(target) ? $0 : nil }
            if pairedPunctuationEnabled, let activeTail, PairedPunctuation.closers.contains(text),
               activeTail.text.hasPrefix(text) {
                return text
            }
            if text == "\"" || text == "'" {
                let closing = text == "\"" ? "”" : "’"
                if pairedPunctuationEnabled, let activeTail, activeTail.text.hasPrefix(closing) {
                    return closing
                }
                let selected = target.selection
                if pairedPunctuationEnabled, spelling.isEmpty, activeTail == nil,
                   selected.length == 0, selected.location >= 0,
                   selected.location < NSNotFound - closing.utf16.count,
                   target.containsText(closing, in: NSRange(location: selected.location, length: closing.utf16.count)) == true {
                    return closing
                }
                let activeMark = converted + spelling + (activeTail?.text ?? "")
                let before = target.anchor(composing: !activeMark.isEmpty, markedText: activeMark,
                                           caret: converted.utf16.count + caret)?.before
                return PinyinEngine.punctuation(for: text, preceding: before)
            }
            return PinyinEngine.punctuation(for: text, preceding: nil) ?? (PairedPunctuation.recognizes(text) ? text : nil)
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
            let paired = PairedPunctuation.recognizes(symbol) && pairedPunctuationEnabled ? symbol : nil
            finish(converted + prefix + symbol, target, learning: confirmed, pairedSymbol: paired)
            return true
        }
        if !spelling.isEmpty { finish(rawInput, target) }
        if punctuationTail != nil, plainText { finish(keyText, target); return true }
        if punctuationTail != nil { flushTail(in: target, preserveSelection: true) }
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

    @discardableResult
    func gestureKey(_ chord: String, pressed: Bool, target: CompositionTarget) -> Bool {
        if !pressed { return gestureRecognizer.up(chord) }
        let byGesture = settings.gestureActions(for: chord)
        guard !byGesture.isEmpty, target.allowsAssistance else { return false }
        let selection = target.selection, marked = target.marked
        var startedHeldRecording = false
        gestureRecognizer.down(chord, actions: byGesture, cancelHeldRecording: { [weak self] in
            if startedHeldRecording, self?.recording == true { self?.reset() }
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
        if recording { reset() }
    }

    func openActionMenu(_ target: CompositionTarget, triggerChord: String? = nil) -> Bool {
        if let triggerChord, actionMenu.handlePreviewShortcut(triggerChord, in: target) { return true }
        guard phase == .idle || phase == .english, target.allowsAssistance else { return false }
        englishCounter.finish()
        flushTail(in: target, preserveSelection: true)
        clearAssistance()
        actionMenu.open(in: target)
        return true
    }

    func toggleInputMode(_ target: CompositionTarget) -> Bool {
        if let key = settings.modeToggleKey, actionMenu.handlePreviewShortcut(key.chord, in: target) { return true }
        guard ShortcutAction.toggleEnglish.phases.contains(phase) else { return false }
        let savedTail = punctuationTail.flatMap { $0.matches(target) ? $0 : nil }
        if !spelling.isEmpty { finish(rawInput, target) }
        reset(keepingEdits: true)
        punctuationTail = savedTail
        inputMode = english ? .chinese : .english
        flash(english ? "英" : "中", target)
        return true
    }

    private func perform(_ action: ShortcutAction, _ target: CompositionTarget) -> Bool {
        switch action {
        case .toggleEnglish: return toggleInputMode(target)
        case .commit: choose(selectedSlot, target)
        case .candidate(let n):
            if !expanded {
                choose(n - 1, target)
            } else if n <= columns {
                choose(selectedSlot / columns * columns + n - 1, target)
            }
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
        target.mark(converted + spelling, caret: converted.utf16.count + caret, tail: punctuationTail?.text ?? "")
        show(target)
    }

    private func show(_ target: CompositionTarget) {
        let candidates = pageWords
        candidateTarget = candidates.isEmpty ? nil : target
        guard !candidates.isEmpty || detail != nil else { panel?.dismiss(); return }
        let (rect, level) = target.placement(caret: converted.utf16.count + caret)
        if panel == nil { panel = CandidateWindow() }
        let style: CandidateDetailStyle = recording ? .dictation : (aiRound && detail != nil ? .aiSuggestion : .plain)
        let annotations: [String?]? = {
            let all = engine.candidateAnnotations
            guard !all.isEmpty, candidates.startIndex < all.endIndex else { return nil }
            let end = min(candidates.endIndex, all.endIndex)
            let slice = Array(all[candidates.startIndex..<end])
            return slice.contains(where: { $0 != nil }) ? slice : nil
        }()
        let labels: [String]? = inVMode ? Array(repeating: "", count: candidates.count) : nil
        panel?.show(words: candidates, at: rect, clientLevel: level, target: target, settings: settings, detail: detail,
                    labels: labels, annotations: annotations, detailStyle: style,
                    expandedColumns: expanded ? engine.candidateSettings.pageSize : nil,
                    selectedSlot: selectedSlot, onHover: { [weak self] in self?.selectedSlot = $0 }) { [weak self] slot in
            guard let self, !self.spelling.isEmpty else { return }
            self.choose(slot, target)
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
        detail = nil
        anchor = nil
        activeTarget = nil
        if let target, sameClient, !spelling.isEmpty, target.allowsAssistance {
            let mark = target.marked
            if (mark.location != NSNotFound && mark.length > 0) || previousAnchor?.marked.location == NSNotFound {
                let changed = engine.currentSettings.map { $0 != engine.candidateSettings } ?? false
                if changed { reloadWords() }
                show(target)
                if changed, let previousAnchor, previousAnchor == suggestionAnchor(target) {
                    scheduleSuggestion(target, manual: false)
                }
                return
            }
        }
        panel?.dismiss()
        candidateTarget = nil
    }

    func reset(keepingEdits: Bool = false) {
        punctuationTail = nil
        actionMenu.close()
        if !keepingEdits { actionMenu.forgetEdits() }
        englishCounter.cancel()
        clearAssistance()
        initialContext = nil
        compositionOrigin = nil
        selectingPrefix = false
        expanded = false
        loadedAllCandidates = false
        spelling = ""; segments.removeAll(); caret = 0; page = 0; words = []
    }

    func end(client: CompositionTarget, commit: Bool) {
        if let tail = punctuationTail, tail.matches(client) {
            let prefix = commit ? converted + spelling : ""
            reset(keepingEdits: commit)
            client.insert(prefix + tail.text)
            return
        }
        cancelGestures()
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
        if spelling.isEmpty { flushTail(in: target, preserveSelection: false) }
        cancelGestures()
        if !spelling.isEmpty { end(client: target, commit: false) }
        else { reset(keepingEdits: true) }
        actionMenu.forgetEdits(keepingCorrection: true)
    }

    private func flushTail(in target: CompositionTarget, preserveSelection: Bool) {
        guard let tail = punctuationTail else { return }
        punctuationTail = nil
        guard tail.matches(target) else { return }
        let before = target.selection
        target.insert(tail.text)
        guard preserveSelection, case .system(let host) = target, before.length == 0,
              before.location >= 0, before.location < NSNotFound - tail.text.utf16.count,
              target.selection == NSRange(location: before.location + tail.text.utf16.count, length: 0),
              target.containsText(tail.text, in: NSRange(location: before.location, length: tail.text.utf16.count)) == true
        else { return }
        host.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: before)
        target.insert("")
    }

    private var pairedPunctuationEnabled: Bool { (try? engine.lexicon?.pairedPunctuationEnabled()) ?? true }

    private func finish(_ text: String, _ target: CompositionTarget, learning word: String? = nil, pairedSymbol: String? = nil) {
        let spelling = rawInput
        let clearingMark = text.isEmpty
        let inline = converted + self.spelling
        let inlineCaret = converted.utf16.count + caret
        let origin = compositionOrigin ?? (target.allowsAssistance ? target.selection.location : NSNotFound)
        var tail = punctuationTail.flatMap { $0.matches(target) ? $0 : nil }
        reset(keepingEdits: true)
        let inserted: String
        if let pairedSymbol {
            inserted = target.insertPunctuation(pairedSymbol, prefix: String(text.dropLast(pairedSymbol.count)),
                                                preedit: inline, caret: inlineCaret, tail: &tail)
        } else if let pending = tail {
            if !text.isEmpty { target.insert(text) }
            target.mark("", caret: 0, tail: pending.text)
            inserted = text
        } else {
            if clearingMark { target.mark("", caret: 0) }
            target.insert(text)
            inserted = text
        }
        punctuationTail = tail
        if !clearingMark, target.allowsAssistance {
            actionMenu.noteInsertion(inserted, at: origin, in: target)
            statistics?.record(text: inserted)
            if let word { engine.recordConfirmedWord(spelling: spelling, text: word) }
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

    private func matchesAnchor(_ target: CompositionTarget) -> Bool {
        guard let anchor, target.allowsAssistance else { return false }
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
        return target.anchor(composing: true, markedText: converted + spelling + (punctuationTail?.text ?? ""),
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
                    || ((self.suggestion != nil || self.recording) && !self.matchesAnchor(target)) {
                    self.clearAssistance(keepingCandidatesIn: target)
                }
            }
        }
    }
}

private extension PinyinComposition {
    func scheduleSuggestion(_ target: CompositionTarget, manual: Bool, alreadyShown: Bool = false) {
        guard !spelling.isEmpty, let policy = try? aiSettings.configuration(), target.allowsAssistance,
              !manual || policy.manualEnabled else { return }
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
        if manual, aiRound, (requestingSuggestion || detail != nil), matchesAnchor(target) { return }
        version &+= 1
        let ticket = version
        work?.cancel()
        watch?.invalidate()
        aiRound = true; aiRoundManual = keepManual; requestingSuggestion = false; suggestion = nil; detail = nil
        guard let snapshot = suggestionAnchor(target) else {
            clearAssistance(); show(target); return
        }
        anchor = snapshot
        watchPosition(target)
        if !alreadyShown { show(target) }
        let delay = manual ? 0 : policy.delay
        work = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard let self, !Task.isCancelled, self.version == ticket else { return }
            guard self.matchesAnchor(target) else { self.clearAssistance(keepingCandidatesIn: target); return }
            let candidates: [String] = self.selectingPrefix ? [] : Array(self.words.indices.lazy.compactMap { index -> String? in
                !self.engine.isEmoji(at: index) && self.engine.remainder(after: index) == "" ? self.words[index] : nil
            }.prefix(12))
            self.requestingSuggestion = true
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
                                                              before: snapshot.before + self.converted,
                                                              after: snapshot.after, candidates: candidates,
                                                              fuzzyGroups: self.engine.candidateFuzzyGroups)
                guard !Task.isCancelled, self.version == ticket else { return }
                guard self.matchesAnchor(target) else { self.clearAssistance(keepingCandidatesIn: target); return }
                let candidate = self.converted + selected
                self.suggestion = candidate
                self.detail = "AI   " + candidate + "   [" + self.settings.label(for: .acceptSuggestion) + "]"
                self.show(target)
            } catch {
                guard !Task.isCancelled, self.version == ticket else { return }
                guard self.matchesAnchor(target) else { self.clearAssistance(keepingCandidatesIn: target); return }
                self.clearAssistance()
                self.flash(error.localizedDescription, target)
            }
        }
    }

    func startRecording(_ target: CompositionTarget, held: Bool) {
        guard target.allowsAssistance else { return }
        guard let snapshot = target.anchor(includeSelected: true) else { flash("未检测到光标位置，请先点击输入框后再听写。", target); return }
        reset()
        anchor = snapshot
        let ticket = version
        dictation = .listening
        if case .system = target {
            dictationPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            dictationField = target.focusedElement
        }
        detail = "正在准备听写…"
        watchPosition(target)
        show(target)
        voice.start { [weak self] event in
            guard let self, self.version == ticket else { return }
            guard self.matchesAnchor(target) else { self.reset(); return }
            switch event {
            case .recording, .partial:
                guard case .listening = self.dictation else { return }
                var text = "正在听写…"
                if case let .partial(part) = event { text = part }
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
                self.detail = text + (held ? "　松开上屏" : "　再次触发听写上屏")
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
            guard matchesAnchor(target) else { reset(); return }
            detail = "正在整理听写文字…"
            show(target)
        case .finalBeforeRelease(let text):
            commitDictation(text, to: target)
        case .waitingForResult: break
        }
    }

    func commitDictation(_ text: String, to target: CompositionTarget) {
        guard let range = anchor?.selection, matchesAnchor(target) else { reset(); return }
        reset()
        guard !text.isEmpty else { return }
        target.insert(text)
        statistics?.record(text: text)
        if (try? aiSettings.configuration())?.isConfigured == true {
            actionMenu.polishDictation(text, at: range.location, in: target)
        }
    }
}
