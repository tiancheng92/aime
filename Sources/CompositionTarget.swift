import AppKit
import Carbon
import InputMethodKit
import OSLog

private let replaceLog = Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "replace")

private func replaceRangeSummary(_ range: NSRange?) -> String {
    guard let range else { return "nil" }
    return "\(range.location),\(range.length)"
}

private func replaceScalarDiff(_ expected: String, _ actual: String?) -> String {
    guard let actual else { return "nil(expU16=\(expected.utf16.count))" }
    if expected.utf8.elementsEqual(actual.utf8) { return "eq(u16=\(actual.utf16.count))" }
    let eScalars = Array(expected.unicodeScalars)
    let aScalars = Array(actual.unicodeScalars)
    let common = zip(eScalars, aScalars).prefix { $0 == $1 }.count
    let eHex = common < eScalars.count ? String(format: "U+%04X", eScalars[common].value) : "EOF"
    let aHex = common < aScalars.count ? String(format: "U+%04X", aScalars[common].value) : "EOF"
    let nbspEq = expected.replacingOccurrences(of: "\u{00A0}", with: " ")
        .utf8.elementsEqual(actual.replacingOccurrences(of: "\u{00A0}", with: " ").utf8)
    let trimEq = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        .utf8.elementsEqual(actual.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    return "diff@[\(common)](\(eHex)!=\(aHex),expU16=\(expected.utf16.count),actU16=\(actual.utf16.count),nbspEq=\(nbspEq),trimEq=\(trimEq))"
}

/// Both host adapters replace the active marked text or the current selection.
@MainActor
enum CompositionTarget {
    case system(IMKTextInput)
    case trial(NSTextView)

    private var insertion: NSRange { NSRange(location: NSNotFound, length: NSNotFound) }

    func mark(_ text: String, caret: Int, replacing range: NSRange? = nil) {
        KeyReads.invalidate()
        let selection = NSRange(location: caret, length: 0)
        // IMK highlights the entire plain string as selected, overriding an interior caret.
        let markedValue = NSAttributedString(string: text, attributes: [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .markedClauseSegment: 0
        ])
        switch self {
        case .system(let target):
            target.setMarkedText(markedValue, selectionRange: selection, replacementRange: range ?? insertion)
        case .trial(let editor):
            editor.setMarkedText(markedValue, selectedRange: selection, replacementRange: range ?? insertion)
        }
    }

    func insert(_ text: String, replacing range: NSRange? = nil) {
        KeyReads.invalidate()
        switch self {
        case .system(let target): target.insertText(text, replacementRange: range ?? insertion)
        case .trial(let editor): editor.insertText(text, replacementRange: range ?? insertion)
        }
    }

    /// The caret rectangle and the client's window level. Each is a round trip to the client; pass a
    /// `knownLevel` when the level is already known or not needed.
    func placement(caret: Int, knownLevel: Int? = nil) -> (NSRect, Int) {
        switch self {
        case .system(let target):
            var rect = NSRect.zero
            _ = target.attributes(forCharacterIndex: max(0, caret - 1), lineHeightRectangle: &rect)
            return (rect, knownLevel ?? Int(target.windowLevel()))
        case .trial(let editor):
            let rect = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
            return (rect, knownLevel ?? editor.window?.level.rawValue ?? 0)
        }
    }
}

/// Document offsets supplied by AppKit and IMK are UTF-16, including the marked text.
struct InputAnchor: Equatable {
    let selection: NSRange
    let marked: NSRange
    let before: String
    let after: String
    let selectedText: String?
}

struct PolishSource: Equatable {
    let selection: NSRange
    let range: NSRange
    let original: String
    var accessibilityField: AXUIElement? = nil
    var paragraphMarkers: AXTextMarkerRange? = nil
    var enclosingParagraph: NSRange? = nil
    var caretMarkers: AXTextMarkerRange? = nil
    var usesAXRangeText = false
    var scope: ActionTextScope = .paragraph
}

private enum ActionReadFailure: LocalizedError {
    case unavailable
    var errorDescription: String? { "无法确定原文范围，请先选中文字。" }
}

enum ActionTextScope {
    case precedingSentence, sentence, paragraph
}

/// All offsets returned by a field belong to that field's AX text, which can differ from IMK's document.
private struct AccessibleTextField {
    let element: AXUIElement

    func attribute(_ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    var selection: NSRange? {
        var selected = CFRange()
        guard let value = attribute(kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &selected), selected.location >= 0,
              selected.location < NSNotFound, selected.length >= 0, selected.length <= NSNotFound - selected.location else { return nil }
        return NSRange(location: selected.location, length: selected.length)
    }

    var length: Int? {
        if let count = attribute(kAXNumberOfCharactersAttribute) as? NSNumber, count.intValue > 0,
           count.intValue < NSNotFound { return count.intValue }
        return (attribute(kAXValueAttribute) as? NSString)?.length
    }

    func rangeValue(_ range: NSRange) -> AXValue? {
        var value = CFRange(location: range.location, length: range.length)
        return AXValueCreate(.cfRange, &value)
    }

    func parameter(_ name: String, _ input: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(element, name as CFString, input, &value) == .success ? value : nil
    }

    func rangeText(_ range: NSRange) -> NSString? {
        guard let parameter = rangeValue(range),
              let text = self.parameter(kAXStringForRangeParameterizedAttribute, parameter) as? NSString,
              text.length == range.length else { return nil }
        return text
    }

    func paragraph(at caret: NSRange) throws -> PolishSource? {
        guard caret.length == 0, let selected = attribute(kAXSelectedTextMarkerRangeAttribute),
              CFGetTypeID(selected) == AXTextMarkerRangeGetTypeID() else { return nil }
        let insertion = AXTextMarkerRangeCopyStartMarker(selected as! AXTextMarkerRange)
        guard let paragraph = parameter(kAXParagraphTextMarkerRangeForTextMarkerParameterizedAttribute, insertion),
              CFGetTypeID(paragraph) == AXTextMarkerRangeGetTypeID(),
              let text = parameter(kAXStringForTextMarkerRangeParameterizedAttribute, paragraph) as? NSString else { return nil }
        let start = AXTextMarkerRangeCopyStartMarker(paragraph as! AXTextMarkerRange)
        let before = AXTextMarkerRangeCreate(nil, start, insertion)
        guard let prefix = parameter(kAXStringForTextMarkerRangeParameterizedAttribute, before) as? NSString,
              caret.location >= prefix.length, prefix.length <= text.length,
              text.substring(to: prefix.length).utf8.elementsEqual((prefix as String).utf8) else { throw ActionReadFailure.unavailable }
        var contentsEnd = 0, end = 0
        text.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: 0, length: 0))
        guard end == text.length, prefix.length <= contentsEnd else { throw ActionReadFailure.unavailable }
        guard contentsEnd > 0 else { throw ShortcutSettingsError("当前段落为空。") }
        let range = NSRange(location: caret.location - prefix.length, length: contentsEnd)
        let original = text.substring(to: contentsEnd)
        guard let actual = rangeText(range), (actual as String).utf8.elementsEqual(original.utf8),
              contentsEnd == text.length else { throw ActionReadFailure.unavailable }
        return PolishSource(selection: caret, range: range, original: original, accessibilityField: element,
                            paragraphMarkers: (paragraph as! AXTextMarkerRange), caretMarkers: (selected as! AXTextMarkerRange),
                            usesAXRangeText: true)
    }

    var selectedMarkers: AXTextMarkerRange? {
        guard let value = attribute(kAXSelectedTextMarkerRangeAttribute),
              CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { return nil }
        return (value as! AXTextMarkerRange)
    }

    func losesSelectedParagraphBreaks(_ markers: AXTextMarkerRange) -> Bool {
        let first = AXTextMarkerRangeCopyStartMarker(markers), last = AXTextMarkerRangeCopyEndMarker(markers)
        guard !CFEqual(first, last),
              let left = parameter(kAXParagraphTextMarkerRangeForTextMarkerParameterizedAttribute, first),
              let right = parameter(kAXParagraphTextMarkerRangeForTextMarkerParameterizedAttribute, last),
              !CFEqual(left, right) else { return false }
        // A plain text control can provide the actual newlines in both its value and its range API.
        if let full = attribute(kAXValueAttribute) as? NSString,
           let ranged = rangeText(NSRange(location: 0, length: full.length)),
           (ranged as String).utf8.elementsEqual((full as String).utf8) { return false }
        return true
    }

    func read(_ range: NSRange) -> (range: NSRange, text: NSString)? {
        guard range.location >= 0, range.location < NSNotFound, range.length >= 0,
              range.length <= NSNotFound - range.location, let parameter = rangeValue(range) else { return nil }
        if range.length == 0 { return (range, "") }
        if let text = self.parameter(kAXStringForRangeParameterizedAttribute, parameter) as? NSString,
           text.length == range.length { return (range, text) }
        guard let full = attribute(kAXValueAttribute) as? NSString, NSMaxRange(range) <= full.length else { return nil }
        return (range, full.substring(with: range) as NSString)
    }

    static func waitForUpdate(_ matches: () -> Bool) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.20
        repeat {
            if matches() { return true }
            Thread.sleep(forTimeInterval: 0.008)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return matches()
    }

    func select(_ range: NSRange) -> Bool {
        guard let value = rangeValue(range),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success else { return false }
        return Self.waitForUpdate { selection == range }
    }

    func select(_ markers: AXTextMarkerRange) -> Bool {
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextMarkerRangeAttribute as CFString, markers) == .success else { return false }
        return Self.waitForUpdate {
            guard let current = attribute(kAXSelectedTextMarkerRangeAttribute) else { return false }
            return CFEqual(current, markers)
        }
    }

    func select(_ source: PolishSource) -> Bool {
        guard let paragraph = source.paragraphMarkers else { return select(source.range) }
        guard let enclosing = source.enclosingParagraph else { return select(paragraph) }
        guard select(source.range), let proposed = selectedMarkers else { return false }
        // Chromium gives the end of a block and the start of its neighbour the same integer offset.
        let start = AXTextMarkerRangeCopyStartMarker(source.range.location == enclosing.location ? paragraph : proposed)
        let end = AXTextMarkerRangeCopyEndMarker(NSMaxRange(source.range) == NSMaxRange(enclosing) ? paragraph : proposed)
        let exact = AXTextMarkerRangeCreate(nil, start, end)
        guard let text = parameter(kAXStringForTextMarkerRangeParameterizedAttribute, exact) as? String,
              text.utf8.elementsEqual(source.original.utf8) else { return false }
        return select(exact)
    }

    func settable(_ name: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &result) == .success && result.boolValue
    }
}

