import CryptoKit
import Foundation

// Kit of a space team (ticket « App : kit d'équipe »). An admin publishes it from a folder:
//
//   kit.json        note, skills (git repository, chosen skills, pinned version), hints for secrets
//   CLAUDE.md       shared instructions, imported by an @ line in each profile's CLAUDE.md
//   settings.json   shared settings, merged into each profile's settings.json and removable
//   plugins/<nom>/  Claude Code plugins (MCP servers, hooks), served by a local marketplace
//
// The kit is stored encrypted in the space (`kit` objects). Skills are only a reference there: `npx skills`
// installs them from their repository and remains their sole owner. Secrets are never in it: a plugin
// declares them in `userConfig`, and the kit can say where to find them.

/// Content of a published kit, or of one proposed by a member.
public struct KitBundle: Codable, Equatable, Sendable {
    public var v = 1
    /// Publication number, increasing; 0 for a proposal or a folder not yet published.
    public var version: Int = 0
    public var publishedAt: Int64 = 0
    public var publishedBy: String = ""
    public var note: String?
    public var claudeMd: String?
    /// Shared settings: a JSON object.
    public var settings: JSONValue?
    public var skills: [KitSkillSource] = []
    public var plugins: [KitPlugin] = []
    public var secrets: [KitSecretHint] = []

    public init(note: String? = nil, claudeMd: String? = nil, settings: JSONValue? = nil, skills: [KitSkillSource] = [],
                plugins: [KitPlugin] = [], secrets: [KitSecretHint] = []) {
        self.note = note; self.claudeMd = claudeMd; self.settings = settings
        self.skills = skills; self.plugins = plugins; self.secrets = secrets
    }

    /// Content hash (without number or author): two publications of the same folder have the same one.
    public var digest: String {
        var c = self
        c.version = 0; c.publishedAt = 0; c.publishedBy = ""; c.note = nil
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: (try? enc.encode(c)) ?? Data()).hex
    }

    public var isEmpty: Bool { (claudeMd ?? "").isEmpty && settings == nil && skills.isEmpty && plugins.isEmpty }

    /// Names of the kit's skills, across all sources.
    public var skillNames: [String] { skills.flatMap(\.skills) }
}

/// Skills pulled from a git repository by `npx skills add <dépôt>[#<ref>] -s <skills>`.
public struct KitSkillSource: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case repo = "depot", skills, ref }
    public var repo: String
    public var skills: [String]
    /// Branch, tag or commit to install; the repository's default branch otherwise.
    public var ref: String?

    public init(repo: String, skills: [String], ref: String? = nil) { self.repo = repo; self.skills = skills; self.ref = ref }

    /// Source as `npx skills add` reads it.
    public var source: String { ref.map { "\(repo)#\($0)" } ?? repo }
}

/// Claude Code plugin of the kit: its files, as the admin published them.
public struct KitPlugin: Codable, Equatable, Sendable {
    public var name: String
    public var description: String?
    public var version: String?
    public var files: [KitFile]

    /// Hash of the files: the version served by the local marketplace depends on it, so that
    /// `claude plugin update` only reinstalls what changed.
    public var hash: String {
        var h = SHA256()
        for f in files.sorted(by: { $0.path < $1.path }) {
            h.update(data: Data(f.path.utf8)); h.update(data: Data([f.executable ? 1 : 0]))
            h.update(data: Data(f.data.utf8))
        }
        return h.finalize().hex
    }

    /// Version announced to Claude Code: the plugin's, followed by the hash of its files.
    public var servedVersion: String { "\(version ?? "0.0.0")-\(hash.prefix(12))" }

    /// Declared MCP servers (`.mcp.json` or `mcpServers` in `plugin.json`), for review.
    public var mcpServers: [String] {
        var names: Set<String> = []
        for path in [".mcp.json", ".claude-plugin/plugin.json"] {
            guard let f = files.first(where: { $0.path == path }), let d = Data(base64Encoded: f.data),
                  let v = try? JSONDecoder().decode(JSONValue.self, from: d), let servers = v["mcpServers"]?.objectValue else { continue }
            names.formUnion(servers.keys)
        }
        return names.sorted()
    }

