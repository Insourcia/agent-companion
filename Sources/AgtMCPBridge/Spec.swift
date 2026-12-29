import AgtCore
import CryptoKit
import Foundation

/// Stdio MCP server that the bridge launches for all sessions. `env` values never leave the launched process:
/// not in logs, the database or status (only their names are exposed).
public struct MCPServerSpec: Sendable, Equatable {
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var cwd: String?

    public init(name: String, command: String, args: [String] = [], env: [String: String] = [:], cwd: String? = nil) {
        self.name = name; self.command = command; self.args = args; self.env = env; self.cwd = cwd
    }

    /// Name usable in the `/<server>/mcp` path: letters, digits, `-`, `_`, `.`.
    public static func validName(_ n: String) -> Bool {
        !n.isEmpty && n.count <= 100 && n.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
    }
}

extension MCPServerSpec {
    /// Command, arguments and declared variables, with `${VAR}` expanded as the bridge does at launch.
    public struct Resolved: Equatable {
        public var command: String
        public var args: [String]
        public var env: [String: String]
        public var missing: Set<String>
    }

    public func resolved(base: [String: String], lookup: @escaping (String) -> String? = MCPEnvExpander.launchctl) -> Resolved {
        let x = MCPEnvExpander(base: base, lookup: lookup)
        let command = x.expand(command), args = args.map(x.expand)
        let env = env.mapValues(x.expand)
        return Resolved(command: command, args: args, env: env, missing: x.missing)
    }

    /// Fingerprint of an expanded declaration: a session's relay and the bridge each compute it on their own side,
    /// and the session only goes through the shared copy if they match (same command, same values).
    /// Only the fingerprint travels, never the values.
    public static func fingerprint(command: String, args: [String], env: [String: String]) -> String {
        var h = SHA256()
        for part in [command] + args + ["\u{1}"] + env.keys.sorted().map({ "\($0)=\(env[$0]!)" }) {
            h.update(data: Data(part.utf8))
            h.update(data: Data([0]))
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public var envKeys: [String] { env.keys.sorted() }
}

public struct MCPBridgeFailure: Error, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ m: String) { message = m }
    public var description: String { message }
}

public enum MCPSpecReader {
    /// Reads a file in the `{"mcpServers": {...}}` format (that of `mcp-shared.json` or a `.mcp.json`), or
    /// `{name: declaration}` directly. Returns only stdio servers; the others can already be shared as they are.
    public static func read(_ url: URL) throws -> [MCPServerSpec] {
        guard let data = try? Data(contentsOf: url) else { throw MCPBridgeFailure(L(format: "file %@ unreadable", url.path)) }
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw MCPBridgeFailure(L(format: "file %@: JSON expected", url.path))
        }
        let servers = (o["mcpServers"] as? [String: Any]) ?? o
        var out: [MCPServerSpec] = []
        for (name, raw) in servers {
            guard let v = raw as? [String: Any], let command = v["command"] as? String, !command.isEmpty else { continue }
            let type = (v["type"] as? String) ?? "stdio"
            guard type == "stdio", MCPServerSpec.validName(name) else { continue }
            // Relayed declaration (`agco mcp-relay <name> -- …`): the bridge launches the original command, never the relay.
            var cmd = command, args = (v["args"] as? [String]) ?? []
            if let u = MCPRelayDecl.unwrap(command: cmd, args: args) { (cmd, args) = u }
            out.append(MCPServerSpec(name: name, command: cmd, args: args,
                                     env: (v["env"] as? [String: String]) ?? [:], cwd: v["cwd"] as? String))
        }
        return out.sorted { $0.name < $1.name }
    }

    /// A session's PATH with the usual directories appended: the order chosen by the user
    /// (which `node`, which `npx`) stays theirs.
    public static func appendedPath(home: String = NSHomeDirectory(), current: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
        var dirs = (current ?? "").split(separator: ":").map(String.init)
        var seen = Set(dirs)
        for d in defaultPath(home: home, current: nil).split(separator: ":").map(String.init) where seen.insert(d).inserted { dirs.append(d) }
        return dirs.filter { !$0.isEmpty }.joined(separator: ":")
    }

    /// PATH for launched servers: the daemon's (started by launchd, hence short) plus the usual directories,
    /// including the newest node version under nvm, so that `npx` and `uvx` resolve as they would in a shell.
    public static func defaultPath(home: String = NSHomeDirectory(), current: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
        var dirs = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let nvm = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            let newest = versions.filter { $0.hasPrefix("v") }.max { a, b in
                a.dropFirst().split(separator: ".").compactMap { Int($0) }.lexicographicallyPrecedes(b.dropFirst().split(separator: ".").compactMap { Int($0) })
            }
            if let newest { dirs.insert("\(nvm)/\(newest)/bin", at: 1) }
        }
        dirs += (current ?? "").split(separator: ":").map(String.init)
        dirs += ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }
}

/// Expands `${VAR}` and `${VAR:-default}` in a server declaration, like Claude Code. The value comes from the
/// daemon's environment, otherwise from `launchctl getenv` (a variable set with `launchctl setenv` after the
/// daemon started is not in its environment). Names that cannot be found are collected in `missing`;
/// values are never logged.
public final class MCPEnvExpander {
    let base: [String: String]
    let lookup: (String) -> String?
    public private(set) var missing = Set<String>()

    public init(base: [String: String], lookup: @escaping (String) -> String? = MCPEnvExpander.launchctl) {
        self.base = base; self.lookup = lookup
    }

    public func expand(_ s: String) -> String {
        guard s.contains("${") else { return s }
        var out = "", rest = Substring(s)
        while let open = rest.range(of: "${") {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].firstIndex(of: "}") else { out += rest[open.lowerBound...]; return out }
            let inner = rest[open.upperBound..<close]
            let parts = inner.components(separatedBy: ":-")
            let name = parts[0]
            if let v = base[name] ?? lookup(name) {
                out += v
            } else if parts.count > 1 {
                out += parts.dropFirst().joined(separator: ":-")
            } else {
                missing.insert(name)
            }
            rest = rest[rest.index(after: close)...]
        }
        return out + rest
    }

    public static func launchctl(_ name: String) -> String? {
        guard name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["getenv", name]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let v = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines)
        return p.terminationStatus == 0 && !v.isEmpty ? v : nil
    }
}
