import AppKit
import InputMethodKit

/// Session-only history. A late polish can only update its own recording.
@MainActor
final class DictationHistory {
    static let shared = DictationHistory()
    static let capacity = 10

    struct Entry {
        let id: UUID
        let original: String
        var text: String
    }

    private(set) var entries: [Entry] = []
    var items: [String] { entries.map(\.text) }
    /// Replaced in tests so checks never touch the user's clipboard.
    var copy: @MainActor (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    var changeCount: () -> Int = { NSPasteboard.general.changeCount }
    private var latest: UUID?
    private var undo: (id: UUID, restore: () async throws -> Void)?
    var restorable: UUID? { undo?.id }

    func begin(_ id: UUID?) {
        latest = id
        undo = nil
    }

    /// Across all input clients, only the most recent recording may still copy.
    func handOver(_ text: String, original: String, id: UUID, unchangedSince count: Int) -> Bool {
        add(text, original: original, id: id)
        guard id == latest, count == changeCount() else { return false }
        copy(text)
        return true
    }

    func add(_ text: String, original: String? = nil, id: UUID = UUID()) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if id != latest, entries.contains(where: { $0.text == value && $0.id == latest }) { return }
        entries.removeAll { $0.text == value || $0.id == id }
        let position = id != latest && entries.first?.id == latest && !entries.isEmpty ? 1 : 0
        entries.insert(Entry(id: id, original: original ?? value, text: value), at: position)
        if entries.count > Self.capacity { entries.removeLast() }
    }

    func replace(_ id: UUID, with polished: String) {
        let value = polished.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let index = entries.firstIndex(where: { $0.id == id }), value != entries[index].text else { return }
        entries[index].text = value
        entries.removeAll { $0.id != id && $0.text == value }
    }

    /// Register only after the client has acknowledged the polished replacement.
    /// Retaining a text view or an IMK proxy in the history would keep an editor alive.
    func allowRestore(_ id: UUID, at location: Int, in client: CompositionTarget) {
        guard latest == id, let item = entries.first(where: { $0.id == id }), item.original != item.text,
              let snapshot = client.anchor() else { return }
        let range = NSRange(location: location, length: item.text.utf16.count)
        guard snapshot.selection == NSRange(location: NSMaxRange(range), length: 0) else { return }
        let resolve: () -> CompositionTarget?
        switch client {
        case .trial(let view):
            guard let storage = view.textStorage else { return }
            resolve = { [weak view, weak storage] in
                guard let view, let storage, view.textStorage === storage else { return nil }
                return .trial(view)
            }
        case .system(let host):
            guard let field = client.focusedElement else { return }
            resolve = { [weak object = host as AnyObject] in
                guard let host = object as? IMKTextInput, let current = CompositionTarget.system(host).focusedElement,
                      CFEqual(field, current) else { return nil }
                return .system(host)
            }
        }
        undo = (id, {
            guard let target = resolve(), target.allowsAssistance, !target.hasMarkedText,
                  target.anchor() == snapshot, target.matchesText(item.text, in: range),
                  !TemporaryPrivacyMode.enabled else { throw ShortcutSettingsError("听写内容或输入位置已改变。") }
            try await target.replace(PolishSource(selection: snapshot.selection, range: range, original: item.text), with: item.original)
        })
    }

    func restore(_ id: UUID) async -> Bool {
        guard let undo, undo.id == id, !TemporaryPrivacyMode.enabled else { return false }
        self.undo = nil
        do { try await undo.restore(); return true } catch { return false }
    }

    nonisolated static func title(for text: String, limit: Int = 24) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }
}