    /// Does the plugin declare hooks (commands run by Claude Code)?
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

/// Where to find the value of a secret a plugin asks for (never the value itself).
public struct KitSecretHint: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case plugin, key = "cle", bitwarden, note }
    public var plugin: String?
    public var key: String
    public var bitwarden: String?
    public var note: String?

    public init(plugin: String? = nil, key: String, bitwarden: String? = nil, note: String? = nil) {
        self.plugin = plugin; self.key = key; self.bitwarden = bitwarden; self.note = note
    }
}

// MARK: - Dossier source

public enum KitFolder {
    public static let manifest = "kit.json"
    public static let claudeMd = "CLAUDE.md"
    public static let settings = "settings.json"
    public static let pluginsDir = "plugins"
    /// Total size of the plugins' files, and number of files.
    public static let maxBytes = 16 << 20
    public static let maxFiles = 2000

    /// Settings that run a command or provide credentials: refused in the shared layer (hooks
    /// go through a plugin, which everyone installs knowingly).
    /// `fileSuggestion` runs a command; `enabledPlugins` and `extraKnownMarketplaces` would enable a plugin without
    /// going through its visible installation. `env` and `permissions` remain allowed, the kit is there to share them, but
    /// filtered (`forbiddenEnv`, `forbiddenPermissions`).
    public static let forbiddenSettings: Set<String> = ["hooks", "apiKeyHelper", "awsAuthRefresh", "awsCredentialExport",
                                                        "otelHeadersHelper", "statusLine", "forceLoginMethod",
                                                        "fileSuggestion", "enabledPlugins", "extraKnownMarketplaces"]

    /// Variables the shared layer does not set for members: they change where conversations and the
    /// token go (API address, provider, proxy), or make code load at the start of Claude Code, Node,
    /// a shell or git. A deny list, hence incomplete by nature: it covers the known cases.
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

    /// What the shared layer cannot say in `permissions`: nothing but the `allow`, `ask` and
    /// `deny` lists (no `defaultMode`: the no-prompt mode is not imposed on a team), and in `allow` neither `*` nor a
    /// `Bash` open to any command (`Bash`, `Bash(*)`).
    static func forbiddenPermissions(_ v: JSONValue) -> [String] {
        guard case .object(let o) = v else { return [L("permissions (an object is expected)")] }
        var bad = o.keys.filter { !["allow", "ask", "deny"].contains($0) }.sorted().map { "permissions.\($0)" }
        for rule in o["allow"]?.stringArray ?? [] {
            let r = rule.replacingOccurrences(of: " ", with: "")
            let tool = String(r.prefix { $0 != "(" })
            let arg = r.dropFirst(tool.count).dropFirst().dropLast()
            let open = arg.isEmpty || arg.allSatisfy { $0 == "*" || $0 == ":" }
            if tool == "*" || (tool == "Bash" && open) {
                bad.append(L(format: "permissions.allow “%@”", rule))
            }
        }
        return bad
    }

    struct Manifest: Codable {
        var note: String?
        var skills: [KitSkillSource]?
        var secrets: [KitSecretHint]?
    }

