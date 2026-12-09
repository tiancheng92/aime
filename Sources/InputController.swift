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
        let focus = BrowserFocus.shared
        let session = AppInputModeSession(store: try? PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: nil)) { id, refresh in
            guard let id else { focus.stop(); return .unknown }
            return focus.context(for: id, refresh: refresh)
        }
        focus.onConfirmedContext = { [weak session] id, context in session?.browserChanged(in: id, to: context) }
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
    private var gestureBindings: [GestureAction: [GestureBinding]] = [:]
    private var gesturePID: pid_t?
    private var managesGestures = false
    private let readBrowserContext: ((String?, Bool) -> BrowserInputContext)?
    private var browserRules = BrowserRules()
    private var browserContext = BrowserInputContext.unknown
    private var browserMode: AppInputMode?

    init(store: PinyinLexicon?, readBrowserContext: ((String?, Bool) -> BrowserInputContext)? = nil) {
        self.store = store
        self.readBrowserContext = readBrowserContext
        if let store {
            ruleObserver = DistributedNotificationCenter.default().addObserver(
                forName: .pinyinAppRulesChanged, object: store.databaseURL.path, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.rulesChanged = true
                    self?.prepareBrowser(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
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
            }, onPress: { front in
                InputController.sendGesture(chord, pressed: true, from: front)
            })
            gestureHotKeys[chord] = hotKey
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
            let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            self.updateModeHotKey()
            self.prepareBrowser(id)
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
        // A visit can end even when the user never types in the intervening application.
        if host != activeHost { activeHost = nil }
        updateModeHotKey()
        prepareBrowser(host.bundleID)
    }

    private var hasBrowserRules: Bool { browserRules.addressBarMode != nil || !browserRules.sites.isEmpty }

    private func prepareBrowser(_ bundleID: String?) {
        guard let readBrowserContext else { return }
        if sourceSelected, BrowserFocus.supports(bundleID), let saved = try? store?.browserRules() {
            browserRules = saved
        } else {
            browserRules = BrowserRules()
        }
        _ = readBrowserContext(hasBrowserRules ? bundleID : nil, true)
    }

    // Focus can visit the address bar and return without a single key reaching IMK.
    func browserChanged(in bundleID: String, to context: BrowserInputContext) {
        guard activeHost?.bundleID == bundleID, context != browserContext, hasBrowserRules else { return }
        updateBrowser(context)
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

    func enter(_ host: AppInputHost, refresh: Bool) -> AppInputMode {
        if host != activeHost {
            activeHost = host
            rule = nil
            manual = nil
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
        if let readBrowserContext, BrowserFocus.supports(host.bundleID) {
            if sourceSelected, reload, let saved = try? store?.browserRules() { browserRules = saved }
            let context = hasBrowserRules ? readBrowserContext(host.bundleID, refresh) : .unknown
            if context == .pending { return rule ?? defaultMode }
            if context != browserContext || reload { updateBrowser(context) }
        }
        if browserMode == nil && (rule != previousRule || (rule == nil && defaultMode != previousDefault)) {
            manual = nil
        }
        return manual ?? browserMode ?? rule ?? defaultMode
    }

    func toggled(to mode: AppInputMode, in host: AppInputHost) {
        if host == activeHost { manual = mode }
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

    var usesGlobeGesture: Bool { composition.usesGlobeGesture }

    static func toggleModeFromHotKey(in host: AppInputHost) {
        let session = AppInputModeSession.shared
        let mode = session.enter(host, refresh: false)
        if let controller = active, controller.targetHost == host, let target = controller.target,
           case .system(let client) = target, controller.inputHost(client) == host {
            controller.composition.applyInputMode(mode, client: target)
            if controller.composition.toggleInputMode(target) {
                session.toggled(to: controller.composition.inputMode, in: host)
            }
        } else {
            // The shortcut can arrive before the editor's first key opens an IMK client.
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
        controller.composition.gestureKey(chord, pressed: pressed, target: target)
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

    func attach(_ host: IMKTextInput, refresh: Bool) {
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
        let mode = AppInputModeSession.shared.enter(currentHost, refresh: refresh)
        composition.applyInputMode(mode, client: client, whenIdle: sameClient && BrowserFocus.supports(currentHost.bundleID))
    }

    func detach() {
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
        attach(host, refresh: false)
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
        let handled = composition.handle(event, client: client)
        if composition.inputMode != before, let targetHost {
            AppInputModeSession.shared.toggled(to: composition.inputMode, in: targetHost)
        }
        return handled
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

    @MainActor fileprivate static func sendGesture(_ chord: String, pressed: Bool, from front: NSRunningApplication) {
        InputControllerCore.sendGesture(chord, pressed: pressed, from: front)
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

    static func versionMenuTitle(bundle: Bundle = .main) -> String {
        let short = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch (short?.isEmpty == false ? short : nil, build?.isEmpty == false ? build : nil) {
        case let (s?, b?) where s != b: return "版本 \(s) (\(b))"
        case let (s?, _): return "版本 \(s)"
        case let (_, b?): return "版本 \(b)"
        default: return "版本 dev"
        }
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
