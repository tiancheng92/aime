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
        precondition(settings.gestures[.convert] == GestureAction.convert.standard)
        precondition(settings.gestures[.dictate] == .init(key: .globeKey, gesture: .hold) && settings.gestures[.menu]?.key == .unbound)
        do {
            try settings.setGesture(.init(key: .globeKey, gesture: .hold), for: .menu)
            preconditionFailure("地球键长按已用于听写")
        } catch is ShortcutSettingsError {}
        try settings.setGesture(.init(key: .languageKey, gesture: .double), for: .menu)
        let reopened = ShortcutSettings(databaseURL: db)
        precondition(reopened.gestures[.menu]?.key == .languageKey && reopened.gestures[.menu]?.gesture == .double)
        do {
            try settings.setGesture(.init(key: .languageKey, gesture: .single), for: .menu)
            preconditionFailure("同一键位和手势只允许一个动作")
        } catch is ShortcutSettingsError {}
        do {
            try settings.setGesture(.init(key: ShortcutAction.actionMenu.standard, gesture: .hold), for: .menu)
            preconditionFailure("手势应检查既有快捷键冲突")
        } catch is ShortcutSettingsError {}
        for action in GestureAction.allCases {
            try settings.setGesture(.init(key: .unbound, gesture: action.standard.gesture), for: action)
        }
        precondition(!settings.usesLanguageKey)

        let detector = ShortcutGestureRecognizer()
        var result: [String] = []
        func down(_ actions: [ShortcutGesture: GestureAction]) {
            detector.down("F20", actions: actions) { action, released in
                result.append(action.rawValue + (released ? ".up" : ""))
            }
        }
        func up() { precondition(detector.up("F20")) }
        func wait(_ duration: Double) { RunLoop.current.run(until: Date(timeIntervalSinceNow: duration)) }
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
        let restarted = CapsLockMapping(defaults: defaults, keyboards: { keyboards })
        restarted.update(enabled: false)
        precondition(NSArray(array: first).isEqual(to: [other, userCaps, added]) && second.isEmpty)
        restarted.update(enabled: true)
        let newCaps = [src: CapsLockMapping.caps, dst: 0x7000000E7]
        first = [other, newCaps]
        restarted.update(enabled: false)
        precondition(NSArray(array: first).isEqual(to: [other, newCaps]) && second.isEmpty)
        print("快捷手势、冲突、关闭绑定和原有键盘映射的合并恢复检查通过。")
    }
}
