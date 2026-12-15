import Foundation
import os
import Synchronization

struct ExpandedCandidate: Equatable {
    let text: String
    let annotation: String?
}

enum InputExpansions {
    private static let readingCache = Mutex<[String: String]>([:])
    static func trimReadings() { readingCache.withLock { $0.removeAll() } }

    // An explicit Shift-Space starts a command. Subsequent spaces are
    // literal until Return commits it. Never run or inspect the command.
    static let commands: Set<String> = [
        "kubectl", "git", "docker", "helm", "ssh", "curl", "brew", "yarn", "npm", "pnpm",
        "cargo", "swift", "python", "go", "ls", "cat", "cd", "grep", "rg", "sudo", "terraform"
    ]
    static let schemes: Set<String> = ["http", "https", "ssh", "ftp", "ftps", "sftp", "file", "ws", "wss"]

    /// Delimiters accepted by the composing host are unambiguous once typed.
    /// A single decimal point or an arithmetic slash still belongs to V mode.
    static func isTechnicalToken(_ input: String, completePinyin: (Substring) -> Bool) -> Bool {
        let bytes = input.utf8
        if isVModeInput(input) {
            guard input.dropFirst().first?.isNumber == true else { return false }
            let version = input.dropFirst().prefix { $0.isNumber || $0 == "." }
            let parts = version.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count >= 3 && !parts[1].isEmpty
        }
        if bytes.contains(where: { byte in
            switch byte {
            case 32, 36, 43, 46, 47, 58, 64, 95, 126: return true
            default: return false
            }
        }) {
            return true
        }
        guard let upper = bytes.firstIndex(where: { (65...90).contains($0) }) else { return false }
        // API, SQL, URL and explicitly capitalized protocol versions.
        if upper == input.startIndex {
            return bytes.count >= 2 && bytes.allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
        }
        // userID, projectName. Keep the ordinary mixed conversion when the
        // preceding letters already form pinyin, e.g. chakanHTTPzhuangtaima.
        let head = input[..<upper]
        return head.utf8.count >= 2 && !completePinyin(head)
    }

