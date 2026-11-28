import AgtBus
import AgtCore
import Foundation

/// Méthodes `espace.*` du démon : connexion de ce Mac à un ou plusieurs espaces d'équipe auto-hébergés
/// (carte « espace d'équipe auto-hébergé », ticket « App : connexion à un espace »).
///
/// Ce qui est rangé où :
/// - le réglage `espace.comptes` : la liste des espaces, sans secret ;
/// - le trousseau : le jeton d'appareil et les clés de l'appareil (références du Secure Enclave), par serveur ;
/// - `Application Support/…/espace/<hôte>/sentinelle.creds` : l'identité NATS sans droits, en 0600.
extension Services {
    static let espaceQueue = DispatchQueue(label: "agcod.espace")

    static func espaceAccounts(_ d: Daemon) -> [EspaceAccount] {
        d.setting(Espace.settingKey, as: [EspaceAccount].self) ?? []
    }

    nonisolated(unsafe) static var espaceBuses: EspaceBuses?
    /// Approbations et arrivées sans clic (`EspaceArrivals`).
    nonisolated(unsafe) static var espaceArrivals: EspaceArrivals?

    /// Les bus des équipes de l'espace suivent : jetons et canaux relus, lecteurs relancés.
    static func saveEspaceAccounts(_ d: Daemon, _ list: [EspaceAccount]) throws {
        try setSetting(d, Espace.settingKey, try JSONValue.from(list))
        espaceBuses?.reset()
        bus?.refresh()
    }

    /// Registre d'une équipe changé depuis ce Mac (approbation, retrait, rôle, Mac confirmé).
    static func espaceRegistryChanged(_ team: String) {
        espaceBuses?.invalidate(team: team)
        bus?.refresh()
    }

    /// Équipes, adresse NATS et sentinelle d'un compte, relues sur le serveur. `saveUnchanged` : enregistrer même
    /// sans changement (date de relecture montrée dans les réglages).
    @discardableResult
    static func refreshEspaceAccount(_ d: Daemon, _ server: String, saveUnchanged: Bool = true) throws -> EspaceAccount {
        var a = try espaceAccount(d, server)
        let before = a
        guard let token = EspaceSecrets().get(EspaceSecrets.tokenAccount(server)) else { throw AgtError.invalid("jeton absent : se reconnecter") }
        let me = try espaceQueue.sync { try EspaceClient(server: server).me(token: token) }
        a.teams = me.teams
        a.canCreateTeam = me.canCreateTeam
        if !me.natsURL.isEmpty { a.natsURL = try Espace.checkedNatsURL(me.natsURL) }
        if !me.sentinel.isEmpty { try writeSentinel(d, server, me.sentinel) }
        a.refreshedAt = Int64(Date().timeIntervalSince1970 * 1000)
        if saveUnchanged || a.teams != before.teams || a.natsURL != before.natsURL || a.canCreateTeam != before.canCreateTeam {
            try saveEspaceAccounts(d, espaceAccounts(d).map { $0.server == server ? a : $0 })
        }
        return a
    }

    static func espaceAccount(_ d: Daemon, _ server: String) throws -> EspaceAccount {
        guard let a = espaceAccounts(d).first(where: { $0.server == server }) else { throw AgtError.invalid("pas connecté à \(server)") }
        return a
    }

    static func sentinelURL(_ d: Daemon, _ server: String) -> URL {
        Espace.directory(for: server, base: d.paths.supportDir).appendingPathComponent("sentinelle.creds")
    }

    static func writeSentinel(_ d: Daemon, _ server: String, _ creds: String) throws {
        let url = sentinelURL(d, server)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(creds.utf8).write(to: url, options: .atomic)
        AgtPaths.chmod600(url)
    }

