import AgtCore
import Foundation

/// Team arrivals, with no click on either side.
///
/// - **Inviting side**: as long as this Mac holds an invitation's code, it rereads its teams' invitations. A response
///   whose proof matches the code is approved right away: the proof shows that the invitee holds the link's code,
///   which only this Mac handed out, and that they are signed in to the server with the invited address. This is
///   what the admin checked by eye before clicking "Approuver".
/// - **Invited side**: as long as this Mac awaits a team's approval, it rereads its teams; as soon as the team
///   appears, it verifies the registry attestation with the link's code (`verifiedState`), which pins the team and
///   deletes the code.
///
/// Nothing runs without a pending code: rereading only costs a request during an arrival.
final class SpaceArrivals {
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

    /// Names of the codes kept in the keychain for a server: `invitation <id>` (I invited), `rejoindre <équipe>`
    /// (I am awaiting approval).
    func pending(_ server: String) -> [String] {
        (d.setting(Services.secretNamesKey, as: [String].self) ?? [])
            .filter { $0.hasSuffix(" " + server) }
            .map { String($0.dropLast(server.count + 1)) }
    }

    func tick() {
        for a in Services.spaceAccounts(d) {
            let names = pending(a.server)
            if names.contains(where: { $0.hasPrefix("invitation ") }) { approveAnswered(a) }
            let joins = names.filter { $0.hasPrefix("rejoindre ") }.map { String($0.dropFirst("rejoindre ".count)) }
            if !joins.isEmpty { finishJoins(a.server, teams: joins) }
        }
    }

    func client(_ server: String) throws -> SpaceTeamClient {
        try Services.teamClient(d, ["server": .string(server)])
    }

    /// Approves responses with a valid proof; forgets the codes of closed or expired invitations.
    func approveAnswered(_ a: SpaceAccount) {
        guard let c = try? client(a.server) else { return }
        var open: Set<String> = []
        var complete = true
        for t in a.teams {
            guard let list = try? Services.spaceRun({ try c.teamInvitations(t.id) }) else { complete = false; continue }
            for inv in list {
                open.insert(inv.id)
                guard inv.status == .proof_ok else { continue }
                do {
                    try Services.spaceRun { try c.approve(t.id, invitation: inv.id) }
                    Services.spaceRegistryChanged(t.id)
                    let who = inv.isMine ? L("Your other Mac") : inv.email
                    AgtLog.shared.info("espace \(t.id) : invitation \(inv.id) approuvée d'office (preuve correcte)")
                    notify(L(format: "%@ joined the %@ team", who, t.name), L("Their Mac presented the right link: it joined with nothing else to do."))
                } catch {
                    AgtLog.shared.info("espace \(t.id) : approbation de \(inv.id) impossible : \(error)")
                }
            }
        }
        // A code whose invitation is no longer open anywhere is useless: otherwise rereading would run for
        // nothing until sign-out.
        guard complete else { return }
        for name in pending(a.server) where name.hasPrefix("invitation ") {
            let id = String(name.dropFirst("invitation ".count))
            if !open.contains(id) { c.store.deleteSecret(name) }
        }
    }

    /// An awaited team has appeared: reading it verifies and pins it. An invitation that disappeared without the team
    /// appearing (cancelled, expired) releases its code.
    func finishJoins(_ server: String, teams: [String]) {
        guard let a = try? Services.refreshSpaceAccount(d, server, saveUnchanged: false), let c = try? client(server) else { return }
        let received = try? Services.spaceRun { try c.receivedInvitations() }
        for team in teams {
            if let t = a.teams.first(where: { $0.id == team }) {
                do {
                    _ = try Services.spaceRun { try c.status(team) }
                    Services.spaceRegistryChanged(team)
                    AgtLog.shared.info("espace \(team) : équipe rejointe, registre vérifié")
                    notify(L(format: "You joined the %@ team", t.name), L("Messages, same topic, rooms and kit are now available."))
                } catch {
                    AgtLog.shared.info("espace \(team) : équipe rejointe mais registre pas encore lisible : \(error)")
                }
            } else if let received, !received.contains(where: { $0.team == team }) {
                c.store.deleteSecret(SpaceTeamClient.joinSecretName(team: team))
                AgtLog.shared.info("espace \(team) : invitation close sans accord, code oublié")
            }
        }
    }

    func notify(_ title: String, _ body: String) {
        Services.mirrorToPhone(.team, title: title, body: body)
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "team"]))
    }
}
