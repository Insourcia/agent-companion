import AgtCore
import Foundation

/// Méthodes `pair.*` : équipes en pair à pair. Pas de serveur :
/// le registre signé est copié chez chaque membre (`PairLocalTeam`), l'arrivée se fait par un lien à usage unique et
/// l'appariement du nœud (`NodeService`). Une équipe est soit d'espace (`espace.*`, serveur et NATS), soit pair à
/// pair : les deux vivent côte à côte jusqu'à l'étape 4.
///
/// Ce qui est rangé où :
/// - `Application Support/…/pair-a-pair/equipes.json` (600) : registre, enveloppes de ce Mac, liens créés ;
/// - réglage `pair.identite` : identifiants et nom d'affichage de ce Mac, sans secret. Réglage `pair.relais` : relais choisis.
/// - trousseau : clés de l'appareil (`cles pair-a-pair`) et secret de chaque lien ouvert ;
/// - `pair-a-pair/node/` : identité libp2p du nœud.
extension Services {
    nonisolated(unsafe) static var node: NodeService?
    nonisolated(unsafe) static var pairArrivals: PairArrivals?
    nonisolated(unsafe) static var pairStore: PairStore?
    static let pairIdentityKey = "pair.identite"
    static let pairRelaysKey = "pair.relais"
    /// Lectures et écritures de `equipes.json`, une à la fois.
    static let pairQueue = DispatchQueue(label: "agcod.pair")

    static func startPair(_ d: Daemon) {
        let helpers = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let n = NodeService(supportDir: d.paths.supportDir, helpersDir: helpers)
        n.relays = { d.setting(pairRelaysKey, as: [String].self) ?? [] }
        n.machineName = { deviceName() }
        let store = PairStore(url: d.paths.supportDir.appendingPathComponent("pair-a-pair/equipes.json"))
        let arrivals = PairArrivals(d, node: n, store: store)
        n.onReady = { [weak arrivals] in arrivals?.nodeReady() }
        node = n; pairStore = store; pairArrivals = arrivals
        arrivals.start()
        // Le nœud ne tourne que pour une équipe pair à pair : sans elle, rien n'écoute sur le réseau.
        if !store.load().isEmpty { n.ensureRunning() }
        registerPairMethods(d)
    }

    static func pairIdentity(_ d: Daemon) -> PairIdentity? { d.setting(pairIdentityKey, as: PairIdentity.self) }

    /// Identité de ce Mac, créée au premier usage avec le nom donné.
    static func ensurePairIdentity(_ d: Daemon, name: String?) throws -> PairIdentity {
        if let id = pairIdentity(d) { return id }
        guard let n = EspaceCode.normalizedName(name ?? NSFullUserName()) ?? EspaceCode.normalizedName(NSUserName()) else {
            throw AgtError.invalid("nom d'affichage attendu")
        }
        let id = PairIdentity.generate(name: n)
        try setSetting(d, pairIdentityKey, try JSONValue.from(id))
        return id
    }

    /// Nœud en marche et son identifiant de pair.
    static func runningNode() throws -> (NodeService, String) {
        guard let n = node else { throw AgtError.invalid("pair à pair indisponible") }
        guard n.available else { throw AgtError.invalid("le nœud pair à pair manque à cette copie de l'app (Contents/Helpers/agco-node)") }
        n.ensureRunning()
        guard n.waitReady(timeout: 20) else { throw AgtError.invalid(n.status.error ?? "le nœud pair à pair ne démarre pas (voir logs/node.log)") }
        let status = try pairRun { try n.call("status") }
        guard let id = status["id"] as? String else { throw AgtError.invalid("le nœud ne donne pas son identifiant") }
        return (n, id)
    }

