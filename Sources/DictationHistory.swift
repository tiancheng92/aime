import AppKit

/// The latest dictations of this session, kept only in memory, so text is never lost when focus moves away.
@MainActor
final class DictationHistory {
    static let shared = DictationHistory()
    static let capacity = 10
    private(set) var items: [String] = []
    /// Replaced in tests so checks never touch the user's clipboard.
    var copy: @MainActor (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func add(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        items.removeAll { $0 == value }
        items.insert(value, at: 0)
        if items.count > Self.capacity { items.removeLast(items.count - Self.capacity) }
    }

    /// Swaps a raw dictation for its polished version once the AI reply arrives, keeping its place in the list.
    func replace(_ original: String, with polished: String) {
        let value = polished.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != original, let index = items.firstIndex(of: original) else { return }
        items[index] = value
        // Keep entries unique: drop an older identical one.
        if let duplicate = items.indices.first(where: { $0 != index && items[$0] == value }) { items.remove(at: duplicate) }
    }

    /// A one-line menu title for a dictation.
    nonisolated static func title(for text: String, limit: Int = 24) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }
}
