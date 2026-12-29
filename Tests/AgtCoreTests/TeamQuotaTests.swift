@testable import AgtCore
import Foundation
import Testing

/// Quotas shared with a peer-to-peer team: sealing and checks on arrival, then what colleagues see.
@Suite struct TeamQuotaTests {
    static func channel(_ team: PeerLocalTeam, _ m: PeerTeamTests.Mac) -> SpaceChannel {
        SpaceChannel(team: team.id, account: m.identity.account, device: m.identity.device, keys: m.keys) {
            let st = try PeerTeam.state(team)
            return (st, try PeerTeam.keyring(team, state: st, identity: m.identity, keys: m.keys), st.handles)
        }
    }

    static func share(at: Int64, used: Int = 40, id: String = "a1", readAt: Int64 = 1_000) -> TeamQuotaShare {
        TeamQuotaShare(at: at, shared: true, accounts: [
            .init(id: id, label: "claude-1", plan: "Pro", readAt: readAt,
                  windows: [.init(window: "five_hour", used: used, resetsAt: 5_000_000), .init(window: "seven_day", used: 20, resetsAt: 9_000_000)]),
        ])
    }

    @Test func sealedByOneMemberOpenedByAnother() throws {
        let (team, joined, admin, guest, _) = try PeerTeamTests.arrival()
        let now = nowMs()
        let item = try PeerQuotaItem.seal(Self.share(at: now), channel: Self.channel(joined, guest))
        let back = try #require(PeerQuotaItem.decode(try item.encoded()))
        let e = try back.open(channel: Self.channel(team, admin), now: now)
        #expect(e.account == guest.identity.account && e.device == guest.identity.device)
        #expect(e.share == Self.share(at: now))
    }

    @Test func refusesQuotasOfAnotherMacOrFromTheFuture() throws {
        let (team, joined, admin, guest, _) = try PeerTeamTests.arrival()
        let now = nowMs()
        let ch = Self.channel(joined, guest)
        // Éloïse's Mac seals a snapshot under Camille's device key: refused.
        let e = try ch.sealEntry(try Self.share(at: now).encoded(), key: TeamQuotaShare.key(device: admin.identity.device), usage: TeamQuotaShare.usage)
        #expect(throws: (any Error).self) { try PeerQuotaItem(name: e.name, sealed: e.value).open(channel: Self.channel(team, admin), now: now) }
        let future = try PeerQuotaItem.seal(Self.share(at: now + 3_600_000), channel: ch)
        #expect(throws: (any Error).self) { try future.open(channel: Self.channel(team, admin), now: now) }
        // Another usage (a card) does not open as quotas.
        let card = try ch.sealEntry(try Self.share(at: now).encoded(), key: TeamQuotaShare.key(device: guest.identity.device))
        #expect(throws: (any Error).self) { try PeerQuotaItem(name: card.name, sealed: card.value).open(channel: Self.channel(team, admin), now: now) }
    }

    @Test func newestPerMacWithdrawalAndMembers() {
        var book = TeamQuotaBook()
        let members = ["acc-e": "Éloïse", "acc-me": "Camille"]
        func entry(_ s: TeamQuotaShare, device: String = "d1", account: String = "acc-e") -> TeamQuotaBook.Entry {
            .init(account: account, device: device, receivedAt: s.at, share: s)
        }
        let first = book.apply(team: "t", entry(Self.share(at: 10, used: 40)))
        let older = book.apply(team: "t", entry(Self.share(at: 5, used: 90)))
        #expect(first && !older)
        #expect(book.people(team: "t", members: members, me: "acc-me", now: 0).first?.accounts.first?.windows.first?.used == 40)
        // Same Claude account read on her second Mac: shown once, with the latest reading.
        book.apply(team: "t", entry(Self.share(at: 12, used: 60, readAt: 2_000), device: "d2"))
        let p = book.people(team: "t", members: members, me: "acc-me", now: 0)
        #expect(p.count == 1 && p[0].accounts.count == 1 && p[0].accounts[0].windows[0].used == 60 && p[0].updatedAt == 12)
        // A window past its reset reads as reset.
        #expect(book.people(team: "t", members: members, me: "acc-me", now: 6_000_000)[0].accounts[0].windows[0].used == 0)
        // My own snapshot and a former member's are not shown.
        book.apply(team: "t", entry(Self.share(at: 13), device: "d3", account: "acc-me"))
        book.apply(team: "t", entry(Self.share(at: 13), device: "d4", account: "acc-gone"))
        #expect(book.people(team: "t", members: members, me: "acc-me", now: 0).map(\.name) == ["Éloïse"])
        // Withdrawal on both Macs, then an older snapshot replayed: still nothing.
        book.apply(team: "t", entry(.withdrawn(at: 20)))
        book.apply(team: "t", entry(.withdrawn(at: 20), device: "d2"))
        let replayed = book.apply(team: "t", entry(Self.share(at: 15)))
        #expect(!replayed)
        #expect(book.people(team: "t", members: members, me: "acc-me", now: 0).isEmpty)
        book.keep(teams: [])
        #expect(book.teams.isEmpty)
    }

    @Test func signatureIgnoresReadTimes() {
        let a = Self.share(at: 1, readAt: 1_000), b = Self.share(at: 2, readAt: 2_000)
        #expect(a.signature == b.signature)
        #expect(a.signature != Self.share(at: 1, used: 41).signature)
        #expect(a.signature != TeamQuotaShare.withdrawn(at: 1).signature)
        #expect(TeamQuotaShare.accountID("u", team: "t1") != TeamQuotaShare.accountID("u", team: "t2"))
        #expect(TeamQuotaShare.accountID("u", team: "t1") == TeamQuotaShare.accountID("u", team: "t1"))
    }
}
