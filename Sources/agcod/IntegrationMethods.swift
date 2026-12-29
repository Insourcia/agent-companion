import AgtBus
import AgtCore
import AgtInterop
import AgtLLM
import AgtLive
import AgtQuota
import Foundation
import GRDB

/// Public events (`AppEvent`) and outbound integrations: the hub, where events come from, the webhook, and the
/// `events.*` and `integrations.webhook.*` socket methods. Spec: `docs/integrations.md`.
extension Services {
    nonisolated(unsafe) static var events: EventHub!
    nonisolated(unsafe) static var integrations: IntegrationRegistry!
    nonisolated(unsafe) static var webhook: WebhookIntegration!
    nonisolated(unsafe) static var ntfy: NtfyChannel!
    nonisolated(unsafe) static var sessionTracker = LockedTracker(SessionStateTracker())
    nonisolated(unsafe) static var quotaTracker = LockedTracker(QuotaThresholdTracker())

    static let webhookKey = "integrations.webhook"
    static let ntfyKey = "integrations.ntfy"
    static let thresholdsKey = "events.quota_thresholds"

    /// Keychain service of integration secrets. `AGT_INTEGRATIONS_KEYCHAIN_SERVICE` replaces it (isolated runs).
    static var integrationsKeychainService: String {
        ProcessInfo.processInfo.environment["AGT_INTEGRATIONS_KEYCHAIN_SERVICE"] ?? AgtIdentity.keychainService("integrations")
    }

    /// The Keychain, or memory only with `AGT_INTEGRATIONS_SECRETS=memory`: a daemon run in a throwaway home folder
    /// has no login keychain, and writing to it would make macOS offer to reset the user's keychains.
    static func integrationSecrets() -> SecretStore {
        if ProcessInfo.processInfo.environment["AGT_INTEGRATIONS_SECRETS"] == "memory" { return MemorySecretStore() }
        return KeychainSecrets(store: KeyStore(service: integrationsKeychainService))
    }

    /// Created first, so that every other service can publish into it.
    static func startEvents(_ d: Daemon) {
        let hub = EventHub()
        events = hub
        hub.subscribe { e in d.server.broadcast(e) }
        let registry = IntegrationRegistry(hub: hub)
        integrations = registry
        let hook = WebhookIntegration(load: { d.setting(webhookKey, as: WebhookConfig.self) ?? WebhookConfig() },
                                      secrets: integrationSecrets(), transport: WebhookIntegration.curlTransport)
        webhook = hook
        registry.register(hook)
        registerEventMethods(d, hub)
        registerWebhookMethods(d, hook)
        let phone = NtfyChannel(load: { d.setting(ntfyKey, as: NtfyConfig.self) ?? NtfyConfig() },
                                secrets: integrationSecrets(), transport: curlOutboundTransport)
        ntfy = phone
        registerNtfyMethods(d, phone)
    }

    /// Every notification shown on the Mac also goes here: the ntfy channel keeps those of the categories the user
    /// picked, if it is on. Called whether or not the app is there to show it: the phone matters most when the Mac
    /// is unattended.
    ///
    /// Held back while someone is at the Mac (`AgtPaths.presenceFile`, kept by the app): the same rule as Claude
    /// Code's own phone notifications, so the phone only buzzes once you have walked away.
    static func mirrorToPhone(_ category: NotificationCategory, title: String, body: String) {
        if FileManager.default.fileExists(atPath: AgtPaths().presenceFile.path) { return }
        ntfy?.post(PhoneNotification(category, title: title, body: body))
    }

    /// Hooks the event sources once the services exist.
    static func wireEventSources(_ d: Daemon) {
        if let live = Services.live {
            live.onSnapshot = { sessions in
                publishSessions(d, sessions)
                awake.update(sessions, enabled: awakeEnabled(d))
                checkouts.update(d, live: sessions.map(\.entry.sessionId))
            }
        }
        if let quota = Services.quota {
            quota.onReading = { profile, windows in
                publishQuota(d, profile: profile, windows)
                peerQuotas?.readingChanged()
            }
        }
        if let llm = Services.llm {
            llm.onFailure = { job, provider in
                var data: [String: JSONValue] = ["task": .string(publicTaskKind(job.type))]
                if let provider { data["provider"] = .string(publicProvider(provider)) }
                if job.sessions.count == 1 { data["session_id"] = .string(job.sessions[0]) }
                data["trigger"] = .string(job.trigger == "background" ? "background" : "user")
                events?.publish(AppEvent(.taskFailed, data: data))
            }
        }
    }

