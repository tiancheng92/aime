import Foundation

/// One editable ZLE buffer. Offsets exposed to the action menu are UTF-16,
/// whereas ZLE counts Unicode scalars. Neither includes the shell prompt.
struct TerminalEditLine: Equatable, Sendable {
    let left: String
    let right: String

    // Leave room for request IDs and framing in the 2 KiB socket protocol.
    private static let limit = 1960
    private static let operators = CharacterSet(charactersIn: ";&|<>`$(){}\\")
    private static let sensitive = try! NSRegularExpression(pattern: [
        #"(?i:token|passwd|password|passphrase|secret|credential|bearer|authorization|cookie|api[-_ ]?key|private[-_ ]?key|access[-_ ]?key|session[-_ ]?id|密钥|密码|口令|令牌|凭据|私钥|验证码)"#,
        #"(?i:^ *(?:sudo|su|ssh|sshpass|mysql\w*|mariadb|redis-cli|valkey-cli|mongosh?|sqlcmd|curl|wget|export|env|login|auth)(?:$| )|(?:^|[ /])\.(?:env|ssh)(?:$|[ ./])| (?:login|auth|configure|config) )"#,
        #"(?:^| )-(?:[pPuUhH]|-(?i:user|username|header|auth|pass|env|env-file|from-literal|set|key|config|cert)(?:[ "']|$))"#,
        #"(?:sk-|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|ASIA|AIza|eyJ)[A-Za-z0-9_-]{8,}"#,
        #"[A-Za-z0-9_+/=-]{32,}|[0-9a-fA-F]{16,}|[0-9]{8,}|[@=]|:\S"#
    ].joined(separator: "|"))
    // A conversion can still use a single word or quoted prose, but never
    // send a whole command with arguments as a paragraph.
    private static let command = try! NSRegularExpression(pattern:
        #"^ *(?:echo|printf|cat|cd|ls|du|pwd|rm|mv|cp|mkdir|touch|chmod|chown|find|grep|rg|git|brew|docker|kubectl|helm|terraform|yarn|npm|pnpm|python3?|node|swift|cargo|go (?:build|test|run)|sh|zsh|bash|fish|eval|exec|source)(?: |$)|(?:^| )-|[/~]"#)
    // Allow sentence punctuation and English contractions, not history
    // references, patterns, or quotes that could close a shell argument.
    private static let expansion = try! NSRegularExpression(pattern:
        #"["*\[\]#^]|(?<![\p{L}\p{M}\p{N}])[!?]|[!?](?! |$)|(?<!\p{L})'|'(?!\p{L})"#)

    init?(left: String, right: String) {
        guard left.utf8.count <= Self.limit, right.utf8.count <= Self.limit - left.utf8.count else { return nil }
        let text = left + right
        // Check the entire line before choosing a span. A credential name
        // and its value can be on opposite sides of the caret.
        guard text.unicodeScalars.allSatisfy({ scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            case .format: return scalar.value == 0x200D // emoji ZWJ
            default: return !Self.operators.contains(scalar)
            }
        }), Self.sensitive.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) == nil else { return nil }
        self.left = left
        self.right = right
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.left.utf8.elementsEqual(rhs.left.utf8) && lhs.right.utf8.elementsEqual(rhs.right.utf8)
    }

    private static func isProse(_ value: String) -> Bool {
        guard value.utf8.count <= limit, value.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil else { return false }
        let range = NSRange(location: 0, length: value.utf16.count)
        return command.firstMatch(in: value, range: range) == nil && expansion.firstMatch(in: value, range: range) == nil
    }

    private static func quotes(in text: String) -> [String.Index] {
        // Apostrophes inside ordinary words are not argument boundaries.
        text.indices.filter { index in
            if text[index] == "\"" { return true }
            guard text[index] == "'" else { return false }
            let next = text.index(after: index)
            return index == text.startIndex || next == text.endIndex ||
                !text[text.index(before: index)].isLetter || !text[next].isLetter
        }
    }

