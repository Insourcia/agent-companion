import Foundation

/// Relayed declaration: `agco mcp-relay <nom> -- <commande> <args…>`. The Claude Code session launches this relay
/// over stdio, like any server; the relay goes through the daemon's shared copy when it exists, and
/// otherwise launches the original command, written in the declaration itself.
public enum MCPRelayDecl {
    public static let subcommand = "mcp-relay"
    /// Name written by earlier versions into the declarations they relayed: still recognized and run.
    public static let legacySubcommand = "mcp-relais"

    /// Original command of a relayed declaration, or nil if the declaration is not one.
    public static func unwrap(command: String, args: [String]) -> (command: String, args: [String])? {
        guard (command as NSString).lastPathComponent == "agco", args.first == subcommand || args.first == legacySubcommand,
              let sep = args.firstIndex(of: "--"), sep + 1 < args.count else { return nil }
        return (args[sep + 1], Array(args[(sep + 2)...]))
    }

    /// Arguments of a relayed declaration for server `name`. Still written with the earlier name: a declaration
    /// can travel in a team kit to a colleague whose `agco` only knows `mcp-relais`.
    public static func wrap(name: String, command: String, args: [String]) -> [String] {
        [legacySubcommand, name, "--", command] + args
    }
}
