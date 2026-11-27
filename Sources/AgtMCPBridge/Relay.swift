import AgtCore
import Foundation

/// Relais stdio ↔ HTTP : lit les messages JSON-RPC sur l'entrée (un par ligne), les poste au pont et écrit les
/// réponses sur la sortie. Il garde la requête `initialize` du client pour rouvrir une session si le pont l'a
/// oubliée (404), et attend le démon s'il redémarre.
///
/// Quand le pont ne peut pas servir la session (déclaration différente, serveur retiré, démon parti pour de bon),
/// le relais lance la commande d'origine et lui passe la suite : la session garde son serveur, sans erreur.
public final class MCPRelay: @unchecked Sendable {
    let url: URL
    let output: FileHandle
    let session: URLSession
    /// Commande d'origine, lancée par le relais quand le pont ne peut pas servir la session.
    let fallback: [String]?
    /// Empreinte de la déclaration reçue par la session ; le pont refuse la session si ce n'est pas la sienne.
    let fingerprint: String?
    /// Clé du pont : chaque requête la prouve, et chaque réponse doit la prouver en retour. nil : rien n'est envoyé
    /// (le pont refusera) ni vérifié.
    let auth: MCPBridgeAuth?
    /// Attentes du démon injoignable (redémarrage) avant de passer à la copie locale.
    var retryDelays: [Double] = [0.5, 1, 2, 3, 5, 8, 10]
    /// Fin de la copie locale lancée en secours : le relais doit se terminer avec elle.
    public var onLocalExit: ((Int32) -> Void)?

    private let lock = NSLock()
    private let writeLock = NSLock()
    private var sid: String?
    private var version: String?
    private var initMessage: JSONValue?
    private var reopening: Task<Bool, Never>?
    private var listening = false
    private var local: LocalServer?
    private var inFlight = 0

    public init(url: URL, fingerprint: String? = nil, fallback: [String]? = nil, auth: MCPBridgeAuth? = nil,
                output: FileHandle = .standardOutput) {
        self.url = url
        self.auth = auth
        self.fingerprint = fingerprint
        self.fallback = fallback
        self.output = output
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 24 * 3600
        c.timeoutIntervalForResource = 24 * 3600
        c.connectionProxyDictionary = [:]
        session = URLSession(configuration: c)
    }

    /// Arrête la copie locale (tests).
    func closeLocalForTests() { lock.withLock { local }?.closeInput() }

    /// Le relais a-t-il basculé sur sa propre copie du serveur ?
    public var isLocal: Bool { lock.withLock { local != nil } }

    /// Lit l'entrée jusqu'à sa fin. Chaque requête part dans sa propre tâche : un appel long ne bloque pas les autres.
    public func run(input: FileHandle = .standardInput) async {
        for await data in Self.lines(of: input) {
            // Copie locale : simple tuyau, dans l'ordre d'arrivée.
            if let l = lock.withLock({ local }) { l.send(data); continue }
            guard let msg = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            if msg["method"]?.stringValue == "initialize" {
                // L'initialisation passe seule : les messages suivants ont besoin de l'identifiant de session.
                await forward(msg, raw: data)
            } else {
                lock.withLock { inFlight += 1 }
                Task {
                    await self.forward(msg, raw: data)
                    self.lock.withLock { self.inFlight -= 1 }
                }
            }
        }
        if let l = lock.withLock({ local }) {
            l.closeInput()
            await l.waitExit()
            return
        }
        for _ in 0..<600 where lock.withLock({ inFlight }) > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        if let sid = current().sid {
            var r = request("DELETE", nil)
            r.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
            _ = try? await session.data(for: r)
        }
    }

