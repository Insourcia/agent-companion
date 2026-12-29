import AgtCore
@testable import AgtMCPBridge
import Foundation
import Testing

/// The bridge in front of a fake stdio server (`faux_serveur_mcp.py`, run with `python3 -I`), queried over HTTP the
/// way Claude Code would. No real profile is read: the session key lives in a temporary folder.
@Suite(.serialized) struct MCPBridgeTests {
    static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("fake_mcp_server.py").path

    static func spec(_ name: String = "faux") -> MCPServerSpec {
        MCPServerSpec(name: name, command: "python3", args: ["-I", script], env: ["FAUX_SECRET": "ne-sort-jamais"])
    }

    static func bridge(key: URL? = nil, port: UInt16 = 0) throws -> (MCPBridge, URL) {
        let k = key ?? sharedKey
        var t = MCPTuning()
        t.restartDelays = [0.2]
        let b = try MCPBridge(port: port, keyFile: k, tuning: t)
        b.keepAlive = 1
        try b.start()
        b.setServers([spec()])
        return (b, k)
    }

    /// Key shared by all the test bridges, written once: the HTTP client and the relay authenticate with it.
    static let sharedKey: URL = {
        let k = FileManager.default.temporaryDirectory.appendingPathComponent("agco-pont-\(UUID().uuidString)/cle")
        try? FileManager.default.createDirectory(at: k.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data((0..<32).map { _ in UInt8.random(in: 0...255) }).write(to: k)
        return k
    }()
    static var auth: MCPBridgeAuth? { MCPBridgeAuth(keyFile: sharedKey) }

    // MARK: - Client HTTP minimal

    final class Client: @unchecked Sendable {
        let url: URL
        var sid: String?
        var version = "2025-06-18"
        init(_ url: String) { self.url = URL(string: url)! }

        func request(_ method: String = "POST", _ body: JSONValue? = nil, headers: [String: String] = [:]) -> URLRequest {
            var r = URLRequest(url: url)
            r.httpMethod = method
            r.timeoutInterval = 20
            r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let sid { r.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id") }
            if sid != nil { r.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
            if let a = MCPBridgeTests.auth { r.setValue(a.requestHeader(), forHTTPHeaderField: MCPBridgeAuth.header) }
            for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
            if let body { r.httpBody = try? JSONEncoder().encode(body) }
            return r
        }

        func post(_ body: JSONValue, headers: [String: String] = [:]) async throws -> (Int, JSONValue?, HTTPURLResponse) {
            let (data, resp) = try await URLSession.shared.data(for: request("POST", body, headers: headers))
            let http = resp as! HTTPURLResponse
            return (http.statusCode, data.isEmpty ? nil : try? JSONDecoder().decode(JSONValue.self, from: data), http)
        }

        @discardableResult
        func initialize() async throws -> JSONValue {
            let (status, body, resp) = try await post(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [
                "protocolVersion": .string(version), "capabilities": ["roots": ["listChanged": true], "sampling": [:]],
                "clientInfo": ["name": "essai", "version": "1"]]])
            #expect(status == 200)
            sid = resp.value(forHTTPHeaderField: "Mcp-Session-Id")
            let (s2, _, _) = try await post(["jsonrpc": "2.0", "method": "notifications/initialized"])
            #expect(s2 == 202)
            return try #require(body)
        }

        func call(_ id: JSONValue, _ tool: String, _ args: JSONValue = [:]) async throws -> JSONValue {
            let (_, body, _) = try await post(["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": .string(tool), "arguments": args]])
            return try #require(body)
        }

        func stats() async throws -> JSONValue {
            let r = try await call(99, "stats")
            let t = try #require(r["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
            return try JSONDecoder().decode(JSONValue.self, from: Data(t.utf8))
        }

        /// SSE stream (GET): received messages, read in the background.
        func listen() -> Inbox {
            let inbox = Inbox()
            let req = request("GET")
            inbox.task = Task {
                guard let (bytes, _) = try? await URLSession.shared.bytes(for: req) else { return }
                do {
                    for try await line in bytes.lines where line.hasPrefix("data: ") {
                        if let m = try? JSONDecoder().decode(JSONValue.self, from: Data(line.dropFirst(6).utf8)) { inbox.add(m) }
                    }
                } catch {}
            }
            return inbox
        }
    }

    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [JSONValue] = []
        var task: Task<Void, Never>?
        func add(_ m: JSONValue) { lock.lock(); items.append(m); lock.unlock() }
        var messages: [JSONValue] { lock.lock(); defer { lock.unlock() }; return items }
        func methods() -> [String] { messages.compactMap { $0["method"]?.stringValue } }
        /// Waits for a message satisfying `p` (5 s at most).
        func wait(_ p: (JSONValue) -> Bool) async -> Bool {
            for _ in 0..<100 {
                if messages.contains(where: p) { return true }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return false
        }
    }

    static func text(_ r: JSONValue) -> String? { r["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue }

    // MARK: - Tests

    @Test func initializeIsSharedAndSentOnceWithoutClientCapabilities() async throws {
        let (b, _) = try Self.bridge()
        defer { b.stop() }
        let a = Client(b.url(for: "faux")), c = Client(b.url(for: "faux"))
        let ra = try await a.initialize()
        let rc = try await c.initialize()
        #expect(ra["result"] == rc["result"])
        #expect(ra["result"]?["serverInfo"]?["name"] == "faux")
        #expect(a.sid != nil && c.sid != nil && a.sid != c.sid)
        let sa = try await a.stats(), sc = try await c.stats()
        #expect(sa["initialize"] == 1 && sc["initialize"] == 1, "un seul initialize envoyé au serveur")
        #expect(sa["pid"] == sc["pid"], "un seul processus pour les deux sessions")
        #expect(sa["init_params"]?["capabilities"] == .object([:]), "aucune capacité cliente annoncée au serveur")
        #expect(sa["init_params"]?["clientInfo"]?["name"] == "agcod-pont-mcp")
        let st = b.status()["servers"]?.arrayValue?.first
        #expect(st?["sessions"] == 2 && st?["state"] == "ready")
        let text = String(decoding: try JSONEncoder().encode(b.status()), as: UTF8.self)
        #expect(!text.contains("ne-sort-jamais") && text.contains("FAUX_SECRET"), "noms des variables, jamais leurs valeurs")
    }

    @Test func idsAreRenumberedPerClient() async throws {
        let (b, _) = try Self.bridge()
        defer { b.stop() }
        let a = Client(b.url(for: "faux")), c = Client(b.url(for: "faux"))
        try await a.initialize()
        try await c.initialize()
        // Same identifier on both clients, responses in the reverse order of the requests.
        async let ra = a.call(1, "slow", ["text": "A", "ms": 400])
        async let rc = c.call(1, "slow", ["text": "C", "ms": 50])
        async let rs = c.call("chaîne-1", "echo", ["text": "S"])
        let (x, y, z) = try await (ra, rc, rs)
        #expect(x["id"] == 1 && Self.text(x) == "A")
        #expect(y["id"] == 1 && Self.text(y) == "C")
        #expect(z["id"] == "chaîne-1" && Self.text(z) == "S")
    }

    @Test func notificationsAreBroadcastAndProgressGoesToItsClient() async throws {
        let (b, _) = try Self.bridge()
        defer { b.stop() }
        let a = Client(b.url(for: "faux")), c = Client(b.url(for: "faux"))
        try await a.initialize()
        try await c.initialize()
        let ia = a.listen(), ic = c.listen()
        defer { ia.task?.cancel(); ic.task?.cancel() }
        try await Task.sleep(nanoseconds: 200_000_000)
        _ = try await a.call(2, "notify")
        #expect(await ia.wait { $0["method"] == "notifications/tools/list_changed" })
        #expect(await ic.wait { $0["method"] == "notifications/tools/list_changed" })

        // Resource subscription: the server is subscribed only once, the update goes only to the subscriber.
        for cl in [a, a] {
            let (_, r, _) = try await cl.post(["jsonrpc": "2.0", "id": 3, "method": "resources/subscribe", "params": ["uri": "file:///x"]])
            #expect(r?["result"] == .object([:]))
        }
        _ = try await c.call(4, "touch", ["uri": "file:///x"])
        #expect(await ia.wait { $0["method"] == "notifications/resources/updated" })
        #expect(try await a.stats()["subscriptions"] == ["file:///x"])
        #expect(!ic.methods().contains("notifications/resources/updated"))

        // Progress: on the request's SSE stream, original token restored.
        var req = a.request("POST", ["jsonrpc": "2.0", "id": 5, "method": "tools/call",
                                     "params": ["name": "slow", "arguments": ["text": "P", "ms": 100], "_meta": ["progressToken": "mon-jeton"]]])
        req.timeoutInterval = 10
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        #expect((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
        var got: [JSONValue] = []
        for try await line in bytes.lines where line.hasPrefix("data: ") {
            got.append(try JSONDecoder().decode(JSONValue.self, from: Data(line.dropFirst(6).utf8)))
        }
        #expect(got.count == 3)
        #expect(got.prefix(2).allSatisfy { $0["params"]?["progressToken"] == "mon-jeton" })
        #expect(got.last?["id"] == 5 && Self.text(got.last ?? .null) == "P")
        #expect(!ic.methods().contains("notifications/progress"))
    }

    @Test func serverToClientRequestsAreRefusedAndFlagged() async throws {
        let (b, _) = try Self.bridge()
        defer { b.stop() }
        let a = Client(b.url(for: "faux"))
        try await a.initialize()
        let r = try await a.call(6, "sample")
        let answer = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(Self.text(r)).utf8))
        #expect(answer["id"] == "s1")
        #expect(answer["error"]?["code"] == -32601)
        #expect(answer["error"]?["message"]?.stringValue?.contains("ne relaie pas « sampling/createMessage »") == true)
        let st = b.status()["servers"]?.arrayValue?.first
        #expect(st?["shareable"] == false)
        #expect(st?["refused"]?["sampling/createMessage"] == 1)
    }

    @Test func deadServerIsRestartedAndSessionsKeepWorking() async throws {
        let (b, _) = try Self.bridge()
        defer { b.stop() }
        let a = Client(b.url(for: "faux"))
        try await a.initialize()
        let inbox = a.listen()
        defer { inbox.task?.cancel() }
        let pid1 = try await a.stats()["pid"]
        let r = try await a.call(7, "crash")
        #expect(r["id"] == 7 && r["error"]?["message"]?.stringValue?.contains("stopped during the request") == true)
        // Restart after 0.2 s; the session stays valid, without a new initialize on its side.
        var stats: JSONValue = .null
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if b.status()["servers"]?.arrayValue?.first?["state"] == "ready" { stats = try await a.stats(); break }
        }
        #expect(stats["pid"] != nil && stats["pid"] != pid1)
        #expect(stats["initialize"] == 1)
        #expect(await inbox.wait { $0["method"] == "notifications/tools/list_changed" }, "les sessions relisent les outils du nouveau processus")
        let st = b.status()["servers"]?.arrayValue?.first
        #expect(st?["crashes"] == 1 && st?["starts"] == 2)
    }

