import Foundation

/// Words from the user's own lexicons that the recognizer likely misheard, offered to the recognizer before
/// listening and to the AI polish afterwards. Only personal words and enabled professional lexicons are used.
@MainActor
enum DictationTerms {
    /// Personal phrases for the recognizer's contextual vocabulary.
    static func vocabulary(engine: PinyinEngine, domains: Set<PinyinDomain>, limit: Int = 100) -> [String] {
        guard limit > 0, let lexicon = engine.lexicon else { return [] }
        let personal = ((try? lexicon.personalTerms(limit: limit * 3)) ?? []).filter { $0.count >= 2 }
        let professional = domains.isEmpty ? [] : (try? lexicon.domainTerms(enabled: domains, limit: limit)) ?? []
        let reserved = min(limit / 3, professional.count)
        var seen = Set<String>(), result = [String]()
        let terms = Array(personal.prefix(limit - reserved)) + professional + personal.dropFirst(limit - reserved)
        for term in terms where term.count >= 2 && seen.insert(term.lowercased()).inserted {
            result.append(term)
            if result.count == limit { break }
        }
        return result
    }

    /// Terms that sound like part of `text` (知意 for a recognized 之一) or nearly spell one of its Latin words
    /// (GitHub for Githop), and are not already in it.
    static func hints(for text: String, engine: PinyinEngine, domains: Set<PinyinDomain>, limit: Int = 12) -> [String] {
        guard let lexicon = engine.lexicon, !text.isEmpty else { return [] }
        let source = String(text.prefix(600))
        var hints = [String]()
        var seen = Set<String>()
        func add(_ term: String) {
            guard hints.count < limit, !source.contains(term), seen.insert(term).inserted else { return }
            hints.append(term)
        }
        for run in hanRuns(in: source) {
            guard let syllables = engine.readingSyllables(of: run), syllables.count == run.count else { continue }
            for start in 0..<syllables.count {
                if hints.count == limit { return hints }
                for length in stride(from: min(8, syllables.count - start), through: 2, by: -1) {
                    let code = syllables[start..<start + length].joined()
                    for term in (try? lexicon.words(for: code, limit: 3)) ?? [] where term.count == length { add(term) }
                    // Short professional terms collide with everyday words too often to be useful hints.
                    guard length >= 3 else { continue }
                    for term in (try? lexicon.domainWords(for: code, enabled: domains, limit: 2)) ?? [] where term.count == length {
                        add(term)
                    }
                }
            }
        }
        let tokens = latinTokens(in: source)
        guard !tokens.isEmpty, hints.count < limit else { return hints }
        let personal = ((try? lexicon.personalTerms(limit: 5000)) ?? []).filter { term in
            term.count >= 3 && term.utf8.allSatisfy { $0 < 128 } && term.contains(where: \.isLetter)
        }
        let pool = personal + ((try? lexicon.domainLatinTerms(enabled: domains)) ?? [])
        var scored = [(term: String, score: Double)]()
        for token in tokens {
            let lower = Array(token.lowercased())
            for term in pool where term != token && abs(term.count - token.count) <= 3 {
                let score = similarity(lower, Array(term.lowercased()))
                if score >= 0.6 { scored.append((term, score)) }
            }
        }
        for item in scored.sorted(by: { $0.score > $1.score }) { add(item.term) }
        return hints
    }

    private static func hanRuns(in text: String) -> [String] {
        var runs = [String]()
        var current = ""
        for char in text {
            if char.unicodeScalars.allSatisfy(\.properties.isIdeographic) { current.append(char) }
            else if !current.isEmpty { runs.append(current); current = "" }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    private static func latinTokens(in text: String) -> [String] {
        var tokens = [String]()
        var current = ""
        for char in text {
            if char.isASCII, char.isLetter || char.isNumber || char == "-" || char == "." { current.append(char) }
            else { if current.count >= 3 { tokens.append(current) }; current = "" }
        }
        if current.count >= 3 { tokens.append(current) }
        return Array(Set(tokens.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-.")) })
            .filter { $0.count >= 3 && $0.contains(where: \.isLetter) }).sorted()
    }

    /// 1 − edit distance ÷ longer length.
    static func similarity(_ a: [Character], _ b: [Character]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = Array(0...b.count)
        var row = previous
        for i in 1...a.count {
            row[0] = i
            for j in 1...b.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &row)
        }
        return 1 - Double(previous[b.count]) / Double(max(a.count, b.count))
    }
}
