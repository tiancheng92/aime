import AppKit
import Carbon
import SQLite3

extension Notification.Name {
    static let candidateThemeChanged = Notification.Name("io.github.tiancheng92.inputmethod.aime.candidateThemeChanged")
}

enum CandidateTheme: String, CaseIterable {
    case ice, amber, aurora, circuit, spectrum, graphite

    var title: String {
        switch self {
        case .ice: return "冰蓝光轨"
        case .amber: return "琥珀点阵"
        case .aurora: return "极光流纱"
        case .circuit: return "量子电路"
        case .spectrum: return "霓虹频谱"
        case .graphite: return "素纸淡墨"
        }
    }

    static let preferenceKey = "candidateTheme"

    // Drawing and animation share this value without reading preferences on each frame.
    @MainActor static var current = CandidateTheme(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .ice {
        didSet {
            guard current != oldValue else { return }
            UserDefaults.standard.set(current.rawValue, forKey: preferenceKey)
            NotificationCenter.default.post(name: .candidateThemeChanged, object: nil)
        }
    }
}

enum InputPhase: Hashable {
    case idle, composing, suggesting, english, recording
}

enum ShortcutAction: Hashable {
    case commit, previousPage, nextPage, insertRaw, cancel
    case candidate(Int)
    case toggleEnglish, acceptSuggestion

    static let all: [Self] = [.commit] + (1...9).map(Self.candidate)
        + [.previousPage, .nextPage, .insertRaw, .cancel, .toggleEnglish, .acceptSuggestion]

    var phases: Set<InputPhase> {
        switch self {
        case .commit, .candidate, .previousPage, .nextPage, .insertRaw: return [.composing, .suggesting]
        case .cancel: return [.composing]
        case .toggleEnglish: return [.idle, .composing, .suggesting, .english]
        case .acceptSuggestion: return [.suggesting]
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
        case .toggleEnglish: return ShortcutKey(kVK_Space, "空格", modifiers: .control)
        case .acceptSuggestion: return ShortcutKey(kVK_Tab, "Tab")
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
    case convert, menu, dictate, reconvert, reopenCommit, completion
    static let slotCount = 2

    var title: String {
        switch self {
        case .convert: return "直接转换／换词"
        case .menu: return "动作菜单"
        case .dictate: return "听写"
        case .reconvert: return "反查重新组字"
        case .reopenCommit: return "重选刚上屏的词"
        case .completion: return "联想补全"
        }
    }

    var allowedGestures: [ShortcutGesture] {
        switch self {
        case .convert, .menu, .reconvert, .reopenCommit, .completion: return [.single, .double]
        case .dictate: return [.hold]
        }
    }

    var standards: [GestureBinding] {
        switch self {
        case .convert:
            return [
                GestureBinding(key: .languageKey, gesture: .single),
                GestureBinding(key: .unbound, gesture: .double)
            ]
        case .menu:
            // A double press of 中/英 sits beside its single press, which converts.
            return [
                GestureBinding(key: .languageKey, gesture: .double),
                GestureBinding(key: .unbound, gesture: .single)
            ]
        case .dictate:
            return [
                GestureBinding(key: .globeKey, gesture: .hold),
                GestureBinding(key: .unbound, gesture: .hold)
            ]
        case .reconvert:
            return [
                GestureBinding(key: ShortcutKey(kVK_ANSI_Grave, "`", modifiers: .command), gesture: .single),
                GestureBinding(key: .unbound, gesture: .double)
            ]
        case .reopenCommit:
            return [GestureBinding(key: .unbound, gesture: .single),
                    GestureBinding(key: .unbound, gesture: .double)]
        case .completion:
            return [GestureBinding(key: .backtab, gesture: .single),
                    GestureBinding(key: .unbound, gesture: .double)]
        }
    }

    func standard(slot: Int) -> GestureBinding {
        standards.indices.contains(slot) ? standards[slot] : standards[0]
    }
}

struct GestureBinding: Equatable {
    let key: ShortcutKey
    let gesture: ShortcutGesture
}

struct ShortcutKey: Equatable {
    static let backtab = ShortcutKey(kVK_Tab, "Tab", modifiers: .shift)
    static let shift = ShortcutKey(kVK_Shift, "Shift")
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
        if code == kVK_Shift || code == kVK_RightShift {
            self = .shift
            return
        }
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

    /// The key code and modifiers of a recorded chord.
    var parts: (code: Int, modifiers: NSEvent.ModifierFlags)? {
        let fields = chord.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, let code = Int(fields[0]), let raw = UInt(fields[1]) else { return nil }
        return (code, NSEvent.ModifierFlags(rawValue: raw))
    }

    /// Whether an enabled system shortcut (Spotlight, input source switching…) already owns this key.
    static func isSystemShortcut(code: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        var ref: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&ref) == noErr, let keys = ref?.takeRetainedValue() as? [[String: Any]] else {
            return false
        }
        let masks: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey),
                                                      (.shift, shiftKey), (.command, cmdKey)]
        let flags = masks.reduce(0) { $0 | (modifiers.contains($1.0) ? $1.1 : 0) }
        return keys.contains {
            $0[kHISymbolicHotKeyEnabled as String] as? Bool == true &&
                $0[kHISymbolicHotKeyCode as String] as? Int == code &&
                $0[kHISymbolicHotKeyModifiers as String] as? Int == flags
        }
    }

