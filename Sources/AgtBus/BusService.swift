import AgtCore
import Foundation
import GRDB

/// Module bus du démon (spec §8) : un lecteur `nats sub --stream` par bus actif, le bus local
/// (`nats-server -js` sur 127.0.0.1), l'envoi par les scripts d'équipe.
///
/// Garde-fou : un bus d'équipe trouvé dans `~/.agent-bus` n'est lu qu'une fois activé dans l'app
/// (`bus.enabled`), jamais d'office.
public final class BusService: @unchecked Sendable {
    public struct State: Sendable {
        public var bus: String
        public var local: Bool
        public var enabled: Bool
        /// `connecte`, `injoignable`, `arrete`.
        public var status: String
        public var detail: String?
        public var url: String
        public var identity: String
    }

    let db: DatabasePool
    let supportDir: URL
    public let natsPath: String
    public let natsServerPath: String
    /// Racine des bus d'équipe (`AGENT_BUS_HOME`, par défaut `~/.agent-bus`).
    public let teamHome: URL
    public var onChange: ([String]) -> Void = { _ in }
    /// Message nouveau adressé à ce poste, arrivé en direct (pas pendant le rattrapage), avec son heure dans le flux (ms).
    /// Message reçu : bus, fil, enveloppe, date d'envoi, et sa référence `<bus>/<flux>/<séquence>` (`room_inbox.ref`).
    public var onIncoming: (BusConfig, String, BusEnvelope, Int64, String) -> Void = { _, _, _, _, _ in }
    public var enabledBuses: () -> Set<String> = { [] }
    public var localEnabled: () -> Bool = { false }
    public var localPort: () -> Int = { 4250 }
    /// Équipes de l'espace vues comme des bus (`BusConfig.espace`), et leur canal chiffré.
    public var espaceConfigs: () -> [BusConfig] = { [] }
    public var espaceChannel: (BusConfig) -> EspaceChannel? = { _ in nil }
    /// Équipes de l'espace dont l'utilisateur a coupé le bus (actives sinon : les rejoindre vaut accord).
    public var espaceOff: () -> Set<String> = { [] }

    let q = DispatchQueue(label: "agco.bus")
    private var readers: [String: BusReader] = [:]
    private var states: [String: State] = [:]
    private var server: Process?
    private var timer: DispatchSourceTimer?
    private let startedAt = nowMs()
    private var espaceNames: [String] = []
    /// Fil désigné par l'app à l'envoi, en attendant que le message revienne par le flux : le format du bus ne
    /// porte pas le fil. Clé : bus, destinataire, étiquette de la session émettrice.
    private var threadHints: [String: (thread: String, at: Int64)] = [:]
    private let hintsLock = NSLock()

    private static func hintKey(_ bus: String, to: String, tag: String?) -> String { "\(bus)|\(to)|\(tag ?? "")" }

    private func noteHint(_ bus: String, to: String, session: (id: String, cwd: String)?, thread: String?) {
        guard let thread, !thread.isEmpty, to != "all" else { return }
        hintsLock.withLock { threadHints[Self.hintKey(bus, to: to, tag: session.map { String($0.id.prefix(8)) })] = (thread, nowMs()) }
    }

    /// L'indice sert une fois, dans les deux minutes.
    private func takeHint(_ bus: String, env: BusEnvelope) -> String? {
        hintsLock.withLock {
            let now = nowMs()
            threadHints = threadHints.filter { now - $0.value.at < 120_000 }
            return threadHints.removeValue(forKey: Self.hintKey(bus, to: env.recipient, tag: env.senderTag))?.thread
        }
    }

