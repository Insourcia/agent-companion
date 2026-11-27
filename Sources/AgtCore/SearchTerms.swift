import Foundation

/// Termes d'une requête de recherche, pour surligner un texte hors de FTS5 (extrait d'une ligne de la liste).
/// Suit `Queries.ftsQuery` : un mot cherche les mots qui commencent par lui, sauf s'il fait un seul caractère ou
/// qu'il est entre guillemets ; `AND` et `OR` ne se surlignent pas, ni le terme qui suit `NOT`.
public enum SearchTerms {
    public struct Term: Equatable, Sendable {
        public var text: String
        /// Début de mot (`soutenan` trouve « soutenance ») ; sinon le mot ou la phrase entière.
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

    /// Caractères de mot de l'index (spec §3 : lettres, chiffres et `_ - . /`).
    static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "-" || c == "." || c == "/"
    }

    /// Occurrences d'un terme dans `s`, sans casse ni accents, au début d'un mot (et à sa fin pour un terme exact).
    static func occurrences(of t: Term, in s: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        var from = s.startIndex
        while from < s.endIndex, let r = s.range(of: t.text, options: [.caseInsensitive, .diacriticInsensitive], range: from..<s.endIndex) {
            let startsWord = r.lowerBound == s.startIndex || !isWordChar(s[s.index(before: r.lowerBound)])
            // Le point final reste dans le mot indexé (« flamant. ») : un terme exact s'arrête donc avant un point.
            let endsWord = r.upperBound == s.endIndex || !isWordChar(s[r.upperBound]) || s[r.upperBound] == "."
            if startsWord && (t.prefix || endsWord) {
                // Comme `snippet()` : un début de mot surligne le mot entier, sans son point final.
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

    /// Extrait d'une ligne autour de la première occurrence, termes entre crochets comme `snippet()` de FTS5.
    /// Sans occurrence trouvée (opérateurs seuls, terme coupé autrement par l'index), le début du texte.
    public static func snippet(_ body: String, terms: [Term], width: Int = 160) -> String {
        let text = oneLine(body, max: Int.max)
        guard !text.isEmpty else { return "" }
        let first = terms.compactMap { occurrences(of: $0, in: text).first?.lowerBound }.min()
        // Peu de contexte avant le terme : la ligne du tableau n'en montre qu'une quarantaine de caractères.
        let lead = 24
        var start = text.startIndex
        if let first, text.distance(from: text.startIndex, to: first) > lead {
            start = text.index(first, offsetBy: -lead)
            // Commence au début d'un mot.
            if let sp = text[start..<first].firstIndex(of: " ") { start = text.index(after: sp) }
        }
        var end = text.index(start, offsetBy: width, limitedBy: text.endIndex) ?? text.endIndex
        if end < text.endIndex, let sp = text[start..<end].lastIndex(of: " "), sp > start { end = sp }
        let window = String(text[start..<end])
        var ranges = terms.flatMap { occurrences(of: $0, in: window) }.sorted { $0.lowerBound < $1.lowerBound }
        // Occurrences qui se chevauchent (« mig » et « migration ») : la première l'emporte.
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
