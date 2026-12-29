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

/// Outbound webhook: HTTP POST of each matching event, signed, with retries.
///
/// Delivery goes through a `DeliveryQueue`: in order, one event at a time. A failed attempt (network error,
/// timeout, HTTP 408, 429 or 5xx) is retried after 2 s, then 10 s; three attempts in all. Other 4xx answers and
/// redirects are not retried: the receiver refused the event. At most 100 events wait; past that the oldest is
/// dropped and counted.
public final class WebhookIntegration: OutboundIntegration, @unchecked Sendable {
    public typealias Request = OutboundRequest
    public typealias TransportError = OutboundTransportError
    public typealias Transport = OutboundTransport
    public typealias Scheduler = DeliveryScheduler
    public typealias Outcome = DeliveryOutcome

    public let id = "webhook"
    public static let secretAccount = "webhook"
    public var timeout: TimeInterval = 5
    public var userAgent = "AgentCompanion/\(AgtIdentity.version)"

    private let transport: Transport
    private let secrets: SecretStore
    private let loadConfig: @Sendable () -> WebhookConfig
    private let lock = NSLock()
    private var config: WebhookConfig
    private var delivery: DeliveryQueue<AppEvent>!

    public init(load: @escaping @Sendable () -> WebhookConfig, secrets: SecretStore, transport: @escaping Transport,
                scheduler: Scheduler? = nil) {
        self.loadConfig = load
        self.secrets = secrets
        self.transport = transport
        self.config = load()
        self.delivery = DeliveryQueue(name: "webhook", queueLimit: 100, retryDelays: [2, 10], scheduler: scheduler,
                                      identify: { ($0.type, $0.id) },
                                      send: { [weak self] e in self?.attempt(e) ?? .refused("webhook gone") })
    }

    public var queueLimit: Int {
        get { delivery.queueLimit }
        set { delivery.queueLimit = newValue }
    }

    public var retryDelays: [TimeInterval] {
        get { delivery.retryDelays }
        set { delivery.retryDelays = newValue }
    }

    public var currentConfig: WebhookConfig { lock.withLock { config } }
    public var isEnabled: Bool { currentConfig.enabled }

    /// Reread the settings after a change.
    public func reload() { let c = loadConfig(); lock.withLock { config = c } }

    public func status() -> JSONValue { delivery.status.json }

    public var deliveryStatus: DeliveryStatus { delivery.status }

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
        delivery.enqueue(event)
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

    static func classify(_ result: Result<Int, Error>) -> Outcome { DeliveryOutcome.classify(result) }

    /// One attempt, outside the queue: "Send test event". Recorded in the status like any delivery.
    public func sendNow(_ event: AppEvent) -> Outcome { delivery.sendNow(event) }

    /// One attempt with the settings of the moment: a webhook turned off meanwhile refuses what was still waiting.
    private func attempt(_ e: AppEvent) -> Outcome {
        let c = currentConfig
        guard c.enabled || e.type == AppEventType.integrationTest.rawValue else { return .refused("webhook turned off") }
        do {
            let req = try request(for: e, config: c, secret: try ensureSecret())
            return Self.classify(Result { try transport(req, timeout) })
        } catch {
            return .refused("\(error)")
        }
    }
}

extension WebhookIntegration {
    public static let curlTransport: Transport = curlOutboundTransport
}
