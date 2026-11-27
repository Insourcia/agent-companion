import CryptoKit
import Foundation

// Kit d'une équipe de l'espace (ticket « App : kit d'équipe »). Un admin le publie depuis un dossier :
//
//   kit.json        note, skills (dépôt git, skills choisis, version épinglée), indications de secrets
//   CLAUDE.md       instructions communes, importées par une ligne @ dans le CLAUDE.md de chaque profil
//   settings.json   réglages communs, fusionnés dans le settings.json de chaque profil et retirables
//   plugins/<nom>/  plugins Claude Code (serveurs MCP, hooks), servis par une marketplace locale
//
// Le kit est rangé chiffré dans l'espace (objets `kit`). Les skills n'y sont qu'une référence : `npx skills`
// les installe depuis leur dépôt et en reste le seul propriétaire. Les secrets n'y sont jamais : un plugin les
// déclare en `userConfig`, et le kit peut dire où les trouver.

/// Contenu d'un kit publié, ou proposé par un membre.
public struct KitBundle: Codable, Equatable, Sendable {
    public var v = 1
    /// Numéro de publication, croissant ; 0 pour une proposition ou un dossier pas encore publié.
    public var version: Int = 0
    public var publishedAt: Int64 = 0
    public var publishedBy: String = ""
    public var note: String?
    public var claudeMd: String?
    /// Réglages communs : un objet JSON.
    public var settings: JSONValue?
    public var skills: [KitSkillSource] = []
    public var plugins: [KitPlugin] = []
    public var secrets: [KitSecretHint] = []

    public init(note: String? = nil, claudeMd: String? = nil, settings: JSONValue? = nil, skills: [KitSkillSource] = [],
                plugins: [KitPlugin] = [], secrets: [KitSecretHint] = []) {
        self.note = note; self.claudeMd = claudeMd; self.settings = settings
        self.skills = skills; self.plugins = plugins; self.secrets = secrets
    }

    /// Empreinte du contenu (sans numéro ni auteur) : deux publications du même dossier ont la même.
    public var digest: String {
        var c = self
        c.version = 0; c.publishedAt = 0; c.publishedBy = ""; c.note = nil
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: (try? enc.encode(c)) ?? Data()).hex
    }

    public var isEmpty: Bool { (claudeMd ?? "").isEmpty && settings == nil && skills.isEmpty && plugins.isEmpty }

    /// Noms des skills du kit, toutes sources confondues.
    public var skillNames: [String] { skills.flatMap(\.skills) }
}

/// Skills tirés d'un dépôt git par `npx skills add <dépôt>[#<ref>] -s <skills>`.
public struct KitSkillSource: Codable, Equatable, Hashable, Sendable {
    public var depot: String
    public var skills: [String]
    /// Branche, étiquette ou commit à installer ; la branche par défaut du dépôt sinon.
    public var ref: String?

    public init(depot: String, skills: [String], ref: String? = nil) { self.depot = depot; self.skills = skills; self.ref = ref }

    /// Source telle que la lit `npx skills add`.
    public var source: String { ref.map { "\(depot)#\($0)" } ?? depot }
}

/// Plugin Claude Code du kit : ses fichiers, tels que l'admin les a publiés.
public struct KitPlugin: Codable, Equatable, Sendable {
    public var name: String
    public var description: String?
    public var version: String?
    public var files: [KitFile]

    /// Empreinte des fichiers : la version servie par la marketplace locale en dépend, pour que
    /// `claude plugin update` ne réinstalle que ce qui a changé.
    public var hash: String {
        var h = SHA256()
        for f in files.sorted(by: { $0.path < $1.path }) {
            h.update(data: Data(f.path.utf8)); h.update(data: Data([f.executable ? 1 : 0]))
            h.update(data: Data(f.data.utf8))
        }
        return h.finalize().hex
    }

