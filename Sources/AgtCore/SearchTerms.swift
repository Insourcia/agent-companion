import Foundation

/// Terms of a search query, to highlight text outside FTS5 (excerpt of a list row).
/// Follows `Queries.ftsQuery`: a word matches the words that start with it, unless it is a single character or
/// it is in quotes; `AND` and `OR` are not highlighted, nor is the term that follows `NOT`.
public enum SearchTerms {
    public struct Term: Equatable, Sendable {
        public var text: String
        /// Word prefix (`soutenan` finds "soutenance"); otherwise the whole word or phrase.
        public var prefix: Bool
        public init(text: String, prefix: Bool) { self.text = text; self.prefix = prefix }
    }

    public static func parse(_ input: String) -> [Term] {
        var out: [Term] = []
        var i = input.startIndex
        var excludeNext = false
        func add(_ t: Term) {
            if excludeNext { excludeNext = false; return }
            if !t.text.isEmpty { out.append(t) }
        }
        while i < input.endIndex {
            let c = input[i]
            if c.isWhitespace { i = input.index(after: i); continue }
            if c == "\"" {
                let start = input.index(after: i)
                let end = input[start...].firstIndex(of: "\"") ?? input.endIndex
                add(Term(text: String(input[start..<end]).trimmingCharacters(in: .whitespaces), prefix: false))
                i = end < input.endIndex ? input.index(after: end) : end
                continue
            }
            var j = i
            while j < input.endIndex, !input[j].isWhitespace { j = input.index(after: j) }
            var word = String(input[i..<j]).replacingOccurrences(of: "\"", with: "")
            i = j
            if word == "NOT" { excludeNext = true; continue }
            if word == "AND" || word == "OR" { continue }
            var star = false
            if word.hasSuffix("*") { star = true; word.removeLast() }
            add(Term(text: word, prefix: star || word.count > 1))
        }
        return out
    }

    /// Word characters of the index (spec §3: letters, digits and `_ - . /`).
    static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "-" || c == "." || c == "/"
    }

    /// Occurrences of a term in `s`, ignoring case and accents, at the start of a word (and at its end for an exact term).
    static func occurrences(of t: Term, in s: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        var from = s.startIndex
        while from < s.endIndex, let r = s.range(of: t.text, options: [.caseInsensitive, .diacriticInsensitive], range: from..<s.endIndex) {
            let startsWord = r.lowerBound == s.startIndex || !isWordChar(s[s.index(before: r.lowerBound)])
            // The trailing period stays in the indexed word ("flamant."): an exact term therefore stops before a period.
            let endsWord = r.upperBound == s.endIndex || !isWordChar(s[r.upperBound]) || s[r.upperBound] == "."
            if startsWord && (t.prefix || endsWord) {
                // Like `snippet()`: a word prefix highlights the whole word, without its trailing period.
                var end = r.upperBound
                if t.prefix {
                    while end < s.endIndex, isWordChar(s[end]) { end = s.index(after: end) }
                    while end > r.upperBound, s[s.index(before: end)] == "." { end = s.index(before: end) }
                }
                found.append(r.lowerBound..<end)
                from = end
            } else {
                from = r.upperBound
            }
        }
        return found
    }

    /// Excerpt of a row around the first occurrence, terms in brackets like FTS5's `snippet()`.
    /// With no occurrence found (operators only, term split differently by the index), the beginning of the text.
    public static func snippet(_ body: String, terms: [Term], width: Int = 160) -> String {
        let text = oneLine(body, max: Int.max)
        guard !text.isEmpty else { return "" }
        let first = terms.compactMap { occurrences(of: $0, in: text).first?.lowerBound }.min()
        // Little context before the term: the table row only shows about forty characters of it.
        let lead = 24
        var start = text.startIndex
        if let first, text.distance(from: text.startIndex, to: first) > lead {
            start = text.index(first, offsetBy: -lead)
            // Starts at the beginning of a word.
            if let sp = text[start..<first].firstIndex(of: " ") { start = text.index(after: sp) }
        }
        var end = text.index(start, offsetBy: width, limitedBy: text.endIndex) ?? text.endIndex
        if end < text.endIndex, let sp = text[start..<end].lastIndex(of: " "), sp > start { end = sp }
        let window = String(text[start..<end])
        var ranges = terms.flatMap { occurrences(of: $0, in: window) }.sorted { $0.lowerBound < $1.lowerBound }
        // Overlapping occurrences ("mig" and "migration"): the first one wins.
        var kept: [Range<String.Index>] = []
        for r in ranges where kept.last.map({ r.lowerBound >= $0.upperBound }) ?? true { kept.append(r) }
        ranges = kept
        var out = start > text.startIndex ? "…" : ""
        var pos = window.startIndex
        for r in ranges {
            out += window[pos..<r.lowerBound] + "[" + window[r] + "]"
            pos = r.upperBound
        }
        out += window[pos...]
        if end < text.endIndex { out += "…" }
        return out
    }
}
