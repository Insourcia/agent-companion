import AgtCore
import AgtMCPBridge
import ArgumentParser
import Foundation

/// `agco mcp-relay <name> -- <command> <args…>`: to declare in place of a stdio MCP server. When the daemon's
/// bridge shares this server with the same declaration, the session goes through its single copy; otherwise (daemon
/// stopped, bridge off, server not checked, different declaration), the original command is launched as without the relay.
struct MCPRelayCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: MCPRelayDecl.subcommand,
        abstract: L("stdio MCP server relayed to the copy shared by the daemon, or launched as is without it."),
        discussion: L("""
        Example declaration: {"command": "agco", "args": ["mcp-relay", "tavily", "--", "npx", "-y", "tavily-mcp@latest"]}
        AGCO_MCP_DIRECT=1 forces a direct launch.
        """), aliases: [MCPRelayDecl.legacySubcommand])
    @Argument(help: ArgumentHelp(L("Server name in the bridge (the one in the declaration)."))) var name: String
    @Argument(parsing: .postTerminator, help: ArgumentHelp(L("Original command, after --."))) var command: [String] = []

    func run() throws {
        guard let exe = command.first else { throw ValidationError(L("original command expected after --")) }
        let args = Array(command.dropFirst())
        // Without the bridge key (unreadable file), no shared copy: the bridge would refuse the session.
        if ProcessInfo.processInfo.environment["AGCO_MCP_DIRECT"] != "1", let (url, keys) = Self.shared(name),
           let auth = MCPBridgeAuth(keyFile: AgtPaths().supportDir.appendingPathComponent(MCPBridge.keyFileName)) {
            // Fingerprint of what the session gave the relay: command, arguments, values of the declared variables.
            let env = ProcessInfo.processInfo.environment
            let fp = MCPServerSpec.fingerprint(command: exe, args: args, env: Dictionary(uniqueKeysWithValues: keys.map { ($0, env[$0] ?? "") }))
            let relay = MCPRelay(url: url, fingerprint: fp, fallback: command, auth: auth)
            relay.onLocalExit = { Foundation.exit($0) }
            let done = DispatchSemaphore(value: 0)
            Task.detached { await relay.run(); done.signal() }
            done.wait()
            return
        }
        Self.exec(exe, args)
    }

    /// Server URL and declared variables if the bridge is running and shares it; nil at the slightest doubt
    /// (launching directly always works).
    static func shared(_ name: String) -> (URL, [String])? {
        guard let st = try? AgtClient().call("mcp.bridge.status", nil, timeout: 3),
              st["running"]?.boolValue == true, st["shared"]?.stringArray.contains(name) == true,
              let port = st["port"]?.intValue,
              let srv = st["servers"]?.arrayValue?.first(where: { $0["name"]?.stringValue == name }) else { return nil }
        let path = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(path)/mcp") else { return nil }
        return (url, srv["env_keys"]?.stringArray ?? [])
    }

    /// Replaces the relay with the original command: same process, same input and output, same environment.
    static func exec(_ exe: String, _ args: [String]) -> Never {
        setenv("PATH", MCPSpecReader.appendedPath(), 1)
        let argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        execvp(exe, argv)
        let reason = String(cString: strerror(errno))
        FileHandle.standardError.write(Data((L(format: "agco mcp-relay: cannot launch %@ (%@)", exe, reason) + "\n").utf8))
        Foundation.exit(127)
    }
}
