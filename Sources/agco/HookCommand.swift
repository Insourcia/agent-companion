import AgtCore
import AgtTools
import ArgumentParser
import Foundation

/// `agco hook <événement>` : appelé par Claude Code (bloc `hooks` posé par `agco hook install`). Lit l'entrée
/// du hook sur stdin, en transmet au démon les champs utiles (jamais le prompt ni les arguments des outils) et
/// sort toujours avec 0, sans rien écrire : un démon arrêté ou lent ne gêne jamais la session. Exceptions :
/// UserPromptSubmit, qui écrit sur stdout les messages de salle en attente (`additionalContext`), et la veille
/// (`agco hook rewake`, `HookRewake`), qui réveille une session inactive.
struct HookCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hook",
        abstract: "Hooks de Claude Code vers le démon (attente, fin de tour, messages de salle, veille) ; installation dans un profil.",
        subcommands: [HookInstallCommand.self, HookRewakeCommand.self, HookEventCommand.self], defaultSubcommand: HookEventCommand.self)
}

struct HookEventCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "event",
        abstract: "Transmet un événement de hook au démon (Notification, Stop, StopFailure, UserPromptSubmit, PostToolUse, SessionStart, PreToolUse).",
        shouldDisplay: false)
    @Argument(help: "Événement.") var event: String = ""

    func run() throws {
        HookForwarder.forward(event: event)
        Foundation.exit(0)
    }
}

enum HookForwarder {
    /// Entrée lue au plus : un PostToolUse porte la sortie de l'outil, parfois de plusieurs Mo, dont rien ne sert.
    static let maxInput = 4 << 20

    static func forward(event: String) {
        let input = FileHandle.standardInput.readData(upToCount: maxInput)
        guard !event.isEmpty,
              let e = HookEvent.parse(event: event, input: input), var params = try? JSONValue.from(e) else { return }
        if case .object(var o) = params {
            o["ppid"] = .int(Int64(getppid()))
            if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty { o["config_dir"] = .string(dir) }
            else { o["config_dir"] = .string(NSHomeDirectory() + "/.claude") }
            params = .object(o)
        }
        let client = AgtClient()
        guard let r = try? client.call("hooks.event", params, timeout: AgentHooks.callTimeout) else { return }
        guard e.event == "UserPromptSubmit", let out = r["output"]?.stringValue, !out.isEmpty else { return }
        FileHandle.standardOutput.write(Data((out + "\n").utf8))
        try? FileHandle.standardOutput.synchronize()
        if let ids = r["ids"], ids.arrayValue?.isEmpty == false { client.send("rooms.inbox.ack", ["ids": ids]) }
    }
}

extension FileHandle {
    /// Lit jusqu'à `n` octets ou la fin du flux.
    func readData(upToCount n: Int) -> Data {
        (try? read(upToCount: n)) ?? Data()
    }
}

/// `agco hook install --profile <dossier> [--write]` : montre le bloc `hooks` d'Agent Companion à fusionner
/// dans le `settings.json` du profil ; l'écrit seulement avec `--write`, sans toucher aux hooks existants.
struct HookInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install",
        abstract: "Montre les hooks d'Agent Companion à ajouter au settings.json d'un profil ; les écrit avec --write.")
    @Option(name: .long, help: "Profil : dossier (~/.claude-2) ou nom suivi par l'app.") var profile: String
    @Flag(name: .customLong("dry-run"), help: "Aperçu seulement (le défaut).") var dryRun = false
    @Flag(name: .long, help: "Écrire dans settings.json (après confirmation, sauf --yes).") var write = false
    @Flag(name: .long, help: "Sans confirmation (avec --write).") var yes = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let expanded = (profile as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        let dir = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue ? expanded : hookProfileDir(profile)
        let agco = agcoPath()
        let preview: HookInstaller.Preview
        do { preview = try HookInstaller.preview(configDir: dir, agco: agco) } catch { fail("\(error)", code: Exit.error) }
        let previewOnly = dryRun || !write
        if opts.json, previewOnly { printJSON(try JSONValue.from(preview)); return }
        print("Profil : \(dir)/settings.json")
        for c in preview.changes {
            let what: String
            switch c.status {
            case .added: what = "ajouté"
            case .updated: what = "mis à jour"
            case .present: what = "déjà là"
            }
            print("  \(c.event)\(c.matcher.map { " [\($0)]" } ?? "") : \(what)")
        }
        if previewOnly {
            print("\nBloc à fusionner (les hooks existants ne changent pas) :\n\(preview.block)")
            if !preview.upToDate { print("\nRien n'a été écrit. Pour l'écrire : agco hook install --profile \(shellQuoted(profile)) --write") }
            return
        }
        if preview.upToDate { print("rien à faire : les hooks sont déjà installés"); return }
        if !yes {
            guard isatty(0) != 0 else { fail("confirmation requise : --yes hors d'un terminal", code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write("Écrire dans \(dir)/settings.json (copie settings.json.agt-bak avant la première écriture) ? (o/N) ".data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" else { print("rien n'a été modifié"); return }
        }
        do { try HookInstaller.install(configDir: dir, agco: agco, expected: preview.fingerprint) } catch { fail("\(error)", code: Exit.error) }
        print("hooks installés : ils servent aux sessions ouvertes à partir de maintenant")
    }
}

/// `agco salle poster <salle> <session> <message>` : message de salle remis à la session comme une information (pas
/// une instruction), tout de suite si elle attend (veille, `agco hook rewake`), sinon au début de son prochain tour
/// (hook UserPromptSubmit).
struct RoomPostCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "poster",
        abstract: "Laisse un message à une participante : remis tout de suite si elle attend (veille), sinon au début de son prochain tour.")
    @Argument(help: "Salle (identifiant).") var salle: String
    @Argument(help: "Session participante (identifiant ou préfixe).") var session: String
    @Argument(help: "Message.") var message: String
    @Option(name: .long, help: "Auteur affiché (par défaut : l'animatrice).") var auteur: String?
    func run() throws {
        var p: [String: JSONValue] = ["room": .string(salle), "session": .string(session), "text": .string(message)]
        if let auteur { p["author"] = .string(auteur) }
        let r = daemonCall("rooms.inbox.post", .object(p))
        print("message laissé à \(r["session"]?.stringValue?.prefix(8) ?? "?") : remis dès qu'elle attend, ou à son prochain tour")
    }
}