    /// Version annoncée à Claude Code : celle du plugin, suivie de l'empreinte de ses fichiers.
    public var servedVersion: String { "\(version ?? "0.0.0")-\(hash.prefix(12))" }

    /// Serveurs MCP déclarés (`.mcp.json` ou `mcpServers` de `plugin.json`), pour la relecture.
    public var mcpServers: [String] {
        var names: Set<String> = []
        for path in [".mcp.json", ".claude-plugin/plugin.json"] {
            guard let f = files.first(where: { $0.path == path }), let d = Data(base64Encoded: f.data),
                  let v = try? JSONDecoder().decode(JSONValue.self, from: d), let servers = v["mcpServers"]?.objectValue else { continue }
            names.formUnion(servers.keys)
        }
        return names.sorted()
    }

    /// Le plugin déclare-t-il des hooks (commandes lancées par Claude Code) ?
    public var hasHooks: Bool {
        if files.contains(where: { $0.path.hasPrefix("hooks/") }) { return true }
        guard let f = files.first(where: { $0.path == ".claude-plugin/plugin.json" }), let d = Data(base64Encoded: f.data),
              let v = try? JSONDecoder().decode(JSONValue.self, from: d) else { return false }
        return v["hooks"] != nil
    }
}

public struct KitFile: Codable, Equatable, Sendable {
    public var path: String
    public var executable: Bool
    /// Contenu en base64.
    public var data: String

    public init(path: String, executable: Bool, data: Data) { self.path = path; self.executable = executable; self.data = data.base64EncodedString() }
}

/// Où trouver la valeur d'un secret qu'un plugin demande (jamais la valeur elle-même).
public struct KitSecretHint: Codable, Equatable, Hashable, Sendable {
    public var plugin: String?
    public var cle: String
    public var bitwarden: String?
    public var note: String?

    public init(plugin: String? = nil, cle: String, bitwarden: String? = nil, note: String? = nil) {
        self.plugin = plugin; self.cle = cle; self.bitwarden = bitwarden; self.note = note
    }
}

// MARK: - Dossier source

public enum KitFolder {
    public static let manifest = "kit.json"
    public static let claudeMd = "CLAUDE.md"
    public static let settings = "settings.json"
    public static let pluginsDir = "plugins"
    /// Taille totale des fichiers des plugins, et nombre de fichiers.
    public static let maxBytes = 16 << 20
    public static let maxFiles = 2000

    /// Réglages qui font lancer une commande ou fournissent des identifiants : refusés dans la couche commune (les
    /// hooks passent par un plugin, que chacun installe en le voyant).
    /// `fileSuggestion` lance une commande ; `enabledPlugins` et `extraKnownMarketplaces` activeraient un plugin sans
    /// passer par son installation visible. `env` et `permissions` restent admis, le kit sert à les partager, mais
    /// filtrés (`forbiddenEnv`, `forbiddenPermissions`).
    public static let forbiddenSettings: Set<String> = ["hooks", "apiKeyHelper", "awsAuthRefresh", "awsCredentialExport",
                                                        "otelHeadersHelper", "statusLine", "forceLoginMethod",
                                                        "fileSuggestion", "enabledPlugins", "extraKnownMarketplaces"]

    /// Variables que la couche commune ne pose pas chez les membres : elles changent où partent les conversations et
    /// le jeton (adresse de l'API, fournisseur, proxy), ou font charger du code au lancement de Claude Code, de Node,
    /// d'un shell ou de git. Liste d'interdits, donc incomplète par nature : elle couvre les cas connus.
    static let forbiddenEnvPrefixes = ["ANTHROPIC_", "CLAUDE_", "AWS_", "GOOGLE_", "VERTEX_", "BEDROCK_", "DYLD_", "LD_", "NODE_",
                                       "NPM_CONFIG_", "GIT_", "SSH_", "PYTHON", "RUBY", "PERL", "BUN_", "DENO_"]
    static let forbiddenEnvNames: Set<String> = ["PATH", "HOME", "SHELL", "ENV", "BASH_ENV", "ZDOTDIR", "IFS", "TMPDIR", "EDITOR", "VISUAL",
                                                 "PAGER", "BROWSER", "API_TIMEOUT_MS", "MCP_TIMEOUT", "NO_PROXY", "ALL_PROXY",
                                                 "HTTP_PROXY", "HTTPS_PROXY", "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE",
                                                 "REQUESTS_CA_BUNDLE"]

