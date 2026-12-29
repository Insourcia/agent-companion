import AgtBus
import AgtCore
import Foundation

/// Daemon `space.*` methods: connecting this Mac to one or more self-hosted team spaces
/// (card "self-hosted team space", ticket "App: connecting to a space").
///
/// What is stored where:
/// - the `space.accounts` setting: the list of spaces, without secrets;
/// - the keychain: the device token and the device keys (Secure Enclave references), per server;
/// - `Application Support/…/espace/<hôte>/sentinelle.creds`: the NATS identity with no permissions, mode 0600.
extension Services {
    static let spaceQueue = DispatchQueue(label: "agcod.espace")

    static func spaceAccounts(_ d: Daemon) -> [SpaceAccount] {
        d.setting(Space.settingKey, as: [SpaceAccount].self) ?? []
    }

    nonisolated(unsafe) static var spaceBuses: SpaceBuses?
    /// Approvals and arrivals with no click (`SpaceArrivals`).
    nonisolated(unsafe) static var spaceArrivals: SpaceArrivals?

    /// The space's team buses follow: tokens and channels reread, readers restarted.
    static func saveSpaceAccounts(_ d: Daemon, _ list: [SpaceAccount]) throws {
        try setSetting(d, Space.settingKey, try JSONValue.from(list))
        spaceBuses?.reset()
        bus?.refresh()
    }

    /// A team's registry changed from this Mac (approval, removal, role, Mac confirmed).
    static func spaceRegistryChanged(_ team: String) {
        spaceBuses?.invalidate(team: team)
        bus?.refresh()
    }

    /// Teams, NATS address and sentinel of an account, reread from the server. `saveUnchanged`: save even when
    /// nothing changed (reread date shown in the settings).
    @discardableResult
    static func refreshSpaceAccount(_ d: Daemon, _ server: String, saveUnchanged: Bool = true) throws -> SpaceAccount {
        var a = try spaceAccount(d, server)
        let before = a
        guard let token = SpaceSecrets().get(SpaceSecrets.tokenAccount(server)) else { throw AgtError.invalid(L("token missing: sign in again")) }
        let me = try spaceQueue.sync { try SpaceClient(server: server).me(token: token) }
        a.teams = me.teams
        a.canCreateTeam = me.canCreateTeam
        if !me.natsURL.isEmpty { a.natsURL = try Space.checkedNatsURL(me.natsURL) }
        if !me.sentinel.isEmpty { try writeSentinel(d, server, me.sentinel) }
        a.refreshedAt = Int64(Date().timeIntervalSince1970 * 1000)
        if saveUnchanged || a.teams != before.teams || a.natsURL != before.natsURL || a.canCreateTeam != before.canCreateTeam {
            try saveSpaceAccounts(d, spaceAccounts(d).map { $0.server == server ? a : $0 })
        }
        return a
    }

    static func spaceAccount(_ d: Daemon, _ server: String) throws -> SpaceAccount {
        guard let a = spaceAccounts(d).first(where: { $0.server == server }) else { throw AgtError.invalid(L(format: "not connected to %@", server)) }
        return a
    }

    static func sentinelURL(_ d: Daemon, _ server: String) -> URL {
        Space.directory(for: server, base: d.paths.supportDir).appendingPathComponent("sentinelle.creds")
    }

    static func writeSentinel(_ d: Daemon, _ server: String, _ creds: String) throws {
        let url = sentinelURL(d, server)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(creds.utf8).write(to: url, options: .atomic)
        AgtPaths.chmod600(url)
    }

    static func spaceJSON(_ d: Daemon, _ a: SpaceAccount) -> JSONValue {
        var o = (try? JSONValue.from(a).objectValue) ?? [:]
        o["token_present"] = .bool(SpaceSecrets().get(SpaceSecrets.tokenAccount(a.server)) != nil)
        let keys = SpaceSecrets().get(SpaceSecrets.keysAccount(a.server)).flatMap { try? DeviceKeys(serialized: $0) }
        o["keys"] = .string(keys?.kind.rawValue ?? "absentes")
        // This Mac's fingerprint: another Mac on the same account compares it before adding it to the registry.
        if let fp = try? keys?.registryDevice(id: a.deviceID, account: a.accountID).fingerprint { o["fingerprint"] = .string(fp) }
        return .object(o)
    }

