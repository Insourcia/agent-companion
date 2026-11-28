@testable import AgtCore
import Foundation
import Testing

/// Interface language: choice, French table, fallback to English (the source language).
struct LocalizationTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let french = Lang.parse(root.appendingPathComponent("Resources/bundle/fr.lproj/Localizable.strings"))

    @Test func theLanguageFollowsMacOSAndFallsBackToEnglish() {
        #expect(Lang.resolve(env: nil, preferred: ["fr-FR"]) == "fr")
        #expect(Lang.resolve(env: nil, preferred: ["fr-FR", "en-US"]) == "fr")
        #expect(Lang.resolve(env: nil, preferred: ["en-GB", "fr-FR"]) == "en")
        #expect(Lang.resolve(env: nil, preferred: ["en-US"]) == "en")
        #expect(Lang.resolve(env: nil, preferred: ["de-DE"]) == "en")
        #expect(Lang.resolve(env: nil, preferred: []) == "en")
        #expect(Lang.resolve(env: nil, preferred: ["de-DE", "fr-FR"]) == "fr")
        #expect(Lang.resolve(env: "en", preferred: ["fr-FR"]) == "en")
        #expect(Lang.resolve(env: "fr", preferred: ["en-US"]) == "fr")
        #expect(Lang.resolve(env: "xx", preferred: ["fr-FR"]) == "fr")
    }

    /// The repo's French table can be read, renders French for representative keys and has no empty value.
    @Test func theFrenchTableRendersFrench() throws {
        let t = Self.french
        #expect(t.count > 1000)
        #expect(t["Bus threads"] == "Fils du bus")
        #expect(t["%lld sessions indexed"] == "%lld sessions indexées")
        #expect(t["Daemon running"] == "Démon actif")
        #expect(t["Copied"] == "Copié")
        #expect(t["Address copied"] == "Copiée")
        #expect(!t.values.contains(""))
        let n: Int64 = 3
        #expect(String(format: t["%lld sessions indexed"] ?? "", locale: Locale(identifier: "fr_FR"), n) == "3 sessions indexées")
    }

    /// Each French value takes the same arguments as its English key: same specifier types at each position.
    @Test func everyFrenchValueHasTheSpecifiersOfItsKey() {
        let spec = try! NSRegularExpression(pattern: #"%%|%(?:(\d+)\$)?[-+0#]*\d*(?:\.\d+)?((?:ll|l|h)?[diufxX@])"#)
        func specifiers(_ s: String) -> [Int: Set<String>] {
            var out: [Int: Set<String>] = [:], seq = 0
            for m in spec.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                guard let r = Range(m.range(at: 2), in: s) else { continue }
                var pos: Int
                if let p = Range(m.range(at: 1), in: s) { pos = Int(s[p])! } else { seq += 1; pos = seq }
                out[pos, default: []].insert(String(s[r]))
            }
            return out
        }
        let wrong = Self.french.filter { specifiers($0.key) != specifiers($0.value) }.map(\.key).sorted()
        #expect(wrong.isEmpty, "\(wrong)")
    }

    /// Without a table (tests, executables outside the `.app` bundle), the source text comes back in English.
    @Test func withoutTableTheSourceTextIsEnglish() {
        if Lang.table.isEmpty {
            #expect(Lang.rendered == "en")
            #expect(L("Bus threads") == "Bus threads")
        }
    }
}
