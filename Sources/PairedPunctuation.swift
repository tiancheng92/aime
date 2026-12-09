import AppKit
import ApplicationServices
import Carbon

@MainActor
enum PairedPunctuation {
    static let mates = ["(": ")", "[": "]", "{": "}", "（": "）", "［": "］", "｛": "｝",
                        "【": "】", "〔": "〕", "〖": "〗", "《": "》", "〈": "〉", "「": "」",
                        "『": "』", "“": "”", "‘": "’", "\"": "\"", "'": "'"]
    static let closers = Set(mates.values)
    static let fullWidthClosers = [")": "）", "]": "】", "}": "｝", ">": "》", "\"": "”", "'": "’"]
    private static let syntheticEventTag: Int64 = 0x4149_504C // AIPL

    static var canPostKey: @MainActor () -> Bool = { AXIsProcessTrusted() }
    static var postKey: @MainActor (Int, Int) -> Bool = defaultPostKey

    static func isSyntheticNavigation(_ event: NSEvent) -> Bool {
        let code = Int(event.keyCode)
        guard code == kVK_LeftArrow || code == kVK_RightArrow || code == kVK_ForwardDelete else { return false }
        return event.cgEvent?.getIntegerValueField(.eventSourceUserData) == syntheticEventTag
    }

    static func defaultPostKey(_ keyCode: Int, count: Int) -> Bool {
        guard count > 0, AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid(),
              let source = CGEventSource(stateID: .privateState) else { return false }
        for _ in 0..<count {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
                return false
            }
            down.flags = []
            up.flags = []
            down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            down.postToPid(front.processIdentifier)
            up.postToPid(front.processIdentifier)
        }
        return true
    }

    static func recognizes(_ symbol: String) -> Bool {
        mates[symbol] != nil || closers.contains(symbol)
    }

    /// Count unescaped quotes on the current line, ignoring English contractions such as don't.
    static func hasUnclosedQuote(_ quote: String, in before: String) -> Bool {
        guard let target = quote.first, quote.count == 1 else { return false }
        let line = before.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let chars = Array(line)
        var count = 0
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == target {
                if target == "'", i > 0, chars[i - 1].isLetter, i + 1 < chars.count, chars[i + 1].isLetter {
                    i += 1
                    continue
                }
                count += 1
            }
            i += 1
        }
        return count % 2 == 1
    }
}

/// The right delimiters are the suffix of the active host mark, ordered from inner to outer.
@MainActor
struct PunctuationTail {
    let client: CompositionTarget
    let field: AXUIElement?
    var text: String

    init(_ text: String, in client: CompositionTarget) {
        self.client = client
        field = client.focusedElement(timeout: 0.006)
        self.text = text
    }

    func matches(_ current: CompositionTarget) -> Bool {
        guard current.isSameClient(as: client), current.allowsAssistance else { return false }
        guard let field, let focus = current.focusedElement(timeout: 0.006) else { return true }
        return CFEqual(field, focus)
    }
}

extension CompositionTarget {
    private func deleteRangeVerifying(_ range: NSRange) -> Bool {
        let beforeLength = length
        insert("", replacing: range)
        if selection == NSRange(location: range.location, length: 0) {
            if let beforeLength, let afterLength = length {
                if afterLength == beforeLength - range.length { return true }
            } else {
                return true
            }
        }
        // Some rich editors (e.g. Lexical/Electron) ignore insertText("", replacementRange:).
        // Retry with a non-empty replacement that preserves the character immediately before `range`.
        if range.location > 0, let anchor = characterBefore(range.location) {
            let expanded = NSRange(location: anchor.range.location, length: anchor.range.length + range.length)
            let beforeRetry = length
            insert(anchor.text, replacing: expanded)
            if selection == NSRange(location: range.location, length: 0) {
                if let beforeRetry, let afterRetry = length {
                    return afterRetry == beforeRetry - range.length
                }
                return true
            }
        }
        return false
    }

    func backspaceInPair(tail: inout PunctuationTail?, pairedEnabled: Bool, allowSyntheticDelete: Bool = true) -> Bool {
        guard allowsAssistance else { return false }
        let selected = selection
        guard selected.length == 0, selected.location > 0, selected.location < NSNotFound else { return false }
        if var pending = tail, pending.matches(self) {
            guard let previous = characterBefore(selected.location) else { return false }
            mark("", caret: 0)
            guard deleteRangeVerifying(previous.range) else {
                // Never swallow Backspace when the host refuses programmatic deletion.
                insert(pending.text)
                tail = nil
                return false
            }
            if let first = pending.text.first, PairedPunctuation.mates[previous.text] == String(first) {
                pending.text.removeFirst()
            }
            if pending.text.isEmpty {
                tail = nil
            } else {
                tail = pending
                mark("", caret: 0, tail: pending.text)
            }
            return true
        }
        guard pairedEnabled, let previous = characterBefore(selected.location),
              let mate = PairedPunctuation.mates[previous.text],
              selected.location <= NSNotFound - mate.utf16.count,
              containsText(mate, in: NSRange(location: selected.location, length: mate.utf16.count)) == true else {
            return false
        }
        let pairRange = NSRange(location: previous.range.location, length: previous.range.length + mate.utf16.count)
        if deleteRangeVerifying(pairRange) { return true }
        if case .system = self, allowSyntheticDelete {
            // Host deletes the opener via the passthrough Backspace; ForwardDelete removes the mate right after it.
            _ = PairedPunctuation.postKey(kVK_ForwardDelete, mate.count)
        }
        return false
    }