    static func deviceName() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// Device keys for this server: the ones in the keychain, otherwise new ones.
    static func deviceKeys(for server: String) throws -> DeviceKeys {
        let secrets = SpaceSecrets()
        if let s = secrets.get(SpaceSecrets.keysAccount(server)) { return try DeviceKeys(serialized: s) }
        let k = try DeviceKeys.generate()
        try secrets.set(k.serialized(), for: SpaceSecrets.keysAccount(server))
        return k
    }

    /// `nats` connection to the account of a team in this space.
    static func spaceNatsConn(_ d: Daemon, server: String, team: String) throws -> NatsConn {
        let a = try spaceAccount(d, server)
        guard a.teams.contains(where: { $0.id == team }) else { throw AgtError.invalid(L(format: "unknown team on %@", server)) }
        guard let token = SpaceSecrets().get(SpaceSecrets.tokenAccount(server)) else { throw AgtError.invalid(L("device token missing from the Keychain: sign in again")) }
        return try Space.natsConn(url: a.natsURL, sentinel: sentinelURL(d, server), team: team, token: token)
    }

    static let anchorsKey = "space.anchors"
    static let headsKey = "space.heads"

    /// What this Mac keeps for a space: the pinned creation of each team (`space.anchors` setting), the last registry
    /// entry it verified (`space.heads`), without secrets, and pending invitation codes
    /// (keychain).
    final class DaemonSpaceStore: SpaceLocalStore {
        let d: Daemon
        let server: String
        init(_ d: Daemon, server: String) { self.d = d; self.server = server }

        func anchors() -> [String: String] { d.setting(Services.anchorsKey, as: [String: String].self) ?? [:] }
        func anchor(team: String) -> String? { anchors()["\(server) \(team)"] }
        func setAnchor(_ digest: String, team: String) throws {
            var a = anchors()
            a["\(server) \(team)"] = digest
            try Services.setSetting(d, Services.anchorsKey, try JSONValue.from(a))
        }
        func heads() -> [String: RegistryHead] { d.setting(Services.headsKey, as: [String: RegistryHead].self) ?? [:] }
        func head(team: String) -> RegistryHead? { heads()["\(server) \(team)"] }
        func setHead(_ head: RegistryHead, team: String) throws {
            var h = heads()
            h["\(server) \(team)"] = head
            try Services.setSetting(d, Services.headsKey, try JSONValue.from(h))
        }
        func secret(_ name: String) -> String? { SpaceSecrets().get("\(name) \(server)") }
        func setSecret(_ value: String, name: String) throws {
            try SpaceSecrets().set(value, for: "\(name) \(server)")
            try Services.trackSecret("\(name) \(server)", d, add: true)
        }
        func deleteSecret(_ name: String) {
            SpaceSecrets().delete("\(name) \(server)")
            try? Services.trackSecret("\(name) \(server)", d, add: false)
        }
    }

    /// Names (never the values) of the invitation secrets stored in the keychain, to delete them on sign-out.
    static let secretNamesKey = "space.secret_names"
    static func trackSecret(_ name: String, _ d: Daemon, add: Bool) throws {
        var names = Set(d.setting(secretNamesKey, as: [String].self) ?? [])
        if add { names.insert(name) } else { names.remove(name) }
        try setSetting(d, secretNamesKey, try JSONValue.from(names.sorted()))
    }

    static func teamClient(_ d: Daemon, _ p: JSONValue?) throws -> SpaceTeamClient {
        guard let raw = p?["server"]?.stringValue else { throw AgtError.invalid(L("server expected")) }
        let server = try Space.normalizedServer(raw)
        let a = try spaceAccount(d, server)
        let secrets = SpaceSecrets()
        guard let token = secrets.get(SpaceSecrets.tokenAccount(server)) else { throw AgtError.invalid(L("token missing: sign in again")) }
        guard let k = secrets.get(SpaceSecrets.keysAccount(server)) else { throw AgtError.invalid(L("device keys missing: sign in again")) }
        return SpaceTeamClient(server: server, token: token, accountID: a.accountID, email: a.email, deviceID: a.deviceID,
                                keys: try DeviceKeys(serialized: k), store: DaemonSpaceStore(d, server: server))
    }