    // MARK: Sources

    static func publishSessions(_ d: Daemon, _ live: [LiveSession]) {
        let (labels, forks) = (try? d.db.read { db -> ([Int64: String], Set<String>) in
            let rows = try Row.fetchAll(db, sql: "SELECT id, label, config_dir FROM profiles")
            var l: [Int64: String] = [:]
            for r in rows {
                let label: String? = r["label"], dir: String = r["config_dir"]
                l[r["id"]] = label ?? (dir as NSString).lastPathComponent
            }
            return (l, Set(try String.fetchAll(db, sql: "SELECT fork_id FROM ask_forks")))
        }) ?? ([:], [])
        let obs = live.filter { !forks.contains($0.entry.sessionId) }.map { s in
            SessionObservation(sessionID: s.entry.sessionId, status: s.entry.status, waitingFor: s.entry.waitingFor,
                               statusSince: s.entry.statusUpdatedAt,
                               project: s.entry.cwd.map { (normalizeCwd($0) as NSString).lastPathComponent },
                               profile: labels[s.profileID])
        }
        var out = sessionTracker.with { t in
            t.update(obs) { id in
                ((try? d.db.read { try Int.fetchOne($0, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) }) ?? nil) != nil
                    ? "slept" : "exited"
            }
        }
        guard !out.isEmpty else { return }
        for i in out.indices {
            guard let id = out[i].data["session_id"]?.stringValue, let t = sessionTitle(d, id) else { continue }
            out[i].titleData["title"] = .string(t)
        }
        events?.publish(out)
    }

    /// Session title for the `titles` level: the name set in Claude Code or in the app, or the generated title.
    /// Never the first prompt, which the app shows when a session has no title.
    static func sessionTitle(_ d: Daemon, _ id: String) -> String? {
        try? d.db.read { db in
            try String.fetchOne(db, sql: """
                SELECT COALESCE(
                  NULLIF((SELECT user_value FROM text_fields WHERE session_id=s.id AND field='title'), ''),
                  NULLIF(s.cc_custom_title, ''), NULLIF(s.cc_ai_title, ''),
                  NULLIF((SELECT generated_value FROM text_fields WHERE session_id=s.id AND field='title'), ''))
                FROM sessions s WHERE s.id=?
                """, arguments: [id])
        }
    }

    static func publishQuota(_ d: Daemon, profile: Int64, _ windows: [QuotaWindow]) {
        let account = quotaProfiles(d).first { $0.id == profile }?.accountUUID
        let thresholds = (d.setting(thresholdsKey, as: [Double].self)).flatMap { $0.isEmpty ? nil : $0 } ?? QuotaThresholdTracker.defaultThresholds
        let obs = windows.map { QuotaObservation(profileID: profile, account: account, window: $0.window, utilization: $0.utilization, resetsAt: $0.resetsAt) }
        let out = quotaTracker.with { t in
            t.thresholds = thresholds
            return t.update(obs)
        }
        events?.publish(out)
    }

    /// Called by the bus for each new message addressed to this Mac. The body is never part of the event.
    static func publishBusMessage(_ c: BusConfig, thread: String, _ env: BusEnvelope, room: Bool) {
        events?.publish(AppEvent(.busMessageReceived, data: [
            "bus": .string(c.name), "thread_id": .string(thread), "sender": .string(env.senderName),
            "kind": .string(room ? "room" : "direct"),
        ]))
    }

    static func publicTaskKind(_ t: TaskType) -> String {
        switch t {
        case .title: "title"
        case .journal: "journal"
        case .retrospective: "retrospective"
        case .report: "report"
        case .cleanup: "cleanup"
        case .duplicates: "duplicates"
        case .export: "export_draft"
        case .search: "search"
        }
    }

