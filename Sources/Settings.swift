import AppKit
import Carbon
import SQLite3

enum InputPhase: Hashable {
    case idle, composing, suggesting, english, recording
}

enum ShortcutAction: Hashable {
    case commit, previousPage, nextPage, insertRaw, cancel
    case candidate(Int)
    case toggleEnglish, acceptSuggestion, actionMenu

    static let all: [Self] = [.commit] + (1...9).map(Self.candidate)
        + [.previousPage, .nextPage, .insertRaw, .cancel, .toggleEnglish, .acceptSuggestion, .actionMenu]

    var phases: Set<InputPhase> {
        switch self {
        case .commit, .candidate, .previousPage, .nextPage, .insertRaw: return [.composing, .suggesting]
        case .cancel: return [.composing]
        case .toggleEnglish: return [.idle, .composing, .suggesting, .english]
        case .acceptSuggestion: return [.suggesting]
        case .actionMenu: return [.idle, .english]
        }
    }

    var id: String {
        switch self {
        case .commit: return "commit"
        case .candidate(let n): return "candidate.\(n)"
        case .previousPage: return "previousPage"
        case .nextPage: return "nextPage"
        case .insertRaw: return "insertRaw"
        case .cancel: return "cancel"
        case .toggleEnglish: return "toggleEnglish"
        case .acceptSuggestion: return "acceptSuggestion"
        case .actionMenu: return "actionMenu"
        }
    }

    var title: String {
        switch self {
        case .commit: return "选取当前候选"
        case .candidate(let n): return "选取第 \(n) 个候选"
        case .previousPage: return "上一行／收起候选"
        case .nextPage: return "展开候选／下一行"
        case .insertRaw: return "原样输入拼音"
        case .cancel: return "取消组合"
        case .toggleEnglish: return "中英文切换"
        case .acceptSuggestion: return "接受 AI 建议"
        case .actionMenu: return "打开 AI 动作菜单"
        }
    }

    var standard: ShortcutKey {
        switch self {
        case .commit: return ShortcutKey(kVK_Space, "空格")
        case .candidate(let n):
            let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                          kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
            return ShortcutKey(digits[n - 1], String(n))
        case .previousPage: return ShortcutKey(kVK_ANSI_Minus, "-")
        case .nextPage: return ShortcutKey(kVK_ANSI_Equal, "=")
        case .insertRaw: return ShortcutKey(kVK_Return, "↩")
        case .cancel: return ShortcutKey(kVK_Escape, "Esc")
        case .toggleEnglish: return ShortcutKey(kVK_ANSI_E, "E", modifiers: .option)
        case .acceptSuggestion: return ShortcutKey(kVK_Tab, "Tab")
        case .actionMenu: return ShortcutKey(kVK_Space, "空格", modifiers: [.command, .option])
        }
    }
}

enum ShortcutGesture: String, CaseIterable {
    case single, double, hold
    var title: String {
        switch self { case .single: return "单按"; case .double: return "双按"; case .hold: return "长按" }
    }
}

enum GestureAction: String, CaseIterable {
    case convert, menu, dictate
    var title: String {
        switch self { case .convert: return "直接转换／换词"; case .menu: return "动作菜单"; case .dictate: return "听写" }
    }
    var standard: GestureBinding {
        switch self {
        case .convert: return GestureBinding(key: .languageKey, gesture: .single)
        case .menu: return GestureBinding(key: .unbound, gesture: .double)
        case .dictate: return GestureBinding(key: .globeKey, gesture: .hold)
        }
    }
}

struct GestureBinding: Equatable {
    let key: ShortcutKey
    let gesture: ShortcutGesture
}

struct ShortcutKey: Equatable {
    static let globeKey = ShortcutKey(kVK_Function, "地球键（Fn）")
    static let languageKey = ShortcutKey(kVK_F20, "中/英")
    static let unbound = ShortcutKey(chord: "", label: "未绑定")
    let chord: String
    let label: String

    static func chord(code: Int, modifiers: NSEvent.ModifierFlags) -> String {
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        return "\(code):\(flags.rawValue)"
    }

    init(_ code: Int, _ name: String, modifiers: NSEvent.ModifierFlags = []) {
        chord = Self.chord(code: code, modifiers: modifiers)
        let symbols: [(NSEvent.ModifierFlags, String)] = [
            (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")
        ]
        label = symbols.filter { modifiers.contains($0.0) }.map { $0.1 }.joined() + name
    }

    init(event: NSEvent) {
        let code = Int(event.keyCode)
        if code == kVK_Function {
            self.init(code, Self.globeKey.label, modifiers: event.modifierFlags)
            return
        }
        let names = [kVK_F20: "中/英", kVK_Space: "空格", kVK_Return: "↩", kVK_Escape: "Esc", kVK_Tab: "Tab",
                     kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←",
                     kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
                     kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
                     kVK_Home: "Home", kVK_End: "End", kVK_ANSI_KeypadEnter: "Enter"]
        let raw = event.characters(byApplyingModifiers: [])?.uppercased() ?? ""
        let printable = !raw.isEmpty && raw.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .privateUse && !CharacterSet.controlCharacters.contains($0)
        }
        self.init(code, names[code] ?? (printable ? raw : "键 \(code)"), modifiers: event.modifierFlags)
    }

