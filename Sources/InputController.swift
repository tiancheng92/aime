import AppKit
import Carbon
import InputMethodKit

enum AppInputHost: Equatable {
    case application(String)
    case process(pid_t)
    case unidentifiedClient(ObjectIdentifier)

    static func resolve(clientID: String?, foregroundID: String?, foregroundPID: pid_t?, client: AnyObject) -> Self {
        let id = clientID.flatMap { $0.isEmpty ? nil : $0 } ?? foregroundID
        if let id, !id.isEmpty { return .application(id) }
        if let pid = foregroundPID, pid > 0 { return .process(pid) }
        return .unidentifiedClient(ObjectIdentifier(client))
    }

    var bundleID: String? {
        if case .application(let id) = self { return id }
        return nil
    }
}

/// IMK can create separate controllers for two fields in the same application.
@MainActor
final class AppInputModeSession {
    fileprivate private(set) static weak var running: AppInputModeSession?
    static let shared: AppInputModeSession = {
        let focus = InputFocus.shared
        let session = AppInputModeSession(
            store: try? PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: nil),
            readFocus: { focus.context(for: $0, request: $1, refresh: $2) }
        )
        running = session
        focus.onSupportChanged = { [weak session] id in session?.browserSupportChanged(in: id) }
        focus.onConfirmedContext = { [weak session] id, context in session?.focusChanged(in: id, to: context) }
        focus.onTerminalFocusLost = { [weak session] in
            TerminalEdits.shared.invalidate()
            if session?.completion.enabled == true { TerminalCompletion.shared.cancel() }
        }
        guard !CommandLine.arguments.contains("--trial") else { return session }
        session.modeHotKey = ModeSwitchHotKey(onPress: { front in
            guard !IsSecureEventInputEnabled(), AppInputModeSession.isInputSourceSelected() else { return }
            InputController.toggleModeFromHotKey(in: .resolve(clientID: nil, foregroundID: front.bundleIdentifier,
                                                              foregroundPID: front.processIdentifier, client: front))
        })
        ShortcutSettings.shared.onBindingsChanged = { [weak session] in
            session?.updateModeHotKey()
        }
        session.managesGestures = true
        session.observeInputSource()
        return session
    }()

    private let store: PinyinLexicon?
    private var activeHost: AppInputHost?
    private var rule: AppInputMode?
    private var defaultMode = AppInputMode.chinese
    private var manual: AppInputMode?
    private var rulesChanged = true
    private var ruleObserver: NSObjectProtocol?
    private var focusObserver: NSObjectProtocol?
    private var sourceObserver: NSObjectProtocol?
    private var candidateObserver: NSObjectProtocol?
    private var sourceSelected = true
    private var modeHotKey: ModeSwitchHotKey?
    private(set) static var gestureRegistrationError: String?
    private let globeMonitor = GlobeKeyMonitor { input, time in
        InputController.observeGlobe(input, at: time)
    }
    fileprivate func discardPendingGlobeEvents() { globeMonitor.discardPending() }
    private var gestureHotKeys: [String: ModeSwitchHotKey] = [:]
    private var gestureBindings: [GestureAction: [GestureBinding]] = [:]
    private var gesturePID: pid_t?
    private var managesGestures = false
    private let supportsBrowser: (String?) -> Bool
    typealias FocusReader = (String?, InputFocusRequest, Bool) -> InputFocusSnapshot
    private let readFocus: FocusReader?
    private var terminalMode: AppInputMode?
    private var terminalManual: AppInputMode?
    private var inTerminal = false
    static var terminalFocused: Bool { running?.inTerminal == true }
    private var terminalWindow: TerminalWindow?
    var hasTerminalRule: Bool { terminalMode != nil }
    private var completion = PinyinLexicon.TerminalCompletionSettings()
    var terminalCompletionActive: Bool { completion.enabled && inTerminal }
    private var browserRules = BrowserRules()
    private var browserContext = BrowserInputContext.unknown
    private var browserMode: AppInputMode?
    private var appDomains: Set<String>?
    private var siteDomains: Set<String>?
    private var browserPending = false
    private var browserSiteNumber: Int?

    // Capture the actual branch taken. A menu inspection must never call
    // enter() again, read a URL, probe the grid or reset a manual override.
    enum Decision: Equatable {
        case manual, terminalManual, terminal, addressBar, site(Int?), application, global, pendingApp, pendingDefault

        var title: String {
            switch self {
            case .manual: "手动切换"
            case .terminalManual: "终端内手动切换"
            case .terminal: "终端规则"
            case .addressBar: "浏览器地址栏规则"
            case .site(let index): index.map { "网站规则第 \($0) 条" } ?? "网站规则"
            case .application: "应用规则"
            case .global: "全局默认"
            case .pendingApp: "浏览器识别中，暂用应用规则"
            case .pendingDefault: "浏览器识别中，暂用全局默认"
            }
        }
    }
    private(set) var decision: (mode: AppInputMode, reason: Decision)?
    private(set) var terminalStatus = "未启用"

    private func decided(_ mode: AppInputMode, by reason: Decision) -> AppInputMode {
        decision = (mode, reason)
        return mode
    }

    func diagnostic(for host: AppInputHost, actual: AppInputMode) -> String? {
        guard host == activeHost, let decision else { return nil }
        let mode = actual == .chinese ? "中文" : "英文"
        let ruleMode = decision.mode == .chinese ? "中文" : "英文"
        let reason = decision.mode == actual ? decision.reason.title : "\(decision.reason.title)指定\(ruleMode)，当前输入仍保留\(mode)"
        let application = TemporaryPrivacyMode.enabled ? nil : host.bundleID
        return (application.map { "应用　\($0)\n" } ?? "") +
            "模式　\(mode) · \(reason)\n终端　\(terminalStatus)"
    }

    // Opening the system menu can detach the IMK client. A visit to
    // another app clears activeHost, so a previous app never leaks here.
    fileprivate var lastDecision: String? {
        guard let activeHost, let decision else { return nil }
        return diagnostic(for: activeHost, actual: decision.mode)
    }

    var domainOverrides: DomainOverrides {
        guard !TemporaryPrivacyMode.enabled else { return DomainOverrides() }
        return DomainOverrides(app: appDomains, site: browserPending ? nil : siteDomains)
    }

    init(store: PinyinLexicon?, readFocus: FocusReader? = nil,
         supportsBrowser: ((String?) -> Bool)? = nil) {
        self.store = store
        self.supportsBrowser = supportsBrowser ?? { InputFocus.supportsBrowser($0) }
        self.readFocus = readFocus
        if let store {
            ruleObserver = DistributedNotificationCenter.default().addObserver(
                forName: .pinyinAppRulesChanged, object: store.databaseURL.path, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.rulesChanged = true
                    self?.prepareFocus(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
                }
            }
        }
        focusObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let app else { return }
                self?.foregroundChanged(to: .resolve(clientID: nil, foregroundID: app.bundleIdentifier,
                                                      foregroundPID: app.processIdentifier, client: app))
            }
        }
    }

    static func isInputSourceSelected() -> Bool {
        let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        let owner = source.flatMap { TISGetInputSourceProperty($0, kTISPropertyBundleID) }
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
        return owner != nil && owner == Bundle.main.bundleIdentifier
    }

    private func updateModeHotKey() {
        let front = NSWorkspace.shared.frontmostApplication
        // A separately launched trial window also receives and records its own keys.
        let ownWindow = front?.processIdentifier == getpid() || (front?.bundleIdentifier != nil && front?.bundleIdentifier == Bundle.main.bundleIdentifier)
        let foreground = sourceSelected && !ownWindow ? front?.processIdentifier : nil
        modeHotKey?.update(pid: foreground, binding: ShortcutSettings.shared.modeToggleKey)
        guard managesGestures else { return }
        // IMK can keep the same client attached across input source and foreground changes.
        InputControllerCore.refreshCompletionKeys()
        let settings = ShortcutSettings.shared
        if gesturePID != foreground || gestureBindings != settings.gestureSlots {
            globeMonitor.update(enabled: false)
            InputController.cancelActiveGestures()
        }
        gesturePID = foreground
        gestureBindings = settings.gestureSlots
        let globe = ShortcutKey.globeKey.chord
        let usesGlobe = settings.usesGlobeGesture
        globeMonitor.update(enabled: foreground != nil && usesGlobe)
        var keys = Dictionary(settings.allGestureKeys.filter { $0.chord != globe }.map { ($0.chord, $0) },
                              uniquingKeysWith: { first, _ in first })
        keys.removeValue(forKey: ShortcutKey.shift.chord)
        if settings.usesCompletionBacktab { keys.removeValue(forKey: ShortcutKey.backtab.chord) }
        gestureHotKeys = gestureHotKeys.filter { keys[$0.key] != nil }
        var registeredCaps = false
        var conflicts: [String] = []
        for (chord, key) in keys {
            let hotKey = gestureHotKeys[chord] ?? ModeSwitchHotKey(requiresCommand: false, onRelease: { front in
                InputController.sendGesture(chord, pressed: false, from: front)
            }, onPress: { front in
                InputController.sendGesture(chord, pressed: true, from: front)
            })
            gestureHotKeys[chord] = hotKey
            // The system keeps its own shortcut (Spotlight, input source switching); never take it over.
            if settings.gestureActions(for: chord).values.contains(.reconvert), key.isSystemShortcut {
                hotKey.update(pid: nil, binding: nil)
                if foreground != nil { conflicts.append(key.label + "（系统快捷键）") }
                continue
            }
            let status = hotKey.update(pid: foreground, binding: key)
            if status != noErr { conflicts.append(key.label) }
            else if chord.hasPrefix("\(kVK_F20):") { registeredCaps = true }
        }
        if foreground != nil {
            Self.gestureRegistrationError = conflicts.isEmpty ? nil : "无法注册“" + conflicts.sorted().joined(separator: "、") + "”，请检查与其他快捷键的冲突。"
        }
        CapsLockMapping.shared.update(enabled: sourceSelected && settings.usesLanguageKey && (foreground == nil || registeredCaps))
    }

    private func observeInputSource() {
        let changed: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.sourceSelected = Self.isInputSourceSelected()
            // Command-line actions are independent of the completion and language settings.
            TerminalShell.shared.setEnabled(self.sourceSelected)
            TerminalEdits.shared.setEnabled(self.sourceSelected)
            let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            self.updateModeHotKey()
            self.prepareFocus(id)
        }
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        sourceObserver = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { changed() }
        }
        candidateObserver = DistributedNotificationCenter.default().addObserver(
            forName: .pinyinCandidateSettingsChanged, object: store?.databaseURL.path, queue: .main
        ) { _ in
            MainActor.assumeIsolated { InputControllerCore.refreshCompletionKeys() }
        }
        changed()
    }

    isolated deinit {
        if let ruleObserver { DistributedNotificationCenter.default().removeObserver(ruleObserver) }
        if let sourceObserver { DistributedNotificationCenter.default().removeObserver(sourceObserver) }
        if let candidateObserver { DistributedNotificationCenter.default().removeObserver(candidateObserver) }
        if let focusObserver { NSWorkspace.shared.notificationCenter.removeObserver(focusObserver) }
    }

    func foregroundChanged(to host: AppInputHost) {
        CompositionTarget.KeyReads.invalidate()
        if managesGestures { TerminalEdits.shared.invalidate() }
        if managesGestures && completion.enabled { TerminalCompletion.shared.cancel() }
        // A visit can end even when the user never types in the intervening application.
        if host != activeHost { activeHost = nil }
        updateModeHotKey()
        prepareFocus(host.bundleID)
    }

    private var hasBrowserRules: Bool { browserRules.addressBarMode != nil || !browserRules.sites.isEmpty }

    // Browser capabilities can finish loading after the first IMK activation.
    func browserSupportChanged(in bundleID: String) {
        prepareFocus(bundleID)
        if activeHost?.bundleID == bundleID, !hasBrowserRules { updateBrowser(.unknown) }
    }

    private var focusRequest: InputFocusRequest {
        InputFocusRequest(browser: hasBrowserRules, terminal: hasTerminalRule || completion.enabled)
    }

    private func loadFocusRules(_ bundleID: String?) {
        if sourceSelected, supportsBrowser(bundleID), let saved = try? store?.browserRules() {
            browserRules = saved
        } else {
            browserRules = BrowserRules()
        }
        let mode = sourceSelected ? try? store?.terminalInputMode() : nil
        let options = sourceSelected ? (try? store?.terminalCompletionSettings()) ?? .init() : .init()
        if terminalMode != mode || completion != options {
            if managesGestures {
                TerminalCompletion.shared.configure(options)
            }
            completion = options
            guard terminalMode != mode else { return }
            terminalMode = mode
            terminalManual = nil
            inTerminal = false
            terminalWindow = nil
        }
    }

    private func prepareFocus(_ bundleID: String?) {
        guard let readFocus else { return }
        loadFocusRules(bundleID)
        _ = readFocus(bundleID, focusRequest, true)
    }

    // Focus can leave the terminal or visit the address bar without a key reaching IMK.
    func focusChanged(in bundleID: String, to snapshot: InputFocusSnapshot) {
        guard activeHost?.bundleID == bundleID else { return }
        CompositionTarget.KeyReads.invalidate()
        if hasBrowserRules, browserPending || snapshot.browser != browserContext { updateBrowser(snapshot.browser) }
        if focusRequest.terminal { updateTerminal(snapshot) }
    }

    private func updateTerminal(_ snapshot: InputFocusSnapshot, probeGrid: (Set<TerminalCell>) -> Bool? = { _ in nil }) {
        if terminalWindow != snapshot.terminalWindow {
            if managesGestures && completion.enabled { TerminalCompletion.shared.cancel() }
            inTerminal = false
            terminalManual = nil
            terminalWindow = snapshot.terminalWindow
        }
        switch snapshot.terminal {
        case .terminal:
            terminalStatus = "已识别"
            inTerminal = true
        case .ordinary:
            terminalStatus = "普通输入框"
            inTerminal = false
        case .windowOnly(let cells):
            // A repeated click can hide both the caret and selection without a
            // focus change. Keep the current mode, including a manual override.
            guard let matches = snapshot.shellDirection ?? probeGrid(cells) else {
                terminalStatus = inTerminal ? "仅识别窗口，沿用上次终端判断" : "仅识别窗口，未确认焦点"
                return
            }
            inTerminal = matches
            terminalStatus = matches ? "已确认终端焦点" : "焦点不在终端"
        case .unknown:
            terminalStatus = "暂时无法识别"
            inTerminal = false
        }
        if !inTerminal {
            terminalManual = nil
            if managesGestures && completion.enabled { TerminalCompletion.shared.cancel() }
        }
    }

    private func updateBrowser(_ context: BrowserInputContext) {
        browserPending = context == .pending
        let mode: AppInputMode?
        switch context {
        case .addressBar:
            mode = browserRules.addressBarMode
            siteDomains = nil
        case .page(let hostname):
            let match = browserRules.match(forHost: hostname)
            browserSiteNumber = match.map { $0.index + 1 }
            mode = match?.rule.mode
            siteDomains = match?.rule.domainIDs
        case .unknown:
            mode = nil
            siteDomains = nil
        case .pending: return
        }
        if context != browserContext || mode != browserMode { manual = nil }
        browserContext = context
        browserMode = mode
    }

    func enter(_ host: AppInputHost, refresh: Bool, probeGrid: (Set<TerminalCell>) -> Bool? = { _ in nil }) -> AppInputMode {
        if host != activeHost {
            activeHost = host
            rule = nil
            manual = nil
            terminalManual = nil
            inTerminal = false
            terminalWindow = nil
            browserContext = .unknown
            browserMode = nil
            appDomains = nil
            siteDomains = nil
            browserPending = false
            rulesChanged = true
        }
        let reload = refresh || rulesChanged
        let previousRule = rule
        let previousDefault = defaultMode
        if reload, let updated = try? store?.inputModes(for: host.bundleID) {
            rule = updated.rule
            defaultMode = updated.defaultMode
            appDomains = updated.domainIDs
            rulesChanged = false
        }
        if let readFocus {
            if reload { loadFocusRules(host.bundleID) }
            let snapshot = readFocus(host.bundleID, focusRequest, refresh)
            if focusRequest.terminal { updateTerminal(snapshot, probeGrid: probeGrid) }
            else { terminalStatus = "未启用" }
            let context = hasBrowserRules ? snapshot.browser : .unknown
            // Re-check the match even for the same host if rules changed while
            // waiting for the browser. Preserve a manual mode on the same page.
            if browserPending || context != browserContext || reload { updateBrowser(context) }
            if browserPending, !(inTerminal && hasTerminalRule) {
                return decided(rule ?? defaultMode, by: rule == nil ? .pendingDefault : .pendingApp)
            }
        }
        if browserMode == nil && (rule != previousRule || (rule == nil && defaultMode != previousDefault)) {
            manual = nil
        }
        if inTerminal, let terminalMode {
            return decided(terminalManual ?? terminalMode, by: terminalManual == nil ? .terminal : .terminalManual)
        }
        if let manual { return decided(manual, by: .manual) }
        if let browserMode {
            return decided(browserMode, by: browserContext == .addressBar ? .addressBar : .site(browserSiteNumber))
        }
        return decided(rule ?? defaultMode, by: rule == nil ? .global : .application)
    }

    func toggled(to mode: AppInputMode, in host: AppInputHost) {
        guard host == activeHost else { return }
        if inTerminal && hasTerminalRule { terminalManual = mode } else { manual = mode }
        decision = (mode, inTerminal && hasTerminalRule ? .terminalManual : .manual)
        if managesGestures && completion.enabled { TerminalCompletion.shared.cancel() }
    }
}

