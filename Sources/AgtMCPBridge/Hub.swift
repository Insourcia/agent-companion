import AgtCore
import Foundation

/// Flux de messages vers une session (le flux SSE ouvert par son GET). `send` rend false si le flux est fermé.
public protocol MCPStream: AnyObject {
    func send(_ message: JSONValue) -> Bool
    func close()
}

/// Délais du pont, réduits dans les tests.
public struct MCPTuning: Sendable {
    /// Attente avant chaque relance d'un serveur mort, selon le nombre d'échecs d'affilée.
    public var restartDelays: [Double] = [1, 2, 5, 10, 30, 60]
    /// Un serveur qui a tenu ce temps repart du premier délai à sa prochaine mort.
    public var stableAfter: Double = 60
    /// Temps laissé à `initialize` (un `npx` peut d'abord télécharger son paquet).
    public var initTimeout: Double = 90
    /// Serveur arrêté quand aucune session ne l'a touché depuis ce temps et qu'aucun flux n'est ouvert.
    public var idleStop: Double = 1800
    /// Session oubliée après ce temps sans requête ni flux ouvert. Claude Code se réinitialise sur le 404.
    public var sessionTTL: Double = 86_400
    /// Messages gardés pour une session sans flux ouvert, livrés à l'ouverture du suivant.
    public var backlog = 200
    public init() {}
}

/// Une copie d'un serveur MCP stdio, partagée par toutes les sessions HTTP qui la demandent.
///
/// - `initialize` n'est envoyé au serveur qu'une fois par lancement, par le pont lui-même, sans capacité cliente
///   (`sampling`, `roots`, `elicitation` ne peuvent pas être servies pour plusieurs clients à la fois). Le résultat
///   est mémorisé et rendu tel quel à chaque session : la négociation de version suit la règle du protocole, la
///   session garde la version du serveur ou se déconnecte.
/// - Les identifiants JSON-RPC sont renumérotés (un compteur du pont), ainsi que les jetons de progression.
/// - Les notifications de liste et de journal vont à toutes les sessions ; la progression, à la session de la
///   requête ; `resources/updated`, aux sessions abonnées à la ressource.
/// - Une requête du serveur vers le client (autre que `ping`) est refusée et marque le serveur comme non partageable.
public final class MCPHub: @unchecked Sendable {
    public let spec: MCPServerSpec
    let path: String
    let tuning: MCPTuning
    let queue: DispatchQueue

    private enum Phase: String { case stopped = "arrete", starting = "demarrage", ready = "pret", backoff = "relance" }

    private struct Pending {
        let session: String?
        let originalID: JSONValue
        let progressToken: JSONValue?
        let sink: ((JSONValue) -> Void)?
        let done: (JSONValue) -> Void
    }

    private final class Session {
        var client: String
        var lastSeen = Date()
        var stream: MCPStream?
        var backlog: [JSONValue] = []
        init(client: String) { self.client = client }
    }

    private var phase = Phase.stopped
    private var child: StdioChild?
    private var generation = 0
    private var stopping = false
    private var initResult: JSONValue?
    private var wantedVersion: String?
    private var waiters: [(MCPBridgeFailure?) -> Void] = []
    private var nextID: Int64 = 1
    private var pending: [Int64: Pending] = [:]
    /// Jeton de progression du pont → identifiant pont de la requête.
    private var progressTokens: [String: Int64] = [:]
    private var sessions: [String: Session] = [:]
    /// URI de ressource → sessions abonnées. Le serveur n'est abonné qu'une fois par URI.
    private var subscriptions: [String: Set<String>] = [:]
    private var refused: [String: Int] = [:]
    private var starts = 0, crashes = 0, failures = 0
    private var startedAt: Date?
    private var lastError: String?

    static let knownVersions = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
    static let defaultVersion = "2025-06-18"

    public init(spec: MCPServerSpec, path: String, tuning: MCPTuning = MCPTuning()) {
        self.spec = spec; self.path = path; self.tuning = tuning
        queue = DispatchQueue(label: "agcod.mcp.\(spec.name)")
    }

    // MARK: - Côté sessions (appelé par le transport HTTP)

