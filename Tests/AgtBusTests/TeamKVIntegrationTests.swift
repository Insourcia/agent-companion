import AgtBus
import AgtCore
import Foundation
import GRDB
import Testing

/// Essai de bout en bout contre un `nats-server -js` jetable, lancé ici sur 127.0.0.1, port au hasard, données
/// dans un dossier temporaire. Jamais contre le bus d'équipe. Sauté si les binaires nats ne sont pas là
/// (`scripts/fetch-nats.sh` les pose dans `build/vendor`).
@Suite(.serialized) struct TeamKVIntegrationTests {
    static func binary(_ name: String) -> String? {
        let env = ProcessInfo.processInfo.environment
        if let p = env[name == "nats" ? "AGT_NATS" : "AGT_NATS_SERVER"], FileManager.default.isExecutableFile(atPath: p) { return p }
        // build/vendor du dépôt, ou du dépôt principal quand les tests tournent dans un worktree.
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            let p = dir.appendingPathComponent("build/vendor/\(name)").path
            if FileManager.default.isExecutableFile(atPath: p) { return p }
            dir.deleteLastPathComponent()
        }
        return ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static let available = binary("nats") != nil && binary("nats-server") != nil

    final class Server {
        let process = Process()
        let url: String
        let dir: URL

        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-team-kv-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let port = Int.random(in: 20_000...60_000)
            url = "nats://127.0.0.1:\(port)"
            process.executableURL = URL(fileURLWithPath: TeamKVIntegrationTests.binary("nats-server")!)
            process.arguments = ["-js", "-a", "127.0.0.1", "-p", "\(port)", "-sd", dir.appendingPathComponent("js").path, "-n", "agco-test-equipe"]
            let log = FileHandle(forWritingAtPath: "/dev/null")
            process.standardOutput = log; process.standardError = log
            try process.run()
            let nats = TeamKVIntegrationTests.binary("nats")!
            for _ in 0..<40 {
                if NatsCLI.run(nats, ["--server", url, "account", "info"], timeout: 3).0 == 0 { return }
                Thread.sleep(forTimeInterval: 0.25)
            }
            process.terminate()
            throw AgtError.internalError("nats-server de test injoignable sur \(url)")
        }

