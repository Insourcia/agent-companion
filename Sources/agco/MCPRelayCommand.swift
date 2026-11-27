import AgtCore
import AgtMCPBridge
import ArgumentParser
import Foundation

/// `agco mcp-relais <nom> -- <commande> <args…>` : à déclarer à la place d'un serveur MCP stdio. Quand le pont du
/// démon partage ce serveur avec la même déclaration, la session passe par sa copie unique ; sinon (démon arrêté,
/// pont coupé, serveur non coché, déclaration différente), la commande d'origine est lancée comme sans le relais.
struct MCPRelayCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: MCPRelayDecl.subcommand,
        abstract: "Serveur MCP stdio relayé vers la copie partagée par le démon, ou lancé tel quel sans elle.",
        discussion: """
        Exemple de déclaration : {"command": "agco", "args": ["mcp-relais", "tavily", "--", "npx", "-y", "tavily-mcp@latest"]}
        AGCO_MCP_DIRECT=1 force le lancement direct.
        """)
    @Argument(help: "Nom du serveur dans le pont (celui de la déclaration).") var name: String
    @Argument(parsing: .postTerminator, help: "Commande d'origine, après --.") var command: [String] = []

    func run() throws {
        guard let exe = command.first else { throw ValidationError("commande d'origine attendue après --") }
        let args = Array(command.dropFirst())
        // Sans la clé du pont (fichier illisible), pas de copie partagée : le pont refuserait la session.
        if ProcessInfo.processInfo.environment["AGCO_MCP_DIRECT"] != "1", let (url, keys) = Self.shared(name),
           let auth = MCPBridgeAuth(keyFile: AgtPaths().supportDir.appendingPathComponent(MCPBridge.keyFileName)) {
            // Empreinte de ce que la session a donné au relais : commande, arguments, valeurs des variables déclarées.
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

    /// Adresse et variables déclarées du serveur si le pont tourne et le partage ; nil au moindre doute
    /// (le lancement direct marche toujours).
    static func shared(_ name: String) -> (URL, [String])? {
        guard let st = try? AgtClient().call("mcp.bridge.status", nil, timeout: 3),
              st["running"]?.boolValue == true, st["shared"]?.stringArray.contains(name) == true,
              let port = st["port"]?.intValue,
              let srv = st["servers"]?.arrayValue?.first(where: { $0["name"]?.stringValue == name }) else { return nil }
        let path = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(path)/mcp") else { return nil }
        return (url, srv["env_keys"]?.stringArray ?? [])
    }

    /// Remplace le relais par la commande d'origine : même processus, mêmes entrée et sortie, même environnement.
    static func exec(_ exe: String, _ args: [String]) -> Never {
        setenv("PATH", MCPSpecReader.appendedPath(), 1)
        let argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        execvp(exe, argv)
        FileHandle.standardError.write(Data("agco mcp-relais : lancement de \(exe) impossible (\(String(cString: strerror(errno))))\n".utf8))
        Foundation.exit(127)
    }
}
