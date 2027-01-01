import AppKit
import ApplicationServices
import Carbon
import Foundation

@main
@MainActor
struct AppInputModeCheck {
    static func main() throws {
        checkKeyDispatch()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = try PinyinLexicon(url: temp.appendingPathComponent("settings.sqlite3"), domainDatabaseURL: nil)
        let reader = try PinyinLexicon(url: store.databaseURL, domainDatabaseURL: nil)
        let session = AppInputModeSession(store: reader)
        let app = AppInputHost.application("local.fixture.app")
        let other = AppInputHost.application("local.fixture.other")
        precondition(session.enter(app, refresh: false) == .chinese)
        precondition(session.decision?.reason == .global)
        try store.setDefaultInputMode(.english)
        // The input controller uses a different connection from the settings writer.
        let deadline = Date().addingTimeInterval(2)
        while session.enter(app, refresh: false) != .english && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(session.enter(app, refresh: false) == .english)
        session.toggled(to: .chinese, in: app)
        precondition(session.decision?.reason == .manual)
        precondition(session.enter(app, refresh: true) == .chinese)
        session.foregroundChanged(to: other)
        precondition(session.enter(app, refresh: true) == .english)

        let id = "local.fixture.app"
        try store.setAppRule(.init(bundleID: id, name: "Fixture", mode: .chinese))
        precondition(session.enter(app, refresh: true) == .chinese)
        precondition(session.decision?.reason == .application && session.diagnostic(for: other, actual: .chinese) == nil)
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
        try checkTerminal(store, reader)
        print("默认中英文、应用规则优先级、临时切换、设置通知、浮窗焦点及未知宿主回退通过。")
    }

