import AgtCore
import Foundation
import GRDB
import Testing

func tempPaths() -> AgtPaths {
    AgtPaths(supportDir: FileManager.default.temporaryDirectory.appendingPathComponent("agco-tests-\(UUID().uuidString)"))
}

@Suite struct SchemaTests {
    @Test func freshDatabaseHasAllTablesAndFTS() throws {
        let paths = tempPaths()
        let pool = try AgtDatabase.openWriter(paths: paths)
        let tables = try pool.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'")
        }
        for t in ["profiles", "sessions", "session_copies", "messages", "search_docs", "search_fts", "text_fields",
                  "open_points", "live_processes", "sleep_states", "iterm_snapshots", "llm_runs", "routing",
                  "bus_messages", "quota_readings", "ingest_errors", "settings", "profile_accounts"] {
            #expect(tables.contains(t), "table \(t) manquante")
        }
        #expect(try pool.read { try AgtDatabase.schemaVersion($0) } == AgtSchema.version)
        let perms = try FileManager.default.attributesOfItem(atPath: paths.database.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        let dirPerms = try FileManager.default.attributesOfItem(atPath: paths.supportDir.path)[.posixPermissions] as? Int
        #expect(dirPerms == 0o700)
    }

    @Test func tokenizerKeepsPathsWhole() throws {
        let pool = try AgtDatabase.openWriter(paths: tempPaths())
        try pool.write { db in
            try db.execute(sql: "INSERT INTO search_docs(rowid, session_id, message_uuid, kind, ts, body) VALUES(1,'s','u','outil',0,'lancer notion-summarizer.py maintenant')")
            try db.execute(sql: "INSERT INTO search_fts(rowid, body) VALUES(1,'lancer notion-summarizer.py maintenant')")
        }
        let n = try pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM search_fts WHERE search_fts MATCH ?", arguments: ["\"notion-summarizer.py\""])
        }
        #expect(n == 1)
    }

    @Test func refusesNewerSchema() throws {
        let paths = tempPaths()
        let pool = try AgtDatabase.openWriter(paths: paths)
        try pool.write { db in try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES('v99-futur')") }
        try pool.close()
        #expect(throws: AgtDatabaseError.self) { try AgtDatabase.openWriter(paths: paths) }
    }

    @Test func backupBeforeMigrating() throws {
        let paths = tempPaths()
        let pool = try AgtDatabase.openWriter(paths: paths, knownMigrations: Array(AgtSchema.migrationIDs.prefix(1)))
        try pool.write { db in try db.execute(sql: "INSERT INTO settings(key, value) VALUES('t', '1')") }
        try pool.close()
        // Démon plus récent : une migration de plus à appliquer.
        let newer = Array(AgtSchema.migrationIDs.prefix(1)) + ["v1-socle-test"]
        _ = try? AgtDatabase.openWriter(paths: paths, knownMigrations: newer)
        #expect(FileManager.default.fileExists(atPath: paths.backup(forVersion: 1).path))
        let bak = try DatabaseQueue(path: paths.backup(forVersion: 1).path)
        #expect(try bak.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='t'") } == "1")
    }

    @Test func keepsOnlyTheLatestBackups() throws {
        let paths = tempPaths()
        let ids = AgtSchema.migrationIDs
        try AgtDatabase.openWriter(paths: paths, knownMigrations: Array(ids.prefix(11))).close()
        // Copies laissées par des migrations plus anciennes : `bak-10` doit passer avant `bak-9`, que l'ordre des noms
        // mettrait devant. Plus un fichier voisin qui n'est pas une copie.
        for v in [2, 9, 10] { FileManager.default.createFile(atPath: paths.backup(forVersion: v).path, contents: Data()) }
        let notes = paths.supportDir.appendingPathComponent("agent-companion.sqlite.bak-notes")
        FileManager.default.createFile(atPath: notes.path, contents: Data())

        try AgtDatabase.openWriter(paths: paths, knownMigrations: Array(ids.prefix(12))).close()

        #expect(AgtDatabase.backupsKept == 3)
        #expect(paths.backups() == [11, 10, 9].map { paths.backup(forVersion: $0) })
        #expect(!FileManager.default.fileExists(atPath: paths.backup(forVersion: 2).path))
        #expect(FileManager.default.fileExists(atPath: notes.path))
        #expect(try AgtDatabase.openReader(paths: paths).read { try AgtDatabase.schemaVersion($0) } == 12)
    }

    @Test func failedMigrationKeepsEveryBackup() throws {
        let paths = tempPaths()
        let ids = AgtSchema.migrationIDs
        let pool = try AgtDatabase.openWriter(paths: paths, knownMigrations: Array(ids.prefix(4)))
        // La colonne que v5 ajoute existe déjà : v5 échoue, après la copie.
        try pool.write { db in try db.execute(sql: "ALTER TABLE bus_messages ADD COLUMN scope TEXT") }
        try pool.close()
        for v in 1...3 { FileManager.default.createFile(atPath: paths.backup(forVersion: v).path, contents: Data()) }

        #expect(throws: (any Error).self) { try AgtDatabase.openWriter(paths: paths, knownMigrations: Array(ids.prefix(5))) }

        #expect(paths.backups() == [4, 3, 2, 1].map { paths.backup(forVersion: $0) })
    }
}
