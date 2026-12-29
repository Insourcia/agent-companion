@testable import AgtCore
import CryptoKit
import Foundation
import Testing

/// Space end-to-end encryption: signed, chained registry, epoch envelopes, team content, direct messages,
/// chunked uploads, recovery key, invitation. The server is simulated and sometimes plays the attacker
/// (slipped-in entries, forged chain).
@Suite struct SpaceCryptoTests {
    static let team = "e_test"

    struct Mac {
        let account: String
        let keys: DeviceKeys
        let dev: RegistryDevice
        var id: String { dev.id }
        var writer: RegistryWriter { RegistryWriter(team: SpaceCryptoTests.team, me: dev, keys: keys) }
    }

    static func email(_ account: String) -> String { account.dropFirst(2) + "@exemple.fr" }

    static func mac(_ id: String, _ account: String) throws -> Mac {
        let k = try DeviceKeys.generate(preferEnclave: false)
        return Mac(account: account, keys: k, dev: try k.registryDevice(id: id, account: account))
    }

    /// In-memory server: chains entries like the real one (previous = last fingerprint) and stores envelopes
    /// per device.
    final class Server {
        var records: [RegistryRecord] = []
        var envelopes: [String: [Int: String]] = [:]
        var head: String { records.last?.fingerprint ?? "" }

        func post(_ e: SignedEntry, by device: String) throws {
            guard e.previous == head, e.seq == records.count + 1 else { throw SpaceCryptoError.registry("409") }
            records.append(e.record(device: device))
        }

        func put(_ epoch: Int, _ env: [String: String]) {
            for (d, b) in env { envelopes[d, default: [:]][epoch] = b }
        }

        func state() throws -> TeamState { try TeamState.replay(records, team: SpaceCryptoTests.team) }

        func keyring(for m: Mac, state: TeamState) throws -> TeamKeyring {
            try TeamKeyring(state: state, envelopes: envelopes[m.id] ?? [:], recipientID: m.id, recipient: m.keys)
        }
    }

    /// Team created by Nina, Victor invited and enrolled.
    static func teamWithVictor() throws -> (Server, Mac, Mac, InvitationSecret) {
        let s = Server()
        let nina = try mac("a_nina", "c_nina")
        let created = try nina.writer.creation(email: email(nina.account))
        try s.post(created.entry, by: nina.id)
        s.put(1, created.envelopes)
        let victor = try mac("a_victor", "c_victor")
        let secret = InvitationSecret.generate()
        // Victor proves he knows the secret; Nina verifies before enrolling him.
        let proof = secret.proof(invitation: "i_1", device: victor.dev)
        #expect(secret.checkProof(proof, invitation: "i_1", device: victor.dev))
        let st = try s.state()
        let add = try nina.writer.add([victor.dev], emails: [victor.account: email(victor.account)], state: st,
                                        current: try s.keyring(for: nina, state: st).key(1), invitation: ("i_1", secret))
        try s.post(add.entry, by: nina.id)
        s.put(1, add.envelopes)
        return (s, nina, victor, secret)
    }

    @Test func creationInvitationAndTeamContent() throws {
        let (s, nina, victor, secret) = try Self.teamWithVictor()
        let st = try s.state()
        #expect(st.epoch == 1)
        #expect(st.activeDevices.map(\.id) == ["a_nina", "a_victor"])
        #expect(st.isAdmin(device: nina.id) && !st.isAdmin(device: victor.id))
        // Victor replays the chain and verifies the attestation with his secret, then pins the creation.
        #expect(st.checkAttestation(invitation: "i_1", secret: secret, device: victor.dev))
        #expect(!st.checkAttestation(invitation: "i_1", secret: .generate(), device: victor.dev))
        _ = try TeamState.replay(s.records, team: Self.team, anchor: st.genesis)

        let kv = try s.keyring(for: victor, state: st)
        let card = try TeamSealed.seal(Data("carte".utf8), usage: "cartes", key: try s.keyring(for: nina, state: st).key(1),
                                       team: Self.team, author: nina.id, keys: nina.keys)
        #expect(try card.open(usage: "cartes", state: st, keyring: kv) == Data("carte".utf8))
        #expect(throws: SpaceCryptoError.self) { try card.open(usage: "kit", state: st, keyring: kv) }
        // Tampered content, or signed by someone other than the stated author.
        var bad = card
        bad.dev = victor.id
        #expect(throws: SpaceCryptoError.self) { try bad.open(usage: "cartes", state: st, keyring: kv) }
        // Opaque names are stable within an epoch and reveal nothing.
        let k1 = try kv.key(1)
        #expect(TeamSealed.opaqueName("dépôt/branche", key: k1, team: Self.team) == TeamSealed.opaqueName("dépôt/branche", key: k1, team: Self.team))
        #expect(!TeamSealed.opaqueName("dépôt/branche", key: k1, team: Self.team).contains("branche"))
    }