    /// Ouvre une session : lance le serveur au besoin, puis rend le résultat d'`initialize` mémorisé.
    public func initialize(session: String, params: JSONValue?, done: @escaping (JSONValue?, MCPBridgeFailure?) -> Void) {
        queue.async {
            let client = params?["clientInfo"]?["name"]?.stringValue ?? "?"
            self.sessions[session] = Session(client: client)
            let asked = params?["protocolVersion"]?.stringValue
            if self.wantedVersion == nil, let asked, Self.knownVersions.contains(asked) { self.wantedVersion = asked }
            self.ensureReady { err in
                if let err { self.sessions[session] = nil; done(nil, err); return }
                if let asked, let v = self.initResult?["protocolVersion"]?.stringValue, v != asked {
                    AgtLog.shared.info("pont MCP « \(self.spec.name) » : session en \(asked), serveur en \(v) (version du serveur rendue)")
                }
                done(self.initResult, nil)
            }
        }
    }

    /// La session d'un relais peut-elle passer par cette copie ? Oui si la déclaration qu'elle a reçue, développée,
    /// est celle du processus en cours (ou, serveur arrêté, celle qu'il recevrait au lancement).
    public func matches(fingerprint fp: String) -> Bool {
        let running = queue.sync { child?.fingerprint }
        if let running, !running.isEmpty { return running == fp }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        let r = spec.resolved(base: env)
        guard r.missing.isEmpty else { return false }
        return MCPServerSpec.fingerprint(command: r.command, args: r.args, env: r.env) == fp
    }

    /// Reprend une session ouverte avant un redémarrage du démon (identifiant signé par le pont) : le serveur est
    /// le même, son `initialize` aussi, la session continue sans repasser par le 404.
    public func adopt(session: String, version: String?) {
        queue.sync {
            guard sessions[session] == nil else { return }
            sessions[session] = Session(client: "reprise")
            if wantedVersion == nil, let version, Self.knownVersions.contains(version) { wantedVersion = version }
        }
    }

    /// La session est-elle connue ? La marque active au passage.
    public func touch(session: String) -> Bool {
        queue.sync {
            guard let s = sessions[session] else { return false }
            s.lastSeen = Date()
            return true
        }
    }

    /// Message d'une session. Pour une requête, `done` reçoit la réponse (identifiant d'origine rétabli) ; pour une
    /// notification ou une réponse, `done(nil)` tout de suite. `sink` reçoit les notifications liées à la requête
    /// (progression) quand la réponse part en SSE.
    public func handle(session: String, message: JSONValue, sink: ((JSONValue) -> Void)?, done: @escaping (JSONValue?) -> Void) {
        queue.async {
            self.sessions[session]?.lastSeen = Date()
            let method = message["method"]?.stringValue
            let id = message["id"]
            if let method, let id, id != .null {
                self.clientRequest(session, message, id: id, method: method, sink: sink, done: done)
            } else if let method {
                self.clientNotification(session, message, method: method)
                done(nil)
            } else {
                // Réponse à une requête du serveur : le pont n'en relaie aucune.
                done(nil)
            }
        }
    }

    /// Ouvre le flux d'une session (GET). L'ancien flux est fermé, l'arriéré livré.
    public func attach(session: String, stream: MCPStream) -> Bool {
        queue.sync {
            guard let s = sessions[session] else { return false }
            if let old = s.stream, old !== stream { old.close() }
            s.stream = stream
            s.lastSeen = Date()
            let backlog = s.backlog
            s.backlog.removeAll()
            for m in backlog where !stream.send(m) { s.stream = nil; break }
            return true
        }
    }

    public func detach(session: String, stream: MCPStream) {
        queue.async {
            guard let s = self.sessions[session], s.stream === stream else { return }
            s.stream = nil
            s.lastSeen = Date()
        }
    }

    /// Fin de session (DELETE, ou session expirée) : ses requêtes en cours sont annulées côté serveur, ses
    /// abonnements rendus.
    public func close(session: String) {
        queue.async { self.drop(session) }
    }

    private func drop(_ sid: String) {
        guard let s = sessions.removeValue(forKey: sid) else { return }
        s.stream?.close()
        for (bid, p) in pending where p.session == sid {
            pending[bid] = nil
            sendToServer(["jsonrpc": "2.0", "method": "notifications/cancelled",
                          "params": ["requestId": .int(bid), "reason": "session fermée"]])
        }
        progressTokens = progressTokens.filter { pending[$0.value] != nil }
        for (uri, var subs) in subscriptions where subs.contains(sid) {
            subs.remove(sid)
            if subs.isEmpty {
                subscriptions[uri] = nil
                if phase == .ready { internalRequest("resources/unsubscribe", ["uri": .string(uri)]) { _ in } }
            } else {
                subscriptions[uri] = subs
            }
        }
    }

