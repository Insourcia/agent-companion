import AgtCore
import Foundation

/// Registre des sessions vivantes de Claude Code : `<profil>/sessions/<pid>.json` (spec §5.1).
/// Les fichiers `*.key` ne sont jamais ouverts ; une entrée morte est ignorée, jamais supprimée.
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
    /// Ce que la session attend quand `status` vaut `waiting` : `permission prompt`, `input needed`, `dialog open`,
    /// `sandbox request`, `worker request` (champ écrit par Claude Code seulement pendant l'attente).
    public var waitingFor: String?
    /// Socket de la messagerie entre sessions : l'adresse `uds:<chemin>` ne change pas quand la session est renommée.
    public var messagingSocketPath: String?

    enum K: String, CodingKey { case pid, sessionId, cwd, procStart, status, name, version, kind, updatedAt, statusUpdatedAt, waitingFor, messagingSocketPath }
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
    }

    /// Relit l'entrée du registre pour ce PID.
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
    /// Empreinte mémoire (`phys_footprint`, la colonne Mémoire du Moniteur d'activité), pages compressées et
    /// swappées comprises. Le résident sous-estime une session inactive, que macOS a compressée ou envoyée au swap.
    public var memory: Int64
    public var childrenMemory: Int64
    public var cpuMs: Int64
    /// Temps CPU cumulé des sous-processus vivants (serveurs MCP, serveurs de langage, shells) : il baisse quand
    /// l'un d'eux se termine.
    public var childrenCpuMs: Int64 = 0
    public var children: [pid_t]
    /// Ce que les hooks de Claude Code ont appris de la session (`agco hook`), s'ils sont installés.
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

    /// Sessions vivantes de tous les profils donnés : le processus existe et son heure de démarrage
    /// correspond à `procStart`.
    public static func live(profiles: [ProfileRow]) -> [LiveSession] {
        let table = Processes.all()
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

    /// Valeurs de `CLAUDE_CONFIG_DIR` vues dans l'environnement des processus `claude` vivants (§4.1).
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