    /// Erreurs du registre et du nœud rendues lisibles à l'app.
    static func pairRun<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let e as EspaceCryptoError { throw AgtError.invalid(e.description) }
        catch let e as NodeService.Failure { throw AgtError.invalid(e.description) }
    }

    static func pairTeam(_ store: PairStore, _ p: JSONValue?) throws -> PairLocalTeam {
        let id = try string(p, "equipe")
        guard let t = store.load().first(where: { $0.id == id }) else { throw AgtError.invalid("équipe pair à pair inconnue sur ce Mac") }
        return t
    }

    static func pairKeys() throws -> DeviceKeys { try deviceKeys(for: PairTeam.server) }

    static func pairStatusJSON(_ d: Daemon, _ store: PairStore) -> JSONValue {
        let id = pairIdentity(d)
        let keys = id != nil ? EspaceSecrets().get(EspaceSecrets.keysAccount(PairTeam.server)).flatMap { try? DeviceKeys(serialized: $0) } : nil
        var teams: [JSONValue] = []
        for t in store.load() {
            let admin = id.flatMap { i in (try? PairTeam.state(t))?.isAdmin(device: i.appareil) } ?? false
            teams.append(["id": .string(t.id), "name": .string(t.nom), "role": .string(admin ? "admin" : "membre"), "cree": .int(t.cree)])
        }
        var o: [String: JSONValue] = [
            "server": .string(PairTeam.server), "email": .string(id?.nom ?? ""), "accountID": .string(id?.compte ?? ""),
            "deviceName": .string(deviceName()), "natsURL": .string(""), "teams": .array(teams), "canCreateTeam": .bool(true),
            "cles": .string(keys?.kind.rawValue ?? "absentes"), "identite": .bool(id != nil),
            "relais": .array((d.setting(pairRelaysKey, as: [String].self) ?? []).map { .string($0) }),
        ]
        if let id, let fp = try? keys?.registryDevice(id: id.appareil, account: id.compte).fingerprint { o["empreinte"] = .string(fp) }
        var nodeJSON: [String: JSONValue] = ["disponible": .bool(node?.available ?? false), "en_marche": .bool(node?.running ?? false)]
        if let e = node?.status.error { nodeJSON["erreur"] = .string(e) }
        if node?.running == true, let status = try? node?.call("status", timeout: 3) {
            if let pid = status["id"] as? String { o["pair"] = .string(pid) }
            let relays = (status["relays"] as? [[String: Any]] ?? []).map { r -> JSONValue in
                ["id": .string(r["id"] as? String ?? ""), "reserve": .bool(r["reserved"] as? Bool ?? false)]
            }
            nodeJSON["relais"] = .array(relays)
            nodeJSON["connectes"] = .int(Int64((status["peers"] as? [Any])?.count ?? 0))
        }
        o["node"] = .object(nodeJSON)
        return .object(o)
    }

    static func registerPairMethods(_ d: Daemon) {
        let s = d.server
        guard let store = pairStore else { return }

        s.register("pair.status") { _ in pairStatusJSON(d, store) }

        // Création : ce Mac est le premier membre et l'admin. Le nom d'affichage est celui que verront les collègues.
        s.register("pair.equipe.creer") { p in
            let name = try string(p, "nom")
            let id = try ensurePairIdentity(d, name: p?["moi"]?.stringValue)
            let (_, pid) = try runningNode()
            let team = try pairRun {
                try pairQueue.sync {
                    let t = try PairTeam.create(name: name, identity: id, keys: try pairKeys(), pair: pid, mac: deviceName())
                    try store.save(store.load() + [t])
                    return t
                }
            }
            pairArrivals?.admit()
            AgtLog.shared.info("pair à pair : équipe \(team.id) créée")
            return ["equipe": .string(team.id)]
        }

        s.register("pair.equipe.etat") { p in
            guard let id = pairIdentity(d) else { throw AgtError.invalid("identité pair à pair absente") }
            let t = try pairTeam(store, p)
            return try JSONValue.from(try pairRun { try PairTeam.status(t, identity: id, keys: try pairKeys()) })
        }

        s.register("pair.equipe.invitations") { p in
            ["invitations": try JSONValue.from(PairTeam.pendingInvitations(try pairTeam(store, p)))]
        }

        // Lien d'invitation : rendu une fois, à envoyer par message direct. Le secret reste au trousseau, le nœud
        // le reçoit à chaque démarrage tant que le lien est ouvert.
        s.register("pair.inviter") { p in
            guard let id = pairIdentity(d) else { throw AgtError.invalid("identité pair à pair absente") }
            let teamID = try string(p, "equipe")
            let days = Int(p?["jours"]?.intValue ?? Int64(PairTeam.linkDays))
            let (n, pid) = try runningNode()
            let (team, inv, secret) = try pairRun {
                try pairQueue.sync {
                    var all = store.load()
                    guard let i = all.firstIndex(where: { $0.id == teamID }) else { throw AgtError.invalid("équipe pair à pair inconnue") }
                    let (inv, secret) = try PairTeam.invite(&all[i], identity: id, for: p?["pour"]?.stringValue, days: days)
                    try EspaceSecrets().set(secret.code, for: PairTeam.secretName(team: teamID, invitation: inv.id))
                    try store.save(all)
                    return (all[i], inv, secret)
                }
            }
            try pairRun { try openInvitation(n, inv, secret: secret) }
            pairArrivals?.wake()
            let relays = linkRelays(n)
            let link = PairInvitationLink(pair: pid, relays: relays.addresses, invitation: inv.id, code: secret.code, expire: inv.expire,
                                          team: team.nom, inviter: id.nom)
            var out: [String: JSONValue] = ["invitation": .string(inv.id), "lien": .string(link.url), "expire": .int(inv.expire)]
            if !relays.reserved {
                out["avertissement"] = .string(L("Aucun relais ne tient de place pour ce Mac : le lien ne marchera que sur le même réseau local."))
            }
            return .object(out)
        }

        // Annulation depuis Membres : le lien ne sert plus, son secret quitte le trousseau.
        s.register("pair.invitation.annuler") { p in
            let teamID = try string(p, "equipe"), invID = try string(p, "invitation")
            try pairQueue.sync {
                var all = store.load()
                guard let i = all.firstIndex(where: { $0.id == teamID }), let j = all[i].invitations.firstIndex(where: { $0.id == invID }) else {
                    throw AgtError.invalid("lien inconnu")
                }
                if all[i].invitations[j].etat == .ouverte { all[i].invitations[j].etat = .annulee }
                try store.save(all)
            }
            EspaceSecrets().delete(PairTeam.secretName(team: teamID, invitation: invID))
            _ = try? node?.call("cancel", ["nameplate": invID], timeout: 5)
            return ["annulee": .string(invID)]
        }

        // Arrivée par le lien : ce Mac s'apparie avec celui qui invite (relais ou réseau local), lui remet ses clés et
        // reçoit le registre signé où il est déjà inscrit.
        s.register("pair.rejoindre") { p in
            guard let link = PairInvitationLink(text: try string(p, "lien")) else { throw AgtError.invalid("lien d'invitation pair à pair illisible") }
            guard !link.expired() else { throw AgtError.invalid("ce lien a expiré : demande-en un nouveau") }
            let id = try ensurePairIdentity(d, name: p?["nom"]?.stringValue)
            let (n, pid) = try runningNode()
            guard pid != link.pair else { throw AgtError.invalid("ce lien vient de ce Mac") }
            let keys = try pairKeys()
            let request = PairArrivalRequest(appareil: try id.device(keys: keys, pair: pid), nom: id.nom, mac: deviceName())
            let r = try pairRun {
                try n.call("join", ["nameplate": link.invitation, "secret": link.code, "peer": link.pair, "addresses": link.circuitAddresses,
                                    "payload": try JSONEncoder().encode(request).base64EncodedString()], timeout: 180)
            }
            guard let b64 = r["payload"] as? String, let grant = Data(base64Encoded: b64) else { throw AgtError.invalid("le Mac qui invite n'a rien remis") }
            let team = try pairRun {
                try pairQueue.sync {
                    let t = try PairTeam.accept(grant: grant, link: link, identity: id, keys: keys, pair: pid)
                    var all = store.load().filter { $0.id != t.id }
                    all.append(t)
                    try store.save(all)
                    return t
                }
            }
            pairArrivals?.admit()
            AgtLog.shared.info("pair à pair : équipe \(team.id) rejointe, registre vérifié (\(team.entrees.count) entrées)")
            return ["equipe": .string(team.id), "nom": .string(team.nom)]
        }

        // Retrait en un geste : nouvelle époque, le nœud cesse aussitôt d'admettre ses Mac.
        s.register("pair.membre.retirer") { p in
            guard let id = pairIdentity(d) else { throw AgtError.invalid("identité pair à pair absente") }
            let teamID = try string(p, "equipe"), account = try string(p, "compte")
            if account == id.compte { return try leavePairTeam(store, teamID) }
            try pairRun {
                try pairQueue.sync {
                    var all = store.load()
                    guard let i = all.firstIndex(where: { $0.id == teamID }) else { throw AgtError.invalid("équipe pair à pair inconnue") }
                    try PairTeam.remove(&all[i], account: account, identity: id, keys: try pairKeys())
                    try store.save(all)
                }
            }
            pairArrivals?.admit()
            return ["retire": .string(account)]
        }

        s.register("pair.equipe.quitter") { p in try leavePairTeam(store, try string(p, "equipe")) }

        // Relais : la liste des réglages remplace celle du projet. Vide, on revient à celle du projet.
        s.register("pair.relais") { p in
            if let list = p?["relais"]?.stringArray {
                let clean = list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                for a in clean where !PairTeam.isRelayAddress(a) {
                    throw AgtError.invalid("adresse de relais attendue sous la forme /dns4/hôte/tcp/443/p2p/<identifiant> : \(a)")
                }
                try setSetting(d, pairRelaysKey, try JSONValue.from(clean))
                if node?.running == true { node?.restart() }
            }
            return ["relais": .array((d.setting(pairRelaysKey, as: [String].self) ?? []).map { .string($0) })]
        }
    }

    /// Quitter une équipe : elle quitte ce Mac, avec les secrets de ses liens. L'admin retire ensuite l'appareil du
    /// registre (nouvelle époque).
