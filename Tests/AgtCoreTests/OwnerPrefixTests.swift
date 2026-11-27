@testable import AgtCore
import Testing

struct OwnerPrefixTests {
    @Test func theInitialsAreSplitFromTheName() throws {
        let s = try #require(OwnerPrefix.split("RJ · Reprise du skill job-search"))
        #expect(s.prefix == "RJ · ")
        #expect(s.rest == "Reprise du skill job-search")
        #expect(OwnerPrefix.split("VLG · Recette")?.rest == "Recette")
    }

    @Test func otherNamesAreLeftAlone() {
        #expect(OwnerPrefix.split("Reprise du skill job-search") == nil)
        #expect(OwnerPrefix.split("Rj · minuscules") == nil)
        #expect(OwnerPrefix.split("RJ · ") == nil)
        #expect(OwnerPrefix.split("ABCDE · trop long") == nil)
        #expect(OwnerPrefix.split("Notes · suite") == nil)
    }
}