    @Test func sessionsSurviveABridgeRestartAndUnknownOnesGet404() async throws {
        let (b1, key) = try Self.bridge()
        let a = Client(b1.url(for: "faux"))
        try await a.initialize()
        let port = b1.port
        b1.stop()
        // Same key, same port: the signed session is resumed without initialize.
        let (b2, _) = try Self.bridge(key: key, port: port)
        defer { b2.stop() }
        let r = try await a.call(8, "echo", ["text": "encore"])
        #expect(Self.text(r) == "encore")

        let forged = Client(b2.url(for: "faux"))
        forged.sid = "0123456789abcdef0123456789abcdef.00000000000000000000000000000000"
        #expect(try await forged.post(["jsonrpc": "2.0", "id": 1, "method": "ping"]).0 == 404)
        let none = Client(b2.url(for: "faux"))
        #expect(try await none.post(["jsonrpc": "2.0", "id": 1, "method": "ping"]).0 == 400)

        // DELETE: the session is closed, then rejected.
        let (_, _, _) = try await a.post(["jsonrpc": "2.0", "method": "notifications/initialized"])
        let (_, del) = try await URLSession.shared.data(for: a.request("DELETE"))
        #expect((del as? HTTPURLResponse)?.statusCode == 200)
        #expect(try await a.post(["jsonrpc": "2.0", "id": 1, "method": "ping"]).0 == 404)
    }