    static func espaceJSON(_ d: Daemon, _ a: EspaceAccount) -> JSONValue {
        var o = (try? JSONValue.from(a).objectValue) ?? [:]
        o["jeton_present"] = .bool(EspaceSecrets().get(EspaceSecrets.tokenAccount(a.server)) != nil)
        let keys = EspaceSecrets().get(EspaceSecrets.keysAccount(a.server)).flatMap { try? DeviceKeys(serialized: $0) }
        o["cles"] = .string(keys?.kind.rawValue ?? "absentes")
        // Empreinte de ce Mac : un autre Mac du même compte la compare avant de l'inscrire au registre.
        if let fp = try? keys?.registryDevice(id: a.deviceID, account: a.accountID).fingerprint { o["empreinte"] = .string(fp) }
        return .object(o)
    }

    static func deviceName() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// Clés de l'appareil pour ce serveur : celles du trousseau, sinon de nouvelles.
    static func deviceKeys(for server: String) throws -> DeviceKeys {
        let secrets = EspaceSecrets()
        if let s = secrets.get(EspaceSecrets.keysAccount(server)) { return try DeviceKeys(serialized: s) }
        let k = try DeviceKeys.generate()
        try secrets.set(k.serialized(), for: EspaceSecrets.keysAccount(server))
        return k
    }

    /// Connexion `nats` au compte d'une équipe de cet espace.
    static func espaceNatsConn(_ d: Daemon, server: String, team: String) throws -> NatsConn {
        let a = try espaceAccount(d, server)
        guard a.teams.contains(where: { $0.id == team }) else { throw AgtError.invalid("équipe inconnue sur \(server)") }
        guard let token = EspaceSecrets().get(EspaceSecrets.tokenAccount(server)) else { throw AgtError.invalid("jeton d'appareil absent du trousseau : se reconnecter") }
        return try Espace.natsConn(url: a.natsURL, sentinel: sentinelURL(d, server), team: team, token: token)
    }

    static let anchorsKey = "espace.ancres"
    static let headsKey = "espace.tetes"

    /// Ce que ce Mac garde pour un espace : création épinglée de chaque équipe (réglage `espace.ancres`), dernière
    /// entrée du registre qu'il a vérifiée (`espace.tetes`), sans secret, et codes d'invitation en attente
    /// (trousseau).
    final class DaemonEspaceStore: EspaceLocalStore {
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
        func secret(_ name: String) -> String? { EspaceSecrets().get("\(name) \(server)") }
        func setSecret(_ value: String, name: String) throws {
            try EspaceSecrets().set(value, for: "\(name) \(server)")
            try Services.trackSecret("\(name) \(server)", d, add: true)
        }
        func deleteSecret(_ name: String) {
            EspaceSecrets().delete("\(name) \(server)")
            try? Services.trackSecret("\(name) \(server)", d, add: false)
        }
    }

    /// Noms (jamais les valeurs) des secrets d'invitation rangés au trousseau, pour les effacer à la déconnexion.
    static let secretNamesKey = "espace.secrets"
    static func trackSecret(_ name: String, _ d: Daemon, add: Bool) throws {
        var names = Set(d.setting(secretNamesKey, as: [String].self) ?? [])
        if add { names.insert(name) } else { names.remove(name) }
        try setSetting(d, secretNamesKey, try JSONValue.from(names.sorted()))
    }

    static func teamClient(_ d: Daemon, _ p: JSONValue?) throws -> EspaceTeamClient {
        guard let raw = p?["serveur"]?.stringValue else { throw AgtError.invalid("serveur attendu") }
        let server = try Espace.normalizedServer(raw)
        let a = try espaceAccount(d, server)
        let secrets = EspaceSecrets()
        guard let token = secrets.get(EspaceSecrets.tokenAccount(server)) else { throw AgtError.invalid("jeton absent : se reconnecter") }
        guard let k = secrets.get(EspaceSecrets.keysAccount(server)) else { throw AgtError.invalid("clés de l'appareil absentes : se reconnecter") }
        return EspaceTeamClient(server: server, token: token, accountID: a.accountID, email: a.email, deviceID: a.deviceID,
                                keys: try DeviceKeys(serialized: k), store: DaemonEspaceStore(d, server: server))
    }

    static func string(_ p: JSONValue?, _ key: String) throws -> String {
        guard let v = p?[key]?.stringValue, !v.isEmpty else { throw AgtError.invalid("\(key) attendu") }
        return v
    }