private struct IMKCallbackBox<Value>: @unchecked Sendable {
    let value: Value
}

// IMK rebuilds key-downs with new timestamps. Reconcile them before a copy can enter composition.
struct KeyDownDispatch {
    private struct Key: Hashable {
        let code: UInt16
        let shifted: Bool
    }
    private var pending: [Key] = []
    private var delivered: Set<Key> = []
    private var repeating: Key?
    private var processingBatch = false

    mutating func observe(_ event: CGEvent) {
        guard event.type == .keyDown,
              event.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskSecondaryFn]).isEmpty,
              let code = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)),
              ![kVK_Tab, kVK_Return, kVK_Escape, kVK_Delete, kVK_ANSI_KeypadEnter].contains(Int(code))
        else { self = Self(); return }
        // A host can consume keys without consulting IMK. Never accumulate an unbounded input history.
        if pending.count == 64 { self = Self() }
        let key = Key(code: code, shifted: event.flags.contains(.maskShift))
        repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0 ? key : nil
        pending.append(key)
    }

    mutating func isDuplicate(_ event: NSEvent, hasDeliveryFilter: @autoclosure () -> Bool = false) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .function]).isEmpty
        else { self = Self(); return false }
        let key = Key(code: event.keyCode, shifted: event.modifierFlags.contains(.shift))
        // Copies can arrive interleaved with the originals or replay a whole queued sequence.
        let seen = delivered.contains(key)
        if let index = pending.firstIndex(of: key),
           index == 0 || !seen || (!processingBatch && !hasDeliveryFilter()) {
            if index > 0 { delivered.removeAll(keepingCapacity: true) }
            pending.removeFirst(index + 1)
            processingBatch = !pending.isEmpty
            delivered.insert(key)
            return false
        }
        if seen, !event.isARepeat || repeating == key, let text = event.characters, text.utf8.count == 1,
           let byte = text.utf8.first, (32...126).contains(byte) { return true }
        self = Self()
        return false
    }
}