    public init(db: DatabasePool, supportDir: URL, helpersDir: URL?, teamHome: URL? = nil) {
        self.db = db
        self.supportDir = supportDir
        let env = ProcessInfo.processInfo.environment
        func helper(_ n: String, systemFirst: Bool = false) -> String {
            let system = ["/opt/homebrew/bin/\(n)", "/usr/local/bin/\(n)"].first { FileManager.default.isExecutableFile(atPath: $0) }
            if systemFirst, let system { return system }
            if let d = helpersDir, FileManager.default.isExecutableFile(atPath: d.appendingPathComponent(n).path) { return d.appendingPathComponent(n).path }
            return system ?? n
        }
        // Client : celui du système d'abord. C'est celui des scripts d'équipe, et sur ce Mac seul ce chemin joint le
        // serveur d'équipe par tailmix (une copie du même binaire, ou celui de l'app, échoue : écart 62).
        natsPath = env["AGT_NATS"] ?? helper("nats", systemFirst: true)
        natsServerPath = env["AGT_NATS_SERVER"] ?? helper("nats-server")
        self.teamHome = teamHome ?? URL(fileURLWithPath: env["AGT_AGENT_BUS_HOME"] ?? (NSHomeDirectory() + "/.agent-bus"), isDirectory: true)
    }

    // MARK: Configuration

    public static var defaultIdentity: String { NSUserName().lowercased() }

    public var localHome: URL { supportDir.appendingPathComponent("bus", isDirectory: true) }

    /// Bus d'équipe déclarés (actifs ou non).
    public func teamConfigs() -> [BusConfig] { BusConfig.discover(home: teamHome, fallbackIdentity: Self.defaultIdentity) }

    /// Config du bus local, écrite au premier lancement sous `bus/buses/local/config` (format des scripts).
    public func localConfig() -> BusConfig {
        let dir = localHome.appendingPathComponent("buses/local", isDirectory: true)
        let url = "nats://127.0.0.1:\(localPort())"
        let cfgFile = dir.appendingPathComponent("config")
        let kv = (try? String(contentsOf: cfgFile, encoding: .utf8)).map(BusConfig.parseAssignments) ?? [:]
        let id = kv["BUS_ID"].flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultIdentity
        if kv["BUS_URL"] != url {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let text = """
            # Bus local d'Agent Companion : écrit par l'app, lu aussi par agent-bus-say.sh (AGENT_BUS_HOME).
            BUS_ID="\(id)"
            BUS_URL="\(url)"
            STREAM="AGENTS"
            BUS_MARKER=""

            """
            try? text.write(to: cfgFile, atomically: true, encoding: .utf8)
        }
        return BusConfig(name: "local", identity: id, url: url, stream: "AGENTS", marker: "", dir: dir, home: localHome, local: true)
    }

    /// Bus actifs : bus d'équipe activés, équipes de l'espace non coupées, plus le bus local s'il est lancé.
    public func activeConfigs() -> [BusConfig] {
        let on = enabledBuses(), off = espaceOff()
        return teamConfigs().filter { on.contains($0.name) } + espaceConfigs().filter { !off.contains($0.name) }
            + (localEnabled() ? [localConfig()] : [])
    }

    public func config(_ name: String) throws -> BusConfig {
        if name == "local" { return localConfig() }
        guard let c = teamConfigs().first(where: { $0.name == name }) ?? espaceConfigs().first(where: { $0.name == name }) else {
            throw AgtError.notFound("bus \(name) inconnu")
        }
        return c
    }

    public func currentStates() -> [State] {
        q.sync {
            let active = Set(activeConfigs().map(\.name))
            var out: [State] = (teamConfigs() + espaceConfigs()).map { c in
                states[c.name] ?? State(bus: c.name, local: false, enabled: active.contains(c.name), status: "arrete", detail: nil, url: c.url, identity: c.identity)
            }
            if localEnabled() {
                let c = localConfig()
                out.append(states["local"] ?? State(bus: "local", local: true, enabled: true, status: "arrete", detail: nil, url: c.url, identity: c.identity))
            }
            return out.map { var s = $0; s.enabled = active.contains(s.bus); return s }
        }
    }

    // MARK: Cycle

    public func start() {
        q.async { self.reconcile() }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { [weak self] in self?.periodic() }
        t.resume()
        timer = t
    }

    /// Arrêt du démon : lecteurs et serveur local s'arrêtent avec lui (un nats-server orphelin garderait le port).
    public func shutdown() {
        q.sync {
            for r in readers.values { r.stop() }
            readers = [:]
            stopLocalServer()
        }
    }

    /// Réglages changés : démarre ou arrête les lecteurs et le serveur local.
    public func refresh() { q.async { self.reconcile() } }

