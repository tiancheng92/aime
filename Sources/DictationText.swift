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
        var text: String
        var after = Pause.none
        var mark: Character = "。"
    }

    /// Removes redundant hesitation words set apart by pauses, turns spoken pauses (..、…) into commas and drops
    /// spaces next to Chinese text: "我想一下..啊..叫那个小李来修一下 啊 那个 bug" → "我想一下，叫那个小李来修一下bug".
    static func clean(_ text: String) -> String {
        let chars = Array(text)
        var words: [Word] = []
        var current = ""
        func pause(_ kind: Pause, mark: Character = "。") {
            if !current.isEmpty { words.append(Word(text: current)); current = "" }
            guard !words.isEmpty else { return }
            if kind > words[words.count - 1].after { words[words.count - 1].after = kind }
            if kind == .stop { words[words.count - 1].mark = mark }
        }
        for (index, char) in chars.enumerated() {
            switch char {
            case " ", "\t", "\u{3000}": pause(.space)
            case "，", ",", "、", "…", "~", "～": pause(.comma)
            case "。", "！", "？", "；", "\n": pause(.stop, mark: char)
            case "!", "?", ";": pause(.stop, mark: ["!": "！", "?": "？", ";": "；"][char]!)
            case ".":
                // A period inside a number or a Latin word (3.5, v1.2) is not a pause.
                let previous = index > 0 ? chars[index - 1] : " "
                let next = index + 1 < chars.count ? chars[index + 1] : " "
                if previous.isASCII, next.isASCII, previous.isLetter || previous.isNumber, next.isLetter || next.isNumber {
                    current.append(char)
                } else {
                    pause(.comma)
                }
            default: current.append(char)
            }
        }
        if !current.isEmpty { words.append(Word(text: current)) }

        var kept: [Word] = []
        for (index, word) in words.enumerated() {
            let apartBefore = index == 0 || words[index - 1].after != .none
            let apart = apartBefore && (word.after != .none || index == words.count - 1)
            let redundant = apart && words.count > 1
                && (hesitations.contains(word.text.lowercased()) || fillers.contains(word.text))
            if redundant {
                // The word's pause joins the previous one, so a sentence end after a filler survives.
                if var last = kept.popLast() {
                    if word.after > last.after { last.after = word.after; last.mark = word.mark }
                    kept.append(last)
                }
                continue
            }
            kept.append(word)
        }
        guard !kept.isEmpty else { return tidy(text) }

        var result = ""
        for (index, word) in kept.enumerated() {
            result += word.text
            let last = index == kept.count - 1
            switch word.after {
            case .none: break
            case .space:
                if !last, let end = word.text.last, let next = kept[index + 1].text.first,
                   !isChinese(end), !isChinese(next) { result += " " }
            case .comma:
                if !last { result += "，" }
            case .stop:
                result.append(word.mark)
            }
        }
        return result
    }

    /// Drops spaces the recognizer puts next to Chinese characters or full-width punctuation ("会 ，记得" → "会，记得").
    static func tidy(_ text: String) -> String {
        let chars = Array(text)
        var result = ""
        var index = 0
        while index < chars.count {
            guard chars[index] == " " || chars[index] == "\u{3000}" else { result.append(chars[index]); index += 1; continue }
            var end = index
            while end < chars.count, chars[end] == " " || chars[end] == "\u{3000}" { end += 1 }
            if index > 0, end < chars.count, !isChinese(chars[index - 1]), !isChinese(chars[end]) { result.append(" ") }
            index = end
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isChinese(_ char: Character) -> Bool {
        fullWidth.contains(char) || char.unicodeScalars.contains { $0.properties.isIdeographic }
    }
}
