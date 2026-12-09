import AppKit
import Carbon
import InputMethodKit

// Keep the mock IMK client independent of the real foreground application's AX field.
func AXIsProcessTrusted() -> Bool { false }

private final class DictationMockClient: NSObject, IMKTextInput {
    var text = ""
    var selection = NSRange(location: 0, length: 0)
    var marked = NSRange(location: NSNotFound, length: 0)
    var lastReplacementRange: NSRange?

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
    func selectedRange() -> NSRange { selection }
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

        press(kVK_ANSI_D, "d", .option)
        precondition(mic.starts == 0, "旧 ⌥D 不应启动听写")
        editor.string = "🧪前旧后"
        editor.setSelectedRange(NSRange(location: 3, length: 1))
        hold()
        mic.send?(.partial("明天"))
        precondition(editor.string == "🧪前旧后")
        release()
        precondition(mic.stops == 1 && editor.string == "🧪前旧后")
        let finish = mic.send
        finish?(.final("明天开会"))
        finish?(.final("重复"))
        precondition(editor.string == "🧪前明天开会后", "松手后最终识别应直接替换原选区且只写一次")
        precondition(DictationHistory.shared.items.first == "明天开会" && copied.isEmpty, "上屏的听写记入最近听写，但不占用剪贴板")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(!NSApp.windows.contains(where: { $0 is CandidateWindow && $0.isVisible }),
                     "未配置 AI 时听写上屏不应弹出润色错误提示")
        let recorded = try UsageStatistics(databaseURL: db).days().reduce(0) { $0 + $1.characters }
        precondition(recorded == 4, "听写只计一次最终上屏的字数")

        hold()
        mic.send?(.final("提前"))
        precondition(editor.string == "🧪前明天开会后", "按住期间的最终结果应等松手")
        release()
        let committed = "🧪前明天开会提前后"
        precondition(editor.string == committed)

        hold()
        let cancelled = mic.send
        press(kVK_Escape, "\u{1b}")
        _ = editor.composition.gestureKey(globe, pressed: false, target: target)
        cancelled?(.final("取消"))
        precondition(editor.string == committed && mic.cancels > 0)
        precondition(copied.isEmpty && !DictationHistory.shared.items.contains("取消"), "按 Esc 是明确放弃，不应保留")

        hold(); release()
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
        mic.send?(.partial("说到一半 啊"))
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
        mic.send?(.partial("自定义"))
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
        releaseCustom(in: hostTarget)
        mic.send?(.final("语音上屏"))
        precondition(hostClient.lastReplacementRange == NSRange(location: NSNotFound, length: NSNotFound),
                     "听写上屏应使用 NSNotFound 替换当前选区，兼容不支持显式 replacementRange 的宿主")
        precondition(hostClient.text == "前语音上屏后", "系统宿主应正常替换选区并上屏")
        print("听写交互通过：长按、双槽位绑定、松手直接上屏、提早或迟到的识别、统计、取消、换焦点、AX超时容错、IMK替换范围兼容、继续输入及原有手势。")
    }
}
