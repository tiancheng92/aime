import AppKit
import Carbon

/// Read on the AX worker, after the caller has confirmed terminal focus.
/// A displayed line is only a hint. Even an exact caret doesn't identify the
/// shell's editable buffer, which may include wrapping or hidden characters.
struct TerminalLineReader {
    struct Line: Equatable, Sendable {
        let beforeCursor: String
        let afterCursor: String
        let exact: Bool
    }

    private static let limit = 384

    static func read(pid: pid_t) -> Line? {
        func active() -> Bool {
            pid > 0 && AXIsProcessTrusted() && !IsSecureEventInputEnabled()
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        guard active() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.06)
        func focused() -> (window: AXUIElement, field: AXUIElement)? {
            let keys = [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute]
            guard let values = TerminalFocus.attributes(app, keys),
                  CFGetTypeID(values[0]) == AXUIElementGetTypeID(),
                  CFGetTypeID(values[1]) == AXUIElementGetTypeID() else { return nil }
            return (values[0] as! AXUIElement, values[1] as! AXUIElement)
        }
        guard let (window, field) = focused(), !CFEqual(field, window) else { return nil }
        AXUIElementSetMessagingTimeout(field, 0.06)
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid,
              let identity = TerminalFocus.attributes(field, [kAXRoleAttribute, kAXFocusedAttribute]),
              let role = identity[0] as? String,
              role == kAXTextAreaRole || role == kAXTextFieldRole,
              identity[1] as? Bool == true,
              TerminalFocus.read(field, window: window) == .terminal else { return nil }

        func parameter(_ name: String, _ input: CFTypeRef) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(field, name as CFString, input, &result) == .success
            else { return nil }
            return result
        }
        func range(_ value: CFTypeRef?) -> NSRange? {
            var r = CFRange()
            guard let value, CFGetTypeID(value) == AXValueGetTypeID(),
                  AXValueGetValue(value as! AXValue, .cfRange, &r),
                  r.location >= 0, r.location < NSNotFound, r.length >= 0,
                  r.length <= NSNotFound - r.location else { return nil }
            return NSRange(location: r.location, length: r.length)
        }
        let stateKeys = [kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute]
        let lineKeys = [kAXInsertionPointLineNumberAttribute, kAXVisibleCharacterRangeAttribute]
        guard let state = TerminalFocus.attributes(field, stateKeys + lineKeys),
              let selected = range(state[0]), selected.length == 0,
              selected.location != 0 || role == kAXTextAreaRole else { return nil }
        let length = (state[1] as? NSNumber)?.intValue
        let insertionLine = (state[2] as? NSNumber)?.intValue
        let visible = range(state[3])
        let line = extract(caret: selected.location, insertionLine: insertionLine, count: length, visible: visible,
                           lineAt: { (parameter(kAXLineForIndexParameterizedAttribute, NSNumber(value: $0)) as? NSNumber)?.intValue },
                           rangeForLine: { range(parameter(kAXRangeForLineParameterizedAttribute, NSNumber(value: $0))) },
                           text: { requested in
            // No AXValue fallback. One bounded AXStringForRange is the only text request.
            var r = CFRange(location: requested.location, length: requested.length)
            guard active(), let input = AXValueCreate(.cfRange, &r) else { return nil }
            return parameter(kAXStringForRangeParameterizedAttribute, input) as? String
        })
        guard let line, let confirmed = TerminalFocus.attributes(field, stateKeys),
              range(confirmed[0]) == selected, (confirmed[1] as? NSNumber)?.intValue == length,
              let current = focused(), CFEqual(current.field, field), CFEqual(current.window, window),
              active() else { return nil }
        return line
    }

    static func extract(caret: Int, insertionLine: Int?, count: Int?, visible: NSRange?,
                        lineAt: (Int) -> Int?, rangeForLine: (Int) -> NSRange?,
                        text: (NSRange) -> String?) -> Line? {
        guard caret >= 0, caret < NSNotFound else { return nil }
        if let count, count <= 0 || count == NSNotFound || caret > count { return nil }
        let row: NSRange
        let exact = caret > 0
        if exact {
            guard let index = insertionLine ?? lineAt(caret), index >= 0, index < NSNotFound,
                  let range = rangeForLine(index), range.location >= 0, range.location <= caret,
                  range.length > 0, range.length <= limit, range.length <= NSNotFound - range.location,
                  caret <= NSMaxRange(range) else { return nil }
            row = range
        } else {
            // Some terminal surfaces expose a dummy 0+0 selection and no insertion
            // line. Locate only the last visible row using line numbers, never
            // fetch the viewport or walk backwards through previous prompts.
            guard insertionLine == nil, let count, let visible, visible.location >= 0,
                  visible.location < count, visible.length == count - visible.location,
                  let last = lineAt(count - 1), last >= 0, last < NSNotFound else { return nil }
            var low = max(visible.location, count - limit)
            var high = count - 1
            // Some clients expose a row range even without a real selection.
            // Check both sides of its start before skipping the binary search.
            if let range = rangeForLine(last), range.location >= low, range.location < count,
               range.length == count - range.location, lineAt(range.location) == last {
                low = range.location
                high = low
            }
            if low > 0 {
                guard let previous = lineAt(low - 1), previous >= 0, previous < last else { return nil }
            }
            while low < high {
                let mid = low + (high - low) / 2
                guard let index = lineAt(mid), index >= 0, index <= last else { return nil }
                if index == last { high = mid } else { low = mid + 1 }
            }
            row = NSRange(location: low, length: count - low)
        }
        if let count, NSMaxRange(row) > count { return nil }
        if let visible {
            guard visible.location >= 0, visible.location <= row.location, visible.length > 0,
                  visible.length <= NSNotFound - visible.location, NSMaxRange(visible) >= NSMaxRange(row)
            else { return nil }
        }
        guard let raw = text(row), raw.utf16.count == row.length else { return nil }
        return parse(raw, cursor: exact ? caret - row.location : nil)
    }

    // Accept simple shell prompts, user@host, cwd and common zsh decorations.
    // A prompt-looking substring in the middle of output is not sufficient.
    private static let prompt = try! NSRegularExpression(pattern:
        #"^(?:\([^()\r\n]{1,32}\) )?(?:[\w.-]+@[\w.-]+(?:[: ]\S+)? *[$%#>]|\[[\w.-]+@[\w.-]+ [^\]]+\][#$]|"#
        + #"[\w.-]+:\S+ [\w.-]+[$%]|[~/]\S* *[$%#>❯]|[╰─└ ]*[❯❱➜]|[\w.-]{1,48}[$%#>]|[$%#]) +"#)
    private static let sensitive = try! NSRegularExpression(pattern:
        #"(?i)pass(?:word|phrase|wd)|token|secret|(?:api|private|access)[_-]?key|credential|authorization|bearer|cookie|sshpass|"#
        + #"://[^\s/]+@|[ |&;](?:-[pi]\S*[\s|&;]|[a-z_]\w*=|sk-|gh[pousr]_|github_pat_|xox[baprs]-|AKIA)|[a-z0-9_+=-]{32,}"#)
    private static let invalid = CharacterSet.controlCharacters.union(.newlines)

    static func parse(_ raw: String, cursor: Int?) -> Line? {
        guard raw.utf16.count <= limit else { return nil }
        var row = raw
        if cursor != nil, row.last?.isNewline == true { row.removeLast() }
        guard row.rangeOfCharacter(from: invalid) == nil else { return nil }
        let all = NSRange(location: 0, length: row.utf16.count)
        guard let match = prompt.firstMatch(in: row, range: all),
              sensitive.firstMatch(in: row, range: all) == nil else { return nil }
        let start = NSMaxRange(match.range), end = cursor ?? all.length
        guard start < end, end <= all.length,
              let split = String.Index(utf16Offset: end, in: row).samePosition(in: row) else { return nil }
        let command = String.Index(utf16Offset: start, in: row)
        guard let segment = commandSegment(row[command...], at: split) else { return nil }
        return Line(beforeCursor: String(segment[..<split]), afterCursor: String(segment[split...]), exact: cursor != nil)
    }

    // Use insertion positions: immediately before an operator belongs to
    // its left command. No segment contains the middle of a two-scalar operator.
    private static func commandSegment(_ command: Substring, at cursor: String.Index) -> Substring? {
        let text = command.unicodeScalars
        guard text.contains(where: { $0 == "|" || $0 == "&" || $0 == ";" }) else { return command }
        var start = text.startIndex
        var index = start
        var quote: Unicode.Scalar?
        var selected: Substring?
        while index < text.endIndex {
            let current = index
            let char = text[index]
            text.formIndex(after: &index)
            if char == "\\", quote != "'" {
                guard index < text.endIndex else { return nil }
                text.formIndex(after: &index)
                continue
            }
            if quote != "'", char == "$" || char == "`" { return nil }
            if let delimiter = quote {
                if char == delimiter { quote = nil }
                continue
            }
            switch char {
            case "'", "\"": quote = char
            case "|", "&", ";":
                guard current > start else { return nil }
                if char == "&" {
                    guard index < text.endIndex, text[index] == "&" else { return nil }
                    text.formIndex(after: &index)
                } else if char == "|", index < text.endIndex, text[index] == "&" || text[index] == "|" {
                    text.formIndex(after: &index)
                }
                if start < cursor, cursor <= current {
                    // Trim only padding to the right of the caret. A space
                    // typed before the caret starts a new argument.
                    var end = current
                    while end > cursor, text[text.index(before: end)] == " " { text.formIndex(before: &end) }
                    selected = command[start..<end]
                }
                while index < text.endIndex, text[index] == " " { text.formIndex(after: &index) }
                start = index
            case "<", ">", "#", "(", ")", "{", "}", "[", "]", "!": return nil
            default: break
            }
        }
        guard quote == nil, start != text.startIndex else { return nil }
        if start < cursor { return command[start...] }
        return selected
    }
}
