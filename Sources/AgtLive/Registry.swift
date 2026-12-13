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
    /// Remote Control session (`claude remote-control`, `/remote-control`): its identifier on claude.ai
    /// (`session_…`). Such a session is used from claude.ai or the phone, often with no terminal tab to go to.
    public var bridgeSessionId: String?

    enum K: String, CodingKey {
        case pid, sessionId, cwd, procStart, status, name, version, kind, updatedAt, statusUpdatedAt, waitingFor, messagingSocketPath
        case bridgeSessionId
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
        bridgeSessionId = try? c.decodeIfPresent(String.self, forKey: .bridgeSessionId)
    }

    /// Page of a Remote Control session on claude.ai, where it is read and answered.
    public var remoteURL: String? {
        guard let id = bridgeSessionId, id.hasPrefix("session_"),
              id.dropFirst("session_".count).allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return "https://claude.ai/code/\(id)"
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
}

public enum Registry {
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