    /// Lignes de l'entrée, lues sur un fil à part (`FileHandle.bytes` partage sa lecture entre les poignées).
    static func lines(of input: FileHandle) -> AsyncStream<Data> {
        AsyncStream { cont in
            let t = Thread {
                var buffer = Data()
                while true {
                    let chunk = input.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let i = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<i]
                        if !line.isEmpty { cont.yield(Data(line)) }
                        buffer.removeSubrange(buffer.startIndex...i)
                    }
                }
                if !buffer.isEmpty { cont.yield(buffer) }
                cont.finish()
            }
            t.start()
        }
    }

    private func current() -> (sid: String?, version: String?) {
        lock.withLock { (sid, version) }
    }

    func forward(_ msg: JSONValue, raw: Data) async {
        let id = msg["id"]
        let isRequest = msg["method"] != nil && id != nil && id != .null
        let isInit = msg["method"]?.stringValue == "initialize"
        if isInit { lock.withLock { initMessage = msg } }
        for attempt in 0...1 {
            if let l = lock.withLock({ local }) { l.send(raw); return }
            switch await post(msg) {
            case .delivered:
                if msg["method"]?.stringValue == "notifications/initialized" { startListening() }
                return
            case .refused(let why), .unreachable(let why):
                // Rien n'a été traité par le pont : la copie locale reprend ce message.
                if goLocal(why, replayInit: !isInit), let l = lock.withLock({ local }) { l.send(raw); return }
                if isRequest, let id { write(MCPHub.error(id, -32603, "pont MCP : \(why)")) }
                return
            case .sessionLost:
                if attempt == 0, await reopen() { continue }
                if goLocal("session perdue par le pont", replayInit: true), let l = lock.withLock({ local }) { l.send(raw); return }
                if isRequest, let id { write(MCPHub.error(id, -32603, "pont MCP : session perdue")) }
                return
            case .failed(let why):
                // Coupé en cours de route : le serveur a peut-être exécuté la requête, on ne la rejoue pas.
                if isRequest, let id { write(MCPHub.error(id, -32603, "pont MCP : \(why)")) }
                return
            }
        }
    }

    enum Outcome {
        case delivered
        /// Session inconnue du pont (404 hors `initialize`) : une réouverture le dira.
        case sessionLost
        /// Le pont refuse de servir cette session (déclaration différente, serveur non partagé).
        case refused(String)
        /// Démon injoignable après les attentes : rien n'a été envoyé.
        case unreachable(String)
        /// Erreur après envoi : la requête a pu être traitée.
        case failed(String)
    }

    private func request(_ method: String, _ body: JSONValue?) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (sid, version) = current()
        if let sid { r.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { r.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let fingerprint, body?["method"]?.stringValue == "initialize" {
            r.setValue(fingerprint, forHTTPHeaderField: MCPHTTPServer.declarationHeader)
        }
        if let auth { r.setValue(auth.requestHeader(), forHTTPHeaderField: MCPBridgeAuth.header) }
        if let body { r.httpBody = try? JSONEncoder().encode(body) }
        return r
    }

    /// La réponse à `r` vient-elle du pont ? Un autre processus qui aurait pris son port ne peut pas le prouver.
    private func fromBridge(_ resp: URLResponse, _ r: URLRequest) -> Bool {
        guard let auth else { return true }
        guard let sent = r.value(forHTTPHeaderField: MCPBridgeAuth.header) else { return false }
        return auth.proves((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: MCPBridgeAuth.proofHeader), for: sent)
    }

    /// Poste un message. Le démon fermé (redémarrage) est attendu ; une connexion coupée après l'envoi ne l'est pas.
    func post(_ msg: JSONValue) async -> Outcome {
        let isInit = msg["method"]?.stringValue == "initialize"
        var delays = retryDelays[...]
        while true {
            do {
                let r = request("POST", msg)
                let (bytes, resp) = try await session.bytes(for: r)
                guard let http = resp as? HTTPURLResponse else { return .failed("réponse inattendue") }
                // Rien de ce qu'envoie un pont non prouvé n'est lu ni écrit : la copie locale prend la suite.
                guard fromBridge(resp, r) else { return .refused("réponse non authentifiée sur le port du pont") }
                if http.statusCode == 404 { return isInit ? .refused("serveur non partagé par le pont") : .sessionLost }
                if http.statusCode == 409 { return .refused("déclaration différente de celle du pont") }
                if isInit, let s = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
                    lock.withLock { sid = s }
                }
                guard (200..<300).contains(http.statusCode) else {
                    var body = Data()
                    for try await b in bytes { body.append(b) }
                    let text = (try? JSONDecoder().decode(JSONValue.self, from: body))?["error"]?["message"]?.stringValue
                    return .failed("HTTP \(http.statusCode)\(text.map { " : \($0)" } ?? "")")
                }
                if (http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("text/event-stream") {
                    try await readEvents(bytes) { self.received($0) }
                } else {
                    var body = Data()
                    for try await b in bytes { body.append(b) }
                    if !body.isEmpty, let v = try? JSONDecoder().decode(JSONValue.self, from: body) {
                        // `initialize` en échec côté pont (serveur impossible à lancer) : la copie locale essaiera.
                        if isInit, v["error"] != nil, fallback != nil {
                            return .refused(v["error"]?["message"]?.stringValue ?? "initialisation refusée")
                        }
                        received(v)
                    }
                }
                return .delivered
            } catch let e as URLError where e.code == .cannotConnectToHost || e.code == .cannotFindHost {
                guard let d = delays.popFirst() else { return .unreachable("démon injoignable") }
                try? await Task.sleep(for: .seconds(d))
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    /// Réponse ou message du serveur : la version négociée est retenue pour les en-têtes suivants.
    private func received(_ v: JSONValue) {
        if let pv = v["result"]?["protocolVersion"]?.stringValue {
            lock.withLock { version = pv }
        }
        write(v)
    }

    /// Rouvre une session avec l'`initialize` d'origine, sans rien renvoyer au client (il est déjà initialisé).
    func reopen() async -> Bool {
        let t: Task<Bool, Never>? = lock.withLock {
            if let t = reopening { return t }
            guard let initMsg = initMessage else { return nil }
            let t = Task<Bool, Never> { await self.reinitialize(initMsg) }
            reopening = t
            return t
        }
        guard let t else { return false }
        let ok = await t.value
        lock.withLock { if reopening == t { reopening = nil } }
        return ok
    }

    private func reinitialize(_ initMsg: JSONValue) async -> Bool {
        lock.withLock { sid = nil; version = nil }
        do {
            let r = request("POST", initMsg)
            let (data, resp) = try await session.data(for: r)
            guard fromBridge(resp, r), let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let s = http.value(forHTTPHeaderField: "Mcp-Session-Id") else { return false }
            let pv = (try? JSONDecoder().decode(JSONValue.self, from: data))?["result"]?["protocolVersion"]?.stringValue
            lock.withLock { sid = s; version = pv }
            _ = try await session.data(for: request("POST", ["jsonrpc": "2.0", "method": "notifications/initialized"]))
            return true
        } catch { return false }
    }

    /// Passe à la copie locale (une seule fois). `replayInit` : le client est déjà initialisé, la copie reçoit son
    /// `initialize` d'origine et sa réponse n'est pas renvoyée.
    func goLocal(_ why: String, replayInit: Bool) -> Bool {
        lock.withLock {
            if local != nil { return true }
            guard let fallback, !fallback.isEmpty else { return false }
            let replay = replayInit ? initMessage : nil
            if replayInit, replay == nil { return false }
            do {
                let l = try LocalServer(argv: fallback, swallow: replay?["id"]) { [weak self] line in self?.writeRaw(line) }
                l.onExit = { [weak self] status in self?.onLocalExit?(status) }
                if let replay, let d = try? JSONEncoder().encode(replay) {
                    l.send(d)
                    if let n = try? JSONEncoder().encode(["jsonrpc": "2.0", "method": "notifications/initialized"] as JSONValue) { l.send(n) }
                }
                local = l
                FileHandle.standardError.write(Data("agco mcp-relais : \(why), copie locale lancée\n".utf8))
                return true
            } catch {
                FileHandle.standardError.write(Data("agco mcp-relais : copie locale impossible (\(error))\n".utf8))
                return false
            }
        }
    }

    /// Flux GET des notifications du serveur (`tools/list_changed`…), rouvert s'il se coupe.
    private func startListening() {
        guard lock.withLock({ () -> Bool in
            if listening { return false }
            listening = true
            return true
        }) else { return }
        Task.detached { [self] in
            var failures = 0
            while failures < 20, !isLocal {
                do {
                    var r = request("GET", nil)
                    r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, resp) = try await session.bytes(for: r)
                    guard fromBridge(resp, r) else { failures += 1; try? await Task.sleep(for: .seconds(2)); continue }
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if status == 404 { _ = await reopen(); failures += 1; continue }
                    if status == 405 { return }
                    guard status == 200 else { failures += 1; try? await Task.sleep(for: .seconds(2)); continue }
                    failures = 0
                    try await readEvents(bytes) { self.write($0) }
                } catch {
                    failures += 1
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Lit un flux SSE : chaque événement porte un message JSON-RPC sur ses lignes `data:`.
    func readEvents(_ bytes: URLSession.AsyncBytes, _ emit: (JSONValue) -> Void) async throws {
        var data = ""
        for try await line in bytes.lines {
            if line.hasPrefix("data:") {
                let part = line.dropFirst(5).drop { $0 == " " }
                data += data.isEmpty ? String(part) : "\n" + part
            }
            // `lines` saute les lignes vides qui séparent les événements : un JSON complet clôt l'événement.
            if !data.isEmpty, let d = data.data(using: .utf8), let v = try? JSONDecoder().decode(JSONValue.self, from: d) {
                emit(v); data = ""
            }
        }
    }

    func write(_ v: JSONValue) {
        guard let d = try? JSONEncoder.agtLine.encode(v) else { return }
        writeRaw(d)
    }

    func writeRaw(_ line: Data) {
        var d = line
        d.append(0x0A)
        writeLock.withLock { try? output.write(contentsOf: d) }
    }
}

/// Copie du serveur lancée par le relais lui-même : la commande d'origine, avec l'environnement de la session.
final class LocalServer: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), out = Pipe()
    private let lock = NSLock()
    /// Verrou à part pour l'entrée du serveur : une écriture bloquée (tube plein) ne doit pas arrêter la lecture.
    private let inputLock = NSLock()
    private var swallow: JSONValue?
    private var buffer = Data()
    var onExit: ((Int32) -> Void)?

    /// `swallow` : identifiant de l'`initialize` rejoué, dont la réponse ne doit pas atteindre le client.
    init(argv: [String], swallow: JSONValue?, emit: @escaping (Data) -> Void) throws {
        self.swallow = swallow
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = argv
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = MCPSpecReader.appendedPath(current: env["PATH"])
        process.environment = env
        process.standardInput = input
        process.standardOutput = out
        process.standardError = FileHandle.standardError
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            self?.consume(h.availableData, emit)
        }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            self.out.fileHandleForReading.readabilityHandler = nil
            self.consume(self.out.fileHandleForReading.readDataToEndOfFile(), emit)
            self.onExit?(p.terminationStatus)
        }
        try process.run()
    }

    private func consume(_ chunk: Data, _ emit: (Data) -> Void) {
        let lines: [Data] = lock.withLock {
            buffer.append(chunk)
            var ready: [Data] = []
            while let i = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<i])
                buffer.removeSubrange(buffer.startIndex...i)
                if line.isEmpty { continue }
                if let s = swallow, let v = try? JSONDecoder().decode(JSONValue.self, from: line), v["id"] == s, v["method"] == nil {
                    swallow = nil
                    continue
                }
                ready.append(line)
            }
            return ready
        }
        for l in lines { emit(l) }
    }

    func send(_ line: Data) {
        var d = line
        d.append(0x0A)
        inputLock.withLock { try? input.fileHandleForWriting.write(contentsOf: d) }
    }

    func closeInput() { try? input.fileHandleForWriting.close() }

    func waitExit() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.process.waitUntilExit()
                c.resume()
            }
        }
    }
}
