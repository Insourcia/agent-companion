import AgtBus
import AgtCore
import Foundation

/// Team kit (ticket "App: team kit"): publishing by an admin, proposals from members, pick-and-choose installation
/// on this Mac. The published kit is reread from the space on each request and kept as a local copy
/// (`kit/<team>/published.json`) to display it and flag a new version.
extension Services {
    /// Kit exchanges (downloads, `claude plugin`, `npx skills`) run one after the other, without blocking the
    /// registry's.
    static let kitQueue = DispatchQueue(label: "agcod.kit")

    /// Kit folder of a team. The identifier comes from the server, and this folder is deleted on sign-out: an
    /// identifier that does not have the expected shape (saved before the input check) does not escape `kit/`.
    static func kitDir(_ d: Daemon, team: String) -> URL {
        let safe = SpaceClient.validID(team) ? team : "invalide-" + team.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII }.map(String.init).joined().prefix(40)
        return d.paths.supportDir.appendingPathComponent("kit", isDirectory: true).appendingPathComponent(safe, isDirectory: true)
    }

    static func kitInstaller(_ d: Daemon, team: String, teamName: String) -> KitInstaller {
        KitInstaller(team: team, teamName: teamName, dir: kitDir(d, team: team), tools: KitTools.detect())
    }

    /// Objects of a team's kit, with the encrypted channel of the team's bus.
    static func kitStore(_ d: Daemon, natsPath: String, server: String, team: String) throws -> (store: SpaceKit, teamName: String) {
        let a = try spaceAccount(d, server)
        guard let t = a.teams.first(where: { $0.id == team }) else { throw AgtError.invalid(L(format: "unknown team on %@", server)) }
        let conn = try spaceNatsConn(d, server: server, team: team)
        let channel: SpaceChannel
        if let hub = spaceBuses, let c = hub.configs().first(where: { $0.name == BusConfig.spaceName(team: team) }), let ch = hub.channel(for: c) {
            channel = ch
        } else {
            channel = SpaceChannel(client: try teamClient(d, ["server": .string(server)]), team: team)
        }
        return (SpaceKit(nats: natsPath, conn: conn, channel: channel), t.name)
    }

    static func kitPublishedURL(_ d: Daemon, team: String) -> URL { KitInstaller.publishedURL(in: kitDir(d, team: team)) }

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

    // MARK: JSON for the app

    static func kitJSON(_ b: KitBundle) -> JSONValue {
        var o: [String: JSONValue] = [
            "version": .int(Int64(b.version)), "at": .int(b.publishedAt), "by": .string(b.publishedBy), "fingerprint": .string(b.digest),
            "plugins": .array(b.plugins.map { p in
                var e: [String: JSONValue] = ["name": .string(p.name), "version": .string(p.servedVersion), "mcp": .array(p.mcpServers.map { .string($0) }),
                                              "hooks": .bool(p.hasHooks), "files": .int(Int64(p.files.count))]
                if let d = p.description { e["description"] = .string(d) }
                return .object(e)
            }),
            "skills": .array(b.skills.map { s in
                var e: [String: JSONValue] = ["repo": .string(s.repo), "skills": .array(s.skills.map { .string($0) })]
                if let r = s.ref { e["ref"] = .string(r) }
                return .object(e)
            }),
            "secrets": .array(b.secrets.map { h in
                var e: [String: JSONValue] = ["key": .string(h.key)]
                if let p = h.plugin { e["plugin"] = .string(p) }
                if let v = h.bitwarden { e["bitwarden"] = .string(v) }
                if let n = h.note { e["note"] = .string(n) }
                return .object(e)
            }),
        ]
        if let n = b.note { o["note"] = .string(n) }
        if let md = b.claudeMd { o["claude_md"] = .string(md) }
        if let st = b.settings { o["settings"] = st }
        return .object(o)
    }

    static func kitStateJSON(_ s: KitInstallState) -> JSONValue {
        [
            "version": .int(Int64(s.version)), "fingerprint": .string(s.digest), "at": .int(s.installedAt),
            "choice": ["settings": .bool(s.choice.settings), "claude_md": .bool(s.choice.claudeMd),
                      "plugins": .array(s.choice.plugins.map { .string($0) }), "skills": .array(s.choice.skills.map { .string($0) }),
                      "profiles": .array(s.choice.profiles.map { .string($0) })],
            "conflicts": .array(s.conflicts.map { .string($0) }),
            "skills": .array(s.skills.keys.sorted().map { .string($0) }),
        ]
    }

    static func kitReportJSON(_ r: KitApplyReport) -> JSONValue {
        ["done": .array(r.done.map { .string($0) }), "errors": .array(r.errors.map { .string($0) }),
         "conflicts": .array(r.conflicts.map { .string($0) }), "restart": .bool(r.restartNeeded)]
    }

    /// Active Claude Code profiles on this Mac: where the kit can be installed.
    static func kitProfiles(_ d: Daemon) -> [ProfileRow] {
        ((try? d.db.read { try ProfileRow.fetchAll($0) }) ?? []).filter { $0.agent == "claude-code" && $0.enabled }
    }

    static func kitChoice(_ p: JSONValue?, _ d: Daemon) -> KitChoice {
        let c = p?["choice"]
        let profiles = c?["profiles"]?.stringArray ?? []
        return KitChoice(settings: c?["settings"]?.boolValue ?? false, claudeMd: c?["claude_md"]?.boolValue ?? false,
                         plugins: c?["plugins"]?.stringArray ?? [], skills: c?["skills"]?.stringArray ?? [],
                         profiles: profiles.isEmpty ? kitProfiles(d).map(\.configDir) : profiles)
    }

    /// State of a team's kit: published (reread from the space, or the local copy if the space does not respond),
    /// installed on this Mac, pending proposals.
    static func kitStatus(_ d: Daemon, natsPath: String, server: String, team: String) throws -> JSONValue {
        let (store, teamName) = try kitStore(d, natsPath: natsPath, server: server, team: team)
        let state = kitInstaller(d, team: team, teamName: teamName).loadState()
        var o: [String: JSONValue] = ["installed": kitStateJSON(state)]
        var published: KitBundle?
        do {
            published = try store.current()
            cacheKit(d, team: team, published)
            o["proposals"] = .array(try store.proposals().map { p in
                var e: [String: JSONValue] = ["id": .string(p.id), "by": .string(p.by), "at": .int(p.at), "base": .int(Int64(p.base)),
                                              "kit": kitJSON(p.bundle)]
                if let n = p.note { e["note"] = .string(n) }
                return .object(e)
            })
        } catch {
            published = cachedKit(d, team: team)
            o["error"] = .string(L(format: "space unreachable, local copy of the kit: %@", (error as? AgtError)?.message ?? "\(error)"))
        }
        if let published { o["published"] = kitJSON(published) }
        o["update_available"] = .bool(state.isInstalled && (published?.version ?? 0) != state.version)
        o["admin"] = .bool((try? store.channel.isAdmin()) == true)
        o["profiles"] = .array(kitProfiles(d).map { ["folder": .string($0.configDir), "name": .string($0.displayLabel)] })
        let tools = KitTools.detect()
        o["tools"] = ["claude": .bool(tools.claude != nil), "npx": .bool(tools.npx != nil)]
        return .object(o)
    }

    /// New published version of an installed kit: one notification, once per version.
    static func checkKitUpdates(_ d: Daemon, natsPath: String) {
        for a in spaceAccounts(d) {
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
                let title = L(format: "Team %@ kit: version %lld", t.name, Int64(kit.version))
                let body = kit.note ?? L("A new version is published. Settings › Team, Kit tab, to see and install it.")
                AgtLog.shared.info("kit \(t.id) : version \(kit.version) publiée (installée : \(state.version))")
                Services.mirrorToPhone(.team, title: title, body: body)
                if d.server.hasSubscribers {
                    d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "kit",
                                                                      "server": .string(a.server), "team": .string(t.id)]))
                }
            }
        }
    }

    static func registerKitMethods(_ d: Daemon, natsPath: String) {
        let s = d.server
        func target(_ p: JSONValue?) throws -> (server: String, team: String) {
            (try Space.normalizedServer(try string(p, "server")), try string(p, "team"))
        }
        func run<T>(_ body: () throws -> T) throws -> T {
            do { return try kitQueue.sync(execute: body) }
            catch let e as SpaceCryptoError { throw AgtError.invalid(e.description) }
            catch let e as SpaceError { throw AgtError.invalid(e.description) }
        }

        s.register("kit.status") { p in
            let (server, team) = try target(p)
            return try run { try kitStatus(d, natsPath: natsPath, server: server, team: team) }
        }

        // Direct publishing (admin) from a folder, or acceptance of a proposal.
        s.register("kit.publish") { p in
            let (server, team) = try target(p)
            let dir = URL(fileURLWithPath: (try string(p, "folder") as NSString).expandingTildeInPath)
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                var b = try KitFolder.read(dir)
                if let n = p?["note"]?.stringValue, !n.isEmpty { b.note = n }
                let published = try store.publish(b)
                cacheKit(d, team: team, published)
                return ["version": .int(Int64(published.version))]
            }
        }

        s.register("kit.propose") { p in
            let (server, team) = try target(p)
            let dir = URL(fileURLWithPath: (try string(p, "folder") as NSString).expandingTildeInPath)
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                let prop = try store.propose(try KitFolder.read(dir), note: p?["note"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
                return ["id": .string(prop.id)]
            }
        }

        s.register("kit.proposal.accept") { p in
            let (server, team) = try target(p)
            let id = try string(p, "id")
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                let published = try store.accept(id)
                cacheKit(d, team: team, published)
                return ["version": .int(Int64(published.version))]
            }
        }

        // Rejection (admin) or withdrawal by its author.
        s.register("kit.proposal.remove") { p in
            let (server, team) = try target(p)
            let id = try string(p, "id")
            return try run {
                try kitStore(d, natsPath: natsPath, server: server, team: team).store.removeProposal(id)
                return ["ok": .bool(true)]
            }
        }

        // Exports the published kit (or a proposal) into an empty folder, in the publishing format.
        s.register("kit.export") { p in
            let (server, team) = try target(p)
            let dir = URL(fileURLWithPath: (try string(p, "folder") as NSString).expandingTildeInPath)
            return try run {
                let (store, _) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                let bundle: KitBundle
                if let id = p?["proposal"]?.stringValue {
                    guard let prop = try store.proposals().first(where: { $0.id == id }) else { throw AgtError.notFound(L(format: "proposal %@ not found", id)) }
                    bundle = prop.bundle
                } else {
                    guard let b = try store.current() else { throw AgtError.notFound(L("no kit published for this team")) }
                    bundle = b
                }
                try KitFolder.write(bundle, to: dir)
                return ["folder": .string(dir.path)]
            }
        }

        // Installs or updates what the member ticked, with the published kit reread just now. `fingerprint`: the one
        // of the kit they were looking at; if the kit has changed since, nothing is done.
        s.register("kit.install") { p in
            let (server, team) = try target(p)
            let choice = kitChoice(p, d)
            return try run {
                let (store, teamName) = try kitStore(d, natsPath: natsPath, server: server, team: team)
                guard let kit = try store.current() else { throw AgtError.notFound(L("no kit published for this team")) }
                cacheKit(d, team: team, kit)
                if let seen = p?["fingerprint"]?.stringValue, seen != kit.digest {
                    throw AgtError.refused(L("the kit changed since it was shown: review it again before installing"))
                }
                let inst = kitInstaller(d, team: team, teamName: teamName)
                if inst.loadState().version > kit.version {
                    throw AgtError.refused(L(format: "the served kit (version %lld) is older than the installed one: nothing done", Int64(kit.version)))
                }
                let (state, report) = inst.apply(kit, choice: choice)
                AgtLog.shared.info("kit \(team) : version \(kit.version) appliquée, \(report.done.count) étape(s), \(report.errors.count) erreur(s)")
                return ["installed": kitStateJSON(state), "report": kitReportJSON(report)]
            }
        }

        // Removes everything the kit put on this Mac (works without the space).
        s.register("kit.uninstall") { p in
            let (server, team) = try target(p)
            return try run {
                let name = spaceAccounts(d).first { $0.server == server }?.teams.first { $0.id == team }?.name ?? team
                let (state, report) = kitInstaller(d, team: team, teamName: name).apply(nil, choice: .none)
                return ["installed": kitStateJSON(state), "report": kitReportJSON(report)]
            }
        }
    }
}
