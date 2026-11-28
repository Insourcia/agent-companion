import AgtCore
import CryptoKit
import Foundation

/// Webhook settings, stored as one JSON object in the `settings` table (`integrations.webhook`). The signing
/// secret is not here: it lives in the Keychain.
public struct WebhookConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var url: String
    /// Type filters (`session.*`, `quota.threshold_crossed`). Empty: every type.
    public var types: [String]
    public var privacy: PrivacyLevel

    public init(enabled: Bool = false, url: String = "", types: [String] = WebhookConfig.defaultTypes, privacy: PrivacyLevel = .metadata) {
        self.enabled = enabled; self.url = url; self.types = types; self.privacy = privacy
    }

    /// Off by default: the events most people wire to a light or a phone.
    public static let defaultTypes = ["session.waiting_input", "session.ended", "quota.threshold_crossed", "quota.reset", "task.failed"]

    enum CodingKeys: String, CodingKey { case enabled, url, types, privacy }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        types = (try? c.decode([String].self, forKey: .types)) ?? Self.defaultTypes
        privacy = (try? c.decode(PrivacyLevel.self, forKey: .privacy)) ?? .metadata
    }
}

/// Which URLs a webhook may post to. `https` anywhere. Plain `http` only to this Mac or the local network, where
/// Home Assistant, Node-RED or n8n usually run without TLS: loopback, private IPv4 ranges (RFC 1918), link-local,
/// the shared address space of RFC 6598, used by Tailscale, IPv6 unique-local and link-local, single-label host names
/// and the local suffixes `.local`, `.lan`, `.home.arpa`, `.internal`, `.localhost`.
public enum WebhookURLPolicy {
    public struct Refusal: Error, CustomStringConvertible, Sendable {
        public var message: String
        public var description: String { message }
    }

    public static func validate(_ s: String) throws -> URL {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: trimmed), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty else {
            throw Refusal(message: "invalid URL")
        }
        guard scheme == "https" || scheme == "http" else { throw Refusal(message: "only http and https URLs are accepted") }
        if scheme == "http" && !isLocal(host: host) {
            throw Refusal(message: "plain http is only allowed for this Mac or the local network; use https for \(host)")
        }
        return u
    }

    public static func isLocal(host raw: String) -> Bool {
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host == "localhost" { return true }
        if let v4 = ipv4(host) { return isPrivate(v4) }
        if host.contains(":") { return isPrivateIPv6(host) }
        if !host.contains(".") { return true }
        return [".local", ".lan", ".home.arpa", ".internal", ".localhost"].contains { host.hasSuffix($0) }
    }

    static func ipv4(_ s: String) -> [UInt8]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy(\.isNumber), let v = UInt8(p) else { return nil }
            out.append(v)
        }
        return out
    }

    static func isPrivate(_ a: [UInt8]) -> Bool {
        switch (a[0], a[1]) {
        case (127, _), (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (169, 254): return true
        case (100, 64...127): return true
        default: return false
        }
    }

    static func isPrivateIPv6(_ s: String) -> Bool {
        if s == "::1" { return true }
        guard let first = s.split(separator: ":").first, let v = UInt16(first, radix: 16) else { return false }
        // fc00::/7 unique local, fe80::/10 link local.
        return v & 0xFE00 == 0xFC00 || v & 0xFFC0 == 0xFE80
    }
}

/// HMAC-SHA256, hex, of `<timestamp>.<raw body>`, the way Stripe signs its webhooks: the timestamp sent in
/// `X-AgentCompanion-Timestamp` is covered, so a receiver can refuse a replayed request outside its tolerance.
public enum WebhookSignature {
    public static let header = "X-AgentCompanion-Signature"
    public static let timestampHeader = "X-AgentCompanion-Timestamp"

    public static func sign(_ body: Data, timestamp: String, secret: String) -> String {
        var signed = Data((timestamp + ".").utf8)
        signed.append(body)
        let mac = HMAC<SHA256>.authenticationCode(for: signed, using: SymmetricKey(data: Data(secret.utf8)))
        return "sha256=" + mac.map { String(format: "%02x", $0) }.joined()
    }

    /// 32 random bytes, hex.
    public static func newSecret() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }.joined()
    }
}

/// Where an integration keeps its secrets. The daemon passes a Keychain store; tests pass a dictionary.
public protocol SecretStore: Sendable {
    func secret(for account: String) -> String?
    func setSecret(_ value: String?, for account: String) throws
}

/// Secrets kept in memory only, lost when the process ends: tests, and daemons run in a throwaway home folder
/// (`AGT_INTEGRATIONS_SECRETS=memory`), which must never reach the user's Keychain.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    public init(_ values: [String: String] = [:]) { self.values = values }
    public func secret(for account: String) -> String? { lock.withLock { values[account] } }
    public func setSecret(_ value: String?, for account: String) throws { lock.withLock { values[account] = value } }
}

