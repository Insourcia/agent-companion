import Foundation

/// Déclaration relayée : `agco mcp-relais <nom> -- <commande> <args…>`. La session Claude Code lance ce relais
/// en stdio, comme n'importe quel serveur ; le relais passe par la copie partagée du démon quand elle existe, et
/// lance sinon la commande d'origine, écrite dans la déclaration elle-même.
public enum MCPRelayDecl {
    public static let subcommand = "mcp-relais"

    /// Commande d'origine d'une déclaration relayée, ou nil si la déclaration n'en est pas une.
    public static func unwrap(command: String, args: [String]) -> (command: String, args: [String])? {
        guard (command as NSString).lastPathComponent == "agco", args.first == subcommand,
              let sep = args.firstIndex(of: "--"), sep + 1 < args.count else { return nil }
        return (args[sep + 1], Array(args[(sep + 2)...]))
    }

    /// Arguments d'une déclaration relayée pour le serveur `name`.
    public static func wrap(name: String, command: String, args: [String]) -> [String] {
        [subcommand, name, "--", command] + args
    }
}
