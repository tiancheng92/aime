import Foundation
import os
import Synchronization

/// A fresh, collision-free namespace per request. Only masked text crosses the network.
final class AITextProtection: Sendable {
    private let prefix: String
    private let knownValues: [String]
    private let credentialsInRequest: [String]
    private let credentialWindows: Set<UInt64>
    private let originals = Mutex<[String: String]>([:])
    private static let marker = try! NSRegularExpression(pattern: #"⟦P[^⟧\r\n]*⟧|⟦P"#)
    private static let keyBlock = try! NSRegularExpression(pattern: #"-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----[\s\S]*?-----END \1-----"#)
    private static let keyBoundary = try! NSRegularExpression(pattern: #"-----\s*(?:BEGIN|END) [A-Z0-9 ]*PRIVATE KEY(?:-----|$)"#)
    // Product names such as iPhone, iCloud, eBay, macOS and iOS read like camelCase but are prose. Only the
    // whole word is exempt: iCloudSyncManager or eTagCacheKey are still identifiers.
    private static let identifier = try! NSRegularExpression(pattern: #"\b(?![ie][A-Z][a-z]+\b|[a-z]+OS\b)[a-z]+[A-Z][a-zA-Z0-9]*\b"#)
    private static let credentialToken = try! NSRegularExpression(pattern: #"[A-Za-z0-9_+/.~=%-]+"#)
    private static let fenceLine = try! NSRegularExpression(pattern: #"(?m)^[ \t]{0,3}(`{3,}|~{3,})([^\r\n]*)$"#)
    private static let credentials: [NSRegularExpression] = {
        let name = #"(?:[a-z0-9_]*_)?(?:api[_-]?key|access[_-]?token|refresh[_-]?token|token|private[_-]?key|secret(?:[_-]?(?:access[_-]?)?key)?|password|passwd|client[_-]?secret)"#
        // Escaped quotes belong to the value. A clipped context may end before the closing quote.
        let doubleQuoted = #""((?:[^"\\\r\n]|\\[^\r\n]?)+)"?"#
        let singleQuoted = #"'((?:[^'\\\r\n]|\\[^\r\n]?)+)'?"#
        let bare = #"([^\s\p{Han},;)\]}"'，。；：、）】」』“”‘’]+)"#
        return [
            #"(?i)(?<![A-Za-z0-9_])(?:authorization\s*:\s*)?bearer[ \t]+([a-z0-9+/_.~=-]+)"#,
            #"(?i)(?<![a-z0-9_])["']?\#(name)["']?[ \t]*[:=][ \t]*(?:\#(doubleQuoted)|\#(singleQuoted)|\#(bare))"#,
            #"(?<![A-Za-z0-9_])((?:sk-(?:proj-)?[a-zA-Z0-9_-]{12,}|gh[pousr]_[a-zA-Z0-9]{20,}|github_pat_[a-zA-Z0-9_]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[a-zA-Z0-9-]{10,}|eyJ[a-zA-Z0-9_-]+\.eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+))"#
        ].map { try! NSRegularExpression(pattern: $0) }
    }()
    private static let fencedCode = try! NSRegularExpression(pattern: #"(?ms)^[ \t]{0,3}(`{3,}|~{3,})[^\r\n]*\R.*?(?:^[ \t]{0,3}\1[ \t]*(?=\r?$)|\z)"#)
    private static let inlineCode = try! NSRegularExpression(pattern: #"(`+)[^`\r\n]+?\1"#)
    private static let url = try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9_])(?:https?|ftps?|sftp|ssh|postgres(?:ql)?|mysql|redis(?:s)?|mongodb(?:\+srv)?)://[^\s<>`"'，。！？；：、（）【】《》「」]+"#)
    // All starts in the same local-part run lead to the same '@'. Retry only at
    // its beginning or immediately after the previous nonoverlapping match.
    private static let email = try! NSRegularExpression(pattern: #"(?i)(?:\G|(?<![A-Z0-9._%+-]))[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#)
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
    // Slash pairs are usually prose (qianduan/houduan, A/B, CI/CD, I/O, 1/2, 24/7): a relative path needs two
    // slashes, an underscore, or a file extension on its last segment.
    private static let relativePath = try! NSRegularExpression(pattern: #"(?<![\w./-])(?=[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+/|[a-zA-Z0-9_./-]*_|(?:[a-zA-Z0-9_.-]+/)+[a-zA-Z0-9_-]*\.[a-zA-Z][a-zA-Z0-9]{0,9}(?![a-zA-Z0-9_.-]))[a-zA-Z0-9_.-]+/(?:[a-zA-Z0-9_.-]+/)*[a-zA-Z0-9_.-]+"#)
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

    /// Nothing is refused: anything that may be code or a credential is masked instead. `typed` is the
    /// spelling being typed, whose plain letters right after a URL, path or identifier are pinyin, not part of it.
    init(fields: [String], adjacent: [String] = [], typed: String? = nil) throws {
        var salt: String
        repeat { salt = "⟦P" + String(UUID().uuidString.prefix(8)) + ":" } while fields.contains(where: { $0.contains(salt) })
        prefix = salt
        var values = Set<String>()
        var sensitive = Set<String>()
        // Shares of a token cut by a field boundary: few, and each field only masks them through this list.
        var boundary = Set<String>()
        func protect(_ part: String, secret: Bool, across: Bool = false) {
            // A fragment this short reveals nothing, while masking it everywhere would hide ordinary words.
            guard part.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 else { return }
            if secret { sensitive.insert(part) } else if across { boundary.insert(part) } else { values.insert(part) }
        }
        let secretRules = [Self.keyBlock, Self.keyBoundary] + Self.credentials
        if adjacent.count > 1 {
            let combined = adjacent.joined()
            let whole = combined as NSString
            let all = NSRange(location: 0, length: whole.length)
            var offset = 0
            let parts = adjacent.map { part in
                defer { offset += part.utf16.count }
                return (range: NSRange(location: offset, length: part.utf16.count), text: part)
            }
            let cuts = parts.dropFirst().map(\.range.location)
            func protectAcross(_ region: NSRange, secret: Bool, sparing: (String, String, NSRange) -> Bool = { _, _, _ in false }) {
                for part in parts {
                    let overlap = NSIntersectionRange(region, part.range)
                    guard overlap.length > 0 else { continue }
                    let value = whole.substring(with: overlap)
                    if !sparing(part.text, value, overlap) { protect(value, secret: secret, across: true) }
                }
            }
            // A selection or context window may start halfway through a URL, a quoted value or a private key:
            // each field's share of such a token is masked. Commands hold no secrets and are left to each field.
            for rule in secretRules + Self.patterns where rule !== Self.command {
                let secret = secretRules.contains { $0 === rule }
                for match in rule.matches(in: combined, range: all)
                where cuts.contains(where: { $0 > match.range.location && $0 < NSMaxRange(match.range) }) {
                    // Typed pinyin is spared only as the token's trailing share (nothing of the token follows it)
                    // and not right after a query or credential separator, where it would be a value.
                    protectAcross(match.range, secret: secret) { field, value, overlap in
                        guard !secret, field == typed, NSMaxRange(overlap) == NSMaxRange(match.range),
                              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "'") }) else { return false }
                        guard overlap.location > 0 else { return true }
                        let previous = whole.character(at: overlap.location - 1)
                        return !"=?&#:".utf16.contains(previous)
                    }
                }
            }
            // Key material cut by a boundary: everything after an unmatched BEGIN, or before an unmatched END.
            let blocks = Self.keyBlock.matches(in: combined, range: all)
            for marker in Self.keyBoundary.matches(in: combined, range: all)
            where !blocks.contains(where: { NSIntersectionRange($0.range, marker.range) == marker.range }) {
                let begins = whole.substring(with: marker.range).contains("BEGIN")
                protectAcross(begins ? NSRange(location: marker.range.location, length: whole.length - marker.range.location)
                               : NSRange(location: 0, length: NSMaxRange(marker.range)), secret: true)
            }
        }
        for field in fields {
            let text = field as NSString
            let all = NSRange(location: 0, length: text.length)
            var fence: (delimiter: String, line: NSRange, labeled: Bool)?
            for line in Self.fenceLine.matches(in: field, range: all) {
                let delimiter = text.substring(with: line.range(at: 1))
                let label = text.substring(with: line.range(at: 2)).trimmingCharacters(in: .whitespaces)
                if let open = fence {
                    if delimiter.hasPrefix(open.delimiter), label.isEmpty { fence = nil }
                } else { fence = (delimiter, line.range, !label.isEmpty) }
            }
            if let fence {
                // An unmatched fence. A language label marks an opening, so the code runs to the end; a bare fence
                // may instead close a block whose start was cut off, so the whole field is treated as code.
                let start = fence.labeled ? fence.line.location : 0
                protect(text.substring(from: start), secret: false)
            }
            let blocks = Self.keyBlock.matches(in: field, range: all)
            for marker in Self.keyBoundary.matches(in: field, range: all)
            where !blocks.contains(where: { NSIntersectionRange($0.range, marker.range) == marker.range }) {
                let begins = text.substring(with: marker.range).contains("BEGIN")
                protect(begins ? text.substring(from: marker.range.location) : text.substring(to: NSMaxRange(marker.range)),
                        secret: true)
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
        // Credentials are always kept. Code lines only matter where they reappear in another field, so a long
        // block keeps its longest lines instead of refusing the request.
        let pieces = boundary.subtracting(sensitive)
        let code = values.subtracting(sensitive).subtracting(pieces).sorted { $0.utf16.count > $1.utf16.count }
        knownValues = Array(sensitive) + Array(pieces) + code.prefix(max(0, 256 - sensitive.count - pieces.count))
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
                    ? part.utf8.count >= 4 && credentialsInRequest.contains { $0.range(of: part, options: .literal) != nil }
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

    /// Puts every placeholder back, or returns nil when the text holds an unknown or broken one.
    func restoringMarkers(in text: String) -> String? {
        let source = text as NSString
        var result = "", end = 0
        for match in Self.marker.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let value = original(for: source.substring(with: match.range)) else { return nil }
            result += source.substring(with: NSRange(location: end, length: match.range.location - end)) + value
            end = NSMaxRange(match.range)
        }
        return result + source.substring(from: end)
    }

    /// The last `count` characters of masked text, never starting inside a placeholder.
    static func suffix(_ text: String, _ count: Int) -> String {
        var part = Substring(text.suffix(count))
        if let close = part.firstIndex(of: "⟧"), !part[..<close].contains("⟦") { part = part[part.index(after: close)...] }
        return String(part)
    }

    /// The first `count` characters of masked text, never ending inside a placeholder.
    static func prefix(_ text: String, _ count: Int) -> String {
        var part = Substring(text.prefix(count))
        if let open = part.lastIndex(of: "⟦"), !part[open...].contains("⟧") { part = part[..<open] }
        return String(part)
    }
    func hasMarker(_ text: String) -> Bool {
        text.contains("⟦P")
    }
    /// Every placeholder in `text`, in order.
    func markers(in text: String) -> [String] {
        let source = text as NSString
        return Self.marker.matches(in: text, range: NSRange(location: 0, length: source.length)).map { source.substring(with: $0.range) }
    }
    func markerCount(in text: String) -> Int {
        Self.marker.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }
    static let instructions = "每个 ⟦P…⟧ 是只读占位符，须作为单独的 segment，source 和 text 完全等于该标记。不得在其他片段中添加、改写或移动标记。"
}
