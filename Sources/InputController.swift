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
    static let shared: AppInputModeSession = {
        let focus = InputFocus.shared
        let session = AppInputModeSession(
            store: try? PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: nil),
            readFocus: { focus.context(for: $0, request: $1, refresh: $2) }
        )
        focus.onSupportChanged = { [weak session] id in session?.browserSupportChanged(in: id) }
        focus.onConfirmedContext = { [weak session] id, context in session?.focusChanged(in: id, to: context) }
        focus.onTerminalFocusLost = { [weak session] in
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
    private var sourceSelected = true
    private var modeHotKey: ModeSwitchHotKey?
    private(set) static var gestureRegistrationError: String?
    private let globeMonitor = GlobeKeyMonitor { input, time in
        InputController.observeGlobe(input, at: time)
    }
    fileprivate func discardPendingGlobeEvents() { globeMonitor.discardPending() }
    private var gestureHotKeys: [String: ModeSwitchHotKey] = [:]
    private var returnHotKeys: [String: ModeSwitchHotKey] = [:]
    private var previousSourceID: String?
    private var gestureBindings: [GestureAction: [GestureBinding]] = [:]
    private var gesturePID: pid_t?
    private var managesGestures = false
    private let supportsBrowser: (String?) -> Bool
    typealias FocusReader = (String?, InputFocusRequest, Bool) -> InputFocusSnapshot
    private let readFocus: FocusReader?
    private var terminalMode: AppInputMode?
    private var terminalManual: AppInputMode?
    private var inTerminal = false
    private var terminalWindow: TerminalWindow?
    var hasTerminalRule: Bool { terminalMode != nil }
    private var completion = PinyinLexicon.TerminalCompletionSettings()
    var terminalCompletionActive: Bool { completion.enabled && inTerminal }
    private var browserRules = BrowserRules()
    private var browserContext = BrowserInputContext.unknown
    private var browserMode: AppInputMode?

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
        let keys = Dictionary(settings.allGestureKeys.filter { $0.chord != globe }.map { ($0.chord, $0) },
                              uniquingKeysWith: { first, _ in first })
        gestureHotKeys = gestureHotKeys.filter { keys[$0.key] != nil }
        var registeredCaps = false
        var conflicts: [String] = []
        for (chord, key) in keys {
            let hotKey = gestureHotKeys[chord] ?? ModeSwitchHotKey(requiresCommand: false, onRelease: { front in
                InputController.sendGesture(chord, pressed: false, from: front)
            }, onPress: { [weak self] front in
                // Without an editor to reconvert in, the reconvert key still switches input sources.
                if !InputController.sendGesture(chord, pressed: true, from: front),
                   ShortcutSettings.shared.gestureActions(for: chord)[.single] == .reconvert {
                    self?.switchInputSource()
                }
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
        updateReturnHotKeys(front: ownWindow ? nil : front)
        if foreground != nil {
            Self.gestureRegistrationError = conflicts.isEmpty ? nil : "无法注册“" + conflicts.sorted().joined(separator: "、") + "”，请检查与其他快捷键的冲突。"
        }
        CapsLockMapping.shared.update(enabled: sourceSelected && settings.usesLanguageKey && (foreground == nil || registeredCaps))
    }

    /// While another input source is active, the reconvert key switches back, so it toggles both ways.
    private func updateReturnHotKeys(front: NSRunningApplication?) {
        let keys = sourceSelected ? [] : ShortcutSettings.shared.gestures(for: .reconvert)
            .filter { $0.gesture == .single && !$0.key.chord.isEmpty && !$0.key.isSystemShortcut }
            .map(\.key)
            // A bare key would stop typing in the other input source.
            .filter { $0.parts.map { !$0.modifiers.intersection([.command, .control, .option]).isEmpty } ?? false }
        let chords = Set(keys.map(\.chord))
        returnHotKeys = returnHotKeys.filter { chords.contains($0.key) }
        for key in keys {
            let hotKey = returnHotKeys[key.chord] ?? ModeSwitchHotKey(requiresCommand: false) { [weak self] _ in
                self?.switchInputSource()
            }
            returnHotKeys[key.chord] = hotKey
            hotKey.update(pid: front?.processIdentifier, binding: key)
        }
    }

    /// The other input source the reconvert key returns to; the system's own ⌘Space does the same.
    func switchInputSource() {
        if Self.isInputSourceSelected() {
            if let source = InputSourceSetup.otherKeyboardSource(preferring: previousSourceID) { TISSelectInputSource(source) }
        } else if let source = InputSourceSetup.aimeSource() {
            TISSelectInputSource(source)
        }
    }

    private func observeInputSource() {
        let changed: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.sourceSelected = Self.isInputSourceSelected()
            if !self.sourceSelected, let id = InputSourceSetup.currentSourceID { self.previousSourceID = id }
            let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            self.updateModeHotKey()
            self.prepareFocus(id)
        }
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        sourceObserver = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { changed() }
        }
        changed()
    }

    isolated deinit {
        if let ruleObserver { DistributedNotificationCenter.default().removeObserver(ruleObserver) }
        if let sourceObserver { DistributedNotificationCenter.default().removeObserver(sourceObserver) }
        if let focusObserver { NSWorkspace.shared.notificationCenter.removeObserver(focusObserver) }
    }

    func foregroundChanged(to host: AppInputHost) {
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
                TerminalShell.shared.setEnabled(mode != nil || options.enabled)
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
        if hasBrowserRules, snapshot.browser != browserContext { updateBrowser(snapshot.browser) }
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
        case .terminal: inTerminal = true
        case .ordinary: inTerminal = false
        case .windowOnly(let cells):
            // A repeated click can hide both the caret and selection without a
            // focus change. Keep the current mode, including a manual override.
            guard let matches = snapshot.shellDirection ?? probeGrid(cells) else { return }
            inTerminal = matches
        case .unknown:
            inTerminal = false
        }
        if !inTerminal {
            terminalManual = nil
            if managesGestures && completion.enabled { TerminalCompletion.shared.cancel() }
        }
    }

    private func updateBrowser(_ context: BrowserInputContext) {
        let mode: AppInputMode?
        switch context {
        case .addressBar: mode = browserRules.addressBarMode
        case .page(let hostname): mode = browserRules.mode(forHost: hostname)
        case .unknown: mode = nil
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
            rulesChanged = true
        }
        let reload = refresh || rulesChanged
        let previousRule = rule
        let previousDefault = defaultMode
        if reload, let updated = try? store?.inputModes(for: host.bundleID) {
            rule = updated.rule
            defaultMode = updated.defaultMode
            rulesChanged = false
        }
        if let readFocus {
            if reload { loadFocusRules(host.bundleID) }
            let snapshot = readFocus(host.bundleID, focusRequest, refresh)
            if focusRequest.terminal { updateTerminal(snapshot, probeGrid: probeGrid) }
            let context = hasBrowserRules ? snapshot.browser : .unknown
            if context == .pending, !(inTerminal && hasTerminalRule) { return rule ?? defaultMode }
            if context != browserContext || reload { updateBrowser(context) }
        }
        if browserMode == nil && (rule != previousRule || (rule == nil && defaultMode != previousDefault)) {
            manual = nil
        }
        if inTerminal, let terminalMode { return terminalManual ?? terminalMode }
        return manual ?? browserMode ?? rule ?? defaultMode
    }

    func toggled(to mode: AppInputMode, in host: AppInputHost) {
        guard host == activeHost else { return }
        if inTerminal && hasTerminalRule { terminalManual = mode } else { manual = mode }
        if managesGestures && completion.enabled { TerminalCompletion.shared.cancel() }
    }
}

