@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Équipe, étape « observer » : carte, masquage, rapprochement, table et bilan. Jeux d'essai synthétiques.
@Suite struct TeamTests {
    static let home = "/Users/alice"
    static let root = "/Users/alice/dev/app"
    static let repo = TeamRepoInfo(root: root, remote: "gitlab.com/acme/app", branch: "feat/export")

    func input(_ id: String = "11111111-aaaa-bbbb-cccc-000000000001", title: String? = "Relance du scraper sur les timeouts",
               origin: TextOrigin = .claude, state: SessionState = .vivante, last: Int64? = 1_000_000_000,
               summary: String? = nil, files: [String] = [], prompt: String? = nil, branch: String? = "feat/export") -> TeamCardInput {
        TeamCardInput(session: id, title: title, titleOrigin: origin, state: state, lastMessageAt: last, sleptAt: nil,
                      gitBranch: branch, firstPrompt: prompt, summary: summary, tags: "python, scraper", files: files, cwd: Self.root)
    }

    func card(_ person: String, session: String = UUID().uuidString, repo: String = "gitlab.com/acme/app", branch: String? = "main",
              title: String? = nil, summary: String? = nil, files: [String] = [], tickets: [String] = [], tags: [String] = []) -> TeamCard {
        TeamCard(person: person, name: person.capitalized, session: session, repo: repo, branch: branch, title: title, summary: summary,
                 tags: tags, files: files, tickets: tickets, state: "vivante", lastActivity: 0, updatedAt: 0)
    }

    // MARK: Dépôt, chemins, tickets

    @Test func remoteURLsNormalizeToHostAndPath() {
        #expect(TeamRepo.normalize("git@gitlab.com:acme/app.git") == "gitlab.com/acme/app")
        #expect(TeamRepo.normalize("https://oauth2:glpat-secret@GitLab.com/acme/app.git/") == "gitlab.com/acme/app")
        #expect(TeamRepo.normalize("ssh://git@gitlab.com:2222/acme/app.git") == "gitlab.com/acme/app")
        #expect(TeamRepo.normalize("https://github.com/nina-dev/agent-companion") == "github.com/nina-dev/agent-companion")
        #expect(TeamRepo.normalize("gitlab.com/acme/app") == "gitlab.com/acme/app")
        #expect(TeamRepo.normalize("/Users/alice/dev/app") == nil)
        #expect(TeamRepo.normalize("") == nil)
    }

    @Test func filePathsBecomeRelativeAndOutsideFilesAreDropped() {
        #expect(TeamRepo.relative("/Users/alice/dev/app/src/scraper.py", root: Self.root) == "src/scraper.py")
        #expect(TeamRepo.relative("/Users/alice/dev/app/.claude/worktrees/agent-1/src/scraper.py", root: Self.root) == "src/scraper.py")
        #expect(TeamRepo.relative("/Users/alice/dev/application/x.py", root: Self.root) == nil)
        #expect(TeamRepo.relative("/Users/alice/.claude/CLAUDE.md", root: Self.root) == nil)
    }

