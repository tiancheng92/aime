import Foundation

struct AITextSegment: Codable, Equatable {
    let source: String
    let text: String
    var appliedForm: Bool = false
    var isProtected: Bool = false

    // Provenance belongs to the local request and cannot be supplied by a model.
    enum CodingKeys: String, CodingKey { case source, text }
}

struct AITextCandidate {
    let segments: [AITextSegment]
    var text: String { segments.map(\.text).joined() }

    /// Only attribute one change when the unmodified segments on both sides still match.
    func correction(in edited: String) -> (segment: AITextSegment, form: String)? {
        let previous = text as NSString
        let updated = edited as NSString
        guard !previous.isEqual(to: edited) else { return nil }
        var position = 0
        var found: (AITextSegment, String)?
        for part in segments {
            let size = part.text.utf16.count
            defer { position += size }
            guard !part.isProtected, size > 0, Self.isSpelling(part.source) else { continue }
            let end = position + size
            let length = updated.length - position - (previous.length - end)
            guard (1...96).contains(length) else { continue }
            let form = updated.substring(with: NSRange(location: position, length: length))
            // Most corrections replace a word with a homophone of the same
            // length. Skip unchanged slices before comparing both sides or
            // transliterating a Chinese segment.
            guard form != part.text,
                  updated.substring(to: position) == previous.substring(to: position),
                  updated.substring(from: position + length) == previous.substring(from: end),
                  Self.isWordForm(part.text, for: part.source) else { continue }
            guard Self.isWordForm(form, for: part.source), found == nil else { return nil }
            found = (part, form)
        }
        return found
    }

    static func isSpelling(_ raw: String) -> Bool {
        (2...48).contains(raw.utf8.count) && raw.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0)
        }
    }

    static func syllables(of word: String) -> [String]? {
        guard !word.isEmpty, word.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }),
              let reading = word.applyingTransform(.toLatin, reverse: false) else { return nil }
        let normalized = reading.lowercased().replacingOccurrences(of: "[üǖǘǚǜ]", with: "v",
            options: .regularExpression).folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let syllables = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        return syllables.count == word.count ? syllables : nil
    }

    static func isWordForm(_ form: String, for spelling: String) -> Bool {
        if let sounds = syllables(of: form) { return sounds.joined() == spelling.lowercased() }
        guard form.utf8.allSatisfy({ byte in (65...90).contains(byte) || (97...122).contains(byte) || byte == 32 || byte == 45 }),
              form.first?.isLetter == true, form.last?.isLetter == true else { return false }
        return form.filter(\.isLetter).lowercased() == spelling.lowercased()
    }
}

struct AIConversionHints {
    var automatic: [String: String] = [:]
    var personal: [[String: String]] = []
    var readings: [(spelling: String, options: [[String: String]])] = []
}

extension AIConversionHints {
    private static let token = try! NSRegularExpression(pattern:
        #"⟦[^⟧]+⟧|[A-Za-z0-9_]+(?:['’‘＇ʼ\p{Pd}][A-Za-z0-9_]+)*"#)
    private static let letters = try! NSRegularExpression(pattern: #"[A-Za-z]+"#)

    static func tokens(in text: String) -> [(NSRange, String)] {
        let source = text as NSString
        var words: [(NSRange, String)] = []
        for match in token.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let word = source.substring(with: match.range)
            if AITextCandidate.isSpelling(word) { words.append((match.range, word)); continue }
            guard word.unicodeScalars.allSatisfy({ scalar in
                (97...122).contains(scalar.value) || "'’‘＇ʼ".unicodeScalars.contains(scalar)
            }) else { continue }
            // Apostrophes inside English contractions belong to the word; pinyin separators bind both sides.
            let pieces = letters.matches(in: text, range: match.range)
            guard pieces.count > 1, let last = pieces.last,
                  !["s", "t", "re", "ll", "d", "m", "ve"].contains(source.substring(with: last.range)) else { continue }
            for piece in pieces {
                let raw = source.substring(with: piece.range)
                if AITextCandidate.isSpelling(raw) { words.append((piece.range, raw)) }
            }
        }
        return words
    }

    /// Replacements are complete tokens and retain original spelling for learning and undo.
    func applying(to text: String) -> (text: String, origins: [Int: (source: String, form: String)]) {
        guard !automatic.isEmpty else { return (text, [:]) }
        let source = text as NSString
        var result = "", end = 0, lengthChange = 0
        var origins: [Int: (source: String, form: String)] = [:]
        for (range, raw) in Self.tokens(in: text) {
            guard let value = automatic[raw.lowercased()], raw != value else { continue }
            result += source.substring(with: NSRange(location: end, length: range.location - end))
            origins[range.location + lengthChange] = (raw, value)
            lengthChange += value.utf16.count - range.length
            result += value
            end = NSMaxRange(range)
        }
        return (result + source.substring(from: end), origins)
    }
}
