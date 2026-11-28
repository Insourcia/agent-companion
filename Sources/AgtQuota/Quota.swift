import AgtCore
import CryptoKit
import Foundation
import GRDB

// Lecture des quotas Claude Code par profil (spec §9). Repris d'Agent Burn (MIT, © 2025 ryoppippi,
// © 2026 Melvynx) : nom de l'élément du trousseau par profil, endpoint d'usage et son en-tête
// `anthropic-beta`, lecture des fenêtres (`five_hour`, `seven_day`, tableau `limits`). Lu puis réécrit.
// Différence assumée : le jeton n'est jamais renouvelé (il est lu en lecture seule) ; expiré, on passe au repli.

/// Une fenêtre de quota : `five_hour`, `seven_day`, `seven_day:<modèle>`.
public struct QuotaWindow: Sendable, Equatable {
    public var window: String
    public var utilization: Double
    public var resetsAt: Int64?
    public init(window: String, utilization: Double, resetsAt: Int64?) {
        self.window = window; self.utilization = utilization; self.resetsAt = resetsAt
    }
}

public enum QuotaParse {
    static func percent(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, n.doubleValue.isFinite else { return nil }
        return min(max(n.doubleValue, 0), 100)
    }

    /// RFC 3339 avec ou sans fraction de seconde (l'endpoint en rend six chiffres).
    static func isoMs(_ s: Any?) -> Int64? {
        guard var str = s as? String, !str.isEmpty else { return nil }
        if let dot = str.firstIndex(of: "."), let end = str[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            let frac = str[str.index(after: dot)..<end]
            str.replaceSubrange(dot..<end, with: "." + frac.prefix(3).padding(toLength: 3, withPad: "0", startingAt: 0))
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: str) { return Int64(d.timeIntervalSince1970 * 1000) }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: str).map { Int64($0.timeIntervalSince1970 * 1000) }
    }

    /// Corps de `/api/oauth/usage`.
    public static func endpoint(_ data: Data) -> [QuotaWindow]? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var out: [String: QuotaWindow] = [:]
        for key in ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"] {
            guard let w = o[key] as? [String: Any], let u = percent(w["utilization"]) else { continue }
            let name = key.hasPrefix("seven_day_") ? "seven_day:\(key.dropFirst(10).capitalized)" : key
            out[name] = QuotaWindow(window: name, utilization: u, resetsAt: isoMs(w["resets_at"]))
        }
        for l in (o["limits"] as? [[String: Any]]) ?? [] {
            guard let u = percent(l["percent"]) ?? percent(l["utilization"]) else { continue }
            let reset = isoMs(l["resets_at"])
            switch l["kind"] as? String {
            case "session" where out["five_hour"] == nil: out["five_hour"] = QuotaWindow(window: "five_hour", utilization: u, resetsAt: reset)
            case "weekly_all" where out["seven_day"] == nil: out["seven_day"] = QuotaWindow(window: "seven_day", utilization: u, resetsAt: reset)
            case "weekly_scoped":
                let scope = l["scope"] as? [String: Any]
                let model = (scope?["model"] as? [String: Any]).flatMap { ($0["display_name"] as? String) ?? ($0["id"] as? String) }
                if let model, !model.isEmpty, out["seven_day:\(model)"] == nil {
                    out["seven_day:\(model)"] = QuotaWindow(window: "seven_day:\(model)", utilization: u, resetsAt: reset)
                }
            default: break
            }
        }
        return out.isEmpty && o["five_hour"] == nil && o["seven_day"] == nil ? nil : out.values.sorted { $0.window < $1.window }
    }

    /// `rate_limits` de l'entrée de la statusline : `used_percentage`, `resets_at` en secondes epoch.
    public static func statusline(_ data: Data) -> [QuotaWindow]? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rl = o["rate_limits"] as? [String: Any] else { return nil }
        var out: [QuotaWindow] = []
        for (key, v) in rl {
            guard let w = v as? [String: Any], let u = percent(w["used_percentage"]) ?? percent(w["utilization"]) else { continue }
            let name = key.hasPrefix("seven_day_") ? "seven_day:\(key.dropFirst(10).capitalized)" : key
            var reset: Int64?
            if let n = w["resets_at"] as? NSNumber { reset = Int64(n.doubleValue * 1000) } else { reset = isoMs(w["resets_at"]) }
            out.append(QuotaWindow(window: name, utilization: u, resetsAt: reset))
        }
        return out.isEmpty ? nil : out.sorted { $0.window < $1.window }
    }
}

/// Jeton OAuth de Claude Code pour un profil, lu dans le trousseau sans y écrire ni le copier.
public enum ClaudeKeychain {
    public static let service = "Claude Code-credentials"

