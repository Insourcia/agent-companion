import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// Compte Claude de chaque profil (schéma v8) : lu dans le fichier de compte, suivi quand un dossier en change.
@Suite struct AccountSyncTests {
    func pool() throws -> DatabasePool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-account-\(UUID().uuidString)")
        let p = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try p.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/p/.claude', 'claude'), (2, '/p/.claude-1', 'claude-1'), (3, '/p/.claude-2', 'claude-2')")
            try db.execute(sql: "INSERT INTO quota_readings(profile_id, \"window\", utilization, source, read_at) VALUES(2, 'seven_day', 40, 'endpoint', 1000)")
        }
        return p
    }

    @Test func accountFileParsing() {
        let a = ClaudeAccount.parse(Data(#"{"oauthAccount":{"accountUuid":"u-1","emailAddress":"a@b.c","organizationType":"claude_max"}}"#.utf8))
        #expect(a == ClaudeAccount(uuid: "u-1", email: "a@b.c"))
        #expect(ClaudeAccount.parse(Data(#"{"oauthAccount":{}}"#.utf8)) == nil)
        #expect(ClaudeAccount.parse(Data("pas du json".utf8)) == nil)
        #expect(ClaudeAccount.file(configDir: NSHomeDirectory() + "/.claude") == NSHomeDirectory() + "/.claude.json")
        #expect(ClaudeAccount.file(configDir: "/p/.claude-2/") == "/p/.claude-2/.claude.json")
    }

    @Test func firstReadTagsOldReadingsAndALoginOnAnotherAccountIsFollowed() throws {
        let db = try pool()
        nonisolated(unsafe) var accounts: [String: ClaudeAccount] = [
            "/p/.claude": .init(uuid: "A", email: "a@x"), "/p/.claude-1": .init(uuid: "A", email: "a@x"), "/p/.claude-2": .init(uuid: "B", email: nil),
        ]
        try db.write { try Ingester.syncAccounts($0, read: { accounts[$0] }) }
        let rows = try db.read { try ProfileRow.fetchAll($0) }
        #expect(rows.map(\.accountUUID) == ["A", "A", "B"], "~/.claude et ~/.claude-1 : même compte")
        #expect(try db.read { try String.fetchOne($0, sql: "SELECT account_uuid FROM quota_readings") } == "A", "relevé antérieur rattaché au compte")

        // `/login` sur un autre compte dans ~/.claude-1 : le profil suit, les anciens relevés gardent leur compte.
        accounts["/p/.claude-1"] = .init(uuid: "C", email: "c@x")
        try db.write { try Ingester.syncAccounts($0, read: { accounts[$0] }) }
        let after = try db.read { try ProfileRow.fetchAll($0) }
        #expect(after[1].accountUUID == "C" && after[1].accountEmail == "c@x")
        #expect(try db.read { try String.fetchOne($0, sql: "SELECT account_uuid FROM quota_readings") } == "A")

        // Fichier de compte illisible : rien ne change.
        accounts["/p/.claude-2"] = nil
        try db.write { try Ingester.syncAccounts($0, read: { accounts[$0] }) }
        #expect(try db.read { try ProfileRow.fetchAll($0) }[2].accountUUID == "B")
    }
}