    static func string(_ p: JSONValue?, _ key: String) throws -> String {
        guard let v = p?[key]?.stringValue, !v.isEmpty else { throw AgtError.invalid(L(format: "%@ expected", key)) }
        return v
    }

    /// Encryption and server errors made readable for the app.
    static func spaceRun<T>(_ body: () throws -> T) throws -> T {
        do { return try spaceQueue.sync(execute: body) }
        catch let e as SpaceCryptoError { throw AgtError.invalid(e.description) }
        catch let e as SpaceError { throw AgtError.invalid(e.description) }
    }

    static func registerSpaceMethods(_ d: Daemon, natsPath: String) {
        let s = d.server
        registerSpaceTeamMethods(d)

        s.register("space.status") { _ in
            ["spaces": .array(spaceAccounts(d).map { spaceJSON(d, $0) })]
        }

        // Step 1: a code is sent by email. Same response whether the address is allowed or not.
        s.register("space.code") { p in
            guard let raw = p?["server"]?.stringValue, let email = p?["email"]?.stringValue else { throw AgtError.invalid(L("server and email expected")) }
            let server = try Space.normalizedServer(raw)
            try spaceQueue.sync { try SpaceClient(server: server).askCode(email: email.trimmingCharacters(in: .whitespaces)) }
            return ["server": .string(server), "sent": .bool(true)]
        }

        // Step 2: the entered code registers this Mac as a device of the account.
        s.register("space.connect") { p in
            guard let raw = p?["server"]?.stringValue, let email = p?["email"]?.stringValue, let code = p?["code"]?.stringValue else {
                throw AgtError.invalid(L("server, email and code expected"))
            }
            let server = try Space.normalizedServer(raw)
            let name = oneLine(p?["name"]?.stringValue ?? deviceName(), max: 80)
            let account: SpaceAccount = try spaceQueue.sync {
                let keys = try deviceKeys(for: server)
                let client = SpaceClient(server: server)
                let v = try client.verify(email: email.trimmingCharacters(in: .whitespaces), code: code.trimmingCharacters(in: .whitespaces),
                                          deviceName: name, keys: keys)
                // The NATS address is checked before keeping anything: a server announcing a plaintext one is
                // rejected, and the device it just registered is removed.
                let me: SpaceClient.Me, nats: String
                do {
                    me = try client.me(token: v.token)
                    nats = try Space.checkedNatsURL(me.natsURL.isEmpty ? v.natsURL : me.natsURL)
                } catch {
                    try? client.revokeDevice(v.deviceID, token: v.token)
                    throw error
                }
                try SpaceSecrets().set(v.token, for: SpaceSecrets.tokenAccount(server))
                try writeSentinel(d, server, v.sentinel)
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                return SpaceAccount(server: server, email: v.email, accountID: v.accountID, deviceID: v.deviceID, deviceName: name,
                                     natsURL: nats, teams: me.teams,
                                     canCreateTeam: me.canCreateTeam, connectedAt: nowMs, refreshedAt: nowMs)
            }
            var list = spaceAccounts(d).filter { $0.server != server }
            list.append(account)
            try saveSpaceAccounts(d, list)
            return spaceJSON(d, account)
        }

        s.register("space.refresh") { p in
            guard let raw = p?["server"]?.stringValue else { throw AgtError.invalid(L("server expected")) }
            return spaceJSON(d, try refreshSpaceAccount(d, try Space.normalizedServer(raw)))
        }

        // Team creation: the server creates its NATS account and its buckets. The team key and the signed registry
        // are written by the "end-to-end encryption" step.
        s.register("space.team.create") { p in
            guard let raw = p?["server"]?.stringValue, let name = p?["name"]?.stringValue else { throw AgtError.invalid(L("server and name expected")) }
            let server = try Space.normalizedServer(raw)
            var a = try spaceAccount(d, server)
            guard let token = SpaceSecrets().get(SpaceSecrets.tokenAccount(server)) else { throw AgtError.invalid(L("token missing: sign in again")) }
            let team = try spaceQueue.sync { try SpaceClient(server: server).createTeam(name: oneLine(name, max: 80), token: token) }
            a.teams.removeAll { $0.id == team.id }
            a.teams.append(team)
            try saveSpaceAccounts(d, spaceAccounts(d).map { $0.server == server ? a : $0 })
            // First registry entry and epoch 1 key. On failure, `space.team.keys` redoes it.
            var out = spaceJSON(d, a).objectValue ?? [:]
            out["team"] = .string(team.id)
            do {
                let r = try spaceRun { try teamClient(d, p).createRegistry(team.id, recovery: p?["recovery"]?.boolValue ?? false) }
                if let r { out["recovery_key"] = .string(r.text) }
                spaceRegistryChanged(team.id)
            } catch {
                out["keys_error"] = .string("\(error)")
            }
            return .object(out)
        }

        // Checks a team's NATS connection through the same path as the features: `nats` CLI, sentinel and token,
        // auth callout. Reads the state of the cards bucket, without writing anything.
        s.register("space.check") { p in
            guard let raw = p?["server"]?.stringValue, let team = p?["team"]?.stringValue else { throw AgtError.invalid(L("server and team expected")) }
            let server = try Space.normalizedServer(raw)
            let c = try spaceNatsConn(d, server: server, team: team)
            let (st, out) = NatsCLI.run(natsPath, c.args + ["kv", "status", "cartes", "--timeout", "5s"], env: c.env, timeout: 10)
            guard st == 0 else {
                return ["ok": .bool(false), "error": .string(oneLine(out.isEmpty ? L(format: "nats failed (code %@)", "\(st)") : out, max: 300))]
            }
            return ["ok": .bool(true)]
        }

        // Sign-out: what its teams' kit put in the profiles is removed (without the space, nothing would let the app
        // remove it anymore), the device is removed on the server side (its NATS connections are cut), then the
        // token, the keys and the sentinel leave this Mac.
        s.register("space.disconnect") { p in
            guard let raw = p?["server"]?.stringValue else { throw AgtError.invalid(L("server expected")) }
            let server = try Space.normalizedServer(raw)
            let a = spaceAccounts(d).first { $0.server == server }
            var kitErrors: [String] = []
            for t in a?.teams ?? [] {
                let report = kitQueue.sync { kitInstaller(d, team: t.id, teamName: t.name).apply(nil, choice: .none).1 }
                kitErrors += report.errors.map { L(format: "kit %@: %@", t.name, $0) }
                if report.errors.isEmpty { try? FileManager.default.removeItem(at: kitDir(d, team: t.id)) }
            }
            let secrets = SpaceSecrets()
            var serverError: String?
            if let a, let token = secrets.get(SpaceSecrets.tokenAccount(server)) {
                do { try spaceQueue.sync { try SpaceClient(server: server).revokeDevice(a.deviceID, token: token) } }
                catch { serverError = "\(error)" }
            }
            secrets.delete(SpaceSecrets.tokenAccount(server))
            secrets.delete(SpaceSecrets.keysAccount(server))
            try? FileManager.default.removeItem(at: sentinelURL(d, server))
            let anchors = (d.setting(anchorsKey, as: [String: String].self) ?? [:]).filter { !$0.key.hasPrefix(server + " ") }
            try? setSetting(d, anchorsKey, try JSONValue.from(anchors))
            for name in (d.setting(secretNamesKey, as: [String].self) ?? []) where name.hasSuffix(" " + server) {
                secrets.delete(name)
                try? trackSecret(name, d, add: false)
            }
            try saveSpaceAccounts(d, spaceAccounts(d).filter { $0.server != server })
            return ["disconnected": .string(server), "server_error": serverError.map { .string($0) } ?? .null,
                    "kit_errors": .array(kitErrors.map { .string($0) })]
        }
    }
}
