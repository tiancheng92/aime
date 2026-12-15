import Foundation

/// Local cleanup of recognized speech before it is committed, so dictation reads well even without AI polish.
enum DictationText {
    /// Hesitation sounds. Removed only as a separate word between pauses, so particles that carry tone
    /// and are attached to a word (好啊、走吧、是吗) stay.
    private static let hesitations: Set<String> = ["嗯", "嗯嗯", "呃", "呃呃", "额", "唔", "啊", "啊啊", "emm", "em", "uh", "um", "uhm"]
    /// Thinking fillers, also removed only when pauses set them apart; attached they are real words (那个人).
    private static let fillers: Set<String> = ["那个", "这个", "就是", "就是说"]
    private static let fullWidth: Set<Character> = ["，", "。", "！", "？", "、", "；", "：", "）", "」", "』", "”", "’", "》", "】", "…",
                                                    "（", "「", "『", "“", "‘", "《", "【"]

    private enum Pause: Int, Comparable {
        case none, space, comma, stop
        static func < (a: Pause, b: Pause) -> Bool { a.rawValue < b.rawValue }
    }

    private struct Word {
        let text: Substring
        var after = Pause.none
        var mark: Character = "。"
    }

    /// Removes redundant hesitation words set apart by pauses, turns spoken pauses (..、…) into commas and drops
    /// spaces next to Chinese text: "我想一下..啊..叫那个小李来修一下 啊 那个 bug" → "我想一下，叫那个小李来修一下bug".
    static func clean(_ text: String) -> String {
        // Live transcription revisits the entire confirmed prefix on each
        // partial result. Slice the original text instead of copying its characters.
        var words: [Word] = []
        var start = text.startIndex
        for index in text.indices {
            let char = text[index]
            let kind: Pause
            var mark: Character = "。"
            guard let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1 else { continue }
            switch scalar {
            case " ", "\t", "\u{3000}": kind = .space
            case "，", ",", "、", "…", "~", "～": kind = .comma
            case "。", "！", "？", "；", "\n": kind = .stop; mark = char
            case "!": kind = .stop; mark = "！"
            case "?": kind = .stop; mark = "？"
            case ";", "\u{037E}": kind = .stop; mark = "；" // Canonically equivalent semicolons.
            case ".":
                // A period inside a number or a Latin word (3.5, v1.2) is not a pause.
                let next = text.index(after: index)
                if index > start, next < text.endIndex,
                   isLatinOrDigit(text[text.index(before: index)]), isLatinOrDigit(text[next]) { continue }
                kind = .comma
            default: continue
            }
            if start < index { words.append(Word(text: text[start..<index])) }
            start = text.index(after: index)
            if let last = words.indices.last {
                words[last].after = max(words[last].after, kind)
                if kind == .stop { words[last].mark = mark }
            }
        }
        if start == text.startIndex { return text }
        if start < text.endIndex { words.append(Word(text: text[start...])) }

        var result = ""
        result.reserveCapacity(text.utf8.count)
        var pending: Word?
        for word in words {
            // All words are already bounded by pauses. Keep a lone hesitation.
            let redundant = words.count > 1
                && (hesitations.contains(word.text.lowercased()) || fillers.contains(String(word.text)))
            if redundant {
                // The word's pause joins the previous one, so a sentence end after a filler survives.
                if let last = pending, word.after > last.after {
                    pending?.after = word.after
                    pending?.mark = word.mark
                }
                continue
            }
            if let last = pending {
                switch last.after {
                case .none: break
                case .space:
                    if let end = last.text.last, let next = word.text.first,
                       !isChinese(end), !isChinese(next) { result.append(" ") }
                case .comma: result.append("，")
                case .stop: result.append(last.mark)
                }
            }
            result += word.text
            pending = word
        }
        guard let last = pending else { return tidy(text) }
        if last.after == .stop { result.append(last.mark) }
        return result
    }

    /// Drops spaces the recognizer puts next to Chinese characters or full-width punctuation ("会 ，记得" → "会，记得").
    static func tidy(_ text: String) -> String {
        guard text.utf8.contains(32) || text.unicodeScalars.contains("\u{3000}") else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var previous: Character?
        var space = false
        for char in text {
            if char == " " || char == "\u{3000}" { space = true; continue }
            if space, let previous, !isChinese(previous), !isChinese(char) { result.append(" ") }
            result.append(char)
            previous = char
            space = false
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isLatinOrDigit(_ char: Character) -> Bool {
        char.isASCII && (char.isLetter || char.isNumber)
    }

    private static func isChinese(_ char: Character) -> Bool {
        fullWidth.contains(char) || char.unicodeScalars.contains { $0.properties.isIdeographic }
    }
}
