import AgtCore
@testable import AgtInterop
import CryptoKit
import Foundation
import Testing

// MARK: Envelope

@Test func envelopeHasSchemaIDTypeAndUTCTimestamp() throws {
    let e = AppEvent(.sessionEnded, data: ["session_id": "s1"], id: "e1", occurredAt: Date(timeIntervalSince1970: 1_764_322_867.5))
    let v = try JSONDecoder().decode(JSONValue.self, from: e.encoded(privacy: .metadata))
    #expect(v["schema"] == .int(1))
    #expect(v["id"] == "e1")
    #expect(v["type"] == "session.ended")
    #expect(v["occurred_at"] == "2025-11-28T09:41:07.500Z")
    #expect(v["privacy"] == "metadata")
    #expect(v["data"]?["session_id"] == "s1")
}

@Test func envelopeBytesAreStable() {
    let e = AppEvent(.quotaReset, data: ["window": "5h", "profile_id": 2], id: "x", occurredAt: Date(timeIntervalSince1970: 0))
    #expect(String(decoding: e.encoded(privacy: .metadata), as: UTF8.self)
        == #"{"data":{"profile_id":2,"window":"5h"},"id":"x","occurred_at":"1970-01-01T00:00:00.000Z","privacy":"metadata","schema":1,"type":"quota.reset"}"#)
}

// MARK: Privacy

@Test func metadataLevelLeavesTitlesOut() {
    let e = AppEvent(.sessionWaitingInput, data: ["session_id": "s1", "project": "api"], titleData: ["title": "Fix the login bug"])
    #expect(e.envelope(privacy: .metadata)["data"]?["title"] == nil)
    #expect(e.envelope(privacy: .metadata)["data"]?["project"] == "api")
    #expect(e.envelope(privacy: .titles)["data"]?["title"] == "Fix the login bug")
    #expect(e.envelope(privacy: .titles)["privacy"] == "titles")
}

@Test func busEventsNeverCarryABody() {
    var t = SessionStateTracker()
    _ = t.update([])
    let evs = t.update([SessionObservation(sessionID: "s", status: "busy", project: "p", title: "secret plan")])
    for e in evs {
        #expect(e.data["title"] == nil)
        #expect(e.data.keys.allSatisfy { ["session_id", "project", "profile", "state", "from", "to", "waiting_for", "since", "last_state", "reason"].contains($0) })
    }
}

// MARK: Patterns

@Test func patterns() {
    #expect(EventPattern.matches("session.ended", "session.*"))
    #expect(!EventPattern.matches("quota.reset", "session.*"))
    #expect(EventPattern.matches("quota.reset", "*"))
    #expect(EventPattern.matches("quota.reset", any: []))
    #expect(EventPattern.matches("quota.reset", any: ["session.*", "quota.reset"]))
    #expect(EventPattern.isValid("session.*"))
    #expect(EventPattern.isValid("task.failed"))
    #expect(!EventPattern.isValid("sesion.*"))
    #expect(!EventPattern.isValid("task.done"))
}

// MARK: Session derivation

func obs(_ id: String, _ status: String?, waiting: String? = nil, since: Int64? = nil) -> SessionObservation {
    SessionObservation(sessionID: id, status: status, waitingFor: waiting, statusSince: since, project: "api", profile: "work")
}

@Test func firstSnapshotIsABaseline() {
    var t = SessionStateTracker()
    #expect(t.update([obs("a", "waiting", waiting: "permission prompt"), obs("b", "busy")]).isEmpty)
    // Still waiting on the next refresh: the wait was already there at start, no event.
    #expect(t.update([obs("a", "waiting", waiting: "permission prompt"), obs("b", "busy")]).isEmpty)
}

@Test func waitingInputFiresOncePerWait() {
    var t = SessionStateTracker()
    _ = t.update([obs("a", "busy")])
    let first = t.update([obs("a", "waiting", waiting: "permission prompt", since: 1000)])
    #expect(first.map(\.type) == ["session.state_changed", "session.waiting_input"])
    #expect(first[0].data["from"] == "working")
    #expect(first[0].data["to"] == "waiting")
    #expect(first[1].data["waiting_for"] == "permission_prompt")
    #expect(first[1].data["project"] == "api")
    #expect(first[1].data["profile"] == "work")
    // Same wait seen again, even re-stamped by a hook: nothing.
    #expect(t.update([obs("a", "waiting", waiting: "permission prompt", since: 1000)]).isEmpty)
    #expect(t.update([obs("a", "waiting", waiting: "permission prompt", since: 61000)]).isEmpty)
    // Another kind of wait, without leaving `waiting`: a new wait.
    let other = t.update([obs("a", "waiting", waiting: "input needed", since: 70000)])
    #expect(other.map(\.type) == ["session.waiting_input"])
    #expect(other[0].data["waiting_for"] == "input_needed")
    // Back to work, then waiting again: a new wait.
    #expect(t.update([obs("a", "busy")]).map(\.type) == ["session.state_changed"])
    #expect(t.update([obs("a", "waiting", waiting: "input needed", since: 90000)]).map(\.type) == ["session.state_changed", "session.waiting_input"])
}