@MainActor
private final class InputControllerCore {
    private(set) static var lastInputAt: TimeInterval = 0
    private static weak var active: InputControllerCore?
    static var indexStatus: String { active?.composition.indexStatus ?? "暂无活动输入会话" }
    static var diagnostic: String {
        let session = AppInputModeSession.running
        if let active, active.target != nil, let host = active.targetHost,
           let details = session?.diagnostic(for: host, actual: active.composition.inputMode) { return details }
        if let last = session?.lastDecision { return "最近一次模式判断\n" + last }
        return "尚未连接输入框，请在目标应用中输入后重试。"
    }
    private let composition = PinyinComposition()
    private var target: CompositionTarget?
    private var targetHost: AppInputHost?
    private var globe = GlobeKeyState()
    private var tabTap: CFMachPort?
    private var keyObserver: CFMachPort?
    private var observedEvents: NSEvent.EventTypeMask = []
    private var completionPID: pid_t = 0
    private var lastShiftEvent: CGEventTimestamp = 0
    private var keyDowns = KeyDownDispatch()

    isolated deinit { stopWatchingCompletionKeys() }

    static func refreshCompletionKeys() { active?.watchCompletionKeys() }

    // Some editors handle Shift or navigate their focus chain before IMK sees the key.
    private func watchCompletionKeys() {
        guard Self.active === self, target != nil, AppInputModeSession.isInputSourceSelected(), AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == targetHost?.bundleID else {
            stopWatchingCompletionKeys()
            return
        }
        let shortcuts = ShortcutSettings.shared
        let wantsTab = composition.usesCompletionKeys && (shortcuts.usesCompletionBacktab ||
            shortcuts.key(for: .acceptSuggestion)?.chord == ShortcutAction.acceptSuggestion.standard.chord)
        let events: NSEvent.EventTypeMask = composition.usesShiftGesture
            ? [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown] : .keyDown
        guard completionPID != front.processIdentifier || (tabTap != nil) != wantsTab ||
              keyObserver == nil || observedEvents != events else { return }
        stopWatchingCompletionKeys()
        observedEvents = events
        completionPID = front.processIdentifier
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Even a passive PID tap or an active annotated tap can duplicate key-downs during dispatch.
        if wantsTab {
            tabTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: NSEvent.EventTypeMask.keyDown.rawValue,
                callback: { _, type, event, context in
                    guard let context else { return Unmanaged.passUnretained(event) }
                    let handled = MainActor.assumeIsolated {
                        let controller = Unmanaged<InputControllerCore>.fromOpaque(context).takeUnretainedValue()
                        guard controller.watches(type, event), type == .keyDown, !IsSecureEventInputEnabled(),
                              let target = controller.target else { return false }
                        let shifted = event.flags.contains(.maskShift)
                        guard InlinePredictionPanel.isTab(event, shifted: shifted),
                              controller.hasKeyboardFocus,
                              controller.composition.handleCompletionTab(shifted: shifted, in: target) else { return false }
                        // Cancel a pending Shift gesture even if this tap receives Tab first.
                        controller.observeShiftEvent(type, event)
                        return true
                    }
                    return handled ? nil : Unmanaged.passUnretained(event)
                }, userInfo: context)
        }
        // This read-only stage sees both hardware and directly targeted events before PID dispatch.
        keyObserver = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap,
            options: .listenOnly, eventsOfInterest: events.rawValue, callback: { _, type, event, context in
                if let context {
                    MainActor.assumeIsolated {
                        let controller = Unmanaged<InputControllerCore>.fromOpaque(context).takeUnretainedValue()
                        guard controller.watches(type, event) else { return }
                        if type == .keyDown, !IsSecureEventInputEnabled() {
                            controller.keyDowns.observe(event)
                        } else if type != .flagsChanged {
                            controller.keyDowns = KeyDownDispatch()
                        }
                        controller.observeShiftEvent(type, event)
                    }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: context)
        for case let tap? in [tabTap, keyObserver] {
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        }
    }

