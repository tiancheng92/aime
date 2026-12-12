import AppKit
import ApplicationServices

enum BrowserInputContext: Equatable {
    case addressBar
    case page(String)
    case pending
    case unknown
}

private struct AXObserverBox: @unchecked Sendable {
    let value: AXObserver
}

/// Called on the input method's main thread. All cross-process AX reads and registrations
/// are made on the worker: a browser may itself be waiting for a synchronous IMK reply.
@MainActor
final class BrowserFocus {
    static let shared = BrowserFocus()
    var onConfirmedContext: ((String, BrowserInputContext) -> Void)?

    var onSupportChanged: ((String) -> Void)?
    private var browsers = Set<String>()
    private var launchObserver: NSObjectProtocol?

    static func supports(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return shared.browsers.contains(bundleID)
    }

    // A web app may not advertise HTML document types. Accept system registration for both web
    // schemes, or one registration plus a declaration that it can display HTML documents.
    nonisolated static func browserCandidate(http: Bool, https: Bool, documents: [[String: Any]]) -> Bool {
        guard http || https else { return false }
        if http && https { return true }
        return documents.contains { type in
            guard type["CFBundleTypeRole"] as? String == "Viewer" else { return false }
            return (type["LSItemContentTypes"] as? [String])?.contains("public.html") == true ||
                (type["CFBundleTypeMIMETypes"] as? [String])?.contains("text/html") == true ||
                (type["CFBundleTypeExtensions"] as? [String])?.contains("html") == true
        }
    }

    private let worker = DispatchQueue(label: "io.github.tiancheng92.inputmethod.aime.browser-focus", qos: .userInitiated)
    private var pid: pid_t?
    private var browser: String?
    private var observer: AXObserver?
    private var timer: Timer?
    private var visit: UInt = 0
    private var revision: UInt = 0
    private var reading = false
    private var cached = BrowserInputContext.unknown
    private var lastRead: TimeInterval = 0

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
                let documents = bundle.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]] ?? []
                guard Self.browserCandidate(http: http.contains(url), https: https.contains(url),
                                            documents: documents) else { return nil }
                return bundle.bundleIdentifier
            })
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let changed = self.browsers.symmetricDifference(ids)
                self.browsers = ids
                if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, changed.contains(front) {
                    self.onSupportChanged?(front)
                }
            }
        }
    }

    func context(for bundleID: String?, refresh: Bool) -> BrowserInputContext {
        guard Self.supports(bundleID), let bundleID, AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == bundleID else {
            stop()
            return .unknown
        }
        if pid != front.processIdentifier || browser != bundleID {
            stop()
            pid = front.processIdentifier
            browser = bundleID
            let poll = Timer(timeInterval: 0.45, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sample() }
            }
            poll.tolerance = 0.07
            RunLoop.main.add(poll, forMode: .common)
            timer = poll
            sample()
        } else if refresh {
            sample()
        }
        // If a browser stops responding, don't keep using the last page indefinitely.
        return ProcessInfo.processInfo.systemUptime - lastRead < 1 ? cached : .unknown
    }

    func stop() {
        guard pid != nil else { return }
        timer?.invalidate()
        timer = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        self.observer = nil
        pid = nil
        browser = nil
        reading = false
        visit &+= 1
        revision &+= 1
        cached = .unknown
        lastRead = 0
    }

    fileprivate func observedChange(_ source: AXObserver) {
        guard source === observer else { return }
        cached = .pending
        revision &+= 1
        sample()
    }

    private func sample() {
        guard let pid, let browser else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, AXIsProcessTrusted() else {
            stop()
            return
        }
        guard !reading else { return }
        reading = true
        let requestedVisit = visit
        let requested = revision
        let needsObserver = observer == nil
        worker.async { [weak self] in
            var freshObserver: AXObserver?
            var result = BrowserInputContext.unknown
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, AXIsProcessTrusted() {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.12)
                if needsObserver {
                    // Browsers with lazy accessibility trees may require an explicit opt-in.
                    // Unsupported attributes have no effect, including for native AX trees.
                    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    freshObserver = Self.observe(app, pid: pid)
                }
                result = Self.read(app)
            }
            let createdObserver = freshObserver.map(AXObserverBox.init)
            DispatchQueue.main.async { [weak self, createdObserver, result] in
                guard let self, self.pid == pid, self.visit == requestedVisit else { return }
                self.reading = false
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, AXIsProcessTrusted() else {
                    self.stop()
                    return
                }
                if self.observer == nil, let createdObserver {
                    self.observer = createdObserver.value
                    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(createdObserver.value), .commonModes)
                }
                guard requested == self.revision else { self.sample(); return }
                self.cached = result
                self.lastRead = ProcessInfo.processInfo.systemUptime
                self.onConfirmedContext?(browser, result)
            }
        }
    }

    nonisolated private static func observe(_ app: AXUIElement, pid: pid_t) -> AXObserver? {
        var result: AXObserver?
        guard AXObserverCreate(pid, { observer, _, _, _ in
            let box = AXObserverBox(value: observer)
            MainActor.assumeIsolated { BrowserFocus.shared.observedChange(box.value) }
        }, &result) == .success,
              let result else { return nil }
        // Avoid value-changed notifications on arbitrary inline text while the user types.
        for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                     kAXSelectedChildrenChangedNotification, kAXTitleChangedNotification, kAXLoadCompleteNotification] {
            AXObserverAddNotification(result, app, name as CFString, nil)
        }
        return result
    }

    nonisolated static func isAddressBar(identifier: String?, domID: String? = nil,
                                        classes: [String], roles: [String]) -> Bool {
        // Web content can supply its own toolbar, DOM identifiers and class names.
        guard roles.contains("AXToolbar"), !roles.contains("AXWebArea"),
              roles.first == "AXTextField" || roles.first == "AXComboBox" else { return false }
        return identifier == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" ||
            classes.contains("OmniboxViewViews") || classes.contains("OmniboxViewMac") ||
            identifier == "urlbar-input" || domID == "urlbar-input" || classes.contains("urlbar-input")
    }

    nonisolated static func pageContext(windowDocument: String?, reachedWindow: Bool, webAreaURL: @autoclosure () -> String?) -> BrowserInputContext {
        let document = windowDocument ?? (reachedWindow ? webAreaURL() : nil)
        guard let document, let url = URL(string: document), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return .unknown }
        return .page(host.lowercased())
    }

    nonisolated private static func read(_ app: AXUIElement) -> BrowserInputContext {
        guard let window = element(app, kAXFocusedWindowAttribute),
              let focus = element(app, kAXFocusedUIElementAttribute) else { return .unknown }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.30
        var node: AXUIElement? = focus, outerWebArea: AXUIElement?
        var roles = [String]()
        var reachedWindow = false
        while let current = node, roles.count < 64, ProcessInfo.processInfo.systemUptime < deadline {
            guard let role = attribute(current, kAXRoleAttribute) as? String else { break }
            roles.append(role)
            if role == "AXWebArea" { outerWebArea = current }
            if role == kAXWindowRole {
                reachedWindow = CFEqual(current, window)
                break
            }
            node = element(current, kAXParentAttribute)
        }
        if reachedWindow, roles.contains("AXToolbar"), outerWebArea == nil,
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

    nonisolated private static func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    nonisolated private static func urlAttribute(_ node: AXUIElement, _ name: String) -> String? {
        let value = attribute(node, name)
        return (value as? URL)?.absoluteString ?? value as? String
    }
}
