import AgtBus
import AgtCore
import Foundation

/// Équipes de l'espace vues comme des bus (ticket « App : cartes et messages par l'espace ») : une configuration
/// par équipe de chaque espace connecté, et son canal chiffré. Jeton, clés et canaux restent en mémoire : le bus
/// relit ses configurations toutes les 30 s, et le trousseau ne se lit qu'en lançant `security`.
///
/// Le nom du bus (`espace-<équipe>`) est la clé `bus_id` des fils : il ne change pas tant que l'équipe existe.
final class EspaceBuses: @unchecked Sendable {
    struct Credentials { var token: String; var keys: DeviceKeys }

    let d: Daemon
    private let lock = NSLock()
    private var creds: [String: Credentials?] = [:]
    private var channels: [String: EspaceChannel] = [:]
    /// Serveurs dont l'adresse NATS a été refusée, pour ne le journaliser qu'une fois.
    private var refused: Set<String> = []
    private var timer: DispatchSourceTimer?
    /// Relecture des équipes de chaque compte : une équipe rejointe apparaît sans ouvrir les réglages.
    static let refreshEvery: TimeInterval = 5 * 60
    /// Après chaque relecture (nouvelle version d'un kit installé).
    var afterRefresh: (() -> Void)?

    init(_ d: Daemon) { self.d = d }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 20, repeating: Self.refreshEvery)
        t.setEventHandler { [weak self] in self?.refreshAccounts() }
        t.resume()
        timer = t
    }

    /// Espaces changés (connexion, équipe créée ou rejointe, déconnexion) : jetons et canaux sont relus.
    func reset() { lock.withLock { creds = [:]; channels = [:]; refused = [] } }

    /// Registre changé depuis ce Mac : le canal de l'équipe le relit au prochain usage.
    func invalidate(team: String) { lock.withLock { channels[BusConfig.espaceName(team: team)] }?.invalidate() }

    func configs() -> [BusConfig] {
        var out: [BusConfig] = []
        for a in Services.espaceAccounts(d) {
            guard let cr = credentials(a.server) else { continue }
            let sentinel = Services.sentinelURL(d, a.server)
            for t in a.teams {
                // Adresse NATS refusée (en clair hors de ce Mac) : aucun bus pour cet espace, le jeton n'y part pas.
                let conn: NatsConn
                do { conn = try Espace.natsConn(url: a.natsURL, sentinel: sentinel, team: t.id, token: cr.token) } catch {
                    if lock.withLock({ refused.insert(a.server).inserted }) { AgtLog.shared.info("espace \(a.server) : \(error)") }
                    break
                }
                let name = BusConfig.espaceName(team: t.id)
                let dir = Espace.directory(for: a.server, base: d.paths.supportDir).appendingPathComponent(t.id, isDirectory: true)
                let ch = channel(name, account: a, team: t.id, creds: cr)
                let link = EspaceLink(server: a.server, team: t.id, teamName: t.name, conn: conn)
                out.append(BusConfig(name: name, identity: ch.cachedHandle ?? EspaceHandles.base(a.email), url: a.natsURL,
                                     stream: "MESSAGES", marker: "", dir: dir, home: dir, local: false, espace: link))
            }
        }
        return out
    }

    func channel(for c: BusConfig) -> EspaceChannel? {
        guard c.espace != nil else { return nil }
        if let ch = lock.withLock({ channels[c.name] }) { return ch }
        _ = configs()
        return lock.withLock { channels[c.name] }
    }

    private func credentials(_ server: String) -> Credentials? {
        if let c = lock.withLock({ creds[server] }) { return c }
        let secrets = EspaceSecrets()
        var c: Credentials?
        if let token = secrets.get(EspaceSecrets.tokenAccount(server)),
           let keys = secrets.get(EspaceSecrets.keysAccount(server)).flatMap({ try? DeviceKeys(serialized: $0) }) {
            c = Credentials(token: token, keys: keys)
        }
        lock.withLock { creds[server] = .some(c) }
        return c
    }

    private func channel(_ name: String, account a: EspaceAccount, team: String, creds cr: Credentials) -> EspaceChannel {
        lock.withLock {
            if let ch = channels[name] { return ch }
            let client = EspaceTeamClient(server: a.server, token: cr.token, accountID: a.accountID, email: a.email, deviceID: a.deviceID,
                                          keys: cr.keys, store: Services.DaemonEspaceStore(d, server: a.server))
            let ch = EspaceChannel(client: client, team: team)
            channels[name] = ch
            return ch
        }
    }

    /// Équipes et adresse NATS de chaque compte, relues sur le serveur ; enregistrées seulement si elles ont changé.
    private func refreshAccounts() {
        for a in Services.espaceAccounts(d) {
            do {
                let b = try Services.refreshEspaceAccount(d, a.server, saveUnchanged: false)
                if b.teams != a.teams { AgtLog.shared.info("espace \(a.server) : équipes \(b.teams.map(\.name).joined(separator: ", "))") }
            } catch {
                AgtLog.shared.info("espace \(a.server) : relecture des équipes impossible : \(error)")
            }
        }
        afterRefresh?()
    }
}
