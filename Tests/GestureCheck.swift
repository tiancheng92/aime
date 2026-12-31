import AppKit
import Carbon

@main
enum GestureCheck {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = directory.appendingPathComponent("settings.sqlite3")
        let settings = ShortcutSettings(databaseURL: db)
        precondition(settings.loadError == nil && settings.usesLanguageKey)
        precondition(settings.gestures(for: .convert) == GestureAction.convert.standards)
        precondition(settings.gestures(for: .menu) == GestureAction.menu.standards)
        precondition(settings.gestures(for: .dictate) == GestureAction.dictate.standards)
        precondition(settings.gesture(for: .completion) == .init(key: .backtab, gesture: .single))
        precondition(settings.gesture(for: .completion, slot: 1) == .init(key: .unbound, gesture: .double))
        precondition(settings.usesCompletionBacktab && GestureAction.completion.allowedGestures == [.single, .double])
        try settings.setGesture(.init(key: .shift, gesture: .double), for: .completion, slot: 1)
        let saved = ShortcutSettings(databaseURL: db)
        precondition(saved.usesShiftGesture && saved.usesCompletionBacktab)
        precondition(saved.gestureActions(for: ShortcutKey.shift.chord) == [.double: .completion])
        do {
            try settings.setGesture(.init(key: .shift, gesture: .hold), for: .dictate)
            preconditionFailure("不能占用长按 Shift")
        } catch is ShortcutSettingsError {}
        try settings.setGesture(.init(key: .globeKey, gesture: .double), for: .completion, slot: 1)
        precondition(!settings.usesShiftGesture)
        let optCmdSpace = ShortcutKey(kVK_Space, "空格", modifiers: [.command, .option])
        precondition(settings.gesture(for: .menu, slot: 0) == .init(key: .languageKey, gesture: .double))
        precondition(settings.gesture(for: .menu, slot: 1) == .init(key: .unbound, gesture: .single))
        precondition(settings.gesture(for: .reconvert, slot: 0)
                     == .init(key: ShortcutKey(kVK_ANSI_Grave, "`", modifiers: .command), gesture: .single))
        precondition(settings.gesture(for: .dictate, slot: 0) == .init(key: .globeKey, gesture: .hold))
        precondition(settings.gestureActions(for: ShortcutKey.languageKey.chord) == [.single: .convert, .double: .menu])
        precondition(ShortcutAction.toggleEnglish.standard == ShortcutKey(kVK_Space, "空格", modifiers: .control))
        // Action menu allows single Opt+Cmd+Space in slot 2 while keeping double 中/英 in slot 1.
        try settings.setGesture(.init(key: optCmdSpace, gesture: .single), for: .menu, slot: 1)
        let reopened = ShortcutSettings(databaseURL: db)
        precondition(reopened.gestureActions(for: ShortcutKey.globeKey.chord) == [.double: .completion, .hold: .dictate])
        do {
            try settings.setGesture(.init(key: .backtab, gesture: .single), for: .menu, slot: 1)
            preconditionFailure("联想补全应检查手势冲突")
        } catch is ShortcutSettingsError {}
        do {
            try settings.setGesture(.init(key: .backtab, gesture: .hold), for: .completion)
            preconditionFailure("联想补全不应允许长按")
        } catch is ShortcutSettingsError {}
        precondition(reopened.gesture(for: .menu, slot: 0) == .init(key: .languageKey, gesture: .double))
        precondition(reopened.gesture(for: .menu, slot: 1) == .init(key: optCmdSpace, gesture: .single))
        precondition(reopened.gestureActions(for: optCmdSpace.chord) == [.single: .menu])
        precondition(reopened.gestureActions(for: ShortcutKey.languageKey.chord) == [.single: .convert, .double: .menu])
        // Duplicate same-action slot rejected.
        do {
            try settings.setGesture(.init(key: optCmdSpace, gesture: .single), for: .menu, slot: 0)
            preconditionFailure("同一动作的两条快捷键不得重复绑定")
        } catch is ShortcutSettingsError {}
        // Cross-action same key & gesture rejected.
        do {
            try settings.setGesture(.init(key: .languageKey, gesture: .single), for: .menu, slot: 1)
            preconditionFailure("同一键位和手势只允许一个动作")
        } catch is ShortcutSettingsError {}
        // Disallowed gesture types rejected.
        do {
            try settings.setGesture(.init(key: .globeKey, gesture: .hold), for: .menu, slot: 1)
            preconditionFailure("动作菜单不允许长按")
        } catch is ShortcutSettingsError {}
        do {
            try settings.setGesture(.init(key: ShortcutKey(kVK_F15, "F15"), gesture: .single), for: .dictate, slot: 1)
            preconditionFailure("听写仅允许长按")
        } catch is ShortcutSettingsError {}
        // Gesture cannot collide with normal shortcut bindings.
        do {
            try settings.setGesture(.init(key: ShortcutAction.toggleEnglish.standard, gesture: .single), for: .menu, slot: 1)
            preconditionFailure("手势应检查既有快捷键冲突")
        } catch is ShortcutSettingsError {}
        for action in GestureAction.allCases {
            for slot in 0..<GestureAction.slotCount {
                try settings.setGesture(.init(key: .unbound, gesture: action.standard(slot: slot).gesture),
                                        for: action, slot: slot)
            }
        }
        precondition(!settings.usesLanguageKey && !settings.usesGlobeGesture && !settings.usesCompletionBacktab)

