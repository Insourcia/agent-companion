@testable import AgtCore
import Foundation
import Testing

/// Parcours d'équipe contre un vrai serveur d'espace (compose de `deploy/`, `MAIL=journal`). Lancé seulement avec
/// `AGCO_ESPACE_ESSAI=<projet compose>` ; les codes de connexion sont lus dans le journal du service `comptes`.
/// Plusieurs Mac sont simulés par des clés logicielles et des magasins locaux en mémoire.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGCO_ESPACE_ESSAI"] != nil))
struct EspaceIntegrationTests {
    let project = ProcessInfo.processInfo.environment["AGCO_ESPACE_ESSAI"] ?? ""
    let url = ProcessInfo.processInfo.environment["AGCO_ESPACE_URL"] ?? "http://127.0.0.1:8090"
    let deployDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("deploy").path

    func logs() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["docker", "compose", "-p", project, "logs", "--no-color", "comptes"]
        p.currentDirectoryURL = URL(fileURLWithPath: deployDir)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/usr/local/bin:/opt/homebrew/bin"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Dernier code envoyé à `email` après `skip` codes déjà vus.
    func code(for email: String, after seen: Int) throws -> String {
        for _ in 0..<20 {
            let parts = logs().components(separatedBy: "à \(email) : Code de connexion").dropFirst()
            if parts.count > seen, let last = parts.last,
               let r = last.range(of: #"Votre code de connexion à [^:]+: (\d{6})"#, options: .regularExpression) {
                return String(last[r].suffix(6))
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw EspaceError.transport("pas de code pour \(email) dans le journal")
    }

    func login(_ email: String, name: String) throws -> EspaceTeamClient {
        let seen = logs().components(separatedBy: "à \(email) : Code de connexion").count - 1
        let c = EspaceClient(server: url)
        try c.askCode(email: email)
        let keys = try DeviceKeys.generate(preferEnclave: false)
        let v = try c.verify(email: email, code: try code(for: email, after: seen), deviceName: name, keys: keys)
        return EspaceTeamClient(server: url, token: v.token, accountID: v.accountID, email: email, deviceID: v.deviceID, keys: keys, store: MemoryEspaceStore())
    }

    @Test func fullTeamJourney() throws {
        let nina = try login("essai@exemple.fr", name: "Mac de Nina")
        let team = try EspaceClient(server: url).createTeam(name: "Essai chiffré", token: nina.token).id
        let recovery = try #require(try nina.createRegistry(team, recovery: true))
        var rs = try nina.status(team)
        #expect(rs.epoque == 1 && rs.admin && rs.secours && rs.lisibles == [1])

        // Invitation de Victor : code hors bande, preuve, approbation, attestation vérifiée chez Victor.
        let victorEmail = "victor.\(Int.random(in: 100_000...999_999))@exemple.fr"
        let inv = try nina.invite(team, email: victorEmail)
        let victor = try login(victorEmail, name: "Mac de Victor")
        // Un code mal recopié passe chez l'invité (le serveur n'a que l'empreinte du secret) ; l'admin voit une
        // preuve fausse et ne peut pas approuver. Une nouvelle réponse avec le bon code remplace la première.
        try victor.join(invitation: inv.id, code: InvitationSecret.generate().code)
        #expect(try nina.teamInvitations(team).first { $0.id == inv.id }?.statut == .preuve_fausse)
        #expect(throws: EspaceError.self) { try nina.approve(team, invitation: inv.id) }
        try victor.join(invitation: inv.id, code: inv.code)
        #expect(try nina.teamInvitations(team).first { $0.id == inv.id }?.statut == .preuve_ok)
        try nina.approve(team, invitation: inv.id)
        let vs = try victor.status(team)
        #expect(vs.lisibles == [1] && !vs.admin && vs.empreinte_equipe == rs.empreinte_equipe && vs.cles_refusees.isEmpty)
        #expect(victor.store.anchor(team: team) != nil)
        // L'adresse au registre est celle que Nina a tapée ; les noms courts en viennent.
        #expect(vs.appareils.first { $0.moi }?.email == victorEmail)
        #expect(try victor.verifiedState(team).handles.count == 2)
        // Un membre n'invite personne d'autre que lui-même, et ne remplace pas l'enveloppe d'un collègue.
        #expect(throws: EspaceError.self) { try victor.invite(team, email: "intrus@exemple.fr") }
        // Plus aucune voie pour déposer une enveloppe hors d'une entrée du registre ; et une entrée que les apps
        // refuseraient (ici un rôle changé par un membre) est refusée par le serveur avant d'entrer au registre.
        #expect(throws: EspaceError.self) {
            try victor.call("PUT", "/v1/equipes/\(team)/enveloppes", ["epoque": 1, "enveloppes": [
                nina.deviceID: try EpochKey.generate(epoch: 1).envelope(team: team, for: try nina.me())]])
        }
        let before = try nina.verifiedState(team)
        #expect(throws: EspaceError.self) {
            let st = try victor.verifiedState(team)
            let e = try RegistryWriter(team: team, me: try victor.me(), keys: victor.keys).setRole(account: victor.accountID, admin: true, state: st)
            _ = try victor.call("POST", "/v1/equipes/\(team)/registre", e.request())
        }
        #expect(try nina.verifiedState(team).seq == before.seq)

        // Contenu d'équipe écrit par Nina, lu par Victor.
        let rState = try nina.verifiedState(team)
        let card = try TeamSealed.seal(Data("même sujet".utf8), usage: "cartes", key: try nina.keyring(team, state: rState).key(1),
                                       team: team, author: nina.deviceID, keys: nina.keys)
        let vState = try victor.verifiedState(team)
        #expect(try card.open(usage: "cartes", state: vState, keyring: try victor.keyring(team, state: vState)) == Data("même sujet".utf8))

        // Second Mac de Victor : inconnu du registre jusqu'à ce que le premier lui remette un code. Victor, simple
        // membre, s'invite lui-même ; le code tapé sur le second Mac prouve ses clés au premier, et l'attestation
        // prouve le registre au second.
        Thread.sleep(forTimeInterval: 61) // un code par adresse et par minute
        let victor2 = try login(victorEmail, name: "Second Mac de Victor")
        #expect(throws: EspaceCryptoError.self) { try victor2.status(team) }
        #expect(try victor.status(team).a_confirmer.map(\.id) == [victor2.deviceID])
        let own = try victor.inviteOwnDevice(team)
        #expect(try victor.receivedInvitations().isEmpty)   // le Mac qui a créé le code ne se le propose pas
        #expect(try victor2.receivedInvitations().map(\.id) == [own.id])
        try victor2.join(invitation: own.id, code: own.code)
        let mine = try #require(try victor.teamInvitations(team).first { $0.id == own.id })
        #expect(mine.mienne && mine.statut == .preuve_ok)
        try victor.approve(team, invitation: own.id)
        #expect(try victor2.status(team).lisibles == [1])
        #expect(victor2.store.anchor(team: team) == victor.store.anchor(team: team))

        // Victor révoque son second Mac ; l'admin le retire du registre à sa prochaine lecture (époque 2).
        try EspaceClient(server: url).revokeDevice(victor2.deviceID, token: victor.token)
        rs = try nina.status(team)
        #expect(rs.retires == [victor2.deviceID] && rs.epoque == 2 && rs.lisibles == [1, 2])
        #expect(try victor.status(team).lisibles == [1, 2])

        // Victor quitte l'équipe : époque 3, qu'il ne peut pas lire.
        try nina.removeMember(team, account: victor.accountID)
        rs = try nina.status(team)
        #expect(rs.epoque == 3 && rs.appareils.map(\.id) == [nina.deviceID] && rs.lisibles == [1, 2, 3])
        #expect(throws: (any Error).self) { try victor.status(team) }

        // La clé de secours relit toutes les époques.
        #expect(try TeamKeyring(state: try nina.verifiedState(team), recovery: recovery).epochs == [1, 2, 3])
    }
}