    private func watches(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard Self.active === self, completionPID > 0 else { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            keyDowns = KeyDownDispatch()
            composition.cancelShift()
            if let tabTap { CGEvent.tapEnable(tap: tabTap, enable: true) }
            if let keyObserver { CGEvent.tapEnable(tap: keyObserver, enable: true) }
            return false
        }
        return event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(completionPID)
    }

    private var hasKeyboardFocus: Bool {
        completionPID == NSWorkspace.shared.frontmostApplication?.processIdentifier && AppInputModeSession.isInputSourceSelected()
    }

    // Only a gap before a fresh matching press is ambiguous: the editor may have handled the missing key.
    private static func hasDeliveryFilter(for pid: pid_t) -> Bool {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return false }
        var taps = [CGEventTapInformation](repeating: .init(), count: Int(count))
        guard CGGetEventTapList(UInt32(taps.count), &taps, &count) == .success else { return false }
        return taps.prefix(Int(count)).contains {
            $0.enabled && $0.eventsOfInterest & NSEvent.EventTypeMask.keyDown.rawValue != 0 &&
                ($0.processBeingTapped == pid || ($0.tapPoint == .cgAnnotatedSessionEventTap && $0.options == .defaultTap))
        }
    }

    private func observeShiftEvent(_ type: CGEventType, _ event: CGEvent) {
        // Ignore delayed copies only in the gesture recognizer. Always pass the original events through.
        guard keyObserver != nil, event.timestamp == 0 || event.timestamp > lastShiftEvent else { return }
        if event.timestamp != 0 { lastShiftEvent = event.timestamp }
        guard type == .flagsChanged, let target, !IsSecureEventInputEnabled(), hasKeyboardFocus,
              let native = NSEvent(cgEvent: event) else {
            composition.cancelShift()
            return
        }
        composition.observeShift(native, in: target)
    }

    private func stopWatchingCompletionKeys() {
        keyDowns = KeyDownDispatch()
        completionPID = 0
        lastShiftEvent = 0
        if let tap = tabTap { CFMachPortInvalidate(tap); tabTap = nil }
        if let tap = keyObserver { CFMachPortInvalidate(tap); keyObserver = nil }
    }

    var usesModifierGesture: Bool { composition.usesGlobeGesture || composition.usesShiftGesture }

    static func toggleModeFromHotKey(in host: AppInputHost) {
        let session = AppInputModeSession.shared
        if let controller = active, controller.targetHost == host, let target = controller.target,
           case .system(let client) = target, controller.inputHost(client) == host {
            let mode = session.enter(host, refresh: false) { TerminalFocus.probeGrid(client, cells: $0, allowUnconfirmedPTY: true) }
            controller.composition.applyInputMode(mode, client: target)
            if controller.composition.toggleInputMode(target) {
                session.toggled(to: controller.composition.inputMode, in: host)
            }
        } else {
            // The shortcut can arrive before the editor's first key opens an IMK client.
            let mode = session.enter(host, refresh: false)
            session.toggled(to: mode == .english ? .chinese : .english, in: host)
        }
    }

    static func cancelActiveGestures() {
        active?.globe = GlobeKeyState()
        active?.composition.cancelGestures()
    }

    static func observeGlobe(_ input: GlobeKeyState.Input?, at time: TimeInterval) {
        guard let controller = active, let target = controller.target, case .system(let host) = target else { return }
        let activeApp = FocusedInputSourceSelection.keyboardFocusApplication() ?? NSWorkspace.shared.frontmostApplication
        guard let input, AppInputModeSession.isInputSourceSelected(), target.allowsAssistance,
              controller.targetHost == controller.inputHost(host),
              let front = activeApp,
              AppInputHost.resolve(clientID: nil, foregroundID: front.bundleIdentifier,
                                   foregroundPID: front.processIdentifier, client: front) == controller.targetHost else {
            if controller.globe.isDown { cancelActiveGestures() }
            return
        }
        controller.routeGlobe(input, at: time, target: target)
    }

    static func sendGesture(_ chord: String, pressed: Bool, from front: NSRunningApplication) {
        let host = AppInputHost.resolve(clientID: nil, foregroundID: front.bundleIdentifier,
                                        foregroundPID: front.processIdentifier, client: front)
        guard AppInputModeSession.isInputSourceSelected(), !IsSecureEventInputEnabled(),
              let controller = active, controller.targetHost == host, let target = controller.target,
              case .system(let client) = target, controller.inputHost(client) == host else { return }
        if pressed { TerminalCompletion.shared.cancel() }
        let before = controller.composition.inputMode
        controller.composition.gestureKey(chord, pressed: pressed, target: target)
        // Reconverting a selection composes in Chinese even from English mode.
        if controller.composition.inputMode != before {
            AppInputModeSession.shared.toggled(to: controller.composition.inputMode, in: host)
        }
    }

    private func routeGlobe(_ input: GlobeKeyState.Input, at time: TimeInterval, target: CompositionTarget) {
        switch globe.consume(input, at: time) {
        case .pressed: composition.gestureKey(ShortcutKey.globeKey.chord, pressed: true, target: target)
        case .released: composition.gestureKey(ShortcutKey.globeKey.chord, pressed: false, target: target)
        case .cancelled: composition.cancelGestures()
        case nil: break
        }
    }

    private func inputHost(_ client: IMKTextInput) -> AppInputHost {
        let clientID = client.bundleIdentifier()
        let front = clientID?.isEmpty == false ? nil : NSWorkspace.shared.frontmostApplication
        return .resolve(clientID: clientID, foregroundID: front?.bundleIdentifier,
                        foregroundPID: front?.processIdentifier, client: client as AnyObject)
    }

    @discardableResult
    func attach(_ host: IMKTextInput, refresh: Bool, probeGrid: Bool = true) -> CompositionTarget.KeyReads? {
        CompositionTarget.KeyReads.invalidate()
        let client = CompositionTarget.system(host)
        let sameClient = target?.isSameClient(as: client) == true
        let currentHost = inputHost(host)
        let changed = !sameClient || targetHost != currentHost
        if refresh || changed { keyDowns = KeyDownDispatch() }
        if Self.active !== self {
            Self.active?.detach()
            Self.active = self
        }
        if changed {
            AppInputModeSession.shared.discardPendingGlobeEvents()
            globe = GlobeKeyState()
            // A reused proxy may already refer to the new app. Never send the old preedit to it.
            if sameClient { composition.cancelGestures(); composition.reset() } else { detach() }
            target = client
            targetHost = currentHost
        }
        let session = AppInputModeSession.shared
        var reads: CompositionTarget.KeyReads?
        let mode = session.enter(currentHost, refresh: refresh) { cells in
            // New terminals can receive a key before the background PTY scan or ZLE is ready.
            guard probeGrid else { return nil }
            let probe = CompositionTarget.KeyReads(client)
            let result = TerminalFocus.probeGrid(host, cells: cells, allowUnconfirmedPTY: true,
                                                 marked: { probe.marked(in: client) }, selected: { probe.selection(in: client) })
            if result != nil { reads = probe }
            return result
        }
        let watchesFocus = session.hasTerminalRule || InputFocus.supportsBrowser(currentHost.bundleID)
        composition.applyInputMode(mode, client: client, whenIdle: sameClient && watchesFocus)
        composition.applyDomainOverrides(session.domainOverrides)
        if refresh || changed { watchCompletionKeys() }
        if refresh, mode == .chinese {
            DispatchQueue.main.async { [weak self] in
                guard let self, Self.active === self, self.target != nil else { return }
                self.composition.preparePanel()
            }
        }
        return reads
    }

    func detach() {
        stopWatchingCompletionKeys()
        CompositionTarget.KeyReads.invalidate()
        if Self.active === self {
            TerminalCompletion.shared.cancel()
            TerminalEdits.shared.invalidate()
        }
        AppInputModeSession.shared.discardPendingGlobeEvents()
        globe = GlobeKeyState()
        composition.cancelGestures()
        if case let .system(host)? = target, let target, inputHost(host) == targetHost {
            composition.end(client: target, commit: false)
        } else { composition.reset() }
        target = nil
        targetHost = nil
    }

    func handle(_ event: NSEvent, host: IMKTextInput) -> Bool {
        // IMK may echo Fn-up inside the session tap's stopRecording. Attaching again
        // invalidates the in-flight selection read before globe.consume can deduplicate it.
        if globe.isRedundantRelease(event), composition.usesGlobeGesture, Self.active === self,
           target?.isSameClient(as: .system(host)) == true, targetHost == inputHost(host) {
            return false
        }
        let timing = event.type == .keyDown ? InputPerformance.start() : nil
        defer { InputPerformance.end(timing, .key) }
        if event.type == .keyDown {
            if IsSecureEventInputEnabled() {
                keyDowns = KeyDownDispatch()
            } else if keyDowns.isDuplicate(event, hasDeliveryFilter: Self.hasDeliveryFilter(for: completionPID)),
                      Self.active === self, let keyObserver,
                      CGEvent.tapIsEnabled(tap: keyObserver),
                      target?.isSameClient(as: .system(host)) == true, targetHost == inputHost(host) {
                return true
            }
            Self.lastInputAt = ProcessInfo.processInfo.systemUptime
            InputCacheMaintenance.shared.noteActivity()
        }
        let observedByTap = keyObserver != nil
        let reads = attach(host, refresh: false, probeGrid: event.type == .keyDown)
        let client = CompositionTarget.system(host)
        if !observedByTap, event.type == .flagsChanged { composition.observeShift(event, in: client) }
        if usesModifierGesture {
            let isKey = event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged
            if composition.usesGlobeGesture, (globe.isDown || (isKey && event.keyCode == UInt16(kVK_Function))),
               let input = GlobeKeyState.Input(event) {
                routeGlobe(input, at: event.timestamp, target: client)
            }
            if event.type == .leftMouseDown {
                let mark = client.marked
                if mark.location != NSNotFound && mark.length > 0 {
                    var inside = ObjCBool(false)
                    let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
                    _ = host.characterIndex(for: point, tracking: Int(kIMKNearestBoundaryMode), inMarkedRange: &inside)
                    if !inside.boolValue { composition.end(client: client, commit: true) }
                } else {
                    composition.mouseDown(in: client)
                }
                return false
            }
            if event.type != .keyDown || event.keyCode == UInt16(kVK_Function) || globe.isDown { return false }
        }
        let before = composition.inputMode
        let filtering = AppInputModeSession.shared.terminalCompletionActive && TerminalCompletion.shared.isEditing
        let handled = composition.handle(event, client: client, terminalMenuActive: filtering, probeReads: reads)
        if event.type == .keyDown, !handled {
            TerminalEdits.shared.noteInput(in: targetHost?.bundleID, at: Self.lastInputAt)
        }
        if composition.inputMode != before, let targetHost {
            AppInputModeSession.shared.toggled(to: composition.inputMode, in: targetHost)
        }
        if event.type == .keyDown, AppInputModeSession.shared.terminalCompletionActive {
            if !handled, composition.allowsTerminalCompletion, !IsSecureEventInputEnabled(),
               let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == targetHost?.bundleID {
                let pid = front.processIdentifier
                if let placement = Self.terminalPlacement(for: pid) {
                    TerminalCompletion.shared.observe(event, pid: pid, placement: placement)
                } else {
                    TerminalCompletion.shared.cancel()
                }
            } else {
                TerminalCompletion.shared.cancel()
            }
        }
        return handled
    }

    static func terminalPlacement(for pid: pid_t) -> TerminalCompletion.Placement? {
        guard let controller = active, let target = controller.target else { return nil }
        return .init(isCurrent: { [weak controller] in
            guard let controller, Self.active === controller, controller.target?.isSameClient(as: target) == true,
                  case .system(let host) = target, controller.composition.allowsTerminalCompletion,
                  AppInputModeSession.shared.terminalCompletionActive, AppInputModeSession.isInputSourceSelected(),
                  AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                  let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
                  front.bundleIdentifier == controller.targetHost?.bundleID,
                  controller.inputHost(host) == controller.targetHost, target.allowsAssistance else { return false }
            return true
        }, measure: { target.placement(caret: 0) })
    }

    func commitComposition(_ host: IMKTextInput) {
        CompositionTarget.KeyReads.invalidate()
        guard let target, target.isSameClient(as: .system(host)),
              inputHost(host) == targetHost else { return }
        composition.end(client: target, commit: true)
    }

    func deactivateServer(_ host: IMKTextInput?) {
        if let host, let target, !target.isSameClient(as: .system(host)) { return }
        detach()
    }

    func willClose() {
        stopWatchingCompletionKeys()
        CompositionTarget.KeyReads.invalidate()
        composition.cancelGestures()
        composition.reset()
        target = nil
    }
}