        let detector = ShortcutGestureRecognizer()
        var result: [String] = []
        func down(_ actions: [ShortcutGesture: GestureAction]) {
            detector.down("F20", actions: actions) { action, released in
                result.append(action.rawValue + (released ? ".up" : ""))
            }
        }
        func up() { precondition(detector.up("F20")) }
        func wait(_ duration: Double) { RunLoop.current.run(until: Date(timeIntervalSinceNow: duration)) }
        // Single-only chord fires immediately on down and consumes its matching up.
        down([.single: .menu])
        precondition(result == ["menu"])
        up()
        precondition(result == ["menu"])
        result = []
        down([.single: .convert, .hold: .dictate]); up()
        precondition(result == ["convert"])
        let all: [ShortcutGesture: GestureAction] = [.single: .convert, .double: .menu, .hold: .dictate]
        result = []; down(all); up(); precondition(result.isEmpty)
        down(all); up(); wait(0.29); precondition(result == ["menu"])
        result = []; down(all); up(); wait(0.29); precondition(result == ["convert"])
        result = []; down(all); down(all); wait(0.45); down(all); up()
        precondition(result == ["dictate", "dictate.up"])
        result = []; down(all); up(); detector.cancel(); wait(0.29); precondition(result.isEmpty)

        var cancellations = 0
        result = []
        detector.down("F20", actions: all, cancelHeldRecording: { cancellations += 1 }) { action, release in
            result.append(action.rawValue + (release ? ".up" : ""))
        }
        wait(0.45); detector.cancel()
        precondition(cancellations == 1 && !detector.up("F20") && result == ["dictate"])