/// State of the last deliveries, for the settings pane and `agco integrations webhook show`.
public struct DeliveryStatus: Sendable, Equatable {
    public var lastAttemptAt: Date?
    public var lastSuccessAt: Date?
    public var lastHTTPStatus: Int?
    public var lastError: String?
    public var lastEventType: String?
    public var lastEventID: String?
    public var delivered = 0
    public var failed = 0
    public var dropped = 0
    public var queued = 0

    public init() {}

    public var json: JSONValue {
        var o: [String: JSONValue] = ["delivered": .int(Int64(delivered)), "failed": .int(Int64(failed)),
                                      "dropped": .int(Int64(dropped)), "queued": .int(Int64(queued))]
        if let d = lastAttemptAt { o["last_attempt_at"] = .string(AppEvent.timestamp(d)) }
        if let d = lastSuccessAt { o["last_success_at"] = .string(AppEvent.timestamp(d)) }
        if let s = lastHTTPStatus { o["last_http_status"] = .int(Int64(s)) }
        if let e = lastError { o["last_error"] = .string(e) }
        if let t = lastEventType { o["last_event_type"] = .string(t) }
        if let i = lastEventID { o["last_event_id"] = .string(i) }
        return .object(o)
    }
}

/// Outbound webhook: HTTP POST of each matching event, signed, with retries.
///
/// Delivery runs on its own serial queue, one event at a time, in order. A failed attempt (network error,
/// timeout, HTTP 408, 429 or 5xx) is retried after 2 s, then 10 s; three attempts in all. Other 4xx answers and
/// redirects are not retried: the receiver refused the event. At most `queueLimit` events wait; past that the
/// oldest is dropped and counted, so a receiver that is down for hours never grows the daemon's memory.
public final class WebhookIntegration: OutboundIntegration, @unchecked Sendable {
    public struct Request: Sendable {
        public var url: URL
        public var headers: [String: String]
        public var body: Data
    }

    public enum TransportError: Error, Sendable, CustomStringConvertible {
        case network(String)
        public var description: String { if case .network(let m) = self { return m }; return "" }
    }