    static func publicProvider(_ raw: String) -> String {
        switch ProviderKind(rawValue: raw) {
        case .openrouter: "openrouter"
        case .claudeCLI: "claude_cli"
        case .anthropic: "anthropic"
        case .openaiCompat: "openai_compatible"
        case nil: "other"
        }
    }

    // MARK: Socket methods

    static func registerEventMethods(_ d: Daemon, _ hub: EventHub) {
        d.server.register("events.types") { _ in
            .array(AppEventType.allCases.map { .string($0.rawValue) })
        }
        d.server.register("events.recent") { p in
            let patterns = p?["types"]?.stringArray ?? []
            let privacy = p?["privacy"]?.stringValue.flatMap(PrivacyLevel.init(rawValue:)) ?? .metadata
            let limit = p?["limit"]?.intValue.map(Int.init)
            return .array(hub.recent(patterns, limit: limit).map { $0.envelope(privacy: privacy) })
        }
    }

    static func webhookConfigJSON(_ d: Daemon, _ hook: WebhookIntegration) -> JSONValue {
        let c = hook.currentConfig
        let thresholds = d.setting(thresholdsKey, as: [Double].self) ?? QuotaThresholdTracker.defaultThresholds
        return [
            "enabled": .bool(c.enabled), "url": .string(c.url), "types": .array(c.types.map(JSONValue.string)),
            "privacy": .string(c.privacy.rawValue),
            "has_secret": .bool(hook.hasSecret),
            "quota_thresholds": .array(thresholds.map { .int(Int64($0)) }),
            "available_types": .array(AppEventType.selectable.map { .string($0.rawValue) }),
            "privacy_levels": .array(PrivacyLevel.allCases.map { .string($0.rawValue) }),
            "status": hook.status(),
        ]
    }

    static func saveSetting(_ d: Daemon, _ key: String, _ value: some Encodable) throws {
        let data = try JSONEncoder.agtLine.encode(value)
        try d.db.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [key, String(decoding: data, as: UTF8.self)])
        }
        d.server.notifyChanged(["settings"])
    }

    static func registerWebhookMethods(_ d: Daemon, _ hook: WebhookIntegration) {
        let s = d.server
        s.register("integrations.webhook.get") { _ in webhookConfigJSON(d, hook) }
        s.register("integrations.webhook.status") { _ in hook.status() }
        s.register("integrations.webhook.set") { p in
            var c = hook.currentConfig
            if let u = p?["url"]?.stringValue {
                let trimmed = u.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    do { _ = try WebhookURLPolicy.validate(trimmed) } catch { throw AgtError.invalid("\(error)") }
                }
                c.url = trimmed
            }
            if let t = p?["types"]?.arrayValue {
                let types = t.compactMap(\.stringValue)
                if let bad = types.first(where: { !EventPattern.isValid($0) }) { throw AgtError.invalid("unknown event type or pattern: \(bad)") }
                c.types = types
            }
            if let pr = p?["privacy"]?.stringValue {
                guard let level = PrivacyLevel(rawValue: pr) else { throw AgtError.invalid("privacy: metadata or titles") }
                c.privacy = level
            }
            if let on = p?["enabled"]?.boolValue { c.enabled = on }
            if c.enabled {
                guard !c.url.isEmpty else { throw AgtError.invalid("a URL is needed to turn the webhook on") }
                do { _ = try hook.ensureSecret() } catch { throw AgtError.refused("keychain: \(error)") }
            }
            if let th = p?["quota_thresholds"]?.arrayValue {
                let values = th.compactMap(\.doubleValue)
                guard !values.isEmpty, values.allSatisfy({ $0 > 0 && $0 <= 100 }) else { throw AgtError.invalid("quota thresholds: numbers between 1 and 100") }
                try saveSetting(d, thresholdsKey, Array(Set(values)).sorted())
            }
            try saveSetting(d, webhookKey, c)
            hook.reload()
            AgtLog.shared.info("webhook: \(c.enabled ? "on" : "off"), \(c.types.count) types, privacy \(c.privacy.rawValue)")
            return webhookConfigJSON(d, hook)
        }
        s.register("integrations.webhook.secret") { p in
            do {
                let secret = p?["rotate"]?.boolValue == true ? try hook.rotateSecret() : try hook.ensureSecret()
                return ["secret": .string(secret)]
            } catch { throw AgtError.refused("keychain: \(error)") }
        }
        s.register("integrations.webhook.test") { _ in
            guard !hook.currentConfig.url.isEmpty else { throw AgtError.invalid("no webhook URL set") }
            let e = AppEvent(.integrationTest, data: ["message": "Test event from Agent Companion"])
            let o = hook.sendNow(e)
            var r: [String: JSONValue] = ["event_id": .string(e.id), "detail": .string(o.message), "status": hook.status()]
            if case .delivered = o { r["ok"] = true } else { r["ok"] = false }
            return .object(r)
        }
    }
}