    // MARK: - Requêtes et notifications des sessions

    private func clientRequest(_ sid: String, _ m: JSONValue, id: JSONValue, method: String,
                               sink: ((JSONValue) -> Void)?, done: @escaping (JSONValue) -> Void) {
        switch method {
        case "ping":
            done(Self.result(id, [:]))
        case "initialize":
            done(Self.error(id, -32600, "session déjà initialisée"))
        case "resources/subscribe":
            guard let uri = m["params"]?["uri"]?.stringValue else { forward(sid, m, id: id, sink: sink, done: done); return }
            var subs = subscriptions[uri] ?? []
            let first = subs.isEmpty
            subs.insert(sid)
            subscriptions[uri] = subs
            if first { forward(sid, m, id: id, sink: sink, done: done) } else { done(Self.result(id, [:])) }
        case "resources/unsubscribe":
            guard let uri = m["params"]?["uri"]?.stringValue, var subs = subscriptions[uri] else {
                forward(sid, m, id: id, sink: sink, done: done); return
            }
            subs.remove(sid)
            if subs.isEmpty {
                subscriptions[uri] = nil
                forward(sid, m, id: id, sink: sink, done: done)
            } else {
                subscriptions[uri] = subs
                done(Self.result(id, [:]))
            }
        default:
            forward(sid, m, id: id, sink: sink, done: done)
        }
    }

    private func forward(_ sid: String, _ m: JSONValue, id: JSONValue, sink: ((JSONValue) -> Void)?, done: @escaping (JSONValue) -> Void) {
        ensureReady { err in
            if let err { done(Self.error(id, -32603, err.message)); return }
            guard self.sessions[sid] != nil, var msg = m.objectValue else { return }
            let bid = self.nextID
            self.nextID += 1
            msg["id"] = .int(bid)
            var token: JSONValue?
            if var params = msg["params"]?.objectValue, var meta = params["_meta"]?.objectValue, let t = meta["progressToken"] {
                token = t
                let mine = "agcod-\(bid)"
                meta["progressToken"] = .string(mine)
                params["_meta"] = .object(meta)
                msg["params"] = .object(params)
                self.progressTokens[mine] = bid
            }
            self.pending[bid] = Pending(session: sid, originalID: id, progressToken: token, sink: sink, done: done)
            self.sendToServer(.object(msg))
        }
    }