    /// Erreurs du chiffrement et du serveur rendues lisibles à l'app.
    static func espaceRun<T>(_ body: () throws -> T) throws -> T {
        do { return try espaceQueue.sync(execute: body) }
        catch let e as EspaceCryptoError { throw AgtError.invalid(e.description) }
        catch let e as EspaceError { throw AgtError.invalid(e.description) }
    }

    static func registerEspaceMethods(_ d: Daemon, natsPath: String) {
        let s = d.server
        registerEspaceTeamMethods(d)

        s.register("espace.status") { _ in
            ["espaces": .array(espaceAccounts(d).map { espaceJSON(d, $0) })]
        }

        // Étape 1 : un code part par e-mail. Même réponse qu'une adresse soit admise ou non.
        s.register("espace.code") { p in
            guard let raw = p?["serveur"]?.stringValue, let email = p?["email"]?.stringValue else { throw AgtError.invalid("serveur et email attendus") }
            let server = try Espace.normalizedServer(raw)
            try espaceQueue.sync { try EspaceClient(server: server).askCode(email: email.trimmingCharacters(in: .whitespaces)) }
            return ["serveur": .string(server), "envoye": .bool(true)]
        }

        // Étape 2 : le code saisi enregistre ce Mac comme appareil du compte.
        s.register("espace.connecter") { p in
            guard let raw = p?["serveur"]?.stringValue, let email = p?["email"]?.stringValue, let code = p?["code"]?.stringValue else {
                throw AgtError.invalid("serveur, email et code attendus")
            }
            let server = try Espace.normalizedServer(raw)
            let name = oneLine(p?["nom"]?.stringValue ?? deviceName(), max: 80)
            let account: EspaceAccount = try espaceQueue.sync {
                let keys = try deviceKeys(for: server)
                let client = EspaceClient(server: server)
                let v = try client.verify(email: email.trimmingCharacters(in: .whitespaces), code: code.trimmingCharacters(in: .whitespaces),
                                          deviceName: name, keys: keys)
                // L'adresse NATS se contrôle avant de garder quoi que ce soit : un serveur qui en annonce une en
                // clair est refusé, et l'appareil qu'il vient d'inscrire est retiré.
                let me: EspaceClient.Me, nats: String
                do {
                    me = try client.me(token: v.token)
                    nats = try Espace.checkedNatsURL(me.natsURL.isEmpty ? v.natsURL : me.natsURL)
                } catch {
                    try? client.revokeDevice(v.deviceID, token: v.token)
                    throw error
                }
                try EspaceSecrets().set(v.token, for: EspaceSecrets.tokenAccount(server))
                try writeSentinel(d, server, v.sentinel)
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                return EspaceAccount(server: server, email: v.email, accountID: v.accountID, deviceID: v.deviceID, deviceName: name,
                                     natsURL: nats, teams: me.teams,
                                     canCreateTeam: me.canCreateTeam, connectedAt: nowMs, refreshedAt: nowMs)
            }
            var list = espaceAccounts(d).filter { $0.server != server }
            list.append(account)
            try saveEspaceAccounts(d, list)
            return espaceJSON(d, account)
        }

        s.register("espace.rafraichir") { p in
            guard let raw = p?["serveur"]?.stringValue else { throw AgtError.invalid("serveur attendu") }
            return espaceJSON(d, try refreshEspaceAccount(d, try Espace.normalizedServer(raw)))
        }

        // Création d'une équipe : le serveur crée son compte NATS et ses seaux. La clé d'équipe et le registre
        // signé sont écrits par l'étape « chiffrement de bout en bout ».
        s.register("espace.equipe.creer") { p in
            guard let raw = p?["serveur"]?.stringValue, let name = p?["nom"]?.stringValue else { throw AgtError.invalid("serveur et nom attendus") }
            let server = try Espace.normalizedServer(raw)
            var a = try espaceAccount(d, server)
            guard let token = EspaceSecrets().get(EspaceSecrets.tokenAccount(server)) else { throw AgtError.invalid("jeton absent : se reconnecter") }
            let team = try espaceQueue.sync { try EspaceClient(server: server).createTeam(name: oneLine(name, max: 80), token: token) }
            a.teams.removeAll { $0.id == team.id }
            a.teams.append(team)
            try saveEspaceAccounts(d, espaceAccounts(d).map { $0.server == server ? a : $0 })
            // Première entrée du registre et clé de l'époque 1. En cas d'échec, `espace.equipe.cles` la refait.
            var out = espaceJSON(d, a).objectValue ?? [:]
            out["equipe"] = .string(team.id)
            do {
                let r = try espaceRun { try teamClient(d, p).createRegistry(team.id, recovery: p?["secours"]?.boolValue ?? false) }
                if let r { out["cle_secours"] = .string(r.text) }
                espaceRegistryChanged(team.id)
            } catch {
                out["erreur_cles"] = .string("\(error)")
            }
            return .object(out)
        }

        // Vérifie la connexion NATS d'une équipe par le même chemin que les fonctions : CLI `nats`, sentinelle
        // et jeton, auth callout. Lit l'état du seau des cartes, sans rien écrire.
        s.register("espace.verifier") { p in
            guard let raw = p?["serveur"]?.stringValue, let team = p?["equipe"]?.stringValue else { throw AgtError.invalid("serveur et equipe attendus") }
            let server = try Espace.normalizedServer(raw)
            let c = try espaceNatsConn(d, server: server, team: team)
            let (st, out) = NatsCLI.run(natsPath, c.args + ["kv", "status", "cartes", "--timeout", "5s"], env: c.env, timeout: 10)
            guard st == 0 else {
                return ["ok": .bool(false), "erreur": .string(oneLine(out.isEmpty ? "nats a échoué (code \(st))" : out, max: 300))]
            }
            return ["ok": .bool(true)]
        }

        // Déconnexion : ce que le kit de ses équipes a posé dans les profils est retiré (sans l'espace, plus rien
        // ne permettrait de le retirer depuis l'app), l'appareil est retiré côté serveur (ses connexions NATS sont
        // coupées), puis le jeton, les clés et la sentinelle quittent ce Mac.
        s.register("espace.deconnecter") { p in
            guard let raw = p?["serveur"]?.stringValue else { throw AgtError.invalid("serveur attendu") }
            let server = try Espace.normalizedServer(raw)
            let a = espaceAccounts(d).first { $0.server == server }
            var kitErrors: [String] = []
            for t in a?.teams ?? [] {
                let report = kitQueue.sync { kitInstaller(d, team: t.id, teamName: t.name).apply(nil, choice: .none).1 }
                kitErrors += report.errors.map { "kit \(t.name) : \($0)" }
                if report.errors.isEmpty { try? FileManager.default.removeItem(at: kitDir(d, team: t.id)) }
            }
            let secrets = EspaceSecrets()
            var serverError: String?
            if let a, let token = secrets.get(EspaceSecrets.tokenAccount(server)) {
                do { try espaceQueue.sync { try EspaceClient(server: server).revokeDevice(a.deviceID, token: token) } }
                catch { serverError = "\(error)" }
            }
            secrets.delete(EspaceSecrets.tokenAccount(server))
            secrets.delete(EspaceSecrets.keysAccount(server))
            try? FileManager.default.removeItem(at: sentinelURL(d, server))
            let anchors = (d.setting(anchorsKey, as: [String: String].self) ?? [:]).filter { !$0.key.hasPrefix(server + " ") }
            try? setSetting(d, anchorsKey, try JSONValue.from(anchors))
            for name in (d.setting(secretNamesKey, as: [String].self) ?? []) where name.hasSuffix(" " + server) {
                secrets.delete(name)
                try? trackSecret(name, d, add: false)
            }
            try saveEspaceAccounts(d, espaceAccounts(d).filter { $0.server != server })
            return ["deconnecte": .string(server), "erreur_serveur": serverError.map { .string($0) } ?? .null,
                    "erreurs_kit": .array(kitErrors.map { .string($0) })]
        }
    }
}
