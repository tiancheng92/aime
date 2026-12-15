import AppKit
import Carbon
import os

enum InputSourceSetup {
    fileprivate static var modeID: String? {
        let modes = Bundle.main.object(forInfoDictionaryKey: "ComponentInputModeDict") as? [String: Any]
        return (modes?["tsVisibleInputModeOrderedArrayKey"] as? [String])?.first
    }

    fileprivate static var selectedID: String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
    }

    static var currentSourceID: String? { selectedID }

    /// This input method's selectable mode.
    static func aimeSource() -> TISInputSource? { modeID.flatMap(enabledSource) }

    /// An enabled keyboard input source other than AIME: `preferred` when still enabled, else ABC or the first one.
    static func otherKeyboardSource(preferring preferred: String?) -> TISInputSource? {
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsEnabled as String: true,
            kTISPropertyInputSourceIsSelectCapable as String: true
        ]
        let sources = (TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? [])
            .filter { property($0, kTISPropertyBundleID) != Bundle.main.bundleIdentifier || Bundle.main.bundleIdentifier == nil }
        func id(_ source: TISInputSource) -> String? { property(source, kTISPropertyInputSourceID) }
        return sources.first { preferred != nil && id($0) == preferred }
            ?? sources.first { id($0) == UnlockSelection.abc }
            ?? sources.first
    }

    private static func property(_ source: TISInputSource, _ key: CFString) -> String? {
        TISGetInputSourceProperty(source, key).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
    }

    static func desktopReady(session: [String: Any]?, frontmost: String?, secureInput: Bool) -> Bool {
        guard let session, let frontmost, frontmost != "com.apple.loginwindow", !secureInput else { return false }
        return session[kCGSessionLoginDoneKey as String] as? Bool == true &&
               session[kCGSessionOnConsoleKey as String] as? Bool == true &&
               session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    // A source-change notification on the unlocked desktop may be a user
    // choice even while secure input prevents us from selecting anything.
    fileprivate static var sessionReady: Bool {
        desktopReady(session: CGSessionCopyCurrentDictionary() as? [String: Any],
                     frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                     secureInput: false)
    }

    fileprivate static var desktopReady: Bool {
        !IsSecureEventInputEnabled() && sessionReady
    }

    fileprivate static func enabledSource(_ modeID: String) -> TISInputSource? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let filter: [String: Any] = [
            kTISPropertyBundleID as String: bundleID,
            kTISPropertyInputSourceID as String: modeID,
            kTISPropertyInputSourceIsEnabled as String: true,
            kTISPropertyInputSourceIsSelectCapable as String: true
        ]
        let sources = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource]
        return sources?.first
    }

    static func selectAtLogin() -> Bool {
        guard let modeID else { return false }
        return selectAtLogin(sessionReady: { desktopReady }, isSelected: { selectedID == modeID },
                             selectIfEnabled: {
            guard let source = enabledSource(modeID), desktopReady else { return false }
            return TISSelectInputSource(source) == noErr
        }, wait: {
            let next = Date(timeIntervalSinceNow: 1)
            RunLoop.current.run(until: next)
            if next.timeIntervalSinceNow > 0 { Thread.sleep(until: next) }
        })
    }

    static func selectAtLogin(sessionReady: () -> Bool, isSelected: () -> Bool, selectIfEnabled: () -> Bool, wait: () -> Void) -> Bool {
        var requested = false
        for attempt in 0...30 {
            if sessionReady() {
                if isSelected() { return true }
                // TIS can accept a request before the new selection is visible.
                if !requested, selectIfEnabled() {
                    requested = true
                    if isSelected() { return true }
                }
            }
            if attempt < 30 { wait() }
        }
        return false
    }

    @MainActor
    static func openSettings() {
        let app = Bundle.main
        var status = TISRegisterInputSource(app.bundleURL as CFURL)
        if status == noErr, let identifier = app.bundleIdentifier {
            let filter = [kTISPropertyInputSourceID as String: identifier] as CFDictionary
            if let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
               let parent = sources.first {
                status = TISEnableInputSource(parent)
            }
        }
        if status != noErr {
            let alert = NSAlert()
            alert.messageText = "系统暂时无法启用 AIME"
            alert.informativeText = "请在键盘设置中添加输入法。系统状态码 \(status)。"
            alert.runModal()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?InputSources") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct UnlockSelection {
    static let abc = "com.apple.keylayout.ABC"
    static let maxWait: TimeInterval = 120
    let modeID: String
    private var lastDesktopSource: String?
    private enum Phase { case desktop, locked, returning, selecting }
    private var phase = Phase.desktop
    private var lastResult = "等待锁屏"
    var recoveryStatus: String {
        switch phase {
        case .desktop: lastResult
        case .locked: "已锁屏"
        case .returning: attempts == 0 ? "等待桌面就绪" : "等待重试"
        case .selecting: "正在恢复（第 \(attempts) 次）"
        }
    }
    private var unlockedAt: TimeInterval = 0
    private var attempts = 0
    private(set) var requestID = 0
    var awaitingDesktop: Bool { phase == .returning }
    var restoring: Bool { awaitingDesktop || phase == .selecting }

    init(modeID: String) { self.modeID = modeID }

    mutating func lock() {
        if restoring { lastDesktopSource = nil }
        phase = .locked
    }

    @discardableResult
    mutating func unlock(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        // A repeated notification must not extend the wait or restart a request.
        guard phase == .locked else { return false }
        guard lastDesktopSource == modeID else {
            phase = .desktop
            lastResult = "锁屏前未确认使用 AIME，已跳过"
            return false
        }
        unlockedAt = now
        attempts = 0
        phase = .returning
        return true
    }

    mutating func expire() {
        if restoring {
            phase = .desktop
            lastDesktopSource = nil
            lastResult = "恢复条件已改变，已停止"
        }
    }

    func canContinue(at now: TimeInterval, lastInputAt: TimeInterval) -> Bool {
        restoring && lastInputAt < unlockedAt && now - unlockedAt < Self.maxWait
    }

    func retryDelay(at now: TimeInterval) -> TimeInterval {
        if attempts > 0 { return 0.25 * Double(attempts) }
        return now - unlockedAt < 3 ? 0.1 : 0.5
    }

    func isCurrent(_ request: Int) -> Bool {
        phase == .selecting && request == requestID
    }

    mutating func complete(_ request: Int, restored: Bool) {
        guard isCurrent(request) else { return }
        if restored {
            phase = .desktop
            lastDesktopSource = modeID
            lastResult = "已恢复 AIME"
        } else if attempts < 3 {
            phase = .returning
        } else {
            expire()
            lastResult = "已尝试 \(attempts) 次，未能恢复"
        }
    }

    mutating func observe(source: String?, desktopReady: Bool, sourceChanged: Bool, targetReady: Bool = true) -> Bool {
        // Secure input may force ABC even after loginwindow has gone away.
        // A different layout on the returned desktop is a new choice.
        if !desktopReady && awaitingDesktop && sourceChanged, let source, source != Self.abc && source != modeID {
            expire()
        }
        guard desktopReady, let source else {
            if sourceChanged && phase == .selecting { expire() }
            return false
        }
        if phase == .locked {
            // The desktop can become active just before the unlock notification arrives.
            if sourceChanged && source != modeID { lastDesktopSource = nil }
            return false
        }
        // An input-source change on the returned desktop can be a manual selection.
        if phase == .selecting && !sourceChanged { return false }
        if awaitingDesktop {
            // The system may announce AIME before attaching an IMK client.
            if sourceChanged && source == modeID && attempts == 0 { return false }
            if !sourceChanged && (source == Self.abc || source == modeID) {
                guard targetReady else { return false }
                phase = .selecting
                attempts += 1
                requestID &+= 1
                return true
            }
        }
        if restoring { lastResult = source == modeID ? "已选中 AIME" : "输入源已改变，已停止" }
        phase = .desktop
        lastDesktopSource = source
        return false
    }
}

@MainActor
final class UnlockInputSourceMonitor: NSObject {
    private static weak var current: UnlockInputSourceMonitor?
    static var recoveryStatus: String { current?.state.recoveryStatus ?? "未启用" }
    private var state: UnlockSelection
    private var retry: Timer?
    private let lastInputAt: @MainActor () -> TimeInterval
    private let notifications = DistributedNotificationCenter.default()

    init?(modeID: String? = InputSourceSetup.modeID, lastInputAt: @escaping @MainActor () -> TimeInterval) {
        guard let mode = modeID else { return nil }
        state = UnlockSelection(modeID: mode)
        self.lastInputAt = lastInputAt
        super.init()
        Self.current = self
        for (name, action) in [("com.apple.screenIsLocked", #selector(locked)),
                               ("com.apple.screenIsUnlocked", #selector(unlocked)),
                               (kTISNotifySelectedKeyboardInputSourceChanged as String, #selector(sourceChanged))] {
            notifications.addObserver(self, selector: action, name: Notification.Name(name),
                                      object: nil, suspensionBehavior: .deliverImmediately)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activated),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        observe()
    }

    isolated deinit {
        retry?.invalidate()
        notifications.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func locked(_ notification: Notification) {
        retry?.invalidate()
        retry = nil
        state.lock()
    }

    @objc private func unlocked(_ notification: Notification) {
        guard state.unlock() else { return }
        scheduleCheck()
    }

    @objc private func activated(_ notification: Notification) {
        // Allow the activating app to acquire keyboard focus first.
        if state.awaitingDesktop { scheduleCheck(after: 0.1) }
    }

    private func scheduleCheck(after delay: TimeInterval? = nil) {
        retry?.invalidate()
        retry = nil
        guard state.awaitingDesktop else { return }
        let delay = delay ?? state.retryDelay(at: ProcessInfo.processInfo.systemUptime)
        retry = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retry = nil
                self.observe()
                self.scheduleCheck()
            }
        }
    }

    @objc private func sourceChanged(_ notification: Notification) {
        observe(sourceChanged: true)
        if !state.awaitingDesktop {
            retry?.invalidate()
            retry = nil
        }
    }

    private var canContinue: Bool {
        state.canContinue(at: ProcessInfo.processInfo.systemUptime, lastInputAt: lastInputAt())
    }

    private func observe(sourceChanged: Bool = false) {
        if state.restoring && !canContinue { state.expire() }
        let ready = InputSourceSetup.desktopReady
        let canObserve = ready || (sourceChanged && state.restoring && InputSourceSetup.sessionReady)
        let source = canObserve ? InputSourceSetup.selectedID : nil
        let host = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var target: TISInputSource?
        if state.awaitingDesktop && !sourceChanged && ready {
            // The workspace can report a frontmost app while loginwindow still has keyboard focus.
            guard let host, FocusedInputSourceSelection.keyboardFocusMatches(host) != false else { return }
            target = InputSourceSetup.enabledSource(state.modeID)
        }
        guard state.observe(source: source, desktopReady: ready, sourceChanged: sourceChanged, targetReady: target != nil),
              let source, let host, let target else { return }
        let request = state.requestID
        let stillValid: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.state.isCurrent(request) && self.canContinue
        }
        FocusedInputSourceSelection.select(target, replacing: source, for: host, whileValid: stillValid) { [weak self] selected in
            guard let self, state.isCurrent(request) else { return }
            guard canContinue else { state.expire(); return }
            let sameHost = InputSourceSetup.desktopReady &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == host &&
                FocusedInputSourceSelection.keyboardFocusMatches(host) != false
            let current = sameHost ? InputSourceSetup.selectedID : nil
            var restored = selected && current == state.modeID
            // Only fall back on the same, still eligible ABC session.
            if !selected, source == UnlockSelection.abc, current == source,
               let enabled = InputSourceSetup.enabledSource(state.modeID) {
                restored = TISSelectInputSource(enabled) == noErr && InputSourceSetup.selectedID == state.modeID
            }
            state.complete(request, restored: restored)
            scheduleCheck()
            Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "Unlock").info("Unlock selection accepted: \(restored)")
        }
    }
}

/// Ask the focused app's Text Services Manager to perform the same selection as the Input menu.
/// Adapted from laishulu/macism (TSMUtils.swift), distributed under Engine/Licenses/macism-MIT.txt.
enum FocusedInputSourceSelection {
    private typealias KeyFocus = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<DarwinBoolean>) -> Int32
    private typealias ProcessID = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> OSStatus
    private typealias RemotePort = @convention(c) (CFAllocator?, CFString, pid_t) -> Unmanaged<CFMessagePort>?
    private typealias Flatten = @convention(c) (TISInputSource, UnsafeMutablePointer<Unmanaged<AnyObject>?>) -> DarwinBoolean

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
    }

    private static let keyFocus = symbol("CPSGetKeyFocusProcess", as: KeyFocus.self)
    private static let processID = symbol("GetProcessPID", as: ProcessID.self)
    private static let remotePort = symbol("CFMessagePortCreatePerProcessRemote", as: RemotePort.self)
    private static let flatten = symbol("_CreateFlattenedInputSource", as: Flatten.self)

    static func keyboardFocusPID() -> pid_t? {
        guard let keyFocus, let processID else { return nil }
        var serial = ProcessSerialNumber()
        var ignored = DarwinBoolean(false)
        var focusedPID: pid_t = 0
        guard keyFocus(&serial, &ignored) == noErr,
              processID(&serial, &focusedPID) == noErr,
              focusedPID > 0, focusedPID != getpid() else { return nil }
        return focusedPID
    }

    static func keyboardFocusApplication() -> NSRunningApplication? {
        keyboardFocusPID().flatMap { NSRunningApplication(processIdentifier: $0) }
    }

    static func keyboardFocusMatches(_ pid: pid_t) -> Bool? {
        guard keyFocus != nil, processID != nil else { return nil }
        guard pid > 0, pid != getpid() else { return false }
        return keyboardFocusPID() == pid
    }

    private static func hasKeyboardFocus(_ pid: pid_t) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == pid,
              InputSourceSetup.desktopReady(session: CGSessionCopyCurrentDictionary() as? [String: Any],
                                            frontmost: app.bundleIdentifier, secureInput: IsSecureEventInputEnabled()) else { return false }
        return keyboardFocusMatches(pid) == true
    }

    @MainActor
    static func select(_ source: TISInputSource, replacing expected: String, for pid: pid_t,
                       whileValid: @escaping @MainActor @Sendable () -> Bool, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard whileValid(), InputSourceSetup.selectedID == expected, let flatten, let remotePort, hasKeyboardFocus(pid),
              let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        let targetID = Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String
        var flattened: Unmanaged<AnyObject>?
        guard expected == targetID || expected == UnlockSelection.abc,
              flatten(source, &flattened).boolValue, let value = flattened?.takeRetainedValue(),
              let data = CFPropertyListCreateData(nil, ["tsmInputSourceSelectedInpSrcKey": value] as CFDictionary,
                                                  .xmlFormat_v1_0, 0, nil)?.takeRetainedValue() else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        let payload = data as Data
        // The host can synchronously call back into our IMK server while processing this request.
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Bool
            if let port = remotePort(nil, "com.apple.tsm.portname" as CFString, pid)?.takeRetainedValue(),
               DispatchQueue.main.sync(execute: { whileValid() && InputSourceSetup.selectedID == expected && hasKeyboardFocus(pid) }) {
                var reply: Unmanaged<CFData>?
                let status = CFMessagePortSendRequest(port, 7, payload as CFData, 0.3, 0.3, CFRunLoopMode.defaultMode.rawValue, &reply)
                let response = reply?.takeRetainedValue()
                let fields = response.flatMap {
                    CFPropertyListCreateWithData(nil, $0, 0, nil, nil)?.takeRetainedValue() as? [String: Any]
                }
                result = status == kCFMessagePortSuccess && (fields?["tsmInputModeReplyToServerErrorKey"] as? Int ?? 0) == 0
            } else {
                result = false
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
