import AgtCore
import Testing

/// Noms courts des membres d'une équipe de l'espace sur le bus : tirés de l'adresse, uniques, identiques sur chaque Mac.
@Suite struct EspaceHandlesTests {
    @Test func handlesComeFromTheAddressAndStayUnique() {
        let h = EspaceHandles.assign([("c_2", "Nina.JX@exemple.fr"), ("c_1", "victor@exemple.fr"),
                                      ("c_3", "victor@autre.org"), ("c_4", "all@exemple.fr"), ("c_5", "élodie@exemple.fr")])
        #expect(h["c_2"] == "nina-jx")
        // Deux « victor » : chacun prend son adresse entière ; « all » est réservé à la diffusion.
        #expect(h["c_1"] == "victor-exemple-fr" && h["c_3"] == "victor-autre-org")
        #expect(h["c_4"] == "all-exemple-fr")
        #expect(h["c_5"] == "elodie")
        #expect(Set(h.values).count == h.count)
        // L'ordre de la liste rendue par le serveur ne change rien.
        #expect(EspaceHandles.assign([("c_3", "victor@autre.org"), ("c_1", "victor@exemple.fr")]) ==
                EspaceHandles.assign([("c_1", "victor@exemple.fr"), ("c_3", "victor@autre.org")]))
    }
}
