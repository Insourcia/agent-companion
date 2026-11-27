import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// Comptes vus par dossier (schéma v9) : un dossier où l'on se reconnecte d'un compte à l'autre est signalé,
/// pour lui proposer un dossier par compte.
@Suite struct AccountSwitchTests {
    func pool() throws -> DatabasePool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-switch-\(UUID().uuidString)")
        let p = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try p.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label, enabled) VALUES(1, '/p/.claude', 'claude', 1), (2, '/p/.claude-2', 'claude-2', 1)")
        }
        return p
    }

    func sync(_ db: DatabasePool, _ accounts: [String: ClaudeAccount], at: Int64) throws {
        try db.write { try Ingester.syncAccounts($0, read: { accounts[$0] }, at: at) }
    }

    @Test func loggingOutAndInIsDetectedUntilTheOtherAccountHasItsFolder() throws {
        let db = try pool()
        try sync(db, ["/p/.claude": .init(uuid: "A", email: "a@x")], at: 1_000)
        #expect(try db.read { try AccountSwitch.detect($0) }.isEmpty, "un seul compte vu")

        // `/logout` puis `/login` sur B dans le même dossier.
        try sync(db, ["/p/.claude": .init(uuid: "B", email: "b@x")], at: 2_000)
        let w = try #require(try db.read { try AccountSwitch.detect($0) }.first)
        #expect(w.profileID == 1 && w.currentEmail == "b@x" && w.otherUUID == "A" && w.otherEmail == "a@x")
        #expect(w.otherName == "a@x" && w.currentName == "b@x")

        // A reçoit son propre dossier : plus rien à proposer.
        try sync(db, ["/p/.claude": .init(uuid: "B", email: "b@x"), "/p/.claude-2": .init(uuid: "A", email: "a@x")], at: 3_000)
        #expect(try db.read { try AccountSwitch.detect($0) }.isEmpty)
    }

    @Test func ignoringHidesThePairUntilAThirdAccountAppears() throws {
        let db = try pool()
        try sync(db, ["/p/.claude": .init(uuid: "A", email: "a@x")], at: 1_000)
        try sync(db, ["/p/.claude": .init(uuid: "B", email: "b@x")], at: 2_000)
        try db.write { try AccountSwitch.ignore($0, profileID: 1) }
        #expect(try db.read { try AccountSwitch.detect($0) }.isEmpty)
        // Retour sur A : même couple, toujours ignoré.
        try sync(db, ["/p/.claude": .init(uuid: "A", email: "a@x")], at: 3_000)
        #expect(try db.read { try AccountSwitch.detect($0) }.isEmpty)
        // Un troisième compte : la question revient.
        try sync(db, ["/p/.claude": .init(uuid: "C", email: "c@x")], at: 4_000)
        let w = try #require(try db.read { try AccountSwitch.detect($0) }.first)
        #expect(w.currentUUID == "C" && ["A", "B"].contains(w.otherUUID))
    }

    @Test func disabledProfileIsNotReported() throws {
        let db = try pool()
        try sync(db, ["/p/.claude": .init(uuid: "A", email: nil)], at: 1_000)
        try sync(db, ["/p/.claude": .init(uuid: "B", email: nil)], at: 2_000)
        try db.write { try $0.execute(sql: "UPDATE profiles SET enabled=0 WHERE id=1") }
        #expect(try db.read { try AccountSwitch.detect($0) }.isEmpty)
    }

    @Test func lastSeenIsRewrittenAtMostHourly() throws {
        let db = try pool()
        try sync(db, ["/p/.claude": .init(uuid: "A", email: "a@x")], at: 1_000)
        try sync(db, ["/p/.claude": .init(uuid: "A", email: "a@x")], at: 2_000)
        #expect(try db.read { try Int64.fetchOne($0, sql: "SELECT last_seen FROM profile_accounts") } == 1_000)
        try sync(db, ["/p/.claude": .init(uuid: "A", email: "a@x")], at: 1_000 + 3_600_001)
        #expect(try db.read { try Int64.fetchOne($0, sql: "SELECT last_seen FROM profile_accounts") } == 3_601_001)
    }

    @Test func migrationRecoversAccountsFromQuotaReadings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-switch-mig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let q = try DatabaseQueue(path: dir.appendingPathComponent("t.sqlite").path)
        try AgtSchema.migrator(upTo: 8).migrate(q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label, account_uuid, account_email) VALUES(1, '/p/.claude', 'claude', 'B', 'b@x')")
            try db.execute(sql: """
                INSERT INTO quota_readings(profile_id, "window", utilization, source, read_at, account_uuid) VALUES
                (1, 'seven_day', 10, 'endpoint', 100, 'A'), (1, 'seven_day', 20, 'endpoint', 200, 'A'), (1, 'seven_day', 30, 'endpoint', 300, 'B')
                """)
        }
        try AgtSchema.migrator.migrate(q)
        let rows = try q.read { try Row.fetchAll($0, sql: "SELECT account_uuid, email, first_seen, last_seen FROM profile_accounts ORDER BY account_uuid") }
        #expect(rows.count == 2)
        #expect(rows[0]["account_uuid"] as String == "A" && (rows[0]["email"] as String?) == nil, "e-mail inconnu pour un ancien compte")
        #expect(rows[0]["first_seen"] as Int64 == 100 && rows[0]["last_seen"] as Int64 == 200)
        #expect(rows[1]["email"] as String? == "b@x")
    }

    @Test func suggestedNameFromEmail() {
        #expect(AccountSwitch.suggestedName(email: "Nina.Pro@acme.fr") == "ninapro")
        #expect(AccountSwitch.suggestedName(email: nil) == "travail")
        #expect(AccountSwitch.suggestedName(email: "w@x", taken: ["w"]) == "w-2")
        #expect(AccountSwitch.shorten(NSHomeDirectory() + "/.claude-2") == "~/.claude-2")
    }
}
