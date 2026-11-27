import AgtCore
import CryptoKit
import Foundation
import GRDB

/// Vue des MCP et éditeur de hooks (après la v1). Lecture de `<profil>/.claude.json`, `<profil>/settings.json`
/// et des `.mcp.json` des projets connus. Les valeurs d'`env` et de `headers` ne sont jamais lues dans la sortie :
/// seuls leurs noms le sont (elles portent des secrets).
public struct MCPServer: Codable, Sendable, Hashable {
    public var name: String
    public var profile: String
    /// `utilisateur`, `projet` (entrée de `.claude.json` pour un dossier) ou `fichier` (`.mcp.json` d'un dépôt).
    public var scope: String
    public var project: String?
    public var transport: String
    /// Commande et arguments, ou URL sans sa requête.
    public var target: String
    public var envKeys: [String]
    public var headerKeys: [String]
    public var headersHelper: Bool
    public var calls30d: Int
    public var lastUsedAt: Int64?
    /// Copies lancées par les sessions ouvertes (une par session pour un serveur stdio) et leur mémoire
    /// (empreinte, enfants compris), relevées par le démon au moment de la demande.
    public var copies: Int = 0
    public var memoryBytes: Int64 = 0
}

public struct HookEntry: Codable, Sendable, Hashable {
    public var profile: String
    public var configDir: String
    public var event: String
    public var group: Int
    public var index: Int
    public var matcher: String?
    public var type: String
    public var command: String?
    public var timeout: Int?
}

public struct ToolsFailure: Error, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ m: String) { message = m }
    public var description: String { message }
}

public enum ToolsReader {
    public typealias Profile = (configDir: String, label: String)

