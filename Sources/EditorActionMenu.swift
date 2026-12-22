import AppKit
import Carbon

/// Actions on committed host text. Pinyin composition keeps its own marked-text lifecycle.
@MainActor
final class EditorActionMenu {
    private enum Action: Equatable {
        case convert, polish, explain, translate, custom(Int)
    }
    /// A menu row: 恢复原文 is always 0 and 转换 always 1; the user orders the rest from 2.
    private enum MenuEntry: Equatable {
        case restore, action(Action)
    }
    enum PreviewCommand { case dismiss, pick(Int) }
    enum Display {
        case closed, menu, waiting, verifyingWrite, message
        case explanation(String)

        /// `numbers` are the menu rows' numbers, in row order.
        func shortcuts(numbers: [Int] = []) -> [(ShortcutKey, PreviewCommand)] {
            let escape = ShortcutKey(kVK_Escape, "Esc")
            switch self {
            case .closed, .verifyingWrite: return []
            case .explanation: return [(ShortcutKey(kVK_Return, "↩"), .pick(0)), (escape, .dismiss)]
            case .menu:
                return [(escape, .dismiss)] + numbers.enumerated().map { slot, number in
                    (number == 0 ? ShortcutKey(kVK_ANSI_0, "0") : ShortcutAction.candidate(number).standard, .pick(slot))
                }
            case .waiting, .message: return [(escape, .dismiss)]
            }
        }
    }
    private struct Conversion {
        let original: String
        let before: String
        let after: String
        let fuzzyGroups: [String]
        let location: Int
        var results: [String] = []
        var remaining: [AITextCandidate] = []
        var exhausted = false
    }

    @MainActor
    private struct RecentInput {
        let client: CompositionTarget
        let start: Int
        var text: String
        var lastInsertion: TimeInterval?
        let storage: NSTextStorage?
        var focus: AXUIElement?

        func canContinue(at time: TimeInterval) -> Bool {
            if let lastInsertion { return time - lastInsertion < 4 }
            return client.matchesText(text, in: NSRange(location: start, length: text.utf16.count))
        }
    }

    private struct Correction {
        let candidate: AITextCandidate
        let client: CompositionTarget
        let storage: NSTextStorage?
        let focus: AXUIElement?
        let location: Int
        let trailingLength: Int
        let before: String
        let after: String
        var editing = false
    }

    private let pasteboard: NSPasteboard
    private let settings: ShortcutSettings
    private let service: AIService
    private let engine: PinyinEngine
    private var panel: CandidateWindow?
    private var display = Display.closed
    private var target: CompositionTarget?
    private var focusedElement: AXUIElement?
    private weak var trialStorage: NSTextStorage?
    private var selection: NSRange?
    private var source: PolishSource?
    private var sourceContext: (before: String, after: String)?
    private let resolveTerminal: @MainActor (CompositionTarget) -> TerminalEdits?
    private var terminal: TerminalEdits?
    private var terminalAnchor: TerminalEdits.Anchor?
    private var terminalLine: TerminalEditLine?
    private var conversion: Conversion?
    private var recent: RecentInput?
    private var correction: Correction?
    private var correctionCheck: DispatchWorkItem?
    private var work: Task<Void, Never>?
    private var pendingKeyPick: Task<Void, Never>?
    private var watch: Timer?
    private var hostPID: pid_t?
    private var transientKeys = [String: ModeSwitchHotKey]()
    private var activationObserver: NSObjectProtocol?
    private var inputSourceObserver: NSObjectProtocol?
    var isVisible: Bool { panel?.isVisible == true }

    init(settings: ShortcutSettings, service: AIService, engine: PinyinEngine, pasteboard: NSPasteboard,
         actions: AIActionStore = .shared,
         resolveTerminal: @escaping @MainActor (CompositionTarget) -> TerminalEdits? = TerminalEdits.forClient) {
        self.resolveTerminal = resolveTerminal
        self.actionStore = actions
        self.pasteboard = pasteboard
        self.settings = settings
        self.service = service
        self.engine = engine
    }

    isolated deinit { stopObservingHost(); watch?.invalidate(); work?.cancel(); pendingKeyPick?.cancel(); correctionCheck?.cancel() }

