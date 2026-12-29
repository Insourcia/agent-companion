@testable import AgtCore
import Foundation
import Testing

/// Peer-to-peer registry without a server: each member's copy travels to the others (`PeerTeamSync`), the receiver
/// merges it (`PeerTeam.merge`), forks between admins resolve the same way on every Mac (`PeerTeam.forkChoice`), and
/// a removal hands a new key to the remaining members only.
@Suite struct PeerTeamSyncTests {
    typealias Mac = PeerTeamTests.Mac
    static let peerC = "12D3KooWB1b3Kp9cZJ2JbW1X5mFh8rJcGQm8sXy5gTn1QwPq3ZaC"
    static let peerD = "12D3KooWD4e5Lq8cXJ2JbW1X5mFh8rJcGQm8sXy5gTn1QwPq3ZaD"

    /// `guest` joins `team` through a link created by `admin`; returns the guest's copy.
    static func join(_ team: inout PeerLocalTeam, admin: Mac, guest: Mac, name: String) throws -> PeerLocalTeam {
        let (inv, secret) = try PeerTeam.invite(&team, identity: admin.identity, for: name)
        let link = PeerInvitationLink(peer: admin.peer, relays: [PeerTeamTests.relay], invitation: inv.id, code: secret.code, expire: inv.expire)
        let req = try JSONEncoder().encode(PeerArrivalRequest(device: try guest.identity.device(keys: guest.keys, peer: guest.peer), name: name, mac: "Mac"))
        let r = try PeerTeam.admit(&team, request: req, peer: guest.peer, invitation: inv.id, secret: secret,
                                   identity: admin.identity, keys: admin.keys)
        return try PeerTeam.accept(grant: r.grant, link: link, identity: guest.identity, keys: guest.keys, peer: guest.peer)
    }

    static func copy(_ t: PeerLocalTeam, _ m: Mac) throws -> Data { try PeerTeam.sync(t, identity: m.identity).encoded() }

    /// Camille creates the team; Éloïse, then Bob join. Returns each one's copy right after their own step.
    static func threeMembers() throws -> (a: PeerLocalTeam, b: PeerLocalTeam, c: PeerLocalTeam, ma: Mac, mb: Mac, mc: Mac) {
        let ma = try PeerTeamTests.mac("Camille", PeerTeamTests.peerA)
        let mb = try PeerTeamTests.mac("Éloïse", PeerTeamTests.peerB)
        let mc = try PeerTeamTests.mac("Bob", peerC)
        var a = try PeerTeam.create(name: "Acme", identity: ma.identity, keys: ma.keys, peer: ma.peer, mac: "MacBook Pro")
        let b = try join(&a, admin: ma, guest: mb, name: "Éloïse")
        let c = try join(&a, admin: ma, guest: mc, name: "Bob")
        return (a, b, c, ma, mb, mc)
    }

    static func seal(_ text: String, _ t: PeerLocalTeam, _ m: Mac) throws -> TeamSealed {
        let st = try PeerTeam.state(t)
        let ring = try PeerTeam.keyring(t, state: st, identity: m.identity, keys: m.keys)
        return try TeamSealed.seal(Data(text.utf8), usage: SpaceChannel.messageUsage, key: try #require(ring.latest), team: t.id,
                                   author: m.identity.device, keys: m.keys)
    }

    static func open(_ box: TeamSealed, _ t: PeerLocalTeam, _ m: Mac) throws -> String {
        let st = try PeerTeam.state(t)
        let ring = try PeerTeam.keyring(t, state: st, identity: m.identity, keys: m.keys)
        return String(decoding: try box.open(usage: SpaceChannel.messageUsage, state: st, keyring: ring), as: UTF8.self)
    }

    @Test func theThirdMemberLearnsAboutTheNewcomer() throws {
        var (a, b, _, ma, mb, mc) = try Self.threeMembers()
        #expect(try PeerTeam.state(b).devices[mc.identity.device] == nil)
        let o = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        #expect(o.choice == .incomingExtends && o.changed && !o.removedMe && o.conflicts.isEmpty)
        #expect(b.entries == a.entries)
        #expect(PeerTeam.peers(b, identity: mb.identity).sorted() == [PeerTeamTests.peerA, Self.peerC].sorted())
        #expect(b.macs[mc.identity.device] == "Mac")
        // The same copy again changes nothing; an older copy does not take Éloïse back.
        #expect(try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys) == PeerMergeOutcome(choice: .same))
        var stale = a
        stale.entries.removeLast()
        #expect(try PeerTeam.merge(&b, sync: try Self.copy(stale, ma), identity: mb.identity, keys: mb.keys).choice == .localExtends)
        #expect(b.entries == a.entries)
    }

