import AgtCore
@testable import AgtMCPBridge
import Foundation
import Testing

/// The stdio relay (`agco mcp-relay`) in front of the bridge, fed through pipes the way Claude Code would.
@Suite(.serialized) struct MCPRelayTests {
    final class Harness: @unchecked Sendable {
        let input = Pipe(), output = Pipe()
        let relay: MCPRelay
        private var lines: [JSONValue] = []
        private var buffer = Data()
        private let lock = NSLock()

        init(_ url: String, fingerprint: String? = nil, fallback: [String]? = nil) {
            relay = MCPRelay(url: URL(string: url)!, fingerprint: fingerprint, fallback: fallback, auth: MCPBridgeTests.auth, output: output.fileHandleForWriting)
            relay.retryDelays = [0.2, 0.2]
            output.fileHandleForReading.readabilityHandler = { [weak self] h in
                guard let self else { return }
                let d = h.availableData
                self.lock.withLock {
                    self.buffer.append(d)
                    while let i = self.buffer.firstIndex(of: 0x0A) {
                        if let v = try? JSONDecoder().decode(JSONValue.self, from: self.buffer[self.buffer.startIndex..<i]) { self.lines.append(v) }
                        self.buffer.removeSubrange(self.buffer.startIndex...i)
                    }
                }
            }
            let relay = relay, input = input
            Task.detached { await relay.run(input: input.fileHandleForReading) }
        }

        func send(_ v: JSONValue) {
            var d = try! JSONEncoder().encode(v); d.append(0x0A)
            input.fileHandleForWriting.write(d)
        }

        func count(_ id: Int) -> Int { lock.withLock { lines.filter { $0["id"] == .int(Int64(id)) }.count } }

        func reply(_ id: Int) async -> JSONValue? {
            for _ in 0..<200 {
                if let r = lock.withLock({ lines.first { $0["id"] == .int(Int64(id)) } }) { return r }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return nil
        }

        func start() async -> JSONValue? {
            send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [
                "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "relais", "version": "1"]]])
            let r = await reply(0)
            send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            return r
        }

        func call(_ id: Int, _ text: String) async -> JSONValue? {
            send(["jsonrpc": "2.0", "id": .int(Int64(id)), "method": "tools/call", "params": ["name": "echo", "arguments": ["text": .string(text)]]])
            return await reply(id)
        }
    }

    @Test func relaysRequestsThroughTheBridge() async throws {
        let (b, _) = try MCPBridgeTests.bridge()
        defer { b.stop() }
        let h = Harness(b.url(for: "faux"))
        let i = await h.start()
        #expect(i?["result"]?["serverInfo"]?["name"] == "faux")
        let r = await h.call(1, "bonjour")
        #expect(MCPBridgeTests.text(try #require(r)) == "bonjour")
        // Two calls at the same time, each gets its own response.
        async let a = h.call(2, "deux")
        async let c = h.call(3, "trois")
        let (ra, rc) = await (a, c)
        let (ja, jc) = (try #require(ra), try #require(rc))
        #expect(MCPBridgeTests.text(ja) == "deux" && MCPBridgeTests.text(jc) == "trois")
    }

    @Test func reopensASessionTheBridgeForgot() async throws {
        let (b1, _) = try MCPBridgeTests.bridge()
        let h = Harness(b1.url(for: "faux"))
        _ = await h.start()
        let r1 = try #require(await h.call(1, "avant"))
        #expect(MCPBridgeTests.text(r1) == "avant")
        let port = b1.port
        b1.stop()
        // Another key: the signed session is no longer recognized (404), the relay replays its initialize.
        let (b2, _) = try MCPBridgeTests.bridge(port: port)
        defer { b2.stop() }
        let r2 = try #require(await h.call(2, "après"))
        #expect(MCPBridgeTests.text(r2) == "après")
    }

    @Test func unreachableBridgeAnswersWithAnError() async throws {
        let h = Harness("http://127.0.0.1:9/faux/mcp")
        h.send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [:]])
        let r = await h.reply(0)
        #expect(r?["error"]?["message"]?.stringValue?.hasPrefix("MCP bridge") == true)
    }

    static let local = ["python3", "-I", MCPBridgeTests.script]
    /// Fingerprint of the fake server's declaration, as the relay computes it.
    static let fakeFingerprint = MCPServerSpec.fingerprint(command: "python3", args: ["-I", MCPBridgeTests.script], env: ["FAUX_SECRET": "ne-sort-jamais"])

    @Test func sameDeclarationUsesTheSharedCopy() async throws {
        let (b, _) = try MCPBridgeTests.bridge()
        defer { b.stop() }
        let h = Harness(b.url(for: "faux"), fingerprint: Self.fakeFingerprint, fallback: Self.local)
        _ = await h.start()
        let r = try #require(await h.call(1, "partagé"))
        #expect(MCPBridgeTests.text(r) == "partagé")
        #expect(!h.relay.isLocal)
        #expect(b.status()["servers"]?.arrayValue?.first?["sessions"] == 1)
    }

