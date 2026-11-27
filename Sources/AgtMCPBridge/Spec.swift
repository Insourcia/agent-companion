import AgtCore
import CryptoKit
import Foundation

/// Serveur MCP stdio que le pont lance pour toutes les sessions. Les valeurs d'`env` ne sortent jamais du
/// processus lancé : ni journal, ni base, ni statut (seuls leurs noms sont exposés).
public struct MCPServerSpec: Sendable, Equatable {
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var cwd: String?

    public init(name: String, command: String, args: [String] = [], env: [String: String] = [:], cwd: String? = nil) {
        self.name = name; self.command = command; self.args = args; self.env = env; self.cwd = cwd
    }

    /// Nom utilisable dans le chemin `/<serveur>/mcp` : lettres, chiffres, `-`, `_`, `.`.
    public static func validName(_ n: String) -> Bool {
        !n.isEmpty && n.count <= 100 && n.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
    }
}

extension MCPServerSpec {
    /// Commande, arguments et variables déclarées, `${VAR}` développés comme au lancement par le pont.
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

    /// Empreinte d'une déclaration développée : le relais d'une session et le pont la calculent chacun de leur côté,
    /// et la session ne passe par la copie partagée que si elles sont égales (même commande, mêmes valeurs).
    /// Seule l'empreinte circule, jamais les valeurs.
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
    /// Lit un fichier au format `{"mcpServers": {...}}` (celui de `mcp-shared.json` ou d'un `.mcp.json`), ou
    /// directement `{nom: déclaration}`. Ne rend que les serveurs stdio ; les autres sont déjà partageables tels quels.
    public static func read(_ url: URL) throws -> [MCPServerSpec] {
        guard let data = try? Data(contentsOf: url) else { throw MCPBridgeFailure("fichier \(url.path) illisible") }
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw MCPBridgeFailure("fichier \(url.path) : JSON attendu")
        }
        let servers = (o["mcpServers"] as? [String: Any]) ?? o
        var out: [MCPServerSpec] = []
        for (name, raw) in servers {
            guard let v = raw as? [String: Any], let command = v["command"] as? String, !command.isEmpty else { continue }
            let type = (v["type"] as? String) ?? "stdio"
            guard type == "stdio", MCPServerSpec.validName(name) else { continue }
            // Déclaration relayée (`agco mcp-relais <nom> -- …`) : le pont lance la commande d'origine, jamais le relais.
            var cmd = command, args = (v["args"] as? [String]) ?? []
            if let u = MCPRelayDecl.unwrap(command: cmd, args: args) { (cmd, args) = u }
            out.append(MCPServerSpec(name: name, command: cmd, args: args,
                                     env: (v["env"] as? [String: String]) ?? [:], cwd: v["cwd"] as? String))
        }
        return out.sorted { $0.name < $1.name }
    }

    /// PATH d'une session complété des dossiers usuels, ajoutés à la fin : l'ordre choisi par l'utilisateur
    /// (quel `node`, quel `npx`) reste le sien.
    public static func appendedPath(home: String = NSHomeDirectory(), current: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
        var dirs = (current ?? "").split(separator: ":").map(String.init)
        var seen = Set(dirs)
        for d in defaultPath(home: home, current: nil).split(separator: ":").map(String.init) where seen.insert(d).inserted { dirs.append(d) }
        return dirs.filter { !$0.isEmpty }.joined(separator: ":")
    }

    /// PATH des serveurs lancés : celui du démon (lancé par launchd, donc court) complété des dossiers usuels,
    /// dont la version de node la plus récente sous nvm, pour que `npx` et `uvx` se trouvent comme dans un shell.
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

/// Développe `${VAR}` et `${VAR:-défaut}` dans une déclaration de serveur, comme Claude Code. La valeur vient de
/// l'environnement du démon, sinon de `launchctl getenv` (une variable posée par `launchctl setenv` après le
/// démarrage du démon n'est pas dans son environnement). Les noms introuvables sont relevés dans `missing` ;
/// les valeurs ne sont jamais journalisées.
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