private struct IMKCallbackBox<Value>: @unchecked Sendable {
    let value: Value
}

@MainActor
private final class InputControllerCore {
    private(set) static var lastInputAt: TimeInterval = 0
    private static weak var active: InputControllerCore?
    private let composition = PinyinComposition()
    private var target: CompositionTarget?
    private var targetHost: AppInputHost?
    private var globe = GlobeKeyState()

    init() {
        composition.switchInputSource = { AppInputModeSession.shared.switchInputSource() }
    }

    var usesGlobeGesture: Bool { composition.usesGlobeGesture }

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

    /// False when no editor took the gesture, for example before the app's first key opens an IMK client.
    @discardableResult
    static func sendGesture(_ chord: String, pressed: Bool, from front: NSRunningApplication) -> Bool {
        let host = AppInputHost.resolve(clientID: nil, foregroundID: front.bundleIdentifier,
                                        foregroundPID: front.processIdentifier, client: front)
        guard AppInputModeSession.isInputSourceSelected(), !IsSecureEventInputEnabled(),
              let controller = active, controller.targetHost == host, let target = controller.target,
              case .system(let client) = target, controller.inputHost(client) == host else { return false }
        if pressed { TerminalCompletion.shared.cancel() }
        let before = controller.composition.inputMode
        let handled = controller.composition.gestureKey(chord, pressed: pressed, target: target)
        // Reconverting a selection composes in Chinese even from English mode.
        if controller.composition.inputMode != before {
            AppInputModeSession.shared.toggled(to: controller.composition.inputMode, in: host)
        }
        return handled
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

    func attach(_ host: IMKTextInput, refresh: Bool, probeGrid: Bool = true) {
        let client = CompositionTarget.system(host)
        let sameClient = target?.isSameClient(as: client) == true
        let currentHost = inputHost(host)
        if Self.active !== self {
            Self.active?.detach()
            Self.active = self
        }
        if !sameClient || targetHost != currentHost {
            AppInputModeSession.shared.discardPendingGlobeEvents()
            globe = GlobeKeyState()
            // A reused proxy may already refer to the new app. Never send the old preedit to it.
            if sameClient { composition.cancelGestures(); composition.reset() } else { detach() }
            target = client
            targetHost = currentHost
        }
        let session = AppInputModeSession.shared
        let mode = session.enter(currentHost, refresh: refresh) { cells in
            // New terminals can receive a key before the background PTY scan or ZLE is ready.
            probeGrid ? TerminalFocus.probeGrid(host, cells: cells, allowUnconfirmedPTY: true) : nil
        }
        let watchesFocus = session.hasTerminalRule || InputFocus.supportsBrowser(currentHost.bundleID)
        composition.applyInputMode(mode, client: client, whenIdle: sameClient && watchesFocus)
    }

    func detach() {
        if Self.active === self { TerminalCompletion.shared.cancel() }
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
        if event.type == .keyDown { Self.lastInputAt = ProcessInfo.processInfo.systemUptime }
        attach(host, refresh: false, probeGrid: event.type == .keyDown)
        let client = CompositionTarget.system(host)
        if composition.usesGlobeGesture {
            let isKey = event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged
            if (globe.isDown || (isKey && event.keyCode == UInt16(kVK_Function))), let input = GlobeKeyState.Input(event) {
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
        let handled = composition.handle(event, client: client, terminalMenuActive: filtering)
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
        guard let target, target.isSameClient(as: .system(host)),
              inputHost(host) == targetHost else { return }
        composition.end(client: target, commit: true)
    }

    func deactivateServer(_ host: IMKTextInput?) {
        if let host, let target, !target.isSameClient(as: .system(host)) { return }
        detach()
    }

    func willClose() {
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

    @discardableResult
    @MainActor fileprivate static func sendGesture(_ chord: String, pressed: Bool, from front: NSRunningApplication) -> Bool {
        InputControllerCore.sendGesture(chord, pressed: pressed, from: front)
    }

    @MainActor static func terminalPlacement(for pid: pid_t) -> TerminalCompletion.Placement? {
        InputControllerCore.terminalPlacement(for: pid)
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        let base = super.recognizedEvents(sender)
        let core = self.core
        return MainActor.assumeIsolated {
            guard core.usesGlobeGesture else { return base }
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
        let recent = MainActor.assumeIsolated { DictationHistory.shared.items }
        if !recent.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: "最近听写（点按复制）", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for text in recent {
                let item = NSMenuItem(title: DictationHistory.title(for: text), action: #selector(copyDictation(_:)), keyEquivalent: "")
                item.representedObject = text
                item.toolTip = text
                item.indentationLevel = 1
                menu.addItem(item)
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

    /// IMK passes the chosen menu item inside a dictionary.
    @MainActor @objc private func copyDictation(_ sender: Any?) {
        let item = (sender as? [String: Any])?[kIMKCommandMenuItemName] as? NSMenuItem ?? sender as? NSMenuItem
        guard let text = item?.representedObject as? String else { return }
        DictationHistory.shared.copy(text)
    }
}