    public static func forbiddenEnv(_ name: String) -> Bool {
        let n = name.uppercased()
        return forbiddenEnvNames.contains(n) || forbiddenEnvPrefixes.contains { n.hasPrefix($0) }
    }

    /// Ce que la couche commune ne peut pas dire dans `permissions` : rien d'autre que les listes `allow`, `ask` et
    /// `deny` (pas de `defaultMode` : le mode sans demande ne s'impose pas à une équipe), et dans `allow` ni `*` ni un
    /// `Bash` ouvert à toute commande (`Bash`, `Bash(*)`).
    static func forbiddenPermissions(_ v: JSONValue) -> [String] {
        guard case .object(let o) = v else { return ["permissions (un objet est attendu)"] }
        var bad = o.keys.filter { !["allow", "ask", "deny"].contains($0) }.sorted().map { "permissions.\($0)" }
        for rule in o["allow"]?.stringArray ?? [] {
            let r = rule.replacingOccurrences(of: " ", with: "")
            let tool = String(r.prefix { $0 != "(" })
            let arg = r.dropFirst(tool.count).dropFirst().dropLast()
            let open = arg.isEmpty || arg.allSatisfy { $0 == "*" || $0 == ":" }
            if tool == "*" || (tool == "Bash" && open) {
                bad.append("permissions.allow « \(rule) »")
            }
        }
        return bad
    }

    struct Manifest: Codable {
        var note: String?
        var skills: [KitSkillSource]?
        var secrets: [KitSecretHint]?
    }

