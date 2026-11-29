import Foundation
import Testing
@testable import AgtCore

@Suite struct BusChannelsTests {
    @Test func tuneAddsInOrderWithoutDuplicates() {
        var c = BusChannels()
        c.tune(session: "s1", channels: ["cadence-inpi", "accueil"], now: 1_000)
        let mine = c.tune(session: "s1", channels: ["accueil", "ocr"], now: 2_000)
        #expect(mine == ["cadence-inpi", "accueil", "ocr"])
        #expect(c.channels(of: "s2", now: 2_000).isEmpty)
    }

    @Test func forgetLeavesOnlyTheRepositoryScopes() {
        var c = BusChannels()
        c.tune(session: "s1", channels: ["ocr"], now: 1_000)
        c.forget(session: "s1")
        #expect(c.channels(of: "s1", now: 1_000).isEmpty)
        #expect(BusChannels.merge(["data"], c.channels(of: "s1", now: 1_000)) == ["data"])
    }

    @Test func subscriptionsExpireAfterTheTTL() {
        var c = BusChannels()
        c.tune(session: "old", channels: ["ocr"], now: 0)
        #expect(c.channels(of: "old", now: BusChannels.ttl - 1) == ["ocr"])
        #expect(c.channels(of: "old", now: BusChannels.ttl).isEmpty)
        c.tune(session: "new", channels: ["accueil"], now: BusChannels.ttl)
        #expect(c.sessions["old"] == nil)
    }

    @Test func mergeAddsChannelsToTheRepositoryScopes() {
        #expect(BusChannels.merge(nil, []) == nil)
        #expect(BusChannels.merge(nil, ["accueil"]) == ["accueil"])
        #expect(BusChannels.merge(["app"], ["accueil"]) == ["app", "accueil"])
        #expect(BusDelivery.inScope("accueil", BusChannels.merge(["app"], ["accueil"]) ?? []))
        #expect(!BusDelivery.inScope("ocr", BusChannels.merge(["app"], ["accueil"]) ?? []))
    }

    @Test func channelNamesTravelAsScopes() {
        #expect(BusChannels.valid("cadence-inpi"))
        #expect(BusChannels.valid("v2.data_ocr"))
        #expect(!BusChannels.valid("all"))
        #expect(!BusChannels.valid("two words"))
        #expect(!BusChannels.valid(""))
        #expect(!BusChannels.valid(String(repeating: "a", count: 65)))
    }

    @Test func aTopicWaitingForADecisionIsToldToWhoeverGetsIt() throws {
        var c = BusChannels()
        c.setTopic(session: "ocr", channel: "ocr", state: .waiting, note: "promotion !571 waits for the lead's go", now: 1_000)
        #expect(c.channels(of: "ocr", now: 1_000) == ["ocr"])
        #expect(c.topic(of: "ocr", channel: "ocr", now: 1_000)?.state == .waiting)
        c.release(session: "ocr", channel: "ocr", now: 2_000)
        #expect(c.channels(of: "ocr", now: 2_000).isEmpty && c.sessions["ocr"] == nil)
        // An entry written before topics existed still decodes.
        let old = try JSONDecoder().decode(BusChannels.self, from: Data(#"{"sessions":{"s":{"channels":["a"],"updated":1}}}"#.utf8))
        #expect(old.channels(of: "s", now: 1) == ["a"] && old.topic(of: "s", channel: "a", now: 1) == nil)
        // Elected on its channel, the session is told the topic waits.
        let r = BusElection.Rival(session: "ocr", scopes: ["app", "ocr"], channels: ["ocr"], about: "", lastActive: 1,
                                  asleep: true, waiting: ["ocr": "promotion !571"])
        #expect(BusElection.election([r], scope: "app", text: "point sur l'OCR")?.session == "ocr")
    }
}
