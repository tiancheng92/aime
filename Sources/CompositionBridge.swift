import CAimeCore

/// Owns one Rust preedit. No borrowed pointers escape the synchronous call.
/// The host reads the resulting snapshot freely while updating IMK, the panel
/// and any asynchronous assistance. Only Rust edits the spelling or segments.
@MainActor
final class CompositionBridge {
    enum Change: Int32 { case unchanged, edit, move, commit }

    private let handle: UnsafeMutableRawPointer
    private var activeSpelling = ""
    private(set) var converted = ""
    private var position = 0
    private var queryPrefix: String?
    private var confirmedKeys = ""

    var spelling: String { activeSpelling }
    var caret: Int { position }
    var candidateInput: String { queryPrefix ?? activeSpelling }
    var selectingPrefix: Bool { queryPrefix != nil }
    var hasSegments: Bool { !confirmedKeys.isEmpty }
    var rawInput: String { hasSegments ? confirmedKeys + spelling : spelling }

    init() {
        guard let handle = aime_composition_create() else { preconditionFailure("Unable to create input session") }
        self.handle = handle
    }

    isolated deinit { aime_composition_free(handle) }

    func reset() {
        _ = apply(AIME_RESET)
    }

    // A single key needs no string borrowing or suffix. Rust still validates
    // the byte, decides whether to insert it and supplies the resulting view.
    func insert(_ text: String) -> Bool {
        guard text.utf8.count == 1, var byte = text.utf8.first else { return false }
        var view = AimePreedit()
        let status = aime_composition_apply(handle, Int32(AIME_INSERT), 0, &byte, 1, nil, 0, &view)
        return update(status, view) == .edit
    }

    func reconvert(_ keys: String) -> Bool { apply(AIME_RECONVERT, text: keys) == .edit }

    func insertCommandSpace() -> Bool { apply(AIME_COMMAND_SPACE) == .edit }

    func delete(backward: Bool) -> Bool { apply(backward ? AIME_BACKSPACE : AIME_DELETE) == .edit }

    func move(left: Bool, boundary: Int?) -> Change {
        if let boundary {
            return apply(left ? AIME_SYLLABLE_LEFT : AIME_SYLLABLE_RIGHT, position: boundary)
        }
        return apply(left ? AIME_LEFT : AIME_RIGHT)
    }

    func choose(_ text: String, remainder: String) -> Change {
        apply(AIME_CHOOSE, text: text, suffix: remainder)
    }

    /// Punctuation commits the selected word and any unconverted keys together.
    func remainderForPunctuation(_ suffix: String) -> String? {
        guard selectingPrefix else { return suffix }
        var bytes = suffix
        let consumed = bytes.withUTF8 { aime_composition_consumed(handle, $0.baseAddress, $0.count) }
        guard (0...spelling.utf8.count).contains(consumed) else { return nil }
        return String(spelling.dropFirst(consumed))
    }

    private func apply(_ operation: Int, position: Int = 0) -> Change {
        var view = AimePreedit()
        let status = aime_composition_apply(handle, Int32(operation), position, nil, 0, nil, 0, &view)
        return update(status, view)
    }

    private func apply(_ operation: Int, text: String, suffix: String = "") -> Change {
        var view = AimePreedit()
        let status = Self.send(handle, Int32(operation), text, suffix, &view)
        return update(status, view)
    }

    // Keep the nested UTF-8 borrows synchronous and independent of actor
    // state. Access to the session and publication of the view stay isolated.
    private nonisolated static func send(_ handle: UnsafeMutableRawPointer, _ operation: Int32,
                                         _ text: String, _ suffix: String, _ view: inout AimePreedit) -> Int32 {
        var word = text, rest = suffix
        return word.withUTF8 { value in
            rest.withUTF8 { tail in
                aime_composition_apply(handle, operation, 0, value.baseAddress, value.count,
                                       tail.baseAddress, tail.count, &view)
            }
        }
    }

    private func update(_ status: Int32, _ view: AimePreedit) -> Change {
        let change = Change(rawValue: status) ?? .unchanged
        guard change == .edit || change == .move else { return change }
        let active = view.len - view.head
        let start = view.keys + view.head
        if change == .edit {
            activeSpelling = String(decoding: UnsafeBufferPointer(start: start, count: active), as: UTF8.self)
            // Moving the segment boundary is the only way the prefix changes.
            if confirmedKeys.utf8.count != view.head {
                confirmedKeys = String(decoding: UnsafeBufferPointer(start: view.keys, count: view.head), as: UTF8.self)
                converted = String(decoding: UnsafeBufferPointer(start: view.converted, count: view.converted_len), as: UTF8.self)
            }
        }
        position = view.caret
        // ASCII offsets from Rust are already UTF-8 byte lengths.
        queryPrefix = view.query_len == active ? nil
            : String(decoding: UnsafeBufferPointer(start: start, count: view.query_len), as: UTF8.self)
        return change
    }
}
