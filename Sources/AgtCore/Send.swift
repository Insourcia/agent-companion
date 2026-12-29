import Foundation

// Space sends (ticket « App : envoyer et reprendre une session »): a session or a file, encrypted for
// the recipient's Macs and the sender's with a single-use key (`DirectSealed.sealChunks`), stored
// in the team's `envois` Object Store (7 days at most), and announced by a direct message carrying
// `envoi:<id>`. The server only sees an opaque name and ciphertext.

/// Content of a send, as it is encrypted.
public struct SendContent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case session, file = "fichier" }
    public var v = 1
    public var kind: Kind
    /// Recipient: short name, or `all`. A send to one person is deleted from the space as soon as they have received it.
    public var to: String
    /// Session title, or file name.
    public var name: String
    public var note: String?
    public var at: Int64
    public var session: SendSession?
    public var file: Data?

    public init(kind: Kind, to: String, name: String, note: String? = nil, at: Int64 = nowMs(), session: SendSession? = nil, file: Data? = nil) {
        self.kind = kind; self.to = to; self.name = name; self.note = note; self.at = at; self.session = session; self.file = file
    }

    /// Encoded then compressed (transcripts compress very well), before encryption.
    public func packed() throws -> Data {
        let json = try JSONEncoder().encode(self)
        return try (json as NSData).compressed(using: .lzfse) as Data
    }

    public static func unpacked(_ data: Data) throws -> SendContent {
        guard let json = try? (data as NSData).decompressed(using: .lzfse) as Data else { throw AgtError.invalid(L("unreadable send")) }
        guard let c = try? JSONDecoder().decode(SendContent.self, from: json), c.v == 1 else {
            throw AgtError.invalid(L("send in an unknown format (newer version of the app?)"))
        }
        return c
    }
}

/// Sent session: its transcript (subagents included, secrets masked) and its git markers. No file from the
/// repository: code goes through git.
public struct SendSession: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    /// Session folder on the sender's side, remapped on receipt to the colleague's clone.
    public var cwd: String
    public var git: SendGit?
    /// Paths relative to Claude Code's project folder: `<id>.jsonl`, `<id>/subagents/…`.
    public var files: [SendFile]
    /// Secrets masked before sending.
    public var masked: Int

    public init(id: String, title: String?, cwd: String, git: SendGit?, files: [SendFile], masked: Int) {
        self.id = id; self.title = title; self.cwd = cwd; self.git = git; self.files = files; self.masked = masked
    }

    public var size: Int { files.reduce(0) { $0 + $1.data.count } }
}

public struct SendFile: Codable, Equatable, Sendable {
    public var path: String
    public var data: Data
    public init(path: String, data: Data) { self.path = path; self.data = data }
}

/// Git markers of the session on the sender's side.
public struct SendGit: Codable, Equatable, Sendable {
    /// Repository URL (without credentials).
    public var remote: String
    /// Tracked remote branch (`feature/x`), if the branch is pushed.
    public var branch: String?
    public var commit: String
    /// Repository root on the sender's side, and the session folder relative to it (`""`: the root).
    public var root: String
    public var relDir: String
    /// Root relative to the sender's home folder (`Perso/agent-companion`), to suggest where to clone.
    public var rootFromHome: String?
    public var pushed: Bool

    public init(remote: String, branch: String?, commit: String, root: String, relDir: String, rootFromHome: String?, pushed: Bool) {
        self.remote = remote; self.branch = branch; self.commit = commit; self.root = root; self.relDir = relDir
        self.rootFromHome = rootFromHome; self.pushed = pushed
    }
}

/// `envoi:<id>` pointer in the text of the message announcing a send.
public enum SendPointer {
    public static func format(_ id: String) -> String { "envoi:\(id)" }