    func forgetEdits(keepingCorrection: Bool = false) {
        recent = nil
        if !keepingCorrection {
            correctionCheck?.cancel()
            correction = nil
        }
    }

    func noteInsertion(_ text: String, at location: Int, in client: CompositionTarget) {
        let count = text.utf16.count
        guard location >= 0, location < NSNotFound - count, count > 0, count <= 4096,
              client.allowsAssistance else { recent = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        let storage: NSTextStorage?
        if case .trial(let view) = client { storage = view.textStorage } else { storage = nil }
        if var run = recent, run.client.isSameClient(as: client), run.storage === storage,
           run.start + run.text.utf16.count == location, run.text.utf16.count + count <= 4096,
           run.canContinue(at: now) {
            run.text += text
            run.lastInsertion = now
            recent = run
        } else {
            recent = RecentInput(client: client, start: location, text: text, lastInsertion: now, storage: storage)
            if case .system = client {
                // Query AX after IMK releases the host's key callback.
                DispatchQueue.main.async { [weak self] in
                    guard let self, recent?.start == location, recent?.client.isSameClient(as: client) == true else { return }
                    recent?.focus = client.focusedElement
                }
            }
        }
        if correction?.editing == true { scheduleCorrectionCheck() }
    }

    func recentSource(in client: CompositionTarget) -> PolishSource? {
        guard let run = recent, run.client.isSameClient(as: client), client.selection.length == 0 else { return nil }
        switch client {
        case .trial(let view): guard view.textStorage === run.storage else { return nil }
        case .system: guard let element = run.focus, let current = client.focusedElement, CFEqual(element, current) else { return nil }
        }
        let range = NSRange(location: run.start, length: run.text.utf16.count)
        guard client.selection.location == NSMaxRange(range), client.matchesText(run.text, in: range) else { return nil }
        return PolishSource(selection: client.selection, range: range, original: run.text)
    }

    func close() {
        pendingKeyPick?.cancel(); pendingKeyPick = nil
        transientKeys.removeAll()
        stopObservingHost()
        hostPID = nil
        work?.cancel(); work = nil
        watch?.invalidate(); watch = nil
        panel?.dismiss()
        display = .closed
        selection = nil
        terminal = nil
        terminalAnchor = nil
        terminalLine = nil
        target = nil
        focusedElement = nil
        trialStorage = nil
        source = nil
        sourceContext = nil
        conversion = nil
    }

    private func stopObservingHost() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        if let inputSourceObserver { DistributedNotificationCenter.default().removeObserver(inputSourceObserver) }
        activationObserver = nil
        inputSourceObserver = nil
    }

    private var hostIsCurrent: Bool {
        guard let hostPID, NSWorkspace.shared.frontmostApplication?.processIdentifier == hostPID else { return false }
        return !IsSecureEventInputEnabled() && AppInputModeSession.isInputSourceSelected()
    }