    /// Huit premiers caractères hexadécimaux du SHA-256 du chemin du dossier (nommage de Claude Code).
    public static func suffix(_ dir: String) -> String {
        SHA256.hash(data: Data(dir.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8).description
    }

    /// Services à essayer, dans l'ordre : `~/.claude` nommé peut avoir l'élément suffixé ou l'élément nu.
    public static func services(configDir: String) -> [String] {
        let dir = (configDir as NSString).standardizingPath
        let suffixed = "\(service)-\(suffix(dir))"
        return dir == (NSHomeDirectory() + "/.claude") ? [suffixed, service] : [suffixed]
    }

    public struct Token {
        public var access: String; public var expiresAt: Int64?
        public init(access: String, expiresAt: Int64?) { self.access = access; self.expiresAt = expiresAt }
    }

    /// Résultat d'une lecture du trousseau. « Absent » et « échec » ne se confondent plus : sur un Mac surchargé,
    /// `security` dépasse son délai et l'app annonçait à tort un jeton « introuvable ».
    public enum Lookup {
        case found(Token)
        /// Aucun élément ne porte ce service (code 44 de `security`), ou aucun n'a de jeton `claudeAiOauth`.
        case absent
        /// Délai dépassé, trousseau verrouillé ou accès refusé : la cause, pour le message et le journal.
        case failed(String)

        public var token: Token? { if case .found(let t) = self { t } else { nil } }
    }

    /// Code de sortie de `security` quand l'élément n'existe pas (errSecItemNotFound).
    static let notFound: Int32 = 44
    /// Code rendu par `securityRun` quand le délai est dépassé.
    static let timedOut: Int32 = -2

    public static func token(configDir: String) -> Token? { lookup(configDir: configDir).token }

    /// Lit l'élément. Plusieurs éléments peuvent porter le même service (un seul a `claudeAiOauth`) :
    /// le compte égal au nom d'utilisateur d'abord, puis le premier venu. Un délai dépassé est retenté une fois.
    public static func lookup(configDir: String, run: (([String]) -> (Int32, String))? = nil) -> Lookup {
        let exec = run ?? { args in securityRun(args) }
        var failure: String?
        for s in services(configDir: configDir) {
            for args in [["find-generic-password", "-s", s, "-a", NSUserName(), "-w"], ["find-generic-password", "-s", s, "-w"]] {
                var (st, out) = exec(args)
                if st == timedOut { (st, out) = exec(args) }
                if st == 0 {
                    if let t = parse(out) { return .found(t) }
                    continue
                }
                if st == notFound { continue }
                failure = st == timedOut
                    ? "le trousseau n'a pas répondu en 6 s, deux fois (Mac très chargé ?)"
                    : "lecture du trousseau refusée ou verrouillée (code \(st) de security)"
            }
        }
        return failure.map(Lookup.failed) ?? .absent
    }

    static func parse(_ out: String) -> Token? {
        guard let d = out.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let oauth = o["claudeAiOauth"] as? [String: Any], let access = oauth["accessToken"] as? String, !access.isEmpty else { return nil }
        return Token(access: access, expiresAt: (oauth["expiresAt"] as? NSNumber)?.int64Value)
    }

    /// `security` avec délai : une fenêtre d'autorisation inattendue ne bloque pas le démon. Rend `timedOut`
    /// quand le délai a coupé le processus.
    static func securityRun(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, "") }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: killer)
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); killer.cancel()
        // Seul le délai envoie un signal à `security` : une sortie par signal est donc un délai dépassé.
        if p.terminationReason == .uncaughtSignal { return (timedOut, "") }
        return (p.terminationStatus, String(decoding: d, as: UTF8.self))
    }
}

/// Relevé par l'endpoint d'usage, par curl (URLSession n'atteint aucun hôte sur le Mac de développement,
/// écart 24). Le jeton passe par l'entrée standard (`-K -`), jamais par la ligne de commande.
public enum UsageEndpoint {
    public static var url = allowed(ProcessInfo.processInfo.environment["AGT_QUOTA_URL"]) ?? "https://api.anthropic.com/api/oauth/usage"

    /// Adresse de remplacement admise : le jeton OAuth de Claude Code y est envoyé, donc https, ou http vers cette
    /// machine seulement (essais). Toute autre valeur est ignorée.
    static func allowed(_ s: String?) -> String? {
        guard let s, let c = URLComponents(string: s), let host = c.host?.lowercased() else { return nil }
        if c.scheme == "https" { return s }
        return c.scheme == "http" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) ? s : nil
    }

    public enum Failure: Error, CustomStringConvertible {
        /// `retryAfter` : secondes d'attente demandées par l'en-tête `Retry-After`, s'il y en a un.
        case network(String), http(Int, String, retryAfter: Int?), unreadable
        public var description: String {
            switch self {
            case .network(let m): "réseau : \(m)"
            case .http(let c, let m, _): "HTTP \(c)\(m.isEmpty ? "" : " : \(m)")"
            case .unreadable: "réponse illisible"
            }
        }
    }

    /// Attente après un refus 429 : celle que demande Anthropic, en entier. Elle était de 15 min fixes ici, et de
    /// 15 min au plus dans Agent Burn, alors qu'Anthropic demande 19 min et plus : chaque essai trop tôt y était
    /// refusé à son tour, et le relevé restait bloqué des heures, celui de Claude Code avec (Agent Burn, c329f9c).
    /// Le plafond de 2 h ne sert qu'à écarter un en-tête absurde ; sans en-tête, 15 min.
    public static func backoffMs(retryAfter: Int?) -> Int64 {
        guard let s = retryAfter else { return 15 * 60_000 }
        return Int64(min(max(s, 60), 2 * 3_600)) * 1000
    }

    /// Valeur de `Retry-After` en secondes : un nombre de secondes, ou une date HTTP. nil si vide ou illisible.
    public static func retryAfterSeconds(_ value: String, now: Date = Date()) -> Int? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return nil }
        if let s = Int(v) { return max(0, s) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: v).map { max(0, Int($0.timeIntervalSince(now).rounded(.up))) }
    }

    public static func fetch(token: String, timeout: Int = 20) -> Result<[QuotaWindow], Failure> {
        func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let config = [
            "header = \(quote("Authorization: Bearer \(token)"))",
            "header = \(quote("anthropic-beta: oauth-2025-04-20"))",
            "header = \(quote("Accept: application/json"))",
            "url = \(quote(url))",
        ].joined(separator: "\n") + "\n"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        // Après le corps : l'en-tête Retry-After (vide sans lui), puis le code HTTP, chacun sur sa ligne.
        p.arguments = ["-sS", "--max-time", "\(timeout)", "-K", "-", "-o", "-", "-w", "\n%header{retry-after}\n%{http_code}"]
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = inp
        do { try p.run() } catch { return .failure(.network("curl introuvable")) }
        inp.fileHandleForWriting.write(Data(config.utf8))
        try? inp.fileHandleForWriting.close()
        nonisolated(unsafe) var errData = Data()
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        var data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); g.wait()
        guard p.terminationStatus == 0 else {
            let e = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.network(p.terminationStatus == 28 ? "délai dépassé" : (e.isEmpty ? "curl \(p.terminationStatus)" : String(e.prefix(160)))))
        }
        guard let nl = data.lastIndex(of: 0x0A), let code = Int(String(decoding: data[(nl + 1)...], as: UTF8.self)) else { return .failure(.unreadable) }
        data = data[..<nl]
        guard let nl2 = data.lastIndex(of: 0x0A) else { return .failure(.unreadable) }
        let retryAfter = retryAfterSeconds(String(decoding: data[(nl2 + 1)...], as: UTF8.self))
        data = data[..<nl2]
        guard code == 200 else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).flatMap { ($0["error"] as? [String: Any])?["message"] as? String } ?? ""
            return .failure(.http(code, String(msg.prefix(160)), retryAfter: retryAfter))
        }
        guard let w = QuotaParse.endpoint(data) else { return .failure(.unreadable) }
        return .success(w)
    }
}

