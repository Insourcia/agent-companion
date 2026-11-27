@testable import AgtCore
import CryptoKit
import Foundation
import Testing

/// Chiffrement de bout en bout de l'espace : registre signé et chaîné, enveloppes d'époque, contenu d'équipe,
/// messages directs, envois découpés, clé de secours, invitation. Le serveur est simulé et joue parfois le
/// rôle de l'attaquant (entrées glissées, chaîne fabriquée).
@Suite struct EspaceCryptoTests {
    static let team = "e_test"

    struct Mac {
        let account: String
        let keys: DeviceKeys
        let dev: RegistryDevice
        var id: String { dev.id }
        var writer: RegistryWriter { RegistryWriter(team: EspaceCryptoTests.team, me: dev, keys: keys) }
    }

    static func email(_ account: String) -> String { account.dropFirst(2) + "@exemple.fr" }

    static func mac(_ id: String, _ account: String) throws -> Mac {
        let k = try DeviceKeys.generate(preferEnclave: false)
        return Mac(account: account, keys: k, dev: try k.registryDevice(id: id, account: account))
    }

    /// Serveur en mémoire : il enchaîne les entrées comme le vrai (précédent = dernière empreinte) et range les
    /// enveloppes par appareil.
    final class Server {
        var records: [RegistryRecord] = []
        var envelopes: [String: [Int: String]] = [:]
        var head: String { records.last?.empreinte ?? "" }

        func post(_ e: SignedEntry, by device: String) throws {
            guard e.previous == head, e.seq == records.count + 1 else { throw EspaceCryptoError.registry("409") }
            records.append(e.record(device: device))
        }

        func put(_ epoch: Int, _ env: [String: String]) {
            for (d, b) in env { envelopes[d, default: [:]][epoch] = b }
        }

        func state() throws -> TeamState { try TeamState.replay(records, team: EspaceCryptoTests.team) }

        func keyring(for m: Mac, state: TeamState) throws -> TeamKeyring {
            try TeamKeyring(state: state, envelopes: envelopes[m.id] ?? [:], recipientID: m.id, recipient: m.keys)
        }
    }

    /// Équipe créée par Nina, Victor invité et inscrit.
    static func teamWithVictor() throws -> (Server, Mac, Mac, InvitationSecret) {
        let s = Server()
        let nina = try mac("a_nina", "c_nina")
        let created = try nina.writer.creation(email: email(nina.account))
        try s.post(created.entry, by: nina.id)
        s.put(1, created.envelopes)
        let victor = try mac("a_victor", "c_victor")
        let secret = InvitationSecret.generate()
        // Victor prouve qu'il connaît le secret ; Nina vérifie avant d'inscrire.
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
        // Victor rejoue la chaîne et vérifie l'attestation avec son secret, puis épingle la création.
        #expect(st.checkAttestation(invitation: "i_1", secret: secret, device: victor.dev))
        #expect(!st.checkAttestation(invitation: "i_1", secret: .generate(), device: victor.dev))
        _ = try TeamState.replay(s.records, team: Self.team, anchor: st.genesis)

        let kv = try s.keyring(for: victor, state: st)
        let card = try TeamSealed.seal(Data("carte".utf8), usage: "cartes", key: try s.keyring(for: nina, state: st).key(1),
                                       team: Self.team, author: nina.id, keys: nina.keys)
        #expect(try card.open(usage: "cartes", state: st, keyring: kv) == Data("carte".utf8))
        #expect(throws: EspaceCryptoError.self) { try card.open(usage: "kit", state: st, keyring: kv) }
        // Contenu altéré, ou signé par un autre que l'auteur annoncé.
        var bad = card
        bad.dev = victor.id
        #expect(throws: EspaceCryptoError.self) { try bad.open(usage: "cartes", state: st, keyring: kv) }
        // Les noms opaques sont stables pour une époque et ne révèlent rien.
        let k1 = try kv.key(1)
        #expect(TeamSealed.opaqueName("dépôt/branche", key: k1, team: Self.team) == TeamSealed.opaqueName("dépôt/branche", key: k1, team: Self.team))
        #expect(!TeamSealed.opaqueName("dépôt/branche", key: k1, team: Self.team).contains("branche"))
    }

