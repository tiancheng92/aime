import AppKit
import Carbon
import WebKit

private struct HostFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private func sourceID(_ source: TISInputSource) -> String {
    guard let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
}

private func currentSource() throws -> TISInputSource {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
        throw HostFailure("无法读取当前输入源。")
    }
    return source
}

@main
@MainActor
private enum HostCheck {
    static let inputSourceID = "io.github.tiancheng92.inputmethod.aime.main"
    static let layout = [kVK_ANSI_N, kVK_ANSI_I, kVK_ANSI_H, kVK_ANSI_A, kVK_ANSI_O]

    static func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            NSApp.updateWindows()
        }
    }

    static func wait(_ message: String, until condition: () -> Bool) throws {
        let end = Date().addingTimeInterval(5)
        while !condition(), Date() < end { pump(0.05) }
        guard condition() else { throw HostFailure(message) }
    }

    static func waitForCandidateWindow() throws {
        try wait("仍在组字，屏幕上没有输入法候选窗。") {
            let pids = NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.tiancheng92.inputmethod.aime")
                .map(\.processIdentifier)
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            return windows.contains { item in
                guard let owner = item[kCGWindowOwnerPID as String] as? pid_t, pids.contains(owner),
                      let layer = item[kCGWindowLayer as String] as? Int, layer >= NSWindow.Level.popUpMenu.rawValue,
                      let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
                return frame.width > 0 && frame.height > 0
            }
        }
    }

    static func send(_ key: Int, flags: CGEventFlags = [], to view: NSView, window: NSWindow, interval: TimeInterval = 0.04) throws {
        guard window.isKeyWindow, NSApp.isActive, let responder = window.firstResponder as? NSView,
              responder === view || responder.isDescendant(of: view),
              sourceID(try currentSource()) == inputSourceID else {
            throw HostFailure("测试窗口或目标输入源已改变，已停止发送事件。")
        }
        // AppKit-created NSEvents can bypass IMK. Deliver keyboard events only to this test process.
        for pressed in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: pressed) else {
                throw HostFailure("无法构造测试按键。")
            }
            event.flags = flags
            event.postToPid(getpid())
            pump(interval)
        }
    }

    static func toggleMode(in view: NSView, window: NSWindow) throws {
        guard let binding = ShortcutSettings.shared.modeToggleKey else { throw HostFailure("中英文切换快捷键未绑定。") }
        let parts = binding.chord.split(separator: ":")
        guard parts.count == 2, let key = UInt16(parts[0]), let flags = UInt64(parts[1]) else {
            throw HostFailure("无法读取当前中英文切换快捷键。")
        }
        try send(Int(key), flags: CGEventFlags(rawValue: flags), to: view, window: window)
    }

    static func testFastEnglishPairs(in view: NSView, window: NSWindow, reset: () throws -> Void,
                                     read: () throws -> String) throws {
        let cases: [(Int, CGEventFlags, String, String)] = [
            (kVK_ANSI_9, .maskShift, "(", ")"),
            (kVK_ANSI_Quote, [], "'", "'"),
            (kVK_ANSI_Quote, .maskShift, "\"", "\"")
        ]
        for (key, flags, open, close) in cases {
            try reset()
            try send(key, flags: flags, to: view, window: window, interval: 0)
            try send(kVK_ANSI_A, to: view, window: window, interval: 0)
            try send(kVK_ANSI_B, to: view, window: window, interval: 0)
            pump(0.3)
            let actual = try read()
            guard actual == "🧪" + open + "ab" + close + "后/5" else {
                throw HostFailure("英文直输 \(open) 后立即输入 ab 的正文或光标错误，实际为 \(actual)。")
            }
        }
    }

    static func webValue(_ expression: String, in web: WKWebView) throws -> String {
        var answer: Result<String, Error>?
        web.evaluateJavaScript(expression) { result, error in
            if let error { answer = .failure(error) }
            else { answer = .success(result as? String ?? "") }
        }
        try wait("网页文本域未响应。") { answer != nil }
        return try answer!.get()
    }

    static func testWeb(_ window: NSWindow) throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        window.contentView = web
        web.loadHTMLString("""
            <meta charset="UTF-8"><textarea id="field">前后</textarea>
            <div id="editor" contenteditable="true" aria-label="接受提示的编辑器"></div><script>
            const field = document.getElementById('field');
            let starts = 0, ends = 0;
            field.addEventListener('compositionstart', () => ++starts);
            field.addEventListener('compositionend', () => ++ends);
            const editor = document.getElementById('editor');
            const commits = [];
            function editorState() {
                const selection = getSelection();
                if (!selection.isCollapsed || !editor.contains(selection.focusNode)) return '选区异常';
                const prefix = document.createRange();
                prefix.selectNodeContents(editor);
                prefix.setEnd(selection.focusNode, selection.focusOffset);
                return editor.textContent + '/' + prefix.toString().length;
            }
            editor.addEventListener('keydown', event => {
                if (event.key !== 'ArrowRight' || editor.textContent) return;
                event.preventDefault();
                editor.textContent = '🧪前';
                getSelection().collapse(editor.firstChild, editor.textContent.length);
            });
            editor.addEventListener('compositionend', () => {
                const commit = { immediate: editorState() };
                commits.push(commit);
                requestAnimationFrame(() => { commit.frame = editorState(); });
            });
            </script>
            """, baseURL: nil)
        try wait("测试网页未加载。") { !web.isLoading }
        window.makeFirstResponder(web)
        let focus = try webValue("field.focus(); field.setSelectionRange(1,1); document.activeElement.id", in: web)
        guard focus == "field" else { throw HostFailure("网页文本域未取得焦点。") }
        try wait("网页文本域的系统输入上下文未就绪。") { web.inputContext?.selectedKeyboardInputSource == inputSourceID }
        for code in layout { try send(code, to: web, window: window) }
        let composing = try webValue("field.value + '/' + starts + '/' + ends", in: web)
        guard composing == "前nihao后/1/0" else { throw HostFailure("网页组合文本不符，实际为 \(composing)。") }
        try waitForCandidateWindow()
        try send(kVK_Space, to: web, window: window)
        let committed = try webValue("field.value + '/' + starts + '/' + ends", in: web)
        guard committed == "前你好后/1/1" else { throw HostFailure("网页上屏结果不符，实际为 \(committed)。") }
        print("网页文本域通过：句中组字、一次提交、保留光标后文。")
        try send(kVK_ANSI_N, to: web, window: window)
        try send(kVK_Escape, to: web, window: window)
        let cancelled = try webValue("field.value + '/' + starts + '/' + ends", in: web)
        guard cancelled == "前你好后/2/2" else { throw HostFailure("网页取消后文本不符，实际为 \(cancelled)。") }
        print("网页文本域通过：取消组合。")
        guard try webValue("editor.focus(); document.activeElement.id", in: web) == "editor" else {
            throw HostFailure("网页富文本编辑器未取得焦点。")
        }
        try send(kVK_RightArrow, to: web, window: window)
        let accepted = try webValue("editorState()", in: web)
        guard accepted == "🧪前/3" else { throw HostFailure("右方向键接受提示失败，实际为 \(accepted)。") }
        try send(kVK_ANSI_9, flags: .maskShift, to: web, window: window)
        let pairEnabled = try PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: nil).pairedPunctuationEnabled()
        let opened = try webValue("editorState()", in: web)
        guard opened == (pairEnabled ? "🧪前（）/4" : "🧪前（/4") else {
            throw HostFailure("输入左括号后的正文或光标不符，实际为 \(opened)。")
        }
        if !pairEnabled {
            try send(kVK_ANSI_0, flags: .maskShift, to: web, window: window)
            try send(kVK_LeftArrow, to: web, window: window)
        }
        for round in 1...2 {
            for key in layout { try send(key, to: web, window: window) }
            try send(kVK_Space, to: web, window: window)
            let commit = "commits[\(round - 1)]"
            try wait("第 \(round) 次选词后未收到下一帧的光标位置。") {
                (try? webValue("String(\(commit)?.frame !== undefined)", in: web)) == "true"
            }
            let prefix = "🧪前（" + String(repeating: "你好", count: round)
            let expected = "\(prefix)）/\(prefix.utf16.count)"
            let actual = try webValue("[\(commit).immediate, \(commit).frame].join('|')", in: web)
            guard actual == "\(expected)|\(expected)" else {
                throw HostFailure("第 \(round) 次选词的正文或光标位置错误（上屏时|下一帧）：\(actual)。")
            }
        }
        if pairEnabled {
            print("网页富文本通过：接受提示后输入左括号，直接连续选词两次，光标都保持在括号内。")
        } else {
            print("网页富文本通过：关闭配对时手动输入括号，左移后连续选词两次。")
        }
        _ = try webValue("field.focus(); document.activeElement.id", in: web)
        try toggleMode(in: web, window: window)
        try send(kVK_ANSI_A, flags: .maskShift, to: web, window: window)
        try send(kVK_ANSI_P, to: web, window: window)
        let english = try webValue("field.value + '/' + starts + '/' + ends", in: web)
        guard english == "前你好Ap后/2/2" else { throw HostFailure("网页 切换键英文直输失败，实际为 \(english)。") }
        if pairEnabled {
            try testFastEnglishPairs(in: web, window: window, reset: {
                _ = try webValue("editor.focus(); editor.textContent = '🧪后'; getSelection().collapse(editor.firstChild, 2)", in: web)
            }, read: { try webValue("editorState()", in: web) })
            print("网页富文本通过：英文括号、单双引号内连续输入 ab，保留后文与光标位置。")
            _ = try webValue("field.focus(); document.activeElement.id", in: web)
        }
        try toggleMode(in: web, window: window)
        try send(kVK_ANSI_N, to: web, window: window)
        try send(kVK_Escape, to: web, window: window)
        let chinese = try webValue("field.value + '/' + starts + '/' + ends", in: web)
        guard chinese == "前你好Ap后/3/3" else { throw HostFailure("网页 切换键切回中文失败，实际为 \(chinese)。") }
        print("网页文本域通过：切换键英文直输与切回中文。")
    }

    static func test() throws {
        let previousFront = NSWorkspace.shared.frontmostApplication
        let previousSource = try currentSource()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "AIME 验收 · 临时编辑器"
        window.isReleasedWhenClosed = false
        let first = NSTextView(frame: NSRect(x: 12, y: 104, width: 376, height: 84))
        let second = NSTextView(frame: NSRect(x: 12, y: 12, width: 376, height: 84))
        for editor in [first, second] {
            editor.isRichText = false
            editor.isAutomaticTextReplacementEnabled = false
            window.contentView?.addSubview(editor)
        }
        defer {
            if TISSelectInputSource(previousSource) != noErr ||
                (try? wait("无法恢复输入源。") { (try? sourceID(currentSource())) == sourceID(previousSource) }) == nil {
                fputs("恢复原输入源失败。\n", stderr)
            }
            window.close()
            previousFront?.activate(options: [])
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        window.makeFirstResponder(first)
        try wait("临时编辑器未取得焦点。") { window.isKeyWindow && app.isActive }
        let registered = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] ?? []
        guard registered.contains(where: { sourceID($0) == inputSourceID }) else {
            throw HostFailure("目标输入源尚未注册。")
        }
        let enabled = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        guard let target = enabled.first(where: { sourceID($0) == inputSourceID }) else {
            throw HostFailure("目标输入源已注册，但未出现在临时编辑器的已启用列表中。")
        }
        if sourceID(try currentSource()) == inputSourceID {
            guard let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
                  sourceID(ascii) != inputSourceID, TISSelectInputSource(ascii) == noErr else {
                throw HostFailure("无法在临时窗口切入 ASCII 键盘布局。")
            }
            try wait("临时窗口未切换到 ASCII 键盘布局。") { (try? sourceID(currentSource())) == sourceID(ascii) }
        }
        let status = TISSelectInputSource(target)
        guard status == noErr else { throw HostFailure("选择测试输入源失败，OSStatus \(status)。") }
        try wait("系统没有切换到测试输入源。") {
            (try? sourceID(currentSource())) == inputSourceID
        }
        pump(0.3)

        var failures: [String] = []
        do { try testNative(first, second, window) }
        catch { failures.append("AppKit：\(error.localizedDescription)") }
        do { try testWeb(window) }
        catch { failures.append("WebKit：\(error.localizedDescription)") }
        if !failures.isEmpty { throw HostFailure(failures.joined(separator: "\n")) }
    }

    static func testNative(_ first: NSTextView, _ second: NSTextView, _ window: NSWindow) throws {
        try wait("原生编辑器的系统输入上下文未就绪。") { first.inputContext?.selectedKeyboardInputSource == inputSourceID }
        let store = try PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: nil)
        let modes = try store.inputModes(for: Bundle.main.bundleIdentifier)
        if (modes.rule ?? modes.defaultMode) == .english {
            for key in layout { try send(key, to: first, window: window) }
            try wait("英文初始状态没有直接输入 nihao。") { !first.hasMarkedText() && first.string == "nihao" }
            first.string = ""
            try toggleMode(in: first, window: window)
        }
        for key in layout { try send(key, to: first, window: window) }
        try wait("原生编辑器未收到 nihao 组合文本。") { first.hasMarkedText() && first.string == "nihao" }
        try waitForCandidateWindow()
        try send(kVK_Space, to: first, window: window)
        try wait("空格没有将“你好”提交一次。") { first.string == "你好" && !first.hasMarkedText() }

        print("原生文本框通过：组合与一次提交。")
        try send(layout[0], to: first, window: window)
        try wait("取消测试未产生组合文本。") { first.hasMarkedText() }
        try send(kVK_Escape, to: first, window: window)
        try wait("取消后原文未恢复。") { first.string == "你好" && !first.hasMarkedText() }

        try send(layout[0], to: first, window: window)
        try wait("切换前未产生组合文本。") { first.hasMarkedText() }
        window.makeFirstResponder(second)
        pump(0.15)
        guard second.string.isEmpty, !second.hasMarkedText() else { throw HostFailure("组合文本进入另一个编辑器。") }
        for key in layout { try send(key, to: second, window: window) }
        try send(kVK_Space, to: second, window: window)
        try wait("第二个编辑器的提交结果错误。") { second.string == "你好" && !second.hasMarkedText() }
        print("原生文本框通过：取消组合、切换编辑器。")
        try toggleMode(in: second, window: window)
        try send(kVK_ANSI_A, flags: .maskShift, to: second, window: window)
        try send(kVK_ANSI_P, to: second, window: window)
        guard second.string == "你好Ap", !second.hasMarkedText() else {
            throw HostFailure("原生 切换键英文直输失败，实际为 \(second.string)。")
        }
        try toggleMode(in: second, window: window)
        try send(kVK_ANSI_N, to: second, window: window)
        guard second.hasMarkedText() else { throw HostFailure("原生 切换键未切回中文。") }
        try send(kVK_Escape, to: second, window: window)
        try send(kVK_ANSI_A, flags: .maskShift, to: second, window: window)
        try send(kVK_ANSI_P, to: second, window: window)
        try send(kVK_ANSI_I, flags: .maskShift, to: second, window: window)
        try send(kVK_Space, to: second, window: window)
        guard second.string == "你好ApApI", !second.hasMarkedText() else {
            throw HostFailure("中文模式未保留英文大小写，实际为 \(second.string)。")
        }
        let shijie = [kVK_ANSI_S, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_I, kVK_ANSI_E]
        for key in layout + shijie { try send(key, to: second, window: window) }
        try send(kVK_DownArrow, to: second, window: window)
        try send(kVK_Space, to: second, window: window)
        guard second.string.hasSuffix("你好shijie"), second.markedRange().length == 8 else {
            throw HostFailure("方向键和空格未选中第二个分段候选，实际为 \(second.string)。")
        }
        let composing = second.string
        try send(kVK_Escape, to: second, window: window)
        // With automatic AI suggestions enabled, the first Esc dismisses the suggestion.
        if second.string == composing, second.markedRange().length == 8 {
            try waitForCandidateWindow()
            try send(kVK_Escape, to: second, window: window)
        }
        guard second.string == "你好ApApI", !second.hasMarkedText() else { throw HostFailure("取消分段后原文改变。") }
        second.string = "🧪后"
        second.setSelectedRange(NSRange(location: 2, length: 0))
        for code in layout { try send(code, to: second, window: window) }
        try send(kVK_LeftArrow, to: second, window: window)
        try wait("左方向键未在原生编辑器定位到 ni|hao。") {
            second.string == "🧪nihao后" && second.selectedRange() == NSRange(location: 4, length: 0) &&
                second.markedRange() == NSRange(location: 2, length: 5)
        }
        try send(kVK_Space, to: second, window: window)
        let firstPart = second.string.dropFirst().dropLast(4)
        guard firstPart.count == 1, second.string == "🧪" + firstPart + "hao后", second.hasMarkedText() else {
            throw HostFailure("选择 ni 的候选后未保留 hao，实际为 \(second.string)。")
        }
        try send(kVK_Space, to: second, window: window)
        let result = second.string
        guard result.hasPrefix("🧪" + firstPart), result.hasSuffix("后"), result.count == 4,
              !second.hasMarkedText(), second.selectedRange() == NSRange(location: result.utf16.count - 1, length: 0) else {
            throw HostFailure("分段上屏后正文或光标位置错误，实际为 \(result)，\(second.selectedRange())。")
        }
        print("原生文本框通过：左右分词后分别确认 ni 和 hao，保留两侧原文。")
        if try PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: nil).pairedPunctuationEnabled() {
            for (key, open, close) in [(kVK_ANSI_9, "（", "）"), (kVK_ANSI_Quote, "“", "”")] {
                second.string = "🧪后"
                second.setSelectedRange(NSRange(location: 2, length: 0))
                try send(key, flags: .maskShift, to: second, window: window)
                let pair = "🧪" + open + close + "后"
                let until = Date().addingTimeInterval(0.4)
                while second.selectedRange() != NSRange(location: 3, length: 0), Date() < until { pump(0.01) }
                guard second.string == pair, second.selectedRange() == NSRange(location: 3, length: 0) else {
                    throw HostFailure("原生输入左符号 \(open) 后正文或光标错误：\(second.string)，\(second.selectedRange())。")
                }
                for code in layout { try send(code, to: second, window: window) }
                try send(kVK_Space, to: second, window: window)
                guard second.string == "🧪" + open + "你好" + close + "后", second.selectedRange().location == 5 else {
                    throw HostFailure("原生成对符号内直接上屏失败：\(second.string)，\(second.selectedRange())。")
                }
            }
            second.string = "🧪后"
            second.setSelectedRange(NSRange(location: 2, length: 0))
            try send(kVK_ANSI_9, flags: .maskShift, to: second, window: window, interval: 0)
            try send(layout[0], to: second, window: window)
            for code in layout.dropFirst() { try send(code, to: second, window: window) }
            try send(kVK_Space, to: second, window: window)
            guard second.string == "🧪（你好）后", second.selectedRange().location == 5 else {
                throw HostFailure("左括号和下一字母连续输入时上屏或选区错误：\(second.string)，\(second.selectedRange())。")
            }
            print("原生文本框通过：括号和引号自动配对，立即打字的汉字均在两个符号之间。")
            try toggleMode(in: second, window: window)
            defer { try? toggleMode(in: second, window: window) }
            try testFastEnglishPairs(in: second, window: window, reset: {
                second.string = "🧪后"
                second.setSelectedRange(NSRange(location: 2, length: 0))
            }, read: {
                let range = second.selectedRange()
                return range.length == 0 ? "\(second.string)/\(range.location)" : "选区未折叠：\(range)"
            })
            print("原生文本框通过：英文括号、单双引号内连续输入 ab，保留后文与光标位置。")
        }
        print("原生文本框通过：切换键来回切换、混合大小写、分段选词与取消。")
    }

    static func main() {
        do { try test() }
        catch {
            fputs("验收失败：\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
