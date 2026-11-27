@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Espace d'équipe : règles par espace de noms, description et présence dans le seau, clés réservées, membres,
/// entretien de `_espace` par écriture conditionnelle. Le seau est simulé (`FakeKV`).
@Suite struct TeamSpaceTests {
    /// Seau en mémoire : une valeur par clé, révision = séquence du flux, date d'écriture = `clock`.
    final class FakeKV: TeamKVStore {
        var entries: [String: TeamKVEntry] = [:]
        var seq: UInt64 = 0
        var clock: Int64 = 0
        var writes = 0
        /// Écriture d'un autre membre juste avant la nôtre : la course que l'écriture conditionnelle doit trancher.
        var beforeWrite: ((FakeKV) -> Void)?
        /// Faux : ce Mac n'a pas le droit d'écrire la description (membre non admin d'une équipe de l'espace).
        var writesSpace = true

        func set(_ key: String, _ value: Data) {
            seq += 1
            entries[key] = TeamKVEntry(key: key, value: value, revision: seq, writtenAt: clock)
        }

        func entry(_ key: String) throws -> TeamKVEntry? { entries[key] }

        func create(_ key: String, _ value: Data) throws {
            if let h = beforeWrite { beforeWrite = nil; h(self) }
            guard entries[key] == nil else { throw TeamKVError.conflict(key) }
            set(key, value); writes += 1
        }

        func update(_ key: String, _ value: Data, revision: UInt64) throws {
            if let h = beforeWrite { beforeWrite = nil; h(self) }
            guard let e = entries[key], e.revision == revision else { throw TeamKVError.conflict(key) }
            set(key, value); writes += 1
        }
    }

    static let hour: Int64 = 3_600_000

    func space(_ name: String = "Acme", repos: [String] = ["gitlab.com/acme"], edition: Int = 1, at: Int64 = 1_000) -> TeamSpace {
        var s = TeamSpace(name: name, repos: repos, by: "nina", at: at)
        s.edition = edition
        if edition > 1 { s.updatedBy = "victor"; s.updatedAt = at + Int64(edition) }
        return s
    }

    // MARK: Règles

    @Test func namespaceRulesMatchOnSegmentBoundaries() {
        #expect(TeamRules.matches("gitlab.com/acme/app", rule: "gitlab.com/acme"))
        #expect(TeamRules.matches("gitlab.com/acme/data/ingest-py", rule: "gitlab.com/acme"))
        #expect(TeamRules.matches("gitlab.com/acme/data/ingest-py", rule: "gitlab.com/acme/data"))
        #expect(TeamRules.matches("gitlab.com/acme/app", rule: "gitlab.com/acme/app"))
        #expect(TeamRules.matches("gitlab.com/Acme/App", rule: "gitlab.com/acme"))
        #expect(!TeamRules.matches("gitlab.com/acme-perso/app", rule: "gitlab.com/acme"))
        #expect(!TeamRules.matches("gitlab.com/acme", rule: "gitlab.com/acme/app"))
        #expect(!TeamRules.matches("github.com/acme/app", rule: "gitlab.com/acme"))
        #expect(TeamRules.follows("gitlab.com/acme/app", rules: ["github.com/x", "gitlab.com/acme"]))
        #expect(!TeamRules.follows("github.com/nina-dev/agent-companion", rules: ["gitlab.com/acme"]))
        #expect(!TeamRules.follows("gitlab.com/acme/app", rules: []))
    }

