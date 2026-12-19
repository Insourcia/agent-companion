import AgtCore
import AgtLifecycle
import AgtLive
import AgtQuota
import Foundation
import GRDB

/// `profiles.*` methods from the multi-account spec: add an account, share the configuration, pick the profile of a
/// new session.
extension Services {
    /// Profile a new session starts in (`bus.start`): the shell `claude` function's rule, the pinned profile, then the
    /// folder rule, then the most headroom (`ProfilePicker`).
    static func newSessionProfile(_ d: Daemon, cwd: String) throws -> String {
        let all = try d.db.read { try ProfileRow.fetchAll($0) }.filter { $0.agent == "claude-code" }
        let candidates = all.map { ProfilePicker.Candidate(id: $0.id, configDir: $0.configDir, label: $0.label, enabled: $0.enabled,
                                                           account: $0.accountUUID) }
        let current = try d.db.read { try QuotaQueries.current($0) }
        let rules = FolderRules.decode(try d.db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [FolderRules.key]) })
        guard case .chosen(let c) = ProfilePicker.choose(candidates, pinned: d.setting("profiles.pinned", as: Int64.self), rules: rules,
                                                         cwd: cwd, current: current) else {
            throw AgtError.refused(L("no Claude Code profile followed: none to start the session in"))
        }
        return c.profile.configDir
    }

    static func registerProfileMethods(_ d: Daemon) {
        let s = d.server
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        func profileRow(_ id: Int64) throws -> ProfileRow {
            guard let p = try d.db.read({ try ProfileRow.fetchAll($0) }).first(where: { $0.id == id }) else {
                throw AgtError.notFound(L(format: "unknown profile %@", "\(id)"))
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

        // New account: ~/.claude-<nom> folder, shared configuration, then a tab for signing in.
        s.register("profiles.add") { p in
            guard let raw = p?["name"]?.stringValue else { throw AgtError.invalid(L("name expected")) }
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
            helpSkillQueue.async { syncHelpSkill(d) }
            // First launch of Claude Code in this folder: it offers the sign-in itself.
            let command = ProfileLaunch.command(configDir: dir, arguments: [])
            var o: [String: JSONValue] = ["profile_id": .int(id), "config_dir": .string(dir), "label": .string(label),
                                          "login_command": .string(command), "shared": shared]
            if p?["open"]?.boolValue ?? true {
                let out = try lifecycle.newTab(command: command, ask: false, localOK: p?["local_ok"]?.boolValue ?? false)
                o.merge(outcome(out)) { a, _ in a }
            }
            return .object(o)
        }

        // Folders that switch accounts through `/login` (AccountSwitch): to be split into one folder per account.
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
            guard let id = p?["profile"]?.intValue else { throw AgtError.invalid(L("profile expected")) }
            try d.db.write { try AccountSwitch.ignore($0, profileID: id) }
            d.server.notifyChanged(["profiles"])
            return ["ok": true]
        }

        s.register("profiles.share") { p in
            guard let from = p?["from"]?.intValue, let to = p?["to"]?.intValue else { throw AgtError.invalid(L("from and to expected")) }
            guard from != to else { throw AgtError.invalid(L("source and target are the same")) }
            let src = try profileRow(from), dst = try profileRow(to)
            // Claude Code rewrites its account file during a session: no MCP servers added behind its back.
            let busy = liveOn(dst.configDir)
            let r = try ProfileSetup.share(from: src.configDir, to: dst.configDir, statuslineDir: statuslineDir, mcp: busy == 0)
            var o: [String: JSONValue] = ["from": .string(src.displayLabel), "to": .string(dst.displayLabel), "report": report(r)]
            if busy > 0 { o["mcp_skipped"] = .string(L(format: "%lld session(s) running on %@: MCP servers not shared", busy, dst.displayLabel)) }
            return .object(o)
        }

        s.register("profiles.pick") { p in
            let all = try d.db.read { try ProfileRow.fetchAll($0) }.filter { $0.agent == "claude-code" }
            let candidates = all.map { ProfilePicker.Candidate(id: $0.id, configDir: $0.configDir, label: $0.label, enabled: $0.enabled,
                                                               account: $0.accountUUID) }
            let cwd = p?["cwd"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            var holder: Int64?
            var holderReason = ProfilePicker.Reason.resume
            if let sid = p?["resume"]?.stringValue, !sid.isEmpty {
                holder = try d.db.read { try ProfilePicker.resumeHolder($0, session: sid) }
            } else if p?["continue"]?.boolValue == true, let cwd {
                holderReason = .continue
                holder = try d.db.read { try ProfilePicker.continueHolder($0, cwd: cwd) }
            }
            let current = try d.db.read { try QuotaQueries.current($0) }
            let pinned = d.setting("profiles.pinned", as: Int64.self)
            let rules = FolderRules.decode(try d.db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [FolderRules.key]) })
            let outcome = ProfilePicker.choose(candidates, account: p?["account"]?.stringValue, holder: holder, holderReason: holderReason,
                                               pinned: pinned, rules: rules, cwd: cwd, current: current)
            switch outcome {
            case .none:
                return ["config_dir": .null]
            case .unknownAccount(let name):
                throw AgtError.notFound(ProfilePicker.unknownAccountMessage(name, candidates))
            case .chosen(let c):
                let label = all.first { $0.id == c.profile.id }?.displayLabel ?? c.profile.accountName
                var o: [String: JSONValue] = ["config_dir": .string(c.profile.configDir), "label": .string(label), "name": .string(c.profile.accountName),
                                              "reason": .string(c.reason.rawValue), "pinned": .bool(c.reason == .pinned),
                                              "resume": .bool(c.reason == .resume || c.reason == .continue)]
                if let r = c.rule { o["rule"] = .string(r.folder) }
                if let l = c.limit {
                    o["limit"] = ["window": l.window.map { .string($0) } ?? .null, "resets_at": .int(l.resetsAt)]
                    if let a = c.alternative { o["alternative"] = .string(a.accountName) }
                }
                return .object(o)
            }
        }

        // Folder rules (`FolderRules`): one profile per folder, kept in the settings next to the pinned profile.
        func rules() throws -> [FolderRule] {
            FolderRules.decode(try d.db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [FolderRules.key]) })
        }
        func saveRules(_ list: [FolderRule]) throws -> JSONValue {
            try d.db.write { db in
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [FolderRules.key, FolderRules.encode(list)])
            }
            d.server.notifyChanged(["settings"])
            return try rulesJSON(list)
        }
        func rulesJSON(_ list: [FolderRule]) throws -> JSONValue {
            let rows = try d.db.read { try ProfileRow.fetchAll($0) }
            return ["rules": .array(list.map { r in
                let row = rows.first { $0.id == r.profile }
                var o: [String: JSONValue] = ["folder": .string(r.folder), "profile_id": .int(r.profile),
                                              "followed": .bool(row?.enabled ?? false)]
                if let row { o["label"] = .string(row.displayLabel); o["config_dir"] = .string(row.configDir) }
                return .object(o)
            })]
        }

        s.register("profiles.rules") { _ in try rulesJSON(try rules()) }

        s.register("profiles.rule_add") { p in
            guard let raw = p?["folder"]?.stringValue, !raw.isEmpty, let id = p?["profile"]?.intValue else {
                throw AgtError.invalid(L("folder and profile expected"))
            }
            let folder = normalizeCwd(raw)
            var isDir: ObjCBool = false
            guard ((raw as NSString).expandingTildeInPath as NSString).isAbsolutePath, FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else {
                throw AgtError.invalid(L(format: "%@ is not an existing folder", raw))
            }
            let row = try profileRow(id)
            guard row.agent == "claude-code" else { throw AgtError.invalid(L(format: "%@ is not a Claude Code profile", row.displayLabel)) }
            AgtLog.shared.info("folder rule: \(folder) → \(row.configDir)")
            return try saveRules(FolderRules.adding(FolderRule(folder: folder, profile: id), to: try rules()))
        }

        s.register("profiles.rule_remove") { p in
            guard let raw = p?["folder"]?.stringValue, !raw.isEmpty else { throw AgtError.invalid(L("folder expected")) }
            guard let list = FolderRules.removing(raw, from: try rules()) else {
                throw AgtError.notFound(L(format: "no folder rule for %@", raw))
            }
            AgtLog.shared.info("folder rule removed: \(raw)")
            return try saveRules(list)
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
