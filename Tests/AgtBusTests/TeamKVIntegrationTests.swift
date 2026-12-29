import AgtBus
import AgtCore
import Foundation
import GRDB
import Testing

/// End-to-end test against a throwaway `nats-server -js`, started here on 127.0.0.1, random port, data in a
/// temporary folder. Never against the team bus. Skipped if the nats binaries are missing
/// (`scripts/fetch-nats.sh` puts them in `build/vendor`).
@Suite(.serialized) struct TeamKVIntegrationTests {
    static func binary(_ name: String) -> String? {
        let env = ProcessInfo.processInfo.environment
        if let p = env[name == "nats" ? "AGT_NATS" : "AGT_NATS_SERVER"], FileManager.default.isExecutableFile(atPath: p) { return p }
        // build/vendor of the repository, or of the main repository when the tests run in a worktree.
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
                try db.execute(sql: "INSERT INTO session_copies(session_id, profile_id, transcript_path, state) VALUES(?, 1, ?, 'identical')",
                               arguments: [id, "/p/\(id).jsonl"])
            }
            try db.execute(sql: "INSERT INTO files_touched(session_id, path, op, last_at, count) VALUES('s-suivie', ?, 'edit', 1, 1)",
                           arguments: [Self.root + "/src/scraper.py"])
            try db.execute(sql: "INSERT INTO text_fields(session_id, field, generated_value) VALUES('s-suivie', 'summary', 'Les timeouts du scraper écrivent à bob@example.com. Relances ajoutées. Reste les tests.')")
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

        // The bucket is never created automatically.
        try svc.tick(now: t0)
        #expect(svc.currentStatus().state == "seau_absent")
        #expect(!kv.bucketState().exists)
        _ = try svc.createBucket()
        let info = NatsCLI.run(nats, ["--server", server.url, "kv", "info", "essai-cartes"]).1
        #expect(info.contains("Maximum Age: 3d0h0m0s"))
        #expect(info.contains("History Kept: 1"))

        // Only the session of the followed repository publishes, and its card carries nothing from the transcript.
        try svc.tick(now: t0)
        #expect(svc.currentStatus().state == "actif")
        // With no space description, this Mac's list is authoritative, as before spaces.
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

        // A minute has not passed: nothing is republished, even after a change.
        try pool.write { try $0.execute(sql: "UPDATE text_fields SET generated_value='Autre résumé.' WHERE session_id='s-suivie'") }
        try svc.tick(now: t0 + 30_000)
        #expect(try pool.read { try Int64.fetchOne($0, sql: "SELECT published_at FROM team_published") } == t0)
        try svc.tick(now: t0 + 61_000)
        #expect(try pool.read { try Int64.fetchOne($0, sql: "SELECT published_at FROM team_published") } == t0 + 61_000)
        #expect(TeamCard.decode(try kv.get("alice.s-suivie") ?? "")?.summary == "Autre résumé.")

        // A teammate's card on the same branch: matched on the next read pass (every 2 min).
        let bob = TeamCard(person: "bob", name: "Bob", session: "b-1", repo: Self.remote, branch: "feat/export-timeouts",
                           title: "Timeouts du scraper", summary: nil, tags: [], files: ["src/scraper.py"], tickets: [],
                           state: "vivante", lastActivity: nil, updatedAt: t0)
        try kv.put(bob.key, try bob.encoded())
        // A value in a foreign format is ignored.
        try kv.put("carol.x", Data("pas une carte".utf8))
        try svc.tick(now: t0 + 3 * 60_000)
        let r = try pool.read { try TeamReport.load($0, days: 7, now: t0 + 3 * 60_000) }
        #expect(r.pairs == 1)
        #expect(r.items.first?.kind == "branch" && r.items.first?.otherName == "Bob")
        #expect(r.items.first?.evidence?.contains("src/scraper.py") == true)
        #expect(svc.currentStatus().colleagues == 1)

