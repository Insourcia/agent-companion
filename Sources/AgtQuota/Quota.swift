import AgtCore
import CryptoKit
import Foundation
import GRDB

// Reads Claude Code quotas per profile (spec §9). Taken from Agent Burn (MIT, © 2025 ryoppippi,
// © 2026 Melvynx): per-profile keychain item name, usage endpoint and its `anthropic-beta` header,
// parsing of the windows (`five_hour`, `seven_day`, `limits` array). Read, then rewritten.
// Deliberate difference: the token is never refreshed (it is read-only); once expired, we fall back.

/// A quota window: `five_hour`, `seven_day`, `seven_day:<model>`.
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

    /// Use of a window from the endpoint: the precise value when it is there (63.1 beside a rounded 64, seen on
    /// 2026-12-24). A window reported full stays at 100: the exhaustion checks rely on it.
    static func used(_ rounded: Any?, precise: Any?) -> Double? {
        guard let r = percent(rounded) else { return percent(precise) }
        return r >= 100 ? r : percent(precise) ?? r
    }

    /// RFC 3339 with or without fractional seconds (the endpoint returns six digits).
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

    /// Body of `/api/oauth/usage`.
    public static func endpoint(_ data: Data) -> [QuotaWindow]? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var out: [String: QuotaWindow] = [:]
        for key in ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"] {
            guard let w = o[key] as? [String: Any], let u = used(w["utilization"], precise: w["utilization_precise"]) else { continue }
            let name = key.hasPrefix("seven_day_") ? "seven_day:\(key.dropFirst(10).capitalized)" : key
            out[name] = QuotaWindow(window: name, utilization: u, resetsAt: isoMs(w["resets_at"]))
        }
        for l in (o["limits"] as? [[String: Any]]) ?? [] {
            guard let u = used(l["percent"] ?? l["utilization"], precise: l["percent_precise"]) else { continue }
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

    /// `rate_limits` from the statusline input: `used_percentage`, `resets_at` in epoch seconds.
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

/// Claude Code OAuth token for a profile, read from the keychain without writing to it or copying it.
public enum ClaudeKeychain {
    public static let service = "Claude Code-credentials"

    /// First eight hex characters of the SHA-256 of the directory path (Claude Code's naming).
    public static func suffix(_ dir: String) -> String {
        SHA256.hash(data: Data(dir.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8).description
    }

    /// Services to try, in order: a named `~/.claude` may have the suffixed item or the bare item.
    public static func services(configDir: String) -> [String] {
        let dir = (configDir as NSString).standardizingPath
        let suffixed = "\(service)-\(suffix(dir))"
        return dir == (NSHomeDirectory() + "/.claude") ? [suffixed, service] : [suffixed]
    }

    public struct Token {
        public var access: String; public var expiresAt: Int64?
        public init(access: String, expiresAt: Int64?) { self.access = access; self.expiresAt = expiresAt }
    }

    /// Result of a keychain read. "Missing" and "failure" are no longer conflated: on an overloaded Mac,
    /// `security` exceeds its timeout and the app wrongly reported a "not found" token.
    public enum Lookup {
        case found(Token)
        /// No item carries this service (`security` code 44), or none has a `claudeAiOauth` token.
        case absent
        /// Timeout, locked keychain or access denied: the cause, for the message and the log.
        case failed(String)

        public var token: Token? { if case .found(let t) = self { t } else { nil } }
    }

    /// `security` exit code when the item does not exist (errSecItemNotFound).
    static let notFound: Int32 = 44
    /// Code returned by `securityRun` on timeout.
    static let timedOut: Int32 = -2

    public static func token(configDir: String) -> Token? { lookup(configDir: configDir).token }

    /// Reads the item. Several items can carry the same service (only one has `claudeAiOauth`):
    /// the account matching the user name first, then the first one found. A timeout is retried once.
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
                    ? L("the keychain did not answer within 6 s, twice (Mac under heavy load?)")
                    : L(format: "keychain read refused or locked (security code %@)", "\(st)")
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

    /// `security` with a timeout: an unexpected authorization dialog does not block the daemon. Returns `timedOut`
    /// when the timeout killed the process.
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
        // Only the timeout sends a signal to `security`: an exit by signal is therefore a timeout.
        if p.terminationReason == .uncaughtSignal { return (timedOut, "") }
        return (p.terminationStatus, String(decoding: d, as: UTF8.self))
    }
}

/// Reading through the usage endpoint, via curl (URLSession reaches no host on the development Mac,
/// gap 24). The token goes through standard input (`-K -`), never through the command line.
public enum UsageEndpoint {
    public static var url = allowed(ProcessInfo.processInfo.environment["AGT_QUOTA_URL"]) ?? "https://api.anthropic.com/api/oauth/usage"

    /// Accepted override URL: Claude Code's OAuth token is sent to it, hence https, or http to this
    /// machine only (tests). Any other value is ignored.
    static func allowed(_ s: String?) -> String? {
        guard let s, let c = URLComponents(string: s), let host = c.host?.lowercased() else { return nil }
        if c.scheme == "https" { return s }
        return c.scheme == "http" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) ? s : nil
    }

    public enum Failure: Error, CustomStringConvertible {
        /// `retryAfter`: seconds to wait as requested by the `Retry-After` header, if there is one.
        case network(String), http(Int, String, retryAfter: Int?), unreadable
        public var description: String {
            switch self {
            case .network(let m): L(format: "network: %@", m)
            case .http(let c, let m, _): "HTTP \(c)\(m.isEmpty ? "" : " : \(m)")"
            case .unreadable: L("unreadable response")
            }
        }
    }

    /// Wait after a 429 refusal: the one Anthropic asks for, in full. It used to be a fixed 15 min here, and
    /// at most 15 min in Agent Burn, whereas Anthropic asks for 19 min and more: every attempt made too early was
    /// refused in turn, and the reading stayed stuck for hours, Claude Code's along with it (Agent Burn, c329f9c).
    /// The 2 h cap only serves to discard an absurd header; without a header, 15 min.
    public static func backoffMs(retryAfter: Int?) -> Int64 {
        guard let s = retryAfter else { return 15 * 60_000 }
        return Int64(min(max(s, 60), 2 * 3_600)) * 1000
    }

    /// `Retry-After` value in seconds: a number of seconds, or an HTTP date. nil if empty or unreadable.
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
        // After the body: the Retry-After header (empty without it), then the HTTP code, each on its own line.
        p.arguments = ["-sS", "--max-time", "\(timeout)", "-K", "-", "-o", "-", "-w", "\n%header{retry-after}\n%{http_code}"]
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = inp
        do { try p.run() } catch { return .failure(.network(L("curl not found"))) }
        inp.fileHandleForWriting.write(Data(config.utf8))
        try? inp.fileHandleForWriting.close()
        nonisolated(unsafe) var errData = Data()
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        var data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); g.wait()
        guard p.terminationStatus == 0 else {
            let e = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.network(p.terminationStatus == 28 ? L("timed out") : (e.isEmpty ? "curl \(p.terminationStatus)" : String(e.prefix(160)))))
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

