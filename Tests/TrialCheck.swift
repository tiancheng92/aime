import AppKit
import Carbon
import InputMethodKit

private extension OfflineInput {
    // Hold the serial decoder so that an early result cannot accidentally be
    // supplied by a fast model on the test machine.
    func holdForPredictionCheck(_ ready: CheckedContinuation<Void, Never>, release: DispatchSemaphore) {
        ready.resume()
        precondition(release.wait(timeout: .now() + 10) == .success)
    }
}

// Keep the mock IMK client independent of the real foreground application's AX field.
func AXIsProcessTrusted() -> Bool { false }

private final class MockSystemClient: NSObject, IMKTextInput {
    var bundleID: String? = ""
    var text = ""
    var selection = NSRange(location: 0, length: 0)
    var marked = NSRange(location: NSNotFound, length: 0)
    var requiresExactReadsWithoutLength = false
    var reportsZeroLength = false
    var staleMarkedOrigin: Int?
    var hidesMarkedRange = false
    var selectionDelay: Duration = .zero
    private var previousSelection: (range: NSRange, until: ContinuousClock.Instant)?
    /// A client may report a document offset and caret rectangle but refuse all substring reads.
    var reportsOffsetsWithScreenCaret = false
    var screenCaret: NSRect?
    var inputFont: NSFont?
    var richText: NSAttributedString?
    var lastFontRange: NSRange?
    var characterBounds = [NSRange: NSRect]()
    var inputRightEdge = CGFloat.greatestFiniteMagnitude
    var lastAttributeIndex: Int?
    var rangeCaret = NSRect.zero
    var lastRectRange: NSRange?
    // A synchronous IMK query can let the host deliver another key before the query returns.
    var onNextSelectionRead: (() -> Void)?
    var onNextMarkedRead: (() -> Void)?
    var onNextLengthRead: (() -> Void)?
    var onNextTextRead: (() -> Void)?
    var onNextPlacementRead: (() -> Void)?
    var afterNextMark: (() -> Void)?
    var ignoresEmptyMark = false
    var afterNextInsertion: (() -> Void)?
    var insertions = 0
    var selectionReads = 0
    var markedReads = 0
    var lengthReads = 0
    var contextReads = [NSRange]()
    var clampAtCaret = false
    var rejectsEmptyReads = false
    var dropsClippedRange = false
    var dropsClippedText = false

    func reset(_ value: String = "", caret: Int? = nil) {
        previousSelection = nil
        text = value
        selection = NSRange(location: caret ?? value.utf16.count, length: 0)
        marked = NSRange(location: NSNotFound, length: 0)
    }

    private func replace(_ string: Any?, range: NSRange) -> NSRange {
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let ns = text as NSString
        let target: NSRange
        if range.location != NSNotFound {
            target = range
        } else if marked.location != NSNotFound {
            target = marked
        } else {
            target = selection
        }
        let start = min(max(0, target.location), ns.length)
        let clamped = NSRange(location: start, length: min(max(0, target.length), ns.length - start))
        text = ns.replacingCharacters(in: clamped, with: value)
        return NSRange(location: start, length: value.utf16.count)
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        insertions += 1
        previousSelection = selectionDelay > .zero ? (selection, ContinuousClock.now + selectionDelay) : nil
        let inserted = replace(string, range: replacementRange)
        marked = NSRange(location: NSNotFound, length: 0)
        selection = NSRange(location: NSMaxRange(inserted), length: 0)
        if let afterNextInsertion { self.afterNextInsertion = nil; afterNextInsertion() }
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        if ignoresEmptyMark, (string as? NSAttributedString)?.length == 0 { return }
        previousSelection = nil
        let inserted = replace(string, range: replacementRange)
        if inserted.length == 0 {
            marked = NSRange(location: NSNotFound, length: 0)
            selection = inserted
        } else {
            marked = inserted
            let caret = min(max(0, selectionRange.location), inserted.length)
            selection = NSRange(location: inserted.location + caret, length: selectionRange.length)
        }
        if let afterNextMark { self.afterNextMark = nil; afterNextMark() }
    }

    private var hidesOffsets: Bool { screenCaret != nil && !reportsOffsetsWithScreenCaret }
    func selectedRange() -> NSRange {
        selectionReads += 1
        if let onNextSelectionRead { self.onNextSelectionRead = nil; onNextSelectionRead() }
        if hidesOffsets { return NSRange(location: 0, length: 0) }
        if let previousSelection, ContinuousClock.now < previousSelection.until { return previousSelection.range }
        return selection
    }
    func markedRange() -> NSRange {
        markedReads += 1
        if let onNextMarkedRead { self.onNextMarkedRead = nil; onNextMarkedRead() }
        if hidesMarkedRange { return NSRange(location: NSNotFound, length: 0) }
        if hidesOffsets, marked.length > 0, marked.location != NSNotFound {
            return NSRange(location: 0, length: marked.length)
        }
        if let staleMarkedOrigin, marked.length > 0, marked.location != NSNotFound {
            return NSRange(location: staleMarkedOrigin, length: marked.length)
        }
        return marked
    }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        lastFontRange = range
        if let richText {
            let clipped = NSIntersectionRange(range, NSRange(location: 0, length: richText.length))
            return clipped.length > 0 ? richText.attributedSubstring(from: clipped) : nil
        }
        var actual = NSRange(location: NSNotFound, length: 0)
        guard let str = string(from: range, actualRange: &actual) else { return nil }
        return NSAttributedString(string: str)
    }
    func length() -> Int {
        lengthReads += 1
        if let onNextLengthRead { self.onNextLengthRead = nil; onNextLengthRead() }
        if requiresExactReadsWithoutLength || reportsZeroLength || hidesOffsets { return 0 }
        return (text as NSString).length
    }
    func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int {
        point.x <= inputRightEdge ? 0 : NSNotFound
    }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable : Any]! {
        if let onNextPlacementRead { self.onNextPlacementRead = nil; onNextPlacementRead() }
        lastAttributeIndex = index
        if let inputFont {
            lineRect?.pointee = rangeCaret
            return [NSAttributedString.Key.font.rawValue: inputFont]
        }
        if let screenCaret { lineRect?.pointee = screenCaret }
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]! { [] }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
    func selectMode(_ modeIdentifier: String!) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String! { bundleID }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { true }
    func uniqueClientIdentifierString() -> String! { "mock-system-client" }
    func string(from range: NSRange, actualRange: NSRangePointer!) -> String! {
        contextReads.append(range)
        if let onNextTextRead { self.onNextTextRead = nil; onNextTextRead() }
        if screenCaret != nil { return nil }
        if staleMarkedOrigin != nil, marked.location != NSNotFound { return nil }
        let visible = text as NSString
        guard range.location >= 0, range.location <= visible.length else { return nil }
        if rejectsEmptyReads && range.location == visible.length { return nil }
        if requiresExactReadsWithoutLength && range.length > visible.length - range.location {
            actualRange?.pointee = NSRange(location: 0, length: 0)
            return nil
        }
        let end = clampAtCaret && range.location < selection.location ? selection.location : visible.length
        let len = min(max(0, range.length), end - range.location)
        let actual = NSRange(location: range.location, length: len)
        if !dropsClippedRange || actual == range { actualRange?.pointee = actual }
        if dropsClippedText && actual != range { return nil }
        return visible.substring(with: actual)
    }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect {
        lastRectRange = aRange
        if let bounds = characterBounds[aRange] {
            actualRange?.pointee = aRange
            return bounds
        }
        return rangeCaret
    }
}