    init(chord: String, label: String) {
        self.chord = chord
        self.label = label
    }
}

struct ShortcutSettingsError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class ShortcutSettings {
    static let shared = ShortcutSettings(databaseURL: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIME/settings.sqlite3"))

    private static let changed = Notification.Name("io.github.tiancheng92.inputmethod.aime.shortcutSettingsChanged")
    private let databaseURL: URL
    private var database: OpaquePointer?
    private var observer: NSObjectProtocol?
    private var bindings = Dictionary(uniqueKeysWithValues: ShortcutAction.all.map { ($0, $0.standard) })
    private(set) var gestures = Dictionary(uniqueKeysWithValues: GestureAction.allCases.map { ($0, $0.standard) })
    var usesLanguageKey: Bool { gestures.values.contains { $0.key.chord.hasPrefix("\(kVK_F20):") } }
    var onBindingsChanged: (() -> Void)?
    func key(for action: ShortcutAction) -> ShortcutKey? { bindings[action] }
    var modeToggleKey: ShortcutKey? { bindings[.toggleEnglish] }
    var actionMenuKey: ShortcutKey? { bindings[.actionMenu] }
    private(set) var loadError: String?

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
        do {
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK else {
                throw ShortcutSettingsError("无法打开快捷键数据库。")
            }
            sqlite3_busy_timeout(database, 1500)
            try execute("BEGIN IMMEDIATE")
            do {
                try execute("CREATE TABLE IF NOT EXISTS shortcut_bindings (action TEXT PRIMARY KEY, chord TEXT NOT NULL, label TEXT NOT NULL)")
                try execute("CREATE TABLE IF NOT EXISTS gesture_shortcuts (action TEXT PRIMARY KEY, chord TEXT NOT NULL, label TEXT NOT NULL, gesture TEXT NOT NULL)")
                var hasLegacy = false
                try execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='shortcuts'") { _ in hasLegacy = true }
                if hasLegacy {
                    try execute("INSERT OR IGNORE INTO shortcut_bindings SELECT action, chord, label FROM shortcuts")
                }
                try execute("DELETE FROM shortcut_bindings WHERE action IN ('polish','record','stopRecording','confirmTranscript','cancelRecording')")
                // Migrate the old default once so explicitly rebinding Caps Lock later survives restart.
                var version: Int32 = 0
                try execute("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }
                if version == 0 {
                    let globe = ShortcutKey.globeKey
                    try execute("""
                        UPDATE gesture_shortcuts SET chord=?, label=?
                        WHERE action='dictate' AND gesture='hold' AND chord=?
                          AND NOT EXISTS (SELECT 1 FROM gesture_shortcuts WHERE gesture='hold' AND chord=?)
                          AND NOT EXISTS (SELECT 1 FROM shortcut_bindings WHERE chord=?
                                            AND action NOT IN ('suggest','hideSuggestion','confirmPolish','cancelPolish'))
                        """, [globe.chord, globe.label, ShortcutKey.languageKey.chord, globe.chord, globe.chord])
                    try execute("PRAGMA user_version = 1")
                }
                bindings = [:]
                try reload(requireAll: false)
                for action in ShortcutAction.all where bindings[action] == nil {
                    let preferred = action.standard
                    let key = conflict(for: preferred, action: action) == nil
                        ? preferred : ShortcutKey(chord: "", label: "未绑定")
                    try execute("INSERT INTO shortcut_bindings VALUES(?, ?, ?)", [action.id, key.chord, key.label])
                    bindings[action] = key
                }
                for action in GestureAction.allCases where gestures[action] == nil {
                    let preferred = action.standard
                    let key = bindings.values.contains { $0.chord == preferred.key.chord } ? ShortcutKey.unbound : preferred.key
                    try execute("INSERT INTO gesture_shortcuts VALUES(?, ?, ?, ?)",
                                [action.rawValue, key.chord, key.label, preferred.gesture.rawValue])
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
            try reload()
            observer = DistributedNotificationCenter.default().addObserver(
                forName: Self.changed, object: databaseURL.path, queue: .main
            ) { [weak self] _ in self?.refresh() }
        } catch {
            loadError = error.localizedDescription
            gestures = [:]
            bindings = Dictionary(uniqueKeysWithValues: ShortcutAction.all.map { ($0, $0.standard) })
            sqlite3_close(database)
            database = nil
        }
    }

    deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        sqlite3_close(database)
    }

    func action(for event: NSEvent, phase: InputPhase = .composing) -> ShortcutAction? {
        let chord = ShortcutKey.chord(code: Int(event.keyCode), modifiers: event.modifierFlags)
        return bindings.first { $0.value.chord == chord && $0.key.phases.contains(phase) }?.key
    }

    func label(for action: ShortcutAction) -> String {
        bindings[action]?.label ?? ""
    }

    func refresh() {
        guard database != nil else { return }
        do { try reload(); loadError = nil } catch { loadError = error.localizedDescription }
    }

    func set(_ key: ShortcutKey, for action: ShortcutAction) throws {
        guard database != nil else { throw ShortcutSettingsError(loadError ?? "无法打开快捷键数据库。") }
        try execute("BEGIN IMMEDIATE")
        do {
            try reload()
            if !key.chord.isEmpty, let used = gestures.first(where: { $0.value.key.chord == key.chord }) {
                throw ShortcutSettingsError("“\(key.label)”已用于“\(used.key.title)”手势。")
            }
            if let existing = conflict(for: key, action: action) {
                throw ShortcutSettingsError("“\(key.label)”已用于“\(existing.title)”。请选择其他按键。")
            }
            try execute("UPDATE shortcut_bindings SET chord = ?, label = ? WHERE action = ?", [key.chord, key.label, action.id])
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        try reload()
        DistributedNotificationCenter.default().postNotificationName(Self.changed, object: databaseURL.path,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    func setGesture(_ binding: GestureBinding, for action: GestureAction) throws {
        guard database != nil else { throw ShortcutSettingsError(loadError ?? "无法打开快捷键数据库。") }
        try execute("BEGIN IMMEDIATE")
        do {
            try reload()
            let chord = binding.key.chord
            if !chord.isEmpty {
                if let used = bindings.first(where: { $0.value.chord == chord }) {
                    throw ShortcutSettingsError("“\(binding.key.label)”已用于“\(used.key.title)”。")
                }
                if let used = gestures.first(where: { $0.key != action && $0.value.key.chord == chord && $0.value.gesture == binding.gesture }) {
                    throw ShortcutSettingsError("该键的\(binding.gesture.title)已用于“\(used.key.title)”。")
                }
            }
            try execute("UPDATE gesture_shortcuts SET chord=?, label=?, gesture=? WHERE action=?",
                        [chord, binding.key.label, binding.gesture.rawValue, action.rawValue])
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        try reload()
        DistributedNotificationCenter.default().postNotificationName(Self.changed, object: databaseURL.path,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    private func conflict(for key: ShortcutKey, action: ShortcutAction) -> ShortcutAction? {
        bindings.first { $0.key != action && $0.value.chord == key.chord && !$0.key.phases.isDisjoint(with: action.phases) }?.key
    }

    private func reload(requireAll: Bool = true) throws {
        var next: [ShortcutAction: ShortcutKey] = [:]
        try execute("SELECT action, chord, label FROM shortcut_bindings") { row in
            let id = String(cString: sqlite3_column_text(row, 0))
            if let action = ShortcutAction.all.first(where: { $0.id == id }) {
                next[action] = ShortcutKey(chord: String(cString: sqlite3_column_text(row, 1)),
                                           label: String(cString: sqlite3_column_text(row, 2)))
            }
        }
        guard !requireAll || next.count == ShortcutAction.all.count else { throw ShortcutSettingsError("快捷键记录不完整。") }
        var updated: [GestureAction: GestureBinding] = [:]
        try execute("SELECT action, chord, label, gesture FROM gesture_shortcuts") { row in
            guard let action = GestureAction(rawValue: String(cString: sqlite3_column_text(row, 0))),
                  let gesture = ShortcutGesture(rawValue: String(cString: sqlite3_column_text(row, 3))) else { return }
            let key = ShortcutKey(chord: String(cString: sqlite3_column_text(row, 1)), label: String(cString: sqlite3_column_text(row, 2)))
            updated[action] = GestureBinding(key: key, gesture: gesture)
        }
        guard !requireAll || updated.count == GestureAction.allCases.count else { throw ShortcutSettingsError("快捷手势记录不完整。") }
        let changed = updated != gestures || next != bindings
        gestures = updated
        bindings = next
        if changed { onBindingsChanged?() }
    }

    private func execute(_ sql: String, _ values: [String] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        guard let database else { throw ShortcutSettingsError("快捷键数据库未打开。") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ShortcutSettingsError(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                throw ShortcutSettingsError(String(cString: sqlite3_errmsg(database)))
            }
        }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            row(statement)
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw ShortcutSettingsError(String(cString: sqlite3_errmsg(database))) }
    }
}