    @Test func removalOpensNewEpochUnreadableByTheLeaver() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let victorRing = try s.keyring(for: victor, state: st)
        // Daté d'une seconde avant le retrait : à la même milliseconde, le contenu serait refusé comme postérieur.
        let old = try TeamSealed.seal(Data("avant".utf8), usage: "cartes", key: try victorRing.key(1), team: Self.team,
                                      author: victor.id, keys: victor.keys, now: nowMs() - 1000)
        let r = try nina.writer.remove(accounts: [victor.account], state: st, current: try s.keyring(for: nina, state: st).key(1))
        #expect(r.envelopes.keys.sorted() == [nina.id])
        try s.post(r.entry, by: nina.id)
        s.put(2, r.envelopes)
        st = try s.state()
        #expect(st.epoch == 2)
        #expect(st.activeDevices.map(\.id) == [nina.id])

        // Nina ouvre l'époque 2 par son enveloppe, et l'époque 1 par la chaîne.
        let rr = try TeamKeyring(state: st, envelopes: [2: s.envelopes[nina.id]![2]!], recipientID: nina.id, recipient: nina.keys)
        #expect(rr.epochs == [1, 2])
        // Ce que Victor a écrit avant son départ reste lisible.
        #expect(try old.open(usage: "cartes", state: st, keyring: rr) == Data("avant".utf8))
        // Victor n'a aucune enveloppe pour l'époque 2.
        #expect(throws: EspaceCryptoError.unknownEpoch(2)) { try s.keyring(for: victor, state: st).key(2) }
        let after = try TeamSealed.seal(Data("après".utf8), usage: "cartes", key: try rr.key(2), team: Self.team,
                                        author: nina.id, keys: nina.keys)
        #expect(throws: EspaceCryptoError.self) { try after.open(usage: "cartes", state: st, keyring: victorRing) }
        // Un contenu daté de l'époque 2 et signé par Victor est refusé : il n'en fait plus partie.
        var forged = after
        forged.dev = victor.id
        forged.s = try victor.keys.sign(TeamSealed.header(team: Self.team, usage: "cartes", epoch: 2, device: victor.id, id: after.id, t: after.t)
            + Data(base64Encoded: after.c)!).base64EncodedString()
        #expect(throws: EspaceCryptoError.self) { try forged.open(usage: "cartes", state: st, keyring: rr) }
    }

    @Test func registryRefusesWhatItDidNotSign() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        let st = try s.state()
        let k1 = try s.keyring(for: nina, state: st).key(1)

        // Le serveur glisse un appareil à lui : son auteur n'est pas au registre.
        let intruder = try Self.mac("a_serveur", "c_serveur")
        var b = RegistryBody(equipe: Self.team, type: .ajout, auteur: intruder.id)
        b.seq = 3; b.precedent = s.head
        b.appareils = [intruder.dev]
        b.adresses = [intruder.account: Self.email(intruder.account)]
        let raw = try b.encoded()
        let fake = SignedEntry(seq: 3, previous: s.head, body: raw, signature: try intruder.keys.sign(raw))
        var recs = s.records + [fake.record(device: intruder.id)]
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(recs, team: Self.team) }

        // Il s'en sert sous le nom de Nina : signature invalide.
        recs = s.records + [SignedEntry(seq: 3, previous: s.head, body: try {
            var c = b; c.auteur = nina.id; return try c.encoded()
        }(), signature: try intruder.keys.sign(raw)).record(device: nina.id)]
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(recs, team: Self.team) }

        // Un membre ajoute l'appareil d'un autre compte : réservé aux admins.
        let other = try Self.mac("a_claire", "c_claire")
        let claire = [other.account: Self.email(other.account)]
        let byVictor = try victor.writer.add([other.dev], emails: claire, state: st, current: k1)
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(s.records + [byVictor.entry.record(device: victor.id)], team: Self.team) }

        // Entrée modifiée après signature, déposant différent de l'auteur.
        let ok = try nina.writer.add([other.dev], emails: claire, state: st, current: k1).entry
        var tampered = ok.record(device: nina.id)
        tampered.entree = Data(String(data: ok.body, encoding: .utf8)!.replacingOccurrences(of: "c_claire", with: "c_nina").utf8).base64EncodedString()
        tampered.empreinte = ""
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(s.records + [tampered], team: Self.team) }
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(s.records + [ok.record(device: victor.id)], team: Self.team) }
        #expect(throws: Never.self) { try TeamState.replay(s.records + [ok.record(device: nina.id)], team: Self.team) }

        // Le dernier admin ne peut pas partir.
        let leave = try nina.writer.remove(accounts: [nina.account], state: st, current: k1)
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(s.records + [leave.entry.record(device: nina.id)], team: Self.team) }
    }

    @Test func fabricatedChainFailsTheInviteeChecks() throws {
        let (s, _, victor, secret) = try Self.teamWithVictor()
        // Le serveur fabrique une équipe à lui, avec un admin à lui, et y inscrit Victor : il n'a pas le secret.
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
        // Et une fois la création épinglée, toute autre chaîne est refusée.
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(fake.records, team: Self.team, anchor: try s.state().genesis) }
    }

    @Test func memberAddsOwnMacAndRolesChange() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let k1 = try s.keyring(for: victor, state: st).key(1)
        let second = try Self.mac("a_victor2", victor.account)
        // L'empreinte ne dépend que des clés : elle sert à reconnaître un Mac à l'œil, plus à l'inscrire.
        #expect(second.dev.fingerprint == RegistryDevice(id: "x", compte: "y", cle_accord: second.dev.cle_accord,
                                                         cle_signature: second.dev.cle_signature).fingerprint)
        #expect(second.dev.fingerprint.count == 19)
        // Un membre inscrit un autre Mac de son compte : l'adresse du compte est déjà au registre.
        let add = try victor.writer.add([second.dev], state: st, current: k1)
        try s.post(add.entry, by: victor.id)
        s.put(1, add.envelopes)
        st = try s.state()
        #expect(try s.keyring(for: second, state: st).epochs == [1])
        #expect(st.devices(ofAccount: victor.account).count == 2)
        // Simple membre, il ne retire pas lui-même ce Mac : un retrait ouvre une époque, et seul un admin en choisit la clé.
        let own = try victor.writer.remove(devices: [second.id], state: st, current: k1)
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(s.records + [own.entry.record(device: victor.id)], team: Self.team) }

        // Victor devient admin, puis retire son second Mac lui-même.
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
        #expect(throws: EspaceCryptoError.self) { try m.open(state: st, me: claire.id, recipient: claire.keys) }
        // Claire se glisse dans les destinataires avec la clé de l'enveloppe de Victor : la signature tombe.
        var widened = m
        widened.dest[claire.id] = m.dest[victor.id]
        #expect(throws: EspaceCryptoError.self) { try widened.open(state: st, me: victor.id, recipient: victor.keys) }
    }

    @Test func chunkedSendDetectsReorderAndTruncation() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        let st = try s.state()
        var data = Data(count: 1_300_000)
        for i in data.indices { data[i] = UInt8(i % 251) }
        let (manifest, chunks) = try DirectSealed.sealChunks(data, chunkSize: 512 << 10, team: Self.team, epoch: 1, author: nina.id,
                                                             keys: nina.keys, recipients: [victor.dev])
        #expect(chunks.count == 3 && manifest.morceaux == 3)
        #expect(try manifest.openChunks(chunks, state: st, me: victor.id, recipient: victor.keys) == data)
        #expect(throws: EspaceCryptoError.self) {
            try manifest.openChunks([chunks[1], chunks[0], chunks[2]], state: st, me: victor.id, recipient: victor.keys)
        }
        #expect(throws: EspaceCryptoError.self) { try manifest.openChunks(Array(chunks.prefix(2)), state: st, me: victor.id, recipient: victor.keys) }
        // Manifeste réécrit pour deux morceaux : la signature tombe.
        var short = manifest
        short.morceaux = 2
        #expect(throws: EspaceCryptoError.self) { try short.openChunks(Array(chunks.prefix(2)), state: st, me: victor.id, recipient: victor.keys) }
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
        #expect(throws: EspaceCryptoError.self) { try TeamKeyring(state: st, recovery: .generate()) }
        // L'entrée part avec ses enveloppes, dans le même dépôt.
        let body = rot.entry.request(epoch: 2, envelopes: rot.envelopes)
        #expect(body["epoque"] as? Int == 2 && (body["enveloppes"] as? [String: String])?.keys.sorted() == [nina.id])
        #expect(rot.entry.request()["enveloppes"] == nil)
        #expect(throws: EspaceCryptoError.self) { try RecoveryKey(text: "SECOURS-ABCD") }

        // Une clé de secours ajoutée plus tard reçoit l'époque courante, puis chaque nouvelle.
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
        #expect(throws: EspaceCryptoError.self) { try InvitationSecret(code: "ABCD-EFGH") }
        let d = try Self.mac("a_x", "c_x").dev
        let other = try Self.mac("a_y", "c_y").dev
        let p = secret.proof(invitation: "i_1", device: d)
        #expect(secret.checkProof(p.uppercased(), invitation: "i_1", device: d))
        #expect(!secret.checkProof(p, invitation: "i_2", device: d))
        #expect(!secret.checkProof(p, invitation: "i_1", device: other))
        // Les mêmes clés présentées sous un autre compte ou un autre identifiant : la preuve ne vaut plus.
        #expect(!secret.checkProof(p, invitation: "i_1", device: RegistryDevice(id: d.id, compte: "c_admin", cle_accord: d.cle_accord,
                                                                               cle_signature: d.cle_signature)))
        #expect(!secret.checkProof(p, invitation: "i_1", device: RegistryDevice(id: "a_z", compte: d.compte, cle_accord: d.cle_accord,
                                                                               cle_signature: d.cle_signature)))
    }

    // MARK: Protocole v2

    /// Le serveur ne peut ni retirer, ni réordonner, ni raccourcir : chaque entrée signe son numéro et la précédente.
    @Test func serverCannotDropReorderOrShortenTheRegistry() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        var st = try s.state()
        let k1 = try s.keyring(for: nina, state: st).key(1)
        try s.post(try nina.writer.setRole(account: victor.account, admin: true, state: st), by: nina.id)
        st = try s.state()
        let r = try nina.writer.remove(accounts: [victor.account], state: st, current: k1)
        try s.post(r.entry, by: nina.id)
        #expect(try s.state().seq == 4)

        // Entrée 3 retirée : la 4 ne suit plus. Renumérotée par le serveur : le numéro signé ne correspond plus.
        var dropped = [s.records[0], s.records[1], s.records[3]]
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(dropped, team: Self.team) }
        dropped[2].seq = 3; dropped[2].precedent = s.records[1].empreinte
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(dropped, team: Self.team) }
        // Entrées 3 et 4 échangées.
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay([s.records[0], s.records[1], s.records[3], s.records[2]], team: Self.team) }

        // Registre servi d'avant le retrait : il se rejoue, mais ne prolonge pas la tête que ce Mac a retenue.
        let full = try s.state()
        let before = try TeamState.replay(Array(s.records.prefix(3)), team: Self.team)
        #expect(full.extends(before.headMark) && full.extends(full.headMark))
        #expect(!before.extends(full.headMark))
        // Autre registre de même longueur : même numéro, autre empreinte.
        #expect(!full.extends(RegistryHead(seq: 4, empreinte: s.records[2].empreinte, epoque: 2)))
        #expect(!full.extends(RegistryHead(seq: 9, empreinte: full.head, epoque: 2)))
    }

    /// Une enveloppe fabriquée par le serveur (ou un membre) pour une clé qu'il a choisie ne passe pas : le registre
    /// a engagé la vraie.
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
        #expect(throws: EspaceCryptoError.unknownEpoch(1)) { try ring.key(1) }
        // Ce que le serveur aurait voulu faire lire à Victor sous sa clé ne s'ouvre donc pas.
        let bait = try TeamSealed.seal(Data("appât".utf8), usage: "kit", key: forged, team: Self.team, author: nina.id, keys: nina.keys)
        #expect(throws: EspaceCryptoError.self) { try bait.open(usage: "kit", state: st, keyring: ring) }

        // Une époque ouverte sans engagement est refusée au rejeu.
        var b = RegistryBody(equipe: Self.team, type: .epoque, auteur: nina.id)
        b.seq = 3; b.precedent = s.head; b.epoque = 2; b.chaine = "AAAA"
        let raw = try b.encoded()
        let bare = SignedEntry(seq: 3, previous: s.head, body: raw, signature: try nina.keys.sign(raw))
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay(s.records + [bare.record(device: nina.id)], team: Self.team) }
    }

    /// Les adresses sont dans le registre : un compte y entre avec la sienne, une seule fois, et les noms courts en
    /// sortent sans rien demander au serveur.
    @Test func addressesLiveInTheRegistry() throws {
        let (s, nina, victor, _) = try Self.teamWithVictor()
        let st = try s.state()
        let k1 = try s.keyring(for: nina, state: st).key(1)
        #expect(st.emails == [nina.account: "nina@exemple.fr", victor.account: "victor@exemple.fr"])
        #expect(st.handles == [nina.account: "nina", victor.account: "victor"])

        let claire = try Self.mac("a_claire", "c_claire")
        func refused(_ emails: [String: String], _ devs: [RegistryDevice]) throws -> Bool {
            var b = RegistryBody(equipe: Self.team, type: .ajout, auteur: nina.id)
            b.seq = 3; b.precedent = s.head; b.appareils = devs
            if !emails.isEmpty { b.adresses = emails }
            let raw = try b.encoded()
            let e = SignedEntry(seq: 3, previous: s.head, body: raw, signature: try nina.keys.sign(raw))
            return (try? TeamState.replay(s.records + [e.record(device: nina.id)], team: Self.team)) == nil
        }
        // Sans adresse, sous l'adresse d'un autre, sous une adresse non normalisée, ou en changeant celle de Victor.
        #expect(try refused([:], [claire.dev]))
        #expect(try refused([claire.account: "victor@exemple.fr"], [claire.dev]))
        #expect(try refused([claire.account: "Claire@Exemple.fr"], [claire.dev]))
        #expect(try refused([claire.account: "cla ire@exemple.fr"], [claire.dev]))
        #expect(try refused([claire.account: "élodie@exemple.fr"], [claire.dev]))
        #expect(EspaceCode.normalizedEmail("  Claire.D@Exemple.FR\n") == "claire.d@exemple.fr")
        #expect(EspaceCode.normalizedEmail("claire|x@exemple.fr") == nil && EspaceCode.normalizedEmail("sans-arobase") == nil)
        #expect(try refused([claire.account: "claire@exemple.fr", victor.account: "autre@exemple.fr"], [claire.dev]))
        #expect(try !refused([claire.account: "claire@exemple.fr"], [claire.dev]))
        // Un identifiant qui décalerait les champs signés.
        #expect(try refused(["c|x": "x@exemple.fr"], [RegistryDevice(id: "a_x", compte: "c|x", cle_accord: claire.dev.cle_accord,
                                                                     cle_signature: claire.dev.cle_signature)]))
        #expect(throws: EspaceCryptoError.self) { try nina.writer.add([claire.dev], state: st, current: k1) }

        // Le nom d'un compte disparaît avec son dernier appareil actif.
        let r = try nina.writer.remove(accounts: [victor.account], state: st, current: k1)
        try s.post(r.entry, by: nina.id)
        #expect(try s.state().handles == [nina.account: "nina"])
    }

    /// Une équipe d'avant le protocole v2 ne se relit pas.
    @Test func olderRegistryIsNotRead() throws {
        let nina = try Self.mac("a_nina", "c_nina")
        let c = try nina.writer.creation(email: Self.email(nina.account))
        var body = try #require(try JSONSerialization.jsonObject(with: c.entry.body) as? [String: Any])
        body["v"] = 1
        let raw = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        let old = SignedEntry(seq: 1, previous: "", body: raw, signature: try nina.keys.sign(raw))
        #expect(throws: EspaceCryptoError.self) { try TeamState.replay([old.record(device: nina.id)], team: Self.team) }
    }

    /// Un appareil retiré garde les clés des époques qu'il a connues : ce qu'il signe après son retrait est refusé.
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
        #expect(throws: EspaceCryptoError.self) { try after.open(usage: "messages", state: st, keyring: ring) }
        // L'heure et l'identifiant sont signés : les réécrire fait tomber la signature.
        var redated = after
        redated.t = removedOn - 60_000
        #expect(throws: EspaceCryptoError.self) { try redated.open(usage: "messages", state: st, keyring: ring) }
        var renamed = before
        renamed.id = EspaceCode.randomID()
        #expect(throws: EspaceCryptoError.self) { try renamed.open(usage: "messages", state: st, keyring: ring) }
    }

    /// Un message republié est reconnu : même identifiant sous un autre numéro de flux, heure qui ne colle plus, ou
    /// flux qui recule.
    @Test func replayedMessagesAreRefused() {
        var g = EspaceReplayGuard()
        let t0: Int64 = 1_800_000_000_000, minute: Int64 = 60_000
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 2000, seq: 10) == nil)
        // Lecteur relancé : le même numéro relu passe ; le même message republié sous un autre numéro, non.
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 2000, seq: 10) == nil)
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + minute, seq: 11) != nil)
        #expect(g.refusal(id: "b", sentAt: t0 + minute, streamAt: t0 + minute, seq: 12) == nil)
        // Republié une heure plus tard : son heure signée ne colle plus à celle du flux.
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 60 * minute, seq: 13) != nil)
        #expect(g.refusal(id: "c", sentAt: t0 + 60 * minute, streamAt: t0 + 60 * minute, seq: 14) == nil)
        // Le serveur antidate le flux pour faire coller l'heure : le flux recule.
        #expect(g.refusal(id: "a", sentAt: t0, streamAt: t0 + 2000, seq: 15) != nil)
        #expect(g.refusal(id: "d", sentAt: t0 + 20 * minute, streamAt: t0 + 20 * minute, seq: 16) != nil)
        // Les identifiants sortis de la fenêtre ne sont plus gardés ; l'état se relit d'un lancement à l'autre.
        #expect(g.seen.keys.sorted() == ["c"])
        let back = try? JSONDecoder().decode(EspaceReplayGuard.self, from: JSONEncoder().encode(g))
        #expect(back == g)
    }

    /// Les clés de l'appareil, Secure Enclave si le binaire y a droit, ouvrent les enveloppes qui leur sont adressées.
    @Test func deviceKeysOpenTheirEnvelopes() throws {
        let k = try DeviceKeys.generate()
        let dev = try k.registryDevice(id: "a_moi", account: "c_moi")
        let key = EpochKey.generate(epoch: 4)
        let env = try key.envelope(team: Self.team, for: dev)
        #expect(try EpochKey.open(env, team: Self.team, epoch: 4, recipientID: "a_moi", with: k).raw == key.raw)
        // Une enveloppe ne s'ouvre pas pour une autre époque ni un autre appareil.
        #expect(throws: EspaceCryptoError.self) { try EpochKey.open(env, team: Self.team, epoch: 5, recipientID: "a_moi", with: k) }
        #expect(throws: EspaceCryptoError.self) { try EpochKey.open(env, team: Self.team, epoch: 4, recipientID: "a_autre", with: k) }
        let sig = try k.sign(Data("x".utf8))
        #expect(verifySignature(sig, of: Data("x".utf8), by: dev))
        #expect(!verifySignature(sig, of: Data("y".utf8), by: dev))
    }
}