static func leavePairTeam(_ store: PairStore, _ teamID: String) throws -> JSONValue {
        let gone: PairLocalTeam? = try pairQueue.sync {
            let all = store.load()
            try store.save(all.filter { $0.id != teamID })
            return all.first { $0.id == teamID }
        }
        for inv in gone?.invitations ?? [] {
            EspaceSecrets().delete(PairTeam.secretName(team: teamID, invitation: inv.id))
            if inv.etat == .ouverte { _ = try? node?.call("cancel", ["nameplate": inv.id], timeout: 5) }
        }
        pairArrivals?.admit()
        if store.load().isEmpty { node?.stop() }
        return ["quittee": .string(teamID)]
    }

    /// Ouvre un lien sur le nœud pour le temps qui lui reste.
    static func openInvitation(_ n: NodeService, _ inv: PairInvitation, secret: InvitationSecret) throws {
        let left = max(1, (inv.expire - nowMs()) / 1000)
        _ = try n.call("invite", ["nameplate": inv.id, "secret": secret.code, "seconds": left, "deferred": true, "link": true])
    }

    /// Relais à mettre dans un lien : les trois premières adresses de chaque relais (QUIC et TCP sur 443, WebSocket),
    /// ceux qui tiennent une place pour ce Mac d'abord.
    static func linkRelays(_ n: NodeService) -> (addresses: [String], reserved: Bool) {
        let list = ((try? n.call("status"))?["relays"] as? [[String: Any]]) ?? []
        let sorted = list.sorted { ($0["reserved"] as? Bool ?? false) && !($1["reserved"] as? Bool ?? false) }
        let addresses = sorted.flatMap { ($0["addresses"] as? [String] ?? []).filter(PairTeam.isRelayAddress).prefix(3) }
        return (Array(addresses.prefix(9)), list.contains { $0["reserved"] as? Bool ?? false })
    }
}