    @Test func aCopyFromAnotherCreationOrTamperedIsRefused() throws {
        var (a, b, _, ma, mb, _) = try Self.threeMembers()
        let other = try PeerTeam.create(name: "Acme", identity: ma.identity, keys: ma.keys, peer: ma.peer, mac: "Mac")
        var forged = try PeerTeam.sync(other, identity: ma.identity)
        forged.team = b.id
        #expect(throws: SpaceCryptoError.self) { try PeerTeam.merge(&b, sync: try forged.encoded(), identity: mb.identity, keys: mb.keys) }
        var tampered = try PeerTeam.sync(a, identity: ma.identity)
        tampered.entries[tampered.entries.count - 1].signature = tampered.entries[0].signature
        #expect(throws: SpaceCryptoError.self) { try PeerTeam.merge(&b, sync: try tampered.encoded(), identity: mb.identity, keys: mb.keys) }
        #expect(throws: SpaceCryptoError.self) { try PeerTeam.merge(&b, sync: Data("{}".utf8), identity: mb.identity, keys: mb.keys) }
        _ = a
    }

    /// Removal: a new epoch whose key reaches the remaining members through the copy, never the removed one.
    @Test func removalHandsTheNewKeyToTheRemainingMembersOnly() throws {
        var (a, b, c, ma, mb, mc) = try Self.threeMembers()
        _ = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        try PeerTeam.remove(&a, account: mc.identity.account, identity: ma.identity, keys: ma.keys)
        #expect(try PeerTeam.state(a).epoch == 2)
        let copy = try PeerTeam.sync(a, identity: ma.identity)
        #expect(copy.envelopes[mc.identity.device] == nil && copy.envelopes[mb.identity.device]?["2"] != nil)

        let o = try PeerTeam.merge(&b, sync: try copy.encoded(), identity: mb.identity, keys: mb.keys)
        #expect(o.changed && b.envelopes["2"] != nil)
        let box = try Self.seal("after the removal", a, ma)
        #expect(box.ep == 2)
        #expect(try Self.open(box, b, mb) == "after the removal")
        #expect(PeerTeam.peers(b, identity: mb.identity) == [PeerTeamTests.peerA])

        // Bob gets the copy anyway (through a member who still had him): he learns he is out, and cannot read.
        _ = try PeerTeam.merge(&c, sync: try Self.copy(b, mb), identity: mc.identity, keys: mc.keys)
        let out = try PeerTeam.merge(&c, sync: try copy.encoded(), identity: mc.identity, keys: mc.keys)
        #expect(out.removedMe && c.envelopes["2"] == nil)
        #expect(throws: (any Error).self) { try Self.open(box, c, mc) }
        // Éloïse relays: her copy carries no envelope for Bob either.
        #expect(try PeerTeam.sync(b, identity: mb.identity).envelopes[mc.identity.device] == nil)
    }

    /// A member who missed the removal gets the new key from another member, not only from the admin.
    @Test func membersRelayEnvelopes() throws {
        let ma = try PeerTeamTests.mac("Camille", PeerTeamTests.peerA)
        let mb = try PeerTeamTests.mac("Éloïse", PeerTeamTests.peerB)
        let mc = try PeerTeamTests.mac("Bob", Self.peerC)
        let md = try PeerTeamTests.mac("Dora", Self.peerD)
        var a = try PeerTeam.create(name: "Acme", identity: ma.identity, keys: ma.keys, peer: ma.peer, mac: "Mac")
        var b = try Self.join(&a, admin: ma, guest: mb, name: "Éloïse")
        var c = try Self.join(&a, admin: ma, guest: mc, name: "Bob")
        _ = try Self.join(&a, admin: ma, guest: md, name: "Dora")
        try PeerTeam.remove(&a, account: md.identity.account, identity: ma.identity, keys: ma.keys)
        _ = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        // Camille goes offline; Bob only ever meets Éloïse.
        let o = try PeerTeam.merge(&c, sync: try Self.copy(b, mb), identity: mc.identity, keys: mc.keys)
        #expect(o.changed && c.envelopes["2"] != nil)
        #expect(try Self.open(try Self.seal("relayed", a, ma), c, mc) == "relayed")
    }