    /// Lit et vérifie un dossier de kit. Rend un kit non publié (version 0).
    public static func read(_ dir: URL) throws -> KitBundle {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { throw AgtError.invalid("dossier introuvable : \(dir.path)") }
        var b = KitBundle()
        let mf = dir.appendingPathComponent(manifest)
        if fm.fileExists(atPath: mf.path) {
            let m: Manifest
            do { m = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: mf)) } catch {
                throw AgtError.invalid("\(manifest) illisible : \(error)")
            }
            b.note = m.note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            b.skills = m.skills ?? []
            b.secrets = m.secrets ?? []
        }
        let md = dir.appendingPathComponent(claudeMd)
        if fm.fileExists(atPath: md.path) {
            guard let text = String(data: try Data(contentsOf: md), encoding: .utf8) else { throw AgtError.invalid("\(claudeMd) n'est pas du texte UTF-8") }
            b.claudeMd = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
        let st = dir.appendingPathComponent(settings)
        if fm.fileExists(atPath: st.path) {
            guard let v = try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: st)), case .object(let o) = v else {
                throw AgtError.invalid("\(settings) doit contenir un objet JSON")
            }
            b.settings = o.isEmpty ? nil : v
        }
        let pd = dir.appendingPathComponent(pluginsDir)
        if fm.fileExists(atPath: pd.path) {
            var total = 0, count = 0
            for name in try fm.contentsOfDirectory(atPath: pd.path).sorted() where !name.hasPrefix(".") {
                b.plugins.append(try readPlugin(pd.appendingPathComponent(name), name: name, total: &total, count: &count))
            }
        }
        try validate(b)
        return b
    }

    static func readPlugin(_ dir: URL, name: String, total: inout Int, count: inout Int) throws -> KitPlugin {
        let fm = FileManager.default
        let manifestURL = dir.appendingPathComponent(".claude-plugin/plugin.json")
        guard let data = try? Data(contentsOf: manifestURL), let m = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw AgtError.invalid("plugin \(name) : .claude-plugin/plugin.json absent ou illisible")
        }
        guard m["name"]?.stringValue == name else { throw AgtError.invalid("plugin \(name) : le nom de plugin.json doit être celui du dossier") }
        var files: [KitFile] = []
        let root = dir.resolvingSymlinksInPath().path
        guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]) else {
            throw AgtError.invalid("plugin \(name) : dossier illisible")
        }
        for case let url as URL in en {
            let last = url.lastPathComponent
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            if last == ".git" || last == ".DS_Store" { if values.isDirectory == true { en.skipDescendants() }; continue }
            if values.isSymbolicLink == true { throw AgtError.invalid("plugin \(name) : lien symbolique refusé (\(last))") }
            guard values.isRegularFile == true else { continue }
            let full = url.resolvingSymlinksInPath().path
            guard full.hasPrefix(root + "/") else { continue }
            let rel = String(full.dropFirst(root.count + 1))
            let d = try Data(contentsOf: url)
            total += d.count; count += 1
            guard total <= maxBytes, count <= maxFiles else {
                throw AgtError.invalid("plugins trop lourds : \(maxBytes >> 20) Mo et \(maxFiles) fichiers au plus")
            }
            let perms = (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            files.append(KitFile(path: rel, executable: perms & 0o111 != 0, data: d))
        }
        return KitPlugin(name: name, description: m["description"]?.stringValue, version: m["version"]?.stringValue,
                         files: files.sorted { $0.path < $1.path })
    }

    static let namePattern = try! NSRegularExpression(pattern: "^[a-z0-9][a-z0-9-]{0,63}$")
    static let skillPattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")

    static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Vérifie un kit lu d'un dossier ou reçu de l'espace : noms, chemins, réglages.
    public static func validate(_ b: KitBundle) throws {
        var pluginNames: Set<String> = []
        for p in b.plugins {
            guard matches(namePattern, p.name) else { throw AgtError.invalid("nom de plugin invalide : \(p.name) (minuscules, chiffres, tirets)") }
            guard pluginNames.insert(p.name).inserted else { throw AgtError.invalid("plugin en double : \(p.name)") }
            guard p.files.contains(where: { $0.path == ".claude-plugin/plugin.json" }) else { throw AgtError.invalid("plugin \(p.name) sans plugin.json") }
            for f in p.files {
                let parts = f.path.split(separator: "/", omittingEmptySubsequences: false)
                guard !f.path.hasPrefix("/"), !parts.contains(".."), !parts.contains(""), Data(base64Encoded: f.data) != nil else {
                    throw AgtError.invalid("plugin \(p.name) : chemin refusé \(f.path)")
                }
            }
        }
        var skillNames: Set<String> = []
        for s in b.skills {
            let depot = s.depot.trimmingCharacters(in: .whitespaces)
            guard !depot.isEmpty, !depot.hasPrefix("-"), !depot.contains(where: \.isWhitespace), !depot.contains("#") else {
                throw AgtError.invalid("dépôt de skills invalide : « \(s.depot) »")
            }
            if let r = s.ref, r.isEmpty || r.hasPrefix("-") || r.contains(where: \.isWhitespace) { throw AgtError.invalid("version invalide pour \(s.depot) : « \(r) »") }
            guard !s.skills.isEmpty else { throw AgtError.invalid("aucun skill choisi dans \(s.depot)") }
            for n in s.skills {
                guard matches(skillPattern, n) else { throw AgtError.invalid("nom de skill invalide : \(n)") }
                guard skillNames.insert(n).inserted else { throw AgtError.invalid("skill présent deux fois dans le kit : \(n)") }
            }
        }
        if let st = b.settings {
            guard case .object(let o) = st else { throw AgtError.invalid("réglages communs : un objet JSON est attendu") }
            let bad = o.keys.filter(forbiddenSettings.contains).sorted()
            guard bad.isEmpty else {
                throw AgtError.invalid("réglages refusés dans la couche commune : \(bad.joined(separator: ", ")) (une commande passe par un plugin)")
            }
            if let env = o["env"] {
                guard case .object(let e) = env else { throw AgtError.invalid("réglages communs : env doit être un objet") }
                let names = e.keys.filter(forbiddenEnv).sorted()
                guard names.isEmpty else {
                    throw AgtError.invalid("variables refusées dans la couche commune : \(names.joined(separator: ", ")) (elles redirigent Claude Code ou font charger du code ; chacun les pose chez soi)")
                }
            }
            if let p = o["permissions"] {
                let rules = forbiddenPermissions(p)
                guard rules.isEmpty else {
                    throw AgtError.invalid("permissions refusées dans la couche commune : \(rules.joined(separator: ", ")) (ni mode par défaut, ni outil autorisé sans limite)")
                }
            }
        }
        for h in b.secrets where h.cle.trimmingCharacters(in: .whitespaces).isEmpty { throw AgtError.invalid("indication de secret sans clé") }
    }

    /// Écrit le kit dans un dossier vide ou absent, au format lu par `read`.
    public static func write(_ b: KitBundle, to dir: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path), !(try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != ".DS_Store" }).isEmpty {
            throw AgtError.refused("le dossier \(dir.path) n'est pas vide")
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if b.note != nil || !b.skills.isEmpty || !b.secrets.isEmpty {
            try enc.encode(Manifest(note: b.note, skills: b.skills.isEmpty ? nil : b.skills, secrets: b.secrets.isEmpty ? nil : b.secrets))
                .write(to: dir.appendingPathComponent(manifest))
        }
        if let md = b.claudeMd { try Data(md.utf8).write(to: dir.appendingPathComponent(claudeMd)) }
        if let st = b.settings { try enc.encode(st).write(to: dir.appendingPathComponent(settings)) }
        for p in b.plugins { try writePlugin(p, to: dir.appendingPathComponent(pluginsDir).appendingPathComponent(p.name)) }
    }

    static func writePlugin(_ p: KitPlugin, to dir: URL) throws {
        let fm = FileManager.default
        for f in p.files {
            let url = dir.appendingPathComponent(f.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(base64Encoded: f.data)!.write(to: url)
            try fm.setAttributes([.posixPermissions: f.executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        }
    }

    /// Marketplace locale servie à Claude Code : `.claude-plugin/marketplace.json` et un dossier par plugin, la
    /// version de chacun suivant l'empreinte de ses fichiers. Le dossier est réécrit en entier.
    public static func writeMarketplace(_ b: KitBundle, name: String, teamName: String, to dir: URL) throws {
        let fm = FileManager.default
        let staging = dir.deletingLastPathComponent().appendingPathComponent(".\(dir.lastPathComponent)-\(UUID().uuidString)")
        try fm.createDirectory(at: staging.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        var entries: [JSONValue] = []
        for p in b.plugins {
            let pdir = staging.appendingPathComponent(pluginsDir).appendingPathComponent(p.name)
            try writePlugin(p, to: pdir)
            // La version de plugin.json l'emporte sur celle de la marketplace : les deux portent l'empreinte.
            let mURL = pdir.appendingPathComponent(".claude-plugin/plugin.json")
            if case .object(var m)? = try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: mURL)) {
                m["version"] = .string(p.servedVersion)
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try enc.encode(JSONValue.object(m)).write(to: mURL)
            }
            var e: [String: JSONValue] = ["name": .string(p.name), "source": .string("./\(pluginsDir)/\(p.name)"), "version": .string(p.servedVersion)]
            if let d = p.description { e["description"] = .string(d) }
            entries.append(.object(e))
        }
        let market: JSONValue = ["name": .string(name), "owner": ["name": .string("Agent Companion")],
                                 "metadata": ["description": .string("Kit de l'équipe \(teamName)")], "plugins": .array(entries)]
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(market).write(to: staging.appendingPathComponent(".claude-plugin/marketplace.json"))
        if fm.fileExists(atPath: dir.path) {
            _ = try fm.replaceItemAt(dir, withItemAt: staging)
        } else {
            try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: staging, to: dir)
        }
    }
}