@main
@MainActor
enum TrialCheck {
    private static let letterKeys = [
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
        kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
        kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
        kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
        kVK_ANSI_Y, kVK_ANSI_Z
    ]

    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            throw NSError(domain: "AIME", code: 1, userInfo: [NSLocalizedDescriptionKey: "请指定 Rime 资源目录。"])
        }
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        _ = NSApplication.shared
        testCandidateDepth()
        testIMKContextReads()
        testInlineTab()
        testInlineRichText()
        testIMKKeyReads()
        try testTerminalEditLine()
        var imkResult: Result<Void, Error>?
        Task { @MainActor in
            do {
                try await testIMKSentenceWithoutLength()
                try await testInlineDraft(resources: resources, temp: temp)
                try await testIMKOfflineAssistance(resources: resources, temp: temp)
                imkResult = .success(())
            } catch { imkResult = .failure(error) }
        }
        while imkResult == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try imkResult!.get()

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let editor = TrialTextView(frame: window.contentView!.bounds)
        window.contentView?.addSubview(editor)
        let database = temp.appendingPathComponent("settings.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: temp.appendingPathComponent("rime"), databaseURL: database)
        testLocalSentenceSchedule(engine)
        #if AIME_CANDIDATE_AUDIT
        testEditHints(engine)
        #endif
        let lexicon = try PinyinLexicon(url: database)
        let settings = ShortcutSettings(databaseURL: database)
        try testEnglishAppendWithoutLength(database: temp.appendingPathComponent("english.sqlite3"))
        let ai = AISettings(databaseURL: database)
        try lexicon.setDefaultInputMode(.english)
        editor.composition = PinyinComposition(engine: engine, settings: settings, aiSettings: ai, service: AIService(settings: ai))
        func type(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: text,
                                         charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))!
            editor.keyDown(with: event)
        }

        func nihao() {
            for (code, key) in [(kVK_ANSI_N, "n"), (kVK_ANSI_I, "i"), (kVK_ANSI_H, "h"),
                                (kVK_ANSI_A, "a"), (kVK_ANSI_O, "o")] { type(code, key) }
        }
        func letters(_ text: String) {
            for c in text {
                let lower = String(c).lowercased().utf8.first!
                type(letterKeys[Int(lower - 97)], String(c), c.isUppercase ? .shift : [])
            }
        }
        nihao()
        precondition(editor.string == "nihao" && !editor.hasMarkedText(), "试打窗口应采用已保存的英文直输默认值")
        editor.string = "🧪!"
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        type(kVK_ANSI_9, "(", .shift)
        type(kVK_ANSI_Quote, "\"", .shift)
        letters("go")
        type(kVK_ANSI_Quote, "\"", .shift)
        type(kVK_ANSI_0, ")", .shift)
        precondition(editor.string == "🧪(\"go\")!" && editor.selectedRange().location == 8)
        editor.string = ""
        editor.setSelectedRange(.init(location: 0, length: 0))
        letters("don"); type(kVK_ANSI_Quote, "'"); letters("t")
        precondition(editor.string == "don't")
        editor.string = ""
        editor.setSelectedRange(.init(location: 0, length: 0))
        type(kVK_ANSI_Quote, "'"); letters("hello"); type(kVK_ANSI_Quote, "'")
        precondition(editor.string == "'hello'" && editor.selectedRange().location == 7, "英文单引号闭合失败：\(editor.string)")
        editor.string = "\"hello"
        editor.setSelectedRange(.init(location: 6, length: 0))
        type(kVK_ANSI_Quote, "\"", .shift)
        precondition(editor.string == "\"hello\"" && editor.selectedRange().location == 7, "未闭合英文双引号应单次闭合：\(editor.string)")
        editor.string = ""
        editor.setSelectedRange(.init(location: 0, length: 0))
        type(kVK_ANSI_9, "(", .shift)
        precondition(editor.string == "(" && editor.selectedRange().location == 1, "英文左括号不应自动补全：\(editor.string)")
        editor.string = "()"
        editor.setSelectedRange(.init(location: 1, length: 0))
        type(kVK_Delete, "\u{7f}")
        precondition(editor.string == ")" && editor.selectedRange().location == 0, "退格只应删除左括号：\(editor.string)")
        editor.string = ""
        func visibleText(in view: NSView) -> [(text: String, view: NSView)] {
            guard !view.isHidden else { return [] }
            let value = view.accessibilityValue()
            let text = (value as? String) ?? (value as? NSAttributedString)?.string
            let children = view.subviews.flatMap(visibleText)
            guard let text, !text.isEmpty else { return children }
            return [(text, view)] + children
        }
        func checkCenteredInk(of view: NSView, in content: NSView, expected: String) {
            let visible = view.visibleRect
            guard !visible.isEmpty, let bitmap = view.bitmapImageRepForCachingDisplay(in: visible) else {
                preconditionFailure("无法渲染「\(expected)」提示")
            }
            // Cache just the transparent text view so the popover's material and corners do not count as ink.
            view.cacheDisplay(in: visible, to: bitmap)
            var ink = CGRect.null
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.35 {
                    ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            precondition(!ink.isNull && ink.width < CGFloat(bitmap.pixelsWide) && ink.height < CGFloat(bitmap.pixelsHigh),
                         "无法区分「\(expected)」的笔画和背景")
            let area = view.convert(visible, to: nil), panel = content.convert(content.bounds, to: nil)
            let dx = area.minX + ink.midX * area.width / CGFloat(bitmap.pixelsWide) - panel.midX
            let dy = area.maxY - ink.midY * area.height / CGFloat(bitmap.pixelsHigh) - panel.midY
            precondition(abs(dx) <= 1 && abs(dy) <= 1, "「\(expected)」笔画中心偏移 \(dx), \(dy) pt")
        }
        for expected in ["中", "英", "中"] {
            type(kVK_Space, " ", .control)
            guard let hint = NSApp.windows.compactMap({ $0 as? CandidateWindow }).first(where: \.isVisible),
                  let content = hint.contentView else { preconditionFailure("切换后未显示「\(expected)」提示") }
            content.layoutSubtreeIfNeeded()
            let labels = visibleText(in: content)
            let values = labels.map(\.text)
            precondition(Set(values) == [expected], "切换提示应只显示「\(expected)」，实际为 \(values)")
            precondition(hint.frame.width > 0 && hint.frame.width < 64, "「\(expected)」提示窗口宽 \(hint.frame.width) pt")
            let appearance = hint.appearance
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                hint.appearance = NSAppearance(named: name)
                checkCenteredInk(of: labels.last!.view, in: content, expected: expected)
            }
            hint.appearance = appearance
        }
        // Foreground changes during the animation checks can reset the manual mode.
        try lexicon.setDefaultInputMode(.chinese)
        // Make the intended homophone independent of the asynchronous model load.
        _ = try lexicon.batchImportPersonalWords([("K8s", "kbas", 1), ("集群", "jiqun", 1)])
        letters("jianchak")
        type(kVK_ANSI_8, "8")
        precondition(editor.hasMarkedText() && editor.string == "jianchak8", "已知数字缩写应保留组字")
        letters("sjiqun")
        type(kVK_Space, " ")
        precondition(!editor.hasMarkedText() && editor.string == "检查K8s集群", "数字缩写上屏错误 \(editor.string)")
        editor.string = ""
        nihao()
        type(kVK_ANSI_1, "1")
        precondition(!editor.hasMarkedText() && editor.string == "你好", "普通数字选词应继续有效")
        _ = try lexicon.batchRemovePersonalWords([("K8s", nil), ("集群", nil)])
        editor.string = ""
        for token in ["feature/update-api-42", "user_id2", "requestID", "/tmp/aime/config.json",
                      "~/src/README.md", "v1.2.3-beta.1", "HTTP2", "SQL",
                      "https://api.example.com:8443/a?x=1", "dev+qa@example.com", "user.name@example.jp",
                      "192.168.1.10:8080"] {
            for c in token {
                switch c {
                case "/": type(kVK_ANSI_Slash, "/")
                case "_": type(kVK_ANSI_Minus, "_", .shift)
                case "-": type(kVK_ANSI_Minus, "-")
                case "~": type(kVK_ANSI_Grave, "~", .shift)
                case ".": type(kVK_ANSI_Period, ".")
                case ":": type(kVK_ANSI_Semicolon, ":", .shift)
                case "@": type(kVK_ANSI_2, "@", .shift)
                case "+": type(kVK_ANSI_Equal, "+", .shift)
                case "?": type(kVK_ANSI_Slash, "?", .shift)
                case "=": type(kVK_ANSI_Equal, "=")
                case "0"..."9":
                    type([kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                          kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9][c.wholeNumberValue!], String(c))
                default: letters(String(c))
                }
            }
            precondition(editor.hasMarkedText() && editor.string == token && engine.technicalInput, "\(token) 组字错误 \(editor.string)")
            type(kVK_Space, " ")
            precondition(!editor.hasMarkedText() && editor.string == token, "\(token) 上屏错误 \(editor.string)")
            editor.string = ""
        }
        letters("kubectl"); type(kVK_Space, " ", .shift); letters("get"); type(kVK_Space, " "); letters("pods")
        precondition(engine.technicalInput && editor.hasMarkedText() && editor.string == "kubectl get pods")
        type(kVK_Return, "\r")
        precondition(!editor.hasMarkedText() && editor.string == "kubectl get pods")
        editor.string = ""
        for (key, symbol) in [("(", "（"), ("[", "【"), ("<", "《"), ("{", "{"), ("\"", "“"), ("'", "‘")] {
            editor.string = "🧪后"
            editor.setSelectedRange(NSRange(location: 2, length: 0))
            type(kVK_ANSI_9, key, .shift)
            precondition(editor.string == "🧪" + symbol + "后" && editor.selectedRange().location == 3,
                         "中文标点不应自动补全：\(key) → \(editor.string)")
        }
        editor.string = "（）"
        editor.setSelectedRange(.init(location: 1, length: 0))
        type(kVK_Delete, "\u{7f}")
        precondition(editor.string == "）" && editor.selectedRange().location == 0, "退格只应删除左括号：\(editor.string)")
        try testSystemBracketSelection(engine: engine, settings: settings, ai: ai)
        editor.string = ""
        editor.setSelectedRange(.init(location: 0, length: 0))
        nihao()
        type(kVK_ANSI_9, "(", .shift)
        precondition(editor.string == "你好（" && editor.selectedRange().location == 3, "选词后左括号不应补全：\(editor.string)")
        editor.string = ""
        editor.setSelectedRange(.init(location: 0, length: 0))
        nihao()
        precondition(editor.hasMarkedText() && editor.string == "nihao", "拼音未标记")
        editor.composition.applyInputMode(.english, client: .trial(editor), whenIdle: true)
        precondition(editor.composition.inputMode == .chinese && editor.string == "nihao" && editor.hasMarkedText(),
                     "异步到达的浏览器规则应保留正在输入的拼音")
        guard let panel = NSApplication.shared.windows.compactMap({ $0 as? CandidateWindow }).first(where: \.isVisible),
              let stack = panel.contentView?.subviews.first as? NSStackView,
              let row = stack.arrangedSubviews.first as? NSStackView else {
            preconditionFailure("组合期间候选窗未显示")
        }
        let choices = row.arrangedSubviews.compactMap { $0 as? NSButton }
        precondition(choices.count == 5 && choices.first?.title.contains("你好") == true && panel.frame.width > 50)
        try testCandidateManagement(panel: panel, editor: editor, button: choices[0], store: lexicon)
        let ordinaryRowHeight = row.fittingSize.height
        let ordinaryButtonHeight = choices[0].intrinsicContentSize.height
        type(kVK_Space, " ")
        precondition(!editor.hasMarkedText() && editor.string == "你好", "本地候选未正常上屏，实际为 \(editor.string)")
        precondition(!panel.isPresenting && (!panel.isVisible || panel.ignoresMouseEvents),
                     "上屏后必须立即停止接收选词操作")
        let hideDeadline = Date().addingTimeInterval(1)
        while panel.isVisible && Date() < hideDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(!panel.isVisible, "淡出结束后候选窗仍然可见")

        // Use a real NSTextView as well as the IMK mock, with the default local settings.
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        for spelling in ["gongshi", "qimanhou"] {
            letters(spelling)
            type(kVK_Space, " ")
        }
        precondition(editor.string == "公式期满后", "未保留原始上屏结果：\(editor.string)")
        let correctionDeadline = Date().addingTimeInterval(4)
        while !panel.isPresenting && Date() < correctionDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard let correction = (stack.arrangedSubviews.last as? NSStackView)?.arrangedSubviews.first as? NSButton else { preconditionFailure("纠错没有复用候选按钮") }
        precondition(panel.isVisible && correction.title == "后文纠错　公式 → 公示　[Tab]"
                     && !correction.isAccessibilitySelected() && panel.selectedSlot == -1 && correction.isKind(of: Swift.type(of: choices[0]))
                     && correction.frame.height == ordinaryButtonHeight && correction.frame.width >= correction.intrinsicContentSize.width
                     && stack.fittingSize.height == ordinaryRowHeight, "后文纠错应和普通首选同高，快捷键和候选在同一行")
        type(kVK_Tab, "\t")
        while panel.isVisible && Date() < correctionDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(editor.string == "公示期满后" && editor.selectedRange() == NSRange(location: 5, length: 0),
                     "试打窗口未在原位完成纠错：\(editor.string)")

        // Reconvert only selected Chinese and leave ongoing or recently committed input intact.
        let reconvertChord = ShortcutKey(kVK_ANSI_Grave, "`", modifiers: .command).chord
        precondition(settings.gestureActions(for: reconvertChord) == [.single: .reconvert], "反查默认应为 ⌘` 单按")
        func reconvertKey() {
            _ = editor.composition.gestureKey(reconvertChord, pressed: true, target: .trial(editor))
            _ = editor.composition.gestureKey(reconvertChord, pressed: false, target: .trial(editor))
        }
        func selectionWords() -> [String] { row.arrangedSubviews.compactMap { ($0 as? NSButton)?.toolTip } }
        let reopen = ShortcutKey(kVK_F16, "F16")
        try settings.setGesture(.init(key: reopen, gesture: .single), for: .reopenCommit)
        func reopenKey() {
            _ = editor.composition.gestureKey(reopen.chord, pressed: true, target: .trial(editor))
            _ = editor.composition.gestureKey(reopen.chord, pressed: false, target: .trial(editor))
        }
        editor.string = "🧪（）"
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        nihao()
        reconvertKey()
        precondition(editor.hasMarkedText() && editor.string == "🧪（nihao）", "反查不应打断正在输入的拼音")
        type(kVK_Space, " ")
        precondition(editor.string == "🧪（你好）")
        reconvertKey()
        reopenKey()
        precondition(editor.string == "🧪（nihao）" && editor.hasMarkedText(), "只应重选刚上屏的词")
        type(kVK_Escape, "\u{1b}")
        precondition(editor.string == "🧪（你好）" && !editor.hasMarkedText())
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        nihao()
        type(kVK_Space, " ")
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        reopenKey()
        precondition(!editor.hasMarkedText() && editor.string == "🧪（你好你好）", "光标移动后不能重选")
        editor.composition.reset()
        editor.string = "原稿"
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        nihao()
        type(kVK_Space, " ")
        editor.string = "新稿你好"
        editor.setSelectedRange(NSRange(location: 4, length: 0))
        reopenKey()
        precondition(!editor.hasMarkedText() && editor.string == "新稿你好", "同一位置的正文改变后不能重选")
        editor.composition.reset()
        editor.string = "我想去西安旅游"
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        reconvertKey()
        precondition(editor.hasMarkedText() && editor.string == "我想去xi'an旅游",
                     "选中「西安」后应以 xi'an 重新组字：\(editor.string)")
        precondition(selectionWords().first == "西安", "反查后首选应为原词：\(selectionWords())")
        type(kVK_Escape, "\u{1b}")
        precondition(!editor.hasMarkedText() && editor.string == "我想去西安旅游", "Esc 应恢复原文：\(editor.string)")
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        reconvertKey()
        for _ in 0..<5 { type(kVK_Delete, "\u{7f}") }
        precondition(!editor.hasMarkedText() && editor.string == "我想去西安旅游", "删光拼音应恢复原文：\(editor.string)")
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        reconvertKey()
        let alternative = selectionWords().dropFirst().first { $0.count == 2 }!
        type(kVK_ANSI_1, "1")
        precondition(editor.string == "我想去西安旅游", "数字 1 应上屏原词：\(editor.string)")
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        reconvertKey()
        let index = selectionWords().firstIndex(of: alternative)!
        type([kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5][index], String(index + 1))
        precondition(!editor.hasMarkedText() && editor.string == "我想去" + alternative + "旅游", "改选候选失败：\(editor.string)")
        // Polyphonic characters follow the phrase reading.
        editor.string = "重庆"
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        reconvertKey()
        precondition(editor.string == "chongqing", "多音字应按词组读音反查：\(editor.string)")
        type(kVK_Space, " ")
        precondition(editor.string == "重庆")
        // English mode: reconverting still composes Chinese.
        editor.composition.inputMode = .english
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        reconvertKey()
        precondition(editor.composition.inputMode == .chinese && editor.string == "chongqing", "英文模式下也应反查")
        type(kVK_Escape, "\u{1b}")
        precondition(editor.string == "重庆")
        editor.composition.inputMode = .english
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        reconvertKey()
        precondition(editor.composition.inputMode == .english && !editor.hasMarkedText() && editor.string == "重庆"
                     && editor.selectedRange() == NSRange(location: 2, length: 0), "没有选区时反查应保持原状")
        editor.composition.inputMode = .chinese
        editor.string = "重庆 OK"
        editor.setSelectedRange(NSRange(location: 0, length: 5))
        reconvertKey()
        precondition(editor.string == "重庆 OK" && !editor.hasMarkedText(), "非中文选区不应改动文字")
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))

        // 微软双拼: `;` after a lone initial is the `ing` final; after a complete pair it is punctuation.
        try lexicon.setScheme(.mspy)
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        letters("x"); type(kVK_ANSI_Semicolon, ";")
        precondition(editor.hasMarkedText() && editor.string == "x;", "微软双拼 x; 应留在组合中：\(editor.string)")
        type(kVK_Space, " ")
        precondition(!editor.hasMarkedText() && editor.string.count == 1
                     && editor.string.unicodeScalars.allSatisfy(\.properties.isIdeographic), "x; 应上屏汉字：\(editor.string)")
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        letters("nihk"); type(kVK_ANSI_Semicolon, ";")
        precondition(!editor.hasMarkedText() && editor.string == "你好；", "完整双拼后的分号应是标点：\(editor.string)")
        try lexicon.setScheme(.flypy)
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        letters("nihc")
        type(kVK_Space, " ")
        reopenKey()
        precondition(editor.hasMarkedText() && editor.string == "nihc", "重选应保留实际的小鹤双拼按键")
        type(kVK_Space, " ")
        precondition(!editor.hasMarkedText() && editor.string == "你好")
        editor.string = "你好"
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        reconvertKey()
        precondition(editor.hasMarkedText() && editor.string == "nihc", "小鹤双拼下反查应给出双拼键：\(editor.string)")
        type(kVK_Space, " ")
        precondition(editor.string == "你好", "双拼反查上屏失败：\(editor.string)")
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        letters("x"); type(kVK_ANSI_Semicolon, ";")
        precondition(editor.string == "西；" || editor.string.hasSuffix("；"), "小鹤双拼中分号应是标点：\(editor.string)")
        try lexicon.setScheme(.quanpin)
        // Later checks continue from the 你好 committed above.
        editor.string = "你好"
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        let external = NSRect(x: -1440, y: 36, width: 1440, height: 830)
        let outside = NSRect(x: -2, y: -300, width: 0, height: 17)
        let clamped = CandidateWindow.frame(for: NSSize(width: 480, height: 32), at: outside, in: external)
        precondition(external.contains(clamped) && clamped.maxX == external.maxX && clamped.minY == external.minY)
        var hoveredSlots: [Int] = [], pickedSlots: [Int] = []
        func showTestPage(_ words: [String], selected: Int) {
            panel.show(words: words[...], at: .zero, clientLevel: 0, target: .trial(editor),
                       settings: settings, selectedSlot: selected, onHover: { hoveredSlots.append($0) }) {
                pickedSlots.append($0)
            }
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        func mouseEvent(_ type: NSEvent.EventType, at button: NSButton) -> NSEvent {
            let local = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            return NSEvent.mouseEvent(with: type, location: button.convert(local, to: nil), modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                      context: nil, eventNumber: 1, clickCount: type == .mouseMoved ? 0 : 1,
                                      pressure: type == .leftMouseDown ? 1 : 0)!
        }
        func movement(at button: NSButton) -> NSEvent { mouseEvent(.mouseMoved, at: button) }
        func click(_ button: NSButton) {
            let press = mouseEvent(.leftMouseDown, at: button)
            NSApp.postEvent(mouseEvent(.leftMouseUp, at: button), atStart: true)
            panel.sendEvent(press)
            if let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
                panel.sendEvent(release)
            }
        }
        showTestPage(["甲", "乙", "丙"], selected: 1)
        #if AIME_CANDIDATE_AUDIT
        let reused = panel.reusedCells
        showTestPage(["甲", "乙", "丁"], selected: 1)
        showTestPage(["甲", "乙", "丙"], selected: 1)
        precondition(panel.reusedCells >= reused + 4, "局部换词不应刷新其余候选")
        #endif
        let middle = row.arrangedSubviews[1] as! NSButton
        let third = row.arrangedSubviews[2] as! NSButton
        guard let root = panel.contentView?.layer, let contentLayer = stack.layer,
              let glass = root.sublayers?.first(where: { $0.name == "candidate-glass" }),
              let reflection = glass.sublayers?.first(where: { $0.name == "candidate-reflection" }),
              let pill = row.layer?.sublayers?.first(where: { $0.name == "candidate-selection" }) else {
            preconditionFailure("候选窗缺少内容、玻璃或高亮层")
        }
        let thirdFrame = third.convert(third.bounds, to: nil)
        checkFlatLayers(root, glass, contentLayer, pill)
        precondition(!glass.isHidden && glass.bounds.width < stack.frame.width && reflection.opacity == 0)
        precondition(middle.isAccessibilitySelected() && !third.isAccessibilitySelected())
        third.updateTrackingAreas()
        precondition(third.trackingAreas.contains { $0.owner as? NSButton === third && $0.options.contains(.activeAlways) })
        // A panel opening under a resting pointer only receives mouseEntered: no hover tint, no selection change.
        let resting = NSEvent.enterExitEvent(with: .mouseEntered, location: panel.convertPoint(fromScreen: NSEvent.mouseLocation),
                                             modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: panel.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil)!
        third.mouseEntered(with: resting)
        precondition(third.value(forKey: "isHovered") as? Bool == false && panel.selectedSlot == 1, "静止的鼠标不应让候选显示灰色悬停底")
        let oldMotion = movement(at: third)
        panel.sendEvent(oldMotion)
        precondition(panel.selectedSlot == 2 && third.isAccessibilitySelected() && hoveredSlots == [2])
        checkFlatLayers(root, glass, contentLayer, pill)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            precondition(reflection.opacity == 1 && pill.transform.m11 > 1, "悬停应显示高光并放大选中块")
        }
        precondition(third.convert(third.bounds, to: nil) == thirdFrame && !panel.isKeyWindow,
                     "悬停不得改变点击位置或抢占输入焦点")
        third.mouseExited(with: oldMotion)
        precondition(panel.selectedSlot == 2)
        panel.highlight(slot: 0)
        third.mouseMoved(with: oldMotion)
        checkFlatLayers(root, glass, contentLayer, pill)
        precondition(reflection.opacity == 0 && CATransform3DIsIdentity(pill.transform),
                     "键盘选词后应清除指针高光并还原选中块")
        precondition(panel.selectedSlot == 0 && hoveredSlots == [2], "过期鼠标事件覆盖了键盘选择")
        precondition(third.value(forKey: "isHovered") as? Bool == true, "真实移动后应显示悬停底")
        click(middle)
        precondition(panel.selectedSlot == 1 && pickedSlots == [1], "点击应选中指向的词")
        showTestPage(["丁", "戊"], selected: 0)
        third.mouseMoved(with: oldMotion)
        third.performClick(nil)
        precondition(panel.selectedSlot == 0 && hoveredSlots == [2] && pickedSlots == [1], "旧页面仍可影响新页面")
        panel.show(words: ["你好"][...], at: .zero, clientLevel: 0, target: .trial(editor), settings: settings) { _ in }
        precondition(panel.isVisible && panel.screen?.visibleFrame.contains(panel.frame) == true,
                     "宿主暂时没有光标位置时，普通候选窗仍应在屏幕内")
        panel.dismiss()
        // The decoder can publish a second list of the same width before
        // the preceding expansion has even committed to the window server.
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let caret = NSRect(x: visible.minX + 20, y: visible.midY, width: 1, height: 20)
            func refresh(_ words: [String], _ style: CandidateDetailStyle = .plain, detail: String? = nil) {
                panel.show(words: words[...], at: caret, clientLevel: 0, target: .trial(editor), settings: settings,
                           detail: detail, detailStyle: style) { _ in }
                panel.contentView?.layoutSubtreeIfNeeded()
            }
            #if AIME_CANDIDATE_AUDIT
            if !CandidateMotion.reduceMotion {
                CandidateMotion.stripStyle = .baseline
                refresh(["中", "种"])
                let baseline = root.animation(forKey: "pop-opacity") as? CABasicAnimation
                precondition((baseline?.fromValue as? NSNumber)?.doubleValue == 0 && baseline?.duration == 0.09)
                panel.dismiss()
                CandidateMotion.stripStyle = .textFirst
                refresh(["中", "种"])
                precondition(root.animation(forKey: "pop-opacity") == nil &&
                             root.animation(forKey: "strip-offset") == nil &&
                             glass.animation(forKey: "surface-entrance") != nil && pill.opacity == 1)
                panel.dismiss()
                CandidateMotion.stripStyle = .readable
            }
            #endif
            refresh(["中", "种"])
            // A decoder pass can replace only the actions. Keep the selection
            // painted, but send a click to the *new* owner of that page.
            let unchanged = row.arrangedSubviews[0] as! NSButton
            var currentPick: Int?
            unchanged.needsDisplay = false
            panel.show(words: ["中", "种"][...], at: caret, clientLevel: 0, target: .trial(editor),
                       settings: settings) { currentPick = $0 }
            precondition(!unchanged.needsDisplay && unchanged.isAccessibilitySelected())
            _ = unchanged.sendAction(unchanged.action, to: unchanged.target)
            precondition(currentPick == 0)
            let entrance = root.animation(forKey: "pop-opacity")
            let offset = root.animation(forKey: "strip-offset")
            if !CandidateMotion.reduceMotion {
                let opacity = (entrance as? CABasicAnimation)?.fromValue as? NSNumber
                let distance = (offset as? CABasicAnimation)?.fromValue as? NSNumber
                precondition((opacity?.doubleValue ?? 0) >= 0.85 && abs(distance?.doubleValue ?? 10) <= 0.5 &&
                             (entrance?.duration ?? 1) <= 0.065 && !panel.hasShadow,
                             "首帧应可读，入场轻移不能超过一点，阴影应在淡入后恢复")
                precondition(glass.animation(forKey: "surface-entrance") == nil)
            }
            guard let emblem = panel.contentView?.subviews.compactMap({ $0 as? CandidateEmblem }).first,
                  let dots = emblem.layer?.sublayers?.first(where: { $0.name == "candidate-emblem" }) as? CAGradientLayer
            else { preconditionFailure("候选窗缺少点阵标识") }
            let left = dots.frame.minX
            let right = emblem.bounds.maxX - 1 - dots.frame.maxX
            let firstKey = row.arrangedSubviews[0].convert(row.arrangedSubviews[0].bounds, to: emblem).minX
            precondition(left >= 8 && left == right && abs(firstKey - emblem.bounds.maxX + 0.5 - right) <= 1,
                         "标志左右留白及分隔线到首选词的间距应均衡")
            let rise = dots.animation(forKey: "signal") as? CABasicAnimation
            precondition(dots.mask is CAShapeLayer && !dots.isHidden && emblem.layer?.animation(forKey: "signal") == nil,
                         "动效仅作用于点阵，不应带动分隔线")
            guard let strokes = (dots.mask as? CAShapeLayer)?.path else { preconditionFailure("缺少点阵轮廓") }
            precondition(emblem.bounds.contains(dots.frame) && strokes.contains(CGPoint(x: 11, y: 19)) &&
                         strokes.contains(CGPoint(x: 1, y: 1)) && strokes.contains(CGPoint(x: 21, y: 1)) &&
                         !strokes.contains(CGPoint(x: 11, y: 7)), "点阵应保留 AIME 标志的斜腿和中间留白")
            if CandidateMotion.reduceMotion {
                precondition(rise == nil)
            } else {
                precondition(rise?.keyPath == "locations" && dots.startPoint.y < dots.endPoint.y &&
                             dots.startPoint.x == dots.endPoint.x, "点阵应从下往上点亮")
            }
            checkFlatLayers(root, glass, contentLayer, pill)
            refresh(["中国人民银行", "中国", "中"])
            precondition(row.arrangedSubviews.first === unchanged &&
                         selectionWords() == ["中国人民银行", "中国", "中"] &&
                         unchanged.isAccessibilitySelected(), "追加候选时应保留首个按钮并刷新文字和选中状态")
            checkFlatLayers(root, glass, contentLayer, pill)
            if !CandidateMotion.reduceMotion {
                precondition(rise === dots.animation(forKey: "signal"), "连续输入不能打断入场光波")
                precondition(entrance != nil && entrance === root.animation(forKey: "pop-opacity"),
                             "改变候选宽度时不能中断或重播淡入")
                precondition(offset != nil && offset === root.animation(forKey: "strip-offset") &&
                             offset?.duration == entrance?.duration, "入场的轻移和透明度应同步，刷新不能打断")
                let original = glass.animation(forKey: "surface-width")
                let reveal = row.arrangedSubviews[0].layer?.animation(forKey: "slot-width")
                let shift = row.arrangedSubviews[1].layer?.animation(forKey: "slot-x")
                let cap = pill.animation(forKey: "pill-resize")
                precondition((original?.duration ?? 1) <= 0.11 && original?.duration == reveal?.duration &&
                             original?.duration == shift?.duration && original?.duration == cap?.duration,
                             "文字、选中块与玻璃边缘必须同步伸缩")
                let mask = contentLayer.mask as? CAGradientLayer
                precondition(mask.map { (1 - $0.startPoint.x) * $0.bounds.width < 13 } == true,
                             "候选末字不应等到伸缩结束才完全显现")
                refresh(["中国人民银行", "中间", "中"])
                precondition(original === glass.animation(forKey: "surface-width") &&
                             shift === row.arrangedSubviews[1].layer?.animation(forKey: "slot-x") &&
                             cap === pill.animation(forKey: "pill-resize"),
                             "同宽刷新不能重启伸缩动画")
            }
            panel.highlight(slot: 2)
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            precondition(panel.hasShadow, "入场完成后应恢复正常阴影")
            panel.dismiss(animated: true)
            if CandidateMotion.reduceMotion {
                precondition(entrance == nil && !panel.isVisible, "减弱动态效果时应直接显示和隐藏")
            } else {
                precondition(panel.isVisible && !panel.isPresenting && panel.ignoresMouseEvents && !panel.hasShadow &&
                             root.animation(forKey: "dismiss-opacity") != nil, "退场期间不能拦截输入")
                RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            }
            refresh(["接着打", "接"])
            if !CandidateMotion.reduceMotion {
                precondition(root.animation(forKey: "card-bounds") != nil && !panel.hasShadow,
                             "同位置快速重开应延续边框宽度并等淡入后再恢复阴影")
            }
            precondition(panel.selectedSlot == 0 && pill.animation(forKey: "pill-move") == nil,
                         "新一轮的高亮应直接落在首词，不能从旧词的位置滑过来")
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            precondition(panel.isPresenting && panel.hasShadow && !panel.ignoresMouseEvents && root.animation(forKey: "dismiss-opacity") == nil &&
                         (row.arrangedSubviews.first as? NSButton)?.toolTip == "接着打",
                         "旧的退场不能关闭或禁用下一轮候选")
            panel.dismiss(animated: true)
            panel.dismiss()
            precondition(!panel.isVisible && panel.hasShadow && dots.animation(forKey: "signal") == nil, "失焦应立即结束退场和点阵动效")
            refresh(["中", "种"])
            emblem.stopSignal()
            refresh(["中", "种"])
            precondition(dots.animation(forKey: "signal") == nil, "相同的候选不能重播光波")
            panel.highlight(slot: 1)
            let sweep = dots.animation(forKey: "signal")
            if !CandidateMotion.reduceMotion {
                guard let sweep, let rise else { preconditionFailure("缺少点阵入场或切词动效") }
                precondition(dots.startPoint.x < dots.endPoint.x && sweep.duration < rise.duration)
                panel.highlight(slot: 0)
                precondition(sweep === dots.animation(forKey: "signal"), "快速切词不应反复重启扫光")
                // An idle Core Animation transaction can still have the finished sweep attached.
                let expired = sweep.copy() as! CAAnimation
                expired.beginTime -= expired.duration + 1
                dots.add(expired, forKey: "signal")
                panel.highlight(slot: 1)
                precondition((dots.animation(forKey: "signal")?.beginTime ?? 0) > expired.beginTime,
                             "已经播完的光波不能挡住下一次切词")
                emblem.stopSignal()
                panel.highlight(slot: 0)
                precondition(dots.startPoint.x > dots.endPoint.x && dots.animation(forKey: "signal") != nil)
            } else {
                precondition(sweep == nil)
            }
            let originalTheme = CandidateTheme.current
            let logoWidth = emblem.frame.width
            let markedWidth = row.frame.width
            panel.highlight(slot: 0)
            CandidateTheme.current = .graphite
            precondition(emblem.isHidden && dots.animation(forKey: "signal") == nil)
            precondition(row.frame.width == markedWidth - logoWidth && pill.frame.minX == CandidateGrid.horizontalInset)
            precondition(pill.position.y == row.bounds.midY, "主题切换后应移除立体底边的偏移")
            panel.dismiss()
            for expanded in [false, true] {
                panel.show(words: ["中", "种", "重", "众"], at: caret, clientLevel: 0, target: .trial(editor),
                           settings: settings, expandedColumns: expanded ? 2 : nil, onToggleGrid: {}) { _ in }
                panel.contentView?.layoutSubtreeIfNeeded()
                let surface = panel.contentView as! CandidatePopoverView
                let key = expanded ? surface.depth.grid : surface.depth.row
                let toggle = surface.subviews.compactMap { $0 as? NSButton }.first!
                precondition(emblem.isHidden && key.frame.minX == CandidateGrid.horizontalInset)
                precondition(toggle.frame.maxX == surface.bounds.maxX - 5 && !toggle.isHidden)
                let width = surface.bounds.width
                CandidateTheme.current = originalTheme
                precondition(!emblem.isHidden && surface.bounds.width == width + logoWidth)
                CandidateTheme.current = .graphite
                precondition(surface.bounds.width == width && toggle.frame.maxX == width - 5)
                let firstRow = key.position.y
                let lastRow = firstRow + (expanded ? CandidateGrid.rowPitch : 0)
                precondition(firstRow + lastRow == surface.bounds.height, "单行和展开候选应上下等距")
                precondition(toggle.frame.midY == surface.bounds.height - firstRow)
                panel.highlight(slot: 1)
                precondition(key.animation(forKey: "pill-move") != nil || CandidateMotion.reduceMotion)
                panel.dismiss()
            }
            panel.show(words: ["明天", "开会"], at: caret, clientLevel: 0, target: .trial(editor),
                       settings: settings, prediction: true) { _ in }
            precondition(!emblem.isHidden && emblem.prediction && emblem.accessibilityLabel() == "下词预测")
            panel.dismiss()
            CandidateTheme.current = originalTheme
            refresh(["明"])
            RunLoop.main.run(until: Date().addingTimeInterval(0.18))
            panel.dismiss(animated: true)
            panel.show(words: ["我们一起", "去上班", "吃晚饭", "早点回家"][...], at: caret, clientLevel: 0,
                       target: .trial(editor), settings: settings, prediction: true,
                       onHover: { hoveredSlots.append($0) }) { pickedSlots.append($0) }
            panel.contentView?.layoutSubtreeIfNeeded()
            CATransaction.flush()
            guard let last = row.arrangedSubviews.last as? NSButton else { preconditionFailure("未显示预测词") }
            panel.sendEvent(movement(at: last))
            precondition(dots.isHidden && dots.animation(forKey: "signal") == nil, "预测标签不能残留点阵动效")
            precondition(last.isAccessibilitySelected() && hoveredSlots.last == 3 && pickedSlots == [1],
                         "新预测不能继承上一轮候选的裁剪范围，最右侧的词应立即可悬停")
            panel.dismiss()
            if !CandidateMotion.reduceMotion {
                panel.show(words: ["明天", "开会"][...], at: caret, clientLevel: 0,
                           target: .trial(editor), settings: settings, prediction: true) { _ in }
                let opacity = (root.animation(forKey: "pop-opacity") as? CABasicAnimation)?.fromValue as? NSNumber
                precondition((opacity?.doubleValue ?? 0) >= 0.85, "预测词首帧应与普通候选一样清晰")
                panel.dismiss()
                // Hold the second label at its old position while the first word grows under it.
                refresh(["中", "中国", "种"])
                RunLoop.main.run(until: Date().addingTimeInterval(0.22))
                var movingPicks: [Int] = []
                let moving = row.arrangedSubviews[1] as! NSButton
                let location = NSPoint(x: moving.frame.midX, y: moving.frame.midY)
                row.layer!.speed = 0
                panel.show(words: ["中国人民银行", "中国", "种"][...], at: caret, clientLevel: 0,
                           target: .trial(editor), settings: settings, onHover: { _ in }) { movingPicks.append($0) }
                panel.contentView?.layoutSubtreeIfNeeded()
                CATransaction.flush()
                precondition(row.arrangedSubviews[0].frame.contains(location))
                func pointer(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: row.convert(point, to: nil), modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                       context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                }
                panel.sendEvent(pointer(.mouseMoved, at: location))
                precondition(panel.selectedSlot == 1, "悬停应跟随移动中的候选文字")
                func clickMovingWord(releaseAt point: NSPoint) {
                    NSApp.postEvent(pointer(.leftMouseUp, at: point), atStart: true)
                    panel.sendEvent(pointer(.leftMouseDown, at: location))
                    if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
                        panel.sendEvent(up)
                    }
                }
                clickMovingWord(releaseAt: .zero)
                precondition(movingPicks.isEmpty, "拖出候选后松手不能选词")
                clickMovingWord(releaseAt: location)
                precondition(movingPicks == [1], "伸缩途中点第二个候选不能选中第一项")
                row.layer!.speed = 1
                panel.dismiss()
            }
            let gridWords = ["你好", "你还", "你很", "霓虹", "拟合", "你会", "你画", "你和"]
            func gridPage(at anchor: NSRect, expanded: Bool) {
                panel.show(words: gridWords.prefix(expanded ? gridWords.count : 2), at: anchor, clientLevel: 0,
                           target: .trial(editor), settings: settings, expandedColumns: expanded ? 2 : nil) { _ in }
                panel.contentView?.layoutSubtreeIfNeeded()
            }
            gridPage(at: caret, expanded: false)
            gridPage(at: caret, expanded: true)
            if !CandidateMotion.reduceMotion && panel.frame.maxY < caret.minY {
                let expansion = root.animation(forKey: "expand-bounds")
                gridPage(at: caret, expanded: true)
                precondition(expansion != nil && expansion === root.animation(forKey: "expand-bounds"),
                             "相同的候选网格刷新不能打断展开")
                RunLoop.main.run(until: Date().addingTimeInterval(0.26))
                gridPage(at: caret, expanded: false)
                precondition(root.sublayers?.contains { $0.name == "folding-rows" } == true, "折叠时其余行应平滑退出")
                gridPage(at: caret, expanded: true)
                precondition(root.sublayers?.contains { $0.name == "folding-rows" } == false, "重新展开不能残留旧行")
                let other = NSTextView()
                panel.show(words: gridWords.prefix(2), at: caret, clientLevel: 0, target: .trial(other),
                           settings: settings) { _ in }
                precondition(root.animation(forKey: "expand-bounds") == nil && panel.hasShadow &&
                             root.sublayers?.contains { $0.name == "folding-rows" } == false,
                             "切换客户端不能带入前一窗口的展开动画或候选快照")
            }
            panel.dismiss()
            let low = NSRect(x: caret.minX, y: visible.minY + 55, width: 1, height: 20)
            gridPage(at: low, expanded: false)
            gridPage(at: low, expanded: true)
            precondition(panel.frame.minY >= low.maxY, "光标下方空间不足时必须在光标上方展开")
            if let reveal = root.animation(forKey: "expand-bounds") as? CABasicAnimation,
               let initial = reveal.fromValue as? NSValue {
                precondition(initial.rectValue.minY == 0 && initial.rectValue.height <= CandidateGrid.totalHeight(forRows: 1) + 1,
                             "换侧时从上方的单行高度开始，不能扫过光标")
            }
            gridPage(at: low, expanded: false)
            precondition(panel.frame.maxY <= low.minY, "收起不能让窗口扫过光标")
            panel.dismiss()
            let bottom = NSRect(x: caret.minX, y: visible.minY + 4, width: 1, height: 20)
            gridPage(at: bottom, expanded: false)
            let strip = panel.frame
            gridPage(at: bottom, expanded: true)
            guard let viewport = stack.arrangedSubviews.compactMap({ $0 as? NSScrollView }).first(where: { !$0.isHidden }),
                  let grid = viewport.documentView as? CandidateGrid,
                  let firstCell = grid.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.tag == 0 })
            else { preconditionFailure("上方展开后缺少首行") }
            precondition(strip.minY >= bottom.maxY && grid.visibleRect.contains(firstCell.frame))
            if !CandidateMotion.reduceMotion {
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.04))
                if let surface = root.presentation(), let cell = firstCell.layer?.presentation() {
                    let center = NSPoint(x: cell.bounds.midX, y: cell.bounds.midY)
                    precondition(surface.bounds.contains(cell.convert(center, to: surface)), "向上展开时首行不能被裁掉")
                }
            }
            gridPage(at: bottom, expanded: false)
            gridPage(at: bottom, expanded: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.32))
            precondition(panel.frame.minY == strip.minY && panel.frame.height > strip.height &&
                         !viewport.isHidden && grid.visibleRect.contains(firstCell.frame),
                         "向上展开途中收起再重开，应贴住原底边并显示首行")
            panel.dismiss()
            testGridScrolling(panel, viewport: viewport, grid: grid, at: caret, editor: editor, settings: settings)
            let transcript = String(repeating: "这是一段较长的听写内容。", count: 80)
            refresh([], .dictation(hint: "松开上屏"), detail: transcript)
            guard let speech = stack.arrangedSubviews.last as? NSScrollView,
                  let body = speech.documentView as? NSTextView else { preconditionFailure("缺少听写正文") }
            body.scrollRangeToVisible(NSRange(location: 0, length: 0))
            let top = speech.documentVisibleRect.minY
            refresh([], .dictation(hint: "松开上屏"), detail: transcript)
            precondition(speech.documentVisibleRect.minY > top, "重复收到同一段长听写时仍应跟随末尾")
            panel.dismiss()
            testCaretTracking(panel, at: caret, editor: editor, settings: settings)
            // Compare the live layout with an independent fitting pass. Exercise
            // fractional column limits, including a grid after a narrow row.
            let edge = NSRect(x: visible.maxX - 5, y: visible.midY, width: 1, height: 20)
            let longWords = Array(repeating: String(repeating: "候选", count: 14), count: 9)
            for columns: Int? in [nil, 3, nil] {
                panel.show(words: longWords[...], at: edge, clientLevel: 0, target: .trial(editor),
                           settings: settings, annotations: ["hòu xuǎn"], expandedColumns: columns,
                           onToggleGrid: {}) { _ in }
                let expected = CandidateWindow.frame(for: stack.fittingSize, at: edge, in: visible)
                precondition(panel.frame == expected, "长候选与网格应按实际内容宽度贴合屏幕边缘")
                panel.dismiss()
            }
            refresh(["转换", "润色", "解释", "翻译"], .actionMenu)
            precondition(!glass.isHidden && !panel.isKeyWindow)
            refresh(["取消"], .waiting(action: "解释"), detail: "正在解释…")
            refresh(["复制解释", "关闭"], .explanation, detail: String(repeating: "这是一个较长的解释段落。", count: 80))
            guard let scroll = stack.arrangedSubviews.compactMap({ $0 as? NSScrollView }).first(where: { $0.documentView is NSTextView }),
                  let text = scroll.documentView as? NSTextView else { preconditionFailure("缺少动作结果正文") }
            precondition(!glass.isHidden && text.frame.width <= scroll.contentSize.width + 1 &&
                         scroll.contentView.bounds.minX == 0, "等待框切换长解释时不应二次加宽或水平截断")
            panel.dismiss()
        }
        type(kVK_ANSI_N, "n")
        type(kVK_Escape, "\u{1b}")
        precondition(!editor.hasMarkedText() && editor.string == "你好", "取消未删除组合，实际 \(editor.string) 模式 \(editor.composition.inputMode) 选区 \(editor.selectedRange())")
        type(kVK_ANSI_A, "a")
        type(kVK_ANSI_P, "p")
        type(kVK_ANSI_I, "i")
        type(kVK_Return, "\r")
        precondition(!editor.hasMarkedText() && editor.string == "你好api", "原样上屏失败")
        let slotKeys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                        kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        func choose(_ text: String) {
            guard let button = row.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == text }) else {
                preconditionFailure("缺少候选「\(text)」")
            }
            type(slotKeys[button.tag], String(button.tag + 1))
        }
        letters("nihaoshijie")
        choose("你好")
        precondition(editor.string.hasSuffix("你好shijie") && editor.markedRange().length == 8,
                     "局部改词时应保留整段标记")
        type(kVK_Escape, "\u{1b}")
        precondition(editor.string == "你好api", "取消分段选词应恢复整段原文")
        for confirmation in 1...3 {
            let before = editor.string
            letters("nihaoshijie")
            choose("你好")
            precondition(editor.hasMarkedText() && editor.string == before + "你好shijie")
            choose("视界")
            precondition(!editor.hasMarkedText() && editor.string == before + "你好视界")
            let saved = try lexicon.words(for: "nihaoshijie", limit: 9)
            precondition(saved == (confirmation == 3 ? ["你好视界"] : []), "分段选词应只在整词上屏后计数")
        }
        let beforeFourth = editor.string
        letters("nihaoshijie")
        precondition((row.arrangedSubviews.first as? NSButton)?.toolTip == "你好视界")
        type(kVK_Space, " ")
        precondition(!editor.hasMarkedText() && editor.string == beforeFourth + "你好视界")
        letters("womenxiazousan")
        for _ in 0..<5 { type(kVK_LeftArrow, "\u{f702}", .option) }
        letters("h")
        type(kVK_Space, " ")
        precondition(editor.string.hasSuffix("我们下周三"), "组合中移动光标补字失败")
        for (index, input) in ["mingtian", "review", "API", "wendang"].enumerated() {
            if index != 0 { type(kVK_Space, " ") }
            letters(input); type(kVK_Space, " ")
        }
        type(kVK_ANSI_Period, ".")
        precondition(editor.string.hasSuffix("明天 review API 文档。"), "中英混输、空格或中文标点失败：\(editor.string)")

        try settings.setGesture(.init(key: .unbound, gesture: .single), for: .completion)
        try settings.set(.backtab, for: .commit)
        nihao()
        type(kVK_Tab, "\t", .shift)
        precondition(editor.string.hasSuffix("文档。你好"), "自定义选词键无效")

        func visibleWords() -> [String] { row.arrangedSubviews.compactMap { ($0 as? NSButton)?.toolTip } }
        let emojiSettings = try lexicon.candidateSettings()
        precondition(!emojiSettings.emojiEnabled)
        let beforeEmoji = editor.string
        nihao()
        let ordinaryWords = visibleWords()
        precondition(ordinaryWords.first == "你好" && !ordinaryWords.contains("👋"))
        try lexicon.setEmojiEnabled(true)
        let emojiDeadline = Date().addingTimeInterval(2)
        while !visibleWords().contains("👋"), Date() < emojiDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(visibleWords().prefix(2).elementsEqual(["你好", "👋"]) && editor.hasMarkedText(),
                     "开启后应立即在当前组字的文字候选后显示表情")
        choose("👋")
        precondition(editor.string == beforeEmoji + "👋" && !editor.hasMarkedText(), "数字键应只上屏所选表情")
        nihao()
        guard let oldEmojiButton = row.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "👋" }) else {
            preconditionFailure("重新组字后缺少已启用的表情")
        }
        try lexicon.setEmojiEnabled(false)
        oldEmojiButton.performClick(nil)
        precondition(editor.string == beforeEmoji + "👋nihao" && editor.hasMarkedText() && visibleWords() == ordinaryWords,
                     "关闭后应恢复文字候选，旧表情按钮不能按原槽位误选")
        type(kVK_Tab, "\t", .shift)
        precondition(editor.string == beforeEmoji + "👋你好" && !editor.hasMarkedText())

        let beforeSplit = editor.string
        nihao()
        func checkCaret(_ offset: Int) {
            precondition(editor.string == beforeSplit + "nihao" && editor.hasMarkedText() &&
                         editor.selectedRange() == NSRange(location: beforeSplit.utf16.count + offset, length: 0),
                         "左右移到分词边界时应保留整段组字")
        }
        type(kVK_LeftArrow, "\u{f702}")
        checkCaret(2)
        precondition(visibleWords().contains("你") && !visibleWords().contains("你好"), "ni|hao 应显示 ni 的候选")
        type(kVK_RightArrow, "\u{f703}")
        checkCaret(5)
        precondition(visibleWords().contains("你好"), "回到末尾应恢复整段候选")
        type(kVK_RightArrow, "\u{f703}")
        precondition(panel.selectedSlot == 1 && editor.selectedRange() == NSRange(location: beforeSplit.utf16.count + 5, length: 0),
                     "末尾首候选按 → 应向右切换候选词")
        type(kVK_RightArrow, "\u{f703}")
        precondition(panel.selectedSlot == 2, "继续按 → 应继续向右切换候选词")
        type(kVK_LeftArrow, "\u{f702}")
        precondition(panel.selectedSlot == 1, "选词中按 ← 应向左切换候选词")
        type(kVK_LeftArrow, "\u{f702}")
        precondition(panel.selectedSlot == 0, "按 ← 应回到首个候选词")
        type(kVK_LeftArrow, "\u{f702}")
        checkCaret(2)
        choose("你")
        precondition(editor.string == beforeSplit + "你hao" && editor.hasMarkedText())
        choose("好")
        precondition(editor.string == beforeSplit + "你好" && !editor.hasMarkedText())

        let beforeSeparator = editor.string
        letters("xi")
        type(kVK_ANSI_Quote, "'")
        letters("an")
        type(kVK_LeftArrow, "\u{f702}")
        precondition(editor.string == beforeSeparator + "xi'an" &&
                     editor.selectedRange() == NSRange(location: beforeSeparator.utf16.count + 3, length: 0))
        type(kVK_ANSI_Equal, "=")
        guard let west = gridButtons().first(where: { $0.toolTip == "西" }) else {
            preconditionFailure("xi'|an 的候选中缺少「西」")
        }
        west.performClick(nil)
        precondition(editor.string == beforeSeparator + "西an" && editor.hasMarkedText() && !row.isHidden,
                     "确认撇号前的候选后应保留 an 继续组字")
        choose("安")
        precondition(editor.string == beforeSeparator + "西安" && !editor.hasMarkedText())

        reopenKey()
        precondition(editor.hasMarkedText() && editor.string == beforeSeparator + "西an", "重选应保留已选分段")
        type(kVK_Escape, "\u{1b}")
        precondition(editor.string == beforeSeparator + "西安" && !editor.hasMarkedText())
        let beforePaging = editor.string
        for size in 1...9 {
            try lexicon.setCandidatePageSize(size)
            let all = engine.candidates(for: "shi", limit: 90, context: beforePaging)
            letters("shi")
            precondition(visibleWords() == Array(all.prefix(size)))
            if size < 9 {
                type(slotKeys[size], String(size + 1))
                precondition(editor.string == beforePaging + "shi" && editor.hasMarkedText(), "不可选择下一页的候选")
            }
            for _ in 0..<size { type(kVK_DownArrow, "\u{f701}") }
            precondition(visibleWords() == Array(all.dropFirst(size).prefix(size)))
            type(kVK_UpArrow, "\u{f700}")
            precondition(visibleWords() == Array(all.prefix(size)))
            type(kVK_Escape, "\u{1b}")
        }
        try lexicon.setCandidatePageSize(7)
        let all = engine.candidates(for: "shi", limit: 90, context: beforePaging)
        letters("shi")
        for index in 1..<all.count {
            type(kVK_DownArrow, "\u{f701}")
            if index == 18 {
                // With seven slots the third page grows from four to seven
                // visible buttons without changing its starting offset.
                precondition(visibleWords() == Array(all[14..<21]) && panel.selectedSlot == 4,
                             "移到第 19 项时应补齐第三页并高亮新候选")
            }
        }
        let finalPage = Array(all[((all.count - 1) / 7 * 7)...])
        precondition(!finalPage.isEmpty && finalPage.count < 7 && visibleWords() == finalPage)
        type(slotKeys[finalPage.count], String(finalPage.count + 1))
        type(kVK_DownArrow, "\u{f701}")
        precondition(editor.hasMarkedText() && visibleWords() == finalPage)
        let oldButton = row.arrangedSubviews[0] as! NSButton
        try lexicon.setCandidatePageSize(1)
        oldButton.performClick(nil)
        precondition(editor.string == beforePaging + "shi" && visibleWords() == [all[0]])
        // Buttons are reused across refreshes, so staleness is about the press: a press that began on one word
        // must not choose the word that replaced it before the release.
        let pressed = row.arrangedSubviews[0] as! NSButton
        let pressedWord = pressed.toolTip
        final class DuringPress: @unchecked Sendable { var run: () -> Void = {} }
        let duringPress = DuringPress()
        duringPress.run = {
            letters("a")
            NSApp.postEvent(mouseEvent(.leftMouseUp, at: pressed), atStart: false)
        }
        let refresh = Timer(timeInterval: 0, repeats: false) { _ in duringPress.run() }
        RunLoop.main.add(refresh, forMode: .eventTracking)
        panel.sendEvent(mouseEvent(.leftMouseDown, at: pressed))
        refresh.invalidate()
        precondition(editor.hasMarkedText() && editor.string == beforePaging + "shia" && pressed.toolTip != pressedWord,
                     "按下后被替换的候选不能被选中：\(editor.string)，按钮现为 \(pressed.toolTip ?? "")")
        type(kVK_Delete, "\u{7f}")
        precondition(editor.string == beforePaging + "shi" && visibleWords() == [all[0]], "退格后应回到原候选")
        let probe = PinyinEngine(resources: resources, userDirectory: temp.appendingPathComponent("rime"), databaseURL: database)
        try lexicon.setCandidatePageSize(2)
        let sizeTwo = probe.candidates(for: "shi", limit: 90, context: beforePaging)
        let deadline = Date().addingTimeInterval(2)
        while visibleWords().count != 2, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(visibleWords() == Array(sizeTwo.prefix(2)), "设置通知应立即刷新已显示的候选")
        type(kVK_DownArrow, "\u{f701}")
        type(kVK_DownArrow, "\u{f701}")
        let pageButton = row.arrangedSubviews[0] as! NSButton
        precondition(visibleWords() == Array(sizeTwo[2..<4]), "下移两次后的候选页错误：\(visibleWords())，高亮为 \(panel.selectedSlot)")
        panel.contentView?.layoutSubtreeIfNeeded()
        click(pageButton)
        precondition(editor.string == beforePaging + sizeTwo[2] && !editor.hasMarkedText(),
                     "点击候选「\(sizeTwo[2])」后新增了「\(editor.string.dropFirst(beforePaging.count))」，标记范围为 \(editor.markedRange())")
        try lexicon.setCandidatePageSize(5)

        let beforeArrows = editor.string
        letters("shi")
        let initialWords = visibleWords()
        panel.contentView?.layoutSubtreeIfNeeded()
        let hovered = row.arrangedSubviews[2] as! NSButton
        panel.sendEvent(movement(at: hovered))
        precondition(panel.selectedSlot == 2 && hovered.isAccessibilitySelected())
        type(kVK_UpArrow, "\u{f700}")
        precondition(panel.selectedSlot == 1 && visibleWords() == initialWords)

        func gridButtons() -> [NSButton] {
            guard let grid = stack.arrangedSubviews.compactMap({ $0 as? NSScrollView }).first(where: { !$0.isHidden }),
                  let document = grid.documentView else { preconditionFailure("展开后缺少候选网格") }
            return document.subviews.compactMap { $0 as? NSButton }.sorted { $0.tag < $1.tag }
        }
        type(kVK_ANSI_Equal, "=")
        panel.contentView?.layoutSubtreeIfNeeded()
        let buttons = gridButtons()
        let cols = panel.columnCount
        let gridEmblem = panel.contentView!.subviews.compactMap { $0 as? CandidateEmblem }.first!
        precondition(!gridEmblem.isHidden && gridEmblem.frame.midY == panel.contentView!.bounds.midY,
                     "展开候选时点阵标志应垂直居中")
        precondition(cols >= 2 && buttons.count > cols + 1 && panel.selectedSlot == 1 &&
                     buttons[1].toolTip == initialWords[1] && buttons[1].isAccessibilitySelected())
        let firstRect = buttons[0].convert(buttons[0].bounds, to: nil)
        let nextRow = buttons[cols].convert(buttons[cols].bounds, to: nil)
        precondition(nextRow.maxY <= firstRect.minY - 6, "展开候选行之间应保留至少 6 pt 间距")
        type(kVK_DownArrow, "\u{f701}")
        precondition(panel.selectedSlot == cols + 1)
        let gridPill = buttons[0].superview?.layer?.sublayers?.first { $0.name == "candidate-selection" }
        if !CandidateMotion.reduceMotion {
            precondition(gridPill?.animation(forKey: "pill-bounce") != nil, "跨行时应有选中块回弹")
        }
        type(kVK_LeftArrow, "\u{f702}")
        precondition(panel.selectedSlot == cols)
        precondition(gridPill?.animation(forKey: "pill-bounce") == nil, "同一行切换应停止跨行回弹")
        type(kVK_UpArrow, "\u{f700}")
        precondition(panel.selectedSlot == 0)
        type(kVK_RightArrow, "\u{f703}")
        precondition(panel.selectedSlot == 1)
        type(kVK_ANSI_Equal, "=")
        let activeRow = gridButtons()
        precondition(panel.selectedSlot == cols + 1 && activeRow[cols + 1].title.hasPrefix("2") &&
                     !activeRow[1].title.hasPrefix("2"), "展开后按 = 应向下一行并移动编号")
        let numberedWord = activeRow[cols].toolTip!
        type(kVK_ANSI_1, "1")
        precondition(editor.string == beforeArrows + numberedWord && !editor.hasMarkedText() && !panel.isPresenting,
                     "数字键应直接选中当前行的对应候选")

        letters("shi")
        precondition(!row.isHidden && panel.selectedSlot == 0, "新一轮组字应恢复单行")
        func toggleGrid(_ label: String) {
            guard let root = panel.contentView,
                  let button = root.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == label }) else {
                preconditionFailure("缺少「\(label)」，面板控件为 \(panel.contentView?.subviews.map { $0.accessibilityLabel() ?? "-" } ?? [])")
            }
            let center = NSPoint(x: button.frame.midX, y: button.frame.midY)
            precondition(root.hitTest(center) === button && !panel.isKeyWindow)
            button.performClick(nil)
            root.layoutSubtreeIfNeeded()
        }
        let beforeToggle = editor.string
        toggleGrid("展开候选")
        precondition(row.isHidden && gridButtons().count > panel.columnCount)
        type(kVK_DownArrow, "\u{f701}")
        let selected = gridButtons()[panel.columnCount].toolTip!
        toggleGrid("收起候选")
        precondition(!row.isHidden && visibleWords().first == selected && panel.selectedSlot == 0)
        precondition(editor.string == beforeToggle && editor.hasMarkedText() && !panel.isKeyWindow,
                     "点击展开和收起必须保留组字、选中项和输入焦点")
        type(kVK_ANSI_Minus, "-")
        type(kVK_ANSI_Equal, "=")
        panel.contentView?.layoutSubtreeIfNeeded()
        let secondRowButton = gridButtons()[panel.columnCount]
        let clickedWord = secondRowButton.toolTip!
        if let reveal = root.animation(forKey: "expand-bounds") as? CABasicAnimation {
            // The model already contains every row. A click outside the
            // visible border must not commit a word that has yet to appear.
            let point = mouseEvent(.leftMouseDown, at: secondRowButton).locationInWindow
            if let clip = root.presentation()?.bounds, !clip.contains(point) {
                click(secondRowButton)
                precondition(editor.hasMarkedText() && panel.isPresenting, "展开中不能误点尚未出现的候选")
            }
            RunLoop.main.run(until: Date().addingTimeInterval(reveal.duration + 0.08))
        }
        click(secondRowButton)
        precondition(editor.string == beforeArrows + numberedWord + clickedWord && !editor.hasMarkedText())

        let beforePunctuation = editor.string
        letters("shi")
        type(kVK_ANSI_Equal, "=")
        let rowButtons = gridButtons()
        let columns = panel.columnCount
        let lastRow = (rowButtons.count - 1) / columns
        for index in 1...lastRow {
            type(kVK_ANSI_Equal, "=")
            let button = rowButtons[index * columns]
            precondition(panel.selectedSlot == button.tag && button.isAccessibilitySelected() &&
                         button.visibleRect.contains(NSPoint(x: button.bounds.midX, y: button.bounds.midY)),
                         "第 \(index) 次按 = 应只下移一行且高亮项在可视区内")
        }
        type(kVK_ANSI_Equal, "=")
        precondition(row.isHidden && panel.selectedSlot == lastRow * columns, "末行再按 = 应停留在末行")
        for index in (0..<lastRow).reversed() {
            type(kVK_ANSI_Minus, "-")
            precondition(row.isHidden && panel.selectedSlot == index * columns, "按 - 应只上移一行")
        }
        type(kVK_ANSI_Minus, "-")
        precondition(!row.isHidden && panel.selectedSlot == 0 && editor.hasMarkedText(),
                     "首行再按 - 应收起并保留组字")
        type(kVK_ANSI_Equal, "=")
        type(kVK_DownArrow, "\u{f701}")
        let highlighted = gridButtons()[panel.selectedSlot].toolTip!
        type(kVK_Escape, "\u{1b}")
        precondition(!row.isHidden && panel.isVisible && editor.hasMarkedText() &&
                     visibleWords()[panel.selectedSlot] == highlighted, "收起应保留当前选词与组字")
        type(kVK_ANSI_Period, ".")
        precondition(editor.string == beforePunctuation + highlighted + "。")

        // Feature 1: U-mode radical lookup with pinyin annotations (umumumu -> 森 [sēn])
        let beforeRadical = editor.string
        letters("umumumu")
        let radicalWords = visibleWords()
        precondition(radicalWords.contains("森"), "U 模式拆字 umumumu 应包含「森」，实际为 \(radicalWords)")
        if let senButton = row.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "森" }) {
            precondition(senButton.title.contains("sēn"), "U 模式候选应显示读音注音：\(senButton.title)")
        }
        choose("森")
        precondition(editor.string == beforeRadical + "森" && !editor.hasMarkedText(), "U 模式应只上屏汉字本身")
        letters("uriyue")
        precondition(visibleWords().contains("明"), "U 模式拆字 uriyue 应包含「明」")
        type(kVK_Escape, "\u{1b}")

        // Feature 2: Select first/last character of multi-character candidate using [ / ]
        let beforeSelectChar = editor.string
        nihao()
        type(kVK_ANSI_LeftBracket, "[")
        precondition(editor.string == beforeSelectChar + "你" && !editor.hasMarkedText(), "按 [ 应以词定字取首字「你」")
        nihao()
        type(kVK_ANSI_RightBracket, "]")
        precondition(editor.string == beforeSelectChar + "你好" && !editor.hasMarkedText(), "按 ] 应以词定字取尾字「好」")

        // Feature 3: Date / Time / Weekday shortcuts (rq/date, sj/time, xq/week)
        let beforeDateTime = editor.string
        letters("rq")
        let rqWords = visibleWords()
        precondition(rqWords.first?.unicodeScalars.allSatisfy(\.properties.isIdeographic) == true
                     && rqWords.contains(where: { $0.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil }),
                     "rq 应保留中文首选并展开日期格式：\(rqWords)")
        type(kVK_Escape, "\u{1b}")
        letters("date")
        let dateWords = visibleWords()
        precondition(dateWords.first?.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                     "date 应首位展开 YYYY-MM-DD 日期：\(dateWords)")
        type(kVK_Escape, "\u{1b}")
        letters("sj")
        precondition(visibleWords().contains(where: { $0.range(of: #"^\d{2}:\d{2}$"#, options: .regularExpression) != nil }),
                     "sj 应展开当前时间")
        type(kVK_Escape, "\u{1b}")
        letters("xq")
        precondition(visibleWords().contains(where: { $0.hasPrefix("星期") }), "xq 应展开当前星期")
        type(kVK_Escape, "\u{1b}")
        precondition(editor.string == beforeDateTime)

        // Feature 4: V-mode Chinese numerals, RMB financial uppercase & math calculator
        let beforeVMode = editor.string
        letters("v")
        type(kVK_ANSI_1, "1"); type(kVK_ANSI_2, "2"); type(kVK_ANSI_3, "3")
        type(kVK_ANSI_Period, "."); type(kVK_ANSI_4, "4"); type(kVK_ANSI_5, "5")
        let vNumWords = visibleWords()
        precondition(vNumWords.contains("一百二十三点四五") && vNumWords.contains("壹佰贰拾叁元肆角伍分"),
                     "V 模式数字应提供大小写及财务金额：\(vNumWords)")
        type(kVK_DownArrow, "\u{f701}")
        type(kVK_Tab, "\t", .shift) // custom commit key set earlier in TrialCheck
        precondition(editor.string == beforeVMode + "壹佰贰拾叁元肆角伍分" && !editor.hasMarkedText(),
                     "V 模式应上屏选中的财务大写，实际为 \(editor.string)")
        let beforeCalc = editor.string
        letters("v")
        type(kVK_ANSI_9, "(", .shift)
        type(kVK_ANSI_1, "1"); type(kVK_ANSI_2, "2")
        type(kVK_ANSI_Equal, "+", .shift)
        type(kVK_ANSI_3, "3"); type(kVK_ANSI_4, "4")
        type(kVK_ANSI_0, ")", .shift)
        type(kVK_ANSI_8, "*", .shift)
        type(kVK_ANSI_5, "5")
        let calcWords = visibleWords()
        precondition(calcWords.first == "230" && calcWords.contains("(12+34)*5=230"),
                     "V 模式算式应返回计算结果：\(calcWords)")
        type(kVK_Tab, "\t", .shift)
        precondition(editor.string == beforeCalc + "230" && !editor.hasMarkedText(), "V 模式算式应上屏计算结果")
        // Verify English words starting with "v" (e.g. "vim") are unaffected by V-mode.
        let beforeVim = editor.string
        letters("vim")
        precondition(!InputExpansions.isVModeInput("vim") && editor.hasMarkedText(), "以 v 开头的英文词不应误触发 V 模式")
        type(kVK_Return, "\r")
        precondition(editor.string == beforeVim + "vim" && !editor.hasMarkedText(), "以 v 开头的英文词应正常原样上屏")

        var deltas: [Double] = []
        for _ in 0..<10 {
            for passage in ["nihaoshijie", "womenxiazhousan", "Swift", "zongguo"] {
                for c in passage {
                    let start = DispatchTime.now().uptimeNanoseconds
                    letters(String(c))
                    deltas.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                }
                type(kVK_Escape, "\u{1b}")
            }
        }
        #if AIME_CANDIDATE_AUDIT
        auditStrip(editor: editor, settings: settings)
        #endif
        let p95 = deltas.sorted()[Int(ceil(Double(deltas.count) * 0.95)) - 1]
        print("试打窗口已验证分词、展开候选后的导航和上屏、局部改词、取消、混输与自定义快捷键。热输入 \(deltas.count) 次，从分发按键到同步更新候选窗 p95 为 \(String(format: "%.2f", p95)) 毫秒。")
    }

    static func checkFlatLayers(_ root: CALayer, _ glass: CALayer, _ content: CALayer, _ pill: CALayer) {
        for layer in [root, glass, content] {
            precondition(CATransform3DIsIdentity(layer.transform) && CATransform3DIsIdentity(layer.sublayerTransform),
                         "窗口、玻璃和文字不得随指针倾斜或产生视差")
            // Opening can animate a vertical offset while its final transform is already identity.
            for key in layer.animationKeys() ?? [] {
                guard let path = (layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath else { continue }
                precondition(path != "transform" && !path.hasPrefix("transform.rotation") && !path.hasPrefix("sublayerTransform"),
                             "弹出和伸缩动画不得改变面板角度或移动文字图层")
            }
        }
        let pose = pill.transform
        precondition(CATransform3DIsAffine(pose) && pose.m12 == 0 && pose.m21 == 0 && pose.m41 == 0 &&
                     pose.m11 == pose.m22 && pose.m11 > 0, "选中块只允许等比缩放和上下移动")
    }

    static func testGridScrolling(_ panel: CandidateWindow, viewport: NSScrollView, grid: CandidateGrid,
                                  at caret: NSRect, editor: NSTextView, settings: ShortcutSettings) {
        defer { panel.dismiss() }
        let words = (1...41).map { "候选\($0)" } // Two columns, one word in the final row.
        let surface = panel.contentView!
        func show(_ count: Int) {
            panel.show(words: words.prefix(count), at: caret, clientLevel: 0, target: .trial(editor),
                       settings: settings, expandedColumns: 2, onToggleGrid: {}) { _ in }
            surface.layoutSubtreeIfNeeded()
        }
        show(words.count)
        guard let bar = surface.subviews.compactMap({ $0 as? NSScroller }).first(where: { !$0.isHidden }),
              let toggle = surface.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "收起候选" }),
              let second = grid.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.tag == 1 })
        else { preconditionFailure("长候选网格缺少滚动条、收起按钮或末列") }
        let track = bar.convert(bar.bounds, to: nil)
        precondition(bar.isEnabled && !viewport.hasVerticalScroller && !track.isEmpty && track.maxY <= toggle.convert(toggle.bounds, to: nil).minY &&
                     track.minX >= second.convert(second.bounds, to: nil).maxX, "滚动条应在收起按钮下方并避开末列")
        let thumb = bar.rect(for: .knob)
        let hit = bar.convert(NSPoint(x: thumb.midX, y: thumb.midY), to: nil)
        precondition(!thumb.isEmpty && bar.testPart(hit) == .knob && bar.doubleValue == 0,
                     "滑块应从顶部开始且可拖动")

        let pitch = CandidateGrid.rowPitch
        viewport.contentView.scroll(to: NSPoint(x: 0, y: 4 * pitch))
        viewport.reflectScrolledClipView(viewport.contentView)
        show(words.count)
        precondition(abs(viewport.documentVisibleRect.minY - 4 * pitch) < 1, "同页刷新不能重置手动滚动位置")
        func navigate(_ slot: Int, to offset: CGFloat) {
            panel.highlight(slot: slot)
            let deadline = Date().addingTimeInterval(0.35)
            while abs(viewport.documentVisibleRect.minY - offset) >= 1 && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(abs(viewport.documentVisibleRect.minY - offset) < 1, "键盘移到第 \(slot + 1) 项时应按整行滚动")
            precondition(abs(bar.doubleValue - offset / (grid.bounds.height - viewport.documentVisibleRect.height)) < 0.01,
                         "滑块与候选视口位置应同步")
        }
        let end = grid.bounds.height - viewport.documentVisibleRect.height
        let partial = 2 * pitch + 19
        viewport.contentView.scroll(to: NSPoint(x: 0, y: partial))
        viewport.reflectScrolledClipView(viewport.contentView)
        show(words.count)
        precondition(abs(viewport.documentVisibleRect.minY - partial) < 1, "同页刷新不能吸附手动滚动的位置")
        navigate(10, to: 3 * pitch)
        let height = CandidateGrid.totalHeight(forRows: 7)
        let next = CandidateGrid.pageOffset(from: partial, height: height, forward: true)
        precondition(next == 9 * pitch && CandidateGrid.pageOffset(from: next, height: height, forward: false) == 3 * pitch,
                     "点滚动轨道后应对齐整行，前后两页保留一行重叠")
        navigate(1, to: 0)
        navigate(Int(viewport.documentVisibleRect.height / pitch) * 2, to: pitch)
        navigate(words.count - 2, to: end - pitch)
        navigate(words.count - 1, to: end)
        show(4)
        precondition(bar.isHidden || bar.superview == nil, "候选不足一屏时应隐藏滚动条")

        guard !CandidateMotion.reduceMotion else { return }
        // Open the last, incomplete row. Its on-screen Y differs from both
        // the document coordinate and the final position during the reveal.
        panel.show(words: words.suffix(1), at: caret, clientLevel: 0, target: .trial(editor),
                   settings: settings, onToggleGrid: {}) { _ in }
        var hovered: [Int] = [], picked: [Int] = []
        panel.show(words: words[...], at: caret, clientLevel: 0, target: .trial(editor),
                   settings: settings, expandedColumns: 2, selectedSlot: words.count - 1,
                   onHover: { hovered.append($0) }, onToggleGrid: {}) { picked.append($0) }
        CATransaction.flush()
        let lastButton = grid.subviews.first(where: { $0.tag == words.count - 1 })
        var visibleCell: CGRect?
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.006))
            guard let root = surface.layer?.presentation(), let last = lastButton?.layer?.presentation() else { continue }
            let cell = last.convert(last.bounds, to: root)
            if root.bounds.maxY >= cell.maxY + pitch + 2 && root.bounds.minY <= cell.minY {
                visibleCell = cell
                break
            }
        }
        guard let cell = visibleCell else { preconditionFailure("末页的最后两行应在展开时可见") }
        func pointer(_ type: NSEvent.EventType, y: CGFloat) -> NSEvent {
            let location = surface.convert(NSPoint(x: cell.minX + 12, y: y), to: nil)
            return NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                                      clickCount: type == .mouseMoved ? 0 : 1, pressure: 1)!
        }
        panel.sendEvent(pointer(.mouseMoved, y: cell.maxY + 3))
        precondition(hovered.isEmpty, "动画中的行间空白不能触发选词")
        panel.sendEvent(pointer(.mouseMoved, y: cell.midY + pitch))
        precondition(hovered == [words.count - 3], "滚动后应按动画中的可见行悬停")
        let press = pointer(.leftMouseDown, y: cell.midY)
        NSApp.postEvent(pointer(.leftMouseUp, y: cell.midY), atStart: true)
        panel.sendEvent(press)
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
            panel.sendEvent(release)
        }
        precondition(picked == [words.count - 1], "动画中点击末页最后一项不能误选其他行")
    }

    static func testCaretTracking(_ panel: CandidateWindow, at caret: NSRect,
                                  editor: NSTextView, settings: ShortcutSettings) {
        func show(_ x: CGFloat, _ y: CGFloat = 0, count: Int = 2, client: NSTextView? = nil) {
            panel.show(words: Array(repeating: "世界", count: count)[...], at: caret.offsetBy(dx: x, dy: y),
                       clientLevel: 0, target: .trial(client ?? editor), settings: settings) { _ in }
            CATransaction.flush()
        }
        defer { panel.dismiss() }
        show(0, count: 6)
        let start = panel.frame.minX
        show(16)
        if CandidateMotion.reduceMotion {
            precondition(panel.frame.minX == start + 16)
        } else {
            precondition(panel.frame.minX == start, "输入下一个字母时，候选条不应立即跳到光标")
        }
        // The shrink completion must not put the window back at the first
        // target after another identical-width list moved the caret.
        show(32.75)
        show(32.75)
        RunLoop.main.run(until: Date().addingTimeInterval(0.32))
        // A sleeping display stops sending frames. Drive the same animation
        // clock once without bypassing the endpoint or the position checks.
        if let display = panel.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           CGDisplayIsAsleep(display.uint32Value) != 0, !CandidateMotion.reduceMotion {
            panel.advanceGeometry(at: CACurrentMediaTime())
            print("屏幕休眠，已模拟一次候选窗显示刷新。")
        }
        precondition(panel.frame.minX == start + 33, "候选条收窄后应保持在最新光标位置，实际为 \(panel.frame)，应为 \(start + 33)，可见 \(panel.isVisible)")
        show(32.75)
        precondition(panel.frame.minX == start + 33, "相同的非整数光标位置不应产生抖动")
        show(48)
        show(8, -24)
        precondition(panel.frame.minX == start + 8, "换行时不应从上一行滑过来")
        let other = NSTextView()
        show(24, -24, client: other)
        precondition(panel.frame.minX == start + 24, "换输入框时不应继续跟随旧光标")
    }

    static func testLocalSentenceSchedule(_ engine: PinyinEngine) {
        var schedule = LocalSentenceSchedule()
        let input = "nihao"
        let parts: LocalSentenceSchedule.Parts = [(input, false)]
        precondition(engine.endsOnSyllable(input) && !engine.endsOnSyllable("nihaozh"))
        precondition(schedule.interval(at: 1) == nil)
        let fast = schedule.interval(at: 1.05)
        let settled = schedule.delay(for: input, interval: nil, complete: true)
        let typing = schedule.delay(for: input, interval: fast, complete: true)
        let partial = schedule.delay(for: "nihaozh", interval: fast, complete: false)
        precondition(settled <= 24 && typing > 50 && partial > typing && partial <= 125)
        precondition(schedule.delay(for: "womenmingtianjian", interval: nil, complete: true) > settled)
        for (gap, expected) in [(83, 148), (100, 165), (125, 190)] {
            let interval = Double(gap) / 1000
            precondition(schedule.delay(for: input, interval: interval, complete: true) == expected)
            precondition(schedule.delay(for: "nihaozh", interval: interval, complete: false) == expected + 35)
        }
        // A fast keystroke followed by a slower one is still continuous typing.
        var clock: TimeInterval = 2
        precondition(schedule.interval(at: clock) == nil)
        let gaps = [83, 143, 60, 140, 100, 125, 83]
        for (gap, next) in zip(gaps, gaps.dropFirst()) {
            clock += Double(gap) / 1000
            let interval = schedule.interval(at: clock)
            let full = schedule.delay(for: input, interval: interval, complete: true)
            let unfinished = schedule.delay(for: "nihaozh", interval: interval, complete: false)
            precondition(full > next && full <= 220)
            precondition(unfinished > full && unfinished <= 245)
        }
        var boundary = LocalSentenceSchedule()
        precondition(boundary.interval(at: 0) == nil)
        let continuous = boundary.interval(at: 0.219)
        precondition(boundary.delay(for: input, interval: continuous, complete: true) == 220)
        let pause = boundary.interval(at: 0.440)
        precondition(pause == nil && boundary.delay(for: input, interval: pause, complete: true) == settled)
        let resumed = boundary.interval(at: 0.490)
        precondition(abs(boundary.delay(for: input, interval: resumed, complete: false) - partial) <= 1)
        schedule.remember(input, context: "早上", parts: parts, result: "你好")
        precondition(schedule.delay(for: input, interval: 0.125, complete: true) == 8)
        precondition(schedule.cached(input, context: "早上", parts: parts) == "你好")
        precondition(schedule.cached(input, context: "晚上", parts: parts) == nil)
        precondition(schedule.cached(input, context: "早上", parts: [(input, true)]) == nil)
        for index in 0..<8 {
            schedule.remember(input, context: String(index), parts: parts, result: "你好")
        }
        precondition(schedule.cached(input, context: "早上", parts: parts) == nil)
    }

    static func testCandidateManagement(panel: CandidateWindow, editor: TrialTextView, button: NSButton,
                                        store: PinyinLexicon) throws {
        let word = PinyinWord(text: "你好", code: "nihao")
        func menu() -> NSMenu? {
            // Right clicks target the presentation frame, not a future position.
            panel.contentView?.layoutSubtreeIfNeeded()
            let point = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            return panel.candidateMenu(at: button.convert(point, to: nil))
        }
        func perform(_ title: String, from source: NSMenu? = nil) {
            guard let item = (source ?? menu())?.item(withTitle: title), item.isEnabled, let action = item.action else {
                preconditionFailure("缺少候选菜单操作 \(title)")
            }
            precondition(NSApp.sendAction(action, to: item.target, from: item))
            precondition(editor.hasMarkedText() && editor.string == "nihao")
        }
        guard let original = menu() else { preconditionFailure("未提供候选菜单") }
        precondition(original.items.first?.title.contains("万象拼音") == true &&
                     original.items.contains { $0.title.contains("nihao") })
        final class SecureField: NSSecureTextField, NSTextViewDelegate {}
        let secure = SecureField(frame: .zero)
        let previous = editor.delegate
        editor.delegate = secure
        precondition(menu() == nil)
        perform("加入个人词库并置顶", from: original)
        editor.delegate = previous
        withExtendedLifetime(secure) {}
        var current = try store.candidateRecord(word)
        precondition(current.uses == nil)
        perform("加入个人词库并置顶")
        perform("加入个人词库并提高权重", from: original)
        current = try store.candidateRecord(word)
        precondition(current.pinned && current.uses == 0, "旧菜单不能改变新候选的权重")
        perform("提高权重")
        current = try store.candidateRecord(word)
        precondition(current.uses == 1)
        perform("降低权重")
        perform("忘记这个个人词")
        current = try store.candidateRecord(word)
        precondition(!current.pinned && current.uses == nil)
        perform("撤销对「你好」的修改")
        current = try store.candidateRecord(word)
        precondition(current.pinned && current.uses == 0)
        perform("取消置顶")
        perform("忘记这个个人词")

        let other = PinyinWord(text: "启明", code: "qiming")
        try store.upsertPersonalWord(code: "qiming", term: "起名", uses: 50)
        let change = try store.editCandidate(store.candidateRecord(other), .pin)
        let preferred = try store.matchingPersonalWords(for: "qiming", fuzzyMask: 0, limit: 1)
        precondition(preferred == [other], "置顶应优先于同音高频词")
        try store.upsertPersonalWord(code: "qiming", term: "启明", uses: 5)
        do {
            try store.undoCandidateEdit(change)
            preconditionFailure("撤销不能覆盖其他入口的修改")
        } catch is PinyinDataError {}
        try store.deletePersonalWord(code: "qiming", term: "启明")
        let fresh = try store.candidateRecord(other)
        precondition(!fresh.pinned && fresh.uses == nil)
        try store.deletePersonalWord(code: "qiming", term: "起名")
    }

    #if AIME_CANDIDATE_AUDIT
    // This measures Core Animation presentation layers in a real NSPanel,
    // not hardware display latency or pixel contrast on the desktop.
    static func auditStrip(editor: TrialTextView, settings: ShortcutSettings) {
        guard !CandidateMotion.reduceMotion, let screen = NSScreen.main else { return }
        let strip = CandidateWindow()
        let caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 1, height: 20)
        defer { strip.dismiss(); CandidateMotion.stripStyle = .readable }
        for style: CandidateMotion.StripStyle in [.baseline, .readable, .textFirst] {
            CandidateMotion.stripStyle = style
            var text = [Double](), surfaces = [Double]()
            for _ in 0..<12 {
                strip.dismiss()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                let start = CACurrentMediaTime()
                strip.show(words: ["你好", "泥好", "拟好", "你", "年"], at: caret, clientLevel: 0,
                           target: .trial(editor), settings: settings) { _ in }
                let root = strip.contentView!.layer!
                func decoration(_ layer: CALayer) -> CALayer? {
                    if layer.animation(forKey: "surface-entrance") != nil { return layer }
                    return layer.sublayers?.lazy.compactMap(decoration).first
                }
                let edge = decoration(root)
                CATransaction.flush()
                var visible: Double?, background: Double?
                while CACurrentMediaTime() - start < 0.2 && (visible == nil || background == nil) {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.002))
                    guard let sample = root.presentation() else { continue }
                    let elapsed = (CACurrentMediaTime() - start) * 1000
                    if sample.opacity >= 0.85, visible == nil { visible = elapsed }
                    if (edge?.presentation() ?? sample).opacity >= 0.85, background == nil { background = elapsed }
                }
                if let visible, let background { text.append(visible); surfaces.append(background) }
            }
            precondition(text.count == 12)
            func median(_ samples: [Double]) -> Double {
                let sorted = samples.sorted()
                return (sorted[5] + sorted[6]) / 2
            }
            print("strip audit", style, "text/surface opacity 85% ms", median(text), median(surfaces))
        }
    }
    #endif

    static func testCandidateDepth() {
        // Forward changes carry the velocity already on screen. Reversals stop
        // at the visible edge, and neither direction passes the requested width.
        let growth = CandidateMotion.Resize(from: 200, to: 350, at: 0, velocity: 0)
        let reveal = CandidateMotion.Resize(from: 200, to: 350, at: 0, velocity: 0, quickReveal: true)
        let moving = reveal.sample(at: 0.04)
        let reversal = CandidateMotion.Resize(from: moving.width, to: 125, at: 0.04,
                                               velocity: moving.velocity, quickReveal: true)
        precondition(reveal.progress(at: 0.04) > 0.6 && reveal.duration < growth.duration)
        precondition(reversal.sample(at: 0.04).velocity == 0)
        let mid = growth.sample(at: 0.075)
        let next = CandidateMotion.Resize(from: mid.width, to: 470, at: 0.075, velocity: mid.velocity)
        let shrink = CandidateMotion.Resize(from: mid.width, to: 125, at: 0.075, velocity: mid.velocity)
        precondition(abs(next.sample(at: 0.075).velocity - mid.velocity) < 0.01)
        precondition(shrink.sample(at: 0.075).velocity == 0)
        let step = CandidateMotion.Selection(from: .zero, to: CGPoint(x: 64, y: 0), at: 0, previous: nil)
        let halfway = step.motion.sample(at: 0.05)
        let current = CGPoint(x: halfway.width, y: 0)
        let forward = CandidateMotion.Selection(from: current, to: CGPoint(x: 128, y: 0), at: 0.05, previous: step)
        let back = CandidateMotion.Selection(from: current, to: .zero, at: 0.05, previous: step)
        precondition(abs(forward.motion.sample(at: 0.05).velocity - halfway.velocity) < 0.01)
        precondition(back.motion.sample(at: 0.05).velocity == 0)
        let typing = CandidateMotion.Resize(following: 100, to: 112, at: 0, previous: nil)
        let partial = typing.sample(at: 0.04)
        let more = CandidateMotion.Resize(following: partial.width, to: 124, at: 0.04, previous: typing)
        let erase = CandidateMotion.Resize(following: partial.width, to: 100, at: 0.04, previous: typing)
        precondition(abs(more.sample(at: 0.04).velocity - partial.velocity) < 0.01)
        precondition(erase.sample(at: 0.04).velocity == 0)
        let strip = CGRect(x: 196, y: 218, width: 314, height: 42)
        let full = CGRect(x: 0, y: 0, width: 510, height: 260)
        let open = CandidateMotion.GridChange(from: strip, to: full, at: 1, previous: nil)
        let edge = open.bounds(at: 1.075)
        let fold = CandidateMotion.GridChange(from: edge, to: strip, at: 1.075, previous: open)
        let backEdge = fold.bounds(at: 1.132)
        let reopen = CandidateMotion.GridChange(from: backEdge, to: full, at: 1.132, previous: fold)
        precondition(open.bounds(at: 0.98) == strip && reopen.bounds(at: 1.4) == full)
        precondition(fold.motion.slope == 0 && reopen.motion.slope == 0, "反向不应带着原方向速度回跳")
        for change in [open, fold, reopen] {
            for i in 0...60 {
                let rect = change.bounds(at: change.motion.time + Double(i) / 240)
                precondition(abs(rect.maxX - full.maxX) < 0.01 && abs(rect.maxY - full.maxY) < 0.01,
                             "右侧展开及快速反向时，靠近光标的两条边应固定")
            }
        }
        for resize in [growth, reveal, reversal, next, shrink, step.motion, forward.motion, back.motion, typing, more, erase,
                       open.motion, fold.motion, reopen.motion] {
            var width = resize.start
            for i in 0...60 {
                let current = resize.sample(at: resize.time + Double(i) / 240).width
                precondition(resize.end > resize.start ? current >= width : current <= width)
                width = current
            }
            precondition(abs(width - resize.end) < 0.01)
        }

        let depth = CandidateDepth()
        let backing = CALayer()
        backing.bounds.size = CGSize(width: 360, height: 38)
        depth.install(on: backing)
        backing.addSublayer(depth.row)
        depth.row.frame = CGRect(x: 10, y: 5, width: 60, height: 28)
        depth.select(depth.row)
        let content = CALayer()
        content.contentsScale = 2
        depth.content = content
        depth.configure(enabled: true, reduceMotion: false)
        depth.updateColors(appearance: NSAppearance(named: .darkAqua)!, flipped: false)
        let restingShadow = depth.row.shadowOpacity
        depth.layout(CGSize(width: 250, height: 38), flipped: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        depth.layoutFace(of: depth.row, fromWidth: 90)
        CATransaction.commit()
        let face = depth.row.sublayers!.first { $0.name == "candidate-key-face" }!
        let sheen = face.sublayers!.first { $0.name == "candidate-key-sheen" }!
        precondition(face.frame.minY > 0 && face.frame.maxY == depth.row.bounds.height &&
                     face.animation(forKey: "face-width") != nil, "选中块需要留出底边，并同步变宽")
        let glass = backing.sublayers!.first { $0.name == "candidate-glass" }!
        let reflection = glass.sublayers!.first { $0.name == "candidate-reflection" }!
        let point = CGPoint(x: 30, y: 20)
        depth.follow(point, overSelection: true)
        checkFlatLayers(backing, glass, content, depth.row)
        precondition(reflection.position == point && reflection.opacity == 1)
        precondition(sheen.opacity == 1 && face.masksToBounds && face.bounds.contains(sheen.position),
                     "悬停光泽应限制在选中块内")
        let beam = glass.sublayers!.first { $0.name == "candidate-progress" }!
        let rail = depth.row.sublayers!.first { $0.name == "candidate-light-rail" }!
        precondition(rail.bounds.width == depth.row.bounds.width && rail.animation(forKey: "rail-width") != nil)
        depth.setProcessing(true)
        let sweep = beam.animation(forKey: "sweep")
        depth.setProcessing(true)
        precondition(sweep != nil && sweep === beam.animation(forKey: "sweep"), "刷新候选不应重启整句建议光束")
        depth.setProcessing(false, fade: true)
        precondition(beam.animation(forKey: "sweep") == nil && beam.animation(forKey: "fade") != nil && beam.opacity == 0)
        depth.setProcessing(false)
        precondition(beam.animationKeys()?.isEmpty != false, "关闭时应移除光束动画")
        let previousX = sheen.position.x
        depth.follow(CGPoint(x: 45, y: 20), overSelection: true)
        precondition(sheen.position.x > previousX, "选中块上的局部光泽应跟随指针")
        depth.follow(point, overSelection: true)
        precondition(depth.row.transform.m11 > 1 && depth.row.transform.m42 > 0)
        depth.configure(enabled: true, reduceMotion: false, keepPointer: true)
        precondition(reflection.position == point && reflection.opacity == 1, "连续听写更新应保留指针高光")
        let other = CGPoint(x: 225, y: 8)
        depth.follow(other, overSelection: false)
        checkFlatLayers(backing, glass, content, depth.row)
        precondition(reflection.position == other && reflection.opacity == 1 && sheen.opacity == 0 &&
                     CATransform3DIsIdentity(depth.row.transform),
                     "高光应跟随指针，移开选中项时应还原选中块")
        depth.follow(CGPoint(x: 295, y: 20), overSelection: false)
        precondition(CATransform3DIsIdentity(glass.transform) && reflection.opacity == 0, "透明余量不应响应鼠标")
        depth.follow(point, overSelection: true, pressed: true)
        checkFlatLayers(backing, glass, content, depth.row)
        precondition(depth.row.transform.m11 < 1 && depth.row.transform.m42 < 0 && depth.row.shadowOpacity < 0.5)
        depth.release()
        precondition(depth.row.shadowOpacity == restingShadow, "松开后选中词的阴影应恢复初始深度")
        precondition(CATransform3DIsIdentity(depth.row.transform) && reflection.opacity == 0, "拖出松手不应残留按压效果")
        depth.follow(point, overSelection: true)
        depth.setProcessing(true)
        depth.motionChanged(reduceMotion: true)
        precondition(beam.animationKeys()?.isEmpty != false && beam.opacity == 1 && rail.animationKeys()?.isEmpty != false,
                     "减少动态效果应保留静态进度提示")
        depth.setProcessing(false)
        depth.follow(point, overSelection: true)
        checkFlatLayers(backing, glass, content, depth.row)
        precondition(CATransform3DIsIdentity(depth.row.transform) && reflection.opacity == 0 && sheen.opacity == 0,
                     "减少动态效果应即时停止跟随")
        precondition(depth.row.animation(forKey: "transform") == nil && face.animation(forKey: "face-width") == nil)
        checkSkinMotion()
    }

    static func checkSkinMotion() {
        let original = CandidateTheme.current
        defer { CandidateTheme.current = original }
        let panel = CandidatePopoverView(frame: NSRect(x: 0, y: 0, width: 413, height: 42))
        let depth = panel.depth
        let glass = panel.layer!.sublayers!.first { $0.name == "candidate-glass" }!
        let trim = glass.sublayers!.first { $0.name == "candidate-trim" } as! CAReplicatorLayer
        for (pill, flipped) in [(depth.row, false), (depth.grid, true)] {
            depth.select(pill)
            for appearance in [NSAppearance.Name.darkAqua, .aqua] {
                for theme in CandidateTheme.allCases {
                    CandidateTheme.current = theme
                    depth.updateColors(appearance: NSAppearance(named: appearance)!, flipped: flipped)
                    depth.motionChanged(reduceMotion: false)
                    depth.layout(CGSize(width: 413, height: 42), flipped: flipped)
                    precondition(trim.isHidden == (theme == .graphite || appearance == .aqua ||
                                                   NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast))
                    precondition(trim.bounds.width * CGFloat(trim.instanceCount) >= glass.bounds.width && trim.bounds.height <= 7)
                    pill.bounds.size = CGSize(width: 74, height: 30)
                    depth.layoutFace(of: pill, fromWidth: 46)
                    depth.illuminateSelection(towardRight: !flipped)
                    if theme == .graphite {
                        precondition(glass.borderColor?.alpha == 0, "素纸淡墨只保留外框")
                        let rail = pill.sublayers!.first { $0.name == "candidate-light-rail" }!
                        let face = pill.sublayers!.first { $0.name == "candidate-key-face" }!
                        precondition(face.frame.midY == pill.bounds.midY, "素纸淡墨的按键底色应相对按钮居中")
                        precondition(rail.isHidden && rail.animationKeys()?.isEmpty != false)
                        precondition(face.animation(forKey: "face-width")?.preferredFrameRateRange == CandidateMotion.frameRate)
                        let start = CGRect(x: 8, y: 6, width: 74, height: 30)
                        panel.updateSelectionPill(at: start, expanded: flipped, animated: false)
                        panel.updateSelectionPill(at: start.offsetBy(dx: 90, dy: 0), expanded: flipped, animated: true)
                        if !CandidateMotion.reduceMotion {
                            precondition(pill.animation(forKey: "pill-move")?.preferredFrameRateRange == CandidateMotion.frameRate)
                        }
                        depth.follow(CGPoint(x: 110, y: 18), overSelection: true)
                        precondition(pill.transform.m11 > 1 && pill.shadowOpacity == 0)
                        depth.motionChanged(reduceMotion: true)
                        precondition(pill.animation(forKey: "pill-move") == nil && CATransform3DIsIdentity(pill.transform))
                        continue
                    }
                    let rail = pill.sublayers!.first { $0.animation(forKey: "rail-glow") != nil }!
                    precondition(rail.animation(forKey: "rail-width") != nil)
                    if theme == .ice {
                        precondition(abs(rail.frame.midY - (flipped ? pill.bounds.height : 0)) < 1)
                        precondition((rail.shadowOpacity > 0) == (appearance == .darkAqua))
                    }
                    depth.motionChanged(reduceMotion: true)
                    depth.illuminateSelection(towardRight: flipped)
                    precondition(rail.animationKeys()?.isEmpty != false, "减少动态效果应立即停止皮肤动画")
                }
            }
        }
    }

    static func testEnglishAppendWithoutLength(database: URL) throws {
        let client = MockSystemClient()
        client.requiresExactReadsWithoutLength = true
        let counter = EnglishInputCounter()
        let stats = UsageStatistics(databaseURL: database)
        let target = CompositionTarget.system(client)
        var inserted: [NSRange] = []
        counter.didInsert = { _, range, _ in inserted.append(range) }
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                   context: nil, characters: "l", charactersIgnoringModifiers: "l", isARepeat: false,
                                   keyCode: UInt16(kVK_ANSI_L))!
        for prefix in ["", "gongshi🙂"] {
            client.reset(prefix)
            counter.expect(key, in: target, statistics: stats)
            client.insertText("l", replacementRange: client.selection)
            counter.finish()
        }
        client.reset("all", caret: 1)
        counter.expect(key, in: target, statistics: stats)
        client.selection.location += 1 // Vim moves over an existing l.
        counter.finish()
        client.reset("gongshi")
        counter.expect(key, in: target, statistics: stats)
        client.reset("changedl") // Same final caret and letter, different preceding text.
        counter.finish()
        client.reset("stale")
        counter.expect(key, in: target, statistics: stats)
        let reads = CompositionTarget.KeyReads(target)
        counter.finish(using: reads) // Host hasn't reported a moved caret yet.
        client.reset("stalel")
        precondition(reads.selection(in: target).location == 6, "上一键未确认时本键应重新读取光标")
        let expected = [NSRange(location: 0, length: 1), NSRange(location: "gongshi🙂".utf16.count, length: 1)]
        precondition(inserted == expected, "未知长度的宿主应只记录核实的文末追加，实际范围为 \(inserted)")
        let days = try stats.days()
        precondition(days.first?.characters == expected.count)
    }

    #if AIME_CANDIDATE_AUDIT
    static func testEditHints(_ engine: PinyinEngine) {
        defer { engine.endEdits() }
        let input = "jiaose"
        let words = engine.menu(for: input, context: "").words
        let labels = engine.annotations(for: 0..<5)
        precondition(words.count > 5 && labels.contains("jué sè") && labels.contains(nil))
        _ = engine.menu(for: input + "n", context: "")
        let before = engine.resolvedHintRows
        precondition(engine.menu(for: input, context: "").words == words)
        precondition(engine.annotations(for: 0..<5) == labels && engine.resolvedHintRows == before,
                     "退格应复用首屏注音和已查过的空值")
        let all = engine.candidateAnnotations
        precondition(engine.resolvedHintRows == before + words.count - labels.count,
                     "翻页只应补查未显示行")
        _ = engine.menu(for: input, context: "", expanding: true)
        _ = engine.candidateAnnotations
        let expanded = engine.resolvedHintRows
        precondition(engine.menu(for: input, context: "").words == words && engine.candidateAnnotations == all
                     && engine.resolvedHintRows == expanded, "展开不能覆盖退格快照")
        _ = engine.menu(for: input, context: "新上下文")
        _ = engine.annotations(for: 0..<5)
        precondition(engine.resolvedHintRows == expanded + 5, "上下文改变后应重新检查注音")
        engine.endEdits()
        _ = engine.candidateAnnotations
    }
    #endif

    static func testIMKKeyReads() {
        let client = MockSystemClient(), other = MockSystemClient()
        let target = CompositionTarget.system(client)
        client.reset("你好")
        let reads = CompositionTarget.KeyReads(target)
        let terminal = TerminalFocus.probeGrid(client, cells: [], allowUnconfirmedPTY: true,
                                                marked: { reads.marked(in: target) },
                                                selected: { reads.selection(in: target) })
        precondition(terminal == false)
        precondition(target.anchor(using: reads)?.before == "你好")
        precondition(client.selectionReads == 1 && client.markedReads == 1, "终端探测和中文首键应共用一次选区与标记")
        precondition(reads.selection(in: .system(other)).location == 0 && other.selectionReads == 1)
        target.mark("n", caret: 1)
        precondition(reads.selection(in: target).location == 3 && reads.marked(in: target).length == 1)
        target.insert("呢")
        let nested = CompositionTarget.KeyReads(target)
        client.onNextSelectionRead = { CompositionTarget.KeyReads.invalidate() }
        precondition(nested.selection(in: target).location == 3)
        client.reset("重入")
        precondition(nested.selection(in: target).location == 2, "重入时原按键的同步查询结果失效")
        let invalid = CompositionTarget.KeyReads(target)
        client.selection.location = NSNotFound
        precondition(invalid.selection(in: target).location == NSNotFound)
        client.reset("新")
        precondition(invalid.selection(in: target).location == 1, "无效选区不能遮蔽后续有效值")
        let start = "前🧪".utf16.count
        client.rangeCaret = NSRect(x: 250, y: 330, width: 1, height: 18)
        precondition(target.placement(caret: 2, documentStart: start).0 == client.rangeCaret &&
                     client.lastRectRange == NSRange(location: start + 2, length: 0))
        client.lastRectRange = nil
        client.screenCaret = NSRect(x: 100, y: 220, width: 1, height: 18)
        precondition(target.placement(caret: 2, documentStart: start).0 == client.screenCaret && client.lastRectRange == nil)
        client.screenCaret = nil
        client.onNextPlacementRead = { CompositionTarget.KeyReads.invalidate() }
        _ = target.placement(caret: 2, documentStart: start)
        _ = target.placement(caret: 2, documentStart: NSNotFound - 1)
        precondition(client.lastRectRange == nil, "切换输入框或位置溢出后不能沿用旧光标")
        mockSecureInput.withLock { $0 = true }
        defer { mockSecureInput.withLock { $0 = false } }
        _ = target.placement(caret: 2, documentStart: start)
        precondition(client.lastRectRange == nil)
        precondition(target.anchor(using: invalid) == nil, "安全输入不得复用此前的宿主数据")
    }

    static func testIMKContextReads() {
        let client = MockSystemClient()
        let target = CompositionTarget.system(client)
        client.reset("")
        precondition(target.context(around: NSRange(location: 0, length: 0)) == ("", ""))
        precondition(client.lengthReads == 0 && client.contextReads.count == 1, "明确空文档只需一次范围读取")
        client.reset("开头📖", caret: 0)
        precondition(target.context(around: client.selection) == ("", "开头📖") && client.lengthReads == 0)
        client.requiresExactReadsWithoutLength = true
        precondition(target.context(around: client.selection) == ("", "开头📖"), "拒绝越界的宿主也能在开头读取短后文")
        client.requiresExactReadsWithoutLength = false
        client.contextReads.removeAll()
        let left = "🧪前", right = "后📖"
        let caret = NSRange(location: left.utf16.count, length: 0)
        client.reset(left + right, caret: caret.location)
        precondition(target.context(around: caret) == (left, right))
        precondition(client.contextReads == [NSRange(location: 0, length: (left + right).utf16.count)])
        client.clampAtCaret = true
        client.contextReads.removeAll()
        precondition(target.context(around: caret) == (left, right), "分段返回的宿主应能分别读取两侧上下文")
        precondition(client.contextReads.count == 2, "已返回完整前文时，只需补读后文")
        client.clampAtCaret = false
        client.contextReads.removeAll()
        client.reset(left + "选择" + right)
        let selected = NSRange(location: caret.location, length: 2)
        precondition(target.context(around: selected) == (left, right))
        precondition(client.contextReads.allSatisfy { NSIntersectionRange($0, selected).length == 0 })
        client.requiresExactReadsWithoutLength = true
        for suffix in ["", "。", "📖", "后📖", "明天再见", "明天再见。", "明天再见📖",
                       String(repeating: "字", count: 127), String(repeating: "字", count: 255)] {
            client.reset(left + suffix, caret: caret.location)
            client.contextReads.removeAll()
            precondition(target.context(around: caret) == (left, suffix), "严格范围宿主的短后文读取错误")
            precondition(client.contextReads.count <= 13)
            if suffix.utf16.count <= 1 {
                precondition(client.contextReads.count <= 4, "已确定后文不足两字，不应继续探测大范围")
            }
        }
        client.requiresExactReadsWithoutLength = false
        client.reset(left + right, caret: caret.location)
        client.onNextTextRead = { mockSecureInput.withLock { $0 = true } }
        precondition(target.anchor() == nil, "读取期间进入安全输入，不能保留正文或继续请求")
        mockSecureInput.withLock { $0 = false }
        client.onNextTextRead = {
            CompositionTarget.KeyReads.invalidate()
            client.reset("新输入框")
        }
        precondition(target.anchor() == nil, "重入后不能将旧位置与新输入框的文字拼成上下文")
        client.reset("前ni")
        client.contextReads.removeAll()
        client.onNextTextRead = {
            CompositionTarget.KeyReads.invalidate()
            client.reset("新输入框")
        }
        precondition(target.anchor(composing: true, markedText: "ni", caret: 2) == nil
                     && client.contextReads.count == 1, "核对行内拼音时切换焦点，应立即放弃旧位置")
        client.contextReads.removeAll()
        client.onNextLengthRead = { mockSecureInput.withLock { $0 = true } }
        defer { mockSecureInput.withLock { $0 = false } }
        precondition(target.context(around: caret) == ("", "") && client.contextReads.isEmpty)
        precondition(target.anchor() == nil && client.contextReads.isEmpty)
    }

    static func testTerminalEditLine() throws {
        for prefix in ["", "du -sh ", "echo \"", "echo '🧪e\u{301} "] {
            let suffix = prefix.hasSuffix("\"") ? "\" tail" : prefix.contains("'") ? "'" : ""
            let typed = "lansedafeiyu"
            let line = TerminalEditLine(left: prefix + typed, right: suffix)!
            let source = try line.source(.precedingSentence)
            precondition(source.original == typed && source.selection.location == line.left.utf16.count)
            precondition(source.range == NSRange(location: prefix.utf16.count, length: typed.utf16.count))
            let edit = try line.replacing(source, with: "蓝色大肥鱼")
            precondition(edit.line.left == prefix + "蓝色大肥鱼" && edit.line.right == suffix)
            precondition(edit.start == prefix.unicodeScalars.count && edit.count == typed.unicodeScalars.count)
            let second = try edit.line.replacing(edit.line.source(.precedingSentence), with: "蓝色大飞鱼")
            let restored = try second.line.replacing(second.line.source(.precedingSentence), with: typed)
            precondition(restored.line == line)
            precondition((try? edit.line.replacing(source, with: "旧结果")) == nil)
            if prefix == "du -sh " { precondition((try? line.source(.paragraph)) == nil) }
        }
        let phrase = TerminalEditLine(left: "echo \"我们今天", right: "去公园吗？\" keep")!
        let quoted = try phrase.source(.paragraph)
        precondition(quoted.original == "我们今天去公园吗？")
        let translated = try phrase.replacing(quoted, with: "Shall we go to the park today?")
        precondition(translated.line.left == "echo \"Shall we go to the park today?" && translated.line.right == "\" keep")
        let english = TerminalEditLine(left: "I'm glad you're here!", right: "")!
        let prose = try english.source(.paragraph)
        precondition(prose.original == english.left)
        let shortened = try english.replacing(prose, with: "We're here!")
        precondition(shortened.line.left == "We're here!")
        let contractions = TerminalEditLine(left: "I'm here. You're here", right: " too.")!
        let sentenceWithApostrophe = try contractions.source(.sentence)
        let edited = try contractions.replacing(sentenceWithApostrophe, with: "We're here too.")
        precondition(edited.line.left == "I'm here. We're here too.")
        let singleQuoted = TerminalEditLine(left: "echo 'hello", right: "'")!
        let argument = try singleQuoted.source(.precedingSentence)
        precondition((try? singleQuoted.replacing(argument, with: "We're here")) == nil)
        let sentence = try TerminalEditLine(left: "上一句。今天", right: "去公园。下一句。")!.source(.sentence)
        precondition(sentence.original == "今天去公园。")
        let accent = TerminalEditLine(left: "cafe\u{301}", right: " end")!
        let old = try accent.source(.precedingSentence)
        let replacement = try accent.replacing(old, with: "咖啡")
        precondition(replacement.count == 5 && replacement.line.right == " end")
        let normalized = TerminalEditLine(left: "café", right: " end")!
        precondition(normalized != accent)
        let moved = TerminalEditLine(left: "", right: accent.left + accent.right)!
        precondition((try? moved.replacing(old, with: "新")) == nil)
        let forged = PolishSource(selection: old.selection, range: old.range, original: "café")
        precondition((try? accent.replacing(forged, with: "新")) == nil)
        for (left, right) in [("echo --to", "ken value"), ("lansedafeiyu", " --password value"),
                              ("zip -P\"example", "\""), ("zip -pvalue", ""), ("example --pass", "\"word\""),
                              ("echo ", "https://example.com"), ("echo", "\nnext"), ("a\t", "b"),
                              ("echo ", "\u{1b}"), ("a", "\u{2028}"), ("a", String(repeating: "中", count: 654))] {
            precondition(TerminalEditLine(left: left, right: right) == nil)
        }
        for unsafe in ["", " ", "a\nb", "a\rb", "a\u{1b}", "a;b", "a&&b", "a|b", "a>b", "$(a)",
                       "`a`", "a\\b", "a\"b", "!!", "*.txt", "rm -fr", String(repeating: "中", count: 654)] {
            precondition((try? phrase.replacing(quoted, with: unsafe)) == nil)
        }
        print("终端动作的可编辑行、句段、换词恢复、Unicode 偏移和危险输入拦截检查通过。")
    }

    static func testIMKSentenceWithoutLength() async throws {
        let client = MockSystemClient()
        client.requiresExactReadsWithoutLength = true
        let target = CompositionTarget.system(client)
        let prefix = "🧪前段。\n已确认。"
        let word = "幂等"
        let replacement = "idempotent"
        let range = NSRange(location: prefix.utf16.count, length: word.utf16.count)
        for suffix in ["\n后段。", ""] {
            let text = prefix + word + suffix
            client.reset(text, caret: NSMaxRange(range))
            let source = try target.actionSource(.sentence)
            precondition(source.range == range && source.original == word, "无选区时取错了光标所在句")
            let writes = client.insertions
            try await target.replace(source, with: replacement)
            precondition(client.text == prefix + replacement + suffix && client.insertions == writes + 1,
                         "未能在未知文档长度的宿主中仅替换当前句")
        }

        client.reset(prefix + word + "操作。")
        client.selection = range
        let selected = try target.actionSource(.sentence)
        precondition(selected.range == range && selected.original == word, "选区应优先于整句")
        let writes = client.insertions
        client.text = prefix + "撤销操作。"
        do {
            try await target.replace(selected, with: replacement)
            preconditionFailure("原文改变后仍接受了旧译文")
        } catch {
            precondition(client.text == prefix + "撤销操作。" && client.insertions == writes)
        }
        let longSentence = String(repeating: "长", count: 70_000)
        client.reset(longSentence, caret: 0)
        if let source = try? target.actionSource(.sentence) {
            precondition(source.original == longSentence, "未找到句末时误把读取上限当成文末")
        }
        client.requiresExactReadsWithoutLength = false
        client.reportsZeroLength = true
        client.reset(prefix + word)
        let clamped = try target.actionSource(.sentence)
        do {
            try await target.replace(clamped, with: replacement)
            preconditionFailure("长度为零且截短读取的宿主不能盲目按范围替换")
        } catch {
            precondition(client.text == prefix + word && client.insertions == writes)
        }
        client.selection = range
        let live = try target.actionSource(.sentence)
        client.afterNextInsertion = {
            client.contextReads.removeAll()
            mockSecureInput.withLock { $0 = true }
        }
        defer { mockSecureInput.withLock { $0 = false } }
        do {
            try await target.replace(live, with: replacement)
            preconditionFailure("确认替换时进入安全输入，应停止读取")
        } catch {
            precondition(client.insertions == writes + 1 && client.contextReads.isEmpty,
                         "校验或超时日志不得重读安全输入框")
        }
        print("IMK 未提供文档长度时，段中和文末取句、单次替换及旧结果作废检查通过。")
    }

    static func testInlineDraft(resources: URL, temp: URL) async throws {
        let db = temp.appendingPathComponent("draft.sqlite3")
        let store = try PinyinLexicon(url: db)
        try store.setPredictionEnabled(true)
        try store.setInlinePredictionEnabled(true)
        try store.setContinuousPredictionEnabled(false)
        try store.setFollowupCorrectionEnabled(false)
        let words = [("chuangqian", "床前"), ("mingyue", "明月"), ("guang", "光"), ("liang", "亮")]
        for (code, word) in words { try store.upsertPersonalWord(code: code, term: word, uses: 99) }
        let engine = PinyinEngine(resources: resources, userDirectory: temp.appendingPathComponent("rime"), databaseURL: db)
        let ai = AISettings(databaseURL: db)
        let shortcuts = ShortcutSettings(databaseURL: db)
        let composition = PinyinComposition(engine: engine, settings: shortcuts,
                                            aiSettings: ai, service: AIService(settings: ai))
        defer { composition.reset(); TemporaryPrivacyMode.enabled = false }
        let client = MockSystemClient(), screen = NSScreen.screens[0].visibleFrame
        let target = CompositionTarget.system(client)
        let caret = NSRect(x: screen.midX, y: screen.midY, width: 1, height: 20)
        client.rangeCaret = caret
        var preview: InlinePredictionPanel? {
            NSApp.windows.compactMap { $0 as? InlinePredictionPanel }.first(where: \.isVisible)
        }
        func send(_ key: Int, _ text: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                        windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                        isARepeat: false, keyCode: UInt16(key))!
            return composition.handle(event, client: target)
        }
        func commit(_ indices: [Int]) {
            for i in indices {
                let (code, word) = words[i]
                for c in code { precondition(send(letterKeys[Int(c.asciiValue! - 97)], String(c))) }
                precondition(composition.words.first == word, "预测前的选词错误：\(composition.words)")
                precondition(send(kVK_Space, " ") && client.text.hasSuffix(word))
            }
        }
        let poem = "床前明月光", answer = "，疑是地上霜"
        let markers = "\u{200B}\u{200B}\u{200B}"
        func fieldEnd(_ tail: String, count: Int = 10, editorKit: Bool = true) -> Int? {
            let field = (poem + tail) as NSString
            return CompositionTarget.inlineFieldEnd(at: 5, count: count, classes: editorKit ? ["editor-kit-container"] : []) {
                NSMaxRange($0) <= field.length ? field.substring(with: $0) as NSString : nil
            }
        }
        precondition(fieldEnd("", count: 5, editorKit: false) == 5)
        precondition(fieldEnd(markers) == 8 && fieldEnd(markers, editorKit: false) == nil)
        for suffix in [" ", "\n", "后", "📖", "\u{200B}"] {
            precondition(fieldEnd(suffix + markers, count: 10 + suffix.utf16.count) == nil)
            precondition(fieldEnd(suffix, count: 5 + suffix.utf16.count) == nil)
        }
        precondition(fieldEnd("\u{200B}\n\u{200B}\n\u{200B}") == nil && fieldEnd("     ") == nil)
        func expect(_ text: String, line: Int = #line) async throws {
            let limit = ContinuousClock.now + .seconds(5)
            while preview == nil && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
            precondition(preview?.preview.stringValue == text && !target.hasMarkedText,
                         "第 \(line) 行「\(client.text)」预测错误：\(composition.words)")
        }
        func trigger() -> Bool { send(kVK_Tab, "\u{19}", .shift) }
        for opaque in [false, true] {
            composition.reset()
            client.reset()
            client.screenCaret = opaque ? caret : nil
            client.reportsOffsetsWithScreenCaret = true
            commit([0, 1, 2])
            try await Task.sleep(for: .milliseconds(380))
            precondition(preview == nil && composition.words.isEmpty && !send(kVK_Tab, "\t"))
            // Ordinary Tab leaves this client. Rebuild an unreadable draft before testing the shortcut.
            if opaque { client.reset(); commit([0, 1, 2]) }
            precondition(trigger())
            try await expect(answer)
            let insertions = client.insertions
            precondition(send(kVK_Tab, "\t"))
            try await Task.sleep(for: .milliseconds(80))
            precondition(client.text == poem + answer && client.insertions == insertions + 1 && preview == nil)
            composition.end(client: target, commit: false)
            client.reset("白日依山尽")
            try await Task.sleep(for: .milliseconds(100))
            precondition(preview == nil)
            precondition(trigger())
            if opaque {
                try await Task.sleep(for: .milliseconds(130))
                precondition(preview == nil && !send(kVK_Tab, "\t"), "不能用上一输入框的草稿")
            } else {
                try await expect("，黄河入海流")
                precondition(send(kVK_Escape, "\u{1b}") && preview == nil)
            }
        }
        client.screenCaret = nil
        client.reset("请输入验码登录", caret: 4)
        precondition(trigger())
        try await expect("证")
        precondition(client.text == "请输入验码登录" && send(kVK_Tab, "\t"))
        try await Task.sleep(for: .milliseconds(60))
        precondition(client.text == "请输入验证码登录" && client.selection.location == 5)
        let gap = poem + "，地上霜。"
        client.reset(gap, caret: 6)
        let initial = client.insertions
        precondition(!send(kVK_Tab, "\t", [.shift, .command]) && !send(kVK_Tab, "\t"))
        precondition(trigger())
        try await expect("疑是")
        precondition(preview!.frame.maxY < caret.minY && client.insertions == initial && client.text == gap)
        precondition(send(kVK_Tab, "\t"))
        try await Task.sleep(for: .milliseconds(60))
        precondition(client.text == poem + answer + "。" && client.insertions == initial + 1 && client.selection.location == 8)
        for edit in ["光标", "前文", "后文", "选区", "滚动", "组字"] {
            client.rangeCaret = caret
            client.reset(gap, caret: 6)
            precondition(trigger())
            try await expect("疑是")
            switch edit {
            case "光标": client.selection.location -= 1
            case "前文": client.text = "窗前明月光，地上霜。"
            case "后文": client.text = poem + "，地上雪。"
            case "选区": client.selection.length = 1
            case "滚动": client.rangeCaret.origin.y += 23
            default: client.marked = NSRange(location: 6, length: 1)
            }
            precondition(!send(kVK_Tab, "\t") && preview == nil && client.insertions == initial + 1, edit)
        }
        client.reset(gap, caret: 6)
        precondition(trigger())
        try await expect("疑是")
        precondition(send(kVK_Tab, "\t"))
        client.text = poem + "，水中月。"
        try await Task.sleep(for: .milliseconds(40))
        precondition(client.insertions == initial + 1 && preview == nil, "实际写入前仍需核对后文")
        client.reset(gap, caret: 6)
        precondition(trigger() && !send(kVK_Tab, "\t"))
        try await Task.sleep(for: .milliseconds(100))
        precondition(preview == nil && client.text == gap, "请求尚未显示不能接受 Tab")
        client.selection.length = 1
        precondition(!trigger())
        client.reset()
        precondition(!trigger())
        client.reset(poem)
        mockSecureInput.withLock { $0 = true }
        precondition(!trigger())
        mockSecureInput.withLock { $0 = false }
        composition.applyInputMode(.english, client: target)
        precondition(!trigger())
        composition.applyInputMode(.chinese, client: target)
        client.screenCaret = caret
        client.reset(poem)
        client.reportsZeroLength = true
        var reason = ""
        precondition(target.inlineAnchor(in: nil, onFailure: { reason = $0 }) == nil && reason == "应用未提供文末范围",
                     "读不到长度和正文不能推断文末")
        client.reportsOffsetsWithScreenCaret = false
        precondition(target.inlineAnchor(in: nil, onFailure: { reason = $0 }) == nil && reason.contains("起始位置"))
        client.reportsOffsetsWithScreenCaret = true
        client.screenCaret = nil
        precondition(target.inlineAnchor(in: nil)?.before == poem, "明确返回空末尾范围时应确认文末")
        client.rejectsEmptyReads = true
        let clipped = target.inlineAnchor(in: nil)
        precondition(clipped?.before == poem, "只对跨过光标的请求返回截断范围时也能确认文末")
        client.inputRightEdge = -1
        precondition(InlinePredictionPanel().measure(target, at: clipped!) == nil, "不能在未知窗口里按屏幕宽度绘制")
        client.inputRightEdge = .greatestFiniteMagnitude
        client.requiresExactReadsWithoutLength = true
        precondition(target.inlineAnchor(in: nil) == nil, "读取失败不能视为文末")
        client.rejectsEmptyReads = false
        // WeChat supplies exact ranges but no document length. The first request must work at EOF.
        precondition(trigger())
        try await expect(answer)
        precondition(client.text == poem && send(kVK_Escape, "\u{1b}"))
        client.inputFont = .systemFont(ofSize: 8)
        let inferred = target.inlineAnchor(in: nil)!
        precondition(inferred.probedEnd && inferred.before == poem)
        precondition(InlinePredictionPanel().measure(target, at: inferred)?.caret == caret)
        client.inputFont = nil
        let other = MockSystemClient()
        other.requiresExactReadsWithoutLength = true
        other.reset("白日依山尽")
        precondition(CompositionTarget.system(other).inlineAnchor(in: nil)?.before == other.text,
                     "另一输入框必须独立读取当前正文")
        for suffix in [" ", "\n", "📖", "\u{200B}", "后"] {
            client.reset(poem + suffix, caret: 5)
            precondition(target.inlineAnchor(in: nil) == nil)
        }
        client.reset(poem)
        client.rejectsEmptyReads = true
        precondition(target.inlineAnchor(in: nil) == nil, "接口异常不能沿用文末判断")
        client.rejectsEmptyReads = false
        client.reset(gap, caret: 6)
        precondition(trigger())
        try await expect("疑是")
        client.text = poem + "，地上雪。"
        precondition(!send(kVK_Tab, "\t") && preview == nil, "微信类输入框也必须重新核对后文")
        client.reset(poem)
        try shortcuts.setGesture(.init(key: .backtab, gesture: .double), for: .completion)
        precondition(trigger() && preview == nil)
        try await Task.sleep(for: .milliseconds(300))
        precondition(preview == nil && composition.words.isEmpty, "双按快捷键只按一次不能触发")
        precondition(trigger() && composition.handleCompletionTab(shifted: true, in: target))
        try await expect(answer)
        precondition(send(kVK_Tab, "\t"))
        try await Task.sleep(for: .milliseconds(50))
        precondition(client.text == poem + answer)
        try shortcuts.setGesture(.init(key: .unbound, gesture: .single), for: .completion)
        precondition(!trigger() && !composition.handleCompletionTab(shifted: true, in: target))
        try shortcuts.setGesture(.init(key: .backtab, gesture: .single), for: .completion)
        client.reset(poem)
        try shortcuts.setGesture(.init(key: .shift, gesture: .double), for: .completion, slot: 1)
        func tapShift(_ code: Int) {
            for flags: NSEvent.ModifierFlags in [.shift, []] {
                let edge = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                          characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code))!
                composition.observeShift(edge, in: target)
            }
        }
        let shiftReads = (client.selectionReads, client.markedReads, client.contextReads.count)
        tapShift(kVK_Shift)
        precondition(shiftReads == (client.selectionReads, client.markedReads, client.contextReads.count))
        composition.end(client: target, commit: false)
        tapShift(kVK_RightShift)
        try await Task.sleep(for: .milliseconds(300))
        precondition(preview == nil && client.text == poem, "单按 Shift 不能跨输入会话配成双按")
        tapShift(kVK_Shift)
        tapShift(kVK_Shift)
        try await expect(answer)
        precondition(send(kVK_Escape, "\u{1b}") && client.text == poem)
        tapShift(kVK_RightShift)
        tapShift(kVK_RightShift)
        try await expect(answer)
        let beforeShiftTab = client.insertions
        precondition(send(kVK_Tab, "\t"))
        try await Task.sleep(for: .milliseconds(60))
        precondition(client.text == poem + answer && client.insertions == beforeShiftTab + 1)
        client.reset(poem)
        try shortcuts.setGesture(.init(key: .unbound, gesture: .double), for: .completion, slot: 1)
        tapShift(kVK_Shift)
        tapShift(kVK_Shift)
        try await Task.sleep(for: .milliseconds(130))
        precondition(preview == nil && client.text == poem)
        client.rejectsEmptyReads = true
        client.requiresExactReadsWithoutLength = false
        client.dropsClippedText = true
        precondition(target.inlineAnchor(in: nil)?.before == poem, "系统只转交截断后的实际范围时应重读准确范围")
        client.dropsClippedText = false
        client.dropsClippedRange = true
        precondition(target.inlineAnchor(in: nil)?.before == poem, "系统未转交截断范围时应交叉核对富文本")
        client.richText = NSAttributedString(string: "白日依山尽")
        precondition(target.inlineAnchor(in: nil) == nil, "两次读到的相同长度正文不一致时不能显示")
        client.richText = nil
        client.clampAtCaret = true
        for suffix in [" ", "\n", "📖", "后"] {
            client.reset(poem + suffix, caret: 5)
            precondition(target.inlineAnchor(in: nil) == nil, "单独读得到后文就应阻止预测")
        }
        client.clampAtCaret = false
        client.reset(poem)
        precondition(trigger())
        try await expect(answer)
        client.reset(poem + " ", caret: 5)
        precondition(!send(kVK_Tab, "\t") && client.text == poem + " ")
        client.reset(poem)
        client.rejectsEmptyReads = false
        client.dropsClippedRange = false
        client.onNextLengthRead = { CompositionTarget.KeyReads.invalidate() }
        precondition(target.inlineAnchor(in: nil) == nil, "输入会话已改变，必须丢弃旧正文")
        client.selection = NSRange(location: 4, length: 1)
        precondition(target.inlineAnchor(in: nil) == nil)
        client.reset(poem)
        precondition(trigger())
        TemporaryPrivacyMode.enabled = true
        try await Task.sleep(for: .milliseconds(120))
        precondition(!trigger() && preview == nil && target.inlineAnchor(in: nil) == nil)
        print("悬浮补全通过文中、文末、连续上屏、手动触发、焦点、选区、过期请求和隐私检查。")
    }

    static func testInlineTab() {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Tab), keyDown: true)!
        for flags: CGEventFlags in [[], .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn, [.maskShift, .maskCommand]] {
            event.flags = flags
            precondition(InlinePredictionPanel.isTab(event) == flags.isEmpty)
            precondition(InlinePredictionPanel.isTab(event, shifted: true) == (flags == .maskShift))
        }
        event.flags = .maskShift
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        precondition(!InlinePredictionPanel.isTab(event, shifted: true))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_Return))
        precondition(!InlinePredictionPanel.isTab(event, shifted: true))
    }

    static func testInlineRichText() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 120),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.center()
        let editor = NSTextView(frame: window.contentView!.bounds)
        window.contentView?.addSubview(editor)
        editor.isRichText = true
        let panel = InlinePredictionPanel()
        defer { panel.dismiss() }
        let target = CompositionTarget.trial(editor)
        let rich = NSMutableAttributedString(string: "床前明月光，地上霜。", attributes: [.font: NSFont.systemFont(ofSize: 15)])
        rich.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 24), range: NSRange(location: 6, length: 4))
        editor.textStorage!.setAttributedString(rich)
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        let original = editor.attributedString()
        let anchor = target.completionAnchor(in: nil)!
        let position = panel.measure(target, at: anchor)!
        let card = panel.previewFrame("疑是", shortcut: "Tab", at: position)!
        precondition(panel.show(at: position, frame: card, level: 0))
        precondition(!panel.frame.intersects(position.caret) && editor.attributedString() == original)
        precondition(!panel.canBecomeKey && panel.ignoresMouseEvents && !editor.hasMarkedText())
        let views = panel.contentView!.subviews
        let surface = views.compactMap { $0 as? CandidatePopoverView }.first!
        precondition(!views.contains { $0 is CandidateEmblem } && !surface.depth.row.isHidden)
        let originalTheme = CandidateTheme.current
        for theme in CandidateTheme.allCases {
            CandidateTheme.current = theme
            precondition(panel.preview.textColor == theme.selectionInk && panel.frame == card)
        }
        CandidateTheme.current = originalTheme
        let screen = NSScreen.screens.first { $0.frame.contains(position.caret.origin) }!.visibleFrame
        let text = "明天👩🏽‍💻一起讨论一下具体的实施方案和后续的时间安排。"
        for x in [screen.minX + 1, screen.midX + 0.5, screen.maxX - 2] {
            for y in [screen.minY + 1, screen.maxY - 25] {
                let caret = NSRect(x: x, y: y, width: 1, height: 20)
                let edge = InlinePredictionPanel.Placement(caret: caret, ownerWindow: nil)
                let frame = panel.previewFrame(text, shortcut: "Tab", at: edge)!
                precondition(screen.contains(frame) && !frame.intersects(caret) && frame.height > card.height)
                precondition(panel.preview.stringValue == text && panel.preview.frame.height > 30)
                precondition(y < screen.midY ? frame.minY > caret.maxY : frame.maxY < caret.minY)
                let path = (surface.layer!.mask as! CAShapeLayer).path!
                let rim = surface.layer!.sublayers!.compactMap { $0 as? CAShapeLayer }.first!
                precondition(rim.path == path, "增补号和框体应共用轮廓")
                var starts = 0, aligned = false
                path.applyWithBlock { element in
                    if element.pointee.type == .moveToPoint { starts += 1 }
                    if element.pointee.type == .addCurveToPoint {
                        let point = element.pointee.points[2]
                        if abs(frame.minX + point.x - x) < 0.01 && point.y == (y < screen.midY ? 1 : frame.height - 1) {
                            aligned = true
                        }
                    }
                }
                precondition(starts == 1 && aligned, "轮廓应连续，尖端应对准光标")
            }
        }
        precondition(panel.previewFrame("不应\n换行", shortcut: "Tab", at: position) == nil)
        precondition(panel.previewFrame("疑是", shortcut: "", at: position) == nil)
        let client = MockSystemClient()
        let glyph = NSRect(x: position.caret.minX - 14, y: screen.midY, width: 14, height: 20)
        client.reset("床前明月光")
        let last = NSRange(location: 4, length: 1)
        client.characterBounds[last] = glyph
        let targetIMK = CompositionTarget.system(client)
        let end = targetIMK.inlineAnchor(in: nil)!
        precondition(panel.measure(targetIMK, at: end)?.caret.minX == glyph.maxX)
        for width: CGFloat in [0, 1, 80] {
            client.characterBounds[last]?.size.width = width
            precondition(panel.measure(targetIMK, at: end) == nil)
        }
        print("悬浮补全通过主题切换、增补号定位、富文本、长句换行、表情、屏幕四角及光标回退检查。")
    }

    static func testIMKOfflineAssistance(resources: URL, temp: URL) async throws {
        let db = temp.appendingPathComponent("imk.sqlite3")
        let ai = AISettings(databaseURL: db)
        let engine = PinyinEngine(resources: resources, userDirectory: temp.appendingPathComponent("rime"), databaseURL: db)
        let shortcuts = ShortcutSettings(databaseURL: db)
        let service = AIService(settings: ai)
        let composition = PinyinComposition(engine: engine, settings: shortcuts,
                                            aiSettings: ai, service: service)
        defer { composition.reset() }
        let first = MockSystemClient(), second = MockSystemClient()
        let visible = NSApp.windows.filter { $0 is CandidateWindow && $0.isVisible }
        composition.preparePanel()
        precondition(NSApp.windows.allSatisfy { !($0 is CandidateWindow) || !$0.isVisible || visible.contains($0) })
        let input = "womenmingtianjian"
        // Keep the real decoder's answer distinct from the first ordinary candidate.
        try PinyinLexicon(url: db).upsertPersonalWord(code: input, term: "我门名田见", uses: 99)
        func send(_ client: MockSystemClient, _ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                       isARepeat: false, keyCode: UInt16(code))!
            return composition.handle(key, client: .system(client))
        }
        func compose(_ spelling: String, initialCaret: Int = 0, in client: MockSystemClient = first) {
            composition.reset()
            client.reset(caret: initialCaret)
            let reads = client.selectionReads
            for character in spelling {
                precondition(send(client, letterKeys[Int(character.asciiValue! - 97)], String(character)))
            }
            precondition(client.selectionReads - reads == (TemporaryPrivacyMode.enabled ? 0 : 1),
                         "快速拼写时仅首键读取一次选区，临时隐私模式不读取选区")
            precondition(client.text == spelling && client.marked.length == spelling.utf16.count)
        }
        do {
            let client = MockSystemClient(), store = try PinyinLexicon(url: db)
            defer { TemporaryPrivacyMode.enabled = false; composition.reset() }
            let pageSize = try store.candidatePageSize()
            try store.setCandidatePageSize(1)
            compose("n", in: client)
            let panel = NSApp.windows.compactMap { $0 as? CandidateWindow }.first(where: \.isPresenting)
            let stack = panel?.contentView?.subviews.first as? NSStackView
            let row = stack?.arrangedSubviews.first as? NSStackView
            precondition(row?.arrangedSubviews.count == 1 &&
                         (row?.arrangedSubviews.first as? NSButton)?.toolTip == composition.words.first,
                         "预备后缩小页数不能留下多余按钮")
            precondition(send(client, kVK_Escape, "\u{1b}") && client.text.isEmpty)
            try store.setCandidatePageSize(pageSize)
            for (keys, term) in [("fuwuuqi", "服务器"), ("shujuuku", "数据库")] {
                compose(keys, in: client)
                precondition(send(client, kVK_Space, " ") && client.text == term)
                TemporaryPrivacyMode.enabled = true
                compose(keys, in: client)
                precondition(send(client, kVK_ANSI_1, "1") && client.text == term)
                TemporaryPrivacyMode.enabled = false
            }
            PinyinLexicon.waitForBackgroundWork()
            let implicit = try store.contextChoiceCount()
            precondition(implicit == 0, "默认上屏和临时隐私模式不能训练错拼")
            for keys in ["fuwuuqi", "shujuuku"] {
                for _ in 0..<2 {
                    compose(keys, in: client)
                    precondition(send(client, kVK_ANSI_1, "1"))
                }
            }
            PinyinLexicon.waitForBackgroundWork()
            compose("duujue", in: client)
            precondition(send(client, kVK_Space, " ") && client.text == "杜绝")
            let removed = try store.clearContextChoices()
            compose("duujue", in: client)
            precondition(removed == 2 && composition.words.first != "杜绝")
            precondition(send(client, kVK_Escape, "\u{1b}") && client.text.isEmpty)
        }
        do {
            let medical = DomainOverrides(app: ["finance"], site: ["medical"])
            let disabled = DomainOverrides(app: ["finance"], site: [])
            let client = MockSystemClient()
            composition.applyDomainOverrides(medical)
            for letter in "gaomeixuezheng" {
                if letter == "x" { composition.applyDomainOverrides(disabled) }
                precondition(send(client, letterKeys[Int(letter.asciiValue! - 97)], String(letter)))
            }
            precondition(composition.words.first == "高镁血症" && engine.lexicon?.domainOverrides == medical,
                         "组字期间焦点变化不应替换当前词库")
            let domains = engine.currentSettings!.domains
            let vocabulary = DictationTerms.vocabulary(engine: engine, domains: domains)
            let terms = try engine.lexicon!.domainTerms(enabled: domains, limit: 100)
            precondition(!Set(vocabulary).isDisjoint(with: terms) && vocabulary.count <= 100)
            precondition(Set(DictationTerms.vocabulary(engine: engine, domains: [])).isDisjoint(with: terms))
            precondition(send(client, kVK_Escape, "\u{1b}"))
            composition.applyDomainOverrides(disabled)
            precondition(engine.currentSettings?.domains == [])
            composition.applyDomainOverrides(.init())
        }
        do {
            let client = MockSystemClient()
            let store = try PinyinLexicon(url: db)
            let words = try store.personalWords(), pending = try store.pendingWordCount()
            let habits = try store.predictionHabitCount()
            let stats = UsageStatistics(databaseURL: db)
            let count = try stats.days().reduce(0) { $0 + $1.characters }
            TemporaryPrivacyMode.enabled = true
            defer { TemporaryPrivacyMode.enabled = false; composition.reset() }
            client.reset("前文后文", caret: 2)
            for index in 0..<2 {
                for letter in input {
                    precondition(send(client, letterKeys[Int(letter.asciiValue! - 97)], String(letter)))
                }
                precondition(composition.words.first == "我门名田见")
                if index == 1 { TemporaryPrivacyMode.enabled = false }
                precondition(send(client, kVK_Space, " "))
            }
            precondition(client.text == "前文我门名田见我门名田见后文" && client.contextReads.isEmpty,
                         "临时隐私模式应保留普通输入与个人候选，不读取上下文")
            let newWords = try store.personalWords(), newPending = try store.pendingWordCount()
            let newHabits = try store.predictionHabitCount()
            let newCount = try stats.days().reduce(0) { $0 + $1.characters }
            precondition(words == newWords && pending == newPending && habits == newHabits && count == newCount,
                         "关闭隐私模式时仍在输入的拼音也不能参与学习、预测习惯或统计")
        }
        // The shell owns menu edits. It can be waiting on AIME while the
        // ordinary English statistics callback tries to query it over IMK.
        do {
            first.reset()
            composition.inputMode = .english
            var reads = 0
            first.onNextSelectionRead = { reads += 1 }
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                                       isARepeat: false, keyCode: UInt16(kVK_ANSI_V))!
            precondition(!composition.handle(key, client: .system(first), terminalMenuActive: true))
            try await Task.sleep(for: .milliseconds(100))
            precondition(reads == 0, "终端筛选时不能异步获取光标用于英文统计")
            precondition(!composition.handle(key, client: .system(first)) && reads == 1,
                         "离开终端菜单后应恢复普通英文统计")
            first.reset("v") // The host applied a passthrough key, not an IMK insertion.
            let selections = first.selectionReads, marks = first.markedReads, lengths = first.lengthReads
            precondition(!composition.handle(key, client: .system(first)))
            precondition(first.selectionReads == selections + 1 && first.markedReads == marks + 1 &&
                         first.lengthReads == lengths + 1, "连续直输应合并上一键确认和本键预取")
            composition.reset()
            composition.inputMode = .chinese
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func panelViews() -> [NSView] {
            guard let view = NSApp.windows.compactMap({ $0 as? CandidateWindow }).first(where: \.isPresenting)?.contentView
            else { return [] }
            return descendants(view).filter { !$0.isHiddenOrHasHiddenAncestor }
        }
        func waitFor(_ message: String, timeout: TimeInterval = 5, _ ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !ready() && Date() < deadline { try await Task.sleep(for: .milliseconds(12)) }
            precondition(ready(), message)
        }
        do {
            defer { TemporaryPrivacyMode.enabled = false; composition.reset() }
            try await waitFor("本机前文重排未就绪", timeout: 12) {
                engine.candidates(for: "fuwuqu", limit: 18, context: "请重启").first == "服务器"
            }
            for (keys, after, privacy, expected) in [
                ("fuwuqu", "需要重启", false, "服务器"), ("fuwuqu", "停车场", false, "服务区"),
                ("fuwuqu", "需要重启", true, "服务区"), ("banebn", "", false, "版本"),
                ("wuxianwaangluole", "", false, "无线网络了"), ("lianjieshujjuku", "", false, "连接数据库"),
                ("dengwodaolezaidiancai", "", false, "等我到了再点菜"),
                ("jiujingshidiyigebanbenhao", "", false, "究竟是第一个版本好")
            ] {
                let client = MockSystemClient()
                composition.reset()
                TemporaryPrivacyMode.enabled = privacy
                client.reset(after, caret: 0)
                for key in keys {
                    precondition(send(client, letterKeys[Int(key.asciiValue! - 97)], String(key)))
                }
                precondition(client.text == keys + after && composition.words.first == expected,
                             "纠错首选或隐私隔离错误：\(keys) → \(composition.words)")
                precondition(send(client, kVK_Space, " ") && client.text == expected + after &&
                             client.selection.location == expected.utf16.count && client.insertions == 1)
                if privacy { precondition(client.contextReads.isEmpty) }
            }
            let longKeys = "fuijndetingchechangzhishengxiazuihoulianggecheweile"
            let client = MockSystemClient()
            compose(longKeys, in: client)
            precondition(composition.words.first == "附近的停车场只剩下最后两个车位了")
            precondition(send(client, kVK_Return, "\r") && client.text == longKeys && client.insertions == 1)
        }
        func showSentence(coldStart: Bool = false) async throws {
            compose(input)
            // The first key no longer blocks on the shared encoder. Only the
            // first asynchronous result includes loading the Core ML models.
            try await waitFor("IMK 未显示本机整句", timeout: coldStart ? 12 : 5) {
                panelViews().compactMap { $0 as? NSTextView }.contains { $0.string.contains("我们明天见") }
            }
        }

        // A second IMK client may have exactly the same preedit, document and caret.
        try await showSentence(coldStart: true)
        second.reset(first.text)
        second.marked = first.marked
        precondition(!send(second, kVK_Tab, "\t") && first.insertions == 0 && second.insertions == 0)
        precondition(first.text == input && second.text == input && panelViews().isEmpty)
        try await showSentence()
        first.selection.location -= 1
        _ = send(first, kVK_Tab, "\t")
        precondition(first.insertions == 0 && first.text == input, "移动光标后仍提交了过期整句")
        try await showSentence()
        first.bundleID = "invalid.aime.mock.inactive"
        precondition(!send(first, kVK_Tab, "\t") && first.insertions == 0 && panelViews().isEmpty,
                     "失去前台焦点的客户仍能提交整句")
        first.bundleID = ""
        compose(input)
        precondition(!send(second, kVK_Tab, "\t"))
        try await Task.sleep(for: .milliseconds(160))
        precondition(panelViews().isEmpty && first.insertions == 0 && second.insertions == 0, "切换客户后旧结果重新出现")

        #if AIME_CANDIDATE_AUDIT
        do {
            compose("jiaose")
            let words = composition.words, labels = engine.candidateAnnotations
            let tails = words.indices.map { engine.remainder(after: $0) }
            precondition(labels.contains("jué sè") && labels.contains(nil))
            for level in [InputCacheMaintenance.Level.warning, .critical] {
                InputCacheMaintenance.shared.release(level, service: service)
                precondition(composition.words == words && engine.candidateAnnotations == labels
                             && words.indices.map { engine.remainder(after: $0) } == tails,
                             "内存压力不应改变当前候选、注音和余码")
                precondition(send(first, kVK_ANSI_N, "n"))
                let before = engine.resolvedHintRows
                precondition(send(first, kVK_Delete, "\u{7f}"))
                precondition(composition.words == words && engine.candidateAnnotations == labels
                             && engine.resolvedHintRows == before, "内存回收后退格应复用当前组字的注音")
            }
            composition.reset()
        }
        #endif

        do {
            let client = MockSystemClient()
            for letter in input {
                precondition(send(client, letterKeys[Int(letter.asciiValue! - 97)], String(letter)))
            }
            try await waitFor("本机整句无法调整") {
                panelViews().compactMap { $0 as? NSTextView }.contains { $0.string.contains("我们明天见") }
            }
            let before = composition.words
            let choices = engine.sentenceAlternatives("请检查数据库两节", at: 7, spelling: "qingjianchashujukulianjie")
            precondition(choices.contains { $0.0 == 6..<8 && $0.1.contains("连接") && $0.1.contains("链接") })
            let preview = panelViews().compactMap { $0 as? NSTextView }.first { $0.string.contains("我们明天见") }!
            let manager = preview.layoutManager!, container = preview.textContainer!
            let glyphs = manager.glyphRange(forCharacterRange: (preview.string as NSString).range(of: "见"), actualCharacterRange: nil)
            let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
            let point = NSPoint(x: rect.midX + preview.textContainerOrigin.x, y: rect.midY + preview.textContainerOrigin.y)
            let panel = preview.window as! CandidateWindow
            let menu = panel.candidateMenu(at: preview.convert(point, to: nil))
            guard let choice = menu?.item(withTitle: "修改「见」")?.submenu?.items.first else { preconditionFailure("缺少整句局部改词菜单") }
            precondition(NSApp.sendAction(choice.action!, to: choice.target, from: choice))
            let edited = "我们明天" + choice.title
            precondition(preview.string.contains(edited) && composition.words == before && client.text == input)
            precondition(send(client, kVK_Tab, "\t") && client.text == edited && client.insertions == 1)
            precondition(NSApp.sendAction(choice.action!, to: choice.target, from: choice))
            precondition(client.text == edited && client.insertions == 1)
            composition.reset()
        }

        // A placement callback can reenter navigation within the same menu.
        // Only the inner key's first page may remain visible or clickable.
        do {
            compose("shi")
            let size = engine.candidateSettings.pageSize
            let initial = Array(composition.words.prefix(size))
            precondition(composition.words.count >= size * 2)
            for _ in 1..<size { precondition(send(first, kVK_DownArrow, "\u{f701}")) }
            first.onNextPlacementRead = {
                precondition(send(first, kVK_UpArrow, "\u{f700}"))
            }
            precondition(send(first, kVK_DownArrow, "\u{f701}") && first.onNextPlacementRead == nil)
            let visible = panelViews().compactMap { ($0 as? NSButton)?.toolTip }
            precondition(visible == initial, "重入翻页应保留最新候选，实际为 \(visible)")
            precondition(send(first, kVK_ANSI_1, "1") && first.text == initial[0])
        }

        // Construct exactly one initial batch. A failed move past its end
        // still replaces the menu, so the current buttons need new callbacks.
        do {
            let lexicon = try PinyinLexicon(url: db)
            let limit = engine.initialCandidateLimit
            let base = engine.candidates(for: "zen", limit: 90)
            precondition(base.count <= limit)
            let extra = (0..<(limit - base.count)).map { "边界" + String(UnicodeScalar(0x4e00 + $0)!) }
            for term in extra { try lexicon.upsertPersonalWord(code: "zen", term: term) }
            compose("zen")
            precondition(composition.words.count == limit)
            for _ in 0..<limit { precondition(send(first, kVK_DownArrow, "\u{f701}")) }
            precondition(composition.words.count == limit)
            let size = engine.candidateSettings.pageSize
            let expected = composition.words[(limit - 1) / size * size]
            guard let button = panelViews().compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == expected })
            else { preconditionFailure("未保留末页候选") }
            button.performClick(nil)
            precondition(first.text == expected && first.marked.length == 0, "末页下移后仍应能点击选词")
            for term in extra { try lexicon.deletePersonalWord(code: "zen", term: term) }
        }

        for (spelling, expected) in [("jues", "巨额"), ("shangh", "山谷")] {
            compose(spelling)
            precondition(send(first, kVK_DownArrow, "\u{f701}"))
            precondition(send(first, kVK_DownArrow, "\u{f701}"))
            precondition(panelViews().contains { ($0 as? NSButton)?.toolTip == expected })
            precondition(send(first, kVK_ANSI_Equal, "="))
            precondition(send(first, kVK_Space, " "))
            precondition(first.text == expected && first.marked.length == 0,
                         "展开候选后应保留 \(spelling) 的选中项和完整转换范围，实际为 \(first.text)")
        }

        do {
            composition.reset()
            first.reset("前🧪")
            let markedReads = first.markedReads
            precondition(send(first, kVK_ANSI_N, "n") && first.markedReads == markedReads &&
                         first.lastRectRange == NSRange(location: 4, length: 0),
                         "首键不应读取尚未写入的标记，备用定位要使用文档中的 UTF-16 光标")
            composition.reset()
            first.reset()
            first.onNextSelectionRead = { precondition(send(first, kVK_ANSI_I, "i")) }
            precondition(send(first, kVK_ANSI_N, "n") && first.text == "ni", "首键查询重入时拼音顺序不能颠倒")
            composition.reset()
            first.reset()
            second.reset()
            first.onNextSelectionRead = { precondition(send(second, kVK_ANSI_I, "i")) }
            precondition(send(first, kVK_ANSI_N, "n") && first.text.isEmpty && second.text == "i",
                         "首键查询时切换客户端，旧拼音不能进入新输入框")
            compose("n")
            second.reset("别处")
            precondition(send(second, kVK_ANSI_I, "i") && second.text == "别处i",
                         "没有异步建议的短拼音也不能带到另一个输入框")
            for (key, text) in [(kVK_Escape, "\u{1b}"), (kVK_Delete, "\u{7f}")] {
                compose("n")
                let writes = first.insertions
                first.afterNextMark = { precondition(send(first, kVK_ANSI_I, "i")) }
                precondition(send(first, key, text) && first.text == "i" && first.marked.length == 1
                             && first.insertions == writes, "清空旧拼音的回调不能抹掉下一键")
            }
            compose("n")
            first.afterNextMark = {
                second.reset()
                precondition(send(second, kVK_ANSI_H, "h"))
                first.onNextPlacementRead = { preconditionFailure("旧客户端不得再定位新候选") }
            }
            precondition(send(first, kVK_ANSI_I, "i") && first.text == "ni" && second.text == "h")
            first.onNextPlacementRead = nil
            for commit in [false, true] {
                compose("ni")
                first.reset("保留原文")
                first.selection = NSRange(location: 0, length: 2)
                let writes = first.insertions
                composition.end(client: .system(first), commit: commit)
                precondition(first.text == "保留原文" && first.insertions == writes && composition.words.isEmpty,
                             "宿主已撤掉拼音并选中正文，迟到的结束通知不能替换新选区")
            }
            for (key, value) in [(kVK_Escape, "\u{1b}"), (kVK_Delete, "\u{7f}"), (kVK_Space, " "),
                                 (kVK_Return, "\r"), (kVK_ANSI_1, "1"), (kVK_ANSI_Comma, ",")] {
                compose("n")
                first.reset("保留原文")
                first.selection = NSRange(location: 0, length: 2)
                let writes = first.insertions
                precondition(send(first, key, value) && first.text == "保留原文" && first.insertions == writes
                             && first.selection.length == 2 && composition.words.isEmpty,
                             "宿主在按键 \(key) 前撤掉拼音后，新选区必须保留")
                compose("n")
                first.reset("保留原文", caret: 3)
                precondition(send(first, key, value) && first.text == "保留原文" && first.insertions == writes
                             && first.selection.location == 3 && composition.words.isEmpty,
                             "标记消失后不能把旧候选插到新光标")
                compose("n")
                first.reset("保留原文")
                first.selection = NSRange(location: 0, length: 2)
                first.marked = NSRange(location: 0, length: NSNotFound)
                precondition(send(first, key, value) && first.text == "保留原文" && first.insertions == writes,
                             "无效的标记长度不能绕过新选区检查")
            }
            first.hidesMarkedRange = true
            for (key, value, result) in [(kVK_Escape, "\u{1b}", ""), (kVK_Delete, "\u{7f}", ""), (kVK_Space, " ", "你")] {
                compose("n")
                precondition(send(first, key, value) && first.text == result, "标记不可见时应核对行内拼音")
                compose("n")
                first.reset("保留", caret: 1)
                precondition(send(first, key, value) && first.text == "保留", "仅光标位置相同不能证明拼音仍在")
            }
            first.hidesMarkedRange = false
            for (key, value, result) in [(kVK_Escape, "\u{1b}", "选中正文"), (kVK_Space, " ", "你正文")] {
                composition.reset()
                first.reset("选中正文")
                first.selection = NSRange(location: 0, length: 2)
                precondition(send(first, kVK_ANSI_N, "n"))
                first.reset("选中正文")
                first.selection = NSRange(location: 0, length: 2)
                precondition(send(first, key, value) && first.text == result, "文档外组字只能在确认时替换原选区")
            }
            compose("mingtian")
            first.onNextMarkedRead = { precondition(send(first, kVK_ANSI_N, "n")) }
            first.afterNextInsertion = { precondition(send(first, kVK_ANSI_I, "i")) }
            precondition(send(first, kVK_Space, " ") && first.text == "明天ni" && first.marked.length == 2,
                         "核对标记和写入期间连续到达的字母必须按顺序进入下一串拼音")
            compose("mingtian")
            second.reset("别处")
            first.onNextMarkedRead = { precondition(send(first, kVK_ANSI_N, "n")) }
            first.afterNextInsertion = { precondition(send(second, kVK_ANSI_I, "i")) }
            precondition(send(first, kVK_Space, " ") && first.text == "明天" && second.text == "别处i",
                         "写入时切换输入框，不能在新位置继续处理旧输入框的按键")
            compose("ni")
            first.ignoresEmptyMark = true
            precondition(send(first, kVK_Escape, "\u{1b}") && first.text.isEmpty && first.marked.length == 0,
                         "忽略空标记的宿主仍要能取消组字")
            first.ignoresEmptyMark = false
            first.reset("正文")
            precondition(send(first, kVK_ANSI_N, "n"))
            first.afterNextMark = { first.selection = NSRange(location: 0, length: 2) }
            precondition(send(first, kVK_Escape, "\u{1b}") && first.text == "正文",
                         "清空标记后宿主选中的正文必须保留")
            compose("mingtian", initialCaret: 2)
            first.onNextSelectionRead = { precondition(send(first, kVK_ANSI_N, "n")) }
            precondition(send(first, kVK_Space, " ") && first.text == "明天n" && first.marked.length == 1,
                         "核对旧光标期间，下一键不能混入已经确认的拼音")
            composition.reset()
            first.reset()
            first.selection.location = NSNotFound
            let unreadable = (first.selectionReads, first.markedReads)
            precondition(send(first, kVK_ANSI_N, "n") && first.text == "n"
                         && first.selectionReads == unreadable.0 + 1 && first.markedReads == unreadable.1,
                         "宿主不提供选区时，首键应直接组字")
            compose("w")
            let top = composition.words[0]
            for (key, text, suffix) in [(kVK_Space, " ", ""), (kVK_ANSI_1, "1", ""), (kVK_ANSI_Comma, ",", "，")] {
                composition.reset()
                first.reset()
                first.onNextSelectionRead = { precondition(send(first, key, text)) }
                precondition(send(first, kVK_ANSI_W, "w") && first.text == top + suffix,
                             "首键还在读取选区时，紧随的 \(text) 也应使用该键对应的候选")
            }
            compose("mingtian")
            let reads = first.selectionReads
            first.afterNextInsertion = { precondition(send(first, kVK_ANSI_N, "n")) }
            precondition(send(first, kVK_Space, " ") && first.text == "明天n" && first.marked.length == 1)
            precondition(first.selectionReads == reads + 1, "已知起点时上屏不应在下一键前再次查询选区")
            composition.reset()
            first.reset()
            first.onNextSelectionRead = {
                composition.reset()
                second.reset()
                precondition(send(second, kVK_ANSI_N, "n"))
            }
            precondition(send(first, kVK_ANSI_Quote, "\"", .shift) && first.text.isEmpty
                         && second.text == "n" && !composition.words.isEmpty, "旧引号查询不能提交新输入框的候选")
            composition.reset()
        }

        do {
            let other = try PinyinLexicon(url: db)
            let code = "nihaoshijie", term = "拟好视界"
            for (key, text) in [(kVK_Space, " "), (kVK_ANSI_LeftBracket, "["), (kVK_ANSI_Comma, ",")] {
                try other.upsertPersonalWord(code: code, term: term, uses: 99)
                compose(code + "n")
                precondition(send(first, kVK_Delete, "\u{7f}") && composition.words.first == term)
                try other.deletePersonalWord(code: code, term: term)
                let writes = first.insertions
                precondition(send(first, key, text) && first.text == code && first.insertions == writes
                             && !composition.words.contains(term), "候选失效时应刷新并保留拼音，按键 \(text)")
            }
            composition.reset()
        }

        func commitWord(initialCaret: Int = 0) {
            compose("mingtian", initialCaret: initialCaret)
            precondition(send(first, kVK_Space, " ") && first.text == "明天" && first.marked.length == 0)
        }
        func showPrediction(initialCaret: Int = 0, unmarked: NSRange = NSRange(location: NSNotFound, length: 0)) async throws {
            commitWord(initialCaret: initialCaret)
            first.marked = unmarked
            try await waitFor("模拟 IMK 客户端未收到上屏预测") {
                panelViews().compactMap { $0 as? NSButton }.contains { $0.toolTip != nil }
            }
        }
        let store = try PinyinLexicon(url: db)
        commitWord()
        try await Task.sleep(for: .milliseconds(150))
        precondition(panelViews().isEmpty && !send(first, kVK_ANSI_1, "1"), "默认不应提示联想或拦截数字")
        try store.setPredictionEnabled(true)
        try store.setInlinePredictionEnabled(false)
        do {
            try store.upsertPersonalWord(code: "mingtiankaihui", term: "明天开会")
            let release = DispatchSemaphore(value: 0)
            await withCheckedContinuation { ready in
                Task { await OfflineInput.shared.holdForPredictionCheck(ready, release: release) }
            }
            try await showPrediction()
            precondition(composition.words == ["开会"], "个人词应在模型返回前可见")
            #if AIME_CANDIDATE_AUDIT
            let selections = first.selectionReads, marks = first.markedReads, lengths = first.lengthReads
            for tick in 1...2 {
                composition.checkPositionNow()
                precondition(first.selectionReads == selections + tick && first.markedReads == marks + tick
                             && first.lengthReads == lengths + tick, "每次位置检查应独立读取一次选区、标记和长度")
            }
            first.onNextSelectionRead = { CompositionTarget.KeyReads.invalidate() }
            composition.checkPositionNow()
            precondition(first.selectionReads == selections + 4, "重入后必须重新读取选区")
            #endif
            precondition(send(first, kVK_ANSI_1, "1"))
            try await waitFor("模型忙时数字选词未立即生效") { first.text == "明天开会" }
            release.signal()
            try await showPrediction()
            try await waitFor("模型应追加预测，不能改变个人词编号") {
                composition.words.count > 1 && composition.words.first == "开会"
            }
            let readsBeforeSpace = first.selectionReads
            precondition(!send(first, kVK_Space, " ") && panelViews().isEmpty, "空格应交给宿主")
            precondition(first.selectionReads == readsBeforeSpace, "透传空格无需重新读取预测上下文")
            try await showPrediction()
            let readsBeforeLetter = first.selectionReads
            precondition(send(first, kVK_ANSI_N, "n") && first.text == "明天n")
            precondition(first.selectionReads == readsBeforeLetter + 1, "下一串的首键只应读取一次选区")
            composition.reset()
            try store.deletePersonalWord(code: "mingtiankaihui", term: "明天开会")
            _ = try store.clearPredictionHabits()
        }
        for id in [nil, ""] as [String?] {
            first.bundleID = id
            // The first IMK selection can still point into the previous, now empty draft.
            first.staleMarkedOrigin = id == nil ? 2 : nil
            try await showPrediction(initialCaret: 2)
            let chosen = panelViews().compactMap { ($0 as? NSButton)?.toolTip }.first!
            precondition(send(first, kVK_ANSI_1, "1"))
            try await waitFor("无应用标识时数字未接受预测") { first.text == "明天" + chosen }
        }
        first.staleMarkedOrigin = nil
        // After inserting text some clients still report the caret at the end of the preedit.
        for delay in [4, 12, 30] {
            first.selectionDelay = .milliseconds(delay)
            try await showPrediction()
            precondition(first.selectedRange() == NSRange(location: 2, length: 0),
                         "宿主延迟 \(delay) 毫秒时，预测应等待上屏后的光标位置")
        }
        commitWord()
        try await Task.sleep(for: .milliseconds(3))
        first.bundleID = "invalid.aime.mock.inactive"
        try await Task.sleep(for: .milliseconds(150))
        precondition(panelViews().isEmpty && !send(first, kVK_ANSI_1, "1") && first.text == "明天",
                     "等待上屏后的光标位置时失去焦点，不能再显示或接受预测")
        first.bundleID = ""
        first.selectionDelay = .zero
        for (code, text, flags) in [(kVK_Tab, "\t", NSEvent.ModifierFlags()), (kVK_ANSI_S, "s", .command),
                                    (kVK_ANSI_1, "¡", .option), (kVK_ANSI_1, "1", [.option, .command])] {
            try await showPrediction()
            precondition(!send(first, code, text, flags) && first.text == "明天" && panelViews().isEmpty,
                         "无辅助功能授权时预测拦截宿主快捷键")
        }
        try await showPrediction()
        first.selection.location = 0
        precondition(!send(first, kVK_ANSI_1, "1") && first.text == "明天", "预测写到了移动后的光标")
        try await showPrediction()
        second.reset(first.text)
        precondition(!send(second, kVK_ANSI_1, "1") && first.text == "明天" && second.text == "明天",
                     "另一客户误收预测")
        try await showPrediction()
        precondition(send(first, kVK_ANSI_1, "1") && first.text == "明天",
                     "系统选词应在返回 IMK 按键回调后复核焦点")
        first.selection.location = 0
        try await Task.sleep(for: .milliseconds(80))
        precondition(first.text == "明天" && panelViews().isEmpty, "按键后光标已移动，不能再写入预测")
        // IMK can return NSNotFound for both fields once the host commits the word.
        try await showPrediction(unmarked: NSRange(location: NSNotFound, length: NSNotFound))
        let chosen = panelViews().compactMap { ($0 as? NSButton)?.toolTip }.first!
        first.marked = NSRange(location: first.selection.location, length: 0)
        precondition(send(first, kVK_ANSI_1, "1"))
        try await waitFor("返回 IMK 回调后未上屏预测词") { first.text == "明天" + chosen }
        func pageWords() -> [String] {
            panelViews().compactMap { $0 as? NSButton }.filter { !$0.title.hasPrefix("后文纠错　") }.compactMap(\.toolTip)
        }
        func commitCandidate(_ input: String, word: String, prefix: String, suffix: String = "") {
            composition.reset()
            first.reset(prefix + suffix, caret: prefix.utf16.count)
            for character in input {
                precondition(send(first, letterKeys[Int(character.asciiValue! - 97)], String(character)))
            }
            guard let button = panelViews().compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == word })
            else { preconditionFailure("找不到候选 \(word)：\(pageWords())") }
            button.performClick(nil)
            precondition(first.text == prefix + word + suffix && first.marked.length == 0)
        }
        do {
            let screen = NSScreen.screens[0].visibleFrame
            var preview: InlinePredictionPanel? {
                NSApp.windows.compactMap { $0 as? InlinePredictionPanel }.first(where: \.isVisible)
            }
            try store.setInlinePredictionEnabled(true)
            try store.recordPredictionHabit(after: "明天", next: "下午", weight: 10)
            func expectNoPrediction(_ reason: String) async throws {
                try await Task.sleep(for: .milliseconds(150))
                precondition(preview == nil && panelViews().isEmpty && composition.words.isEmpty, reason)
                precondition(!send(first, kVK_Tab, "\t") && !send(first, kVK_ANSI_1, "1"), reason)
            }
            commitWord()
            try await expectNoPrediction("无法读取字体时不应显示预测栏或占用按键")
            first.inputFont = .boldSystemFont(ofSize: 14)
            first.rangeCaret = NSRect(x: screen.midX, y: screen.midY, width: 1, height: 18)
            commitCandidate("mingtian", word: "明天", prefix: "我们")
            precondition(send(first, kVK_Tab, "\t", .shift))
            try await waitFor("手动联想没有匹配刚上屏的词") { preview?.preview.stringValue == "下午" }
            precondition(send(first, kVK_Escape, "\u{1b}") && first.text == "我们明天")
            if let host = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                let edits = TerminalEdits.shared
                defer { edits.invalidate() }
                func focusPrompt() {
                    let now = ProcessInfo.processInfo.systemUptime
                    edits.noteInput(in: "test.editor", at: now)
                    edits.edited(.init(id: UUID(), hosts: [host], pid: getpid()), frame: "EDIT\t1",
                                 at: now, host: host, bundle: "test.editor")
                    precondition(TerminalEdits.terminalFocused)
                }
                commitWord()
                focusPrompt()
                precondition(!send(first, kVK_Tab, "\t", .shift))
                try await expectNoPrediction("终端不应接管 Shift+Tab")
                edits.invalidate()
                commitWord()
                precondition(send(first, kVK_Tab, "\t", .shift))
                try await waitFor("同一宿主切回编辑区后应恢复补全") { preview != nil }
                focusPrompt()
                precondition(!send(first, kVK_Tab, "\t") && preview == nil && first.text == "明天",
                             "迟到的 Shell 焦点应阻止补全")
            }
            commitWord()
            try await expectNoPrediction("上屏不能自动显示悬浮补全")
            precondition(send(first, kVK_Tab, "\t", .shift))
            try await waitFor("IMK 没有显示悬浮补全") { preview != nil }
            let word = composition.words[0]
            precondition(first.lastAttributeIndex == 0 && preview?.preview.stringValue == word &&
                         preview?.ignoresMouseEvents == true && first.text == "明天" &&
                         !preview!.canBecomeKey && panelViews().isEmpty)
            precondition(send(first, kVK_Tab, "\t"))
            try await waitFor("Tab 未接受补全") { first.text == "明天" + word }
            commitWord()
            precondition(send(first, kVK_Tab, "\t", .shift))
            try await waitFor("再次手动触发后没有补全") { preview != nil }
            first.rangeCaret.origin.y += 30
            precondition(!send(first, kVK_Tab, "\t") && first.text == "明天" && preview == nil,
                         "滚动后不应接受原位置的建议")
            first.inputFont = nil
            first.rangeCaret = .zero
            try store.setInlinePredictionEnabled(false)
            try store.clearPredictionHabits()
            print("IMK 悬浮补全通过手动触发、滚动、Tab 和终端检查。")
        }
        func showQuestion() async throws {
            commitCandidate("ma", word: "吗", prefix: "你吃饭了")
            try await waitFor("未预测中文问号") { pageWords().contains("？") }
            precondition(first.text == "你吃饭了吗" && pageWords().filter(OfflineInput.isPredictionMark).count == 1,
                         "预测标点不可自动插入或占据多个候选")
        }
        try await showQuestion()
        precondition(!send(first, kVK_Space, " ") && first.text == "你吃饭了吗" && panelViews().isEmpty)
        try await showQuestion()
        let questionSlot = pageWords().firstIndex(of: "？")!
        let questionKey = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3][questionSlot]
        precondition(send(first, questionKey, String(questionSlot + 1)))
        try await waitFor("数字未选择预测标点") { first.text == "你吃饭了吗？" }
        try await Task.sleep(for: .milliseconds(100))
        let learnedMarks = try store.predictionHabits(after: "吗", limit: 3)
        precondition(panelViews().isEmpty && learnedMarks.isEmpty, "选择标点后应结束联想且不记为预测习惯")
        commitCandidate("ma", word: "吗", prefix: "你吃饭了", suffix: "？")
        try await Task.sleep(for: .milliseconds(120))
        precondition(!pageWords().contains("？"), "光标后已有相同标点时不应再推荐")
        commitCandidate("much", word: "much", prefix: "Thank you so ")
        try await Task.sleep(for: .milliseconds(120))
        precondition(first.text == "Thank you so much" && panelViews().isEmpty, "低置信英文标点不应显示或上屏")
        commitCandidate("much", word: "much", prefix: "Thanks so ")
        try await waitFor("英文候选上屏后未提供英文标点") { !pageWords().isEmpty }
        guard let mark = pageWords().first, pageWords().count == 1, mark.allSatisfy({ $0.isASCII }),
              OfflineInput.isPredictionMark(mark),
              let markButton = panelViews().compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == mark })
        else { preconditionFailure("英文预测应仅提供一项英文标点：\(pageWords())") }
        markButton.performClick(nil)
        precondition(first.text == "Thanks so much!" && panelViews().isEmpty)
        compose("much")
        precondition(send(first, kVK_Return, "\r"))
        try await Task.sleep(for: .milliseconds(100))
        precondition(first.text == "much" && panelViews().isEmpty, "回车原样输入不应触发标点预测")
        enum Reentry { case selectionRead, placementRead, afterInsertion }
        func checkReentry(_ point: Reentry) async throws {
            try await showPrediction()
            let word = pageWords().first!
            let writes = first.insertions
            precondition(send(first, kVK_ANSI_1, "1"))
            let immediate = first.screenCaret != nil
            precondition(first.text == (immediate ? "明天" + word : "明天"))
            var nextWords = [String]()
            let typeNext: () -> Void = {
                precondition(send(first, kVK_ANSI_N, "n"))
                nextWords = pageWords()
            }
            switch point {
            case .selectionRead: first.onNextSelectionRead = typeNext
            case .placementRead: first.onNextPlacementRead = typeNext
            case .afterInsertion: first.afterNextInsertion = typeNext
            }
            try await waitFor("预测期间未触发重入按键 \(point)") { !nextWords.isEmpty }
            // Allow any stale continuous prediction to finish its delayed reads.
            try await Task.sleep(for: .milliseconds(90))
            precondition(first.insertions == writes + 1 && first.text == "明天" + word + "n"
                         && first.marked.length == 1 && pageWords() == nextWords,
                         "重入的下一键已经组字，旧预测不应覆盖正文或候选窗 \(point)")
        }
        try await checkReentry(.selectionRead)
        try await checkReentry(.afterInsertion)
        // A new key can enter IMK before the deferred focus check for a numbered prediction.
        // The chosen word must precede the new key, even when both callbacks run in one turn.
        for (code, key, flags) in [(kVK_ANSI_N, "n", NSEvent.ModifierFlags()), (kVK_Space, " ", []),
                                   (kVK_ANSI_2, "2", []), (kVK_ANSI_S, "s", .command)] {
            try await showPrediction()
            let choice = panelViews().compactMap { ($0 as? NSButton)?.toolTip }.first!
            let writes = first.insertions
            precondition(send(first, kVK_ANSI_1, "1") && first.text == "明天")
            let handled = send(first, code, key, flags)
            let composing = code == kVK_ANSI_N
            precondition(handled == composing, "预测改变了下一键的处理方式")
            try await Task.sleep(for: .milliseconds(30))
            precondition(first.text == "明天" + choice + (composing ? "n" : "") && first.insertions == writes + 1,
                         "连按时漏掉预测、重复上屏或吞掉了下一键")
        }
        try await showPrediction()
        precondition(send(first, kVK_ANSI_1, "1"))
        first.selection.location = 0
        precondition(!send(first, kVK_Space, " ") && first.text == "明天", "移动光标后仍上屏了预测")
        try await showPrediction()
        precondition(send(first, kVK_ANSI_1, "1"))
        first.reset("今天")
        precondition(!send(first, kVK_Space, " ") && first.text == "今天", "相同光标位置的其他文档误收预测")
        try await showPrediction()
        precondition(send(first, kVK_ANSI_1, "1"))
        second.reset(first.text)
        precondition(!send(second, kVK_Space, " "))
        try await Task.sleep(for: .milliseconds(30))
        precondition(first.text == "明天" && second.text == "明天", "切换客户端后仍上屏了预测")
        let field = AXUIElementCreateApplication(1001)
        let timeout = CompositionTarget.FocusedElementLookup.unavailable(.cannotComplete)
        var focusReads = 0
        let recovered = await CompositionTarget.postCommitFocus {
            focusReads += 1
            return focusReads < 3 ? timeout : .element(field)
        }
        precondition(focusReads == 3 && recovered.matches(field, allowTransientTimeout: false),
                     "上屏后宿主短暂阻塞时应重试焦点查询")
        focusReads = 0
        let missing = await CompositionTarget.postCommitFocus {
            focusReads += 1
            return .unavailable(.noValue)
        }
        precondition(focusReads == 1 && !missing.matches(field), "明确失焦不能改用之后的输入框")
        focusReads = 0
        let blocked = await CompositionTarget.postCommitFocus {
            focusReads += 1
            return timeout
        }
        precondition(focusReads == 3 && !blocked.matches(field, allowTransientTimeout: false),
                     "持续超时不能无限重试或当作焦点已确认")
        precondition(timeout.matches(field, allowTransientTimeout: true))
        precondition(!timeout.matches(field, allowTransientTimeout: false))
        precondition(!CompositionTarget.FocusedElementLookup.element(AXUIElementCreateApplication(1002)).matches(field))
        // A readable caret offset does not imply that the host can return the preceding text.
        first.screenCaret = NSRect(x: 80, y: 100, width: 1, height: 18)
        first.reportsOffsetsWithScreenCaret = true
        try await showPrediction()
        let offsetChoice = panelViews().compactMap { ($0 as? NSButton)?.toolTip }.first!
        precondition(first.selectedRange() == NSRange(location: 2, length: 0))
        precondition(send(first, kVK_ANSI_1, "1") && first.text == "明天", "有逻辑光标时仍应在回调后复核焦点")
        try await waitFor("无法读取前文时应根据本次上屏内容预测并允许数字选词") { first.text == "明天" + offsetChoice }
        for selection in [NSRange(location: 1, length: 0), NSRange(location: 0, length: 2)] {
            try await showPrediction()
            first.selection = selection
            precondition(!send(first, kVK_ANSI_1, "1") && first.text == "明天" && panelViews().isEmpty,
                         "无法读取前文时，屏幕坐标未变也应识别光标或选区变化")
        }
        try await showPrediction()
        first.screenCaret?.origin.y += 20
        precondition(!send(first, kVK_ANSI_1, "1") && first.text == "明天" && panelViews().isEmpty,
                     "无法读取前文时，文档偏移未变也应识别屏幕光标变化")
        try await showPrediction()
        precondition(send(first, kVK_ANSI_1, "1"))
        first.screenCaret?.origin.x += 10
        try await Task.sleep(for: .milliseconds(80))
        precondition(first.text == "明天" && panelViews().isEmpty, "数字选词回调后屏幕光标变化，不能写入预测或数字")
        // A terminal may have no readable document or logical offsets, only a screen caret.
        first.reportsOffsetsWithScreenCaret = false
        try await showPrediction()
        precondition(!send(first, kVK_Space, " ") && first.text == "明天" && panelViews().isEmpty,
                     "只有屏幕光标时应透传空格")
        try await showPrediction()
        let suggestion = panelViews().compactMap { ($0 as? NSButton)?.toolTip }.first!
        precondition(send(first, kVK_ANSI_1, "1"))
        precondition(first.text == "明天" + suggestion, "仅有屏幕光标时必须在按键回调内完成选词")
        try await waitFor("只有屏幕光标时没有连续预测") { !panelViews().isEmpty }
        first.screenCaret?.origin.x += 10
        precondition(!send(first, kVK_ANSI_1, "1") && first.text == "明天" + suggestion && panelViews().isEmpty,
                     "屏幕光标改变后误收了预测按键")
        try await showPrediction()
        first.screenCaret?.origin.x += 1
        precondition(!send(first, kVK_ANSI_1, "1") && first.text == "明天", "光标轻微漂移也不能确认预测")
        try await showPrediction()
        first.screenCaret?.origin.x += 1
        precondition(send(first, kVK_Escape, "\u{1b}"), "预测可见时轻微光标漂移不应让 Esc 透传")
        try await waitFor("关闭预测后不应留下临时组字或改动正文") {
            panelViews().isEmpty && first.marked.length == 0 && first.text == "明天"
        }
        try await checkReentry(.selectionRead)
        try await checkReentry(.placementRead)
        try store.setPredictionCount(20)
        try store.setCandidatePageSize(9)
        // Fill the first row with learned words so paging only needs one confident model prediction.
        try store.clearPredictionHabits()
        let learned = ["开会", "出差", "休息", "放假", "聚餐", "出发", "上课", "加班", "回家"]
        for (index, word) in learned.enumerated() {
            try store.recordPredictionHabit(after: "明天", next: word, weight: (learned.count - index) * 3)
        }
        try await showPrediction()
        let predicted = await OfflineInput.shared.predictions(resources: resources, context: "明天", limit: 20, habits: learned)
        try await waitFor("模型未在已学习的预测词后追加候选") { composition.words == predicted }
        // 20 is a limit: weak words are dropped instead of padding the list.
        precondition(predicted.count > 9 && predicted.count <= 20 && pageWords() == Array(predicted.prefix(9)),
                     "「明天」的预测数量异常：\(predicted)")
        let rows = Array(stride(from: 0, to: predicted.count, by: 9))
        let backRow = rows[rows.count - 2]
        let steps = [(kVK_ANSI_Equal, "=", 0)] + rows.dropFirst().map { (kVK_ANSI_Equal, "=", $0) }
            + [(kVK_ANSI_Minus, "-", backRow)]
        for (key, symbol, start) in steps {
            precondition(send(first, key, symbol))
            #if AIME_CANDIDATE_AUDIT
            composition.checkPositionNow()
            #endif
            try await waitFor("导航后残留了临时组字或选中词错误") {
                let buttons = panelViews().compactMap { $0 as? NSButton }
                return first.text == "明天" && first.marked.length == 0 && pageWords() == predicted &&
                    buttons.first(where: { $0.isAccessibilitySelected() })?.toolTip == predicted[start]
            }
        }
        precondition(send(first, kVK_ANSI_9, "9") && first.text == "明天" + predicted[backRow + 8],
                     "倒数第二行的编号 9 应上屏该行第 9 个预测词")
        try await showPrediction()
        try await waitFor("模型追加候选后应能展开到第二行") { composition.words.count > 9 }
        precondition(send(first, kVK_ANSI_Equal, "=") && send(first, kVK_ANSI_Equal, "=") &&
                     send(first, kVK_ANSI_1, "1") && first.text == "明天" + predicted[9] && first.marked.length == 0,
                     "连续展开、下移、选词不应丢键或残留临时组字，实际 \(first.text)，预期 明天\(predicted[9])")
        try store.clearPredictionHabits()
        first.screenCaret = .zero
        commitWord()
        try await Task.sleep(for: .milliseconds(120))
        precondition(panelViews().isEmpty && !send(first, kVK_Space, " "), "没有文本和光标位置时不应拦截空格")
        print("模拟 IMK 通过跨客户端切换、数字选词连按、光标延迟与移动、整句失效、过期起点、无应用标识及无前文的预测检查。")

        first.screenCaret = nil
        try store.setPredictionEnabled(false)
        try store.setNeuralRerankEnabled(false)
        try store.setOfflineCorrectionEnabled(false)
        let saved = try ai.configuration()
        var off = saved
        off.sentenceMode = .off
        try ai.save(off, replacing: saved, keys: [:])
        func append(_ spelling: String, explicit: Bool = false) {
            for c in spelling {
                precondition(send(first, letterKeys[Int(c.asciiValue! - 97)], String(c)))
            }
            precondition(explicit ? send(first, kVK_ANSI_1, "1") : send(first, kVK_Space, " "))
        }
        func startCorrection(explicit: Bool = false, next: String = "jiaman") {
            composition.reset()
            first.reset("🧪（）", caret: 3)
            append("bangwoba")
            append("youxiang", explicit: explicit)
            precondition(first.text == "🧪（帮我把邮箱）", "首选词异常 \(first.text)")
            append(next)
        }
        func correctionButton(_ key: String = "Tab") -> NSButton? {
            panelViews().compactMap { $0 as? NSButton }.first {
                $0.title == "后文纠错　邮箱 → 油箱　[\(key)]" && !$0.isAccessibilitySelected()
            }
        }
        func showCorrection(_ key: String = "Tab") async throws {
            startCorrection()
            try await waitFor("未显示后文纠错：\(first.text)") { correctionButton(key) != nil }
            precondition(first.text == "🧪（帮我把邮箱加满）", "按键确认前不得改动原文")
        }
        startCorrection()
        var tabHandled: Bool?
        first.onNextPlacementRead = { tabHandled = send(first, kVK_Tab, "\t") }
        try await waitFor("未触发纠错定位期间的 Tab") { tabHandled != nil }
        precondition(tabHandled == false && first.text == "🧪（帮我把邮箱加满）", "Tab 不得接受还没显示的纠错")
        try await showCorrection()
        let caret = first.selection, inserts = first.insertions
        precondition(send(first, kVK_Tab, "\t"))
        try await waitFor("后文纠错未替换或重复插入") { first.text == "🧪（帮我把油箱加满）" && panelViews().isEmpty }
        precondition(first.selection == caret && first.insertions == inserts + 1, "必须一次替换并保持句尾光标")
        // Simulate the host restoring its pre-replacement text via native Undo.
        first.text = "🧪（帮我把邮箱加满）"
        _ = send(first, kVK_ANSI_Z, "z", .command)
        try await Task.sleep(for: .milliseconds(110))
        let restored = try store.followupScores(context: "帮我把", following: "加满")
        precondition(restored.isEmpty)
        try await showCorrection()
        precondition(send(first, kVK_Escape, "\u{1b}") && panelViews().isEmpty && first.text.contains("邮箱"))
        try await showCorrection()
        first.selection.location -= 1
        precondition(!send(first, kVK_Tab, "\t") && first.text.contains("邮箱"))
        try await showCorrection()
        second.reset(first.text, caret: first.selection.location)
        precondition(!send(second, kVK_Tab, "\t") && second.text.contains("邮箱"))
        try await showCorrection()
        mockSecureInput.withLock { $0 = true }
        precondition(!send(first, kVK_Tab, "\t") && first.text.contains("邮箱") && panelViews().isEmpty)
        mockSecureInput.withLock { $0 = false }
        try await showCorrection()
        precondition(send(first, kVK_Tab, "\t"))
        first.text = "🧪（帮我把邮箱清空）"
        try await Task.sleep(for: .milliseconds(100))
        precondition(first.text == "🧪（帮我把邮箱清空）", "原文改变后发生迟到写回")
        startCorrection(explicit: true)
        try await Task.sleep(for: .milliseconds(160))
        precondition(panelViews().isEmpty && !send(first, kVK_Tab, "\t"), "不能建议修改数字键明确选定的词")
        startCorrection(next: "dizhi")
        try await Task.sleep(for: .milliseconds(160))
        precondition(first.text.contains("邮箱地址") && panelViews().isEmpty, "邮箱地址不应被纠正")
        try await showCorrection()
        try store.setFollowupCorrectionEnabled(false)
        precondition(!send(first, kVK_Tab, "\t") && first.text.contains("邮箱"))
        startCorrection()
        try await Task.sleep(for: .milliseconds(160))
        precondition(panelViews().isEmpty && !send(first, kVK_Tab, "\t"), "关闭后文纠错后不应再拦截 Tab")
        try store.setFollowupCorrectionEnabled(true)
        try store.setPredictionEnabled(true)
        try store.clearPredictionHabits()
        try store.setInlinePredictionEnabled(true)
        try await showCorrection()
        precondition(pageWords().isEmpty && !send(first, kVK_ANSI_1, "1"), "行内模式的后文纠错不能附带预测词")
        try store.setInlinePredictionEnabled(false)
        try shortcuts.set(ShortcutKey(kVK_Tab, "Tab", modifiers: .option), for: .acceptSuggestion)
        for _ in 0..<2 {
            try await showCorrection("⌥Tab")
            precondition(!pageWords().isEmpty, "纠错建议不应挤掉上屏预测")
            precondition(send(first, kVK_Tab, "\t", .option))
            try await waitFor("后文纠错未遵守自定义快捷键") { first.text.contains("油箱加满") && panelViews().isEmpty }
        }
        let former = try store.predictionHabits(after: "邮箱", limit: 5)
        let corrected = try store.predictionHabits(after: "油箱", limit: 5)
        let corrections = try store.followupScores(context: "帮我把", following: "加满")
        precondition(corrections["油箱"] == 2, "撤销或确认次数异常 \(corrections)")
        let preceding = try store.predictionHabits(after: "帮我把", limit: 5)
        precondition(former.isEmpty && corrected == ["加满"] && preceding == ["油箱"], "预测记住了已纠正的搭配")
        try await showCorrection("⌥Tab")
        let words = pageWords()
        precondition(!correctionButton("⌥Tab")!.isAccessibilitySelected(), "不应同时高亮纠错和预测")
        precondition(send(first, kVK_ANSI_Equal, "="))
        guard let button = correctionButton("⌥Tab") else { preconditionFailure("展开预测后丢失纠错") }
        precondition(pageWords().starts(with: words) && button.frame.height == button.intrinsicContentSize.height)
        button.performClick(nil)
        try await waitFor("点击后文纠错未生效") { first.text.contains("油箱加满") && panelViews().isEmpty }
        try await showCorrection("⌥Tab")
        let next = pageWords()[0]
        precondition(send(first, kVK_ANSI_1, "1"))
        try await waitFor("纠错同时出现时数字仍应选择预测") { first.text.contains("邮箱加满" + next) }
        print("模拟 IMK 通过后文纠错、明确选词保护、原文与焦点核验、自定义快捷键及预测共存检查。")
    }

    static func testSystemBracketSelection(engine: PinyinEngine, settings: ShortcutSettings, ai: AISettings) throws {
        let client = MockSystemClient()
        let target = CompositionTarget.system(client)
        let composition = PinyinComposition(engine: engine, settings: settings, aiSettings: ai, service: AIService(settings: ai))
        composition.inputMode = .english
        func send(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: 0, context: nil, characters: text,
                                         charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))!
            if !composition.handle(event, client: target) {
                if code == kVK_Delete, flags.intersection([.command, .control, .option]).isEmpty,
                   client.selection.length == 0, client.selection.location > 0 {
                    let ns = client.text as NSString
                    let del = NSRange(location: client.selection.location - 1, length: 1)
                    client.text = ns.replacingCharacters(in: del, with: "")
                    client.selection = NSRange(location: del.location, length: 0)
                } else if !text.isEmpty,
                          flags.intersection([.command, .control, .option]).isEmpty,
                          text.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control && $0.properties.generalCategory != .privateUse }) {
                    client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                }
            }
        }
        func resetClient(_ value: String = "", caret: Int? = nil) {
            composition.reset()
            client.reset(value, caret: caret)
        }
        composition.inputMode = .chinese
        // Bracket single-character selection ([ / ]) applies to Chinese words only, not English or date expansions.
        resetClient()
        for (c, s) in [(kVK_ANSI_N, "n"), (kVK_ANSI_I, "i"), (kVK_ANSI_H, "h"), (kVK_ANSI_A, "a"), (kVK_ANSI_O, "o")] { send(c, s) }
        send(kVK_ANSI_LeftBracket, "[")
        precondition(client.text == "你", "中文多字词按 [ 应以词定字取首字：\(client.text)")
        resetClient()
        for (c, s) in [(kVK_ANSI_N, "n"), (kVK_ANSI_I, "i"), (kVK_ANSI_H, "h"), (kVK_ANSI_A, "a"), (kVK_ANSI_O, "o")] { send(c, s) }
        send(kVK_ANSI_RightBracket, "]")
        precondition(client.text == "好", "中文多字词按 ] 应以词定字取末字：\(client.text)")
        resetClient()
        for (c, s) in [(kVK_ANSI_D, "d"), (kVK_ANSI_A, "a"), (kVK_ANSI_T, "t"), (kVK_ANSI_E, "e")] { send(c, s) }
        send(kVK_ANSI_LeftBracket, "[")
        precondition(client.text.contains("【") && client.text.count > 4, "日期扩展词按 [ 不应截断为单字符：\(client.text)")

        // Long-document `before` context aligns to 128-unit blocks for stable server-side KV prompt caching.
        precondition(CompositionTarget.beforeWindowStart(for: 0) == 0)
        precondition(CompositionTarget.beforeWindowStart(for: 256) == 0)
        precondition(CompositionTarget.beforeWindowStart(for: 257) == 128)
        precondition(CompositionTarget.beforeWindowStart(for: 383) == 128)
        precondition(CompositionTarget.beforeWindowStart(for: 384) == 256)
        precondition(CompositionTarget.beforeWindowStart(for: 511) == 256)
    }
}
