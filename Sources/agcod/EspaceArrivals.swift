import AgtCore
import Foundation

/// Arrivées dans les équipes, sans clic de part et d'autre.
///
/// - **Côté qui invite** : tant que ce Mac garde le code d'une invitation, il relit les invitations de ses équipes.
///   Une réponse dont la preuve correspond au code est approuvée aussitôt : la preuve montre que l'invité tient le
///   code du lien, que seul ce Mac a remis, et qu'il est connecté au serveur avec l'adresse invitée. C'est ce que
///   l'admin vérifiait à l'œil avant de cliquer « Approuver ».
/// - **Côté invité** : tant que ce Mac attend l'accord d'une équipe, il relit ses équipes ; dès qu'elle apparaît, il
///   vérifie l'attestation du registre avec le code du lien (`verifiedState`), ce qui épingle l'équipe et efface le code.
///
/// Rien ne tourne sans code en attente : la relecture ne coûte une requête que pendant une arrivée.
final class EspaceArrivals {
    let d: Daemon
    private var timer: DispatchSourceTimer?
    static let every: TimeInterval = 10
    private let queue = DispatchQueue(label: "agcod.espace.arrivees", qos: .utility)

    init(_ d: Daemon) { self.d = d }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 15, repeating: Self.every)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// Noms des codes gardés au trousseau pour un serveur : `invitation <id>` (j'ai invité), `rejoindre <équipe>`
    /// (j'attends l'accord).
    func pending(_ server: String) -> [String] {
        (d.setting(Services.secretNamesKey, as: [String].self) ?? [])
            .filter { $0.hasSuffix(" " + server) }
            .map { String($0.dropLast(server.count + 1)) }
    }

    func tick() {
        for a in Services.espaceAccounts(d) {
            let names = pending(a.server)
            if names.contains(where: { $0.hasPrefix("invitation ") }) { approveAnswered(a) }
            let joins = names.filter { $0.hasPrefix("rejoindre ") }.map { String($0.dropFirst("rejoindre ".count)) }
            if !joins.isEmpty { finishJoins(a.server, teams: joins) }
        }
    }

    func client(_ server: String) throws -> EspaceTeamClient {
        try Services.teamClient(d, ["serveur": .string(server)])
    }

    /// Approuve les réponses dont la preuve est bonne ; oublie les codes d'invitations closes ou expirées.
    func approveAnswered(_ a: EspaceAccount) {
        guard let c = try? client(a.server) else { return }
        var open: Set<String> = []
        var complete = true
        for t in a.teams {
            guard let list = try? Services.espaceRun({ try c.teamInvitations(t.id) }) else { complete = false; continue }
            for inv in list {
                open.insert(inv.id)
                guard inv.statut == .preuve_ok else { continue }
                do {
                    try Services.espaceRun { try c.approve(t.id, invitation: inv.id) }
                    Services.espaceRegistryChanged(t.id)
                    let who = inv.mienne ? L("Ton autre Mac") : inv.email
                    AgtLog.shared.info("espace \(t.id) : invitation \(inv.id) approuvée d'office (preuve correcte)")
                    notify(L(format: "%@ a rejoint l'équipe %@", who, t.name), L("Son Mac a présenté le bon lien : il est entré sans autre geste."))
                } catch {
                    AgtLog.shared.info("espace \(t.id) : approbation de \(inv.id) impossible : \(error)")
                }
            }
        }
        // Un code dont l'invitation n'est plus ouverte nulle part ne sert plus : sans quoi la relecture tournerait
        // pour rien jusqu'à la déconnexion.
        guard complete else { return }
        for name in pending(a.server) where name.hasPrefix("invitation ") {
            let id = String(name.dropFirst("invitation ".count))
            if !open.contains(id) { c.store.deleteSecret(name) }
        }
    }

    /// Une équipe attendue est apparue : la lire la vérifie et l'épingle. Une invitation disparue sans que l'équipe
    /// apparaisse (annulée, expirée) libère son code.
    func finishJoins(_ server: String, teams: [String]) {
        guard let a = try? Services.refreshEspaceAccount(d, server, saveUnchanged: false), let c = try? client(server) else { return }
        let received = try? Services.espaceRun { try c.receivedInvitations() }
        for team in teams {
            if let t = a.teams.first(where: { $0.id == team }) {
                do {
                    _ = try Services.espaceRun { try c.status(team) }
                    Services.espaceRegistryChanged(team)
                    AgtLog.shared.info("espace \(team) : équipe rejointe, registre vérifié")
                    notify(L(format: "Tu as rejoint l'équipe %@", t.name), L("Messages, même sujet, salles et kit sont maintenant disponibles."))
                } catch {
                    AgtLog.shared.info("espace \(team) : équipe rejointe mais registre pas encore lisible : \(error)")
                }
            } else if let received, !received.contains(where: { $0.equipe == team }) {
                c.store.deleteSecret(EspaceTeamClient.joinSecretName(team: team))
                AgtLog.shared.info("espace \(team) : invitation close sans accord, code oublié")
            }
        }
    }

    func notify(_ title: String, _ body: String) {
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "equipe"]))
    }
}