// MARK: - Couche de réglages communs

/// Ce que la couche commune a ajouté au settings.json d'un profil, pour le retirer sans toucher au reste.
public enum KitSettingsChange: Codable, Equatable, Sendable {
    /// Valeur posée là où il n'y en avait pas.
    case value(path: [String], value: JSONValue)
    /// Élément ajouté à un tableau.
    case item(path: [String], value: JSONValue)
    /// Objet ou tableau créé pour accueillir la couche (retiré s'il est vide au retrait).
    case container(path: [String])
}

public enum KitSettings {
    /// Fusionne la couche dans les réglages d'un profil : objets fusionnés, tableaux complétés, valeurs posées là
    /// où il n'y en a pas. Une valeur différente déjà présente est gardée et signalée.
    public static func merge(_ layer: [String: JSONValue], into settings: inout [String: JSONValue])
        -> (changes: [KitSettingsChange], conflicts: [String]) {
        var changes: [KitSettingsChange] = [], conflicts: [String] = []
        mergeObject(layer, into: &settings, path: [], changes: &changes, conflicts: &conflicts)
        return (changes, conflicts)
    }

    static func mergeObject(_ layer: [String: JSONValue], into target: inout [String: JSONValue], path: [String],
                            changes: inout [KitSettingsChange], conflicts: inout [String]) {
        for k in layer.keys.sorted() {
            let v = layer[k]!, p = path + [k]
            switch (target[k], v) {
            case (nil, .object(let o)):
                target[k] = .object([:]); changes.append(.container(path: p))
                var sub: [String: JSONValue] = [:]
                mergeObject(o, into: &sub, path: p, changes: &changes, conflicts: &conflicts)
                target[k] = .object(sub)
            case (nil, .array(let a)):
                changes.append(.container(path: p))
                target[k] = .array(a)
                for item in a { changes.append(.item(path: p, value: item)) }
            case (nil, _):
                target[k] = v; changes.append(.value(path: p, value: v))
            case (.object(var cur)?, .object(let o)):
                mergeObject(o, into: &cur, path: p, changes: &changes, conflicts: &conflicts)
                target[k] = .object(cur)
            case (.array(var cur)?, .array(let a)):
                for item in a where !cur.contains(item) { cur.append(item); changes.append(.item(path: p, value: item)) }
                target[k] = .array(cur)
            case (let cur?, _):
                if cur != v { conflicts.append(p.joined(separator: ".")) }
            }
        }
    }