    private func clientNotification(_ sid: String, _ m: JSONValue, method: String) {
        switch method {
        case "notifications/initialized", "notifications/roots/list_changed":
            // Le pont a déjà initialisé le serveur, et ne lui a déclaré aucune racine.
            return
        case "notifications/cancelled":
            guard let rid = m["params"]?["requestId"],
                  let (bid, p) = pending.first(where: { $0.value.session == sid && $0.value.originalID == rid }) else { return }
            pending[bid] = nil
            if let t = progressTokens.first(where: { $0.value == bid })?.key { progressTokens[t] = nil }
            p.done(Self.error(rid, -32800, "requête annulée"))
            var params = m["params"]?.objectValue ?? [:]
            params["requestId"] = .int(bid)
            sendToServer(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": .object(params)])
        default:
            if phase == .ready { sendToServer(m) }
        }
    }

    // MARK: - Messages du serveur

    private func serverLine(_ data: Data, generation gen: Int) {
        guard gen == generation else { return }
        guard let m = try? JSONDecoder().decode(JSONValue.self, from: data), m.objectValue != nil else { return }
        let method = m["method"]?.stringValue
        let id = m["id"]
        if let method, let id, id != .null {
            serverRequest(method, id: id)
        } else if let method {
            serverNotification(method, m)
        } else if let n = id?.intValue, let p = pending.removeValue(forKey: n) {
            if let t = progressTokens.first(where: { $0.value == n })?.key { progressTokens[t] = nil }
            var out = m.objectValue ?? [:]
            out["id"] = p.originalID
            p.done(.object(out))
        }
    }

    private func serverRequest(_ method: String, id: JSONValue) {
        if method == "ping" {
            sendToServer(Self.result(id, [:]))
            return
        }
        refused[method, default: 0] += 1
        if refused[method] == 1 {
            AgtLog.shared.warn("pont MCP « \(spec.name) » : requête « \(method) » du serveur refusée, ce serveur ne se prête pas au partage")
        }
        sendToServer(Self.error(id, -32601, "agcod partage ce serveur entre plusieurs sessions et ne relaie pas « \(method) » : à garder en stdio dans chaque session"))
    }

    private func serverNotification(_ method: String, _ m: JSONValue) {
        switch method {
        case "notifications/progress":
            guard let key = m["params"]?["progressToken"]?.stringValue, let bid = progressTokens[key], let p = pending[bid],
                  var o = m.objectValue, var params = o["params"]?.objectValue else { return }
            params["progressToken"] = p.progressToken ?? .null
            o["params"] = .object(params)
            if let sink = p.sink { sink(.object(o)) } else if let sid = p.session { deliver(sid, .object(o)) }
        case "notifications/resources/updated":
            guard let uri = m["params"]?["uri"]?.stringValue else { return }
            for sid in subscriptions[uri] ?? [] { deliver(sid, m) }
        case "notifications/cancelled":
            // Annulation d'une requête du serveur vers un client : le pont n'en a relayé aucune.
            return
        default:
            for sid in sessions.keys { deliver(sid, m) }
        }
    }

    private func deliver(_ sid: String, _ m: JSONValue) {
        guard let s = sessions[sid] else { return }
        if let st = s.stream {
            if st.send(m) { return }
            s.stream = nil
        }
        s.backlog.append(m)
        if s.backlog.count > tuning.backlog { s.backlog.removeFirst(s.backlog.count - tuning.backlog) }
    }

    // MARK: - Cycle de vie du serveur

    private func ensureReady(_ k: @escaping (MCPBridgeFailure?) -> Void) {
        if phase == .ready, child != nil { k(nil); return }
        waiters.append(k)
        if phase == .stopped { start() }
    }

    private func start() {
        phase = .starting
        generation += 1
        let gen = generation
        stopping = false
        do {
            child = try StdioChild.launch(spec: spec, path: path, queue: queue,
                                          onLine: { [weak self] in self?.serverLine($0, generation: gen) },
                                          onExit: { [weak self] in self?.childExited($0, generation: gen) })
        } catch {
            lastError = "\(error)"
            AgtLog.shared.error("pont MCP « \(spec.name) » : \(error)")
            phase = .stopped
            failWaiters(MCPBridgeFailure("serveur MCP « \(spec.name) » impossible à lancer"))
            scheduleRestart()
            return
        }
        starts += 1
        startedAt = Date()
        AgtLog.shared.info("pont MCP « \(spec.name) » : serveur lancé, pid \(child?.pid ?? 0)")
        let version = wantedVersion ?? Self.defaultVersion
        internalRequest("initialize", ["protocolVersion": .string(version), "capabilities": [:],
                                       "clientInfo": ["name": "agcod-pont-mcp", "version": .string(AgtIdentity.version)]]) { [weak self] r in
            self?.initialized(r, generation: gen)
        }
        queue.asyncAfter(deadline: .now() + tuning.initTimeout) { [weak self] in
            guard let self, gen == self.generation, self.phase == .starting else { return }
            self.lastError = "initialize sans réponse après \(Int(self.tuning.initTimeout)) s"
            AgtLog.shared.warn("pont MCP « \(self.spec.name) » : \(self.lastError ?? "")")
            self.child?.stop()
        }
    }

    private func initialized(_ r: JSONValue, generation gen: Int) {
        guard gen == generation, phase == .starting else { return }
        guard let result = r["result"], result.objectValue != nil else {
            let msg = r["error"]?["message"]?.stringValue ?? "réponse illisible"
            lastError = "initialize refusé : \(msg)"
            failWaiters(MCPBridgeFailure("serveur MCP « \(spec.name) » : \(lastError ?? "")"))
            child?.stop()
            return
        }
        let restarted = initResult != nil
        initResult = result
        lastError = nil
        phase = .ready
        sendToServer(["jsonrpc": "2.0", "method": "notifications/initialized"])
        for uri in subscriptions.keys { internalRequest("resources/subscribe", ["uri": .string(uri)]) { _ in } }
        if restarted {
            // Nouveau processus : les sessions relisent ses listes, qui ont pu changer.
            let caps = result["capabilities"]
            for (cap, note) in [("tools", "notifications/tools/list_changed"), ("prompts", "notifications/prompts/list_changed"),
                                ("resources", "notifications/resources/list_changed")] where caps?[cap] != nil {
                for sid in sessions.keys { deliver(sid, ["jsonrpc": "2.0", "method": .string(note)]) }
            }
        }
        let w = waiters
        waiters.removeAll()
        for k in w { k(nil) }
    }

    private func childExited(_ status: Int32, generation gen: Int) {
        guard gen == generation else { return }
        let intended = stopping
        child = nil
        let lost = pending
        pending.removeAll()
        progressTokens.removeAll()
        for p in lost.values {
            p.done(Self.error(p.originalID, -32603, "le serveur MCP « \(spec.name) » s'est arrêté pendant la requête ; à relancer"))
        }
        phase = .stopped
        if !intended {
            crashes += 1
            if let t = startedAt, Date().timeIntervalSince(t) >= tuning.stableAfter { failures = 0 }
            let code = (status & 0x7f) == 0 ? "code \((status >> 8) & 0xff)" : "signal \(status & 0x7f)"
            lastError = lastError ?? "serveur arrêté (\(code))"
            AgtLog.shared.warn("pont MCP « \(spec.name) » : serveur arrêté (\(code))")
        }
        failWaiters(MCPBridgeFailure("serveur MCP « \(spec.name) » arrêté pendant son lancement"))
        if !intended { scheduleRestart() }
    }

    /// Relance après un délai croissant, seulement si des sessions l'attendent ; sinon la prochaine requête relance.
    private func scheduleRestart() {
        guard !sessions.isEmpty, phase == .stopped else { return }
        let delay = tuning.restartDelays[min(failures, tuning.restartDelays.count - 1)]
        failures += 1
        phase = .backoff
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.phase == .backoff else { return }
            self.phase = .stopped
            if !self.sessions.isEmpty { self.start() }
        }
    }

