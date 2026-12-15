import AppKit
import ApplicationServices
import Carbon

enum BrowserInputContext: Equatable {
    case addressBar
    case page(String)
    case pending
    case unknown
}

struct InputFocusRequest: Equatable {
    var browser = false
    var terminal = false
}

struct InputFocusSnapshot: Equatable {
    var browser = BrowserInputContext.unknown
    var terminal = TerminalFocus.unknown
    var terminalWindow: TerminalWindow?
    var terminalCursor: TerminalFocus.Cursor?
    var shellDirection: Bool?
}

/// AX elements are opaque references. Only compare identities on the main
/// thread, never issue AX requests to the client while it is waiting on IMK.
struct TerminalWindow: Equatable, @unchecked Sendable {
    let element: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
}

private struct AXObserverBox: @unchecked Sendable {
    let value: AXObserver
}

/// Called on the input method's main thread. All cross-process AX reads and registrations
/// are made on the worker: the host may itself be waiting for a synchronous IMK reply.
@MainActor
final class InputFocus {
    static let shared = InputFocus()
    var onConfirmedContext: ((String, InputFocusSnapshot) -> Void)?
    var onTerminalFocusLost: (() -> Void)?

    var onSupportChanged: ((String) -> Void)?
    private var browsers = Set<String>()
    private var launchObserver: NSObjectProtocol?

    static func supportsBrowser(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return shared.browsers.contains(bundleID)
    }

    // A web app may not advertise HTML document types. Accept system registration for both web
    // schemes, or one registration plus a declaration that it can display HTML documents.
    nonisolated static func browserCandidate(http: Bool, https: Bool, documents: @autoclosure () -> [[String: Any]]) -> Bool {
        guard http || https else { return false }
        if http && https { return true }
        return documents().contains { type in
            guard type["CFBundleTypeRole"] as? String == "Viewer" else { return false }
            return (type["LSItemContentTypes"] as? [String])?.contains("public.html") == true ||
                (type["CFBundleTypeMIMETypes"] as? [String])?.contains("text/html") == true ||
                (type["CFBundleTypeExtensions"] as? [String])?.contains("html") == true
        }
    }

    private let worker = DispatchQueue(label: "io.github.tiancheng92.inputmethod.aime.input-focus", qos: .userInitiated)
    private var pid: pid_t?
    private var hostID: String?
    private var request = InputFocusRequest()
    private var observer: AXObserver?
    private var timer: Timer?
    private var visit: UInt = 0
    private var revision: UInt = 0
    private var reading = false
    private var cached = InputFocusSnapshot()
    private var lastRead: TimeInterval = 0
    private var lastActivity: TimeInterval = 0

    // Keep a headroom for AX below the one-second freshness limit. Web
    // navigation and unconfirmed terminals keep their usual sampling rate.
    nonisolated static func pollInterval(idle: TimeInterval, browser: Bool, confirmed: Bool) -> TimeInterval {
        idle >= 5 && !browser && confirmed ? 0.72 : 0.45
    }