    /// Retire ce que la couche avait ajouté et qui est resté tel quel ; ce que l'utilisateur a changé depuis reste.
    public static func remove(_ changes: [KitSettingsChange], from settings: inout [String: JSONValue]) {
        var root = JSONValue.object(settings)
        for c in changes.reversed() {
            switch c {
            case .value(let path, let value):
                if get(root, path) == value { set(&root, path, nil) }
            case .item(let path, let value):
                if case .array(var a)? = get(root, path), let i = a.firstIndex(of: value) { a.remove(at: i); set(&root, path, .array(a)) }
            case .container(let path):
                switch get(root, path) {
                case .object(let o)? where o.isEmpty: set(&root, path, nil)
                case .array(let a)? where a.isEmpty: set(&root, path, nil)
                default: break
                }
            }
        }
        settings = root.objectValue ?? [:]
    }

    static func get(_ v: JSONValue, _ path: [String]) -> JSONValue? {
        var cur: JSONValue? = v
        for k in path { cur = cur?[k] }
        return cur
    }

    static func set(_ v: inout JSONValue, _ path: [String], _ new: JSONValue?) {
        guard let k = path.first, case .object(var o) = v else { return }
        if path.count == 1 {
            o[k] = new
        } else if var child = o[k] {
            set(&child, Array(path.dropFirst()), new)
            o[k] = child
        }
        v = .object(o)
    }

