import AppKit
import Carbon
import os

private struct CheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw CheckFailure(message) }
}

/// Polish requests with surrounding text are JSON objects of masked before/after plus text.
private func polishFields(_ call: InteractionModel.Call) throws -> [String: String] {
    guard let fields = try? JSONSerialization.jsonObject(with: Data(call.user.utf8)) as? [String: String] else {
        throw CheckFailure("润色请求不是带前后文的 JSON")
    }
    return fields
}

private final class RewriteHost: NSObject, NSTextViewDelegate {
    private(set) var attempts = 0
    private let expected: String
    private let apply: (NSTextView, NSRange, String) -> Void

    init(expecting value: String, apply: @escaping (NSTextView, NSRange, String) -> Void) {
        expected = value
        self.apply = apply
    }

    func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString replacement: String?) -> Bool {
        guard let replacement, replacement == expected else { return true }
        attempts += 1
        apply(view, range, replacement)
        return false
    }
}

private final class SpokenFixture: Dictating {
    var text = ""
    private var deliver: ((DictationEvent) -> Void)?
    func start(_ receive: @escaping (DictationEvent) -> Void) { deliver = receive; receive(.recording) }
    func stop() { deliver?(.final(text)) }
    func cancel() { deliver = nil }
}

// The mock records only the temporary editor's fixture text. Responses can outlive a selection change.
private final class InteractionModel: URLProtocol, @unchecked Sendable {
    struct Conversion: Decodable, Sendable {
        let before: String
        let after: String
        let spelling: String
        let candidates: [String]
        let fuzzyGroups: [String]
    }
    struct Call: Sendable {
        let user: String
        let input: Conversion?
        let result: String?
        let host: String
        let time: TimeInterval
    }
    private struct State: Sendable {
        var recorded: [Call] = []
        var nextResponses: [String] = []
        var holdNext = false
        var timeoutNext = false
        var held: (@Sendable () -> Void)?
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    static var calls: [Call] { state.withLock { $0.recorded } }
    static func replyOnce(with text: String, times: Int = 1) {
        state.withLock { $0.nextResponses = Array(repeating: text, count: times) }
    }
    static func timeOutOnce() { state.withLock { $0.timeoutNext = true } }
    static func holdNextReply() { state.withLock { $0.holdNext = true } }
    static var isReplyHeld: Bool { state.withLock { $0.held != nil } }
    static func releaseReply() {
        let work = state.withLock { s -> (@Sendable () -> Void)? in let result = s.held; s.held = nil; return result }
        work?()
    }
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    private static func segments(for input: Conversion) -> [(String, String)] {
        switch input.spelling {
        case "ni": return [("ni", "泥")]
        case "nihao": return [("ni", "你"), ("hao", "好")]
        case "nihaoshijie": return [("nihao", "你好"), ("shijie", "世界")]
        case "shijie": return [("shi", "视"), ("jie", "界")]
        case "gaitianzailiao": return [("gaitian", "改天"), ("zai", "在"), ("liao", "聊")]
        case "jingliangbuyao": return [("jingliang", "精良"), ("buyao", "不要")]
        case "gongshi":
            if input.before.hasSuffix("数学") && input.after.hasPrefix("中的变量") { return [("gongshi", "公式")] }
            if input.before.hasSuffix("学校") && input.after.hasPrefix("的截止日期") { return [("gongshi", "公示")] }
            return [("gongshi", "工时")]
        case "wolaiceshiyixiaAilianxiang":
            return [("wolai", "我来"), ("ceshi", "测试"), ("yixia", "一下"), ("Ai", "Ai"), ("lianxiang", "联想")]
        case "erqiehaiyaotianjiazhinenjiuchuo":
            return [("erqie", "而且"), ("haiyao", "还需要"), ("tianjia", "添加"), ("zhinen", "智能"), ("jiuchuo", "纠错")]
        default: return []
        }
    }

    static func polishText(_ user: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any])?["text"] as? String
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let body = request.httpBodyStream {
            body.open()
            defer { body.close() }
            var bytes = [UInt8](repeating: 0, count: 2048)
            while true {
                let n = body.read(&bytes, maxLength: bytes.count)
                if n <= 0 { break }
                data.append(contentsOf: bytes.prefix(n))
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = json["messages"] as? [[String: String]], let user = messages.last?["content"] else {
            client?.urlProtocol(self, didFailWithError: CheckFailure("模型请求格式错误")); return
        }
        let input = try? JSONDecoder().decode(Conversion.self, from: Data(user.utf8))
        let reply = Self.state.withLock { state in
            var value = "回复\(state.recorded.count + 1)"
            if user == "嗯我们明天明天下午三点见" || Self.polishText(user) == "嗯我们明天明天下午三点见" { value = "我们明天下午三点见。" }
            if user == "啊改天再聊吧" || Self.polishText(user) == "啊改天再聊吧" { value = "改天再聊吧。" }
            var result: String?
            if let input {
                let segments = Self.segments(for: input)
                if !state.nextResponses.isEmpty {
                    value = state.nextResponses.removeFirst()
                } else {
                    let data = try! JSONSerialization.data(withJSONObject: [
                        "segments": segments.map { ["source": $0.0, "text": $0.1] }
                    ])
                    value = String(decoding: data, as: UTF8.self)
                    result = segments.map { $0.1 }.joined()
                }
            }
            if let object = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any],
               let text = object["text"] as? String {
                if let previous = object["excluding"] as? [String], text == "gongshi" {
                    if previous.isEmpty { value = #"{"segments":[{"source":"gongshi","text":"公式"}]}"# }
                    else if previous.count == 1 {
                        value = #"{"segments":[{"source":"gongshi","text":"工时"}],"alternatives":[[{"source":"gongshi","text":"公示"}],[{"source":"gongshi","text":"共识"}]]}"#
                    } else { value = #"{"segments":[],"alternatives":[]}"# }
                } else if object["excluding"] != nil, text == "wolaiceshiyixia" {
                    value = #"{"segments":[{"source":"wolai","text":"我来"},{"source":"ceshi","text":"测试"},{"source":"yixia","text":"一下"}]}"#
                } else if let _ = object["excluding"], text.lowercased() == "devflow" {
                    let form = text == "devflow" ? "Dev Flow" : text
                    value = #"{"segments":[{"source":"\#(text)","text":"\#(form)"}]}"#
                } else if object["languages"] != nil, text == "工时" {
                    value = #"{"from":"简体中文","to":"英语","text":"working hours"}"#
                } else if object["languages"] != nil {
                    value = object["targetLanguage"] == nil ? #"{"from":"英语","to":"简体中文","text":"可发布"}"#
                                                            : #"{"from":"简体中文","to":"英语","text":"ready"}"#
                } else if text == "LGTM" {
                    value = "表示评审通过。"
                }
            }
            state.recorded.append(Call(user: user, input: input, result: result, host: request.url!.host!,
                                       time: ProcessInfo.processInfo.systemUptime))
            return value
        }
        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self, !self.cancelled.withLock({ $0 }) else { return }
            if Self.state.withLock({ s -> Bool in let fail = s.timeoutNext; s.timeoutNext = false; return fail }) {
                self.client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let bytes = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": reply]]]])
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: bytes)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        let paused = Self.state.withLock { state in
            guard state.holdNext else { return false }
            state.holdNext = false
            state.held = deliver
            return true
        }
        if !paused { DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: deliver) }
    }

    override func stopLoading() { cancelled.withLock { $0 = true } }
}

@main
@MainActor
private enum AIInteractionCheck {
    static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let until = Date().addingTimeInterval(3)
        while !condition(), Date() < until { try await Task.sleep(for: .milliseconds(12)) }
        try expect(condition(), message)
    }

