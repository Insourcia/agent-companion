import AgtBus
import AgtCore
import Foundation

/// Kit d'équipe (ticket « App : kit d'équipe ») : publication par un admin, propositions des membres, installation
/// à la carte sur ce Mac. Le kit publié est relu dans l'espace à chaque demande et gardé en copie locale
/// (`kit/<équipe>/publie.json`) pour l'afficher et signaler une nouvelle version.
extension Services {
    /// Les échanges du kit (téléchargements, `claude plugin`, `npx skills`) passent l'un après l'autre, sans bloquer
    /// ceux du registre.
    static let kitQueue = DispatchQueue(label: "agcod.kit")

    /// Dossier du kit d'une équipe. L'identifiant vient du serveur, et ce dossier est supprimé à la déconnexion :
    /// un identifiant qui n'en a pas la forme (déjà enregistré avant le contrôle à l'entrée) ne sort pas de `kit/`.
    static func kitDir(_ d: Daemon, team: String) -> URL {
        let safe = EspaceClient.validID(team) ? team : "invalide-" + team.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII }.map(String.init).joined().prefix(40)
        return d.paths.supportDir.appendingPathComponent("kit", isDirectory: true).appendingPathComponent(safe, isDirectory: true)
    }

    static func kitInstaller(_ d: Daemon, team: String, teamName: String) -> KitInstaller {
        KitInstaller(team: team, teamName: teamName, dir: kitDir(d, team: team), tools: KitTools.detect())
    }

    /// Objets du kit d'une équipe, avec le canal chiffré du bus de l'équipe.
    static func kitStore(_ d: Daemon, natsPath: String, server: String, team: String) throws -> (store: EspaceKit, teamName: String) {
        let a = try espaceAccount(d, server)
        guard let t = a.teams.first(where: { $0.id == team }) else { throw AgtError.invalid("équipe inconnue sur \(server)") }
        let conn = try espaceNatsConn(d, server: server, team: team)
        let channel: EspaceChannel
        if let hub = espaceBuses, let c = hub.configs().first(where: { $0.name == BusConfig.espaceName(team: team) }), let ch = hub.channel(for: c) {
            channel = ch
        } else {
            channel = EspaceChannel(client: try teamClient(d, ["serveur": .string(server)]), team: team)
        }
        return (EspaceKit(nats: natsPath, conn: conn, channel: channel), t.name)
    }

    static func kitPublishedURL(_ d: Daemon, team: String) -> URL { kitDir(d, team: team).appendingPathComponent("publie.json") }

    static func cachedKit(_ d: Daemon, team: String) -> KitBundle? {
        try? JSONDecoder().decode(KitBundle.self, from: Data(contentsOf: kitPublishedURL(d, team: team)))
    }

    static func cacheKit(_ d: Daemon, team: String, _ b: KitBundle?) {
        let url = kitPublishedURL(d, team: team)
        if let b {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(b).write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: JSON pour l'app

    static func kitJSON(_ b: KitBundle) -> JSONValue {
        var o: [String: JSONValue] = [
            "version": .int(Int64(b.version)), "le": .int(b.publishedAt), "par": .string(b.publishedBy), "empreinte": .string(b.digest),
            "plugins": .array(b.plugins.map { p in
                var e: [String: JSONValue] = ["nom": .string(p.name), "version": .string(p.servedVersion), "mcp": .array(p.mcpServers.map { .string($0) }),
                                              "hooks": .bool(p.hasHooks), "fichiers": .int(Int64(p.files.count))]
                if let d = p.description { e["description"] = .string(d) }
                return .object(e)
            }),
            "skills": .array(b.skills.map { s in
                var e: [String: JSONValue] = ["depot": .string(s.depot), "skills": .array(s.skills.map { .string($0) })]
                if let r = s.ref { e["ref"] = .string(r) }
                return .object(e)
            }),
            "secrets": .array(b.secrets.map { h in
                var e: [String: JSONValue] = ["cle": .string(h.cle)]
                if let p = h.plugin { e["plugin"] = .string(p) }
                if let v = h.bitwarden { e["bitwarden"] = .string(v) }
                if let n = h.note { e["note"] = .string(n) }
                return .object(e)
            }),
        ]
        if let n = b.note { o["note"] = .string(n) }
        if let md = b.claudeMd { o["claude_md"] = .string(md) }
        if let st = b.settings { o["reglages"] = st }
        return .object(o)
    }

    static func kitStateJSON(_ s: KitInstallState) -> JSONValue {
        [
            "version": .int(Int64(s.version)), "empreinte": .string(s.digest), "le": .int(s.installedAt),
            "choix": ["reglages": .bool(s.choice.settings), "claude_md": .bool(s.choice.claudeMd),
                      "plugins": .array(s.choice.plugins.map { .string($0) }), "skills": .array(s.choice.skills.map { .string($0) }),
                      "profils": .array(s.choice.profiles.map { .string($0) })],
            "conflits": .array(s.conflicts.map { .string($0) }),
            "skills": .array(s.skills.keys.sorted().map { .string($0) }),
        ]
    }

    static func kitReportJSON(_ r: KitApplyReport) -> JSONValue {
        ["fait": .array(r.done.map { .string($0) }), "erreurs": .array(r.errors.map { .string($0) }),
         "conflits": .array(r.conflicts.map { .string($0) }), "redemarrer": .bool(r.restartNeeded)]
    }

    /// Profils Claude Code actifs de ce Mac : là où le kit peut s'installer.
    static func kitProfiles(_ d: Daemon) -> [ProfileRow] {
        ((try? d.db.read { try ProfileRow.fetchAll($0) }) ?? []).filter { $0.agent == "claude-code" && $0.enabled }
    }

    static func kitChoice(_ p: JSONValue?, _ d: Daemon) -> KitChoice {
        let c = p?["choix"]
        let profiles = c?["profils"]?.stringArray ?? []
        return KitChoice(settings: c?["reglages"]?.boolValue ?? false, claudeMd: c?["claude_md"]?.boolValue ?? false,
                         plugins: c?["plugins"]?.stringArray ?? [], skills: c?["skills"]?.stringArray ?? [],
                         profiles: profiles.isEmpty ? kitProfiles(d).map(\.configDir) : profiles)
    }

    /// État du kit d'une équipe : publié (relu dans l'espace, ou la copie locale si l'espace ne répond pas),
    /// installé sur ce Mac, propositions en attente.
    static func kitStatus(_ d: Daemon, natsPath: String, server: String, team: String) throws -> JSONValue {
        let (store, teamName) = try kitStore(d, natsPath: natsPath, server: server, team: team)
        let state = kitInstaller(d, team: team, teamName: teamName).loadState()
        var o: [String: JSONValue] = ["installe": kitStateJSON(state)]
        var published: KitBundle?
        do {
            published = try store.current()
            cacheKit(d, team: team, published)
            o["propositions"] = .array(try store.proposals().map { p in
                var e: [String: JSONValue] = ["id": .string(p.id), "par": .string(p.by), "le": .int(p.at), "base": .int(Int64(p.base)),
                                              "kit": kitJSON(p.bundle)]
                if let n = p.note { e["note"] = .string(n) }
                return .object(e)
            })
        } catch {
            published = cachedKit(d, team: team)
            o["erreur"] = .string("espace injoignable, copie locale du kit : \((error as? AgtError)?.message ?? "\(error)")")
        }
        if let published { o["publie"] = kitJSON(published) }
        o["maj"] = .bool(state.isInstalled && (published?.version ?? 0) != state.version)
        o["admin"] = .bool((try? store.channel.isAdmin()) == true)
        o["profils"] = .array(kitProfiles(d).map { ["dossier": .string($0.configDir), "nom": .string($0.displayLabel)] })
        let tools = KitTools.detect()
        o["outils"] = ["claude": .bool(tools.claude != nil), "npx": .bool(tools.npx != nil)]
        return .object(o)
    }

    /// Nouvelle version publiée d'un kit installé : une notification, une fois par version.
    static func checkKitUpdates(_ d: Daemon, natsPath: String) {
        for a in espaceAccounts(d) {
            for t in a.teams {
                let inst = kitInstaller(d, team: t.id, teamName: t.name)
                var state = inst.loadState()
                guard state.isInstalled else { continue }
                guard let (store, _) = try? kitStore(d, natsPath: natsPath, server: a.server, team: t.id),
                      let kit = try? kitQueue.sync(execute: { try store.current() }) else { continue }
                cacheKit(d, team: t.id, kit)
                guard kit.version != state.version, state.notifiedVersion != kit.version else { continue }
                state.notifiedVersion = kit.version
                try? inst.saveState(state)
                let title = L(format: "Kit de l'équipe %@ : version %lld", t.name, Int64(kit.version))
                let body = kit.note ?? L("Une nouvelle version est publiée. Réglages › Équipe, onglet Kit, pour la voir et l'installer.")
                AgtLog.shared.info("kit \(t.id) : version \(kit.version) publiée (installée : \(state.version))")
                if d.server.hasSubscribers {
                    d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "kit",
                                                                      "serveur": .string(a.server), "equipe": .string(t.id)]))
                }
            }
        }
    }

    static func registerKitMethods(_ d: Daemon, natsPath: String) {
        let s = d.server
        func target(_ p: JSONValue?) throws -> (server: String, team: String) {
            (try Espace.normalizedServer(try string(p, "serveur")), try string(p, "equipe"))
        }
        func run<T>(_ body: () throws -> T) throws -> T {
            do { return try kitQueue.sync(execute: body) }
            catch let e as EspaceCryptoError { throw AgtError.invalid(e.description) }
            catch let e as EspaceError { throw AgtError.invalid(e.description) }
        }

        s.register("kit.etat") { p in
            let (server, team) = try target(p)
            return try run { try kitStatus(d, natsPath: natsPath, server: server, team: team) }
        }

        // Publication directe (admin) depuis un dossier, ou acceptation d'une proposition.
        s.register("kit.publier") { p in
            let (server, team) = try target(p)
            let dir = URL(fileURLWithPath: (try string(p, "dossier") as NSString).expandingTildeInPath)
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                var b = try KitFolder.read(dir)
                if let n = p?["note"]?.stringValue, !n.isEmpty { b.note = n }
                let published = try store.publish(b)
                cacheKit(d, team: team, published)
                return ["version": .int(Int64(published.version))]
            }
        }

        s.register("kit.proposer") { p in
            let (server, team) = try target(p)
            let dir = URL(fileURLWithPath: (try string(p, "dossier") as NSString).expandingTildeInPath)
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                let prop = try store.propose(try KitFolder.read(dir), note: p?["note"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
                return ["id": .string(prop.id)]
            }
        }

        s.register("kit.proposition.accepter") { p in
            let (server, team) = try target(p)
            let id = try string(p, "id")
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                let published = try store.accept(id)
                cacheKit(d, team: team, published)
                return ["version": .int(Int64(published.version))]
            }
        }

        // Refus (admin) ou retrait par son auteur.
        s.register("kit.proposition.retirer") { p in
            let (server, team) = try target(p)
            let id = try string(p, "id")
            return try run {
                try kitStore(d, natsPath: natsPath, server: server, team: team).store.removeProposal(id)
                return ["ok": .bool(true)]
            }
        }

        // Exporte le kit publié (ou une proposition) dans un dossier vide, au format de publication.
        s.register("kit.exporter") { p in
            let (server, team) = try target(p)
            let dir = URL(fileURLWithPath: (try string(p, "dossier") as NSString).expandingTildeInPath)
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                let bundle: KitBundle
                if let id = p?["proposition"]?.stringValue {
                    guard let prop = try store.proposals().first(where: { $0.id == id }) else { throw AgtError.notFound("proposition \(id) introuvable") }
                    bundle = prop.bundle
                } else {
                    guard let b = try store.current() else { throw AgtError.notFound("aucun kit publié pour cette équipe") }
                    bundle = b
                }
                try KitFolder.write(bundle, to: dir)
                return ["dossier": .string(dir.path)]
            }
        }

        // Installe ou met à jour ce que le membre a coché, avec le kit publié relu à l'instant. `empreinte` : celle
        // du kit qu'il avait sous les yeux ; si le kit a changé depuis, rien n'est fait.
        s.register("kit.installer") { p in
            let (server, team) = try target(p)
            let choice = kitChoice(p, d)
            return try run {
                let (store, teamName) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                guard let kit = try store.current() else { throw AgtError.notFound("aucun kit publié pour cette équipe") }
                cacheKit(d, team: team, kit)
                if let seen = p?["empreinte"]?.stringValue, seen != kit.digest {
                    throw AgtError.refused("le kit a changé depuis l'affichage : relire avant d'installer")
                }
                let inst = kitInstaller(d, team: team, teamName: teamName)
                if inst.loadState().version > kit.version {
                    throw AgtError.refused("le kit servi (version \(kit.version)) est plus ancien que celui installé : rien n'est fait")
                }
                let (state, report) = inst.apply(kit, choice: choice)
                AgtLog.shared.info("kit \(team) : version \(kit.version) appliquée, \(report.done.count) étape(s), \(report.errors.count) erreur(s)")
                return ["installe": kitStateJSON(state), "bilan": kitReportJSON(report)]
            }
        }

        // Retire tout ce que le kit a posé sur ce Mac (fonctionne sans l'espace).
        s.register("kit.retirer") { p in
            let (server, team) = try target(p)
            return try run {
                let name = espaceAccounts(d).first { $0.server == server }?.teams.first { $0.id == team }?.name ?? team
                let (state, report) = kitInstaller(d, team: team, teamName: name).apply(nil, choice: .none)
                return ["installe": kitStateJSON(state), "bilan": kitReportJSON(report)]
            }
        }
    }
}
