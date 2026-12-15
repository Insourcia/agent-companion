import Foundation
import Testing
@testable import AgtCore

struct PeerCardBookTests {
    func entry(_ device: String, at: Int64, _ entries: [String: String], author: String = "bob") -> PeerCardBook.Entry {
        PeerCardBook.Entry(author: author, device: device, at: at, entries: entries)
    }

    /// The newest snapshot of a Mac replaces the older one; an older one arriving late is ignored.
    @Test func newerSnapshotWins() {
        var b = PeerCardBook()
        let first = b.apply(team: "t", entry("d1", at: 100, ["bob.s1": "a"]))
        let newer = b.apply(team: "t", entry("d1", at: 200, ["bob.s2": "b"]))
        let late = b.apply(team: "t", entry("d1", at: 150, ["bob.s1": "old"]))
        #expect(first && newer && !late)
        #expect(b.entries(team: "t", now: 300, maxAgeMs: 1000) == ["bob.s2": "b"])
    }

    /// Snapshots older than the bucket TTL are left out, as a bucket would have expired them.
    @Test func expiredSnapshotsAreLeftOut() {
        var b = PeerCardBook()
        _ = b.apply(team: "t", entry("d1", at: 100, ["bob.s1": "a"]))
        _ = b.apply(team: "t", entry("d2", at: 5000, ["ann.s1": "c"], author: "ann"))
        #expect(b.entries(team: "t", now: 5500, maxAgeMs: 1000) == ["ann.s1": "c"])
    }

    /// Two Macs of the same member holding the same key: the newer snapshot's value wins.
    @Test func sameKeyOnTwoMacs() {
        var b = PeerCardBook()
        _ = b.apply(team: "t", entry("d1", at: 100, ["_membre.bob": "old"]))
        _ = b.apply(team: "t", entry("d2", at: 200, ["_membre.bob": "new"]))
        #expect(b.entries(team: "t", now: 300, maxAgeMs: 1000)["_membre.bob"] == "new")
    }

    @Test func shareRoundTrip() throws {
        let s = TeamCardsShare(at: 42, entries: ["bob.s1": "{}"])
        #expect(TeamCardsShare.decode(try s.encoded()) == s)
        #expect(s.signature == "bob.s1={}")
    }
}
