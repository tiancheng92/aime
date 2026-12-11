import AppKit
import Carbon
import InputMethodKit

// Keep the mock IMK client independent of the real foreground application's AX field.
func AXIsProcessTrusted() -> Bool { false }

private final class MockSystemClient: NSObject, IMKTextInput {
    var bundleID: String? = ""
    var text = ""
    var selection = NSRange(location: 0, length: 0)
    var marked = NSRange(location: NSNotFound, length: 0)
    var requiresExactReadsWithoutLength = false
    var staleMarkedOrigin: Int?
    var screenCaret: NSRect?
    var insertions = 0

    func reset(_ value: String = "", caret: Int? = nil) {
        text = value
        selection = NSRange(location: caret ?? value.utf16.count, length: 0)
        marked = NSRange(location: NSNotFound, length: 0)
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        insertions += 1
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let ns = text as NSString
        let target: NSRange
        if replacementRange.location != NSNotFound {
            target = replacementRange
        } else if marked.location != NSNotFound {
            target = marked
        } else {
            target = selection
        }
        let clamped = NSRange(location: min(max(0, target.location), ns.length),
                              length: min(max(0, target.length), max(0, ns.length - min(max(0, target.location), ns.length))))
        text = ns.replacingCharacters(in: clamped, with: value)
        marked = NSRange(location: NSNotFound, length: 0)
        selection = NSRange(location: clamped.location + value.utf16.count, length: 0)
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let ns = text as NSString
        let target: NSRange
        if replacementRange.location != NSNotFound {
            target = replacementRange
        } else if marked.location != NSNotFound {
            target = marked
        } else {
            target = selection
        }
        let clamped = NSRange(location: min(max(0, target.location), ns.length),
                              length: min(max(0, target.length), max(0, ns.length - min(max(0, target.location), ns.length))))
        text = ns.replacingCharacters(in: clamped, with: value)
        if value.isEmpty {
            marked = NSRange(location: NSNotFound, length: 0)
            selection = NSRange(location: clamped.location, length: 0)
        } else {
            marked = NSRange(location: clamped.location, length: value.utf16.count)
            let caret = min(max(0, selectionRange.location), value.utf16.count)
            selection = NSRange(location: clamped.location + caret, length: selectionRange.length)
        }
    }