extension CompositionTarget {
    /// Scoped to one synchronous key handler or position check. Never keep a client's
    /// text or permissions here. A nested IMK callback, focus change or edit
    /// invalidates the outer handler even if IMK reuses the same proxy.
    @MainActor
    final class KeyReads {
        private static var revision: UInt64 = 0
        static func invalidate() { revision &+= 1 }
        private let started = KeyReads.revision
        private let client: CompositionTarget
        private var selected: NSRange?
        private var mark: NSRange?
        private var documentLength: Int?

        init(_ client: CompositionTarget) { self.client = client }

        private func matches(_ target: CompositionTarget) -> Bool {
            started == Self.revision && client.isSameClient(as: target) && !IsSecureEventInputEnabled()
        }

        func selection(in target: CompositionTarget) -> NSRange {
            guard matches(target) else { return target.selection }
            if let selected { return selected }
            let value = target.selection
            if value.location >= 0, value.location < NSNotFound, value.length >= 0,
               value.length <= NSNotFound - value.location { selected = value }
            return value
        }

        func marked(in target: CompositionTarget) -> NSRange {
            guard matches(target) else { return target.marked }
            if let mark { return mark }
            let value = target.marked
            mark = value
            return value
        }

        func length(in target: CompositionTarget) -> Int? {
            guard matches(target) else { return target.length }
            if let documentLength { return documentLength }
            let value = target.length
            if let value, value > 0 { documentLength = value }
            return value
        }
    }

    func isSameClient(as other: CompositionTarget) -> Bool {
        switch (self, other) {
        case (.trial(let first), .trial(let second)): return first === second
        case (.system(let first), .system(let second)):
            return first as AnyObject === second as AnyObject
        default: return false
        }
    }

    enum FocusedElementLookup {
        case element(AXUIElement)
        case unavailable(AXError)
        case untrusted