    /// Returns a tone-marked Mandarin pinyin reading for a single CJK character (e.g. "森" -> "sēn").
    static func pinyinReading(for text: String) -> String? {
        guard text.count == 1,
              text.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) else { return nil }
        if let cached = readingCache.withLock({ $0[text] }) {
            return cached.isEmpty ? nil : cached
        }
        let latin = text.applyingTransform(.mandarinToLatin, reverse: false)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let valid = !latin.isEmpty && latin != text && !latin.unicodeScalars.contains(where: { $0.properties.isIdeographic })
        readingCache.withLock {
            if $0.count >= 4096 { $0.removeAll(keepingCapacity: true) }
            $0[text] = valid ? latin : ""
        }
        return valid ? latin : nil
    }

    // MARK: - Date / Time / Weekday Shortcuts

    static func dateTimeCandidates(for input: String, now: Date = Date(), calendar: Calendar = .current) -> (pinFirst: Bool, items: [ExpandedCandidate])? {
        guard !input.isEmpty, input.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
        switch input {
        case "rq", "date":
            let comps = calendar.dateComponents([.year, .month, .day], from: now)
            guard let y = comps.year, let m = comps.month, let d = comps.day else { return nil }
            let iso = String(format: "%04d-%02d-%02d", y, m, d)
            let cn = "\(y)年\(m)月\(d)日"
            let slash = String(format: "%04d/%02d/%02d", y, m, d)
            let compact = String(format: "%04d%02d%02d", y, m, d)
            return (pinFirst: input == "date", items: [
                ExpandedCandidate(text: iso, annotation: nil),
                ExpandedCandidate(text: cn, annotation: nil),
                ExpandedCandidate(text: slash, annotation: nil),
                ExpandedCandidate(text: compact, annotation: nil)
            ])

        case "sj", "time":
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
            guard let y = comps.year, let m = comps.month, let d = comps.day,
                  let h = comps.hour, let min = comps.minute, let s = comps.second else { return nil }
            let hm = String(format: "%02d:%02d", h, min)
            let hms = String(format: "%02d:%02d:%02d", h, min, s)
            let full = String(format: "%04d-%02d-%02d %02d:%02d", y, m, d, h, min)
            return (pinFirst: input == "time", items: [
                ExpandedCandidate(text: hm, annotation: nil),
                ExpandedCandidate(text: hms, annotation: nil),
                ExpandedCandidate(text: full, annotation: nil)
            ])

        case "xq", "week":
            let weekday = calendar.component(.weekday, from: now) // 1 = Sunday ... 7 = Saturday
            let cnNames = ["日", "一", "二", "三", "四", "五", "六"]
            let enNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
            guard (1...7).contains(weekday) else { return nil }
            let idx = weekday - 1
            return (pinFirst: input == "week", items: [
                ExpandedCandidate(text: "星期" + cnNames[idx], annotation: nil),
                ExpandedCandidate(text: "周" + cnNames[idx], annotation: nil),
                ExpandedCandidate(text: enNames[idx], annotation: nil)
            ])

        default:
            return nil
        }
    }

    // MARK: - V-Mode: Chinese Numerals, RMB Uppercase & Calculator

    static func isVModeInput(_ input: String) -> Bool {
        guard input.hasPrefix("v"), input.count >= 2 else { return false }
        let second = input[input.index(after: input.startIndex)]
        return isVModeStarter(second)
    }

    static func isVModeStarter(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (48...57).contains(ascii) || ch == "(" || ch == "-" || ch == "."
    }

    static func acceptsVModeCharacter(_ text: String, currentSpelling: String) -> Bool {
        guard text.count == 1, let ch = text.first else { return false }
        if currentSpelling == "v" {
            return isVModeStarter(ch)
        }
        guard isVModeInput(currentSpelling) else { return false }
        if let ascii = ch.asciiValue, (48...57).contains(ascii) { return true }
        return "+-*/%^().".contains(ch)
    }

    static func vModeCandidates(for input: String) -> [ExpandedCandidate] {
        guard isVModeInput(input) else { return [] }
        let expr = String(input.dropFirst())
        guard !expr.isEmpty else { return [] }

        var results = [ExpandedCandidate]()
        var seen = Set<String>()
        func add(_ text: String?, annotation: String?) {
            guard let text, !text.isEmpty, seen.insert(text).inserted else { return }
            results.append(ExpandedCandidate(text: text, annotation: annotation))
        }

        if let normalized = parsePlainNumber(expr) {
            add(chineseNumber(integerPart: normalized.integer, fractionPart: normalized.fraction,
                              negative: normalized.negative, uppercase: false), annotation: "小写")
            add(rmbUppercase(integerPart: normalized.integer, fractionPart: normalized.fraction,
                             negative: normalized.negative), annotation: "金额")
            add(chineseNumber(integerPart: normalized.integer, fractionPart: normalized.fraction,
                              negative: normalized.negative, uppercase: true), annotation: "大写")
            if normalized.integer.count >= 4 {
                add(groupedNumber(integerPart: normalized.integer, fractionPart: normalized.fraction,
                                  negative: normalized.negative), annotation: "千分位")
            }
            add(expr, annotation: "数字")
            if expr.contains(".") { add(input, annotation: "版本号") }
            return results
        }

        if let value = evaluateMath(expr), let formatted = formatNumber(value) {
            add(formatted, annotation: "结果")
            add("\(expr)=\(formatted)", annotation: "算式")
            if let parsed = parsePlainNumber(formatted) {
                add(chineseNumber(integerPart: parsed.integer, fractionPart: parsed.fraction,
                                  negative: parsed.negative, uppercase: false), annotation: "小写")
                add(rmbUppercase(integerPart: parsed.integer, fractionPart: parsed.fraction,
                                 negative: parsed.negative), annotation: "金额")
                add(chineseNumber(integerPart: parsed.integer, fractionPart: parsed.fraction,
                                  negative: parsed.negative, uppercase: true), annotation: "大写")
            }
            return results
        }

        return [ExpandedCandidate(text: input, annotation: "算式")]
    }

    // MARK: - Number Parsing & Formatting

    private struct ParsedNumber {
        let negative: Bool
        let integer: String
        let fraction: String
    }

    private static func parsePlainNumber(_ raw: String) -> ParsedNumber? {
        var s = raw[...]
        var negative = false
        if s.first == "-" {
            negative = true
            s = s.dropFirst()
        }
        guard !s.isEmpty else { return nil }
        let parts = s.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let intRaw = parts[0]
        let fracRaw = parts.count == 2 ? parts[1] : ""
        guard !(intRaw.isEmpty && fracRaw.isEmpty) else { return nil }
        guard intRaw.allSatisfy({ $0.isASCII && $0.isNumber }),
              fracRaw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let trimmedInt = intRaw.drop(while: { $0 == "0" })
        let integer = trimmedInt.isEmpty ? "0" : String(trimmedInt)
        guard integer.count <= 16 else { return nil }
        let isZero = integer == "0" && fracRaw.allSatisfy({ $0 == "0" })
        return ParsedNumber(negative: negative && !isZero, integer: integer, fraction: String(fracRaw))
    }

    private static func groupedNumber(integerPart: String, fractionPart: String, negative: Bool) -> String {
        let chars = Array(integerPart)
        var out = ""
        let count = chars.count
        for (i, ch) in chars.enumerated() {
            if i > 0 && (count - i) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        let sign = negative ? "-" : ""
        return fractionPart.isEmpty ? sign + out : "\(sign)\(out).\(fractionPart)"
    }

    static func chineseNumber(integerPart: String, fractionPart: String, negative: Bool, uppercase: Bool) -> String? {
        guard integerPart.count <= 16 else { return nil }
        let digits = uppercase
            ? ["零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"]
            : ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
        let smallUnits = uppercase ? ["", "拾", "佰", "仟"] : ["", "十", "百", "千"]
        let sectionUnits = ["", "万", "亿", "兆"]

        let intText: String
        if integerPart == "0" {
            intText = digits[0]
        } else {
            let nums = integerPart.compactMap { $0.wholeNumberValue }
            guard nums.count == integerPart.count else { return nil }
            let sectionCount = (nums.count + 3) / 4
            var result = ""
            var needZero = false

            for section in 0..<sectionCount {
                let end = nums.count - (sectionCount - 1 - section) * 4
                let start = max(0, end - 4)
                let slice = Array(nums[start..<end])
                let allZero = slice.allSatisfy { $0 == 0 }
                if allZero {
                    needZero = !result.isEmpty
                    continue
                }
                if needZero || (!result.isEmpty && slice.count == 4 && slice[0] == 0) {
                    result += digits[0]
                }
                needZero = false

                var sectionStr = ""
                var zeroPending = false
                for (i, d) in slice.enumerated() {
                    let pos = slice.count - 1 - i
                    if d == 0 {
                        zeroPending = !sectionStr.isEmpty
                    } else {
                        if zeroPending {
                            sectionStr += digits[0]
                            zeroPending = false
                        }
                        // Lowercase Chinese omits leading "一" in "十"~"十九" (e.g. 12 -> 十二, 100012 -> 十万零一十二).
                        let omitOne = !uppercase && result.isEmpty && sectionStr.isEmpty && pos == 1 && d == 1
                        if !omitOne {
                            sectionStr += digits[d]
                        }
                        sectionStr += smallUnits[pos]
                    }
                }
                let unitIndex = sectionCount - 1 - section
                result += sectionStr + sectionUnits[unitIndex]
            }
            intText = result.isEmpty ? digits[0] : result
        }

        let prefix = negative ? "负" : ""
        let trimmedFrac = fractionPart
        if trimmedFrac.isEmpty {
            return prefix + intText
        }
        let fracText = trimmedFrac.compactMap { $0.wholeNumberValue }.map { digits[$0] }.joined()
        return "\(prefix)\(intText)点\(fracText)"
    }

    static func rmbUppercase(integerPart: String, fractionPart: String, negative: Bool) -> String? {
        guard !negative, integerPart.count <= 16, fractionPart.count <= 2 else { return nil }
        let digits = ["零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"]
        let jiao = fractionPart.count >= 1 ? (fractionPart[fractionPart.startIndex].wholeNumberValue ?? 0) : 0
        let fen = fractionPart.count >= 2 ? (fractionPart[fractionPart.index(after: fractionPart.startIndex)].wholeNumberValue ?? 0) : 0

        if integerPart == "0" && jiao == 0 && fen == 0 {
            return "零元整"
        }

        var out = ""
        if integerPart != "0" {
            guard let yuan = chineseNumber(integerPart: integerPart, fractionPart: "", negative: false, uppercase: true) else {
                return nil
            }
            out += yuan + "元"
        }

        if jiao == 0 && fen == 0 {
            return out + "整"
        }
        if jiao > 0 {
            out += digits[jiao] + "角"
            if fen == 0 {
                return out + "整"
            }
            out += digits[fen] + "分"
            return out
        } else {
            // jiao == 0 && fen > 0
            if !out.isEmpty { out += "零" }
            out += digits[fen] + "分"
            return out
        }
    }

    // MARK: - Recursive-Descent Math Evaluator

    static func formatNumber(_ value: Double) -> String? {
        guard value.isFinite else { return nil }
        let normalized = abs(value) < 1e-12 ? 0.0 : value
        if normalized.rounded() == normalized, abs(normalized) < 1e15 {
            return String(Int64(normalized))
        }
        // Clean IEEE-754 noise like 0.1 + 0.2 = 0.30000000000000004
        let formatted = String(format: "%.12g", normalized)
        if formatted.contains("e") || formatted.contains("E") {
            return formatted
        }
        if formatted.contains(".") {
            var s = formatted
            while s.last == "0" { s.removeLast() }
            if s.last == "." { s.removeLast() }
            return s
        }
        return formatted
    }

    static func evaluateMath(_ expression: String) -> Double? {
        var parser = MathParser(expression)
        guard let value = parser.parseExpression(), parser.isAtEnd, value.isFinite else { return nil }
        return value
    }

    private struct MathParser {
        private let chars: [Character]
        private var index = 0
        private var depth = 0

        init(_ text: String) {
            chars = Array(text)
        }

        var isAtEnd: Bool { index >= chars.count }
        private var current: Character? { index < chars.count ? chars[index] : nil }

        mutating func parseExpression() -> Double? {
            guard var left = parseTerm() else { return nil }
            while let op = current, op == "+" || op == "-" {
                index += 1
                guard let right = parseTerm() else { return nil }
                left = op == "+" ? left + right : left - right
            }
            return left
        }

        private mutating func parseTerm() -> Double? {
            guard var left = parsePower() else { return nil }
            while let op = current {
                if op == "*" || op == "/" {
                    index += 1
                    guard let right = parsePower() else { return nil }
                    if op == "/" {
                        guard right != 0 else { return nil }
                        left /= right
                    } else {
                        left *= right
                    }
                } else if op == "%" {
                    // Binary modulo only if followed by a primary starter (number, '(', unary +/-).
                    let next = index + 1 < chars.count ? chars[index + 1] : nil
                    if let next, (next.isASCII && next.isNumber) || next == "." || next == "(" {
                        index += 1
                        guard let right = parsePower(), right != 0 else { return nil }
                        left = left.truncatingRemainder(dividingBy: right)
                    } else {
                        break
                    }
                } else if op == "(" {
                    // Implicit multiplication: e.g. 2(3+4) or (1+2)(3+4)
                    guard let right = parsePower() else { return nil }
                    left *= right
                } else {
                    break
                }
            }
            return left
        }

        private mutating func parsePower() -> Double? {
            guard let base = parseUnary() else { return nil }
            if current == "^" {
                index += 1
                guard let exp = parsePower() else { return nil }
                return pow(base, exp)
            }
            return base
        }

        private mutating func parseUnary() -> Double? {
            if current == "+" {
                index += 1
                return parseUnary()
            }
            if current == "-" {
                index += 1
                return parseUnary().map { -$0 }
            }
            return parsePostfix()
        }

        private mutating func parsePostfix() -> Double? {
            guard var value = parsePrimary() else { return nil }
            while current == "%" {
                let next = index + 1 < chars.count ? chars[index + 1] : nil
                if let next, (next.isASCII && next.isNumber) || next == "." || next == "(" {
                    // Leave for binary modulo in parseTerm
                    break
                }
                index += 1
                value /= 100.0
            }
            return value
        }

        private mutating func parsePrimary() -> Double? {
            guard depth < 64 else { return nil }
            if current == "(" {
                index += 1
                depth += 1
                defer { depth -= 1 }
                guard let inner = parseExpression(), current == ")" else { return nil }
                index += 1
                return inner
            }
            let start = index
            var hasDigit = false
            var hasDot = false
            while let ch = current {
                if ch.isASCII && ch.isNumber {
                    hasDigit = true
                    index += 1
                } else if ch == "." && !hasDot {
                    hasDot = true
                    index += 1
                } else {
                    break
                }
            }
            guard hasDigit else { return nil }
            return Double(String(chars[start..<index]))
        }
    }
}
