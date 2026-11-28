import AgtCore
import ArgumentParser
import Foundation

/// Codes de sortie (ticket 18) : 0 succès, 1 erreur, 2 usage, 3 démon injoignable, 4 introuvable.
enum Exit {
    static let error: Int32 = 1
    static let unreachable: Int32 = 3
    static let notFound: Int32 = 4
}

struct AgtCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agco",
        abstract: "Agent Companion — sessions Claude Code dans le terminal.",
        version: AgtIdentity.version,
        subcommands: [SessionsCommand.self, ShowCommand.self, SearchCommand.self, ResumeCommandCommand.self,
                      OpenCommand.self, SleepCommand.self, WakeCommand.self, KeepCommand.self, UnkeepCommand.self,
                      RestoreCommand.self, MoveCommand.self, DeleteCommand.self, MoveProjectCommand.self,
                      HibernateCommand.self, ITermCommand.self, TerminalCommand.self, EditCommand.self, PointCommand.self, AnalyzeCommand.self,
                      TasksCommand.self, LLMCommand.self, MergeCommand.self, BusCommand.self, QuotasCommand.self, ProfilesCommand.self, ShellCommand.self, StatuslineReportCommand.self, ExportCommand.self, DestCommand.self, CostsCommand.self, MCPCommand.self, MCPRelayCommand.self, HooksCommand.self, HookCommand.self, RoomCommand.self, AskCommand.self, TeamCommand.self, KitCommand.self, EnvoiCommand.self, IntegrationsCommand.self, EventsCommand.self, DaemonCommand.self])
}

struct JSONOption: ParsableArguments {
    @Flag(name: .long, help: "Sortie JSON stable, avec schema_version.") var json = false
}

func printJSON(_ v: JSONValue) {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    if let d = try? e.encode(v) { print(String(decoding: d, as: UTF8.self)) }
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write("agco: \(message)\n".data(using: .utf8)!)
    Foundation.exit(code)
}

/// Appel au démon avec traduction des erreurs en codes de sortie.
func daemonCall(_ method: String, _ params: JSONValue? = nil) -> JSONValue {
    do {
        return try AgtClient().call(method, params)
    } catch AgtClient.Failure.unreachable {
        fail("le démon ne répond pas (\(AgtPaths().socket.path))", code: Exit.unreachable)
    } catch AgtClient.Failure.remote(let e) {
        fail(e.message, code: e.code == "introuvable" ? Exit.notFound : Exit.error)
    } catch {
        fail("\(error)", code: Exit.error)
    }
}

struct DaemonCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon", abstract: "État et maintenance du démon agcod.",
        subcommands: [DaemonStatusCommand.self, DaemonReindexCommand.self, DaemonDiagnosticCommand.self])
}

/// `agco daemon diagnostic [--out fichier]` : rapport à joindre à un signalement, sans transcript, jeton ni e-mail.
struct DaemonDiagnosticCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "diagnostic",
        abstract: "Rapport de diagnostic à joindre à un signalement (sans transcript, jeton ni e-mail).")
    @Option(name: .long, help: "Fichier où l'écrire (sinon : sortie standard).") var out: String?
    func run() throws {
        let text = daemonCall("daemon.diagnostic")["text"]?.stringValue ?? ""
        guard let out else { print(text, terminator: ""); return }
        let path = (out as NSString).expandingTildeInPath
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        print("diagnostic écrit : \(path) — relis-le avant de l'envoyer")
    }
}

struct DaemonStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "État du démon.")
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("daemon.status")
        if opts.json { printJSON(r); return }
        let st = try r.decode(DaemonStatus.self)
        print("agcod \(st.daemon_version) · pid \(st.pid) · en marche depuis \(formatDuration(st.uptime_s))")
        print("schéma \(st.schema_version) · protocole \(st.protocol_version) · signature \(st.signed_identity ?? "aucune")")
        print("base \(st.database)")
        print("\(st.profiles) profils · \(st.sessions) sessions · \(st.messages) messages")
        if let i = st.ingest {
            print("ingestion : \(i.running ? "en cours \(i.files_done)/\(i.files_total)" : "au repos") · \(i.ingest_errors) erreurs" +
                  (i.last_full_scan_ms.map { " · dernier balayage \($0) ms" } ?? ""))
            if !i.ignored_types.isEmpty {
                print("types ignorés : " + i.ignored_types.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
            }
        }
    }
}

func formatDuration(_ s: Double) -> String {
    let t = Int(s)
    if t < 60 { return "\(t) s" }
    if t < 3600 { return "\(t / 60) min" }
    if t < 86400 { return "\(t / 3600) h \(t % 3600 / 60) min" }
    return "\(t / 86400) j \(t % 86400 / 3600) h"
}