/// Integration secrets in the Keychain, through the same `security` tool as the LLM and Notion keys.
struct KeychainSecrets: SecretStore {
    let store: KeyStore
    func secret(for account: String) -> String? { store.key(for: account) }
    func setSecret(_ value: String?, for account: String) throws {
        do {
            if let value, !value.isEmpty { try store.setKey(value, for: account) } else { try store.deleteKey(for: account) }
        } catch let f as LLMFailure { throw AgtError.refused(f.message) }
    }
}

/// A tracker behind a lock: the live refresh and the quota poll run on their own queues.
final class LockedTracker<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    func with<R>(_ f: (inout T) -> R) -> R { lock.withLock { f(&value) } }
}

// MARK: ntfy

extension Services {
    static func ntfyConfigJSON(_ phone: NtfyChannel) -> JSONValue {
        let c = phone.currentConfig
        return [
            "enabled": .bool(c.enabled), "url": .string(c.url),
            "categories": .array(c.categories.map { .string($0.rawValue) }),
            "detail": .string(c.detail.rawValue),
            "has_token": .bool(phone.hasToken),
            "available_categories": .array(NotificationCategory.allCases.map { .string($0.rawValue) }),
            "suggested_topic": .string(NtfyMessage.randomTopic()),
            "status": phone.status(),
        ]
    }

    static func registerNtfyMethods(_ d: Daemon, _ phone: NtfyChannel) {
        let s = d.server
        s.register("integrations.ntfy.get") { _ in ntfyConfigJSON(phone) }
        s.register("integrations.ntfy.set") { p in
            var c = phone.currentConfig
            if let u = p?["url"]?.stringValue {
                let trimmed = u.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    do { _ = try NtfyMessage.target(trimmed) } catch { throw AgtError.invalid("\(error)") }
                }
                c.url = trimmed
            }
            if let raw = p?["categories"]?.arrayValue {
                let names = raw.compactMap(\.stringValue)
                if let bad = names.first(where: { NotificationCategory(rawValue: $0) == nil }) {
                    throw AgtError.invalid("unknown category: \(bad) (\(NotificationCategory.allCases.map(\.rawValue).joined(separator: ", ")))")
                }
                c.categories = NotificationCategory.allCases.filter { names.contains($0.rawValue) }
            }
            if let raw = p?["detail"]?.stringValue {
                guard let level = NtfyDetail(rawValue: raw) else { throw AgtError.invalid("detail: full or category") }
                c.detail = level
            }
            if let on = p?["enabled"]?.boolValue { c.enabled = on }
            if c.enabled, c.url.isEmpty { throw AgtError.invalid("a topic URL is needed to turn ntfy on") }
            if let t = p?["token"]?.stringValue {
                do { try phone.setToken(t) } catch { throw AgtError.refused("keychain: \(error)") }
            }
            try saveSetting(d, ntfyKey, c)
            phone.reload()
            AgtLog.shared.info("ntfy: \(c.enabled ? "on" : "off"), \(c.categories.map(\.rawValue).joined(separator: ",")), detail \(c.detail.rawValue)")
            return ntfyConfigJSON(phone)
        }
        s.register("integrations.ntfy.test") { _ in
            guard !phone.currentConfig.url.isEmpty else { throw AgtError.invalid("no ntfy topic URL set") }
            let o = phone.sendTest()
            var r: [String: JSONValue] = ["detail": .string(o.message), "status": phone.status()]
            if case .delivered = o { r["ok"] = true } else { r["ok"] = false }
            return .object(r)
        }
    }
}