    /// Sends one request and returns the HTTP status, or throws on a network error. Must honour `timeout`.
    public typealias Transport = @Sendable (Request, _ timeout: TimeInterval) throws -> Int
    public typealias Scheduler = @Sendable (_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Void

    public let id = "webhook"
    public static let secretAccount = "webhook"
    public var queueLimit = 100
    public var timeout: TimeInterval = 5
    public var retryDelays: [TimeInterval] = [2, 10]
    public var userAgent = "AgentCompanion/\(AgtIdentity.version)"

    private let queue = DispatchQueue(label: "agcod.webhook", qos: .utility)
    private let transport: Transport
    private let secrets: SecretStore
    private let loadConfig: @Sendable () -> WebhookConfig
    private var scheduler: Scheduler
    private let lock = NSLock()
    private var config: WebhookConfig
    private var pending: [AppEvent] = []
    private var inFlight = false
    private var state = DeliveryStatus()

    public init(load: @escaping @Sendable () -> WebhookConfig, secrets: SecretStore, transport: @escaping Transport,
                scheduler: Scheduler? = nil) {
        self.loadConfig = load
        self.secrets = secrets
        self.transport = transport
        self.config = load()
        self.scheduler = { _, _ in }
        let q = queue
        self.scheduler = scheduler ?? { delay, work in q.asyncAfter(deadline: .now() + delay, execute: work) }
    }

    public var currentConfig: WebhookConfig { lock.withLock { config } }
    public var isEnabled: Bool { currentConfig.enabled }

    /// Reread the settings after a change.
    public func reload() { let c = loadConfig(); lock.withLock { config = c } }

    public func status() -> JSONValue {
        var s = lock.withLock { state }
        s.queued = lock.withLock { pending.count }
        return s.json
    }

    public var deliveryStatus: DeliveryStatus { lock.withLock { state } }

    /// Secret for signing, created on first use.
    public func ensureSecret() throws -> String {
        if let s = secrets.secret(for: Self.secretAccount), !s.isEmpty { return s }
        let s = WebhookSignature.newSecret()
        try secrets.setSecret(s, for: Self.secretAccount)
        return s
    }

    public var hasSecret: Bool { !(secrets.secret(for: Self.secretAccount) ?? "").isEmpty }

    public func rotateSecret() throws -> String {
        let s = WebhookSignature.newSecret()
        try secrets.setSecret(s, for: Self.secretAccount)
        return s
    }

    public func receive(_ event: AppEvent) {
        let c = currentConfig
        guard c.enabled, EventPattern.matches(event.type, any: c.types) else { return }
        // Queued under the lock, not on the delivery queue: a delivery waiting on a slow receiver must not
        // leave events piling up as pending blocks, outside the bound.
        let start: Bool = lock.withLock {
            pending.append(event)
            if pending.count > queueLimit {
                pending.removeFirst(pending.count - queueLimit)
                state.dropped += 1
            }
            return !inFlight
        }
        if start { queue.async { [self] in pump() } }
    }

    /// Builds the request an event would be sent as, with the current settings.
    public func request(for event: AppEvent, config c: WebhookConfig, secret: String, now: Date = Date()) throws -> Request {
        let url = try WebhookURLPolicy.validate(c.url)
        let body = event.encoded(privacy: c.privacy)
        let ts = String(Int(now.timeIntervalSince1970))
        return Request(url: url, headers: [
            "Content-Type": "application/json",
            "User-Agent": userAgent,
            "X-AgentCompanion-Event": event.type,
            "X-AgentCompanion-Delivery": event.id,
            WebhookSignature.timestampHeader: ts,
            WebhookSignature.header: WebhookSignature.sign(body, timestamp: ts, secret: secret),
        ], body: body)
    }

    public enum Outcome: Sendable, Equatable {
        case delivered(Int)
        case retryable(String)
        case refused(String)

        public var message: String {
            switch self {
            case .delivered(let s): "HTTP \(s)"
            case .retryable(let m), .refused(let m): m
            }
        }
    }

    static func classify(_ result: Result<Int, Error>) -> Outcome {
        switch result {
        case .success(let s) where (200..<300).contains(s): return .delivered(s)
        case .success(let s) where s == 408 || s == 429 || s >= 500: return .retryable("HTTP \(s)")
        case .success(let s) where s == 0: return .retryable("no HTTP answer")
        case .success(let s): return .refused("HTTP \(s)")
        case .failure(let e): return .retryable("\(e)")
        }
    }

    /// One attempt, outside the queue: "Send test event". Recorded in the status like any delivery.
    public func sendNow(_ event: AppEvent) -> Outcome {
        let c = currentConfig
        let outcome: Outcome
        do {
            let req = try request(for: event, config: c, secret: try ensureSecret())
            outcome = Self.classify(Result { try transport(req, timeout) })
        } catch {
            outcome = .refused("\(error)")
        }
        record(event, outcome, final: true)
        return outcome
    }

    private func pump() {
        let next: AppEvent? = lock.withLock {
            guard !inFlight, !pending.isEmpty else { return nil }
            inFlight = true
            return pending.removeFirst()
        }
        guard let e = next else { return }
        attempt(e, number: 1)
    }

    private func attempt(_ e: AppEvent, number: Int) {
        let c = currentConfig
        let outcome: Outcome
        if !c.enabled {
            outcome = .refused("webhook turned off")
        } else {
            do {
                let req = try request(for: e, config: c, secret: try ensureSecret())
                outcome = Self.classify(Result { try transport(req, timeout) })
            } catch {
                outcome = .refused("\(error)")
            }
        }
        if case .retryable = outcome, number <= retryDelays.count {
            record(e, outcome, final: false)
            let q = queue
            scheduler(retryDelays[number - 1]) { [self] in q.async { self.attempt(e, number: number + 1) } }
            return
        }
        record(e, outcome, final: true)
        lock.withLock { inFlight = false }
        pump()
    }

    private func record(_ e: AppEvent, _ o: Outcome, final: Bool) {
        lock.withLock {
            state.lastAttemptAt = Date()
            state.lastEventType = e.type
            state.lastEventID = e.id
            switch o {
            case .delivered(let s):
                state.lastHTTPStatus = s; state.lastError = nil; state.lastSuccessAt = Date(); state.delivered += 1
            case .retryable(let m), .refused(let m):
                if m.hasPrefix("HTTP "), let s = Int(m.dropFirst(5)) { state.lastHTTPStatus = s } else { state.lastHTTPStatus = nil }
                state.lastError = m
                if final { state.failed += 1 }
            }
        }
        if case .delivered = o { return }
        if final { AgtLog.shared.info("webhook: \(e.type) \(e.id) not delivered: \(o.message)") }
    }
}

extension WebhookIntegration {
    /// HTTP through `/usr/bin/curl`, like the rest of the daemon (URLSession cannot reach some hosts from a
    /// launchd agent). Redirects are not followed.
    public static let curlTransport: Transport = { req, timeout in
        do {
            return try Curl.request("POST", req.url, headers: req.headers, body: req.body, timeout: timeout).status
        } catch let e as Curl.NetworkError {
            throw TransportError.network(e.message)
        }
    }
}
