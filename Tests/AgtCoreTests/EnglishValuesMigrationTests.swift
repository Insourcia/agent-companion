import AgtCore
import Foundation
import GRDB
import Testing

/// v27-english-values: a v26 database holding every French value the code used to store comes out with the
/// English values, English CHECK constraints, the same rows, valid foreign keys and a working full-text index.
@Suite struct EnglishValuesMigrationTests {
    static let v26 = "v26-premier-message"

    static var upToV26: [String] {
        let ids = AgtSchema.migrationIDs
        return Array(ids.prefix(through: ids.firstIndex(of: v26)!))
    }

    /// Rows covering each old value of each converted column, and each renamed settings key.
    static func seed(_ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO profiles(id, config_dir) VALUES(1, '/tmp/p1');
            INSERT INTO sessions(id) VALUES('s1'), ('s2');
            INSERT INTO session_copies(id, session_id, profile_id, transcript_path, state) VALUES
              (1, 's1', 1, '/t/1.jsonl', 'identique'), (2, 's1', 1, '/t/2.jsonl', 'en_retard'),
              (3, 's2', 1, '/t/3.jsonl', 'divergente'), (4, 's2', 1, '/t/4.jsonl', 'disparu'), (5, 's2', 1, '/t/5.jsonl', NULL);
            INSERT INTO messages(uuid, session_id, copy_id, text) VALUES('u1', 's1', 1, 'a'), ('u2', 's1', 2, 'b'), ('u3', 's2', 4, 'c');
            INSERT INTO copy_uuids(copy_id, uuid) VALUES(1, 'u1'), (1, 'u2'), (2, 'u1'), (3, 'u3'), (4, 'u3');
            INSERT INTO search_docs(rowid, session_id, message_uuid, kind, ts, body) VALUES
              (10, 's1', 'u1', 'prompt', 1, 'migrer le flamant'), (11, 's1', 'u2', 'reponse', 2, 'le flamant est rose'),
              (12, 's2', 'u3', 'outil', 3, 'Bash ls flamant');
            INSERT INTO search_fts(rowid, body) VALUES(10, 'migrer le flamant'), (11, 'le flamant est rose'), (12, 'Bash ls flamant');

            INSERT INTO llm_runs(id, task_type, session_id, status, trigger, failure_reason, fallback_of, started_at, job) VALUES
              (1, 'titre', 's1', 'echec', 'fond', 'interrompue (démon arrêté)', NULL, 1,
               '{"type":"titre","sessions":["s1"],"trigger":"fond","params":{}}'),
              (2, 'titre', 's1', 'ok', 'relance', NULL, 1, 2, '{"type":"titre","sessions":["s1"],"trigger":"relance","params":{}}'),
              (3, 'rapport', NULL, 'en_cours', 'manuel', NULL, NULL, 3, '{"type":"rapport","sessions":[],"trigger":"manuel","params":{"days":7}}'),
              (4, 'nettoyage', NULL, 'ok', 'cli', NULL, NULL, 4, NULL),
              (5, 'doublons', NULL, 'ok', 'manuel', NULL, NULL, 5, NULL),
              (6, 'recherche', NULL, 'ok', 'manuel', 'autre raison', NULL, 6, NULL),
              (7, 'journal', 's1', 'ok', 'fond', NULL, NULL, 7, '{"type":"journal","sessions":["s1"],"trigger":"fond","params":{}}'),
              (8, 'import', NULL, 'ok', 'reprise de l''existant (spec §13)', NULL, NULL, 8, NULL);
            INSERT INTO routing(task_type, chain) VALUES('titre', '[]'), ('rapport', '[]'), ('nettoyage', '[]'), ('doublons', '[]'),
              ('recherche', '[]'), ('journal', '[]');
            INSERT INTO analysis_results(id, run_id, kind) VALUES(1, 3, 'rapport'), (2, 4, 'nettoyage'), (3, 5, 'doublons'),
              (4, 6, 'recherche'), (5, 7, 'retrospective');
            INSERT INTO text_fields(session_id, field, generated_value, generated_run_id) VALUES
              ('s1', 'titre', 'T', 2), ('s1', 'resume', 'R', 7), ('s1', 'journal', 'J', 7), ('s1', 'etiquettes', 'E', 7), ('s1', 'notes', 'N', NULL);
            INSERT INTO open_points(id, session_id, text, origin, run_id) VALUES(1, 's1', 'a', 'machine', 7), (2, 's1', 'b', 'utilisateur', NULL);
            INSERT INTO files_touched(session_id, path, op) VALUES('s1', '/a', 'lecture'), ('s1', '/a', 'modification'), ('s1', '/b', 'ecriture');
            INSERT INTO sleep_states(session_id, reason) VALUES('s1', 'manuel'), ('s2', 'auto');

            INSERT INTO rooms(id, subject, animator_session_id, config_dir, cwd, participants, max_rounds, created_at, stop_reason) VALUES
              ('r1', 'x', 'a1', '/c', '/w', '[]', 3, 1, 'manuel'), ('r2', 'y', 'a2', '/c', '/w', '[]', 3, 1, 'budget');
            INSERT INTO room_invites(id, room_id, bus, handle, status, created_at) VALUES
              ('i1', 'r1', 'b', 'h1', 'attente', 1), ('i2', 'r1', 'b', 'h2', 'acceptee', 1), ('i3', 'r1', 'b', 'h3', 'refusee', 1),
              ('i4', 'r1', 'b', 'h4', 'retiree', 1), ('i5', 'r1', 'b', 'h5', 'close', 1);
            INSERT INTO room_guests(id, bus, owner, subject, status, created_at) VALUES
              ('g1', 'b', 'o', 's', 'attente', 1), ('g2', 'b', 'o', 's', 'acceptee', 1), ('g3', 'b', 'o', 's', 'refusee', 1),
              ('g4', 'b', 'o', 's', 'retiree', 1), ('g5', 'b', 'o', 's', 'close', 1);
            INSERT INTO room_inbox(id, room_id, session_id, author, text, created_at) VALUES(1, 'r1', 's1', 'a', 't', 1);
            INSERT INTO room_inbox(id, room_id, session_id, author, text, created_at, source, ref) VALUES(2, 'b #t', 's1', 'a', 't', 1, 'bus', 'b/s/1');
            INSERT INTO bus_autoreplies(bus_id, thread, sender, session_id, mode, msg_seq, status, created_at) VALUES
              ('b', 't', 'x', 's1', 'draft', 1, 'en_cours', 1), ('b', 't', 'x', 's1', 'draft', 2, 'brouillon', 1),
              ('b', 't', 'x', 's1', 'draft', 3, 'repris', 1), ('b', 't', 'x', 's1', 'draft', 4, 'ecarte', 1),
              ('b', 't', 'x', 's1', 'direct', 5, 'envoye', 1), ('b', 't', 'x', 's1', 'draft', 6, 'echec', 1),
              ('b', 't', 'x', 's1', 'draft', 7, 'ignore', 1);
            INSERT INTO team_matches(id, my_session, other_person, other_session, kind, verdict, first_seen, last_seen) VALUES
              (1, 's1', 'bob', 'o1', 'ticket', 'vrai', 1, 2), (2, 's1', 'bob', 'o2', 'branche', 'faux', 1, 2),
              (3, 's1', 'bob', 'o3', 'fichiers', NULL, 1, 2), (4, 's1', 'bob', 'o4', 'mots', NULL, 1, 2);

            INSERT INTO settings(key, value) VALUES
              ('espace.comptes', '[{"cree":1}]'), ('espace.ancres', '{"a":"b"}'), ('espace.tetes', '{"h":{"empreinte":"x","epoque":1}}'),
              ('espace.secrets', '["k"]'), ('espace.rejeu.espace-acme', '{"last":3}'), ('espace.rejeu.espace-b', '{}'),
              ('bus.espace.off', '["acme"]'), ('pair.identite', '{"appareil":"d","compte":"c","nom":"n"}'), ('pair.relais', '["r"]'),
              ('hibernation.policy', '"equilibre"'), ('hibernation.sensitivity', '"forte"'), ('team.enabled', 'true');
            """)
    }

    static func migrated() throws -> (DatabasePool, AgtPaths) {
        let paths = tempPaths()
        let old = try AgtDatabase.openWriter(paths: paths, knownMigrations: upToV26)
        try old.write { try seed($0) }
        try old.close()
        return (try AgtDatabase.openWriter(paths: paths), paths)
    }

    static func column(_ db: Database, _ sql: String) throws -> [String?] {
        try Row.fetchAll(db, sql: sql).map { $0[0] as String? }
    }

    @Test func everyOldValueBecomesEnglish() throws {
        let (pool, paths) = try Self.migrated()
        // The daemon backed the v26 database up before migrating.
        #expect(FileManager.default.fileExists(atPath: paths.backup(forVersion: Self.upToV26.count).path))
        try pool.read { db in
            #expect(try AgtDatabase.schemaVersion(db) == AgtSchema.version)
            #expect(try Self.column(db, "SELECT state FROM session_copies ORDER BY id") == ["identical", "behind", "diverged", "gone", nil])
            #expect(try Self.column(db, "SELECT kind FROM search_docs ORDER BY rowid") == ["prompt", "response", "tool"])
            #expect(try Self.column(db, "SELECT task_type FROM llm_runs ORDER BY id")
                    == ["title", "title", "report", "cleanup", "duplicates", "search", "journal", "import"])
            #expect(try Self.column(db, "SELECT status FROM llm_runs ORDER BY id") == ["failed", "ok", "in_progress", "ok", "ok", "ok", "ok", "ok"])
            #expect(try Self.column(db, "SELECT trigger FROM llm_runs ORDER BY id")
                    == ["background", "retry", "manual", "cli", "manual", "manual", "background", "import"])
            #expect(try Self.column(db, "SELECT failure_reason FROM llm_runs WHERE id IN (1, 6) ORDER BY id")
                    == ["interrupted (daemon stopped)", "autre raison"])
            let jobs = try Self.column(db, "SELECT job FROM llm_runs WHERE job IS NOT NULL ORDER BY id").compactMap { $0 }
            let decoded = try jobs.map { try JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8)) }
            #expect(decoded.map { $0["type"]?.stringValue } == ["title", "title", "report", "journal"])
            #expect(decoded.map { $0["trigger"]?.stringValue } == ["background", "retry", "manual", "background"])
            #expect(decoded[2]["params"]?["days"]?.intValue == 7)
            #expect(try Int.fetchOne(db, sql: "SELECT fallback_of FROM llm_runs WHERE id=2") == 1)
            #expect(try Self.column(db, "SELECT task_type FROM routing ORDER BY task_type")
                    == ["cleanup", "duplicates", "journal", "report", "search", "title"])
            #expect(try Self.column(db, "SELECT kind FROM analysis_results ORDER BY id") == ["report", "cleanup", "duplicates", "search", "retrospective"])
            #expect(try Self.column(db, "SELECT field FROM text_fields ORDER BY field") == ["journal", "notes", "summary", "tags", "title"])
            #expect(try Self.column(db, "SELECT origin FROM open_points ORDER BY id") == ["machine", "user"])
            #expect(try Self.column(db, "SELECT op FROM files_touched ORDER BY path, op") == ["edit", "read", "write"])
            #expect(try Self.column(db, "SELECT reason FROM sleep_states ORDER BY session_id") == ["manual", "auto"])
            #expect(try Self.column(db, "SELECT stop_reason FROM rooms ORDER BY id") == ["manual", "budget"])
            #expect(try Self.column(db, "SELECT status FROM room_invites ORDER BY id") == ["pending", "accepted", "declined", "left", "close"])
            #expect(try Self.column(db, "SELECT status FROM room_guests ORDER BY id") == ["pending", "accepted", "declined", "left", "close"])
            #expect(try Self.column(db, "SELECT source FROM room_inbox ORDER BY id") == ["room", "bus"])
            #expect(try Self.column(db, "SELECT ref FROM room_inbox ORDER BY id") == [nil, "b/s/1"])
            #expect(try Self.column(db, "SELECT status FROM bus_autoreplies ORDER BY msg_seq")
                    == ["in_progress", "draft", "used", "dismissed", "sent", "failed", "skipped"])
            #expect(try Self.column(db, "SELECT kind FROM team_matches ORDER BY id") == ["ticket", "branch", "files", "words"])
            #expect(try Self.column(db, "SELECT verdict FROM team_matches ORDER BY id") == ["true", "false", nil, nil])

            // `sleep_history.since` is written by v31 (start of the sleep history), not carried over from v26.
            let settings = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT key, value FROM settings WHERE key != 'sleep_history.since'").map {
                ($0["key"] as String, $0["value"] as String)
            })
            #expect(settings == [
                "space.accounts": #"[{"cree":1}]"#, "space.anchors": #"{"a":"b"}"#, "space.heads": #"{"h":{"empreinte":"x","epoque":1}}"#,
                "space.secret_names": #"["k"]"#, "space.replay.espace-acme": #"{"last":3}"#, "space.replay.espace-b": "{}",
                "bus.space.off": #"["acme"]"#, "peer.identity": #"{"appareil":"d","compte":"c","nom":"n"}"#, "peer.relays": #"["r"]"#,
                "hibernation.policy": #""balanced""#, "hibernation.sensitivity": #""strong""#, "team.enabled": "true",
            ])
        }
    }

    @Test func rowsForeignKeysAndFullTextSurvive() throws {
        let (pool, _) = try Self.migrated()
        try pool.read { db in
            let counts = try ["session_copies", "copy_uuids", "messages", "search_docs", "llm_runs", "text_fields", "open_points",
                              "sleep_states", "room_inbox", "team_matches"].map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") }
            #expect(counts == [5, 5, 3, 3, 8, 5, 2, 2, 2, 4])
            #expect(try Self.column(db, "SELECT CAST(copy_id AS TEXT) FROM messages ORDER BY uuid") == ["1", "2", "4"])
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            let hits = try Row.fetchAll(db, sql: """
                SELECT d.rowid, d.kind FROM search_fts JOIN search_docs d ON d.rowid = search_fts.rowid
                WHERE search_fts MATCH 'flamant' ORDER BY d.rowid
                """)
            #expect(hits.map { $0["kind"] as String } == ["prompt", "response", "tool"])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM search_fts WHERE search_fts MATCH 'rose'") == 1)
            let indexes = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index' AND sql IS NOT NULL"))
            for i in ["llm_runs_session", "llm_runs_status", "open_points_session", "search_docs_message", "search_docs_session",
                      "session_copies_session", "room_inbox_pending", "room_inbox_ref", "team_matches_seen"] {
                #expect(indexes.contains(i), "index \(i) missing")
            }
            #expect(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE name LIKE '%_new'").isEmpty)
        }
        // Foreign keys are enforced on the rebuilt tables, and deleting a copy still cascades.
        try pool.write { db in
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: "INSERT INTO open_points(session_id, text, origin, run_id) VALUES('s1', 'x', 'user', 999)")
            }
            try db.execute(sql: "DELETE FROM session_copies WHERE id=1")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM copy_uuids WHERE copy_id=1") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT copy_id FROM messages WHERE uuid='u1'") == nil)
        }
    }

    @Test func checksRejectOldValuesAndAcceptNewOnes() throws {
        let (pool, _) = try Self.migrated()
        let cases: [(table: String, insert: (String) -> String, old: [String], new: [String])] = [
            ("llm_runs", { "INSERT INTO llm_runs(status) VALUES('\($0)')" }, ["en_cours", "echec"], ["in_progress", "ok", "failed"]),
            ("open_points", { "INSERT INTO open_points(session_id, text, origin) VALUES('s1', 'x', '\($0)')" }, ["utilisateur"], ["machine", "user"]),
            ("text_fields", { "INSERT INTO text_fields(session_id, field) VALUES('s9', '\($0)')" },
             ["titre", "resume", "etiquettes"], ["title", "summary", "journal", "tags", "notes"]),
            ("search_docs", { "INSERT INTO search_docs(session_id, message_uuid, kind) VALUES('s', 'u', '\($0)')" },
             ["reponse", "outil"], ["prompt", "response", "tool"]),
            ("session_copies", { "INSERT INTO session_copies(session_id, profile_id, transcript_path, state) VALUES('s1', 1, '/n/\(UUID().uuidString)', '\($0)')" },
             ["identique", "en_retard", "divergente", "disparu"], ["identical", "behind", "diverged", "gone"]),
            ("sleep_states", { "INSERT INTO sleep_states(session_id, reason) VALUES('\(UUID().uuidString)', '\($0)')" }, ["manuel"], ["manual", "auto"]),
            ("team_matches", { "INSERT INTO team_matches(my_session, other_person, other_session, kind, first_seen, last_seen) VALUES('m', 'p', '\(UUID().uuidString)', '\($0)', 1, 1)" },
             ["branche", "fichiers", "mots"], ["ticket", "branch", "files", "words"]),
            ("team_matches", { "INSERT INTO team_matches(my_session, other_person, other_session, kind, verdict, first_seen, last_seen) VALUES('m', 'p', '\(UUID().uuidString)', 'ticket', '\($0)', 1, 1)" },
             ["vrai", "faux"], ["true", "false"]),
        ]
        try pool.write { db in
            for c in cases {
                for v in c.old { #expect(throws: DatabaseError.self, "\(c.table): \(v) accepted") { try db.execute(sql: c.insert(v)) } }
                for v in c.new { try db.execute(sql: c.insert(v)) }
            }
            try db.execute(sql: "INSERT INTO room_inbox(room_id, session_id, author, text, created_at) VALUES('r', 's', 'a', 't', 1)")
            #expect(try String.fetchOne(db, sql: "SELECT source FROM room_inbox ORDER BY id DESC LIMIT 1") == "room")
        }
    }

    /// Every policy and sensitivity value, one database each (a setting holds one value).
    @Test func hibernationSettingValues() throws {
        let pairs = [("hibernation.policy", "econome", "thrifty"), ("hibernation.policy", "equilibre", "balanced"),
                     ("hibernation.policy", "large", "wide"), ("hibernation.policy", "heures", "hours"),
                     ("hibernation.policy", "budget-30", "budget-30"), ("hibernation.sensitivity", "douce", "gentle"),
                     ("hibernation.sensitivity", "normale", "normal"), ("hibernation.sensitivity", "forte", "strong")]
        for (key, old, new) in pairs {
            let q = try DatabaseQueue()
            try AgtSchema.migrator(upTo: Self.upToV26.count).migrate(q)
            try q.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?)", arguments: [key, "\"\(old)\""]) }
            try AgtSchema.migrator.migrate(q)
            #expect(try q.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) } == "\"\(new)\"")
        }
    }

    @Test func freshDatabaseEndsWithEnglishChecks() throws {
        let pool = try AgtDatabase.openWriter(paths: tempPaths())
        let sql = try pool.read { db in
            try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND sql IS NOT NULL").joined(separator: "\n")
        }
        for french in ["'en_cours'", "'echec'", "'utilisateur'", "'titre'", "'etiquettes'", "'reponse'", "'outil'", "'identique'",
                       "'disparu'", "'manuel'", "'branche'", "'fichiers'", "'mots'", "'vrai'", "'faux'", "'salle'"] {
            #expect(!sql.contains(french), "\(french) still in the schema")
        }
        for english in ["'in_progress'", "'failed'", "'summary'", "'tags'", "'response'", "'tool'", "'identical'", "'gone'",
                        "'manual'", "'branch'", "'words'", "'true'", "DEFAULT 'room'"] {
            #expect(sql.contains(english), "\(english) missing from the schema")
        }
    }
}