/// Readings every 5 min per profile, statusline fallback, switch advice.
public final class QuotaService: @unchecked Sendable {
    public struct Profile: Sendable {
        public var id: Int64; public var configDir: String; public var label: String
        /// Claude account of the directory: two profiles of the same account have the same quotas.
        public var accountUUID: String?
        public init(id: Int64, configDir: String, label: String, accountUUID: String? = nil) {
            self.id = id; self.configDir = configDir; self.label = label; self.accountUUID = accountUUID
        }
    }
    public struct ProfileState: Sendable {
        public var error: String?
        public var backoffUntil: Int64 = 0
        /// The wait comes from a `Retry-After` header: a forced reading respects it too.
        public var backoffRequested = false
        public var lastEndpointAt: Int64 = 0
        public var lastStatuslineAt: Int64 = 0
        /// Profile of the same account whose latest reading was reused.
        public var sharedFrom: String?
    }

    struct SharedReading {
        var label: String
        var windows: [QuotaWindow]
        var readAt: Int64
        var copiedTo: Set<Int64>
        func isNew(for profile: Int64) -> Bool { !copiedTo.contains(profile) }
    }

    /// Latest endpoint reading of another profile of the same account, later than `since`.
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
    /// Tests only: replaces the token read and the network call.
    public var tokenReader: (String) -> ClaudeKeychain.Lookup = { dir in
        if let token = AccountLoanSecrets().token(configDir: dir) {
            return .found(ClaudeKeychain.Token(access: token, expiresAt: nil))
        }
        return ClaudeKeychain.lookup(configDir: dir)
    }
    public var fetcher: (String) -> Result<[QuotaWindow], UsageEndpoint.Failure> = { UsageEndpoint.fetch(token: $0) }
    /// Quota alert (post-v1): a threshold crossed, once per window and per threshold.
    public var onAlert: (QuotaAlert) -> Void = { _ in }
    /// Account available again: an exhausted window has just reset (`QuotaRecovery`).
    public var onRecovery: (QuotaRecovery.Event) -> Void = { _ in }
    /// Every stored reading, with its profile (outbound events: thresholds crossed, resets).
    public var onReading: (Int64, [QuotaWindow]) -> Void = { _, _ in }
    /// Is direct reading (keychain token + usage endpoint) allowed? Read on every pass: see `QuotaDirect`.
    public var directEnabled: () -> Bool = { true }