    @Test func ticketsComeFromBranchAndFirstPrompt() {
        #expect(TeamTickets.extract(branch: "feature/CU-123a45b6u7k-export", prompt: nil) == ["cu:123a45b6u7k"])
        #expect(TeamTickets.extract(branch: "42-fix-login", prompt: "voir https://app.clickup.com/t/86c0abcde et https://gitlab.com/x/y/-/merge_requests/17")
                == ["cu:86c0abcde", "mr:17", "issue:42"])
        #expect(TeamTickets.extract(branch: "main", prompt: "UTF-8 #3 corrige le bug").isEmpty)
    }

    // MARK: Carte

    @Test func cardKeepsOnlyAllowedFieldsRedactedAndRelative() throws {
        let i = input(summary: "Écrit à bob@example.com depuis /Users/alice/dev/app avec le jeton sk-abcdefghijklmnop. Les retries passent. Troisième phrase non partagée.",
                      files: ["/Users/alice/dev/app/src/scraper.py", "/Users/alice/notes/perso.md", "/Users/alice/dev/app/src/scraper.py"],
                      prompt: "Mot de passe password=hunter2hunter2 et ticket CU-abc123def")
        let c = TeamCards.build(i, repo: Self.repo, person: "Alice", name: "Alice M.", now: 5_000, home: Self.home)
        #expect(c.key == "alice.11111111-aaaa-bbbb-cccc-000000000001")
        #expect(c.repo == "gitlab.com/acme/app")
        #expect(c.files == ["src/scraper.py"])
        #expect(c.tickets == ["cu:abc123def"])
        #expect(c.tags == ["python", "scraper"])
        let summary = try #require(c.summary)
        #expect(summary.contains("<e-mail>"))
        #expect(summary.contains("<secret>"))
        #expect(summary.contains("~/dev/app"))
        #expect(!summary.contains("Troisième"))
        // Rien du premier prompt ne part, sauf le ticket qu'on y a repéré.
        let json = String(decoding: try c.encoded(), as: UTF8.self)
        #expect(!json.contains("hunter2"))
        #expect(!json.contains("Mot de passe"))
        #expect(!json.contains("perso.md"))
        #expect(!json.contains("/Users/alice"))
        #expect(c.lastActivity == Int64(999_900_000))
        #expect(TeamCard.decode(json) == c)
    }

    @Test func aTitleTakenFromTheFirstPromptIsNotShared() {
        let c = TeamCards.build(input(title: "corrige le bug du client Dupont", origin: .premierPrompt), repo: Self.repo, person: "alice", name: "", now: 0)
        #expect(c.title == nil)
        #expect(c.name == "alice")
    }

    @Test func summaryKeepsTwoSentences() {
        #expect(TeamCards.twoSentences("Un. Deux ! Trois ?") == "Un. Deux !")
        #expect(TeamCards.twoSentences("Version 2.1 publiée. Suite.") == "Version 2.1 publiée. Suite.")
        #expect(TeamCards.twoSentences(String(repeating: "a", count: 500)).count == 320)
    }

    @Test func hashIgnoresTimestampsOnly() {
        var a = card("alice", session: "s1", title: "x")
        let h = a.contentHash
        a.updatedAt = 99; a.lastActivity = 12_345
        #expect(a.contentHash == h)
        a.files = ["src/a.py"]
        #expect(a.contentHash != h)
    }

    @Test func eligibilityAndPublishThrottling() {
        let now: Int64 = 100 * 3_600_000
        #expect(TeamCards.eligible(input(state: .vivante, last: 0), now: now))
        #expect(TeamCards.eligible(input(state: .arretee, last: now - 3_600_000), now: now))
        #expect(!TeamCards.eligible(input(state: .endormie, last: now - 13 * 3_600_000), now: now))
        #expect(!TeamCards.eligible(input(state: .archivee, last: now), now: now))
        var deleted = input(state: .vivante, last: now); deleted.deleted = true
        #expect(!TeamCards.eligible(deleted, now: now))

        let c = card("alice", session: "s1", title: "x")
        #expect(TeamPublish.decide(card: c, publishedHash: nil, publishedAt: nil, now: now) == .put)
        #expect(TeamPublish.decide(card: c, publishedHash: c.contentHash, publishedAt: now - 30_000, now: now) == .keep)
        #expect(TeamPublish.decide(card: c, publishedHash: "autre", publishedAt: now - 30_000, now: now) == .keep)
        #expect(TeamPublish.decide(card: c, publishedHash: "autre", publishedAt: now - 61_000, now: now) == .put)
        #expect(TeamPublish.decide(card: c, publishedHash: c.contentHash, publishedAt: now - TeamCards.refreshMs, now: now) == .put)
        #expect(TeamPublish.decide(card: nil, publishedHash: "h", publishedAt: now, now: now) == .delete)
        #expect(TeamPublish.decide(card: nil, publishedHash: nil, publishedAt: nil, now: now) == .keep)
    }

    // MARK: Rapprochement

    @Test func mechanicalSignalsComeFirst() throws {
        let t = try #require(TeamMatcher.match(card("alice", tickets: ["cu:abc123"]), card("bob", repo: "gitlab.com/acme/autre", tickets: ["cu:abc123"])))
        #expect(t.kind == "ticket" && t.score == 1)
        // Un numéro GitLab ne vaut que dans le même dépôt.
        #expect(TeamMatcher.match(card("alice", tickets: ["mr:4"]), card("bob", repo: "gitlab.com/acme/autre", tickets: ["mr:4"])) == nil)
        let b = try #require(TeamMatcher.match(card("alice", branch: "feat/export"), card("bob", branch: "feat/export")))
        #expect(b.kind == "branche")
        #expect(TeamMatcher.match(card("alice", branch: "main"), card("bob", branch: "main")) == nil)
        let f = try #require(TeamMatcher.match(card("alice", files: ["src/scraper.py", "package-lock.json"]),
                                               card("bob", files: ["src/scraper.py", "package-lock.json", "x.py"])))
        #expect(f.kind == "fichiers" && f.files == ["src/scraper.py"])
        #expect(TeamMatcher.match(card("alice", files: ["CLAUDE.md"]), card("bob", files: ["CLAUDE.md"])) == nil)
        // Ses propres cartes ne se rapprochent pas entre elles.
        #expect(TeamMatcher.match(card("alice", branch: "feat/x"), card("alice", branch: "feat/x")) == nil)
    }

    @Test func sharedWordsScoreTitleAndSummary() throws {
        let a = card("alice", title: "Scraper : relances sur les timeouts", summary: "Les timeouts du scraper Shopify font échouer le backfill.")
        let b = card("bob", title: "Backfill Shopify bloqué", summary: "Le scraper part en timeout pendant le backfill.")
        let m = try #require(TeamMatcher.match(a, b))
        #expect(m.kind == "mots")
        #expect(Set(m.words).isSuperset(of: ["scraper", "timeout", "backfill", "shopify"]))
        #expect(m.score >= TeamMatcher.minJaccard)
        let c = card("bob", title: "Page de tarifs", summary: "Nouvelle grille et bouton de paiement.")
        #expect(TeamMatcher.match(a, c) == nil)
        // Autre dépôt, pas de ticket : rien.
        #expect(TeamMatcher.match(a, card("bob", repo: "github.com/x/y", title: b.title, summary: b.summary)) == nil)
        #expect(TeamMatcher.words("Les élèves éditent des sessions") == ["eleve", "editent"])
    }

    // MARK: Table et bilan

    func db() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        return q
    }

    @Test func storeKeepsOneRowPerPairWithTheStrongestSignal() throws {
        let q = try db()
        let mine = card("alice", session: "m1", title: "Scraper timeouts")
        let other = card("bob", session: "o1", title: "Scraper timeouts backfill")
        let words = TeamMatch(kind: "mots", score: 0.4, mine: mine, other: other, tickets: [], files: [], words: ["scraper"], sameBranch: false)
        var files = words; files.kind = "fichiers"; files.score = 0.5; files.files = ["src/a.py"]
        try q.write { db in
            try TeamMatchStore.record(db, [files], now: 1_000)
            try TeamMatchStore.record(db, [words], now: 2_000)
        }
        let r = try q.read { try TeamReport.load($0, days: 7, now: 3_000) }
        #expect(r.pairs == 1)
        let item = try #require(r.items.first)
        #expect(item.kind == "fichiers" && item.score == 0.5)
        #expect(item.firstSeen == 1_000 && item.lastSeen == 2_000)
        #expect(item.otherName == "Bob")

        try q.write { try TeamMatchStore.setVerdict($0, id: item.id, verdict: "vrai", now: 4_000) }
        let r2 = try q.read { try TeamReport.load($0, days: 7, now: 5_000) }
        #expect(r2.verdicts["vrai"] == 1 && r2.byKind["fichiers"] == 1)
        let text = r2.render().joined(separator: "\n")
        #expect(text.contains("1 paire : fichiers 1"))
        #expect(text.contains("[vrai]"))
        #expect(throws: AgtError.self) { try q.write { try TeamMatchStore.setVerdict($0, id: item.id, verdict: "peut-être", now: 0) } }

        // Hors période, puis oubliée après 30 jours.
        #expect(try q.read { try TeamReport.load($0, days: 7, now: 2_000 + 8 * 86_400_000) }.pairs == 0)
        try q.write { try TeamMatchStore.prune($0, now: 2_000 + TeamMatchStore.retentionMs + 1) }
        #expect(try q.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM team_matches") } == 0)
    }

    @Test func inputsComeFromTheIndexWithoutTranscript() throws {
        let q = try db()
        let now: Int64 = 50 * 86_400_000
        try q.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir) VALUES(1, '/p')")
            try db.execute(sql: "INSERT INTO projects(id, cwd) VALUES(1, ?)", arguments: [Self.root])
            for (id, last) in [("s-recente", now - 3_600_000), ("s-ancienne", now - 2 * 86_400_000)] {
                try db.execute(sql: "INSERT INTO sessions(id, project_id, last_message_at, message_count, git_branch, first_prompt, cc_ai_title) VALUES(?,1,?,3,'feat/x','premier prompt','Titre de Claude')",
                               arguments: [id, last])
                try db.execute(sql: "INSERT INTO session_copies(session_id, profile_id, transcript_path, state) VALUES(?,1,?,'identique')", arguments: [id, "/p/\(id).jsonl"])
            }
            try db.execute(sql: "INSERT INTO files_touched(session_id, path, op, last_at, count) VALUES('s-recente', ?, 'modification', 2, 1)", arguments: [Self.root + "/a.py"])
            try db.execute(sql: "INSERT INTO files_touched(session_id, path, op, last_at, count) VALUES('s-recente', ?, 'lecture', 3, 1)", arguments: [Self.root + "/lu.py"])
            try db.execute(sql: "INSERT INTO text_fields(session_id, field, generated_value) VALUES('s-recente', 'resume', 'But. État.')")
        }
        let inputs = try q.read { try TeamCards.inputs($0, now: now) }
        #expect(inputs.map(\.session) == ["s-recente"])
        let i = try #require(inputs.first)
        #expect(i.files == [Self.root + "/a.py"])
        #expect(i.summary == "But. État.")
        #expect(i.state == .arretee && i.title == "Titre de Claude" && i.cwd == Self.root)
        let old = try q.read { try TeamCards.inputs($0, now: now, alsoSessions: ["s-ancienne", "s-inconnue"]) }
        #expect(!TeamCards.eligible(try #require(old.first { $0.session == "s-ancienne" }), now: now))
        #expect(old.first { $0.session == "s-inconnue" }?.deleted == true)
    }

    @Test func settingsAreOffByDefault() throws {
        let q = try db()
        let s = try q.read { try TeamSettings.load($0) }
        #expect(!s.enabled && s.repos.isEmpty && s.bus == nil)
        try q.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('team.repos', ?)", arguments: [#"["git@gitlab.com:acme/app.git"]"#])
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('team.enabled', 'true')")
        }
        let s2 = try q.read { try TeamSettings.load($0) }
        #expect(s2.enabled && s2.repos == ["gitlab.com/acme/app"])
    }
}
