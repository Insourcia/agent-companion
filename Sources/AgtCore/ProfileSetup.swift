import Foundation

/// Creating one profile per Claude account and sharing configuration between profiles (multi-account spec, steps 2 and 3).
///
/// A profile lives in `~/.claude-<name>`: that is the `CLAUDE_CONFIG_DIR` convention, which other tools
/// know, and the folder (session history, login) outlives the app. Claude Code names the keychain item
/// after the path: a profile cannot move without losing its login, hence a fixed location.
///
/// Every function takes the home folder as a parameter, so tests never touch the
/// real profiles.
public enum ProfileSetup {
    /// Items shared through a symbolic link: what describes the user, not the account.
    public static let linkedItems = ["skills", "agents", "commands", "output-styles", "CLAUDE.md"]

    /// `Travail perso` → `travail-perso`; nil if nothing usable.
    public static func sanitize(_ name: String) -> String? {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR")).lowercased()
        var out = ""
        for c in folded {
            if c.isASCII && (c.isLetter || c.isNumber) { out.append(c) } else if !out.hasSuffix("-") { out.append("-") }
        }
        let s = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? nil : String(s.prefix(32))
    }

    public static func directory(home: String, name: String) -> String {
        (home as NSString).appendingPathComponent(".claude-\(name)")
    }

    /// Creates `~/.claude-<name>` (mode 700) and its `projects/`, which profile discovery expects.
    /// Refuses a folder that already exists: another account's folder must not be reused by mistake.
    public static func create(home: String, name raw: String) throws -> String {
        guard let name = sanitize(raw) else { throw AgtError.invalid(L(format: "empty or invalid profile name: %@", raw)) }
        let dir = directory(home: home, name: name)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir) { throw AgtError.refused(L(format: "%@ already exists", dir)) }
        try fm.createDirectory(atPath: (dir as NSString).appendingPathComponent("projects"), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        return dir
    }

    public struct ShareReport: Equatable, Sendable {
        public var linked: [String] = []
        public var already: [String] = []
        /// Item present on both sides without being the same: left as is.
        public var skipped: [String] = []
        public var settingsCopied = false
        public var mcpAdded: [String] = []
        public var memoryLinked: [String] = []
        public init() {}
    }

    /// Shares the configuration of `source` with `target`, without overwriting anything:
    /// - `skills`, `agents`, `commands`, `output-styles` and `CLAUDE.md` become links to the source's;
    /// - `settings.json` is copied if missing (a copy, not a link: permissions and hooks may differ),
    ///   without the app's statusline, which is specific to each profile (`statuslineDir`);
    /// - user-scope MCP servers missing from the target are added to it (`mcp: false` to skip this,
    ///   for instance when a session is running on the target: Claude Code rewrites that file);
    /// - each project's memory in the source is linked into the target when the target has none.
    public static func share(from source: String, to target: String, statuslineDir: String? = nil, mcp: Bool = true) throws -> ShareReport {
        let fm = FileManager.default
        var r = ShareReport()
        func real(_ p: String) -> String { URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
        func exists(_ p: String) -> Bool { (try? fm.attributesOfItem(atPath: p)) != nil }

        for item in linkedItems {
            let from = (source as NSString).appendingPathComponent(item)
            guard fm.fileExists(atPath: from) else { continue }
            let to = (target as NSString).appendingPathComponent(item)
            if exists(to) {
                if real(to) == real(from) { r.already.append(item) } else { r.skipped.append(item) }
                continue
            }
            try fm.createSymbolicLink(atPath: to, withDestinationPath: real(from))
            r.linked.append(item)
        }

        let settingsFrom = (source as NSString).appendingPathComponent("settings.json")
        let settingsTo = (target as NSString).appendingPathComponent("settings.json")
        if !exists(settingsTo), let data = fm.contents(atPath: settingsFrom),
           var o = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let dir = statuslineDir, let sl = o["statusLine"] as? [String: Any], let cmd = sl["command"] as? String, cmd.contains(dir) {
                o["statusLine"] = nil
            }
            let out = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try out.write(to: URL(fileURLWithPath: settingsTo), options: .atomic)
            r.settingsCopied = true
        }

        if mcp { r.mcpAdded = try shareMCP(from: source, to: target) }

        let projects = (source as NSString).appendingPathComponent("projects")
        for slug in ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).sorted() {
            let mem = (projects as NSString).appendingPathComponent("\(slug)/memory")
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: mem, isDirectory: &isDir), isDir.boolValue else { continue }
            let dest = (target as NSString).appendingPathComponent("projects/\(slug)/memory")
            if exists(dest) { continue }
            try fm.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: dest, withDestinationPath: real(mem))
            r.memoryLinked.append(slug)
        }
        return r
    }

    /// User-scope MCP servers of `source` that `target` lacks: a session moved there would start without them.
    public static func missingMCP(from source: String, to target: String) -> [String] {
        func servers(_ dir: String) -> [String: Any] {
            guard let d = FileManager.default.contents(atPath: ClaudeAccount.file(configDir: dir)),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
            return o["mcpServers"] as? [String: Any] ?? [:]
        }
        let mine = servers(target)
        return servers(source).keys.filter { mine[$0] == nil }.sorted()
    }

    /// Adds to the target the user-scope MCP servers it lacks; removes or modifies nothing.
    /// The other keys of the account file (login, preferences) are kept as they are.
    static func shareMCP(from source: String, to target: String) throws -> [String] {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: ClaudeAccount.file(configDir: source)),
              let src = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = src["mcpServers"] as? [String: Any], !servers.isEmpty else { return [] }
        let file = ClaudeAccount.file(configDir: target)
        var dst: [String: Any] = [:]
        if let d = fm.contents(atPath: file) {
            guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                throw AgtError.refused(L(format: "%@ unreadable: MCP servers not shared", file))
            }
            dst = o
        }
        var mine = dst["mcpServers"] as? [String: Any] ?? [:]
        let added = servers.keys.filter { mine[$0] == nil }.sorted()
        guard !added.isEmpty else { return [] }
        for k in added { mine[k] = servers[k] }
        dst["mcpServers"] = mine
        let out = try JSONSerialization.data(withJSONObject: dst, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: URL(fileURLWithPath: file), options: .atomic)
        // Account file: readable by the user only, as Claude Code creates it.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        return added
    }
}