    @Test func adminsArePromotedAndDemotedButNeverAllGone() throws {
        var (a, b, _, ma, mb, mc) = try Self.threeMembers()
        _ = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        #expect(throws: SpaceCryptoError.self) { try PeerTeam.setRole(&b, account: mc.identity.account, admin: true, identity: mb.identity, keys: mb.keys) }
        #expect(throws: SpaceCryptoError.self) { try PeerTeam.setRole(&a, account: ma.identity.account, admin: false, identity: ma.identity, keys: ma.keys) }
        try PeerTeam.setRole(&a, account: mb.identity.account, admin: true, identity: ma.identity, keys: ma.keys)
        _ = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        #expect(try PeerTeam.status(b, identity: mb.identity, keys: mb.keys).admin)
        // The new admin invites, and takes the role back from the first one.
        let md = try PeerTeamTests.mac("Dora", Self.peerD)
        _ = try Self.join(&b, admin: mb, guest: md, name: "Dora")
        try PeerTeam.setRole(&b, account: ma.identity.account, admin: false, identity: mb.identity, keys: mb.keys)
        #expect(try PeerTeam.state(b).admins == [mb.identity.account])
        #expect(throws: SpaceCryptoError.self) { try PeerTeam.setRole(&b, account: mb.identity.account, admin: false, identity: mb.identity, keys: mb.keys) }
    }

    /// Two admins write on the same head: every Mac picks the same winner, whatever the order it sees the copies in.
    @Test func theForkRuleIsTheSameOnBothSides() throws {
        var (a, b, _, ma, mb, mc) = try Self.threeMembers()
        try PeerTeam.setRole(&a, account: mb.identity.account, admin: true, identity: ma.identity, keys: ma.keys)
        _ = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        // Same epoch on both branches: Camille makes Bob an admin, Éloïse too (two different entries).
        var a2 = a, b2 = b
        try PeerTeam.setRole(&a2, account: mc.identity.account, admin: true, identity: ma.identity, keys: ma.keys)
        try PeerTeam.setRole(&b2, account: mc.identity.account, admin: true, identity: mb.identity, keys: mb.keys)
        let x = try PeerTeam.forkChoice(local: a2.entries, incoming: b2.entries, team: a.id, anchor: a.anchor)
        let y = try PeerTeam.forkChoice(local: b2.entries, incoming: a2.entries, team: a.id, anchor: a.anchor)
        guard case let .fork(k1, w1, _) = x, case let .fork(k2, w2, _) = y else { Issue.record("no fork: \(x) \(y)"); return }
        #expect(k1 == k2 && w1 != w2)
    }

    /// A removal beats a role change on the same head (higher epoch). The losing admin signs its change again if
    /// it still applies, and both Macs end up with the same chain.
    @Test func theLoserSignsAgainWhatStillApplies() throws {
        var (a, b, _, ma, mb, mc) = try Self.threeMembers()
        try PeerTeam.setRole(&a, account: mb.identity.account, admin: true, identity: ma.identity, keys: ma.keys)
        _ = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        let md = try PeerTeamTests.mac("Dora", Self.peerD)
        // Camille rotates the key (epoch 2) while Éloïse lets Dora in (epoch 1).
        let st = try PeerTeam.state(a)
        let ring = try PeerTeam.keyring(a, state: st, identity: ma.identity, keys: ma.keys)
        let me = try #require(st.devices[ma.identity.device]?.device)
        let rot = try RegistryWriter(team: a.id, me: me, keys: ma.keys).rotation(state: st, current: try ring.key(1))
        a.entries.append(rot.entry.record(device: ma.identity.device))
        PeerTeam.store(rot.envelopes, epoch: 2, in: &a, me: ma.identity.device)
        _ = try Self.join(&b, admin: mb, guest: md, name: "Dora")

        // Éloïse receives Camille's copy: Camille's branch wins, Dora's arrival is signed again on top of it.
        let o = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        guard case let .fork(_, incomingWins, _) = o.choice else { Issue.record("\(o.choice)"); return }
        #expect(incomingWins && o.rebased == 1 && !o.conflicts.isEmpty && (b.lost ?? []).isEmpty)
        let sb = try PeerTeam.state(b)
        #expect(sb.epoch == 2 && sb.devices[md.identity.device]?.active == true)
        // Dora gets the epoch 2 key from Éloïse's envelopes.
        #expect(try PeerTeam.sync(b, identity: mb.identity).envelopes[md.identity.device]?["2"] != nil)
        // Camille receives Éloïse's copy: it extends hers. Both have the same chain.
        let back = try PeerTeam.merge(&a, sync: try Self.copy(b, mb), identity: ma.identity, keys: ma.keys)
        #expect(back.choice == .incomingExtends && a.entries == b.entries)
        _ = mc
    }