        func matches(_ expected: AXUIElement, allowTransientTimeout: Bool = true) -> Bool {
            switch self {
            case .element(let current): return CFEqual(expected, current)
            // Transient AX IPC timeout (common in Electron/Chromium when busy);
            // keep relying on the IMK client anchor check.
            case .unavailable(.cannotComplete): return allowTransientTimeout
            case .unavailable, .untrusted: return false
            }
        }
    }

    var focusedElement: AXUIElement? { focusedElement(timeout: 0.10) }

    func focusedElement(timeout: Float) -> AXUIElement? {
        if case .element(let field) = focusedElementLookup(timeout: timeout) { return field }
        return nil
    }

    private static func matchingActiveApplication(for bundleID: String?,
                                                  frontmost: NSRunningApplication?,
                                                  keyFocus: @autoclosure () -> NSRunningApplication?) -> NSRunningApplication? {
        guard let bundleID, !bundleID.isEmpty else { return keyFocus() ?? frontmost }
        if let frontmost, frontmost.bundleIdentifier == bundleID { return frontmost }
        if let focused = keyFocus(), focused.bundleIdentifier == bundleID { return focused }
        return nil
    }

    static func allowsSystemAssistance(hostBundleID: String?,
                                       secureInput: Bool,
                                       frontmostBundleID: String?,
                                       keyFocusBundleID: @autoclosure () -> String?) -> Bool {
        guard !secureInput else { return false }
        guard let hostBundleID, !hostBundleID.isEmpty else { return true }
        return frontmostBundleID == hostBundleID || keyFocusBundleID() == hostBundleID
    }

    private var activeSystemApplication: NSRunningApplication? {
        guard case .system(let host) = self else { return nil }
        return Self.matchingActiveApplication(
            for: host.bundleIdentifier(),
            frontmost: NSWorkspace.shared.frontmostApplication,
            keyFocus: FocusedInputSourceSelection.keyboardFocusApplication()
        )
    }

    func focusedElementLookup(timeout: Float = 0.10) -> FocusedElementLookup {
        guard case .system = self, AXIsProcessTrusted(), let pid = activeSystemApplication?.processIdentifier else {
            return .untrusted
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return .unavailable(status)
        }
        let field = value as! AXUIElement
        AXUIElementSetMessagingTimeout(field, timeout)
        return .element(field)
    }

    var allowsAssistance: Bool {
        guard !IsSecureEventInputEnabled() else { return false }
        switch self {
        case .system(let host):
            let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let hostID = host.bundleIdentifier()
            return Self.allowsSystemAssistance(
                hostBundleID: hostID,
                secureInput: false,
                frontmostBundleID: frontmost,
                keyFocusBundleID: FocusedInputSourceSelection.keyboardFocusApplication()?.bundleIdentifier
            )
        case .trial(let view):
            return !(view.delegate is NSSecureTextField) && !(view.window?.firstResponder is NSSecureTextField)
        }
    }

    var selection: NSRange {
        switch self {
        case .trial(let view): return view.selectedRange()
        case .system(let host): return host.selectedRange()
        }
    }

    var marked: NSRange {
        switch self {
        case .trial(let view): return view.markedRange()
        case .system(let host): return host.markedRange()
        }
    }

    var hasMarkedText: Bool {
        hasMarkedText(using: nil)
    }

    func hasMarkedText(using reads: KeyReads?) -> Bool {
        // IMK may report either NSNotFound or a zero-length range for no preedit.
        let range = reads?.marked(in: self) ?? marked
        return range.location != NSNotFound && range.length != 0
    }

    var length: Int? {
        let value: Int
        switch self {
        case .trial(let view): value = (view.string as NSString).length
        case .system(let host): value = host.length()
        }
        return (0..<NSNotFound).contains(value) ? value : nil
    }

    func length(using reads: KeyReads?) -> Int? {
        guard let reads else { return length }
        return reads.length(in: self)
    }

    private func read(_ requested: NSRange) -> (range: NSRange, text: NSString)? {
        guard requested.location >= 0, requested.location < NSNotFound, requested.length >= 0,
              requested.length <= NSNotFound - requested.location else { return nil }
        if requested.length == 0 { return (requested, "") }
        switch self {
        case .trial(let view):
            let source = view.string as NSString
            guard NSMaxRange(requested) <= source.length else { return nil }
            return (requested, source.substring(with: requested) as NSString)
        case .system(let host):
            var actual = NSRange(location: NSNotFound, length: 0)
            guard let text = host.string(from: requested, actualRange: &actual) as NSString?,
                  actual.location >= 0, actual.location < NSNotFound, actual.length == text.length,
                  actual.length <= NSNotFound - actual.location else { return nil }
            return (actual, text)
        }
    }

    func containsText(_ text: String, in range: NSRange) -> Bool? {
        guard let value = read(range), NSIntersectionRange(value.range, range) == range else { return nil }
        let local = NSRange(location: range.location - value.range.location, length: range.length)
        return value.text.substring(with: local) == text
    }

    func hasText(at offset: Int) -> Bool {
        for size in 1...2 where offset < NSNotFound - size {
            if let value = read(NSRange(location: offset, length: size)),
               value.range.location <= offset, NSMaxRange(value.range) > offset { return true }
        }
        return false
    }

    private func adjacentText(in requested: NSRange, preceding: Bool) -> String {
        guard let value = read(requested) else { return "" }
        let part = NSIntersectionRange(requested, value.range)
        guard part.length > 0,
              preceding ? NSMaxRange(part) == NSMaxRange(requested) : part.location == requested.location else { return "" }
        return value.text.substring(with: NSRange(location: part.location - value.range.location, length: part.length))
    }

    func characterBefore(_ location: Int) -> (text: String, range: NSRange)? {
        guard allowsAssistance, location > 0, location < NSNotFound else { return nil }
        let start = max(0, location - 8)
        let before = adjacentText(in: NSRange(location: start, length: location - start), preceding: true)
        guard let last = before.last else { return nil }
        let string = String(last)
        let size = string.utf16.count
        guard size > 0, size <= location else { return nil }
        return (string, NSRange(location: location - size, length: size))
    }

