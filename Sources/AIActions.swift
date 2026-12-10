import Foundation
import SQLite3

/// A user-defined action in the editor action menu. The prompt may use the placeholders in `AIPromptVariable`;
/// the reply format is fixed by the input method, so a prompt only describes what to do with the text.
struct AICustomAction: Codable, Equatable, Sendable {
    enum Output: String, Codable, CaseIterable, Sendable {
        /// The result replaces the processed text, like 润色.
        case replace
        /// The result is shown in a card that can be copied, like 解释.
        case show
        var title: String { self == .replace ? "替换原文" : "显示结果" }
    }
    var name = ""
    var prompt = ""
    var output = Output.show
    /// The text used when nothing is selected: the paragraph at the caret, or else the sentence.
    var paragraph = true

    var isReady: Bool { !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    init(name: String = "", prompt: String = "", output: Output = .show, paragraph: Bool = true) {
        self.name = name
        self.prompt = prompt
        self.output = output
        self.paragraph = paragraph
    }

    /// Missing keys take their defaults, so a value saved by another version still loads.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        prompt = try container.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        output = (try? container.decodeIfPresent(Output.self, forKey: .output)) ?? .show
        paragraph = try container.decodeIfPresent(Bool.self, forKey: .paragraph) ?? true
    }
}

/// Placeholders a custom prompt can use. Values are masked on this Mac before they are sent.
enum AIPromptVariable: String, CaseIterable, Sendable {
    case text = "文本", before = "上文", after = "下文"
    var token: String { "{{" + rawValue + "}}" }
    var help: String {
        switch self {
        case .text: return "选中的文字；未选中时为光标所在的段落或句子"
        case .before: return "光标前约 256 字"
        case .after: return "光标后约 128 字"
        }
    }
}

/// Menu entries numbered from 2, after 恢复原文 (0) and 转换 (1), which keep their places.
enum AIMenuItem: Codable, Hashable, Sendable {
    case polish, explain, translate, custom(Int)
    static let customCount = 5
    static let all: [AIMenuItem] = [.polish, .explain, .translate] + (0..<customCount).map { .custom($0) }
}

struct AIActionSettings: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var item: AIMenuItem
        var enabled: Bool
    }
    /// Every menu item exactly once, in menu order.
    private(set) var entries: [Entry] = AIMenuItem.all.map { Entry(item: $0, enabled: !Self.isCustom($0)) }
    private(set) var custom = Array(repeating: AICustomAction(), count: AIMenuItem.customCount)

    private static func isCustom(_ item: AIMenuItem) -> Bool { if case .custom = item { return true }; return false }

    init() {}

    /// Missing keys take their defaults; `normalized()` then repairs the parts that were read.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let entries = try container.decodeIfPresent([Entry].self, forKey: .entries) { self.entries = entries }
        if let custom = try container.decodeIfPresent([AICustomAction].self, forKey: .custom) { self.custom = custom }
    }

    /// Repairs a stored value: a missing item is appended (built-ins on, custom off) and duplicates are dropped.
    func normalized() -> AIActionSettings {
        var next = AIActionSettings()
        var seen = Set<AIMenuItem>()
        next.entries = entries.filter { AIMenuItem.all.contains($0.item) && seen.insert($0.item).inserted }
        next.entries += AIMenuItem.all.filter { !seen.contains($0) }.map { Entry(item: $0, enabled: !Self.isCustom($0)) }
        next.custom = Array((custom + next.custom).prefix(AIMenuItem.customCount))
        return next
    }

    /// The items shown in the menu; a custom action without a prompt stays hidden.
    var menu: [AIMenuItem] {
        entries.filter { entry in
            guard entry.enabled else { return false }
            if case .custom(let index) = entry.item { return custom[index].isReady }
            return true
        }.map(\.item)
    }

    func title(of item: AIMenuItem) -> String {
        switch item {
        case .polish: return "润色"
        case .explain: return "解释"
        case .translate: return "翻译"
        case .custom(let index):
            let name = custom[index].name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? "自定义 \(index + 1)" : name
        }
    }

    func isEnabled(_ item: AIMenuItem) -> Bool { entries.first { $0.item == item }?.enabled ?? false }

    mutating func setEnabled(_ item: AIMenuItem, _ enabled: Bool) {
        if let index = entries.firstIndex(where: { $0.item == item }) { entries[index].enabled = enabled }
    }

    /// Moves an item one place up (-1) or down (+1).
    mutating func move(_ item: AIMenuItem, by offset: Int) {
        guard let index = entries.firstIndex(where: { $0.item == item }), entries.indices.contains(index + offset) else { return }
        entries.swapAt(index, index + offset)
    }

    mutating func update(_ index: Int, _ change: (inout AICustomAction) -> Void) {
        guard custom.indices.contains(index) else { return }
        change(&custom[index])
    }
}

/// Stores the action menu settings apart from `AIConfiguration`, so editing a prompt does not cancel requests
/// or dictation that compare the service configuration. Every read goes to disk, so the settings window and
/// the input method process always agree.
@MainActor
final class AIActionStore {
    static let shared = AIActionStore(databaseURL: AISettings.shared.databaseURL)
    private let databaseURL: URL
    private var db: OpaquePointer?

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    isolated deinit { sqlite3_close(db) }

    private func open() throws -> OpaquePointer {
        if let db { return db }
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw AIError("无法打开 AI 功能设置。")
        }
        sqlite3_busy_timeout(handle, 2000)
        guard sqlite3_exec(handle, "CREATE TABLE IF NOT EXISTS ai_actions (id INTEGER PRIMARY KEY CHECK(id=1), config BLOB NOT NULL)",
                           nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw AIError("无法打开 AI 功能设置。")
        }
        db = handle
        return handle
    }

    /// True when the last `load()` could not read saved settings that may exist; `save` then refuses, so
    /// defaults shown after a transient failure never overwrite the user's prompts.
    private(set) var lastLoadFailed = false

    /// The saved settings, or the defaults when none are saved or they cannot be read.
    func load() -> AIActionSettings {
        lastLoadFailed = true
        guard let db = try? open() else { return AIActionSettings() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT config FROM ai_actions WHERE id=1", -1, &statement, nil) == SQLITE_OK else {
            return AIActionSettings()
        }
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { lastLoadFailed = false; return AIActionSettings() }
        guard step == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return AIActionSettings() }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        guard let saved = try? JSONDecoder().decode(AIActionSettings.self, from: data) else { return AIActionSettings() }
        lastLoadFailed = false
        return saved.normalized()
    }

    func save(_ settings: AIActionSettings) throws {
        guard !lastLoadFailed else { throw AIError("AI 功能设置读取失败，为免覆盖已保存的内容暂不保存，请关闭设置窗口后重试。") }
        let db = try open()
        let data = try JSONEncoder().encode(settings.normalized())
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO ai_actions (id,config) VALUES (1,?) ON CONFLICT(id) DO UPDATE SET config=excluded.config",
                                 -1, &statement, nil) == SQLITE_OK else { throw AIError("AI 功能设置未保存。") }
        defer { sqlite3_finalize(statement) }
        let bound = data.withUnsafeBytes { buffer in
            sqlite3_bind_blob(statement, 1, buffer.baseAddress, Int32(buffer.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw AIError("AI 功能设置未保存。") }
    }
}