/// `equipes.json` : les équipes pair à pair de ce Mac. Écrit en entier à chaque changement, en 600.
final class PairStore: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    init(url: URL) { self.url = url }

    struct File: Codable { var v = 1; var equipes: [PairLocalTeam] }

    func load() -> [PairLocalTeam] {
        lock.withLock {
            guard let d = try? Data(contentsOf: url) else { return [] }
            do { return try JSONDecoder().decode(File.self, from: d).equipes } catch {
                AgtLog.shared.error("pair à pair : \(url.lastPathComponent) illisible : \(error)")
                return []
            }
        }
    }

    func save(_ teams: [PairLocalTeam]) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            try enc.encode(File(equipes: teams)).write(to: url, options: .atomic)
            AgtPaths.chmod600(url)
        }
    }
}

/// Arrivées par lien, côté qui invite. Tant qu'un lien est ouvert, le démon attend auprès du nœud (`arrival`). À
/// l'arrivée, il vérifie les clés remises, inscrit l'arrivant au registre, remet la charge (`handover`), fait admettre
/// le nouveau Mac par le nœud et prévient : nom choisi et Mac, pour que l'admin retire en un geste qui n'est pas
/// attendu. Il repose aussi, à chaque démarrage du nœud, les pairs admis et les liens ouverts.
final class PairArrivals: @unchecked Sendable {
    let d: Daemon
    let node: NodeService
    let store: PairStore
    private let signal = DispatchSemaphore(value: 0)

