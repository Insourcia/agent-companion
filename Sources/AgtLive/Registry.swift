import AgtCore
import Foundation

/// Registry of live Claude Code sessions: `<profile>/sessions/<pid>.json` (spec §5.1).
/// `*.key` files are never opened; a dead entry is ignored, never deleted.
public struct RegistryEntry: Codable, Sendable, Hashable {
    public var pid: Int32
    public var sessionId: String
    public var cwd: String?
    public var procStart: String?
    public var status: String?
    public var name: String?
    public var version: String?
    public var kind: String?
    public var updatedAt: Int64?
    public var statusUpdatedAt: Int64?
    /// What the session is waiting for when `status` is `waiting`: `permission prompt`, `input needed`, `dialog open`,
    /// `sandbox request`, `worker request` (field written by Claude Code only during the wait).
    public var waitingFor: String?
    /// Socket for inter-session messaging: the `uds:<path>` address does not change when the session is renamed.
    public var messagingSocketPath: String?
    /// How the process was started: `cli` in a terminal, `sdk-cli` for a process driven by a program,
    /// such as the one `claude remote-control` spawns for each remote session.
    public var entrypoint: String?
    /// Remote session a `claude remote-control` process serves.
    public var bridgeSessionId: String?
    /// Background session this process displays instead of its own (left arrow on an empty prompt, `/bg`): its own
    /// conversation is stopped at that point, and its `status` no longer moves.
    public var parkedJobId: String?
    /// Id of a background session among Claude Code's jobs: the first 8 characters of its session id.
    public var jobId: String?
    /// Process Claude Code starts ahead of time for the next background session: it has no conversation yet.
    public var spare: Bool?

    /// A process `claude remote-control` started for a remote session: it has no terminal tab of its own.
    public var isRemoteBridge: Bool { entrypoint == "sdk-cli" && bridgeSessionId != nil }

    /// Started without a terminal: `claude -p`, the Agent SDK, or `claude remote-control`.
    public var isHeadless: Bool { entrypoint == "sdk-cli" }

    enum K: String, CodingKey {
        case pid, sessionId, cwd, procStart, status, name, version, kind, updatedAt, statusUpdatedAt, waitingFor, messagingSocketPath, entrypoint, bridgeSessionId,
             parkedJobId, jobId, spare
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
        procStart = try? c.decodeIfPresent(String.self, forKey: .procStart)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        version = try? c.decodeIfPresent(String.self, forKey: .version)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        updatedAt = try? c.decodeIfPresent(Int64.self, forKey: .updatedAt)
        statusUpdatedAt = try? c.decodeIfPresent(Int64.self, forKey: .statusUpdatedAt)
        waitingFor = try? c.decodeIfPresent(String.self, forKey: .waitingFor)
        messagingSocketPath = try? c.decodeIfPresent(String.self, forKey: .messagingSocketPath)
        entrypoint = try? c.decodeIfPresent(String.self, forKey: .entrypoint)
        bridgeSessionId = try? c.decodeIfPresent(String.self, forKey: .bridgeSessionId)
        parkedJobId = try? c.decodeIfPresent(String.self, forKey: .parkedJobId)
        jobId = try? c.decodeIfPresent(String.self, forKey: .jobId)
        spare = try? c.decodeIfPresent(Bool.self, forKey: .spare)
    }

    /// Rereads the registry entry for this PID.
    public static func reload(configDir: String, pid: Int32) -> RegistryEntry? {
        let f = (configDir as NSString).appendingPathComponent("sessions/\(pid).json")
        guard let d = FileManager.default.contents(atPath: f) else { return nil }
        return try? JSONDecoder().decode(RegistryEntry.self, from: d)
    }
}

public struct LiveSession: Sendable, Hashable {
    public var entry: RegistryEntry
    public var profileID: Int64
    public var configDir: String
    public var startSec: Int
    public var tty: String?
    /// Memory footprint (`phys_footprint`, the Memory column of Activity Monitor), compressed and swapped pages
    /// included. Resident size underestimates an idle session that macOS has compressed or swapped out.
    public var memory: Int64
    public var childrenMemory: Int64
    public var cpuMs: Int64
    /// Cumulative CPU time of live subprocesses (MCP servers, language servers, shells): it drops when
    /// one of them exits.
    public var childrenCpuMs: Int64 = 0
    public var children: [pid_t]
    /// What Claude Code's hooks have learned about the session (`agco hook`), if they are installed.
    public var hook: HookState? = nil
    /// Terminal session that displays this background session, folded into it (`ParkedSessions`).
    public var viewer: Viewer? = nil

