import AgtCore
import Testing

/// Short names of a space team's members on the bus: derived from the address, unique, identical on every Mac.
@Suite struct SpaceHandlesTests {
    @Test func handlesComeFromTheAddressAndStayUnique() {
        let h = SpaceHandles.assign([("c_2", "Nina.JX@exemple.fr"), ("c_1", "victor@exemple.fr"),
                                      ("c_3", "victor@autre.org"), ("c_4", "all@exemple.fr"), ("c_5", "élodie@exemple.fr")])
        #expect(h["c_2"] == "nina-jx")
        // Two "victor"s: each takes their full address; "all" is reserved for broadcast.
        #expect(h["c_1"] == "victor-exemple-fr" && h["c_3"] == "victor-autre-org")
        #expect(h["c_4"] == "all-exemple-fr")
        #expect(h["c_5"] == "elodie")
        #expect(Set(h.values).count == h.count)
        // The order of the list returned by the server changes nothing.
        #expect(SpaceHandles.assign([("c_3", "victor@autre.org"), ("c_1", "victor@exemple.fr")]) ==
                SpaceHandles.assign([("c_1", "victor@exemple.fr"), ("c_3", "victor@autre.org")]))
    }
}
