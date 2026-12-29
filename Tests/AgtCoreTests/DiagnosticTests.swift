@testable import AgtCore
import Foundation
import GRDB
import Testing

@Suite struct DiagnosticTests {
    @Test func redactsHomeEmailsAndSecrets() {
        let home = "/Users/quelquun"
        let s = Diagnostic.redact("profil /Users/quelquun/.claude-2 de a.b@ex.fr, clé sk-ant-api03-ABCDEFGHIJ et token=abcdefghijklmnop, ntn_1234567890abc", home: home)
        #expect(s.contains("~/.claude-2"))
        #expect(!s.contains("quelquun"))
        #expect(!s.contains("a.b@ex.fr") && s.contains("<e-mail>"))
        #expect(!s.contains("sk-ant") && !s.contains("abcdefghijklmnop") && !s.contains("ntn_1234"))
    }

    @Test func redactsTheSecretShapesKnownToTheSessionScan() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9" + "." + "eyJzdWIiOiIxMjM0NTY3ODkwIn0" + "." + "abcdefghijklmnopqrstuv"
        let s = Diagnostic.redact("erreur : \(jwt) clé AKIAABCDEFGHIJKLMNOP sur https://moi:motdepasse@hote.exemple/x", home: "/Users/quelquun")
        #expect(!s.contains(jwt) && !s.contains("AKIAABCDEFGHIJKLMNOP") && !s.contains("motdepasse"))
    }

    @Test func destinationAndLLMSettingsOnlyShowThatTheyAreSet() {
        #expect(Diagnostic.settingLine("dest.notion.database_id", "\"abc123\"") == "dest.notion.database_id = (filled in)")
        #expect(Diagnostic.settingLine("dest.notion.enabled", "true") == "dest.notion.enabled = true")
        #expect(Diagnostic.settingLine("hibernation.idle_hours", "24") == "hibernation.idle_hours = 24")
        let lastRun = #"{"candidates":[{"title":"Projet secret du client","session_id":"x"}],"note":""# + String(repeating: "x", count: 120) + #""}"#
        #expect(!Diagnostic.settingLine("hibernation.last_run", lastRun).contains("Projet secret"), "bilan avec titres de sessions résumé")
    }

    @Test func databaseSectionHasNoEmail() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-diag-\(UUID().uuidString)")
        let p = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try p.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label, enabled, account_uuid, account_email) VALUES(1, '/p/.claude', 'claude', 1, 'A', 'moi@ex.fr')")
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('dest.obsidian.vault', '\"/Users/x/Vault\"'), ('quota.direct.enabled', 'false')")
        }
        let text = try p.read { try Diagnostic.database($0, now: 0) }.joined(separator: "\n")
        #expect(text.contains("claude · /p/.claude · tracked · account signed in"))
        #expect(!text.contains("moi@ex.fr") && !text.contains("/Users/x/Vault"))
        #expect(text.contains("quota.direct.enabled = false"))
    }
}