    /// Reads and checks a kit folder. Returns an unpublished kit (version 0).
    public static func read(_ dir: URL) throws -> KitBundle {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { throw AgtError.invalid(L(format: "folder not found: %@", dir.path)) }
        var b = KitBundle()
        let mf = dir.appendingPathComponent(manifest)
        if fm.fileExists(atPath: mf.path) {
            let m: Manifest
            do { m = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: mf)) } catch {
                throw AgtError.invalid(L(format: "%@ unreadable: %@", manifest, "\(error)"))
            }
            b.note = m.note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            b.skills = m.skills ?? []
            b.secrets = m.secrets ?? []
        }
        let md = dir.appendingPathComponent(claudeMd)
        if fm.fileExists(atPath: md.path) {
            guard let text = String(data: try Data(contentsOf: md), encoding: .utf8) else { throw AgtError.invalid(L(format: "%@ is not UTF-8 text", claudeMd)) }
            b.claudeMd = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
        let st = dir.appendingPathComponent(settings)
        if fm.fileExists(atPath: st.path) {
            guard let v = try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: st)), case .object(let o) = v else {
                throw AgtError.invalid(L(format: "%@ must contain a JSON object", settings))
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
            throw AgtError.invalid(L(format: "plugin %@: .claude-plugin/plugin.json missing or unreadable", name))
        }
        guard m["name"]?.stringValue == name else { throw AgtError.invalid(L(format: "plugin %@: the name in plugin.json must be the folder's name", name)) }
        var files: [KitFile] = []
        let root = dir.resolvingSymlinksInPath().path
        guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]) else {
            throw AgtError.invalid(L(format: "plugin %@: folder unreadable", name))
        }
        for case let url as URL in en {
            let last = url.lastPathComponent
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            if last == ".git" || last == ".DS_Store" { if values.isDirectory == true { en.skipDescendants() }; continue }
            if values.isSymbolicLink == true { throw AgtError.invalid(L(format: "plugin %@: symbolic link refused (%@)", name, last)) }
            guard values.isRegularFile == true else { continue }
            let full = url.resolvingSymlinksInPath().path
            guard full.hasPrefix(root + "/") else { continue }
            let rel = String(full.dropFirst(root.count + 1))
            let d = try Data(contentsOf: url)
            total += d.count; count += 1
            guard total <= maxBytes, count <= maxFiles else {
                throw AgtError.invalid(L(format: "plugins too large: %lld MB and %lld files at most", maxBytes >> 20, maxFiles))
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

    /// Checks a kit read from a folder or received from the space: names, paths, settings.
    public static func validate(_ b: KitBundle) throws {
        var pluginNames: Set<String> = []
        for p in b.plugins {
            guard matches(namePattern, p.name) else { throw AgtError.invalid(L(format: "invalid plugin name: %@ (lowercase letters, digits, hyphens)", p.name)) }
            guard pluginNames.insert(p.name).inserted else { throw AgtError.invalid(L(format: "duplicate plugin: %@", p.name)) }
            guard p.files.contains(where: { $0.path == ".claude-plugin/plugin.json" }) else { throw AgtError.invalid(L(format: "plugin %@ has no plugin.json", p.name)) }
            for f in p.files {
                let parts = f.path.split(separator: "/", omittingEmptySubsequences: false)
                guard !f.path.hasPrefix("/"), !parts.contains(".."), !parts.contains(""), Data(base64Encoded: f.data) != nil else {
                    throw AgtError.invalid(L(format: "plugin %@: path refused %@", p.name, f.path))
                }
            }
        }
        var skillNames: Set<String> = []
        for s in b.skills {
            let repo = s.repo.trimmingCharacters(in: .whitespaces)
            guard !repo.isEmpty, !repo.hasPrefix("-"), !repo.contains(where: \.isWhitespace), !repo.contains("#") else {
                throw AgtError.invalid(L(format: "invalid skills repository: “%@”", s.repo))
            }
            if let r = s.ref, r.isEmpty || r.hasPrefix("-") || r.contains(where: \.isWhitespace) { throw AgtError.invalid(L(format: "invalid version for %@: “%@”", s.repo, r)) }
            guard !s.skills.isEmpty else { throw AgtError.invalid(L(format: "no skill chosen in %@", s.repo)) }
            for n in s.skills {
                guard matches(skillPattern, n) else { throw AgtError.invalid(L(format: "invalid skill name: %@", n)) }
                guard skillNames.insert(n).inserted else { throw AgtError.invalid(L(format: "skill listed twice in the kit: %@", n)) }
            }
        }
        if let st = b.settings {
            guard case .object(let o) = st else { throw AgtError.invalid(L("shared settings: a JSON object is expected")) }
            let bad = o.keys.filter(forbiddenSettings.contains).sorted()
            guard bad.isEmpty else {
                throw AgtError.invalid(L(format: "settings refused in the shared layer: %@ (a command goes through a plugin)", bad.joined(separator: ", ")))
            }
            if let env = o["env"] {
                guard case .object(let e) = env else { throw AgtError.invalid(L("shared settings: env must be an object")) }
                let names = e.keys.filter(forbiddenEnv).sorted()
                guard names.isEmpty else {
                    throw AgtError.invalid(L(format: "variables refused in the shared layer: %@ (they redirect Claude Code or load code; each person sets them on their own Mac)", names.joined(separator: ", ")))
                }
            }
            if let p = o["permissions"] {
                let rules = forbiddenPermissions(p)
                guard rules.isEmpty else {
                    throw AgtError.invalid(L(format: "permissions refused in the shared layer: %@ (no default mode, no tool allowed without limits)", rules.joined(separator: ", ")))
                }
            }
        }
        for h in b.secrets where h.key.trimmingCharacters(in: .whitespaces).isEmpty { throw AgtError.invalid(L("secret hint without a key")) }
    }

    /// Writes the kit into an empty or missing folder, in the format read by `read`.
    public static func write(_ b: KitBundle, to dir: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path), !(try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != ".DS_Store" }).isEmpty {
            throw AgtError.refused(L(format: "the folder %@ is not empty", dir.path))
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

    /// Local marketplace served to Claude Code: `.claude-plugin/marketplace.json` and one folder per plugin, each one's
    /// version following the hash of its files. The folder is rewritten entirely.
    public static func writeMarketplace(_ b: KitBundle, name: String, teamName: String, to dir: URL) throws {
        let fm = FileManager.default
        let staging = dir.deletingLastPathComponent().appendingPathComponent(".\(dir.lastPathComponent)-\(UUID().uuidString)")
        try fm.createDirectory(at: staging.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        var entries: [JSONValue] = []
        for p in b.plugins {
            let pdir = staging.appendingPathComponent(pluginsDir).appendingPathComponent(p.name)
            try writePlugin(p, to: pdir)
            // plugin.json's version wins over the marketplace's: both carry the hash.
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
                                 "metadata": ["description": .string(L(format: "%@ team kit", teamName))], "plugins": .array(entries)]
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

// MARK: - Shared settings layer

/// What the shared layer added to a profile's settings.json, to remove it without touching the rest.
public enum KitSettingsChange: Codable, Equatable, Sendable {
    /// Value set where there was none.
    case value(path: [String], value: JSONValue)
    /// Element added to an array.
    case item(path: [String], value: JSONValue)
    /// Object or array created to hold the layer (removed on removal if it is empty).
    case container(path: [String])
}

public enum KitSettings {
    /// Merges the layer into a profile's settings: objects merged, arrays extended, values set where
    /// there are none. A different value already present is kept and reported.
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

    /// Removes what the layer had added and that stayed unchanged; what the user changed since stays.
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

    /// Reads a settings.json (missing: empty object). An unreadable file is never rewritten.
    public static func load(_ url: URL) throws -> [String: JSONValue] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0a || $0 == 0x0d || $0 == 0x09 }) { return [:] }
        guard case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw AgtError.refused(L(format: "%@ is not a readable JSON object: nothing is written to it", url.path))
        }
        return o
    }

    /// Rewrites a settings.json in one go (temporary file then replacement), without following or breaking a link.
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
    /// Shared CLAUDE.md file, placed next to the profile's CLAUDE.md (relative import, no space in the path).
    public static func fileName(team: String) -> String { "agco-kit-\(team).md" }

    /// Lines added to the profile's CLAUDE.md.
    public static func lines(team: String, teamName: String) -> [String] {
        ["<!-- Kit de l'équipe \(label(teamName)) (Agent Companion, \(team)) -->", "@\(fileName(team: team))"]
    }

    /// Team name as it goes into the profile's CLAUDE.md. It comes from the server, unsigned: only
    /// letters, digits, spaces and a few symbols get through, on one line. No newline (an extra
    /// line would be an instruction given to every session), no ">" or double dashes (end of the comment), no "@"
    /// or "/" (import of another file).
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

    /// Appends the import at the end of the file if it is not there.
    public static func add(to text: String, team: String, teamName: String) -> String {
        guard !isInstalled(text, team: team) else { return text }
        var t = text
        if !t.isEmpty, !t.hasSuffix("\n") { t += "\n" }
        if !t.isEmpty { t += "\n" }
        return t + lines(team: team, teamName: teamName).joined(separator: "\n") + "\n"
    }

    /// Removes the import and its comment, and the empty line left before them.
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