    private let q = DispatchQueue(label: "agco.quota")
    private var states: [Int64: ProfileState] = [:]
    private var timer: DispatchSourceTimer?
    /// Next pass at the time of a reset (`QuotaRecovery.nextReset`), and the target time.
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
        // Direct reading turned off: neither keychain nor network, quotas come from the statusline alone.
        guard directEnabled() else {
            for p in profiles() where id == nil || p.id == id {
                var st = states[p.id] ?? ProfileState()
                st.error = nil; st.sharedFrom = nil; st.backoffUntil = 0
                states[p.id] = st
                out[p.id] = .some(nil)
            }
            try? db.write { db in try QuotaQueries.prune(db, now: now) }
            checkRecovery(now: now)
            return out
        }
        // Profiles with no fresh reading this round (wait, token, failure): candidates for a same-account profile's reading.
        var unread = Set<Int64>()
        for p in profiles() where id == nil || p.id == id {
            var st = states[p.id] ?? ProfileState()
            // Wait requested by Anthropic: even when forced, an earlier call is refused and pushes it back. Without a
            // header, the wait is only an estimate, which a forced reading may skip.
            if st.backoffUntil > now, !force || st.backoffRequested {
                out[p.id] = st.error
                unread.insert(p.id)
                continue
            }
            let r: Result<[QuotaWindow], UsageEndpoint.Failure>
            let lookup = tokenReader(p.configDir)
            if let tok = lookup.token {
                if let exp = tok.expiresAt, exp < now {
                    st.error = L("token expired: Claude Code will renew it on its next call (the app does not renew it)")
                    states[p.id] = st
                    out[p.id] = st.error
                    unread.insert(p.id)
                    continue
                }
                r = fetcher(tok.access)
            } else {
                let items = ClaudeKeychain.services(configDir: p.configDir).joined(separator: ", ")
                if case .failed(let why) = lookup {
                    st.error = L(format: "unreadable token (%@): %@", items, why)
                    AgtLog.shared.info("quotas \(p.configDir) : \(why)")
                } else {
                    st.error = L(format: "token not found in the keychain (%@)", items)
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
        // A profile with no fresh reading (wait, expired or missing token, failure) reuses that of a profile of the same
        // account, if it is less than 15 min old: it is the same account, hence the same quotas (seen with `~/.claude` and
        // `~/.claude-1`). The wait stays: resetting it made the endpoint get called again on the next round.
        for p in profiles() where unread.contains(p.id) {
            guard let account = p.accountUUID, let shared = sharedReading(account: account, excluding: p.id, since: now - 15 * 60_000) else { continue }
            var st = states[p.id] ?? ProfileState()
            st.error = nil
            st.sharedFrom = shared.label
            states[p.id] = st
            out.updateValue(nil, forKey: p.id)
            if shared.isNew(for: p.id) { store(p.id, shared.windows, source: "endpoint", at: shared.readAt) }
        }
        try? db.write { db in try QuotaQueries.prune(db, now: now) }
        onChange(["quota_readings"])
        checkRecovery(now: now)
        return out
    }

    /// Local time of an instant in milliseconds, "23:58".
    static func clock(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Statusline input: at most one reading per minute and per profile.
    public func ingestStatusline(configDir: String, payload: Data) throws -> Bool {
        guard let windows = QuotaParse.statusline(payload) else { return false }
        let dir = (configDir as NSString).standardizingPath
        guard let p = profiles().first(where: { ($0.configDir as NSString).standardizingPath == dir }) else {
            throw AgtError.notFound(L(format: "unknown profile %@", configDir))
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

    /// Exhausted cycles whose reset falls within `[from, to]`: a reading taken before it saw it at
    /// 99.5% or more. Grouped by rounded cycle (`QuotaCycle`), so that variations in the reset time
    /// from one reading to the next make only one cycle.
    public static func exhaustedCycles(_ db: Database, from: Int64, to: Int64) throws -> [QuotaRecovery.Cycle] {
        try Row.fetchAll(db, sql: """
            SELECT profile_id, "window", max(resets_at) AS resets_at FROM quota_readings
            WHERE resets_at BETWEEN ? AND ? AND read_at < resets_at AND utilization >= ?
            GROUP BY profile_id, "window", (resets_at + 1800000) / 3600000
            """, arguments: [from, to, QuotaRecovery.exhaustedAt])
            .map { QuotaRecovery.Cycle(profileID: $0["profile_id"], window: $0["window"], resetsAt: $0["resets_at"]) }
    }

    /// "Account available again" notifications: `quota.recovery.enabled` setting (true by default), sent keys
    /// kept in `quota.recovery.sent` so that a restart repeats none of them. Called on every reading
    /// and at the time of the next reset of an exhausted window. On the service's queue.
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

    /// A single scheduled pass, the nearest one; a few seconds after the time so that it has passed.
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

    /// Crossed thresholds: `quota.alerts.enabled` (true by default) and `quota.alerts.thresholds` ([80, 95]) settings.
    /// Alerts already sent are kept in `quota.alerts.sent`, so that a restart repeats none of them.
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

/// Reading of stored readings for the Quotas view, the menu bar and `agco quotas`.
public enum QuotaQueries {
    public struct Current: Sendable {
        public var profileID: Int64
        public var windows: [QuotaWindow]
        /// Source and time of the most recent retained reading.
        public var source: String
        public var readAt: Int64
        /// Reading time of each window: a window missing from the latest statusline reading keeps
        /// the value of an older reading (`QuotaMerge`).
        public var windowReadAt: [String: Int64] = [:]
    }

    /// Windows of each profile, merged according to `QuotaMerge`: the latest endpoint snapshot, and
    /// the statusline readings that followed it, window by window. Only the last row of each
    /// window since the snapshot and the snapshot itself are read.
    public static func current(_ db: Database, now: Int64 = nowMs()) throws -> [Current] {
        let endpoints = try Row.fetchAll(db, sql: "SELECT profile_id, max(read_at) AS at FROM quota_readings WHERE source='endpoint' GROUP BY profile_id")
        let since = Dictionary(uniqueKeysWithValues: endpoints.map { ($0["profile_id"] as Int64, $0["at"] as Int64) })
        let profiles = try Int64.fetchAll(db, sql: "SELECT DISTINCT profile_id FROM quota_readings")
        func obs(_ rows: [Row]) -> [QuotaMerge.Observation] {
            rows.map { .init(QuotaWindow(window: $0["window"], utilization: $0["utilization"], resetsAt: $0["resets_at"]), source: $0["source"], readAt: $0["read_at"]) }
        }
        return try profiles.sorted().compactMap { pid in
            let from = since[pid] ?? .min
            // Last row of each window and each source since the snapshot (max() picks the row in
            // SQLite): the snapshot itself is part of it, all its windows carrying its time.
            let o = obs(try Row.fetchAll(db, sql: """
                SELECT "window", utilization, resets_at, source, max(read_at) AS read_at FROM quota_readings
                WHERE profile_id=? AND read_at >= ? GROUP BY "window", source
                """, arguments: [pid, from]))
            guard let m = QuotaMerge.merge(o, now: now) else { return nil }
            return Current(profileID: pid, windows: m.windows, source: m.source, readAt: m.latest, windowReadAt: m.readAt)
        }
    }

    /// Readings of the last `days` days, per profile and per window, in one read. Only those of the profile's current
    /// account count: a reading from before a reconnection to another account is about other quotas.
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

    /// Readings and recorded projections are kept 120 days: enough weeks to measure the projection's error per
    /// profile (`QuotaMargin`), and to test a model learned from past weeks later. About 30,000 readings per profile.
    public static let retentionMs: Int64 = 120 * 86_400_000

    public static func prune(_ db: Database, now: Int64) throws {
        try db.execute(sql: "DELETE FROM quota_readings WHERE read_at < ?", arguments: [now - retentionMs])
        try db.execute(sql: "DELETE FROM quota_projections WHERE made_at < ?", arguments: [now - retentionMs])
    }

    /// Records the weekly projection shown for this reading, at most once an hour per profile and window.
    public static func recordProjection(_ db: Database, profile: Int64, forecast f: QuotaForecast) throws {
        guard f.duration > 86_400, let p = f.projectedUse, f.remaining > 0 else { return }
        let at = Int64(f.observedAt.timeIntervalSince1970 * 1000)
        let last = try Int64.fetchOne(db, sql: """
            SELECT max(made_at) FROM quota_projections WHERE profile_id = ? AND "window" = ?
            """, arguments: [profile, f.window]) ?? 0
        guard at - last >= 3_600_000 else { return }
        try db.execute(sql: """
            INSERT OR IGNORE INTO quota_projections(profile_id, "window", made_at, resets_at, used, projected_use) VALUES (?, ?, ?, ?, ?, ?)
            """, arguments: [profile, f.window, at, Int64(f.reset.timeIntervalSince1970 * 1000), f.used, p])
    }

    /// The recorded projections whose week is over, with their error: projected remainder minus what was left at the
    /// reset (0 if the limit was reached). A week whose readings stop more than 6 hours before the reset, or that
    /// dropped on the way (early reset by Anthropic), is left out: its end is unknown.
    public static func outcomes(_ db: Database, now: Int64 = nowMs()) throws -> [Int64: [String: [QuotaProjectionOutcome]]] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT profile_id, "window", made_at, resets_at, used, projected_use FROM quota_projections WHERE resets_at <= ? ORDER BY made_at
            """, arguments: [now])
        var groups: [[Row]] = []
        for r in rows {
            if let g = groups.firstIndex(where: { g in
                let h = g[0]
                return (h["profile_id"] as Int64) == (r["profile_id"] as Int64) && (h["window"] as String) == (r["window"] as String)
                    && abs((h["resets_at"] as Int64) - (r["resets_at"] as Int64)) <= 3_600_000
            }) { groups[g].append(r) } else { groups.append([r]) }
        }
        var out: [Int64: [String: [QuotaProjectionOutcome]]] = [:]
        for g in groups {
            let pid: Int64 = g[0]["profile_id"], w: String = g[0]["window"], reset: Int64 = g[0]["resets_at"]
            let first: Int64 = g[0]["made_at"]
            let readings: [(at: Int64, u: Double)] = try Row.fetchAll(db, sql: """
                SELECT utilization, read_at FROM quota_readings WHERE profile_id = ? AND "window" = ? AND read_at >= ? AND read_at < ?
                  AND abs(resets_at - ?) <= 3600000 ORDER BY read_at
                """, arguments: [pid, w, first, reset, reset]).map { (at: $0["read_at"], u: $0["utilization"]) }
            for r in g {
                let made: Int64 = r["made_at"], used: Double = r["used"], projected: Double = r["projected_use"]
                var peak = used, last = made, dropped = false, full = false
                for x in readings where x.at > made {
                    if x.u + 1 < peak { dropped = true; break }
                    peak = max(peak, x.u); last = x.at
                    if x.u >= 99.5 { full = true; break }
                }
                guard !dropped, full || reset - last <= 6 * 3_600_000 else { continue }
                let real = full ? 0 : max(0, 100 - peak)
                out[pid, default: [:]][w, default: []].append(QuotaProjectionOutcome(
                    resetsAt: reset, hoursLeft: Double(reset - made) / 3_600_000, error: max(0, 100 - projected) - real))
            }
        }
        return out
    }

    /// What the history adds to the latest reading of a weekly window: the early reset and the
    /// measured rhythm. The 5 h window keeps its cycle average: it is short, and the rhythm was not measured there.
    public static func adaptation(_ w: QuotaWindow, readAt: Int64, history: [QuotaReading], now: Date) -> (cycleStart: Date?, rhythm: QuotaRhythm?) {
        guard QuotaForecast.duration(of: w.window) > 86_400,
              let f = QuotaForecast(window: w.window, utilization: w.utilization, resetsAt: w.resetsAt, readAt: readAt) else { return (nil, nil) }
        return (QuotaCurve.earlyReset(history, forecast: f), QuotaRhythm.measured(history, now: now))
    }

    /// Profile with the most room to move sessions to: under 50 % over 5 h and 80 % over the week, on another account.
    public static func switchTarget(_ current: [Current], from profileID: Int64, accounts: [Int64: String] = [:]) -> Current? {
        func five(_ c: Current) -> Double? { c.windows.first { $0.window == "five_hour" }?.utilization }
        func week(_ c: Current) -> Double { c.windows.first { $0.window == "seven_day" }?.utilization ?? 0 }
        let mine = accounts[profileID]
        return current.filter { $0.profileID != profileID && !$0.windows.isEmpty && (five($0) ?? 0) < 50 && week($0) < 80
            && (mine == nil || accounts[$0.profileID] != mine) }
            .min { max(five($0) ?? 0, week($0)) < max(five($1) ?? 0, week($1)) }
    }

    /// Switch advice (taken from Agent Burn): one profile is saturating, another has headroom. Expressed as what remains.
    /// A profile without a 5 h window (Max and Ultra plans) has no session limit: it remains a candidate.
    /// A profile of the same account (`accounts`) is never a target: it shares the same quotas.
    public static func advice(_ current: [Current], labels: [Int64: String], accounts: [Int64: String] = [:]) -> [Int64: String] {
        var out: [Int64: String] = [:]
        func five(_ c: Current) -> Double? { c.windows.first { $0.window == "five_hour" }?.utilization }
        func week(_ c: Current) -> Double { c.windows.first { $0.window == "seven_day" }?.utilization ?? 0 }
        func left(_ v: Double) -> String { "\(Int(max(0, 100 - v).rounded())) %" }
        func name(_ c: Current) -> String { labels[c.profileID] ?? "\(c.profileID)" }
        for c in current where !c.windows.isEmpty {
            let f = five(c) ?? 0, w = week(c)
            // Half the week used and on course to run out before the reset: moving sessions now spares the rest.
            let empties = c.windows.first { $0.window == "seven_day" }.flatMap { win in
                QuotaForecast(window: win.window, utilization: win.utilization, resetsAt: win.resetsAt,
                              readAt: c.windowReadAt[win.window] ?? c.readAt)
            }.flatMap { fc in w >= 50 && fc.runsOut ? fc.projectedEnd : nil }
            guard f >= 80 || w >= 90 || empties != nil else { continue }
            let tight = f >= 80 ? L(format: "%@ over 5 h", left(f))
                : w >= 90 ? L(format: "%@ over the week", left(w))
                : L(format: "%@ over the week, empty around %@", left(w), QuotaText.format(empties!, "EEE HH:mm"))
            if let o = switchTarget(current, from: c.profileID, accounts: accounts) {
                let room = five(o).map { L(format: "%@ over 5 h, ", left($0)) } ?? ""
                out[c.profileID] = L(format: "%1$@ is down to %2$@, %3$@ still has %4$@%5$@ over the week: move sessions to %3$@.", name(c), tight, name(o), room, left(week(o)))
            } else {
                out[c.profileID] = L(format: "%@ is down to %@ and no other profile has room left.", name(c), tight)
            }
        }
        return out
    }
}

/// Statusline script provided by the app (spec §9, fallback): it forwards Claude Code's input to the daemon
/// (`agco statusline-report`), then chains to the existing statusline without replacing it.
/// Installed only on explicit action (Settings › Profiles, `agco quotas statusline --install`).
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
            throw AgtError.invalid(L(format: "%@ is not a JSON object", u.path))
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

    /// Returns the previous (chained) command, or nil if there was none.
    @discardableResult
    public static func install(_ supportDir: URL, configDir: String, agtPath: String) throws -> String? {
        var settings = try readSettings(configDir)
        let script = scriptURL(supportDir, configDir: configDir)
        let prevFile = prevURL(supportDir, configDir: configDir)
        try FileManager.default.createDirectory(at: dir(supportDir), withIntermediateDirectories: true)
        var status = (settings["statusLine"] as? [String: Any]) ?? [:]
        let current = status["command"] as? String
        if current != script.path {
            // Backup of the previous settings.json, next to it, only once.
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

    /// Restores the previous statusline (or removes the key if there was none).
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
    /// One alert per profile, window (identified by its reset) and threshold.
    public var key: String { "\(profileID)|\(window)|\(QuotaCycle.id(resetsAt))|\(Int(threshold))" }
    /// Key from before `QuotaCycle` (truncated hour): an alert already sent under this old key does not fire again.
    var legacyKey: String { "\(profileID)|\(window)|\(QuotaCycle.legacyID(resetsAt))|\(Int(threshold))" }
}

public enum QuotaAlerts {
    public static let defaultThresholds: [Double] = [80, 95]

    /// Only the highest threshold crossed in each window alerts: going from 70 to 97% gives one alert at 95%, not two.
    public static func crossed(profile: Int64, windows: [QuotaWindow], thresholds: [Double], sent: Set<String>) -> [QuotaAlert] {
        windows.compactMap { w in
            guard let t = thresholds.filter({ w.utilization >= $0 }).max() else { return nil }
            let a = QuotaAlert(profileID: profile, window: w.window, threshold: t, utilization: w.utilization, resetsAt: w.resetsAt)
            return sent.contains(a.key) || sent.contains(a.legacyKey) ? nil : a
        }
    }
}

/// Direct quota reading: reads Claude Code's OAuth token from the keychain and calls the undocumented usage
/// endpoint. It is the default source: a fresh install turns it on, and the written setting no longer
/// changes on its own. Claude Code's legal page forbids third-party developers to "collect, store, or
/// intermediate" session tokens: the risk is stated
/// in Settings › Profiles, where it can be turned off. The statusline relay remains a second channel, installed separately.
public enum QuotaDirect {
    public static let key = "quota.direct.enabled"

    /// Setting value; if missing, sets it from the existing state and writes it, so that it no longer changes on its own.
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