        deinit { if process.isRunning { process.terminate(); process.waitUntilExit() } }
    }

    static let root = "/Users/alice/dev/app"
    static let remote = "gitlab.com/acme/app"

    func database(now: Int64, name: String = "Alice", repos: String = #"["git@gitlab.com:acme/app.git"]"#) throws -> DatabasePool {
        let paths = AgtPaths(supportDir: FileManager.default.temporaryDirectory.appendingPathComponent("agco-team-\(UUID().uuidString)"))
        let pool = try AgtDatabase.openWriter(paths: paths)
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir) VALUES(1, '/p')")
            try db.execute(sql: "INSERT INTO projects(id, cwd) VALUES(1, ?), (2, '/Users/alice/perso/blog')", arguments: [Self.root])
            for (id, project) in [("s-suivie", 1), ("s-perso", 2)] {
                try db.execute(sql: """
                    INSERT INTO sessions(id, project_id, last_message_at, message_count, git_branch, first_prompt, cc_ai_title)
                    VALUES(?, ?, ?, 4, 'feat/export-timeouts', 'prompt privé : mot de passe hunter2', 'Relance du scraper')
                    """, arguments: [id, project, now - 600_000])
                try db.execute(sql: "INSERT INTO session_copies(session_id, profile_id, transcript_path, state) VALUES(?, 1, ?, 'identique')",
                               arguments: [id, "/p/\(id).jsonl"])
            }
            try db.execute(sql: "INSERT INTO files_touched(session_id, path, op, last_at, count) VALUES('s-suivie', ?, 'modification', 1, 1)",
                           arguments: [Self.root + "/src/scraper.py"])
            try db.execute(sql: "INSERT INTO text_fields(session_id, field, generated_value) VALUES('s-suivie', 'resume', 'Les timeouts du scraper écrivent à bob@example.com. Relances ajoutées. Reste les tests.')")
            for (k, v) in [("team.enabled", "true"), ("team.name", "\"\(name)\""), ("team.repos", repos)] {
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?)", arguments: [k, v])
            }
        }
        return pool
    }

    func setting(_ pool: DatabasePool, _ key: String, _ json: String) throws {
        try pool.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", arguments: [key, json]) }
    }

    @Test(.enabled(if: available, "binaires nats absents")) func publishesMatchesAndWithdrawsCardsOnALocalServer() throws {
        let server = try Server()
        let nats = Self.binary("nats")!
        let t0 = nowMs()
        let pool = try database(now: t0)
        let svc = TeamService(db: pool, natsPath: nats, bucket: "essai-cartes")
        let cfg = BusConfig(name: "essai", identity: "alice", url: server.url, stream: "AGENTS", marker: "", dir: server.dir, home: server.dir, local: true)
        svc.resolveBus = { _ in cfg }
        svc.repoInfo = { cwd in
            cwd == Self.root ? TeamRepoInfo(root: Self.root, remote: Self.remote, branch: "feat/export-timeouts")
                : TeamRepoInfo(root: cwd, remote: "github.com/alice/blog", branch: "main")
        }
        let kv = TeamKV(nats: nats, url: server.url, bucket: "essai-cartes")

        // Le seau n'est jamais créé d'office.
        try svc.tick(now: t0)
        #expect(svc.currentStatus().state == "seau_absent")
        #expect(!kv.bucketState().exists)
        _ = try svc.createBucket()
        let info = NatsCLI.run(nats, ["--server", server.url, "kv", "info", "essai-cartes"]).1
        #expect(info.contains("Maximum Age: 3d0h0m0s"))
        #expect(info.contains("History Kept: 1"))

        // Seule la session du dépôt suivi publie, et sa carte ne porte rien du transcript.
        try svc.tick(now: t0)
        #expect(svc.currentStatus().state == "actif")
        // Sans description d'espace, la liste de ce Mac fait foi, comme avant les espaces.
        #expect(svc.currentStatus().space == nil && svc.currentStatus().rules == [Self.remote])
        #expect(try kv.keys().filter { !TeamKeys.isReserved($0) } == ["alice.s-suivie"])
        #expect(try kv.keys().contains("_membre.alice"))
        let raw = try #require(try kv.get("alice.s-suivie"))
        let card = try #require(TeamCard.decode(raw))
        #expect(card.repo == Self.remote && card.files == ["src/scraper.py"] && card.name == "Alice")
        #expect(card.summary == "Les timeouts du scraper écrivent à <e-mail>. Relances ajoutées.")
        #expect(!raw.contains("hunter2") && !raw.contains("prompt privé") && !raw.contains("/Users/alice"))
        let firstAt = try pool.read { try Int64.fetchOne($0, sql: "SELECT published_at FROM team_published WHERE session_id='s-suivie'") }
        #expect(firstAt == t0)

        // Une minute ne s'est pas écoulée : rien n'est republié, même après un changement.
        try pool.write { try $0.execute(sql: "UPDATE text_fields SET generated_value='Autre résumé.' WHERE session_id='s-suivie'") }
        try svc.tick(now: t0 + 30_000)
        #expect(try pool.read { try Int64.fetchOne($0, sql: "SELECT published_at FROM team_published") } == t0)
        try svc.tick(now: t0 + 61_000)
        #expect(try pool.read { try Int64.fetchOne($0, sql: "SELECT published_at FROM team_published") } == t0 + 61_000)
        #expect(TeamCard.decode(try kv.get("alice.s-suivie") ?? "")?.summary == "Autre résumé.")

        // Carte d'un collègue sur la même branche : rapprochée au passage suivant de lecture (toutes les 2 min).
        let bob = TeamCard(person: "bob", name: "Bob", session: "b-1", repo: Self.remote, branch: "feat/export-timeouts",
                           title: "Timeouts du scraper", summary: nil, tags: [], files: ["src/scraper.py"], tickets: [],
                           state: "vivante", lastActivity: nil, updatedAt: t0)
        try kv.put(bob.key, try bob.encoded())
        // Une valeur étrangère au format est ignorée.
        try kv.put("carol.x", Data("pas une carte".utf8))
        try svc.tick(now: t0 + 3 * 60_000)
        let r = try pool.read { try TeamReport.load($0, days: 7, now: t0 + 3 * 60_000) }
        #expect(r.pairs == 1)
        #expect(r.items.first?.kind == "branche" && r.items.first?.otherName == "Bob")
        #expect(r.items.first?.evidence?.contains("src/scraper.py") == true)
        #expect(svc.currentStatus().colleagues == 1)

        // Session rendue discrète : sa carte quitte le seau.
        try setting(pool, "team.discreet", #"["s-suivie"]"#)
        try svc.tick(now: t0 + 4 * 60_000)
        #expect(try kv.get("alice.s-suivie") == nil)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM team_published") } == 0)

        // De nouveau visible, puis session supprimée : retirée aussi.
        try setting(pool, "team.discreet", "[]")
        try svc.tick(now: t0 + 5 * 60_000)
        #expect(try kv.get("alice.s-suivie") != nil)
        try pool.write { try $0.execute(sql: "UPDATE sessions SET deleted_at=? WHERE id='s-suivie'", arguments: [t0]) }
        try svc.tick(now: t0 + 6 * 60_000)
        #expect(try kv.get("alice.s-suivie") == nil)

        // Sans activité depuis plus de 12 h : retirée ; équipe désactivée : tout est retiré.
        try pool.write { try $0.execute(sql: "UPDATE sessions SET deleted_at=NULL WHERE id='s-suivie'") }
        try svc.tick(now: t0 + 7 * 60_000)
        #expect(try kv.get("alice.s-suivie") != nil)
        try svc.tick(now: t0 + 13 * 3_600_000)
        #expect(try kv.get("alice.s-suivie") == nil)
        try svc.tick(now: t0 + 8 * 60_000)
        #expect(try kv.get("alice.s-suivie") != nil)
        try setting(pool, "team.enabled", "false")
        try svc.tick(now: t0 + 9 * 60_000)
        #expect(svc.currentStatus().state == "desactive")
        #expect(try kv.keys().filter { $0.hasPrefix("alice.") }.isEmpty)
        #expect(try !kv.keys().contains("_membre.alice"))
        // Les clés des autres restent : celles de Bob, et la valeur étrangère.
        #expect(try kv.keys().contains("bob.b-1") && kv.keys().contains("carol.x"))
        _ = server
    }

    func service(_ pool: DatabasePool, identity: String, server: Server, bucket: String) -> TeamService {
        let svc = TeamService(db: pool, natsPath: Self.binary("nats")!, bucket: bucket)
        let cfg = BusConfig(name: "essai", identity: identity, url: server.url, stream: "AGENTS", marker: "", dir: server.dir, home: server.dir, local: true)
        svc.resolveBus = { _ in cfg }
        svc.repoInfo = { cwd in
            cwd == Self.root ? TeamRepoInfo(root: Self.root, remote: Self.remote, branch: "feat/export-timeouts")
                : TeamRepoInfo(root: cwd, remote: "github.com/\(identity)/blog", branch: "main")
        }
        return svc
    }

    /// Espace d'équipe de bout en bout : Alice crée l'espace avec une règle de groupe, Bob rejoint sans rien régler
    /// d'autre que l'activation, conflit d'écriture, réécriture à l'identique, recréation après expiration, accès.
    @Test(.enabled(if: available, "binaires nats absents")) func teamSpaceIsCreatedJoinedKeptAliveAndChecked() throws {
        let server = try Server()
        let nats = Self.binary("nats")!
        let bucket = "essai-espace"
        let kv = TeamKV(nats: nats, url: server.url, bucket: bucket)
        let t0 = nowMs()
        let alicePool = try database(now: t0, repos: "[]")
        let alice = service(alicePool, identity: "alice", server: server, bucket: bucket)

        #expect(try alice.spaceView().state == "seau_absent")
        // Sans règle de dépôt, rien n'est publié.
        try alice.tick(now: t0)
        #expect(alice.currentStatus().state == "seau_absent")

        // Création : le seau, puis la description ; une seconde création est refusée.
        let created = try alice.createSpace(name: "Acme", repos: ["https://gitlab.com/acme/"], now: t0)
        #expect(created.bus.name == "essai")
        let info = try kv.info()
        #expect(info.ttlHours == 72 && info.history == 1)
        let first = try #require(try kv.entry(TeamKeys.space))
        let space = try #require(TeamSpace.decode(first.value))
        #expect(space.name == "Acme" && space.repos == ["gitlab.com/acme"] && space.createdBy == "alice" && space.edition == 1)
        #expect(throws: AgtError.self) { try alice.createSpace(name: "Autre", repos: ["gitlab.com/autre"]) }
        let view = try alice.spaceView()
        #expect(view.state == "pret" && view.space == space && view.revision == first.revision)

        // Alice participe : la règle de groupe couvre gitlab.com/acme/app, pas son blog.
        try alice.tick(now: t0)
        #expect(alice.currentStatus().space == "Acme")
        #expect(alice.currentStatus().rules == ["gitlab.com/acme"])
        #expect(try kv.get("alice.s-suivie") != nil)
        #expect(try kv.get("alice.s-perso") == nil)
        let presence = try #require(TeamPresence.decode(Data((try kv.get("_membre.alice") ?? "").utf8)))
        #expect(presence.name == "Alice" && presence.cards == 1 && presence.version == AgtIdentity.version)

        // Bob rejoint : ni dépôt ni règle à régler, l'espace les donne.
        let bobPool = try database(now: t0, name: "Bob", repos: "[]")
        let bob = service(bobPool, identity: "bob", server: server, bucket: bucket)
        try bob.tick(now: t0 + 1_000)
        #expect(bob.currentStatus().state == "actif" && bob.currentStatus().space == "Acme")
        #expect(try kv.get("bob.s-suivie") != nil)
        #expect(try kv.get("_membre.bob") != nil)
        // Sa copie locale de la description est prise au passage.
        #expect(try bobPool.read { try TeamSpaceCache.load($0, bus: "essai", bucket: bucket) }?.space == space)

        // Les clés réservées ne sont jamais lues comme des cartes : un seul collègue vu de chaque côté.
        try alice.tick(now: t0 + 3 * 60_000)
        #expect(alice.currentStatus().colleagues == 1)
        let members = try alice.spaceView().members
        #expect(members.map(\.person) == ["alice", "bob"])
        #expect(members.map(\.cards) == [1, 1] && members[0].me && members[1].name == "Bob")

        // Conflit : Bob modifie l'espace ; Alice, qui avait l'édition 1 sous les yeux, est refusée.
        let byBob = try bob.updateSpace(name: "Acme équipe", repos: nil, edition: 1, now: t0 + 4 * 60_000)
        #expect(TeamSpace.decode(byBob.entry.value)?.edition == 2)
        do {
            _ = try alice.updateSpace(name: nil, repos: ["gitlab.com/acme", "github.com/acme"], edition: 1)
            Issue.record("la modification d'Alice aurait dû être refusée")
        } catch let e as AgtError {
            #expect(e.code == "conflit")
        }
        #expect(TeamSpace.decode(try #require(try kv.entry(TeamKeys.space)).value)?.name == "Acme équipe")
        // Écriture conditionnelle sur une révision dépassée : refusée par le serveur.
        #expect(throws: TeamKVError.self) { try kv.update(TeamKeys.space, Data("{}".utf8), revision: first.revision) }
        #expect(throws: TeamKVError.self) { try kv.create(TeamKeys.space, Data("{}".utf8)) }

        // Bob élargit les règles à un compte personnel d'Alice. Sur un bus en clair, quiconque écrit dans le seau peut
        // changer `_espace` : le Mac d'Alice ne suit la règle ajoutée qu'une fois qu'elle l'a acceptée.
        _ = try bob.updateSpace(name: nil, repos: ["gitlab.com/acme", "github.com/alice"], edition: 2, now: t0 + 5 * 60_000)
        #expect(try bob.spaceView().me.pendingRules == nil)   // celui qui a écrit la règle la suit
        try alice.tick(now: t0 + 8 * 60_000)
        #expect(alice.currentStatus().rules == ["gitlab.com/acme"] && alice.currentStatus().pending == ["github.com/alice"])
        #expect(try kv.get("alice.s-perso") == nil)
        let waiting = try alice.spaceView().me
        #expect(waiting.pendingRules == ["github.com/alice"] && waiting.rules == ["gitlab.com/acme"])
        try alice.acceptSpaceRules()
        try alice.tick(now: t0 + 11 * 60_000)
        #expect(alice.currentStatus().pending == nil && alice.currentStatus().rules == ["gitlab.com/acme", "github.com/alice"])
        #expect(try kv.get("alice.s-perso") != nil)
        // Resserrer une règle acceptée n'élargit rien : suivie sans nouvel accord.
        _ = try bob.updateSpace(name: nil, repos: ["gitlab.com/acme/app", "github.com/alice"], edition: 3, now: t0 + 12 * 60_000)
        try alice.tick(now: t0 + 15 * 60_000)
        #expect(alice.currentStatus().pending == nil && alice.currentStatus().rules == ["gitlab.com/acme/app", "github.com/alice"])

        // Réécriture à l'identique quand la description a plus de 24 h : même valeur, nouvelle révision.
        let before = try #require(try kv.entry(TeamKeys.space))
        try alice.tick(now: before.writtenAt + 25 * 3_600_000)
        let after = try #require(try kv.entry(TeamKeys.space))
        #expect(after.value == before.value && after.revision > before.revision)
        #expect(try alicePool.read { try TeamSpaceCache.load($0, bus: "essai", bucket: bucket) }?.space?.edition == 4)

        // Vérifier l'accès : écrit, relit, purge, et ne laisse rien.
        let check = try alice.checkAccess()
        #expect(check.check.ok && check.check.cleaned && check.check.latencyMs != nil)
        #expect(check.check.ttlHours == 72 && check.check.history == 1)
        #expect(try kv.entry("_verif.alice") == nil)
        #expect(try !kv.keys().contains("_verif.alice"))

        // Alice quitte l'équipe : ses clés partent, l'espace et les clés de Bob restent.
        try setting(alicePool, "team.enabled", "false")
        try alice.tick(now: t0 + 6 * 60_000)
        let keys = try kv.keys()
        #expect(!keys.contains("alice.s-suivie") && !keys.contains("_membre.alice"))
        #expect(keys.contains("_espace") && keys.contains("bob.s-suivie") && keys.contains("_membre.bob"))
        _ = server
    }

    /// Le seau efface la description comme le reste : le premier membre qui repasse la recrée depuis sa copie.
    @Test(.enabled(if: available, "binaires nats absents")) func anExpiredSpaceIsRecreatedFromTheLocalCopy() throws {
        let server = try Server()
        let nats = Self.binary("nats")!
        let bucket = "essai-court"
        let kv = TeamKV(nats: nats, url: server.url, bucket: bucket)
        try kv.createBucket(ttl: "2s")
        let t0 = nowMs()
        let pool = try database(now: t0, repos: "[]")
        let alice = service(pool, identity: "alice", server: server, bucket: bucket)
        let created = try alice.createSpace(name: "Acme", repos: ["gitlab.com/acme"], now: t0)

        var gone = false
        for _ in 0..<30 {
            if try kv.entry(TeamKeys.space) == nil { gone = true; break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        #expect(gone)
        #expect(try alice.spaceView().state == "sans_espace")

        try alice.tick(now: nowMs())
        let back = try #require(try kv.entry(TeamKeys.space))
        #expect(back.value == created.entry.value && back.revision > created.entry.revision)
        // Sans copie locale (un autre bus, un autre Mac jamais passé), rien n'est inventé.
        try pool.write { try $0.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [TeamSpaceCache.settingKey]) }
        let other = try database(now: t0, name: "Bob", repos: "[]")
        let bob = service(other, identity: "bob", server: server, bucket: bucket)
        for _ in 0..<30 {
            if try kv.entry(TeamKeys.space) == nil { break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        try bob.tick(now: nowMs())
        #expect(try kv.entry(TeamKeys.space) == nil)
        _ = server
    }
}
