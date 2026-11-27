import AgtCore
import AgtLive
import AgtTools
import Foundation
import GRDB

/// Après la v1 : vue des MCP, hooks des profils (lecture et édition), coût par projet.
extension Services {
    static func toolProfiles(_ d: Daemon) -> [ToolsReader.Profile] {
        quotaProfiles(d).map { ($0.configDir, $0.label) }
    }

    static func toolsWrap<T>(_ f: () throws -> T) throws -> T {
        do { return try f() } catch let e as ToolsFailure { throw AgtError.refused(e.message) }
    }

    /// Poids des sessions ouvertes : leur processus `claude`, et chacun de leurs enfants (avec sa descendance),
    /// rangé sous le serveur MCP stdio qu'il fait tourner, ou sous un nom court (serveur de langage, shell…).
    /// Une session relance sa propre copie de chaque serveur stdio : c'est là que part la mémoire (23/11 : plus
    /// de la moitié du poids des sessions).
    static func liveWeight(_ d: Daemon, servers: [MCPServer]) throws -> (byTarget: [String: (copies: Int, bytes: Int64)], summary: JSONValue) {
        let live = try d.db.read { try Row.fetchAll($0, sql: "SELECT pid, rss_bytes, session_id FROM live_processes") }
        let table = Processes.all()
        var children: [pid_t: [Processes.Info]] = [:]
        for p in table { children[p.ppid, default: []].append(p) }
        var sigs: [(target: String, sig: String)] = []
        for s in servers where s.transport == "stdio" && !sigs.contains(where: { $0.target == s.target }) {
            if let sig = ToolsReader.signature(s.target) { sigs.append((s.target, sig)) }
        }
        var byTarget: [String: (copies: Int, bytes: Int64)] = [:]
        var others: [String: (copies: Int, bytes: Int64, mcp: Bool)] = [:]
        var claudeBytes: Int64 = 0
        var undeclaredSessions = Set<String>()
        for r in live {
            let pid = pid_t(truncatingIfNeeded: (r["pid"] as Int64?) ?? 0)
            claudeBytes += (r["rss_bytes"] as Int64?) ?? 0
            for kid in children[pid] ?? [] {
                let argv = Processes.arguments(kid.pid)
                let tree = [kid] + Processes.descendants(of: kid.pid, in: table)
                let bytes = tree.reduce(Int64(0)) { $0 + (Processes.usage($1.pid)?.footprint ?? 0) }
                if let hit = sigs.first(where: { ToolsReader.matches(signature: $0.sig, argv: argv) }) {
                    byTarget[hit.target, default: (0, 0)].copies += 1
                    byTarget[hit.target, default: (0, 0)].bytes += bytes
                } else {
                    let label = argv.isEmpty ? kid.comm : ToolsReader.processLabel(argv)
                    others[label, default: (0, 0, false)].copies += 1
                    others[label, default: (0, 0, false)].bytes += bytes
                    if ToolsReader.looksLikeMCP(argv) {
                        others[label]?.mcp = true
                        if let sid = r["session_id"] as String? { undeclaredSessions.insert(sid) }
                    }
                }
            }
        }
        let mcpBytes = byTarget.values.reduce(Int64(0)) { $0 + $1.bytes }
        // Copies partagées par le pont du démon : hors des sessions, mais à compter dans le bilan.
        var sharedBytes: Int64 = 0, sharedCopies = 0
        for srv in mcpBridge?.status()["servers"]?.arrayValue ?? [] {
            guard let pid = srv["pid"]?.intValue.map({ pid_t(truncatingIfNeeded: $0) }) else { continue }
            let tree = (table.first { $0.pid == pid }.map { [$0] } ?? []) + Processes.descendants(of: pid, in: table)
            sharedBytes += tree.reduce(Int64(0)) { $0 + (Processes.usage($1.pid)?.footprint ?? 0) }
            sharedCopies += 1
        }
        // Serveurs qui pèsent sans servir : aucun appel en 30 jours (un appel isolé compte comme inutilisé).
        // Une commande lancée par plusieurs serveurs n'est inutilisée que si aucun d'eux ne sert. Un serveur
        // déclaré dans deux profils a deux entrées, mais ses appels (comptés par nom) ne comptent qu'une fois.
        var callsByName: [String: [String: Int]] = [:]
        for s in servers { callsByName[s.target, default: [:]][s.name] = s.calls30d }
        let callsByTarget = callsByName.mapValues { $0.values.reduce(0, +) }
        var idleBytes: Int64 = 0
        var idleNames: [String] = []
        for (target, w) in byTarget where (callsByTarget[target] ?? 0) <= 1 {
            idleBytes += w.bytes
            idleNames += Set(servers.filter { $0.target == target }.map(\.name)).sorted()
        }
        let summary: JSONValue = [
            "sessions": .int(Int64(live.count)),
            "claude_bytes": .int(claudeBytes),
            "mcp_bytes": .int(mcpBytes),
            "mcp_copies": .int(Int64(byTarget.values.reduce(0) { $0 + $1.copies })),
            "shared_mcp_bytes": .int(sharedBytes),
            "shared_mcp_copies": .int(Int64(sharedCopies)),
            "idle_mcp_bytes": .int(idleBytes),
            "idle_mcp": .array(idleNames.sorted().map { .string($0) }),
            "undeclared_sessions": .array(undeclaredSessions.sorted().map { .string($0) }),
            "undeclared_mcp_bytes": .int(others.values.filter(\.mcp).reduce(Int64(0)) { $0 + $1.bytes }),
            "others": .array(others.sorted { $0.value.bytes > $1.value.bytes }.prefix(8).map { k, v in
                ["label": .string(k), "copies": .int(Int64(v.copies)), "bytes": .int(v.bytes), "mcp": .bool(v.mcp)]
            }),
        ]
        return (byTarget, summary)
    }

