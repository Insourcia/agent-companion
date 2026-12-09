import AgtCore
import Foundation

/// Families of the notifications the app shows on the Mac, as the ntfy settings offer them.
public enum NotificationCategory: String, CaseIterable, Sendable, Codable {
    /// Quota alerts, and an account available again after its limit reset.
    case quota
    /// A session waits for an answer or a permission, or finished its turn.
    case attention
    /// A session woken up, resumed after a usage limit, or ready to resume.
    case resume
    /// Messages received on the bus, and auto-replies.
    case messages
    /// Team space: joined team, registry, kit versions.
    case team

    /// Sent unless the user unticks them: what someone away from the Mac most wants to know.
    public static let defaults: [NotificationCategory] = [.quota, .attention, .resume]

    /// ntfy priority, 1 to 5: a session blocked on the user is the only one worth more than the default.
    public var priority: Int { self == .attention ? 4 : 3 }

    /// ntfy tags: emoji short codes, shown before the title.
    public var tag: String {
        switch self {
        case .quota: "hourglass_flowing_sand"
        case .attention: "raising_hand"
        case .resume: "arrow_forward"
        case .messages: "speech_balloon"
        case .team: "busts_in_silhouette"
        }
    }

    /// The only text sent at the `category` detail level.
    public var genericTitle: String {
        switch self {
        case .quota: L("Agent Companion: quota update")
        case .attention: L("Agent Companion: a session needs you")
        case .resume: L("Agent Companion: a session resumed")
        case .messages: L("Agent Companion: new message")
        case .team: L("Agent Companion: team update")
        }
    }
}

/// How much of a notification leaves the Mac.
public enum NtfyDetail: String, CaseIterable, Sendable, Codable {
    /// Title and text as shown on the Mac: session titles, account labels, message excerpts.
    case full
    /// One generic line per category, nothing else.
    case category
}

/// ntfy settings, stored as one JSON object in the `settings` table (`integrations.ntfy`). The access token, when
/// the server asks for one, lives in the Keychain.
public struct NtfyConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// Topic URL, as the ntfy app shows it: `https://ntfy.sh/<topic>` or `https://<own server>/<topic>`.
    public var url: String
    public var categories: [NotificationCategory]
    public var detail: NtfyDetail

    public init(enabled: Bool = false, url: String = "", categories: [NotificationCategory] = NotificationCategory.defaults,
                detail: NtfyDetail = .full) {
        self.enabled = enabled; self.url = url; self.categories = categories; self.detail = detail
    }

    enum CodingKeys: String, CodingKey { case enabled, url, categories, detail }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        // Categories a later version added and this one does not know are skipped, not a reason to lose the rest.
        categories = ((try? c.decode([String].self, forKey: .categories)) ?? nil)
            .map { $0.compactMap(NotificationCategory.init(rawValue:)) } ?? NotificationCategory.defaults
        detail = (try? c.decode(NtfyDetail.self, forKey: .detail)) ?? .full
    }
}

/// A notification of the Mac, as it is mirrored to the phone.
public struct PhoneNotification: Sendable, Equatable {
    public var category: NotificationCategory
    public var title: String
    public var body: String
    public var id: String

    public init(_ category: NotificationCategory, title: String, body: String, id: String = UUID().uuidString.lowercased()) {
        self.category = category; self.title = title; self.body = body; self.id = id
    }
}

/// Topic URLs and message bodies, as ntfy's JSON publishing expects them (POST of `{topic, title, message, …}` to
/// the server root: no header to encode, so accents and emoji in titles go through as they are).
public enum NtfyMessage {
    public struct Target: Sendable, Equatable {
        /// Where to POST: the server root, with its path prefix when ntfy is served under one.
        public var endpoint: URL
        public var topic: String
    }