    var isSystemShortcut: Bool {
        guard let parts else { return false }
        return Self.isSystemShortcut(code: parts.code, modifiers: parts.modifiers)
    }
}

struct ShortcutSettingsError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
final class ShortcutSettings {
    static let shared = ShortcutSettings(databaseURL: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIME/settings.sqlite3"))

    private static let changed = Notification.Name("io.github.tiancheng92.inputmethod.aime.shortcutSettingsChanged")
    private let databaseURL: URL
    private var database: OpaquePointer?
    private var observer: NSObjectProtocol?
    private var bindings = Dictionary(uniqueKeysWithValues: ShortcutAction.all.map { ($0, $0.standard) })
    private(set) var gestureSlots = Dictionary(uniqueKeysWithValues: GestureAction.allCases.map { ($0, $0.standards) })
    var gestures: [GestureAction: GestureBinding] {
        Dictionary(uniqueKeysWithValues: GestureAction.allCases.map { ($0, gesture(for: $0, slot: 0)) })
    }
    func gestures(for action: GestureAction) -> [GestureBinding] {
        gestureSlots[action] ?? action.standards
    }
    func gesture(for action: GestureAction, slot: Int = 0) -> GestureBinding {
        let slots = gestures(for: action)
        return slots.indices.contains(slot) ? slots[slot] : action.standard(slot: slot)
    }
    // Key events vastly outnumber edits to the bindings. Build the reverse
    // lookups on reload, before notifying any hot-key or gesture observers.
    private var actionsByChord = [String: [ShortcutAction]]()
    private var gesturesByChord = [String: [ShortcutGesture: GestureAction]]()
    private(set) var allGestureKeys = [ShortcutKey]()
    private(set) var usesLanguageKey = false
    private(set) var usesGlobeGesture = false
    private(set) var usesShiftGesture = false

    private func indexBindings() {
        actionsByChord.removeAll(keepingCapacity: true)
        for (action, key) in bindings where !key.chord.isEmpty {
            actionsByChord[key.chord, default: []].append(action)
        }
        allGestureKeys = gestureSlots.values.flatMap { $0 }.map(\.key).filter { !$0.chord.isEmpty }
        usesLanguageKey = allGestureKeys.contains { $0.chord.hasPrefix("\(kVK_F20):") }
        usesGlobeGesture = allGestureKeys.contains { $0.chord == ShortcutKey.globeKey.chord }
        usesShiftGesture = allGestureKeys.contains { $0.chord == ShortcutKey.shift.chord }
        gesturesByChord.removeAll(keepingCapacity: true)
        for action in GestureAction.allCases {
            for binding in gestures(for: action) where !binding.key.chord.isEmpty {
                gesturesByChord[binding.key.chord, default: [:]][binding.gesture] = action
            }
        }
    }

    func gestureActions(for chord: String) -> [ShortcutGesture: GestureAction] {
        gesturesByChord[chord] ?? [:]
    }
    // A global registration would swallow Shift-Tab even in an empty field or the terminal.
    var usesCompletionBacktab: Bool {
        guard let actions = gesturesByChord[ShortcutKey.backtab.chord] else { return false }
        return actions.values.allSatisfy { $0 == .completion }
    }
    var onBindingsChanged: (() -> Void)?
    func key(for action: ShortcutAction) -> ShortcutKey? { bindings[action] }
    var modeToggleKey: ShortcutKey? { bindings[.toggleEnglish] }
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
                var hasLegacy = false
                try execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='shortcuts'") { _ in hasLegacy = true }
                if hasLegacy {
                    try execute("INSERT OR IGNORE INTO shortcut_bindings SELECT action, chord, label FROM shortcuts")
                }
                try execute("DELETE FROM shortcut_bindings WHERE action IN ('polish','record','stopRecording','confirmTranscript','cancelRecording')")
                var hasLegacyActionMenu = false
                var legacyActionMenu: ShortcutKey?
                try execute("SELECT chord, label FROM shortcut_bindings WHERE action = 'actionMenu'") { row in
                    hasLegacyActionMenu = true
                    let chord = String(cString: sqlite3_column_text(row, 0))
                    let label = String(cString: sqlite3_column_text(row, 1))
                    if !chord.isEmpty { legacyActionMenu = ShortcutKey(chord: chord, label: label) }
                }
                try execute("DELETE FROM shortcut_bindings WHERE action = 'actionMenu'")

                var hasGestureTable = false
                var hasSlotColumn = false
                try execute("PRAGMA table_info(gesture_shortcuts)") { row in
                    hasGestureTable = true
                    if String(cString: sqlite3_column_text(row, 1)) == "slot" { hasSlotColumn = true }
                }
                var version: Int32 = 0
                try execute("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }

                bindings = try readShortcutBindings()
                for action in ShortcutAction.all where bindings[action] == nil {
                    let preferred = action.standard
                    let key = conflict(for: preferred, action: action) == nil
                        ? preferred : ShortcutKey(chord: "", label: "未绑定")
                    try execute("INSERT INTO shortcut_bindings VALUES(?, ?, ?)", [action.id, key.chord, key.label])
                    bindings[action] = key
                }

                if hasGestureTable && !hasSlotColumn {
                    if version == 0 {
                        let globe = ShortcutKey.globeKey
                        try execute("""
                            UPDATE gesture_shortcuts SET chord=?, label=?
                            WHERE action='dictate' AND gesture='hold' AND chord=?
                              AND NOT EXISTS (SELECT 1 FROM gesture_shortcuts WHERE gesture='hold' AND chord=?)
                              AND NOT EXISTS (SELECT 1 FROM shortcut_bindings WHERE chord=?
                                                AND action NOT IN ('suggest','hideSuggestion','confirmPolish','cancelPolish'))
                            """, [globe.chord, globe.label, ShortcutKey.languageKey.chord, globe.chord, globe.chord])
                    }
                    var legacyGestures: [GestureAction: GestureBinding] = [:]
                    try execute("SELECT action, chord, label, gesture FROM gesture_shortcuts") { row in
                        guard let action = GestureAction(rawValue: String(cString: sqlite3_column_text(row, 0))),
                              let gesture = ShortcutGesture(rawValue: String(cString: sqlite3_column_text(row, 3))) else { return }
                        let key = ShortcutKey(chord: String(cString: sqlite3_column_text(row, 1)),
                                              label: String(cString: sqlite3_column_text(row, 2)))
                        legacyGestures[action] = GestureBinding(key: key, gesture: gesture)
                    }
                    try execute("DROP TABLE gesture_shortcuts")
                    try createGestureTable()
                    var migrated = Dictionary(uniqueKeysWithValues: GestureAction.allCases.map { action -> (GestureAction, [GestureBinding]) in
                        if let old = legacyGestures[action] {
                            let coerced = action.allowedGestures.contains(old.gesture) ? old.gesture : action.standard(slot: 0).gesture
                            let slot1 = action.standard(slot: 1)
                            return (action, [GestureBinding(key: old.key, gesture: coerced), slot1])
                        }
                        // The action menu then had only its single ⌥⌘Space, added below; keep it that way.
                        if action == .menu {
                            return (action, [GestureBinding(key: .unbound, gesture: .single), GestureBinding(key: .unbound, gesture: .double)])
                        }
                        return (action, action.standards)
                    })
                    // Migrate the removed shortcut_bindings 'actionMenu' key into GestureAction.menu.
                    // Without a saved row the old action menu used its default of that time, ⌥⌘Space.
                    let menuShortcut: ShortcutKey? = hasLegacyActionMenu
                        ? legacyActionMenu
                        : ShortcutKey(kVK_Space, "空格", modifiers: [.command, .option])
                    if let key = menuShortcut, var menuSlots = migrated[.menu] {
                        let alreadyPresent = menuSlots.contains { $0.key.chord == key.chord && $0.gesture == .single }
                        if !alreadyPresent {
                            if menuSlots[0].key.chord.isEmpty {
                                menuSlots[0] = GestureBinding(key: key, gesture: .single)
                            } else if menuSlots[1].key.chord.isEmpty {
                                menuSlots[1] = GestureBinding(key: key, gesture: .single)
                            }
                            migrated[.menu] = menuSlots
                        }
                    }
                    try insertSanitizedGestures(migrated)
                    try execute("PRAGMA user_version = 2")
                } else {
                    if !hasGestureTable {
                        try createGestureTable()
                    }
                    if version == 0 {
                        let globe = ShortcutKey.globeKey
                        try execute("""
                            UPDATE gesture_shortcuts SET chord=?, label=?
                            WHERE action='dictate' AND slot=0 AND gesture='hold' AND chord=?
                              AND NOT EXISTS (SELECT 1 FROM gesture_shortcuts WHERE gesture='hold' AND chord=?)
                              AND NOT EXISTS (SELECT 1 FROM shortcut_bindings WHERE chord=?
                                                AND action NOT IN ('suggest','hideSuggestion','confirmPolish','cancelPolish'))
                            """, [globe.chord, globe.label, ShortcutKey.languageKey.chord, globe.chord, globe.chord])
                    }
                    let existing = try readGestureBindings()
                    var normalized: [GestureAction: [GestureBinding]] = [:]
                    for action in GestureAction.allCases {
                        var slots = (0..<GestureAction.slotCount).map { slot -> GestureBinding in
                            if let saved = existing[action]?[slot] {
                                let valid = action.allowedGestures.contains(saved.gesture) ? saved.gesture : action.standard(slot: slot).gesture
                                return GestureBinding(key: saved.key, gesture: valid)
                            }
                            return action.standard(slot: slot)
                        }
                        if action == .menu, existing[.menu] == nil, hasLegacyActionMenu {
                            slots[0] = GestureBinding(key: legacyActionMenu ?? .unbound, gesture: .single)
                        }
                        normalized[action] = slots
                    }
                    if existing.values.reduce(0, { $0 + $1.count }) != GestureAction.allCases.count * GestureAction.slotCount || version < 2 {
                        try execute("DELETE FROM gesture_shortcuts")
                        try insertSanitizedGestures(normalized)
                    }
                    if version < 2 {
                        try execute("PRAGMA user_version = 2")
                    }
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
            try reload()
            observer = DistributedNotificationCenter.default().addObserver(
                forName: Self.changed, object: databaseURL.path, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        } catch {
            loadError = error.localizedDescription
            gestureSlots = [:]
            bindings = Dictionary(uniqueKeysWithValues: ShortcutAction.all.map { ($0, $0.standard) })
            indexBindings()
            sqlite3_close(database)
            database = nil
        }
    }

    isolated deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        sqlite3_close(database)
    }

    private func createGestureTable() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS gesture_shortcuts (
                action TEXT NOT NULL,
                slot INTEGER NOT NULL,
                chord TEXT NOT NULL,
                label TEXT NOT NULL,
                gesture TEXT NOT NULL,
                PRIMARY KEY (action, slot)
            )
            """)
    }

    private func insertSanitizedGestures(_ table: [GestureAction: [GestureBinding]]) throws {
        var usedPairs: Set<String> = []
        let boundChords = Set(bindings.values.map(\.chord).filter { !$0.isEmpty })
        for action in GestureAction.allCases {
            let slots = table[action] ?? action.standards
            for slot in 0..<GestureAction.slotCount {
                let raw = slots.indices.contains(slot) ? slots[slot] : action.standard(slot: slot)
                let gesture = action.allowedGestures.contains(raw.gesture) ? raw.gesture : action.standard(slot: slot).gesture
                let pair = "\(raw.key.chord)|\(gesture.rawValue)"
                let key: ShortcutKey
                if !raw.key.chord.isEmpty && (boundChords.contains(raw.key.chord) || usedPairs.contains(pair)) {
                    key = .unbound
                } else {
                    key = raw.key
                    if !key.chord.isEmpty { usedPairs.insert(pair) }
                }
                try execute("INSERT INTO gesture_shortcuts VALUES(?, ?, ?, ?, ?)",
                            [action.rawValue, String(slot), key.chord, key.label, gesture.rawValue])
            }
        }
    }

    func action(for event: NSEvent, phase: InputPhase = .composing) -> ShortcutAction? {
        let chord = ShortcutKey.chord(code: Int(event.keyCode), modifiers: event.modifierFlags)
        return actionsByChord[chord]?.first { $0.phases.contains(phase) }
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
        guard key.chord != ShortcutKey.shift.chord else { throw ShortcutSettingsError("请在「快捷手势」中设置 Shift。") }
        try execute("BEGIN IMMEDIATE")
        do {
            try reload()
            if !key.chord.isEmpty,
               let used = gestureSlots.first(where: { $0.value.contains { $0.key.chord == key.chord } }) {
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

    func setGesture(_ binding: GestureBinding, for action: GestureAction, slot: Int = 0) throws {
        guard database != nil else { throw ShortcutSettingsError(loadError ?? "无法打开快捷键数据库。") }
        guard binding.key.chord != ShortcutKey.shift.chord || binding.gesture != .hold else {
            throw ShortcutSettingsError("Shift 仅支持单按或双按。")
        }
        guard (0..<GestureAction.slotCount).contains(slot) else {
            throw ShortcutSettingsError("快捷键槽位无效。")
        }
        guard action.allowedGestures.contains(binding.gesture) else {
            let allowed = action.allowedGestures.map(\.title).joined(separator: "或")
            throw ShortcutSettingsError("“\(action.title)”仅支持\(allowed)。")
        }
        try execute("BEGIN IMMEDIATE")
        do {
            try reload()
            let chord = binding.key.chord
            if !chord.isEmpty {
                if let used = bindings.first(where: { $0.value.chord == chord }) {
                    throw ShortcutSettingsError("“\(binding.key.label)”已用于“\(used.key.title)”。")
                }
                for otherAction in GestureAction.allCases {
                    let slots = gestureSlots[otherAction] ?? otherAction.standards
                    for (otherSlot, existing) in slots.enumerated() where !(otherAction == action && otherSlot == slot) {
                        if existing.key.chord == chord && existing.gesture == binding.gesture {
                            if otherAction == action {
                                throw ShortcutSettingsError("该键的\(binding.gesture.title)已绑定到“\(action.title)”的另一条快捷键。")
                            }
                            throw ShortcutSettingsError("该键的\(binding.gesture.title)已用于“\(otherAction.title)”。")
                        }
                    }
                }
            }
            try execute("UPDATE gesture_shortcuts SET chord=?, label=?, gesture=? WHERE action=? AND slot=?",
                        [chord, binding.key.label, binding.gesture.rawValue, action.rawValue, String(slot)])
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

    private func readShortcutBindings() throws -> [ShortcutAction: ShortcutKey] {
        var next: [ShortcutAction: ShortcutKey] = [:]
        try execute("SELECT action, chord, label FROM shortcut_bindings") { row in
            let id = String(cString: sqlite3_column_text(row, 0))
            if let action = ShortcutAction.all.first(where: { $0.id == id }) {
                next[action] = ShortcutKey(chord: String(cString: sqlite3_column_text(row, 1)),
                                           label: String(cString: sqlite3_column_text(row, 2)))
            }
        }
        return next
    }

    private func readGestureBindings() throws -> [GestureAction: [Int: GestureBinding]] {
        var loaded: [GestureAction: [Int: GestureBinding]] = [:]
        try execute("SELECT action, slot, chord, label, gesture FROM gesture_shortcuts") { row in
            guard let action = GestureAction(rawValue: String(cString: sqlite3_column_text(row, 0))),
                  let gesture = ShortcutGesture(rawValue: String(cString: sqlite3_column_text(row, 4))) else { return }
            let slot = Int(sqlite3_column_int(row, 1))
            guard (0..<GestureAction.slotCount).contains(slot) else { return }
            let key = ShortcutKey(chord: String(cString: sqlite3_column_text(row, 2)), label: String(cString: sqlite3_column_text(row, 3)))
            loaded[action, default: [:]][slot] = GestureBinding(key: key, gesture: gesture)
        }
        return loaded
    }

    private func reload() throws {
        let next = try readShortcutBindings()
        guard next.count == ShortcutAction.all.count else { throw ShortcutSettingsError("快捷键记录不完整。") }
        let loaded = try readGestureBindings()
        var updated: [GestureAction: [GestureBinding]] = [:]
        for action in GestureAction.allCases {
            updated[action] = try (0..<GestureAction.slotCount).map { slot in
                guard let binding = loaded[action]?[slot] else {
                    throw ShortcutSettingsError("快捷手势记录不完整。")
                }
                return binding
            }
        }
        let changed = updated != gestureSlots || next != bindings
        gestureSlots = updated
        bindings = next
        if changed || actionsByChord.isEmpty { indexBindings() }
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