        // Session made discreet: its card leaves the bucket.
        try setting(pool, "team.discreet", #"["s-suivie"]"#)
        try svc.tick(now: t0 + 4 * 60_000)
        #expect(try kv.get("alice.s-suivie") == nil)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM team_published") } == 0)

        // Visible again, then session deleted: removed as well.
        try setting(pool, "team.discreet", "[]")
        try svc.tick(now: t0 + 5 * 60_000)
        #expect(try kv.get("alice.s-suivie") != nil)
        try pool.write { try $0.execute(sql: "UPDATE sessions SET deleted_at=? WHERE id='s-suivie'", arguments: [t0]) }
        try svc.tick(now: t0 + 6 * 60_000)
        #expect(try kv.get("alice.s-suivie") == nil)

        // No activity for more than 12 h: removed; team disabled: everything is removed.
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
        // Other people's keys stay: Bob's, and the foreign value.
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

    /// Team space end to end: Alice creates the space with a group rule, Bob joins without setting anything other
    /// than activation, write conflict, identical rewrite, recreation after expiry, access.
    @Test(.enabled(if: available, "binaires nats absents")) func teamSpaceIsCreatedJoinedKeptAliveAndChecked() throws {
        let server = try Server()
        let nats = Self.binary("nats")!
        let bucket = "essai-espace"
        let kv = TeamKV(nats: nats, url: server.url, bucket: bucket)
        let t0 = nowMs()
        let alicePool = try database(now: t0, repos: "[]")
        let alice = service(alicePool, identity: "alice", server: server, bucket: bucket)

        #expect(try alice.spaceView().state == "seau_absent")
        // With no repository rule, nothing is published.
        try alice.tick(now: t0)
        #expect(alice.currentStatus().state == "seau_absent")

        // Creation: the bucket, then the description; a second creation is refused.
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

        // Alice takes part: the group rule covers gitlab.com/acme/app, not her blog.
        try alice.tick(now: t0)
        #expect(alice.currentStatus().space == "Acme")
        #expect(alice.currentStatus().rules == ["gitlab.com/acme"])
        #expect(try kv.get("alice.s-suivie") != nil)
        #expect(try kv.get("alice.s-perso") == nil)
        let presence = try #require(TeamPresence.decode(Data((try kv.get("_membre.alice") ?? "").utf8)))
        #expect(presence.name == "Alice" && presence.cards == 1 && presence.version == AgtIdentity.version)

        // Bob joins: no repository or rule to set, the space provides them.
        let bobPool = try database(now: t0, name: "Bob", repos: "[]")
        let bob = service(bobPool, identity: "bob", server: server, bucket: bucket)
        try bob.tick(now: t0 + 1_000)
        #expect(bob.currentStatus().state == "actif" && bob.currentStatus().space == "Acme")
        #expect(try kv.get("bob.s-suivie") != nil)
        #expect(try kv.get("_membre.bob") != nil)
        // His local copy of the description is taken along the way.
        #expect(try bobPool.read { try TeamSpaceCache.load($0, bus: "essai", bucket: bucket) }?.space == space)

        // Reserved keys are never read as cards: a single teammate seen on each side.
        try alice.tick(now: t0 + 3 * 60_000)
        #expect(alice.currentStatus().colleagues == 1)
        let members = try alice.spaceView().members
        #expect(members.map(\.person) == ["alice", "bob"])
        #expect(members.map(\.cards) == [1, 1] && members[0].me && members[1].name == "Bob")

        // Conflict: Bob edits the space; Alice, who was looking at edition 1, is refused.
        let byBob = try bob.updateSpace(name: "Acme équipe", repos: nil, edition: 1, now: t0 + 4 * 60_000)
        #expect(TeamSpace.decode(byBob.entry.value)?.edition == 2)
        do {
            _ = try alice.updateSpace(name: nil, repos: ["gitlab.com/acme", "github.com/acme"], edition: 1)
            Issue.record("la modification d'Alice aurait dû être refusée")
        } catch let e as AgtError {
            #expect(e.code == "conflict")
        }
        #expect(TeamSpace.decode(try #require(try kv.entry(TeamKeys.space)).value)?.name == "Acme équipe")
        // Conditional write on an outdated revision: refused by the server.
        #expect(throws: TeamKVError.self) { try kv.update(TeamKeys.space, Data("{}".utf8), revision: first.revision) }
        #expect(throws: TeamKVError.self) { try kv.create(TeamKeys.space, Data("{}".utf8)) }

        // Bob widens the rules to a personal account of Alice's. On a plaintext bus, anyone writing to the bucket can
        // change `_espace`: Alice's Mac only follows the added rule once she has accepted it.
        _ = try bob.updateSpace(name: nil, repos: ["gitlab.com/acme", "github.com/alice"], edition: 2, now: t0 + 5 * 60_000)
        #expect(try bob.spaceView().me.pendingRules == nil)   // whoever wrote the rule follows it
        try alice.tick(now: t0 + 8 * 60_000)
        #expect(alice.currentStatus().rules == ["gitlab.com/acme"] && alice.currentStatus().pending == ["github.com/alice"])
        #expect(try kv.get("alice.s-perso") == nil)
        let waiting = try alice.spaceView().me
        #expect(waiting.pendingRules == ["github.com/alice"] && waiting.rules == ["gitlab.com/acme"])
        try alice.acceptSpaceRules()
        try alice.tick(now: t0 + 11 * 60_000)
        #expect(alice.currentStatus().pending == nil && alice.currentStatus().rules == ["gitlab.com/acme", "github.com/alice"])
        #expect(try kv.get("alice.s-perso") != nil)
        // Narrowing an accepted rule widens nothing: followed without a new approval.
        _ = try bob.updateSpace(name: nil, repos: ["gitlab.com/acme/app", "github.com/alice"], edition: 3, now: t0 + 12 * 60_000)
        try alice.tick(now: t0 + 15 * 60_000)
        #expect(alice.currentStatus().pending == nil && alice.currentStatus().rules == ["gitlab.com/acme/app", "github.com/alice"])

        // Identical rewrite when the description is more than 24 h old: same value, new revision.
        let before = try #require(try kv.entry(TeamKeys.space))
        try alice.tick(now: before.writtenAt + 25 * 3_600_000)
        let after = try #require(try kv.entry(TeamKeys.space))
        #expect(after.value == before.value && after.revision > before.revision)
        #expect(try alicePool.read { try TeamSpaceCache.load($0, bus: "essai", bucket: bucket) }?.space?.edition == 4)

        // Checking access: writes, rereads, purges, and leaves nothing behind.
        let check = try alice.checkAccess()
        #expect(check.check.ok && check.check.cleaned && check.check.latencyMs != nil)
        #expect(check.check.ttlHours == 72 && check.check.history == 1)
        #expect(try kv.entry("_verif.alice") == nil)
        #expect(try !kv.keys().contains("_verif.alice"))

        // Alice leaves the team: her keys go, the space and Bob's keys stay.
        try setting(alicePool, "team.enabled", "false")
        try alice.tick(now: t0 + 6 * 60_000)
        let keys = try kv.keys()
        #expect(!keys.contains("alice.s-suivie") && !keys.contains("_membre.alice"))
        #expect(keys.contains("_espace") && keys.contains("bob.s-suivie") && keys.contains("_membre.bob"))
        _ = server
    }

    /// The bucket expires the description like everything else: the first member to come by recreates it from their copy.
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
        // Without a local copy (another bus, another Mac that never came by), nothing is made up.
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