    private func schedulePoll() {
        timer?.invalidate()
        guard pid != nil else { return }
        let delay = Self.pollInterval(idle: ProcessInfo.processInfo.systemUptime - lastActivity,
                                      browser: request.browser, confirmed: cached.terminal != .unknown)
        let poll = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sample()
                self?.schedulePoll()
            }
        }
        poll.tolerance = 0.055
        RunLoop.main.add(poll, forMode: .common)
        timer = poll
    }
    private var mouseMonitor: Any?
    private var shellBoundary: TimeInterval = 0

    private init() {
        refreshBrowsers()
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular else { return }
            MainActor.assumeIsolated { self?.refreshBrowsers() }
        }
    }

    private func refreshBrowsers() {
        // Launch Services lookup is local and never opens the URLs. Keep it and all bundle reads
        // off the IMK callback path. Query again when a newly installed app launches.
        worker.async { [weak self] in
            let http = Set(NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "http://example.invalid/")!))
            let https = Set(NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.invalid/")!))
            let ids = Set(http.union(https).compactMap { url -> String? in
                guard let bundle = Bundle(url: url) else { return nil }
                guard Self.browserCandidate(http: http.contains(url), https: https.contains(url),
                                            documents: bundle.object(forInfoDictionaryKey: "CFBundleDocumentTypes")
                                                as? [[String: Any]] ?? []) else { return nil }
                return bundle.bundleIdentifier
            })
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let changed = self.browsers.symmetricDifference(ids)
                self.browsers = ids
                if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, changed.contains(front) {
                    if self.hostID == front { self.stop() }
                    self.onSupportChanged?(front)
                }
            }
        }
    }

    func context(for bundleID: String?, request: InputFocusRequest, refresh: Bool) -> InputFocusSnapshot {
        guard request.browser || request.terminal, let bundleID, AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == bundleID else {
            stop()
            return InputFocusSnapshot()
        }
        if pid != front.processIdentifier || hostID != bundleID || self.request != request {
            stop()
            pid = front.processIdentifier
            hostID = bundleID
            self.request = request
            shellBoundary = ProcessInfo.processInfo.systemUptime
            lastActivity = shellBoundary
            schedulePoll()
            sample()
        } else {
            let now = ProcessInfo.processInfo.systemUptime
            let waking = now - lastActivity >= 5
            lastActivity = now
            if refresh || waking {
                sample()
                if waking { schedulePoll() }
            }
        }
        // Discard stale results if an application stops responding.
        guard ProcessInfo.processInfo.systemUptime - lastRead < 1 else { return InputFocusSnapshot() }
        var snapshot = cached
        if case .windowOnly = snapshot.terminal {
            snapshot.shellDirection = TerminalShell.shared.direction(for: front.processIdentifier, since: shellBoundary)
        }
        return snapshot
    }

    func terminalCursor(for host: pid_t) -> TerminalFocus.Cursor? {
        guard host == pid, cached.terminal == .terminal, ProcessInfo.processInfo.systemUptime - lastRead < 1
        else { return nil }
        return cached.terminalCursor
    }

    private func watchClicks(_ enabled: Bool) {
        if !enabled, let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        } else if enabled, mouseMonitor == nil {
            // Only the timestamp matters. Don't inspect click locations or keyboard input.
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.shellBoundary = max(self.shellBoundary, event.timestamp)
                }
            }
        }
    }

    func stop() {
        guard pid != nil else { return }
        watchClicks(false)
        timer?.invalidate()
        timer = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        self.observer = nil
        pid = nil
        hostID = nil
        reading = false
        visit &+= 1
        revision &+= 1
        cached = InputFocusSnapshot()
        lastRead = 0
    }

    fileprivate func observedChange(_ source: AXObserver, focusChanged: Bool) {
        guard source === observer else { return }
        lastActivity = ProcessInfo.processInfo.systemUptime
        if focusChanged {
            if request.terminal { onTerminalFocusLost?() }
            cached.terminal = .unknown
            shellBoundary = ProcessInfo.processInfo.systemUptime
        }
        if request.browser { cached.browser = .pending }
        revision &+= 1
        sample()
    }

    private func sample() {
        guard let pid, let hostID else { return }
        let request = self.request
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
            stop()
            return
        }
        guard !reading else { return }
        reading = true
        let requestedVisit = visit
        let requested = revision
        let needsObserver = observer == nil
        let browser = browsers.contains(hostID)
        worker.async { [weak self] in
            var freshObserver: AXObserver?
            var result = InputFocusSnapshot()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, AXIsProcessTrusted(), !IsSecureEventInputEnabled() {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.12)
                if needsObserver {
                    freshObserver = Self.observe(app, pid: pid, browser: request.browser)
                }
                result = Self.read(app, request: request)
                // Some browsers and web views create their accessibility tree lazily.
                // Leave apps with an already usable focus element alone.
                if needsObserver, (request.browser && result.browser == .unknown) ||
                    (request.terminal && result.terminal.needsAccessibilityTree) {
                    let status = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    if status != .success && browser && result.terminal != .terminal {
                        // Chromium can expose only the window until a client requests its UI tree.
                        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                    }
                    result = Self.read(app, request: request)
                }
            }
            let createdObserver = freshObserver.map(AXObserverBox.init)
            DispatchQueue.main.async { [weak self, createdObserver, result] in
                guard let self, self.pid == pid, self.visit == requestedVisit else { return }
                self.reading = false
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
                    self.stop()
                    return
                }
                if self.observer == nil, let createdObserver {
                    self.observer = createdObserver.value
                    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(createdObserver.value), .commonModes)
                }
                guard requested == self.revision else { self.sample(); return }
                self.watchClicks(result.terminalWindow != nil)
                if self.cached.terminalWindow != nil && self.cached.terminalWindow != result.terminalWindow {
                    self.shellBoundary = ProcessInfo.processInfo.systemUptime
                }
                self.cached = result
                self.lastRead = ProcessInfo.processInfo.systemUptime
                self.onConfirmedContext?(hostID, result)
            }
        }
    }

    nonisolated private static func observe(_ app: AXUIElement, pid: pid_t, browser: Bool) -> AXObserver? {
        var result: AXObserver?
        guard AXObserverCreate(pid, { observer, _, notification, _ in
            let box = AXObserverBox(value: observer)
            let moved = notification as String == kAXFocusedUIElementChangedNotification ||
                notification as String == kAXFocusedWindowChangedNotification
            MainActor.assumeIsolated { InputFocus.shared.observedChange(box.value, focusChanged: moved) }
        }, &result) == .success,
              let result else { return nil }
        // Avoid value-changed notifications on arbitrary inline text while the user types.
        var names = [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification]
        if browser {
            names += [kAXSelectedChildrenChangedNotification, kAXTitleChangedNotification, kAXLoadCompleteNotification]
        }
        for name in names {
            AXObserverAddNotification(result, app, name as CFString, nil)
        }
        return result
    }

    nonisolated static func isAddressBar(identifier: @autoclosure () -> String?,
                                        domID: @autoclosure () -> String? = nil,
                                        classes: @autoclosure () -> [String], roles: [String]) -> Bool {
        // Web content can supply its own toolbar, DOM identifiers and class names.
        guard roles.contains("AXToolbar"), !roles.contains("AXWebArea"),
              roles.first == "AXTextField" || roles.first == "AXComboBox" else { return false }
        let id = identifier()
        if id == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" || id == "urlbar-input" { return true }
        let names = classes()
        return names.contains("OmniboxViewViews") || names.contains("OmniboxViewMac") ||
            names.contains("urlbar-input") || domID() == "urlbar-input"
    }

    nonisolated static func pageContext(windowDocument: String?, reachedWindow: Bool, webAreaURL: @autoclosure () -> String?) -> BrowserInputContext {
        let document = windowDocument ?? (reachedWindow ? webAreaURL() : nil)
        guard let document, let url = URL(string: document), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return .unknown }
        return .page(host.lowercased())
    }

    nonisolated static func read(_ app: AXUIElement, request: InputFocusRequest) -> InputFocusSnapshot {
        let (rawWindow, rawFocus) = attributes(app, kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute)
        guard let window = element(rawWindow), let focus = element(rawFocus) else { return InputFocusSnapshot() }
        var snapshot = InputFocusSnapshot()
        if request.terminal {
            snapshot.terminal = TerminalFocus.read(focus, window: window) { snapshot.terminalCursor = $0 }
            if case .windowOnly = snapshot.terminal { snapshot.terminalWindow = TerminalWindow(element: window) }
        }
        // Never query the page or window URL just because the terminal rule is enabled.
        if request.browser { snapshot.browser = readBrowser(window: window, focus: focus) }
        return snapshot
    }

    nonisolated private static func readBrowser(window: AXUIElement, focus: AXUIElement) -> BrowserInputContext {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.30
        var node: AXUIElement? = focus, outerWebArea: AXUIElement?
        var roles = [String]()
        var reachedWindow = false
        while let current = node, roles.count < 64, ProcessInfo.processInfo.systemUptime < deadline {
            let (rawRole, parent) = attributes(current, kAXRoleAttribute, kAXParentAttribute)
            guard let role = rawRole as? String else { break }
            roles.append(role)
            if role == "AXWebArea" { outerWebArea = current }
            if role == kAXWindowRole {
                reachedWindow = CFEqual(current, window)
                break
            }
            node = element(parent)
        }
        if reachedWindow,
           isAddressBar(identifier: attribute(focus, "AXIdentifier") as? String,
                        domID: attribute(focus, "AXDOMIdentifier") as? String,
                        classes: attribute(focus, "AXDOMClassList") as? [String] ?? [], roles: roles) {
            return .addressBar
        }
        guard let outerWebArea else { return .unknown }
        // AXDocument belongs to the browser window. Only fall back to AXURL on the
        // outermost web area proven to lead back to that same window, never on a link or iframe.
        return pageContext(windowDocument: urlAttribute(window, kAXDocumentAttribute), reachedWindow: reachedWindow,
                           webAreaURL: urlAttribute(outerWebArea, kAXURLAttribute))
    }

    nonisolated private static func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(node, 0.12)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }

    // Read each pair in the same AX request. Older clients may implement only
    // individual attributes. Never add retries to a busy or invalid client.
    nonisolated private static func attributes(_ node: AXUIElement, _ first: String, _ second: String) -> (CFTypeRef?, CFTypeRef?) {
        AXUIElementSetMessagingTimeout(node, 0.12)
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(node, [first, second] as CFArray, [], &result)
        if status == .success, let values = result as? [AnyObject], values.count == 2 {
            return (values[0], values[1])
        }
        guard status != .cannotComplete, status != .invalidUIElement,
              let value = attribute(node, first) else { return (nil, nil) }
        return (value, attribute(node, second))
    }

    nonisolated private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    nonisolated private static func urlAttribute(_ node: AXUIElement, _ name: String) -> String? {
        let value = attribute(node, name)
        return (value as? URL)?.absoluteString ?? value as? String
    }
}