@Test func startedAndEnded() {
    var t = SessionStateTracker()
    _ = t.update([obs("a", "idle")])
    let started = t.update([obs("a", "idle"), obs("b", "busy")])
    #expect(started.map(\.type) == ["session.started"])
    #expect(started[0].data["state"] == "working")
    let ended = t.update([obs("b", "busy")]) { id in id == "a" ? "slept" : "exited" }
    #expect(ended.map(\.type) == ["session.ended"])
    #expect(ended[0].data["session_id"] == "a")
    #expect(ended[0].data["last_state"] == "idle")
    #expect(ended[0].data["reason"] == "slept")
}

@Test func waitKindIsSanitized() {
    #expect(SessionStateTracker.waitKind("sandbox request") == "sandbox_request")
    #expect(SessionStateTracker.waitKind(nil) == "input_needed")
    #expect(SessionStateTracker.waitKind("$(rm)") == "rm")
    #expect(SessionStateTracker.waitKind("!!") == "other")
}

// MARK: Quota derivation

func q(_ u: Double, reset: Int64 = 10 * 3_600_000, window: String = "five_hour") -> QuotaObservation {
    QuotaObservation(profileID: 1, account: "acct-1", window: window, utilization: u, resetsAt: reset)
}

@Test func quotaBaselineThenHighestThresholdOnly() {
    var t = QuotaThresholdTracker()
    #expect(t.update([q(60)]).isEmpty)
    let jump = t.update([q(95)])
    #expect(jump.map(\.type) == ["quota.threshold_crossed"])
    #expect(jump[0].data["threshold"] == .int(90))
    #expect(jump[0].data["window"] == "5h")
    #expect(jump[0].data["percent"] == .double(95))
    #expect(jump[0].data["account_id"] == "acct-1")
    #expect(jump[0].data["profile_id"] == nil)
    // Noise around the same threshold, same cycle: nothing again.
    #expect(t.update([q(89)]).isEmpty)
    #expect(t.update([q(91)]).isEmpty)
    #expect(t.update([q(100)]).first?.data["threshold"] == .int(100))
}

@Test func quotaResetStartsANewCycle() {
    var t = QuotaThresholdTracker()
    _ = t.update([q(80, reset: 10 * 3_600_000)])
    // Drift of a few minutes: same cycle.
    #expect(t.update([q(80, reset: 10 * 3_600_000 + 120_000)]).isEmpty)
    let after = t.update([q(3, reset: 15 * 3_600_000)])
    #expect(after.map(\.type) == ["quota.reset"])
    #expect(after[0].data["percent"] == .double(3))
    let crossed = t.update([q(55, reset: 15 * 3_600_000)])
    #expect(crossed.map { $0.data["threshold"] } == [.int(50)])
}

@Test func twoProfilesOfOneAccountGiveOneEvent() {
    var t = QuotaThresholdTracker()
    func r(_ profile: Int64, _ u: Double, account: String? = "acct-1", reset: Int64 = 10 * 3_600_000) -> QuotaObservation {
        QuotaObservation(profileID: profile, account: account, window: "seven_day", utilization: u, resetsAt: reset)
    }
    _ = t.update([r(1, 40), r(2, 40)])
    let crossed = t.update([r(1, 52), r(2, 52)])
    #expect(crossed.map(\.type) == ["quota.threshold_crossed"])
    #expect(crossed[0].data["account_id"] == "acct-1")
    // The second profile reads it a little later: still nothing.
    #expect(t.update([r(2, 53)]).isEmpty)
    // One reset for the account, and a stale reading from the other profile does not fire a second one.
    #expect(t.update([r(1, 2, reset: 20 * 3_600_000)]).map(\.type) == ["quota.reset"])
    #expect(t.update([r(2, 53)]).isEmpty)
    #expect(t.update([r(2, 3, reset: 20 * 3_600_000)]).isEmpty)
    // A profile whose account is unknown stands for itself.
    _ = t.update([r(3, 40, account: nil)])
    let own = t.update([r(3, 60, account: nil)])
    #expect(own.first?.data["profile_id"] == .int(3))
    #expect(own.first?.data["account_id"] == nil)
}

