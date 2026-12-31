import AppKit
import Carbon
import CoreText
import OSLog

/// Shared by all IMK clients in this process. Never persisted.
@MainActor
enum TemporaryPrivacyMode {
    static let changed = Notification.Name("AIMETemporaryPrivacyModeChanged")
    static var enabled = false {
        didSet {
            if oldValue != enabled {
                if enabled {
                    InputPerformance.setEnabled(false)
                    TerminalEdits.shared.invalidate()
                }
                NotificationCenter.default.post(name: changed, object: nil)
            }
        }
    }
}

@MainActor
final class PinyinComposition {
    private let contextLog = Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "ai-context")
    private var preedit = CompositionBridge()
    // A final Rust choice leaves the session intact. Retain it for one
    // correction, including the original shuangpin keys and segment stack.
    private struct CommittedInput {
        let session: CompositionBridge
        let text: String
        let range: NSRange
        let scheme: PinyinScheme
        let initial: InputAnchor?
    }
    private var reopenable: CommittedInput?
    private var reselecting = false
    private var spelling: String { preedit.spelling }
    private var converted: String { preedit.converted }
    private var rawInput: String { preedit.rawInput }
    private var caret: Int { preedit.caret }
    private var selectingPrefix: Bool { preedit.selectingPrefix }
    /// The selected text a reconversion replaced. Cancelling the composition puts it back.
    private var reconverting: String?
    /// Longest selection a reconversion accepts, in characters.
    static let reconvertLimit = 32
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
    private var candidateUndo: PinyinLexicon.CandidateChange?
    private let engine: PinyinEngine
    private let settings: ShortcutSettings
    private let aiSettings: AISettings
    private let service: AIService
    private let voice: Dictating
    private var panel: CandidateWindow?
    private var inlinePanel: InlinePredictionPanel?
    // A spare has never had a client or text. Never recycle a used window
    // across clients or pay the AppKit initialization cost per inactive field.
    private static var spare: CandidateWindow?
    // Let Core Text resolve the Chinese fallback once while AppKit creates the first panel.
    private static let warmTextLayout: Void = DispatchQueue.global(qos: .userInitiated).async {
        guard let font = CTFontCreateUIFontForLanguage(.system, 15, nil) else { return }
        let text = NSAttributedString(string: "中", attributes: [.font: font])
        _ = CTLineCreateWithAttributedString(text)
    }

    func preparePanel() {
        guard panel == nil, Self.spare == nil, !english, !isPrivate else { return }
        _ = Self.warmTextLayout
        // Create the hidden backing window here so ordering the first page doesn't block on it.
        let spare = CandidateWindow(deferCreation: false)
        spare.prepareForTyping(pageSize: engine.candidateSettings.pageSize)
        Self.spare = spare
    }

    private func takePanel() -> CandidateWindow {
        _ = Self.warmTextLayout
        defer { Self.spare = nil }
        return Self.spare ?? CandidateWindow()
    }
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
    private var localSentences = LocalSentenceSchedule()
    private var detail: String?
    private var suggestion: String?
    private var localSuggestion = false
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
        let context: String
        let before: String?
        let after: String?
        var following: String { String(source.original.dropFirst(original.count)) }
        var replacement: String { corrected + source.original.dropFirst(original.count) }
    }
    private var acceptedFollowup: (target: CompositionTarget, correction: FollowupCorrection)?
    // Leading IP digits pass through unchanged. Only their count and host
    // are needed to recognize the first dot, including in private fields.
    private var leadingDigits: (target: CompositionTarget, count: Int)?

    // The editor owns Undo. Only withdraw this acceptance when the same
    // host shows the original at the original caret on the next edit.
    private func checkFollowupUndo(in target: CompositionTarget) {
        guard let accepted = acceptedFollowup else { return }
        acceptedFollowup = nil
        let correction = accepted.correction
        guard !isPrivate, accepted.target.isSameClient(as: target), target.allowsAssistance,
              target.isCurrent(correction.source), !isPrivate else { return }
        try? engine.lexicon?.recordFollowup(context: correction.context, following: correction.following,
                                           term: correction.corrected, undo: true)
    }
    private var recentWords = [RecentWord]()
    private var followup: FollowupCorrection?
    // A visible partial menu is interactive while more results arrive. Keep
    // its producer separate from the deferred insertion of a numbered choice.
    private var postCommitWork: Task<Void, Never>?
    private var predictionSettings: PinyinCandidateSettings?
    private var predicting: Bool { predictionSettings != nil }
    private var floatingPrediction = false
    private static let predictionLog = Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "inline")
    private(set) static var inlineStatus = "尚未尝试"
    private var pendingPrediction: String?
    private var predictionField: AXUIElement?
    private var predictionCaret: NSRect?
    // Retain only our own commits when the client supplies an offset but no surrounding text.
    private struct Draft {
        let client: ObjectIdentifier
        let pid: pid_t?
        var field: AXUIElement?
        var identity: CompositionTarget.DraftIdentity?
        var end: Int
        var text: String

        func matches(_ target: CompositionTarget, at offset: Int) -> Bool {
            guard case .system(let host) = target else { return false }
            return client == ObjectIdentifier(host as AnyObject) && end == offset &&
                pid == NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
    }
    private var draft: Draft?
    private var draftExpiry: Task<Void, Never>?
    // Some clients report absolute offsets but cannot read text. Only clients without
    // either capability need an IMK preedit to prevent the key reaching the application.
    private var screenOnlyPrediction: Bool { predictionCaret != nil && anchor?.selection.location == 0 }
    private var clearNavigationMark: (() -> Void)?
    /// The client still showing the invisible navigation preedit after its queued cleanup declined to run.
    private var pendingNavigationMark: CompositionTarget?
    /// The last text this composition inserted and where it ended, to learn which word the user writes next.
    private var lastCommit: (text: String, end: Int, target: CompositionTarget)?
    private var anchor: InputAnchor?
    private var startingClient: CompositionTarget?
    private var checkingFinish: (target: CompositionTarget, letters: [NSEvent])?
    private var initialContext: (target: CompositionTarget, anchor: InputAnchor)?
    /// The client's window level, asked once per composition instead of on every keystroke.
    private var clientLevel: (target: CompositionTarget, level: Int)?
    private let gestureRecognizer = ShortcutGestureRecognizer()
    private let actionMenu: EditorActionMenu
    private let statistics: UsageStatistics?
    private let englishCounter = EnglishInputCounter()
    private var initialSelection: NSRange?
    private var lastInline: (text: String, caret: Int)?
    private enum DictationState {
        case listening(hint: String?, partialLength: Int = 0), waitingForResult, finalBeforeRelease(String, hint: String)
        case polishing(String)

        var style: CandidateDetailStyle {
            switch self {
            case .listening(let hint, let length): return .dictation(hint: hint, partialLength: length)
            case .waitingForResult, .polishing: return .dictation(hint: nil)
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
    private var recordingID = UUID()
    private var recordingDomains = Set<PinyinDomain>()
    private var clipboardVersion = 0
    /// A dictation whose input position went away: its result goes to the clipboard instead of the document.
    private var orphanTicket: Int?
    private var orphanText = ""
    private var orphanWork = [UUID: Task<Void, Never>]()
    private var noticePanel: CandidateWindow?
    private var noticeTicket = 0
    private var observer: NSObjectProtocol?
    private var trimObserver: NSObjectProtocol?
    private var privacyObserver: NSObjectProtocol?
    var indexStatus: String { engine.lexicon?.indexStatus ?? "个人词库未连接" }
    // Turning privacy off cannot publish or learn an unfinished private spelling.
    private var privatePreedit = false
    private var isPrivate: Bool { privatePreedit || TemporaryPrivacyMode.enabled }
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
            session.localOnly = { TemporaryPrivacyMode.enabled }
            self.voice = session
        }
        actionMenu = EditorActionMenu(settings: settings, service: service, engine: engine, pasteboard: actionPasteboard,
                                      actions: AIActionStore(databaseURL: aiSettings.databaseURL))
        englishCounter.didInsert = { [weak actionMenu] text, range, client in
            actionMenu?.noteInsertion(text, at: range.location, in: client)
        }
        statistics = engine.settingsDatabaseURL.map { UsageStatistics(databaseURL: $0) }
        trimObserver = NotificationCenter.default.addObserver(forName: InputCacheMaintenance.trim, object: nil, queue: .main) { [weak self] note in
            let level = note.object as? InputCacheMaintenance.Level ?? .idle
            MainActor.assumeIsolated {
                guard let self else { return }
                Self.spare = nil
                self.draft = nil
                self.engine.lexicon?.trimCaches(critical: level == .critical)
                if level != .idle { self.engine.trimReadings(critical: level == .critical) }
                if self.spelling.isEmpty { self.localSentences = LocalSentenceSchedule() }
            }
        }
        privacyObserver = NotificationCenter.default.addObserver(forName: TemporaryPrivacyMode.changed,
                                                                 object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.privacyChanged() }
        }
        if let path = engine.settingsDatabaseURL?.path {
            pageObserver = DistributedNotificationCenter.default().addObserver(
                forName: .pinyinCandidateSettingsChanged, object: path, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.recentWords.isEmpty, self.engine.currentSettings?.followupCorrectionEnabled != true {
                        self.recentWords.removeAll()
                    }
                    self.draft = nil
                    if self.predicting, self.engine.currentSettings != self.predictionSettings {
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
        if let trimObserver { NotificationCenter.default.removeObserver(trimObserver) }
        if let privacyObserver { NotificationCenter.default.removeObserver(privacyObserver) }
        work?.cancel()
        postCommitWork?.cancel()
        draftExpiry?.cancel()
        watch?.invalidate()
        inlinePanel?.dismiss()
        voice.cancel()
    }

    private func privacyChanged() {
        draft = nil
        Self.inlineStatus = "尚未尝试"
        DictationHistory.shared.begin(nil)
        engine.lexicon?.domainOverrides = DomainOverrides()
        let client = candidateTarget
        privatePreedit = !spelling.isEmpty
        clearAssistance()
        gestureRecognizer.cancel()
        actionMenu.close()
        actionMenu.forgetEdits()
        englishCounter.cancel()
        initialContext = nil
        initialSelection = nil
        lastInline = nil
        localSentences = LocalSentenceSchedule()
        candidateUndo = nil
        reopenable = nil
        recentWords.removeAll()
        lastCommit = nil
        for task in orphanWork.values { task.cancel() }
        orphanWork.removeAll()
        if orphanTicket != nil {
            orphanTicket = nil
            voice.cancel()
        }
        orphanText = ""
        dictationText = ""
        dictationTarget = nil
        noticeTicket &+= 1
        noticePanel?.dismiss()
        if privatePreedit {
            reloadWords()
            if let client { show(client) }
        }
    }

    private var phase: InputPhase {
        if recording { return .recording }
        if english { return .english }
        if aiRound { return .suggesting }
        return spelling.isEmpty ? .idle : .composing
    }

    // Freeze the active vocabulary for this composition, including paging,
    // reordering and selection while a browser focus probe is pending.
    func applyDomainOverrides(_ overrides: DomainOverrides) {
        guard spelling.isEmpty, !recording, !actionMenu.isVisible else { return }
        engine.lexicon?.domainOverrides = isPrivate ? DomainOverrides() : overrides
    }

    func applyInputMode(_ mode: AppInputMode, client target: CompositionTarget, whenIdle: Bool = false) {
        guard mode != inputMode else { return }
        // A browser focus update may arrive after the editor has already begun composing.
        if whenIdle && (!spelling.isEmpty || recording || actionMenu.isVisible) { return }
        end(client: target, commit: false)
        draft = nil
        inputMode = mode
    }

    func handle(_ event: NSEvent, client target: CompositionTarget, terminalMenuActive: Bool = false,
                probeReads: CompositionTarget.KeyReads? = nil) -> Bool {
        if probeReads == nil { CompositionTarget.KeyReads.invalidate() }
        // Carbon delivers both edges except for Shift-Tab, which must still navigate other fields.
        if case .trial = target {
            if event.type == .keyUp { return gestureRecognizer.releaseKey(code: event.keyCode) }
            if event.type == .keyDown, !event.isARepeat {
                let chord = ShortcutKey.chord(code: Int(event.keyCode), modifiers: event.modifierFlags)
                if gestureKey(chord, pressed: true, target: target) { return true }
            }
        } else if event.type == .keyDown, event.keyCode == kVK_Tab, !event.isARepeat, !terminalMenuActive,
                  event.modifierFlags.intersection([.control, .command, .option, .shift, .function]) == .shift,
                  handleCompletionTab(shifted: true, in: target) {
            return true
        }
        guard event.type == .keyDown else { return false }
        // IMK can deliver the next spelling while the previous one is checking its selection.
        if checkingFinish?.target.isSameClient(as: target) == true, !english,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty, isLetter(event.characters ?? "") {
            checkingFinish?.letters.append(event)
            return true
        }
        if acceptedFollowup != nil {
            if event.keyCode == kVK_ANSI_Z && event.modifierFlags.contains(.command) {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(75))
                    self?.checkFollowupUndo(in: target)
                }
            } else { checkFollowupUndo(in: target) }
        }
        reopenable = nil
        if recording, event.keyCode == kVK_Escape {
            // Esc is the explicit way to discard a dictation.
            reset()
            gestureRecognizer.cancel()
            return true
        }
        cancelGestures()
        // ZLE edits a private buffer while filtering its menu. A delayed
        // selectedRange query here can block the reply to that same shell.
        let reads = probeReads ?? (english && !terminalMenuActive && englishCounter.hasPendingEdit
            ? CompositionTarget.KeyReads(target) : nil)
        if terminalMenuActive { englishCounter.cancel() }
        else { englishCounter.finish(using: reads) }
        if let owner = activeTarget ?? candidateTarget,
           !owner.isSameClient(as: target) || (activeTarget != nil && !target.allowsAssistance) {
            reset()
        }
        // A second key can arrive before the queued IMK cleanup runs.
        clearNavigationMark?()
        flushNavigationMark(in: target)
        let text = event.characters ?? ""
        let modifiers = event.modifierFlags.intersection([.control, .command, .option, .shift])
        let noModifiers = modifiers.isEmpty
        let plainOrShift = noModifiers || modifiers == .shift
        if let startingClient {
            self.startingClient = nil
            if !startingClient.isSameClient(as: target) {
                reset()
            } else if !plainOrShift || !isLetter(text) {
                // An immediate selection key needs the first menu before the context query returns.
                update(target)
            }
        }
        if predicting, handlePrediction(event, plain: noModifiers, in: target) { return true }
        if spelling.isEmpty, !isLetter(text) || !plainOrShift {
            recentWords.removeAll()
            let ticket = version
            if noModifiers, event.keyCode == kVK_Delete, var previous = draft,
               let last = previous.text.last, previous.matches(target, at: previous.end),
               !isPrivate, target.allowsAssistance, target.selection == NSRange(location: previous.end, length: 0),
               version == ticket, target.length == previous.end, version == ticket, !isPrivate {
                // Provisional until the next document-end check confirms the exact UTF-16 delta.
                previous.end -= last.utf16.count
                previous.text.removeLast()
                previous.identity = nil
                draft = previous.text.isEmpty ? nil : previous
            } else if version == ticket {
                draft = nil
            }
        }
        if !english, !recording, !actionMenu.isVisible, !preedit.hasSegments, caret > 0, plainOrShift,
           InputExpansions.acceptsVModeCharacter(text, currentSpelling: spelling), !engine.scheme.isShuangpin,
           preedit.insert(text) {
            update(target)
            return true
        }
        let action = settings.action(for: event, phase: phase)
        if actionMenu.handle(event, target: target) { return true }
        let digits = leadingDigits
        leadingDigits = nil
        if !english, !recording, spelling.isEmpty, noModifiers, action == nil, text.utf8.count == 1 {
            let count = digits?.target.isSameClient(as: target) == true ? digits?.count ?? 0 : 0
            if text.first?.isNumber == true {
                leadingDigits = (target, min(count + 1, 4))
            } else if text == ".", (1...3).contains(count), !engine.scheme.isShuangpin, preedit.insert(text) {
                update(target)
                return true
            }
        }
        if !english, !recording, !expanded, !selectingPrefix, page == 0, selectedSlot == 0,
           !preedit.hasSegments, plainOrShift, !isLetter(text), caret == spelling.utf8.count {
            if text == " ", !engine.candidateSettings.scheme.isShuangpin,
               (modifiers == .shift && action == nil && InputExpansions.commands.contains(spelling))
                || (spelling.contains(" ") && (action == nil || action == .commit)),
               preedit.insertCommandSpace() {
                update(target)
                return true
            }
            let number = noModifiers && text.utf8.count == 1 && text.first?.isNumber == true
            let ordinaryKey = action == nil || (number && action == .candidate(Int(text) ?? -1))
                || (text == "-" && action == .previousPage)
                || (text == "=" && action == .nextPage)
            if ordinaryKey, engine.acceptsTechnicalKey(text, after: spelling)
                || (number && !spelling.isEmpty && engine.acceptsNameDigit(text, after: spelling)),
               preedit.insert(text) {
                update(target)
                return true
            }
        }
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
            // A nested key may have armed a newer edit while finish() was reading this client.
            if !isPrivate, !terminalMenuActive, !englishCounter.hasPendingEdit, let statistics {
                englishCounter.expect(event, in: target, statistics: statistics, using: reads)
            }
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
                        moveCaret(left: left, byCharacter: inVMode || engine.technicalInput)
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
        let firstKey = spelling.isEmpty
        if isLetter(text) || (text == "'" && !firstKey) || (text == ";" && engine.scheme.usesSemicolon && caret > 0),
           preedit.insert(text) {
            if firstKey {
                // Record the key before asking IMK for context. The host may send the next key synchronously.
                let ticket = presentation
                startingClient = target
                defer { startingClient = nil }
                if needsInitialAnchor {
                    let start = initialAnchor(target, using: reads)
                    guard ticket == presentation else { return true }
                    if let start {
                        initialContext = (target, start)
                        initialSelection = start.selection
                    }
                } else if !isPrivate, target.allowsAssistance {
                    let selection = reads?.selection(in: target) ?? target.selection
                    guard ticket == presentation else { return true }
                    if selection.location != NSNotFound { initialSelection = selection }
                }
            }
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
                    guard let rest = select(index, in: target) else { return true }
                    if preedit.choose(chosen, remainder: rest) == .commit {
                        finish(converted + chosen, target, learning: nil)
                    } else {
                        update(target)
                    }
                    return true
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
        let shown = presentation
        let matchedSymbol: String? = {
            if text == "\"" || text == "'" {
                let inline = converted + spelling
                let before = isPrivate ? nil : target.anchor(composing: !inline.isEmpty, markedText: inline,
                                           caret: converted.utf16.count + caret)?.before
                return PinyinEngine.punctuation(for: text, preceding: before)
            }
            return PinyinEngine.punctuation(for: text, preceding: nil) ?? (text == "{" || text == "}" ? text : nil)
        }()
        if let symbol = matchedSymbol {
            guard presentation == shown else { return true }
            if refreshCandidatesIfChanged(target) { return true }
            var prefix = spelling
            var confirmed: String?
            let index = page + selectedSlot
            let learn = !engine.isNonLearning(at: index)
            if words.indices.contains(index) {
                guard let suffix = select(index, in: target),
                      let remainder = preedit.remainderForPunctuation(suffix) else { return true }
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
    private var needsInitialAnchor: Bool {
        guard !isPrivate else { return false }
        let needsAI = (try? aiSettings.configuration()).map {
            $0.sentenceMode.allowsLocal || ($0.sentenceMode.allowsCloud && $0.isConfigured && ($0.manualEnabled || $0.automaticEnabled))
        } ?? false
        return needsAI || (engine.currentSettings?.neuralRerankEnabled ?? engine.candidateSettings.neuralRerankEnabled)
            || canReopenCommit
    }

    private func initialAnchor(_ target: CompositionTarget, using reads: CompositionTarget.KeyReads? = nil) -> InputAnchor? {
        let timing = InputPerformance.start()
        defer { InputPerformance.end(timing, .anchor) }
        // Before marking, only the selection and its surrounding text feed the engine.
        return target.anchor(using: reads, readMarked: false)
    }

    private func reconvertSelection(_ range: NSRange, in target: CompositionTarget) {
        guard let text = target.text(in: range) else {
            flash("无法读取选中的文字。", target)
            return
        }
        guard text.count <= Self.reconvertLimit, text.unicodeScalars.allSatisfy(\.properties.isIdeographic) else {
            flash("反查仅支持 \(Self.reconvertLimit) 字以内的中文。", target)
            return
        }
        guard let keys = engine.spelling(retyping: text), !keys.isEmpty else {
            flash("没有找到「\(text)」的读音。", target)
            return
        }
        englishCounter.finish()
        clearAssistance()
        inputMode = .chinese
        initialSelection = range
        if needsInitialAnchor, let start = initialAnchor(target) { initialContext = (target, start) }
        guard preedit.reconvert(keys) else {
            flash("没有找到「\(text)」的读音。", target)
            return
        }
        reconverting = text
        update(target)
    }

    @discardableResult
    func gestureKey(_ chord: String, pressed: Bool, target: CompositionTarget) -> Bool {
        if !pressed { return gestureRecognizer.up(chord) }
        let byGesture = settings.gestureActions(for: chord)
        guard !byGesture.isEmpty, target.allowsAssistance else { return false }
        if byGesture.values.allSatisfy({ $0 == .completion }) {
            guard let origin = completionOrigin(in: target) else { return false }
            gestureRecognizer.down(chord, actions: byGesture) { [weak self] _, _ in
                guard let self, byGesture[.double] == nil || self.completionOrigin(in: target) == origin else { return }
                self.requestCompletion(at: origin, in: target)
            }
            return true
        }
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
            if action == .reconvert {
                guard !recording, spelling.isEmpty, phase == .idle || phase == .english,
                      selection.location != NSNotFound, selection.length > 0 else { return }
            }
            if action != .reopenCommit { reopenable = nil }
            switch action {
            case .reopenCommit: reopenLastCommit(in: target)
            case .completion:
                if let origin = completionOrigin(in: target) { requestCompletion(at: origin, in: target) }
            case .convert:
                guard !isPrivate else { return }
                if !spelling.isEmpty {
                    if phase == .composing || phase == .suggesting { scheduleSuggestion(target, manual: true) }
                } else if phase == .idle || phase == .english {
                    englishCounter.finish()
                    actionMenu.directConvert(in: target)
                }
            case .menu: _ = openActionMenu(target, triggerChord: chord)
            case .reconvert: reconvertSelection(selection, in: target)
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
    var usesShiftGesture: Bool { settings.usesShiftGesture }

    func cancelShift() { gestureRecognizer.cancelShift() }

    func observeShift(_ event: NSEvent, in target: CompositionTarget) {
        guard usesShiftGesture, gestureRecognizer.consumeShift(event), !recording else { return }
        let chord = ShortcutKey.shift.chord
        let actions = settings.gestureActions(for: chord)
        if actions.values.allSatisfy({ $0 == .completion }) {
            // Shift always passes through. Defer even the caret query until the gesture matches.
            gestureRecognizer.down(chord, actions: actions) { [weak self] _, _ in
                guard let self, let origin = self.completionOrigin(in: target) else { return }
                self.requestCompletion(at: origin, in: target)
            }
            gestureRecognizer.up(chord)
        } else {
            _ = tapGesture(.shift, in: target)
        }
    }

    private func tapGesture(_ key: ShortcutKey, in target: CompositionTarget) -> Bool {
        guard gestureKey(key.chord, pressed: true, target: target) else { return false }
        gestureRecognizer.up(key.chord)
        return true
    }

    private var canReopenCommit: Bool {
        settings.gestures(for: .reopenCommit).contains { !$0.key.chord.isEmpty }
    }

    private func reopenLastCommit(in target: CompositionTarget) {
        guard let saved = reopenable else { return }
        reopenable = nil
        let ticket = version
        // recentSource checks the actual text, same storage/AX focus and caret.
        // The run may contain several words, only replace its final commit.
        guard !isPrivate, phase == .idle, !actionMenu.isVisible, !target.hasMarkedText,
              engine.scheme == saved.scheme,
              let run = actionMenu.recentSource(in: target),
              run.range.location <= saved.range.location, NSMaxRange(run.range) == NSMaxRange(saved.range),
              run.original.utf8.suffix(saved.text.utf8.count).elementsEqual(saved.text.utf8),
              target.allowsAssistance, version == ticket, phase == .idle else { return }
        if let initial = saved.initial {
            let live = target.context(around: saved.range)
            guard initial.before.utf8.elementsEqual(live.before.utf8),
                  initial.after.utf8.elementsEqual(live.after.utf8) else { return }
        }
        guard target.selection == run.selection, !target.hasMarkedText, target.allowsAssistance,
              !isPrivate, version == ticket, phase == .idle else { return }
        clearAssistance()
        actionMenu.forgetEdits()
        lastCommit = nil
        preedit = saved.session
        initialSelection = saved.range
        initialContext = saved.initial.map { (target, $0) }
        reconverting = saved.text
        reselecting = true
        reloadWords()
        mark(target, replacing: saved.range)
    }

    func cancelGestures() {
        gestureRecognizer.cancel()
        if recording { releaseDictation() }
    }

    func openActionMenu(_ target: CompositionTarget, triggerChord: String? = nil) -> Bool {
        guard !isPrivate else { return false }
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
        draft = nil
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
        guard mark(target) else { return }
        scheduleSuggestion(target, manual: false, alreadyShown: true)
    }

    private func reloadWords() {
        expanded = false
        page = 0
        selectedSlot = 0
        loadCandidates(expanding: false)
        if !isPrivate, engine.candidateSettings.predictionEnabled, let resources = engine.offlineResources {
            OfflineInput.prewarm(resources: resources)
        }
    }

    private func ensureAllCandidates() {
        guard menu.canExpand else { return }
        loadCandidates(expanding: true)
    }

    private func loadCandidates(expanding: Bool) {
        let timing = InputPerformance.start()
        defer { InputPerformance.end(timing, .candidates) }
        let anchor = isPrivate ? nil : initialContext?.anchor
        menu = engine.menu(for: preedit.candidateInput, context: anchor.map { $0.before + converted } ?? "",
                           following: selectingPrefix ? "" : anchor?.after ?? "", expanding: expanding, reuse: !isPrivate)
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

    @discardableResult
    private func mark(_ target: CompositionTarget, replacing range: NSRange? = nil) -> Bool {
        let timing = InputPerformance.start()
        // setMarkedText can dispatch a newer edit before returning to this handler.
        let shown = presentation
        candidateTarget = target
        let inline = converted + spelling, position = converted.utf16.count + caret
        if initialSelection != nil { lastInline = (inline, position) }
        target.mark(inline, caret: position, replacing: range)
        InputPerformance.end(timing, .mark)
        return shown == presentation && show(target)
    }

    @discardableResult
    private func show(_ target: CompositionTarget) -> Bool {
        let timing = InputPerformance.start()
        defer { InputPerformance.end(timing, .layout) }
        let ticket = version
        // An IMK placement query can synchronously deliver the next page key.
        // A page change need not replace the menu or cancel AI work.
        presentation &+= 1
        let shown = presentation
        let candidates = pageWords
        candidateTarget = candidates.isEmpty && spelling.isEmpty ? nil : target
        guard !candidates.isEmpty || detail != nil || followup != nil else { panel?.dismiss(); return true }
        let known = clientLevel.flatMap { $0.target.isSameClient(as: target) ? $0.level : nil }
        let position = predicting ? 0 : converted.utf16.count + caret
        let (rect, level) = target.placement(caret: position, knownLevel: known, documentStart: initialSelection?.location)
        guard ticket == version, presentation == shown else { return false }
        if known == nil { clientLevel = (target, level) }
        if panel == nil { panel = takePanel() }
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
                    }, onToggleGrid: toggleGrid, onCandidateMenu: { [weak self] slot, text in
                        self?.candidateMenu(slot: slot, text: text, shown: shown, in: target)
                    }, editableSentence: localSuggestion ? suggestion : nil, onSentenceMenu: { [weak self] offset in
                        self?.sentenceMenu(at: offset, shown: shown, in: target)
                    }) { [weak self] slot in
            guard let self, self.presentation == shown else { return }
            if self.predicting {
                // A click is not an IMK key callback, so the host can answer the focus check at once.
                if self.words.indices.contains(self.page + slot) { _ = self.acceptPrediction(self.words[self.page + slot], in: target) }
            } else if !self.spelling.isEmpty { self.choose(slot, target) }
        }
        return ticket == version && presentation == shown
    }

    private func sentenceMenu(at offset: Int, shown: Int, in target: CompositionTarget) -> NSMenu? {
        guard let panel, let sentence = suggestion, localSuggestion, !isPrivate, offset >= converted.count,
              activeTarget?.isSameClient(as: target) == true, matchesAnchor(target), presentation == shown else { return nil }
        let editable = String(sentence.dropFirst(converted.count))
        let groups = engine.sentenceAlternatives(editable, at: offset - converted.count, spelling: spelling)
        guard !groups.isEmpty else { return nil }
        let menu = NSMenu()
        let letters = Array(editable)
        for (range, alternatives) in groups {
            let entry = menu.addItem(withTitle: "修改「" + String(letters[range]) + "」", action: nil, keyEquivalent: "")
            let choices = NSMenu()
            entry.submenu = choices
            for replacement in alternatives {
                choices.addItem(panel.menuItem(replacement) { [weak self] in
                    guard let self, !self.isPrivate, self.localSuggestion, self.suggestion == sentence,
                          self.activeTarget?.isSameClient(as: target) == true, self.matchesAnchor(target),
                          self.presentation == shown else { return }
                    var updated = letters
                    updated.replaceSubrange(range, with: replacement)
                    self.showSentence(String(updated), local: true, in: target)
                })
            }
        }
        return menu
    }

    private func candidateMenu(slot: Int, text: String, shown: Int, in target: CompositionTarget) -> NSMenu? {
        let index = page + slot
        guard !isPrivate, presentation == shown, !predicting, !spelling.isEmpty, let panel, let lexicon = engine.lexicon,
              pageWords.indices.contains(index), words[index] == text, target.allowsAssistance,
              let snapshot = suggestionAnchor(target), presentation == shown,
              engine.currentSettings == engine.candidateSettings,
              let info = engine.candidateInfo(at: index, input: preedit.candidateInput, text: text) else { return nil }

        let menu = NSMenu()
        menu.autoenablesItems = false
        func label(_ title: String) {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
        label("「\(info.entry?.text ?? text)」 · \(info.source)")
        label("编码  \(info.entry?.code ?? preedit.candidateInput)")

        func command(_ title: String, enabled: Bool = true,
                     run: @escaping () throws -> PinyinLexicon.CandidateChange?) {
            menu.addItem(panel.menuItem(title, enabled: enabled) { [weak self] in
                // The menu runs its own event loop. Recheck focus, caret,
                // spelling, page and source before touching the dictionary.
                guard let self, !self.isPrivate, self.presentation == shown, target.allowsAssistance,
                      self.candidateTarget?.isSameClient(as: target) == true,
                      self.suggestionAnchor(target) == snapshot, self.presentation == shown,
                      self.engine.currentSettings == self.engine.candidateSettings,
                      self.engine.candidateInfo(at: index, input: self.preedit.candidateInput, text: text) == info
                else { return }
                do {
                    self.candidateUndo = try run()
                    let wasExpanded = self.expanded
                    if self.aiRound || self.work != nil {
                        self.clearAssistance(keepingCandidatesIn: target, alreadyShown: true)
                    }
                    self.reloadWords()
                    if wasExpanded { self.ensureAllCandidates(); self.expanded = !self.words.isEmpty }
                    self.show(target)
                } catch {
                    self.flash(error.localizedDescription, target)
                }
            })
        }
        if let entry = info.entry, let record = try? lexicon.candidateRecord(entry) {
            if let count = record.uses { label("个人词权重  \(count)") }
            if let count = record.confirmations { label("学习中  \(count) 次") }
            menu.addItem(.separator())
            let pin = record.pinned ? "取消置顶" : (record.uses == nil ? "加入个人词库并置顶" : "置顶")
            command(pin) { try lexicon.editCandidate(record, record.pinned ? .unpin : .pin) }
            command(record.uses == nil ? "加入个人词库并提高权重" : "提高权重") {
                try lexicon.editCandidate(record, .increase)
            }
            command("降低权重", enabled: (record.uses ?? 0) > 0) { try lexicon.editCandidate(record, .decrease) }
            if record.uses != nil || record.confirmations != nil {
                command(record.uses == nil ? "删除学习记录" : "忘记这个个人词") { try lexicon.editCandidate(record, .forget) }
            }
        }
        if let undo = candidateUndo, (try? lexicon.candidateRecord(undo.after.word)) == undo.after {
            menu.addItem(.separator())
            command("撤销对「\(undo.before.word.text)」的修改") {
                try lexicon.undoCandidateEdit(undo)
                return nil
            }
        }
        return menu
    }

    private func select(_ index: Int, in target: CompositionTarget, learningAfter context: String? = nil) -> String? {
        let shown = presentation
        let learning = !isPrivate && target.allowsAssistance
        guard presentation == shown else { return nil }
        let rest = learning ? engine.select(index, learningAfter: context) : engine.remainder(after: index)
        if rest == nil {
            // The displayed word disappeared. Keep the preedit for every selection key, including punctuation.
            engine.endEdits()
            reloadWords()
            show(target)
        }
        return rest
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
        let explicit = (!defaultCommit || index != 0) && !preedit.hasSegments && !selectingPrefix
        let context = explicit ? initialContext?.anchor.before : nil
        guard pageWords.indices.contains(index), let rest = select(index, in: target, learningAfter: context) else { return }
        let value = words[index]
        switch preedit.choose(value, remainder: rest) {
        case .commit:
            // A number, click, explicit segment or reconversion is the user's decision, even for slot 1.
            let reconsider = defaultCommit && index == 0 && !expanded && !selectingPrefix && !preedit.hasSegments
                && reconverting == nil && learn && !isPrivate && target.allowsAssistance
            let alternatives = reconsider ? engine.homophones(for: spelling, in: words) : []
            let confirmed = converted + value
            let repair = explicit && reconverting == nil && learn && !isPrivate
                && engine.confirmsTypo(spelling, term: value)
            finish(confirmed, target, learning: learn ? confirmed : nil, alternatives: alternatives,
                   candidateSelected: true, confirmedRepair: repair)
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
        postCommitWork?.cancel(); postCommitWork = nil
        watch?.invalidate(); watch = nil
        if recording {
            voice.cancel()
            dictationText = ""
            dictationTarget = nil
        }
        dictation = nil
        dictationPID = nil
        dictationField = nil
        aiRound = false
        aiRoundManual = false
        requestingSuggestion = false
        suggestion = nil
        followup = nil
        if predicting {
            predictionSettings = nil
            floatingPrediction = false
            inlinePanel?.dismiss()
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
        engine.endEdits()
        if !keepingEdits { draft = nil }
        startingClient = nil
        checkingFinish = nil
        leadingDigits = nil
        acceptedFollowup = nil
        localSentences = LocalSentenceSchedule()
        reopenable = nil
        reselecting = false
        actionMenu.close()
        recentWords.removeAll()
        if !keepingEdits { actionMenu.forgetEdits() }
        englishCounter.cancel()
        clearAssistance(animateDismissal: animateDismissal)
        initialContext = nil
        clientLevel = nil
        initialSelection = nil
        lastInline = nil
        preedit.reset()
        privatePreedit = false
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
        if let owner = candidateTarget ?? startingClient ?? activeTarget, !owner.isSameClient(as: client) { return }
        // IMK can request a preedit commit while dictation is still waiting for its text.
        // There is nothing inline to commit. Focus loss and the position watcher still cancel it.
        if commit, recording, spelling.isEmpty { return }
        lastCommit = nil
        candidateUndo = nil
        cancelGestures()
        clearNavigationMark = nil
        flushNavigationMark(in: client)
        if commit, spelling.isEmpty {
            // A host may confirm an already committed range when the user selects a word to correct.
            englishCounter.finish()
            clearAssistance()
            return
        }
        if spelling.isEmpty {
            // Resume an unreadable draft only if the editor can prove the same document position.
            let suspended = draft?.identity == nil ? nil : draft
            reset()
            draft = suspended
        } else {
            finish(commit ? (converted + spelling) : "", client, animateDismissal: false)
            if !commit, spelling.isEmpty { actionMenu.forgetEdits() }
        }
    }

    func mouseDown(in target: CompositionTarget) {
        draft = nil
        lastCommit = nil
        cancelGestures()
        clearNavigationMark = nil
        flushNavigationMark(in: target)
        if !spelling.isEmpty { end(client: target, commit: false) }
        else { reset(keepingEdits: true) }
        actionMenu.forgetEdits(keepingCorrection: true)
    }

    var usesCompletionKeys: Bool {
        guard let options = engine.currentSettings else { return false }
        return options.predictionEnabled && options.inlinePredictionEnabled
    }

    func handleCompletionTab(shifted: Bool, in target: CompositionTarget) -> Bool {
        if shifted {
            // IMK may deliver key-down only. Repeats are filtered by both entry points.
            return settings.usesCompletionBacktab && tapGesture(.backtab, in: target)
        }
        guard inlinePanel?.isVisible == true, activeTarget?.isSameClient(as: target) == true else { return false }
        return inlinePanel?.acceptTab?() == true
    }

    private func completionOrigin(in target: CompositionTarget) -> Int? {
        let ticket = version
        guard phase == .idle, !isPrivate, !actionMenu.isVisible, work == nil,
              !TerminalEdits.terminalFocused, target.allowsAssistance,
              usesCompletionKeys,
              settings.key(for: .acceptSuggestion)?.chord.isEmpty == false else { return nil }
        guard let origin = target.completionOffset(), !target.hasMarkedText,
              version == ticket, !isPrivate else { return nil }
        return origin
    }

    private func requestCompletion(at origin: Int, in target: CompositionTarget) {
        clearAssistance()
        recentWords.removeAll()
        reopenable = nil
        schedulePostCommit(after: nil, origin: origin, in: target)
    }

    private func insertionOrigin(of text: String, in target: CompositionTarget, initial: Int?) -> Int {
        let original = initial ?? NSNotFound
        let size = text.utf16.count
        let selection = target.selection
        guard selection.length == 0, selection.location < NSNotFound, selection.location >= size,
              spelling.isEmpty, !isPrivate, target.allowsAssistance else { return original }
        let start = selection.location - size
        guard start != original, target.matchesText(text, in: NSRange(location: start, length: size)) else { return original }
        return start
    }

    private func canFinishWithoutMark(at selection: NSRange, cancelling: Bool, in target: CompositionTarget) -> Bool {
        guard let initialSelection else { return selection.length == 0 }
        if selection == initialSelection { return !cancelling || selection.length == 0 }
        // Some clients move the caret with our inline text but never report a marked range.
        let start = initialSelection.location
        guard selection.length == 0, let lastInline, start >= 0, selection.location >= start,
              selection.location - start == lastInline.caret, !isPrivate else { return false }
        return target.matchesText(lastInline.text, in: NSRange(location: start, length: lastInline.text.utf16.count))
    }

    private func finish(_ text: String, _ target: CompositionTarget, learning word: String? = nil,
                        alternatives: [String] = [], candidateSelected: Bool = false, confirmedRepair: Bool = false,
                        animateDismissal: Bool = true) {
        // An editor can withdraw its mark and select other text before the next key or end notification.
        if !spelling.isEmpty || text.isEmpty {
            let shown = presentation
            checkingFinish = (target, [])
            let selection = target.hasMarkedText || shown != presentation ? nil : target.selection
            guard shown == presentation else { checkingFinish = nil; return }
            if let selection, selection.location != NSNotFound {
                let allowed = canFinishWithoutMark(at: selection, cancelling: text.isEmpty, in: target)
                guard shown == presentation else { checkingFinish = nil; return }
                if !allowed {
                    reset()
                    return
                }
            }
        }
        // Cancelling a reconversion restores the text it replaced.
        let insertion = text.isEmpty ? (reconverting ?? "") : text
        let originalSpelling = word == nil ? "" : rawInput
        let privateInput = isPrivate
        let origin = initialSelection?.location
        let initial = initialContext?.anchor
        let previous = recentWords
        let replacingCommit = reselecting
        var saved: CompositionBridge?
        if candidateSelected, word != nil, !privateInput, text.utf16.count <= 128,
           rawInput.utf8.count <= 512, canReopenCommit {
            saved = preedit
            preedit = CompositionBridge()
        }
        let pending = checkingFinish
        reset(keepingEdits: true, animateDismissal: animateDismissal)
        if let pending, !pending.letters.isEmpty { checkingFinish = pending }
        let insertionTicket = version
        if insertion.isEmpty {
            let shown = presentation
            target.mark("", caret: 0)
            // Only retry hosts that kept the old mark. An empty insert can erase a new selection.
            if shown == presentation, target.hasMarkedText, shown == presentation { target.insert("") }
        } else {
            target.insert(insertion)
        }
        if let pending = checkingFinish {
            checkingFinish = nil
            for event in pending.letters {
                if let owner = candidateTarget, !owner.isSameClient(as: target) { break }
                _ = handle(event, client: target)
            }
        }
        guard !text.isEmpty else { return }
        if case .system(let host) = target, !privateInput {
            let bundle = host.bundleIdentifier()
            TerminalEdits.shared.noteInput(in: bundle?.isEmpty == false ? bundle : NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                           at: ProcessInfo.processInfo.systemUptime)
        }
        let inserted = text
        if !privateInput, !isPrivate, target.allowsAssistance {
            if !replacingCommit { statistics?.record(text: inserted) }
            guard version == insertionTicket, spelling.isEmpty else { return }
            // Reading an uncertain caret before insertText can append the next key to the old spelling.
            let trusted = initial != nil && (origin == 0 || initial?.before.isEmpty == false)
            let origin = trusted ? (origin ?? NSNotFound) : insertionOrigin(of: text, in: target, initial: origin)
            guard version == insertionTicket, spelling.isEmpty, !isPrivate else { return }
            if let saved, origin >= 0, origin < NSNotFound - text.utf16.count {
                reopenable = CommittedInput(session: saved, text: text, range: NSRange(location: origin, length: text.utf16.count),
                                            scheme: engine.candidateSettings.scheme, initial: initial)
            }
            actionMenu.noteInsertion(inserted, at: origin, in: target)
            let adjacent = lastCommit?.end == origin && lastCommit?.target.isSameClient(as: target) == true
            let learnedAfter = notePredictionHabit(inserted, at: origin, weight: word == inserted ? 1 : 0, in: target)
            if word == inserted, engine.candidateSettings.followupCorrectionEnabled, inserted.count <= 12,
               inserted.unicodeScalars.allSatisfy(\.properties.isIdeographic) {
                if adjacent { recentWords = Array(previous.suffix(2)) }
                recentWords.append(RecentWord(original: inserted, alternatives: alternatives, learnedAfter: learnedAfter))
            }
            if let word {
                if confirmedRepair, word == inserted { try? engine.lexicon?.recordTypo(originalSpelling, term: word) }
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

    private func matchesPredictionInput(_ target: CompositionTarget, allowRounding: Bool = false,
                                        using reads: CompositionTarget.KeyReads? = nil) -> Bool {
        guard let anchor, activeTarget?.isSameClient(as: target) == true, !english, !actionMenu.isVisible,
              !isPrivate, let predictionSettings, engine.currentSettings == predictionSettings else { return false }
        let observed = floatingPrediction
            ? target.completionAnchor(in: predictionField, using: reads)
            : target.anchor(using: reads)
        guard let current = observed else { return false }
        // After a commit, IMK can alternate between an absent and an empty marked range.
        guard current.marked.location == NSNotFound || current.marked.length == 0,
              current.selection == anchor.selection, current.before.utf8.elementsEqual(anchor.before.utf8),
              current.after.utf8.elementsEqual(anchor.after.utf8) else { return false }
        if floatingPrediction {
            guard !TerminalEdits.terminalFocused else { return false }
            if current.before.isEmpty {
                guard let draft, draft.end == current.selection.location,
                      draft.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      draft.identity == target.draftIdentity(in: predictionField) else { return false }
            }
            if let inlinePanel, let placement = inlinePanel.placement {
                return inlinePanel.isVisible && inlinePanel.measure(target, at: current, field: predictionField) == placement
            }
            return true
        }
        guard let predictionCaret else { return true }
        return matchesCaret(target.placement(caret: current.selection.location, knownLevel: 0).0, predictionCaret,
                            allowRounding: allowRounding)
    }

    private func matchesAnchor(_ target: CompositionTarget, inKeyCallback: Bool = false, allowRounding: Bool = false,
                               using reads: CompositionTarget.KeyReads? = nil) -> Bool {
        guard let anchor, target.allowsAssistance else { return false }
        if predicting {
            guard matchesPredictionInput(target, allowRounding: allowRounding, using: reads) else { return false }
            if let predictionField {
                // During a synchronous IMK key event the host may be waiting for our reply.
                return target.focusedElementLookup(timeout: inKeyCallback ? 0.005 : 0.025)
                    .matches(predictionField, allowTransientTimeout: inKeyCallback)
            }
            return true
        }
        if aiRound {
            let conversionMatches = engine.currentSettings?.matchesConversionSettings(engine.candidateSettings) == true
            return conversionMatches && anchor == suggestionAnchor(target, using: reads)
        }
        if recording, case .system = target {
            guard let dictationPID, dictationPID == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
            if let dictationField, !target.focusedElementLookup(timeout: 0.10).matches(dictationField) {
                return false
            }
        }
        return anchor == target.anchor(using: reads, dictating: recording)
    }

    private func suggestionAnchor(_ target: CompositionTarget, using reads: CompositionTarget.KeyReads? = nil) -> InputAnchor? {
        let start = initialContext.flatMap { $0.target.isSameClient(as: target) ? $0.anchor : nil }
        return target.anchor(using: reads, composing: true, markedText: converted + spelling,
                             caret: converted.utf16.count + caret, initial: start)
    }

    #if AIME_CANDIDATE_AUDIT
    func checkPositionNow() { watch?.fire() }
    #endif

    private func watchPosition(_ target: CompositionTarget) {
        activeTarget = target
        watch?.invalidate()
        defer { watch?.tolerance = 0.035 }
        watch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // The terminal's temporary navigation mark is removed just after the key callback.
                guard let self, self.clearNavigationMark == nil else { return }
                let ticket = self.version
                let expected = self.anchor?.selection
                // Discard these reads before the next tick or a user action.
                let reads = CompositionTarget.KeyReads(target)
                if !target.allowsAssistance || (!self.floatingPrediction && expected != nil && expected != reads.selection(in: target))
                    || (self.aiRound && self.suggestion == nil && self.engine.currentSettings?.matchesConversionSettings(self.engine.candidateSettings) != true)
                    || ((self.suggestion != nil || self.recording || self.predicting)
                        && !self.matchesAnchor(target, allowRounding: true, using: reads)) {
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
        if isPrivate {
            reset()
            dictationText = ""
            dictationTarget = nil
            return
        }
        let ticket = version
        let text = dictationText
        // Clearing the state first keeps reset() from cancelling the voice session.
        dictation = nil
        reset()
        switch state {
        case .polishing(let original):
            deliverOrphan(original, polish: false)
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

    private func deliverOrphan(_ raw: String, polish: Bool = true) {
        let target = dictationTarget
        orphanTicket = nil
        orphanText = ""
        dictationTarget = nil
        let text = DictationText.clean(raw)
        guard !isPrivate, !text.isEmpty else { return }
        let recording = recordingID, count = clipboardVersion, domains = recordingDomains
        func handOver(_ result: String) {
            let copied = DictationHistory.shared.handOver(result, original: text, id: recording, unchangedSince: count)
            guard let target else { return }
            let message = copied ? "输入位置已改变，听写内容已复制到剪贴板，可直接粘贴。也可在输入法菜单「最近听写」中找回。"
                                 : "剪贴板已有新内容或已开始新听写。本次结果仅保存在输入法菜单「最近听写」。"
            self.notice(message, near: target)
        }
        guard polish, (try? aiSettings.configuration())?.isConfigured == true else { handOver(text); return }
        // Polish first, so the clipboard and the menu get the same text an insertion would have ended with.
        if let target { notice("输入位置已改变，正在润色听写内容…", near: target) }
        let id = UUID()
        orphanWork[id] = Task { @MainActor in
            defer { orphanWork[id] = nil }
            guard !Task.isCancelled, !isPrivate else { return }
            let polished = await actionMenu.polishBeforeInsertion(text, domains: domains)
            guard !Task.isCancelled, !isPrivate else { return }
            handOver(polished)
        }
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

/// A short history within one composition. Repeating a spelling after
/// backspace is common, but a different split or context must be decoded.
struct LocalSentenceSchedule {
    typealias Parts = [(text: String, literal: Bool)]
    private var recent: [(spelling: String, context: String, parts: Parts, result: String)] = []
    private static let pauseMS = 220
    private var previousKey: TimeInterval?
    private var previousGap: TimeInterval?

    mutating func interval(at time: TimeInterval) -> TimeInterval? {
        defer { previousKey = time }
        guard let previousKey else { return nil }
        let gap = time - previousKey
        guard gap > 0, gap * 1000 < Double(Self.pauseMS) else {
            previousGap = nil
            return nil
        }
        // Alternating hands can produce a short gap followed by a longer one.
        // Average just the last two gaps so a change in pace takes effect quickly.
        defer { previousGap = gap }
        return ((previousGap ?? gap) + gap) / 2
    }

    func delay(for spelling: String, interval: TimeInterval?, complete: @autoclosure () -> Bool) -> Int {
        // This only shortens the debounce. A cache hit still has to pass
        // the live host, model input and selection checks after the pause.
        if recent.contains(where: { $0.spelling == spelling }) { return 8 }
        var wait = spelling.utf8.count >= 16 ? 34 : 20
        // Allow for variation at 8–12 keys/s, with less slack for faster bursts.
        if let interval {
            let gapMS = interval * 1000
            let slackMS = min(65, gapMS * 0.8)
            wait = max(wait, min(Self.pauseMS, Int(gapMS + slackMS)))
        }
        return complete() ? wait : min(Self.pauseMS + 25, wait + 35)
    }

    func cached(_ spelling: String, context: String, parts: Parts) -> String? {
        recent.last {
            $0.spelling == spelling && $0.context == context && $0.parts.elementsEqual(parts, by: ==)
        }?.result
    }

    mutating func remember(_ spelling: String, context: String, parts: Parts, result: String) {
        if recent.count == 8 { recent.removeFirst() }
        recent.append((spelling, context, parts, result))
    }
}

private extension PinyinComposition {
    func localSentence(context: String) async -> String? {
        guard !Task.isCancelled, !inVMode, !selectingPrefix, !engine.isNonLearning(at: 0),
              spelling.utf8.count >= 4, let resources = engine.offlineResources else { return nil }
        let input = spelling, ticket = version
        let parts = engine.sentenceSegments(input)
        guard !parts.isEmpty else { return nil }
        if let cached = localSentences.cached(input, context: context, parts: parts) { return cached }
        let timing = InputPerformance.start()
        defer { InputPerformance.end(timing, .sentence, cancelled: Task.isCancelled) }
        guard let result = await OfflineInput.shared.sentence(resources: resources, context: context,
                                                              parts: parts, syllables: engine.offlineSyllables),
              !Task.isCancelled, version == ticket, input == spelling else { return nil }
        localSentences.remember(input, context: context, parts: parts, result: result)
        return result
    }

    func showSentence(_ selected: String, local: Bool, in target: CompositionTarget) {
        let candidate = converted + selected
        localSuggestion = local
        suggestion = candidate
        detail = (local ? "本机 AI   " : "AI   ") + candidate + "   [" + settings.label(for: .acceptSuggestion) + "]"
        show(target)
    }

    func scheduleLocalSentence(_ target: CompositionTarget) {
        let interval = localSentences.interval(at: ProcessInfo.processInfo.systemUptime)
        guard (4...192).contains(spelling.utf8.count), !selectingPrefix,
              !engine.isNonLearning(at: 0), target.allowsAssistance else { return }
        version &+= 1
        let ticket = version
        activeTarget = target
        work = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, self.version == ticket else { return }
            defer {
                if self.version == ticket {
                    self.work = nil
                    if !self.aiRound { self.anchor = nil; self.activeTarget = nil }
                }
            }
            let delay = self.localSentences.delay(for: self.spelling, interval: interval,
                                                  complete: self.engine.endsOnSyllable(self.spelling))
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            guard !Task.isCancelled, self.version == ticket,
                  self.selectedSlot == 0, self.page == 0, !self.expanded else { return }
            // Read the document only once typing pauses, outside the host's key callback: each read is a
            // round trip to the client, and a burst of keys needs only the last one.
            guard let snapshot = self.suggestionAnchor(target), snapshot.selection.location != NSNotFound,
                  !Task.isCancelled, self.version == ticket else { return }
            self.anchor = snapshot
            let selected = await self.localSentence(context: snapshot.before + self.converted)
            guard !Task.isCancelled, self.version == ticket else { return }
            guard let selected, selected != self.words.first, self.page == 0, self.selectedSlot == 0, !self.expanded,
                  (try? self.aiSettings.configuration())?.sentenceMode.allowsLocal == true,
                  self.engine.currentSettings?.matchesConversionSettings(self.engine.candidateSettings) == true,
                  self.suggestionAnchor(target) == snapshot, !Task.isCancelled, self.version == ticket else { return }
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

    /// Save our commit before awaiting the host. A fast typist may start the next word during that wait.
    private func noteDraft(_ text: String, origin: Int, target: CompositionTarget) {
        guard case .system(let host) = target, origin >= 0, origin < NSNotFound - text.utf16.count else {
            draft = nil
            return
        }
        let previous = draft.flatMap { $0.matches(target, at: origin) ? $0 : nil }
        let tail = String(((previous?.text ?? "") + text).suffix(128))
        draft = Draft(client: ObjectIdentifier(host as AnyObject), pid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      field: previous?.field, identity: nil, end: origin + text.utf16.count, text: tail)
        draftExpiry?.cancel()
        draftExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(300))
            if !Task.isCancelled { self?.draft = nil }
        }
    }

    /// Only a deliberate request may open a floating card. Automatic correction and the
    /// numbered prediction strip still run after a commit.
    func schedulePostCommit(after commit: String?, origin: Int, in target: CompositionTarget, allowEnglish: Bool = false) {
        let options = commit == nil ? (engine.currentSettings ?? engine.candidateSettings) : engine.candidateSettings
        let chinese = commit?.unicodeScalars.last?.properties.isIdeographic == true
        let manual = commit == nil
        let checkEarlier = chinese && options.followupCorrectionEnabled && recentWords.dropLast().contains { !$0.alternatives.isEmpty }
        let text = commit ?? ""
        guard !isPrivate, spelling.isEmpty, !english, !recording, !actionMenu.isVisible,
              origin >= 0, origin < NSNotFound - text.utf16.count,
              manual || chinese || (allowEnglish && !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isLetter }) else { return }
        if let commit {
            if options.inlinePredictionEnabled && options.predictionEnabled && chinese && !TerminalEdits.terminalFocused {
                noteDraft(commit, origin: origin, target: target)
            } else { draft = nil }
        }
        let canPredict = options.predictionEnabled && (manual || !options.inlinePredictionEnabled)
        guard canPredict || checkEarlier else { return }
        let resources = engine.offlineResources
        let ticket = version
        predictionSettings = options
        activeTarget = target
        floatingPrediction = manual
        postCommitWork = Task { @MainActor [weak self] in
            let focus = await CompositionTarget.postCommitFocus {
                guard target.allowsAssistance else { return .unavailable(.invalidUIElement) }
                return target.predictionFocus(inline: manual)
            }
            guard !Task.isCancelled, let self, self.version == ticket, self.predicting else { return }
            defer {
                if manual, !self.isPrivate, !IsSecureEventInputEnabled() {
                    Self.predictionLog.debug("\(Self.inlineStatus, privacy: .public)")
                }
            }
            if case .unavailable = focus {
                if manual { Self.inlineStatus = "无法确认输入框焦点" }
                self.draft = nil
                self.clearAssistance()
                return
            }
            if case .element(let field) = focus { self.predictionField = field }
            var observed: (InputAnchor, NSRect?)?
            if manual {
                Self.inlineStatus = "无法确认光标或正文"
                if TerminalEdits.forClient(target) == nil, self.version == ticket, !self.isPrivate,
                   let snapshot = target.completionAnchor(in: self.predictionField,
                                                          onFailure: { Self.inlineStatus = $0 }),
                   snapshot.selection.location == origin {
                    observed = (snapshot, nil)
                }
            } else {
                observed = await self.committedAnchor(for: text, origin: origin, in: target,
                                                       allowScreenCaret: chinese && canPredict)
            }
            guard !Task.isCancelled, self.version == ticket, self.predicting else { return }
            guard let (snapshot, caret) = observed else { self.clearAssistance(); return }
            self.predictionCaret = caret
            self.anchor = snapshot
            if canPredict {
                var context = caret == nil ? snapshot.before : text
                if manual {
                    Self.inlineStatus = "暂无合适的补全"
                    if context.isEmpty {
                        guard var saved = self.draft, saved.matches(target, at: origin),
                              saved.field == nil || saved.field == self.predictionField else {
                            self.clearAssistance()
                            return
                        }
                        let identity = target.draftIdentity(in: self.predictionField)
                        guard self.version == ticket else { return }
                        guard saved.identity == nil || saved.identity == identity else {
                            self.draft = nil
                            self.clearAssistance()
                            return
                        }
                        saved.identity = identity
                        saved.field = self.predictionField
                        self.draft = saved
                        context = saved.text
                    } else {
                        self.draft = nil
                        context = String(context.suffix(128))
                    }
                }
                let lexicon = chinese || manual ? self.engine.lexicon : nil
                let count = manual ? 1 : options.predictionCount
                var habits = (try? lexicon?.predictionHabits(after: commit ?? context, limit: count)) ?? []
                // Manual completion sees the whole line, but habits were learned against the last commit.
                if manual, habits.isEmpty, let last = self.lastCommit, last.end == origin,
                   last.target.isSameClient(as: target), context != last.text, context.hasSuffix(last.text) {
                    habits = (try? lexicon?.predictionHabits(after: last.text, limit: count)) ?? []
                }
                habits += (try? lexicon?.personalContinuations(after: context, limit: 2)) ?? []
                func fits(_ word: String) -> Bool {
                    guard let next = snapshot.after.first else { return true }
                    return !(next.isPunctuation && word.first == next) && !snapshot.after.hasPrefix(word)
                }
                let personal = OfflineInput.merge(ranked: [], habits: habits, recent: context.suffix(6), limit: count).filter(fits)
                let early = manual ? [] : Array(personal.prefix(max(1, count - 1)))
                if !early.isEmpty, !self.publishPrediction(early, in: target, ticket: ticket) { return }
                let choices: [String]
                if manual, !snapshot.after.isEmpty {
                    let word = await OfflineInput.shared.insertion(resources: resources, context: context,
                                                                   following: snapshot.after, habits: habits)
                    choices = word.map { [$0] } ?? []
                } else if let resources, early.count < count {
                    let result = await OfflineInput.shared.predictions(resources: resources, context: context,
                                                                       limit: count, habits: habits)
                    choices = result.isEmpty ? personal : result
                } else { choices = personal }
                guard !Task.isCancelled, self.version == ticket, self.predicting else { return }
                let extra = choices.filter { !early.contains($0) && fits($0) }
                if !extra.isEmpty {
                    let final = early + extra.prefix(count - early.count)
                    guard self.publishPrediction(final, in: target, ticket: ticket) else { return }
                }
            }
            if checkEarlier, let resources, caret == nil, self.settings.key(for: .acceptSuggestion)?.chord.isEmpty == false,
               let correction = await self.checkRecentWords(self.recentWords, at: snapshot, in: target, resources: resources) {
                guard self.publishPrediction(self.words, correction: correction, in: target, ticket: ticket) else { return }
            }
            guard !Task.isCancelled, self.version == ticket, self.predicting else { return }
            self.postCommitWork = nil
            if self.words.isEmpty, self.followup == nil { self.clearAssistance() }
        }
    }

    private func publishPrediction(_ items: [String], correction: FollowupCorrection? = nil,
                                   in target: CompositionTarget, ticket: Int) -> Bool {
        guard !Task.isCancelled, version == ticket, predicting, work == nil else { return false }
        let valid = matchesAnchor(target)
        // A synchronous host read may re-enter the handler and start a new key.
        guard !Task.isCancelled, version == ticket, predicting, work == nil else { return false }
        guard valid else {
            if floatingPrediction { Self.inlineStatus = "草稿或焦点已变化" }
            clearAssistance()
            return false
        }
        if correction == nil, floatingPrediction {
            guard let first = items.first, let anchor,
                  let key = settings.key(for: .acceptSuggestion), !key.chord.isEmpty else { return true }
            let inline = inlinePanel ?? InlinePredictionPanel()
            inlinePanel = inline
            Self.inlineStatus = "无法定位光标"
            guard let placement = inline.measure(target, at: anchor, field: predictionField,
                                                  onFailure: { Self.inlineStatus = $0 }), version == ticket,
                  predictionCaret == nil || predictionCaret == placement.caret else { return version == ticket }
            Self.inlineStatus = "屏幕空间不足"
            guard let frame = inline.previewFrame(first, shortcut: key.label, at: placement),
                  version == ticket else { return version == ticket }
            let level: Int
            switch target {
            case .system(let client): level = Int(client.windowLevel())
            case .trial(let editor): level = editor.window?.level.rawValue ?? 0
            }
            guard version == ticket else { return false }
            presentation &+= 1
            guard inline.show(at: placement, frame: frame, level: level) else { inline.dismiss(); return true }
            Self.inlineStatus = anchor.after.isEmpty ? "已显示 · 文末" : "已显示 · 文中"
            panel?.dismiss()
            menu = PinyinEngine.Menu([first])
            if case .system = target, key.chord == ShortcutAction.acceptSuggestion.standard.chord,
               AppInputModeSession.isInputSourceSelected(),
               let field = predictionField ?? target.focusedElement(timeout: 0.01) ?? placement.ownerWindow, version == ticket {
                inline.prioritizeTab(in: field) { [weak self] in
                    guard let self, self.version == ticket, self.inlinePanel?.placement != nil,
                          self.work == nil, !self.isPrivate,
                          !TerminalEdits.terminalFocused, AppInputModeSession.isInputSourceSelected(),
                          self.settings.key(for: .acceptSuggestion)?.chord == key.chord else { return false }
                    // Defer IMK reads and insertion until after the event tap returns.
                    return self.choosePrediction(first, in: target)
                }
            }
        } else {
            inlinePanel?.dismiss()
            menu = PinyinEngine.Menu(items)
            followup = correction
            show(target)
        }
        if version == ticket, watch == nil { watchPosition(target) }
        return !Task.isCancelled && version == ticket && predicting && work == nil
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
            let context = String(snapshot.before.dropLast(suffix.count))
            let shortContext = PinyinLexicon.choiceKey(after: context) ?? ""
            let scores = (try? engine.lexicon?.followupScores(context: shortContext, following: following)) ?? [:]
            let known = item.alternatives.filter { (scores[$0] ?? 0) >= 1.5 }
            let corrected: String?
            if known.count == 1 && scores[item.original] == nil {
                corrected = known[0]
            } else {
                corrected = await OfflineInput.shared.followupCorrection(
                    resources: resources, context: context, original: item.original,
                    alternatives: item.alternatives, following: following)
            }
            guard !Task.isCancelled else { return nil }
            guard let corrected else { continue }
            // Replace through the caret in one edit so the host leaves it after the unchanged suffix.
            let range = NSRange(location: start, length: suffix.utf16.count)
            guard target.matchesText(suffix, in: range) else { continue }
            let source = PolishSource(selection: snapshot.selection, range: range, original: suffix)
            let next = recent[index + 1]
            return FollowupCorrection(source: source, original: item.original, corrected: corrected, context: shortContext,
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
                guard !self.isPrivate, target.allowsAssistance, self.engine.currentSettings?.followupCorrectionEnabled == true
                else { self.clearAssistance(); return }
                try? self.engine.lexicon?.recordFollowup(context: correction.context, following: correction.following,
                                                        term: correction.corrected)
                self.acceptedFollowup = (target, correction)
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
        guard work == nil, !words.isEmpty || followup != nil else {
            clearAssistance(animateDismissal: (work != nil || postCommitWork != nil) && startsWord)
            return false
        }
        let key = Int(event.keyCode)
        let inline = inlinePanel?.placement != nil
        // Placement queries may deliver another key before the new panel is visible.
        let correction = followup != nil && panel?.isShowingCorrection == true
        let accept = (correction || inline) && settings.action(for: event, phase: .suggesting) == .acceptSuggestion
        let number = !inline && panel?.isPresenting == true && plain && event.characters?.utf8.count == 1
            ? event.characters.flatMap { Int($0) } : nil
        let pageKey = !inline && (action == .nextPage || (action == .previousPage && expanded))
        let rowKey = expanded && plain && (key == kVK_UpArrow || key == kVK_DownArrow)
        // A pass-through key cannot accept a prediction. Avoid reading the document twice on the next letter.
        if !accept && (plain && key == kVK_Space || (action != .cancel && number == nil && !pageKey && !rowKey)) {
            clearAssistance(animateDismissal: startsWord || (plain && key == kVK_Space))
            return false
        }
        let ticket = version
        let matches = matchesPredictionInput(target, allowRounding: action == .cancel)
        guard version == ticket else { return false }
        guard matches else { clearAssistance(); return false }
        if accept, let followup {
            acceptFollowup(followup, in: target)
            return true
        }
        if accept, inline, let first = words.first {
            return choosePrediction(first, in: target)
        }
        if words.isEmpty {
            let cancel = action == .cancel
            if cancel { recentWords.removeAll() }
            clearAssistance(animateDismissal: cancel || startsWord)
            return cancel
        }
        if let number {
            guard let slot = numberedSlot(number), slot < pageWords.count else { clearAssistance(); return false }
            return choosePrediction(words[page + slot], in: target)
        }

        let screenCaret = screenOnlyPrediction ? predictionCaret : nil
        let field = predictionField
        // Predictions own only the keys that open or move through the grid. On the single row, the previous-page
        // key and the arrow keys keep their usual meaning in the document and close the predictions.
        if action == .cancel {
            recentWords.removeAll()
            clearAssistance(animateDismissal: true)
        } else if pageKey, let action {
            _ = perform(action, target)
        } else if rowKey {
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
        postCommitWork?.cancel(); postCommitWork = nil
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
        let manual = floatingPrediction
        if manual, anchor?.before.isEmpty == true { noteDraft(word, origin: origin, target: target) }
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
        if !manual && continuePredicting && engine.candidateSettings.continuousPredictionEnabled {
            schedulePostCommit(after: word, origin: origin, in: target)
        }
        return true
    }
}

private extension PinyinComposition {
    func scheduleSuggestion(_ target: CompositionTarget, manual: Bool, alreadyShown: Bool = false) {
        guard !isPrivate else { return }
        func clearRound() {
            guard aiRound else { return }
            // update() already marked and displayed the new candidates without the old
            // suggestion. Only a pending indicator or a settings change needs another layout.
            clearAssistance(keepingCandidatesIn: target, alreadyShown: alreadyShown && !requestingSuggestion && detail == nil)
        }
        guard !spelling.isEmpty, !engine.technicalInput, let policy = try? aiSettings.configuration() else {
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
        postCommitWork?.cancel()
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
                self.contextLog.debug("initialSelection=\(initial?.selection.location ?? -1),\(initial?.selection.length ?? -1) initialBefore=\(initial?.before.utf16.count ?? -1) initialAfter=\(initial?.after.utf16.count ?? -1) selection=\(snapshot.selection.location),\(snapshot.selection.length) mark=\(snapshot.marked.location),\(snapshot.marked.length) before=\(snapshot.before.utf16.count) after=\(snapshot.after.utf16.count)")
                // AI only understands full pinyin; shuangpin keys are decoded first.
                let selected = try await self.service.convert(spelling: self.engine.fullPinyin(for: self.spelling),
                                                              before: context,
                                                              after: snapshot.after, candidates: candidates,
                                                              fuzzyGroups: self.engine.candidateFuzzyGroups,
                                                              names: self.engine.nameHints(for: self.spelling))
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
        guard let snapshot = target.anchor(dictating: true) else { flash("未检测到光标位置，请先点击输入框后再听写。", target); return }
        // A new dictation replaces the voice session that an orphaned one is still waiting on.
        let next = UUID()
        DictationHistory.shared.begin(next)
        if orphanTicket != nil { deliverOrphan(orphanText) }
        reset()
        recordingID = next
        clipboardVersion = isPrivate ? 0 : DictationHistory.shared.changeCount()
        let domains = isPrivate ? [] : (engine.currentSettings ?? engine.candidateSettings).domains
        recordingDomains = domains
        if let session = voice as? DictationSession {
            session.vocabulary = { [engine] in
                TemporaryPrivacyMode.enabled ? [] : DictationTerms.vocabulary(engine: engine, domains: domains)
            }
        }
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
        case .waitingForResult, .polishing: break
        }
    }

    func commitDictation(_ raw: String, to target: CompositionTarget, polished: String? = nil) {
        let text = DictationText.clean(raw)
        let ticket = version, privateInput = isPrivate
        let autoPolish = polished == nil && !privateInput && !text.isEmpty
            && (try? aiSettings.configuration())?.isConfigured == true
        let singleInsert: Bool
        if autoPolish, let anchor {
            singleInsert = !target.canReplaceAfterDictation(at: anchor.selection) && TerminalEdits.forClient(target) == nil
        } else { singleInsert = false }
        // IMK and AX queries can reenter the controller and cancel this recording.
        let current = matchesAnchor(target)
        guard version == ticket else { return }
        guard let anchor, current else {
            dictation = nil
            reset()
            deliverOrphan(text, polish: polished == nil)
            return
        }
        if singleInsert {
            // Keep the original anchor live until we can commit exactly once, even if the model stalls.
            dictation = .polishing(text)
            detail = "正在润色听写文字…"
            show(target)
            guard version == ticket else { return }
            let domains = recordingDomains
            work = Task { @MainActor [weak self, actionMenu] in
                guard !Task.isCancelled, let current = self?.matchesAnchor(target),
                      self?.version == ticket, self?.isPrivate == false else { return }
                guard current else { self?.releaseDictation(); return }
                let value = await actionMenu.polishBeforeInsertion(text, domains: domains, anchor: anchor)
                guard !Task.isCancelled, let self, self.version == ticket else { return }
                self.commitDictation(raw, to: target, polished: value)
            }
            postCommitWork = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.version == ticket else { return }
                self.commitDictation(raw, to: target, polished: text)
            }
            return
        }
        reset()
        dictationTarget = nil
        dictationText = ""
        guard !text.isEmpty else { return }
        if privateInput || isPrivate {
            target.insert(text)
            return
        }
        let id = recordingID, domains = recordingDomains
        let value = polished ?? text
        DictationHistory.shared.add(value, original: text, id: id)
        target.insert(value)
        statistics?.record(text: text)
        if autoPolish, !isPrivate {
            actionMenu.polishDictation(text, at: anchor.selection.location, in: target, id: id, domains: domains)
        }
    }
}