    @Test func rulesAreNormalizedDedupedAndCombined() throws {
        #expect(try TeamRules.validate(["https://gitlab.com/acme/", "git@gitlab.com:acme/app.git", " gitlab.com/Acme ", ""])
                == ["gitlab.com/acme", "gitlab.com/acme/app"])
        #expect(throws: AgtError.self) { try TeamRules.validate(["gitlab.com"]) }
        #expect(throws: AgtError.self) { try TeamRules.validate(["/Users/alice/dev"]) }
        #expect(TeamRules.effective(space: ["gitlab.com/acme"], local: ["gitlab.com/acme", "github.com/alice/outil"])
                == ["gitlab.com/acme", "github.com/alice/outil"])
        #expect(TeamRules.effective(space: [], local: ["gitlab.com/acme/app"]) == ["gitlab.com/acme/app"])
    }

    @Test func proposalsGroupKnownReposByNamespace() throws {
        let p = TeamRules.proposals(["gitlab.com/acme/app", "gitlab.com/acme/data/ingest-py", "gitlab.com/acme/data/warehouse",
                                     "github.com/nina-dev/agent-companion", "example.com/solo", "gitlab.com/acme/app"])
        #expect(p.map(\.rule) == ["github.com/nina-dev", "gitlab.com/acme", "gitlab.com/acme/data"])
        let top = try #require(p.first { $0.rule == "gitlab.com/acme" })
        #expect(top.depth == 1 && top.host == "gitlab.com" && top.path == "acme")
        #expect(top.repos == ["gitlab.com/acme/app", "gitlab.com/acme/data/ingest-py", "gitlab.com/acme/data/warehouse"])
        #expect(p.first { $0.rule == "gitlab.com/acme/data" }?.depth == 2)
        #expect(p.first { $0.rule == "gitlab.com/acme/data" }?.repos.count == 2)
    }

    // MARK: Description et présence

    @Test func spaceConfigRoundTripsWithSnakeCaseKeys() throws {
        let s = space()
        let data = try s.encoded()
        let json = String(decoding: data, as: UTF8.self)
        #expect(json == #"{"created_at":1000,"created_by":"nina","edition":1,"name":"Acme","repos":["gitlab.com/acme"],"updated_at":1000,"updated_by":"nina","v":1}"#)
        #expect(TeamSpace.decode(data) == s)
        #expect(TeamSpace.decode(Data(#"{"v":2,"name":"Futur","repos":[],"created_by":"x","created_at":1,"updated_by":"x","updated_at":1,"edition":1}"#.utf8)) == nil)
        #expect(TeamSpace.decode(Data("pas une description".utf8)) == nil)
        #expect(s.sameSpace(space(edition: 3)))
        #expect(!s.sameSpace(space(at: 2_000)))
        let v = try TeamSpace.validate(name: "  Équipe\nAcme ", repos: ["https://gitlab.com/acme"])
        #expect(v.name == "Équipe Acme" && v.repos == ["gitlab.com/acme"])
        #expect(throws: AgtError.self) { try TeamSpace.validate(name: " ", repos: ["gitlab.com/acme"]) }
        #expect(throws: AgtError.self) { try TeamSpace.validate(name: "X", repos: []) }
    }

    @Test func presenceIsRepublishedOnChangeAndEverySixHours() throws {
        let p = TeamPresence(person: "Nina", name: "Nina", version: "0.2.3", cards: 5, updatedAt: 0)
        #expect(p.key == "_membre.nina")
        let json = String(decoding: try p.encoded(), as: UTF8.self)
        #expect(json.contains(#""updated_at":0"#) && json.contains(#""cards":5"#) && json.contains(#""version":"0.2.3""#))
        #expect(TeamPresence.decode(try p.encoded()) == p)
        let now = 10 * Self.hour
        #expect(TeamPresence.shouldPublish(p, published: nil, now: now))
        #expect(!TeamPresence.shouldPublish(p, published: (p.identityHash, 5, now - Self.hour), now: now))
        #expect(TeamPresence.shouldPublish(p, published: (p.identityHash, 5, now - TeamPresence.refreshMs), now: now))
        var renamed = p; renamed.name = "Nina J."
        #expect(TeamPresence.shouldPublish(renamed, published: (p.identityHash, 5, now - 60_000), now: now))
        // Nombre de cartes changé : au plus une fois par demi-heure.
        #expect(!TeamPresence.shouldPublish(p, published: (p.identityHash, 4, now - 60_000), now: now))
        #expect(TeamPresence.shouldPublish(p, published: (p.identityHash, 4, now - TeamPresence.cardsChangeMs), now: now))
    }

    // MARK: Clés réservées et membres

    @Test func reservedKeysAreNeverCardsAndOwnKeysAreOnlyMine() {
        #expect(TeamKeys.isReserved("_espace") && TeamKeys.isReserved("_membre.victor") && TeamKeys.isReserved("_verif.nina"))
        #expect(!TeamKeys.isReserved("nina.4621dd8b"))
        #expect(TeamKeys.cardOwner("victor.s1") == "victor")
        #expect(TeamKeys.cardOwner("_membre.victor") == nil && TeamKeys.cardOwner("_espace") == nil)
        #expect(TeamKeys.isOwn("nina.s1", identity: "Nina") && TeamKeys.isOwn("_membre.nina", identity: "nina"))
        #expect(!TeamKeys.isOwn("_espace", identity: "nina"))
        #expect(!TeamKeys.isOwn("_membre.victor", identity: "nina") && !TeamKeys.isOwn("victor.s1", identity: "nina"))
        #expect(!TeamKeys.isOwn("ninaj.s1", identity: "nina"))
        // Une identité ne produit jamais une clé réservée : sinon ses cartes seraient ignorées de tous.
        #expect(TeamCard.keyPart("Élodie") == "elodie")
        #expect(!TeamCard.keyPart("_bot").hasPrefix("_") && !TeamCard.keyPart("#équipe").hasPrefix("_"))
        #expect(!TeamCard.key(person: "_x", session: "s").hasPrefix("_"))
        #expect(TeamCard.keyPart("nina") == "nina")
    }

    @Test func membersComeFromPresenceAndCardKeys() {
        func card(_ person: String, _ session: String, _ at: Int64) -> TeamCard {
            TeamCard(person: person, name: person.capitalized, session: session, repo: "gitlab.com/acme/app", branch: nil, title: nil,
                     summary: nil, tags: [], files: [], tickets: [], state: "vivante", lastActivity: nil, updatedAt: at)
        }
        let keys = ["_espace", "_membre.nina", "_membre.victor", "_verif.victor", "nina.s1", "nina.s2", "victor.v1", "lea.l1"]
        let presence = [TeamPresence(person: "nina", name: "Nina", version: "0.2.3", cards: 2, updatedAt: 10 * Self.hour + 123),
                        TeamPresence(person: "victor", name: "Victor", version: "0.2.2", cards: 9, updatedAt: 2 * Self.hour)]
        let m = TeamMember.list(keys: keys, presence: presence, cards: [card("victor", "v1", 5 * Self.hour + 299_999), card("lea", "l1", 3 * Self.hour)],
                                me: "Nina")
        #expect(m.map(\.person) == ["nina", "lea", "victor"])
        #expect(m[0].me && m[0].cards == 2 && m[0].lastSeen == 10 * Self.hour)
        // Le nombre de cartes vient des clés, la dernière trace de la carte la plus récente, arrondie à 5 min.
        #expect(m[2].cards == 1 && m[2].lastSeen == 5 * Self.hour && m[2].version == "0.2.2")
        // Une version d'avant les espaces publie des cartes sans présence : membre quand même.
        #expect(m[1].name == "Lea" && m[1].cards == 1 && m[1].version == nil && !m[1].me)
    }

    // MARK: Entretien de `_espace`

    @Test func freshDescriptionIsLeftAloneAndOldOneIsRewrittenIdentically() throws {
        let kv = FakeKV()
        let bytes = try space().encoded()
        kv.set(TeamKeys.space, bytes)
        kv.clock = 23 * Self.hour
        let fresh = try TeamSpaceKeeper.maintain(kv, cached: bytes, now: kv.clock)
        #expect(fresh.action == .none && kv.writes == 0 && fresh.space == space())

        kv.clock = 24 * Self.hour
        let r = try TeamSpaceKeeper.maintain(kv, cached: bytes, now: kv.clock)
        #expect(r.action == .refreshed)
        #expect(kv.writes == 1)
        let e = try #require(kv.entries[TeamKeys.space])
        #expect(e.value == bytes && e.revision == 2 && e.writtenAt == 24 * Self.hour)
        #expect(r.entry == e)
    }

    @Test func aStaleMemberNeverRevertsAnEdit() throws {
        let kv = FakeKV()
        let original = try space().encoded()
        kv.set(TeamKeys.space, original)
        kv.clock = 30 * Self.hour
        let edited = try space("Acme", repos: ["gitlab.com/acme", "github.com/acme"], edition: 2).encoded()
        // Victor modifie l'espace entre la lecture et la réécriture de Nina : la réécriture est refusée.
        kv.beforeWrite = { $0.set(TeamKeys.space, edited) }
        let r = try TeamSpaceKeeper.maintain(kv, cached: original, now: kv.clock)
        #expect(r.action == .lostRace)
        #expect(kv.entries[TeamKeys.space]?.value == edited)
        #expect(r.space?.edition == 2)
        // Plus tard, sa copie encore ancienne ne remplace pas la modification.
        let again = try TeamSpaceKeeper.maintain(kv, cached: original, now: kv.clock + 60_000)
        #expect(again.action == .none && kv.entries[TeamKeys.space]?.value == edited)
    }

    /// Sans le droit d'écrire la description, un Mac la lit et ne la réécrit ni ne la recrée : aux admins de l'entretenir.
    @Test func aMacThatMayNotWriteTheDescriptionOnlyReadsIt() throws {
        let kv = FakeKV()
        kv.writesSpace = false
        let bytes = try space().encoded()
        // Expirée du seau : pas recréée depuis la copie locale.
        #expect(try TeamSpaceKeeper.maintain(kv, cached: bytes, now: 0) == .init(entry: nil, space: nil, action: .none))
        // Vieille de plus de 24 h, ou plus ancienne que la copie locale : lue telle quelle.
        kv.set(TeamKeys.space, bytes)
        let newer = try space(edition: 3).encoded()
        let r = try TeamSpaceKeeper.maintain(kv, cached: newer, now: kv.clock + 30 * Self.hour)
        #expect(r.action == .none && r.space == TeamSpace.decode(bytes) && kv.writes == 0)
    }

    /// Règles ajoutées à l'espace par un autre : en attente tant que ce Mac ne les a pas acceptées.
    @Test func rulesAddedByAnotherWaitForAcceptance() {
        let accepted = ["gitlab.com/acme", "github.com/Acme/site"]
        let s = TeamSpaceAccepted.split(["gitlab.com/acme/app", "github.com/acme/site", "github.com/nina", "gitlab.com/acme-perso"],
                                        accepted: accepted)
        // Une règle plus étroite qu'une règle acceptée est suivie ; la casse ne compte pas ; un préfixe de nom ne couvre rien.
        #expect(s.followed == ["gitlab.com/acme/app", "github.com/acme/site"])
        #expect(s.pending == ["github.com/nina", "gitlab.com/acme-perso"])
        // Élargir une règle acceptée (du dépôt au groupe) demande un nouvel accord.
        #expect(TeamSpaceAccepted.split(["github.com/acme"], accepted: accepted).pending == ["github.com/acme"])
        let none = TeamSpaceAccepted.split([], accepted: accepted)
        #expect(none.followed.isEmpty && none.pending.isEmpty)
    }

    @Test func expiredDescriptionIsRecreatedFromTheLocalCopyOnce() throws {
        let kv = FakeKV()
        let bytes = try space().encoded()
        #expect(try TeamSpaceKeeper.maintain(kv, cached: nil, now: 0).action == .none)
        #expect(try TeamSpaceKeeper.maintain(kv, cached: Data("illisible".utf8), now: 0).action == .none)
        #expect(kv.writes == 0)
        let r = try TeamSpaceKeeper.maintain(kv, cached: bytes, now: 0)
        #expect(r.action == .recreated && kv.entries[TeamKeys.space]?.value == bytes)

        // Deux membres reviennent en même temps : un seul recrée, l'autre garde sa version.
        let other = FakeKV()
        let theirs = try space(edition: 2).encoded()
        other.beforeWrite = { $0.set(TeamKeys.space, theirs) }
        let lost = try TeamSpaceKeeper.maintain(other, cached: bytes, now: 0)
        #expect(lost.action == .lostRace && other.entries[TeamKeys.space]?.value == theirs)
    }

    @Test func aNewerEditionOfTheSameSpaceIsPutBackAfterAStaleRecreation() throws {
        let kv = FakeKV()
        kv.set(TeamKeys.space, try space(edition: 2).encoded())
        let mine = try space(repos: ["gitlab.com/acme", "github.com/acme"], edition: 3).encoded()
        let r = try TeamSpaceKeeper.maintain(kv, cached: mine, now: 0)
        #expect(r.action == .restored && kv.entries[TeamKeys.space]?.value == mine)
        // Un autre espace (créé ailleurs) n'est jamais remplacé, même d'une édition supérieure.
        let foreign = FakeKV()
        let theirs = try space(at: 9_999).encoded()
        foreign.set(TeamKeys.space, theirs)
        #expect(try TeamSpaceKeeper.maintain(foreign, cached: mine, now: 0).action == .none)
        #expect(foreign.entries[TeamKeys.space]?.value == theirs)
    }

    @Test func anUnknownFormatIsKeptAliveByteForByte() throws {
        let kv = FakeKV()
        let future = Data(#"{"v":2,"name":"Futur","regles":{"inclure":["gitlab.com/x"]}}"#.utf8)
        kv.set(TeamKeys.space, future)
        kv.clock = 25 * Self.hour
        let r = try TeamSpaceKeeper.maintain(kv, cached: try space().encoded(), now: kv.clock)
        #expect(r.action == .refreshed && r.space == nil)
        #expect(kv.entries[TeamKeys.space]?.value == future)
    }

    /// Ce que le démon envoie (`team.space`) est ce que l'app décode, clés en snake_case comprises.
    @Test func spaceViewRoundTripsThroughTheDaemonProtocol() throws {
        var v = TeamSpaceView(state: "pret", bucket: "agco-equipe",
                              me: .init(enabled: true, name: "Nina", status: "actif", published: 5,
                                        localRules: ["github.com/nina-dev/outil"], rules: ["gitlab.com/acme", "github.com/nina-dev/outil"]))
        v.bus = "acme"; v.identity = "nina"; v.space = space(edition: 2); v.revision = 42; v.writtenAt = 7
        v.members = [TeamMember(person: "nina", name: "Nina", lastSeen: 300_000, cards: 5, version: "0.2.3", me: true),
                     TeamMember(person: "victor", name: "Victor", lastSeen: nil, cards: 0, version: nil, me: false)]
        let json = try JSONValue.from(v)
        #expect(json["written_at"]?.intValue == 7 && json["me"]?["local_rules"]?.stringArray == ["github.com/nina-dev/outil"])
        #expect(json["space"]?["updated_by"]?.stringValue == "victor" && json["members"]?.arrayValue?.first?["last_seen"]?.intValue == 300_000)
        #expect(try json.decode(TeamSpaceView.self) == v)
        #expect(v.displayName("Victor") == "Victor" && v.displayName("lea") == "lea")
        let check = TeamAccessCheck(write: true, read: true, cleaned: true, latencyMs: 12, error: nil, ttlHours: 72, history: 1)
        #expect(try JSONValue.from(check)["latency_ms"]?.intValue == 12)
        #expect(try JSONValue.from(check).decode(TeamAccessCheck.self).ok)
    }

    @Test func cacheIsKeptPerBusAndBucket() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let value = String(decoding: try space().encoded(), as: UTF8.self)
        try q.write { try TeamSpaceCache(bus: "acme", bucket: "agco-equipe", value: value, revision: 7).save($0) }
        let c = try q.read { try TeamSpaceCache.load($0, bus: "acme", bucket: "agco-equipe") }
        #expect(c?.revision == 7 && c?.space == space())
        #expect(try q.read { try TeamSpaceCache.load($0, bus: "local", bucket: "agco-equipe") } == nil)
        #expect(try q.read { try TeamSpaceCache.load($0, bus: "acme", bucket: "autre") } == nil)
    }

    // MARK: Worktrees

    @Test func filesInLinkedWorktreesAreRelativeToTheirWorktree() throws {
        let porcelain = """
            worktree /Users/alice/Acme/app/.bare
            bare

            worktree /Users/alice/Acme/app/main
            HEAD 1111111111111111111111111111111111111111
            branch refs/heads/main

            worktree /Users/alice/Acme/app/feat-assistant-page-context
            HEAD 2222222222222222222222222222222222222222
            branch refs/heads/feat/assistant-page-context

            worktree /Users/alice/Acme/app/detache
            HEAD 3333333333333333333333333333333333333333
            detached

            """
        let w = TeamWorktree.parse(porcelain)
        #expect(w.map(\.path) == ["/Users/alice/Acme/app/main", "/Users/alice/Acme/app/feat-assistant-page-context",
                                  "/Users/alice/Acme/app/detache"])
        #expect(w.map(\.branch) == ["main", "feat/assistant-page-context", nil])
        let repo = TeamRepoInfo(root: "/Users/alice/Acme/app", remote: "gitlab.com/acme/app", branch: nil, worktrees: w)
        #expect(repo.relative("/Users/alice/Acme/app/feat-assistant-page-context/apps/web/src/page-context.ts") == "apps/web/src/page-context.ts")
        #expect(repo.relative("/Users/alice/Acme/app/CLAUDE.md") == "CLAUDE.md")
        #expect(repo.relative("/Users/alice/Acme/application/x.ts") == nil)

        // La branche de la carte : celle du worktree modifié en dernier, pas le HEAD du dépôt nu que Claude Code a noté.
        let i = TeamCardInput(session: "4621dd8b", title: "Contexte de l'assistant IA", titleOrigin: .claude, state: .vivante,
                              lastMessageAt: 1, sleptAt: nil, gitBranch: "main", firstPrompt: nil, summary: nil, tags: nil,
                              files: ["/private/tmp/scratchpad/x.png",
                                      "/Users/alice/Acme/app/feat-assistant-page-context/apps/web/src/lib/ai-chat/page-context.ts"],
                              cwd: "/Users/alice/Acme/app")
        let c = TeamCards.build(i, repo: repo, person: "alice", name: "Alice", now: 0, home: "/Users/alice")
        #expect(c.branch == "feat/assistant-page-context")
        #expect(c.files == ["apps/web/src/lib/ai-chat/page-context.ts"])
        // Fichier à la racine du dépôt principal : la branche notée par Claude Code reste.
        let plain = TeamRepoInfo(root: "/r", remote: "gitlab.com/x/y", branch: "dev", worktrees: [TeamWorktree(path: "/r", branch: "dev")])
        var j = i; j.files = ["/r/a.py"]; j.gitBranch = "feat/y"
        #expect(TeamCards.build(j, repo: plain, person: "a", name: "", now: 0).branch == "feat/y")
    }

    @Test func liveProcessDirectoryComesFirstThenTheOthers() {
        let i = TeamCardInput(session: "s", title: nil, titleOrigin: .aucun, state: .vivante, lastMessageAt: nil, sleptAt: nil,
                              gitBranch: nil, firstPrompt: nil, summary: nil, tags: nil, files: [], cwd: "/vivant",
                              fallbackCwds: ["/session", "/vivant", "", "/projet"])
        #expect(i.cwds == ["/vivant", "/session", "/projet"])
    }
}
