@testable import AgtCore
import Foundation
import Testing

/// Langue de l'interface : choix, table anglaise, repli en français.
struct LocalizationTests {
    @Test func theLanguageFollowsMacOSAndFallsBackToFrench() {
        #expect(Lang.resolve(env: nil, preferred: ["fr-FR", "en-US"]) == "fr")
        #expect(Lang.resolve(env: nil, preferred: ["en-GB", "fr-FR"]) == "en")
        #expect(Lang.resolve(env: nil, preferred: ["de-DE", "en-US"]) == "en")
        #expect(Lang.resolve(env: nil, preferred: ["de-DE"]) == "fr")
        #expect(Lang.resolve(env: "en", preferred: ["fr-FR"]) == "en")
        #expect(Lang.resolve(env: "xx", preferred: ["fr-FR"]) == "fr")
    }

    /// La table du dépôt se lit et ne contient que des clés traduites (aucune valeur vide).
    @Test func theEnglishTableParses() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let t = Lang.parse(root.appendingPathComponent("Resources/bundle/en.lproj/Localizable.strings"))
        #expect(t["Fils du bus"] == "Bus threads")
        #expect(t["%lld sessions indexées"] == "%lld sessions indexed")
        #expect(!t.values.contains(""))
    }
}