/// Relevés toutes les 5 min par profil, repli sur la statusline, conseil de bascule.
public final class QuotaService: @unchecked Sendable {
    public struct Profile: Sendable {
        public var id: Int64; public var configDir: String; public var label: String
        /// Compte Claude du dossier : deux profils du même compte ont les mêmes quotas.
        public var accountUUID: String?
        public init(id: Int64, configDir: String, label: String, accountUUID: String? = nil) {
            self.id = id; self.configDir = configDir; self.label = label; self.accountUUID = accountUUID
        }
    }
    public struct ProfileState: Sendable {
        public var error: String?
        public var backoffUntil: Int64 = 0
        /// L'attente vient d'un en-tête `Retry-After` : un relevé forcé la respecte aussi.
        public var backoffRequested = false
        public var lastEndpointAt: Int64 = 0
        public var lastStatuslineAt: Int64 = 0
        /// Profil du même compte dont le dernier relevé a été repris.
        public var sharedFrom: String?
    }

    struct SharedReading {
        var label: String
        var windows: [QuotaWindow]
        var readAt: Int64
        var copiedTo: Set<Int64>
        func isNew(for profile: Int64) -> Bool { !copiedTo.contains(profile) }
    }

    /// Dernier relevé de l'endpoint d'un autre profil du même compte, postérieur à `since`.
    func sharedReading(account: String, excluding profile: Int64, since: Int64) -> SharedReading? {
        try? db.read { db -> SharedReading? in
            guard let r = try Row.fetchOne(db, sql: """
                SELECT q.profile_id, q.read_at, coalesce(p.label, p.config_dir) AS label FROM quota_readings q JOIN profiles p ON p.id = q.profile_id
                WHERE q.account_uuid = ? AND q.profile_id != ? AND q.source = 'endpoint' AND q.read_at >= ? ORDER BY q.read_at DESC LIMIT 1
                """, arguments: [account, profile, since]) else { return nil }
            let from: Int64 = r["profile_id"], at: Int64 = r["read_at"]
            let windows = try Row.fetchAll(db, sql: """
                SELECT "window", utilization, resets_at FROM quota_readings WHERE profile_id=? AND source='endpoint' AND read_at=? ORDER BY "window"
                """, arguments: [from, at]).map { QuotaWindow(window: $0["window"], utilization: $0["utilization"], resetsAt: $0["resets_at"]) }
            let copied = try Int64.fetchAll(db, sql: "SELECT DISTINCT profile_id FROM quota_readings WHERE read_at=? AND source='endpoint'", arguments: [at])
            let label: String = r["label"]
            return SharedReading(label: (label as NSString).lastPathComponent.replacingOccurrences(of: ".", with: ""), windows: windows, readAt: at, copiedTo: Set(copied))
        } ?? nil
    }

    let db: DatabasePool
    public var profiles: () -> [Profile] = { [] }
    public var onChange: ([String]) -> Void = { _ in }
    public var interval: TimeInterval = 300
    /// Test seulement : remplace la lecture du jeton et l'appel réseau.
    public var tokenReader: (String) -> ClaudeKeychain.Lookup = { ClaudeKeychain.lookup(configDir: $0) }
    public var fetcher: (String) -> Result<[QuotaWindow], UsageEndpoint.Failure> = { UsageEndpoint.fetch(token: $0) }
    /// Alerte de quota (après la v1) : un seuil franchi, une fois par fenêtre et par seuil.
    public var onAlert: (QuotaAlert) -> Void = { _ in }
    /// Compte de nouveau disponible : une fenêtre épuisée vient de se réinitialiser (`QuotaRecovery`).
    public var onRecovery: (QuotaRecovery.Event) -> Void = { _ in }
    /// Every stored reading, with its profile (outbound events: thresholds crossed, resets).
    public var onReading: (Int64, [QuotaWindow]) -> Void = { _, _ in }
    /// Relevé direct (jeton du trousseau + endpoint d'usage) permis ? Lu à chaque passage : voir `QuotaDirect`.
    public var directEnabled: () -> Bool = { true }

