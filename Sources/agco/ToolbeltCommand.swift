import AgtCore
import ArgumentParser
import Foundation

/// `agco toolbelt install|url`: the Agent Companion panel in iTerm2's toolbelt (right-hand column).
struct ToolbeltCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "toolbelt", abstract: "Agent Companion panel in iTerm2's toolbelt.",
        subcommands: [ToolbeltInstallCommand.self, ToolbeltURLCommand.self], defaultSubcommand: ToolbeltURLCommand.self)
}

struct ToolbeltInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install", abstract: "Add the panel to iTerm2's toolbelt (once: iTerm2 keeps it).",
        discussion: "Needs iTerm2's Python API turned on (iTerm2 > Settings > General > Magic). Show the toolbelt with View > Show Toolbelt.")

    func run() throws {
        let url = daemonCall("toolbelt.url")["url"]?.stringValue ?? ""
        guard !url.isEmpty else { fail("the daemon has no toolbelt page", code: 1) }
        do { try ITermToolbelt.install(url: url) } catch { fail("\(error)", code: 1) }
        print("Agent Companion added to iTerm2's toolbelt. Show it with View > Show Toolbelt.")
    }
}

struct ToolbeltURLCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "url", abstract: "Address of the panel (secret: it gives access to your sessions).")
    func run() throws { print(daemonCall("toolbelt.url")["url"]?.stringValue ?? "") }
}