    private func failWaiters(_ e: MCPBridgeFailure) {
        let w = waiters
        waiters.removeAll()
        for k in w { k(e) }
    }

    private func internalRequest(_ method: String, _ params: JSONValue, done: @escaping (JSONValue) -> Void) {
        let bid = nextID
        nextID += 1
        pending[bid] = Pending(session: nil, originalID: .int(bid), progressToken: nil, sink: nil, done: done)
        sendToServer(["jsonrpc": "2.0", "id": .int(bid), "method": .string(method), "params": params])
    }

    private func sendToServer(_ m: JSONValue) {
        guard let child, let data = try? Self.encoder.encode(m) else { return }
        child.send(data)
    }

    /// Ménage périodique : sessions expirées, serveur arrêté quand plus personne ne s'en sert.
    public func sweep(now: Date = Date()) {
        queue.async {
            for (sid, s) in self.sessions where s.stream == nil && now.timeIntervalSince(s.lastSeen) > self.tuning.sessionTTL {
                self.drop(sid)
            }
            let busy = self.sessions.values.contains { $0.stream != nil || now.timeIntervalSince($0.lastSeen) < self.tuning.idleStop }
            if !busy, self.pending.isEmpty, self.child != nil, self.phase == .ready {
                AgtLog.shared.info("pont MCP « \(self.spec.name) » : arrêté, aucune session active")
                self.stopChild()
            }
        }
    }

    private func stopChild() {
        stopping = true
        child?.stop()
    }

    /// Arrêt du pont : le serveur et les flux ouverts.
    public func shutdown() {
        queue.sync {
            for s in sessions.values { s.stream?.close() }
            sessions.removeAll()
            subscriptions.removeAll()
            phase = .stopped
            stopChild()
        }
    }

    public func status() -> JSONValue {
        queue.sync {
            var o: [String: JSONValue] = [
                "name": .string(spec.name),
                "state": .string(phase.rawValue),
                "pid": child.map { .int(Int64($0.pid)) } ?? .null,
                "sessions": .int(Int64(sessions.count)),
                "streams": .int(Int64(sessions.values.filter { $0.stream != nil }.count)),
                "in_flight": .int(Int64(pending.values.filter { $0.session != nil }.count)),
                "starts": .int(Int64(starts)),
                "crashes": .int(Int64(crashes)),
                "shareable": .bool(refused.isEmpty),
                "refused": .object(refused.mapValues { .int(Int64($0)) }),
                "env_keys": .array(spec.env.keys.sorted().map { .string($0) }),
                "last_error": lastError.map(JSONValue.string) ?? .null,
            ]
            if let r = initResult {
                o["protocol_version"] = r["protocolVersion"] ?? .null
                o["server_info"] = r["serverInfo"] ?? .null
            }
            return .object(o)
        }
    }

    // MARK: - JSON-RPC

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()

    static func result(_ id: JSONValue, _ r: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": r] }
    static func error(_ id: JSONValue, _ code: Int64, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}