    func anchor(using reads: KeyReads? = nil, includeSelected: Bool = false, composing: Bool = false,
                markedText: String = "", caret: Int = 0, initial: InputAnchor? = nil) -> InputAnchor? {
        guard allowsAssistance else { return nil }
        let selected = reads?.selection(in: self) ?? selection
        let mark = reads?.marked(in: self) ?? marked
        var range = composing ? mark : selected
        let selectedValid = selected.location >= 0 && selected.location < NSNotFound
            && selected.length >= 0 && selected.length <= NSNotFound - selected.location
        let markValid = mark.location >= 0 && mark.location < NSNotFound
            && mark.length > 0 && mark.length <= NSNotFound - mark.location
        var inferred = false
        if composing && (!markValid || (selectedValid && (selected.location < mark.location
                                        || NSMaxRange(selected) > NSMaxRange(mark)))) {
            let unlocated = InputAnchor(selection: selected, marked: mark, before: "", after: "", selectedText: nil)
            guard !markedText.isEmpty, selectedValid else { return unlocated }
            if !markValid, let initial, selected == initial.selection, let live = anchor(),
               live.selection == selected, live.marked == mark, live.after == initial.after {
                // Some hosts keep the preedit outside the document. Re-read the insertion point.
                return live
            }
            // Chrome can report a composition-relative marked range but a document-relative selection.
            // Use the selection (or the caret inside the inline text) only if its contents match exactly.
            let size = markedText.utf16.count
            let origin: Int
            if selected.length == size { origin = selected.location }
            else if selected.length == 0 { origin = selected.location - caret }
            else { return unlocated }
            let origins = [origin, initial?.selection.location].compactMap { $0 }
            guard let start = origins.first(where: { position in
                guard position >= 0, position <= NSNotFound - size,
                      position == selected.location || position + caret == selected.location else { return false }
                let inline = NSRange(location: position, length: size)
                guard let value = read(inline), NSIntersectionRange(inline, value.range) == inline else { return false }
                let local = NSRange(location: position - value.range.location, length: size)
                return value.text.substring(with: local) == markedText
            }) else { return unlocated }
            range = NSRange(location: start, length: size)
            inferred = true
        } else if !composing && !selectedValid {
            return nil
        }
        let (before, after) = context(around: range, probeAfter: inferred, reads: reads)
        var selectedText: String?
        if includeSelected && selected.length > 0 {
            guard let value = read(selected), value.range == selected else { return nil }
            selectedText = value.text as String
        }
        return InputAnchor(selection: selected, marked: mark, before: before, after: after, selectedText: selectedText)
    }

    func matchesText(_ text: String, in range: NSRange) -> Bool {
        self.text(in: range)?.utf8.elementsEqual(text.utf8) == true
    }

    func text(in range: NSRange) -> String? {
        guard allowsAssistance, let value = read(range), value.range == range else { return nil }
        return value.text as String
    }

    static func beforeWindowStart(for location: Int) -> Int {
        guard location > 256 else { return 0 }
        // Align the context start to 128-UTF-16-unit boundaries so consecutive commits in a
        // long document keep an identical `before` prefix for server-side prompt KV caching.
        return ((location - 128) / 128) * 128
    }

    func context(around range: NSRange, probeAfter: Bool = false, reads: KeyReads? = nil) -> (before: String, after: String) {
        guard allowsAssistance, range.location >= 0, range.location < NSNotFound, range.length >= 0,
              range.length <= NSNotFound - range.location else { return ("", "") }
        let start = Self.beforeWindowStart(for: range.location)
        let end = NSMaxRange(range)
        // A synchronous IMK query may change the focused field before it
        // returns. Recheck before sending any text requests to that client.
        let documentLength = length(using: reads)
        guard allowsAssistance else { return ("", "") }
        let available = (documentLength ?? NSNotFound) - end
        let probeTail = probeAfter || documentLength == nil || documentLength == 0 || available < 0
        var count = probeTail && available <= 0 ? min(256, NSNotFound - end) : max(0, min(256, available))
        let leftCount = range.location - start
        // At a plain insertion point the two context windows are contiguous.
        // Keep nonempty ranges out of this request. Some clients clamp reads
        // to one side, so only split an exact response.
        if case .system = self, range.length == 0, !probeTail, leftCount > 0, count > 0 {
            let both = NSRange(location: start, length: leftCount + count)
            if let value = read(both), value.range == both {
                return (value.text.substring(to: leftCount), value.text.substring(from: leftCount))
            }
            guard allowsAssistance else { return ("", "") }
        }
        let before = adjacentText(in: NSRange(location: start, length: leftCount), preceding: true)
        // A client may report zero length yet own text. Only accept an
        // explicit, successful empty range here. Keep the small probes for
        // clients which reject an overlong range or return a different range.
        let tailRange = NSRange(location: end, length: count)
        var after: String
        if end == 0, documentLength == 0, !probeAfter {
            let reply = read(tailRange)
            if let reply, reply.range.location == 0 {
                return ("", reply.text.substring(to: min(reply.text.length, count)))
            }
            after = ""
        } else {
            after = adjacentText(in: tailRange, preceding: false)
        }
        // A composition-relative document length cannot bound an absolute range. A host that
        // rejects overlong requests may still expose a short suffix such as a final punctuation mark.
        if probeTail && count > 2 && after.isEmpty {
            var first = adjacentText(in: NSRange(location: end, length: 2), preceding: false)
            if first.isEmpty { first = adjacentText(in: NSRange(location: end, length: 1), preceding: false) }
            if !first.isEmpty {
                while count > 4 && after.isEmpty {
                    count /= 2
                    after = adjacentText(in: NSRange(location: end, length: count), preceding: false)
                }
                if after.isEmpty { after = first }
            }
        }
        return (before, after)
    }

    func polishSource() throws -> PolishSource {
        try actionSource(.paragraph)
    }

