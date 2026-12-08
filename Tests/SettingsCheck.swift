import AppKit
import Carbon
import SQLite3

@main
enum SettingsCheck {
    static func press(_ code: Int, _ text: String, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                         isARepeat: false, keyCode: UInt16(code))!
    }

    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = directory.appendingPathComponent("settings.sqlite3")
        let settings = ShortcutSettings(databaseURL: db)
        let otherReader = ShortcutSettings(databaseURL: db)
        precondition(settings.loadError == nil && otherReader.loadError == nil)
        let space = press(kVK_Space, " ")
        let first = press(kVK_ANSI_1, "1")
        let custom = press(kVK_Return, "\r", flags: .option)
        precondition(settings.action(for: space) == .commit)
        precondition(settings.action(for: first) == .candidate(1))

        try settings.set(ShortcutKey(event: custom), for: .commit)
        precondition(settings.action(for: custom) == .commit)
        precondition(settings.action(for: space) == nil)
        precondition(settings.label(for: .commit) == "⌥↩")
        do {
            try settings.set(ShortcutKey(event: first), for: .commit)
            preconditionFailure("Duplicate binding accepted")
        } catch let error as ShortcutSettingsError {
            precondition(error.localizedDescription.contains("第 1 个候选"))
        }
        let deadline = Date().addingTimeInterval(2)
        while otherReader.action(for: custom) == nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(otherReader.action(for: custom) == .commit)
        let reopened = ShortcutSettings(databaseURL: db)
        precondition(reopened.label(for: .commit) == "⌥↩")
        precondition(reopened.action(for: custom) == .commit)
        precondition(reopened.action(for: first) == .candidate(1))
        let legacyURL = directory.appendingPathComponent("legacy.sqlite3")
        var legacy: OpaquePointer?
        precondition(sqlite3_open(legacyURL.path, &legacy) == SQLITE_OK)
        let tabChord = ShortcutKey(kVK_Tab, "Tab").chord
        let previousTrigger = ShortcutKey(kVK_ANSI_J, "J", modifiers: .option)
        precondition(sqlite3_exec(legacy, """
            CREATE TABLE shortcuts(action TEXT PRIMARY KEY, chord TEXT NOT NULL UNIQUE, label TEXT NOT NULL);
            INSERT INTO shortcuts VALUES('polish', '35:524288', '⌥P');
            INSERT INTO shortcuts VALUES('record', '2:524288', '⌥D');
            INSERT INTO shortcuts VALUES('suggest', '\(previousTrigger.chord)', '⌥J');
            INSERT INTO shortcuts VALUES('hideSuggestion', '\(ShortcutKey.globeKey.chord)', '地球键（Fn）');
            INSERT INTO shortcuts VALUES('confirmPolish', '\(ShortcutKey(kVK_F17, "F17").chord)', 'F17');
            INSERT INTO shortcuts VALUES('cancelPolish', '\(ShortcutKey(kVK_F18, "F18").chord)', 'F18');
            INSERT INTO shortcuts VALUES('commit', '\(tabChord)', 'Tab');
            CREATE TABLE gesture_shortcuts(action TEXT PRIMARY KEY, chord TEXT NOT NULL, label TEXT NOT NULL, gesture TEXT NOT NULL);
            INSERT INTO gesture_shortcuts VALUES('dictate', '\(ShortcutKey.languageKey.chord)', '中/英', 'hold');
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(legacy)
        let upgraded = ShortcutSettings(databaseURL: legacyURL)
        precondition(upgraded.gestures[.dictate] == .init(key: .globeKey, gesture: .hold))
        precondition(ShortcutKey.globeKey.chord == "63:0")
        precondition(upgraded.label(for: .commit) == "Tab" && upgraded.label(for: .acceptSuggestion) == "未绑定")
        let menu = press(kVK_Space, " ", flags: [.option, .command])
        for phase: InputPhase in [.idle, .english] {
            precondition(upgraded.action(for: menu, phase: phase) == .actionMenu)
            precondition(upgraded.action(for: press(kVK_ANSI_P, "p", flags: .option), phase: phase) == nil)
        }
        let escape = press(kVK_Escape, "\u{1b}")
        precondition(upgraded.action(for: escape, phase: .composing) == .cancel)
        precondition(upgraded.action(for: escape, phase: .suggesting) == nil)
        precondition(upgraded.action(for: escape, phase: .recording) == nil)
        precondition(upgraded.action(for: press(kVK_ANSI_D, "d", flags: .option), phase: .idle) == nil)
        do {
            try upgraded.set(ShortcutKey(kVK_Tab, "Tab"), for: .acceptSuggestion)
            preconditionFailure("接受联想与选词共用同一按键")
        } catch is ShortcutSettingsError {}
        let oldTrigger = press(kVK_ANSI_J, "j", flags: .option)
        for phase: InputPhase in [.idle, .composing, .suggesting, .english, .recording] {
            precondition(upgraded.action(for: oldTrigger, phase: phase) == nil)
        }
        try upgraded.set(previousTrigger, for: .acceptSuggestion)
        try upgraded.setGesture(.init(key: ShortcutKey(kVK_F18, "F18"), gesture: .single), for: .menu)
        try upgraded.setGesture(.init(key: .languageKey, gesture: .hold), for: .dictate)
        let reopenedLegacy = ShortcutSettings(databaseURL: legacyURL)
        precondition(reopenedLegacy.action(for: oldTrigger, phase: .suggesting) == .acceptSuggestion)
        precondition(reopenedLegacy.label(for: .commit) == "Tab")
        precondition(reopenedLegacy.gestures[.menu]?.key == ShortcutKey(kVK_F18, "F18"))
        precondition(reopenedLegacy.gestures[.dictate] == .init(key: .languageKey, gesture: .hold))
        // Upgrade both a cleared binding and a custom key on a simulated 0.3.0 database.
        for binding in [GestureBinding(key: .unbound, gesture: .hold),
                        GestureBinding(key: ShortcutKey(kVK_F18, "F18"), gesture: .double)] {
            try reopenedLegacy.setGesture(binding, for: .dictate)
            precondition(sqlite3_open(legacyURL.path, &legacy) == SQLITE_OK)
            precondition(sqlite3_exec(legacy, "PRAGMA user_version=0", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(legacy)
            precondition(ShortcutSettings(databaseURL: legacyURL).gestures[.dictate] == binding)
        }

        let unavailable = ShortcutSettings(databaseURL: directory)
        precondition(unavailable.loadError != nil && unavailable.action(for: space) == .commit)
        print("快捷键数据库检查通过（临时库）")
    }
}