@objc(AIMEInputController)
final class InputController: IMKInputController {
    @MainActor static var lastInputAt: TimeInterval { InputControllerCore.lastInputAt }
    private let core: InputControllerCore = MainActor.assumeIsolated { InputControllerCore() }

    @MainActor fileprivate static func toggleModeFromHotKey(in host: AppInputHost) {
        InputControllerCore.toggleModeFromHotKey(in: host)
    }

    @MainActor fileprivate static func cancelActiveGestures() {
        InputControllerCore.cancelActiveGestures()
    }

    @MainActor fileprivate static func observeGlobe(_ input: GlobeKeyState.Input?, at time: TimeInterval) {
        InputControllerCore.observeGlobe(input, at: time)
    }

    @MainActor fileprivate static func sendGesture(_ chord: String, pressed: Bool, from front: NSRunningApplication) {
        InputControllerCore.sendGesture(chord, pressed: pressed, from: front)
    }

    @MainActor static func terminalPlacement(for pid: pid_t) -> TerminalCompletion.Placement? {
        InputControllerCore.terminalPlacement(for: pid)
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        let base = super.recognizedEvents(sender)
        let core = self.core
        return MainActor.assumeIsolated {
            guard core.usesModifierGesture else { return base }
            // IMK no longer supplies default mouse handling when a modifier mask is requested.
            return base | Int(NSEvent.EventTypeMask([.flagsChanged, .keyUp, .leftMouseDown]).rawValue)
        }
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        let host = IMKCallbackBox(value: sender as? IMKTextInput ?? client())
        let core = self.core
        MainActor.assumeIsolated {
            if let host = host.value { core.attach(host, refresh: true) }
        }
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, let host = sender as? IMKTextInput else { return false }
        let payload = IMKCallbackBox(value: (event, host))
        let core = self.core
        return MainActor.assumeIsolated {
            core.handle(payload.value.0, host: payload.value.1)
        }
    }