    private let q = DispatchQueue(label: "agco.quota")
    private var states: [Int64: ProfileState] = [:]
    private var timer: DispatchSourceTimer?
    /// Prochain passage à l'heure d'une réinitialisation (`QuotaRecovery.nextReset`), et l'heure visée.
    private var recoveryTimer: DispatchWorkItem?
    private var recoveryAt: Int64?

    public init(db: DatabasePool) { self.db = db }

    public func start() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 5, repeating: interval)
        t.setEventHandler { [weak self] in self?.refreshAll() }
        t.resume()
        timer = t
    }

    public func state(_ id: Int64) -> ProfileState { q.sync { states[id] ?? ProfileState() } }

    @discardableResult
    public func refresh(profile id: Int64? = nil, force: Bool = false) -> [Int64: String?] {
        q.sync { refreshLocked(profile: id, force: force) }
    }

    private func refreshAll() { _ = refreshLocked(profile: nil, force: false) }

    private func refreshLocked(profile id: Int64?, force: Bool) -> [Int64: String?] {
        var out: [Int64: String?] = [:]
        let now = nowMs()
        // Relevé direct coupé : ni trousseau ni réseau, les quotas viennent de la statusline seule.
        guard directEnabled() else {
            for p in profiles() where id == nil || p.id == id {
                var st = states[p.id] ?? ProfileState()
                st.error = nil; st.sharedFrom = nil; st.backoffUntil = 0
                states[p.id] = st
                out[p.id] = .some(nil)
            }
            try? db.write { db in try db.execute(sql: "DELETE FROM quota_readings WHERE read_at < ?", arguments: [now - 30 * 86_400_000]) }
            checkRecovery(now: now)
            return out
        }
        // Profils sans relevé neuf à ce tour (attente, jeton, échec) : candidats au relevé d'un profil du même compte.
        var unread = Set<Int64>()
        for p in profiles() where id == nil || p.id == id {
            var st = states[p.id] ?? ProfileState()
            // Attente demandée par Anthropic : même forcé, un appel plus tôt est refusé et la repousse. Sans en-tête,
            // l'attente n'est qu'une estimation, qu'un relevé forcé peut passer.
            if st.backoffUntil > now, !force || st.backoffRequested {
                out[p.id] = st.error
                unread.insert(p.id)
                continue
            }
            let r: Result<[QuotaWindow], UsageEndpoint.Failure>
            let lookup = tokenReader(p.configDir)
            if let tok = lookup.token {
                if let exp = tok.expiresAt, exp < now {
                    st.error = "jeton expiré : Claude Code le renouvellera à son prochain appel (l'app ne renouvelle pas)"
                    states[p.id] = st
                    out[p.id] = st.error
                    unread.insert(p.id)
                    continue
                }
                r = fetcher(tok.access)
            } else {
                let items = ClaudeKeychain.services(configDir: p.configDir).joined(separator: ", ")
                if case .failed(let why) = lookup {
                    st.error = "jeton illisible (\(items)) : \(why)"
                    AgtLog.shared.info("quotas \(p.configDir) : \(why)")
                } else {
                    st.error = "jeton introuvable dans le trousseau (\(items))"
                }
                states[p.id] = st
                out[p.id] = st.error
                unread.insert(p.id)
                continue
            }
            switch r {
            case .success(let windows):
                st.error = nil
                st.sharedFrom = nil
                st.lastEndpointAt = now
                st.backoffUntil = 0
                st.backoffRequested = false
                store(p.id, windows, source: "endpoint", at: now)
            case .failure(let f):
                st.error = f.description
                if case .http(429, _, let after) = f {
                    st.backoffUntil = now + UsageEndpoint.backoffMs(retryAfter: after)
                    st.backoffRequested = after != nil
                    st.error = f.description + " · nouvel essai vers " + Self.clock(st.backoffUntil)
                }
                AgtLog.shared.info("quota \(p.label) : \(st.error ?? f.description)")
                unread.insert(p.id)
            }
            states[p.id] = st
            out[p.id] = st.error
        }
        // Un profil sans relevé neuf (attente, jeton expiré ou absent, échec) reprend celui d'un profil du même
        // compte, s'il a moins de 15 min : c'est le même compte, donc les mêmes quotas (vécu : `~/.claude` et
        // `~/.claude-1`). L'attente reste : la remettre à zéro faisait rappeler l'endpoint au tour suivant.
        for p in profiles() where unread.contains(p.id) {
            guard let account = p.accountUUID, let shared = sharedReading(account: account, excluding: p.id, since: now - 15 * 60_000) else { continue }
            var st = states[p.id] ?? ProfileState()
            st.error = nil
            st.sharedFrom = shared.label
            states[p.id] = st
            out.updateValue(nil, forKey: p.id)
            if shared.isNew(for: p.id) { store(p.id, shared.windows, source: "endpoint", at: shared.readAt) }
        }
        try? db.write { db in try db.execute(sql: "DELETE FROM quota_readings WHERE read_at < ?", arguments: [now - 30 * 86_400_000]) }
        onChange(["quota_readings"])
        checkRecovery(now: now)
        return out
    }

    /// Heure locale d'un instant en millisecondes, « 23:58 ».
    static func clock(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Entrée de la statusline : au plus un relevé par minute et par profil.
    public func ingestStatusline(configDir: String, payload: Data) throws -> Bool {
        guard let windows = QuotaParse.statusline(payload) else { return false }
        let dir = (configDir as NSString).standardizingPath
        guard let p = profiles().first(where: { ($0.configDir as NSString).standardizingPath == dir }) else {
            throw AgtError.notFound("profil \(configDir) inconnu")
        }
        let now = nowMs()
        return q.sync {
            var st = states[p.id] ?? ProfileState()
            guard now - st.lastStatuslineAt >= 60_000 else { return false }
            st.lastStatuslineAt = now
            states[p.id] = st
            store(p.id, windows, source: "statusline", at: now)
            onChange(["quota_readings"])
            return true
        }
    }

    func store(_ profile: Int64, _ windows: [QuotaWindow], source: String, at: Int64) {
        try? db.write { db in
            for w in windows {
                try db.execute(sql: """
                    INSERT INTO quota_readings(profile_id, "window", utilization, resets_at, source, read_at, account_uuid)
                    VALUES(?,?,?,?,?,?,(SELECT account_uuid FROM profiles WHERE id=?))
                    """, arguments: [profile, w.window, w.utilization, w.resetsAt, source, at, profile])
            }
        }
        checkAlerts(profile, windows)
        onReading(profile, windows)
    }

    static func setting(_ db: Database, _ key: String) throws -> JSONValue? {
        try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key])
            .flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }

    /// Cycles épuisés dont la réinitialisation tombe dans `[from, to]` : un relevé fait avant elle l'a vue à
    /// 99,5 % ou plus. Regroupés par cycle arrondi (`QuotaCycle`), si bien que les variations de l'heure de
    /// réinitialisation d'un relevé à l'autre ne font qu'un cycle.
    public static func exhaustedCycles(_ db: Database, from: Int64, to: Int64) throws -> [QuotaRecovery.Cycle] {
        try Row.fetchAll(db, sql: """
            SELECT profile_id, "window", max(resets_at) AS resets_at FROM quota_readings
            WHERE resets_at BETWEEN ? AND ? AND read_at < resets_at AND utilization >= ?
            GROUP BY profile_id, "window", (resets_at + 1800000) / 3600000
            """, arguments: [from, to, QuotaRecovery.exhaustedAt])
            .map { QuotaRecovery.Cycle(profileID: $0["profile_id"], window: $0["window"], resetsAt: $0["resets_at"]) }
    }

    /// Notifications « compte de nouveau disponible » : réglage `quota.recovery.enabled` (vrai par défaut), repères
    /// envoyés gardés dans `quota.recovery.sent` pour qu'un redémarrage n'en répète aucune. Appelé à chaque relevé
    /// et à l'heure de la prochaine réinitialisation d'une fenêtre épuisée. Sur la file du service.
    func checkRecovery(now: Int64) {
        let profs = profiles()
        let accounts = Dictionary(profs.compactMap { p in p.accountUUID.map { (p.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let known = Set(profs.map(\.id))
        let r = try? db.write { db -> (events: [QuotaRecovery.Event], next: Int64?) in
            guard try Self.setting(db, "quota.recovery.enabled")?.boolValue ?? true else { return ([], nil) }
            let cycles = try Self.exhaustedCycles(db, from: now - QuotaRecovery.lateGraceMs, to: now + 8 * 86_400_000)
                .filter { known.contains($0.profileID) }
            var sent = try Self.setting(db, "quota.recovery.sent")?.stringArray ?? []
            let events = QuotaRecovery.due(cycles: cycles, current: try QuotaQueries.current(db, now: now), accounts: accounts,
                                           sent: Set(sent), now: now)
            if !events.isEmpty {
                sent = Array((sent + events.flatMap(\.keys)).suffix(200))
                let raw = String(decoding: try JSONEncoder().encode(sent), as: UTF8.self)
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES('quota.recovery.sent', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", arguments: [raw])
            }
            return (events, QuotaRecovery.nextReset(cycles: cycles, now: now))
        }
        for e in r?.events ?? [] { onRecovery(e) }
        scheduleRecovery(at: r?.next)
    }

    /// Un seul passage programmé, le plus proche ; quelques secondes après l'heure pour qu'elle soit passée.
    private func scheduleRecovery(at: Int64?) {
        guard at != recoveryAt else { return }
        recoveryTimer?.cancel()
        recoveryAt = at
        guard let at else { recoveryTimer = nil; return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recoveryAt = nil
            self.checkRecovery(now: nowMs())
        }
        recoveryTimer = item
        q.asyncAfter(deadline: .now() + .milliseconds(Int(max(0, at - nowMs()) + 5_000)), execute: item)
    }

    /// Seuils franchis : réglages `quota.alerts.enabled` (vrai par défaut) et `quota.alerts.thresholds` ([80, 95]).
    /// Les alertes déjà envoyées sont gardées dans `quota.alerts.sent`, si bien qu'un redémarrage n'en répète aucune.
    func checkAlerts(_ profile: Int64, _ windows: [QuotaWindow]) {
        func setting(_ db: Database, _ key: String) throws -> JSONValue? { try Self.setting(db, key) }
        let fired: [QuotaAlert] = (try? db.write { db -> [QuotaAlert] in
            guard try setting(db, "quota.alerts.enabled")?.boolValue ?? true else { return [] }
            let thresholds = try setting(db, "quota.alerts.thresholds")?.arrayValue?.compactMap(\.doubleValue) ?? QuotaAlerts.defaultThresholds
            var sent = try setting(db, "quota.alerts.sent")?.stringArray ?? []
            let alerts = QuotaAlerts.crossed(profile: profile, windows: windows, thresholds: thresholds, sent: Set(sent))
            guard !alerts.isEmpty else { return [] }
            sent = Array((sent + alerts.map(\.key)).suffix(200))
            let raw = String(decoding: try JSONEncoder().encode(sent), as: UTF8.self)
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('quota.alerts.sent', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", arguments: [raw])
            return alerts
        }) ?? []
        for a in fired { onAlert(a) }
    }
}

/// Lecture des relevés pour la vue Quotas, la barre de menus et `agco quotas`.
public enum QuotaQueries {
    public struct Current: Sendable {
        public var profileID: Int64
        public var windows: [QuotaWindow]
        /// Source et heure du relevé le plus récent retenu.
        public var source: String
        public var readAt: Int64
        /// Heure du relevé de chaque fenêtre : une fenêtre absente du dernier relevé de la statusline garde
        /// la valeur d'un relevé plus ancien (`QuotaFusion`).
        public var windowReadAt: [String: Int64] = [:]
    }

    /// Fenêtres de chaque profil, fusionnées d'après `QuotaFusion` : le dernier instantané de l'endpoint, et
    /// les relevés de la statusline qui l'ont suivi, fenêtre par fenêtre. Seules la dernière ligne de chaque
    /// fenêtre depuis l'instantané et l'instantané lui-même sont lues.
    public static func current(_ db: Database, now: Int64 = nowMs()) throws -> [Current] {
        let endpoints = try Row.fetchAll(db, sql: "SELECT profile_id, max(read_at) AS at FROM quota_readings WHERE source='endpoint' GROUP BY profile_id")
        let since = Dictionary(uniqueKeysWithValues: endpoints.map { ($0["profile_id"] as Int64, $0["at"] as Int64) })
        let profiles = try Int64.fetchAll(db, sql: "SELECT DISTINCT profile_id FROM quota_readings")
        func obs(_ rows: [Row]) -> [QuotaFusion.Observation] {
            rows.map { .init(QuotaWindow(window: $0["window"], utilization: $0["utilization"], resetsAt: $0["resets_at"]), source: $0["source"], readAt: $0["read_at"]) }
        }
        return try profiles.sorted().compactMap { pid in
            let from = since[pid] ?? .min
            // Dernière ligne de chaque fenêtre et de chaque source depuis l'instantané (max() choisit la ligne en
            // SQLite) : l'instantané lui-même en fait partie, toutes ses fenêtres portant son heure.
            let o = obs(try Row.fetchAll(db, sql: """
                SELECT "window", utilization, resets_at, source, max(read_at) AS read_at FROM quota_readings
                WHERE profile_id=? AND read_at >= ? GROUP BY "window", source
                """, arguments: [pid, from]))
            guard let m = QuotaFusion.merge(o, now: now) else { return nil }
            return Current(profileID: pid, windows: m.windows, source: m.source, readAt: m.latest, windowReadAt: m.readAt)
        }
    }

    /// Relevés des `days` derniers jours, par profil et par fenêtre, en une lecture. Seuls comptent ceux du compte
    /// actuel du profil : un relevé d'avant une reconnexion à un autre compte parle d'autres quotas.
    public static func history(_ db: Database, days: Double, now: Int64 = nowMs()) throws -> [Int64: [String: [QuotaReading]]] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT q.profile_id, q."window", q.utilization, q.resets_at, q.read_at FROM quota_readings q JOIN profiles p ON p.id = q.profile_id
            WHERE q.read_at >= ? AND (q.account_uuid IS NULL OR p.account_uuid IS NULL OR q.account_uuid = p.account_uuid) ORDER BY q.read_at
            """, arguments: [now - Int64(days * 86_400_000)])
        var out: [Int64: [String: [QuotaReading]]] = [:]
        for r in rows {
            let pid: Int64 = r["profile_id"], w: String = r["window"]
            out[pid, default: [:]][w, default: []].append(QuotaReading(readAt: r["read_at"], utilization: r["utilization"], resetsAt: r["resets_at"]))
        }
        return out
    }

    /// Ce que l'historique ajoute au dernier relevé d'une fenêtre hebdomadaire : la remise à zéro anticipée et le
    /// rythme mesuré. La fenêtre de 5 h garde la moyenne de son cycle : il est court, et le rythme n'y a pas été mesuré.
    public static func adaptation(_ w: QuotaWindow, readAt: Int64, history: [QuotaReading], now: Date) -> (cycleStart: Date?, rhythm: QuotaRhythm?) {
        guard QuotaForecast.duration(of: w.window) > 86_400,
              let f = QuotaForecast(window: w.window, utilization: w.utilization, resetsAt: w.resetsAt, readAt: readAt) else { return (nil, nil) }
        return (QuotaCurve.earlyReset(history, forecast: f), QuotaRhythm.measured(history, now: now))
    }

    /// Conseil de bascule (repris d'Agent Burn) : un profil sature, un autre a de la marge. Dit en ce qui reste.
    /// Un profil sans fenêtre de 5 h (offres Max et Ultra) n'a pas de limite de session : il reste candidat.
    /// Un profil du même compte (`accounts`) n'est jamais une cible : il partage les mêmes quotas.
    public static func advice(_ current: [Current], labels: [Int64: String], accounts: [Int64: String] = [:]) -> [Int64: String] {
        var out: [Int64: String] = [:]
        func five(_ c: Current) -> Double? { c.windows.first { $0.window == "five_hour" }?.utilization }
        func week(_ c: Current) -> Double { c.windows.first { $0.window == "seven_day" }?.utilization ?? 0 }
        func left(_ v: Double) -> String { "\(Int(max(0, 100 - v).rounded())) %" }
        func name(_ c: Current) -> String { labels[c.profileID] ?? "\(c.profileID)" }
        for c in current where !c.windows.isEmpty {
            let f = five(c) ?? 0, w = week(c)
            guard f >= 80 || w >= 90 else { continue }
            let tight = f >= 80 ? "\(left(f)) sur 5 h" : "\(left(w)) sur la semaine"
            let mine = accounts[c.profileID]
            let others = current.filter { $0.profileID != c.profileID && !$0.windows.isEmpty && (five($0) ?? 0) < 50 && week($0) < 80
                && (mine == nil || accounts[$0.profileID] != mine) }
                .sorted { max(five($0) ?? 0, week($0)) < max(five($1) ?? 0, week($1)) }
            if let o = others.first {
                let room = five(o).map { "\(left($0)) sur 5 h, " } ?? ""
                out[c.profileID] = "\(name(c)) n'a plus que \(tight), \(name(o)) garde \(room)\(left(week(o))) sur la semaine : déplacer des sessions vers \(name(o))."
            } else {
                out[c.profileID] = "\(name(c)) n'a plus que \(tight) et aucun autre profil n'a de marge."
            }
        }
        return out
    }
}

/// Script de statusline fourni par l'app (spec §9, repli) : il transmet l'entrée de Claude Code au démon
/// (`agco statusline-report`), puis s'enchaîne à la statusline existante sans la remplacer.
/// Installé seulement sur action explicite (Réglages › Profils, `agco quotas statusline --install`).
public enum StatuslineHook {
    public static func dir(_ supportDir: URL) -> URL { supportDir.appendingPathComponent("statusline", isDirectory: true) }
    static func key(_ configDir: String) -> String { ClaudeKeychain.suffix((configDir as NSString).standardizingPath) }
    public static func scriptURL(_ supportDir: URL, configDir: String) -> URL { dir(supportDir).appendingPathComponent("statusline-\(key(configDir)).sh") }
    static func prevURL(_ supportDir: URL, configDir: String) -> URL { dir(supportDir).appendingPathComponent("statusline-\(key(configDir)).prev") }
    static func settingsURL(_ configDir: String) -> URL { URL(fileURLWithPath: configDir).appendingPathComponent("settings.json") }

    static func readSettings(_ configDir: String) throws -> [String: Any] {
        let u = settingsURL(configDir)
        guard FileManager.default.fileExists(atPath: u.path) else { return [:] }
        guard let o = try JSONSerialization.jsonObject(with: Data(contentsOf: u)) as? [String: Any] else {
            throw AgtError.invalid("\(u.path) n'est pas un objet JSON")
        }
        return o
    }

    static func writeSettings(_ configDir: String, _ o: [String: Any]) throws {
        let u = settingsURL(configDir)
        let data = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: u, options: .atomic)
    }

    public static func installed(_ supportDir: URL, configDir: String) -> Bool {
        let cmd = ((try? readSettings(configDir))?["statusLine"] as? [String: Any])?["command"] as? String
        return cmd == scriptURL(supportDir, configDir: configDir).path
    }

    /// Rend la commande précédente (enchaînée), ou nil s'il n'y en avait pas.
    @discardableResult
    public static func install(_ supportDir: URL, configDir: String, agtPath: String) throws -> String? {
        var settings = try readSettings(configDir)
        let script = scriptURL(supportDir, configDir: configDir)
        let prevFile = prevURL(supportDir, configDir: configDir)
        try FileManager.default.createDirectory(at: dir(supportDir), withIntermediateDirectories: true)
        var status = (settings["statusLine"] as? [String: Any]) ?? [:]
        let current = status["command"] as? String
        if current != script.path {
            // Sauvegarde du settings.json d'avant, à côté de lui, une seule fois.
            let bak = settingsURL(configDir).appendingPathExtension("agt-bak")
            if FileManager.default.fileExists(atPath: settingsURL(configDir).path), !FileManager.default.fileExists(atPath: bak.path) {
                try FileManager.default.copyItem(at: settingsURL(configDir), to: bak)
            }
            try (current ?? "").write(to: prevFile, atomically: true, encoding: .utf8)
        }
        let q: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let text = """
        #!/bin/sh
        # Agent Companion : transmet rate_limits au démon (repli des quotas), puis passe la main à la statusline d'avant.
        input=$(cat)
        printf '%s' "$input" | \(q(agtPath)) statusline-report --config-dir \(q(configDir)) >/dev/null 2>&1 &
        prev=$(cat \(q(prevFile.path)) 2>/dev/null)
        [ -n "$prev" ] && printf '%s' "$input" | /bin/sh -c "$prev"
        exit 0

        """
        try text.write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o755)
        status["type"] = "command"
        status["command"] = script.path
        settings["statusLine"] = status
        try writeSettings(configDir, settings)
        let prev = (try? String(contentsOf: prevFile, encoding: .utf8)) ?? ""
        return prev.isEmpty ? nil : prev
    }

    /// Remet la statusline d'avant (ou retire la clé s'il n'y en avait pas).
    public static func uninstall(_ supportDir: URL, configDir: String) throws {
        var settings = try readSettings(configDir)
        guard installed(supportDir, configDir: configDir) else { return }
        let prev = (try? String(contentsOf: prevURL(supportDir, configDir: configDir), encoding: .utf8)) ?? ""
        if prev.isEmpty {
            settings["statusLine"] = nil
        } else {
            var status = (settings["statusLine"] as? [String: Any]) ?? [:]
            status["command"] = prev
            settings["statusLine"] = status
        }
        try writeSettings(configDir, settings)
    }
}

public struct QuotaAlert: Sendable, Equatable {
    public var profileID: Int64
    public var window: String
    public var threshold: Double
    public var utilization: Double
    public var resetsAt: Int64?
    /// Une alerte par profil, fenêtre (repérée par sa réinitialisation) et seuil.
    public var key: String { "\(profileID)|\(window)|\(QuotaCycle.id(resetsAt))|\(Int(threshold))" }
    /// Repère d'avant `QuotaCycle` (heure tronquée) : une alerte déjà partie sous cet ancien repère ne repart pas.
    var legacyKey: String { "\(profileID)|\(window)|\(QuotaCycle.legacyID(resetsAt))|\(Int(threshold))" }
}

public enum QuotaAlerts {
    public static let defaultThresholds: [Double] = [80, 95]

    /// Seuls le plus haut seuil franchi de chaque fenêtre alerte : passer de 70 à 97 % donne une alerte à 95 %, pas deux.
    public static func crossed(profile: Int64, windows: [QuotaWindow], thresholds: [Double], sent: Set<String>) -> [QuotaAlert] {
        windows.compactMap { w in
            guard let t = thresholds.filter({ w.utilization >= $0 }).max() else { return nil }
            let a = QuotaAlert(profileID: profile, window: w.window, threshold: t, utilization: w.utilization, resetsAt: w.resetsAt)
            return sent.contains(a.key) || sent.contains(a.legacyKey) ? nil : a
        }
    }
}

/// Profil d'une nouvelle session (fonction `claude` du shell, `agco profiles pick`) : le profil épinglé s'il y en
/// a un, sinon celui qui garde le plus de marge. La marge d'un profil est le plus petit reste de ses fenêtres
/// de 5 h et de la semaine (une offre sans fenêtre de 5 h n'a que la semaine). Un relevé de plus d'une heure ne
/// compte pas : mieux vaut laisser Claude Code partir comme avant que choisir sur une valeur périmée.
public enum ProfilePicker {
    public struct Candidate: Sendable {
        public var id: Int64; public var configDir: String
        public init(id: Int64, configDir: String) { self.id = id; self.configDir = configDir }
    }

    public static func headroom(_ c: QuotaQueries.Current) -> Double? {
        let five = c.windows.first { $0.window == "five_hour" }?.utilization
        guard let week = c.windows.first(where: { $0.window == "seven_day" })?.utilization ?? five else { return nil }
        return max(0, 100 - max(five ?? 0, week))
    }

    public static func pick(_ candidates: [Candidate], current: [QuotaQueries.Current], pinned: Int64?, now: Int64 = nowMs()) -> Candidate? {
        if let pinned, let p = candidates.first(where: { $0.id == pinned }) { return p }
        let fresh = Dictionary(current.filter { now - $0.readAt < 3_600_000 }.map { ($0.profileID, $0) }, uniquingKeysWith: { a, _ in a })
        return candidates.compactMap { c in fresh[c.id].flatMap(headroom).map { (c, $0) } }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.id < $1.0.id }
            .first?.0
    }
}

/// Relevé direct des quotas : lecture du jeton OAuth de Claude Code dans le trousseau et appel de l'endpoint
/// d'usage, non documenté. C'est la source de départ : une installation neuve l'allume, et le réglage écrit ne
/// change plus seul. La page légale de Claude Code interdit aux développeurs tiers de « collect, store, or
/// intermediate » les jetons de session : le risque est dit
/// dans Réglages › Profils, où on le coupe. Le relais de statusline reste un second canal, installé à part.
public enum QuotaDirect {
    public static let key = "quota.direct.enabled"

    /// Valeur du réglage ; s'il manque, la fixe d'après l'existant et l'écrit, pour qu'elle ne change plus seule.
    public static func resolve(_ db: DatabasePool) -> Bool {
        if let v = try? db.read({ try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }) {
            return v == "true"
        }
        set(db, true)
        return true
    }

    public static func enabled(_ db: DatabasePool) -> Bool {
        ((try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }) ?? nil) == "true"
    }

    public static func set(_ db: DatabasePool, _ on: Bool) {
        try? db.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [key, on ? "true" : "false"])
        }
    }
}
