@testable import AgtCore
import Foundation
import Testing

/// Un registre réel au protocole v2 (création avec clé de secours, ajouts, retrait qui ouvre l'époque 2), rejoué
/// par l'app, avec ce qu'un membre resté lit des messages de part et d'autre du retrait. Le registre et la règle des
/// adresses sont aussi les vecteurs du serveur (Go, `server/agco-comptes`), qui doit les lire exactement comme l'app.
/// Toutes les clés sont jetables.
///
/// `AGCO_VECTEURS=<chemin>` écrit le fichier (server/agco-comptes/testdata/vecteurs.json) ; sans la variable, le test
/// vérifie seulement que le scénario se rejoue côté app.
@Suite struct EspaceVectorsTests {
    static let team = "e_vecteurs"

    @Test func registryAndMessagesAcrossARemoval() throws {
        let admin = try DeviceKeys.generate(preferEnclave: false), nina = try DeviceKeys.generate(preferEnclave: false)
        let victor = try DeviceKeys.generate(preferEnclave: false)
        let adminDev = try admin.registryDevice(id: "a_admin", account: "c_camille")
        let ninaDev = try nina.registryDevice(id: "a_nina", account: "c_nina")
        let victorDev = try victor.registryDevice(id: "a_victor", account: "c_victor")
        let w = RegistryWriter(team: Self.team, me: adminDev, keys: admin)

        var records: [RegistryRecord] = []
        func push(_ e: SignedEntry, _ dev: String) throws -> TeamState {
            records.append(e.record(device: dev))
            return try TeamState.replay(records, team: Self.team)
        }
        let c = try w.creation(email: "camille.d@exemple.fr", recovery: RecoveryKey.generate())
        var st = try push(c.entry, adminDev.id)
        let k1 = c.key
        st = try push(try w.add([victorDev], emails: ["c_victor": "victor@exemple.fr"], state: st, current: k1).entry, adminDev.id)
        st = try push(try w.add([ninaDev], emails: ["c_nina": "nina@exemple.fr"], state: st, current: k1).entry, adminDev.id)
        #expect(st.handles == ["c_camille": "camille-d", "c_victor": "victor", "c_nina": "nina"])

        // Heures signées : avant le retrait de Victor pour l'époque 1, après pour l'époque 2.
        let t0 = TeamSealed.nowMsForVectors() - 120_000
        let m1 = try seal("2026-11-24 10:12 camille-d@agent-companion#300852b3>all: Bonjour l'équipe, déploiement à 14 h.", k1, adminDev.id, admin, t0)

        // Victor part : l'époque 2 ne s'enveloppe que pour les restants ; Nina remonte l'époque 1 par la chaîne.
        let r = try w.remove(accounts: ["c_victor"], state: st, current: k1)
        st = try push(r.entry, adminDev.id)
        let k2 = r.key
        #expect(st.epoch == 2 && r.envelopes["a_nina"] != nil && r.envelopes["a_victor"] == nil)
        let removedOn = try #require(st.devices["a_victor"]?.removedOn)
        let t2 = removedOn + 5000

        let m2 = try seal("2026-11-24 10:20 camille-d>all [api]: Ligne 1\nLigne 2 avec `code`", k2, adminDev.id, admin, t2)
        let antedated = try seal("2026-11-24 10:23 victor>all: époque 1, signé après mon retrait", k1, victorDev.id, victor, t2 + 3500)
        var redated = try JSONDecoder().decode(TeamSealed.self, from: Data(m2.utf8))
        redated.t += 60_000
        let redatedJSON = String(decoding: try JSONEncoder().encode(redated), as: UTF8.self)

        // Ce que Nina lit de ces messages.
        let ring = try TeamKeyring(state: st, envelopes: [2: r.envelopes["a_nina"]!], recipientID: "a_nina", recipient: nina)
        #expect(ring.epochs == [1, 2] && ring.refused.isEmpty)
        func opened(_ json: String) throws -> Data {
            try JSONDecoder().decode(TeamSealed.self, from: Data(json.utf8)).open(usage: "messages", state: st, keyring: ring)
        }
        #expect(String(decoding: try opened(m1), as: UTF8.self).hasPrefix("2026-11-24 10:12 camille-d@"))
        #expect(String(decoding: try opened(m2), as: UTF8.self).hasSuffix("Ligne 2 avec `code`"))
        #expect(throws: EspaceCryptoError.self) { try opened(antedated) }
        #expect(throws: EspaceCryptoError.self) { try opened(redatedJSON) }
        // Une enveloppe qui porte une autre clé que celle engagée : refusée, et l'époque 1 avec elle.
        let fakeEnvelope = try EpochKey.generate(epoch: 2).envelope(team: Self.team, for: ninaDev)
        let fooled = try TeamKeyring(state: st, envelopes: [2: fakeEnvelope], recipientID: "a_nina", recipient: nina)
        #expect(fooled.refused == [2] && fooled.epochs.isEmpty)

        // La garde contre le rejeu, pas à pas.
        var guardian = EspaceReplayGuard()
        let minute: Int64 = 60_000
        let steps: [(String, Int64, Int64, Int64, String)] = [
            ("m1", t0, t0 + 800, 10, "premier message"),
            ("m1", t0, t0 + 800, 10, "même numéro relu après une relance"),
            ("m1", t0, t0 + 2 * minute, 11, "republié sous un autre numéro"),
            ("m2", t0 + 3 * minute, t0 + 3 * minute + 500, 12, "message suivant"),
            ("m3", t0 + 3 * minute, t0 + 14 * minute, 13, "signé onze minutes avant sa réception"),
            ("m1", t0, t0 + 90 * minute, 14, "republié une heure et demie plus tard"),
            ("m4", t0 + 90 * minute, t0 + 90 * minute + 300, 15, "message une heure et demie plus tard"),
            ("m1", t0, t0 + 800, 16, "flux antidaté pour faire coller l'heure"),
            ("m5", t0 + 91 * minute, t0 + 91 * minute, 17, "message suivant, après l'oubli de la fenêtre"),
        ]
        let accepted = steps.map { id, signed, stream, seq, _ in guardian.refusal(id: id, sentAt: signed, streamAt: stream, seq: seq) == nil }
        #expect(accepted == [true, true, false, true, false, false, true, false, true])

        let emailCases = ["camille.d@exemple.fr", "Camille@exemple.fr", "camille @exemple.fr", "élodie@exemple.fr", "a|b@exemple.fr",
                          "a\"b@exemple.fr", "a\\b@exemple.fr", "sans-arobase", "a@", String(repeating: "a", count: 250) + "@b.fr"]

        func json<T: Encodable>(_ v: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(v)) }
        let out: [String: Any] = [
            "equipe": Self.team,
            "creation": st.genesis,
            "tete": ["seq": st.seq, "empreinte": st.head],
            "engagements": ["1": st.commitments[1]!, "2": st.commitments[2]!],
            "registre": try records.map(json),
            "adresses": st.emails,
            "retire_le": removedOn,
            "cas_adresses": emailCases.map { ["adresse": $0, "admise": EspaceCode.isRegistryEmail($0)] },
        ]
        if let path = ProcessInfo.processInfo.environment["AGCO_VECTEURS"] {
            let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: URL(fileURLWithPath: path))
        }
    }

    func seal(_ text: String, _ key: EpochKey, _ device: String, _ keys: DeviceKeys, _ at: Int64) throws -> String {
        let box = try TeamSealed.seal(Data(text.utf8), usage: "messages", key: key, team: Self.team, author: device, keys: keys, now: at)
        return String(decoding: try JSONEncoder().encode(box), as: UTF8.self)
    }
}

private extension TeamSealed {
    static func nowMsForVectors() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}