    static func checkKeyDispatch() {
        let n = kVK_ANSI_N, a = kVK_ANSI_A
        func press(_ code: Int) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
            event.flags = []
            return event
        }
        func callback(_ code: Int, _ time: TimeInterval = 1, repeatKey: Bool = false,
                      flags: NSEvent.ModifierFlags = []) -> NSEvent {
            let text = [n: "n", a: "a", kVK_Space: " ", kVK_ANSI_1: "1"][code]!
            return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: time,
                                    windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                    isARepeat: repeatKey, keyCode: UInt16(code))!
        }
        var keys = KeyDownDispatch()
        precondition(!keys.isDuplicate(callback(n)) && !keys.isDuplicate(callback(n)))
        keys.observe(press(n))
        precondition(!keys.isDuplicate(callback(n)) && keys.isDuplicate(callback(n, 1.68)), "补全阻塞后仍只处理一次")
        keys.observe(press(n))
        precondition(!keys.isDuplicate(callback(n, 1.6803)), "真实连按必须保留")
        precondition(!keys.isDuplicate(callback(n, repeatKey: true)) && !keys.isDuplicate(callback(n, flags: .command)))
        let held = press(n)
        held.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        for _ in 0..<5 {
            keys.observe(held)
            precondition(!keys.isDuplicate(callback(n, repeatKey: true)), "长按产生的每次系统连发都有效")
            precondition(keys.isDuplicate(callback(n, repeatKey: true)), "同一次连发的副本不重复处理")
        }

        let word = [n, a, n, n, a]
        let order = Array(word.indices)
        for indices in [order, [0, 0, 1, 2, 1, 2, 3, 3, 4, 4], order + order + order] {
            for code in word { keys.observe(press(code)) }
            let output = indices.map { word[$0] }.filter { !keys.isDuplicate(callback($0)) }
            precondition(output == word, "交错或整批重投不能改变真实输入的顺序和次数")
        }
        for choice in [kVK_Space, kVK_ANSI_1] {
            keys.observe(press(choice))
            keys.observe(press(n))
            let input = [choice, choice, n, n].filter { !keys.isDuplicate(callback($0)) }
            precondition(input == [choice, n], "选词键与后续首字母都只能处理一次")
        }
        keys.observe(press(a))
        precondition(!keys.isDuplicate(callback(a)) && keys.isDuplicate(callback(n)), "前一键的副本可能晚于下一键")
        keys.observe(press(kVK_Tab))
        keys.observe(press(n))
        precondition(!keys.isDuplicate(callback(n)), "编辑器自行处理 Tab 不能影响后续按键")
        keys.observe(press(a))
        keys.observe(press(n))
        precondition(!keys.isDuplicate(callback(n)), "编辑器截走 a 后，下一次真实的 n 不能被吞掉")
        keys.observe(press(a))
        keys.observe(press(n))
        precondition(keys.isDuplicate(callback(n), hasDeliveryFilter: true), "交错副本不能提前消费后面的 n")
        precondition(!keys.isDuplicate(callback(a)) && !keys.isDuplicate(callback(n)))
        let command = press(n)
        command.flags = .maskCommand
        keys.observe(command)
        precondition(!keys.isDuplicate(callback(n)), "快捷键后的普通输入不能被吞掉")
        keys.observe(press(n))
        precondition(!keys.isDuplicate(callback(a)) && !keys.isDuplicate(callback(n)), "没有匹配的观察记录时放行")
    }

    static func checkAccessoryFocusAssistance() {
        var focusLookups = 0
        func keyboardFocus() -> String { focusLookups += 1; return "lab.deskpet.whale" }
        for id in [nil, ""] as [String?] {
            precondition(CompositionTarget.allowsSystemAssistance(
                hostBundleID: id, secureInput: false,
                frontmostBundleID: keyboardFocus(), keyFocusBundleID: keyboardFocus()
            ))
        }
        precondition(focusLookups == 0)
        // Normal foreground app matches frontmostApplication.
        precondition(CompositionTarget.allowsSystemAssistance(
            hostBundleID: "com.apple.TextEdit", secureInput: false,
            frontmostBundleID: "com.apple.TextEdit", keyFocusBundleID: keyboardFocus()
        ))
        precondition(focusLookups == 0)
        // Accessory/floating panel (e.g. DeskPet / Raycast) holds keyboard focus while another regular app stays frontmost.
        precondition(CompositionTarget.allowsSystemAssistance(
            hostBundleID: "lab.deskpet.whale", secureInput: false,
            frontmostBundleID: "com.google.antigravity", keyFocusBundleID: keyboardFocus()
        ))
        precondition(focusLookups == 1)
        // Unrelated background app is still rejected.
        precondition(!CompositionTarget.allowsSystemAssistance(
            hostBundleID: "lab.deskpet.whale", secureInput: false,
            frontmostBundleID: "com.google.antigravity", keyFocusBundleID: "com.google.antigravity"
        ))
        // Secure input always blocks assistance even when focused.
        precondition(!CompositionTarget.allowsSystemAssistance(
            hostBundleID: "lab.deskpet.whale", secureInput: true,
            frontmostBundleID: "lab.deskpet.whale", keyFocusBundleID: keyboardFocus()
        ))
        precondition(!CompositionTarget.allowsSystemAssistance(
            hostBundleID: "lab.deskpet.whale", secureInput: true,
            frontmostBundleID: "com.google.antigravity", keyFocusBundleID: keyboardFocus()
        ))
        precondition(focusLookups == 1)
    }

    static func checkBrowser(_ store: PinyinLexicon, _ reader: PinyinLexicon) throws {
        let id = "test.fixture.browser"
        let browser = AppInputHost.application(id)
        try store.setAppRule(.init(bundleID: id, name: "Browser", mode: .chinese))
        try store.setAppDomainIDs(["finance"], for: id.uppercased())
        try store.setBrowserAddressMode(.english)
        try store.setBrowserSites([.init(kind: .regex, pattern: #"(^|\.)example\.com$"#, mode: .english,
                                        domainIDs: ["ai", "data_engineering"])])
        var context = BrowserInputContext.page("docs.example.com")
        var ready = false
        let session = AppInputModeSession(store: reader, readFocus: { _, _, _ in .init(browser: context) },
                                          supportsBrowser: { ready && $0 == id })
        precondition(session.enter(browser, refresh: true) == .chinese)
        let appOnly = DomainOverrides(app: ["finance"])
        let matching = DomainOverrides(app: ["finance"], site: ["ai", "data_engineering"])
        precondition(session.domainOverrides == appOnly)
        ready = true
        session.browserSupportChanged(in: id)
        precondition(session.enter(browser, refresh: false) == .english)
        precondition(session.decision?.reason == .site(1))
        precondition(session.domainOverrides == matching)
        precondition(session.diagnostic(for: browser, actual: .english)?.contains("docs.example.com") == false)
        ready = false
        session.browserSupportChanged(in: id)
        precondition(session.enter(browser, refresh: false) == .chinese)
        precondition(session.domainOverrides == appOnly)
        ready = true
        session.browserSupportChanged(in: id)
        precondition(session.enter(browser, refresh: false) == .english)
        session.toggled(to: .chinese, in: browser)
        precondition(session.enter(browser, refresh: true) == .chinese)
        context = .pending
        precondition(session.enter(browser, refresh: false) == .chinese)
        precondition(session.decision?.reason == .pendingApp)
        precondition(session.domainOverrides == appOnly)
        context = .page("docs.example.com")
        precondition(session.enter(browser, refresh: false) == .chinese)
        precondition(session.domainOverrides == matching)
        context = .pending
        try store.setBrowserSites([.init(kind: .regex, pattern: #"(^|\.)example\.com$"#, mode: .english, domainIDs: [])])
        precondition(session.enter(browser, refresh: true) == .chinese && session.domainOverrides == appOnly)
        context = .page("docs.example.com")
        precondition(session.enter(browser, refresh: false) == .chinese)
        precondition(session.domainOverrides == DomainOverrides(app: ["finance"], site: []))
        session.focusChanged(in: id, to: .init(browser: .addressBar))
        session.focusChanged(in: id, to: .init(browser: context))
        precondition(session.enter(browser, refresh: false) == .english)
        session.toggled(to: .chinese, in: browser)
        context = .page("chat.example.com")
        precondition(session.enter(browser, refresh: false) == .english)
        context = .addressBar
        precondition(session.enter(browser, refresh: false) == .english)
        precondition(session.decision?.reason == .addressBar)
        precondition(session.domainOverrides == appOnly)
        session.toggled(to: .chinese, in: browser)
        context = .page("chat.example.com")
        precondition(session.enter(browser, refresh: false) == .english)
        context = .unknown
        precondition(session.enter(browser, refresh: false) == .chinese)
        precondition(session.domainOverrides == appOnly)
        context = .page("unlisted.test")
        precondition(session.enter(browser, refresh: false) == .chinese)
        precondition(session.domainOverrides == appOnly)
        try store.setBrowserAddressMode(nil)
        context = .addressBar
        precondition(session.enter(browser, refresh: true) == .chinese)
        try store.removeAppRule(bundleID: id)
        precondition(session.enter(browser, refresh: true) == .english)
        precondition(session.domainOverrides == DomainOverrides())
        do {
            try store.setAppDomainIDs([], for: id)
            fatalError("不应允许给已删除的应用保存词库")
        } catch is PinyinDataError {}
        print("浏览器地址栏、站点正则、跨站与临时切换、无网址或无权限时回退通过。")
    }

    static func checkTerminal(_ store: PinyinLexicon, _ reader: PinyinLexicon) throws {
        let id = "test.fixture.unknown-editor"
        let app = AppInputHost.application(id)
        let browser = AppInputHost.application("test.fixture.browser")
        try store.setAppRule(.init(bundleID: id, name: "Editor", mode: .chinese))
        var request = InputFocusRequest()
        var snapshot = InputFocusSnapshot(terminal: .terminal)
        let session = AppInputModeSession(store: reader, readFocus: { _, options, _ in
            request = options
            return snapshot
        }, supportsBrowser: { $0 == browser.bundleID })
        precondition(session.enter(app, refresh: true) == .chinese)
        precondition(!request.terminal && !request.browser)
        let original = try reader.terminalCompletionSettings()
        precondition(!original.enabled && !original.localResources && original.trigger == .tab)
        try store.setTerminalCompletion(true)
        precondition(session.enter(app, refresh: true) == .chinese)
        precondition(request.terminal && session.terminalCompletionActive && !session.hasTerminalRule)
        session.toggled(to: .english, in: app)
        try store.setTerminalCompletionTrigger(.automatic)
        let automatic = try reader.terminalCompletionSettings()
        precondition(automatic == .init(enabled: true, trigger: .automatic))
        precondition(session.enter(app, refresh: true) == .english && session.terminalCompletionActive)
        snapshot.terminal = .ordinary
        precondition(session.enter(app, refresh: false) == .english && !session.terminalCompletionActive)
        snapshot.terminal = .terminal
        precondition(session.enter(app, refresh: false) == .english && session.terminalCompletionActive)
        try store.setTerminalCompletion(false)
        let disabled = try reader.terminalCompletionSettings()
        precondition(disabled == .init(trigger: .automatic))
        try store.setTerminalCompletionTrigger(.tab)
        let restored = try reader.terminalCompletionSettings()
        precondition(restored == original)
        session.toggled(to: .chinese, in: app)
        precondition(session.enter(app, refresh: true) == .chinese && !request.terminal)
        try store.setTerminalInputMode(.english)
        precondition(session.enter(app, refresh: true) == .english)
        precondition(session.decision?.reason == .terminal)
        precondition(request.terminal && !request.browser)
        session.toggled(to: .chinese, in: app)
        precondition(session.decision?.reason == .terminalManual)
        precondition(session.enter(app, refresh: true) == .chinese)
        session.focusChanged(in: "other.app", to: .init(terminal: .ordinary))
        precondition(session.enter(app, refresh: false) == .chinese)
        // A detour through another field ends only the terminal override.
        session.focusChanged(in: id, to: .init(terminal: .ordinary))
        precondition(session.enter(app, refresh: false) == .english)
        snapshot.terminal = .unknown
        precondition(session.enter(app, refresh: false) == .chinese)
        snapshot.terminal = .ordinary
        session.toggled(to: .english, in: app)
        snapshot.terminal = .terminal
        precondition(session.enter(app, refresh: false) == .english)
        session.toggled(to: .chinese, in: app)
        snapshot.terminal = .ordinary
        precondition(session.enter(app, refresh: false) == .english)
        // Only a self-drawn window should ever need synchronous IMK geometry.
        var probes = 0
        func enter(_ grid: Bool?) -> AppInputMode {
            session.enter(app, refresh: false) { _ in probes += 1; return grid }
        }
        session.toggled(to: .chinese, in: app)
        precondition(enter(true) == .chinese && probes == 0)
        snapshot.terminal = .windowOnly([TerminalCell(winsize(ws_row: 15, ws_col: 211, ws_xpixel: 1688, ws_ypixel: 270))!])
        precondition(enter(false) == .chinese && probes == 1)
        precondition(enter(true) == .english && probes == 2)
        session.focusChanged(in: id, to: snapshot)
        precondition(session.enter(app, refresh: false) == .english)
        precondition(enter(nil) == .english)
        let inspected = probes
        precondition(session.diagnostic(for: app, actual: .english)?.contains("沿用上次终端判断") == true)
        precondition(probes == inspected)
        session.toggled(to: .chinese, in: app)
        precondition(enter(nil) == .chinese)
        // Neither an AX poll without an IMK client nor a missed PTY scan is an exit.
        snapshot.terminal = .windowOnly([])
        session.focusChanged(in: id, to: snapshot)
        precondition(enter(true) == .chinese)
        precondition(enter(false) == .chinese)
        precondition(enter(nil) == .chinese)
        precondition(enter(true) == .english)
        precondition(enter(nil) == .english)
        let count = probes
        snapshot.shellDirection = false
        precondition(enter(true) == .chinese && probes == count)
        snapshot.shellDirection = true
        precondition(enter(false) == .english && probes == count)
        snapshot.terminal = .ordinary
        precondition(enter(true) == .chinese && probes == count)
        snapshot.terminal = .terminal
        snapshot.shellDirection = false
        precondition(enter(false) == .english && probes == count)
        snapshot.shellDirection = nil
        snapshot.terminal = .unknown
        precondition(enter(true) == .chinese && probes == count)
        snapshot.terminal = .windowOnly([])
        snapshot.terminalWindow = TerminalWindow(element: AXUIElementCreateApplication(getpid()))
        precondition(enter(true) == .english && enter(nil) == .english)
        snapshot.terminalWindow = TerminalWindow(element: AXUIElementCreateApplication(getppid()))
        precondition(enter(nil) == .chinese)
        precondition(enter(true) == .english)
        session.foregroundChanged(to: browser)
        precondition(enter(nil) == .chinese)

        // A web terminal overrides the page but must not discard its manual setting.
        try store.setTerminalInputMode(.chinese)
        snapshot = .init(browser: .page("docs.example.com"), terminal: .ordinary)
        precondition(session.enter(browser, refresh: true) == .english)
        precondition(request.terminal && request.browser)
        snapshot.terminal = .terminal
        precondition(session.enter(browser, refresh: false) == .chinese)
        snapshot.browser = .pending
        precondition(session.enter(browser, refresh: false) == .chinese)
        snapshot = .init(browser: .page("docs.example.com"), terminal: .ordinary)
        precondition(session.enter(browser, refresh: false) == .english)
        session.toggled(to: .chinese, in: browser)
        snapshot.terminal = .terminal
        precondition(session.enter(browser, refresh: false) == .chinese)
        session.toggled(to: .english, in: browser)
        snapshot.terminal = .ordinary
        precondition(session.enter(browser, refresh: false) == .chinese)
        snapshot.terminal = .terminal
        precondition(session.enter(browser, refresh: false) == .chinese)
        try store.setTerminalInputMode(nil)
        precondition(session.enter(app, refresh: true) == .chinese)
        precondition(!request.terminal && !request.browser)
        print("内置终端、编辑器和网页焦点切换、临时覆盖、未知焦点及禁用规则回退通过。")
    }
}