    private func observeHost() {
        guard activationObserver == nil else { return }
        let changed: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.hostIsCurrent else { return }
                self.close()
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: changed)
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main, using: changed)
    }

    private func updateTransientKeys() {
        guard isVisible, let hostPID, hostIsCurrent else { transientKeys.removeAll(); return }
        var existingChords = Set<String>()
        if let mode = settings.modeToggleKey,
           ModeSwitchHotKey.Target(pid: hostPID, binding: mode, frontPID: hostPID) != nil {
            existingChords.insert(mode.chord)
        }
        for key in settings.allGestureKeys where key.chord != ShortcutKey.globeKey.chord {
            if ModeSwitchHotKey.Target(pid: hostPID, binding: key, frontPID: hostPID, requiresCommand: false) != nil {
                existingChords.insert(key.chord)
            }
        }
        let keys = display.shortcuts(numbers: menuNumbers).map(\.0).filter { !existingChords.contains($0.chord) }
        transientKeys = transientKeys.filter { chord, _ in keys.contains { $0.chord == chord } }
        for key in keys {
            let registration = transientKeys[key.chord] ?? ModeSwitchHotKey(requiresCommand: false) { [weak self] _ in
                guard let self, isVisible, hostIsCurrent, stillCurrent(checkFocus: true), let target else { self?.close(); return }
                // Carbon handles the key outside IMK's synchronous callback, just like a panel click.
                _ = handlePreviewShortcut(key.chord, in: target, fromHostKey: false)
            }
            transientKeys[key.chord] = registration
            registration.update(pid: hostPID, binding: key)
        }
    }

    private func observeCorrection(_ event: NSEvent, in client: CompositionTarget) {
        guard var edit = correction, edit.client.isSameClient(as: client), client.allowsAssistance else {
            correction = nil
            return
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        let deletion = event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete
        let printable = flags.isEmpty && event.characters?.unicodeScalars.contains(where: {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .privateUse
        }) == true
        let paste = flags == .command && event.keyCode == kVK_ANSI_V
        guard deletion || printable || paste else { return }
        guard let length = client.length, length >= edit.trailingLength else { correction = nil; return }
        let end = length - edit.trailingLength
        let selection = client.selection
        guard selection.location >= edit.location, selection.location <= end,
              selection.length >= 0, selection.length <= end - selection.location,
              edit.editing || selection.location < end || (deletion && event.keyCode == kVK_Delete && end > edit.location)
        else { correction = nil; return }
        if !edit.editing {
            guard client.matchesText(edit.candidate.text, in: NSRange(location: edit.location, length: end - edit.location)) else {
                correction = nil
                return
            }
        }
        edit.editing = true
        correction = edit
        scheduleCorrectionCheck()
    }

    private func scheduleCorrectionCheck() {
        correctionCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.learnCorrection() }
        correctionCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: check)
    }

    private func learnCorrection() {
        guard let edit = correction, edit.editing, edit.client.allowsAssistance else { return }
        let client = edit.client
        switch client {
        case .trial(let view): guard view.textStorage === edit.storage else { correction = nil; return }
        case .system: guard let el = edit.focus, let current = client.focusedElement, CFEqual(el, current) else { correction = nil; return }
        }
        guard client.marked.location == NSNotFound || client.marked.length == 0,
              let length = client.length, length >= edit.location + edit.trailingLength else { return }
        let range = NSRange(location: edit.location, length: length - edit.location - edit.trailingLength)
        guard range.length > 0, range.length <= edit.candidate.text.utf16.count + 128,
              let replacement = client.text(in: range), replacement != edit.candidate.text else { return }
        let context = client.context(around: range)
        guard context.before == edit.before, context.after == edit.after else { correction = nil; return }
        try? engine.lexicon?.recordAICorrection(candidate: edit.candidate, edited: replacement)
        correction = nil
    }

    private func stillCurrent(checkFocus: Bool = false, observedFocus: AXUIElement? = nil,
                              allowTransientTimeout: Bool = false) -> Bool {
        guard let target, target.allowsAssistance else { return false }
        if case .system = target, !hostIsCurrent { return false }
        if case .trial(let view) = target, view.textStorage !== trialStorage { return false }
        if checkFocus, let focusedElement {
            if let observedFocus {
                guard CFEqual(focusedElement, observedFocus) else { return false }
            } else if !target.focusedElementLookup(timeout: allowTransientTimeout ? 0.10 : 0.20).matches(focusedElement) {
                return false
            }
        }
        if let terminal {
            return terminal.current == terminalAnchor && !TemporaryPrivacyMode.enabled
        }
        if let source {
            return target.isCurrent(source, allowTransientTimeout: allowTransientTimeout,
                                    expectedContext: checkFocus ? sourceContext : nil)
        }
        guard target.selection == selection else { return false }
        if let conversion, let last = conversion.results.last {
            let range = NSRange(location: conversion.location, length: last.utf16.count)
            return target.matchesText(last, in: range) &&
                (!checkFocus || target.context(around: range, probeAfter: true) == (conversion.before, conversion.after))
        }
        return true
    }

    func open(in client: CompositionTarget) {
        startAction(in: client) { menu in
            menu.actionSettings = menu.actionStore.load()
            menu.display = .menu
            menu.draw()
        }
    }

    func directConvert(in client: CompositionTarget) {
        if case .waiting = display, target?.isSameClient(as: client) == true, stillCurrent() { return }
        startAction(in: client) { $0.run(.convert, in: client) }
    }

    private func startAction(in client: CompositionTarget, _ action: @escaping (EditorActionMenu) -> Void) {
        if case .verifyingWrite = display { return }
        let initial = client.selection
        // IMK can keep reporting (0, 0) across an edit or a change of pane.
        let prompt = TerminalEdits.shared.current
        let generation = TerminalEdits.shared.inputGeneration
        afterHostKey(in: client, awaitRedraw: prompt == nil && AppInputModeSession.terminalFocused) { menu in
            guard client.selection == initial, generation == TerminalEdits.shared.inputGeneration,
                  prompt == nil || prompt == TerminalEdits.shared.current else { menu.close(); return }
            if menu.prepare(in: client) { action(menu) }
        }
    }

    func polishDictation(_ text: String, at location: Int, in client: CompositionTarget,
                         id: UUID, domains: Set<PinyinDomain>) {
        let length = text.utf16.count
        guard length > 0, location >= 0, location < NSNotFound - length, client.allowsAssistance else { return }
        let range = NSRange(location: location, length: length)
        let caret = NSRange(location: NSMaxRange(range), length: 0)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        afterHostKey(in: client) { menu in
            if case .system = client, NSWorkspace.shared.frontmostApplication?.processIdentifier != front { return }
            guard client.selection == caret, client.matchesText(text, in: range), menu.prepare(in: client) else { return }
            menu.run(.polish, in: client, dictation: (PolishSource(selection: caret, range: range, original: text), id, domains))
        }
    }

    /// A detached dictation has no editor context. On failure keep the recognized text.
    func polishBeforeInsertion(_ text: String, domains: Set<PinyinDomain>, anchor: InputAnchor? = nil) async -> String {
        let terms = DictationTerms.hints(for: text, engine: engine, domains: domains)
        guard let value = try? await service.polish(text, before: anchor?.before ?? "", after: anchor?.after ?? "",
                                                    dictation: true, terms: terms) else { return text }
        let polished = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return polished.isEmpty ? text : polished
    }

    private func prepare(in client: CompositionTarget) -> Bool {
        pendingKeyPick?.cancel(); pendingKeyPick = nil
        guard client.allowsAssistance else { close(); return false }
        if target?.isSameClient(as: client) != true || !stillCurrent(checkFocus: true) { close() }
        work?.cancel(); work = nil
        target = client
        if case .system = client {
            hostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard hostPID != getpid(), hostIsCurrent else { close(); return false }
            observeHost()
        }
        focusedElement = client.focusedElement
        if case .trial(let view) = client { trialStorage = view.textStorage }
        selection = client.selection
        let next = resolveTerminal(client)
        if terminal !== next || terminalAnchor != next?.current {
            conversion = nil
            terminalLine = nil
        }
        terminal = next
        terminalAnchor = terminal?.current
        if conversion == nil { terminalLine = nil }
        source = nil
        sourceContext = nil
        if watch == nil {
            watch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.pendingKeyPick == nil else { return }
                    // replace verifies the updated text and its field while the host publishes the edit.
                    if case .verifyingWrite = self.display { return }
                    guard self.stillCurrent(checkFocus: true, allowTransientTimeout: true) else { self.close(); return }
                    if self.hostPID != nil { self.updateTransientKeys() }
                }
            }
        }
        return true
    }

    func handlePreviewShortcut(_ chord: String, in client: CompositionTarget, fromHostKey: Bool = true) -> Bool {
        guard let target, target.isSameClient(as: client),
              let command = display.shortcuts(numbers: menuNumbers).first(where: { $0.0.chord == chord })?.1 else { return false }
        switch command {
        case .pick(let slot):
            if fromHostKey { pickFromKey(slot) } else { pick(slot) }
        case .dismiss:
            if case .message = display, conversion?.results.isEmpty == false { display = .closed; draw() }
            else { close() }
        }
        return true
    }

    /// Unrelated keys dismiss the menu or end cycling, then follow the editor's normal key path.
    func handle(_ event: NSEvent, target client: CompositionTarget) -> Bool {
        observeCorrection(event, in: client)
        if event.keyCode == kVK_Delete {
            // The host performs Backspace after this callback. Verify the surviving prefix on the next insertion.
            if event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
               var run = recent, run.client.isSameClient(as: client),
               client.selection == NSRange(location: run.start + run.text.utf16.count, length: 0) {
                run.text.removeLast()
                run.lastInsertion = nil
                recent = run.text.isEmpty ? nil : run
            } else { recent = nil }
        } else if [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End,
            kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Return, kVK_Tab].contains(Int(event.keyCode))
            || !event.modifierFlags.intersection([.control, .command]).isEmpty { recent = nil }
        guard let target else { return false }
        guard target.isSameClient(as: client) else { close(); return false }
        // Defer menu choices until IMK releases the host's key callback.
        let chord = ShortcutKey.chord(code: Int(event.keyCode), modifiers: event.modifierFlags)
        if handlePreviewShortcut(chord, in: client) { return true }
        if case .menu = display {
            // A numeric keypad or another layout may supply the same digit on a different key.
            if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               let number = Int(event.charactersIgnoringModifiers ?? ""), let slot = menuNumbers.firstIndex(of: number) {
                pickFromKey(slot)
                return true
            }
        }
        guard stillCurrent() else { close(); return false }
        if canRestore, event.keyCode == kVK_Escape,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option {
            afterHostKey(in: client) { $0.restoreOriginal(in: client) }
            return true
        }
        switch display {
        case .explanation:
            if event.keyCode == kVK_ANSI_C,
               event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command { pickFromKey(0); return true }
        case .closed, .menu, .waiting, .verifyingWrite, .message: break
        }
        close()
        return false
    }

    private var message = ""
    private var pendingActionTitle = "处理"
    private var canRestore: Bool { conversion?.results.isEmpty == false }
    /// Read from disk each time the menu opens, so changes in the settings window apply at once.
    private var actionSettings = AIActionSettings()
    private let actionStore: AIActionStore
    /// The card title for a custom action's result; nil for 解释.
    private var resultTitle: String?
    private var menuEntries: [MenuEntry] {
        (canRestore ? [.restore] : []) + [.action(.convert)] + actionSettings.menu.map { item in
            switch item {
            case .polish: return .action(.polish)
            case .explain: return .action(.explain)
            case .translate: return .action(.translate)
            case .custom(let index): return .action(.custom(index))
            }
        }
    }
    /// 恢复原文 is 0 and 转换 1; the rest count on from 2, up to 9.
    private var menuNumbers: [Int] {
        menuEntries.enumerated().map { slot, entry in
            entry == .restore ? 0 : (canRestore ? slot : slot + 1)
        }
    }
    private func title(of action: Action) -> String {
        switch action {
        case .convert: return "转换"
        case .polish: return "润色"
        case .explain: return "解释"
        case .translate: return "翻译"
        case .custom(let index): return actionSettings.title(of: .custom(index))
        }
    }
    private func scope(of action: Action) -> ActionTextScope {
        switch action {
        case .convert: return .precedingSentence
        case .polish: return .paragraph
        case .explain, .translate: return .sentence
        case .custom(let index): return actionSettings.custom[index].paragraph ? .paragraph : .sentence
        }
    }
    private func draw() {
        defer { updateTransientKeys() }
        guard let target else { return }
        var buttons: [String]
        var labels: [String] = []
        var symbols: [String] = []
        var text: String?
        let style: CandidateDetailStyle
        var selectedSlot = 0
        switch display {
        case .closed, .verifyingWrite: panel?.dismiss(); return
        case .menu:
            buttons = menuEntries.map { entry in
                if case .action(let action) = entry { return title(of: action) }
                return "恢复原文（⌥Esc）"
            }
            labels = menuNumbers.map(String.init)
            symbols = menuEntries.map { entry in
                switch entry {
                case .restore: return "arrow.uturn.backward"
                case .action(.convert): return "arrow.right.arrow.left"
                case .action(.polish): return "wand.and.stars"
                case .action(.explain): return "book"
                case .action(.translate): return "globe"
                case .action(.custom): return "sparkles"
                }
            }
            style = .actionMenu
            selectedSlot = -1
        case .waiting:
            buttons = ["取消"]
            labels = ["Esc"]
            symbols = ["xmark"]
            text = "正在\(pendingActionTitle)…"
            style = .waiting(action: pendingActionTitle)
            selectedSlot = -1
        case .message:
            buttons = ["关闭"]
            symbols = ["xmark"]
            text = message
            style = .message
            selectedSlot = -1
        case .explanation(let value):
            buttons = [resultTitle == nil ? "复制解释" : "复制结果", "关闭"]
            labels = ["↩", "Esc"]
            symbols = ["doc.on.doc", "xmark"]
            text = value
            style = .explanation
            selectedSlot = 0
        }
        if labels.isEmpty { labels = Array(repeating: "", count: buttons.count) }
        let caret = selection?.location ?? 0
        let (rect, level) = target.placement(caret: caret < NSNotFound ? caret + 1 : 0)
        if panel == nil { panel = CandidateWindow() }
        panel?.resultTitle = resultTitle.map { "AI " + $0 }
        panel?.show(words: buttons[...], at: rect, clientLevel: level, target: target,
                    settings: settings, detail: text, labels: labels, symbols: symbols,
                    detailStyle: style, selectedSlot: selectedSlot,
                    onHover: style == .actionMenu ? { _ in } : nil) { [weak self] in self?.pick($0) }
    }

    private func pickFromKey(_ slot: Int) {
        guard let target else { return }
        guard case .system = target else { pick(slot); return }
        guard pendingKeyPick == nil else { return }
        // IMK can return control to our run loop before the host can answer an AX focus query.
        pendingKeyPick = Task { @MainActor [weak self] in
            var timedOut = false
            for _ in 0..<4 {
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled, let self else { return }
                guard hostIsCurrent else { close(); return }
                var observed: AXUIElement?
                if let expected = focusedElement {
                    switch target.focusedElementLookup(timeout: 0.05) {
                    case .element(let current):
                        guard CFEqual(expected, current) else { close(); return }
                        observed = current
                    case .unavailable(.cannotComplete):
                        timedOut = true
                        continue
                    case .unavailable, .untrusted:
                        close()
                        return
                    }
                }
                pendingKeyPick = nil
                pick(slot, observedFocus: observed)
                return
            }
            guard let self, !Task.isCancelled else { return }
            pendingKeyPick = nil
            if timedOut && hostIsCurrent {
                pick(slot, observedFocus: nil)
            } else {
                close()
            }
        }
    }

    private func afterHostKey(in client: CompositionTarget, awaitRedraw: Bool = false,
                              _ action: @escaping (EditorActionMenu) -> Void) {
        guard case .system = client else { action(self); return }
        // The host cannot answer an AX focus query while waiting for its IMK key callback.
        work?.cancel()
        work = Task { @MainActor [weak self] in
            if awaitRedraw { await TerminalEdits.shared.awaitRedraw() }
            guard let self, !Task.isCancelled else { return }
            action(self)
        }
    }

    private func pick(_ slot: Int, observedFocus: AXUIElement? = nil) {
        pendingKeyPick?.cancel(); pendingKeyPick = nil
        guard let target, stillCurrent(checkFocus: true, observedFocus: observedFocus) else { close(); return }
        switch display {
        case .menu:
            guard menuEntries.indices.contains(slot) else { close(); return }
            switch menuEntries[slot] {
            case .restore: restoreOriginal(in: target)
            case .action(let action): run(action, in: target)
            }
        case .explanation(let text):
            guard slot == 0 else { close(); return }
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                showMessage("复制失败，请重试")
                return
            }
            // Release the result shortcuts immediately. Opening a new menu or
            // returning to the editor cancels this dismissal through `work`.
            display = .closed
            transientKeys.removeAll()
            let delay = panel?.showCopyConfirmation() ?? .zero
            work = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.close()
            }
        case .message where canRestore: display = .closed; draw()
        default: close()
        }
    }

    private func restoreOriginal(in client: CompositionTarget) {
        guard target?.isSameClient(as: client) == true, stillCurrent(checkFocus: true),
              let round = conversion, let last = round.results.last else { close(); return }
        if terminal != nil {
            let input = convertedSource(last, in: client, location: round.location)
            writeTerminal(input, value: round.original)
            return
        }
        client.insert(round.original, replacing: NSRange(location: round.location, length: last.utf16.count))
        forgetEdits()
        close()
    }

    private func replace(_ input: PolishSource, with value: String, in client: CompositionTarget, dictationID: UUID? = nil) {
        if terminal != nil {
            writeTerminal(input, value: value)
            return
        }
        display = .verifyingWrite
        draw()
        work = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            guard stillCurrent(checkFocus: true) else { close(); return }
            do {
                try await client.replace(input, with: value)
                if let dictationID, !Task.isCancelled {
                    DictationHistory.shared.allowRestore(dictationID, at: input.range.location, in: client)
                }
                if !Task.isCancelled { close() }
            } catch {
                guard !Task.isCancelled else { return }
                // A host can truncate a write. Keep its error visible at the resulting caret.
                source = nil
                sourceContext = nil
                selection = client.selection
                guard stillCurrent(checkFocus: true) else { close(); return }
                showMessage(error.localizedDescription)
            }
        }
    }

    private func run(_ action: Action, in client: CompositionTarget,
                     dictation: (source: PolishSource, id: UUID, domains: Set<PinyinDomain>)? = nil) {
        work?.cancel()
        // Dictation has its own verified document offsets. Never apply those
        // offsets to a shell or read the command line on its behalf.
        if terminal != nil, dictation != nil { close(); return }
        if let terminal, terminalLine == nil {
            guard let anchor = terminalAnchor, terminal.current == anchor, anchor.host == hostPID || hostPID == nil else {
                showMessage("未确认当前终端输入。请在加载了 AIME 集成的本机 Zsh 中移动光标或输入文字后重试。")
                return
            }
            display = .waiting
            pendingActionTitle = title(of: action)
            panel?.dismiss()
            updateTransientKeys()
            work = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                do {
                    let line = try await terminal.read(anchor)
                    guard !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                    terminalLine = line
                    work = nil
                    run(action, in: client)
                } catch {
                    terminalFailure(error)
                }
            }
            return
        }
        do {
            let input: PolishSource
            if action == .convert, let round = conversion, let last = round.results.last {
                input = convertedSource(last, in: client, location: round.location)
            } else {
                // A failed secondary action must not discard the last
                // confirmed terminal replacement or its restore shortcut.
                if terminalLine == nil { conversion = nil }
                if let terminalLine { input = try terminalLine.source(scope(of: action)) }
                else if action == .convert, let typed = recentSource(in: client) { input = typed }
                else if let dictation { input = dictation.source }
                else { input = try client.actionSource(scope(of: action)) }
            }
            source = input
            // Shell arguments, paths and terminal output are never model context.
            let context = terminal == nil ? client.context(for: input) : (before: "", after: "")
            sourceContext = context
            if action == .convert {
                if var round = conversion {
                    if !round.remaining.isEmpty {
                        let next = round.remaining.removeFirst()
                        apply(next, round: round, input: input, in: client)
                        return
                    }
                    if round.exhausted { showMessage("没有更多合适的候选"); return }
                } else {
                    conversion = Conversion(original: input.original, before: context.before, after: context.after,
                                            fuzzyGroups: engine.currentSettings?.fuzzyGroups ?? engine.candidateFuzzyGroups,
                                            location: input.range.location)
                }
            }
            recent = nil
            correction = nil
            pendingActionTitle = title(of: action)
            display = .waiting
            panel?.dismiss()
            updateTransientKeys()
            work = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                let progress = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, let self, case .waiting = display, stillCurrent(checkFocus: true) else { return }
                    draw()
                }
                defer { progress.cancel() }
                do {
                    switch action {
                    case .convert:
                        guard var round = conversion else { return }
                        var batch = try await service.convertTextCandidates(round.original, before: round.before, after: round.after,
                                                                           fuzzyGroups: round.fuzzyGroups, excluding: round.results,
                                                                           lexicon: engine.lexicon)
                        guard !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                        if let terminalLine {
                            batch.removeAll { (try? terminalLine.replacing(input, with: $0.text)) == nil }
                        }
                        guard let next = batch.first else {
                            round.exhausted = true
                            conversion = round
                            showMessage("没有更多合适的候选")
                            return
                        }
                        round.remaining = Array(batch.dropFirst())
                        apply(next, round: round, input: input, in: client)
                        return
                    case .polish:
                        let terms = dictation.map { DictationTerms.hints(for: input.original, engine: engine, domains: $0.domains) } ?? []
                        let value = try await service.polish(input.original, before: context.before, after: context.after,
                                                             dictation: dictation != nil, terms: terms)
                        guard !Task.isCancelled else { return }
                        // Recent dictations keep the polished text, even when the user has moved on.
                        if let dictation { DictationHistory.shared.replace(dictation.id, with: value) }
                        guard stillCurrent(checkFocus: true) else { return }
                        replace(input, with: value, in: client, dictationID: dictation?.id)
                        return
                    case .explain:
                        let value = try await service.explain(input.original, before: context.before, after: context.after)
                        guard !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                        resultTitle = nil
                        display = .explanation(value)
                    case .translate:
                        let value = try await service.translate(input.original, before: context.before, after: context.after)
                        guard !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                        replace(input, with: value.text, in: client)
                        return
                    case .custom(let index):
                        let action = actionSettings.custom[index]
                        let value = try await service.custom(action, text: input.original, before: context.before, after: context.after)
                        guard !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                        if action.output == .replace { replace(input, with: value, in: client); return }
                        resultTitle = title(of: .custom(index))
                        display = .explanation(value)
                    }
                    draw()
                } catch {
                    guard !Task.isCancelled, stillCurrent(checkFocus: true) else { return }
                    showMessage((error as? URLError)?.code == .timedOut ? "请求超时，请稍后重试" : error.localizedDescription)
                }
            }
        } catch {
            showMessage(error.localizedDescription)
        }
    }

    private func showMessage(_ text: String) {
        message = text
        display = .message
        draw()
    }

    private func convertedSource(_ last: String, in client: CompositionTarget, location: Int) -> PolishSource {
        let caret = terminalLine.map { NSRange(location: $0.left.utf16.count, length: 0) } ?? client.selection
        return PolishSource(selection: caret, range: NSRange(location: location, length: last.utf16.count), original: last)
    }

    private func terminalFailure(_ error: Error) {
        guard !Task.isCancelled else { return }
        if error is TerminalEdits.Timeout {
            // The socket invalidated this revision. Never reuse it for a
            // retry, but show the error if the same field is still active.
            terminalAnchor = nil
            terminalLine = nil
            conversion = nil
        }
        guard stillCurrent(checkFocus: true) else { close(); return }
        showMessage(error.localizedDescription)
    }

    private func writeTerminal(_ input: PolishSource, value: String, round: Conversion? = nil) {
        guard let terminal, let anchor = terminalAnchor, let line = terminalLine else { close(); return }
        display = .verifyingWrite
        draw()
        work = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            guard stillCurrent(checkFocus: true) else { close(); return }
            do {
                let (updated, result) = try await terminal.replace(input, with: value, on: line, at: anchor)
                guard !Task.isCancelled else { return }
                terminalAnchor = updated
                terminalLine = result
                guard stillCurrent(checkFocus: true) else { close(); return }
                forgetEdits()
                guard var round else { close(); return }
                // Consume a candidate only after the same ZLE prompt confirms the edit.
                round.results.append(value)
                conversion = round
                source = nil
                display = .closed
                draw()
            } catch {
                terminalFailure(error)
            }
        }
    }

    private func apply(_ candidate: AITextCandidate, round: Conversion, input: PolishSource, in client: CompositionTarget) {
        if terminal != nil {
            writeTerminal(input, value: candidate.text, round: round)
            return
        }
        var round = round
        if let length = client.length, length >= NSMaxRange(input.range) {
            correction = Correction(candidate: candidate, client: client, storage: trialStorage, focus: focusedElement,
                                    location: round.location, trailingLength: length - NSMaxRange(input.range),
                                    before: round.before, after: round.after)
        } else { correction = nil }
        client.insert(candidate.text, replacing: input.range)
        round.results.append(candidate.text)
        conversion = round
        source = nil
        selection = NSRange(location: round.location + candidate.text.utf16.count, length: 0)
        display = .closed
        draw()
    }
}