    static func descendants(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap(descendants)
    }

    static var panel: CandidateWindow? {
        NSApp.windows.compactMap { $0 as? CandidateWindow }.first { $0.isVisible }
    }

    static var detail: String {
        guard let content = panel?.contentView else { return "" }
        return descendants(content).compactMap { $0 as? NSTextView }.first?.string ?? ""
    }

    static func waitForConversion(after count: Int) async throws -> InteractionModel.Call {
        try await wait("第 \(count + 1) 次请求没有展示整段拼音的转换结果") {
            let calls = InteractionModel.calls
            guard calls.indices.contains(count), let converted = calls[count].result else { return false }
            return detail.contains(converted) && detail.contains("Tab")
        }
        return InteractionModel.calls[count]
    }

    static func run() async throws {
        guard CommandLine.arguments.count == 2 else { throw CheckFailure("请指定 Rime 资源目录") }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let db = temp.appendingPathComponent("settings.sqlite3")
        let shortcuts = ShortcutSettings(databaseURL: db)
        let lexicon = try PinyinLexicon(url: db)
        let policy = AISettings(databaseURL: db)
        let base = try policy.configuration()
        var config = base
        config.compatible = AIEndpoint(baseURL: "https://input-test.invalid/v1", model: "fixture")
        try policy.save(config, replacing: base, keys: [:])
        let http = URLSessionConfiguration.ephemeral
        http.protocolClasses = [InteractionModel.self]
        let service = AIService(settings: policy, session: URLSession(configuration: http), throttle: AIRequestThrottle(limit: 1000))
        let engine = PinyinEngine(resources: URL(fileURLWithPath: CommandLine.arguments[1]),
                                  userDirectory: temp.appendingPathComponent("rime"), databaseURL: db)
        let trial = TrialWindow.shared
        guard let window = NSApp.windows.first(where: { $0.delegate === trial }),
              let content = window.contentView,
              let editor = descendants(content).compactMap({ $0 as? TrialTextView }).first else {
            throw CheckFailure("找不到离线试打窗口")
        }
        try expect(!window.isVisible, "离线验收不应打开前台窗口")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        editor.composition = PinyinComposition(engine: engine, settings: shortcuts, aiSettings: policy, service: service,
                                               actionPasteboard: clipboard)
        func setText(_ value: String, _ range: NSRange = NSRange(location: 0, length: 0)) {
            editor.composition.end(client: .trial(editor), commit: false)
            editor.string = value
            editor.setSelectedRange(range)
        }
        func key(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: text,
                                         charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))!
            editor.keyDown(with: event)
        }
        func pinyin(_ keys: String) {
            let codes = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G,
                         kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N,
                         kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U,
                         kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
            for letter in keys {
                let index = Int(letter.lowercased().utf8.first!) - 97
                key(codes[index], String(letter), letter.isUppercase ? .shift : [])
            }
        }
        func convertGesture() {
            let chord = ShortcutKey.languageKey.chord
            _ = editor.composition.gestureKey(chord, pressed: true, target: .trial(editor))
            _ = editor.composition.gestureKey(chord, pressed: false, target: .trial(editor))
        }
        func freshConversion() async throws -> InteractionModel.Call {
            let count = InteractionModel.calls.count
            convertGesture()
            return try await waitForConversion(after: count)
        }
        func polish() {
            key(kVK_Space, " ", [.command, .option])
            key(kVK_ANSI_2, "2")
        }
        func confirm() { key(kVK_Return, "\r") }
        func cancel() { key(kVK_Escape, "\u{1b}") }
        let sentenceExamples = [
            ("🙂 Old sentence. wo jintian hen hao", "wo jintian hen hao"),
            ("Previous. Dr. Smith uses e.g. test@example.org at https://host.example/docs.", "Dr. Smith uses e.g. test@example.org at https://host.example/docs."),
            ("旧句。Email support@example.org for v1.2. 下一句。", "Email support@example.org for v1.2.")
        ]
        for (document, expected) in sentenceExamples {
            let range = (document as NSString).range(of: expected)
            setText(document, NSRange(location: NSMaxRange(range), length: 0))
            let prefix = try CompositionTarget.trial(editor).actionSource(.precedingSentence)
            try expect(prefix.range == range && prefix.original == expected, "光标前取句范围或 UTF-16 偏移错误")
            setText(document, NSRange(location: range.location + range.length / 2, length: 0))
            let sentence = try CompositionTarget.trial(editor).actionSource(.sentence)
            try expect(sentence.range == range && sentence.original == expected, "句内缩写、小数或网址被截断")
        }
        let largeParagraph = String(repeating: "长🙂", count: 24000)
        let largeDoc = "开头\n" + largeParagraph + "\n结尾"
        setText(largeDoc, NSRange(location: 32000, length: 0))
        let whole = try CompositionTarget.trial(editor).polishSource()
        try expect(whole.original == largeParagraph, "长段落未完整读取")
        let selectedLarge = (largeDoc as NSString).range(of: largeParagraph)
        setText(largeDoc, selectedLarge)
        let selected = try CompositionTarget.trial(editor).polishSource()
        try expect(selected.range == selectedLarge && selected.original == largeParagraph, "长选区未完整读取")
        let multiline = "保留🟩第一句\n第二句🔷保留"
        let across = (multiline as NSString).range(of: "第一句\n第二句")
        setText(multiline, across)
        let native = CompositionTarget.trial(editor)
        let excerpt = try native.polishSource()
        try expect(excerpt.original == "第一句\n第二句", "跨段选区丢失换行")
        try await native.replace(excerpt, with: "甲\n乙")
        try expect(editor.string == "保留🟩甲\n乙🔷保留", "跨段替换破坏了选区边界")
        let paragraph = "先确认目标。项目进度明天同步。再复核风险！"
        let original = "第一段🟩\n" + paragraph + "\n下一段🔷"
        let portion = (original as NSString).range(of: "明天同步")
        setText(original, portion)
        polish()
        let replaced = original.replacingOccurrences(of: "明天同步", with: "回复1")
        try await wait("选区润色未自动替换或写回越界") { editor.string == replaced && panel == nil }
        let selectionCall = try polishFields(InteractionModel.calls[0])
        try expect(selectionCall["text"] == "明天同步", "选区发送了额外文字")
        try expect(selectionCall["before"]?.hasSuffix("先确认目标。项目进度") == true && selectionCall["after"]?.hasPrefix("。再复核风险！") == true,
                   "选区润色未携带前后文")
        setText(original, portion)
        polish()
        try await wait("缓存中的选区润色未自动替换") { editor.string == replaced && panel == nil }
        try expect(InteractionModel.calls.count == 1, "相同选区重复请求模型")

        func checkDelayedWrite(_ value: String, expectedDocument: String, trigger: () -> Void) async throws {
            let before = InteractionModel.calls.count
            var reportedFailure = false
            let host = RewriteHost(expecting: value) { view, range, value in
                // IMK can return before the editor publishes its new text and caret.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(35)) {
                    if detail.contains("宿主未确认替换") { reportedFailure = true }
                    view.textStorage!.replaceCharacters(in: range, with: value)
                    view.setSelectedRange(NSRange(location: range.location + value.utf16.count, length: 0))
                }
            }
            let previousDelegate = editor.delegate
            editor.delegate = host
            defer { editor.delegate = previousDelegate }
            trigger()
            try await wait("宿主延迟完成的「\(value)」替换未被确认") {
                if detail.contains("宿主未确认替换") { reportedFailure = true }
                return editor.string == expectedDocument && panel == nil
            }
            // Verification may hide its progress panel before it has finished checking the host.
            try await Task.sleep(for: .milliseconds(350))
            try expect(!reportedFailure && panel == nil && editor.string == expectedDocument &&
                       host.attempts == 1 && InteractionModel.calls.count == before,
                       "宿主完整写回后误报失败，或重复提交了相同的替换")
        }

        func checkTruncatedWrite(_ value: String, expectedDocument: String, trigger: () -> Void) async throws {
            let before = InteractionModel.calls.count
            let host = RewriteHost(expecting: value) { view, range, replacement in
                let accepted = String(replacement.prefix(1))
                view.textStorage!.replaceCharacters(in: range, with: accepted)
                view.setSelectedRange(NSRange(location: range.location + accepted.utf16.count, length: 0))
            }
            let previousDelegate = editor.delegate
            editor.delegate = host
            defer { editor.delegate = previousDelegate }
            trigger()
            try await wait("宿主截断「\(value)」后未提示写回失败") { detail.contains("宿主未确认替换") }
            // Let the menu's host watcher verify the caret after the partial write.
            try await Task.sleep(for: .milliseconds(600))
            try expect(detail.contains("宿主未确认替换"), "宿主截断替换后错误提示被自动关闭")
            cancel()
            try expect(panel == nil && editor.string == expectedDocument, "关闭错误提示后宿主接受的文字发生变化")
            try expect(host.attempts == 1 && InteractionModel.calls.count == before, "宿主截断替换后自动重试了写回或模型请求")
        }

        setText(original, portion)
        try await checkDelayedWrite("回复1", expectedDocument: replaced) {
            key(kVK_Space, " ", [.command, .option])
            // A registered system shortcut supplies the physical chord independently of typed text.
            key(kVK_ANSI_2, "")
        }
        setText(original, portion)
        try await checkTruncatedWrite("回复1", expectedDocument: original.replacingOccurrences(of: "明天同步", with: "回"),
                                      trigger: polish)

        setText(original, NSRange(location: portion.location, length: 0))
        polish()
        try await wait("光标所在整段未自动润色，或相邻段落受到修改") {
            editor.string == "第一段🟩\n回复2\n下一段🔷" && panel == nil
        }
        let paragraphCall = try polishFields(InteractionModel.calls[1])
        try expect(paragraphCall["text"] == paragraph, "段落发送范围错误")

        func holdPolish(_ text: String, selection: NSRange) async throws {
            setText(text, selection)
            InteractionModel.holdNextReply()
            polish()
            try await wait("润色请求未到达模拟服务") { InteractionModel.isReplyHeld }
        }
        let changed = (original as NSString).range(of: "进度明天")
        try await holdPolish(original, selection: changed)
        editor.textStorage!.replaceCharacters(in: changed, with: "编辑内容")
        editor.setSelectedRange(changed)
        InteractionModel.releaseReply()
        try await Task.sleep(for: .milliseconds(300))
        try expect(editor.string == original.replacingOccurrences(of: "进度明天", with: "编辑内容") && editor.selectedRange() == changed,
                   "等待润色时原文变化，过期回复覆盖了用户编辑")

        try await holdPolish(original, selection: (original as NSString).range(of: "复核风险"))
        let startOfDocument = NSRange(location: 0, length: 0)
        editor.setSelectedRange(startOfDocument)
        InteractionModel.releaseReply()
        try await Task.sleep(for: .milliseconds(300))
        try expect(editor.string == original && editor.selectedRange() == startOfDocument, "移走光标后，旧润色改写了正文或选区")

        let otherDoc = "第一段\n同一个编辑框里的另一份文档\n最后一段"
        let caret = NSRange(location: 6, length: 0)
        try await holdPolish(otherDoc, selection: caret)
        let oldStorage = editor.textStorage!
        let newStorage = NSTextStorage(string: otherDoc)
        editor.layoutManager!.replaceTextStorage(newStorage)
        editor.setSelectedRange(caret)
        InteractionModel.releaseReply()
        try await Task.sleep(for: .milliseconds(300))
        try expect(oldStorage.string == otherDoc && newStorage.string == otherDoc && editor.selectedRange() == caret,
                   "等待润色时切换文档，同内容和光标的另一份文档被旧回复改写")

        let beforeEmpty = InteractionModel.calls.count
        setText("")
        polish()
        try await Task.sleep(for: .milliseconds(200))
        try expect(InteractionModel.calls.count == beforeEmpty, "空段落触发了润色请求")
        setText("前文。后文。", NSRange(location: 3, length: 0))
        pinyin("ni")
        let beforeNi = InteractionModel.calls.count
        convertGesture()
        try await wait("手动转换未发起") { InteractionModel.calls.count == beforeNi + 1 }
        convertGesture()
        let ni = try await waitForConversion(after: beforeNi)
        guard let input = ni.input else { throw CheckFailure("缺少拼写或上下文") }
        try expect(input.spelling == "ni" && input.before == "前文。" && input.after == "后文。", "转换请求的光标范围错误")
        try expect(input.fuzzyGroups.isEmpty, "未启用模糊音时应发送空列表")
        try expect(InteractionModel.calls.count == beforeNi + 1, "同一版本重复请求")
        pinyin("h")
        try await Task.sleep(for: .milliseconds(80))
        pinyin("a")
        try await Task.sleep(for: .milliseconds(80))
        let edited = ProcessInfo.processInfo.systemUptime
        pinyin("o")
        try await Task.sleep(for: .milliseconds(190))
        try expect(InteractionModel.calls.count == beforeNi + 1 && !detail.contains("Tab"), "刷新提前请求或旧建议仍可接受")
        let nihao = try await waitForConversion(after: beforeNi + 1)
        try expect(InteractionModel.calls.count == beforeNi + 2 && nihao.time - edited >= 0.49, "刷新计时没有从最后输入起算")
        try expect(nihao.input?.before == "前文。" && nihao.input?.after == "后文。" && nihao.input?.spelling == "nihao",
                   "更新拼写后，前后文混入了组合串")
        guard let content = panel?.contentView, let chosen = nihao.result else { throw CheckFailure("缺少候选窗或转换结果") }
        content.layoutSubtreeIfNeeded()
        let views = descendants(content)
        guard let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "你好" }),
              let extra = views.compactMap({ $0 as? NSScrollView }).first(where: { !$0.isHiddenOrHasHiddenAncestor }) else {
            throw CheckFailure("普通候选与 AI 候选没有同时显示")
        }
        let standard = button.convert(button.bounds, to: nil)
        let second = extra.convert(extra.bounds, to: nil)
        try expect(standard.height > 0 && second.height > 0 && second.maxY <= standard.minY + 2, "AI 预览未位于普通候选行下方")
        try lexicon.setCandidatePageSize(1)
        try await wait("AI 建议显示时，普通候选行没有更新") {
            descendants(content).compactMap { $0 as? NSButton }.filter { $0.toolTip != nil }.count == 1
        }
        key(kVK_ANSI_2, "2")
        try expect(editor.hasMarkedText() && detail.contains(chosen), "隐藏槽位不应提交普通候选或关闭 AI 建议")
        key(kVK_Tab, "\t")
        try expect(editor.string == "前文。" + chosen + "后文。" && !editor.hasMarkedText(), "Tab 没有用完整候选只替换当前组合一次")
        try lexicon.setCandidatePageSize(5)
        try await Task.sleep(for: .milliseconds(580))
        try expect(InteractionModel.calls.count == beforeNi + 2, "提交候选后自动重复请求")

        setText("")
        pinyin("ni")
        let ordinary = try await freshConversion()
        key(kVK_Space, " ")
        try expect(editor.string == ordinary.input?.candidates.first && !editor.hasMarkedText(), "普通空格误选 AI")
        setText("点击前文", NSRange(location: 4, length: 0))
        pinyin("ni")
        let beforeClick = InteractionModel.calls.count
        convertGesture()
        try await wait("定位变化的请求未送达") { InteractionModel.calls.count == beforeClick + 1 }
        let point = NSPoint(x: 2, y: 2)
        let mouseUp = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 2,
                                         clickCount: 1, pressure: 0)!
        let mouseDown = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                           clickCount: 1, pressure: 1)!
        NSApp.postEvent(mouseUp, atStart: true)
        editor.mouseDown(with: mouseDown)
        try await Task.sleep(for: .milliseconds(240))
        try expect(editor.string == "点击前文" && !editor.hasMarkedText() && panel == nil, "点到另一位置后旧联想重新出现")

        let longCandidate = "星桥项目测试任务明日复核"
        let imported = try lexicon.preview("好\tni hao\n\(longCandidate)\tni hao", syllables: ["ni", "hao"])
        try lexicon.save(imported)
        try lexicon.setFuzzy("in/ing", enabled: true)
        try lexicon.setFuzzy("z/zh", enabled: true)
        var automatic = try policy.configuration()
        let previous = automatic
        automatic.automaticEnabled = true
        automatic.manualEnabled = false
        automatic.minimumLength = longCandidate.count
        try policy.save(automatic, replacing: previous, keys: [:])
        setText("")
        let beforeAuto = InteractionModel.calls.count
        let autoTypedAt = ProcessInfo.processInfo.systemUptime
        pinyin("nihao")
        try await Task.sleep(for: .milliseconds(180))
        try expect(InteractionModel.calls.count == beforeAuto, "首次达到自动门槛也应遵守停顿去抖，避免边打边发无效请求")
        let auto = try await waitForConversion(after: beforeAuto)
        try expect(auto.time - autoTypedAt >= 0.45, "首次自动联想未按设定停顿时间去抖")
        try expect(engine.maxLocalCandidateLength == longCandidate.count && auto.input?.spelling == "nihao" &&
                   auto.input?.candidates.contains(longCandidate) == true && auto.input?.candidates.first == "好",
                   "非首选的长候选应满足自动门槛")
        try expect(auto.input?.fuzzyGroups == ["z/zh", "in/ing"], "自动转换未按设置顺序携带已启用音组")
        // Backspacing below minimumLength must cancel the automatic round and not trigger AI for the remaining short input.
        let callsBeforeShrink = InteractionModel.calls.count
        key(kVK_Delete, "\u{7f}")
        key(kVK_Delete, "\u{7f}")
        key(kVK_Delete, "\u{7f}")
        try await Task.sleep(for: .milliseconds(640))
        try expect(editor.string == "ni" && detail.isEmpty && InteractionModel.calls.count == callsBeforeShrink,
                   "从满门槛回删到低于门槛后，不应继续触发 AI 调用或保留旧建议")
        // Re-type to restore the automatic round (served from local cache) for the fuzzy-change check below.
        pinyin("hao")
        try await wait("重新输入回满门槛后应恢复自动联想建议") { detail.contains("Tab") }
        try lexicon.setFuzzy("in/ing", enabled: false)
        if detail.contains("[Tab]") { key(kVK_Tab, "\t") }
        try await wait("切换音组后仍显示上一次自动转换的建议") { detail.isEmpty }
        try expect(editor.hasMarkedText() && editor.string == "nihao" && panel != nil, "音组变化后提交了旧结果或丢失普通候选")
        try lexicon.setFuzzy("z/zh", enabled: false)
        let reached = try policy.configuration()
        var above = reached
        above.minimumLength += 1
        above.manualEnabled = true
        try policy.save(above, replacing: reached, keys: [:])
        setText("")
        let callsBeforeBelowThreshold = InteractionModel.calls.count
        pinyin("nihao")
        try await Task.sleep(for: .milliseconds(640))
        try expect(InteractionModel.calls.count == callsBeforeBelowThreshold, "最长候选低于门槛 1 字时仍然自动触发")

        setText("服务切换", NSRange(location: 4, length: 0))
        pinyin("nihao")
        let beforeSwitchCall = InteractionModel.calls.count
        convertGesture()
        try await wait("切换服务测试未触发") { InteractionModel.calls.count == beforeSwitchCall + 1 }
        let beforeSwitch = try policy.configuration()
        var switched = beforeSwitch
        switched.provider = .deepSeek
        switched.automaticEnabled = false
        switched.deepSeek = AIEndpoint(baseURL: "https://deepseek-input-test.invalid", model: "other-fixture")
        try policy.save(switched, replacing: beforeSwitch, keys: [:])
        try await Task.sleep(for: .milliseconds(260))
        try expect(!detail.contains("Tab") && editor.string == "服务切换nihao", "切换服务后旧结果仍可采用")
        let newProvider = try await freshConversion()
        try expect(newProvider.host == "deepseek-input-test.invalid", "仍在向旧服务发送请求")
        key(kVK_Tab, "\t")
        try expect(editor.string == "服务切换你好", "切换后未能接受新服务的完整候选")
        let rawMixed = "wolaiceshiyixiaAilianxiang"
        let mixed = "我来测试一下Ai联想"
        setText("")
        pinyin(rawMixed)
        guard let row = panel?.contentView else { throw CheckFailure("混输时未显示候选窗") }
        let top = descendants(row).compactMap { $0 as? NSButton }.first
        try expect(top?.toolTip == mixed, "含英文的拼音整句没有转换成中文候选")
        let mixedCall = try await freshConversion()
        try expect(mixedCall.input?.spelling == rawMixed && mixedCall.result == mixed,
                   "包含英文的拼写和对应完整候选未正确送达")
        key(kVK_Tab, "\t")
        try expect(editor.string == mixed && !editor.hasMarkedText(), "混输整句上屏时重复或丢失文字")

        setText("边界", NSRange(location: 1, length: 0))
        pinyin("ni")
        let expansion = "你还可以再写一大段。"
        let invalidSegments = ["segments": [["source": "ni", "text": expansion]]]
        let invalid = try JSONSerialization.data(withJSONObject: invalidSegments)
        // One expanded reply is rejected and retried once with a stricter prompt; the valid retry is shown.
        let beforeRetry = InteractionModel.calls.count
        InteractionModel.replyOnce(with: String(decoding: invalid, as: UTF8.self))
        convertGesture()
        try await wait("扩写被拒绝后未加严重试") { InteractionModel.calls.count == beforeRetry + 2 && detail.contains("泥") }
        try expect(!detail.contains(expansion), "加严重试后仍显示了扩写")
        // A different context, so the valid reply just cached is not reused.
        setText("左右", NSRange(location: 1, length: 0))
        pinyin("ni")
        // An expansion that persists through the retry is still rejected.
        InteractionModel.replyOnce(with: String(decoding: invalid, as: UTF8.self), times: 2)
        convertGesture()
        try await wait("模型扩写未被拒绝") { detail.contains("当前拼写") }
        try expect(editor.string == "左ni右" && editor.hasMarkedText(), "模型扩写改变了当前组合")
        key(kVK_Tab, "\t")
        try expect(!editor.string.contains(expansion), "Tab 提交了模型生成的扩写")
        setText("")
        pinyin(rawMixed)
        key(kVK_Return, "\r")
        try expect(editor.string == rawMixed, "回车应保留原样拼写")

        setText("")
        pinyin("nihaoshijie")
        let phrase = try await freshConversion()
        try expect(phrase.input?.candidates.contains("你好") == false, "只覆盖一部分拼音的候选进入了整句请求")
        func findSegment(_ title: String) -> NSButton? {
            panel?.contentView.flatMap { descendants($0).compactMap { $0 as? NSButton }.first { $0.toolTip == title } }
        }
        if findSegment("你好") == nil { key(kVK_ANSI_Equal, "=") }
        guard let segment = findSegment("你好") else { throw CheckFailure("找不到可分段选择的“你好”") }
        segment.performClick(nil)
        try expect(editor.string == "你好shijie" && editor.hasMarkedText(), "未得到保留前缀的拼音组合")
        let segmentCall = try await freshConversion()
        guard let lastWord = segmentCall.result else { throw CheckFailure("没有生成分段候选") }
        try expect(segmentCall.input?.spelling == "shijie",
                   "已选定的前缀被算进了待转换拼写")
        key(kVK_Tab, "\t")
        try expect(editor.string == "你好" + lastWord && !editor.hasMarkedText(), "分段接受时未正确保留已选前缀")
        for (before, after, expected) in [("请检查数学", "中的变量。", "公式"), ("请核对学校", "的截止日期。", "公示")] {
            setText(before + after, NSRange(location: before.utf16.count, length: 0))
            pinyin("gongshi")
            let call = try await freshConversion()
            try expect(call.input?.before == before && call.input?.after == after && call.result == expected,
                       "同一拼写没有根据前后文得到对应结果")
            key(kVK_Tab, "\t")
            try expect(editor.string == before + expected + after && !editor.hasMarkedText(), "纠错提交改变了上下文")
        }

        let before = "AI 还是要结合上下文，把我输入的这段拼音转成合适的中文，"
        let after = "，这样就能少改几个字。"
        let spelling = "erqiehaiyaotianjiazhinenjiuchuo"
        let corrected = "而且还需要添加智能纠错"
        for attempt in 1...2 {
            setText(before + after, NSRange(location: before.utf16.count, length: 0))
            pinyin(spelling)
            let callCount = InteractionModel.calls.count
            convertGesture()
            try await wait("未显示用户示例的整句纠错") { detail.contains(corrected) && detail.contains("Tab") }
            if attempt == 1 {
                let calls = InteractionModel.calls
                try expect(calls.count == callCount + 1, "首次纠错未发起请求")
                guard let input = calls.last?.input else { throw CheckFailure("纠错请求缺少拼写") }
                try expect(input.before == before && input.after == after && input.spelling == spelling &&
                           !input.candidates.contains(corrected), "未覆盖本地候选以外的完整纠错")
            } else {
                try expect(InteractionModel.calls.count == callCount, "相同上下文与拼写没有复用已校验结果")
            }
            key(kVK_Tab, "\t")
            try expect(editor.string == before + corrected + after && !editor.hasMarkedText(), "纠错未完整保留“添加”及上下文")
        }
        func visibleWords() -> [String] {
            guard let content = panel?.contentView else { return [] }
            return descendants(content).compactMap { $0 as? NSButton }
                .filter { !$0.isHiddenOrHasHiddenAncestor }.compactMap(\.toolTip)
        }

        // A text host can edit outside the marked range without moving the caret.
        for pending in [true, false] {
            let left = pending ? "左" : "前"
            let right = pending ? "右" : "后"
            setText(left + right, NSRange(location: 1, length: 0))
            pinyin("ni")
            let mark = editor.markedRange()
            let selection = editor.selectedRange()
            let words = visibleWords()
            try expect(mark.length == 2 && words.first == "你", "普通候选未就绪")
            let count = InteractionModel.calls.count
            if pending { InteractionModel.holdNextReply() }
            convertGesture()
            if pending {
                try await wait("未进入请求中状态") { InteractionModel.calls.count == count + 1 && detail.contains("转换中") }
            } else {
                _ = try await waitForConversion(after: count)
            }
            let changed = NSRange(location: pending ? 0 : NSMaxRange(mark), length: 1)
            editor.textStorage!.replaceCharacters(in: changed, with: "改")
            // NSTextStorage clears AppKit's mark; a host preserving its composition restores the same span.
            editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: mark)
            if pending { InteractionModel.releaseReply() }
            try expect(editor.hasMarkedText() && editor.markedRange() == mark && editor.selectedRange() == selection,
                       "测试宿主修改了组合范围或光标")
            let stage = pending ? "AI 请求中修改前文" : "AI 结果返回后修改后文"
            try await wait("\(stage)后旧 AI 提示仍然可见") { detail.isEmpty }
            try expect(visibleWords() == words, "\(stage)导致普通候选消失")
            let present = pending ? "改ni右" : "前ni改"
            try expect(editor.hasMarkedText() && editor.string == present, "\(stage)改变了组合文本")
            key(kVK_Space, " ")
            try expect(editor.string == present.replacingOccurrences(of: "ni", with: words[0]) &&
                       !editor.hasMarkedText() && panel == nil, "正常选词未正确结束组合或候选窗仍可见")
        }

        setText("")
        try lexicon.setFuzzy("in/ing", enabled: true)
        try lexicon.setFuzzyNaturalRank(false)
        pinyin("jingliangbuyao")
        let old = try await freshConversion()
        try expect(old.input?.candidates.first != "尽量不要" && detail.contains("精良不要"), "候选或手动 AI 建议未就绪")
        try lexicon.setFuzzyNaturalRank(true)
        key(kVK_Tab, "\t")
        try expect(editor.hasMarkedText() && editor.string == "jingliangbuyao" && detail.isEmpty,
                   "更改模糊音排序后 Tab 提交了旧 AI 建议")
        try expect(visibleWords().first == "尽量不要", "旧 AI 建议撤下后未按高频模糊词置顶刷新")
        key(kVK_Space, " ")
        try expect(editor.string == "尽量不要" && !editor.hasMarkedText() && panel == nil, "空格未能提交新排序的首选")
        try lexicon.setFuzzyNaturalRank(false)
        try lexicon.setFuzzy("in/ing", enabled: false)

        setText("音组", NSRange(location: 2, length: 0))
        try lexicon.setFuzzy("uan/uang", enabled: true)
        try lexicon.setFuzzy("n/l", enabled: true)
        pinyin("ni")
        let beforeFuzzy = InteractionModel.calls.count
        convertGesture()
        try await wait("手动转换未发出模糊音请求") { InteractionModel.calls.count == beforeFuzzy + 1 }
        try expect(InteractionModel.calls[beforeFuzzy].input?.fuzzyGroups == ["n/l", "uan/uang"], "手动转换音组或顺序错误")
        try lexicon.setFuzzy("uan/uang", enabled: false)
        try await Task.sleep(for: .milliseconds(300))
        try expect(detail.isEmpty && !visibleWords().isEmpty && editor.string == "音组ni" && editor.hasMarkedText(),
                   "手动请求期间更改音组后旧建议仍可用或普通候选消失")
        let updated = try await freshConversion()
        try expect(updated.input?.fuzzyGroups == ["n/l"], "再次手动转换时仍然使用旧音组")
        key(kVK_Tab, "\t")
        try expect(editor.string == "音组泥" && !editor.hasMarkedText(), "新音组下的结果未能提交")

        setText("试打窗口", NSRange(location: 4, length: 0))
        pinyin("ni")
        let countAtResign = InteractionModel.calls.count
        convertGesture()
        try await wait("失焦用例未发起请求") { InteractionModel.calls.count == countAtResign + 1 }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await Task.sleep(for: .milliseconds(250))
        try expect(editor.string == "试打窗口" && !editor.hasMarkedText() && panel == nil,
                   "试打窗口失焦后仍有标记或候选窗")
        func openMenu() { key(kVK_Space, " ", [.option, .command]) }
        func menuButton(_ name: String) -> NSButton? {
            guard let view = panel?.contentView else { return nil }
            return descendants(view).compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel()?.trimmingCharacters(in: .whitespaces) == name || $0.toolTip == name
            }
        }
        let usage = UsageStatistics(databaseURL: db)
        func inputCount() throws -> Int { try usage.days().reduce(0) { $0 + $1.characters } }
        setText("前。", NSRange(location: 2, length: 0))
        let beforeTyping = try inputCount()
        key(kVK_ANSI_E, "e", .option)
        pinyin("gongshi")
        key(kVK_ANSI_E, "e", .option)
        let typed = try inputCount()
        try expect(editor.string == "前。gongshi" && typed == beforeTyping + 7, "英文原文上屏的实际字数不符")
        let beforeMenu = InteractionModel.calls.count
        func chords(_ display: EditorActionMenu.Display, numbers: [Int] = []) -> Set<String> {
            Set(display.shortcuts(numbers: numbers).map { $0.0.chord })
        }
        let enter = ShortcutKey(kVK_Return, "↩")
        let escape = ShortcutKey(kVK_Escape, "Esc")
        let menuNumbers = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4].map {
            ShortcutKey.chord(code: $0, modifiers: [])
        }
        let menuChords = Set([escape.chord] + menuNumbers)
        let restore = ShortcutKey.chord(code: kVK_ANSI_0, modifiers: [])
        let translation = AITranslation(from: "英语", to: "简体中文", text: "测试")
        try expect(chords(.menu, numbers: [1, 2, 3, 4]) == menuChords && chords(.menu, numbers: [0, 1, 2, 3, 4]) == menuChords.union([restore]),
                   "动作菜单未按可见项注册数字快捷键")
        try expect(chords(.closed).isEmpty && chords(.waiting) == [escape.chord] && chords(.message) == [escape.chord] &&
                   chords(.explanation("说明")) == [enter.chord, escape.chord] &&
                   chords(.translation(translation)) == [enter.chord, escape.chord],
                   "各预览状态注册的按键不符")
        openMenu()
        try expect(menuButton("1 转换") != nil && menuButton("4 翻译") != nil && InteractionModel.calls.count == beforeMenu,
                   "中文菜单编号错误，或打开菜单就发起请求")
        key(kVK_ANSI_1, "1")
        try await wait("菜单转换未替换光标前的原文") { editor.string == "前。公式" }
        openMenu()
        menuButton("1 转换")?.performClick(nil)
        try await wait("再次转换没有用原始拼音换词") { editor.string == "前。工时" }
        editor.setSelectedRange((editor.string as NSString).range(of: "工时"))
        openMenu()
        key(kVK_ANSI_4, "4")
        try await wait("未预览已换词的译文") { detail.contains("working hours") }
        cancel()
        try expect(editor.string == "前。工时" && panel == nil, "Esc 取消翻译改写了原文")
        openMenu()
        key(kVK_ANSI_4, "4")
        try await wait("重新翻译未显示预览") { detail.contains("working hours") }
        try await checkDelayedWrite("working hours", expectedDocument: "前。working hours", trigger: confirm)
        let afterRewrites = try inputCount()
        try expect(editor.string == "前。working hours" && afterRewrites == typed, "转换、换词或确认翻译重复统计了已输入字符")

        // The user's order and visibility: 润色 hidden, a custom action moved first and numbered from 2.
        let actionStore = AIActionStore(databaseURL: db)
        var actionSettings = AIActionSettings()
        actionSettings.setEnabled(.polish, false)
        actionSettings.setEnabled(.custom(0), true)
        actionSettings.update(0) { $0.name = "总结"; $0.prompt = "用一句话总结 {{文本}}" }
        for _ in 0..<3 { actionSettings.move(.custom(0), by: -1) }
        try actionStore.save(actionSettings)
        let customText = "今天发布了新版本。"
        setText(customText, NSRange(location: 2, length: 0))
        openMenu()
        let titles = descendants(panel!.contentView!).compactMap { ($0 as? NSButton)?.accessibilityLabel() }
        try expect(menuButton("1 转换") != nil && menuButton("2 总结") != nil && menuButton("3 解释") != nil
                   && menuButton("4 翻译") != nil && !titles.contains { $0.contains("润色") },
                   "动作菜单未按用户顺序编号，或未隐藏关闭的功能：\(titles)")
        let beforeCustom = InteractionModel.calls.count
        key(kVK_ANSI_2, "2")
        try await wait("自定义功能未显示结果") { InteractionModel.calls.count == beforeCustom + 1 && detail.contains("回复") }
        try expect(InteractionModel.calls.last!.user == "用一句话总结 <文本>" + customText + "</文本>" && editor.string == customText,
                   "自定义功能的请求不对，或显示模式改写了原文")
        cancel()
        actionSettings.update(0) { $0.output = .replace }
        try actionStore.save(actionSettings)
        openMenu()
        key(kVK_ANSI_2, "2")
        try await wait("替换模式未写回结果") { editor.string.hasPrefix("回复") }
        try actionStore.save(AIActionSettings())
        setText("LGTM", NSRange(location: 0, length: 4))
        key(kVK_ANSI_E, "e", .option)
        try expect(editor.composition.inputMode == .english, "试打编辑器未切入英文模式")
        // A real foreground app switch clears a temporary mode override, even for a hidden trial editor.
        try lexicon.setDefaultInputMode(.english)
        openMenu()
        key(kVK_ANSI_3, "3")
        try await wait("英文模式未显示只读解释") { detail.contains("评审通过") && menuButton("复制解释") != nil }
        menuButton("复制解释")?.performClick(nil)
        try expect(clipboard.string(forType: .string) == "表示评审通过。", "复制解释未写入完整结果")
        try expect(editor.string == "LGTM" && panel == nil, "关闭解释改写了原文")
        let review = "评审意见：LGTM。"
        let selectedTerm = (review as NSString).range(of: "LGTM")
        setText(review, selectedTerm)
        openMenu()
        key(kVK_ANSI_3, "3")
        try await wait("回车复制用例未打开解释卡") { detail == "表示评审通过。" }
        clipboard.clearContents()
        confirm()
        try expect(clipboard.string(forType: .string) == "表示评审通过。" && panel == nil,
                   "解释卡未消费回车并复制完整解释")
        try expect(editor.string == review && editor.selectedRange() == selectedTerm,
                   "回车复制解释改写了正文或丢失了选区")
        setText("ship", NSRange(location: 0, length: 4))
        openMenu()
        key(kVK_ANSI_4, "4")
        try await wait("翻译未显示方向及预览") { detail.contains("英语 → 简体中文") && detail.contains("可发布") }
        try expect(editor.string == "ship", "翻译预览提前写回")
        menuButton("调换方向")?.performClick(nil)
        try await wait("翻译未切换方向") { detail.contains("简体中文 → 英语") && detail.contains("ready") }
        confirm()
        try await wait("确认翻译未替换选区") { editor.string == "ready" && panel == nil }

        let explainDoc = "保留前段。\n评审结束。LGTM\n保留后段。"
        setText(explainDoc, NSRange(location: (explainDoc as NSString).range(of: "LGTM").location + 1, length: 0))
        openMenu()
        key(kVK_ANSI_3, "")
        try await wait("无选区时按 3 未解释光标所在句子") { detail.contains("评审通过") }
        cancel()
        try expect(editor.string == explainDoc && panel == nil, "关闭无选区解释后改写了原文")

        let translateDoc = "保留前段。\n同段前句。ship\n保留后段。"
        setText(translateDoc, NSRange(location: (translateDoc as NSString).range(of: "ship").location + 1, length: 0))
        openMenu()
        key(kVK_ANSI_4, "")
        try await wait("无选区时按 4 未显示译文") { detail.contains("可发布") }
        try expect(editor.string == translateDoc, "无选区翻译预览提前写回")
        confirm()
        try await wait("无选区翻译未仅替换光标所在句子") { editor.string == "保留前段。\n同段前句。可发布\n保留后段。" && panel == nil }
        setText(translateDoc, (translateDoc as NSString).range(of: "ship"))
        openMenu()
        key(kVK_ANSI_4, "4")
        try await wait("截断用例未显示翻译预览") { detail.contains("可发布") }
        try await checkTruncatedWrite("可发布", expectedDocument: "保留前段。\n同段前句。可\n保留后段。", trigger: confirm)

        window.makeFirstResponder(editor)
        let savedPrefix = "🙂草稿 A"
        let savedSuffix = " 继续"
        setText(savedPrefix + savedSuffix, NSRange(location: savedPrefix.utf16.count, length: 0))
        pinyin("wolaicettt")
        for _ in 0..<3 { key(kVK_Delete, "\u{7f}") }
        pinyin("shiyixyy")
        for _ in 0..<2 { key(kVK_Delete, "\u{7f}") }
        pinyin("ia")
        try expect(editor.string == savedPrefix + "wolaiceshiyixia" + savedSuffix, "回删后试打原文不符「\(editor.string)」")
        let beforeEditedRun = InteractionModel.calls.count
        convertGesture()
        try await wait("回删后直接转换未发送请求") { InteractionModel.calls.count > beforeEditedRun }
        let editedRequest = try JSONSerialization.jsonObject(with: Data(InteractionModel.calls[beforeEditedRun].user.utf8)) as? [String: Any]
        try expect(editedRequest?["text"] as? String == "wolaiceshiyixia",
                   "回删后直接转换取文错误：\(editedRequest?["text"] as? String ?? "空")")
        try await wait("回删后转换未完整替换拼音，或改变了相邻原文") { editor.string == savedPrefix + "我来测试一下" + savedSuffix }

        setText(savedPrefix + "B" + savedSuffix, NSRange(location: savedPrefix.utf16.count + 1, length: 0))
        pinyin("ab")
        for _ in 0..<3 { key(kVK_Delete, "\u{7f}") }
        pinyin("gongshi")
        convertGesture()
        try await wait("回删越过本次输入起点后，转换范围包含了之前的文字") { editor.string == savedPrefix + "公式" + savedSuffix }

        setText(savedPrefix + savedSuffix, NSRange(location: savedPrefix.utf16.count, length: 0))
        pinyin("gongshixx")
        key(kVK_Delete, "\u{7f}")
        editor.setSelectedRange((editor.string as NSString).range(of: "gongshi"))
        convertGesture()
        try await wait("移动选区后仍转换了上次输入的范围") { editor.string == savedPrefix + "公式x" + savedSuffix }

        let prefix = "我们下周讨论"
        setText(prefix, NSRange(location: prefix.utf16.count, length: 0))
        pinyin("gongshi")
        InteractionModel.holdNextReply()
        convertGesture()
        try await wait("未针对刚输入的拼写请求") { InteractionModel.isReplyHeld }
        try expect(panel == nil, "快速结果返回前不应立即闪出等待面板")
        try await wait("慢请求没有显示可取消的进度") { detail.contains("Esc") }
        convertGesture()
        InteractionModel.releaseReply()
        try await wait("直接转换覆盖了已有前文或漏掉最后的拼音字母") { editor.string == prefix + "公式" }
        InteractionModel.timeOutOnce()
        convertGesture()
        try await wait("超时未保留当前候选并给出重试提示") { detail.contains("请求超时") && editor.string == prefix + "公式" }
        convertGesture()
        try await wait("换词重试未从首个新候选继续") { editor.string == prefix + "工时" }
        let batchRequests = InteractionModel.calls.count
        convertGesture()
        try expect(editor.string == prefix + "公示", "未在本机使用第二个备选")
        convertGesture()
        try expect(editor.string == prefix + "共识" && InteractionModel.calls.count == batchRequests, "一批没看完就请求了下一批")
        convertGesture()
        try await wait("没有新词时未保留最后一个结果") { detail.contains("没有更多") && editor.string == prefix + "共识" }
        let exhaustedCount = InteractionModel.calls.count
        convertGesture()
        try expect(InteractionModel.calls.count == exhaustedCount, "已知耗尽后再次发起请求")
        openMenu()
        try expect(menuButton("0 恢复原文（⌥Esc）") != nil && menuButton("1 转换") != nil, "恢复原文应固定为 0、转换固定为 1")
        key(kVK_ANSI_0, "0")
        try expect(editor.string == prefix + "gongshi" && InteractionModel.calls.count == exhaustedCount, "多轮换词后本地恢复原文失败")

        for _ in 0..<3 {
            setText("devflow", NSRange(location: 7, length: 0))
            convertGesture()
            try await wait("测试服务未提交学习用的词形") { editor.string == "Dev Flow" }
            editor.setSelectedRange(NSRange(location: 0, length: 8))
            pinyin("DevFlow")
            try await Task.sleep(for: .milliseconds(1150))
        }
        setText("devflow", NSRange(location: 7, length: 0))
        convertGesture()
        try await wait("三次独立局部纠正后仍未采用个人词形") { editor.string == "DevFlow" }
        key(kVK_Escape, "\u{1b}", .option)
        try expect(editor.string == "devflow", "一步恢复应保留最初大小写，实际为「\(editor.string)」")
        let protected = "打开 https://example.test/a?token=fake-test-value"
        setText(protected, NSRange(location: 0, length: protected.utf16.count))
        var writes = 0
        let changes = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                             object: editor.textStorage, queue: .main) { _ in
            MainActor.assumeIsolated {
                if editor.textStorage?.editedMask.contains(.editedCharacters) == true { writes += 1 }
            }
        }
        convertGesture()
        try await wait("无效的受保护回复没有显示失败提示") { detail.contains("模型回复") || detail.contains("校验失败") }
        NotificationCenter.default.removeObserver(changes)
        try expect(editor.string == protected && writes == 0, "受保护内容校验失败时不应写回输入框")
        cancel()

        func pendingConversion(_ prefix: String) async throws {
            let original = prefix + "。gongshi"
            setText(original, NSRange(location: original.utf16.count, length: 0))
            InteractionModel.holdNextReply()
            openMenu()
            key(kVK_ANSI_1, "1")
            try await wait("延迟转换未到达模拟服务") { InteractionModel.isReplyHeld }
        }
        try await pendingConversion("继续输入")
        key(kVK_ANSI_X, "x")
        InteractionModel.releaseReply()
        try await Task.sleep(for: .milliseconds(300))
        try expect(editor.string == "继续输入。gongshix" && panel == nil, "继续输入后，旧转换覆盖了新文字")

        try await pendingConversion("移动光标")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        InteractionModel.releaseReply()
        try await wait("移动光标后菜单未关闭") { panel == nil }
        try expect(editor.string == "移动光标。gongshi" && editor.selectedRange().location == 0, "迟到的转换改动了光标或原文")

        try await pendingConversion("切换文档")
        // A host can reuse an editor for another field with identical text and caret.
        let firstStorage = editor.textStorage!
        let originalText = firstStorage.string
        let secondStorage = NSTextStorage(string: originalText)
        let sameSelection = editor.selectedRange()
        editor.layoutManager!.replaceTextStorage(secondStorage)
        editor.setSelectedRange(sameSelection)
        InteractionModel.releaseReply()
        try await wait("相同内容切换文档后菜单未关闭") { panel == nil }
        try expect(firstStorage.string == originalText && secondStorage.string == originalText, "旧请求改写了同内容的另一份文档")
        let voice = SpokenFixture()
        var copied: [String] = []
        DictationHistory.shared.copy = { copied.append($0) }
        editor.composition = PinyinComposition(engine: engine, settings: shortcuts, aiSettings: policy, service: service,
                                               voice: voice, actionPasteboard: clipboard)
        let spokenPrefix = "前文🧪"
        func speak(_ text: String) async throws {
            setText(spokenPrefix + "旧后文", NSRange(location: spokenPrefix.utf16.count, length: 1))
            voice.text = text
            let chord = ShortcutKey.globeKey.chord
            try expect(editor.composition.gestureKey(chord, pressed: true, target: .trial(editor)), "地球键未开始计时")
            try await Task.sleep(for: .milliseconds(470))
            try expect(editor.composition.gestureKey(chord, pressed: false, target: .trial(editor)), "松手未结束听写")
            try expect(editor.string == spokenPrefix + text + "后文", "识别原文没有立即替换原选区")
        }
        let spoken = "嗯我们明天明天下午三点见"
        let beforeDictation = try inputCount()
        InteractionModel.holdNextReply()
        try await speak(spoken)
        try await wait("未自动润色听写") { InteractionModel.isReplyHeld }
        let dictationCall = try polishFields(InteractionModel.calls.last!)
        try expect(dictationCall["text"] == spoken && dictationCall["before"]?.hasSuffix(spokenPrefix) == true && dictationCall["after"]?.hasPrefix("后文") == true,
                   "听写润色未携带前后文")
        InteractionModel.releaseReply()
        try await wait("润色未就地替换听写") { editor.string == spokenPrefix + "我们明天下午三点见。后文" }
        try expect(DictationHistory.shared.items.first == "我们明天下午三点见。" && !DictationHistory.shared.items.contains(spoken),
                   "最近听写应记录润色后的文字")
        let afterDictation = try inputCount()
        try expect(afterDictation == beforeDictation + spoken.count, "润色又统计了一次输入")
        InteractionModel.holdNextReply()
        try await speak("明早见")
        try await wait("未收到延迟润色请求") { InteractionModel.isReplyHeld }
        editor.insertText("！", replacementRange: editor.selectedRange())
        InteractionModel.releaseReply()
        try await Task.sleep(for: .milliseconds(300))
        try expect(editor.string == spokenPrefix + "明早见！后文", "迟到的润色覆盖了用户编辑")
        InteractionModel.timeOutOnce()
        try await speak("暂时离线")
        try await wait("模拟超时未返回") { detail.contains("超时") }
        try expect(editor.string == spokenPrefix + "暂时离线后文", "润色错误破坏了已上屏的转写")
        try expect(DictationHistory.shared.items.first == "暂时离线", "润色失败时最近听写保留识别原文")

        let orphan = "啊改天再聊吧"
        setText(spokenPrefix + "旧后文", NSRange(location: spokenPrefix.utf16.count, length: 1))
        voice.text = orphan
        InteractionModel.holdNextReply()
        let globe = ShortcutKey.globeKey.chord
        try expect(editor.composition.gestureKey(globe, pressed: true, target: .trial(editor)), "地球键未开始计时")
        try await Task.sleep(for: .milliseconds(470))
        editor.composition.end(client: .trial(editor), commit: false)
        _ = editor.composition.gestureKey(globe, pressed: false, target: .trial(editor))
        try await wait("切走后未润色听写") { InteractionModel.isReplyHeld }
        let orphanCall = InteractionModel.calls.last!
        try expect(orphanCall.user == orphan || InteractionModel.polishText(orphanCall.user) == orphan, "切走后的听写润色原文不对")
        try expect((try? polishFields(orphanCall))?["before"] ?? "" == "", "切走后的听写润色不应携带旧输入框的前后文")
        try expect(copied.isEmpty, "润色完成前不应复制原文")
        InteractionModel.releaseReply()
        try await wait("切走后未复制润色后的听写") { copied.last == "改天再聊吧。" }
        try expect(DictationHistory.shared.items.first == "改天再聊吧。" && !DictationHistory.shared.items.contains(orphan),
                   "切走后的听写应以润色后的文字记入最近听写")
        try expect(editor.string == spokenPrefix + "旧后文", "切走后的听写不得上屏")
        print("听写原文立即上屏，自动润色仅替换本次转写，继续编辑与超时均保留原文。")
        print("最近听写与切走后复制的内容均为润色后的文字，润色失败保留原文。")
        print("中英文动作菜单、原地转换与换词、只读解释、双向翻译预览及确认通过")
        print("AI 编辑器验收通过：上下文消歧、本地候选外的整句纠错、完整上屏、分段前缀、拒绝扩写、缓存复用、门槛与去抖、过期请求及选区和段落润色")

    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); exit(0) }
            catch {
                fputs("AI 编辑器验收失败：\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }
}