    private func accessibleActionField(from element: AXUIElement) throws -> AccessibleTextField? {
        let field = AccessibleTextField(element: element)
        if field.attribute(kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole ||
            (field.attribute("AXProtectedContent") as? NSNumber)?.boolValue == true {
            throw ShortcutSettingsError("安全输入框不能润色。")
        }
        guard let role = field.attribute(kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) else { return nil }
        return field
    }

    private func focusedActionField(timeout: Float = 0.15) throws -> AccessibleTextField? {
        guard allowsAssistance, let element = focusedElement(timeout: timeout) else { return nil }
        return try accessibleActionField(from: element)
    }

    // Task.yield() can resume inside the same IMK callback, while the host is still
    // waiting for our reply. Defer the AX read and retry only a transient IPC failure.
    static func postCommitFocus(_ lookup: () -> FocusedElementLookup) async
        -> FocusedElementLookup {
        for delay in [4, 8, 16] {
            do { try await Task.sleep(for: .milliseconds(delay)) }
            catch { break }
            let focus = lookup()
            if case .unavailable(.cannotComplete) = focus { continue }
            return focus
        }
        return .unavailable(.cannotComplete)
    }

    /// IMK supplies the document anchor even without Accessibility permission. A focused element that is not
    /// a plain text field (a web area or custom editor) is treated the same way: only the anchor is checked.
    /// Secure fields never get predictions.
    func predictionFocus() -> FocusedElementLookup {
        let focus = focusedElementLookup(timeout: 0.025)
        guard case .element(let element) = focus else { return focus }
        do {
            return try accessibleActionField(from: element) == nil ? .untrusted : focus
        } catch {
            return .unavailable(.invalidUIElement)
        }
    }

    func isCurrent(_ source: PolishSource, allowTransientTimeout: Bool = false,
                   expectedContext: (before: String, after: String)? = nil) -> Bool {
        guard allowsAssistance else { return false }
        if let saved = source.accessibilityField {
            let lookup = focusedElementLookup(timeout: allowTransientTimeout ? 0.10 : 0.20)
            let element: AXUIElement
            switch lookup {
            case .element(let current):
                element = current
            case .unavailable(.cannotComplete):
                return allowTransientTimeout
            case .unavailable, .untrusted:
                return false
            }
            guard CFEqual(element, saved), let field = try? accessibleActionField(from: element),
                  field.selection == source.selection else { return false }
            if let markers = source.caretMarkers {
                guard let current = field.attribute(kAXSelectedTextMarkerRangeAttribute), CFEqual(current, markers) else { return false }
            }
            let original = source.usesAXRangeText ? field.rangeText(source.range) : field.read(source.range)?.text
            guard (original as String?)?.utf8.elementsEqual(source.original.utf8) == true else { return false }
            if let expectedContext {
                return context(for: source, in: field) == expectedContext
            }
            return true
        }
        guard selection == source.selection && matchesText(source.original, in: source.range) else { return false }
        if let expectedContext {
            return context(around: source.range, probeAfter: true) == expectedContext
        }
        return true
    }

    func context(for source: PolishSource) -> (before: String, after: String) {
        guard let saved = source.accessibilityField else { return context(around: source.range, probeAfter: true) }
        guard let field = try? focusedActionField(), CFEqual(field.element, saved) else { return ("", "") }
        return context(for: source, in: field)
    }

    private func context(for source: PolishSource, in field: AccessibleTextField) -> (before: String, after: String) {
        let start = Self.beforeWindowStart(for: source.range.location)
        let before = source.range.location - start
        let end = NSMaxRange(source.range)
        if source.usesAXRangeText {
            // A contenteditable's AXValue / AXNumberOfCharacters can omit block separators or stay stale
            // after IMK insertText while AXStringForRange already reflects the live DOM.
            let left = before > 0 ? (field.rangeText(NSRange(location: start, length: before)) as String? ?? "") : ""
            let capacity = min(256, NSNotFound - end)
            guard capacity > 0 else { return (left, "") }
            if field.rangeText(NSRange(location: end, length: 1)) == nil,
               capacity < 2 || field.rangeText(NSRange(location: end, length: 2)) == nil {
                return (left, "")
            }
            if let right = field.rangeText(NSRange(location: end, length: capacity)) { return (left, right as String) }
            var lo = 0, hi = capacity
            while lo < hi {
                let count = (lo + hi + 1) / 2
                if field.rangeText(NSRange(location: end, length: count)) != nil { lo = count } else { hi = count - 1 }
            }
            return (left, lo > 0 ? (field.rangeText(NSRange(location: end, length: lo)) as String? ?? "") : "")
        }
        guard let length = field.length, NSMaxRange(source.range) <= length else { return ("", "") }
        let left = field.read(NSRange(location: start, length: before))
        let right = field.read(NSRange(location: end, length: min(256, length - end)))
        return (left?.text as String? ?? "", right?.text as String? ?? "")
    }

    @MainActor
    func replace(_ source: PolishSource, with value: String) async throws {
        try Task.checkCancellation()
        let changed = ShortcutSettingsError("编辑位置或原文已改变，请重试。")
        let failed = ShortcutSettingsError("宿主未确认替换原文。")
        let field = try focusedActionField()
        guard isCurrent(source) else { throw changed }
        if value.utf8.elementsEqual(source.original.utf8) { return }
        let hostBundle: String
        switch self {
        case .system(let host):
            let id = host.bundleIdentifier() ?? ""
            hostBundle = id.isEmpty ? (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown") : id
        case .trial:
            hostBundle = "trial"
        }
        let startedAt = ContinuousClock.now
        let axSource = source.accessibilityField != nil
        let oldLength = axSource ? field?.length : length
        let oldContext = context(for: source)
        let output = NSRange(location: source.range.location, length: value.utf16.count)
        guard output.length < NSNotFound - output.location else {
            replaceLog.error("replace failed(overflow) host=\(hostBundle, privacy: .public) range=\(replaceRangeSummary(source.range), privacy: .public) valueU16=\(value.utf16.count, privacy: .public)")
            throw failed
        }
        let result = PolishSource(selection: output, range: output, original: value, accessibilityField: source.accessibilityField,
                                  usesAXRangeText: source.usesAXRangeText)

        // AX and IMK need not share coordinates. An AX-read source always stays bound to its field.
        // An IMK-read source can use AX to select only after checking the actual selected text.
        let needsSelection = source.range != source.selection
        let selector = source.paragraphMarkers != nil ? kAXSelectedTextMarkerRangeAttribute : kAXSelectedTextRangeAttribute
        let useField = field.map { (axSource || $0.selection == source.selection) && (!needsSelection || $0.settable(selector)) } == true
        var changedSelection = false
        func restoreSelection() {
            guard changedSelection, let field, let current = try? focusedActionField(), CFEqual(field.element, current.element),
                  field.selection == source.range, originalIsSelected(field) else { return }
            if let caret = source.caretMarkers { _ = field.select(caret) } else { _ = field.select(source.selection) }
        }
        func originalIsSelected(_ field: AccessibleTextField) -> Bool {
            let text = field.attribute(kAXSelectedTextAttribute) as? String ?? field.read(source.range)?.text as String?
            if let text { return text.utf8.elementsEqual(source.original.utf8) }
            return !axSource && selection == source.range && matchesText(source.original, in: source.range)
        }
        if useField, let field {
            if let saved = source.accessibilityField, !CFEqual(field.element, saved) { throw changed }
            changedSelection = needsSelection
            if changedSelection, !field.select(source) {
                let currentSel = replaceRangeSummary(field.selection)
                let role = (field.attribute(kAXRoleAttribute) as? String) ?? "nil"
                replaceLog.error("replace failed(select) host=\(hostBundle, privacy: .public) role=\(role, privacy: .public) axSource=\(axSource, privacy: .public) usesAXRange=\(source.usesAXRangeText, privacy: .public) hasParaMarkers=\(source.paragraphMarkers != nil, privacy: .public) hasEnclosing=\(source.enclosingParagraph != nil, privacy: .public) srcSel=\(replaceRangeSummary(source.selection), privacy: .public) srcRange=\(replaceRangeSummary(source.range), privacy: .public) afterSel=\(currentSel, privacy: .public)")
                restoreSelection(); throw failed
            }
            guard let current = try? focusedActionField(), CFEqual(field.element, current.element),
                  field.selection == source.range, originalIsSelected(field) else {
                let currentSel = replaceRangeSummary(field.selection)
                replaceLog.warning("replace changed(post-select) host=\(hostBundle, privacy: .public) srcRange=\(replaceRangeSummary(source.range), privacy: .public) afterSel=\(currentSel, privacy: .public) origSelected=\(originalIsSelected(field), privacy: .public)")
                restoreSelection(); throw changed
            }
            // Chromium can report a successful AXSelectedText write without editing the DOM.
            // Its normal text insertion replaces the verified active selection in one edit.
            insert(value)
        } else {
            if axSource {
                let native = try actionSource(source.scope, selection: selection, length: length, field: nil)
                guard source.selection == native.selection, source.range == native.range,
                      source.original.utf8.elementsEqual(native.original.utf8) else { throw changed }
            }
            if source.selection == source.range { insert(value) }
            else {
                if case .system(let host) = self, !host.supportsProperty(UInt32(kTSMDocumentSupportDocumentAccessPropertyTag)) {
                    throw ShortcutSettingsError("宿主不支持指定替换范围，请先选中文字。")
                }
                insert(value, replacing: source.range)
            }
        }
        var usedStaleLengthFallback = false
        func confirmed() -> Bool {
            let actual: String?
            let newLength: Int?
            let confirmedContext: (before: String, after: String)
            let caretAtEnd: Bool
            if let saved = source.accessibilityField {
                guard let current = try? focusedActionField(timeout: 0.15), CFEqual(current.element, saved) else { return false }
                actual = (source.usesAXRangeText ? current.rangeText(output) : current.read(output)?.text) as String?
                newLength = current.length
                confirmedContext = context(for: result, in: current)
                caretAtEnd = current.selection == NSRange(location: NSMaxRange(output), length: 0)
            } else {
                actual = text(in: output)
                newLength = length
                confirmedContext = context(around: result.range, probeAfter: true)
                caretAtEnd = selection == NSRange(location: NSMaxRange(output), length: 0)
            }
            guard actual?.utf8.elementsEqual(value.utf8) == true && confirmedContext == oldContext else { return false }
            if let oldLength, oldLength >= source.range.length, let newLength,
               newLength - (oldLength - source.range.length) != output.length {
                // Chromium/Electron contenteditable AXTextArea can keep AXNumberOfCharacters / AXValue stale
                // after IMK insertText while AXStringForRange and AXSelectedTextRange already reflect the edit.
                guard source.usesAXRangeText, caretAtEnd else { return false }
                let staleCache = newLength < NSMaxRange(output) || newLength == oldLength
                let reachedLiveEOF = oldContext.after.utf16.count < 256
                guard staleCache || reachedLiveEOF else { return false }
                usedStaleLengthFallback = true
            }
            return true
        }
        func logVerifyTimeout(attempts: Int) {
            let elapsed = ContinuousClock.now - startedAt
            let elapsedMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            let expectedNewLength = oldLength.map { $0 - source.range.length + output.length }
            let origNL = source.original.filter(\.isNewline).count
            let valNL = value.filter(\.isNewline).count
            let imkRaw = read(output)
            let imkSliced: String? = imkRaw.flatMap { raw in
                guard NSIntersectionRange(raw.range, output) == output else { return nil }
                let local = NSRange(location: output.location - raw.range.location, length: output.length)
                return raw.text.substring(with: local)
            }
            let imkInfo = "imkSel=\(replaceRangeSummary(selection)) imkLen=\(length.map(String.init) ?? "nil") imkRawRange=\(replaceRangeSummary(imkRaw?.range)) imkExact=\(replaceScalarDiff(value, text(in: output))) imkSliced=\(replaceScalarDiff(value, imkSliced))"
            if let saved = source.accessibilityField {
                let savedField = AccessibleTextField(element: saved)
                let focusDesc: String
                switch focusedElementLookup(timeout: 0.20) {
                case .element(let current):
                    let same = CFEqual(current, saved)
                    let curField = AccessibleTextField(element: current)
                    let role = (curField.attribute(kAXRoleAttribute) as? String) ?? "nil"
                    focusDesc = "elem(same=\(same),role=\(role),sel=\(replaceRangeSummary(curField.selection)))"
                case .unavailable(let code):
                    focusDesc = "unavailable(\(code.rawValue))"
                case .untrusted:
                    focusDesc = "untrusted"
                }
                let rangeTextVal = savedField.rangeText(output) as String?
                let rawRangeTextVal = savedField.rangeValue(output).flatMap {
                    savedField.parameter(kAXStringForRangeParameterizedAttribute, $0) as? String
                }
                let readVal = savedField.read(output)?.text as String?
                let numChars = (savedField.attribute(kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
                let axValLen = (savedField.attribute(kAXValueAttribute) as? NSString)?.length
                let newLen = savedField.length
                let newCtx = context(for: result, in: savedField)
                let lenMatch = (oldLength != nil && newLen != nil && expectedNewLength != nil) ? (newLen == expectedNewLength) : true
                replaceLog.error("replace failed(verify-timeout) host=\(hostBundle, privacy: .public) axSource=true usesAXRange=\(source.usesAXRangeText, privacy: .public) useField=\(useField, privacy: .public) needsSel=\(needsSelection, privacy: .public) attempts=\(attempts, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) srcRange=\(replaceRangeSummary(source.range), privacy: .public) outRange=\(replaceRangeSummary(output), privacy: .public) origNL=\(origNL, privacy: .public) valNL=\(valNL, privacy: .public) oldLen=\(oldLength.map(String.init) ?? "nil", privacy: .public) newLen=\(newLen.map(String.init) ?? "nil", privacy: .public) expLen=\(expectedNewLength.map(String.init) ?? "nil", privacy: .public) lenOK=\(lenMatch, privacy: .public) numChars=\(numChars.map(String.init) ?? "nil", privacy: .public) axValLen=\(axValLen.map(String.init) ?? "nil", privacy: .public) focus=\(focusDesc, privacy: .public) savedSel=\(replaceRangeSummary(savedField.selection), privacy: .public) axRangeText=\(replaceScalarDiff(value, rangeTextVal), privacy: .public) axRangeRaw=\(replaceScalarDiff(value, rawRangeTextVal), privacy: .public) axRead=\(replaceScalarDiff(value, readVal), privacy: .public) before=\(replaceScalarDiff(oldContext.before, newCtx.before), privacy: .public) after=\(replaceScalarDiff(oldContext.after, newCtx.after), privacy: .public) \(imkInfo, privacy: .public)")
            } else {
                let newLen = length
                let newCtx = context(around: result.range, probeAfter: true)
                let lenMatch = (oldLength != nil && newLen != nil && expectedNewLength != nil) ? (newLen == expectedNewLength) : true
                replaceLog.error("replace failed(verify-timeout) host=\(hostBundle, privacy: .public) axSource=false useField=\(useField, privacy: .public) needsSel=\(needsSelection, privacy: .public) attempts=\(attempts, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) srcRange=\(replaceRangeSummary(source.range), privacy: .public) outRange=\(replaceRangeSummary(output), privacy: .public) origNL=\(origNL, privacy: .public) valNL=\(valNL, privacy: .public) oldLen=\(oldLength.map(String.init) ?? "nil", privacy: .public) newLen=\(newLen.map(String.init) ?? "nil", privacy: .public) expLen=\(expectedNewLength.map(String.init) ?? "nil", privacy: .public) lenOK=\(lenMatch, privacy: .public) before=\(replaceScalarDiff(oldContext.before, newCtx.before), privacy: .public) after=\(replaceScalarDiff(oldContext.after, newCtx.after), privacy: .public) \(imkInfo, privacy: .public)")
            }
        }
        // IMK may still be finishing the insert. Let the host answer AX before checking its text.
        if case .system = self { try await Task.sleep(for: .milliseconds(8)) }
        let deadline = ContinuousClock.now + .milliseconds(500)
        var attempts = 1
        while !confirmed() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                logVerifyTimeout(attempts: attempts)
                restoreSelection(); throw failed
            }
            try await Task.sleep(for: .milliseconds(12))
            attempts += 1
        }
        let elapsed = ContinuousClock.now - startedAt
        let elapsedMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        replaceLog.debug("replace ok host=\(hostBundle, privacy: .public) axSource=\(axSource, privacy: .public) usesAXRange=\(source.usesAXRangeText, privacy: .public) useField=\(useField, privacy: .public) staleLen=\(usedStaleLengthFallback, privacy: .public) attempts=\(attempts, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
    }

    private static let periodBeforeLowercase = try! NSRegularExpression(pattern: #"\.[\t\p{Zs}]+(?=[a-z])"#)
    private static let trailingAbbreviation = try! NSRegularExpression(pattern:
        #"\b(?:(?i:(?:[a-z]\.){2,}|(?:mr|mrs|ms|dr|prof|sr|jr|vs|etc)\.)|[A-Z]\.)$"#)

    private static func sentenceRange(in text: NSString, paragraph: NSRange, at position: Int) throws -> NSRange {
        var first = paragraph.location
        var end = NSMaxRange(paragraph)
        func considerBoundary(_ boundary: Int) {
            guard boundary > first && boundary < end else { return }
            let previous = text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards,
                                                 range: NSRange(location: first, length: boundary - first))
            if previous.location != NSNotFound, text.character(at: previous.location) == 46 {
                let start = max(first, previous.location - 16)
                let tail = NSRange(location: start, length: NSMaxRange(previous) - start)
                if trailingAbbreviation.firstMatch(in: text as String, range: tail) != nil { return }
            }
            if position < boundary { end = boundary } else { first = boundary }
        }
        text.enumerateSubstrings(in: paragraph, options: [.bySentences, .substringNotRequired]) { _, range, _, stop in
            considerBoundary(NSMaxRange(range))
            if end < NSMaxRange(paragraph) { stop.pointee = true }
        }
        // Foundation often joins a new lowercase Pinyin sentence to the English sentence before it.
        let nativeRange = NSRange(location: first, length: end - first)
        periodBeforeLowercase.enumerateMatches(in: text as String, range: nativeRange) { match, _, stop in
            if let match { considerBoundary(NSMaxRange(match.range)) }
            if end < NSMaxRange(nativeRange) { stop.pointee = true }
        }
        let sentence = NSRange(location: first, length: end - first)
        let visible = CharacterSet.whitespacesAndNewlines.inverted
        let head = text.rangeOfCharacter(from: visible, options: [], range: sentence)
        let tail = text.rangeOfCharacter(from: visible, options: .backwards, range: sentence)
        guard head.location != NSNotFound, tail.location != NSNotFound else { throw ActionReadFailure.unavailable }
        return NSRange(location: head.location, length: NSMaxRange(tail) - head.location)
    }

    func actionSource(_ scope: ActionTextScope) throws -> PolishSource {
        guard allowsAssistance else { throw ActionReadFailure.unavailable }
        if scope != .precedingSentence, let field = try focusedActionField(), let caret = field.selection {
            let markers = field.selectedMarkers
            if let markers, field.losesSelectedParagraphBreaks(markers) {
                let flat = field.parameter(kAXStringForTextMarkerRangeParameterizedAttribute, markers) as? String
                let native = try? actionSource(scope, selection: selection, length: length, field: nil)
                if let native, native.selection.length > 0, native.original.contains(where: \.isNewline), let flat,
                   native.original.filter({ !$0.isNewline }).utf8.elementsEqual(flat.filter({ !$0.isNewline }).utf8) {
                    return native
                }
                throw ShortcutSettingsError("编辑器未提供跨段选区的换行，请分段处理。")
            }
            do {
                if let paragraph = try field.paragraph(at: caret) {
                    if scope == .paragraph { return paragraph }
                    let text = paragraph.original as NSString
                    let whole = NSRange(location: 0, length: text.length)
                    let position = min(caret.location - paragraph.range.location, text.length - 1)
                    let part = try Self.sentenceRange(in: text, paragraph: whole, at: position)
                    if part == whole { return paragraph }
                    let range = NSRange(location: paragraph.range.location + part.location, length: part.length)
                    let original = text.substring(with: part)
                    guard let actual = field.rangeText(range), (actual as String).utf8.elementsEqual(original.utf8)
                    else { throw ActionReadFailure.unavailable }
                    return PolishSource(selection: caret, range: range, original: original, accessibilityField: field.element,
                                        paragraphMarkers: paragraph.paragraphMarkers, enclosingParagraph: paragraph.range,
                                        caretMarkers: markers, usesAXRangeText: true, scope: scope)
                }
                var source = try actionSource(scope, selection: caret, length: field.length, field: field)
                source.caretMarkers = markers
                source.scope = scope
                if caret.length > 0, let selected = field.attribute(kAXSelectedTextAttribute) as? String {
                    guard selected.utf8.elementsEqual(source.original.utf8) else { throw ActionReadFailure.unavailable }
                    source.usesAXRangeText = (field.rangeText(caret) as String?)?.utf8.elementsEqual(selected.utf8) == true
                }
                guard isCurrent(source) else { throw ActionReadFailure.unavailable }
                return source
            }
            catch ActionReadFailure.unavailable { /* Some fields expose the caret but no accessible text. */ }
        }
        return try actionSource(scope, selection: selection, length: scope == .precedingSentence ? nil : length, field: nil)
    }

    private func nativeParagraphLimit(after caret: Int) throws -> Int {
        // Some IMK clients expose exact substrings but report length 0 and reject reads past EOF.
        var low = 0, high = min(65_536, NSNotFound - 1 - caret)
        var count = min(256, high)
        while low < high {
            if let value = read(NSRange(location: caret, length: count)), value.range.location == caret {
                let newline = value.text.rangeOfCharacter(from: .newlines)
                if newline.location != NSNotFound { return caret + NSMaxRange(newline) }
                low = max(low, min(count, value.range.length))
            }
            if low == count { count = min(high, count * 2) }
            else {
                high = count - 1
                count = low + (high - low + 1) / 2
            }
        }
        let end = caret + low
        // A cap on individual reads (or a split surrogate) must not look like the end of the document.
        if hasText(at: end) { throw ActionReadFailure.unavailable }
        return end
    }

    private func actionSource(_ scope: ActionTextScope, selection selected: NSRange, length fieldLength: Int?,
                              field: AccessibleTextField?) throws -> PolishSource {
        let unavailable = ActionReadFailure.unavailable
        guard allowsAssistance else { throw unavailable }
        let read = field.map { $0.read } ?? self.read
        guard selected.location >= 0, selected.location < NSNotFound, selected.length >= 0,
              selected.length <= NSNotFound - selected.location else { throw unavailable }
        if selected.length > 0 {
            guard let value = read(selected), value.range == selected else { throw unavailable }
            return PolishSource(selection: selected, range: selected, original: value.text as String, accessibilityField: field?.element)
        }
        // The text to the right of the caret is outside a backward conversion, even in a host without length().
        let length: Int
        if scope == .precedingSentence { length = selected.location }
        else if let fieldLength, fieldLength > 0, selected.location <= fieldLength { length = fieldLength }
        else if field == nil, case .system = self { length = try nativeParagraphLimit(after: selected.location) }
        else if fieldLength == 0 && selected.location == 0 { length = 0 }
        else { throw unavailable }
        var radius = 2048
        while true {
            let start = max(0, selected.location - radius)
            let end = selected.location + min(radius, length - selected.location)
            guard let content = read(NSRange(location: start, length: end - start)),
                  content.range.location <= selected.location, NSMaxRange(content.range) >= selected.location else { throw unavailable }
            let local = selected.location - content.range.location
            var first = 0, contentsEnd = 0
            content.text.getParagraphStart(&first, end: nil, contentsEnd: &contentsEnd,
                                           for: NSRange(location: local, length: 0))
            if scope == .precedingSentence { contentsEnd = min(contentsEnd, local) }
            let hasStart = first > 0 || content.range.location == 0
            let hasEnd = scope == .precedingSentence || contentsEnd < content.text.length || NSMaxRange(content.range) == length
            if hasStart && hasEnd {
                guard first < contentsEnd else { throw ShortcutSettingsError("当前段落为空。") }
                var part = NSRange(location: first, length: contentsEnd - first)
                if scope != .paragraph {
                    let position = min(local, contentsEnd - 1)
                    part = try Self.sentenceRange(in: content.text, paragraph: part, at: position)
                }
                return PolishSource(selection: selected,
                                    range: NSRange(location: part.location + content.range.location, length: part.length),
                                    original: content.text.substring(with: part), accessibilityField: field?.element)
            }
            // A host may return a shorter region than requested. Only use a proven paragraph boundary.
            if !hasStart && (start == 0 || content.range.location > start + 1) { throw unavailable }
            if !hasEnd && (end == length || NSMaxRange(content.range) < end - 1) { throw unavailable }
            radius = radius > length / 2 ? length : radius * 2
        }
    }
}
