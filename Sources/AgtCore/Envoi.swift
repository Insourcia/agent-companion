import Foundation

// Envois de l'espace (ticket « App : envoyer et reprendre une session ») : une session ou un fichier, chiffrés pour
// les Mac du destinataire et ceux de l'expéditeur avec une clé à usage unique (`DirectSealed.sealChunks`), rangés
// dans l'Object Store `envois` de l'équipe (7 jours au plus), et annoncés par un message direct qui porte
// `envoi:<id>`. Le serveur ne voit qu'un nom opaque et du chiffré.

/// Contenu d'un envoi, tel qu'il est chiffré.
public struct EnvoiContent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case session, fichier }
    public var v = 1
    public var kind: Kind
    /// Destinataire : nom court, ou `all`. Un envoi à une personne est effacé de l'espace dès qu'elle l'a reçu.
    public var to: String
    /// Titre de la session, ou nom du fichier.
    public var name: String
    public var note: String?
    public var at: Int64
    public var session: EnvoiSession?
    public var file: Data?

    public init(kind: Kind, to: String, name: String, note: String? = nil, at: Int64 = nowMs(), session: EnvoiSession? = nil, file: Data? = nil) {
        self.kind = kind; self.to = to; self.name = name; self.note = note; self.at = at; self.session = session; self.file = file
    }

    /// Encodé puis compressé (les transcripts se compressent très bien), avant chiffrement.
    public func packed() throws -> Data {
        let json = try JSONEncoder().encode(self)
        return try (json as NSData).compressed(using: .lzfse) as Data
    }

    public static func unpacked(_ data: Data) throws -> EnvoiContent {
        guard let json = try? (data as NSData).decompressed(using: .lzfse) as Data else { throw AgtError.invalid("envoi illisible") }
        guard let c = try? JSONDecoder().decode(EnvoiContent.self, from: json), c.v == 1 else {
            throw AgtError.invalid("envoi dans un format inconnu (version plus récente de l'app ?)")
        }
        return c
    }
}

/// Session envoyée : son transcript (sous-agents compris, secrets masqués) et ses repères git. Aucun fichier du
/// dépôt : le code passe par git.
public struct EnvoiSession: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    /// Dossier de la session chez l'expéditeur, remappé à la réception vers le clone du collègue.
    public var cwd: String
    public var git: EnvoiGit?
    /// Chemins relatifs au dossier projet de Claude Code : `<id>.jsonl`, `<id>/subagents/…`.
    public var files: [EnvoiFile]
    /// Secrets masqués avant l'envoi.
    public var masked: Int

    public init(id: String, title: String?, cwd: String, git: EnvoiGit?, files: [EnvoiFile], masked: Int) {
        self.id = id; self.title = title; self.cwd = cwd; self.git = git; self.files = files; self.masked = masked
    }

    public var size: Int { files.reduce(0) { $0 + $1.data.count } }
}

public struct EnvoiFile: Codable, Equatable, Sendable {
    public var path: String
    public var data: Data
    public init(path: String, data: Data) { self.path = path; self.data = data }
}

/// Repères git de la session chez l'expéditeur.
public struct EnvoiGit: Codable, Equatable, Sendable {
    /// URL du dépôt (sans identifiants).
    public var remote: String
    /// Branche distante suivie (`feature/x`), si la branche est poussée.
    public var branch: String?
    public var commit: String
    /// Racine du dépôt chez l'expéditeur, et le dossier de la session relatif à elle (`""` : la racine).
    public var root: String
    public var relDir: String
    /// Racine relative au dossier personnel de l'expéditeur (`Perso/agent-companion`), pour proposer où cloner.
    public var rootFromHome: String?
    public var pushed: Bool

    public init(remote: String, branch: String?, commit: String, root: String, relDir: String, rootFromHome: String?, pushed: Bool) {
        self.remote = remote; self.branch = branch; self.commit = commit; self.root = root; self.relDir = relDir
        self.rootFromHome = rootFromHome; self.pushed = pushed
    }
}

/// Pointeur `envoi:<id>` dans le texte du message qui annonce un envoi.
public enum EnvoiPointer {
    public static func format(_ id: String) -> String { "envoi:\(id)" }