    /// A removed admin who writes on an older head never wins, even with a higher epoch.
    @Test func aRemovedAdminCannotUndoTheirRemoval() throws {
        var (a, b, _, ma, mb, _) = try Self.threeMembers()
        try PeerTeam.setRole(&a, account: mb.identity.account, admin: true, identity: ma.identity, keys: ma.keys)
        _ = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        try PeerTeam.remove(&a, account: mb.identity.account, identity: ma.identity, keys: ma.keys)
        // Éloïse, unaware, rotates twice (epoch 3) and removes Camille.
        for _ in 0..<2 {
            let st = try PeerTeam.state(b)
            let ring = try PeerTeam.keyring(b, state: st, identity: mb.identity, keys: mb.keys)
            let me = try #require(st.devices[mb.identity.device]?.device)
            let rot = try RegistryWriter(team: b.id, me: me, keys: mb.keys).rotation(state: st, current: try ring.key(st.epoch))
            b.entries.append(rot.entry.record(device: mb.identity.device))
            PeerTeam.store(rot.envelopes, epoch: rot.key.epoch, in: &b, me: mb.identity.device)
        }
        try PeerTeam.remove(&b, account: ma.identity.account, identity: mb.identity, keys: mb.keys)
        let o = try PeerTeam.merge(&a, sync: try Self.copy(b, mb), identity: ma.identity, keys: ma.keys)
        guard case let .fork(_, incomingWins, _) = o.choice else { Issue.record("\(o.choice)"); return }
        #expect(!incomingWins && !o.removedMe)
        #expect(try PeerTeam.state(a).devices[mb.identity.device]?.active == false)
        // On Éloïse's side, Camille's copy wins too: she is out.
        let ob = try PeerTeam.merge(&b, sync: try Self.copy(a, ma), identity: mb.identity, keys: mb.keys)
        #expect(ob.removedMe)
    }

    @Test func oldCopiesWithoutTheNewFieldsStillDecode() throws {
        let (a, _, _, _, _, _) = try Self.threeMembers()
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(a)) as! [String: Any]
        json["lost"] = nil
        json["conflicts"] = nil
        let back = try JSONDecoder().decode(PeerLocalTeam.self, from: try JSONSerialization.data(withJSONObject: json))
        #expect(back == a)
    }

    @Test func replayGuard() {
        var g = PeerReplayGuard()
        let now: Int64 = 1_800_000_000_000
        #expect(g.refusal(id: "a", sentAt: now - 3 * 86_400_000, now: now) == nil)
        #expect(g.refusal(id: "a", sentAt: now - 3 * 86_400_000, now: now) != nil)
        #expect(g.refusal(id: "b", sentAt: now + 11 * 60_000, now: now) != nil)
        #expect(g.refusal(id: "c", sentAt: now - 63 * 86_400_000, now: now) != nil)
        #expect(g.refusal(id: "d", sentAt: now + 60_000, now: now) == nil)
        let data = try! JSONEncoder().encode(g)
        var back = try! JSONDecoder().decode(PeerReplayGuard.self, from: data)
        #expect(back.refusal(id: "d", sentAt: now, now: now) != nil)
    }

    @Test func busMessageWire() throws {
        let m = PeerBusMessage(subject: SpaceChannel.directSubject, sealed: Data(#"{"v":2}"#.utf8))
        #expect(PeerBusMessage.decode(try m.encoded()) == m)
        #expect(PeerBusMessage.decode(Data(#"{"v":1,"subject":"msg.autre","sealed":"x"}"#.utf8)) == nil)
    }
}