    @Test func removalOpensNewEpochUnreadableByTheLeaver() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let victorRing = try s.keyring(for: victor, state: st)
        // Dated one second before the removal: at the same millisecond, the content would be rejected as later.
        let old = try TeamSealed.seal(Data("avant".utf8), usage: "cartes", key: try victorRing.key(1), team: Self.team,
                                      author: victor.id, keys: victor.keys, now: nowMs() - 1000)
        let r = try nina.writer.remove(accounts: [victor.account], state: st, current: try s.keyring(for: nina, state: st).key(1))
        #expect(r.envelopes.keys.sorted() == [nina.id])
        try s.post(r.entry, by: nina.id)
        s.put(2, r.envelopes)
        st = try s.state()
        #expect(st.epoch == 2)
        #expect(st.activeDevices.map(\.id) == [nina.id])

        // Nina opens epoch 2 through her envelope, and epoch 1 through the chain.
        let rr = try TeamKeyring(state: st, envelopes: [2: s.envelopes[nina.id]![2]!], recipientID: nina.id, recipient: nina.keys)
        #expect(rr.epochs == [1, 2])
        // What Victor wrote before leaving stays readable.
        #expect(try old.open(usage: "cartes", state: st, keyring: rr) == Data("avant".utf8))
        // Victor has no envelope for epoch 2.
        #expect(throws: SpaceCryptoError.unknownEpoch(2)) { try s.keyring(for: victor, state: st).key(2) }
        let after = try TeamSealed.seal(Data("après".utf8), usage: "cartes", key: try rr.key(2), team: Self.team,
                                        author: nina.id, keys: nina.keys)
        #expect(throws: SpaceCryptoError.self) { try after.open(usage: "cartes", state: st, keyring: victorRing) }
        // Content dated in epoch 2 and signed by Victor is rejected: he is no longer part of it.
        var forged = after
        forged.dev = victor.id
        forged.s = try victor.keys.sign(TeamSealed.header(team: Self.team, usage: "cartes", epoch: 2, device: victor.id, id: after.id, t: after.t)
            + Data(base64Encoded: after.c)!).base64EncodedString()
        #expect(throws: SpaceCryptoError.self) { try forged.open(usage: "cartes", state: st, keyring: rr) }
    }

    @Test func registryRefusesWhatItDidNotSign() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        let st = try s.state()
        let k1 = try s.keyring(for: nina, state: st).key(1)

        // The server slips in a device of its own: its author is not in the registry.
        let intruder = try Self.mac("a_serveur", "c_serveur")
        var b = RegistryBody(team: Self.team, type: .addition, author: intruder.id)
        b.seq = 3; b.previous = s.head
        b.devices = [intruder.dev]
        b.addresses = [intruder.account: Self.email(intruder.account)]
        let raw = try b.encoded()
        let fake = SignedEntry(seq: 3, previous: s.head, body: raw, signature: try intruder.keys.sign(raw))
        var recs = s.records + [fake.record(device: intruder.id)]
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(recs, team: Self.team) }

        // It uses it under Nina's name: invalid signature.
        recs = s.records + [SignedEntry(seq: 3, previous: s.head, body: try {
            var c = b; c.author = nina.id; return try c.encoded()
        }(), signature: try intruder.keys.sign(raw)).record(device: nina.id)]
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(recs, team: Self.team) }

        // A member adds another account's device: admins only.
        let other = try Self.mac("a_claire", "c_claire")
        let claire = [other.account: Self.email(other.account)]
        let byVictor = try victor.writer.add([other.dev], emails: claire, state: st, current: k1)
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(s.records + [byVictor.entry.record(device: victor.id)], team: Self.team) }

        // Entry modified after signing, submitter different from the author.
        let ok = try nina.writer.add([other.dev], emails: claire, state: st, current: k1).entry
        var tampered = ok.record(device: nina.id)
        tampered.entry = Data(String(data: ok.body, encoding: .utf8)!.replacingOccurrences(of: "c_claire", with: "c_nina").utf8).base64EncodedString()
        tampered.fingerprint = ""
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(s.records + [tampered], team: Self.team) }
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(s.records + [ok.record(device: victor.id)], team: Self.team) }
        #expect(throws: Never.self) { try TeamState.replay(s.records + [ok.record(device: nina.id)], team: Self.team) }

        // The last admin cannot leave.
        let leave = try nina.writer.remove(accounts: [nina.account], state: st, current: k1)
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(s.records + [leave.entry.record(device: nina.id)], team: Self.team) }
    }

    @Test func fabricatedChainFailsTheInviteeChecks() throws {
        let (s, _, victor, secret) = try Self.teamWithVictor()
        // The server forges a team of its own, with its own admin, and enrolls Victor: it lacks the secret.
        let fake = Server()
        let mallory = try Self.mac("a_mallory", "c_mallory")
        let c = try mallory.writer.creation(email: Self.email(mallory.account))
        try fake.post(c.entry, by: mallory.id)
        let st = try fake.state()
        let add = try mallory.writer.add([victor.dev], emails: [victor.account: Self.email(victor.account)], state: st, current: c.key,
                                         invitation: ("i_1", .generate()))
        try fake.post(add.entry, by: mallory.id)
        let forged = try fake.state()
        #expect(!forged.checkAttestation(invitation: "i_1", secret: secret, device: victor.dev))
        // And once the creation is pinned, any other chain is rejected.
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(fake.records, team: Self.team, anchor: try s.state().genesis) }
    }

    @Test func memberAddsOwnMacAndRolesChange() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let k1 = try s.keyring(for: victor, state: st).key(1)
        let second = try Self.mac("a_victor2", victor.account)
        // The fingerprint depends only on the keys: it is for recognizing a Mac by eye, no longer for enrolling it.
        #expect(second.dev.fingerprint == RegistryDevice(id: "x", account: "y", agreement_key: second.dev.agreement_key,
                                                         signing_key: second.dev.signing_key).fingerprint)
        #expect(second.dev.fingerprint.count == 19)
        // A member enrolls another Mac of their account: the account address is already in the registry.
        let add = try victor.writer.add([second.dev], state: st, current: k1)
        try s.post(add.entry, by: victor.id)
        s.put(1, add.envelopes)
        st = try s.state()
        #expect(try s.keyring(for: second, state: st).epochs == [1])
        #expect(st.devices(ofAccount: victor.account).count == 2)
        // As a plain member, he does not remove this Mac himself: a removal opens an epoch, and only an admin picks its key.
        let own = try victor.writer.remove(devices: [second.id], state: st, current: k1)
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(s.records + [own.entry.record(device: victor.id)], team: Self.team) }

        // Victor becomes admin, then removes his second Mac himself.
        try s.post(try nina.writer.setRole(account: victor.account, admin: true, state: st), by: nina.id)
        st = try s.state()
        #expect(st.isAdmin(device: victor.id))
        let r = try victor.writer.remove(devices: [second.id], state: st, current: k1)
        try s.post(r.entry, by: victor.id)
        st = try s.state()
        #expect(st.epoch == 2 && st.devices[second.id]?.removedAt == 2)
        // Rotation simple.
        let rot = try nina.writer.rotation(state: st, current: try TeamKeyring(state: st, envelopes: [2: r.envelopes[nina.id]!],
                                                                               recipientID: nina.id, recipient: nina.keys).key(2))
        try s.post(rot.entry, by: nina.id)
        #expect(try s.state().epoch == 3)
    }

    @Test func directMessagesReachOnlyTheirRecipients() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let claire = try Self.mac("a_claire", "c_claire")
        let add = try nina.writer.add([claire.dev], emails: [claire.account: Self.email(claire.account)], state: st,
                                        current: try s.keyring(for: nina, state: st).key(1))
        try s.post(add.entry, by: nina.id)
        st = try s.state()

        let m = try DirectSealed.seal(Data("pour Victor".utf8), team: Self.team, epoch: st.epoch, author: nina.id, keys: nina.keys,
                                      recipients: [victor.dev, nina.dev])
        #expect(try m.open(state: st, me: victor.id, recipient: victor.keys) == Data("pour Victor".utf8))
        #expect(try m.open(state: st, me: nina.id, recipient: nina.keys) == Data("pour Victor".utf8))
        #expect(throws: SpaceCryptoError.self) { try m.open(state: st, me: claire.id, recipient: claire.keys) }
        // Claire slips into the recipients with the key from Victor's envelope: the signature breaks.
        var widened = m
        widened.dest[claire.id] = m.dest[victor.id]
        #expect(throws: SpaceCryptoError.self) { try widened.open(state: st, me: victor.id, recipient: victor.keys) }
    }

    @Test func chunkedSendDetectsReorderAndTruncation() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        let st = try s.state()
        var data = Data(count: 1_300_000)
        for i in data.indices { data[i] = UInt8(i % 251) }
        let (manifest, chunks) = try DirectSealed.sealChunks(data, chunkSize: 512 << 10, team: Self.team, epoch: 1, author: nina.id,
                                                             keys: nina.keys, recipients: [victor.dev])
        #expect(chunks.count == 3 && manifest.chunks == 3)
        #expect(try manifest.openChunks(chunks, state: st, me: victor.id, recipient: victor.keys) == data)
        #expect(throws: SpaceCryptoError.self) {
            try manifest.openChunks([chunks[1], chunks[0], chunks[2]], state: st, me: victor.id, recipient: victor.keys)
        }
        #expect(throws: SpaceCryptoError.self) { try manifest.openChunks(Array(chunks.prefix(2)), state: st, me: victor.id, recipient: victor.keys) }
        // Manifest rewritten for two chunks: the signature breaks.
        var short = manifest
        short.chunks = 2
        #expect(throws: SpaceCryptoError.self) { try short.openChunks(Array(chunks.prefix(2)), state: st, me: victor.id, recipient: victor.keys) }
    }

    @Test func recoveryKeyOpensEveryEpoch() throws {
        let s = Server()
        let nina = try Self.mac("a_nina", "c_nina")
        let recovery = RecoveryKey.generate()
        let c = try nina.writer.creation(email: Self.email(nina.account), recovery: recovery)
        try s.post(c.entry, by: nina.id)
        var st = try s.state()
        let rot = try nina.writer.rotation(state: st, current: c.key)
        try s.post(rot.entry, by: nina.id)
        st = try s.state()
        #expect(st.recoveryEnvelopes.keys.sorted() == [1, 2])

        let back = try RecoveryKey(text: recovery.text.lowercased())
        #expect(back.publicKey == recovery.publicKey)
        let ring = try TeamKeyring(state: st, recovery: back)
        #expect(ring.epochs == [1, 2])
        #expect(try ring.key(2).raw == rot.key.raw && ring.key(1).raw == c.key.raw)
        #expect(throws: SpaceCryptoError.self) { try TeamKeyring(state: st, recovery: .generate()) }
        // The entry goes out with its envelopes, in the same submission.
        let body = rot.entry.request(epoch: 2, envelopes: rot.envelopes)
        #expect(body["epoque"] as? Int == 2 && (body["enveloppes"] as? [String: String])?.keys.sorted() == [nina.id])
        #expect(rot.entry.request()["enveloppes"] == nil)
        #expect(throws: SpaceCryptoError.self) { try RecoveryKey(text: "SECOURS-ABCD") }

        // A recovery key added later receives the current epoch, then each new one.
        let s2 = Server()
        let c2 = try nina.writer.creation(email: Self.email(nina.account))
        try s2.post(c2.entry, by: nina.id)
        try s2.post(try nina.writer.setRecovery(recovery, state: try s2.state(), current: c2.key), by: nina.id)
        #expect(try TeamKeyring(state: try s2.state(), recovery: recovery).epochs == [1])
        let st2 = try s2.state()
        let rot2 = try nina.writer.rotation(state: st2, current: c2.key)
        try s2.post(rot2.entry, by: nina.id)
        #expect(try TeamKeyring(state: try s2.state(), recovery: recovery).epochs == [1, 2])
    }

    @Test func invitationCodeRoundTrip() throws {
        let secret = InvitationSecret.generate()
        #expect(secret.code.filter { $0 != "-" }.count == 26)
        #expect(try InvitationSecret(code: secret.code) == secret)
        #expect(try InvitationSecret(code: secret.code.lowercased().replacingOccurrences(of: "-", with: " ")) == secret)
        #expect(secret.serverDigest.count == 64)
        #expect(throws: SpaceCryptoError.self) { try InvitationSecret(code: "ABCD-EFGH") }
        let d = try Self.mac("a_x", "c_x").dev
        let other = try Self.mac("a_y", "c_y").dev
        let p = secret.proof(invitation: "i_1", device: d)
        #expect(secret.checkProof(p.uppercased(), invitation: "i_1", device: d))
        #expect(!secret.checkProof(p, invitation: "i_2", device: d))
        #expect(!secret.checkProof(p, invitation: "i_1", device: other))
        // The same keys presented under another account or another identifier: the proof no longer holds.
        #expect(!secret.checkProof(p, invitation: "i_1", device: RegistryDevice(id: d.id, account: "c_admin", agreement_key: d.agreement_key,
                                                                               signing_key: d.signing_key)))
        #expect(!secret.checkProof(p, invitation: "i_1", device: RegistryDevice(id: "a_z", account: d.account, agreement_key: d.agreement_key,
                                                                               signing_key: d.signing_key)))
    }

    // MARK: Protocole v2

    /// The server can neither remove, reorder nor truncate: each entry signs its number and the previous one.
    @Test func serverCannotDropReorderOrShortenTheRegistry() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let k1 = try s.keyring(for: nina, state: st).key(1)
        try s.post(try nina.writer.setRole(account: victor.account, admin: true, state: st), by: nina.id)
        st = try s.state()
        let r = try nina.writer.remove(accounts: [victor.account], state: st, current: k1)
        try s.post(r.entry, by: nina.id)
        #expect(try s.state().seq == 4)

        // Entry 3 removed: 4 no longer follows. Renumbered by the server: the signed number no longer matches.
        var dropped = [s.records[0], s.records[1], s.records[3]]
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(dropped, team: Self.team) }
        dropped[2].seq = 3; dropped[2].previous = s.records[1].fingerprint
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(dropped, team: Self.team) }
        // Entries 3 and 4 swapped.
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay([s.records[0], s.records[1], s.records[3], s.records[2]], team: Self.team) }

        // Registry served from before the removal: it replays, but does not extend the head this Mac has kept.
        let full = try s.state()
        let before = try TeamState.replay(Array(s.records.prefix(3)), team: Self.team)
        #expect(full.extends(before.headMark) && full.extends(full.headMark))
        #expect(!before.extends(full.headMark))
        // Another registry of the same length: same number, different fingerprint.
        #expect(!full.extends(RegistryHead(seq: 4, fingerprint: s.records[2].fingerprint, epoch: 2)))
        #expect(!full.extends(RegistryHead(seq: 9, fingerprint: full.head, epoch: 2)))
    }

    /// An envelope forged by the server (or a member) for a key of its choosing does not pass: the registry
    /// committed to the real one.
    @Test func substitutedEnvelopeIsRefused() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        let st = try s.state()
        let real = try s.keyring(for: nina, state: st).key(1)
        #expect(st.commitments[1] == real.commitment(team: Self.team))
        #expect(EpochKey.generate(epoch: 1).commitment(team: Self.team) != st.commitments[1])
        #expect(real.commitment(team: "e_autre") != st.commitments[1])

        let forged = EpochKey.generate(epoch: 1)
        s.put(1, [victor.id: try forged.envelope(team: Self.team, for: victor.dev)])
        let ring = try s.keyring(for: victor, state: st)
        #expect(ring.refused == [1] && ring.epochs.isEmpty)
        #expect(throws: SpaceCryptoError.unknownEpoch(1)) { try ring.key(1) }
        // So what the server wanted Victor to read under its key does not open.
        let bait = try TeamSealed.seal(Data("appât".utf8), usage: "kit", key: forged, team: Self.team, author: nina.id, keys: nina.keys)
        #expect(throws: SpaceCryptoError.self) { try bait.open(usage: "kit", state: st, keyring: ring) }

        // An epoch opened without a commitment is rejected on replay.
        var b = RegistryBody(team: Self.team, type: .epoch, author: nina.id)
        b.seq = 3; b.previous = s.head; b.epoch = 2; b.chain = "AAAA"
        let raw = try b.encoded()
        let bare = SignedEntry(seq: 3, previous: s.head, body: raw, signature: try nina.keys.sign(raw))
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay(s.records + [bare.record(device: nina.id)], team: Self.team) }
    }

    /// Addresses live in the registry: an account joins with its own, only once, and short names are derived
    /// from them without asking the server anything.
    @Test func addressesLiveInTheRegistry() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        let st = try s.state()
        let k1 = try s.keyring(for: nina, state: st).key(1)
        #expect(st.emails == [nina.account: "nina@exemple.fr", victor.account: "victor@exemple.fr"])
        #expect(st.handles == [nina.account: "nina", victor.account: "victor"])

        let claire = try Self.mac("a_claire", "c_claire")
        func refused(_ emails: [String: String], _ devs: [RegistryDevice]) throws -> Bool {
            var b = RegistryBody(team: Self.team, type: .addition, author: nina.id)
            b.seq = 3; b.previous = s.head; b.devices = devs
            if !emails.isEmpty { b.addresses = emails }
            let raw = try b.encoded()
            let e = SignedEntry(seq: 3, previous: s.head, body: raw, signature: try nina.keys.sign(raw))
            return (try? TeamState.replay(s.records + [e.record(device: nina.id)], team: Self.team)) == nil
        }
        // Without an address, under someone else's address, under a non-normalized address, or changing Victor's.
        #expect(try refused([:], [claire.dev]))
        #expect(try refused([claire.account: "victor@exemple.fr"], [claire.dev]))
        #expect(try refused([claire.account: "Claire@Exemple.fr"], [claire.dev]))
        #expect(try refused([claire.account: "cla ire@exemple.fr"], [claire.dev]))
        #expect(try refused([claire.account: "élodie@exemple.fr"], [claire.dev]))
        #expect(SpaceCode.normalizedEmail("  Claire.D@Exemple.FR\n") == "claire.d@exemple.fr")
        #expect(SpaceCode.normalizedEmail("claire|x@exemple.fr") == nil && SpaceCode.normalizedEmail("sans-arobase") == nil)
        #expect(try refused([claire.account: "claire@exemple.fr", victor.account: "autre@exemple.fr"], [claire.dev]))
        #expect(try !refused([claire.account: "claire@exemple.fr"], [claire.dev]))
        // An identifier that would shift the signed fields.
        #expect(try refused(["c|x": "x@exemple.fr"], [RegistryDevice(id: "a_x", account: "c|x", agreement_key: claire.dev.agreement_key,
                                                                     signing_key: claire.dev.signing_key)]))
        #expect(throws: SpaceCryptoError.self) { try nina.writer.add([claire.dev], state: st, current: k1) }

        // An account's name disappears with its last active device.
        let r = try nina.writer.remove(accounts: [victor.account], state: st, current: k1)
        try s.post(r.entry, by: nina.id)
        #expect(try s.state().handles == [nina.account: "nina"])
    }

    /// A team from before protocol v2 cannot be read back.
    @Test func olderRegistryIsNotRead() throws {
        let nina = try Self.mac("a_nina", "c_nina")
        let c = try nina.writer.creation(email: Self.email(nina.account))
        var body = try #require(try JSONSerialization.jsonObject(with: c.entry.body) as? [String: Any])
        body["v"] = 1
        let raw = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        let old = SignedEntry(seq: 1, previous: "", body: raw, signature: try nina.keys.sign(raw))
        #expect(throws: SpaceCryptoError.self) { try TeamState.replay([old.record(device: nina.id)], team: Self.team) }
    }

    /// A removed device keeps the keys of the epochs it knew: what it signs after its removal is rejected.
    @Test func removedDeviceCannotSignAfterItsRemoval() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let k1 = try s.keyring(for: victor, state: st).key(1)
        let r = try nina.writer.remove(accounts: [victor.account], state: st, current: k1)
        try s.post(r.entry, by: nina.id)
        s.put(2, r.envelopes)
        st = try s.state()
        let ring = try s.keyring(for: nina, state: st)
        let removedOn = try #require(st.devices[victor.id]?.removedOn)

        let before = try TeamSealed.seal(Data("avant".utf8), usage: "messages", key: k1, team: Self.team, author: victor.id, keys: victor.keys,
                                         now: removedOn - 60_000)
        #expect(try before.open(usage: "messages", state: st, keyring: ring) == Data("avant".utf8))
        let after = try TeamSealed.seal(Data("après".utf8), usage: "messages", key: k1, team: Self.team, author: victor.id, keys: victor.keys,
                                        now: removedOn + 1)
        #expect(throws: SpaceCryptoError.self) { try after.open(usage: "messages", state: st, keyring: ring) }
        // The time and identifier are signed: rewriting them breaks the signature.
        var redated = after
        redated.t = removedOn - 60_000
        #expect(throws: SpaceCryptoError.self) { try redated.open(usage: "messages", state: st, keyring: ring) }
        var renamed = before
        renamed.id = SpaceCode.randomID()
        #expect(throws: SpaceCryptoError.self) { try renamed.open(usage: "messages", state: st, keyring: ring) }
    }

    /// A republished message is detected: same identifier under another stream sequence, a time that no longer
    /// matches, or a stream that goes backwards.
    @Test func replayedMessagesAreRefused() {
        var g = SpaceReplayGuard()
        let t0: Int64 = 1_800_000_000_000, minute: Int64 = 60_000
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 2000, seq: 10) == nil)
        // Reader restarted: the same sequence read again passes; the same message republished under another one does not.
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 2000, seq: 10) == nil)
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + minute, seq: 11) != nil)
        #expect(g.refusal(id: "b", sentAt: t0 + minute, streamAt: t0 + minute, seq: 12) == nil)
        // Republished an hour later: its signed time no longer matches the stream's.
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 60 * minute, seq: 13) != nil)
        #expect(g.refusal(id: "c", sentAt: t0 + 60 * minute, streamAt: t0 + 60 * minute, seq: 14) == nil)
        // The server backdates the stream to make the time match: the stream goes backwards.
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 2000, seq: 15) != nil)
        #expect(g.refusal(id: "d", sentAt: t0 + 20 * minute, streamAt: t0 + 20 * minute, seq: 16) != nil)
        // Identifiers that left the window are no longer kept; the state is reloaded from one launch to the next.
        #expect(g.seen.keys.sorted() == ["c"])
        let back = try? JSONDecoder().decode(SpaceReplayGuard.self, from: JSONEncoder().encode(g))
        #expect(back == g)
    }

    /// The device keys, in the Secure Enclave if the binary is entitled to it, open the envelopes addressed to them.
    @Test func deviceKeysOpenTheirEnvelopes() throws {
        let k = try DeviceKeys.generate()
        let dev = try k.registryDevice(id: "a_moi", account: "c_moi")
        let key = EpochKey.generate(epoch: 4)
        let env = try key.envelope(team: Self.team, for: dev)
        #expect(try EpochKey.open(env, team: Self.team, epoch: 4, recipientID: "a_moi", with: k).raw == key.raw)
        // An envelope does not open for another epoch or another device.
        #expect(throws: SpaceCryptoError.self) { try EpochKey.open(env, team: Self.team, epoch: 5, recipientID: "a_moi", with: k) }
        #expect(throws: SpaceCryptoError.self) { try EpochKey.open(env, team: Self.team, epoch: 4, recipientID: "a_autre", with: k) }
        let sig = try k.sign(Data("x".utf8))
        #expect(verifySignature(sig, of: Data("x".utf8), by: dev))
        #expect(!verifySignature(sig, of: Data("y".utf8), by: dev))
    }
}