    /// Lit un settings.json (absent : objet vide). Un fichier illisible n'est jamais réécrit.
    public static func load(_ url: URL) throws -> [String: JSONValue] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0a || $0 == 0x0d || $0 == 0x09 }) { return [:] }
        guard case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw AgtError.refused("\(url.path) n'est pas un objet JSON lisible : rien n'y est écrit")
        }
        return o
    }

    /// Réécrit un settings.json d'un seul coup (fichier temporaire puis remplacement), sans suivre ni casser un lien.
    public static func save(_ o: [String: JSONValue], to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try enc.encode(JSONValue.object(o))
        data.append(0x0a)
        try data.write(to: url.resolvingSymlinksInPath(), options: .atomic)
    }
}

// MARK: - CLAUDE.md commun

public enum KitClaudeMd {
    /// Fichier du CLAUDE.md commun, posé à côté du CLAUDE.md du profil (import relatif, sans espace dans le chemin).
    public static func fileName(team: String) -> String { "agco-kit-\(team).md" }

    /// Lignes ajoutées au CLAUDE.md du profil.
    public static func lines(team: String, teamName: String) -> [String] {
        ["<!-- Kit de l'équipe \(label(teamName)) (Agent Companion, \(team)) -->", "@\(fileName(team: team))"]
    }

    /// Nom d'équipe tel qu'il entre dans le CLAUDE.md du profil. Il vient du serveur, sans signature : seuls des
    /// lettres, des chiffres, des espaces et quelques signes y passent, sur une ligne. Ni saut de ligne (une ligne de
    /// plus serait une consigne donnée à chaque session), ni « > » ou tirets doublés (fin du commentaire), ni « @ »
    /// ou « / » (import d'un autre fichier).
    static func label(_ name: String) -> String {
        var out = ""
        for u in name.unicodeScalars {
            if u == "-" {
                // Jamais deux tirets de suite.
                if out.last != "-" { out.append("-") }
                continue
            }
            let c = CharacterSet.alphanumerics.contains(u) || " .'’_&+".unicodeScalars.contains(u) ? Character(u) : " "
            if c == " ", out.isEmpty || out.last == " " { continue }
            out.append(c)
        }
        out = String(out.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        return out.isEmpty ? "sans nom" : out
    }

    public static func isInstalled(_ text: String, team: String) -> Bool {
        text.components(separatedBy: "\n").contains("@\(fileName(team: team))")
    }

    /// Ajoute l'import en fin de fichier s'il n'y est pas.
    public static func add(to text: String, team: String, teamName: String) -> String {
        guard !isInstalled(text, team: team) else { return text }
        var t = text
        if !t.isEmpty, !t.hasSuffix("\n") { t += "\n" }
        if !t.isEmpty { t += "\n" }
        return t + lines(team: team, teamName: teamName).joined(separator: "\n") + "\n"
    }

    /// Retire l'import et son commentaire, et la ligne vide laissée avant eux.
    public static func remove(from text: String, team: String) -> String {
        var out: [String] = []
        let marker = "(Agent Companion, \(team)) -->"
        for l in text.components(separatedBy: "\n") {
            if l == "@\(fileName(team: team)) " || l == "@\(fileName(team: team))" || (l.hasPrefix("<!-- Kit de l'équipe") && l.hasSuffix(marker)) {
                if out.last == "" { out.removeLast() }
                continue
            }
            out.append(l)
        }
        var r = out.joined(separator: "\n")
        if text.hasSuffix("\n"), !r.hasSuffix("\n"), !r.isEmpty { r += "\n" }
        return r
    }
}
