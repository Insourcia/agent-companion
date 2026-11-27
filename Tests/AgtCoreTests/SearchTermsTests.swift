import AgtCore
import Testing

@Suite struct SearchTermsTests {
    @Test func parseFollowsTheIndexQuery() {
        let t = SearchTerms.parse("soutenan \"phrase exacte\" a OR b* NOT exclu AND fin")
        #expect(t == [
            .init(text: "soutenan", prefix: true),
            .init(text: "phrase exacte", prefix: false),
            .init(text: "a", prefix: false),
            .init(text: "b", prefix: true),
            .init(text: "fin", prefix: true),
        ])
    }

    @Test func snippetBracketsWordStartsWithoutCaseOrAccents() {
        let s = SearchTerms.snippet("La Soutenance est prévue. Une pré-soutenance aussi ; résoutenance non.", terms: SearchTerms.parse("soutenan"))
        #expect(s == "La [Soutenance] est prévue. Une pré-soutenance aussi ; résoutenance non.")
        let e = SearchTerms.snippet("Été chaud, l'ete revient.", terms: SearchTerms.parse("ete"))
        #expect(e == "[Été] chaud, l'[ete] revient.")
    }

    @Test func exactTermStopsAtWordEndButKeepsFinalDot() {
        let s = SearchTerms.snippet("un flamant. des flamants", terms: SearchTerms.parse("\"flamant\""))
        #expect(s == "un [flamant]. des flamants")
    }

    @Test func snippetCentersOnTheFirstMatch() {
        let body = String(repeating: "mot ", count: 80) + "cible trouvée" + String(repeating: " suite", count: 80)
        let s = SearchTerms.snippet(body, terms: SearchTerms.parse("cible"))
        #expect(s.hasPrefix("…"))
        #expect(s.hasSuffix("…"))
        #expect(s.contains("[cible] trouvée"))
        #expect(s.count < 200)
    }
}