    func selectedRange() -> NSRange { screenCaret == nil ? selection : NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange {
        if screenCaret != nil, marked.length > 0, marked.location != NSNotFound {
            return NSRange(location: 0, length: marked.length)
        }
        if let staleMarkedOrigin, marked.length > 0, marked.location != NSNotFound {
            return NSRange(location: staleMarkedOrigin, length: marked.length)
        }
        return marked
    }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        var actual = NSRange(location: NSNotFound, length: 0)
        guard let str = string(from: range, actualRange: &actual) else { return nil }
        return NSAttributedString(string: str)
    }
    func length() -> Int {
        if requiresExactReadsWithoutLength || screenCaret != nil { return 0 }
        return (text as NSString).length
    }
    func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable : Any]! {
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
        if screenCaret != nil { return nil }
        if staleMarkedOrigin != nil, marked.location != NSNotFound { return nil }
        let visible = text as NSString
        guard range.location >= 0, range.location <= visible.length else { return nil }
        if requiresExactReadsWithoutLength && range.length > visible.length - range.location {
            actualRange?.pointee = NSRange(location: 0, length: 0)
            return nil
        }
        let len = min(max(0, range.length), visible.length - range.location)
        let actual = NSRange(location: range.location, length: len)
        actualRange?.pointee = actual
        return visible.substring(with: actual)
    }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect { .zero }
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
        var imkResult: Result<Void, Error>?
        Task { @MainActor in
            do {
                try await testIMKSentenceWithoutLength()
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
        type(kVK_Space, " ")
        precondition(!editor.hasMarkedText() && editor.string == "你好", "本地候选未正常上屏，实际为 \(editor.string)")
        precondition(!panel.isVisible, "上屏后候选窗仍然可见")

        // Reconvert: ⌘` on selected Chinese composes its reading again; nothing selected switches input sources.
        let reconvertChord = ShortcutKey(kVK_ANSI_Grave, "`", modifiers: .command).chord
        precondition(settings.gestureActions(for: reconvertChord) == [.single: .reconvert], "反查默认应为 ⌘` 单按")
        final class Switches: @unchecked Sendable { var count = 0 }
        let switches = Switches()
        editor.composition.switchInputSource = { switches.count += 1 }
        func reconvertKey() {
            _ = editor.composition.gestureKey(reconvertChord, pressed: true, target: .trial(editor))
            _ = editor.composition.gestureKey(reconvertChord, pressed: false, target: .trial(editor))
        }
        func selectionWords() -> [String] { row.arrangedSubviews.compactMap { ($0 as? NSButton)?.toolTip } }
        editor.string = "我想去西安旅游"
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        reconvertKey()
        precondition(editor.hasMarkedText() && editor.string == "我想去xi'an旅游" && switches.count == 0,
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
        // Nothing selected: switch input sources. Non-Chinese selection: explain, do not switch.
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        reconvertKey()
        precondition(switches.count == 1 && !editor.hasMarkedText(), "没有选中文字时应切换输入法")
        editor.string = "重庆 OK"
        editor.setSelectedRange(NSRange(location: 0, length: 5))
        reconvertKey()
        precondition(switches.count == 1 && editor.string == "重庆 OK" && !editor.hasMarkedText(), "非中文选区不应切换输入法或改动文字")
        editor.composition.switchInputSource = {}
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
        let middle = row.arrangedSubviews[1] as! NSButton
        let third = row.arrangedSubviews[2] as! NSButton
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
        third.mouseExited(with: oldMotion)
        precondition(panel.selectedSlot == 2)
        panel.highlight(slot: 0)
        third.mouseMoved(with: oldMotion)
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
        type(kVK_ANSI_N, "n")
        type(kVK_Escape, "\u{1b}")
        precondition(!editor.hasMarkedText() && editor.string == "你好", "取消未删除组合")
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

        try settings.set(ShortcutKey(kVK_Tab, "Tab", modifiers: .shift), for: .commit)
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
        for _ in 1..<all.count { type(kVK_DownArrow, "\u{f701}") }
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
        precondition(cols >= 2 && buttons.count > cols + 1 && panel.selectedSlot == 1 &&
                     buttons[1].toolTip == initialWords[1] && buttons[1].isAccessibilitySelected())
        let firstRect = buttons[0].convert(buttons[0].bounds, to: nil)
        let nextRow = buttons[cols].convert(buttons[cols].bounds, to: nil)
        precondition(nextRow.maxY <= firstRect.minY + 1, "第二行应在首行下方")
        type(kVK_DownArrow, "\u{f701}")
        precondition(panel.selectedSlot == cols + 1)
        type(kVK_LeftArrow, "\u{f702}")
        precondition(panel.selectedSlot == cols)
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
        precondition(editor.string == beforeArrows + numberedWord && !editor.hasMarkedText() && !panel.isVisible,
                     "数字键应直接选中高亮所在行的对应候选")

        letters("shi")
        precondition(!row.isHidden && panel.selectedSlot == 0, "新一轮组字应恢复单行")
        type(kVK_ANSI_Equal, "=")
        panel.contentView?.layoutSubtreeIfNeeded()
        let secondRowButton = gridButtons()[panel.columnCount]
        let clickedWord = secondRowButton.toolTip!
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
        let p95 = deltas.sorted()[Int(ceil(Double(deltas.count) * 0.95)) - 1]
        print("试打窗口已验证分词、展开候选后的导航和上屏、局部改词、取消、混输与自定义快捷键。热输入 \(deltas.count) 次，从分发按键到同步更新候选窗 p95 为 \(String(format: "%.2f", p95)) 毫秒。")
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
        let expected = [NSRange(location: 0, length: 1), NSRange(location: "gongshi🙂".utf16.count, length: 1)]
        precondition(inserted == expected, "未知长度的宿主应只记录核实的文末追加，实际范围为 \(inserted)")
        let days = try stats.days()
        precondition(days.first?.characters == expected.count)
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
        print("IMK 未提供文档长度时，段中和文末取句、单次替换及旧结果作废检查通过。")
    }

    static func testIMKOfflineAssistance(resources: URL, temp: URL) async throws {
        let db = temp.appendingPathComponent("imk.sqlite3")
        let ai = AISettings(databaseURL: db)
        let engine = PinyinEngine(resources: resources, userDirectory: temp.appendingPathComponent("rime"), databaseURL: db)
        let composition = PinyinComposition(engine: engine, settings: ShortcutSettings(databaseURL: db),
                                            aiSettings: ai, service: AIService(settings: ai))
        defer { composition.reset() }
        let first = MockSystemClient(), second = MockSystemClient()
        let input = "womenmingtianjian"
        // Keep the real decoder's answer distinct from the first ordinary candidate.
        try PinyinLexicon(url: db).upsertPersonalWord(code: input, term: "我门名田见", uses: 99)
        func send(_ client: MockSystemClient, _ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                       isARepeat: false, keyCode: UInt16(code))!
            return composition.handle(key, client: .system(client))
        }
        func compose(_ spelling: String, initialCaret: Int = 0) {
            composition.reset()
            first.reset(caret: initialCaret)
            for character in spelling {
                precondition(send(first, letterKeys[Int(character.asciiValue! - 97)], String(character)))
            }
            precondition(first.text == spelling && first.marked.length == spelling.utf16.count)
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func panelViews() -> [NSView] {
            guard let view = NSApp.windows.compactMap({ $0 as? CandidateWindow }).first(where: \.isVisible)?.contentView
            else { return [] }
            return descendants(view).filter { !$0.isHiddenOrHasHiddenAncestor }
        }
        func waitFor(_ message: String, _ ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !ready() && Date() < deadline { try await Task.sleep(for: .milliseconds(12)) }
            precondition(ready(), message)
        }
        func showSentence() async throws {
            compose(input)
            try await waitFor("IMK 未显示本机整句") {
                panelViews().compactMap { $0 as? NSTextView }.contains { $0.string.contains("我们明天见") }
            }
        }

        // A second IMK client may have exactly the same preedit, document and caret.
        try await showSentence()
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
        precondition(send(first, kVK_ANSI_1, "1"))
        try await waitFor("返回 IMK 回调后未上屏预测词") { first.text == "明天" + chosen }
        let field = AXUIElementCreateApplication(1001)
        let timeout = CompositionTarget.FocusedElementLookup.unavailable(.cannotComplete)
        precondition(timeout.matches(field, allowTransientTimeout: true))
        precondition(!timeout.matches(field, allowTransientTimeout: false))
        precondition(!CompositionTarget.FocusedElementLookup.element(AXUIElementCreateApplication(1002)).matches(field))
        // A terminal may have no readable document or logical offsets, only a screen caret.
        first.screenCaret = NSRect(x: 80, y: 100, width: 1, height: 18)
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
        try store.setPredictionCount(20)
        try store.setCandidatePageSize(9)
        try await showPrediction()
        func pageWords() -> [String] { panelViews().compactMap { ($0 as? NSButton)?.toolTip } }
        let predicted = await OfflineInput.shared.predictions(resources: resources, context: "明天", limit: 20)
        // 20 is a limit: weak words are dropped instead of padding the list.
        precondition(predicted.count > 9 && predicted.count <= 20 && pageWords() == Array(predicted.prefix(9)),
                     "「明天」的预测数量异常：\(predicted)")
        let rows = Array(stride(from: 0, to: predicted.count, by: 9))
        let backRow = rows[rows.count - 2]
        let steps = [(kVK_ANSI_Equal, "=", 0)] + rows.dropFirst().map { (kVK_ANSI_Equal, "=", $0) }
            + [(kVK_ANSI_Minus, "-", backRow)]
        for (key, symbol, start) in steps {
            precondition(send(first, key, symbol))
            try await waitFor("导航后残留了临时组字或高亮行错误") {
                let buttons = panelViews().compactMap { $0 as? NSButton }
                return first.text == "明天" && first.marked.length == 0 && pageWords() == predicted &&
                    buttons.first(where: { $0.isAccessibilitySelected() })?.toolTip == predicted[start]
            }
        }
        precondition(send(first, kVK_ANSI_9, "9") && first.text == "明天" + predicted[backRow + 8],
                     "倒数第二行的编号 9 应上屏该行第 9 个预测词")
        try await showPrediction()
        precondition(send(first, kVK_ANSI_Equal, "=") && send(first, kVK_ANSI_Equal, "=") &&
                     send(first, kVK_ANSI_1, "1") && first.text == "明天" + predicted[9] && first.marked.length == 0,
                     "连续展开、下移、选词不应丢键或残留临时组字")
        first.screenCaret = .zero
        commitWord()
        try await Task.sleep(for: .milliseconds(120))
        precondition(panelViews().isEmpty && !send(first, kVK_Space, " "), "没有文本和光标位置时不应拦截空格")
        print("模拟 IMK 通过跨客户端切换、光标移动、整句失效、过期起点、无应用标识及仅提供屏幕光标的预测检查。")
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