    override func commitComposition(_ sender: Any!) {
        guard let host = sender as? IMKTextInput else { return }
        let payload = IMKCallbackBox(value: host)
        let core = self.core
        MainActor.assumeIsolated {
            core.commitComposition(payload.value)
        }
    }

    override func deactivateServer(_ sender: Any!) {
        let payload = IMKCallbackBox(value: sender as? IMKTextInput)
        let core = self.core
        MainActor.assumeIsolated {
            core.deactivateServer(payload.value)
        }
        super.deactivateServer(sender)
    }

    override func inputControllerWillClose() {
        let core = self.core
        MainActor.assumeIsolated {
            core.willClose()
        }
        super.inputControllerWillClose()
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu()
        menu.addItem(withTitle: "设置…", action: #selector(openSettings(_:)), keyEquivalent: "")
        let version = NSMenuItem(title: Self.versionMenuTitle(), action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(.separator())
        let privacy = menu.addItem(withTitle: "临时隐私模式", action: #selector(togglePrivacy(_:)), keyEquivalent: "")
        privacy.state = MainActor.assumeIsolated { TemporaryPrivacyMode.enabled ? .on : .off }
        privacy.toolTip = "暂停学习、输入统计、AI 建议及听写历史。听写仅使用本机识别。重启 AIME 后关闭。"
        menu.addItem(withTitle: "输入模式自检…", action: #selector(showDiagnostic(_:)), keyEquivalent: "")
        let measuring = MainActor.assumeIsolated { InputPerformance.enabled }
        menu.addItem(withTitle: measuring ? "停止性能采样并清空" : "开启性能采样", action: #selector(toggleSampling(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "查看性能诊断…", action: #selector(showPerformance(_:)), keyEquivalent: "")
        let recent = MainActor.assumeIsolated { TemporaryPrivacyMode.enabled ? [] : DictationHistory.shared.entries }
        if !recent.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: "最近听写（点按复制）", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for entry in recent {
                func addCopy(_ text: String, prefix: String) {
                    let item = NSMenuItem(title: prefix + DictationHistory.title(for: text), action: #selector(copyDictation(_:)), keyEquivalent: "")
                    item.representedObject = text
                    item.toolTip = text
                    item.indentationLevel = 1
                    menu.addItem(item)
                }
                let polished = entry.text != entry.original
                addCopy(entry.text, prefix: polished ? "润色　" : "")
                if polished {
                    addCopy(entry.original, prefix: "原文　")
                    if MainActor.assumeIsolated({ DictationHistory.shared.restorable == entry.id }) {
                        let undo = menu.addItem(withTitle: "恢复这次听写的原文", action: #selector(restoreDictation(_:)), keyEquivalent: "")
                        undo.indentationLevel = 2
                        undo.representedObject = entry.id.uuidString
                    }
                }
            }
        }
        return menu
    }

    static func versionMenuTitle() -> String {
        "版本 \(MCPServer.bundleVersion())"
    }

    @MainActor @objc private func openSettings(_ sender: Any?) {
        SettingsWindow.shared.show()
    }

    @MainActor @objc private func togglePrivacy(_ sender: Any?) {
        TemporaryPrivacyMode.enabled.toggle()
        Self.diagnosticPanel.orderOut(nil)
    }

    @MainActor private static let diagnosticPanel: NSPanel = {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "AIME 输入模式自检"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        return panel
    }()

    @MainActor @objc private func toggleSampling(_ sender: Any?) {
        InputPerformance.setEnabled(!InputPerformance.enabled)
        showPerformance(sender)
    }

    @MainActor @objc private func showPerformance(_ sender: Any?) {
        let status: String
        if TemporaryPrivacyMode.enabled || IsSecureEventInputEnabled() {
            status = "隐私模式或安全输入期间暂停性能诊断。"
        } else {
            status = ["Rust · Rime　" + (OfflineInput.decoderReady ? "本机模型已预热" : "本机模型按需加载"),
                      InputControllerCore.indexStatus, InputPerformance.snapshot()].joined(separator: "\n")
        }
        presentDiagnostic("AIME 性能诊断", status: status, width: 550)
    }

    @MainActor @objc private func showDiagnostic(_ sender: Any?) {
        let status = [
            InputControllerCore.diagnostic,
            "悬浮补全　" + (TemporaryPrivacyMode.enabled || IsSecureEventInputEnabled() ? "暂停" : PinyinComposition.inlineStatus),
            "辅助功能　" + (AXIsProcessTrusted() ? "已授权" : "未授权，可能影响焦点识别"),
            "安全输入　" + (IsSecureEventInputEnabled() ? "已开启" : "未开启"),
            "输入源　" + (AppInputModeSession.isInputSourceSelected() ? "已选中 AIME" : "未选中 AIME"),
            "解锁恢复　" + UnlockInputSourceMonitor.recoveryStatus,
            "临时隐私模式　" + (TemporaryPrivacyMode.enabled ? "已开启" : "未开启")
        ].joined(separator: "\n")
        presentDiagnostic("AIME 输入模式自检", status: status, width: 400)
    }

    @MainActor private func presentDiagnostic(_ title: String, status: String, width: CGFloat) {
        let panel = Self.diagnosticPanel
        panel.title = title
        let label = NSTextField(wrappingLabelWithString: status)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 6
        label.attributedStringValue = NSAttributedString(string: status, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .paragraphStyle: paragraph, .foregroundColor: NSColor.labelColor
        ])
        label.preferredMaxLayoutWidth = width
        let height = ceil(label.fittingSize.height)
        panel.setContentSize(NSSize(width: width + 40, height: height + 40))
        label.frame = NSRect(x: 20, y: 20, width: width, height: height)
        panel.contentView?.subviews = [label]
        if !panel.isVisible { panel.center() }
        panel.orderFrontRegardless()
    }

    /// IMK passes the chosen menu item inside a dictionary.
    @MainActor @objc private func restoreDictation(_ sender: Any?) {
        let item = (sender as? [String: Any])?[kIMKCommandMenuItemName] as? NSMenuItem ?? sender as? NSMenuItem
        guard let raw = item?.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        Task { @MainActor in
            if !(await DictationHistory.shared.restore(id)) { NSSound.beep() }
        }
    }

    @MainActor @objc private func copyDictation(_ sender: Any?) {
        guard !TemporaryPrivacyMode.enabled else { return }
        let item = (sender as? [String: Any])?[kIMKCommandMenuItemName] as? NSMenuItem ?? sender as? NSMenuItem
        guard let text = item?.representedObject as? String else { return }
        DictationHistory.shared.copy(text)
    }
}