    public struct Viewer: Sendable, Hashable {
        public var sessionID: String
        /// nil when the session has since been resumed in a tab of its own.
        public var tty: String?
    }

    /// Terminal where the user sees the session. `tty` stays the one of its own process: stopping or restarting
    /// a background session must type nothing in the terminal that displays it, where another process runs.
    public var shownTTY: String? { viewer?.tty ?? tty }
}

public enum Registry {
    /// Does a Claude Code process started with these arguments stay idle between turns, where the watch (`agco hook
    /// rewake`) can wake it? Not `claude -p` nor the Agent SDK: they end with their work, and wait for their pending hooks
    /// first. Measured on 2026-12-27 with 2.1.358: `claude -p` printed nothing until the watch stopped, up to 11 h 30, and
    /// a streaming process took 30 s more to exit. `claude remote-control` also starts its sessions with `--print`,
    /// but `--sdk-url` keeps them open.
    public static func waitsBetweenTurns(arguments: [String]) -> Bool {
        let flags = Set(arguments.map { $0.hasPrefix("--") ? String($0.prefix { $0 != "=" }) : $0 })
        return flags.contains("--sdk-url") || flags.isDisjoint(with: ["-p", "--print", "--input-format", "--output-format"])
    }

    public static func entries(configDir: String) -> [RegistryEntry] {
        let dir = (configDir as NSString).appendingPathComponent("sessions")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        var out: [RegistryEntry] = []
        let dec = JSONDecoder()
        for n in names where n.hasSuffix(".json") && Int32(n.dropLast(5)) != nil {
            guard let d = FileManager.default.contents(atPath: (dir as NSString).appendingPathComponent(n)),
                  let e = try? dec.decode(RegistryEntry.self, from: d) else { continue }
            out.append(e)
        }
        return out
    }

    /// Live sessions of all the given profiles: the process exists and its start time
    /// matches `procStart`. `table`: process table already read by the caller for the same pass.
    public static func live(profiles: [ProfileRow], table given: [Processes.Info]? = nil) -> [LiveSession] {
        let table = given ?? Processes.all()
        let byPID = Dictionary(table.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [LiveSession] = []
        for p in profiles where p.enabled {
            for e in entries(configDir: p.configDir) {
                guard let info = byPID[e.pid], Processes.isAlive(e.pid),
                      Processes.matches(procStart: e.procStart, startSec: info.startSec) else { continue }
                // A headless process with no transcript showed as an empty "Untitled session": a remote-control
                // process waiting for its first message, or a script running `claude -p --no-session-persistence`
                // (seen 21/12: six at once from a batch run). It appears once its transcript exists.
                if e.isHeadless && !hasTranscript(e.sessionId, configDir: p.configDir) { continue }
                let kids = Processes.descendants(of: e.pid, in: table)
                let u = Processes.usage(e.pid)
                let kidsUsage = kids.compactMap { Processes.usage($0.pid) }
                out.append(LiveSession(entry: e, profileID: p.id, configDir: p.configDir, startSec: info.startSec,
                                       tty: info.tty, memory: u?.footprint ?? 0, childrenMemory: kidsUsage.reduce(0) { $0 + $1.footprint },
                                       cpuMs: u?.cpuMs ?? 0, childrenCpuMs: kidsUsage.reduce(0) { $0 + $1.cpuMs },
                                       children: kids.map(\.pid)))
            }
        }
        return out
    }

    /// `<configDir>/projects/<folder>/<id>.jsonl`, the folder being encoded by Claude Code: searched, not re-encoded.
    static func hasTranscript(_ id: String, configDir: String) -> Bool {
        let projects = (configDir as NSString).appendingPathComponent("projects")
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).contains {
            fm.fileExists(atPath: (projects as NSString).appendingPathComponent("\($0)/\(id).jsonl"))
        }
    }

    /// `CLAUDE_CONFIG_DIR` values seen in the environment of live `claude` processes (§4.1).
    public static func configDirsInUse() -> Set<String> {
        var dirs = Set<String>()
        for p in Processes.all() where p.comm == "claude" || p.comm.hasPrefix("claude") {
            if let d = Processes.environment(p.pid)["CLAUDE_CONFIG_DIR"], !d.isEmpty {
                dirs.insert(normalizeCwd(d))
            }
        }
        return dirs
    }
}
