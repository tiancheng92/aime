import Foundation

@main
@MainActor
struct AppInputModeCheck {
    static func main() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = try PinyinLexicon(url: temp.appendingPathComponent("settings.sqlite3"), domainDatabaseURL: nil)
        let reader = try PinyinLexicon(url: store.databaseURL, domainDatabaseURL: nil)
        let session = AppInputModeSession(store: reader)
        let app = AppInputHost.application("local.fixture.app")
        let other = AppInputHost.application("local.fixture.other")
        precondition(session.enter(app, refresh: false) == .chinese)
        try store.setDefaultInputMode(.english)
        // The input controller uses a different connection from the settings writer.
        let deadline = Date().addingTimeInterval(2)
        while session.enter(app, refresh: false) != .english && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(session.enter(app, refresh: false) == .english)
        session.toggled(to: .chinese, in: app)
        precondition(session.enter(app, refresh: true) == .chinese)
        session.foregroundChanged(to: other)
        precondition(session.enter(app, refresh: true) == .english)

        let id = "local.fixture.app"
        try store.setAppRule(.init(bundleID: id, name: "Fixture", mode: .chinese))
        precondition(session.enter(app, refresh: true) == .chinese)
        session.toggled(to: .english, in: app)
        try store.setDefaultInputMode(.chinese)
        precondition(session.enter(app, refresh: true) == .english)
        // The old rule and new default are both Chinese. Removing the rule still ends the override.
        try store.removeAppRule(bundleID: id)
        precondition(session.enter(app, refresh: true) == .chinese)
        session.toggled(to: .english, in: app)
        precondition(session.enter(other, refresh: false) == .chinese)
        precondition(session.enter(app, refresh: false) == .chinese)

        let first = NSObject(), second = NSObject()
        let unknown = AppInputHost.resolve(clientID: "", foregroundID: nil, foregroundPID: nil, client: first)
        let next = AppInputHost.resolve(clientID: nil, foregroundID: nil, foregroundPID: nil, client: second)
        precondition(unknown != next && unknown.bundleID == nil)
        try store.setDefaultInputMode(.english)
        precondition(session.enter(unknown, refresh: false) == .english)
        session.toggled(to: .chinese, in: unknown)
        precondition(session.enter(unknown, refresh: false) == .chinese)
        precondition(session.enter(next, refresh: false) == .english)
        precondition(AppInputHost.resolve(clientID: "", foregroundID: id, foregroundPID: 1, client: first) == app)
        precondition(AppInputHost.resolve(clientID: nil, foregroundID: nil, foregroundPID: 1, client: first) == .process(1))
        checkAccessoryFocusAssistance()
        try checkBrowser(store, reader)
        print("默认中英文、应用规则优先级、临时切换、设置通知、浮窗焦点及未知宿主回退通过。")
    }

    static func checkAccessoryFocusAssistance() {
        // Normal foreground app matches frontmostApplication.
        precondition(CompositionTarget.allowsSystemAssistance(
            hostBundleID: "com.apple.TextEdit", secureInput: false,
            frontmostBundleID: "com.apple.TextEdit", keyFocusBundleID: nil
        ))
        // Accessory/floating panel (e.g. DeskPet / Raycast) holds keyboard focus while another regular app stays frontmost.
        precondition(CompositionTarget.allowsSystemAssistance(
            hostBundleID: "lab.deskpet.whale", secureInput: false,
            frontmostBundleID: "com.google.antigravity", keyFocusBundleID: "lab.deskpet.whale"
        ))
        // Unrelated background app is still rejected.
        precondition(!CompositionTarget.allowsSystemAssistance(
            hostBundleID: "lab.deskpet.whale", secureInput: false,
            frontmostBundleID: "com.google.antigravity", keyFocusBundleID: "com.google.antigravity"
        ))
        // Secure input always blocks assistance even when focused.
        precondition(!CompositionTarget.allowsSystemAssistance(
            hostBundleID: "lab.deskpet.whale", secureInput: true,
            frontmostBundleID: "lab.deskpet.whale", keyFocusBundleID: "lab.deskpet.whale"
        ))
    }

    static func checkBrowser(_ store: PinyinLexicon, _ reader: PinyinLexicon) throws {
        let id = "test.fixture.browser"
        let browser = AppInputHost.application(id)
        try store.setAppRule(.init(bundleID: id, name: "Browser", mode: .chinese))
        try store.setBrowserAddressMode(.english)
        try store.setBrowserSites([.init(kind: .regex, pattern: #"(^|\.)example\.com$"#, mode: .english)])
        var context = BrowserInputContext.page("docs.example.com")
        var ready = false
        let session = AppInputModeSession(store: reader, readBrowserContext: { _, _ in context },
                                          supportsBrowser: { ready && $0 == id })
        precondition(session.enter(browser, refresh: true) == .chinese)
        ready = true
        session.browserSupportChanged(in: id)
        precondition(session.enter(browser, refresh: false) == .english)
        ready = false
        session.browserSupportChanged(in: id)
        precondition(session.enter(browser, refresh: false) == .chinese)
        ready = true
        session.browserSupportChanged(in: id)
        precondition(session.enter(browser, refresh: false) == .english)
        session.toggled(to: .chinese, in: browser)
        precondition(session.enter(browser, refresh: true) == .chinese)
        context = .pending
        precondition(session.enter(browser, refresh: false) == .chinese)
        context = .page("docs.example.com")
        precondition(session.enter(browser, refresh: false) == .chinese)
        session.browserChanged(in: id, to: .addressBar)
        session.browserChanged(in: id, to: context)
        precondition(session.enter(browser, refresh: false) == .english)
        session.toggled(to: .chinese, in: browser)
        context = .page("chat.example.com")
        precondition(session.enter(browser, refresh: false) == .english)
        context = .addressBar
        precondition(session.enter(browser, refresh: false) == .english)
        session.toggled(to: .chinese, in: browser)
        context = .page("chat.example.com")
        precondition(session.enter(browser, refresh: false) == .english)
        context = .unknown
        precondition(session.enter(browser, refresh: false) == .chinese)
        context = .page("unlisted.test")
        precondition(session.enter(browser, refresh: false) == .chinese)
        try store.setBrowserAddressMode(nil)
        context = .addressBar
        precondition(session.enter(browser, refresh: true) == .chinese)
        try store.removeAppRule(bundleID: id)
        precondition(session.enter(browser, refresh: true) == .english)
        print("浏览器地址栏、站点正则、跨站与临时切换、无网址或无权限时回退通过。")
    }
}