    private func reconcile() {
        if localEnabled() { startLocalServer() } else { stopLocalServer() }
        let active = activeConfigs()
        let names = Set(active.map(\.name))
        for (name, r) in readers where !names.contains(name) {
            r.stop()
            readers[name] = nil
            states[name] = nil
        }
        espaceNames = espaceConfigs().map(\.name)
        for c in active where readers[c.name] == nil || readers[c.name]?.cfg != c {
            // Équipe de l'espace : pas de lecteur tant que ce Mac ne peut pas lire le registre (invitation pas encore
            // approuvée, Mac à confirmer) ; sinon les messages lus entre-temps seraient perdus pour cette session.
            if c.espace != nil {
                do {
                    guard let ch = espaceChannel(c) else { throw AgtError.refused("canal chiffré indisponible") }
                    _ = try ch.snapshot()
                } catch {
                    readers[c.name]?.stop()
                    readers[c.name] = nil
                    states[c.name] = State(bus: c.name, local: false, enabled: true, status: "injoignable",
                                           detail: "registre de l'équipe : \(error)", url: c.url, identity: c.identity)
                    continue
                }
            }
            readers[c.name]?.stop()
            refileOnce(c)
            let r = BusReader(cfg: c, nats: natsPath, queue: q)
            r.nextSeq = { [weak self, weak r] in
                let db = (try? self?.db.read { try BusStore.nextSeq($0, bus: c) }) ?? nil
                let seen = (r?.lastSeen ?? 0) > 0 ? r!.lastSeen + 1 : nil
                switch (db, seen) {
                case let (a?, b?): return max(a, b)
                case let (a, b): return a ?? b
                }
            }
            r.onMessage = { [weak self] m in self?.receive(c, m) }
            r.onState = { [weak self] st, detail in self?.setState(c, st, detail) }
            readers[c.name] = r
            states[c.name] = State(bus: c.name, local: c.local, enabled: true, status: "arrete", detail: nil, url: c.url, identity: c.identity)
            r.start()
        }
        onChange(["bus_threads"])
    }

