import AgtBus
import AgtCore
import Foundation

/// Space teams seen as buses (ticket "App: cards and messages through the space"): one configuration per team of
/// each connected space, and its encrypted channel. Token, keys and channels stay in memory: the bus rereads its
/// configurations every 30 s, and the keychain can only be read by running `security`.
///
/// The bus name (`espace-<équipe>`) is the threads' `bus_id` key: it does not change as long as the team exists.
final class SpaceBuses: @unchecked Sendable {
    struct Credentials { var token: String; var keys: DeviceKeys }

    let d: Daemon
    private let lock = NSLock()
    private var creds: [String: Credentials?] = [:]
    private var channels: [String: SpaceChannel] = [:]
    /// Servers whose NATS address was rejected, so it is logged only once.
    private var refused: Set<String> = []
    private var timer: DispatchSourceTimer?
    /// Rereads each account's teams: a joined team appears without opening the settings.
    static let refreshEvery: TimeInterval = 5 * 60
    /// After each reread (new version of an installed kit).
    var afterRefresh: (() -> Void)?

    init(_ d: Daemon) { self.d = d }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 20, repeating: Self.refreshEvery)
        t.setEventHandler { [weak self] in self?.refreshAccounts() }
        t.resume()
        timer = t
    }

    /// Spaces changed (sign-in, team created or joined, sign-out): tokens and channels are reread.
    func reset() { lock.withLock { creds = [:]; channels = [:]; refused = [] } }

    /// Registry changed from this Mac: the team's channel rereads it on next use.
    func invalidate(team: String) { lock.withLock { channels[BusConfig.spaceName(team: team)] }?.invalidate() }

    func configs() -> [BusConfig] {
        var out: [BusConfig] = []
        for a in Services.spaceAccounts(d) {
            guard let cr = credentials(a.server) else { continue }
            let sentinel = Services.sentinelURL(d, a.server)
            for t in a.teams {
                // NATS address rejected (plaintext outside this Mac): no bus for this space, the token is not sent there.
                let conn: NatsConn
                do { conn = try Space.natsConn(url: a.natsURL, sentinel: sentinel, team: t.id, token: cr.token) } catch {
                    if lock.withLock({ refused.insert(a.server).inserted }) { AgtLog.shared.info("espace \(a.server) : \(error)") }
                    break
                }
                let name = BusConfig.spaceName(team: t.id)
                let dir = Space.directory(for: a.server, base: d.paths.supportDir).appendingPathComponent(t.id, isDirectory: true)
                let ch = channel(name, account: a, team: t.id, creds: cr)
                let link = SpaceLink(server: a.server, team: t.id, teamName: t.name, conn: conn)
                out.append(BusConfig(name: name, identity: ch.cachedHandle ?? SpaceHandles.base(a.email), url: a.natsURL,
                                     stream: "MESSAGES", marker: "", dir: dir, home: dir, local: false, space: link))
            }
        }
        return out
    }

    func channel(for c: BusConfig) -> SpaceChannel? {
        guard c.space != nil else { return nil }
        if let ch = lock.withLock({ channels[c.name] }) { return ch }
        _ = configs()
        return lock.withLock { channels[c.name] }
    }

    private func credentials(_ server: String) -> Credentials? {
        if let c = lock.withLock({ creds[server] }) { return c }
        let secrets = SpaceSecrets()
        var c: Credentials?
        if let token = secrets.get(SpaceSecrets.tokenAccount(server)),
           let keys = secrets.get(SpaceSecrets.keysAccount(server)).flatMap({ try? DeviceKeys(serialized: $0) }) {
            c = Credentials(token: token, keys: keys)
        }
        lock.withLock { creds[server] = .some(c) }
        return c
    }

    private func channel(_ name: String, account a: SpaceAccount, team: String, creds cr: Credentials) -> SpaceChannel {
        lock.withLock {
            if let ch = channels[name] { return ch }
            let client = SpaceTeamClient(server: a.server, token: cr.token, accountID: a.accountID, email: a.email, deviceID: a.deviceID,
                                          keys: cr.keys, store: Services.DaemonSpaceStore(d, server: a.server))
            let ch = SpaceChannel(client: client, team: team)
            channels[name] = ch
            return ch
        }
    }

    /// Teams and NATS address of each account, reread from the server; saved only if they changed.
    private func refreshAccounts() {
        for a in Services.spaceAccounts(d) {
            do {
                let b = try Services.refreshSpaceAccount(d, a.server, saveUnchanged: false)
                if b.teams != a.teams { AgtLog.shared.info("espace \(a.server) : équipes \(b.teams.map(\.name).joined(separator: ", "))") }
            } catch {
                AgtLog.shared.info("espace \(a.server) : relecture des équipes impossible : \(error)")
            }
        }
        afterRefresh?()
    }
}