    public static func parse(_ text: String) -> String? {
        guard let r = text.range(of: #"envoi:[0-9a-f]{32}\b"#, options: .regularExpression) else { return nil }
        return String(text[r].dropFirst("envoi:".count))
    }

    public static func newID() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// Objet rangé dans `envois` : `AGCOENV1`, longueur de l'en-tête (4 octets), en-tête JSON (manifeste signé et taille
/// des morceaux), puis les morceaux chiffrés bout à bout. Le condensat du manifeste couvre leur concaténation, et
/// chaque morceau porte son numéro et la marque de fin : un découpage faussé ne s'ouvre pas.
public enum EnvoiPacket {
    static let magic = Data("AGCOENV1".utf8)
    struct Header: Codable { var m: DirectSealed; var t: Int }

    public static func encode(manifest: DirectSealed, chunkSize: Int, chunks: [Data]) throws -> Data {
        let header = try JSONEncoder().encode(Header(m: manifest, t: chunkSize))
        var out = magic
        withUnsafeBytes(of: UInt32(header.count).bigEndian) { out.append(contentsOf: $0) }
        out += header
        for c in chunks { out += c }
        return out
    }

    public static func decode(_ data: Data) throws -> (manifest: DirectSealed, chunks: [Data]) {
        let bad = EspaceCryptoError.format("envoi illisible")
        let d = Data(data)
        guard d.count >= magic.count + 4, d.prefix(magic.count) == magic else { throw bad }
        let n = d.subdata(in: magic.count..<(magic.count + 4)).reduce(0) { $0 << 8 | Int($1) }
        let start = magic.count + 4
        guard n > 0, n <= 1 << 20, d.count >= start + n, let h = try? JSONDecoder().decode(Header.self, from: d.subdata(in: start..<(start + n))),
              let count = h.m.morceaux, count >= 1, h.t > 0 else { throw bad }
        let step = h.t + 16
        var chunks: [Data] = []
        var at = start + n
        for i in 0..<count {
            let end = i == count - 1 ? d.count : at + step
            guard end <= d.count, end - at >= 16, end - at <= step else { throw bad }
            chunks.append(d.subdata(in: at..<end))
            at = end
        }
        guard at == d.count else { throw bad }
        return (h.m, chunks)
    }
}

/// Secrets d'un transcript avant l'envoi : ceux qu'on reconnaît sont masqués ; les chaînes longues et aléatoires
/// qui pourraient en être sont signalées (et masquées si on le demande) pour la relecture.
public enum SecretScan {
    public struct Finding: Codable, Equatable, Hashable, Sendable {
        /// Sorte de secret (`jeton GitLab`, `mot de passe`, `chaîne aléatoire`).
        public var kind: String
        /// Contexte de l'occurrence, secret masqué ou tronqué.
        public var excerpt: String
        public init(kind: String, excerpt: String) { self.kind = kind; self.excerpt = excerpt }
    }

    public struct Result: Sendable {
        public var text: String
        public var masked: [Finding]
        public var doubtful: [Finding]
    }

    public static let mask = "<secret>"

    struct Rule { let kind: String; let re: NSRegularExpression; let group: Int }

    static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }

    /// Masqués d'office. Aucune règle ne déborde d'une chaîne JSON : ni guillemet ni barre oblique inverse dans ce
    /// qui est remplacé (sauf le bloc de clé privée, remplacé d'un bout à l'autre avec ses `\n`).
    static let rules: [Rule] = [
        Rule(kind: "clé privée", re: rx(#"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----"#), group: 0),
        Rule(kind: "jeton Anthropic", re: rx(#"\bsk-ant-[A-Za-z0-9_-]{16,}"#), group: 0),
        Rule(kind: "jeton OpenAI ou autre sk-", re: rx(#"\bsk-[A-Za-z0-9_-]{16,}"#), group: 0),
        Rule(kind: "jeton GitHub", re: rx(#"\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"#), group: 0),
        Rule(kind: "jeton GitLab", re: rx(#"\bglpat-[A-Za-z0-9_-]{16,}"#), group: 0),
        Rule(kind: "jeton Slack", re: rx(#"\bxox[abposr]-[A-Za-z0-9-]{10,}"#), group: 0),
        Rule(kind: "jeton Notion", re: rx(#"\b(ntn_|secret_)[A-Za-z0-9]{20,}"#), group: 0),
        Rule(kind: "clé AWS", re: rx(#"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#), group: 0),
        Rule(kind: "clé Google", re: rx(#"\bAIza[0-9A-Za-z_-]{35}"#), group: 0),
        Rule(kind: "jeton Hugging Face", re: rx(#"\bhf_[A-Za-z0-9]{30,}"#), group: 0),
        Rule(kind: "jeton npm", re: rx(#"\bnpm_[A-Za-z0-9]{36}"#), group: 0),
        Rule(kind: "JWT", re: rx(#"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#), group: 0),
        Rule(kind: "mot de passe dans une URL", re: rx(#"\b[a-z][a-z0-9+.-]*://[^:/\s"'@\\]+:([^@\s"'/\\]{3,})@"#), group: 1),
        Rule(kind: "en-tête d'autorisation", re: rx(#"(?i)\b(?:bearer|basic)\s+([A-Za-z0-9._~+/=-]{16,})"#), group: 1),
        Rule(kind: "mot de passe ou clé", re: rx(
            #"(?i)\b(?:password|passwd|pwd|mot_de_passe|secret|client_secret|api[_-]?key|apikey|access[_-]?key|secret[_-]?key|auth[_-]?token|access[_-]?token|refresh[_-]?token|private[_-]?key|token)(?:\\?["'])?\s*[:=]\s*(?:\\?["'])?([^\s"'\\,;{}()\[\]<>]{8,})"#),
             group: 1),
    ]

    /// Chaîne longue mêlant majuscules, minuscules et chiffres : peut-être un secret d'un format inconnu.
    static let doubtfulRe = rx(#"(?<![A-Za-z0-9+/_.-])[A-Za-z0-9+/_-]{32,100}(?![A-Za-z0-9+/_.-])"#)
    static let ordinaryPrefixes = ["toolu_", "srvtoolu_", "msg_", "req_", "chatcmpl-", "call_", "file_", "run_", "sha256-", "sha512-"]

    static func looksRandom(_ s: String) -> Bool {
        if ordinaryPrefixes.contains(where: { s.hasPrefix($0) }) || s.contains("/") && !s.contains("+") { return false }
        var lower = 0, upper = 0, digit = 0
        for c in s.unicodeScalars {
            if CharacterSet.lowercaseLetters.contains(c) { lower += 1 } else if CharacterSet.uppercaseLetters.contains(c) { upper += 1 }
            else if CharacterSet.decimalDigits.contains(c) { digit += 1 }
        }
        // Mélange des trois, sans être un mot composé (camelCase, snake_case) : peu de séparateurs, beaucoup de chiffres.
        return lower >= 4 && upper >= 4 && digit >= 4 && s.filter({ $0 == "_" || $0 == "-" }).count <= 2
    }

    /// Contexte d'une occurrence : 30 caractères de part et d'autre, sur une ligne.
    static func excerpt(_ text: NSString, _ range: NSRange, shown: String) -> String {
        let before = text.substring(with: NSRange(location: max(0, range.location - 30), length: min(30, range.location)))
        let afterStart = range.location + range.length
        let after = text.substring(with: NSRange(location: afterStart, length: min(30, text.length - afterStart)))
        return ("…" + before + shown + after + "…").replacingOccurrences(of: "\n", with: " ")
    }

    /// Masque ce qui est reconnu ; signale (ou masque avec `maskDoubtful`) les chaînes douteuses.
    public static func scan(_ text: String, maskDoubtful: Bool = false) -> Result {
        var s = text
        var masked: [Finding] = []
        for r in rules {
            let ns = s as NSString
            let matches = r.re.matches(in: s, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let out = NSMutableString(string: s)
            for m in matches.reversed() {
                let g = m.range(at: r.group)
                guard g.location != NSNotFound, ns.substring(with: g) != mask else { continue }
                out.replaceCharacters(in: g, with: mask)
            }
            // Contexte lu après masquage : un secret voisin de la même sorte n'y apparaît pas en clair.
            let done = out as String, dn = done as NSString, maskLength = (mask as NSString).length
            var shift = 0
            for m in matches {
                let g = m.range(at: r.group)
                guard g.location != NSNotFound, ns.substring(with: g) != mask else { continue }
                masked.append(Finding(kind: r.kind, excerpt: excerpt(dn, NSRange(location: g.location + shift, length: maskLength), shown: mask)))
                shift += maskLength - g.length
            }
            s = done
        }
        var doubtful: [Finding] = []
        let ns = s as NSString
        let candidates = doubtfulRe.matches(in: s, range: NSRange(location: 0, length: ns.length)).filter { looksRandom(ns.substring(with: $0.range)) }
        for m in candidates {
            let v = ns.substring(with: m.range)
            doubtful.append(Finding(kind: "chaîne aléatoire", excerpt: excerpt(ns, m.range, shown: maskDoubtful ? mask : "\(v.prefix(4))…(\(v.count) car.)")))
        }
        if maskDoubtful, !candidates.isEmpty {
            let out = NSMutableString(string: s)
            for m in candidates.reversed() { out.replaceCharacters(in: m.range, with: mask) }
            s = out as String
        }
        return Result(text: s, masked: masked, doubtful: doubtful)
    }

    /// Transcript JSONL : chaque ligne passée au crible, et gardée en JSON valide (une ligne que le masquage aurait
    /// cassée est masquée valeur par valeur).
    public static func scanJSONL(_ data: Data, maskDoubtful: Bool = false) -> (data: Data, masked: [Finding], doubtful: [Finding]) {
        let text = String(decoding: data, as: UTF8.self)
        var lines: [String] = []
        var masked: [Finding] = [], doubtful: [Finding] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let r = scan(String(line), maskDoubtful: maskDoubtful)
            masked += r.masked; doubtful += r.doubtful
            if r.text != line, !isJSON(r.text), isJSON(String(line)) {
                lines.append(scanValues(String(line), maskDoubtful: maskDoubtful) ?? "{}")
            } else {
                lines.append(r.text)
            }
        }
        return (Data(lines.joined(separator: "\n").utf8), masked, doubtful)
    }

    static func isJSON(_ s: String) -> Bool { (try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed])) != nil }

    static func scanValues(_ line: String, maskDoubtful: Bool) -> String? {
        guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: [.fragmentsAllowed]) else { return nil }
        func walk(_ v: Any) -> Any {
            switch v {
            case let s as String: return scan(s, maskDoubtful: maskDoubtful).text
            case let a as [Any]: return a.map(walk)
            case let d as [String: Any]: return d.mapValues(walk)
            default: return v
            }
        }
        guard let out = try? JSONSerialization.data(withJSONObject: walk(o), options: [.fragmentsAllowed, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Remappage d'un transcript reçu : le dossier de l'expéditeur devient celui du collègue, partout où il apparaît
/// comme chemin (pas dans `/x/projet2` quand le dossier est `/x/projet`).
public enum EnvoiRemap {
    public static func apply(_ data: Data, from: String, to: String) -> Data {
        guard from != to, !from.isEmpty else { return data }
        var text = String(decoding: data, as: UTF8.self)
        // Tel quel (JSON.stringify de Claude Code), et avec les « / » échappés (d'autres sérialiseurs JSON).
        let escaped = { (s: String) in s.replacingOccurrences(of: "/", with: "\\/") }
        for (a, b) in [(from, to), (escaped(from), escaped(to))] {
            let re = try! NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: a) + #"(?![^/"\\\s'`:;,)\]}>])"#)
            text = re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length),
                                               withTemplate: NSRegularExpression.escapedTemplate(for: b))
        }
        return Data(text.utf8)
    }
}

/// Dépôt git d'un dossier, lu par la commande `git`.
public enum Git {
    public static var path: String {
        ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"
    }

    /// `git -C <dossier> …`, sans invite d'identifiants (une commande qui en aurait besoin échoue au lieu d'attendre).
    @discardableResult
    public static func run(_ args: [String], in dir: String, timeout: TimeInterval = 30) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-C", dir] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_SSH_COMMAND"] = env["GIT_SSH_COMMAND"] ?? "ssh -o BatchMode=yes"
        env["LC_ALL"] = "C"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out; p.standardError = out; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (127, "\(error)") }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); killer.cancel()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func value(_ args: [String], in dir: String) -> String? {
        let r = run(args, in: dir)
        return r.status == 0 && !r.out.isEmpty ? r.out : nil
    }

    /// Raison d'un échec git, lisible en une ligne : la dernière ligne « fatal: »/« error: » de la sortie, sinon
    /// la dernière ligne non vide (le reste est souvent le bruit d'un assistant d'identifiants).
    static func reason(_ out: String) -> String {
        let lines = out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let line = lines.last { $0.hasPrefix("fatal:") || $0.hasPrefix("error:") } ?? lines.last ?? "échec sans message"
        let auth = ["could not read Username", "Authentication failed", "Permission denied (publickey)", "terminal prompts disabled"]
        if auth.contains(where: { out.contains($0) }) { return "accès au dépôt refusé sans identifiants enregistrés (\(line.prefix(160)))" }
        return String(line.prefix(200))
    }

    /// URL sans identifiants (`https://jeton@hôte/…` → `https://hôte/…`).
    public static func stripCredentials(_ url: String) -> String {
        guard let r = url.range(of: "://"), let at = url[r.upperBound...].firstIndex(of: "@") else { return url }
        let host = url[r.upperBound...]
        if let slash = host.firstIndex(of: "/"), slash < at { return url }
        return String(url[..<r.upperBound]) + url[url.index(after: at)...]
    }

    /// Forme comparable d'une URL de dépôt : `hôte/chemin` en minuscules, sans `.git` ni identifiants.
    public static func normalizedRemote(_ url: String) -> String {
        var t = stripCredentials(url.trimmingCharacters(in: .whitespacesAndNewlines))
        if let r = t.range(of: "://") {
            t = String(t[r.upperBound...])
            if let at = t.firstIndex(of: "@"), t[..<at].firstIndex(of: "/") == nil { t = String(t[t.index(after: at)...]) }
            if let colon = t.firstIndex(of: ":"), let slash = t.firstIndex(of: "/"), colon < slash { t.removeSubrange(colon..<slash) }  // port
        } else if let at = t.firstIndex(of: "@"), let colon = t.firstIndex(of: ":"), at < colon {
            t = String(t[t.index(after: at)...]).replacingOccurrences(of: ":", with: "/", options: [], range: nil)
        }
        t = t.lowercased()
        while t.hasSuffix("/") { t.removeLast() }
        if t.hasSuffix(".git") { t.removeLast(4) }
        return t
    }

    /// État du dépôt d'un dossier, pour l'envoi.
    public struct State: Codable, Equatable, Sendable {
        public var root: String
        public var remoteName: String?
        public var remote: String?
        /// Branche de la session (celle notée dans son transcript si elle existe encore, sinon celle en place).
        public var branch: String?
        /// Branche distante suivie (`feature/x`), et commits locaux qui n'y sont pas.
        public var upstream: String?
        public var ahead: Int
        /// Branche distante qui contient déjà le dernier commit, quand la branche suivie ne le contient pas
        /// (branche fusionnée puis supprimée du remote, branche jamais poussée mais commit déjà dans `main`).
        public var containedIn: String?
        public var commit: String
        /// Fichiers modifiés ou nouveaux (les 20 premiers), et leur nombre ; vides si la session est sur une autre
        /// branche que celle en place.
        public var dirty: [String]
        public var dirtyCount: Int

        public var pushed: Bool { (upstream != nil && ahead == 0) || containedIn != nil }
        /// Branche distante que le collègue récupère.
        public var remoteBranch: String? { upstream != nil && ahead == 0 ? upstream : containedIn ?? upstream }
    }

    /// Racine du dépôt de `dir`, et le nom du remote qui pointe vers `url` (même forme normalisée), s'il y en a un.
    public static func matchingRemote(in dir: String, url: String) -> (root: String, remote: String)? {
        guard let root = value(["rev-parse", "--show-toplevel"], in: dir) else { return nil }
        let want = normalizedRemote(url)
        for name in (value(["remote"], in: root) ?? "").split(separator: "\n").map(String.init) {
            if let u = value(["remote", "get-url", name], in: root), normalizedRemote(u) == want { return (root, name) }
        }
        return nil
    }

    nonisolated(unsafe) private static let scpLike = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9.-]*:[A-Za-z0-9._~/][A-Za-z0-9._~/+-]*$"#)

    /// Adresse de dépôt que l'app accepte de cloner quand elle vient d'un envoi : `https://`, `ssh://` ou la forme
    /// `git@hôte:chemin`. Tout le reste est refusé : `ext::` et `file://` (une commande ou un chemin de ce Mac),
    /// `http://` et `git://` (en clair), et ce qui commencerait par un tiret.
    public static func cloneable(_ url: String) -> Bool {
        guard !url.isEmpty, url.utf8.count <= 2000, !url.hasPrefix("-"),
              url.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value != 0x7F }) else { return false }
        if url.contains("://") {
            guard let u = URL(string: url), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty, !host.hasPrefix("-"),
                  u.user?.hasPrefix("-") != true else { return false }
            return scheme == "https" || scheme == "ssh"
        }
        return scpLike.firstMatch(in: url, range: NSRange(location: 0, length: (url as NSString).length)) != nil
    }

    /// Nom de branche reçu d'un envoi, avant de le passer à git : rien qui se lise comme une option ou une révision.
    public static func safeBranch(_ b: String) -> Bool {
        !b.isEmpty && b.utf8.count <= 250 && !b.hasPrefix("-") && !b.hasPrefix("/") && !b.hasSuffix("/") && !b.hasSuffix(".") && !b.hasSuffix(".lock")
            && !b.contains("..") && !b.contains("@{") && !b.contains("//")
            && b.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F && !"~^:?*[\\".unicodeScalars.contains($0) }
    }

    /// Clone `url` dans `dir` (absent, dans un dossier existant).
    public static func clone(_ url: String, to dir: String) throws {
        let parent = (dir as NSString).deletingLastPathComponent
        guard cloneable(url) else {
            throw AgtError.refused("adresse de dépôt refusée (https:// ou ssh attendu) : cloner soi-même, puis reprendre dans ce dossier")
        }
        guard FileManager.default.fileExists(atPath: parent) else { throw AgtError.notFound("dossier \(parent) introuvable") }
        guard !FileManager.default.fileExists(atPath: dir) else { throw AgtError.refused("\(dir) existe déjà") }
        let r = run(["clone", "--", url, dir], in: parent, timeout: 600)
        guard r.status == 0 else { throw AgtError.refused("clone de \(url) impossible : \(reason(r.out))") }
    }

    /// Récupère la branche `branch` du remote `remote` et s'y place quand c'est sans risque : arbre propre, et
    /// branche locale absente ou en retard (avance rapide). Sinon, la laisse récupérée et dit pourquoi.
    public static func checkout(branch: String, remote: String, commit: String?, in root: String) -> [String] {
        guard safeBranch(branch) else { return ["nom de branche refusé : la récupérer soi-même"] }
        // Le commit annoncé ne sert qu'à une comparaison : un nom qui n'est pas une empreinte est ignoré.
        let commit = commit.flatMap { $0.range(of: "^[0-9a-fA-F]{7,64}$", options: .regularExpression) != nil ? $0 : nil }
        var notes: [String] = []
        let f = run(["fetch", remote, "refs/heads/\(branch):refs/remotes/\(remote)/\(branch)"], in: root, timeout: 300)
        guard f.status == 0 else { return ["branche \(branch) non récupérée : \(reason(f.out)) ; la récupérer soi-même (git fetch \(remote) \(branch))"] }
        let tracking = "\(remote)/\(branch)"
        let dirty = !(value(["status", "--porcelain", "--untracked-files=no"], in: root) ?? "").isEmpty
        let current = value(["symbolic-ref", "--quiet", "--short", "HEAD"], in: root)
        let localExists = run(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: root).status == 0
        if dirty, current != branch {
            notes.append("branche \(tracking) récupérée ; fichiers modifiés dans le clone : changer de branche soi-même")
        } else if !localExists {
            let r = run(["checkout", "-b", branch, "--track", tracking], in: root)
            notes.append(r.status == 0 ? "branche \(branch) créée depuis \(tracking)" : "passage sur \(branch) impossible : \(reason(r.out))")
        } else if run(["merge-base", "--is-ancestor", "refs/heads/\(branch)", tracking], in: root).status == 0 {
            if current != branch {
                let r = run(["checkout", branch], in: root)
                if r.status != 0 { return notes + ["passage sur \(branch) impossible : \(reason(r.out))"] }
            }
            let r = run(["merge", "--ff-only", tracking], in: root)
            notes.append(r.status == 0 ? "branche \(branch) à jour de \(tracking)" : "avance de \(branch) impossible : \(reason(r.out))")
        } else {
            notes.append("la branche locale \(branch) a des commits absents de \(tracking) : laissée telle quelle")
        }
        if let commit, value(["symbolic-ref", "--quiet", "--short", "HEAD"], in: root) == branch,
           run(["merge-base", "--is-ancestor", commit, "HEAD"], in: root).status != 0 {
            notes.append("le dernier commit de l'expéditeur (\(commit.prefix(8))) n'est pas dans la branche en place : il ne l'avait peut-être pas poussé")
        }
        return notes
    }

    /// `branch` : la branche notée dans le transcript de la session, prise si elle existe encore ici.
    public static func state(of dir: String, branch wanted: String? = nil) -> State? {
        guard let root = value(["rev-parse", "--show-toplevel"], in: dir) else { return nil }
        let current = value(["symbolic-ref", "--quiet", "--short", "HEAD"], in: dir)
        var branch = current
        if let w = wanted, !w.isEmpty, w != "HEAD", w != current, run(["rev-parse", "--verify", "--quiet", "refs/heads/\(w)"], in: dir).status == 0 {
            branch = w
        }
        let ref = branch.map { "refs/heads/\($0)" } ?? "HEAD"
        guard let commit = value(["rev-parse", ref], in: dir) else { return nil }
        let up = branch.flatMap { value(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "\($0)@{u}"], in: dir) }
        var remoteName: String?, upstream: String?
        if let up, let slash = up.firstIndex(of: "/") {
            remoteName = String(up[..<slash]); upstream = String(up[up.index(after: slash)...])
        }
        if remoteName == nil {
            let remotes = (value(["remote"], in: dir) ?? "").split(separator: "\n").map(String.init)
            remoteName = remotes.contains("origin") ? "origin" : remotes.first
        }
        let remote = remoteName.flatMap { value(["remote", "get-url", $0], in: dir) }.map(stripCredentials)
        let ahead = up.map { Int(value(["rev-list", "--count", "\($0)..\(ref)"], in: dir) ?? "0") ?? 0 } ?? 0
        var contained: String?
        if up == nil || ahead > 0, let rn = remoteName {
            let listed: String = value(["branch", "-r", "--contains", commit, "--format=%(refname:short)"], in: dir) ?? ""
            let prefix = rn + "/"
            var refs: [String] = []
            for line in listed.split(separator: "\n") where line.hasPrefix(prefix) && !line.hasSuffix("/HEAD") {
                refs.append(String(line.dropFirst(prefix.count)))
            }
            let preferred: [String] = (branch.map { [$0] } ?? []) + ["main", "master"]
            contained = preferred.first(where: { refs.contains($0) }) ?? refs.sorted().first
        }
        let status = branch == current
            ? (value(["status", "--porcelain", "--untracked-files=normal"], in: dir) ?? "").split(separator: "\n").map(String.init) : []
        return State(root: root, remoteName: remoteName, remote: remote, branch: branch, upstream: upstream, ahead: ahead, containedIn: contained,
                     commit: commit, dirty: Array(status.prefix(20)), dirtyCount: status.count)
    }
}