    /// Une fois par bus : les messages sortants que l'ancienne règle avait rangés dans « le dernier fil du
    /// correspondant » retrouvent leur fil (`BusStore.refilePlan`). Chaque déplacement est journalisé.
    private func refileOnce(_ c: BusConfig) {
        guard c.espace == nil else { return }
        let key = "bus.reclassement.1.\(c.name)"
        guard ((try? db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM settings WHERE key=?", arguments: [key]) }) ?? nil) != true else { return }
        try? BusStore.refreshClaims(db, bus: c)
        let receipts = BusReceipts.read(c)
        do {
            let moved = try db.write { db -> [BusStore.Refile] in
                let moved = try BusStore.refile(db, bus: c, receipts: receipts)
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [key, "\(moved.count)"])
                return moved
            }
            for m in moved {
                AgtLog.shared.info("bus \(c.name) : message \(m.seq) de \(m.sender) remis dans le fil #\(m.to), \(m.why.rawValue) (était dans #\(m.from))")
            }
            if !moved.isEmpty { onChange(["bus_messages", "bus_threads"]) }
        } catch {
            AgtLog.shared.error("bus \(c.name) : reclassement des fils : \(error)")
        }
    }

    private func periodic() {
        // Équipe rejointe ou quittée, Mac enfin inscrit au registre : les lecteurs suivent.
        if espaceConfigs().map(\.name) != espaceNames || activeConfigs().contains(where: { $0.espace != nil && readers[$0.name] == nil }) {
            reconcile()
        }
        var adopted = 0
        for c in activeConfigs() {
            try? BusStore.refreshClaims(db, bus: c)
            if c.espace == nil { adopted += (try? BusStore.adoptAnswered(db, bus: c, since: nowMs() - 7 * 86_400_000)) ?? 0 }
            watchdog(c)
        }
        onChange(adopted > 0 ? ["bus_messages", "bus_threads"] : ["bus_threads"])
    }

    /// Un consommateur éphémère peut disparaître sans que `nats sub` s'en aperçoive (vu au jalon 5) :
    /// si le flux a avancé au-delà de ce que le lecteur a vu, deux relevés de suite, on relance le lecteur.
    private func watchdog(_ c: BusConfig) {
        guard let r = readers[c.name], r.connected else { return }
        let (st, out) = runNats(c.conn.args + ["stream", "info", c.stream, "--json", "--timeout", "6s"], env: c.conn.env, timeout: 8)
        guard st == 0, let d = out.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let state = o["state"] as? [String: Any], let last = (state["last_seq"] as? NSNumber)?.int64Value else { return }
        let seen = max(r.lastSeen, ((try? db.read { try BusStore.nextSeq($0, bus: c) }) ?? nil).map { $0 - 1 } ?? 0)
        if last > seen {
            r.lagging += 1
            if r.lagging >= 2 {
                AgtLog.shared.info("bus \(c.name) : le lecteur n'a rien vu après la séquence \(seen) (flux à \(last)) : relance")
                r.lagging = 0
                r.restart()
            }
        } else {
            r.lagging = 0
        }
    }

    private func setState(_ c: BusConfig, _ status: String, _ detail: String?) {
        let before = states[c.name]?.status
        states[c.name] = State(bus: c.name, local: c.local, enabled: true, status: status, detail: detail, url: c.url, identity: c.identity)
        if status == "injoignable", before != "injoignable" {
            // Démarrage à froid sans NATS : on relit les journaux des scripts, s'il n'y a rien du flux.
            let n = (try? db.write { db -> Int in
                let hasStream = try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_messages WHERE bus_id=? AND stream=? LIMIT 1", arguments: [c.name, c.stream]) ?? false
                return hasStream ? 0 : try BusStore.importLogs(db, bus: c)
            }) ?? 0
            if n > 0 { AgtLog.shared.info("bus \(c.name) injoignable : \(n) messages relus dans inbox.log et sent.log") }
        }
        if before != status { AgtLog.shared.info("bus \(c.name) : \(status)\(detail.map { " (\($0))" } ?? "")") }
        onChange(["bus_threads"])
    }

    private func receive(_ c: BusConfig, _ m: StreamMessage) {
        let text: String
        if c.espace != nil {
            guard let t = openEspace(c, m) else { return }
            text = t
        } else {
            text = m.data
        }
        guard let env = BusEnvelope.parse(text) else {
            AgtLog.shared.info("bus \(c.name) : message \(m.seq) hors format, ignoré")
            return
        }
        // Message de ce poste : son fil dépend de ce que sa session tient et a reçu. Les liaisons sont relues avant
        // (hors de l'écrivain), les réservations des scripts aussi, et le fil désigné par l'app à l'envoi est repris.
        let outgoing = env.senderName == c.identity && env.recipient != "all"
        var hint: String?
        var receipts = BusReceipts.none
        if outgoing {
            try? BusStore.refreshClaims(db, bus: c)
            hint = takeHint(c.name, env: env)
            if c.espace == nil { receipts = BusReceipts.read(c) }
        }
        var thread: String?
        do {
            thread = try db.write { db -> String? in
                try BusStore.dropLogRows(db, bus: c)
                return try BusStore.insert(db, bus: c, stream: m.stream, seq: m.seq, subject: m.subject, ts: m.ts, env: env,
                                           hint: hint, receipts: receipts)
            }
        } catch {
            AgtLog.shared.error("bus \(c.name) : écriture du message \(m.seq) : \(error)")
        }
        guard let thread else { return }
        onChange(["bus_messages", "bus_threads"])
        // Le script lie le fil qu'il a retenu juste après avoir publié : deux relectures rapprochées remettent le
        // message dans ce fil s'il n'y est pas.
        if outgoing, c.espace == nil, env.senderTag != nil, m.ts >= startedAt - 120_000 {
            for delay in [3.0, 10.0] {
                q.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    let rebound = (try? BusStore.refreshClaims(self.db, bus: c)) ?? false
                    // Le fil choisi par le script n'est plus suivi : l'ancien bus est abandonné, et sa règle (le dernier
                    // message relevé) rangeait une information dans la conversation d'une autre.
                    if rebound { self.onChange(["bus_messages", "bus_threads"]) }
                }
            }
        }
        if env.recipient == c.identity, env.senderName != c.identity, m.ts >= startedAt - 120_000 {
            onIncoming(c, thread, env, m.ts, "\(c.name)/\(m.stream)/\(m.seq)")
        }
    }