        var shift = ShiftTapState()
        func edge(_ code: Int, _ flags: NSEvent.ModifierFlags, _ time: TimeInterval,
                  type: NSEvent.EventType = .flagsChanged) -> ShiftTapState.Edge? {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: time,
                                        windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                        isARepeat: false, keyCode: UInt16(code))!
            return shift.consume(event)
        }
        for key in [kVK_Shift, kVK_RightShift] {
            precondition(edge(key, .shift, 1) == nil && edge(key, .shift, 1) == nil)
            precondition(edge(key, [], 1.08) == .tap && edge(key, [], 1.08) == nil)
            precondition(edge(key, .shift, 2) == nil && edge(key, [], 2.6) == .cancelled)
            for chord in [kVK_ANSI_A, kVK_LeftArrow, kVK_Tab] {
                precondition(edge(key, .shift, 3) == nil && edge(chord, .shift, 3.02, type: .keyDown) == .cancelled)
                precondition(edge(key, [], 3.06) == nil)
            }
            precondition(edge(key, [.shift, .command], 4) == .cancelled && edge(key, [], 4.1) == nil)
        }
        precondition(edge(kVK_Shift, .shift, 5) == nil && edge(kVK_RightShift, .shift, 5.03) == .cancelled)
        precondition(edge(kVK_RightShift, .shift, 5.06) == nil && edge(kVK_Shift, [], 5.09) == .cancelled)

        let src = CapsLockMapping.source, dst = CapsLockMapping.destination
        let userCaps = [src: CapsLockMapping.caps, dst: 0x7000000E0]
        let other = [src: 0x70000002B, dst: 0x70000004C]
        let custom = [other, userCaps]
        let mapped = [src: CapsLockMapping.caps, dst: CapsLockMapping.f20]
        let active = CapsLockMapping.replacingCaps(in: custom, with: [mapped])
        precondition(NSArray(array: active).isEqual(to: [other, mapped]))
        let added = [src: 0x7000000E6, dst: 0x7000000E7]
        precondition(NSArray(array: CapsLockMapping.replacingCaps(in: active + [added], with: [userCaps]))
            .isEqual(to: [other, userCaps, added]))
        precondition(NSArray(array: CapsLockMapping.replacingCaps(in: [mapped, other], with: [])).isEqual(to: [other]))
        let domain = "ai-ime-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var first: [CapsLockMapping.Entry] = custom, second: [CapsLockMapping.Entry] = []
        var allowWrite = true
        let keyboards = [
            CapsLockMapping.Keyboard(id: "1", read: { first }, write: { value in
                guard allowWrite else { return false }; first = value; return true
            }),
            CapsLockMapping.Keyboard(id: "2", read: { second }, write: { second = $0; return true })
        ]
        var owner: CapsLockMapping? = CapsLockMapping(defaults: defaults, keyboards: { keyboards })
        allowWrite = false
        owner?.update(enabled: true)
        precondition(owner?.errorMessage != nil && NSArray(array: first).isEqual(to: custom))
        allowWrite = true
        owner?.update(enabled: true)
        precondition(NSArray(array: first).isEqual(to: [other, mapped]) && NSArray(array: second).isEqual(to: [mapped]))
        first.append(added)
        owner = nil
        final class Devices { var connected: [CapsLockMapping.Keyboard] = [] }
        let devices = Devices()
        devices.connected = keyboards
        let restarted = CapsLockMapping(defaults: defaults, keyboards: { devices.connected })
        restarted.update(enabled: false)
        precondition(NSArray(array: first).isEqual(to: [other, userCaps, added]) && second.isEmpty)
        restarted.update(enabled: true)

        // Wake can clear the mapping without changing the keyboard's registry ID.
        first = [other, added]
        second = []
        allowWrite = false
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        wait(0.3)
        precondition(restarted.errorMessage != nil && NSArray(array: second).isEqual(to: [mapped]))
        allowWrite = true
        restarted.update(enabled: true)
        precondition(restarted.errorMessage == nil && NSArray(array: first).isEqual(to: [other, added, mapped]))
        restarted.update(enabled: false)
        precondition(NSArray(array: first).isEqual(to: [other, added, userCaps]) && second.isEmpty)

        // Reconnect with a new registry ID and restore the original binding on the first keyboard.
        devices.connected = [keyboards[0]]
        restarted.update(enabled: true)
        first = custom
        devices.connected.append(CapsLockMapping.Keyboard(id: "3", read: { second }, write: { second = $0; return true }))
        wait(3.2)
        precondition(NSArray(array: first).isEqual(to: active) && NSArray(array: second).isEqual(to: [mapped]))
        let newCaps = [src: CapsLockMapping.caps, dst: 0x7000000E7]
        first = [other, newCaps]
        restarted.update(enabled: true)
        precondition(NSArray(array: first).isEqual(to: [other, newCaps]))
        restarted.update(enabled: false)
        precondition(NSArray(array: first).isEqual(to: [other, newCaps]) && second.isEmpty)
        print("快捷手势、冲突、关闭绑定和原有键盘映射的合并恢复检查通过。")
    }
}
