import AppKit
import Carbon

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

        hold(); release()
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        mic.send?(.final("过期"))
        precondition(editor.string == committed, "选区改变后不得上屏")

        hold(); release()
        let previous = mic.send
        press(kVK_ANSI_N, "n")
        previous?(.final("迟到"))
        precondition(editor.string == "n" + committed, "用户继续输入后不得覆盖新文字")
        press(kVK_Escape, "\u{1b}")

        hold(); release()
        editor.composition.end(client: target, commit: false)
        mic.send?(.final("已切走"))
        precondition(editor.string == committed, "失去输入焦点后不得上屏")

        let custom = GestureBinding(key: ShortcutKey(kVK_F15, "F15"), gesture: .single)
        try settings.setGesture(custom, for: .dictate)
        func tap() {
            precondition(editor.composition.gestureKey(custom.key.chord, pressed: true, target: target))
            precondition(editor.composition.gestureKey(custom.key.chord, pressed: false, target: target))
        }
        let stops = mic.stops
        tap()
        mic.send?(.partial("自定义"))
        tap()
        precondition(mic.stops == stops + 1)
        mic.send?(.final("自定义"))
        precondition(editor.string == "自定义" + committed, "已有单按手势应再次触发停止并直接上屏")
        print("听写交互通过：长按、松手直接上屏、提早或迟到的识别、统计、取消、换焦点、继续输入及原有手势。")
    }
}