    /// Message d'une équipe de l'espace : déchiffré, et confronté à l'appareil qui l'a signé (le nom de l'expéditeur
    /// dans l'enveloppe doit être celui de son compte ; une diffusion vient de `msg.equipe`, un message direct de
    /// `msg.direct`). nil s'il ne concerne pas ce Mac ou s'il est refusé.
    private func openEspace(_ c: BusConfig, _ m: StreamMessage) -> String? {
        guard let ch = espaceChannel(c) else { return nil }
        do {
            guard let o = try ch.openMessage(Data(m.data.utf8), subject: m.subject) else { return nil }
            if let why = replayRefusal(c, id: o.id, sentAt: o.sentAt, m) {
                AgtLog.shared.info("bus \(c.name) : message \(m.seq) de \(o.author) refusé, \(why)")
                return nil
            }
            let text = o.text, author = o.author
            guard let env = BusEnvelope.parse(text) else { return text }
            guard env.senderName == author, (env.recipient == "all") == (m.subject == EspaceChannel.teamSubject) else {
                AgtLog.shared.info("bus \(c.name) : message \(m.seq) signé par \(author) mais adressé « \(env.sender)>\(env.recipient) » : refusé")
                return nil
            }
            return text
        } catch {
            AgtLog.shared.info("bus \(c.name) : message \(m.seq) illisible : \(error)")
            return nil
        }
    }

    /// Garde contre le rejeu d'une équipe, gardée d'un lancement à l'autre dans les réglages (`espace.rejeu.<bus>`).
    /// Appelée depuis la file du lecteur, un message à la fois.
    private var replayGuards: [String: EspaceReplayGuard] = [:]