    @Test func differentDeclarationRunsItsOwnCopy() async throws {
        let (b, _) = try MCPBridgeTests.bridge()
        defer { b.stop() }
        // A variable value different from the bridge's: the session must not go through its copy.
        let other = MCPServerSpec.fingerprint(command: "python3", args: ["-I", MCPBridgeTests.script], env: ["FAUX_SECRET": "autre"])
        let h = Harness(b.url(for: "faux"), fingerprint: other, fallback: Self.local)
        let i = await h.start()
        #expect(i?["result"]?["serverInfo"]?["name"] == "faux")
        let r = try #require(await h.call(1, "local"))
        #expect(MCPBridgeTests.text(r) == "local")
        #expect(h.relay.isLocal)
        #expect(b.status()["servers"]?.arrayValue?.first?["sessions"] == 0)
        h.relay.closeLocalForTests()
    }

    @Test func goneDaemonFallsBackMidSessionWithoutASecondInitializeReply() async throws {
        let (b, _) = try MCPBridgeTests.bridge()
        let h = Harness(b.url(for: "faux"), fingerprint: Self.fakeFingerprint, fallback: Self.local)
        _ = await h.start()
        #expect(MCPBridgeTests.text(try #require(await h.call(1, "pont"))) == "pont")
        b.stop()
        let r = try #require(await h.call(2, "secours"))
        #expect(MCPBridgeTests.text(r) == "secours")
        #expect(h.relay.isLocal)
        #expect(h.count(0) == 1, "la réponse à l'initialize rejoué n'atteint pas le client")
        h.relay.closeLocalForTests()
    }

    @Test func serverRemovedFromTheBridgeFallsBack() async throws {
        let (b, _) = try MCPBridgeTests.bridge()
        defer { b.stop() }
        let h = Harness(b.url(for: "faux"), fingerprint: Self.fakeFingerprint, fallback: Self.local)
        _ = await h.start()
        #expect(MCPBridgeTests.text(try #require(await h.call(1, "avant"))) == "avant")
        b.setServers([])
        #expect(MCPBridgeTests.text(try #require(await h.call(2, "après"))) == "après")
        #expect(h.relay.isLocal)
        h.relay.closeLocalForTests()
    }