@Test func quotaWindowNamesArePublic() {
    #expect(QuotaThresholdTracker.publicWindow("five_hour") == "5h")
    #expect(QuotaThresholdTracker.publicWindow("seven_day") == "weekly")
    #expect(QuotaThresholdTracker.publicWindow("seven_day:opus") == "weekly:opus")
}

@Test func customThresholds() {
    var t = QuotaThresholdTracker(thresholds: [25])
    _ = t.update([q(10)])
    #expect(t.update([q(30)]).first?.data["threshold"] == .int(25))
}

// MARK: Signature

@Test func signatureCoversTimestampAndBody() {
    let body = Data(#"{"a":1}"#.utf8)
    let sig = WebhookSignature.sign(body, timestamp: "1700000000", secret: "s3cret")
    let mac = HMAC<SHA256>.authenticationCode(for: Data(#"1700000000.{"a":1}"#.utf8), using: SymmetricKey(data: Data("s3cret".utf8)))
    #expect(sig == "sha256=" + mac.map { String(format: "%02x", $0) }.joined())
    // Another timestamp, another signature: a replay with a new timestamp does not verify.
    #expect(WebhookSignature.sign(body, timestamp: "1700000001", secret: "s3cret") != sig)
    // Known vector, also used in docs/integrations.md.
    #expect(WebhookSignature.sign(Data("hello".utf8), timestamp: "1700000000", secret: "key")
        == "sha256=4d583a269f4f276a3fa80ff31b5a01879a848096983222a17893d198418939aa")
    #expect(WebhookSignature.newSecret().count == 64)
    #expect(WebhookSignature.newSecret() != WebhookSignature.newSecret())
}

// MARK: URL policy

@Test func httpsAnywhere() throws {
    _ = try WebhookURLPolicy.validate("https://hooks.example.com/abc")
    _ = try WebhookURLPolicy.validate("https://10.0.0.8/abc")
}

@Test func httpOnlyForLocalHosts() throws {
    for ok in ["http://homeassistant.local:8123/api/webhook/x", "http://localhost:5678/webhook", "http://127.0.0.1:1880/x",
               "http://10.1.2.3/x", "http://172.16.0.9/x", "http://172.31.255.1/x", "http://169.254.1.1/x",
               "http://" + ["100", "100", "1", "2"].joined(separator: ".") + "/x", "http://nas/x", "http://box.lan/x", "http://box.home.arpa/x", "http://[::1]:8080/x",
               "http://[fd12:3456::1]/x", "http://[fe80::1]/x"] {
        #expect((try? WebhookURLPolicy.validate(ok)) != nil, "\(ok)")
    }
    let lan = "http://192." + "168.1.20:8123/api/webhook/x"
    #expect((try? WebhookURLPolicy.validate(lan)) != nil)
    for bad in ["http://hooks.example.com/x", "http://8.8.8.8/x", "http://172.32.0.1/x", "http://100.128.0.1/x",
                "http://[2001:db8::1]/x", "ftp://localhost/x", "file:///etc/passwd", "not a url", "http://"] {
        #expect((try? WebhookURLPolicy.validate(bad)) == nil, "\(bad)")
    }
}

// MARK: Delivery

/// Never the Keychain in tests: secrets stay in memory.
typealias MemorySecrets = MemorySecretStore

final class FakeTransport: @unchecked Sendable {
    let lock = NSLock()
    var answers: [Result<Int, Error>] = []
    var requests: [WebhookIntegration.Request] = []
    var delays: [TimeInterval] = []

    func transport() -> WebhookIntegration.Transport {
        { [self] req, _ in
            let a: Result<Int, Error> = lock.withLock {
                requests.append(req)
                return answers.isEmpty ? .success(200) : answers.removeFirst()
            }
            return try a.get()
        }
    }

    func scheduler() -> WebhookIntegration.Scheduler {
        { [self] d, work in lock.withLock { delays.append(d) }; work() }
    }
}

struct Boom: Error, CustomStringConvertible { var description: String { "connection refused" } }

func makeHook(_ f: FakeTransport, secrets: MemorySecrets = MemorySecrets(),
              config: WebhookConfig = WebhookConfig(enabled: true, url: "https://hooks.example.com/x", types: [])) -> WebhookIntegration {
    WebhookIntegration(load: { config }, secrets: secrets, transport: f.transport(), scheduler: f.scheduler())
}

/// Waits for the hook's queue: deliveries run there.
func settle(_ h: WebhookIntegration) {
    for _ in 0..<50 {
        if h.deliveryStatus.delivered + h.deliveryStatus.failed > 0, (h.status()["queued"]?.intValue ?? 0) == 0 { Thread.sleep(forTimeInterval: 0.02); return }
        Thread.sleep(forTimeInterval: 0.02)
    }
}

@Test func deliveryHeadersAndSignature() throws {
    let f = FakeTransport()
    let secrets = MemorySecrets()
    let h = makeHook(f, secrets: secrets)
    let e = AppEvent(.quotaReset, data: ["window": "5h"])
    h.receive(e)
    settle(h)
    let req = try #require(f.requests.first)
    #expect(req.headers["Content-Type"] == "application/json")
    #expect(req.headers["X-AgentCompanion-Event"] == "quota.reset")
    #expect(req.headers["X-AgentCompanion-Delivery"] == e.id)
    let ts = try #require(req.headers["X-AgentCompanion-Timestamp"])
    #expect(abs((Int(ts) ?? 0) - Int(Date().timeIntervalSince1970)) < 5)
    let secret = try #require(secrets.secret(for: "webhook"))
    #expect(req.headers["X-AgentCompanion-Signature"] == WebhookSignature.sign(req.body, timestamp: ts, secret: secret))
    #expect(h.deliveryStatus.delivered == 1)
    #expect(h.deliveryStatus.lastHTTPStatus == 200)
}

@Test func retriesThenGivesUp() {
    let f = FakeTransport()
    f.answers = [.failure(Boom()), .success(503), .success(502)]
    let h = makeHook(f)
    h.receive(AppEvent(.taskFailed, data: [:]))
    settle(h)
    #expect(f.requests.count == 3)
    #expect(f.delays == [2, 10])
    #expect(h.deliveryStatus.failed == 1)
    #expect(h.deliveryStatus.delivered == 0)
    #expect(h.deliveryStatus.lastError == "HTTP 502")
}

@Test func retrySucceeds() {
    let f = FakeTransport()
    f.answers = [.success(500), .success(204)]
    let h = makeHook(f)
    h.receive(AppEvent(.taskFailed, data: [:]))
    settle(h)
    #expect(f.requests.count == 2)
    #expect(h.deliveryStatus.delivered == 1)
    #expect(h.deliveryStatus.lastError == nil)
}

@Test func clientErrorsAreNotRetried() {
    let f = FakeTransport()
    f.answers = [.success(404)]
    let h = makeHook(f)
    h.receive(AppEvent(.taskFailed, data: [:]))
    settle(h)
    #expect(f.requests.count == 1)
    #expect(h.deliveryStatus.failed == 1)
    #expect(h.deliveryStatus.lastHTTPStatus == 404)
}

@Test func filterAndDisabledState() {
    let f = FakeTransport()
    let h = makeHook(f, config: WebhookConfig(enabled: true, url: "https://hooks.example.com/x", types: ["quota.*"]))
    h.receive(AppEvent(.sessionEnded, data: [:]))
    h.receive(AppEvent(.quotaReset, data: [:]))
    settle(h)
    #expect(f.requests.map { $0.headers["X-AgentCompanion-Event"] } == ["quota.reset"])

    let off = FakeTransport()
    let h2 = makeHook(off, config: WebhookConfig(enabled: false, url: "https://hooks.example.com/x"))
    h2.receive(AppEvent(.quotaReset, data: [:]))
    Thread.sleep(forTimeInterval: 0.1)
    #expect(off.requests.isEmpty)
}

@Test func privacyLevelAppliesToTheBody() throws {
    let f = FakeTransport()
    let h = makeHook(f, config: WebhookConfig(enabled: true, url: "https://hooks.example.com/x", types: [], privacy: .metadata))
    h.receive(AppEvent(.sessionEnded, data: ["session_id": "s"], titleData: ["title": "Private title"]))
    settle(h)
    let body = String(decoding: try #require(f.requests.first).body, as: UTF8.self)
    #expect(!body.contains("Private title"))
}

@Test func boundedQueueDropsOldest() {
    let f = FakeTransport()
    let gate = DispatchSemaphore(value: 0)
    let slow: WebhookIntegration.Transport = { _, _ in gate.wait(); return 200 }
    let h = WebhookIntegration(load: { WebhookConfig(enabled: true, url: "https://hooks.example.com/x", types: []) },
                               secrets: MemorySecrets(), transport: slow, scheduler: f.scheduler())
    h.queueLimit = 3
    for i in 0..<10 { h.receive(AppEvent(.taskFailed, data: ["n": .int(Int64(i))])) }
    Thread.sleep(forTimeInterval: 0.2)
    #expect(h.deliveryStatus.dropped >= 6)
    for _ in 0..<10 { gate.signal() }
}

@Test func refusedURLIsReportedNotSent() {
    let f = FakeTransport()
    let h = makeHook(f, config: WebhookConfig(enabled: true, url: "http://hooks.example.com/x", types: []))
    let o = h.sendNow(AppEvent(.integrationTest, data: [:]))
    if case .refused = o {} else { Issue.record("expected refusal, got \(o)") }
    #expect(f.requests.isEmpty)
    #expect(h.deliveryStatus.lastError?.contains("https") == true)
}

@Test func secretIsCreatedOnceAndRotates() throws {
    let s = MemorySecrets()
    let h = makeHook(FakeTransport(), secrets: s)
    let a = try h.ensureSecret()
    #expect(try h.ensureSecret() == a)
    let b = try h.rotateSecret()
    #expect(a != b)
    #expect(s.secret(for: "webhook") == b)
}

// MARK: Hub

@Test func hubFansOutAndKeepsRecent() {
    let hub = EventHub(recentLimit: 2)
    let lock = NSLock()
    nonisolated(unsafe) var got: [String] = []
    hub.subscribe { e in lock.withLock { got.append(e.type) } }
    hub.publish([AppEvent(.sessionStarted, data: [:]), AppEvent(.sessionEnded, data: [:]), AppEvent(.quotaReset, data: [:])])
    hub.drain()
    #expect(lock.withLock { got } == ["session.started", "session.ended", "quota.reset"])
    #expect(hub.recent().map(\.type) == ["session.ended", "quota.reset"])
    #expect(hub.recent(["session.*"]).map(\.type) == ["session.ended"])
}

@Test func configDecodesWithDefaults() throws {
    let c = try JSONDecoder().decode(WebhookConfig.self, from: Data(#"{"url":"https://x.example.com"}"#.utf8))
    #expect(!c.enabled)
    #expect(c.types == WebhookConfig.defaultTypes)
    #expect(c.privacy == .metadata)
}

// MARK: End to end (opt-in)

/// Real `curl` transport against a local receiver that checks the signature. Run with
/// `AGT_WEBHOOK_E2E_URL=http://127.0.0.1:<port>` and `AGT_WEBHOOK_E2E_SECRET=<secret>`; the receiver answers
/// 503 once on `/flaky`, then 204, and 204 on any other path.
@Test(.enabled(if: ProcessInfo.processInfo.environment["AGT_WEBHOOK_E2E_URL"] != nil))
func webhookEndToEndWithCurl() throws {
    let env = ProcessInfo.processInfo.environment
    let base = try #require(env["AGT_WEBHOOK_E2E_URL"])
    let secrets = MemorySecrets()
    try secrets.setSecret(try #require(env["AGT_WEBHOOK_E2E_SECRET"]), for: "webhook")
    let f = FakeTransport()
    for path in ["/hook", "/flaky"] {
        let h = WebhookIntegration(load: { WebhookConfig(enabled: true, url: base + path, types: [], privacy: .titles) },
                                   secrets: secrets, transport: WebhookIntegration.curlTransport, scheduler: f.scheduler())
        h.receive(AppEvent(.sessionWaitingInput, data: ["session_id": "e2e", "waiting_for": "permission_prompt"], titleData: ["title": "E2E"]))
        for _ in 0..<100 where h.deliveryStatus.delivered + h.deliveryStatus.failed == 0 { Thread.sleep(forTimeInterval: 0.05) }
        #expect(h.deliveryStatus.delivered == 1, "\(path): \(h.status())")
        #expect(h.deliveryStatus.lastHTTPStatus == 204)
        let test = h.sendNow(AppEvent(.integrationTest, data: ["message": "hello"]))
        #expect(test == .delivered(204))
    }
    // Wrong secret: the receiver answers 401, not retried.
    let bad = MemorySecrets()
    try bad.setSecret("wrong", for: "webhook")
    let h = WebhookIntegration(load: { WebhookConfig(enabled: true, url: base + "/hook", types: []) },
                               secrets: bad, transport: WebhookIntegration.curlTransport, scheduler: f.scheduler())
    #expect(h.sendNow(AppEvent(.integrationTest, data: [:])) == .refused("HTTP 401"))
    // Nothing listens there: a network error, retried, then given up.
    let down = WebhookIntegration(load: { WebhookConfig(enabled: true, url: "http://127.0.0.1:9/x", types: []) },
                                  secrets: secrets, transport: WebhookIntegration.curlTransport, scheduler: f.scheduler())
    if case .retryable = down.sendNow(AppEvent(.integrationTest, data: [:])) {} else { Issue.record("expected a network error") }
}