    private func replayRefusal(_ c: BusConfig, id: String, sentAt: Int64, _ m: StreamMessage) -> String? {
        let key = "espace.rejeu.\(c.name)"
        var g = replayGuards[c.name] ?? {
            let saved = (try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }) ?? nil
            return saved.flatMap { try? JSONDecoder().decode(EspaceReplayGuard.self, from: Data($0.utf8)) } ?? EspaceReplayGuard()
        }()
        let before = g
        let why = g.refusal(id: id, sentAt: sentAt, streamAt: m.ts, seq: m.seq)
        replayGuards[c.name] = g
        if g != before, let data = try? JSONEncoder().encode(g) {
            try? db.write {
                try $0.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [key, String(decoding: data, as: UTF8.self)])
            }
        }
        return why
    }

    // MARK: Bus local

    private func startLocalServer() {
        if let s = server, s.isRunning { return }
        let c = localConfig()
        if pingStream(c) { setState(c, "connecte", nil); return }   // serveur déjà là (démon relancé)
        let store = localHome.appendingPathComponent("js", isDirectory: true)
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: natsServerPath)
        p.arguments = ["-js", "-a", "127.0.0.1", "-p", "\(localPort())", "-sd", store.path, "-n", "agent-companion-local"]
        let log = localHome.appendingPathComponent("nats-server.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: log) { h.seekToEndOfFile(); p.standardOutput = h; p.standardError = h }
        do {
            try p.run()
            server = p
            AgtLog.shared.info("bus local : nats-server lancé sur 127.0.0.1:\(localPort()) (pid \(p.processIdentifier))")
        } catch {
            AgtLog.shared.error("bus local : nats-server introuvable ou refusé (\(natsServerPath)) : \(error)")
            return
        }
        for _ in 0..<40 {
            if pingStream(c) { return }
            if ensureStream(c) { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        AgtLog.shared.error("bus local : flux AGENTS non créé")
    }

    private func stopLocalServer() {
        guard let s = server else { return }
        if s.isRunning { s.terminate() }
        server = nil
        AgtLog.shared.info("bus local : nats-server arrêté")
    }

    func runNats(_ args: [String], env: [String: String] = [:], timeout: TimeInterval = 5) -> (Int32, String) {
        NatsCLI.run(natsPath, args, env: env, timeout: timeout)
    }

    private func pingStream(_ c: BusConfig) -> Bool {
        runNats(["--server", c.url, "stream", "info", c.stream, "--json", "--timeout", "2s"], timeout: 4).0 == 0
    }

    private func ensureStream(_ c: BusConfig) -> Bool {
        runNats(["--server", c.url, "stream", "add", c.stream, "--subjects", "agents.>", "--storage", "file",
                 "--retention", "limits", "--max-age", "30d", "--defaults", "--timeout", "2s"], timeout: 5).0 == 0
    }

    // MARK: Envoi

    /// Script d'envoi : celui de la racine du bus, sinon celui de `~/.agent-bus/hooks` (lu, jamais modifié).
    public func script(_ name: String, for c: BusConfig) -> String? {
        let candidates = [c.home.appendingPathComponent("hooks/\(name)").path, teamHome.appendingPathComponent("hooks/\(name)").path]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public struct SendResult: Sendable { public var output: String; public var via: String }

    /// Envoie par `agent-bus-say.sh` (ou `agent-bus-file.sh put` pour un fichier). Le refus du script remonte tel quel.
    /// Sans script, le bus local publie lui-même au même format (règle des 4000 caractères comprise).
    public func send(bus name: String, to: String, text: String, scope: String?, thread: String?, file: String?,
                     session: (id: String, cwd: String)?) throws -> SendResult {
        let c = try config(name)
        if file == nil { noteHint(c.name, to: to, session: session, thread: thread) }
        if c.espace != nil {
            if let file { return try sendEspaceFile(c, to: to, path: file, note: text, scope: scope, session: session) }
            return try publishEspace(c, to: to, text: text, scope: scope, session: session)
        }
        let scriptName = file == nil ? "agent-bus-say.sh" : "agent-bus-file.sh"
        guard let sh = script(scriptName, for: c) else {
            guard c.local, file == nil else { throw AgtError.refused("\(scriptName) introuvable : ni \(c.home.path)/hooks ni \(teamHome.path)/hooks") }
            return try publishNative(c, to: to, text: text, scope: scope, session: session)
        }
        var args = [sh]
        if let file {
            args += ["put", file, "--bus", c.name, "--to", to]
            if let scope, !scope.isEmpty { args += ["--scope", scope] }
            if !text.isEmpty { args += ["--note", text] }
        } else {
            args += ["--bus", c.name]
            if let scope, !scope.isEmpty { args += ["--scope", scope] }
            // Un fil ouvert par une session de ce poste n'existe pas pour les scripts : leur `--thread` lie une
            // session du correspondant.
            if let thread, !thread.isEmpty, BusThreads.ownTag(thread, remote: to) == nil { args += ["--thread", thread] }
            args += [to, text]
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = args
        let cwd = session?.cwd ?? NSHomeDirectory()
        p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: cwd) ? cwd : NSHomeDirectory())
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE") && !$0.key.hasPrefix("AGENT_BUS") && !$0.key.hasPrefix("AGT_") }
        env["AGENT_BUS_HOME"] = c.home.path
        let natsDir = (natsPath as NSString).deletingLastPathComponent
        env["PATH"] = [natsDir, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].filter { !$0.isEmpty }.joined(separator: ":")
        if let sid = session?.id { env["CLAUDE_CODE_SESSION_ID"] = sid }
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        try p.run()
        nonisolated(unsafe) var errData = Data()
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
        let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit(); killer.cancel(); g.wait()
        let e = String(decoding: errData, as: UTF8.self)
        let all = [e, o].filter { !$0.isEmpty }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.terminationStatus == 0 else { throw AgtError.refused(all.isEmpty ? "\(scriptName) : code \(p.terminationStatus)" : all) }
        return SendResult(output: all, via: (sh as NSString).lastPathComponent)
    }

    /// Corps au format des scripts (`AAAA-MM-JJ nom@dépôt#session>destinataire [portée]: texte`), avec leurs règles :
    /// 4000 caractères au plus, portée en `a-z 0-9 . _ -`.
    static func envelopeText(identity: String, to: String, text: String, scope: String?, session: (id: String, cwd: String)?) throws -> String {
        guard text.count <= 4000 else {
            throw AgtError.refused("REFUSÉ : \(text.count) caractères pour un maximum de 4000. Rien n'a été envoyé.")
        }
        if let scope, scope.range(of: "^[a-zA-Z0-9_.-]+$", options: .regularExpression) == nil {
            throw AgtError.refused("REFUSÉ : scope « \(scope) » invalide (a-z, 0-9, . _ - uniquement).")
        }
        let repo = session.map { ($0.cwd as NSString).lastPathComponent } ?? ""
        let from = identity + (repo.isEmpty ? "" : "@\(repo.replacingOccurrences(of: " ", with: "_"))") + (session.map { "#\($0.id.prefix(8))" } ?? "")
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"; day.locale = Locale(identifier: "en_US_POSIX")
        return "\(day.string(from: Date())) \(from)>\(to)\(scope.map { $0.isEmpty ? "" : " [\($0)]" } ?? ""): \(text)"
    }

    /// Équipe de l'espace : chiffré pour l'équipe (`all`) ou pour les Mac du destinataire et les siens, puis publié
    /// avec accusé de JetStream (le message est rangé dans le flux, ou l'envoi échoue).
    private func publishEspace(_ c: BusConfig, to: String, text: String, scope: String?, session: (id: String, cwd: String)?) throws -> SendResult {
        guard let ch = espaceChannel(c) else { throw AgtError.refused("ÉCHEC : équipe \(c.label) : canal chiffré indisponible. Message NON envoyé.") }
        let msg = try Self.envelopeText(identity: c.identity, to: to, text: text, scope: scope, session: session)
        let sealed: (subject: String, payload: Data)
        do { sealed = try ch.sealMessage(msg, to: to) } catch { throw AgtError.refused("REFUSÉ : \(error). Rien n'a été envoyé.") }
        let (st, out) = runNats(c.conn.args + ["pub", "--jetstream", "--no-templates", sealed.subject, String(decoding: sealed.payload, as: UTF8.self)],
                                env: c.conn.env, timeout: 10)
        guard st == 0 else { throw AgtError.refused("ÉCHEC : espace injoignable (\(TeamKV.failure(out))). Message NON envoyé.") }
        return SendResult(output: "envoyé chiffré à \(to) sur « \(c.label) » (\(text.count) car.)", via: "espace")
    }

    // MARK: Envois de l'espace

    /// Envois (sessions, fichiers) d'une équipe de l'espace.
    public func espaceSends(bus name: String) throws -> EspaceSends {
        let c = try config(name)
        guard c.espace != nil else { throw AgtError.invalid("\(name) n'est pas une équipe de l'espace") }
        guard let ch = espaceChannel(c) else { throw AgtError.refused("équipe \(c.label) : canal chiffré indisponible") }
        return EspaceSends(nats: natsPath, conn: c.conn, channel: ch)
    }

    public struct EspaceSendResult: Sendable { public var id: String; public var size: Int; public var output: String }

    /// Range l'envoi, puis l'annonce au destinataire par un message qui porte `envoi:<id>`. L'annonce ne part
    /// qu'après le dépôt réussi, et un dépôt dont l'annonce échoue est retiré : jamais de pointeur vers rien, ni
    /// d'objet que personne ne cherchera.
    public func sendEspace(bus name: String, content: EnvoiContent, scope: String?, session: (id: String, cwd: String)?) throws -> EspaceSendResult {
        let c = try config(name)
        let sends = try espaceSends(bus: name)
        let (id, size) = try sends.put(content)
        do {
            let r = try publishEspace(c, to: content.to, text: EspaceSends.announcement(content, id: id, size: size), scope: scope, session: session)
            AgtLog.shared.info("bus \(c.name) : envoi \(id.prefix(8)) (\(content.kind.rawValue), \(size) octets) pour \(content.to)")
            return EspaceSendResult(id: id, size: size, output: r.output)
        } catch {
            try? sends.delete(id)
            throw error
        }
    }

    /// Fichier déposé sur une équipe de l'espace : chiffré comme un envoi, puis annoncé.
    private func sendEspaceFile(_ c: BusConfig, to: String, path: String, note: String, scope: String?, session: (id: String, cwd: String)?) throws -> SendResult {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw AgtError.refused("REFUSÉ : \(path) n'est pas un fichier. Rien n'a été envoyé.")
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size <= EspaceSends.maxBytes else {
            throw AgtError.refused("REFUSÉ : \(size >> 20) Mo pour un maximum de \(EspaceSends.maxBytes >> 20) Mo. Rien n'a été envoyé.")
        }
        let content = EnvoiContent(kind: .fichier, to: to, name: url.lastPathComponent, note: note.isEmpty ? nil : note, file: try Data(contentsOf: url))
        let r = try sendEspace(bus: c.name, content: content, scope: scope, session: session)
        return SendResult(output: "fichier « \(url.lastPathComponent) » déposé chiffré pour \(to) (\(EnvoiPointer.format(r.id))) ; \(r.output)", via: "espace")
    }

    private func publishNative(_ c: BusConfig, to: String, text: String, scope: String?, session: (id: String, cwd: String)?) throws -> SendResult {
        let msg = try Self.envelopeText(identity: c.identity, to: to, text: text, scope: scope, session: session)
        let subject = to == "all" ? "agents.broadcast" : "agents.\(c.identity).to.\(to)"
        let (st, out) = runNats(["--server", c.url, "pub", subject, msg], timeout: 10)
        guard st == 0 else { throw AgtError.refused("ÉCHEC : bus injoignable (\(c.url)). Message NON envoyé. \(out)") }
        return SendResult(output: "envoyé sur \(subject) via « \(c.name) » (\(text.count) car.)", via: "nats pub")
    }
}

/// Un `nats sub --stream` qui tourne tant que le bus est actif, relancé avec un délai croissant s'il meurt.
final class BusReader: @unchecked Sendable {
    let cfg: BusConfig
    let nats: String
    let queue: DispatchQueue
    var nextSeq: () -> Int64? = { nil }
    var onMessage: (StreamMessage) -> Void = { _ in }
    var onState: (String, String?) -> Void = { _, _ in }
    private var process: Process?
    private var stopped = false
    private var backoff: TimeInterval = 2
    /// Dernière séquence reçue, pertinente ou non (le magasin ne garde que ce qui concerne ce poste).
    var lastSeen: Int64 = 0
    var connected = false
    var lagging = 0
    private var restarting = false

    init(cfg: BusConfig, nats: String, queue: DispatchQueue) { self.cfg = cfg; self.nats = nats; self.queue = queue }

    func start() {
        guard !stopped else { return }
        var args = cfg.conn.args + ["sub", "--stream", cfg.stream, cfg.subjects, "--translate", "/usr/bin/base64", "--no-ack"]
        if let n = nextSeq() { args += ["--start-sequence", "\(n)"] } else { args += ["--since", "720h"] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nats)
        p.arguments = args
        if let e = cfg.conn.environment() { p.environment = e }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        nonisolated(unsafe) var parser = SubOutputParser()
        nonisolated(unsafe) var buffer = Data()
        nonisolated(unsafe) var errText = ""
        connected = false
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self, !chunk.isEmpty else { return }
            self.queue.async {
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    let m = parser.feed(line)
                    if parser.subscribed, !self.connected {
                        self.connected = true
                        self.backoff = 2
                        self.onState("connecte", nil)
                    }
                    if let m {
                        self.connected = true
                        self.lastSeen = max(self.lastSeen, m.seq)
                        self.onMessage(m)
                    }
                }
            }
        }
        // « Subscribing to subject … » arrive sur la sortie d'erreur : c'est le signe que le consommateur est en place.
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            let text = String(decoding: d, as: UTF8.self)
            errText = String((errText + text).suffix(600))
            if text.contains("Subscribing to subject"), let self {
                self.queue.async {
                    guard !self.connected else { return }
                    self.connected = true
                    self.backoff = 2
                    self.onState("connecte", nil)
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                self.connected = false
                if self.restarting {
                    self.restarting = false
                    self.start()
                    return
                }
                let why = errText.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces)
                self.onState("injoignable", why ?? "nats sub terminé (code \(proc.terminationStatus))")
                let delay = self.backoff
                self.backoff = min(self.backoff * 2, 60)
                self.queue.asyncAfter(deadline: .now() + delay) { self.start() }
            }
        }
        do {
            try p.run()
            process = p
        } catch {
            onState("injoignable", "nats introuvable (\(nats))")
        }
    }

    /// Relance : le `terminationHandler` repart de la séquence suivante.
    func restart() {
        restarting = true
        if let p = process, p.isRunning { p.terminate() }
    }

    func stop() {
        stopped = true
        if let p = process, p.isRunning { p.terminate() }
        process = nil
    }
}
