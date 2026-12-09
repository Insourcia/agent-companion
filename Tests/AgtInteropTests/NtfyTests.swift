import AgtCore
@testable import AgtInterop
import Foundation
import Testing

private func json(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }

@Test func ntfyTargetSplitsServerAndTopic() throws {
    let t = try NtfyMessage.target("https://ntfy.sh/agco-abc_123")
    #expect(t.endpoint.absoluteString == "https://ntfy.sh/")
    #expect(t.topic == "agco-abc_123")
    let own = try NtfyMessage.target("https://example.com/ntfy/alerts/")
    #expect(own.endpoint.absoluteString == "https://example.com/ntfy/")
    #expect(own.topic == "alerts")
    #expect((try? NtfyMessage.target("http://ntfy.lan:8080/mac")) != nil)
}

@Test func ntfyTargetRefusals() {
    for bad in ["https://ntfy.sh", "https://ntfy.sh/", "http://ntfy.sh/topic", "https://ntfy.sh/a.b",
                "https://ntfy.sh/topic?x=1", "ftp://ntfy.sh/topic", "https://ntfy.sh/" + String(repeating: "a", count: 65)] {
        #expect((try? NtfyMessage.target(bad)) == nil, "\(bad)")
    }
}

@Test func ntfyRandomTopicIsValidAndUnique() {
    let a = NtfyMessage.randomTopic(), b = NtfyMessage.randomTopic()
    #expect(NtfyMessage.isValidTopic(a))
    #expect(a.count >= 20)
    #expect(a != b)
}

@Test func ntfyBodyFollowsTheDetailLevel() {
    let n = PhoneNotification(.attention, title: "Waiting for you: refonte", body: "Permission to run git push")
    let full = json(NtfyMessage.body(n, topic: "t", detail: .full))
    #expect(full["topic"] as? String == "t")
    #expect(full["title"] as? String == "Waiting for you: refonte")
    #expect(full["message"] as? String == "Permission to run git push")
    #expect(full["priority"] as? Int == 4)
    #expect(full["tags"] as? [String] == ["raising_hand"])

    let generic = json(NtfyMessage.body(n, topic: "t", detail: .category))
    #expect(generic["title"] == nil)
    #expect(generic["message"] as? String == NotificationCategory.attention.genericTitle)
    let raw = String(decoding: NtfyMessage.body(n, topic: "t", detail: .category), as: UTF8.self)
    #expect(!raw.contains("refonte") && !raw.contains("git push"))

    let empty = json(NtfyMessage.body(PhoneNotification(.quota, title: "Account perso is available again", body: " "), topic: "t", detail: .full))
    #expect(empty["message"] as? String == "Account perso is available again")
    #expect(empty["priority"] as? Int == 3)
}

@Test func ntfyConfigDecodesMissingAndUnknownFields() throws {
    let blank = try JSONDecoder().decode(NtfyConfig.self, from: Data("{}".utf8))
    #expect(blank == NtfyConfig())
    #expect(blank.categories == NotificationCategory.defaults)
    let later = try JSONDecoder().decode(NtfyConfig.self, from: Data(#"{"enabled":true,"url":"https://ntfy.sh/x","categories":["team","future"],"detail":"category"}"#.utf8))
    #expect(later.enabled && later.categories == [.team] && later.detail == .category)
}

private func makeChannel(_ f: FakeTransport, secrets: MemorySecrets = MemorySecrets(),
                         config: NtfyConfig = NtfyConfig(enabled: true, url: "https://ntfy.sh/agco-test")) -> NtfyChannel {
    NtfyChannel(load: { config }, secrets: secrets, transport: f.transport(), scheduler: f.scheduler())
}

private func settle(_ c: NtfyChannel) {
    for _ in 0..<50 {
        let s = c.deliveryStatus
        if s.delivered + s.failed > 0, s.queued == 0 { Thread.sleep(forTimeInterval: 0.02); return }
        Thread.sleep(forTimeInterval: 0.02)
    }
}

@Test func ntfyPostsOnlyChosenCategories() throws {
    let f = FakeTransport()
    let c = makeChannel(f)
    c.post(PhoneNotification(.team, title: "Team kit", body: "v3"))
    c.post(PhoneNotification(.quota, title: "Account perso is available again", body: "Limit reset at Wed 19:40."))
    settle(c)
    #expect(f.requests.count == 1)
    let req = try #require(f.requests.first)
    #expect(req.url.absoluteString == "https://ntfy.sh/")
    #expect(req.headers["Content-Type"] == "application/json")
    #expect(req.headers["Authorization"] == nil)
    #expect(json(req.body)["title"] as? String == "Account perso is available again")
}

@Test func ntfySendsTheStoredToken() throws {
    let f = FakeTransport()
    let secrets = MemorySecrets()
    let c = makeChannel(f, secrets: secrets)
    try c.setToken(" tk_abc ")
    #expect(c.hasToken)
    c.post(PhoneNotification(.attention, title: "t", body: "b"))
    settle(c)
    #expect(f.requests.first?.headers["Authorization"] == "Bearer tk_abc")
    try c.setToken("")
    #expect(!c.hasToken)
}

@Test func ntfyOffSendsNothingButTheTest() {
    let f = FakeTransport()
    let c = makeChannel(f, config: NtfyConfig(enabled: false, url: "https://ntfy.sh/agco-test"))
    c.post(PhoneNotification(.quota, title: "t", body: "b"))
    Thread.sleep(forTimeInterval: 0.1)
    #expect(f.requests.isEmpty)
    #expect(c.sendTest() == .delivered(200))
    #expect(f.requests.count == 1)
    #expect(c.deliveryStatus.delivered == 1)
}

@Test func ntfyRetriesLikeTheWebhook() {
    let f = FakeTransport()
    f.answers = [.success(503), .failure(Boom()), .success(200)]
    let c = makeChannel(f)
    c.post(PhoneNotification(.resume, title: "refonte resumed", body: "The limit has reset."))
    settle(c)
    #expect(f.requests.count == 3)
    #expect(f.delays == [5, 30])
    #expect(c.deliveryStatus.delivered == 1)
}