    init(_ d: Daemon, node: NodeService, store: PairStore) { self.d = d; self.node = node; self.store = store }

    func start() {
        let t = Thread { [weak self] in self?.loop() }
        t.name = "agcod.pair.arrivees"
        t.qualityOfService = .utility
        t.start()
    }

    func wake() { signal.signal() }

    var hasOpenLinks: Bool { store.load().contains { $0.invitations.contains { $0.open() } } }

    private func loop() {
        while true {
            guard node.running, hasOpenLinks else { _ = signal.wait(timeout: .now() + 10); continue }
            do {
                let a = try node.call("arrival", nil, timeout: 300)
                handle(a)
            } catch NodeService.Failure.unreachable(let why) where why.hasPrefix("délai") {
                continue
            } catch {
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    func handle(_ a: [String: Any]) {
        guard let plate = a["nameplate"] as? String, let peer = a["id"] as? String else { return }
        let waiting = a["waiting"] as? Bool ?? false
        guard waiting else { return }   // invitation par code, hors lien : rien à préparer ici
        do {
            guard let id = Services.pairIdentity(d) else { throw AgtError.invalid("identité pair à pair absente") }
            guard let raw = (a["payload"] as? String).flatMap({ Data(base64Encoded: $0) }) else { throw AgtError.invalid("l'arrivant n'a pas remis ses clés") }
            let (grant, arrived, teamName) = try Services.pairQueue.sync { () throws -> (Data, PairArrivalRequest, String) in
                var all = store.load()
                guard let i = all.firstIndex(where: { $0.invitations.contains { $0.id == plate } }) else { throw AgtError.invalid("lien inconnu de ce Mac") }
                guard let code = EspaceSecrets().get(PairTeam.secretName(team: all[i].id, invitation: plate)) else {
                    throw AgtError.invalid("secret du lien absent du trousseau")
                }
                let r = try PairTeam.admit(&all[i], request: raw, peer: peer, invitation: plate, secret: try InvitationSecret(code: code),
                                           identity: id, keys: try Services.pairKeys())
                try store.save(all)
                EspaceSecrets().delete(PairTeam.secretName(team: all[i].id, invitation: plate))
                return (r.grant, r.arrived, all[i].nom)
            }
            _ = try node.call("handover", ["nameplate": plate, "payload": grant.base64EncodedString()])
            admit()
            AgtLog.shared.info("pair à pair : \(arrived.appareil.id) entré par le lien \(plate)")
            notify(L(format: "%@ a rejoint l'équipe %@", arrived.nom, teamName),
                   L(format: "Depuis « %@ », par ton lien. Si tu ne l'attendais pas, retire ce membre dans Réglages › Équipe › Membres.", arrived.mac))
        } catch {
            let why = (error as? EspaceCryptoError)?.description ?? "\(error)"
            AgtLog.shared.info("pair à pair : arrivée par le lien \(plate) refusée : \(why)")
            _ = try? node.call("handover", ["nameplate": plate, "refusal": oneLine(why, max: 200)])
        }
    }

    /// Pairs admis par le nœud : les Mac des équipes pair à pair de ce Mac.
    func admit() {
        guard node.running, let id = Services.pairIdentity(d) else { return }
        let peers = Array(Set(store.load().flatMap { PairTeam.peers($0, identity: id) })).sorted()
        do { _ = try node.call("allow", ["peers": peers]) } catch {
            AgtLog.shared.error("pair à pair : admission des pairs : \(error)")
        }
    }

    /// Le nœud vient de (re)démarrer : il ne garde ni pairs admis ni liens.
    func nodeReady() {
        admit()
        let now = nowMs()
        for t in store.load() {
            for inv in t.invitations where inv.open(now: now) {
                guard let code = EspaceSecrets().get(PairTeam.secretName(team: t.id, invitation: inv.id)),
                      let secret = try? InvitationSecret(code: code) else { continue }
                do { try Services.openInvitation(node, inv, secret: secret) } catch {
                    AgtLog.shared.error("pair à pair : lien \(inv.id) non rouvert : \(error)")
                }
            }
        }
        wake()
    }

    func notify(_ title: String, _ body: String) {
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "equipe"]))
    }
}