    static func json(_ url: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    /// Cible lisible : commande et arguments, ou URL sans requête ni identifiants (`user:pass@`).
    static func target(_ v: [String: Any]) -> (String, String) {
        if let url = v["url"] as? String {
            var c = URLComponents(string: url)
            c?.query = nil; c?.user = nil; c?.password = nil; c?.fragment = nil
            return ((v["type"] as? String) ?? "http", c?.string ?? url)
        }
        var cmd = (v["command"] as? String) ?? "?"
        var args = (v["args"] as? [String]) ?? []
        // Déclaration relayée (`agco mcp-relais <nom> -- …`) : le serveur est la commande d'origine. Les copies
        // lancées avant la bascule et les relais (dont les arguments la contiennent) se rangent ainsi sous lui.
        if let u = MCPRelayDecl.unwrap(command: cmd, args: args) { (cmd, args) = u }
        return ((v["type"] as? String) ?? "stdio", ([cmd] + args).joined(separator: " "))
    }

    static func server(_ name: String, _ v: [String: Any], profile: String, scope: String, project: String?) -> MCPServer {
        let (transport, t) = target(v)
        return MCPServer(name: name, profile: profile, scope: scope, project: project, transport: transport, target: t,
                         envKeys: ((v["env"] as? [String: Any])?.keys).map { $0.sorted() } ?? [],
                         headerKeys: ((v["headers"] as? [String: Any])?.keys).map { $0.sorted() } ?? [],
                         headersHelper: v["headersHelper"] != nil, calls30d: 0, lastUsedAt: nil)
    }

    /// Serveurs déclarés dans les profils et dans les `.mcp.json` des projets donnés.
    public static func mcpServers(profiles: [Profile], projects: [String]) -> [MCPServer] {
        var out: [MCPServer] = []
        for p in profiles {
            let base = URL(fileURLWithPath: p.configDir)
            // `.claude.json` vit dans le dossier du profil quand CLAUDE_CONFIG_DIR est réglé, à côté de `~/.claude` sinon.
            let file = FileManager.default.fileExists(atPath: base.appendingPathComponent(".claude.json").path)
                ? base.appendingPathComponent(".claude.json")
                : base.deletingLastPathComponent().appendingPathComponent(".claude.json")
            guard let c = json(file) else { continue }
            for (k, v) in (c["mcpServers"] as? [String: [String: Any]]) ?? [:] {
                out.append(server(k, v, profile: p.label, scope: "utilisateur", project: nil))
            }
            for (dir, pv) in (c["projects"] as? [String: [String: Any]]) ?? [:] {
                for (k, v) in (pv["mcpServers"] as? [String: [String: Any]]) ?? [:] {
                    out.append(server(k, v, profile: p.label, scope: "projet", project: dir))
                }
            }
        }
        for dir in Set(projects) {
            guard let c = json(URL(fileURLWithPath: dir).appendingPathComponent(".mcp.json")) else { continue }
            for (k, v) in (c["mcpServers"] as? [String: [String: Any]]) ?? [:] {
                out.append(server(k, v, profile: "—", scope: "fichier", project: dir))
            }
        }
        return out.sorted { ($0.name.lowercased(), $0.profile, $0.project ?? "") < ($1.name.lowercased(), $1.profile, $1.project ?? "") }
    }

    /// Usage sur 30 jours, tiré des appels d'outils `mcp__<serveur>__<outil>` des transcripts.
    public static func usage(_ db: Database, since: Int64) throws -> [String: (Int, Int64)] {
        var out: [String: (Int, Int64)] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT substr(t.tool, 6, instr(substr(t.tool, 6), '__') - 1) AS srv, count(*) AS n, max(m.ts) AS last
            FROM tool_calls t JOIN messages m ON m.uuid = t.message_uuid
            WHERE t.tool LIKE 'mcp\\_\\_%' ESCAPE '\\' AND m.ts >= ? GROUP BY srv
            """, arguments: [since]) {
            let s: String = r["srv"] ?? ""
            if !s.isEmpty { out[s] = (r["n"], r["last"] ?? 0) }
        }
        return out
    }

    /// Les noms d'outils de Claude Code remplacent les caractères hors `[A-Za-z0-9_-]` par `_`.
    /// Lanceurs et mots génériques d'une commande de serveur : ils ne disent pas de quel serveur il s'agit.
    static let launchers: Set<String> = ["npx", "npm", "exec", "uvx", "uv", "tool", "run", "node", "python", "python3", "bunx", "bun",
                                         "deno", "pnpm", "dlx", "yarn", "pipx", "env", "sh", "bash", "zsh", "-c", "--"]

    /// Mot sans sa version : `@playwright/mcp@latest` → `@playwright/mcp`, `tavily-mcp@0.2.1` → `tavily-mcp`.
    static func unversioned(_ t: String) -> String {
        let from = t.hasPrefix("@") ? t.index(after: t.startIndex) : t.startIndex
        guard let at = t[from...].firstIndex(of: "@") else { return t }
        return String(t[..<at])
    }

    /// Ce qui désigne un serveur stdio dans sa commande : le premier mot qui n'est ni un lanceur ni une option,
    /// sans sa version (le paquet, ou le chemin du script). Nil pour une commande faite uniquement de lanceurs.
    public static func signature(_ target: String) -> String? {
        for raw in target.split(whereSeparator: \.isWhitespace).map(String.init) {
            let t = unversioned(raw)
            let base = (t as NSString).lastPathComponent
            if t.hasPrefix("-") || launchers.contains(t) || launchers.contains(base) { continue }
            return t
        }
        return nil
    }

    /// Un processus (ses arguments) est-il une copie du serveur de cette signature ?
    /// npm réécrit le titre de son processus (`npm exec @x/y@1.0`) : ses arguments arrivent en une seule chaîne,
    /// d'où le découpage sur les espaces.
    public static func matches(signature: String, argv: [String]) -> Bool {
        argv.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }.contains { a in
            let t = unversioned(a)
            return t == signature || (signature.hasPrefix("/") && t.hasSuffix(signature)) || (!signature.hasPrefix("/") && t.hasSuffix("/" + signature))
        }
    }

    /// Nom court d'un processus sans serveur reconnu (serveur de langage, shell…) : son premier mot significatif.
    public static func processLabel(_ argv: [String]) -> String {
        let joined = argv.joined(separator: " ")
        let sig = signature(joined) ?? argv.first ?? "?"
        return (sig as NSString).lastPathComponent
    }

    /// Un sous-processus qui n'est sous aucun serveur déclaré, mais dont la commande dit MCP (`…-mcp-server`,
    /// `@modelcontextprotocol/server-memory`) : un serveur retiré de la configuration, que font encore tourner
    /// des sessions ouvertes avant son retrait.
    public static func looksLikeMCP(_ argv: [String]) -> Bool {
        let s = argv.joined(separator: " ").lowercased()
        return s.contains("modelcontextprotocol") || s.range(of: #"(^|[^a-z])mcp([^a-z]|$)"#, options: .regularExpression) != nil
    }

    public static func toolPrefix(_ name: String) -> String {
        String(name.map { $0.isLetter && $0.isASCII || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" })
    }

    public static func hooks(profiles: [Profile]) -> [HookEntry] {
        var out: [HookEntry] = []
        for p in profiles {
            guard let s = json(URL(fileURLWithPath: p.configDir).appendingPathComponent("settings.json")),
                  let h = s["hooks"] as? [String: [[String: Any]]] else { continue }
            for (event, groups) in h {
                for (gi, g) in groups.enumerated() {
                    for (hi, x) in ((g["hooks"] as? [[String: Any]]) ?? []).enumerated() {
                        out.append(HookEntry(profile: p.label, configDir: p.configDir, event: event, group: gi, index: hi,
                                             matcher: (g["matcher"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                             type: (x["type"] as? String) ?? "command", command: x["command"] as? String,
                                             timeout: x["timeout"] as? Int))
                    }
                }
            }
        }
        return out.sorted { ($0.profile, HookEditor.eventOrder($0.event), $0.group, $0.index) < ($1.profile, HookEditor.eventOrder($1.event), $1.group, $1.index) }
    }
}

/// Éditeur de hooks : ajoute ou retire une commande dans `settings.json` d'un profil.
/// Garde-fous : empreinte du fichier exigée (pas d'écriture sur un fichier modifié entre-temps),
/// copie `settings.json.agt-bak` avant la première écriture, JSON relu après écriture.
public enum HookEditor {
    public static let events = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Notification",
                                "Stop", "StopFailure", "SubagentStop", "PreCompact", "SessionEnd"]

    static func eventOrder(_ e: String) -> Int { events.firstIndex(of: e) ?? events.count }

    public static func fingerprint(configDir: String) -> String? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: configDir).appendingPathComponent("settings.json")) else { return nil }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    static func load(_ configDir: String, expected: String?) throws -> (URL, [String: Any]) {
        let url = URL(fileURLWithPath: configDir).appendingPathComponent("settings.json")
        let fp = fingerprint(configDir: configDir)
        if let expected, fp != expected { throw ToolsFailure("settings.json a changé depuis la lecture : recharge avant de modifier") }
        guard fp != nil else { return (url, [:]) }
        guard let d = try? Data(contentsOf: url), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
            throw ToolsFailure("settings.json illisible : rien n'a été modifié")
        }
        return (url, o)
    }

    static func save(_ url: URL, _ o: [String: Any]) throws {
        let fm = FileManager.default
        let bak = URL(fileURLWithPath: url.path + ".agt-bak")
        if fm.fileExists(atPath: url.path), !fm.fileExists(atPath: bak.path) { try fm.copyItem(at: url, to: bak) }
        let data = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: url, options: .atomic)
        guard let back = try? Data(contentsOf: url), (try? JSONSerialization.jsonObject(with: back)) != nil else {
            throw ToolsFailure("relecture de settings.json impossible après écriture (copie : \(bak.lastPathComponent))")
        }
    }

    public static func add(configDir: String, event: String, matcher: String?, command: String, timeout: Int? = nil, expected: String?) throws {
        guard events.contains(event) else { throw ToolsFailure("événement inconnu : \(event)") }
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { throw ToolsFailure("commande vide") }
        var (url, o) = try load(configDir, expected: expected)
        var hooks = (o["hooks"] as? [String: Any]) ?? [:]
        var groups = (hooks[event] as? [[String: Any]]) ?? []
        let m = matcher?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        var entry: [String: Any] = ["type": "command", "command": cmd]
        if let timeout { entry["timeout"] = timeout }
        if let gi = groups.firstIndex(where: { ($0["matcher"] as? String)?.nilIfEmpty == m }) {
            var list = (groups[gi]["hooks"] as? [[String: Any]]) ?? []
            if list.contains(where: { $0["command"] as? String == cmd }) { throw ToolsFailure("ce hook existe déjà") }
            list.append(entry)
            groups[gi]["hooks"] = list
        } else {
            var g: [String: Any] = ["hooks": [entry]]
            if let m { g["matcher"] = m }
            groups.append(g)
        }
        hooks[event] = groups
        o["hooks"] = hooks
        try save(url, o)
    }

    /// Retire le hook désigné ; la commande attendue protège d'un décalage d'indices.
    public static func remove(configDir: String, event: String, group: Int, index: Int, command: String?, expected: String?) throws {
        var (url, o) = try load(configDir, expected: expected)
        var hooks = (o["hooks"] as? [String: Any]) ?? [:]
        var groups = (hooks[event] as? [[String: Any]]) ?? []
        guard groups.indices.contains(group) else { throw ToolsFailure("groupe \(group) introuvable pour \(event)") }
        var list = (groups[group]["hooks"] as? [[String: Any]]) ?? []
        guard list.indices.contains(index) else { throw ToolsFailure("hook \(index) introuvable") }
        if let command, list[index]["command"] as? String != command { throw ToolsFailure("le hook à cette place a changé : recharge") }
        list.remove(at: index)
        if list.isEmpty { groups.remove(at: group) } else { groups[group]["hooks"] = list }
        if groups.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = groups }
        if hooks.isEmpty { o.removeValue(forKey: "hooks") } else { o["hooks"] = hooks }
        try save(url, o)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
