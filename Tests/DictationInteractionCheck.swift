import AppKit
import Carbon
import InputMethodKit
import QuartzCore

// Keep the mock IMK client independent of the real foreground application's AX field.
func AXIsProcessTrusted() -> Bool { false }

private final class DictationMockClient: NSObject, IMKTextInput {
    var text = ""
    var selection = NSRange(location: 0, length: 0)
    var marked = NSRange(location: NSNotFound, length: 0)
    var lastReplacementRange: NSRange?
    var selectionReads = 0

    func insertText(_ string: Any!, replacementRange: NSRange) {
        lastReplacementRange = replacementRange
        // Simulate IMK hosts (e.g. Chromium/Electron/Terminal) that ignore explicit replacement ranges.
        guard replacementRange.location == NSNotFound else { return }
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let ns = text as NSString
        let clamped = NSRange(location: min(max(0, selection.location), ns.length),
                              length: min(max(0, selection.length), max(0, ns.length - min(max(0, selection.location), ns.length))))
        text = ns.replacingCharacters(in: clamped, with: value)
        marked = NSRange(location: NSNotFound, length: 0)
        selection = NSRange(location: clamped.location + value.utf16.count, length: 0)
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {}
    func selectedRange() -> NSRange { selectionReads += 1; return selection }
    func markedRange() -> NSRange { marked }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        let ns = text as NSString
        guard range.location >= 0, range.location <= ns.length else { return nil }
        let len = min(max(0, range.length), ns.length - range.location)
        return NSAttributedString(string: ns.substring(with: NSRange(location: range.location, length: len)))
    }
    func length() -> Int { (text as NSString).length }
    func characterIndex(for point: NSPoint, tracking mappingMode: Int, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! {
        lineHeightRectangle?.pointee = NSRect(x: 100, y: 100, width: 1, height: 18)
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]! { [] }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
    func selectMode(_ modeIdentifier: String!) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String! { NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "" }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
    func uniqueClientIdentifierString() -> String! { "mock.dictation" }
    func string(from range: NSRange, actualRange: NSRangePointer!) -> String! {
        let ns = text as NSString
        guard range.location >= 0, range.location <= ns.length else { return nil }
        let clamped = NSRange(location: range.location, length: min(max(0, range.length), ns.length - range.location))
        actualRange?.pointee = clamped
        return ns.substring(with: clamped)
    }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect { .zero }
}

private final class TestMicrophone: Dictating {
    var send: ((DictationEvent) -> Void)?
    var starts = 0
    var stops = 0
    var cancels = 0
    func start(_ receive: @escaping (DictationEvent) -> Void) {
        starts += 1
        send = receive
        receive(.recording)
    }
    func stop() { stops += 1 }
    func cancel() { cancels += 1 }
}

@main
@MainActor
enum DictationInteractionCheck {
    static func main() throws {
        _ = NSApplication.shared
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let db = temp.appendingPathComponent("settings.sqlite3")
        let ai = AISettings(databaseURL: db)
        let settings = ShortcutSettings(databaseURL: db)
        let mic = TestMicrophone()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 360, height: 140),
                              styleMask: .titled, backing: .buffered, defer: false)
        let editor = TrialTextView(frame: window.contentView!.bounds)
        window.contentView?.addSubview(editor)
        editor.composition = PinyinComposition(engine: .init(resources: resources, userDirectory: temp),
                                               settings: settings, aiSettings: ai,
                                               service: .init(settings: ai), voice: mic)
        func press(_ code: Int, _ value: String, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: value,
                                         charactersIgnoringModifiers: value, isARepeat: false, keyCode: UInt16(code))!
            editor.keyDown(with: event)
        }

        let target = CompositionTarget.trial(editor)
        let globe = ShortcutKey.globeKey.chord
        var copied: [String] = []
        var clipboardRevision = 0
        DictationHistory.shared.changeCount = { clipboardRevision }
        DictationHistory.shared.copy = { copied.append($0) }
        func hold() {
            let starts = mic.starts
            precondition(editor.composition.gestureKey(globe, pressed: true, target: target))
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.46))
            precondition(mic.starts == starts + 1)
        }
        func release() {
            precondition(editor.composition.gestureKey(globe, pressed: false, target: target))
        }
        @discardableResult
        func checkPanel(_ text: String, listening: Bool, provisional: String = "") -> [CALayer] {
            guard let panel = NSApp.windows.first(where: { $0 is CandidateWindow && $0.isVisible }),
                  let stack = panel.contentView?.subviews.first as? NSStackView,
                  let glass = panel.contentView?.layer?.sublayers?.first(where: { $0.name == "candidate-glass" }),
                  let header = stack.arrangedSubviews.first,
                  let scroll = stack.arrangedSubviews.last as? NSScrollView,
                  let body = scroll.documentView as? NSTextView else { preconditionFailure("缺少听写面板") }
            precondition(!glass.isHidden && !panel.isKeyWindow, "听写应显示立体玻璃面板并保留原输入焦点")
            func labels(_ view: NSView) -> [String] {
                guard !view.isHidden else { return [] }
                if let label = view as? NSTextField { return [label.stringValue] }
                return view.subviews.flatMap { labels($0) }
            }
            func levels(_ layer: CALayer) -> [CALayer] {
                if layer.name == "dictation-level" { return [layer] }
                return (layer.sublayers ?? []).flatMap { levels($0) }
            }
            let titles = labels(header)
            precondition(titles.contains(listening ? "正在听写" : "语音听写"), "听写状态不应由转写正文决定")
            precondition(titles.contains("松开上屏") == listening && body.string == text, "松开提示仅在录音时显示在标题栏")
            header.layoutSubtreeIfNeeded()
            let bars = levels(header.layer!)
            precondition(bars.count == 59, "一秒的 30 个采样和中间插值共同构成声波")
            precondition(bars.last!.position.x - bars.first!.position.x > 140, "声波应展开在标题与松开提示之间")
            let animate = !listening && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            precondition(bars.allSatisfy { ($0.animation(forKey: "dictation-progress") != nil) == animate },
                         "仅在整理文字且未开启减少动态效果时循环显示加载动画")
            precondition(text.hasSuffix(provisional))
            let start = text.utf16.count - provisional.utf16.count
            for i in 0..<text.utf16.count {
                let color = body.textStorage!.attribute(.foregroundColor, at: i, effectiveRange: nil) as! NSColor
                precondition((color.alphaComponent < 0.8) == (i >= start), "仅临时识别的文字应使用较浅颜色")
            }
            return bars
        }

        press(kVK_ANSI_D, "d", .option)
        precondition(mic.starts == 0, "旧 ⌥D 不应启动听写")
        editor.string = "🧪前旧后"
        editor.setSelectedRange(NSRange(location: 3, length: 1))
        hold()
        let bars = checkPanel("请开始说话…", listening: true)
        func quiet() -> Bool { bars.allSatisfy { $0.bounds.height == $0.bounds.width } }
        precondition(quiet(), "安静时仅显示圆点")
        for level: Float in [0.15, 0.45, 1, 0.25, 0.85, 0.66, 0.3] { mic.send?(.level(level)) }
        for _ in 0..<10 { mic.send?(.level(0)) }
        let heights = bars.map { $0.bounds.height }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let peak = heights.firstIndex(of: heights.max()!)!
            precondition(peak == bars.count - 1 - 2 * 14 && heights[peak] > heights[peak + 2],
                         "连续音量应从右向左移动，最高采样后已有 14 次更新")
            precondition(abs(heights[peak + 1] - (heights[peak] + heights[peak + 2]) / 2) < 0.01,
                         "相邻采样之间应平滑过渡")
        } else {
            precondition(quiet(), "减少动态效果时不应播放声波")
        }
        mic.send?(.transcript(confirmed: "", partial: "正在整理会议记录"))
        checkPanel("正在整理会议记录", listening: true, provisional: "正在整理会议记录")
        precondition(bars.map { $0.bounds.height } == heights, "识别文字更新不应重新启动音量显示")
        for _ in 0..<30 { mic.send?(.level(0)) }
        precondition(quiet(), "停止说话应恢复圆点")
        mic.send?(.transcript(confirmed: "明天 🧪", partial: "开会"))
        checkPanel("明天🧪开会", listening: true, provisional: "开会")
        mic.send?(.transcript(confirmed: "明天 🧪开会", partial: ""))
        checkPanel("明天🧪开会", listening: true)
        mic.send?(.transcript(confirmed: "", partial: "明天"))
        mic.send?(.level(1))
        precondition(editor.string == "🧪前旧后")
        release()
        mic.send?(.level(1))
        checkPanel("正在整理听写文字…", listening: false)
        precondition(quiet(), "松手后旧音量事件不应重新打开波形")
        precondition(mic.stops == 1 && editor.string == "🧪前旧后")
        let finish = mic.send
        finish?(.final("明天开会"))
        finish?(.final("重复"))
        precondition(editor.string == "🧪前明天开会后", "松手后最终识别应直接替换原选区且只写一次")
        precondition(DictationHistory.shared.items.first == "明天开会" && copied.isEmpty, "上屏的听写记入最近听写，但不占用剪贴板")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(!NSApp.windows.contains(where: { $0 is CandidateWindow && $0.isVisible }),
                     "未配置 AI 时听写上屏不应弹出润色错误提示")
        precondition(bars.allSatisfy { $0.animation(forKey: "dictation-progress") == nil },
                     "面板关闭后应停止所有进度动效")
        let recorded = try UsageStatistics(databaseURL: db).days().reduce(0) { $0 + $1.characters }
        precondition(recorded == 4, "听写只计一次最终上屏的字数")

        hold()
        finish?(.level(1))
        precondition(quiet(), "上一轮的音量不得进入下一轮")
        mic.send?(.transcript(confirmed: "", partial: "提前"))
        mic.send?(.level(1))
        mic.send?(.final("提前"))
        checkPanel("提前", listening: true)
        precondition(quiet(), "提前收到最终文字应结束音量显示")
        precondition(editor.string == "🧪前明天开会后", "按住期间的最终结果应等松手")
        release()
        let committed = "🧪前明天开会提前后"
        precondition(editor.string == committed)

        hold()
        let cancelled = mic.send
        mic.send?(.level(1))
        press(kVK_Escape, "\u{1b}")
        precondition(quiet(), "取消听写应立即清空音量历史")
        _ = editor.composition.gestureKey(globe, pressed: false, target: target)
        cancelled?(.final("取消"))
        precondition(editor.string == committed && mic.cancels > 0)
        precondition(copied.isEmpty && !DictationHistory.shared.items.contains("取消"), "按 Esc 是明确放弃，不应保留")

        hold()
        mic.send?(.recordingEnded)
        checkPanel("录音已结束，松开上屏", listening: false)
        release()
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        mic.send?(.final("过期"))
        precondition(editor.string == committed, "选区改变后不得上屏")
        precondition(copied.last == "过期" && DictationHistory.shared.items.first == "过期", "选区改变后听写内容应复制到剪贴板并记入最近听写")

        hold(); release()
        let previous = mic.send
        press(kVK_ANSI_N, "n")
        previous?(.final("迟到"))
        precondition(editor.string == "n" + committed, "用户继续输入后不得覆盖新文字")
        precondition(copied.last == "迟到", "继续输入后迟到的听写结果应复制到剪贴板")
        press(kVK_Escape, "\u{1b}")

        hold(); release()
        editor.composition.end(client: target, commit: false)
        mic.send?(.final("已切走"))
        precondition(editor.string == committed && copied.last == "已切走", "松手后失去焦点，迟到的结果应复制到剪贴板")
        let stopsBeforeSwitch = mic.stops
        hold()
        mic.send?(.transcript(confirmed: "", partial: "说到一半 啊"))
        editor.composition.end(client: target, commit: false)
        precondition(mic.stops == stopsBeforeSwitch + 1, "录音中失去焦点应停止录音而不是丢弃")
        mic.send?(.final("说到一半 啊 已切走"))
        precondition(editor.string == committed, "失去输入焦点后不得上屏")
        precondition(copied.last == "说到一半已切走", "录音中失去焦点后，整理过的听写内容应复制到剪贴板")
        precondition(DictationHistory.shared.items.count <= DictationHistory.capacity)

        do {
            try settings.setGesture(GestureBinding(key: ShortcutKey(kVK_F15, "F15"), gesture: .single), for: .dictate, slot: 1)
            preconditionFailure("听写不应允许单按")
        } catch is ShortcutSettingsError {}
        let custom = GestureBinding(key: ShortcutKey(kVK_F15, "F15"), gesture: .hold)
        try settings.setGesture(custom, for: .dictate, slot: 1)
        func holdCustom(in target: CompositionTarget) {
            precondition(editor.composition.gestureKey(custom.key.chord, pressed: true, target: target))
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.45))
        }
        func releaseCustom(in target: CompositionTarget) {
            precondition(editor.composition.gestureKey(custom.key.chord, pressed: false, target: target))
        }
        let stops = mic.stops
        holdCustom(in: target)
        mic.send?(.transcript(confirmed: "", partial: "自定义"))
        releaseCustom(in: target)
        precondition(mic.stops == stops + 1)
        mic.send?(.final("自定义"))
        precondition(editor.string == "自定义" + committed, "第二条听写长按快捷键应正常触发并松手直接上屏")

        let firstField = AXUIElementCreateApplication(1001)
        let otherField = AXUIElementCreateApplication(1002)
        precondition(CompositionTarget.FocusedElementLookup.element(firstField).matches(firstField))
        precondition(!CompositionTarget.FocusedElementLookup.element(otherField).matches(firstField), "切换到同应用其它输入框时应判定失焦")
        precondition(CompositionTarget.FocusedElementLookup.unavailable(.cannotComplete).matches(firstField), "AX 瞬时超时不应误判失焦并取消听写")
        precondition(!CompositionTarget.FocusedElementLookup.unavailable(.noValue).matches(firstField), "AX 明确无焦点元素时应判定失焦")
        precondition(!CompositionTarget.FocusedElementLookup.untrusted.matches(firstField))

        let hostClient = DictationMockClient()
        hostClient.text = "前旧后"
        hostClient.selection = NSRange(location: 1, length: 1)
        let hostTarget = CompositionTarget.system(hostClient)
        holdCustom(in: hostTarget)
        let reads = hostClient.selectionReads
        for _ in 0..<30 { mic.send?(.level(0.8)) }
        precondition(hostClient.selectionReads == reads, "音量刷新不得反复读取宿主选区")
        releaseCustom(in: hostTarget)
        mic.send?(.final("语音上屏"))
        precondition(hostClient.lastReplacementRange == NSRange(location: NSNotFound, length: NSNotFound),
                     "听写上屏应使用 NSNotFound 替换当前选区，兼容不支持显式 replacementRange 的宿主")
        precondition(hostClient.text == "前语音上屏后", "系统宿主应正常替换选区并上屏")
        let history = DictationHistory.shared.items, clipboard = copied
        let count = try UsageStatistics(databaseURL: db).days().reduce(0) { $0 + $1.characters }
        hold()
        let stale = mic.send
        TemporaryPrivacyMode.enabled = true
        stale?(.final("切换前的录音"))
        precondition(editor.string == "自定义" + committed)
        hold(); release()
        mic.send?(.final("私密听写"))
        precondition(editor.string.contains("私密听写"))
        hold()
        mic.send?(.transcript(confirmed: "私密", partial: "片段"))
        editor.composition.end(client: target, commit: false)
        TemporaryPrivacyMode.enabled = false
        mic.send?(.final("切换后的迟到结果"))
        let after = try UsageStatistics(databaseURL: db).days().reduce(0) { $0 + $1.characters }
        precondition(after == count && history == DictationHistory.shared.items && copied == clipboard,
                     "临时隐私听写不能记入历史、统计或失焦时转存到剪贴板")
        hold(); release()
        editor.composition.end(client: target, commit: false)
        clipboardRevision += 1
        mic.send?(.final("失焦后又复制"))
        precondition(copied == clipboard && DictationHistory.shared.items.first == "失焦后又复制")
        let oldID = UUID(), newID = UUID()
        DictationHistory.shared.begin(oldID)
        DictationHistory.shared.begin(newID)
        precondition(DictationHistory.shared.handOver("最新", original: "最新原文", id: newID, unchangedSince: clipboardRevision))
        precondition(!DictationHistory.shared.handOver("过期", original: "过期原文", id: oldID, unchangedSince: clipboardRevision))
        precondition(copied.last == "最新" && DictationHistory.shared.items.first == "最新")
        print("听写交互通过：长按、双槽位绑定、松手直接上屏、提早或迟到的识别、统计、取消、换焦点、AX超时容错、IMK替换范围兼容、继续输入及原有手势。")
    }
}
