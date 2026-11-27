import Foundation

/// Création d'un profil par compte Claude et partage de configuration entre profils (spec multi-comptes, étapes 2 et 3).
///
/// Un profil vit dans `~/.claude-<nom>` : c'est la convention de `CLAUDE_CONFIG_DIR`, que les autres outils
/// connaissent, et le dossier (historique des sessions, connexion) survit à l'app. Claude Code nomme l'élément du
/// trousseau d'après le chemin : un profil ne se déplace pas sans perdre sa connexion, d'où un emplacement fixe.
///
/// Toutes les fonctions prennent le dossier personnel en paramètre, si bien que les tests ne touchent jamais les
/// vrais profils.
public enum ProfileSetup {
    /// Éléments partagés par lien symbolique : ce qui décrit l'utilisateur, pas le compte.
    public static let linkedItems = ["skills", "agents", "commands", "output-styles", "CLAUDE.md"]

    /// `Travail perso` → `travail-perso` ; nil si rien d'utilisable.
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

    /// Crée `~/.claude-<nom>` (droits 700) et son `projects/`, que la découverte des profils attend.
    /// Refuse un dossier qui existe déjà : on ne réutilise pas le dossier d'un autre compte par mégarde.
    public static func create(home: String, name raw: String) throws -> String {
        guard let name = sanitize(raw) else { throw AgtError.invalid("nom de profil vide ou invalide : \(raw)") }
        let dir = directory(home: home, name: name)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir) { throw AgtError.refused("\(dir) existe déjà") }
        try fm.createDirectory(atPath: (dir as NSString).appendingPathComponent("projects"), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        return dir
    }

    public struct ShareReport: Equatable, Sendable {
        public var linked: [String] = []
        public var already: [String] = []
        /// Élément présent des deux côtés sans être le même : laissé tel quel.
        public var skipped: [String] = []
        public var settingsCopied = false
        public var mcpAdded: [String] = []
        public var memoryLinked: [String] = []
        public init() {}
    }

    /// Partage la configuration de `source` avec `target`, sans rien écraser :
    /// - `skills`, `agents`, `commands`, `output-styles` et `CLAUDE.md` deviennent des liens vers ceux de la source ;
    /// - `settings.json` est copié s'il manque (une copie, pas un lien : permissions et hooks peuvent différer),
    ///   sans la statusline de l'app, propre à chaque profil (`statuslineDir`) ;
    /// - les serveurs MCP de portée utilisateur absents de la cible y sont ajoutés (`mcp: false` pour s'abstenir,
    ///   par exemple quand une session tourne sur la cible : Claude Code réécrit ce fichier) ;
    /// - la mémoire de chaque projet de la source est liée dans la cible quand la cible n'en a pas.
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

    /// Ajoute à la cible les serveurs MCP de portée utilisateur qu'elle n'a pas ; ne retire ni ne modifie rien.
    /// Les autres clés du fichier de compte (connexion, préférences) sont gardées telles quelles.
    static func shareMCP(from source: String, to target: String) throws -> [String] {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: ClaudeAccount.file(configDir: source)),
              let src = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = src["mcpServers"] as? [String: Any], !servers.isEmpty else { return [] }
        let file = ClaudeAccount.file(configDir: target)
        var dst: [String: Any] = [:]
        if let d = fm.contents(atPath: file) {
            guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                throw AgtError.refused("\(file) illisible : serveurs MCP non partagés")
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
        // Fichier de compte : lisible par l'utilisateur seul, comme Claude Code le crée.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        return added
    }
}