    static func registerToolsMethods(_ d: Daemon) {
        let s = d.server
        s.register("tools.mcp") { _ in
            let projects = try d.db.read { try String.fetchAll($0, sql: "SELECT cwd FROM projects WHERE cwd IS NOT NULL") }
            var servers = ToolsReader.mcpServers(profiles: toolProfiles(d), projects: projects)
            let usage = try d.db.read { try ToolsReader.usage($0, since: nowMs() - 30 * 86_400_000) }
            for i in servers.indices {
                if let u = usage[ToolsReader.toolPrefix(servers[i].name)] { servers[i].calls30d = u.0; servers[i].lastUsedAt = u.1 }
            }
            let weight = try liveWeight(d, servers: servers)
            for i in servers.indices {
                if let w = weight.byTarget[servers[i].target] { servers[i].copies = w.copies; servers[i].memoryBytes = w.bytes }
            }
            // Outils appelés sans serveur déclaré (plugins, connecteurs claude.ai) : listés aussi.
            let declared = Set(servers.map { ToolsReader.toolPrefix($0.name) })
            var o: [String: JSONValue] = ["servers": try JSONValue.from(servers)]
            o["weight"] = weight.summary
            o["undeclared"] = .array(usage.filter { !declared.contains($0.key) }.sorted { $0.value.0 > $1.value.0 }.map { k, v in
                ["name": .string(k), "calls_30d": .int(Int64(v.0)), "last_used_at": .int(v.1)]
            })
            return .object(o)
        }
        s.register("tools.hooks") { _ in
            let profiles = toolProfiles(d)
            return ["hooks": try JSONValue.from(ToolsReader.hooks(profiles: profiles)),
                    "fingerprints": .object(Dictionary(uniqueKeysWithValues: profiles.map { ($0.configDir, HookEditor.fingerprint(configDir: $0.configDir).map(JSONValue.string) ?? .null) })),
                    "events": .array(HookEditor.events.map(JSONValue.string))]
        }
        func configDir(_ p: JSONValue?) throws -> String {
            guard let dir = p?["config_dir"]?.stringValue, toolProfiles(d).contains(where: { $0.configDir == dir }) else {
                throw AgtError.invalid("config_dir d'un profil suivi attendu")
            }
            return dir
        }
        s.register("tools.hooks.add") { p in
            let dir = try configDir(p)
            guard let event = p?["event"]?.stringValue, let command = p?["command"]?.stringValue else { throw AgtError.invalid("event et command attendus") }
            try toolsWrap {
                try HookEditor.add(configDir: dir, event: event, matcher: p?["matcher"]?.stringValue, command: command,
                                   timeout: p?["timeout"]?.intValue.map(Int.init), expected: p?["fingerprint"]?.stringValue)
            }
            AgtLog.shared.info("hook ajouté : \(event) dans \(dir)/settings.json")
            d.server.notifyChanged(["settings"])
            return ["ok": true, "fingerprint": HookEditor.fingerprint(configDir: dir).map(JSONValue.string) ?? .null]
        }
        s.register("tools.hooks.remove") { p in
            let dir = try configDir(p)
            guard let event = p?["event"]?.stringValue, let g = p?["group"]?.intValue, let i = p?["index"]?.intValue else {
                throw AgtError.invalid("event, group et index attendus")
            }
            try toolsWrap {
                try HookEditor.remove(configDir: dir, event: event, group: Int(g), index: Int(i), command: p?["command"]?.stringValue,
                                      expected: p?["fingerprint"]?.stringValue)
            }
            AgtLog.shared.info("hook retiré : \(event) dans \(dir)/settings.json")
            d.server.notifyChanged(["settings"])
            return ["ok": true, "fingerprint": HookEditor.fingerprint(configDir: dir).map(JSONValue.string) ?? .null]
        }
        s.register("costs.projects") { p in
            let days = p?["days"]?.intValue ?? 30
            return try JSONValue.from(try d.db.read { try CostQueries.byProject($0, since: nowMs() - days * 86_400_000) })
        }
    }
}