    /// ntfy topic names: letters, digits, `_` and `-`, at most 64.
    public static func isValidTopic(_ t: String) -> Bool {
        (1...64).contains(t.count) && t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// Same scheme rule as the webhook (https anywhere, http on the local network); the last path component is the
    /// topic.
    public static func target(_ raw: String) throws -> Target {
        let u = try WebhookURLPolicy.validate(raw)
        guard u.query == nil, u.fragment == nil else { throw WebhookURLPolicy.Refusal(message: "the topic URL takes no query or fragment") }
        let parts = u.path.split(separator: "/").map(String.init)
        guard let topic = parts.last, isValidTopic(topic) else {
            throw WebhookURLPolicy.Refusal(message: "the URL must end with a topic name (letters, digits, _ and -): https://ntfy.sh/<topic>")
        }
        var c = URLComponents(url: u, resolvingAgainstBaseURL: false)!
        c.path = "/" + parts.dropLast().map { $0 + "/" }.joined()
        guard let endpoint = c.url else { throw WebhookURLPolicy.Refusal(message: "invalid URL") }
        return Target(endpoint: endpoint, topic: topic)
    }

    /// A topic name nobody guesses: on ntfy.sh, anyone who knows a topic's name can read it.
    public static func randomTopic() -> String {
        var g = SystemRandomNumberGenerator()
        let alphabet = Array("abcdefghijkmnopqrstuvwxyz23456789")
        return "agco-" + String((0..<20).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &g)] })
    }

    /// ntfy caps a message at 4 KB; the Mac's notifications are far shorter, this only keeps a runaway text out.
    static let bodyLimit = 1000

    public static func body(_ n: PhoneNotification, topic: String, detail: NtfyDetail) -> Data {
        var o: [String: JSONValue] = [
            "topic": .string(topic),
            "priority": .int(Int64(n.category.priority)),
            "tags": .array([.string(n.category.tag)]),
        ]
        switch detail {
        case .full:
            o["title"] = .string(n.title)
            let text = n.body.trimmingCharacters(in: .whitespacesAndNewlines)
            // ntfy shows "triggered" for an empty message: repeat the title instead.
            o["message"] = .string(text.isEmpty ? n.title : String(text.prefix(bodyLimit)))
        case .category:
            o["message"] = .string(n.category.genericTitle)
        }
        return (try? JSONEncoder.agtLine.encode(JSONValue.object(o))) ?? Data()
    }
}

/// Mirrors the Mac's notifications to an ntfy topic, for the phone. Same delivery rules as the webhook
/// (`DeliveryQueue`): in order, retried after 5 s then 30 s on a network error or a 5xx, at most 50 waiting.
public final class NtfyChannel: @unchecked Sendable {
    public static let tokenAccount = "ntfy"
    public var timeout: TimeInterval = 10
    public var userAgent = "AgentCompanion/\(AgtIdentity.version)"

    private let transport: OutboundTransport
    private let secrets: SecretStore
    private let loadConfig: @Sendable () -> NtfyConfig
    private let lock = NSLock()
    private var config: NtfyConfig
    private var delivery: DeliveryQueue<PhoneNotification>!

    public init(load: @escaping @Sendable () -> NtfyConfig, secrets: SecretStore, transport: @escaping OutboundTransport,
                scheduler: DeliveryScheduler? = nil) {
        self.loadConfig = load
        self.secrets = secrets
        self.transport = transport
        self.config = load()
        self.delivery = DeliveryQueue(name: "ntfy", queueLimit: 50, retryDelays: [5, 30], scheduler: scheduler,
                                      identify: { ($0.category.rawValue, $0.id) },
                                      send: { [weak self] n in self?.attempt(n, test: false) ?? .refused("ntfy gone") })
    }

    public var currentConfig: NtfyConfig { lock.withLock { config } }
    public func reload() { let c = loadConfig(); lock.withLock { config = c } }
    public var deliveryStatus: DeliveryStatus { delivery.status }
    public func status() -> JSONValue { delivery.status.json }

    public var hasToken: Bool { !(secrets.secret(for: Self.tokenAccount) ?? "").isEmpty }

    /// Empty or nil removes the token.
    public func setToken(_ token: String?) throws {
        let t = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        try secrets.setSecret(t?.isEmpty == false ? t : nil, for: Self.tokenAccount)
    }

    /// Called for every notification the Mac shows; keeps those of the chosen categories.
    public func post(_ n: PhoneNotification) {
        let c = currentConfig
        guard c.enabled, c.categories.contains(n.category), !c.url.isEmpty else { return }
        delivery.enqueue(n)
    }

    /// "Send test", even while the channel is off, so the topic can be checked before turning it on.
    public func sendTest() -> DeliveryOutcome {
        let n = PhoneNotification(.attention, title: L("Agent Companion test"),
                                  body: L("Notifications from this Mac will arrive here."))
        return delivery.sendNow(n) { self.attempt($0, test: true) }
    }

    public func request(for n: PhoneNotification, config c: NtfyConfig, token: String?) throws -> OutboundRequest {
        let t = try NtfyMessage.target(c.url)
        var headers = ["Content-Type": "application/json", "User-Agent": userAgent]
        if let token, !token.isEmpty { headers["Authorization"] = "Bearer \(token)" }
        return OutboundRequest(url: t.endpoint, headers: headers, body: NtfyMessage.body(n, topic: t.topic, detail: c.detail))
    }

    private func attempt(_ n: PhoneNotification, test: Bool) -> DeliveryOutcome {
        let c = currentConfig
        guard c.enabled || test else { return .refused("ntfy turned off") }
        do {
            let req = try request(for: n, config: c, token: secrets.secret(for: Self.tokenAccount))
            return DeliveryOutcome.classify(Result { try transport(req, timeout) })
        } catch {
            return .refused("\(error)")
        }
    }
}