    @Test func onlyAllowedServersAndLocalOriginsAreServed() async throws {
        let (b, _) = try Self.bridge()
        defer { b.stop() }
        let other = Client(b.url(for: "pas-partage"))
        #expect(try await other.post(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [:]]).0 == 404)
        let a = Client(b.url(for: "faux"))
        let (s, _, _) = try await a.post(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [:]],
                                         headers: ["Origin": "https://malveillant.example"])
        #expect(s == 403)
        let (s2, _, r2) = try await a.post(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [:]],
                                           headers: ["Origin": "http://localhost:3000"])
        #expect(s2 == 200)
        a.sid = r2.value(forHTTPHeaderField: "Mcp-Session-Id")
        #expect(try await a.post(["jsonrpc": "2.0", "id": 1, "method": "ping"]).0 == 200)
        // Without the bridge key, or with a header already used: rejected.
        #expect(try await a.post(["jsonrpc": "2.0", "id": 2, "method": "ping"], headers: [MCPBridgeAuth.header: "0.0.0"]).0 == 401)
        let once = Self.auth!.requestHeader()
        #expect(try await a.post(["jsonrpc": "2.0", "id": 3, "method": "ping"], headers: [MCPBridgeAuth.header: once]).0 == 200)
        #expect(try await a.post(["jsonrpc": "2.0", "id": 4, "method": "ping"], headers: [MCPBridgeAuth.header: once]).0 == 401)
        // Removed from the list: the server stops, its sessions get 404.
        b.setServers([])
        #expect(b.serverNames.isEmpty)
        #expect(try await a.post(["jsonrpc": "2.0", "id": 1, "method": "ping"]).0 == 404)
    }

    /// A stopped bridge has released its port: the next one opens it right away (setting turned off then on, bridge restarted).
    @Test func aStoppedBridgeHasFreedItsPort() throws {
        let first = try MCPBridge(port: 0, keyFile: Self.sharedKey)
        try first.start()
        let port = first.port
        first.stop()
        for _ in 0..<300 {
            let b = try MCPBridge(port: port, keyFile: Self.sharedKey)
            try b.start()
            b.stop()
        }
    }

    /// A port held by another bridge stays refused, with its reason: the open retry does not swallow it.
    @Test func aPortHeldBySomeoneElseIsStillRefused() throws {
        let holder = try MCPBridge(port: 0, keyFile: Self.sharedKey)
        try holder.start()
        defer { holder.stop() }
        let second = try MCPBridge(port: holder.port, keyFile: Self.sharedKey)
        defer { second.stop() }
        #expect { try second.start() } throws: { "\($0)".contains("Address already in use") }
    }

    @Test func specReaderKeepsStdioServersOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-pont-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("serveurs.json")
        try #"{"mcpServers":{"web":{"type":"http","url":"https://x"},"outil":{"command":"npx","args":["-y","outil"],"env":{"K":"V"}},"mauvais nom":{"command":"x"}}}"#
            .write(to: f, atomically: true, encoding: .utf8)
        let s = try MCPSpecReader.read(f)
        #expect(s == [MCPServerSpec(name: "outil", command: "npx", args: ["-y", "outil"], env: ["K": "V"])])
        let path = MCPSpecReader.defaultPath(home: "/h", current: "/a:/usr/bin")
        #expect(path.hasPrefix("/h/.local/bin:/opt/homebrew/bin:/usr/local/bin:/a:/usr/bin"))
    }
}

@Suite struct MCPEnvExpanderTests {
    @Test func expandsLikeClaudeCode() {
        let x = MCPEnvExpander(base: ["A": "1"], lookup: { $0 == "B" ? "2" : nil })
        #expect(x.expand("${A}-${B}") == "1-2")
        #expect(x.expand("${C:-défaut}") == "défaut")
        #expect(x.expand("sans variable") == "sans variable")
        #expect(x.missing.isEmpty)
        _ = x.expand("clé=${MANQUE}")
        #expect(x.missing == ["MANQUE"])
    }
}
