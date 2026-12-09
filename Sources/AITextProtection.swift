import Foundation
import os

/// A fresh, collision-free namespace per request. Only masked text crosses the network.
final class AITextProtection: Sendable {
    private let prefix: String
    private let knownValues: [String]
    private let credentialsInRequest: [String]
    private let credentialWindows: Set<UInt64>
    private let originals = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private static let marker = try! NSRegularExpression(pattern: #"⟦P[^⟧\r\n]*⟧|⟦P"#)
    private static let keyBlock = try! NSRegularExpression(pattern: #"-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----[\s\S]*?-----END \1-----"#)
    private static let keyBoundary = try! NSRegularExpression(pattern: #"-----\s*(?:BEGIN|END) [A-Z0-9 ]*PRIVATE KEY(?:-----|$)"#)
    private static let identifier = try! NSRegularExpression(pattern: #"\b[a-z]+[A-Z][a-zA-Z0-9]*\b"#)
    private static let credentialToken = try! NSRegularExpression(pattern: #"[A-Za-z0-9_+/.~=%-]+"#)
    private static let fenceLine = try! NSRegularExpression(pattern: #"(?m)^[ \t]{0,3}(`{3,}|~{3,})([^\r\n]*)$"#)
    private static let credentials = [
        #"(?i)(?<![A-Za-z0-9_])(?:authorization\s*:\s*)?bearer[ \t]+([a-z0-9+/_.~=-]+)"#,
        #"(?i)(?<![A-Za-z0-9_])(?:["']?(?:api[_-]?key|access[_-]?token|refresh[_-]?token|token|private[_-]?key|secret(?:[_-]?key)?|password|passwd|client[_-]?secret)["']?[ \t]*[:=][ \t]*)(?:"([^"\r\n]+)"|'([^'\r\n]+)'|([^\s,;，。；）)\]}]+))"#,
        #"(?<![A-Za-z0-9_])((?:sk-(?:proj-)?[a-zA-Z0-9_-]{12,}|gh[pousr]_[a-zA-Z0-9]{20,}|github_pat_[a-zA-Z0-9_]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[a-zA-Z0-9-]{10,}|eyJ[a-zA-Z0-9_-]+\.eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+))"#
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let fencedCode = try! NSRegularExpression(pattern: #"(?ms)^[ \t]{0,3}(`{3,}|~{3,})[^\r\n]*\R.*?(?:^[ \t]{0,3}\1[ \t]*(?=\r?$)|\z)"#)
    private static let inlineCode = try! NSRegularExpression(pattern: #"(`+)[^`\r\n]+?\1"#)
    private static let url = try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9_])(?:https?|ftps?|sftp|ssh|postgres(?:ql)?|mysql|redis(?:s)?|mongodb(?:\+srv)?)://[^\s<>`"'，。！？；：、（）【】《》「」]+"#)
    private static let email = try! NSRegularExpression(pattern: #"(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#)
    private static let quotedPath = try! NSRegularExpression(pattern: #"(?:"(?:[A-Za-z]:[\\/]|\\\\|~?/|\.\.?/)[^"\r\n]*"|'(?:[A-Za-z]:[\\/]|\\\\|~?/|\.\.?/)[^'\r\n]*')"#)
    // A bare leading "/" is also Chinese "or" (是/否, 前端/后端, qianduan/houduan): it only starts a path
    // when followed by ASCII, and right after a word it needs a second segment (打开/Users/test).
    private static let absolutePath: NSRegularExpression = {
        let segment = #"[^\s/\\:*?"<>|\x{0060}，。；、！？（）]"#
        let rest = #"(?:\#(segment)+[/\\])*\#(segment)*"#
        let explicit = #"(?:[a-zA-Z]:[\\/]|\\\\|~/|\.\.?/)"#
        let root = #"/(?=[A-Za-z0-9._~-])"#
        let standalone = #"(?<![^\s"'(\[{<=,:（【「《“‘，：；])"#
        return try! NSRegularExpression(pattern: #"(?<![a-zA-Z0-9])(?:\#(explicit)\#(rest)|\#(standalone)\#(root)\#(rest)|\#(root)\#(segment)+[/\\]\#(rest))"#)
    }()
    // Plain lowercase word pairs (qianduan/houduan, a/b) are prose; require a technical trait.
    private static let relativePath = try! NSRegularExpression(pattern: #"(?<![\w./-])(?=[a-zA-Z0-9_./-]*?(?:[0-9._A-Z-]|/[a-zA-Z0-9_.-]+/))[a-zA-Z0-9_.-]+/(?:[a-zA-Z0-9_.-]+/)*[a-zA-Z0-9_.-]+"#)
    // Pinyin typed after a command is a run of plain lowercase words, so plain words only extend the
    // command when a technical argument (flag, path, digits, quotes…) follows within three words.
    // A single value right after a flag (`-n staging`) is kept too.
    private static let command: NSRegularExpression = {
        let name = #"(?<![a-zA-Z0-9_])(?:kubectl|git|docker(?:-compose)?|yarn|npm|pnpm|brew|swift|python3?|curl|ssh|sudo|ls|cat|grep|rg|cd|chmod|mkdir|terraform|helm)"#
        let symbol = #"[A-Za-z0-9_./~:@=+*-]"#
        let technical = #"(?:\#(symbol)*[0-9_./~:@=+*-]\#(symbol)*|'[^'\r\n]*'|"[^"\r\n]*")"#
        let word = #"[A-Za-z]+(?!\#(symbol))"#
        let afterFlag = #"(?<=[ \t]-{1,2}[A-Za-z][A-Za-z0-9-]{0,30})"#
        // Without a technical argument only a well-known subcommand counts (git push, npm install);
        // `cd jinqu`, `sudo anzhuang` and `curl qingqiu` stay convertible pinyin.
        let subcommand = #"(?:clone|push|pull|commit|checkout|switch|status|log|diff|add|rebase|merge|fetch|branch|stash|reset|restore|tag|remote|show|init|run|build|test|install|uninstall|upgrade|update|exec|ps|images|logs|get|describe|apply|delete|create|edit|rollout|plan|destroy|publish|start|stop|restart|list|info|search|compose|up|down)(?!\#(symbol))"#
        return try! NSRegularExpression(pattern: "\(name)(?:(?:[ \\t]+\(word)){0,2}[ \\t]+\(technical))+(?:\(afterFlag)[ \\t]+\(word))?|\(name)[ \\t]+(?:\(technical)|\(subcommand))")
    }()
    private static let identifierWithUnderscore = try! NSRegularExpression(pattern: #"\b[a-zA-Z][a-zA-Z0-9]*(?:_[a-zA-Z0-9]+)+\b"#)
    private static let patterns = [fencedCode, inlineCode, url, email, quotedPath, absolutePath, relativePath, command, identifierWithUnderscore]

    init(fields: [String], adjacent: [String] = []) throws {
        if adjacent.count > 1 {
            let combined = adjacent.joined()
            let all = NSRange(location: 0, length: combined.utf16.count)
            var offset = 0
            let boundaries = adjacent.dropLast().map { part in offset += part.utf16.count; return offset }
            // A selection may start halfway through a URL, a quoted value or a private key.
            // Avoid sending disconnected fragments of a token whose extent crosses fields. Commands are
            // exempt: they hold no secrets, each field still masks its own part, and pinyin typed right
            // after `git clone ` would otherwise be refused.
            for rule in [Self.keyBlock, Self.keyBoundary] + Self.credentials + Self.patterns where rule !== Self.command {
                if rule.matches(in: combined, range: all).contains(where: { match in
                    boundaries.contains { $0 > match.range.location && $0 < NSMaxRange(match.range) }
                }) { throw AIError("受保护内容跨越选区边界，请选中完整片段后重试。") }
            }
        }
        var salt: String
        repeat { salt = "⟦P" + UUID().uuidString + ":" } while fields.contains(where: { $0.contains(salt) })
        prefix = salt
        var values = Set<String>()
        var sensitive = Set<String>()
        for field in fields {
            let text = field as NSString
            let all = NSRange(location: 0, length: text.length)
            var fence: String?
            for line in Self.fenceLine.matches(in: field, range: all) {
                let delimiter = text.substring(with: line.range(at: 1))
                if let open = fence {
                    if delimiter.hasPrefix(open), text.substring(with: line.range(at: 2)).trimmingCharacters(in: .whitespaces).isEmpty {
                        fence = nil
                    }
                } else { fence = delimiter }
            }
            guard fence == nil else { throw AIError("代码围栏边界不完整，已在本机取消请求。") }
            let blocks = Self.keyBlock.matches(in: field, range: all)
            for marker in Self.keyBoundary.matches(in: field, range: all)
            where !blocks.contains(where: { NSIntersectionRange($0.range, marker.range) == marker.range }) {
                throw AIError("私钥边界不完整，已在本机取消请求。")
            }
            // The same code or PEM body may occur without its delimiters in the model's excluded history.
            for match in blocks {
                let lines = text.substring(with: match.range).split(whereSeparator: \.isNewline)
                sensitive.formUnion(lines.dropFirst().dropLast().map(String.init))
            }
            for match in Self.url.matches(in: field, range: all) {
                let url = text.substring(with: match.range)
                guard let query = url.split(separator: "?", maxSplits: 1).dropFirst().first else { continue }
                for parameter in query.prefix(while: { $0 != "#" }).split(separator: "&") {
                    if let value = parameter.split(separator: "=", maxSplits: 1).dropFirst().first, !value.isEmpty {
                        sensitive.insert(String(value))
                        if let decoded = value.removingPercentEncoding { sensitive.insert(decoded) }
                    }
                }
            }
            for match in Self.fencedCode.matches(in: field, range: all) {
                let lines = text.substring(with: match.range).components(separatedBy: .newlines)
                let body = lines.dropFirst().prefix { !$0.hasPrefix("-----END ") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("~~~") }
                for line in body where !line.trimmingCharacters(in: .whitespaces).isEmpty { values.insert(line) }
            }
            for match in Self.inlineCode.matches(in: field, range: all) {
                let delimiters = match.range(at: 1).length
                if match.range.length > 2 * delimiters {
                    let inner = NSRange(location: match.range.location + delimiters, length: match.range.length - 2 * delimiters)
                    values.insert(text.substring(with: inner))
                }
            }
            for rule in Self.credentials {
                for match in rule.matches(in: field, range: all) {
                    for i in 1..<match.numberOfRanges where match.range(at: i).length > 0 {
                        sensitive.insert(text.substring(with: match.range(at: i)))
                    }
                }
            }
        }
        values.formUnion(sensitive)
        guard values.count <= 256 else { throw AIError("需要保护的凭据过多，请缩小选区。") }
        knownValues = Array(values)
        credentialsInRequest = Array(sensitive)
        var windows = Set<UInt64>()
        for value in sensitive {
            _ = Self.scanWindows(value) { windows.insert($0); return false }
        }
        credentialWindows = windows
    }

    // Eight consecutive bytes fit exactly in a UInt64. A match also covers clipped versions of a
    // known credential in context/history, including when surrounded by a different token prefix.
    private static func scanWindows(_ text: String, matches: (UInt64) -> Bool) -> Bool {
        var window: UInt64 = 0
        for (index, byte) in text.utf8.enumerated() {
            window = (window << 8) | UInt64(byte)
            if index >= 7, matches(window) { return true }
        }
        return false
    }

    func mask(_ text: String) -> String { mask(text, codeIdentifiers: true) }

    func mask(_ text: String, codeIdentifiers: Bool) -> String {
        let source = text as NSString
        let all = NSRange(location: 0, length: source.length)
        var ranges: [NSRange] = []
        for rule in [Self.marker, Self.keyBlock] + Self.credentials + Self.patterns + (codeIdentifiers ? [Self.identifier] : []) {
            for match in rule.matches(in: text, range: all) {
                var r = match.range
                if rule === Self.url || rule === Self.absolutePath || rule === Self.relativePath {
                    // Keep sentence punctuation outside a URL/path, including unmatched closing parentheses.
                    let token = source.substring(with: r)
                    var end = token.endIndex
                    var extraParens = token.filter { $0 == ")" }.count - token.filter { $0 == "(" }.count
                    while end > token.startIndex {
                        let previous = token.index(before: end), c = token[previous]
                        if ".,;!?".contains(c) { end = previous }
                        else if c == ")" && extraParens > 0 { end = previous; extraParens -= 1 }
                        else { break }
                    }
                    r.length = token[..<end].utf16.count
                }
                if r.length > 0 { ranges.append(r) }
            }
        }
        if !credentialsInRequest.isEmpty {
            for token in Self.credentialToken.matches(in: text, range: all) {
                let part = source.substring(with: token.range)
                let overlaps = part.utf8.count < 8
                    ? credentialsInRequest.contains { $0.range(of: part, options: .literal) != nil }
                    : Self.scanWindows(part, matches: credentialWindows.contains)
                if overlaps { ranges.append(token.range) }
            }
        }
        for value in knownValues where !value.isEmpty {
            var start = 0
            while start < source.length {
                let r = source.range(of: value, options: .literal, range: NSRange(location: start, length: source.length - start))
                if r.location == NSNotFound { break }
                ranges.append(r)
                start = NSMaxRange(r)
            }
        }
        if ranges.isEmpty { return text }
        var merged = [NSRange]()
        for r in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, r.location < NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, r)
            } else { merged.append(r) }
        }
        var result = "", end = 0
        for range in merged {
            let value = source.substring(with: range)
            let token = originals.withLock { map in
                let token = prefix + String(map.count) + "⟧"
                map[token] = value
                return token
            }
            result += source.substring(with: NSRange(location: end, length: range.location - end)) + token
            end = NSMaxRange(range)
        }
        return result + source.substring(from: end)
    }

    func original(for token: String) -> String? { originals.withLock { $0[token] } }
    func hasMarker(_ text: String) -> Bool {
        text.contains("⟦P")
    }
    func markerCount(in text: String) -> Int {
        Self.marker.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }
    static let instructions = "每个 ⟦P…⟧ 是只读占位符，须作为单独的 segment，source 和 text 完全等于该标记。不得在其他片段中添加、改写或移动标记。"
}