    func insertPunctuation(_ symbol: String, prefix: String, preedit: String, caret: Int,
                           tail: inout PunctuationTail?) -> String {
        let single = prefix + symbol
        let selected = selection
        guard allowsAssistance else { insert(single); return single }
        if var pending = tail, pending.matches(self) {
            if pending.text.hasPrefix(symbol) {
                pending.text.removeFirst(symbol.count)
            } else if let mate = PairedPunctuation.mates[symbol] {
                pending.text = mate + pending.text
            }
            insert(single)
            tail = pending.text.isEmpty ? nil : pending
            if !pending.text.isEmpty { mark("", caret: 0, tail: pending.text) }
            return single
        }
        let validSelection = selected.location >= 0 && selected.location < NSNotFound && selected.length >= 0
            && selected.length <= NSNotFound - selected.location
        if validSelection, selected.length == 0, preedit.isEmpty, PairedPunctuation.closers.contains(symbol) {
            let next = NSRange(location: selected.location, length: symbol.utf16.count)
            if containsText(symbol, in: next) == true {
                let targetCaret = NSRange(location: NSMaxRange(next), length: 0)
                switch self {
                case .trial(let editor): editor.setSelectedRange(targetCaret)
                case .system(let host):
                    host.setMarkedText("", selectionRange: NSRange(location: 0, length: 0),
                                       replacementRange: targetCaret)
                    insert("")
                    if selection != targetCaret, !PairedPunctuation.postKey(kVK_RightArrow, symbol.count) {
                        insert(symbol, replacing: next)
                    }
                }
                return ""
            }
        }
        guard let mate = PairedPunctuation.mates[symbol] else { insert(single); return single }
        switch self {
        case .trial(let editor):
            guard validSelection else { insert(single); return single }
            let start = preedit.isEmpty ? selected.location : marked.location
            guard start >= 0, start < NSNotFound - single.utf16.count else { insert(single); return single }
            insert(single + mate)
            editor.setSelectedRange(NSRange(location: start + single.utf16.count, length: 0))
        case .system(let host):
            let currentMarked = marked
            let start = preedit.isEmpty ? selected.location : currentMarked.location
            let replacedLength = preedit.isEmpty ? selected.length : currentMarked.length
            let oldLength = length
            let hadMateAfter = (preedit.isEmpty && selected.length == 0 && start >= 0 && start <= NSNotFound - mate.utf16.count)
                ? containsText(mate, in: NSRange(location: start, length: mate.utf16.count))
                : nil
            insert(single)
            if start >= 0, replacedLength >= 0, start < NSNotFound - single.utf16.count - mate.utf16.count {
                let after = NSRange(location: start + single.utf16.count, length: 0)
                let expectedGrowth = single.utf16.count + mate.utf16.count - replacedLength
                let hostAddedMate = oldLength.flatMap { old in length.map { $0 - old == expectedGrowth } } ?? (hadMateAfter == false)
                if hostAddedMate, selection == after,
                   containsText(single, in: NSRange(location: start, length: single.utf16.count)) == true,
                   containsText(mate, in: NSRange(location: after.location, length: mate.utf16.count)) == true {
                    return single
                }
            }
            // Prefer real committed text + caret move (zero composition underline, native Backspace)
            // whenever Accessibility allows falling back to a synthetic Left Arrow on hosts that ignore replacementRange.
            if PairedPunctuation.canPostKey() {
                let mid = selection
                insert(mate)
                var movedSynchronously = false
                if mid.length == 0, mid.location >= 0, mid.location < NSNotFound - mate.utf16.count,
                   selection == NSRange(location: mid.location + mate.utf16.count, length: 0) {
                    host.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: mid)
                    insert("")
                    movedSynchronously = (selection == mid)
                }
                if !movedSynchronously {
                    _ = PairedPunctuation.postKey(kVK_LeftArrow, mate.count)
                }
                return single + mate
            }
            tail = PunctuationTail(mate, in: self)
            mark("", caret: 0, tail: mate)
        }
        return single + mate
    }
}
