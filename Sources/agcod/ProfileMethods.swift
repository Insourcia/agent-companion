import AgtCore
import AgtLifecycle
import AgtLive
import AgtQuota
import Foundation
import GRDB

/// Méthodes `profiles.*` de la spec multi-comptes : ajouter un compte, partager la configuration, choisir le profil
/// d'une nouvelle session.
extension Services {
    static func registerProfileMethods(_ d: Daemon) {
        let s = d.server
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        func profileRow(_ id: Int64) throws -> ProfileRow {
            guard let p = try d.db.read({ try ProfileRow.fetchAll($0) }).first(where: { $0.id == id }) else {
                throw AgtError.notFound("profil \(id) inconnu")
            }
            return p
        }
        func liveOn(_ dir: String) -> Int {
            let norm = (dir as NSString).standardizingPath
            return live?.snapshot().filter { ($0.configDir as NSString).standardizingPath == norm }.count ?? 0
        }
        func report(_ r: ProfileSetup.ShareReport) -> JSONValue {
            ["linked": .array(r.linked.map { .string($0) }), "already": .array(r.already.map { .string($0) }),
             "skipped": .array(r.skipped.map { .string($0) }), "settings_copied": .bool(r.settingsCopied),
             "mcp_added": .array(r.mcpAdded.map { .string($0) }), "memory_linked": .array(r.memoryLinked.map { .string($0) })]
        }
        let statuslineDir = StatuslineHook.dir(d.paths.supportDir).path

        // Nouveau compte : dossier ~/.claude-<nom>, configuration partagée, puis un onglet pour la connexion.
        s.register("profiles.add") { p in
            guard let raw = p?["name"]?.stringValue else { throw AgtError.invalid("name attendu") }
            let dir = try ProfileSetup.create(home: home, name: raw)
            var shared: JSONValue = .null
            if let from = p?["share_from"]?.intValue {
                let src = try profileRow(from)
                shared = report(try ProfileSetup.share(from: src.configDir, to: dir, statuslineDir: statuslineDir))
            }
            let label = ProfileSetup.sanitize(raw) ?? raw
            let id = try d.db.write { db -> Int64 in
                try db.execute(sql: "INSERT INTO profiles(agent, config_dir, label, enabled, discovered_at) VALUES('claude-code', ?, ?, 1, ?)",
                               arguments: [dir, label, nowMs()])
                return db.lastInsertedRowID
            }
            AgtLog.shared.info("profil ajouté : \(dir)")
            d.server.notifyChanged(["profiles"])
            // Premier lancement de Claude Code dans ce dossier : il propose lui-même la connexion.
            let command = "CLAUDE_CONFIG_DIR=\(shellQuoted(dir)) claude"
            var o: [String: JSONValue] = ["profile_id": .int(id), "config_dir": .string(dir), "label": .string(label),
                                          "login_command": .string(command), "shared": shared]
            if p?["open"]?.boolValue ?? true {
                let out = try lifecycle.newTab(command: command, ask: false, localOK: p?["local_ok"]?.boolValue ?? false)
                o.merge(outcome(out)) { a, _ in a }
            }
            return .object(o)
        }

        // Dossiers qui changent de compte par `/login` (AccountSwitch) : à séparer en un dossier par compte.
        s.register("profiles.switches") { _ in
            let list = try d.db.read { try AccountSwitch.detect($0) }
            return .array(list.map { w in
                var o: [String: JSONValue] = ["profile_id": .int(w.profileID), "config_dir": .string(w.configDir), "label": .string(w.label),
                                              "current_uuid": .string(w.currentUUID), "other_uuid": .string(w.otherUUID),
                                              "other_last_seen": .int(w.otherLastSeen)]
                if let e = w.currentEmail { o["current_email"] = .string(e) }
                if let e = w.otherEmail { o["other_email"] = .string(e) }
                return .object(o)
            })
        }
        s.register("profiles.ignore_switch") { p in
            guard let id = p?["profile"]?.intValue else { throw AgtError.invalid("profile attendu") }
            try d.db.write { try AccountSwitch.ignore($0, profileID: id) }
            d.server.notifyChanged(["profiles"])
            return ["ok": true]
        }

        s.register("profiles.share") { p in
            guard let from = p?["from"]?.intValue, let to = p?["to"]?.intValue else { throw AgtError.invalid("from et to attendus") }
            guard from != to else { throw AgtError.invalid("source et cible identiques") }
            let src = try profileRow(from), dst = try profileRow(to)
            // Claude Code réécrit son fichier de compte pendant une session : pas de serveurs MCP ajoutés sous ses pieds.
            let busy = liveOn(dst.configDir)
            let r = try ProfileSetup.share(from: src.configDir, to: dst.configDir, statuslineDir: statuslineDir, mcp: busy == 0)
            var o: [String: JSONValue] = ["from": .string(src.displayLabel), "to": .string(dst.displayLabel), "report": report(r)]
            if busy > 0 { o["mcp_skipped"] = .string("\(busy) session(s) en cours sur \(dst.displayLabel) : serveurs MCP non partagés") }
            return .object(o)
        }

        s.register("profiles.pick") { p in
            let rows = try d.db.read { try ProfileRow.fetchAll($0) }.filter { $0.enabled && $0.agent == "claude-code" }
            // `claude --resume <id>` : la session ne se rouvre que dans le dossier qui garde son transcript.
            if let sid = p?["resume"]?.stringValue, !sid.isEmpty {
                let owner = try d.db.read { db in
                    try Int64.fetchOne(db, sql: """
                        SELECT profile_id FROM session_copies WHERE session_id = ? AND is_subagent = 0 AND state IS NOT 'disparu'
                        ORDER BY last_ingested_at DESC LIMIT 1
                        """, arguments: [sid])
                }
                if let owner, let row = rows.first(where: { $0.id == owner }) {
                    return ["config_dir": .string(row.configDir), "label": .string(row.displayLabel), "pinned": .bool(false), "resume": .bool(true)]
                }
            }
            let current = try d.db.read { try QuotaQueries.current($0) }
            let pinned = d.setting("profiles.pinned", as: Int64.self)
            let choice = ProfilePicker.pick(rows.map { .init(id: $0.id, configDir: $0.configDir) }, current: current, pinned: pinned)
            guard let c = choice, let row = rows.first(where: { $0.id == c.id }) else { return ["config_dir": .null] }
            return ["config_dir": .string(c.configDir), "label": .string(row.displayLabel), "pinned": .bool(pinned == c.id)]
        }

        s.register("profiles.pin") { p in
            let id = p?["id"]?.intValue
            if let id { _ = try profileRow(id) }
            try d.db.write { db in
                if let id {
                    try db.execute(sql: "INSERT INTO settings(key, value) VALUES('profiles.pinned', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                                   arguments: [String(id)])
                } else {
                    try db.execute(sql: "DELETE FROM settings WHERE key='profiles.pinned'")
                }
            }
            d.server.notifyChanged(["settings"])
            return ["pinned": id.map { .int($0) } ?? .null]
        }
    }
}