    public static func parse(_ text: String) -> String? {
        guard let r = text.range(of: #"envoi:[0-9a-f]{32}\b"#, options: .regularExpression) else { return nil }
        return String(text[r].dropFirst("envoi:".count))
    }

    public static func newID() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// Sends received on this Mac, kept 30 days: identifier → date (`at`, ms) and result (`command` to resume a session,
/// or `path` of a received file). Earlier versions wrote `envois-recus.json` with French keys
/// (`le`, `commande`, `chemin`): it is converted once, on first read.
public enum ReceivedSendsFile {
    public static let name = "received-sends.json"
    static let legacyName = "envois-recus.json"
    static let legacyKeys = ["le": "at", "commande": "command", "chemin": "path"]
    static let lifeMs: Int64 = 30 * 86_400_000

    public static func load(in dir: URL) -> [String: [String: JSONValue]] {
        let url = dir.appendingPathComponent(name)
        if let d = try? Data(contentsOf: url) { return (try? JSONDecoder().decode([String: [String: JSONValue]].self, from: d)) ?? [:] }
        let legacy = dir.appendingPathComponent(legacyName)
        guard let d = try? Data(contentsOf: legacy),
              let old = try? JSONDecoder().decode([String: [String: JSONValue]].self, from: d) else { return [:] }
        let all = old.mapValues { e in
            Dictionary(e.map { (legacyKeys[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        }
        if (try? write(all, to: url)) != nil { try? FileManager.default.removeItem(at: legacy) }
        return all
    }

    /// Records a received send, dated now, and drops the ones older than 30 days.
    public static func record(_ id: String, _ info: [String: JSONValue], in dir: URL, now: Int64 = nowMs()) {
        var all = load(in: dir)
        var e = info
        e["at"] = .int(now)
        all[id] = e
        all = all.filter { now - ($0.value["at"]?.intValue ?? 0) < lifeMs }
        try? write(all, to: dir.appendingPathComponent(name))
    }

    static func write(_ all: [String: [String: JSONValue]], to url: URL) throws {
        try JSONEncoder().encode(all).write(to: url, options: .atomic)
    }
}

/// Object stored in `envois`: `AGCOENV1`, header length (4 bytes), JSON header (signed manifest and chunk
/// size), then the encrypted chunks end to end. The manifest digest covers their concatenation, and
/// each chunk carries its number and the end mark: a tampered split does not open.
public enum SendPacket {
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
        let bad = SpaceCryptoError.format(L("unreadable send"))
        let d = Data(data)
        guard d.count >= magic.count + 4, d.prefix(magic.count) == magic else { throw bad }
        let n = d.subdata(in: magic.count..<(magic.count + 4)).reduce(0) { $0 << 8 | Int($1) }
        let start = magic.count + 4
        guard n > 0, n <= 1 << 20, d.count >= start + n, let h = try? JSONDecoder().decode(Header.self, from: d.subdata(in: start..<(start + n))),
              let count = h.m.chunks, count >= 1, h.t > 0 else { throw bad }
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

/// Secrets in a transcript before sending: recognized ones are masked; long random strings
/// that could be secrets are flagged (and masked on request) for review.
public enum SecretScan {
    public struct Finding: Codable, Equatable, Hashable, Sendable {
        /// Kind of secret (`jeton GitLab`, `mot de passe`, `chaîne aléatoire`).
        public var kind: String
        /// Context of the occurrence, secret masked or truncated.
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

    /// Masked automatically. No rule spills out of a JSON string: no quote or backslash in what
    /// gets replaced (except the private key block, replaced end to end with its `\n`).
    static let rules: [Rule] = [
        Rule(kind: "private key", re: rx(#"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----"#), group: 0),
        Rule(kind: "Anthropic token", re: rx(#"\bsk-ant-[A-Za-z0-9_-]{16,}"#), group: 0),
        Rule(kind: "OpenAI or other sk- token", re: rx(#"\bsk-[A-Za-z0-9_-]{16,}"#), group: 0),
        Rule(kind: "GitHub token", re: rx(#"\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"#), group: 0),
        Rule(kind: "GitLab token", re: rx(#"\bglpat-[A-Za-z0-9_-]{16,}"#), group: 0),
        Rule(kind: "Slack token", re: rx(#"\bxox[abposr]-[A-Za-z0-9-]{10,}"#), group: 0),
        Rule(kind: "Notion token", re: rx(#"\b(ntn_|secret_)[A-Za-z0-9]{20,}"#), group: 0),
        Rule(kind: "AWS key", re: rx(#"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#), group: 0),
        Rule(kind: "Google key", re: rx(#"\bAIza[0-9A-Za-z_-]{35}"#), group: 0),
        Rule(kind: "Hugging Face token", re: rx(#"\bhf_[A-Za-z0-9]{30,}"#), group: 0),
        Rule(kind: "npm token", re: rx(#"\bnpm_[A-Za-z0-9]{36}"#), group: 0),
        Rule(kind: "JWT", re: rx(#"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#), group: 0),
        Rule(kind: "password in a URL", re: rx(#"\b[a-z][a-z0-9+.-]*://[^:/\s"'@\\]+:([^@\s"'/\\]{3,})@"#), group: 1),
        Rule(kind: "authorization header", re: rx(#"(?i)\b(?:bearer|basic)\s+([A-Za-z0-9._~+/=-]{16,})"#), group: 1),
        Rule(kind: "password or key", re: rx(
            #"(?i)\b(?:password|passwd|pwd|mot_de_passe|secret|client_secret|api[_-]?key|apikey|access[_-]?key|secret[_-]?key|auth[_-]?token|access[_-]?token|refresh[_-]?token|private[_-]?key|token)(?:\\?["'])?\s*[:=]\s*(?:\\?["'])?([^\s"'\\,;{}()\[\]<>]{8,})"#),
             group: 1),
    ]

    /// Long string mixing uppercase, lowercase and digits: perhaps a secret of an unknown format.
    static let doubtfulRe = rx(#"(?<![A-Za-z0-9+/_.-])[A-Za-z0-9+/_-]{32,100}(?![A-Za-z0-9+/_.-])"#)
    static let ordinaryPrefixes = ["toolu_", "srvtoolu_", "msg_", "req_", "chatcmpl-", "call_", "file_", "run_", "sha256-", "sha512-"]

    static func looksRandom(_ s: String) -> Bool {
        if ordinaryPrefixes.contains(where: { s.hasPrefix($0) }) || s.contains("/") && !s.contains("+") { return false }
        var lower = 0, upper = 0, digit = 0
        for c in s.unicodeScalars {
            if CharacterSet.lowercaseLetters.contains(c) { lower += 1 } else if CharacterSet.uppercaseLetters.contains(c) { upper += 1 }
            else if CharacterSet.decimalDigits.contains(c) { digit += 1 }
        }
        // A mix of all three, without being a compound word (camelCase, snake_case): few separators, many digits.
        return lower >= 4 && upper >= 4 && digit >= 4 && s.filter({ $0 == "_" || $0 == "-" }).count <= 2
    }

    /// Context of an occurrence: 30 characters on each side, on one line.
    static func excerpt(_ text: NSString, _ range: NSRange, shown: String) -> String {
        let before = text.substring(with: NSRange(location: max(0, range.location - 30), length: min(30, range.location)))
        let afterStart = range.location + range.length
        let after = text.substring(with: NSRange(location: afterStart, length: min(30, text.length - afterStart)))
        return ("…" + before + shown + after + "…").replacingOccurrences(of: "\n", with: " ")
    }

    /// Masks what is recognized; flags (or masks with `maskDoubtful`) doubtful strings.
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
            // Context read after masking: a nearby secret of the same kind does not appear in plaintext.
            let done = out as String, dn = done as NSString, maskLength = (mask as NSString).length
            var shift = 0
            for m in matches {
                let g = m.range(at: r.group)
                guard g.location != NSNotFound, ns.substring(with: g) != mask else { continue }
                masked.append(Finding(kind: L(r.kind), excerpt: excerpt(dn, NSRange(location: g.location + shift, length: maskLength), shown: mask)))
                shift += maskLength - g.length
            }
            s = done
        }
        var doubtful: [Finding] = []
        let ns = s as NSString
        let candidates = doubtfulRe.matches(in: s, range: NSRange(location: 0, length: ns.length)).filter { looksRandom(ns.substring(with: $0.range)) }
        for m in candidates {
            let v = ns.substring(with: m.range)
            doubtful.append(Finding(kind: L("random string"), excerpt: excerpt(ns, m.range, shown: maskDoubtful ? mask : "\(v.prefix(4))…" + L(format: "(%lld chars)", v.count))))
        }
        if maskDoubtful, !candidates.isEmpty {
            let out = NSMutableString(string: s)
            for m in candidates.reversed() { out.replaceCharacters(in: m.range, with: mask) }
            s = out as String
        }
        return Result(text: s, masked: masked, doubtful: doubtful)
    }

    /// JSONL transcript: each line screened, and kept as valid JSON (a line the masking would have
    /// broken is masked value by value).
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

/// Remapping a received transcript: the sender's folder becomes the colleague's, wherever it appears
/// as a path (not in `/x/projet2` when the folder is `/x/projet`).
public enum SendRemap {
    public static func apply(_ data: Data, from: String, to: String) -> Data {
        guard from != to, !from.isEmpty else { return data }
        var text = String(decoding: data, as: UTF8.self)
        // As is (Claude Code's JSON.stringify), and with escaped "/" (other JSON serializers).
        let escaped = { (s: String) in s.replacingOccurrences(of: "/", with: "\\/") }
        for (a, b) in [(from, to), (escaped(from), escaped(to))] {
            let re = try! NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: a) + #"(?![^/"\\\s'`:;,)\]}>])"#)
            text = re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length),
                                               withTemplate: NSRegularExpression.escapedTemplate(for: b))
        }
        return Data(text.utf8)
    }
}

/// Git repository of a folder, read through the `git` command.
public enum Git {
    public static var path: String {
        ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"
    }

    /// `git -C <dossier> …`, without a credentials prompt (a command that would need one fails instead of waiting).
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

    /// Reason for a git failure, readable in one line: the last "fatal:"/"error:" line of the output, otherwise
    /// the last non-empty line (the rest is often noise from a credential helper).
    static func reason(_ out: String) -> String {
        let lines = out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let line = lines.last { $0.hasPrefix("fatal:") || $0.hasPrefix("error:") } ?? lines.last ?? L("failed with no message")
        let auth = ["could not read Username", "Authentication failed", "Permission denied (publickey)", "terminal prompts disabled"]
        if auth.contains(where: { out.contains($0) }) { return L(format: "repository access denied with no saved credentials (%@)", String(line.prefix(160))) }
        return String(line.prefix(200))
    }

    /// URL without credentials (`https://jeton@hôte/…` → `https://hôte/…`).
    public static func stripCredentials(_ url: String) -> String {
        guard let r = url.range(of: "://"), let at = url[r.upperBound...].firstIndex(of: "@") else { return url }
        let host = url[r.upperBound...]
        if let slash = host.firstIndex(of: "/"), slash < at { return url }
        return String(url[..<r.upperBound]) + url[url.index(after: at)...]
    }

    /// Comparable form of a repository URL: `hôte/chemin` in lowercase, without `.git` or credentials.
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

    /// State of a folder's repository, for sending.
    public struct State: Codable, Equatable, Sendable {
        public var root: String
        public var remoteName: String?
        public var remote: String?
        /// Session branch (the one noted in its transcript if it still exists, otherwise the current one).
        public var branch: String?
        /// Tracked remote branch (`feature/x`), and local commits not on it.
        public var upstream: String?
        public var ahead: Int
        /// Remote branch that already contains the latest commit, when the tracked branch does not contain it
        /// (branch merged then deleted from the remote, branch never pushed but commit already in `main`).
        public var containedIn: String?
        public var commit: String
        /// Modified or new files (the first 20), and their count; empty if the session is on a different
        /// branch than the current one.
        public var dirty: [String]
        public var dirtyCount: Int

        public var pushed: Bool { (upstream != nil && ahead == 0) || containedIn != nil }
        /// Remote branch the colleague fetches.
        public var remoteBranch: String? { upstream != nil && ahead == 0 ? upstream : containedIn ?? upstream }
    }

    /// Root of `dir`'s repository, and the name of the remote pointing to `url` (same normalized form), if any.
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

    /// Repository address the app agrees to clone when it comes from a send: `https://`, `ssh://` or the
    /// `git@hôte:chemin` form. Everything else is refused: `ext::` and `file://` (a command or a path on this Mac),
    /// `http://` and `git://` (plaintext), and anything starting with a dash.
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

    /// Branch name received from a send, before passing it to git: nothing that reads as an option or a revision.
    public static func safeBranch(_ b: String) -> Bool {
        !b.isEmpty && b.utf8.count <= 250 && !b.hasPrefix("-") && !b.hasPrefix("/") && !b.hasSuffix("/") && !b.hasSuffix(".") && !b.hasSuffix(".lock")
            && !b.contains("..") && !b.contains("@{") && !b.contains("//")
            && b.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F && !"~^:?*[\\".unicodeScalars.contains($0) }
    }

    /// Clones `url` into `dir` (missing, inside an existing folder).
    public static func clone(_ url: String, to dir: String) throws {
        let parent = (dir as NSString).deletingLastPathComponent
        guard cloneable(url) else {
            throw AgtError.refused(L("repository address refused (https:// or ssh expected): clone it yourself, then resume in that folder"))
        }
        guard FileManager.default.fileExists(atPath: parent) else { throw AgtError.notFound(L(format: "folder %@ not found", parent)) }
        guard !FileManager.default.fileExists(atPath: dir) else { throw AgtError.refused(L(format: "%@ already exists", dir)) }
        let r = run(["clone", "--", url, dir], in: parent, timeout: 600)
        guard r.status == 0 else { throw AgtError.refused(L(format: "could not clone %@: %@", url, reason(r.out))) }
    }

    /// Fetches branch `branch` from remote `remote` and checks it out when it is safe: clean tree, and
    /// local branch missing or behind (fast-forward). Otherwise, leaves it fetched and says why.
    public static func checkout(branch: String, remote: String, commit: String?, in root: String) -> [String] {
        guard safeBranch(branch) else { return [L("branch name refused: fetch it yourself")] }
        // The announced commit is only used for a comparison: a name that is not a hash is ignored.
        let commit = commit.flatMap { $0.range(of: "^[0-9a-fA-F]{7,64}$", options: .regularExpression) != nil ? $0 : nil }
        var notes: [String] = []
        let f = run(["fetch", remote, "refs/heads/\(branch):refs/remotes/\(remote)/\(branch)"], in: root, timeout: 300)
        guard f.status == 0 else { return [L(format: "branch %@ not fetched: %@; fetch it yourself (git fetch %@ %@)", branch, reason(f.out), remote, branch)] }
        let tracking = "\(remote)/\(branch)"
        let dirty = !(value(["status", "--porcelain", "--untracked-files=no"], in: root) ?? "").isEmpty
        let current = value(["symbolic-ref", "--quiet", "--short", "HEAD"], in: root)
        let localExists = run(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: root).status == 0
        if dirty, current != branch {
            notes.append(L(format: "branch %@ fetched; modified files in the clone: switch branches yourself", tracking))
        } else if !localExists {
            let r = run(["checkout", "-b", branch, "--track", tracking], in: root)
            notes.append(r.status == 0 ? L(format: "branch %@ created from %@", branch, tracking) : L(format: "could not switch to %@: %@", branch, reason(r.out)))
        } else if run(["merge-base", "--is-ancestor", "refs/heads/\(branch)", tracking], in: root).status == 0 {
            if current != branch {
                let r = run(["checkout", branch], in: root)
                if r.status != 0 { return notes + [L(format: "could not switch to %@: %@", branch, reason(r.out))] }
            }
            let r = run(["merge", "--ff-only", tracking], in: root)
            notes.append(r.status == 0 ? L(format: "branch %@ up to date with %@", branch, tracking) : L(format: "could not fast-forward %@: %@", branch, reason(r.out)))
        } else {
            notes.append(L(format: "the local branch %@ has commits missing from %@: left as is", branch, tracking))
        }
        if let commit, value(["symbolic-ref", "--quiet", "--short", "HEAD"], in: root) == branch,
           run(["merge-base", "--is-ancestor", commit, "HEAD"], in: root).status != 0 {
            notes.append(L(format: "the sender's last commit (%@) is not in the current branch: they may not have pushed it", String(commit.prefix(8))))
        }
        return notes
    }

    /// `branch`: the branch noted in the session's transcript, taken if it still exists here.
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
