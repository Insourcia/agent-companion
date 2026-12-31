import AgtCore
import ArgumentParser
import Foundation

/// Exit codes (ticket 18): 0 success, 1 error, 2 usage, 3 daemon unreachable, 4 not found.
enum Exit {
    static let error: Int32 = 1
    static let unreachable: Int32 = 3
    static let notFound: Int32 = 4
}

struct AgtCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agco",
        abstract: L("Agent Companion — Claude Code sessions in the terminal."),
        version: AgtIdentity.version,
        subcommands: [SessionsCommand.self, AnalyticsCommand.self, ShowCommand.self, SearchCommand.self, ResumeCommandCommand.self,
                      OpenCommand.self, SleepCommand.self, WakeCommand.self, RestartCommand.self, EffortCommand.self, UseCommand.self, KeepCommand.self, UnkeepCommand.self, ArchiveCommand.self, UnarchiveCommand.self,
                      RestoreCommand.self, MoveCommand.self, DeleteCommand.self, MoveProjectCommand.self,
                      HibernateCommand.self, LeftoversCommand.self, RecapCommand.self, StallAlertCommand.self, ITermCommand.self, TerminalCommand.self, EditCommand.self, PointCommand.self, AnalyzeCommand.self,
                      TasksCommand.self, LLMCommand.self, MergeCommand.self, BusCommand.self, QuotasCommand.self, ProfilesCommand.self, ShellCommand.self, StatuslineReportCommand.self, ExportCommand.self, DestCommand.self, CostsCommand.self, MCPCommand.self, MCPRelayCommand.self, HooksCommand.self, HookCommand.self, RoomCommand.self, AskCommand.self, TeamCommand.self, KitCommand.self, SendCommand.self, IntegrationsCommand.self, ToolbeltCommand.self, EventsCommand.self, DaemonCommand.self])
}

struct JSONOption: ParsableArguments {
    @Flag(name: .long, help: ArgumentHelp(L("Stable JSON output, with schema_version."))) var json = false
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

/// Calls the daemon and maps errors to exit codes.
func daemonCall(_ method: String, _ params: JSONValue? = nil) -> JSONValue {
    do {
        return try AgtClient().call(method, params)
    } catch AgtClient.Failure.unreachable {
        fail(L(format: "the daemon does not answer (%@)", AgtPaths().socket.path), code: Exit.unreachable)
    } catch AgtClient.Failure.remote(let e) {
        fail(e.message, code: e.code == "not_found" ? Exit.notFound : Exit.error)
    } catch {
        fail("\(error)", code: Exit.error)
    }
}

struct DaemonCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon", abstract: L("Status and maintenance of the agcod daemon."),
        subcommands: [DaemonStatusCommand.self, DaemonReindexCommand.self, DaemonDiagnosticCommand.self])
}

/// `agco daemon diagnostic [--out file]`: report to attach to a bug report, with no transcript, token or email.
struct DaemonDiagnosticCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "diagnostic",
        abstract: L("Diagnostic report to attach to a bug report (no transcript, token or email)."))
    @Option(name: .long, help: ArgumentHelp(L("File to write it to (otherwise: standard output)."))) var out: String?
    func run() throws {
        let text = daemonCall("daemon.diagnostic")["text"]?.stringValue ?? ""
        guard let out else { print(text, terminator: ""); return }
        let path = (out as NSString).expandingTildeInPath
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        print(L(format: "diagnostic written: %@ — read it over before sending it", path))
    }
}

struct DaemonStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: L("Daemon status."))
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("daemon.status")
        if opts.json { printJSON(r); return }
        let st = try r.decode(DaemonStatus.self)
        print(L(format: "agcod %@ · pid %lld · up for %@", st.daemon_version, Int64(st.pid), formatDuration(st.uptime_s)))
        if let id = st.signed_identity {
            print(L(format: "schema %lld · protocol %lld · signature %@", st.schema_version, st.protocol_version, id))
        } else {
            print(L(format: "schema %lld · protocol %lld · no signature", st.schema_version, st.protocol_version))
        }
        print(L(format: "database %@", st.database))
        print(L(format: "%lld profiles · %lld sessions · %lld messages", st.profiles, st.sessions, st.messages))
        if let i = st.ingest {
            let state = i.running ? L(format: "running %lld/%lld", i.files_done, i.files_total) : L("idle")
            print(L(format: "ingestion: %@ · %lld errors", state, i.ingest_errors) +
                  (i.last_full_scan_ms.map { L(format: " · last full scan %lld ms", $0) } ?? ""))
            if !i.ignored_types.isEmpty {
                print(L(format: "ignored types: %@", i.ignored_types.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")))
            }
        }
    }
}

func formatDuration(_ s: Double) -> String {
    let t = Int(s)
    if t < 60 { return "\(t) s" }
    if t < 3600 { return "\(t / 60) min" }
    if t < 86400 { return "\(t / 3600) h \(t % 3600 / 60) min" }
    return L(format: "%lld d %lld h", t / 86400, t % 86400 / 3600)
}
