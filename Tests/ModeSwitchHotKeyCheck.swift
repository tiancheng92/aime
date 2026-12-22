import AppKit
import Carbon

@main
enum ModeSwitchHotKeyCheck {
    static func main() {
        let space = ShortcutKey(kVK_Space, "空格", modifiers: .command)
        func target(_ binding: ShortcutKey?, requested: pid_t? = 42, front: pid_t? = 42) -> ModeSwitchHotKey.Target? {
            ModeSwitchHotKey.Target(pid: requested, binding: binding, frontPID: front)
        }
        let plain = target(space)
        precondition(plain?.pid == 42)
        precondition(plain?.code == UInt32(kVK_Space) && plain?.modifiers == UInt32(cmdKey))
        let all = ShortcutKey(kVK_ANSI_E, "E", modifiers: [.shift, .option, .control, .command])
        precondition(target(all)?.modifiers == UInt32(cmdKey | shiftKey | optionKey | controlKey))
        precondition(target(nil) == nil && target(space, requested: nil) == nil)
        precondition(target(space, front: nil) == nil && target(space, front: 98) == nil)
        precondition(target(space, requested: 98, front: 98)?.pid == 98)
        precondition(target(space, requested: 0, front: 0) == nil)
        precondition(target(ShortcutAction.toggleEnglish.standard) == nil)
        let enter = ShortcutKey(kVK_Return, "↩")
        let escape = ShortcutKey(kVK_Escape, "Esc")
        for key in [enter, escape, ShortcutAction.toggleEnglish.standard] {
            precondition(target(key) == nil)
            let scoped = ModeSwitchHotKey.Target(pid: 42, binding: key, frontPID: 42, requiresCommand: false)
            precondition(scoped != nil)
            precondition(ModeSwitchHotKey.Target(pid: 42, binding: key, frontPID: 43, requiresCommand: false) == nil)
        }
        precondition(ModeSwitchHotKey.Target(pid: 42, binding: enter, frontPID: 42, requiresCommand: false)?.modifiers == 0)
        precondition(target(ShortcutKey(chord: "x:1", label: "无效")) == nil)
        precondition(target(ShortcutKey(chord: "49:18446744073709551615", label: "无效")) == nil)

        var globe = GlobeKeyState()
        func edge(_ type: CGEventType, _ code: Int, _ flags: CGEventFlags = [], repeatKey: Bool = false,
                  duplicateRelease: Bool = false) -> GlobeKeyState.Edge? {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: type != .keyUp)!
            event.type = type
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
            let native = NSEvent(cgEvent: event)!
            precondition(globe.isRedundantRelease(native) == duplicateRelease)
            return globe.consume(native)
        }
        precondition(edge(.keyDown, kVK_LeftArrow, .maskSecondaryFn) == nil && !globe.isDown)
        precondition(edge(.flagsChanged, kVK_Function, .maskSecondaryFn) == .pressed)
        precondition(edge(.flagsChanged, kVK_Function, .maskSecondaryFn) == nil)
        precondition(edge(.keyDown, kVK_Function, .maskSecondaryFn, repeatKey: true) == nil)
        precondition(edge(.flagsChanged, kVK_Function) == .released)
        precondition(edge(.flagsChanged, kVK_Function, duplicateRelease: true) == nil)
        precondition(edge(.keyUp, kVK_Function, duplicateRelease: true) == nil)
        precondition(edge(.keyUp, kVK_ANSI_A) == nil)
        precondition(edge(.keyDown, kVK_Function) == .pressed)
        precondition(edge(.keyUp, kVK_Function) == .released)
        precondition(edge(.flagsChanged, kVK_Function, .maskSecondaryFn) == .pressed)
        precondition(edge(.keyDown, kVK_LeftArrow, .maskSecondaryFn) == .cancelled && globe.isDown)
        precondition(edge(.flagsChanged, kVK_Function) == nil && !globe.isDown)
        precondition(edge(.flagsChanged, kVK_Function, [.maskSecondaryFn, .maskControl]) == nil && globe.isDown)
        precondition(edge(.flagsChanged, kVK_Function) == nil && !globe.isDown)
        precondition(globe.consume(.down(modified: false), at: 0) == .pressed)
        precondition(globe.consume(.chord, at: 0) == .cancelled)
        precondition(globe.consume(.up, at: 0) == nil)
        print("地球键的修饰事件、键盘边沿、自动重复和 Fn 组合检查通过。")

        let current = EventHotKeyID(signature: 1, id: 2)
        let old = EventHotKeyID(signature: 1, id: 1)
        let other = EventHotKeyID(signature: 99, id: 2)
        let down = UInt32(kEventHotKeyPressed), up = UInt32(kEventHotKeyReleased)
        var state = ModeSwitchHotKey.PressState(id: current)
        precondition(state.shouldToggle(id: old, kind: down) == nil)
        precondition(state.shouldToggle(id: other, kind: down) == nil)
        precondition(state.shouldToggle(id: current, kind: down) == true)
        precondition(state.shouldToggle(id: old, kind: up) == nil)
        precondition(state.shouldToggle(id: current, kind: down) == false)
        precondition(state.shouldToggle(id: current, kind: up) == false)
        precondition(state.shouldToggle(id: current, kind: down) == true)
        print("通用切换热键的前台进程校验、键位匹配、按住去重、释放和过期事件检查通过。")
    }
}