    @Test func relayedDeclarationsAreUnwrapped() throws {
        let u = try #require(MCPRelayDecl.unwrap(command: "/Apps/Agent Companion.app/Contents/Helpers/agco",
                                                 args: ["mcp-relais", "tavily", "--", "npx", "-y", "tavily-mcp"]))
        #expect(u.command == "npx" && u.args == ["-y", "tavily-mcp"])
        #expect(MCPRelayDecl.unwrap(command: "npx", args: ["-y", "x"]) == nil)
        #expect(MCPRelayDecl.unwrap(command: "agco", args: ["mcp-relais", "x", "--"]) == nil)
        // Declarations written by this version, and by earlier ones (`mcp-relais`), are both recognized.
        let en = try #require(MCPRelayDecl.unwrap(command: "agco", args: ["mcp-relay", "tavily", "--", "npx", "-y", "tavily-mcp"]))
        #expect(en.command == "npx" && en.args == ["-y", "tavily-mcp"])
        #expect(MCPRelayDecl.wrap(name: "x", command: "npx", args: []) == ["mcp-relais", "x", "--", "npx"])
        #expect(MCPDeclarationFile.relayEntry(["command": "agco", "args": ["mcp-relais", "x", "--", "npx"]], name: "x", relay: false, agco: "agco")?["command"] as? String == "npx")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-relais-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("serveurs.json")
        try #"{"mcpServers":{"tavily":{"command":"agco","args":["mcp-relais","tavily","--","npx","-y","tavily-mcp"],"env":{"K":"${K}"}}}}"#
            .write(to: f, atomically: true, encoding: .utf8)
        #expect(try MCPSpecReader.read(f) == [MCPServerSpec(name: "tavily", command: "npx", args: ["-y", "tavily-mcp"], env: ["K": "${K}"])])
    }

    static let sample = """
    {
      "mcpServers": {
        "web": {
          "type": "http",
          "url": "http://127.0.0.1:9090/web/mcp"
        },
        "tavily": {
          "command": "npx",
          "args": [
            "-y",
            "tavily-mcp@latest"
          ],
          "env": {
            "TAVILY_API_KEY": "${TAVILY_API_KEY:-}"
          }
        },
        "court": {"command": "outil"}
      }
    }

    """

    @Test func declarationEditKeepsTheRestOfTheFile() throws {
        let agco = "/Users/x/.local/bin/agco"
        let on = try #require(try MCPDeclarationFile.setRelay(Self.sample, name: "tavily", relay: true, agco: agco))
        #expect(on == Self.sample.replacingOccurrences(of: """
              "command": "npx",
              "args": [
                "-y",
                "tavily-mcp@latest"
              ],
        """, with: """
              "command": "/Users/x/.local/bin/agco",
              "args": [
                "mcp-relais",
                "tavily",
                "--",
                "npx",
                "-y",
                "tavily-mcp@latest"
              ],
        """))
        #expect(try MCPDeclarationFile.setRelay(on, name: "tavily", relay: true, agco: agco) == nil, "déjà relayé")
        #expect(try MCPDeclarationFile.setRelay(on, name: "tavily", relay: false, agco: agco) == Self.sample, "retour exact")
        // Entry on one line, without args.
        let short = try #require(try MCPDeclarationFile.setRelay(Self.sample, name: "court", relay: true, agco: agco))
        #expect(short.contains(#""court": {"command": "/Users/x/.local/bin/agco", "args": ["mcp-relais", "court", "--", "outil"]}"#))
        #expect(throws: (any Error).self) { try MCPDeclarationFile.setRelay(Self.sample, name: "web", relay: true, agco: agco) }
        #expect(throws: (any Error).self) { try MCPDeclarationFile.setRelay(Self.sample, name: "absent", relay: true, agco: agco) }
    }

    @Test func declarationFileListsRelayedServersAndKeepsABackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-decl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("mcp-shared.json")
        try Self.sample.write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
        let on = try #require(try MCPDeclarationFile.setRelay(Self.sample, name: "tavily", relay: true, agco: "agco"))
        try MCPDeclarationFile.write(on, to: f)
        #expect(MCPDeclarationFile.relayed(f) == ["tavily"])
        #expect(try String(contentsOf: f.appendingPathExtension("agt-bak"), encoding: .utf8) == Self.sample)
        #expect((try FileManager.default.attributesOfItem(atPath: f.path)[.posixPermissions] as? Int) == 0o600)
        // The bridge reads the original command.
        #expect(try MCPSpecReader.read(f).first { $0.name == "tavily" }?.command == "npx")
    }

    @Test func relayEntryWrapsAndUnwraps() throws {
        let entry: [String: Any] = ["type": "stdio", "command": "npx", "args": ["-y", "x"], "env": ["K": "${K:-}"]]
        let on = try #require(MCPDeclarationFile.relayEntry(entry, name: "x", relay: true, agco: "/a/agco"))
        #expect(on["command"] as? String == "/a/agco")
        #expect(on["args"] as? [String] == ["mcp-relais", "x", "--", "npx", "-y", "x"])
        #expect((on["env"] as? [String: String]) == ["K": "${K:-}"])
        #expect(MCPDeclarationFile.isRelayed(on))
        #expect(MCPDeclarationFile.relayEntry(on, name: "x", relay: true, agco: "/a/agco") == nil, "déjà relayé")
        let off = try #require(MCPDeclarationFile.relayEntry(on, name: "x", relay: false, agco: "/a/agco"))
        #expect(off["command"] as? String == "npx" && off["args"] as? [String] == ["-y", "x"])
        #expect(MCPDeclarationFile.relayEntry(["type": "http", "url": "https://x"], name: "w", relay: true, agco: "a") == nil)
    }

    @Test func profileFileFollowsClaudeCodeRules() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("agco-prof-\(UUID().uuidString)")
        let dir = home.appendingPathComponent(".claude-2")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // No .claude.json in the folder: default profile, file next to it.
        #expect(MCPDeclarationFile.profileFile(configDir: dir.path) == home.appendingPathComponent(".claude.json"))
        try "{}".write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        #expect(MCPDeclarationFile.profileFile(configDir: dir.path) == dir.appendingPathComponent(".claude.json"))
    }

    /// Real switch through `claude mcp`, in a throwaway profile (skipped without a claude binary).
    @Test(.enabled(if: ClaudeCLI.binary() != nil)) func redeclareGoesThroughClaudeMCP() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(".claude.json")
        try #"{"mcpServers":{"essai":{"type":"stdio","command":"npx","args":["-y","x"],"env":{"K":"${K:-}"}}}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        let entry = try #require(MCPDeclarationFile.relayEntry(MCPDeclarationFile.userServers(file)["essai"]!, name: "essai", relay: true, agco: "/a/agco"))
        let r = MCPDeclarationFile.redeclare("essai", entry: entry, label: "jetable", configDir: dir.path, file: file)
        #expect(r.ok, "\(r.output)")
        let now = try #require(MCPDeclarationFile.userServers(file)["essai"])
        #expect(now["command"] as? String == "/a/agco")
        #expect((now["env"] as? [String: String]) == ["K": "${K:-}"], "les ${VAR} restent tels quels")
    }
}