    @MainActor
    func source(_ scope: ActionTextScope) throws -> PolishSource {
        let unavailable = ShortcutSettingsError("终端光标处没有可安全处理的文字。")
        let text = left + right
        let caret = left.utf16.count
        let ns = text as NSString
        let range: NSRange
        if scope == .precedingSentence {
            // A word before the caret may be an argument. Leave the command,
            // quotes, other arguments and the rest of a word to ZLE.
            var prefix = left[...]
            while prefix.last == " " { prefix = prefix.dropLast() }
            if let quote = prefix.last, quote == "'" || quote == "\"" {
                guard prefix.dropLast().contains(quote) else { throw unavailable }
                prefix = prefix.dropLast()
            }
            let latin = prefix.last?.isASCII == true
            let boundary = prefix.lastIndex { !$0.isLetter || (latin && !$0.isASCII) }
            let start = boundary.map { prefix.index(after: $0) } ?? prefix.startIndex
            guard start < prefix.endIndex,
                  boundary.map({ !"-_./".contains(prefix[$0]) && !prefix[$0].isNumber }) ?? true else { throw unavailable }
            range = NSRange(start..<prefix.endIndex, in: left)
        } else {
            var paragraph = NSRange(location: 0, length: ns.length)
            let quotes = Self.quotes(in: text)
            if !quotes.isEmpty {
                guard quotes.count == 2, text[quotes[0]] == text[quotes[1]] else { throw unavailable }
                paragraph = NSRange(text.index(after: quotes[0])..<quotes[1], in: text)
                guard caret >= paragraph.location, caret <= NSMaxRange(paragraph) + 1 else { throw unavailable }
            }
            let visible = CharacterSet.whitespaces.inverted
            let first = ns.rangeOfCharacter(from: visible, range: paragraph)
            let last = ns.rangeOfCharacter(from: visible, options: .backwards, range: paragraph)
            guard first.location != NSNotFound, last.location != NSNotFound else { throw unavailable }
            paragraph = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
            guard Self.isProse(ns.substring(with: paragraph)) else { throw unavailable }
            range = scope == .paragraph ? paragraph : try CompositionTarget.sentenceRange(
                in: ns, paragraph: paragraph, at: max(paragraph.location, min(caret, NSMaxRange(paragraph) - 1)))
        }
        let original = ns.substring(with: range)
        // A later restore must be as safe as the first replacement.
        guard Self.isProse(original), let bounds = Range(range, in: text),
              !original.contains("'") || !Self.inSingleQuotes(text, at: bounds.lowerBound) else { throw unavailable }
        return PolishSource(selection: NSRange(location: caret, length: 0), range: range, original: original, scope: scope)
    }

    private static func inSingleQuotes(_ text: String, at start: String.Index) -> Bool {
        let quotes = quotes(in: text).prefix { $0 < start }
        return !quotes.count.isMultiple(of: 2) && quotes.last.map { text[$0] == "'" } == true
    }

    func replacing(_ input: PolishSource, with value: String) throws -> (line: TerminalEditLine, start: Int, count: Int) {
        let text = left + right
        guard input.selection == NSRange(location: left.utf16.count, length: 0),
              input.range.location >= 0, input.range.location <= text.utf16.count,
              input.range.length > 0, input.range.length <= text.utf16.count - input.range.location,
              let span = Range(input.range, in: text),
              text[span].utf8.elementsEqual(input.original.utf8) else {
            throw ShortcutSettingsError("终端光标或原文已改变，请重试。")
        }
        let prefix = text[..<span.lowerBound]
        let suffix = text[span.upperBound...]
        guard Self.isProse(value),
              !value.contains("'") || !Self.inSingleQuotes(text, at: span.lowerBound),
              let line = Self(left: String(prefix) + value, right: String(suffix)),
              Range(NSRange(location: prefix.utf16.count, length: value.utf16.count), in: line.left + line.right) != nil else {
            throw ShortcutSettingsError("终端替换内容过长或可能包含敏感信息、换行或 Shell 操作符，已取消替换。")
        }
        return (line, prefix.unicodeScalars.count, text[span].unicodeScalars.count)
    }
}
